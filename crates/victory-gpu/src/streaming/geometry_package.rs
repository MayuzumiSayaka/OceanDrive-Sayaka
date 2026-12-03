//! Complete geometry requests prepared from verified linear buffer slices.

use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufReader, Read};
use std::os::windows::fs::FileExt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, OnceLock, Weak};
use std::sync::atomic::{AtomicU8, AtomicU32, AtomicU64, Ordering};
use std::time::{Duration, Instant};
use victory_formats::pc_geometry::{self, Location, Payload, Record, Shape};

use crate::mapped_index::{Map, Table, open as immutable_file};

const _: () = assert!(cfg!(target_endian = "little"));
const MAX_BYTES: u32 = 64 << 20;
const MAX_BACKINGS: u32 = 256;
static BACKINGS: AtomicU32 = AtomicU32::new(0);
static VERIFIED: AtomicU64 = AtomicU64::new(0);
static REUSED: AtomicU64 = AtomicU64::new(0);
type BackingKey = ([u8; 32], u64);

#[derive(Default)]
struct BackingIndex {
    live: HashMap<BackingKey, Weak<LiveBacking>>,
    recent: Vec<(Arc<LiveBacking>, Instant)>,
}

fn backings() -> std::sync::MutexGuard<'static, BackingIndex> {
    static LIVE: OnceLock<Mutex<BackingIndex>> = OnceLock::new();
    LIVE.get_or_init(Default::default).lock().unwrap_or_else(|e| e.into_inner())
}

fn retain_verified(backing: &Arc<LiveBacking>) {
    const LIMIT: usize = 32;
    let now = Instant::now();
    let retired = {
        let mut index = backings();
        if let Some((_, last)) = index.recent.iter_mut().find(|(recent, _)| Arc::ptr_eq(recent, backing)) {
            *last = now;
            return;
        }
        let retired = if index.recent.len() < LIMIT {
            None
        } else {
            let (oldest, _) = index.recent.iter().enumerate().min_by_key(|(_, (_, last))| *last).unwrap();
            Some(index.recent.swap_remove(oldest))
        };
        index.recent.push((backing.clone(), now));
        retired
    };
    drop(retired);
}

pub(crate) fn trim_geometry_backings(pressured: bool) {
    const IDLE: Duration = Duration::from_secs(5);
    let retired: Vec<_> = backings().recent.extract_if(.., |(_, last)| pressured || last.elapsed() >= IDLE).collect();
    drop(retired);
}

pub fn geometry_package_activity() -> (u32, u64, u64) {
    (BACKINGS.load(Ordering::Relaxed), VERIFIED.swap(0, Ordering::Relaxed), REUSED.swap(0, Ordering::Relaxed))
}

struct Package {
    root: PathBuf,
    records: Table<Record>,
    mixed: Table<Record>,
    locations: Option<Table<Location>>,
    payloads: Option<PackedPayloads>,
}

