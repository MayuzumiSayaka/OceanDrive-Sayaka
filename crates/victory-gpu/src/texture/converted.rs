//! Opt-in native rows selected by streamed provenance or an exact snapshot.
//! Original backing remains for the game's CPU consumers.

pub(crate) mod provenance;

use std::collections::HashMap;
use std::fs::{File, OpenOptions};
use std::io::{BufReader, Read};
#[cfg(test)]
use std::io::{Seek, SeekFrom};
use std::os::windows::fs::{FileExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering::Relaxed};
use victory_formats::{pc_texture::{self, Dds}, texture::Desc};

static COUNTS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
static ROOT: OnceLock<Option<PathBuf>> = OnceLock::new();
static CPU_REBUILDS: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
// Copies, destination-span bytes, time, failed native copies.
static CPU_NATIVE_ROWS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
static PACKED_RESTORES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
// Successful opens, admission time, live retained capacity, lifetime peak.
static CPU_SOURCES: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
const CPU_SOURCE_LIMIT: u64 = 64 << 20;
const ROW_BUFFER_BYTES: usize = 64 << 10;
const PREPARED_LIMIT: usize = 1024;
static PREPARED_LIVE: AtomicUsize = AtomicUsize::new(0);
// Includes temporary admission coverage, then shrinks to retained capacity.
static CPU_SOURCE_RESERVATIONS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static PREPARED_USES: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static DEFERRED_GPU_USES: AtomicU64 = AtomicU64::new(0);
static DEFERRED_READER_REUSES: AtomicU64 = AtomicU64::new(0);

pub(super) fn benchmark_memory() -> (u64, u64) {
    (CPU_SOURCES[2].load(Relaxed), CPU_SOURCE_RESERVATIONS[0].load(Relaxed))
}

struct SourceReservation(u64);

impl SourceReservation {
    fn claim(bytes: u64) -> std::io::Result<()> {
        let before = CPU_SOURCE_RESERVATIONS[0].fetch_update(
            std::sync::atomic::Ordering::AcqRel, Relaxed,
            |used| used.checked_add(bytes).filter(|&next| next <= CPU_SOURCE_LIMIT),
        ).map_err(|_| std::io::Error::new(std::io::ErrorKind::WouldBlock, "converted CPU source metadata budget is full"))?;
        CPU_SOURCE_RESERVATIONS[1].fetch_max(before + bytes, Relaxed);
        Ok(())
    }

    fn take(bytes: u64) -> std::io::Result<Self> {
        Self::claim(bytes)?;
        Ok(Self(bytes))
    }

    fn grow(&mut self, bytes: u64) -> std::io::Result<()> {
        if bytes > self.0 {
            Self::claim(bytes - self.0)?;
            self.0 = bytes;
        }
        Ok(())
    }

    fn retain(&mut self, bytes: u64) {
        CPU_SOURCE_RESERVATIONS[0].fetch_sub(self.0 - bytes, Relaxed);
        self.0 = bytes;
    }
}

impl Drop for SourceReservation {
    fn drop(&mut self) { CPU_SOURCE_RESERVATIONS[0].fetch_sub(self.0, Relaxed); }
}

/// Temporary native rows used to replace a staging payload transactionally.
/// Admission failure leaves the caller's existing upload contents intact.
pub(super) fn with_upload_transaction(bytes: usize, fill: impl FnOnce(&mut [u8]) -> bool) -> bool {
    let Ok(_reservation) = SourceReservation::take(bytes as u64) else { return false };
    let mut scratch = Vec::new();
    if scratch.try_reserve_exact(bytes).is_err() { return false; }
    scratch.resize(bytes, 0);
    fill(&mut scratch)
}

pub(super) static DIRECT: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
pub(super) static NATIVE_UPLOADS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

fn root() -> Option<&'static Path> {
    ROOT.get_or_init(|| std::env::var_os("VICTORY_PC_TEXTURES").filter(|s| !s.is_empty()).map(|path| {
        let path = PathBuf::from(path);
        tracing::info!(?path, "offline PC texture rows enabled");
        path
    })).as_deref()
}

pub(super) fn configured() -> bool { root().is_some() }

/// Restore exact CPU-visible bytes into an unpublished caller-owned mapping.
/// This does not discard or expose title pages: the eventual owner must retain
/// the mapping and order CPU/GPU users before publishing or retiring backing.
pub fn restore_converted_texture(desc: &Desc, key: &[u8; 32], output: &mut [u8]) -> std::io::Result<()> {
    let mut backing = ConvertedTextureBacking::open(desc, key)?;
    if output.len() as u64 != backing.size() {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "incomplete CPU texture destination"));
    }
    backing.restore_range(0, output)
}

/// Range form for page materialization. No whole-texture temporary is allocated
/// and bytes outside this unpublished destination are never written.
pub fn restore_converted_texture_range(desc: &Desc, key: &[u8; 32], offset: u64, output: &mut [u8]) -> std::io::Result<()> {
    ConvertedTextureBacking::open(desc, key)?.restore_range(offset, output)
}

/// Copy out native rows for a CPU texture-library consumer without accessing
/// original tiled bytes. Unmatched/expired sources and read failures retain the
/// caller's ordinary detile path. No original pages are retired by this method.
///
/// # Safety
/// `destination` is writable for `bytes` and does not overlap the input texture.
/// As with the title's texture-copy API, its allocation remains owned throughout
/// this call. The kernel-write scope materializes/protects the destination before
/// constructing a slice or issuing a file read into it.
#[allow(clippy::too_many_arguments)]
pub unsafe fn copy_converted_texture_rows(
    layout: &victory_formats::texture::Layout, format: u32, source: usize, mip: u32, slice: u32,
    destination: *mut u8, bytes: usize, pitch: usize,
) -> bool {
    let Ok(span) = layout.subresource_span(mip, slice) else { return false };
    let range = span.start as usize..span.end as usize;
    let at = source + range.start;
    let length = range.len();
    let tiled_start = range.start;
    let began = std::time::Instant::now();
    let known = provenance::key(&layout.desc, format, source, layout.size as usize, range)
        .and_then(|(key, valid, prepared)| Some((Rows::select_source(&layout.desc, format, &key, prepared)?, valid)));
    let deferred = crate::watch::soft().filter(|soft| (soft.may_contain)(at, length))
        .and_then(|soft| soft.package_texture);
    if known.is_none() && deferred.is_none() { return false; }
    let _writing = crate::watch::kernel_writing(destination as usize, bytes);
    // Opening the destination can revoke source proofs through an alias.
    // Establish source authority only after that transition has completed.
    // SAFETY: caller-owned, writable destination, materialized above.
    let output = unsafe { std::slice::from_raw_parts_mut(destination, bytes) };
    let copied = known.is_some_and(|(mut rows, valid)| {
        let revision = {
            let _mapping = crate::watch::title_memory_reading();
            crate::watch::published_revision(at, length)
                .filter(|_| valid.load(std::sync::atomic::Ordering::Acquire))
        };
        revision.is_some() && rows.copy(mip, slice, output, pitch)
            && crate::watch::published_revision(at, length) == revision
    }) || deferred.is_some_and(|visit| {
        let Some(revision) = crate::watch::published_revision(at, length) else { return false; };
        visit(at, length, &mut |spans| {
            let Some(backing) = matching_deferred_texture(spans, &layout.desc, format,
                layout.size as usize, tiled_start..tiled_start + length) else { return false; };
            backing.read_native_rows(format, mip, slice, output, pitch)
                && crate::watch::published_revision(at, length) == Some(revision)
        })
    });
    if copied {
        CPU_NATIVE_ROWS[0].fetch_add(1, Relaxed);
        CPU_NATIVE_ROWS[1].fetch_add(bytes as u64, Relaxed);
        CPU_NATIVE_ROWS[2].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
    } else {
        CPU_NATIVE_ROWS[3].fetch_add(1, Relaxed);
    }
    copied
}

