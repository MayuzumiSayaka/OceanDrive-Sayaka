//! Bounded metadata linking completed stream writes to converted DDS assets.
//! No decoded payload or title allocation is retained by this module.

use std::collections::{BTreeMap, BTreeSet};
use std::io::{self, BufReader, Read, Seek};
use std::sync::{Arc, Mutex, OnceLock};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use victory_formats::{pc_texture::{self, source::{PackedChunkShape, Segment}}, texture::Desc};

use crate::mapped_index::{self as mapped, Map, Table};

const PAGE: usize = crate::watch::PAGE;
const MAX_INDEX: u64 = 32 << 20;
const MAX_TEXTURE: usize = pc_texture::source::MAX_TILED_BYTES;
const MAX_CHUNK: usize = pc_texture::source::MAX_CHUNK_BYTES;
const MAX_MATCHES: usize = 4096;
const MAX_ASSETS: usize = 4096;
const MAX_RANGES: usize = 32768;
const MAX_PAGE_REFS: usize = 32768;
const MAX_PROOFS_PER_ASSET: usize = 8;

struct Index { segments: Table<Segment>, sizes: Vec<u32> }

fn invalid() -> io::Error { io::Error::new(io::ErrorKind::InvalidData, "invalid PC texture source index") }

impl Index {
    fn read(mut input: impl Read, bytes: u64) -> io::Result<Self> {
        if bytes < 16 || bytes > MAX_INDEX || (bytes - 16) % 128 != 0 { return Err(invalid()); }
        let mut header = [0u8; 16];
        input.read_exact(&mut header)?;
        let formatted = header == pc_texture::source::FORMAT_HEADER;
        if !formatted && header != pc_texture::source::HEADER { return Err(invalid()); }
        let mut segments = Vec::with_capacity((bytes as usize - 16) / 128);
        let mut group: Option<([u8; 32], [u8; 44], u32, u32)> = None;
        for _ in 0..(bytes - 16) / 128 {
            let mut record = [0u8; 128];
            input.read_exact(&mut record)?;
            let segment = Segment::decode(&record).ok_or_else(invalid)?;
            if formatted && !pc_texture::source::valid_format(&segment.identity) { return Err(invalid()); }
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
        // Asset aliases in different stores can repeat exact records.
        // Sorting by the full record keeps the chunk-key prefix ordered.
        segments.sort_unstable();
        segments.dedup();
        if segments.len() < segments.capacity() / 2 { segments.shrink_to_fit(); }
        Ok(Self { segments: Table::Owned(segments), sizes })
    }

    fn open(root: &std::path::Path) -> io::Result<Self> {
        use pc_texture::source::{MAX_SORTED_INDEX, RECORD_BYTES, SORTED_HEADER};
        let mut file = mapped::open(&root.join("source-index.bin"))?;
        let bytes = file.metadata()?.len();
        let mut header = [0; 16];
        file.read_exact(&mut header)?;
        if header != SORTED_HEADER {
            file.rewind()?;
            return Self::read(BufReader::with_capacity(65536, file), bytes);
        }
        if bytes > MAX_SORTED_INDEX || (bytes - 16) % RECORD_BYTES as u64 != 0 { return Err(invalid()); }
        let map = Map::new(file, bytes as usize)?;
        // SAFETY: Segment has the format's explicit little-endian x64
        // layout. Its fields admit every bit pattern, including bad records.
        let segments = unsafe { map.table::<Segment>(16, (bytes as usize - 16) / RECORD_BYTES) }.ok_or_else(invalid)?;
        validate_sorted(&segments, false)?;
        let sizes = segments.iter().map(|segment| segment.chunk_bytes).collect::<BTreeSet<_>>().into_iter().collect();
        Ok(Self { segments, sizes })
    }

    fn matching(&self, data: &[u8]) -> &[Segment] {
        let mut hash = blake3::Hasher::new();
        hash.update(pc_texture::source::HASH_DOMAIN);
        hash.update(&(data.len() as u64).to_le_bytes());
        hash.update(data);
        self.matching_key((*hash.finalize().as_bytes(), data.len() as u32))
    }

    fn matching_key(&self, key: ([u8; 32], u32)) -> &[Segment] {
        let first = self.segments.partition_point(|s| (s.chunk_hash, s.chunk_bytes) < key);
        let last = self.segments.partition_point(|s| (s.chunk_hash, s.chunk_bytes) <= key);
        if last - first > MAX_MATCHES { return &[]; }
        &self.segments[first..last]
    }
}

fn validate_sorted(segments: &[Segment], require_whole_chunks: bool) -> io::Result<()> {
    let mut previous = None;
    for segment in segments {
        if !segment.valid() || segment.chunk_bytes as usize > MAX_CHUNK || segment.tiled_bytes as usize > MAX_TEXTURE
            || !pc_texture::source::valid_format(&segment.identity)
            || (require_whole_chunks && (segment.chunk_offset != 0 || segment.bytes != segment.chunk_bytes))
            || previous.is_some_and(|before| before >= segment)
        {
            return Err(invalid());
        }
        previous = Some(segment);
    }
    Ok(())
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
        let result = Index::open(root);
        match result {
            Ok(index) => { tracing::info!(records = index.segments.len(), "converted texture source index loaded"); Some(index) }
            Err(error) => { tracing::warn!(%error, "converted source index unavailable; using texture snapshot path"); None }
        }
    }).as_ref()
}

