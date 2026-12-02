//! Bounded metadata linking completed stream writes to converted DDS assets.
//! No decoded payload or title allocation is retained by this module.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, BufReader, Read};
use std::sync::{Arc, Mutex, OnceLock};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use victory_formats::{pc_texture::{self, source::Segment}, texture::Desc};

const PAGE: usize = 65536;
const MAX_INDEX: u64 = 32 << 20;
const MAX_TEXTURE: usize = 64 << 20;
const MAX_CHUNK: usize = 4 << 20;
const MAX_MATCHES: usize = 4096;
const MAX_ASSETS: usize = 4096;
const MAX_RANGES: usize = 32768;
const MAX_PAGE_REFS: usize = 32768;

struct Index { segments: Vec<Segment>, sizes: Vec<u32> }

fn invalid() -> io::Error { io::Error::new(io::ErrorKind::InvalidData, "invalid PC texture source index") }

impl Index {
    fn read(mut input: impl Read, bytes: u64) -> io::Result<Self> {
        if bytes < 16 || bytes > MAX_INDEX || (bytes - 16) % 128 != 0 { return Err(invalid()); }
        let mut header = [0u8; 16];
        input.read_exact(&mut header)?;
        if header != pc_texture::source::HEADER { return Err(invalid()); }
        let mut segments = Vec::with_capacity((bytes as usize - 16) / 128);
        let mut group: Option<([u8; 32], [u8; 44], u32, u32)> = None;
        for _ in 0..(bytes - 16) / 128 {
            let mut record = [0u8; 128];
            input.read_exact(&mut record)?;
            let segment = Segment::decode(&record).ok_or_else(invalid)?;
            if segment.chunk_bytes as usize > MAX_CHUNK || segment.tiled_bytes as usize > MAX_TEXTURE {
                return Err(invalid());
            }
            let (key, identity, total, next) = group.unwrap_or((segment.converted_key, segment.identity, segment.tiled_bytes, 0));
            if (key, identity, total, next) != (segment.converted_key, segment.identity, segment.tiled_bytes, segment.texture_offset) {
                return Err(invalid());
            }
            let next = next + segment.bytes;
            group = (next != total).then_some((key, identity, total, next));
            segments.push(segment);
        }
        let mut tail = [0];
        if group.is_some() || input.read(&mut tail)? != 0 { return Err(invalid()); }
        let mut sizes: Vec<_> = segments.iter().map(|s| s.chunk_bytes).collect();
        sizes.sort_unstable();
        sizes.dedup();
        sizes.shrink_to_fit();
        segments.sort_unstable_by_key(|s| (s.chunk_hash, s.chunk_bytes));
        Ok(Self { segments, sizes })
    }

    fn matching(&self, data: &[u8]) -> &[Segment] {
        let mut hash = blake3::Hasher::new();
        hash.update(pc_texture::source::HASH_DOMAIN);
        hash.update(&(data.len() as u64).to_le_bytes());
        hash.update(data);
        let key = (*hash.finalize().as_bytes(), data.len() as u32);
        let first = self.segments.partition_point(|s| (s.chunk_hash, s.chunk_bytes) < key);
        let last = self.segments.partition_point(|s| (s.chunk_hash, s.chunk_bytes) <= key);
        if last - first > MAX_MATCHES { return &[]; }
        &self.segments[first..last]
    }
}

fn index() -> Option<&'static Index> {
    static INDEX: OnceLock<Option<Index>> = OnceLock::new();
    INDEX.get_or_init(|| {
        let root = super::root()?;
        let complete = std::fs::File::open(root.join("source.txt")).ok()?;
        if complete.metadata().ok()?.len() > 65536 { return None; }
        let mut text = String::new();
        complete.take(65537).read_to_string(&mut text).ok()?;
        if !text.lines().any(|line| line.starts_with("complete converted=")) { return None; }
        let result = (|| {
            let file = std::fs::File::open(root.join("source-index.bin"))?;
            let bytes = file.metadata()?.len();
            Index::read(BufReader::with_capacity(65536, file), bytes)
        })();
        match result {
            Ok(index) => { tracing::info!(records = index.segments.len(), "converted texture source index loaded"); Some(index) }
            Err(error) => { tracing::warn!(%error, "converted source index unavailable; using texture snapshot path"); None }
        }
    }).as_ref()
}