fn matching_deferred_texture<'a>(
    spans: &[crate::watch::DeferredTextureSpan<'a>], desc: &Desc, format: u32, total: usize,
    range: std::ops::Range<usize>,
) -> Option<&'a DeferredPart> {
    let legacy = pc_texture::identity(desc);
    let tagged = pc_texture::source::format_identity(legacy, format);
    let mut covered = range.start;
    let mut selected = None;
    for part in spans {
        for (record, source, destination, _) in part.backing.plan.spans(part.offset, part.bytes) {
            if record.tiled_bytes as usize != total || (record.identity != legacy && record.identity != tagged)
                || source != (covered + destination) as u64 {
                return None;
            }
            let key = packed_reader_key(record);
            match selected {
                Some((previous, _)) if previous != key => return None,
                Some(_) => {}
                None => selected = Some((key, part.backing.reader_for(key))),
            }
        }
        covered += part.bytes;
    }
    selected.filter(|_| covered == range.end).map(|(_, part)| part)
}

/// Backing-owner-scoped reconstruction source. Retains two read-only files and
/// bounded immutable metadata, never a copy of the complete tiled texture.
/// The owner serializes restores through `&mut self` and drops this at retirement.
pub struct ConvertedTextureBacking {
    reader: pc_texture::restore::Reader<BufReader<File>, BufReader<File>>,
    retained: usize,
    _reservation: SourceReservation,
}

impl ConvertedTextureBacking {
    pub fn open(desc: &Desc, key: &[u8; 32]) -> std::io::Result<Self> {
        Self::open_with(desc, key, &OpenOptions::new().read(true))
    }

    fn open_with(desc: &Desc, key: &[u8; 32], files: &OpenOptions) -> std::io::Result<Self> {
        let began = std::time::Instant::now();
        let root = root().ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "converted texture package is not configured"))?;
        let layout = victory_formats::texture::Layout::new(desc)
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::InvalidInput, "unsupported CPU reconstruction layout"))?;
        // Layout::new guarantees element geometry. Bound source handles/buffers,
        // the maximum directory and the temporary complete-coverage proof before
        // opening or allocating them. Admission failure retains original bytes.
        let directory = layout.size.div_ceil(4096) * std::mem::size_of::<(usize, usize, u64)>() as u64;
        let scratch = pc_texture::restore::Reader::<BufReader<File>, BufReader<File>>::admission_scratch_bytes(&layout)?;
        let fixed = std::mem::size_of::<Self>() + layout.mips.capacity() * std::mem::size_of::<victory_formats::texture::Mip>() + (128 << 10);
        let mut reservation = SourceReservation::take(directory + scratch as u64 + fixed as u64)?;
        let name = blake3::Hash::from_bytes(*key).to_hex();
        let native = BufReader::with_capacity(64 << 10, files.open(root.join(format!("{name}.dds")))?);
        let padding = BufReader::with_capacity(64 << 10, files.open(root.join(format!("{name}.cpu")))?);
        let reader = pc_texture::restore::Reader::open(layout, key, native, padding)?;
        let retained = std::mem::size_of::<Self>() + reader.metadata_bytes() + (128 << 10);
        reservation.retain(retained as u64);
        let current = CPU_SOURCES[2].fetch_add(retained as u64, Relaxed) + retained as u64;
        CPU_SOURCES[3].fetch_max(current, Relaxed);
        CPU_SOURCES[0].fetch_add(1, Relaxed);
        CPU_SOURCES[1].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        Ok(Self { reader, retained, _reservation: reservation })
    }

    pub fn size(&self) -> u64 { self.reader.size() }

    /// Retained metadata and stream-buffer capacity, not resident memory.
    pub fn retained_bytes(&self) -> usize {
        self.retained
    }

    pub fn restore_range(&mut self, offset: u64, output: &mut [u8]) -> std::io::Result<()> {
        let began = std::time::Instant::now();
        let _scratch = SourceReservation::take(self.reader.restore_scratch_bytes(offset, output.len())? as u64)?;
        self.reader.restore_range(offset, output)?;
        CPU_REBUILDS[0].fetch_add(1, Relaxed);
        CPU_REBUILDS[1].fetch_add(output.len() as u64, Relaxed);
        CPU_REBUILDS[2].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        Ok(())
    }
}

impl Drop for ConvertedTextureBacking {
    fn drop(&mut self) { CPU_SOURCES[2].fetch_sub(self.retained as u64, Relaxed); }
}

fn source_desc(identity: &[u8; 44]) -> Option<Desc> {
    let word = |at| u32::from_le_bytes(identity[at..at + 4].try_into().unwrap());
    if word(0) != 1
        || word(40) != 0 && !pc_texture::source::valid_format(identity) { return None; }
    let dimension = match word(4) {
        2 => victory_formats::texture::Dimension::Tex2d,
        3 => victory_formats::texture::Dimension::Tex3d,
        _ => return None,
    };
    Some(Desc { dimension,
        width: word(8), height: word(12), depth: word(16), mips: word(20),
        element_bytes: word(24), block: word(28), samples: word(32),
        swizzle: victory_formats::texture::Swizzle(word(36)) })
}

/// One reconstruction reader per active storage worker, keyed by the
/// immutable package identity and charged to the shared source budget.
#[derive(Default)]
pub struct PackedTextureReader {
    last: Option<(([u8; 32], [u8; 44], u32), ConvertedTextureBacking)>,
}

