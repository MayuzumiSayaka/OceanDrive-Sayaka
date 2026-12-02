//! Opt-in native rows selected by streamed provenance or an exact snapshot.
//! Original backing remains for the game's CPU consumers.

pub(crate) mod provenance;

use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use victory_formats::{pc_texture::{self, Dds}, texture::Desc};

static COUNTS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
static ROOT: OnceLock<Option<PathBuf>> = OnceLock::new();
pub(super) static DIRECT: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

fn root() -> Option<&'static Path> {
    ROOT.get_or_init(|| std::env::var_os("VICTORY_PC_TEXTURES").filter(|s| !s.is_empty()).map(|path| {
        let path = PathBuf::from(path);
        tracing::info!(?path, "offline PC texture rows enabled; original backing is still retained");
        path
    })).as_deref()
}

pub(super) struct Rows {
    file: BufReader<File>,
    dds: Dds,
}

impl Rows {
    pub(super) fn open(desc: &Desc, tiled: &[u8]) -> Option<Self> {
        let root = root()?;
        let began = std::time::Instant::now();
        let result = Self::open_at(root, desc, tiled);
        COUNTS[usize::from(result.is_none())].fetch_add(1, Relaxed);
        COUNTS[3].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        result
    }

    fn open_at(root: &Path, desc: &Desc, tiled: &[u8]) -> Option<Self> {
            let mut key = blake3::Hasher::new();
            key.update(pc_texture::CACHE_DOMAIN);
            key.update(&pc_texture::identity(desc));
            key.update(tiled);
            Self::open_key_at(root, desc, key.finalize().as_bytes())
    }

    fn open_key_at(root: &Path, desc: &Desc, key: &[u8; 32]) -> Option<Self> {
            let mut file = File::open(root.join(format!("{}.dds", blake3::Hash::from_bytes(*key).to_hex()))).ok()?;
            let mut header = [0u8; 148];
            file.read_exact(&mut header).ok()?;
            let dds = Dds::parse(&header, desc, file.metadata().ok()?.len())?;
            Some(Self { file: BufReader::with_capacity(64 << 10, file), dds })
    }

    pub(super) fn from_source(desc: &Desc, at: usize, bytes: usize) -> Option<(Self, crate::watch::PublishedRevision)> {
        let (key, valid) = provenance::key(desc, at, bytes)?;
        let _mapping = crate::watch::title_memory_reading();
        let revision = crate::watch::published_revision(at, bytes)?;
        // A source acquired before the mapping lease can be retired by a
        // write/remap or eviction. This token belongs to that source lifetime,
        // not a replacement that has since acquired guards at the same address.
        if !valid.load(std::sync::atomic::Ordering::Acquire) { return None; }
        Some((Self::open_key_at(root()?, desc, &key)?, revision))
    }

