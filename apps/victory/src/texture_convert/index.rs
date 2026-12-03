//! Build the seekable package tables with one bounded hash bucket in memory.

use std::collections::{BTreeMap, BTreeSet, btree_map::Entry};
use std::fs::File;
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use anyhow::{Result, ensure};
use victory_formats::pc_texture::source::{self, PackedChunkShape, PackedShape, Segment};

pub(super) struct IndexSpool {
    root: PathBuf,
    packed: bool,
    buckets: BTreeMap<u8, BufWriter<File>>,
    records: u64,
}

impl IndexSpool {
    pub(super) fn new(root: &Path, name: &str, packed: bool) -> Result<Self> {
        let root = root.join(name);
        std::fs::create_dir(&root)?;
        Ok(Self { root, packed, buckets: BTreeMap::new(), records: 0 })
    }

    pub(super) fn output_bound(&self) -> u64 {
        let width = source::RECORD_BYTES + if self.packed { PackedChunkShape::BYTES } else { 0 };
        self.records * width as u64 + 64 * 1024
    }

    pub(super) fn push(&mut self, segment: &Segment, shape: Option<PackedShape>) -> Result<()> {
        ensure!(shape.is_some() == self.packed, "wrong texture index record kind");
        let bucket = segment.chunk_hash[0] >> 2;
        let writer = match self.buckets.entry(bucket) {
            Entry::Occupied(entry) => entry.into_mut(),
            Entry::Vacant(entry) => entry.insert(BufWriter::new(File::create_new(self.root.join(bucket.to_string()))?)),
        };
        let records = self.records + 1;
        let worst_width = source::RECORD_BYTES + if self.packed { PackedChunkShape::BYTES } else { 0 };
        ensure!(records * worst_width as u64 + source::SORTED_PACKED_PREFIX as u64 <= source::MAX_SORTED_INDEX,
            "texture index exceeds the mapped file limit");
        writer.write_all(&segment.encode())?;
        if let Some(shape) = shape { writer.write_all(&shape.encode())?; }
        self.records = records;
        Ok(())
    }

    pub(super) fn finish(self, path: &Path) -> Result<u64> {
        const BUCKET_BYTES: usize = 32 << 20;
        type Record = (Segment, Option<PackedShape>);
        let width = if self.packed { source::PACKED_SHAPED_BYTES } else { source::RECORD_BYTES };
        let mut output = BufWriter::new(File::create_new(path)?);
        let header = if self.packed { source::SEGMENTED_PACKED_HEADER } else { source::SORTED_HEADER };
        output.write_all(&header)?;
        if self.packed { output.write_all(&[0; 16])?; }
        let mut shapes = BTreeSet::new();
        let mut emitted = 0u64;
        for (bucket, mut writer) in self.buckets {
            writer.flush()?;
            let bytes = writer.get_ref().metadata()?.len() as usize;
            drop(writer);
            let count = bytes / width;
            ensure!(bytes % width == 0 && count <= BUCKET_BYTES / std::mem::size_of::<Record>(),
                "texture index bucket {bucket} exceeds its sorting budget");
            let path = self.root.join(bucket.to_string());
            let mut records = Vec::with_capacity(count);
            let mut input = BufReader::new(File::open(&path)?);
            for _ in 0..count {
                let mut bytes = [0; source::RECORD_BYTES];
                input.read_exact(&mut bytes)?;
                let segment = Segment::decode(&bytes).ok_or_else(|| anyhow::anyhow!("bad texture index record"))?;
                let shape = if self.packed {
                    let mut bytes = [0; 8];
                    input.read_exact(&mut bytes)?;
                    Some(PackedShape::decode(bytes).ok_or_else(|| anyhow::anyhow!("bad packed texture shape"))?)
                } else { None };
                records.push((segment, shape));
            }
            drop(input);
            records.sort_unstable_by(|a, b| a.0.cmp(&b.0));
            let mut previous = None;
            for (segment, shape) in records {
                if let Some(shape) = shape {
                    shapes.insert(PackedChunkShape { decoded: segment.chunk_bytes, encoded: shape.encoded, codec: u32::from(shape.codec) });
                    ensure!(shapes.len() <= 1 << 20, "packed texture shape table exceeds its sorting budget");
                }
                if previous.as_ref() == Some(&segment) { continue; }
                output.write_all(&segment.encode())?;
                emitted += 1;
                previous = Some(segment);
            }
            std::fs::remove_file(path)?;
        }
        if self.packed {
            let shape_count = shapes.len() as u64;
            for shape in shapes { output.write_all(&shape.encode())?; }
            output.seek(SeekFrom::Start(16))?;
            output.write_all(&emitted.to_le_bytes())?;
            output.write_all(&shape_count.to_le_bytes())?;
        }
        output.flush()?;
        std::fs::remove_dir(self.root)?;
        Ok(emitted)
    }
}
