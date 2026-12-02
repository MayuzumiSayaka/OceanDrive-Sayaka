//! Offline conversion keeps native DXGI formats, including BC blocks and sRGB.
//! DDS is an intermediate package: runtime loading and provenance integration
//! remain separate work. No game payload is written into the source tree.

use std::fs::{File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Write};
use std::path::PathBuf;

use anyhow::{Context, Result};
use victory_formats::{bcpack, pc_texture, texture::{Desc, Dimension, Layout, Swizzle}};
use victory_game::ttpf::{ChunkReader, Store, Texture, decode_zlib};

const MAX_TEXTURE: u64 = 64 << 20;
const MAX_METADATA: usize = 32 << 20;
const CHUNK_BUDGET: usize = 4 << 20;
const MAX_SOURCE_SEGMENTS: usize = (MAX_TEXTURE / 4096) as usize + 2;

fn source_segment(chunk: &victory_game::ttpf::Chunk, decoded: &[u8], from: usize, bytes: usize,
    texture_offset: u64, layout: &Layout, cached: &mut Option<(u64, [u8; 32])>) -> pc_texture::source::Segment {
    let hash = match cached {
        Some((start, hash)) if *start == chunk.virtual_range.start => *hash,
        _ => {
            let mut hash = blake3::Hasher::new();
            hash.update(pc_texture::source::HASH_DOMAIN);
            hash.update(&(decoded.len() as u64).to_le_bytes());
            hash.update(decoded);
            let hash = *hash.finalize().as_bytes();
            *cached = Some((chunk.virtual_range.start, hash));
            hash
        }
    };
    // The reader's chunk budget and converter's texture budget bound all
    // offsets below u32::MAX. One digest is retained, never a second chunk.
    pc_texture::source::Segment { chunk_hash: hash, chunk_bytes: decoded.len() as u32,
        chunk_offset: from as u32, texture_offset: texture_offset as u32, bytes: bytes as u32,
        tiled_bytes: layout.size as u32, identity: pc_texture::identity(&layout.desc), converted_key: [0; 32] }
}

fn format_geometry(format: u32) -> Option<(u32, u32)> {
    pc_texture::geometry(format)
}

fn plan(texture: Texture, span: u64) -> std::result::Result<Layout, &'static str> {
    if !matches!(texture.kind(), 2 | 10) { return Err("unsupported resource kind"); }
    let tile = (texture.words[1] >> 24) & 15;
    let swizzle = match tile {
        0 => Swizzle::SW_64KB_D,
        1..=3 => Swizzle::SW_4KB_S,
        _ => return Err("unsupported tile mode"),
    };
    let (element_bytes, block) = format_geometry(texture.format()).ok_or("unsupported DXGI format")?;
    let depth = ((texture.words[1] >> 10) & 1023) + 1;
    let desc = Desc { dimension: Dimension::Tex2d, width: texture.width(), height: texture.height(),
        depth, mips: texture.declared_mips(), element_bytes, block, samples: 1, swizzle };
    let full = 32 - desc.width.max(desc.height).leading_zeros();
    // This descriptor mode encodes one mip as field=1, rather than field=0.
    let declared = if tile == 1 && texture.declared_mips() == 2 { 1 } else { texture.declared_mips() };
    let layout = Layout::new(&Desc { mips: declared, ..desc }).map_err(|_| "invalid declared layout")?;
    if layout.size == span { return Ok(layout); }
    // A field can undercount. Accept a correction only when the store spacing
    // identifies exactly one complete chain; never substitute a lower mip.
    let mut corrected = None;
    for mips in 1..=full {
        if let Ok(candidate) = Layout::new(&Desc { mips, ..desc }) {
            if candidate.size == span {
                if corrected.is_some() { return Err("ambiguous mip chain"); }
                corrected = Some(candidate);
            }
        }
    }
    corrected.ok_or("texture span does not identify a complete mip chain")
}