    pub(super) fn copy(&mut self, mip: u32, slice: u32, destination: &mut [u8], pitch: usize) -> bool {
        let Some(part) = self.dds.part(mip, slice) else { return false };
        if pitch < part.row_bytes || destination.len() < (part.rows - 1) * pitch + part.row_bytes { return false; }
        let began = std::time::Instant::now();
        let result = (|| {
            self.file.seek(SeekFrom::Start(part.offset)).ok()?;
            if pitch == part.row_bytes {
                self.file.read_exact(&mut destination[..part.row_bytes * part.rows]).ok()?;
            } else {
                for row in 0..part.rows {
                    self.file.read_exact(&mut destination[row * pitch..row * pitch + part.row_bytes]).ok()?;
                }
            }
            Some(())
        })().is_some();
        COUNTS[2].fetch_add(if result { (part.row_bytes * part.rows) as u64 } else { 0 }, Relaxed);
        COUNTS[3].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        result
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use victory_formats::texture::{Dimension, Swizzle};

    /// Run in its own test process: the configured package is immutable for
    /// the process lifetime, just as it is in the runtime.
    #[test]
    fn streamed_source_upload_uses_dds_without_a_tiled_snapshot_and_expires_on_cpu_write() {
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, PAGE_READWRITE, UnmapViewOfFile};
        use crate::texture::{Fingerprint, SampleRevision, UploadSample};
        use victory_formats::texture::Layout;
        let directory = tempfile::tempdir().unwrap();
        assert!(ROOT.set(Some(directory.path().to_path_buf())).is_ok(), "run this fixture separately");
        let raw = [3u32, 0, 0, 0, 256, 0, 256, 0x9_0001, 98, 1, 0, 0x105, 0, 0];
        let bytes = (crate::resource::placed_bytes(&raw).unwrap() as usize).next_multiple_of(crate::watch::PAGE);
        unsafe {
            let section = CreateFileMappingW(INVALID_HANDLE_VALUE, std::ptr::null(), PAGE_READWRITE, 0, bytes as u32, std::ptr::null());
            assert!(!section.is_null());
            let view = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, bytes);
            let alias = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, bytes);
            let own = MapViewOfFile(section, FILE_MAP_WRITE, 0, 0, bytes);
            assert!(!view.Value.is_null() && !alias.Value.is_null() && !own.Value.is_null());
            let at = view.Value as usize;
            let other = alias.Value as usize;
            crate::inplace::title_memory_view(at, bytes, section as usize, 0);
            crate::inplace::title_memory_view(other, bytes, section as usize, 0);
            let resource = crate::resource::texture_at(at as u64, &raw).unwrap();
            let copy = crate::resource::host_copy(resource).unwrap();
            crate::texture::unstage(resource);
            let old = crate::texture::TRACK_PICKED_UPLOAD.replace(true);
            let staging = crate::texture::staging(resource, &copy, 0).unwrap();
            crate::texture::TRACK_PICKED_UPLOAD.set(old);
            assert!(!staging.on_demand && staging.first == 0);
            let desc = staging.layout.desc;
            let layout = Layout::new(&desc).unwrap();
            assert_eq!(staging.read as u64, layout.size);
            let linear: Vec<Vec<u8>> = layout.mips.iter().enumerate().map(|(mip, part)| {
                let row = part.width as usize * desc.element_bytes as usize;
                (0..row * part.height as usize).map(|i| (i * 73 + mip * 19 + 31) as u8).collect()
            }).collect();
            let mut tiled = vec![0u8; layout.size as usize];
            for (mip, data) in linear.iter().enumerate() {
                let row = layout.mips[mip].width as usize * desc.element_bytes as usize;
                layout.tile(&mut tiled, mip as u32, 0, data, row, data.len()).unwrap();
            }
            let mut key = blake3::Hasher::new();
            key.update(pc_texture::CACHE_DOMAIN);
            key.update(&pc_texture::identity(&desc));
            key.update(&tiled);
            let key = key.finalize();
            let mut header = [0u8; 148];
            header[..4].copy_from_slice(b"DDS ");
            for (offset, value) in [(4, 124u32), (12, desc.height), (16, desc.width), (28, desc.mips),
                (76, 32), (80, 4), (128, 98), (132, 3), (140, 1)] {
                header[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
            }
            header[84..88].copy_from_slice(b"DX10");
            let mut file = File::create(directory.path().join(format!("{}.dds", key.to_hex()))).unwrap();
            file.write_all(&header).unwrap();
            for data in &linear { file.write_all(data).unwrap(); }
            drop(file);
            let mut index = File::create(directory.path().join("source-index.bin")).unwrap();
            index.write_all(&pc_texture::source::HEADER).unwrap();
            let quarter = tiled.len() / 4;
            for (i, chunk) in tiled.chunks(quarter).enumerate() {
                let mut hash = blake3::Hasher::new();
                hash.update(pc_texture::source::HASH_DOMAIN);
                hash.update(&(chunk.len() as u64).to_le_bytes());
                hash.update(chunk);
                let segment = pc_texture::source::Segment { chunk_hash: *hash.finalize().as_bytes(),
                    chunk_bytes: chunk.len() as u32, chunk_offset: 0, texture_offset: (i * quarter) as u32,
                    bytes: chunk.len() as u32, tiled_bytes: tiled.len() as u32,
                    identity: pc_texture::identity(&desc), converted_key: *key.as_bytes() };
                index.write_all(&segment.encode()).unwrap();
            }
            drop(index);
            std::fs::write(directory.path().join("source.txt"), "complete converted=1 unsupported=0\n").unwrap();
            for (i, chunk) in tiled.chunks(quarter).enumerate() {
                let offset = i * quarter;
                std::ptr::copy_nonoverlapping(chunk.as_ptr(), own.Value.cast::<u8>().add(offset), chunk.len());
                let source = provenance::decoded_texture_source(chunk).unwrap();
                crate::watch::title_memory_aliases_written(&[(at + offset, chunk.len()), (other + offset, chunk.len())]);
                source.publish(&[
                    provenance::ConvertedSourcePart { address: at + offset, bytes: chunk.len(), source_offset: 0,
                        section: section as usize, section_offset: offset as u64 },
                    provenance::ConvertedSourcePart { address: other + offset, bytes: chunk.len(), source_offset: 0,
                        section: section as usize, section_offset: offset as u64 },
                ]);
                if i < 3 { assert!(provenance::key(&desc, at, tiled.len()).is_none()); }
            }
            assert!(provenance::key(&desc, at, tiled.len()).is_some(), "complete streamed source");
            assert!(crate::watch::published_revision(at, tiled.len()).is_some(), "complete guarded source");
            assert!(Rows::from_source(&desc, at, tiled.len()).is_some(), "native DDS selected from provenance");
            assert_eq!(staging.refresh_timed(), 0, "converted upload must not read Xbox bytes");
            assert!(staging.last.lock().unwrap().hash.is_none());
            for (i, (footprint, &rows)) in staging.footprints.iter().zip(&staging.rows).enumerate() {
                let row = layout.mips[i].width as usize * desc.element_bytes as usize;
                for y in 0..rows as usize {
                    let data = staging.data.add(footprint.Offset as usize + y * footprint.Footprint.RowPitch as usize);
                    assert_eq!(std::slice::from_raw_parts(data, row), &linear[i][y * row..(y + 1) * row]);
                }
            }
            let Some(Fingerprint::Uploading(upload)) = &staging.upload_evidence else { panic!("pending indexed evidence") };
            assert!(upload.get().is_none(), "a revision replaced the digest sample");
            let tracked = staging.upload_evidence.as_ref().unwrap().recheck(at as u64, tiled.len() as u64).unwrap();
            assert!(matches!(tracked, Fingerprint::Revision(SampleRevision::Guarded(_))));
            assert_eq!(staging.refresh_timed(), 0);
            alias.Value.cast::<u8>().add(8).write_volatile(123);
            assert!(tracked.recheck(at as u64, tiled.len() as u64).is_none());
            assert!(provenance::key(&desc, at, tiled.len()).is_none());
            assert_eq!(staging.refresh_timed(), staging.read, "changed bytes use the normal path");
            let sample = UploadSample::default();
            sample.record_digest(crate::texture::digest(&tiled));
            assert!(sample.get().is_some());
            crate::texture::unstage(resource);
            drop(staging);
            drop(copy);
            crate::object::release(resource);
            crate::watch::title_memory_unmapping(at, bytes);
            crate::watch::title_memory_unmapping(other, bytes);
            assert_ne!(UnmapViewOfFile(view), 0);
            assert_ne!(UnmapViewOfFile(alias), 0);
            assert_ne!(UnmapViewOfFile(own), 0);
            CloseHandle(section);
        }
    }

    #[test]
    fn native_rows_match_exact_source_and_leave_host_padding_alone() {
        let directory = tempfile::tempdir().unwrap();
        let desc = Desc { dimension: Dimension::Tex2d, width: 2, height: 2, depth: 1,
            mips: 1, element_bytes: 1, block: 1, samples: 1, swizzle: Swizzle::SW_4KB_S };
        let source = [7u8; 4096];
        let mut key = blake3::Hasher::new();
        key.update(pc_texture::CACHE_DOMAIN);
        key.update(&pc_texture::identity(&desc));
        key.update(&source);
        let path = directory.path().join(format!("{}.dds", key.finalize().to_hex()));
        let mut header = [0u8; 148];
        header[..4].copy_from_slice(b"DDS ");
        header[84..88].copy_from_slice(b"DX10");
        for (at, value) in [(4, 124u32), (76, 32), (80, 4), (132, 3), (128, 61),
            (16, 2), (12, 2), (28, 1), (140, 1)] {
            header[at..at + 4].copy_from_slice(&value.to_le_bytes());
        }
        let mut file = File::create(&path).unwrap();
        file.write_all(&header).unwrap();
        file.write_all(&[1, 2, 3, 4]).unwrap();
        drop(file);
        let mut native = Rows::open_at(directory.path(), &desc, &source).unwrap();
        let mut output = [55u8; 6];
        assert!(native.copy(0, 0, &mut output, 4));
        assert_eq!(output, [1, 2, 55, 55, 3, 4]);
        assert!(!native.copy(0, 0, &mut output[..5], 4));
        assert!(!native.copy(1, 0, &mut output, 4));
        assert!(Rows::open_at(directory.path(), &desc, &[8u8; 4096]).is_none());
        assert!(Rows::open_at(directory.path(), &Desc { swizzle: Swizzle::SW_64KB_D, ..desc }, &source).is_none());
        drop(native);
        File::options().write(true).open(path).unwrap().set_len(151).unwrap();
        assert!(Rows::open_at(directory.path(), &desc, &source).is_none());
    }
}

pub(super) fn line(frames: f64) {
    provenance::line(frames);
    let [direct, avoided] = DIRECT.each_ref().map(|n| n.swap(0, Relaxed));
    if direct != 0 {
        tracing::info!("stream-provenanced PC textures: {direct} uploads, {:.2} MiB of tiled snapshots and hashing avoided", avoided as f64 / (1 << 20) as f64);
    }
    let [hits, misses, bytes, ns] = COUNTS.each_ref().map(|n| n.swap(0, Relaxed));
    if hits + misses + bytes > 0 {
        tracing::info!("offline PC texture rows: {hits} hits, {misses} misses, {:.2} MiB copied, {:.2} ms/frame matching and reading",
            bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames));
    }
}