/// Parse/sort immutable package metadata before title execution, rather than
/// making the first streaming worker do that work during gameplay.
pub fn prepare_converted_textures() -> (bool, bool) {
    let native = index().is_some_and(|index| !index.segments.is_empty());
    if native { let _ = preparation(); }
    (native, packed_index().is_some_and(|index| !index.chunks.segments.is_empty()))
}

/// Check the completed table files with the same admission used at startup.
/// The offline converter calls this before publishing its completion marker.
pub fn verify_texture_package_indexes(root: &std::path::Path) -> io::Result<(u64, u64)> {
    let source_records = Index::open(root)?.segments.len() as u64;
    let packed_records = PackedIndex::open(root)?.chunks.segments.len() as u64;
    Ok((source_records, packed_records))
}

struct PackedIndex {
    chunks: Index,
    shapes: Option<Table<PackedChunkShape>>,
}

impl PackedIndex {
    fn read(mut file: impl Read, bytes: u64) -> io::Result<Self> {
        use pc_texture::source::{PACKED_FORMAT_HEADER, PACKED_HEADER, PACKED_SHAPED_HEADER, PACKED_SHAPED_BYTES, RECORD_BYTES};
        if !(16..=MAX_INDEX).contains(&bytes) { return Err(invalid()); }
        let mut header = [0; 16];
        file.read_exact(&mut header)?;
        let width = match header {
            PACKED_HEADER => RECORD_BYTES,
            PACKED_SHAPED_HEADER | PACKED_FORMAT_HEADER => PACKED_SHAPED_BYTES,
            _ => return Err(invalid()),
        };
        if (bytes - 16) % width as u64 != 0 { return Err(invalid()); }
        let count = ((bytes - 16) / width as u64) as usize;
        let mut segments = Vec::with_capacity(count);
        let mut shapes = (width == PACKED_SHAPED_BYTES).then(|| Vec::with_capacity(count));
        for _ in 0..count {
            let mut record = [0; RECORD_BYTES];
            file.read_exact(&mut record)?;
            let segment = Segment::decode(&record).ok_or_else(invalid)?;
            if header == PACKED_FORMAT_HEADER && !pc_texture::source::valid_format(&segment.identity) {
                return Err(invalid());
            }
            if segment.chunk_offset != 0 || segment.bytes != segment.chunk_bytes
                || segment.chunk_bytes as usize > MAX_CHUNK || segment.tiled_bytes as usize > MAX_TEXTURE {
                return Err(invalid());
            }
            if let Some(shapes) = &mut shapes {
                let mut bytes = [0; 8];
                file.read_exact(&mut bytes)?;
                let shape = pc_texture::source::PackedShape::decode(bytes).ok_or_else(invalid)?;
                if shape.encoded as usize > MAX_CHUNK { return Err(invalid()); }
                shapes.push(PackedChunkShape { decoded: segment.chunk_bytes, encoded: shape.encoded, codec: u32::from(shape.codec) });
            }
            segments.push(segment);
        }
        let mut tail = [0];
        if file.read(&mut tail)? != 0 { return Err(invalid()); }
        let mut sizes = Vec::new();
        if let Some(shapes) = &mut shapes {
            shapes.sort_unstable();
            shapes.dedup();
            shapes.shrink_to_fit();
        } else {
            sizes.extend(segments.iter().map(|s| s.chunk_bytes));
            sizes.sort_unstable();
            sizes.dedup();
            sizes.shrink_to_fit();
        }
        segments.sort_unstable();
        segments.dedup();
        if segments.len() < segments.capacity() / 2 { segments.shrink_to_fit(); }
        Ok(Self { chunks: Index { segments: Table::Owned(segments), sizes }, shapes: shapes.map(Table::Owned) })
    }

