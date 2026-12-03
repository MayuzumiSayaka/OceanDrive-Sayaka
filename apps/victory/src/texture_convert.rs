//! Offline conversion keeps native DXGI formats, including BC blocks and sRGB.
//! The package stores linear DDS payloads and exact CPU reconstruction data
//! outside the source tree.

use std::fs::{File, OpenOptions};
use std::io::{self, BufReader, BufWriter, Read, Seek, Write};
use std::ops::Range;
use std::path::PathBuf;

use anyhow::{Context, Result};
use victory_formats::{bcpack, pc_texture, texture::{Desc, Dimension, Layout, Swizzle}};
use victory_game::ttpf::{ChunkReader, Store, Texture, decode_zlib};

mod index;
pub(crate) mod merge;
use index::IndexSpool;

const MAX_TEXTURE: u64 = 64 << 20;
const MAX_METADATA: usize = 32 << 20;
const CHUNK_BUDGET: usize = 8 << 20;
const MAX_SOURCE_SEGMENTS: usize = (MAX_TEXTURE / 4096) as usize + 2;
const DISK_RESERVE: u64 = 8 << 30;
const DISK_CHECK_INTERVAL: u64 = 64 << 20;

#[derive(Default)]
struct OutputSpace {
    before_next_check: u64,
}

impl OutputSpace {
    fn admit(&mut self, output: &std::path::Path, bytes: u64) -> Result<()> {
        if bytes > self.before_next_check {
            let free = victory_hle::modules::storage::disk_free(output);
            anyhow::ensure!(free.saturating_sub(DISK_RESERVE) >= bytes,
                "texture conversion stopped before exceeding the 8 GiB free-space reserve at {}", output.display());
            self.before_next_check = (free - DISK_RESERVE).min(DISK_CHECK_INTERVAL.max(bytes));
        }
        self.before_next_check -= bytes;
        Ok(())
    }
}

fn chunk_codec(codec: u8) -> Option<u8> {
    Some(match codec { 0x20 => 1, 4 => 2, 12 => 6, 16 => 8, 20 => 10, 24 => 12, 28 => 14, _ => return None })
}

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
    let shape = texture.dimension();
    let mode = texture.mode();
    let cube = shape == 2;
    let volume = shape == 3;
    let swizzle = match (shape, mode) {
        (1, 0 | 1) => Swizzle::SW_64KB_D,
        (1, 2..=7) => Swizzle::SW_4KB_S,
        (3, 2) if texture.declared_mips() == 1 && matches!(texture.format(), 10 | 54) => Swizzle::SW_4KB_S,
        (2, 18..=24) if mode == 18 + 2 * texture.non_tail() => Swizzle::SW_4KB_S,
        _ => return Err("unsupported resource dimension or tile mode"),
    };
    let (element_bytes, block) = format_geometry(texture.format()).ok_or("unsupported DXGI format")?;
    let depth = texture.depth();
    if cube && (depth != 6 || texture.width() != texture.height()) {
        return Err("unsupported cube face layout");
    }
    // The internal DDS stores the six physical faces in array order. The
    // title's resource view supplies cube sampling semantics on Windows.
    let dimension = if volume { Dimension::Tex3d } else { Dimension::Tex2d };
    let desc = Desc { dimension, width: texture.width(), height: texture.height(),
        depth, mips: texture.declared_mips(), element_bytes, block, samples: 1, swizzle };
    if desc.mips == 0 || desc.mips > 32 - desc.width.max(desc.height).leading_zeros() {
        return Err("declared mip count exceeds the texture dimensions");
    }
    let layout = Layout::new(&desc).map_err(|_| "invalid declared texture layout")?;
    let stored = if cube && texture.non_tail() != 0 && layout.size >= 36 * 4096 {
        layout.size.next_multiple_of(65536)
    } else { layout.size };
    if stored != span { return Err("texture span differs from its declared mip layout"); }
    let bytes_per_slice = layout.mips.iter().map(|mip| {
        u64::from(mip.width) * u64::from(mip.height) * u64::from(desc.element_bytes)
    }).sum::<u64>();
    let bytes = bytes_per_slice * u64::from(desc.depth) + 148;
    pc_texture::Dds::parse(&dds_header(&layout, texture.format()), &desc, bytes)
        .ok_or("declared mip layout is not representable as DDS")?;
    Ok(layout)
}