/// Exact digest match against a record in the admitted package.
#[derive(Clone, Copy)]
pub struct PackedTextureSource(&'static [pc_texture::source::Segment]);

#[derive(Clone, Copy)]
struct PackedPart {
    record: &'static pc_texture::source::Segment,
    from: u32,
}

enum PackedPlan {
    Whole(&'static pc_texture::source::Segment),
    Parts(Box<[PackedPart]>),
}

impl PackedPlan {
    fn build(records: &'static [pc_texture::source::Segment], first: &'static pc_texture::source::Segment) -> Option<Self> {
        if first.bytes == first.chunk_bytes { return Some(Self::Whole(first)); }
        Self::cover(records, Some(packed_reader_key(first)))
    }

    fn cover(records: &'static [pc_texture::source::Segment], key: Option<DeferredReaderKey>) -> Option<Self> {
        const LIMIT: usize = 128;
        let chunk_bytes = records.first()?.chunk_bytes;
        let mut parts = Vec::new();
        let mut covered = 0;
        let mut assets = [None; PACKED_ASSET_LIMIT];
        let mut used = 0;
        let mut candidates = records.iter()
            .filter(|record| key.is_none_or(|key| packed_reader_key(record) == key)).peekable();
        while covered < chunk_bytes {
            let mut best = None;
            let mut end = covered;
            while let Some(record) = candidates.next_if(|record| record.chunk_offset <= covered) {
                let candidate = record.chunk_offset + record.bytes;
                if candidate > end {
                    best = Some(record);
                    end = candidate;
                }
            }
            let record = best?;
            let asset = packed_reader_key(record);
            if parts.len() == LIMIT { return None; }
            if key.is_none() && !assets[..used].contains(&Some(asset)) {
                if used == assets.len() { return None; }
                assets[used] = Some(asset);
                used += 1;
            }
            parts.push(PackedPart { record, from: covered });
            covered = end;
        }
        Some(Self::Parts(parts.into_boxed_slice()))
    }

    /// Exact canonical offsets for any request subrange, in archive order.
    fn spans(&self, offset: usize, len: usize) -> impl Iterator<Item = (&'static pc_texture::source::Segment, u64, usize, usize)> + '_ {
        let (whole, parts) = match self {
            Self::Whole(record) => (Some(PackedPart { record: *record, from: 0 }), &[][..]),
            Self::Parts(parts) => (None, &parts[..]),
        };
        whole.into_iter().chain(parts.iter().copied()).filter_map(move |part| {
            let record = part.record;
            let from = offset.max(part.from as usize);
            let to = (offset + len).min((record.chunk_offset + record.bytes) as usize);
            if from >= to { return None; }
            let native = u64::from(record.texture_offset) + (from - record.chunk_offset as usize) as u64;
            Some((record, native, from - offset, to - from))
        })
    }

    fn metadata_bytes(&self) -> usize {
        match self { Self::Whole(_) => 0, Self::Parts(parts) => std::mem::size_of_val(&**parts) }
    }
}

struct DeferredReader {
    backing: ConvertedTextureBacking,
    scratch: SourceReservation,
}

const PACKED_ASSET_LIMIT: usize = 8;

struct DeferredPart {
    reader: Arc<DeferredReaderSlot>,
    format: u32,
    record: &'static pc_texture::source::Segment,
}

impl DeferredPart {
    fn read_native_rows(&self, format: u32, mip: u32, slice: u32, output: &mut [u8], pitch: usize) -> bool {
        if format != self.format { return false; }
        self.reader.with_rows(self.record, format, |rows| {
            rows.geometry().part(mip, slice).is_some_and(|part| rows.copy_part(part, output, pitch))
        })
    }
}

#[derive(Default)]
struct DeferredReaderSlot {
    restore: Mutex<Option<Box<DeferredReader>>>,
    native: OnceLock<Option<OpenRows>>,
}

impl DeferredReaderSlot {
    fn with_rows<T>(
        &self, record: &pc_texture::source::Segment, format: u32, read: impl FnOnce(&mut ReadRows<'_>) -> T,
    ) -> T {
        // The restoration handle prevents writes and replacement. The second
        // handle uses absolute offsets and keeps no file buffer.
        let native = self.native.get_or_init(|| {
            OpenRows::open(
                root()?, &source_desc(&record.identity)?, &record.converted_key,
                std::mem::size_of::<Self>(), Some(format),
            ).ok()
        });
        if let Some(native) = native {
            return read(&mut ReadRows::File(native));
        }
        let mut restore = self.restore.lock().unwrap_or_else(|e| e.into_inner());
        read(&mut ReadRows::Deferred(&mut restore.as_mut().unwrap().backing))
    }
}

type DeferredReaderKey = ([u8; 32], [u8; 44], u32);

fn packed_reader_key(record: &pc_texture::source::Segment) -> DeferredReaderKey {
    (record.converted_key, record.identity, record.tiled_bytes)
}

fn deferred_reader(
    record: &pc_texture::source::Segment, plan: &PackedPlan, bytes: usize,
) -> Option<(Arc<DeferredReaderSlot>, u32)> {
    const LIMIT: usize = 1024;
    static READERS: OnceLock<Mutex<HashMap<DeferredReaderKey, Weak<DeferredReaderSlot>>>> = OnceLock::new();
    let key = packed_reader_key(record);
    let slot = {
        let mut readers = READERS.get_or_init(Mutex::default).lock().unwrap_or_else(|e| e.into_inner());
        if let Some(slot) = readers.get(&key).and_then(Weak::upgrade) {
            slot
        } else {
            if readers.len() >= LIMIT {
                readers.retain(|_, slot| slot.strong_count() != 0);
            }
            if readers.len() >= LIMIT { return None; }
            let slot = Arc::new(DeferredReaderSlot::default());
            readers.insert(key, Arc::downgrade(&slot));
            slot
        }
    };
    let page = DeferredTextureBacking::PAGE_BYTES;
    let peak = |backing: &ConvertedTextureBacking| {
        let mut peak = 0usize;
        for (part, source, destination, count) in plan.spans(0, bytes) {
            if packed_reader_key(part) != key { continue; }
            let mut at = 0;
            while at < count {
                let n = (count - at).min(page - (destination + at) % page);
                peak = peak.max(backing.reader.restore_scratch_bytes(source + at as u64, n).ok()?);
                at += n;
            }
        }
        Some(peak)
    };
    let mut ready = slot.restore.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(reader) = ready.as_mut() {
        let scratch = peak(&reader.backing)? as u64;
        reader.scratch.grow(scratch).ok()?;
        DEFERRED_READER_REUSES.fetch_add(1, Relaxed);
    } else {
        let desc = source_desc(&record.identity)?;
        // Only the per-identity slot is locked during validation and I/O.
        let mut files = OpenOptions::new();
        files.read(true).share_mode(windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ);
        let backing = ConvertedTextureBacking::open_with(&desc, &record.converted_key, &files).ok()?;
        if backing.size() != u64::from(record.tiled_bytes)
            || pc_texture::source::declared_format(&record.identity).is_some_and(|format| format != backing.reader.format())
        {
            return None;
        }
        let scratch = SourceReservation::take(peak(&backing)? as u64).ok()?;
        *ready = Some(Box::new(DeferredReader { backing, scratch }));
    }
    let format = ready.as_ref()?.backing.reader.format();
    drop(ready);
    Some((slot, format))
}

/// An exact storage request that can reconstruct individual physical pages.
/// Requests share file handles and decoder scratch. Each request retains its
/// own page publication buffer allowance because copies can outlive decoding.
pub struct DeferredTextureBacking {
    source: PackedTextureSource,
    first: DeferredPart,
    others: Box<[DeferredPart]>,
    plan: PackedPlan,
    bytes: usize,
    _publication: SourceReservation,
}

impl DeferredTextureBacking {
    pub const PAGE_BYTES: usize = 64 << 10;

    fn reader_for(&self, key: DeferredReaderKey) -> &DeferredPart {
        if key == packed_reader_key(self.first.record) { return &self.first; }
        self.others.iter().find(|part| key == packed_reader_key(part.record))
            .expect("every packed plan asset has an admitted reader")
    }

    /// Fill a copying consumer directly without committing its title pages.
    /// Adjacent pages decode together if the existing scratch admits them.
    pub fn read_range(&self, offset: usize, output: &mut [u8]) -> std::io::Result<()> {
        if offset.checked_add(output.len()).is_none_or(|end| end > self.bytes) {
            return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "invalid deferred texture read"));
        }
        let len = output.len();
        let began = std::time::Instant::now();
        let mut operations = 0;
        let mut current = None;
        for (record, source, destination, bytes) in self.plan.spans(offset, len) {
            let key = packed_reader_key(record);
            if current.as_ref().is_none_or(|(previous, _)| *previous != key) {
                // Never lock two assets together. Other workers can
                // visit the same files in a different archive order.
                drop(current.take());
                let guard = self.reader_for(key).reader.restore.lock().unwrap_or_else(|e| e.into_inner());
                current = Some((key, guard));
            }
            let (_, reader) = current.as_mut().unwrap();
            let reader = reader.as_mut().unwrap();
            let backing = &mut reader.backing.reader;
            let requested = offset + destination;
            let first = Self::PAGE_BYTES - requested % Self::PAGE_BYTES;
            let target = &mut output[destination..destination + bytes];
            if bytes <= first || backing.restore_scratch_bytes(source, bytes)? as u64 <= reader.scratch.0 {
                backing.restore_range(source, target)?;
                operations += 1;
            } else {
                let mut at = 0;
                while at < bytes {
                    let count = (bytes - at).min(Self::PAGE_BYTES - (requested + at) % Self::PAGE_BYTES);
                    backing.restore_range(source + at as u64, &mut target[at..at + count])?;
                    at += count;
                    operations += 1;
                }
            }
        }
        CPU_REBUILDS[0].fetch_add(operations, Relaxed);
        CPU_REBUILDS[1].fetch_add(len as u64, Relaxed);
        CPU_REBUILDS[2].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        Ok(())
    }

    pub fn provenance(&self) -> provenance::DecodedTextureSource {
        provenance::DecodedTextureSource::matched(self.source.0)
    }

    /// Use the reader already admitted for this request if its destination
    /// rejects deferred pages. Preserve title-visible bytes on read failure.
    pub fn restore_request(&self, output: &mut [u8], destination: PackedDestination) -> Option<provenance::DecodedTextureSource> {
        let began = std::time::Instant::now();
        let restored = match destination {
            PackedDestination::Scratch => self.read_range(0, output).is_ok(),
            PackedDestination::TitleMemory => with_upload_transaction(output.len(), |scratch| {
                if self.read_range(0, scratch).is_err() { return false; }
                output.copy_from_slice(scratch);
                true
            }),
        };
        if !restored { return None; }
        note_packed_restore(output.len(), destination, began, true);
        Some(self.provenance())
    }
}

impl PackedTextureSource {
    fn admit_plan(self, plan: PackedPlan, bytes: usize) -> Option<DeferredTextureBacking> {
        let mut spans = plan.spans(0, bytes);
        let (record, _, _, _) = spans.next()?;
        let first_key = packed_reader_key(record);
        let (reader, format) = deferred_reader(record, &plan, bytes)?;
        let first = DeferredPart { reader, format, record };
        let mut others: Vec<DeferredPart> = Vec::new();
        for (record, _, _, _) in spans {
            let key = packed_reader_key(record);
            if key == first_key || others.iter().any(|part| packed_reader_key(part.record) == key) { continue; }
            if others.len() + 1 == PACKED_ASSET_LIMIT { return None; }
            let (reader, format) = deferred_reader(record, &plan, bytes)?;
            others.push(DeferredPart { reader, format, record });
        }
        let extra = others.len() * std::mem::size_of::<DeferredPart>();
        let publication = SourceReservation::take((DeferredTextureBacking::PAGE_BYTES + plan.metadata_bytes() + extra) as u64).ok()?;
        Some(DeferredTextureBacking {
            source: self, first, others: others.into_boxed_slice(), plan, bytes, _publication: publication,
        })
    }

    pub fn admit_deferred(self) -> Option<DeferredTextureBacking> {
        let bytes = self.0.first()?.chunk_bytes as usize;
        if bytes < DeferredTextureBacking::PAGE_BYTES { return None; }
        let mut seen = [None; 4];
        let mut attempts = 0;
        for record in self.0.iter().take_while(|record| record.chunk_offset == 0) {
            let key = packed_reader_key(record);
            if seen[..attempts].contains(&Some(key)) { continue; }
            if attempts == seen.len() { break; }
            seen[attempts] = Some(key);
            attempts += 1;
            let Some(plan) = PackedPlan::build(self.0, record) else { continue };
            if let Some(backing) = self.admit_plan(plan, bytes) { return Some(backing); }
        }
        self.admit_plan(PackedPlan::cover(self.0, None)?, bytes)
    }
}

pub fn packed_texture_source(codec: u8, packed: &[u8], decoded_bytes: usize) -> Option<PackedTextureSource> {
    provenance::packed_match(codec, packed, decoded_bytes).map(PackedTextureSource)
}

#[derive(Clone, Copy)]
pub enum PackedDestination {
    /// A title-visible range. Preserve its original bytes on a failed restore.
    TitleMemory,
    /// Request scratch. The caller can overwrite it on fallback and publishes
    /// only the number of bytes reported by the successful fill.
    Scratch,
}

fn note_packed_restore(bytes: usize, destination: PackedDestination, began: std::time::Instant, reused: bool) {
    PACKED_RESTORES[0].fetch_add(1, Relaxed);
    PACKED_RESTORES[1].fetch_add(bytes as u64, Relaxed);
    PACKED_RESTORES[2].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
    PACKED_RESTORES[3].fetch_add(u64::from(reused), Relaxed);
    if matches!(destination, PackedDestination::Scratch) { PACKED_RESTORES[4].fetch_add(bytes as u64, Relaxed); }
}

impl PackedTextureReader {
    pub fn take_idle(&mut self) -> Option<ConvertedTextureBacking> {
        self.last.take().map(|(_, backing)| backing)
    }

    fn restore_plan(&mut self, plan: &PackedPlan, target: &mut [u8]) -> Option<bool> {
        let mut reused = true;
        for (record, source, at, count) in plan.spans(0, target.len()) {
            let key = packed_reader_key(record);
            if self.last.as_ref().is_none_or(|(last, _)| *last != key) {
                self.last = None;
                let desc = source_desc(&record.identity)?;
                let backing = ConvertedTextureBacking::open(&desc, &record.converted_key).ok()?;
                if backing.size() != u64::from(record.tiled_bytes)
                    || pc_texture::source::declared_format(&record.identity).is_some_and(|format| format != backing.reader.format())
                { return None; }
                self.last = Some((key, backing));
                reused = false;
            }
            self.last.as_mut().unwrap().1.restore_range(source, &mut target[at..at + count]).ok()?;
        }
        Some(reused)
    }

    /// Fill an exact request from the package.
    pub fn restore(
        &mut self, source: PackedTextureSource, output: &mut [u8], destination: PackedDestination,
    ) -> Option<provenance::DecodedTextureSource> {
        let records = source.0;
        if records[0].chunk_bytes as usize != output.len() { return None; }
        let began = std::time::Instant::now();
        let starts = records.partition_point(|record| record.chunk_offset == 0);
        let warm = self.last.as_ref().and_then(|(last, _)| {
            records[..starts].iter().position(|record| *last == packed_reader_key(record))
        });
        // The backing charges reconstruction scratch. A title-visible
        // destination additionally needs a request-sized transaction.
        let extra_copy = match destination {
            PackedDestination::TitleMemory => output.len() as u64,
            PackedDestination::Scratch => 0,
        };
        let _transaction = SourceReservation::take(extra_copy).ok()?;
        let mut scratch = Vec::new();
        // Equal compressed bytes under the same codec identify the same
        // decoded bytes. Any complete recipe can provide them; publish
        // every match so descriptors at the destination can choose a layout.
        let mut candidates = warm.into_iter().chain((0..starts).filter(|&i| Some(i) != warm));
        let mut attempted = [None; 4];
        let mut attempts = 0;
        let single_asset = std::iter::from_fn(|| {
            while attempts < attempted.len() {
                let record = &records[candidates.next()?];
                let key = packed_reader_key(record);
                if attempted[..attempts].contains(&Some(key)) { continue; }
                attempted[attempts] = Some(key);
                attempts += 1;
                if let Some(plan) = PackedPlan::build(records, record) { return Some(plan); }
            }
            None
        });
        let across_assets = std::iter::once_with(|| PackedPlan::cover(records, None)).flatten();
        for plan in single_asset.chain(across_assets) {
            let restored = if matches!(destination, PackedDestination::TitleMemory) {
                if scratch.is_empty() {
                    scratch.try_reserve_exact(output.len()).ok()?;
                    scratch.resize(output.len(), 0);
                }
                self.restore_plan(&plan, &mut scratch).inspect(|_| output.copy_from_slice(&scratch))
            } else {
                self.restore_plan(&plan, output)
            };
            let Some(reused) = restored else {
                self.last = None;
                continue;
            };
            note_packed_restore(output.len(), destination, began, reused);
            return Some(provenance::DecodedTextureSource::matched(records));
        }
        None
    }
}

pub(super) struct OpenRows {
    file: File,
    dds: Dds,
    key: [u8; 32],
    _reservation: SourceReservation,
}

impl OpenRows {
    fn open(root: &Path, desc: &Desc, key: &[u8; 32], owner_bytes: usize, format: Option<u32>) -> std::io::Result<Self> {
        let reservation = SourceReservation::take(owner_bytes as u64)?;
        let mut file = OpenOptions::new().read(true)
            .share_mode(windows_sys::Win32::Storage::FileSystem::FILE_SHARE_READ)
            .open(root.join(format!("{}.dds", blake3::Hash::from_bytes(*key).to_hex())))?;
        let mut header = [0; 148];
        file.read_exact(&mut header)?;
        let dds = Dds::parse(&header, desc, file.metadata()?.len())
            .filter(|dds| format.is_none_or(|format| format == dds.format)).ok_or_else(|| {
            std::io::Error::new(std::io::ErrorKind::InvalidData, "incompatible converted texture DDS")
        })?;
        Ok(Self { file, dds, key: *key, _reservation: reservation })
    }
}

struct PreparedSlot;

impl Drop for PreparedSlot {
    fn drop(&mut self) { PREPARED_LIVE.fetch_sub(1, Relaxed); }
}

pub(super) struct PreparedRows {
    rows: OpenRows,
    format: u32,
    _slot: PreparedSlot,
}

impl PreparedRows {
    pub(super) fn open(identity: &[u8; 44], key: &[u8; 32]) -> std::io::Result<Arc<Self>> {
        let invalid = || std::io::Error::new(std::io::ErrorKind::InvalidData, "incompatible prepared texture identity");
        let desc = source_desc(identity).ok_or_else(invalid)?;
        let root = root().ok_or_else(|| std::io::Error::new(std::io::ErrorKind::NotFound, "converted texture package is not configured"))?;
        PREPARED_LIVE.fetch_update(Relaxed, Relaxed, |n| (n < PREPARED_LIMIT).then_some(n + 1))
            .map_err(|_| std::io::Error::new(std::io::ErrorKind::WouldBlock, "prepared DDS handle limit reached"))?;
        let slot = PreparedSlot;
        let owner_bytes = std::mem::size_of::<Self>() + 2 * std::mem::size_of::<usize>();
        let rows = OpenRows::open(root, &desc, key, owner_bytes, pc_texture::source::declared_format(identity))?;
        let format = rows.dds.format;
        Ok(Arc::new(Self { rows, format, _slot: slot }))
    }
}

pub(super) enum Rows {
    File(OpenRows),
    Prepared(Arc<PreparedRows>),
    Deferred(DeferredRows),
}

pub(super) struct DeferredRows {
    reader: Arc<DeferredReaderSlot>,
    record: &'static pc_texture::source::Segment,
    format: u32,
}

fn deferred_source_rows(
    desc: &Desc, format: u32, at: usize, total: usize, range: std::ops::Range<usize>,
) -> Option<(DeferredRows, crate::watch::PublishedRevision)> {
    let start = at.checked_add(range.start)?;
    let bytes = range.len();
    let soft = crate::watch::soft()?;
    if !(soft.may_contain)(start, bytes) { return None; }
    let visit = soft.package_texture?;
    let revision = crate::watch::published_revision(start, bytes)?;
    let mut reader = None;
    visit(start, bytes, &mut |spans| {
        reader = matching_deferred_texture(spans, desc, format, total, range.clone())
            .filter(|backing| backing.format == format)
            .map(|backing| DeferredRows { reader: backing.reader.clone(), record: backing.record, format });
        reader.is_some()
    });
    let reader = reader?;
    (crate::watch::published_revision(start, bytes) == Some(revision)).then_some((reader, revision))
}

pub(super) fn deferred_first_upload(desc: &Desc, format: u32, at: usize, bytes: usize) -> bool {
    root().is_some() && deferred_source_rows(desc, format, at, bytes, 0..bytes).is_some()
}

impl Rows {
    pub(super) fn open(desc: &Desc, format: u32, tiled: &[u8]) -> Option<Self> {
        let root = root()?;
        let began = std::time::Instant::now();
        let result = Self::open_at(root, desc, Some(format), tiled);
        COUNTS[usize::from(result.is_none())].fetch_add(1, Relaxed);
        COUNTS[3].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        result
    }

    fn open_at(root: &Path, desc: &Desc, format: Option<u32>, tiled: &[u8]) -> Option<Self> {
        let source_key = blake3::Hasher::new().update(pc_texture::CACHE_DOMAIN)
            .update(&pc_texture::identity(desc)).update(tiled).finalize();
        if let Some(format) = format.filter(|&f| pc_texture::geometry(f) == Some((desc.element_bytes, desc.block))) {
            let key = blake3::Hasher::new().update(pc_texture::FORMAT_CACHE_DOMAIN)
                .update(source_key.as_bytes()).update(&format.to_le_bytes()).finalize();
            if let Some(rows) = Self::open_key_at(root, desc, key.as_bytes(), Some(format)) {
                return Some(rows);
            }
        }
        Self::open_key_at(root, desc, source_key.as_bytes(), None)
    }

    fn open_key_at(root: &Path, desc: &Desc, key: &[u8; 32], format: Option<u32>) -> Option<Self> {
        Some(Self::File(OpenRows::open(root, desc, key, std::mem::size_of::<Self>(), format).ok()?))
    }

    pub(super) fn from_source(
        desc: &Desc, format: u32, at: usize, total: usize, bytes: usize,
    ) -> Option<(Self, crate::watch::PublishedRevision)> {
        Self::from_source_range(desc, format, at, total, 0..bytes)
    }

    pub(super) fn from_source_range(
        desc: &Desc, format: u32, at: usize, total: usize, range: std::ops::Range<usize>,
    ) -> Option<(Self, crate::watch::PublishedRevision)> {
        if let Some((rows, revision)) = deferred_source_rows(desc, format, at, total, range.clone()) {
            DEFERRED_GPU_USES.fetch_add(1, Relaxed);
            return Some((Self::Deferred(rows), revision));
        }
        let start = at.checked_add(range.start)?;
        let bytes = range.len();
        if let Some((key, valid, prepared)) = provenance::key(desc, format, at, total, range.clone())
            && let Some(rows) = Self::select_source(desc, format, &key, prepared)
        {
            let _mapping = crate::watch::title_memory_reading();
            if let Some(revision) = crate::watch::published_revision(start, bytes)
                && valid.load(std::sync::atomic::Ordering::Acquire)
            {
                return Some((rows, revision));
            }
        }
        None
    }

    fn select_source(desc: &Desc, format: u32, key: &[u8; 32], prepared: Option<Arc<PreparedRows>>) -> Option<Self> {
        Some(match prepared {
            Some(rows) if rows.format == format => {
                PREPARED_USES[0].fetch_add(1, Relaxed);
                Self::Prepared(rows)
            }
            Some(_) => return None,
            None => {
                PREPARED_USES[1].fetch_add(1, Relaxed);
                Self::open_key_at(root()?, desc, key, Some(format))?
            }
        })
    }

    pub(super) fn copy(&mut self, mip: u32, slice: u32, destination: &mut [u8], pitch: usize) -> bool {
        self.with_rows(|rows| rows.geometry().upload_part(mip, slice)
            .is_some_and(|(part, _)| rows.copy_part(part, destination, pitch)))
    }

    pub(super) fn key(&self) -> [u8; 32] {
        match self {
            Self::File(rows) => rows.key,
            Self::Prepared(source) => source.rows.key,
            Self::Deferred(source) => source.record.converted_key,
        }
    }

    pub(super) fn with_rows<T>(&mut self, read: impl FnOnce(&mut ReadRows<'_>) -> T) -> T {
        match self {
            Self::File(rows) => read(&mut ReadRows::File(rows)),
            Self::Prepared(source) => read(&mut ReadRows::File(&source.rows)),
            Self::Deferred(source) => source.reader.with_rows(source.record, source.format, read),
        }
    }
}

pub(super) enum ReadRows<'a> {
    File(&'a OpenRows),
    Deferred(&'a mut ConvertedTextureBacking),
}

impl ReadRows<'_> {
    pub(super) fn geometry(&self) -> Dds {
        match self {
            Self::File(rows) => rows.dds,
            Self::Deferred(backing) => backing.reader.native_geometry(),
        }
    }

    pub(super) fn read_payload(&mut self, offset: u64, output: &mut [u8]) -> bool {
        match self {
            Self::File(rows) => rows.read_payload(offset, output),
            Self::Deferred(backing) => Self::count_deferred(output.len(), || backing.reader.read_native_payload(offset, output).is_ok()),
        }
    }

    pub(super) fn copy_part(&mut self, part: pc_texture::Part, output: &mut [u8], pitch: usize) -> bool {
        match self {
            Self::File(rows) => rows.copy_part(part, output, pitch),
            Self::Deferred(backing) => Self::count_deferred(part.rows * part.row_bytes, || backing.reader.read_native_part(part, output, pitch).is_ok()),
        }
    }

    fn count_deferred(bytes: usize, read: impl FnOnce() -> bool) -> bool {
        let began = std::time::Instant::now();
        let read = read();
        if read { COUNTS[2].fetch_add(bytes as u64, Relaxed); }
        COUNTS[3].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        read
    }
}

impl OpenRows {
    fn read_at(&self, mut offset: u64, mut output: &mut [u8]) -> Option<()> {
        while !output.is_empty() {
            match self.file.seek_read(output, offset) {
                Ok(0) => return None,
                Ok(bytes) => {
                    offset += bytes as u64;
                    output = &mut output[bytes..];
                }
                Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(_) => return None,
            }
        }
        Some(())
    }

    pub(super) fn read_payload(&self, offset: u64, output: &mut [u8]) -> bool {
        const DATA: u64 = 148;
        let Some(end) = offset.checked_add(output.len() as u64) else { return false };
        if offset < DATA || end > DATA + self.dds.payload_bytes() { return false; }
        let began = std::time::Instant::now();
        let read = self.read_at(offset, output).is_some();
        if read {
            COUNTS[2].fetch_add(output.len() as u64, Relaxed);
        }
        COUNTS[3].fetch_add(began.elapsed().as_nanos() as u64, Relaxed);
        read
    }

    pub(super) fn copy_part(&self, part: pc_texture::Part, destination: &mut [u8], pitch: usize) -> bool {
        let minimum = (part.rows - 1).checked_mul(pitch).and_then(|bytes| bytes.checked_add(part.row_bytes));
        if pitch < part.row_bytes || minimum.is_none_or(|bytes| bytes > destination.len()) { return false; }
        let began = std::time::Instant::now();
        let native_bytes = part.row_bytes * part.rows;
        let result = (|| {
            if pitch == part.row_bytes {
                self.read_at(part.offset, &mut destination[..native_bytes])?;
            } else {
                let rows_per_read = (ROW_BUFFER_BYTES / part.row_bytes).min(part.rows);
                if rows_per_read < 2 {
                    for row in 0..part.rows {
                        let offset = row * pitch;
                        let source = part.offset + (row * part.row_bytes) as u64;
                        self.read_at(source, &mut destination[offset..offset + part.row_bytes])?;
                    }
                } else {
                    super::with_read(rows_per_read * part.row_bytes, |scratch| {
                        for first in (0..part.rows).step_by(rows_per_read) {
                            let count = rows_per_read.min(part.rows - first);
                            let chunk = &mut scratch[..count * part.row_bytes];
                            let source = part.offset + (first * part.row_bytes) as u64;
                            self.read_at(source, chunk)?;
                            for (row, data) in chunk.chunks_exact(part.row_bytes).enumerate() {
                                let offset = (first + row) * pitch;
                                destination[offset..offset + part.row_bytes].copy_from_slice(data);
                            }
                        }
                        Some(())
                    })?;
                }
            }
            Some(())
        })().is_some();
        if result {
            COUNTS[2].fetch_add(native_bytes as u64, Relaxed);
        }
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
        const CHILD: &str = "VICTORY_TEST_STREAMED_DDS_CHILD";
        if std::env::var_os(CHILD).is_none() {
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "texture::converted::tests::streamed_source_upload_uses_dds_without_a_tiled_snapshot_and_expires_on_cpu_write"])
                .env(CHILD, "1").output().unwrap();
            assert!(output.status.success(), "{}\n{}", String::from_utf8_lossy(&output.stdout), String::from_utf8_lossy(&output.stderr));
            return;
        }
        use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::System::Memory::{CreateFileMappingW, FILE_MAP_WRITE, MapViewOfFile, PAGE_READWRITE, UnmapViewOfFile};
        use crate::texture::{Fingerprint, SampleRevision, UploadSample};
        use victory_formats::texture::Layout;
        let directory = tempfile::tempdir().unwrap();
        assert!(ROOT.set(Some(directory.path().to_path_buf())).is_ok(), "run this fixture separately");
        let reserved_before = CPU_SOURCE_RESERVATIONS[0].load(Relaxed);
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
                if i < 3 { assert!(provenance::key(&desc, 98, at, tiled.len(), 0..tiled.len()).is_none()); }
            }
            assert!(provenance::key(&desc, 98, at, tiled.len(), 0..tiled.len()).is_some(), "complete streamed source");
            assert!(Rows::from_source(&desc, 99, at, tiled.len(), tiled.len()).is_none(), "same-sized format has a different DDS header");
            provenance::finish_preparation();
            let cpu_pitch = layout.mips[0].width as usize * desc.element_bytes as usize + 7;
            let cpu_rows = layout.mips[0].height as usize;
            let cpu_row = cpu_pitch - 7;
            let cpu_span = (cpu_rows - 1) * cpu_pitch + cpu_row;
            let mut cpu = vec![0xa5; cpu_span + 16];
            assert!(copy_converted_texture_rows(&layout, 98, at, 0, 0,
                cpu.as_mut_ptr().add(8), cpu_span, cpu_pitch), "CPU consumer reads the admitted native rows");
            assert!(cpu[..8].iter().chain(&cpu[8 + cpu_span..]).all(|&byte| byte == 0xa5));
            for y in 0..cpu_rows {
                assert_eq!(&cpu[8 + y * cpu_pitch..8 + y * cpu_pitch + cpu_row], &linear[0][y * cpu_row..(y + 1) * cpu_row]);
                if y + 1 < cpu_rows {
                    assert!(cpu[8 + y * cpu_pitch + cpu_row..8 + (y + 1) * cpu_pitch].iter().all(|&byte| byte == 0xa5));
                }
            }
            assert!(crate::watch::published_revision(at, tiled.len()).is_some(), "complete guarded source");
            let (prepared_rows, _) = Rows::from_source(&desc, 98, at, tiled.len(), tiled.len()).unwrap();
            let (alias_rows, _) = Rows::from_source(&desc, 98, other, tiled.len(), tiled.len()).unwrap();
            assert!(matches!((&prepared_rows, &alias_rows), (Rows::Prepared(first), Rows::Prepared(second))
                if Arc::ptr_eq(first, second)), "streamed aliases share a single prepared DDS file");
            drop(alias_rows);
            drop(prepared_rows);
            assert_eq!(staging.refresh_timed(), 0, "converted upload must not read Xbox bytes");
            assert!(staging.last.lock().unwrap().hash.is_none());
            staging.once.store(true, Relaxed);
            staging.note_held();
            let held = copy.holds.lock().unwrap().clone();
            assert!(held.is_some_and(|held| held.hash.is_none() && held.guarded.is_some()),
                "native content retains revision-only evidence in the PC texture owner");
            assert!(crate::resource::texture_held(resource).is_none(), "diagnostics must not invent a tiled digest");
            assert!(!crate::texture::is_staged(resource), "one-shot native upload retires its cache ownership");
            assert!(crate::texture::unchanged_snapshot_copy(resource, 0, &copy, |_, _, observed|
                matches!(observed, crate::texture::HeldObservation::Revision(_))).unwrap(),
                "PC texture evidence survives removal from the staging cache");
            {
                let replacement = crate::texture::staging(resource, &copy, 0).unwrap();
                replacement.once.store(false, Relaxed);
                assert_eq!(replacement.refresh_timed(), 0);
                replacement.note_held();
                assert!(crate::texture::is_staged(resource), "regular native sampling retains its normal cache policy");
                staging.note_held();
                let cached = crate::texture::staging(resource, &copy, 0).unwrap();
                assert!(Arc::ptr_eq(&cached, &replacement), "a late old upload cannot retire replacement staging");
                crate::texture::unstage(resource);
            }
            for (i, (footprint, &rows)) in staging.geometry.footprints.iter().zip(&staging.geometry.rows).enumerate() {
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
            let damaged = tempfile::tempdir().unwrap();
            let file_name = format!("{}.dds", key.to_hex());
            let path = damaged.path().join(&file_name);
            std::fs::copy(directory.path().join(&file_name), &path).unwrap();
            let Rows::File(mut rows) = Rows::open_at(damaged.path(), &desc, None, &tiled).unwrap() else {
                panic!("expected a standalone DDS reader");
            };
            // Inject a short read after admission. Production readers keep
            // write sharing disabled for their whole lifetime.
            use windows_sys::Win32::Storage::FileSystem::{FILE_SHARE_READ, FILE_SHARE_WRITE};
            rows.file = OpenOptions::new().read(true).share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE).open(&path).unwrap();
            let mut rows = Rows::File(rows);
            let first_mip = &linear[0];
            let mut file = File::options().write(true).open(&path).unwrap();
            file.seek(SeekFrom::Start(148)).unwrap();
            file.write_all(&[first_mip[0] ^ 0xff]).unwrap();
            // Leave the first mip readable and fail after replacing some rows.
            file.set_len(148 + first_mip.len() as u64).unwrap();
            drop(file);
            {
                let _last = staging.last.lock().unwrap();
                let snapshot = || std::slice::from_raw_parts(staging.data, staging.bytes as usize).to_vec();
                let before = snapshot();
                let revision = crate::watch::published_revision(at, tiled.len()).unwrap();
                assert!(!staging.fill_converted_rows(&mut rows, false, revision));
                assert_eq!(snapshot(), before, "a partial DDS read must preserve the previous upload");
            }
            drop(rows);
            drop(staging);
            assert!(crate::texture::unchanged_snapshot_copy(resource, 0, &copy, |_, _, observed|
                matches!(observed, crate::texture::HeldObservation::Revision(_))).unwrap(),
                "PC content proof remains after the staging owner itself is dropped");
            let changed_mip = layout.offset(0, 0, 0, 0).unwrap() as usize;
            alias.Value.cast::<u8>().add(changed_mip).write_volatile(123);
            assert!(crate::texture::unchanged_snapshot_copy(resource, 0, &copy, |_, _, _| ()).is_none(),
                "an alias write expires revision-only content without digest polling");
            assert!(tracked.recheck(at as u64, tiled.len() as u64).is_none());
            assert!(provenance::key(&desc, 98, at, tiled.len(), 0..tiled.len()).is_none());
            cpu.fill(0xa5);
            assert!(!copy_converted_texture_rows(&layout, 98, at, 0, 0,
                cpu.as_mut_ptr().add(8), cpu_span, cpu_pitch), "changed sources require the ordinary CPU copy path");
            assert!(cpu.iter().all(|&byte| byte == 0xa5));
            provenance::finish_preparation();
            assert!(CPU_SOURCE_RESERVATIONS[0].load(Relaxed) > reserved_before,
                "the immutable DDS reader can be reused after alias invalidation");
            provenance::trim_prepared(true);
            assert_eq!(CPU_SOURCE_RESERVATIONS[0].load(Relaxed), reserved_before,
                "pressure releases idle immutable DDS readers and their reservations");
            let old = crate::texture::TRACK_PICKED_UPLOAD.replace(true);
            let staging = crate::texture::staging(resource, &copy, 0).unwrap();
            crate::texture::TRACK_PICKED_UPLOAD.set(old);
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
        let mut native = Rows::open_at(directory.path(), &desc, Some(61), &source).unwrap();
        let mut output = [55u8; 6];
        assert!(native.copy(0, 0, &mut output, 4));
        assert_eq!(output, [1, 2, 55, 55, 3, 4]);
        assert!(!native.copy(0, 0, &mut output[..5], 4));
        assert!(!native.copy(1, 0, &mut output, 4));
        assert!(Rows::open_at(directory.path(), &desc, Some(61), &[8u8; 4096]).is_none());
        assert!(Rows::open_at(directory.path(), &Desc { swizzle: Swizzle::SW_64KB_D, ..desc }, Some(61), &source).is_none());
        drop(native);
        File::options().write(true).open(path).unwrap().set_len(151).unwrap();
        assert!(Rows::open_at(directory.path(), &desc, Some(61), &source).is_none());
    }
}

