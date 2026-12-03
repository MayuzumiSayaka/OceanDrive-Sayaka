//! Join verified packages without reading archive data or duplicating payloads.

use std::cmp::Reverse;
use std::collections::{BinaryHeap, HashSet};
use std::fs::{self, File};
use std::io::{self, BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use victory_formats::pc_texture::source::{self, PackedChunkShape, Segment};

struct Table {
    reader: BufReader<File>,
    remaining: u64,
}

fn read_u64(file: &mut impl Read) -> io::Result<u64> {
    let mut bytes = [0; 8];
    file.read_exact(&mut bytes)?;
    Ok(u64::from_le_bytes(bytes))
}

fn open_tables(root: &Path) -> Result<(Table, Table, Table)> {
    let decoded = File::open(root.join("source-index.bin"))?;
    let packed = File::open(root.join("packed-index.bin"))?;
    let decoded_bytes = decoded.metadata()?.len();
    let packed_bytes = packed.metadata()?.len();
    ensure!((16..=source::MAX_SORTED_INDEX).contains(&decoded_bytes)
        && (source::SORTED_PACKED_PREFIX as u64..=source::MAX_SORTED_INDEX).contains(&packed_bytes),
        "texture index exceeds its supported size");

    let mut decoded = BufReader::new(decoded);
    let mut packed = BufReader::new(packed);
    let mut header = [0; 16];
    decoded.read_exact(&mut header)?;
    ensure!(header == source::SORTED_HEADER, "expected a sorted decoded index");
    packed.read_exact(&mut header)?;
    ensure!(matches!(header, source::SORTED_PACKED_HEADER | source::SEGMENTED_PACKED_HEADER), "expected a sorted packed index");
    let record_size = source::RECORD_BYTES as u64;
    let decoded_payload = decoded_bytes - 16;
    ensure!(decoded_payload % record_size == 0, "partial decoded index record");
    let records = read_u64(&mut packed)?;
    let shapes = read_u64(&mut packed)?;
    let prefix = source::SORTED_PACKED_PREFIX as u64;
    let shape_size = PackedChunkShape::BYTES as u64;
    ensure!(records <= (packed_bytes - prefix) / record_size
        && shapes <= (packed_bytes - prefix) / shape_size, "invalid packed table counts");
    let shape_offset = prefix + records * record_size;
    ensure!(shape_offset + shapes * shape_size == packed_bytes, "invalid packed index extent");
    let mut shape_reader = BufReader::new(File::open(root.join("packed-index.bin"))?);
    shape_reader.seek(SeekFrom::Start(shape_offset))?;
    Ok((
        Table { reader: decoded, remaining: decoded_payload / record_size },
        Table { reader: packed, remaining: records },
        Table { reader: shape_reader, remaining: shapes },
    ))
}

fn next_record<const N: usize, T>(
    table: &mut Table, decode: impl Fn(&[u8; N]) -> Option<T>,
) -> Result<Option<T>> {
    if table.remaining == 0 { return Ok(None); }
    let mut bytes = [0; N];
    table.reader.read_exact(&mut bytes)?;
    table.remaining -= 1;
    Ok(Some(decode(&bytes).context("invalid texture index record")?))
}

fn merge_tables<const N: usize, T: Ord>(
    tables: &mut [Table], output: &mut impl Write, count_limit: u64,
    decode: impl Fn(&[u8; N]) -> Option<T>, encode: impl Fn(&T) -> [u8; N],
) -> Result<u64> {
    let mut pending = BinaryHeap::new();
    for (index, table) in tables.iter_mut().enumerate() {
        if let Some(record) = next_record(table, &decode)? {
            pending.push(Reverse((record, index)));
        }
    }
    let mut last = None;
    let mut count = 0;
    while let Some(Reverse((record, index))) = pending.pop() {
        if let Some(next) = next_record(&mut tables[index], &decode)? {
            ensure!(next > record, "input texture index is out of order");
            pending.push(Reverse((next, index)));
        }
        if last.as_ref() == Some(&record) { continue; }
        ensure!(count < count_limit, "merged texture index exceeds the mapped file limit");
        output.write_all(&encode(&record))?;
        last = Some(record);
        count += 1;
    }
    Ok(count)
}

fn decode_shape(bytes: &[u8; PackedChunkShape::BYTES]) -> Option<PackedChunkShape> {
    let word = |offset| u32::from_le_bytes(bytes[offset..offset + 4].try_into().unwrap());
    let shape = PackedChunkShape { decoded: word(0), encoded: word(4), codec: word(8) };
    shape.valid().then_some(shape)
}

fn link_payload(input: &Path, output: &Path) -> Result<()> {
    ensure!(fs::symlink_metadata(input)?.is_file(), "expected a regular payload at {}", input.display());
    match fs::hard_link(input, output) {
        Ok(()) => Ok(()),
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {
            ensure!(super::hash_file(input)? == super::hash_file(output)?,
                "verified packages disagree on payload {}", output.display());
            Ok(())
        }
        Err(error) => Err(error).with_context(|| format!(
            "link {} to {} (all package directories must support hard links on the same volume)",
            input.display(), output.display(),
        )),
    }
}

fn link_assets(input: &Path, output: &Path, space: &mut super::OutputSpace, keys: &mut HashSet<[u8; 32]>) -> Result<()> {
    for entry in fs::read_dir(input)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(key) = name.to_str().and_then(|name| name.strip_suffix(".dds")) else { continue; };
        if key.len() != 64 || !key.bytes().all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f')) { continue; }
        let cpu = format!("{key}.cpu");
        let hash = blake3::Hash::from_hex(key)?;
        space.admit(output, 4096)?;
        link_payload(&entry.path(), &output.join(&name))?;
        link_payload(&input.join(&cpu), &output.join(&cpu))?;
        keys.insert(*hash.as_bytes());
        ensure!(keys.len() <= 1 << 20, "merged package exceeds the payload key budget");
    }
    Ok(())
}