fn is_mip_major(texture: Texture) -> bool {
    texture.dimension() == 1 && texture.mode() == 1 && texture.depth() > 1
}

/// Archive order is one block of slices for the packed tail, followed by
/// one block of slices for each standalone mip from the smallest upward.
/// The runtime's equivalent D3D layout stores each slice's chain together.
fn mip_major_runs(layout: &Layout) -> Result<Vec<Range<usize>>> {
    let slices = layout.desc.depth as usize;
    let stride = layout.slice_size as usize;
    let mut runs: Vec<Range<usize>> = Vec::new();
    let mut push_group = |region: Range<u64>| {
        for slice in 0..slices {
            let from = slice * stride + region.start as usize;
            let to = slice * stride + region.end as usize;
            if let Some(last) = runs.last_mut() && last.end == from {
                last.end = to;
            } else {
                runs.push(from..to);
            }
        }
    };
    if layout.first_tail_mip < layout.desc.mips {
        push_group(0..layout.alignment);
    }
    for mip in (0..layout.first_tail_mip).rev() {
        let range = layout.subresource_span(mip, 0)
            .map_err(|error| anyhow::anyhow!("invalid mip-major array region: {error:?}"))?;
        push_group(range);
    }
    anyhow::ensure!(runs.iter().map(|r| r.len() as u64).sum::<u64>() == layout.size,
        "array regions do not cover the archive extent");
    Ok(runs)
}

/// The last chunk of a streamed cube holds the complete six-face snapshot.
/// Read the actual chunk boundaries instead of inferring them from face size.
fn cube_snapshot<R: Read + Seek>(
    reader: &mut ChunkReader<R>, texture: Texture, limit: u64,
) -> std::result::Result<std::ops::Range<u64>, &'static str> {
    let mut offset = texture.virtual_start();
    for n in 0..=texture.non_tail() {
        let chunk = reader.chunk_at(offset).map_err(|_| "missing cube snapshot chunk")?;
        if chunk.virtual_range.start != offset || chunk.virtual_range.end > limit {
            return Err("cube snapshot does not have its own archive chunk");
        }
        if n == texture.non_tail() {
            let padding = u64::from(texture.words[3] >> 21) * 4096;
            if limit - chunk.virtual_range.end != padding {
                return Err("cube snapshot padding disagrees with the texture extent");
            }
            return Ok(chunk.virtual_range);
        }
        offset = chunk.virtual_range.end;
    }
    unreachable!("the snapshot sequence includes its initial chunk")
}

fn dds_header(layout: &Layout, format: u32) -> [u8; 148] {
    let mut header = [0u8; 148];
    header[..4].copy_from_slice(b"DDS ");
    let top = &layout.mips[0];
    let row = top.width * layout.desc.element_bytes;
    let compressed = layout.desc.block == 4;
    let volume = layout.desc.dimension == Dimension::Tex3d;
    let flags = 0x1007 | if compressed { 0x80000 } else { 8 }
        | if layout.desc.mips > 1 { 0x20000 } else { 0 } | if volume { 0x800000 } else { 0 };
    let caps = 0x1000 | if layout.desc.mips > 1 { 0x400008 } else { 0 }
        | if layout.desc.depth > 1 || volume { 8 } else { 0 };
    for (at, value) in [(4, 124), (8, flags), (12, layout.desc.height), (16, layout.desc.width),
        (20, if compressed { row * top.height } else { row }), (24, if volume { layout.desc.depth } else { 0 }),
        (28, layout.desc.mips), (76, 32), (80, 4), (84, u32::from_le_bytes(*b"DX10")), (108, caps),
        (112, if volume { 0x200000 } else { 0 }), (128, format), (132, if volume { 4 } else { 3 }),
        (140, if volume { 1 } else { layout.desc.depth })] {
        header[at..at + 4].copy_from_slice(&value.to_le_bytes());
    }
    header
}

