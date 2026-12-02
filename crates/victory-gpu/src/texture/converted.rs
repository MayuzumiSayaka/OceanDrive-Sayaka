//! Opt-in native rows from the offline converter. Matching still requires the
//! Xbox snapshot; removing that backing needs source/CPU provenance integration.

use std::fs::File;
use std::io::{BufReader, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use victory_formats::{pc_texture::{self, Dds}, texture::Desc};

static COUNTS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

pub(super) struct Rows {
    file: BufReader<File>,
    dds: Dds,
}

impl Rows {
    pub(super) fn open(desc: &Desc, tiled: &[u8]) -> Option<Self> {
        static ROOT: OnceLock<Option<PathBuf>> = OnceLock::new();
        let root = ROOT.get_or_init(|| std::env::var_os("VICTORY_PC_TEXTURES").filter(|s| !s.is_empty()).map(|path| {
            let path = PathBuf::from(path);
            tracing::info!(?path, "offline PC texture rows enabled; original backing is still retained");
            path
        })).as_ref()?;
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
            let mut file = File::open(root.join(format!("{}.dds", key.finalize().to_hex()))).ok()?;
            let mut header = [0u8; 148];
            file.read_exact(&mut header).ok()?;
            let dds = Dds::parse(&header, desc, file.metadata().ok()?.len())?;
            Some(Self { file: BufReader::with_capacity(64 << 10, file), dds })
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
    let [hits, misses, bytes, ns] = COUNTS.each_ref().map(|n| n.swap(0, Relaxed));
    if hits + misses > 0 {
        tracing::info!("offline PC texture rows: {hits} hits, {misses} misses, {:.2} MiB copied, {:.2} ms/frame matching and reading",
            bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames));
    }
}