    fn open(root: &std::path::Path) -> io::Result<Self> {
        use pc_texture::source::{MAX_SORTED_INDEX, RECORD_BYTES, SEGMENTED_PACKED_HEADER, SORTED_PACKED_HEADER, SORTED_PACKED_PREFIX};
        let mut file = mapped::open(&root.join("packed-index.bin"))?;
        let bytes = file.metadata()?.len();
        let mut header = [0; 16];
        file.read_exact(&mut header)?;
        if !matches!(header, SORTED_PACKED_HEADER | SEGMENTED_PACKED_HEADER) {
            file.rewind()?;
            return Self::read(BufReader::new(file), bytes);
        }
        if !(SORTED_PACKED_PREFIX as u64..=MAX_SORTED_INDEX).contains(&bytes) { return Err(invalid()); }
        let read_count = |file: &mut std::fs::File| -> io::Result<usize> {
            let mut encoded = [0; 8];
            file.read_exact(&mut encoded)?;
            usize::try_from(u64::from_le_bytes(encoded)).map_err(|_| invalid())
        };
        let (records, shapes) = (read_count(&mut file)?, read_count(&mut file)?);
        let shape_offset = records.checked_mul(RECORD_BYTES).and_then(|n| n.checked_add(SORTED_PACKED_PREFIX)).ok_or_else(invalid)?;
        if shapes.checked_mul(PackedChunkShape::BYTES).and_then(|n| n.checked_add(shape_offset)) != Some(bytes as usize) {
            return Err(invalid());
        }
        let map = Map::new(file, bytes as usize)?;
        // SAFETY: both record structs have the format's explicit x64
        // layout and contain only integers and byte arrays.
        let segments = unsafe { map.table::<Segment>(SORTED_PACKED_PREFIX, records) }.ok_or_else(invalid)?;
        let shapes = unsafe { map.table::<PackedChunkShape>(shape_offset, shapes) }.ok_or_else(invalid)?;
        validate_sorted(&segments, header == SORTED_PACKED_HEADER)?;
        if shapes.iter().any(|shape| !shape.valid()) || shapes.windows(2).any(|pair| pair[0] >= pair[1]) {
            return Err(invalid());
        }
        Ok(Self { chunks: Index { segments, sizes: Vec::new() }, shapes: Some(shapes) })
    }

    fn eligible(&self, decoded: u32, encoded: u32, codec: u8) -> bool {
        match &self.shapes {
            Some(shapes) => shapes.binary_search(&PackedChunkShape { decoded, encoded, codec: u32::from(codec) }).is_ok(),
            None => self.chunks.sizes.binary_search(&decoded).is_ok(),
        }
    }
}

fn packed_index() -> Option<&'static PackedIndex> {
    static INDEX: OnceLock<Option<PackedIndex>> = OnceLock::new();
    INDEX.get_or_init(|| {
        if !crate::switch::on("VICTORY_PC_PACKED_TEXTURES") { return None; }
        index()?; // Require a completed package with an admitted primary index.
        match PackedIndex::open(super::root()?) {
            Ok(index) => Some(index),
            Err(error) => {
                tracing::warn!(%error, "packed texture source index unavailable");
                None
            }
        }
    }).as_ref()
}

pub fn packed_texture_lookup_available() -> bool {
    packed_index().is_some()
}

pub fn packed_texture_shape_available(codec: u8, packed_bytes: u32, decoded_bytes: u32) -> bool {
    packed_bytes as usize <= MAX_CHUNK && decoded_bytes as usize <= MAX_CHUNK
        && packed_index().is_some_and(|index| index.eligible(decoded_bytes, packed_bytes, codec))
}

/// Combined requests carry an upper bound on the unpacked codec stream.
pub fn packed_texture_shape_possible(codec: u8, max_encoded: u32, decoded: u32) -> bool {
    if decoded as usize > MAX_CHUNK {
        return false;
    }
    let Some(index) = packed_index() else { return false };
    let Some(shapes) = &index.shapes else { return index.chunks.sizes.binary_search(&decoded).is_ok() };
    let start = shapes.partition_point(|shape| shape.decoded < decoded);
    shapes[start..].iter()
        .take_while(|shape| shape.decoded == decoded && shape.encoded <= max_encoded)
        .any(|shape| shape.codec == u32::from(codec))
}

// Requests rejected by shape, and encoded bytes that reached the exact hash.
static PACKED_LOOKUP: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