fn write_texture(mut file: impl Write, texture: Texture, layout: &Layout, tiled: &[u8]) -> Result<String> {
    let mut hash = blake3::Hasher::new();
    let header = dds_header(layout, texture.format());
    file.write_all(&header)?;
    hash.update(&header);
    // DDS array order is slice then mip. The single volume mip holds all
    // its depth slices in row order.
    // Only one tightly packed mip is scratch at any time.
    let slices = if layout.desc.dimension == Dimension::Tex3d { 1 } else { layout.desc.depth };
    for slice in 0..slices {
        for (mip, geometry) in layout.mips.iter().enumerate() {
            let row = geometry.width as usize * layout.desc.element_bytes as usize;
            let depth_pitch = row * geometry.height as usize;
            let size = depth_pitch * geometry.depth as usize;
            anyhow::ensure!(size as u64 <= MAX_TEXTURE, "linear mip exceeds conversion budget");
            let mut linear = vec![0u8; size];
            layout.detile(tiled, mip as u32, slice, &mut linear, row, depth_pitch)
                .map_err(|e| anyhow::anyhow!("detile: {e:?}"))?;
            file.write_all(&linear)?;
            hash.update(&linear);
        }
    }
    Ok(hash.finalize().to_hex().to_string())
}

fn hash_file(path: &std::path::Path) -> io::Result<blake3::Hash> {
    let mut file = File::open(path)?;
    let mut scratch = vec![0u8; 1 << 20];
    let mut hash = blake3::Hasher::new();
    loop {
        let n = file.read(&mut scratch)?;
        if n == 0 { return Ok(hash.finalize()); }
        hash.update(&scratch[..n]);
    }
}

fn verify_texture(
    dds: &std::path::Path, sidecar: &std::path::Path, key: &[u8; 32], format: u32, layout: &Layout, tiled: &[u8],
) -> Result<()> {
    let mut file = BufReader::new(File::open(dds)?);
    let bytes = file.get_ref().metadata()?.len();
    let mut header = [0; 148];
    file.read_exact(&mut header)?;
    let native = pc_texture::Dds::parse(&header, &layout.desc, bytes)
        .filter(|native| native.format == format).context("invalid native DDS geometry")?;
    let element = layout.desc.element_bytes as usize;
    let mut row = Vec::new();
    for slice in 0..layout.desc.depth {
        for (mip, geometry) in layout.mips.iter().enumerate() {
            let (width, height) = (geometry.width, geometry.height);
            let mip = mip as u32;
            let part = native.part(mip, slice).context("missing native subresource")?;
            anyhow::ensure!(part.row_bytes == width as usize * element && part.rows == height as usize,
                "native row geometry differs at slice {slice}, mip {mip}");
            row.resize(part.row_bytes, 0);
            for y in 0..height {
                file.read_exact(&mut row)?;
                for (x, actual) in row.chunks_exact(element).enumerate() {
                    // Verify element addresses independently of the exporter's
                    // optimized detiling loop, including packed BC blocks.
                    let at = layout.offset(mip, x as u32, y, slice)
                        .map_err(|error| anyhow::anyhow!("verify source address: {error:?}"))? as usize;
                    anyhow::ensure!(tiled.get(at..at + element) == Some(actual),
                        "native bytes differ at slice {slice}, mip {mip}, element ({x}, {y})");
                }
            }
        }
    }
    let mut restored = pc_texture::restore::Reader::open(layout.clone(), key,
        BufReader::new(File::open(dds)?), BufReader::new(File::open(sidecar)?))?;
    anyhow::ensure!(restored.format() == format, "CPU reconstruction format differs");
    const WINDOW: usize = 1 << 20;
    let mut scratch = vec![0; tiled.len().min(WINDOW)];
    for (index, expected) in tiled.chunks(WINDOW).enumerate() {
        let offset = index * WINDOW;
        let actual = &mut scratch[..expected.len()];
        restored.restore_range(offset as u64, actual)?;
        anyhow::ensure!(&*actual == expected, "CPU bytes differ in the range at {offset:#x}");
    }
    Ok(())
}