fn dds_header(layout: &Layout, format: u32) -> [u8; 148] {
    let mut header = [0u8; 148];
    header[..4].copy_from_slice(b"DDS ");
    let top = &layout.mips[0];
    let row = top.width * layout.desc.element_bytes;
    let compressed = layout.desc.block == 4;
    let flags = 0x1007 | if compressed { 0x80000 } else { 8 }
        | if layout.desc.mips > 1 { 0x20000 } else { 0 };
    let caps = 0x1000 | if layout.desc.mips > 1 { 0x400008 } else { 0 }
        | if layout.desc.depth > 1 { 8 } else { 0 };
    for (at, value) in [(4, 124), (8, flags), (12, layout.desc.height), (16, layout.desc.width),
        (20, if compressed { row * top.height } else { row }), (28, layout.desc.mips),
        (76, 32), (80, 4), (84, u32::from_le_bytes(*b"DX10")), (108, caps),
        (128, format), (132, 3), (140, layout.desc.depth)] {
        header[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }
    header
}

fn write_texture(mut file: impl Write, texture: Texture, layout: &Layout, tiled: &[u8]) -> Result<String> {
    let mut hash = blake3::Hasher::new();
    let header = dds_header(layout, texture.format());
    file.write_all(&header)?;
    hash.update(&header);
    // DDS subresource order is array slice, then largest-to-smallest mip.
    // Only one tightly packed mip is scratch at any time.
    for slice in 0..layout.desc.depth {
        for (mip, geometry) in layout.mips.iter().enumerate() {
            let row = geometry.width as usize * layout.desc.element_bytes as usize;
            let size = row * geometry.height as usize;
            anyhow::ensure!(size as u64 <= MAX_TEXTURE, "linear mip exceeds conversion budget");
            let mut linear = vec![0u8; size];
            layout.detile(tiled, mip as u32, slice, &mut linear, row, size)
                .map_err(|e| anyhow::anyhow!("detile: {e:?}"))?;
            file.write_all(&linear)?;
            hash.update(&linear);
        }
    }
    Ok(hash.finalize().to_hex().to_string())
}

pub fn run(input: PathBuf, output: PathBuf, limit: usize) -> Result<()> {
    victory_core::ensure_outside_repo(&output)?;
    // A new output directory makes interrupted/previous conversions visible and
    // prevents overwriting originals or a known-good converted package.
    anyhow::ensure!(!output.exists(), "output must be a new directory");
    let mut store = Store::open(BufReader::new(File::open(&input)?))?;
    anyhow::ensure!(store.header.index_version == 0x27a, "unsupported texture index version");
    let count = store.header.textures as usize;
    anyhow::ensure!(count <= MAX_METADATA / std::mem::size_of::<Texture>(), "metadata exceeds conversion budget");
    let mut textures = Vec::with_capacity(count);
    store.visit_textures(|texture| { textures.push(texture); Ok(()) })?;
    textures.sort_unstable_by_key(|texture| (texture.virtual_start(), texture.id));
    // Validate the chunk table once before binary searches rely on its ordering.
    store.visit_chunks(|_| Ok(()))?;
    let virtual_end = store.header.virtual_bytes;
    let mut reader = ChunkReader::new(store, CHUNK_BUDGET);
    let tables = bcpack::Tables::builtin()?;
    let source_hash = {
        let mut source = File::open(&input)?;
        let mut scratch = vec![0u8; 1 << 20];
        let mut hash = blake3::Hasher::new();
        loop {
            let n = source.read(&mut scratch)?;
            if n == 0 { break; }
            hash.update(&scratch[..n]);
        }
        hash.finalize()
    };
    std::fs::create_dir_all(&output)?;
    let mut provenance = OpenOptions::new().write(true).create_new(true).open(output.join("source.txt"))?;
    writeln!(provenance, "Ocean Drive texture conversion format 1\nsource_blake3 {source_hash}\nindex_version 0x27a\nchunk_scratch_budget {CHUNK_BUDGET}\ntexture_budget {MAX_TEXTURE}")?;
    let mut manifest = BufWriter::new(OpenOptions::new().write(true).create_new(true).open(output.join("manifest.tsv"))?);
    let mut source_index = BufWriter::new(OpenOptions::new().write(true).create_new(true).open(output.join("source-index.bin"))?);
    source_index.write_all(&pc_texture::source::HEADER)?;
    let mut chunk_hash = None;
    let mut source_segments = 0u64;
    writeln!(manifest, "id\tvirtual_start\td0\td1\td2\td3\tstatus\tdetail")?;
    let (mut converted, mut skipped, mut failed) = (0usize, 0usize, 0usize);
    for (i, &texture) in textures.iter().enumerate().take(if limit == 0 { count } else { limit }) {
        let next = textures.get(i + 1).map_or(virtual_end, |next| next.virtual_start());
        let span = next.saturating_sub(texture.virtual_start());
        let planned = plan(texture, span);
        let (status, detail) = match planned {
            Err(reason) => { skipped += 1; ("unsupported", reason.to_string()) }
            Ok(layout) if layout.size > MAX_TEXTURE => {
                skipped += 1; ("unsupported", "tiled texture exceeds conversion budget".to_string())
            }
            Ok(layout) => {
                let mut tiled = vec![0u8; layout.size as usize];
                let mut segments = Vec::new();
                let result = reader.read_observed(texture.virtual_start(), &mut tiled, |codec, packed, decoded| {
                    if codec == 0x20 { return decode_zlib(packed, decoded); }
                    let bc = match codec { 4 => 1, 12 => 3, 16 => 4, 20 => 5, 24 => 6, 28 => 7,
                        _ => return Err(io::Error::new(io::ErrorKind::Unsupported, "unknown chunk codec")) };
                    bcpack::decode(bc, packed, decoded, &tables).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
                }, |chunk, decoded, from, bytes, texture_offset| {
                    if segments.len() == MAX_SOURCE_SEGMENTS {
                        return Err(io::Error::new(io::ErrorKind::InvalidData, "source segments exceed conversion budget"));
                    }
                    segments.push(source_segment(chunk, decoded, from, bytes, texture_offset, &layout, &mut chunk_hash));
                    Ok(())
                });
                match result {
                    Err(error) => { failed += 1; ("error", error.to_string()) }
                    Ok(()) => {
                        let mut key = blake3::Hasher::new();
                        key.update(pc_texture::CACHE_DOMAIN);
                        key.update(&pc_texture::identity(&layout.desc));
                        key.update(&tiled);
                        let converted_key = key.finalize();
                        let filename = format!("{}.dds", converted_key.to_hex());
                        let hash = match OpenOptions::new().write(true).create_new(true).open(output.join(&filename)) {
                            Ok(file) => {
                                let mut file = BufWriter::new(file);
                                let hash = write_texture(&mut file, texture, &layout, &tiled).context("write converted texture")?;
                                file.flush()?;
                                hash
                            }
                            // This new output directory is owned by this conversion;
                            // identical snapshots share one file even across asset IDs.
                            Err(e) if e.kind() == io::ErrorKind::AlreadyExists =>
                                write_texture(io::sink(), texture, &layout, &tiled)?,
                            Err(e) => return Err(e.into()),
                        };
                        for segment in &mut segments {
                            segment.converted_key = *converted_key.as_bytes();
                            source_index.write_all(&segment.encode())?;
                        }
                        source_segments += segments.len() as u64;
                        converted += 1;
                        ("converted", format!("{filename} blake3={hash} mips={}", layout.desc.mips))
                    }
                }
            }
        };
        writeln!(manifest, "{:016x}\t{}\t{}\t{}\t{}\t{}\t{status}\t{detail}",
            texture.id, texture.virtual_start(), texture.words[0], texture.words[1], texture.words[2], texture.words[3])?;
    }
    manifest.flush()?;
    println!("Converted {converted}, unsupported {skipped}, decode errors {failed}. Output: {}", output.display());
    println!("PC rows can bypass detiling with VICTORY_PC_TEXTURES pointing to this directory; original backing is still retained.");
    manifest.flush()?;
    source_index.flush()?;
    anyhow::ensure!(failed == 0, "some chunks failed to decode; see manifest.tsv");
    writeln!(provenance, "source_segments {source_segments}\ncomplete converted={converted} unsupported={skipped}")?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stream_provenance_hashes_the_complete_chunk_and_preserves_partial_asset_offsets() {
        let layout = Layout::new(&Desc { dimension: Dimension::Tex2d, width: 64, height: 64, depth: 1,
            mips: 1, element_bytes: 1, block: 1, samples: 1, swizzle: Swizzle::LINEAR }).unwrap();
        let chunk = victory_game::ttpf::Chunk { stored: 512..768, virtual_range: 4096..12288, codec: 0x20 };
        let decoded = vec![73; 8192];
        let mut cached = None;
        let first = source_segment(&chunk, &decoded, 512, 1024, 0, &layout, &mut cached);
        let second = source_segment(&chunk, &decoded, 4096, 1024, 1024, &layout, &mut cached);
        let mut expected = blake3::Hasher::new();
        expected.update(pc_texture::source::HASH_DOMAIN);
        expected.update(&8192u64.to_le_bytes());
        expected.update(&decoded);
        assert_eq!(first.chunk_hash, *expected.finalize().as_bytes());
        assert_eq!(first.chunk_hash, second.chunk_hash);
        assert_eq!((second.chunk_offset, second.texture_offset, second.bytes), (4096, 1024, 1024));
        assert_eq!(first.identity, pc_texture::identity(&layout.desc));
        assert!(pc_texture::source::Segment::decode(&first.encode()).is_some());
        let mut changed = decoded;
        changed[0] ^= 1; // Outside the texture portion: source identity still changes.
        let replaced = source_segment(&chunk, &changed, 512, 1024, 0, &layout, &mut None);
        assert_ne!(first.chunk_hash, replaced.chunk_hash);
    }

    #[test]
    fn dds_retains_native_blocks_srgb_and_every_mip() {
        let texture = Texture { id: 1, words: [63 | 31 << 14 | 3 << 28, 99 << 3 | 2 << 20, 0, 0] };
        let layout = Layout::new(&Desc { dimension: Dimension::Tex2d, width: 64, height: 32, depth: 1,
            mips: 4, element_bytes: 16, block: 4, samples: 1, swizzle: Swizzle::SW_64KB_D }).unwrap();
        let mut tiled = vec![0u8; layout.size as usize];
        let mut expected = Vec::new();
        for (mip, geometry) in layout.mips.iter().enumerate() {
            let row = geometry.width as usize * 16;
            let linear: Vec<u8> = (0..row * geometry.height as usize).map(|i| (i + mip * 47) as u8).collect();
            layout.tile(&mut tiled, mip as u32, 0, &linear, row, linear.len()).unwrap();
            expected.extend_from_slice(&linear);
        }
        let mut dds = Vec::new();
        write_texture(&mut dds, texture, &layout, &tiled).unwrap();
        let parsed = pc_texture::Dds::parse(dds[..148].try_into().unwrap(), &layout.desc, dds.len() as u64).unwrap();
        assert_eq!(parsed.part(0, 0).unwrap().row_bytes, 256);
        assert_eq!(&dds[..4], b"DDS ");
        assert_eq!(u32::from_le_bytes(dds[128..132].try_into().unwrap()), 99);
        assert_eq!(&dds[148..], expected);
        assert_eq!(plan(texture, layout.size).unwrap(), layout);
        assert!(plan(texture, layout.size + 1).is_err());
    }
}