pub(super) fn packed_match(codec: u8, packed: &[u8], decoded_bytes: usize) -> Option<&'static [Segment]> {
    let index = packed_index()?;
    let size = u32::try_from(decoded_bytes).ok()?;
    if packed.len() > MAX_CHUNK || !index.eligible(size, packed.len() as u32, codec) {
        PACKED_LOOKUP[0].fetch_add(1, Ordering::Relaxed);
        return None;
    }
    PACKED_LOOKUP[1].fetch_add(packed.len() as u64, Ordering::Relaxed);
    let mut hash = blake3::Hasher::new();
    hash.update(pc_texture::source::PACKED_HASH_DOMAIN);
    hash.update(&[codec]);
    hash.update(&(decoded_bytes as u64).to_le_bytes());
    hash.update(packed);
    let matches = index.chunks.matching_key((*hash.finalize().as_bytes(), size));
    (!matches.is_empty()).then_some(matches)
}

type Key = (usize, [u8; 44], u32, [u8; 32]);
struct Asset {
    ranges: Vec<(u32, u32)>, pages: Vec<usize>, used: u64,
    proofs: Vec<SourceProof>,
}

struct SourceProof {
    from: u32,
    to: u32,
    valid: Arc<AtomicBool>,
}

impl Drop for SourceProof {
    fn drop(&mut self) {
        self.valid.store(false, Ordering::Release);
    }
}