pub(super) fn line(frames: f64) {
    let [restores, bytes, ns, reused, avoided] = PACKED_RESTORES.each_ref().map(|n| n.swap(0, Relaxed));
    if restores != 0 {
        tracing::info!("packed texture requests: {restores} console decodes bypassed, {reused} readers reused, {:.2} MiB reconstructed, {:.2} MiB extra scratch avoided, {:.2} ms/frame successful restore work",
            bytes as f64 / (1 << 20) as f64, avoided as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames));
    }
    crate::resource::upload_geometry_line();
    super::native_cache_line();
    let [copies, span, copy_ns, failed] = CPU_NATIVE_ROWS.each_ref().map(|n| n.swap(0, Relaxed));
    if copies + failed != 0 {
        tracing::info!("converted CPU row copies: {copies} completed, {failed} native copy failures, {:.2} MiB destination spans, {:.2} ms/frame; no tiled source reads on completed copies",
            span as f64 / (1 << 20) as f64, copy_ns as f64 / (1e6 * frames));
    }
    let [prepared, cold] = PREPARED_USES.each_ref().map(|n| n.swap(0, Relaxed));
    let deferred = DEFERRED_GPU_USES.swap(0, Relaxed);
    if prepared + cold + deferred != 0 {
        tracing::info!("converted row sources: {prepared} prepared file reuses, {cold} demand opens, {deferred} deferred reader reuses");
    }
    let opened = CPU_SOURCES[0].swap(0, Relaxed);
    let admission_ns = CPU_SOURCES[1].swap(0, Relaxed);
    let current = CPU_SOURCES[2].load(Relaxed);
    let peak = CPU_SOURCES[3].load(Relaxed);
    let deferred_reuses = DEFERRED_READER_REUSES.swap(0, Relaxed);
    if opened != 0 || current != 0 || deferred_reuses != 0 {
        tracing::info!("converted CPU sources: {opened} admitted, {deferred_reuses} deferred requests shared a reader, {:.2} ms/frame admission, {:.2} MiB retained metadata/buffers, {:.2} MiB lifetime peak capacity",
            admission_ns as f64 / (1e6 * frames), current as f64 / (1 << 20) as f64, peak as f64 / (1 << 20) as f64);
    }
    if opened != 0 || CPU_SOURCE_RESERVATIONS[0].load(Relaxed) != 0 {
        tracing::info!("converted source budget: {:.2} MiB reserved including admission, {:.2} MiB lifetime peak, {} MiB limit",
            CPU_SOURCE_RESERVATIONS[0].load(Relaxed) as f64 / (1 << 20) as f64,
            CPU_SOURCE_RESERVATIONS[1].load(Relaxed) as f64 / (1 << 20) as f64, CPU_SOURCE_LIMIT >> 20);
    }
    let [rebuilt, bytes, ns] = CPU_REBUILDS.each_ref().map(|n| n.swap(0, Relaxed));
    if rebuilt != 0 {
        tracing::info!("converted CPU reconstruction: {rebuilt} materializations, {:.2} MiB restored, {:.2} ms/frame",
            bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames));
    }
    provenance::line(frames);
    let [direct, avoided] = DIRECT.each_ref().map(|n| n.swap(0, Relaxed));
    if direct != 0 {
        tracing::info!("stream-provenanced PC textures: {direct} uploads, {:.2} MiB of tiled snapshots and hashing avoided", avoided as f64 / (1 << 20) as f64);
    }
    let [gaps, joined] = NATIVE_UPLOADS.each_ref().map(|n| n.swap(0, Relaxed));
    if gaps + joined != 0 {
        tracing::info!(skipped_dds_bytes = gaps, joined_reads = joined, "converted texture upload ranges");
    }
    let [hits, misses, bytes, ns] = COUNTS.each_ref().map(|n| n.swap(0, Relaxed));
    if hits + misses + bytes > 0 {
        tracing::info!("offline PC texture rows: {hits} hits, {misses} misses, {:.2} MiB copied, {:.2} ms/frame matching and reading",
            bytes as f64 / (1 << 20) as f64, ns as f64 / (1e6 * frames));
    }
}