/// Parse/sort immutable package metadata before title execution, rather than
/// making the first streaming worker do that work during gameplay.
pub fn prepare_converted_textures() { let _ = index(); }

type Key = (usize, [u8; 44], u32, [u8; 32]);
struct Asset { ranges: Vec<(u32, u32)>, pages: Vec<usize>, used: u64, valid: Option<Arc<AtomicBool>> }

impl Drop for Asset {
    fn drop(&mut self) {
        if let Some(valid) = &self.valid { valid.store(false, Ordering::Release); }
    }
}

#[derive(Default)]
struct Sources {
    assets: BTreeMap<Key, Asset>,
    pages: BTreeMap<usize, Vec<Key>>,
    ranges: usize,
    refs: usize,
    clock: u64,
}

fn add(ranges: &mut Vec<(u32, u32)>, mut from: u32, mut to: u32) {
    let first = ranges.partition_point(|&(_, end)| end < from);
    let mut last = first;
    while last < ranges.len() && ranges[last].0 <= to {
        from = from.min(ranges[last].0);
        to = to.max(ranges[last].1);
        last += 1;
    }
    ranges.splice(first..last, [(from, to)]);
    trim_capacity(ranges);
}

fn trim_capacity<T>(values: &mut Vec<T>) {
    // Range coalescing and source retirement must release their old high-water
    // allocation, rather than budgeting only the remaining live elements.
    if values.capacity() > values.len().saturating_mul(2).max(8) { values.shrink_to_fit(); }
}

fn subtract(ranges: &mut Vec<(u32, u32)>, from: u32, to: u32) {
    let mut i = 0;
    while i < ranges.len() {
        let (a, b) = ranges[i];
        if b <= from { i += 1; continue; }
        if a >= to { break; }
        if from <= a && b <= to { ranges.remove(i); continue; }
        if a < from && to < b {
            ranges[i].1 = from;
            ranges.insert(i + 1, (to, b));
            break;
        }
        ranges[i] = (a.max(to), b);
        if a < from { ranges[i] = (a, from); }
        i += 1;
    }
    trim_capacity(ranges);
}

impl Sources {
    fn remove(&mut self, key: Key) {
        let Some(asset) = self.assets.remove(&key) else { return };
        self.ranges -= asset.ranges.len();
        for page in &asset.pages {
            let keys = self.pages.get_mut(page).unwrap();
            keys.retain(|k| *k != key);
            self.refs -= 1;
            if keys.is_empty() { self.pages.remove(page); }
            else { trim_capacity(keys); }
        }
    }

    fn room(&mut self) {
        if self.assets.len() < MAX_ASSETS && self.ranges + 2 < MAX_RANGES && self.refs + MAX_CHUNK / PAGE + 2 < MAX_PAGE_REFS { return; }
        let mut old: Vec<_> = self.assets.iter().map(|(&key, asset)| (asset.used, key)).collect();
        old.sort_unstable_by_key(|p| p.0);
        for (_, key) in old {
            self.remove(key);
            if self.assets.len() < MAX_ASSETS * 3 / 4 && self.ranges < MAX_RANGES / 2 && self.refs < MAX_PAGE_REFS / 2 { break; }
        }
    }