fn invalid(message: &'static str) -> io::Error { io::Error::new(io::ErrorKind::InvalidData, message) }

/// The caller supplies the exact layout of T and establishes that all its
/// field types accept arbitrary initialized bytes.
unsafe fn map_table<T, K: Ord, const WIDTH: usize>(
    file: File, expected: [u8; 16], mut key: impl FnMut(&[u8; WIDTH]) -> Option<K>,
) -> io::Result<Table<T>> {
    let bytes = file.metadata()?.len();
    let prefix = expected.len() as u64;
    let size = bytes.checked_sub(prefix).ok_or_else(|| invalid("incomplete geometry index"))?;
    if size % WIDTH as u64 != 0 || size / WIDTH as u64 > pc_geometry::MAX_PACKAGE_REQUESTS as u64 {
        return Err(invalid("invalid geometry index size"));
    }
    let map = Map::new(file, bytes as usize)?;
    let (header, payload) = map.bytes().split_at(expected.len());
    if header != expected { return Err(invalid("incompatible geometry index")); }
    let (rows, _) = payload.as_chunks::<WIDTH>();
    let mut previous = None;
    for row in rows {
        let current = key(row).ok_or_else(|| invalid("invalid geometry index record"))?;
        if previous.as_ref().is_some_and(|before| before >= &current) {
            return Err(invalid("invalid order in geometry index"));
        }
        previous = Some(current);
    }
    // SAFETY: the caller supplies the matching type. The mapped table
    // checks alignment and bounds and retains the read-only file.
    unsafe { map.table(expected.len(), rows.len()) }.ok_or_else(|| invalid("unaligned geometry index"))
}

impl Package {
    fn open(root: PathBuf) -> io::Result<Self> {
        let mut marker = BufReader::new(File::open(root.join(pc_geometry::COMPLETE))?);
        let mut version = [0; b"Ocean Drive geometry format 1\n".len()];
        marker.read_exact(&mut version)?;
        let packed = match &version {
            b"Ocean Drive geometry format 1\n" => false,
            b"Ocean Drive geometry format 2\n" => true,
            _ => return Err(invalid("incompatible geometry package marker")),
        };
        Self::open_files(root, packed)
    }

    fn open_files(root: PathBuf, packed: bool) -> io::Result<Self> {
        let records = Self::read_records(immutable_file(&root.join(pc_geometry::INDEX))?, pc_geometry::HEADER)?;
        let mixed = if packed {
            match immutable_file(&root.join(pc_geometry::MIXED_INDEX)) {
                Ok(file) => Self::read_records(file, pc_geometry::MIXED_HEADER)?,
                Err(error) if error.kind() == io::ErrorKind::NotFound => Table::Owned(Vec::new()),
                Err(error) => return Err(error),
            }
        } else { Table::Owned(Vec::new()) };
        let locations = match immutable_file(&root.join(pc_geometry::LOCATIONS)) {
            Ok(file) => Some(Self::read_locations(file)?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => None,
            Err(error) => return Err(error),
        };
        let payloads = packed.then(|| PackedPayloads::open(&root)).transpose()?;
        Ok(Self { root, records, mixed, locations, payloads })
    }

    fn read_records(file: File, expected: [u8; 16]) -> io::Result<Table<Record>> {
        let mixed = expected == pc_geometry::MIXED_HEADER;
        // SAFETY: Record's C layout matches the file and contains only integers and arrays.
        unsafe { map_table(file, expected, |bytes| {
            let record = Record::decode(bytes)?;
            let shape = record.shape;
            (shape.encoded <= MAX_BYTES && shape.decoded <= MAX_BYTES && shape.intermediate <= MAX_BYTES
                && (!mixed || shape.codec != 0)).then_some((shape, record.source))
        }) }
    }

    fn read_locations(file: File) -> io::Result<Table<Location>> {
        // SAFETY: Location's C layout matches the file and contains only integers.
        unsafe { map_table(file, pc_geometry::LOCATIONS_HEADER, Location::decode) }
    }
}

struct PackedPayloads {
    file: File,
    entries: Table<Payload>,
    verified: Box<[AtomicU8]>,
    mapped: OnceLock<Option<Arc<Map>>>,
}

const PAYLOAD_UNKNOWN: u8 = 0;
const PAYLOAD_VERIFIED: u8 = 1;
const PAYLOAD_CORRUPT: u8 = 2;
const PAYLOAD_VERIFYING: u8 = 3;
static PAYLOAD_VERIFY_GATES: [(Mutex<()>, Condvar); 64] = [const { (Mutex::new(()), Condvar::new()) }; 64];

impl PackedPayloads {
    fn open(root: &Path) -> io::Result<Self> {
        let file = immutable_file(&root.join(pc_geometry::PAYLOAD_FILE))?;
        let bytes = file.metadata()?.len();
        let index = immutable_file(&root.join(pc_geometry::PAYLOAD_INDEX))?;
        // SAFETY: Payload's C layout matches the file and contains only integers and arrays.
        let entries: Table<Payload> = unsafe { map_table(index, pc_geometry::PAYLOAD_HEADER, |entry| {
            let span = Payload::decode(entry);
            (span.len != 0 && span.len <= u64::from(MAX_BYTES)
                && span.offset.checked_add(span.len).is_some_and(|end| end <= bytes)).then_some(span.digest)
        }) }?;
        let verified = std::iter::repeat_with(|| AtomicU8::new(PAYLOAD_UNKNOWN)).take(entries.len()).collect();
        Ok(Self { file, entries, verified, mapped: OnceLock::new() })
    }

    fn entry(&self, digest: &[u8; 32], len: u64) -> io::Result<usize> {
        let index = self.entries.binary_search_by_key(digest, |entry| entry.digest)
            .map_err(|_| invalid("geometry payload missing from pack"))?;
        if self.entries[index].len != len { return Err(invalid("geometry payload size mismatch")); }
        Ok(index)
    }

    fn admit(&'static self, digest: &[u8; 32], len: u64) -> io::Result<GeometryBacking> {
        let index = self.entry(digest, len)?;
        let span = self.entries[index];
        let state = &self.verified[index];
        let mut status = state.load(Ordering::Acquire);
        if matches!(status, PAYLOAD_UNKNOWN | PAYLOAD_VERIFYING) {
            let (gate, ready) = &PAYLOAD_VERIFY_GATES[index % PAYLOAD_VERIFY_GATES.len()];
            let mut guard = gate.lock().unwrap_or_else(|e| e.into_inner());
            while state.load(Ordering::Relaxed) == PAYLOAD_VERIFYING {
                guard = ready.wait(guard).unwrap_or_else(|e| e.into_inner());
            }
            status = state.load(Ordering::Relaxed);
            if status == PAYLOAD_UNKNOWN {
                state.store(PAYLOAD_VERIFYING, Ordering::Relaxed);
                drop(guard);
                // Only this entry stays busy during I/O. Other entries can
                // start reads even if they share its notification gate.
                let verified = verify_packed_span(&self.file, span);
                let _publish = gate.lock().unwrap_or_else(|e| e.into_inner());
                let result = match &verified {
                    Ok(true) => PAYLOAD_VERIFIED,
                    Ok(false) => PAYLOAD_CORRUPT,
                    Err(_) => PAYLOAD_UNKNOWN,
                };
                state.store(result, Ordering::Release);
                ready.notify_all();
                // I/O errors leave this entry available for a later retry.
                if !verified? { return Err(invalid("geometry payload digest mismatch")); }
                VERIFIED.fetch_add(len, Ordering::Relaxed);
                return Ok(GeometryBacking(GeometrySource::Packed { owner: self, span }));
            }
        }
        if status == PAYLOAD_CORRUPT { return Err(invalid("geometry payload digest mismatch")); }
        REUSED.fetch_add(1, Ordering::Relaxed);
        Ok(GeometryBacking(GeometrySource::Packed { owner: self, span }))
    }

    fn bytes(&self) -> Option<&[u8]> {
        self.mapped.get_or_init(|| map_payload(&self.file)).as_deref().map(Map::bytes)
    }
}

fn map_payload(file: &File) -> Option<Arc<Map>> {
    let len = usize::try_from(file.metadata().ok()?.len()).ok()?;
    if len == 0 || len > isize::MAX as usize { return None; }
    Map::new(file.try_clone().ok()?, len).ok()
}

fn read_at(file: &File, mut offset: u64, mut output: &mut [u8]) -> io::Result<()> {
    while !output.is_empty() {
        let read = file.seek_read(output, offset)?;
        if read == 0 { return Err(io::ErrorKind::UnexpectedEof.into()); }
        output = &mut output[read..];
        offset += read as u64;
    }
    Ok(())
}

fn verify_packed_span(file: &File, span: Payload) -> io::Result<bool> {
    let mut hash = blake3::Hasher::new();
    let mut scratch = vec![0; (span.len as usize).min(64 << 10)];
    let mut offset = span.offset;
    let mut left = span.len as usize;
    while left != 0 {
        let n = left.min(scratch.len());
        read_at(file, offset, &mut scratch[..n])?;
        hash.update(&scratch[..n]);
        left -= n;
        offset += n as u64;
    }
    Ok(hash.finalize().as_bytes() == &span.digest)
}

fn package() -> Option<&'static Package> {
    static PACKAGE: OnceLock<Option<Package>> = OnceLock::new();
    PACKAGE.get_or_init(|| {
        let root = std::env::var_os("VICTORY_PC_GEOMETRY").filter(|value| !value.is_empty()).map(PathBuf::from)?;
        match Package::open(root) {
            Ok(package) => {
                let index_bytes = std::mem::size_of_val(&*package.records)
                    + std::mem::size_of_val(&*package.mixed)
                    + package.locations.as_deref().map_or(0, std::mem::size_of_val)
                    + package.payloads.as_ref().map_or(0, |pack| std::mem::size_of_val(&*pack.entries));
                let verification_bytes = package.payloads.as_ref().map_or(0, |pack| std::mem::size_of_val(&*pack.verified));
                tracing::info!(requests = package.records.len(), mixed = package.mixed.len(),
                    mapped_record_bytes = index_bytes, private_verification_bytes = verification_bytes,
                    "offline PC geometry package loaded");
                Some(package)
            }
            Err(error) => { tracing::warn!(%error, "offline PC geometry package unavailable"); None }
        }
    }).as_ref()
}

pub fn prepare_converted_geometry() -> bool {
    package().is_some_and(|package| !package.records.is_empty() || !package.mixed.is_empty())
}

/// Reopen converter output through the runtime reader before publishing it.
pub fn verify_geometry_package_indexes(root: &Path) -> io::Result<(usize, usize)> {
    let package = Package::open_files(root.to_path_buf(), true)?;
    let payloads = package.payloads.as_ref().ok_or_else(|| invalid("missing geometry payload pack"))?;
    let locations = package.locations.as_deref().ok_or_else(|| invalid("missing geometry locations"))?;
    for record in package.records.iter().chain(package.mixed.iter()) {
        if locations.binary_search_by_key(&record.shape, |location| location.shape).is_err() {
            return Err(invalid("geometry request has no archive location"));
        }
        if record.shape.codec != 0 {
            payloads.entry(&record.payload, u64::from(record.shape.decoded))?;
        }
    }
    Ok((package.records.len(), package.mixed.len()))
}

pub fn geometry_request_available(shape: Shape, offset: u64) -> bool {
    package().is_some_and(|package| match &package.locations {
        Some(locations) => locations.binary_search(&Location { shape, offset }).is_ok(),
        None => [&package.records, &package.mixed].iter()
            .any(|records| records.binary_search_by_key(&shape, |record| record.shape).is_ok()),
    })
}

#[derive(Clone, Copy)]
pub struct PackedGeometrySource { package: &'static Package, record: &'static Record, linear: bool }

/// A transient view of an exact match from the admitted package index.
pub fn packed_geometry_source<E>(
    shape: Shape,
    hash_input: impl FnOnce(&mut blake3::Hasher) -> Result<(), E>,
) -> Result<Option<PackedGeometrySource>, E> {
    let Some(package) = package() else { return Ok(None) };
    let mut hash = blake3::Hasher::new();
    hash.update(pc_geometry::HASH_DOMAIN);
    hash.update(&shape.encode());
    hash_input(&mut hash)?;
    let key = (shape, *hash.finalize().as_bytes());
    for (records, linear) in [(&package.records, true), (&package.mixed, false)] {
        if let Ok(index) = records.binary_search_by_key(&key, |record| (record.shape, record.source)) {
            return Ok(Some(PackedGeometrySource { package, record: &records[index], linear }));
        }
    }
    Ok(None)
}

impl PackedGeometrySource {
    pub fn can_defer_linear(self) -> bool { self.linear }

    fn backing_key(self) -> BackingKey {
        (self.record.payload, u64::from(self.record.shape.decoded))
    }

    fn backing_slot(self) -> io::Result<Arc<LiveBacking>> {
        let id = self.backing_key();
        loop {
            let mut index = backings();
            if let Some(backing) = index.live.get(&id).and_then(Weak::upgrade) { return Ok(backing); }
            let lease = match BackingLease::take() {
                Ok(lease) => lease,
                Err(error) => {
                    // An active page recipe takes priority over a cache-only
                    // file. Let it close before retrying the shared limit.
                    let Some(idle) = index.recent.iter().position(|(source, _)| Arc::strong_count(source) == 1)
                    else { return Err(error); };
                    let retired = index.recent.swap_remove(idle);
                    drop(index);
                    drop(retired);
                    continue;
                }
            };
            if index.live.len() >= MAX_BACKINGS as usize {
                index.live.retain(|_, source| source.strong_count() != 0);
            }
            let backing = Arc::new(LiveBacking {
                file: OnceLock::new(), verify: Mutex::new(()), len: id.1, _lease: lease,
            });
            index.live.insert(id, Arc::downgrade(&backing));
            return Ok(backing);
        }
    }

    /// Verify immutable geometry before a page owner records it as backing.
    /// The admitted handle, not a RAM copy, keeps the verified bytes alive.
    pub fn admit(self) -> io::Result<GeometryBacking> {
        if let Some(payloads) = &self.package.payloads {
            let (digest, len) = self.backing_key();
            return payloads.admit(&digest, len);
        }
        let backing = self.backing_slot()?;
        if backing.file.get().is_some() {
            REUSED.fetch_add(1, Ordering::Relaxed);
        } else {
            let _verify = backing.verify.lock().unwrap_or_else(|e| e.into_inner());
            if backing.file.get().is_none() {
                let file = self.verify_file(backing.len)?;
                let _ = backing.file.set(Mutex::new(file));
                VERIFIED.fetch_add(backing.len, Ordering::Relaxed);
            } else {
                REUSED.fetch_add(1, Ordering::Relaxed);
            }
        }
        retain_verified(&backing);
        Ok(GeometryBacking(GeometrySource::Legacy(backing)))
    }

    fn open_file(self, len: u64) -> io::Result<File> {
        let key = blake3::Hash::from_bytes(self.record.payload);
        let file = immutable_file(&self.package.root.join(format!("{key}.bin")))?;
        if file.metadata()?.len() != len { return Err(invalid("geometry payload size mismatch")); }
        Ok(file)
    }

    fn verify_file(self, len: u64) -> io::Result<File> {
        let mut file = self.open_file(len)?;
        let mut left = len as usize;
        let mut hash = blake3::Hasher::new();
        let mut buffer = vec![0; left.min(64 << 10)];
        while left != 0 {
            let bytes = left.min(buffer.len());
            file.read_exact(&mut buffer[..bytes])?;
            hash.update(&buffer[..bytes]);
            left -= bytes;
        }
        if hash.finalize().as_bytes() != &self.record.payload { return Err(invalid("geometry payload digest mismatch")); }
        Ok(file)
    }
}

struct BackingLease;

impl BackingLease {
    fn take() -> io::Result<Self> {
        BACKINGS.fetch_update(Ordering::AcqRel, Ordering::Relaxed, |count| (count < MAX_BACKINGS).then_some(count + 1))
            .map_err(|_| io::ErrorKind::WouldBlock)?;
        Ok(Self)
    }
}

impl Drop for BackingLease {
    fn drop(&mut self) { BACKINGS.fetch_sub(1, Ordering::Relaxed); }
}

struct LiveBacking {
    file: OnceLock<Mutex<File>>,
    verify: Mutex<()>,
    len: u64,
    _lease: BackingLease,
}

/// One immutable view for raw geometry recipes sourced from the same
/// DirectStorage archive. Constructing the owner does not map the file.
pub struct RawGeometryArchive {
    file: File,
    view: OnceLock<(Arc<Map>, BackingLease)>,
    opening: Mutex<()>,
}

impl RawGeometryArchive {
    pub fn pin(file: &File) -> io::Result<Self> {
        use std::os::windows::io::{AsRawHandle, FromRawHandle};
        use windows_sys::Win32::Foundation::{GENERIC_READ, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::Storage::FileSystem::{FILE_SHARE_READ, ReOpenFile};
        // SAFETY: this is a live file handle. Reopen the same file without
        // write or delete sharing so the mapped bytes remain immutable.
        let handle = unsafe { ReOpenFile(file.as_raw_handle(), GENERIC_READ, FILE_SHARE_READ, 0) };
        if handle == INVALID_HANDLE_VALUE { return Err(io::Error::last_os_error()); }
        // SAFETY: the new handle is exclusively owned here.
        let file = unsafe { File::from_raw_handle(handle) };
        Ok(Self { file, view: OnceLock::new(), opening: Mutex::new(()) })
    }

    pub fn borrow_range(&self, offset: u64, len: usize) -> Option<&[u8]> {
        if self.view.get().is_none() {
            let _opening = self.opening.lock().unwrap_or_else(|e| e.into_inner());
            if self.view.get().is_none() {
                let lease = BackingLease::take().ok()?;
                self.view.set((map_payload(&self.file)?, lease)).ok()?;
            }
        }
        let from = usize::try_from(offset).ok()?;
        self.view.get()?.0.bytes().get(from..from.checked_add(len)?)
    }

    /// Reuse a view already opened for another consumer. A failed mapped
    /// copy leaves the caller free to retry through positioned file I/O.
    pub fn read_mapped(&self, offset: u64, output: &mut [u8]) -> bool {
        self.view.get().is_some_and(|(view, _)| copy_mapped(view, offset, output))
    }
}

fn copy_mapped(view: &Map, offset: u64, output: &mut [u8]) -> bool {
    let Ok(from) = usize::try_from(offset) else { return false; };
    let Some(end) = from.checked_add(output.len()) else { return false; };
    let Some(bytes) = view.bytes().get(from..end) else { return false; };
    crate::host::read_kernel(bytes.as_ptr(), output.as_mut_ptr(), output.len())
}

pub struct GeometryBacking(GeometrySource);

enum GeometrySource {
    Legacy(Arc<LiveBacking>),
    Packed { owner: &'static PackedPayloads, span: Payload },
}

impl GeometryBacking {
    pub fn has_positioned_reads(&self) -> bool {
        matches!(&self.0, GeometrySource::Packed { .. })
    }

    /// View bytes from an already verified packed record. The file is
    /// read-only for the lifetime of its shared view.
    pub fn borrow_range(&self, offset: usize, len: usize) -> Option<&[u8]> {
        let GeometrySource::Packed { owner, span } = &self.0 else { return None };
        if (offset.checked_add(len)? as u64) > span.len { return None; }
        let from = usize::try_from(span.offset).ok()?.checked_add(offset)?;
        owner.bytes()?.get(from..from.checked_add(len)?)
    }

    pub fn read_range(&self, offset: u64, output: &mut [u8]) -> io::Result<()> {
        let len = match &self.0 {
            GeometrySource::Legacy(backing) => backing.len,
            GeometrySource::Packed { span, .. } => span.len,
        };
        if offset.checked_add(output.len() as u64).is_none_or(|end| end > len) {
            return Err(invalid("geometry read outside payload"));
        }
        match &self.0 {
            GeometrySource::Legacy(backing) => {
                let file = backing.file.get().expect("admitted geometry has a verified handle")
                    .lock().unwrap_or_else(|e| e.into_inner());
                read_at(&file, offset, output)
            }
            GeometrySource::Packed { owner, span } => {
                let offset = span.offset + offset;
                if owner.mapped.get().and_then(Option::as_deref).is_some_and(|view| copy_mapped(view, offset, output)) {
                    return Ok(());
                }
                read_at(&owner.file, offset, output)
            }
        }
    }
}