pub fn run(input: PathBuf, output: PathBuf, limit: usize, verify: bool) -> Result<()> {
    victory_core::ensure_outside_repo(&output)?;
    // A new output directory makes interrupted/previous conversions visible and
    // prevents overwriting originals or a known-good converted package.
    anyhow::ensure!(!output.exists(), "output must be a new directory");
    let multi = input.is_dir();
    let inputs = crate::assets::texture_store_paths([input.clone()])?;
    let tables = bcpack::Tables::builtin()?;
    std::fs::create_dir_all(&output)?;
    let create = |name| OpenOptions::new().write(true).create_new(true).open(output.join(name)).map(BufWriter::new);
    let mut provenance = create("source.txt")?;
    writeln!(provenance, "Ocean Drive texture conversion format 3\nindex_version 0x27a\nchunk_scratch_budget {CHUNK_BUDGET}\ntexture_budget {MAX_TEXTURE}\ncpu_sidecar_format 1")?;
    let mut stores = multi.then(|| create("stores.tsv")).transpose()?;
    if let Some(stores) = &mut stores {
        writeln!(stores, "store\tpath\tblake3")?;
        writeln!(provenance, "stores {} stores.tsv", inputs.len())?;
    }
    let mut package = Package {
        output: &output,
        manifest: create("manifest.tsv")?,
        source_index: IndexSpool::new(&output, ".source-index-build", false)?,
        packed_index: IndexSpool::new(&output, ".packed-index-build", true)?,
        space: OutputSpace::default(),
        counts: Counts::default(),
        verify,
    };
    if multi { write!(package.manifest, "store\t")?; }
    writeln!(package.manifest, "id\tvirtual_start\td0\td1\td2\td3\tstatus\tdetail")?;
    for (number, path) in inputs.iter().enumerate() {
        let hash = hash_file(path).with_context(|| format!("hash texture store {}", path.display()))?;
        if let Some(stores) = &mut stores {
            let relative = path.strip_prefix(&input)?.to_string_lossy();
            let relative = relative.replace('\\', "/").replace('\t', "\\t").replace('\n', "\\n").replace('\r', "\\r");
            writeln!(stores, "{number}\t{relative}\t{hash}")?;
        } else {
            writeln!(provenance, "source_blake3 {hash}")?;
        }
        convert_store(path, limit, multi.then_some(number), &tables, &mut package)
            .with_context(|| format!("convert texture store {}", path.display()))?;
        if multi {
            println!("Store {}/{}: {} converted, {} unsupported, {} decode errors so far",
                number + 1, inputs.len(), package.counts.converted, package.counts.skipped, package.counts.failed);
        }
    }
    package.manifest.flush()?;
    if let Some(stores) = &mut stores { stores.flush()?; }
    let Counts { converted, skipped, failed } = package.counts;
    println!("Converted {converted}, unsupported {skipped}, decode errors {failed}. Output: {}", output.display());
    anyhow::ensure!(failed == 0, "some chunks failed to decode; see manifest.tsv");
    let mut final_space = OutputSpace::default();
    final_space.admit(&output, package.source_index.output_bound())?;
    let source_segments = package.source_index.finish(&output.join("source-index.bin"))?;
    final_space.admit(&output, package.packed_index.output_bound())?;
    let packed_records = package.packed_index.finish(&output.join("packed-index.bin"))?;
    if verify {
        #[cfg(windows)]
        {
            let counts = victory_hle::verify_texture_package_indexes(&output).context("admit the finished texture indexes")?;
            anyhow::ensure!(counts == (source_segments, packed_records), "texture index record count differs after opening");
        }
        writeln!(provenance, "verified_textures {converted}")?;
    }
    writeln!(provenance, "source_segments {source_segments}\nomitted_source_recipes 0\npacked_records {packed_records}\ncomplete converted={converted} unsupported={skipped}")?;
    provenance.flush()?;
    println!("PC rows can bypass detiling with VICTORY_PC_TEXTURES pointing to this directory; original backing is still retained.");
    Ok(())
}

#[derive(Default)]
struct Counts {
    converted: usize,
    skipped: usize,
    failed: usize,
}

struct Package<'a> {
    output: &'a std::path::Path,
    manifest: BufWriter<File>,
    source_index: IndexSpool,
    packed_index: IndexSpool,
    space: OutputSpace,
    counts: Counts,
    verify: bool,
}