    fn claim(&mut self, key: Key, from: u32, to: u32) {
        self.room();
        self.clock += 1;
        let asset = self.assets.entry(key).or_insert_with(|| Asset { ranges: Vec::new(), pages: Vec::new(), used: 0, valid: None });
        self.ranges -= asset.ranges.len();
        add(&mut asset.ranges, from, to);
        self.ranges += asset.ranges.len();
        asset.used = self.clock;
        if asset.ranges.as_slice() == [(0, key.2)] && asset.valid.is_none() {
            asset.valid = Some(Arc::new(AtomicBool::new(true)));
        }
        for page in (key.0 + from as usize) / PAGE..(key.0 + to as usize).div_ceil(PAGE) {
            if let Err(i) = asset.pages.binary_search(&page) {
                asset.pages.insert(i, page);
                self.pages.entry(page).or_default().push(key);
                self.refs += 1;
            }
        }
    }

    fn invalidate(&mut self, from: usize, len: usize) {
        let end = from.saturating_add(len);
        let keys: BTreeSet<_> = self.pages.range(from / PAGE..end.div_ceil(PAGE)).flat_map(|(_, keys)| keys.iter().copied()).collect();
        for key in keys {
            let asset = self.assets.get_mut(&key).unwrap();
            let lo = from.saturating_sub(key.0).min(key.2 as usize) as u32;
            let hi = end.saturating_sub(key.0).min(key.2 as usize) as u32;
            if lo >= hi { continue; }
            if let Some(valid) = asset.valid.take() { valid.store(false, Ordering::Release); }
            self.ranges -= asset.ranges.len();
            subtract(&mut asset.ranges, lo, hi);
            self.ranges += asset.ranges.len();
            if asset.ranges.is_empty() { self.remove(key); }
        }
        if self.ranges >= MAX_RANGES { self.room(); }
    }

    fn key(&self, at: usize, bytes: u32, identity: [u8; 44]) -> Option<([u8; 32], Arc<AtomicBool>)> {
        self.assets.range((at, identity, bytes, [0; 32])..=(at, identity, bytes, [255; 32]))
            .find_map(|(key, asset)| asset.valid.as_ref().map(|valid| (key.3, valid.clone())))
    }
}

static SOURCES: OnceLock<Mutex<Sources>> = OnceLock::new();
static MATCHING: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

pub(crate) fn invalidate(from: usize, len: usize) {
    if len == 0 { return; }
    if let Some(sources) = SOURCES.get() { sources.lock().unwrap_or_else(|e| e.into_inner()).invalidate(from, len); }
}

pub(crate) fn invalidate_all() {
    if let Some(sources) = SOURCES.get() { *sources.lock().unwrap_or_else(|e| e.into_inner()) = Sources::default(); }
}

pub(super) fn line(frames: f64) {
    let [chunks, bytes, ns] = MATCHING.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if bytes == 0 { return; }
    let counts = SOURCES.get().map(|sources| {
        let sources = sources.lock().unwrap_or_else(|e| e.into_inner());
        (sources.assets.len(), sources.ranges, sources.refs)
    }).unwrap_or_default();
    tracing::info!("converted stream provenance: {chunks} matched chunks, {:.2} MiB hashed, {:.2} ms/frame matching; {} candidates, {} claimed intervals, {} page references",
        bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames), counts.0, counts.1, counts.2);
}

pub(super) fn key(desc: &Desc, at: usize, bytes: usize) -> Option<([u8; 32], Arc<AtomicBool>)> {
    SOURCES.get()?.lock().unwrap_or_else(|e| e.into_inner()).key(at, bytes.try_into().ok()?, pc_texture::identity(desc))
}

/// A current title alias of part of the decoded request. Nonzero `section`
/// pins publication to the backing observed by the physical-page owner.
pub struct ConvertedSourcePart {
    pub address: usize,
    pub bytes: usize,
    pub source_offset: usize,
    pub section: usize,
    pub section_offset: u64,
}