fn verified_input(input: &Path) -> Result<()> {
    let marker = File::open(input.join("source.txt"))?;
    ensure!(marker.metadata()?.len() <= 65536, "texture package marker is too large");
    let mut text = String::new();
    marker.take(65537).read_to_string(&mut text)?;
    let completed = text.lines().find_map(|line| {
        line.strip_prefix("complete converted=")?.split_whitespace().next()?.parse::<u64>().ok()
    });
    let verified = text.lines().find_map(|line| line.strip_prefix("verified_textures ")?.parse::<u64>().ok());
    ensure!(completed.is_some() && completed == verified, "input is not a complete verified texture package");
    Ok(())
}

pub(crate) fn run(output: &Path, inputs: &[PathBuf]) -> Result<()> {
    victory_core::ensure_outside_repo(output)?;
    let mut decoded = Vec::new();
    let mut packed = Vec::new();
    let mut shapes = Vec::new();
    for input in inputs {
        verified_input(input).with_context(|| format!("read {}", input.display()))?;
        let (decoded_table, packed_table, shape_table) = open_tables(input)
            .with_context(|| format!("open texture indexes in {}", input.display()))?;
        decoded.push(decoded_table);
        packed.push(packed_table);
        shapes.push(shape_table);
    }
    fs::create_dir(output).context("create a new output package directory")?;
    let mut space = super::OutputSpace::default();
    let mut keys = HashSet::new();
    for input in inputs {
        link_assets(input, output, &mut space, &mut keys)?;
    }
    let assets = keys.len();
    let decode_segment = |bytes: &[u8; source::RECORD_BYTES]| {
        Segment::decode(bytes).filter(|segment| keys.contains(&segment.converted_key)
            && source::valid_format(&segment.identity)
            && segment.chunk_bytes as usize <= source::MAX_CHUNK_BYTES
            && segment.tiled_bytes as usize <= source::MAX_TILED_BYTES)
    };

    let record_size = source::RECORD_BYTES as u64;
    let limit = source::MAX_SORTED_INDEX;
    let decoded_limit = (limit - 16) / record_size;
    let decoded_bound = decoded.iter().map(|table| table.remaining).sum::<u64>().min(decoded_limit);
    space.admit(output, 16 + decoded_bound * record_size)?;
    let mut writer = BufWriter::new(File::create_new(output.join("source-index.bin"))?);
    writer.write_all(&source::SORTED_HEADER)?;
    let decoded_count = merge_tables(&mut decoded, &mut writer, decoded_limit, decode_segment, Segment::encode)?;
    writer.flush()?;
    drop(writer);

    let prefix = source::SORTED_PACKED_PREFIX as u64;
    let shape_size = PackedChunkShape::BYTES as u64;
    let packed_bound = packed.iter().map(|table| table.remaining * record_size).sum::<u64>();
    let shape_bound = shapes.iter().map(|table| table.remaining * shape_size).sum::<u64>();
    space.admit(output, (prefix + packed_bound + shape_bound).min(limit))?;
    let mut writer = BufWriter::new(File::create_new(output.join("packed-index.bin"))?);
    writer.write_all(&source::SEGMENTED_PACKED_HEADER)?;
    writer.write_all(&[0; 16])?;
    let packed_count = merge_tables(&mut packed, &mut writer, (limit - prefix) / record_size, decode_segment, Segment::encode)?;
    let shape_count = merge_tables(&mut shapes, &mut writer,
        (limit - prefix - packed_count * record_size) / shape_size, decode_shape, |shape| shape.encode())?;
    writer.seek(SeekFrom::Start(16))?;
    writer.write_all(&packed_count.to_le_bytes())?;
    writer.write_all(&shape_count.to_le_bytes())?;
    writer.flush()?;
    drop(writer);
    drop(keys);

    #[cfg(windows)]
    {
        let counts = victory_hle::verify_texture_package_indexes(output)?;
        ensure!(counts == (decoded_count, packed_count), "merged texture index counts differ after opening");
    }
    let pending = output.join("source.pending");
    let mut marker = File::create_new(&pending)?;
    writeln!(marker, "Ocean Drive texture conversion format 3\nmerged_packages {}\nverified_textures {assets}\nsource_segments {decoded_count}\npacked_records {packed_count}\ncomplete converted={assets}", inputs.len())?;
    marker.sync_all()?;
    drop(marker);
    fs::rename(pending, output.join("source.txt"))?;
    println!("Merged {assets} texture payload pairs, {decoded_count} decoded and {packed_count} packed records.");
    Ok(())
}