fn convert_store(
    input: &std::path::Path, limit: usize, number: Option<usize>, tables: &bcpack::Tables, package: &mut Package<'_>,
) -> Result<()> {
    let mut store = Store::open(BufReader::new(File::open(input)?))?;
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
    let Package { output, manifest, source_index, packed_index, space, counts, verify } = package;
    let packed_hash = std::cell::Cell::new(None);
    let mut chunk_hash = None;
    let mut next_distinct = 0;
    for (i, &texture) in textures.iter().enumerate().take(if limit == 0 { count } else { limit }) {
        if next_distinct <= i {
            next_distinct = i + 1;
            while textures.get(next_distinct).is_some_and(|next| next.virtual_start() == texture.virtual_start()) {
                next_distinct += 1;
            }
        }
        let next = textures.get(next_distinct).map_or(virtual_end, |next| next.virtual_start());
        let range = if texture.dimension() == 2 && texture.non_tail() > 0 {
            cube_snapshot(&mut reader, texture, next)
        } else {
            Ok(texture.virtual_start()..next)
        };
        let planned = range.and_then(|range| plan(texture, range.end.saturating_sub(range.start)).map(|layout| (range.start, layout)));
        let (status, detail) = match planned {
            Err(reason) => { counts.skipped += 1; ("unsupported", reason.to_string()) }
            Ok((_, layout)) if layout.size > MAX_TEXTURE => {
                counts.skipped += 1; ("unsupported", "tiled texture exceeds conversion budget".to_string())
            }
            Ok((source_at, layout)) => {
                let mut tiled = vec![0u8; layout.size as usize];
                let mut segments = Vec::new();
                let mut packed_segments = Vec::new();
                let mip_major = is_mip_major(texture);
                let reordered = mip_major.then(|| mip_major_runs(&layout)).transpose()?;
                let contiguous = reordered.is_none().then_some(0..layout.size as usize);
                let runs = contiguous.into_iter().chain(reordered.into_iter().flatten());
                let mut archive_at = source_at;
                let decode = |codec, packed: &[u8], decoded: &mut [u8]| {
                    let codec = chunk_codec(codec)
                        .ok_or_else(|| io::Error::new(io::ErrorKind::Unsupported, "unknown chunk codec"))?;
                    if codec == 1 { return decode_zlib(packed, decoded); }
                    bcpack::decode(codec >> 1, packed, decoded, tables).map_err(|e| io::Error::new(io::ErrorKind::InvalidData, e))
                };
                let observe_packed = |chunk: &victory_game::ttpf::Chunk, packed: &[u8]| {
                    packed_hash.set(chunk_codec(chunk.codec).map(|codec| {
                        let mut hash = blake3::Hasher::new();
                        hash.update(pc_texture::source::PACKED_HASH_DOMAIN);
                        hash.update(&[codec]);
                        hash.update(&(chunk.virtual_range.end - chunk.virtual_range.start).to_le_bytes());
                        hash.update(packed);
                        let shape = pc_texture::source::PackedShape { encoded: packed.len() as u32, codec };
                        (chunk.virtual_range.start, *hash.finalize().as_bytes(), shape)
                    }));
                };
                let result = runs.into_iter().try_for_each(|run| {
                    let destination = run.start as u64;
                    let count = run.len() as u64;
                    reader.read_observed_with_packed(archive_at, &mut tiled[run], &decode, &observe_packed,
                        |chunk, decoded, from, bytes, texture_offset| {
                            if segments.len() == MAX_SOURCE_SEGMENTS {
                                return Err(io::Error::new(io::ErrorKind::InvalidData, "source segments exceed conversion budget"));
                            }
                            let mut segment = source_segment(chunk, decoded, from, bytes, destination + texture_offset, &layout, &mut chunk_hash);
                            segment.identity = pc_texture::source::format_identity(segment.identity, texture.format());
                            if chunk.codec != 0
                                && let Some((start, hash, shape)) = packed_hash.get()
                                && start == chunk.virtual_range.start
                            {
                                packed_segments.push((pc_texture::source::Segment { chunk_hash: hash, ..segment.clone() }, shape));
                            }
                            segments.push(segment);
                            Ok(())
                        })?;
                    archive_at += count;
                    Ok::<(), io::Error>(())
                });
                match result {
                    Err(error) if error.kind() == io::ErrorKind::Unsupported => {
                        counts.skipped += 1;
                        ("unsupported", error.to_string())
                    }
                    Err(error) => { counts.failed += 1; ("error", error.to_string()) }
                    Ok(()) => {
                        // DDS texels and saved padding partition the tiled
                        // bytes. Leave room for two file tails, the padding
                        // directory and both index streams.
                        let index_bytes = segments.len() * pc_texture::source::RECORD_BYTES
                            + packed_segments.len() * pc_texture::source::PACKED_SHAPED_BYTES;
                        let output_bound = layout.size + layout.size.div_ceil(4096) * 16
                            + (128 << 10) + index_bytes as u64;
                        space.admit(output, output_bound)?;
                        let mut key = blake3::Hasher::new();
                        key.update(pc_texture::CACHE_DOMAIN);
                        key.update(&pc_texture::identity(&layout.desc));
                        key.update(&tiled);
                        let source_key = key.finalize();
                        let converted_key = blake3::Hasher::new().update(pc_texture::FORMAT_CACHE_DOMAIN)
                            .update(source_key.as_bytes()).update(&texture.format().to_le_bytes()).finalize();
                        let filename = format!("{}.dds", converted_key.to_hex());
                        let dds_path = output.join(&filename);
                        let hash = match OpenOptions::new().write(true).create_new(true).open(&dds_path) {
                            Ok(file) => {
                                let mut file = BufWriter::new(file);
                                let hash = write_texture(&mut file, texture, &layout, &tiled).context("write converted texture")?;
                                file.flush()?;
                                hash
                            }
                            // This new output directory is owned by this conversion;
                            // identical snapshots share one file even across asset IDs.
                            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => hash_file(&dds_path)?.to_hex().to_string(),
                            Err(e) => return Err(e.into()),
                        };
                        let cpu_filename = format!("{}.cpu", converted_key.to_hex());
                        let cpu_path = output.join(&cpu_filename);
                        let cpu_bytes = match OpenOptions::new().write(true).create_new(true).open(&cpu_path) {
                            Ok(file) => {
                                let mut file = BufWriter::new(file);
                                let bytes = pc_texture::restore::write(&mut file, &layout, converted_key.as_bytes(), &tiled)
                                    .context("write CPU reconstruction padding")?;
                                file.flush()?;
                                bytes
                            }
                            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => std::fs::metadata(&cpu_path)?.len(),
                            Err(e) => return Err(e.into()),
                        };
                        if *verify {
                            verify_texture(&dds_path, &cpu_path, converted_key.as_bytes(), texture.format(), &layout, &tiled)
                                .with_context(|| format!("verify texture {:016x}", texture.id))?;
                        }
                        for segment in &mut segments {
                            segment.converted_key = *converted_key.as_bytes();
                            source_index.push(segment, None)?;
                        }
                        for (segment, shape) in &mut packed_segments {
                            segment.converted_key = *converted_key.as_bytes();
                            packed_index.push(segment, Some(*shape))?;
                        }
                        counts.converted += 1;
                        let archive_order = if is_mip_major(texture) { "mip-major" } else { "contiguous" };
                        ("converted", format!("{filename} blake3={hash} dxgi={} mips={} cpu={cpu_filename} cpu_bytes={cpu_bytes} archive_order={archive_order}", texture.format(), layout.desc.mips))
                    }
                }
            }
        };
        if let Some(number) = number { write!(manifest, "{number}\t")?; }
        writeln!(manifest, "{:016x}\t{}\t{}\t{}\t{}\t{}\t{status}\t{detail}",
            texture.id, texture.virtual_start(), texture.words[0], texture.words[1], texture.words[2], texture.words[3])?;
    }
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
        let texture = Texture { id: 1, words: [63 | 31 << 14 | 4 << 28, 99 << 3 | 2 << 20, 0, 0] };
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
        let mut padding = Vec::new();
        pc_texture::restore::write(&mut padding, &layout, &[7; 32], &tiled).unwrap();
        let mut restored = vec![0x99; tiled.len()];
        pc_texture::restore::restore(&layout, &[7; 32], std::io::Cursor::new(&dds),
            std::io::Cursor::new(&padding), &mut restored).unwrap();
        assert_eq!(restored, tiled, "converter output must retain exact CPU reconstruction");
        assert_eq!(plan(texture, layout.size).unwrap(), layout);
        assert!(plan(texture, layout.size + 1).is_err());
    }
}