pub struct DecodedTextureSource { segments: &'static [Segment] }

pub fn decoded_texture_source(bytes: &[u8]) -> Option<DecodedTextureSource> {
    let index = index()?;
    if bytes.len() > MAX_CHUNK || index.sizes.binary_search(&(bytes.len() as u32)).is_err() { return None; }
    let began = std::time::Instant::now();
    let matched = index.matching(bytes);
    MATCHING[1].fetch_add(bytes.len() as u64, Ordering::Relaxed);
    MATCHING[2].fetch_add(began.elapsed().as_nanos() as u64, Ordering::Relaxed);
    if matched.is_empty() { return None; }
    MATCHING[0].fetch_add(1, Ordering::Relaxed);
    SOURCES.get_or_init(|| Mutex::new(Sources::default()));
    Some(DecodedTextureSource { segments: matched })
}

impl DecodedTextureSource {
    /// Publish before reporting request completion, while the destination is
    /// still owned by that request. No page-table or shown-view lock may be held.
    pub fn publish(&self, parts: &[ConvertedSourcePart]) {
        let _mapping = crate::watch::title_memory_reading();
        for part in parts {
            if part.bytes == 0 { continue; }
            if part.section != 0 && !matches!(crate::inplace::cover(part.address, part.bytes),
                crate::inplace::Cover::Run(section, offset) if section == part.section && offset == part.section_offset) { continue; }
            // Establish protection at the producer, before native code can
            // consume/mutate this completed range. Untracked destinations keep
            // the snapshot path; no source bytes are read to create this proof.
            if crate::watch::writes(part.address, part.address + part.bytes, true).is_none()
                || crate::watch::published_revision(part.address, part.bytes).is_none() { continue; }
            let mut sources = SOURCES.get().unwrap().lock().unwrap_or_else(|e| e.into_inner());
            for segment in self.segments {
                let lo = (segment.chunk_offset as usize).max(part.source_offset);
                let hi = (segment.chunk_offset as usize + segment.bytes as usize).min(part.source_offset + part.bytes);
                if lo >= hi { continue; }
                let texture_at = segment.texture_offset as usize + lo - segment.chunk_offset as usize;
                let Some(base) = (part.address + lo - part.source_offset).checked_sub(texture_at) else { continue };
                if base.checked_add(segment.tiled_bytes as usize).is_none() { continue; }
                sources.claim((base, segment.identity, segment.tiled_bytes, segment.converted_key), texture_at as u32, (texture_at + hi - lo) as u32);
            }
        }
    }