impl Asset {
    fn prove(&mut self, from: u32, to: u32) -> Arc<AtomicBool> {
        let matched = self.proofs.iter().position(|proof| proof.from == from && proof.to == to);
        let proof = if let Some(index) = matched {
            self.proofs.remove(index)
        } else {
            if self.proofs.len() == MAX_PROOFS_PER_ASSET {
                self.proofs.remove(0);
            }
            SourceProof { from, to, valid: Arc::new(AtomicBool::new(true)) }
        };
        let valid = proof.valid.clone();
        self.proofs.push(proof);
        valid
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
    let mut i = ranges.partition_point(|&(_, end)| end <= from);
    while i < ranges.len() {
        let (a, b) = ranges[i];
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

fn unlink_page(pages: &mut BTreeMap<usize, Vec<Key>>, page: usize, key: Key) {
    let keys = pages.get_mut(&page).unwrap();
    keys.retain(|k| *k != key);
    if keys.is_empty() { pages.remove(&page); }
    else { trim_capacity(keys); }
}

impl Sources {
    fn remove(&mut self, key: Key) {
        let Some(asset) = self.assets.remove(&key) else { return };
        self.ranges -= asset.ranges.len();
        self.refs -= asset.pages.len();
        for page in &asset.pages {
            unlink_page(&mut self.pages, *page, key);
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

    fn claim(&mut self, key: Key, from: u32, to: u32) -> bool {
        self.room();
        self.clock += 1;
        let asset = self.assets.entry(key).or_insert_with(|| Asset { ranges: Vec::new(), pages: Vec::new(), used: 0, proofs: Vec::new() });
        let was_complete = asset.ranges.as_slice() == [(0, key.2)];
        self.ranges -= asset.ranges.len();
        add(&mut asset.ranges, from, to);
        self.ranges += asset.ranges.len();
        asset.used = self.clock;
        let completed = !was_complete && asset.ranges.as_slice() == [(0, key.2)];
        for page in (key.0 + from as usize) / PAGE..(key.0 + to as usize).div_ceil(PAGE) {
            if let Err(i) = asset.pages.binary_search(&page) {
                asset.pages.insert(i, page);
                self.pages.entry(page).or_default().push(key);
                self.refs += 1;
            }
        }
        completed
    }

    fn invalidate(&mut self, from: usize, len: usize) {
        let end = from.saturating_add(len);
        let (first, last) = (from / PAGE, end.div_ceil(PAGE));
        let mut keys = self.pages.range(first..last).flat_map(|(_, keys)| keys.iter().copied());
        let Some(key) = keys.next() else { return; };
        if let Some(other) = keys.find(|candidate| *candidate != key) {
            let affected: BTreeSet<_> = [key, other].into_iter().chain(keys).collect();
            for key in affected { self.invalidate_key(key, from, end, first, last); }
        } else {
            drop(keys);
            self.invalidate_key(key, from, end, first, last);
        }
        if self.ranges >= MAX_RANGES { self.room(); }
    }

    fn invalidate_key(&mut self, key: Key, from: usize, end: usize, first: usize, last: usize) {
        let asset = self.assets.get_mut(&key).unwrap();
        let lo = from.saturating_sub(key.0).min(key.2 as usize) as u32;
        let hi = end.saturating_sub(key.0).min(key.2 as usize) as u32;
        if lo >= hi { return; }
        asset.proofs.retain(|proof| proof.to <= lo || hi <= proof.from);
        self.ranges -= asset.ranges.len();
        subtract(&mut asset.ranges, lo, hi);
        self.ranges += asset.ranges.len();
        if asset.ranges.is_empty() {
            self.remove(key);
            return;
        }
        // Partial invalidation can leave an asset live while whole pages
        // are no longer sourced. Unlink only pages touched by this write.
        let start = asset.pages.partition_point(|&page| page < first);
        let stop = asset.pages.partition_point(|&page| page < last);
        let ranges = &asset.ranges;
        for page in asset.pages.extract_if(start..stop, |page| {
            let at = *page * PAGE;
            let from = at.saturating_sub(key.0);
            let to = at.saturating_add(PAGE).saturating_sub(key.0);
            let next = ranges.partition_point(|&(_, end)| end as usize <= from);
            ranges.get(next).is_none_or(|&(start, _)| start as usize >= to)
        }) {
            unlink_page(&mut self.pages, page, key);
            self.refs -= 1;
        }
        trim_capacity(&mut asset.pages);
    }

    fn key_for_range(&mut self, at: usize, total: u32, from: u32, to: u32, identity: [u8; 44]) -> Option<([u8; 32], Arc<AtomicBool>)> {
        self.assets.range_mut((at, identity, total, [0; 32])..=(at, identity, total, [255; 32]))
            .find_map(|(key, asset)| {
                let index = asset.ranges.partition_point(|&(_, end)| end <= from);
                let &(start, end) = asset.ranges.get(index)?;
                if start > from || end < to { return None; }
                Some((key.3, asset.prove(from, to)))
            })
    }

    #[cfg(test)]
    fn key(&mut self, at: usize, bytes: u32, identity: [u8; 44]) -> Option<([u8; 32], Arc<AtomicBool>)> {
        self.key_for_range(at, bytes, 0, bytes, identity)
    }

}

type PreparedKey = ([u8; 44], [u8; 32]);

#[derive(Default)]
struct PreparedSources {
    ready: BTreeMap<PreparedKey, (u64, Arc<super::PreparedRows>)>,
    pending: BTreeSet<PreparedKey>,
}

impl PreparedSources {
    fn evict(&mut self) -> Vec<Arc<super::PreparedRows>> {
        let mut old: Vec<_> = self.ready.iter().map(|(&key, (used, _))| (*used, key)).collect();
        old.sort_unstable_by_key(|&(used, _)| used);
        // Release outside the cache: an upload may still retain a reader. Its
        // reservation retires only when that final owner lets go.
        old.into_iter().take(32).map(|(_, key)| self.ready.remove(&key).unwrap().1).collect()
    }
}

static SOURCES: OnceLock<Mutex<Sources>> = OnceLock::new();
static PREPARED: std::sync::LazyLock<Mutex<PreparedSources>> = std::sync::LazyLock::new(Mutex::default);
static MATCHING: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

enum PrepareWork {
    Source(PreparedKey),
    #[cfg(test)]
    Barrier(std::sync::mpsc::Sender<()>),
}
static PREPARATION: OnceLock<Option<std::sync::mpsc::SyncSender<PrepareWork>>> = OnceLock::new();
// Admitted jobs, ready sources, reused/pending keys, unavailable/full jobs, evictions.
static PREPARING: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];

fn preparation() -> Option<&'static std::sync::mpsc::SyncSender<PrepareWork>> {
    PREPARATION.get_or_init(|| {
        let (sender, receiver) = std::sync::mpsc::sync_channel::<PrepareWork>(64);
        std::thread::Builder::new().name("native-source-prepare".into()).spawn(move || {
            while let Ok(work) = receiver.recv() {
                let key = match work {
                    PrepareWork::Source(key) => key,
                    #[cfg(test)]
                    PrepareWork::Barrier(done) => { let _ = done.send(()); continue; }
                };
                // Package files are immutable and shared by all aliases of the
                // same content. Only the address proof follows title writes.
                let mut opened = super::PreparedRows::open(&key.0, &key.1);
                if opened.as_ref().is_err_and(|error| error.kind() == io::ErrorKind::WouldBlock) {
                    let retired = PREPARED.lock().unwrap_or_else(|e| e.into_inner()).evict();
                    PREPARING[4].fetch_add(retired.len() as u64, Ordering::Relaxed);
                    drop(retired);
                    opened = super::PreparedRows::open(&key.0, &key.1);
                }
                let mut cache = PREPARED.lock().unwrap_or_else(|e| e.into_inner());
                cache.pending.remove(&key);
                if let Ok(prepared) = opened {
                    cache.ready.insert(key, (crate::host::moment(), prepared));
                    PREPARING[1].fetch_add(1, Ordering::Relaxed);
                } else {
                    PREPARING[3].fetch_add(1, Ordering::Relaxed);
                }
            }
        }).ok()?;
        Some(sender)
    }).as_ref()
}

fn prepare(key: PreparedKey) {
    let mut cache = PREPARED.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((used, _)) = cache.ready.get_mut(&key) {
        *used = crate::host::moment();
        PREPARING[2].fetch_add(1, Ordering::Relaxed);
        return;
    }
    if !cache.pending.insert(key) {
        PREPARING[2].fetch_add(1, Ordering::Relaxed);
        return;
    }
    if preparation().is_some_and(|sender| sender.try_send(PrepareWork::Source(key)).is_ok()) {
        PREPARING[0].fetch_add(1, Ordering::Relaxed);
    } else {
        cache.pending.remove(&key);
        PREPARING[3].fetch_add(1, Ordering::Relaxed);
    }
}

#[cfg(test)]
pub(super) fn finish_preparation() {
    let (done, receiver) = std::sync::mpsc::channel();
    assert!(preparation().unwrap().send(PrepareWork::Barrier(done)).is_ok());
    receiver.recv_timeout(std::time::Duration::from_secs(10)).unwrap();
}

pub(crate) fn invalidate(from: usize, len: usize) {
    if len == 0 { return; }
    if let Some(sources) = SOURCES.get() { sources.lock().unwrap_or_else(|e| e.into_inner()).invalidate(from, len); }
}

pub(crate) fn invalidate_blocks(blocks: &[usize]) {
    if blocks.is_empty() { return; }
    invalidate_ranges(blocks.iter().map(|&block| (block * PAGE, block * PAGE + PAGE)));
}

pub(crate) fn invalidate_ranges(ranges: impl Iterator<Item = (usize, usize)>) {
    let Some(sources) = SOURCES.get() else { return; };
    let mut sources = sources.lock().unwrap_or_else(|e| e.into_inner());
    for (from, end) in ranges {
        if end > from { sources.invalidate(from, end - from); }
    }
}

pub(crate) fn invalidate_all() {
    if let Some(sources) = SOURCES.get() { *sources.lock().unwrap_or_else(|e| e.into_inner()) = Sources::default(); }
}

pub(super) fn trim_prepared(pressured: bool) {
    let retired: Vec<_> = {
        let Ok(mut cache) = PREPARED.try_lock() else { return };
        cache.ready.extract_if(.., |_, (used, _)| pressured || crate::host::long_ago(*used, 5000, 0))
            .map(|(_, (_, rows))| rows).collect()
    };
    PREPARING[4].fetch_add(retired.len() as u64, Ordering::Relaxed);
    drop(retired);
}

pub(super) fn line(frames: f64) {
    trim_prepared(crate::residency::reclaim_idle_buffers());
    let [rejected, hashed] = PACKED_LOOKUP.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if rejected + hashed != 0 {
        tracing::info!(rejected, hashed, "packed texture lookup work before reconstruction");
    }
    let [queued, ready, reused, unavailable, evicted] = PREPARING.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if queued + ready + reused + unavailable + evicted != 0 {
        tracing::info!("converted source preparation: {queued} queued, {ready} ready, {reused} shared requests, {unavailable} unavailable/full, {evicted} old readers retired; queue limit 64, one worker");
    }
    let [chunks, bytes, ns] = MATCHING.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if bytes == 0 { return; }
    let counts = SOURCES.get().map(|sources| {
        let sources = sources.lock().unwrap_or_else(|e| e.into_inner());
        (sources.assets.len(), sources.ranges, sources.refs)
    }).unwrap_or_default();
    tracing::info!("converted stream provenance: {chunks} matched chunks, {:.2} MiB hashed, {:.2} ms/frame matching; {} candidates, {} claimed intervals, {} page references",
        bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames), counts.0, counts.1, counts.2);
}

pub(super) fn key(
    desc: &Desc, format: u32, at: usize, total: usize, required: std::ops::Range<usize>,
) -> Option<([u8; 32], Arc<AtomicBool>, Option<Arc<super::PreparedRows>>)> {
    if required.is_empty() || required.end > total { return None; }
    let mut sources = SOURCES.get()?.lock().unwrap_or_else(|e| e.into_inner());
    let total = total.try_into().ok()?;
    let (from, to) = (required.start as u32, required.end as u32);
    let legacy = pc_texture::identity(desc);
    let tagged = pc_texture::source::format_identity(legacy, format);
    let (identity, (key, valid)) = sources.key_for_range(at, total, from, to, tagged).map(|entry| (tagged, entry))
        .or_else(|| sources.key_for_range(at, total, from, to, legacy).map(|entry| (legacy, entry)))?;
    sources.clock += 1;
    let now = sources.clock;
    let asset = sources.assets.get_mut(&(at, identity, total, key)).unwrap();
    asset.used = now;
    drop(sources);
    let mut cache = PREPARED.lock().unwrap_or_else(|e| e.into_inner());
    let prepared = cache.ready.get_mut(&(identity, key)).map(|(used, rows)| {
        *used = crate::host::moment();
        rows.clone()
    });
    Some((key, valid, prepared))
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

fn decoded_texture_index(bytes: usize) -> Option<&'static Index> {
    if bytes > MAX_CHUNK { return None; }
    index().filter(|index| index.sizes.binary_search(&(bytes as u32)).is_ok())
}

pub fn decoded_texture_size_possible(bytes: usize) -> bool {
    decoded_texture_index(bytes).is_some()
}

pub fn decoded_texture_source(bytes: &[u8]) -> Option<DecodedTextureSource> {
    let index = decoded_texture_index(bytes.len())?;
    let began = std::time::Instant::now();
    let matched = index.matching(bytes);
    MATCHING[1].fetch_add(bytes.len() as u64, Ordering::Relaxed);
    MATCHING[2].fetch_add(began.elapsed().as_nanos() as u64, Ordering::Relaxed);
    if matched.is_empty() { return None; }
    MATCHING[0].fetch_add(1, Ordering::Relaxed);
    Some(DecodedTextureSource::matched(matched))
}

impl DecodedTextureSource {
    pub(super) fn matched(segments: &'static [Segment]) -> Self {
        SOURCES.get_or_init(|| Mutex::new(Sources::default()));
        Self { segments }
    }

    /// Publish before reporting request completion, while the destination is
    /// still owned by that request. No page-table or shown-view lock may be held.
    pub fn publish(&self, parts: &[ConvertedSourcePart]) {
        let mapping = crate::watch::title_memory_reading();
        self.publish_with_mapping(&mapping, parts);
    }

    /// Publish while the producer retains the mapping and backing contents.
    pub fn publish_with_mapping(&self, _mapping: &crate::watch::Reading, parts: &[ConvertedSourcePart]) {
        self.publish_parts_with_mapping(_mapping, parts);
    }

    pub fn publish_parts_with_mapping<'a>(
        &self, _mapping: &crate::watch::Reading, parts: impl IntoIterator<Item = &'a ConvertedSourcePart>,
    ) {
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
                let key = (base, segment.identity, segment.tiled_bytes, segment.converted_key);
                if sources.claim(key, texture_at as u32, (texture_at + hi - lo) as u32) {
                    // Queue only metadata while holding this lock; no wait or
                    // file work occurs on the streaming completion producer.
                    prepare((key.1, key.3));
                }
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
    fn packed_shape_filters_legacy_and_new_records_without_weakening_exact_lookup() {
        let record = segment(b"abcd", 0, 4, 4);
        let mut current = pc_texture::source::PACKED_SHAPED_HEADER.to_vec();
        current.extend_from_slice(&record.encode());
        let shape = pc_texture::source::PackedShape { encoded: 9, codec: 1 };
        current.extend_from_slice(&shape.encode());
        let index = PackedIndex::read(current.as_slice(), current.len() as u64).unwrap();
        assert!(index.eligible(4, 9, 1));
        assert!(!index.eligible(4, 8, 1));
        assert!(!index.eligible(4, 9, 2));
        assert!(index.chunks.matching_key(([0; 32], 4)).is_empty());
        assert_eq!(index.chunks.matching_key((record.chunk_hash, 4)), [record.clone()]);

        let mut legacy = pc_texture::source::PACKED_HEADER.to_vec();
        legacy.extend_from_slice(&record.encode());
        let index = PackedIndex::read(legacy.as_slice(), legacy.len() as u64).unwrap();
        assert!(index.eligible(4, 8, 2));
        assert!(!index.eligible(5, 8, 2));
        assert_eq!(index.chunks.matching_key((record.chunk_hash, 4)), [record]);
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
    fn mapped_indexes_retain_records_past_the_legacy_file_limit() -> io::Result<()> {
        use std::io::{BufWriter, Write};
        use pc_texture::source::{RECORD_BYTES, SORTED_HEADER, SORTED_PACKED_HEADER};

        let output = tempfile::tempdir()?;
        let mut source = BufWriter::new(std::fs::File::create(output.path().join("source-index.bin"))?);
        let mut packed = BufWriter::new(std::fs::File::create(output.path().join("packed-index.bin"))?);
        let count = MAX_INDEX / RECORD_BYTES as u64 + 1;
        source.write_all(&SORTED_HEADER)?;
        packed.write_all(&SORTED_PACKED_HEADER)?;
        packed.write_all(&count.to_le_bytes())?;
        packed.write_all(&1u64.to_le_bytes())?;

        let mut record = segment(b"abcd", 0, 4, 4);
        record.identity[24..28].copy_from_slice(&4u32.to_le_bytes());
        record.identity[28..32].copy_from_slice(&1u32.to_le_bytes());
        record.identity = pc_texture::source::format_identity(record.identity, 28);
        for id in 0..count {
            record.chunk_hash[..8].copy_from_slice(&id.to_be_bytes());
            let encoded = record.encode();
            source.write_all(&encoded)?;
            packed.write_all(&encoded)?;
        }
        packed.write_all(&PackedChunkShape { decoded: 4, encoded: 12, codec: 1 }.encode())?;
        source.flush()?;
        packed.flush()?;
        drop((source, packed));

        let key = (record.chunk_hash, record.chunk_bytes);
        let read = Index::open(output.path())?;
        let packed = PackedIndex::open(output.path())?;
        assert!(matches!(&read.segments, Table::Mapped(_)));
        assert!(matches!(&packed.chunks.segments, Table::Mapped(_)));
        assert_eq!(read.segments.len() as u64, count);
        assert_eq!(packed.chunks.segments.len() as u64, count);
        assert_eq!(read.matching_key(key), std::slice::from_ref(&record));
        assert_eq!(packed.chunks.matching_key(key), std::slice::from_ref(&record));
        assert!(packed.eligible(4, 12, 1));
        assert!(!packed.eligible(4, 12, 2));
        Ok(())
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
        let (_, prefix) = sources.key_for_range(key.0, 8, 0, 4, key.1).unwrap();
        assert!(sources.key_for_range(key.0, 8, 0, 5, key.1).is_none());
        assert!(sources.key_for_range(key.0, 8, 2, 4, key.1).is_some());
        sources.invalidate(key.0 + 4, 4);
        assert!(prefix.load(Ordering::Acquire));
        sources.claim(key, 4, 8);
        let (asset, old) = sources.key(key.0, 8, key.1).unwrap();
        let (_, suffix) = sources.key_for_range(key.0, 8, 4, 8, key.1).unwrap();
        assert_eq!(asset, key.3);
        sources.invalidate(key.0 + 20, 4);
        assert!(old.load(Ordering::Acquire));
        sources.invalidate(key.0 + 2, 2);
        assert!(!old.load(Ordering::Acquire));
        assert!(!prefix.load(Ordering::Acquire));
        assert!(suffix.load(Ordering::Acquire));
        assert!(sources.key(key.0, 8, key.1).is_none());
        sources.claim(key, 2, 4);
        let (_, new) = sources.key(key.0, 8, key.1).unwrap();
        assert!(new.load(Ordering::Acquire));
        assert!(!Arc::ptr_eq(&old, &new));
        sources.remove(key);
        assert!(!new.load(Ordering::Acquire));
        assert!(!suffix.load(Ordering::Acquire));
        assert_eq!((sources.assets.len(), sources.ranges, sources.refs, sources.pages.len()), (0, 0, 0, 0));
    }

    #[test]
    fn partially_invalidated_assets_unlink_only_pages_without_coverage() {
        let mut sources = Sources::default();
        let key = (PAGE + 16, [1; 44], (3 * PAGE) as u32, [2; 32]);
        assert!(sources.claim(key, 0, key.2));
        let (_, old) = sources.key(key.0, key.2, key.1).unwrap();

        sources.invalidate(2 * PAGE, PAGE + 16);
        assert!(!old.load(Ordering::Acquire));
        assert_eq!(sources.assets[&key].pages, [1, 3, 4]);
        assert_eq!(sources.refs, 3);
        assert!(!sources.pages.contains_key(&2));
        sources.invalidate(2 * PAGE, PAGE);
        assert_eq!(sources.refs, 3);

        assert!(sources.claim(key, (PAGE - 16) as u32, (2 * PAGE) as u32));
        assert_eq!(sources.assets[&key].pages, [1, 2, 3, 4]);
        assert_eq!(sources.pages[&2], [key]);
        assert_eq!(sources.refs, 4);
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