    pub fn publish_virtual(&self, address: usize, bytes: usize) {
        self.publish(&[ConvertedSourcePart { address, bytes, source_offset: 0, section: 0, section_offset: 0 }]);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn segment(data: &[u8], from: u32, to: u32, total: u32) -> Segment {
        let mut hash = blake3::Hasher::new();
        hash.update(pc_texture::source::HASH_DOMAIN);
        hash.update(&(data.len() as u64).to_le_bytes());
        hash.update(data);
        Segment { chunk_hash: *hash.finalize().as_bytes(), chunk_bytes: data.len() as u32,
            chunk_offset: 0, texture_offset: from, bytes: to - from, tiled_bytes: total,
            identity: [1; 44], converted_key: [2; 32] }
    }

    fn encoded(records: &[Segment]) -> Vec<u8> {
        let mut bytes = pc_texture::source::HEADER.to_vec();
        for record in records { bytes.extend_from_slice(&record.encode()); }
        bytes
    }

    #[test]
    fn index_matches_complete_decoded_chunks_and_preserves_cross_chunk_recipes() {
        let a = segment(b"abcd", 0, 4, 8);
        let b = segment(b"efgh", 4, 8, 8);
        let bytes = encoded(&[a.clone(), b.clone()]);
        let index = Index::read(bytes.as_slice(), bytes.len() as u64).unwrap();
        assert_eq!(index.matching(b"abcd"), [a]);
        assert_eq!(index.matching(b"efgh"), [b]);
        assert!(index.matching(b"abc").is_empty());
        assert!(index.matching(b"abce").is_empty());
    }

    #[test]
    fn index_rejects_partial_overlapping_mixed_and_unbounded_metadata() {
        let a = segment(b"abcd", 0, 4, 8);
        let b = segment(b"efgh", 4, 8, 8);
        for records in [vec![a.clone()], vec![b.clone()], vec![a.clone(), a.clone()]] {
            let bytes = encoded(&records);
            assert!(Index::read(bytes.as_slice(), bytes.len() as u64).is_err());
        }
        for field in 0..3 {
            let mut wrong = b.clone();
            match field { 0 => wrong.texture_offset += 1, 1 => wrong.identity[4] ^= 1, _ => wrong.converted_key[0] ^= 1 }
            let bytes = encoded(&[a.clone(), wrong]);
            assert!(Index::read(bytes.as_slice(), bytes.len() as u64).is_err());
        }
        assert!(Index::read(io::empty(), MAX_INDEX + 128).is_err());
        let mut bytes = encoded(&[segment(b"abcd", 0, 4, 4)]);
        bytes.pop();
        assert!(Index::read(bytes.as_slice(), bytes.len() as u64).is_err());
    }

    #[test]
    fn source_ranges_match_independent_byte_coverage_after_mixed_mutations() {
        let mut ranges = Vec::new();
        let mut present = [false; 64];
        let mut random = 12345u32;
        for _ in 0..2048 {
            random = random.wrapping_mul(1664525).wrapping_add(1013904223);
            let lo = random as usize % 48;
            let hi = lo + ((random >> 16) as usize % 16) + 1;
            let adding = random & 0x100 != 0;
            if adding { add(&mut ranges, lo as u32, hi as u32); }
            else { subtract(&mut ranges, lo as u32, hi as u32); }
            present[lo..hi].fill(adding);
            let actual = std::array::from_fn::<_, 64, _>(|i| ranges.iter().any(|&(a, b)| a as usize <= i && i < b as usize));
            assert_eq!(actual, present);
        }
    }

    #[test]
    fn complete_sources_survive_missing_piece_writes_and_retire_old_owners() {
        let mut sources = Sources::default();
        let key = (0x10000, [1; 44], 8, [2; 32]);
        sources.claim(key, 0, 4);
        assert!(sources.key(key.0, 8, key.1).is_none());
        sources.invalidate(key.0 + 4, 4);
        sources.claim(key, 4, 8);
        let (asset, old) = sources.key(key.0, 8, key.1).unwrap();
        assert_eq!(asset, key.3);
        sources.invalidate(key.0 + 20, 4);
        assert!(old.load(Ordering::Acquire));
        sources.invalidate(key.0 + 2, 2);
        assert!(!old.load(Ordering::Acquire));
        assert!(sources.key(key.0, 8, key.1).is_none());
        sources.claim(key, 2, 4);
        let (_, new) = sources.key(key.0, 8, key.1).unwrap();
        assert!(new.load(Ordering::Acquire));
        assert!(!Arc::ptr_eq(&old, &new));
        sources.remove(key);
        assert!(!new.load(Ordering::Acquire));
        assert_eq!((sources.assets.len(), sources.ranges, sources.refs, sources.pages.len()), (0, 0, 0, 0));
    }

    #[test]
    fn source_metadata_eviction_is_bounded_and_cannot_keep_retired_proofs_alive() {
        let mut sources = Sources::default();
        let first = (0x10000, [1; 44], 8, [2; 32]);
        sources.claim(first, 0, 8);
        let (_, held) = sources.key(first.0, 8, first.1).unwrap();
        for i in 2..MAX_ASSETS + 100 {
            sources.claim((i * PAGE, first.1, 8, first.3), 0, 8);
            assert!(sources.assets.len() <= MAX_ASSETS && sources.ranges <= MAX_RANGES && sources.refs <= MAX_PAGE_REFS);
        }
        assert!(!held.load(Ordering::Acquire));
        assert_eq!(sources.ranges, sources.assets.values().map(|a| a.ranges.len()).sum::<usize>());
        assert_eq!(sources.refs, sources.pages.values().map(Vec::len).sum::<usize>());
    }
}
