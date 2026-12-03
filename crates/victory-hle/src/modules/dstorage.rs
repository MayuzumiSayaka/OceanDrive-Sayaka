//! The console's DirectStorage (`XCRDAPI.dll`): a factory that opens files
//! and creates request queues and status arrays the title polls. Its
//! interfaces have grown since 2020 (new interface ids, new slots); the
//! slots here are the ones the title calls, read from its call
//! sites. Slots nobody has needed yet log their offset.
//!
//! A request starts once it is submitted, not before: the title maps the
//! pages a batch is read into, and fills in their page lists, in its own
//! submit (`submit`).
//!
//! Submitted requests of every queue run on one pool of workers, as the
//! console's hardware runs them: in parallel, started in queue order,
//! queues served by weighted round robin over their priorities (about 10x
//! per level, counted in bytes), with at most the staging buffer's worth of
//! temporary input, intermediate, output and codec scratch in flight. Each
//! request reads its source (a file or
//! memory), inflates zlib data and/or unpacks BCPack data, and writes the
//! destination (an address, or physical pages). Completion is what stays
//! in order: a status entry is written once every request enqueued before
//! it on its queue has finished, with the first failure (in queue order)
//! since the previous status entry, or success.
#![allow(non_snake_case)]
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::borrow::Cow;
use std::collections::{BTreeMap, HashMap, VecDeque};
mod errors;

use std::ffi::{CStr, CString, c_char, c_void};
use std::os::windows::fs::FileExt;
use std::os::windows::io::FromRawHandle;
use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, Weak};

use victory_formats::bcpack::{self, Tables};

use super::xasync::{E_INVALIDARG, E_NOTIMPL, E_PENDING};
use super::xgameruntime::{Guid, HRESULT, Methods, Object, S_OK, add_ref, missing, put};
use crate::{HleModule, hle_export};

/// The factory interface the title asks for.
const FACTORY: Guid = Guid::new(
    0x6295_9d11,
    0xd45f,
    0x4884,
    [0xa0, 0xa3, 0xf7, 0x86, 0x2e, 0xa2, 0x43, 0xae],
);
const E_NOINTERFACE: HRESULT = 0x8000_4002_u32 as i32;
const E_OUTOFMEMORY: HRESULT = 0x8007_000E_u32 as i32;
/// `HRESULT_FROM_WIN32(ERROR_HANDLE_EOF)`: the source ends early.
const END_OF_FILE: HRESULT = 0x8007_0026_u32 as i32;
/// `HRESULT_FROM_WIN32(ERROR_INVALID_DATA)`: a bad compressed stream.
const INVALID_DATA: HRESULT = 0x8007_000D_u32 as i32;

type Out = *mut *mut c_void;

static FACTORY_OBJECT: Object = Object::new("dstorage factory", &FACTORY_VTABLE);

pub extern "system" fn DStorageGetFactory(iid: *const Guid, out: Out) -> HRESULT {
    // SAFETY: the title passes a GUID (null tolerated).
    match unsafe { iid.as_ref() } {
        Some(&iid) if iid == FACTORY => {
            put(out, std::ptr::from_ref(&FACTORY_OBJECT).cast_mut().cast())
        }
        iid => {
            tracing::warn!(iid = ?iid.map(Guid::to_string), "DStorageGetFactory: unknown interface");
            E_NOINTERFACE
        }
    }
}

/// One of our objects with state: the runtime's object header (method
/// table first), a reference count, then `T`.
#[repr(C)]
struct Instance<T> {
    base: Object,
    refs: AtomicU32,
    state: T,
}

impl<T> Instance<T> {
    fn create(base: Object, state: T) -> *mut c_void {
        Box::into_raw(Box::new(Instance {
            base,
            refs: AtomicU32::new(1),
            state,
        }))
        .cast()
    }
}

extern "system" fn add_ref_instance<T>(this: *const Instance<T>) -> u32 {
    // SAFETY: an instance we created and the title still holds.
    unsafe { &*this }.refs.fetch_add(1, Ordering::Relaxed) + 1
}

extern "system" fn release<T>(this: *mut Instance<T>) -> u32 {
    // SAFETY: as above.
    let left = unsafe { &*this }.refs.fetch_sub(1, Ordering::AcqRel) - 1;
    if left == 0 {
        // SAFETY: the last reference; created by `Instance::create`.
        drop(unsafe { Box::from_raw(this) });
    }
    left
}

fn iid_text(iid: *const Guid) -> String {
    // SAFETY: the title passes a GUID (null tolerated).
    unsafe { iid.as_ref() }.map_or_else(|| "null".into(), Guid::to_string)
}

/// `HRESULT_FROM_WIN32` of a host error.
fn from_win32(error: &std::io::Error) -> HRESULT {
    error
        .raw_os_error()
        .map_or(E_INVALIDARG, |e| (0x8007_0000 | (e as u32 & 0xffff)) as i32)
}

// The factory.

type Factory = *const Object;

/// Opens `path` for reading; the file object owns the handle.
extern "system" fn open_file(_: Factory, path: *const u16, iid: *const Guid, out: Out) -> HRESULT {
    const GENERIC_READ: u32 = 0x8000_0000;
    const FILE_SHARE_READ: u32 = 1;
    const OPEN_EXISTING: u32 = 3;
    if path.is_null() {
        return E_INVALIDARG;
    }
    // Goes through `files`, so paths on our virtual drives work too.
    let handle = super::files::CreateFileW(
        path,
        GENERIC_READ,
        FILE_SHARE_READ,
        std::ptr::null(),
        OPEN_EXISTING,
        0,
        std::ptr::null_mut(),
    );
    // SAFETY: the title passes a NUL-terminated path.
    let name = unsafe {
        let len = (0..).take_while(|&i| *path.add(i) != 0).count();
        String::from_utf16_lossy(std::slice::from_raw_parts(path, len))
    };
    if handle as isize == -1 {
        let error = std::io::Error::last_os_error();
        tracing::warn!(path = name, %error, "dstorage: opening a file failed");
        return from_win32(&error);
    }
    let kept = name.clone();
    tracing::info!(path = name, iid = iid_text(iid), "dstorage: file opened");
    // SAFETY: a handle we just opened and nobody else owns.
    let file = unsafe { std::fs::File::from_raw_handle(handle) };
    let files = Files::new(file, Io::chosen());
    let prompt_archive = std::path::Path::new(&kept)
        .file_name().and_then(|name| name.to_str())
        .is_some_and(|name| name.eq_ignore_ascii_case("data.rpf"));
    let geometry_file = if stream_log::geometry_on() {
        static NEXT: AtomicU64 = AtomicU64::new(1);
        let id = NEXT.fetch_add(1, Ordering::Relaxed);
        if id <= victory_formats::pc_geometry::MAX_FILES as u64 {
            let wide = kept.encode_utf16().collect::<Vec<_>>();
            let host_path = super::files::translate(&wide)
                .map_or_else(|| kept.clone(), |host| String::from_utf16_lossy(&host[..host.len() - 1]));
            stream_log::line(format_args!("GF\t{id}\t{host_path}"));
            victory_gpu::install_geometry_capture(stream_log::geometry);
            id
        } else { 0 }
    } else { 0 };
    let file = Instance::create(Object::new("dstorage file", &FILE_VTABLE), File {
        files, name: kept.clone(), prompt_archive, geometry_file, packed: Mutex::default(),
        geometry: Mutex::default(), raw_geometry: Mutex::default(),
    });
    if stream_log::on() {
        stream_log::line(format_args!("F\t{:x}\t{kept}", file as usize));
    }
    put(out, file)
}

/// `(capacity, name, iid, out)`.
extern "system" fn create_status_array(
    _: Factory,
    capacity: u32,
    name: *const c_char,
    iid: *const Guid,
    out: Out,
) -> HRESULT {
    tracing::info!(
        capacity,
        name = text(name),
        iid = iid_text(iid),
        "dstorage: status array"
    );
    let entries = (0..capacity).map(|_| AtomicI32::new(S_OK)).collect();
    let written = (0..capacity).map(|_| AtomicU64::new(0)).collect();
    let array = Instance::create(
        Object::new("dstorage status array", &STATUS_VTABLE),
        StatusArray { entries, written },
    );
    put(out, array)
}

/// The queue's description: as in 2020 (source type, capacity, priority,
/// name), plus a field the title sets to 1.
#[repr(C)]
#[derive(Clone, Copy)]
struct QueueDesc {
    source_type: u64,
    capacity: u16,
    priority: i8,
    name: *const c_char,
    unknown: u64,
}

extern "system" fn create_queue(
    _: Factory,
    desc: *const QueueDesc,
    iid: *const Guid,
    out: Out,
) -> HRESULT {
    // SAFETY: the title passes its description (null tolerated).
    let Some(desc) = (unsafe { desc.as_ref() }) else {
        return E_INVALIDARG;
    };
    let name = text(desc.name);
    tracing::info!(
        source = desc.source_type,
        capacity = desc.capacity,
        priority = desc.priority,
        name,
        unknown = desc.unknown,
        iid = iid_text(iid),
        "dstorage: queue"
    );
    let Some(scheduler) = scheduler() else {
        return E_OUTOFMEMORY;
    };
    let mut lanes = scheduler.lock();
    let id = lanes.next_id;
    lanes.next_id += 1;
    let lane = Lane::new(desc.priority, desc.capacity);
    let errors = lane.errors.clone();
    lanes.lanes.insert(id, lane);
    drop(lanes);
    put(
        out,
        Instance::create(Object::new("dstorage queue", &QUEUE_VTABLE), Queue {
            id, source_type: desc.source_type, capacity: desc.capacity, priority: desc.priority,
            name: (!desc.name.is_null()).then(|| CString::new(name).unwrap()), errors,
        }),
    )
}

/// The title asks for 32 MiB and stops if this fails. Give PC worker threads
/// enough staging headroom (default 256 MiB) so multi-MB RPF chunks don't
/// starve the remaining cores.
extern "system" fn set_staging_buffer_size(_: Factory, size: u32) -> HRESULT {
    static FLOOR_MB: std::sync::OnceLock<u64> = std::sync::OnceLock::new();
    let floor = *FLOOR_MB.get_or_init(|| {
        std::env::var("VICTORY_DSTORAGE_STAGING_MB")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
            .unwrap_or(256)
    }) << 20;
    tracing::info!(size, floor, "dstorage: staging buffer size");
    let Some(scheduler) = scheduler() else { return E_OUTOFMEMORY; };
    scheduler.lock().staging = u64::from(size).max(floor);
    scheduler.work.notify_one();
    S_OK
}

fn text(name: *const c_char) -> String {
    if name.is_null() {
        return String::new();
    }
    // SAFETY: a NUL-terminated name from the title.
    unsafe { CStr::from_ptr(name) }
        .to_string_lossy()
        .into_owned()
}

static FACTORY_VTABLE: Methods<16> = Methods([
    missing::<0> as *const (),
    add_ref as *const (),
    add_ref as *const (),
    missing::<3> as *const (),            // 0x18 (2020: queue creation)
    open_file as *const (),               // 0x20
    create_status_array as *const (),     // 0x28
    missing::<6> as *const (),            // 0x30 (2020: CPU affinity)
    missing::<7> as *const (),            // 0x38 (2020: debug flags)
    set_staging_buffer_size as *const (), // 0x40
    missing::<9> as *const (),
    create_queue as *const (), // 0x50
    missing::<11> as *const (),
    missing::<12> as *const (),
    missing::<13> as *const (),
    missing::<14> as *const (),
    missing::<15> as *const (),
]);

// Files.

struct File {
    files: Files,
    name: String,
    prompt_archive: bool,
    geometry_file: u64,
    /// Valid only for the lifetime of this read-shared Windows file handle.
    packed: Mutex<FileProbes<victory_gpu::PackedTextureSource>>,
    geometry: Mutex<FileProbes<victory_gpu::PackedGeometrySource>>,
    raw_geometry: Mutex<Weak<victory_gpu::RawGeometryArchive>>,
}

enum ReadSource {
    File(usize),
    Private(victory_gpu::PrivateRange),
}

impl ReadSource {
    fn private(&self) -> Option<&victory_gpu::PrivateRange> {
        match self { Self::Private(source) => Some(source), Self::File(_) => None }
    }

    fn file_name(&self) -> Option<&str> {
        let Self::File(address) = self else { return None };
        // SAFETY: this request owns a reference to this file instance.
        Some(unsafe { &*(*address as *const Instance<File>) }.state.name.as_str())
    }
}

impl Drop for ReadSource {
    fn drop(&mut self) {
        if let Self::File(address) = self {
            release(*address as *mut Instance<File>);
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
struct PackedFileRead {
    offset: u64,
    encoded: u32,
    intermediate: u32,
    decoded: u32,
    codec: u8,
}

impl PackedFileRead {
    fn from_request(request: &Request) -> Self {
        let codec = (request.options & (ZLIB | BCPACK)) as u8;
        let decoded = if codec == 0 { request.source_size } else { request.destination_size };
        Self { offset: request.offset, encoded: request.source_size, decoded, codec,
            intermediate: if request.options & ZLIB != 0 && request.options & BCPACK != 0 { request.intermediate_size } else { 0 } }
    }

    fn shape(self) -> victory_formats::pc_geometry::Shape {
        victory_formats::pc_geometry::Shape { codec: self.codec, encoded: self.encoded, intermediate: self.intermediate, decoded: self.decoded }
    }
}

static PACKED_FILE_ENTRIES: AtomicU32 = AtomicU32::new(0);
static PACKED_FILE_REUSES: AtomicU64 = AtomicU64::new(0);
static PACKED_COMBINED_REUSES: AtomicU64 = AtomicU64::new(0);
static PACKED_MISS_ENTRIES: AtomicU32 = AtomicU32::new(0);
static PACKED_MISS_REUSES: AtomicU64 = AtomicU64::new(0);
static PC_GEOMETRY_READS: AtomicU64 = AtomicU64::new(0);
static PC_GEOMETRY_BYTES: AtomicU64 = AtomicU64::new(0);
static PC_GEOMETRY_REUSES: AtomicU64 = AtomicU64::new(0);
static PC_GEOMETRY_REFUSED: AtomicU64 = AtomicU64::new(0);
static PC_GEOMETRY_MIXED: AtomicU64 = AtomicU64::new(0);
static GEOMETRY_MISS_ENTRIES: AtomicU32 = AtomicU32::new(0);
static GEOMETRY_MISS_REUSES: AtomicU64 = AtomicU64::new(0);

struct FileProbes<T> {
    found: HashMap<PackedFileRead, T>,
    missing: VecDeque<PackedFileRead>,
}

impl<T> Default for FileProbes<T> {
    fn default() -> Self { Self { found: HashMap::new(), missing: VecDeque::new() } }
}

fn remember_packed<T>(cache: &Mutex<FileProbes<T>>, range: PackedFileRead, source: T) {
    if let Ok(mut packed) = cache.try_lock() {
        insert_packed(&mut packed.found, range, source);
    }
}

fn remember_packed_miss<T>(cache: &Mutex<FileProbes<T>>, range: PackedFileRead, total: &AtomicU32) {
    const LIMIT_PER_FILE: usize = 64;
    const LIMIT_TOTAL: u32 = 2048;
    let Ok(mut cache) = cache.try_lock() else { return };
    if cache.missing.contains(&range) { return; }
    if cache.missing.len() == LIMIT_PER_FILE {
        cache.missing.pop_front();
    } else if total.fetch_update(Ordering::AcqRel, Ordering::Relaxed,
        |used| (used < LIMIT_TOTAL).then_some(used + 1)).is_err()
    {
        return;
    }
    cache.missing.push_back(range);
}

fn insert_packed<T>(packed: &mut HashMap<PackedFileRead, T>, range: PackedFileRead, source: T) {
    const LIMIT_PER_FILE: usize = 1024;
    const LIMIT_TOTAL: u32 = 16 * 1024;
    if packed.len() < LIMIT_PER_FILE
        && let std::collections::hash_map::Entry::Vacant(entry) = packed.entry(range)
        && PACKED_FILE_ENTRIES.fetch_update(Ordering::AcqRel, Ordering::Relaxed,
            |used| (used < LIMIT_TOTAL).then_some(used + 1)).is_ok()
    {
        entry.insert(source);
    }
}

impl File {
    fn raw_geometry_archive(&self) -> Option<Arc<victory_gpu::RawGeometryArchive>> {
        let mut recorded = self.raw_geometry.lock().unwrap_or_else(|error| error.into_inner());
        if let Some(archive) = recorded.upgrade() { return Some(archive); }
        let archive = Arc::new(victory_gpu::RawGeometryArchive::pin(&self.files.first).ok()?);
        *recorded = Arc::downgrade(&archive);
        Some(archive)
    }

    fn geometry_probe(&self, range: PackedFileRead) -> Option<Option<victory_gpu::PackedGeometrySource>> {
        let cache = self.geometry.try_lock().ok()?;
        if let Some(&source) = cache.found.get(&range) {
            return Some(Some(source));
        }
        if cache.missing.contains(&range) {
            GEOMETRY_MISS_REUSES.fetch_add(1, Ordering::Relaxed);
            return Some(None);
        }
        None
    }

    fn remember_geometry(&self, range: PackedFileRead, source: victory_gpu::PackedGeometrySource) {
        remember_packed(&self.geometry, range, source);
    }

    /// Record only a completed digest comparison against the immutable
    /// package index. An I/O error or temporary refusal is retryable.
    fn remember_geometry_miss(&self, range: PackedFileRead) {
        remember_packed_miss(&self.geometry, range, &GEOMETRY_MISS_ENTRIES);
    }

    fn packed_texture_probe(&self, range: PackedFileRead) -> (Option<victory_gpu::PackedTextureSource>, bool) {
        let Ok(packed) = self.packed.try_lock() else { return (None, false); };
        if let Some(&found) = packed.found.get(&range) { return (Some(found), false); }
        (None, packed.missing.contains(&range))
    }
}

impl Drop for File {
    fn drop(&mut self) {
        let geometry = self.geometry.get_mut().unwrap_or_else(|e| e.into_inner());
        let packed = self.packed.get_mut().unwrap_or_else(|e| e.into_inner());
        let entries = packed.found.len() + geometry.found.len();
        PACKED_FILE_ENTRIES.fetch_sub(entries as u32, Ordering::AcqRel);
        PACKED_MISS_ENTRIES.fetch_sub(packed.missing.len() as u32, Ordering::AcqRel);
        GEOMETRY_MISS_ENTRIES.fetch_sub(geometry.missing.len() as u32, Ordering::AcqRel);
    }
}

/// How files are read (`VICTORY_DSTORAGE_IO`).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Io {
    /// `one`: all workers through the one handle, as before. The host does
    /// the reads of a handle one after the other.
    One,
    /// `handles`: a handle for each worker.
    Handles,
    /// `overlapped`: one handle, whose reads the host does side by side.
    Overlapped,
    /// `direct`: a handle for each worker, past the host's file cache.
    Direct,
}

impl Io {
    fn chosen() -> Io {
        static CHOSEN: OnceLock<Io> = OnceLock::new();
        *CHOSEN.get_or_init(|| {
            let io = match std::env::var("VICTORY_DSTORAGE_IO").as_deref().map(str::trim) {
                Ok("one") => Io::One,
                Ok("handles") => Io::Handles,
                Ok("overlapped") => Io::Overlapped,
                Ok("direct") => Io::Direct,
                _ => Io::DEFAULT,
            };
            tracing::info!(?io, "dstorage: how files are read (VICTORY_DSTORAGE_IO)");
            io
        })
    }

    const DEFAULT: Io = Io::Handles;
}

/// A file as the workers read it: the handle the title opened, and those
/// made from it when a worker first reads.
struct Files {
    first: Arc<std::fs::File>,
    others: Box<[OnceLock<Option<std::fs::File>>]>,
    io: Io,
}

impl Files {
    fn new(first: std::fs::File, io: Io) -> Files {
        let workers = std::thread::available_parallelism().map_or(4, |n| n.get());
        let others = match io {
            Io::One => 0,
            Io::Overlapped => 1,
            Io::Handles | Io::Direct => workers,
        };
        Files { first: Arc::new(first), others: (0..others).map(|_| OnceLock::new()).collect(), io }
    }

    #[cfg(test)]
    fn open_for_test(path: &str, io: Io) -> Files {
        Files::new(std::fs::File::open(path).unwrap(), io)
    }

    /// Reads at `offset`; as [`FileExt::seek_read`].
    fn read_at(&self, out: &mut [u8], offset: u64, bounce: &mut Vec<u8>) -> std::io::Result<usize> {
        use windows_sys::Win32::Storage::FileSystem::{FILE_FLAG_NO_BUFFERING, FILE_FLAG_OVERLAPPED};
        let flags = match self.io {
            Io::One | Io::Handles => 0,
            Io::Overlapped => FILE_FLAG_OVERLAPPED,
            Io::Direct => FILE_FLAG_OVERLAPPED | FILE_FLAG_NO_BUFFERING,
        };
        let other = match self.others.len() {
            0 => None,
            n => self.others[this_thread() % n].get_or_init(|| reopen(&self.first, flags)).as_ref(),
        };
        match (other, self.io) {
            (Some(file), Io::Overlapped) => read_overlapped(file, out, offset),
            (Some(file), Io::Direct) => read_direct(file, out, offset, bounce),
            (file, _) => file.unwrap_or(&self.first).seek_read(out, offset),
        }
    }
}

/// A number for this thread: 0 for the first that asks, and so on.
fn this_thread() -> usize {
    static NEXT: AtomicU32 = AtomicU32::new(0);
    thread_local! {
        static NUMBER: usize = NEXT.fetch_add(1, Ordering::Relaxed) as usize;
    }
    NUMBER.with(|n| *n)
}

/// Another handle to `file`, for reading; `None` if the host gives none
/// (then the first one is used).
fn reopen(file: &std::fs::File, flags: u32) -> Option<std::fs::File> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::{GENERIC_READ, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{FILE_SHARE_READ, ReOpenFile};
    // SAFETY: a file we hold open.
    let handle = unsafe { ReOpenFile(file.as_raw_handle(), GENERIC_READ, FILE_SHARE_READ, flags) };
    if handle == INVALID_HANDLE_VALUE {
        tracing::warn!(error = %std::io::Error::last_os_error(), flags, "dstorage: a file could not be opened again");
        return None;
    }
    // SAFETY: a handle just opened, ours alone.
    Some(unsafe { std::fs::File::from_raw_handle(handle) })
}

/// A read through a handle opened for overlapped reads, waited for.
fn read_overlapped(file: &std::fs::File, out: &mut [u8], offset: u64) -> std::io::Result<usize> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Foundation::{CloseHandle, ERROR_HANDLE_EOF, ERROR_IO_PENDING, HANDLE};
    use windows_sys::Win32::Storage::FileSystem::ReadFile;
    use windows_sys::Win32::System::IO::{GetOverlappedResult, OVERLAPPED};
    use windows_sys::Win32::System::Threading::CreateEventW;
    /// Set when this thread's read is done.
    struct Event(HANDLE);
    impl Drop for Event {
        fn drop(&mut self) {
            // SAFETY: our own event.
            unsafe { CloseHandle(self.0) };
        }
    }
    thread_local! {
        static DONE: Event =
            // SAFETY: a plain manual-reset event.
            Event(unsafe { CreateEventW(std::ptr::null(), 1, 0, std::ptr::null()) });
    }
    DONE.with(|done| {
        if done.0.is_null() {
            return Err(std::io::Error::last_os_error());
        }
        let mut overlapped = OVERLAPPED { hEvent: done.0, ..Default::default() };
        overlapped.Anonymous.Anonymous.Offset = offset as u32;
        overlapped.Anonymous.Anonymous.OffsetHigh = (offset >> 32) as u32;
        let len = out.len().min(1 << 30) as u32;
        let mut n = 0;
        // SAFETY: `out` and `overlapped` stay until the read is done, which
        // is waited for.
        let mut read = unsafe {
            ReadFile(file.as_raw_handle(), out.as_mut_ptr(), len, std::ptr::null_mut(), &mut overlapped)
        } != 0;
        let mut error = std::io::Error::last_os_error();
        if read || error.raw_os_error() == Some(ERROR_IO_PENDING as i32) {
            // SAFETY: as above.
            read = unsafe { GetOverlappedResult(file.as_raw_handle(), &overlapped, &mut n, 1) } != 0;
            error = std::io::Error::last_os_error();
        }
        match error.raw_os_error() {
            _ if read => Ok(n as usize),
            Some(code) if code == ERROR_HANDLE_EOF as i32 => Ok(0),
            _ => Err(error),
        }
    })
}

// Direct reads round their buffer, size and file offset to sector boundaries.
const DIRECT_SECTOR: usize = 4096;
const DIRECT_CHUNK: usize = 1 << 20;

fn direct_scratch(bytes: u64, mode: Io) -> u64 {
    if mode != Io::Direct || bytes == 0 { return 0; }
    let sector = DIRECT_SECTOR as u64;
    (bytes + sector - 1).next_multiple_of(sector).min(DIRECT_CHUNK as u64) + sector
}

/// A read past the file cache, with a request-owned buffer for partial sectors.
fn read_direct(file: &std::fs::File, out: &mut [u8], offset: u64, bounce: &mut Vec<u8>) -> std::io::Result<usize> {
    if out.is_empty() { return Ok(0); }
    let sector = DIRECT_SECTOR as u64;
    let before = (offset % sector) as usize;
    let aligned_out = out.as_ptr() as usize % DIRECT_SECTOR;
    if before == 0 && aligned_out == 0 && out.len() >= DIRECT_SECTOR {
        let bytes = out.len() / DIRECT_SECTOR * DIRECT_SECTOR;
        return read_overlapped(file, &mut out[..bytes], offset);
    }
    // With matching alignment, bounce just the first partial sector. The
    // caller's next read then writes the interior directly to the destination.
    let wanted = if aligned_out == before && before != 0 { out.len().min(DIRECT_SECTOR - before) } else { out.len() };
    let len = (before + wanted).next_multiple_of(DIRECT_SECTOR).min(DIRECT_CHUNK);
    if bounce.len() < len + DIRECT_SECTOR {
        // Drop the smaller allocation first: admission covers the largest
        // buffer needed by this request, with no overlap during growth.
        *bounce = Vec::new();
        bounce.try_reserve_exact(len + DIRECT_SECTOR).map_err(|_| std::io::ErrorKind::OutOfMemory)?;
        bounce.resize(len + DIRECT_SECTOR, 0);
    }
    let skip = bounce.as_ptr().align_offset(DIRECT_SECTOR);
    let aligned = &mut bounce[skip..skip + len];
    let read = read_overlapped(file, aligned, offset - before as u64)?;
    let n = read.saturating_sub(before).min(wanted);
    out[..n].copy_from_slice(&aligned[before..before + n]);
    Ok(n)
}

static FILE_VTABLE: Methods<8> = Methods([
    missing::<0> as *const (),
    add_ref_instance::<File> as *const (),
    release::<File> as *const (),
    missing::<3> as *const (),
    missing::<4> as *const (),
    missing::<5> as *const (),
    missing::<6> as *const (),
    missing::<7> as *const (),
]);

// Status arrays.

struct StatusArray {
    entries: Box<[AtomicI32]>,
    /// For the log: when each entry was written ([`stream_log::now`]); 0
    /// once the title has seen it.
    written: Box<[AtomicU64]>,
}

type Array = *mut Instance<StatusArray>;

/// The result of the requests before entry `index`: pending, the first
/// failure, or success.
extern "system" fn status_result(this: Array, index: u32) -> HRESULT {
    // SAFETY: an array we created and the title still holds.
    let entries = &unsafe { &*this }.state.entries;
    entries
        .get(index as usize)
        .map_or(E_INVALIDARG, |e| e.load(Ordering::Acquire))
}

/// The title polls this (entry 0, a `Sleep(1)` loop) and never
/// reads the result itself.
extern "system" fn is_complete(this: Array, index: u32) -> bool {
    let done = status_result(this, index) != E_PENDING;
    if done && stream_log::on() {
        // SAFETY: as above.
        let written = &unsafe { &*this }.state.written;
        if let Some(at) = written.get(index as usize).map(|w| w.swap(0, Ordering::Relaxed)).filter(|&at| at != 0) {
            stream_log::line(format_args!("P\t{:x}\t{at}\t{}", this as usize, stream_log::now()));
        }
    }
    done
}

static STATUS_VTABLE: Methods<5> = Methods([
    missing::<0> as *const (),
    add_ref_instance::<StatusArray> as *const (),
    release::<StatusArray> as *const (),
    is_complete as *const (),   // 0x18
    status_result as *const (), // 0x20
]);

// Queues.

/// A queue object: its lane in the scheduler.
struct Queue {
    id: u64,
    source_type: u64,
    capacity: u16,
    priority: i8,
    name: Option<CString>,
    errors: Arc<errors::Errors>,
}

impl Drop for Queue {
    fn drop(&mut self) {
        close_lane(self.id);
    }
}

type QueueRef = *const Instance<Queue>;

/// Every queue's requests, run by a pool of workers.
struct Scheduler {
    lanes: Mutex<Lanes>,
    /// Requests to start, or staging space freed.
    work: Condvar,
    /// A request finished (for full queues and `close`).
    finished: Condvar,
}

/// Priority weights per class (low, normal, high and real-time), as the
/// console's: about 10x per level, counted against request sizes.
const COST: [u64; 3] = [100, 10, 1];
/// The console's default staging buffer.
const STAGING: u64 = 32 << 20;

struct Lanes {
    fences_ready: Vec<victory_gpu::StorageFence>,
    lanes: HashMap<u64, Lane>,
    next_id: u64,
    /// Submission order over all queues.
    next_seq: u64,
    /// Bytes of staging held by running requests, and the limit.
    staged: u64,
    staging: u64,
    staging_peak: u64,
    staging_released_early: u64,
    oversized: u64,
    /// Weighted round robin: each class's virtual time (bytes × cost), and
    /// the time of the last start; within a class, the lane clock of the
    /// last start.
    clock: [u64; 3],
    now: u64,
    lane_now: [u64; 3],
    /// Since the last debug summary: requests, bytes written, time spent
    /// running them.
    done: (u64, u64, std::time::Duration),
    refused: u64,
    /// BCPack bytes written and time spent on them.
    bcpack: (u64, std::time::Duration),
    since: Option<std::time::Instant>,
}

/// A queue's requests in the scheduler.
struct Lane {
    class: usize,
    capacity: usize,
    /// Bytes started, for round robin among the lanes of a class.
    clock: u64,
    /// Enqueued, not yet submitted.
    unsubmitted: Vec<Command>,
    /// Submitted, by sequence number: reads not started, status entries
    /// not written, reads running, and failures not yet reported.
    reads: VecDeque<(u64, Read)>,
    statuses: VecDeque<(u64, Completion)>,
    running: BTreeMap<u64, ReadCompletion>,
    failure: Option<HRESULT>,
    errors: Arc<errors::Errors>,
    closed: bool,
}

// SAFETY: requests point into title memory and our own objects, which stay
// valid until the title has seen them complete; status arrays count their
// references atomically.
unsafe impl Send for Lane {}

/// A read a worker runs.
struct Job {
    lane: u64,
    seq: u64,
    request: Request,
    note: Note,
    staging: u64,
    plan: StagingPlan,
    admission_error: Option<HRESULT>,
    more_reads: bool,
    source: Option<ReadSource>,
}

impl Job {
    fn capture_failure(&self, result: Result<(), HRESULT>) -> Option<Box<errors::Failure>> {
        result.err().map(|hr| {
            let name = self.source.as_ref().and_then(ReadSource::file_name);
            Box::new(errors::Failure::capture(&self.request, hr, name))
        })
    }
}

enum ReadCompletion {
    Active,
    Done(Option<Box<errors::Failure>>),
}

// SAFETY: as for `Lane`.
unsafe impl Send for Job {}

/// The scheduler, with its workers started on first use; `None` if not
/// even one worker could start.
fn scheduler() -> Option<&'static Scheduler> {
    static SCHEDULER: OnceLock<Option<Scheduler>> = OnceLock::new();
    static STARTED: OnceLock<usize> = OnceLock::new();
    let scheduler = SCHEDULER
        .get_or_init(|| {
            Some(Scheduler {
                lanes: Mutex::new(Lanes {
                    fences_ready: Vec::new(),
                    lanes: HashMap::new(),
                    next_id: 0,
                    next_seq: 0,
                    staged: 0,
                    staging: STAGING,
                    staging_peak: 0,
                    staging_released_early: 0,
                    oversized: 0,
                    clock: [0; 3],
                    now: 0,
                    lane_now: [0; 3],
                    done: Default::default(),
                    refused: 0,
                    bcpack: Default::default(),
                    since: None,
                }),
                work: Condvar::new(),
                finished: Condvar::new(),
            })
        })
        .as_ref()?;
    let started = *STARTED.get_or_init(|| {
        // As many workers as processors (`VICTORY_DSTORAGE_WORKERS=<n>`: that many), below
        // normal priority (`VICTORY_DSTORAGE_PRIORITY=<-2..2>`, 0: normal, as before
        // 2026-11-27). While a scene streams in, all of them unpack at once: in a crowded
        // cutscene (timeline tl5, 176 s into a new game, 62 ms a frame) 16 workers ran 10 ms
        // a frame each beside 8 listing threads of 20 ms, and the threads a frame waits for
        // stood "woken, not running yet" for 9.5 ms of each frame's chain. Below them in
        // priority the workers take the processors nobody of the frame wants. The process
        // runs above normal (`runtime::ahead_of_other_programs`), so they still come before
        // other programs' threads.
        let number = |name: &str| std::env::var(name).ok().and_then(|v| v.trim().parse::<i32>().ok());
        let workers = match number("VICTORY_DSTORAGE_WORKERS") {
            Some(n) if n > 0 => n as usize,
            _ => std::thread::available_parallelism().map_or(4, |n| n.get()),
        };
        let priority = number("VICTORY_DSTORAGE_PRIORITY").map_or(-1, |p| p.clamp(-2, 2));
        let started = (0..workers)
            .filter(|i| {
                std::thread::Builder::new()
                    .name(format!("dstorage {i}"))
                    .spawn(move || {
                        #[cfg(windows)]
                        if priority != 0 {
                            use windows_sys::Win32::System::Threading::{GetCurrentThread, SetThreadPriority};
                            // SAFETY: this thread's own priority.
                            unsafe { SetThreadPriority(GetCurrentThread(), priority) };
                        }
                        work(scheduler)
                    })
                    .is_ok()
            })
            .count();
        tracing::info!(workers = started, priority, "dstorage: workers (VICTORY_DSTORAGE_WORKERS, VICTORY_DSTORAGE_PRIORITY)");
        started
    });
    (started != 0).then_some(scheduler)
}

impl Scheduler {
    fn lock(&self) -> MutexGuard<'_, Lanes> {
        self.lanes.lock().unwrap_or_else(|e| e.into_inner())
    }
}

/// The walls trace (`VICTORY_WALLS_TRACE`): 0 or unset: off; 1: a line for
/// every read request that fails, with its file; 2: for every request (the
/// list of a launch's reads, by file and offset, is what a launch with the
/// first room's walls and one without are compared by).
fn walls_trace() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("VICTORY_WALLS_TRACE").ok().and_then(|v| v.trim().parse::<u8>().ok()).unwrap_or(0)
    })
}

/// The walls trace's line for a request that is done.
fn walls_request(job: &Job, result: &Result<(), HRESULT>, started: std::time::Instant) {
    let level = walls_trace();
    if level == 0 || (level == 1 && result.is_ok()) {
        return;
    }
    let request = &job.request;
    let file = if request.options & MEMORY_SOURCE != 0 {
        "memory"
    } else {
        job.source.as_ref().and_then(ReadSource::file_name).unwrap_or("?")
    };
    let hr = match result {
        Ok(()) => 0,
        Err(hr) => *hr as u32,
    };
    tracing::info!(
        file,
        offset = request.offset,
        source_size = request.source_size,
        destination_size = request.destination_size,
        to_pages = request.options & PAGE_DESTINATION != 0,
        options = format_args!("{:#x}", request.options),
        ms = started.elapsed().as_millis() as u64,
        ok = result.is_ok(),
        hr = format_args!("{hr:#010x}"),
        "walls trace: a read request is done"
    );
}

/// Open the requested capture before title execution can produce records.
pub fn prepare_geometry_capture() -> bool {
    stream_log::geometry_on() && stream_log::log().is_some()
}

/// The streaming log (`VICTORY_DSTORAGE_LOG=<file>`): a line for every
/// request (`R`: queue, number, file, offset, source bytes, destination
/// bytes, options, when enqueued, submitted, started, done, result), every
/// status entry written (`S`: array, number, when enqueued, when written),
/// the title's first look at it after (`P`: array, when written, when
/// seen), every file opened (`F`), and each second what the title's mapping
/// calls cost (`M`, `xmem::map_costs`). Times are milliseconds since the
/// Unix epoch.
pub(crate) mod stream_log {
    use super::*;
    use std::io::Write;

    type Log = Mutex<std::io::BufWriter<std::fs::File>>;

    pub(super) fn log() -> Option<&'static Log> {
        static LOG: OnceLock<Option<Log>> = OnceLock::new();
        LOG.get_or_init(|| {
            let path = std::env::var_os("VICTORY_DSTORAGE_LOG")?;
            let file = if geometry_on() {
                std::fs::OpenOptions::new().write(true).create_new(true).open(&path)
            } else {
                std::fs::File::create(&path)
            }.ok()?;
            std::thread::spawn(|| {
                loop {
                    std::thread::sleep(std::time::Duration::from_secs(1));
                    if let Some(costs) = super::super::xmem::map_costs() {
                        line(format_args!("M\t{}\t{costs}", now()));
                    }
                    if let Some(log) = log() {
                        let _ = log.lock().unwrap_or_else(|e| e.into_inner()).flush();
                    }
                }
            });
            Some(Mutex::new(std::io::BufWriter::with_capacity(1 << 20, file)))
        })
        .as_ref()
    }

    pub(crate) fn on() -> bool {
        static ON: OnceLock<bool> = OnceLock::new();
        *ON.get_or_init(|| std::env::var_os("VICTORY_DSTORAGE_LOG").is_some())
    }

    pub(super) fn geometry_on() -> bool {
        static ON: OnceLock<bool> = OnceLock::new();
        *ON.get_or_init(|| on() && std::env::var_os("VICTORY_GEOMETRY_CAPTURE").is_some_and(|value| value == "1"))
    }

    pub(super) fn geometry(binding: victory_gpu::GeometryBinding, digest: &str) {
        let read = binding.read;
        line(format_args!("GB\t{}\t{}\t{}\t{}\t{}\t{:02x}\t{}\t{}\t{}\t{}\t{}",
            read.file, read.offset, read.encoded, read.intermediate, read.decoded, read.codec,
            binding.offset, binding.bytes, u8::from(binding.index), binding.layout, digest));
    }

    /// Milliseconds since the Unix epoch.
    pub(super) fn now() -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |t| t.as_millis() as u64)
    }

    pub(super) fn line(text: std::fmt::Arguments) {
        if let Some(log) = log() {
            let _ = writeln!(log.lock().unwrap_or_else(|e| e.into_inner()), "{text}");
        }
    }

    pub(super) fn request(job: &Job, started: std::time::Instant, result: &Result<(), HRESULT>) {
        if !on() {
            return;
        }
        let now = now();
        let ago = |t: Option<std::time::Instant>| now - t.map_or(0, |t| t.elapsed().as_millis() as u64);
        let r = &job.request;
        line(format_args!(
            "R\t{}\t{}\t{:x}\t{}\t{}\t{}\t{:x}\t{}\t{}\t{}\t{now}\t{:x}",
            job.lane,
            job.seq,
            r.source as usize,
            r.offset,
            r.source_size,
            r.destination_size,
            r.options,
            ago(job.note.enqueued),
            ago(job.note.submitted),
            ago(Some(started)),
            result.err().unwrap_or(0)
        ));
    }
}

thread_local! {
    static GEOMETRY_READ: std::cell::Cell<Option<victory_gpu::GeometryArchiveRead>> = const { std::cell::Cell::new(None) };
}

pub(super) fn geometry_archive() -> Option<victory_gpu::GeometryArchiveRead> {
    stream_log::geometry_on().then(|| GEOMETRY_READ.get()).flatten()
}

fn geometry_source(request: &Request) -> Option<victory_gpu::GeometryArchiveRead> {
    if request.source.is_null() || request.options & !(ZLIB | BCPACK | PAGE_DESTINATION) != 0 { return None; }
    // SAFETY: a supported file-backed request holds its file until completion.
    let file = &unsafe { &*request.source.cast::<Instance<File>>() }.state;
    (file.geometry_file != 0).then_some(victory_gpu::GeometryArchiveRead {
        file: file.geometry_file, offset: request.offset, encoded: request.source_size,
        intermediate: request.intermediate_size, decoded: request.destination_size,
        codec: (request.options & (ZLIB | BCPACK)) as u8,
    })
}

/// A worker: runs the next read of the most deserving queue.
fn work(scheduler: &'static Scheduler) {
    let mut packed_reader = victory_gpu::PackedTextureReader::default();
    let mut lanes = scheduler.lock();
    loop {
        let Some(mut job) = lanes.start() else {
            if let Some(reader) = packed_reader.take_idle() {
                // Close files outside the scheduler lock, then check for
                // new work again before waiting on the condition variable.
                drop(lanes);
                drop(reader);
                lanes = scheduler.lock();
                continue;
            }
            lanes = scheduler.work.wait(lanes).unwrap_or_else(|e| e.into_inner());
            continue;
        };
        // Hand off to one sleeper at a time. A worker that claims work can
        // wake the next one while the whole pool would contend for this lock.
        if job.more_reads {
            scheduler.work.notify_one();
        }
        drop(lanes);
        let started = std::time::Instant::now();
        let traced = Traced::start(&job);
        let reading = victory_gpu::timeline::span("streaming: a request");
        if victory_gpu::stream_timing_on() {
            STREAM_TIMING.set(Some(victory_gpu::StreamRequestTiming {
                queued: job.note.enqueued.or(job.note.submitted).unwrap_or(started),
                started, read: std::time::Duration::ZERO, decode: std::time::Duration::ZERO,
            }));
        }
        let mut release_to = |remaining: u64| {
            if remaining >= job.staging { return; }
            let released = job.staging - remaining;
            job.staging = remaining;
            let mut lanes = scheduler.lock();
            lanes.staged -= released;
            lanes.staging_released_early += released;
            scheduler.work.notify_one();
        };
        let result = job.admission_error.map_or_else(
            || {
                if stream_log::geometry_on() { GEOMETRY_READ.set(geometry_source(&job.request)); }
                let result = execute(&job.request, &mut packed_reader, job.source.as_ref().and_then(ReadSource::private), job.plan, &mut release_to);
                if stream_log::geometry_on() { GEOMETRY_READ.set(None); }
                result
            },
            Err,
        );
        STREAM_TIMING.set(None);
        reading.end();
        walls_request(&job, &result, started);
        stream_log::request(&job, started, &result);
        if let Some(traced) = traced {
            traced.end(&job, &result);
        }
        let failure = job.capture_failure(result);
        drop(job.source.take());
        lanes = scheduler.lock();
        lanes.finish_captured(&job, failure);
        let sample = lanes.count(&job, started);
        scheduler.finished.notify_all();
        let completed_fences = std::mem::take(&mut lanes.fences_ready);
        if sample.is_some() || !completed_fences.is_empty() {
            drop(lanes);
            if !completed_fences.is_empty() {
                victory_gpu::resume_storage_fences();
                drop(completed_fences);
            }
            if let Some(sample) = sample { sample.log(); }
            lanes = scheduler.lock();
        }
    }
}

impl Lanes {
    /// The scheduler lock is the cancellation cutoff: commands enqueued after
    /// it is released cannot be removed by this call. Running reads keep their
    /// destinations and reservation; cancellation is best-effort once started.
    fn cancel(&mut self, id: u64, mask: u64, value: u64) -> (usize, Vec<ReadSource>) {
        let Some(lane) = self.lanes.get_mut(&id) else { return (0, Vec::new()) };
        let before = lane.unsubmitted.len() + lane.reads.len();
        let mut retired = Vec::new();
        let mut keep = |read: &mut Read| {
            let keep = read.request.tag & mask != value;
            if !keep { retired.extend(read.source.take()); }
            keep
        };
        lane.unsubmitted.retain_mut(|command| match command {
            Command::Read(read) => keep(read),
            Command::Status(_) | Command::Signal(_, _) => true,
        });
        lane.reads.retain_mut(|(_, read)| keep(read));
        let cancelled = before - lane.unsubmitted.len() - lane.reads.len();
        // Cancellation is not a request failure and does not consume a status
        // error. Earlier completed failures retain their normal sequence order.
        self.fences_ready.extend(lane.flush());
        (cancelled, retired)
    }

    /// Snapshot scheduler counters at most once per five seconds.
    fn count(&mut self, job: &Job, started: std::time::Instant) -> Option<StorageSample> {
        let active = started.elapsed();
        let bytes = u64::from(job.request.destination_size);
        self.done.0 += 1;
        self.done.1 += bytes;
        self.done.2 += active;
        if job.request.options & BCPACK != 0 {
            self.bcpack.0 += bytes;
            self.bcpack.1 += active;
        }
        let elapsed = self.since.get_or_insert(started).elapsed();
        if elapsed.as_secs() < 5 { return None; }
        self.since = None;
        Some(StorageSample {
            elapsed,
            done: std::mem::take(&mut self.done),
            bcpack: std::mem::take(&mut self.bcpack),
            reading: READING.swap(0, Ordering::Relaxed) as f64 / 1e9,
            waits: std::mem::take(&mut self.refused),
            staged_bytes: self.staged,
            peak_bytes: self.staging_peak,
            released_bytes: std::mem::take(&mut self.staging_released_early),
            limit_bytes: self.staging,
            oversized: self.oversized,
            waiting: self.lanes.values().map(|lane| lane.reads.len()).sum(),
        })
    }

    /// Starts the next eligible lane without letting a blocked lane prevent
    /// another queue from using available budget. Each lane stays FIFO.
    /// Oversized/invalid requests complete with an error, without allocating.
    fn start(&mut self) -> Option<Job> {
        let mut choice = None;
        let mut eligible = 0;
        let available = self.staging.saturating_sub(self.staged);
        for (&id, lane) in &self.lanes {
            let Some((seq, read)) = lane.reads.front() else { continue };
            let (plan, error) = match read.staging {
                Ok(plan) if plan.peak <= self.staging => (plan.admit(available), None),
                Ok(_) => (StagingPlan::default(), Some(E_OUTOFMEMORY)),
                Err(hr) => (StagingPlan::default(), Some(hr)),
            };
            if plan.peak > available {
                self.refused += 1;
                continue;
            }
            eligible += 1;
            let order = (self.clock[lane.class], lane.class, lane.clock, *seq, id);
            if choice.as_ref().is_none_or(|(before, _, _)| order < *before) {
                choice = Some((order, plan, error));
            }
        }
        let ((_, class, _, _, id), plan, admission_error) = choice?;
        let staging = plan.peak;
        let lane = self.lanes.get_mut(&id)?;
        let (seq, Read { request, note, source, .. }) = lane.reads.pop_front()?;
        let more_reads = eligible > 1 || !lane.reads.is_empty();
        lane.running.insert(seq, ReadCompletion::Active);
        self.staged += staging;
        self.staging_peak = self.staging_peak.max(self.staged);
        self.oversized += u64::from(admission_error == Some(E_OUTOFMEMORY));
        let size = u64::from(request.destination_size.max(request.source_size)).max(1);
        self.now = self.clock[class];
        self.clock[class] += size * COST[class];
        self.lane_now[class] = lane.clock;
        lane.clock += size;
        Some(Job {
            lane: id,
            seq,
            request,
            note,
            staging,
            plan,
            admission_error,
            more_reads,
            source,
        })
    }

    #[cfg(test)]
    fn finish(&mut self, job: &Job, result: Result<(), HRESULT>) {
        self.finish_captured(job, job.capture_failure(result));
    }

    fn finish_captured(&mut self, job: &Job, failure: Option<Box<errors::Failure>>) {
        self.staged -= job.staging;
        if let Some(lane) = self.lanes.get_mut(&job.lane) {
            *lane.running.get_mut(&job.seq).unwrap() = ReadCompletion::Done(failure);
            self.fences_ready.extend(lane.flush());
        }
    }

    /// Moves a queue's enqueued commands to the workers; `early` when the
    /// title has not asked for it ([`queue`]).
    fn submit(&mut self, id: u64, early: bool) {
        let Some(class) = self.lanes.get(&id).filter(|lane| !lane.unsubmitted.is_empty()).map(|l| l.class) else {
            return;
        };
        // A class that had nothing waiting starts from now, not from the
        // credit it left behind.
        if !self
            .lanes
            .values()
            .any(|l| l.class == class && !l.reads.is_empty())
        {
            self.clock[class] = self.clock[class].max(self.now);
        }
        let Some(lane) = self.lanes.get_mut(&id) else {
            return;
        };
        if lane.reads.is_empty() {
            lane.clock = lane.clock.max(self.lane_now[class]);
        }
        trace_batch(id, &lane.unsubmitted, early);
        for command in lane.unsubmitted.drain(..) {
            let seq = self.next_seq;
            self.next_seq += 1;
            match command {
                Command::Read(mut read) => {
                    read.note.submitted(&read.request, early);
                    lane.reads.push_back((seq, read));
                }
                Command::Status(status) => lane.statuses.push_back((seq, Completion::Status(status))),
                Command::Signal(fence, value) => lane.statuses.push_back((seq, Completion::Signal(fence, value))),
            }
        }
        self.fences_ready.extend(lane.flush());
    }
}

/// Only scheduler counters are captured while holding the queue lock.
struct StorageSample {
    elapsed: std::time::Duration,
    done: (u64, u64, std::time::Duration),
    bcpack: (u64, std::time::Duration),
    reading: f64,
    waits: u64,
    staged_bytes: u64,
    peak_bytes: u64,
    released_bytes: u64,
    limit_bytes: u64,
    oversized: u64,
    waiting: usize,
}

impl StorageSample {
    fn log(self) {
        let (requests, bytes, busy) = self.done;
        let (elapsed, reading, bcpack) = (self.elapsed, self.reading, self.bcpack);
        let (physical_section_bytes, physical_touched_bytes, physical_retired_bytes, soft_zero_read_bytes,
            [physical_deferred_texture_only_bytes, physical_deferred_geometry_bytes, physical_deferred_decoded_bytes],
            physical_restored_texture_bytes, physical_replaced_texture_bytes) =
            super::xmem::physical_section_bytes();
        let (physical_restore_wait_ms, physical_restore_io_ms) = super::xmem::reconstruction_ms();
        let (archive_restore_calls, archive_restore_committed_bytes) = super::xmem::archive_restore_activity();
        let (geometry_soft_read_bytes, geometry_deferred_bytes) = super::xmem::geometry_backing_activity();
        let decoded_soft_read_bytes = super::xmem::decoded_backing_reads();
        tracing::info!(
            requests,
            storage_interval_ms = elapsed.as_millis() as u64,
            mb_per_s = format_args!("{:.1}", bytes as f64 / elapsed.as_secs_f64() / 1e6),
            busy_workers = format_args!("{:.2}", busy.as_secs_f64() / elapsed.as_secs_f64()),
            reading_workers = format_args!("{:.2}", reading / elapsed.as_secs_f64()),
            staging_waits = self.waits,
            staging_bytes = self.staged_bytes,
            staging_peak_bytes = self.peak_bytes,
            staging_bytes_released_early = self.released_bytes,
            staging_limit_bytes = self.limit_bytes,
            physical_section_bytes,
            physical_touched_bytes,
            physical_retired_bytes,
            soft_zero_read_bytes,
            physical_deferred_asset_bytes = physical_deferred_texture_only_bytes + physical_deferred_geometry_bytes + physical_deferred_decoded_bytes,
            physical_deferred_texture_only_bytes,
            physical_deferred_geometry_bytes,
            physical_deferred_decoded_bytes,
            physical_restored_texture_bytes,
            physical_replaced_texture_bytes,
            soft_texture_package_read_bytes = super::xmem::texture_package_read_bytes(),
            package_restore_batched_bytes = super::xmem::package_restore_batched_bytes(),
            package_window_refusals = super::xmem::package_window_refusals(),
            physical_restore_wait_ms,
            physical_restore_io_ms,
            archive_restore_calls,
            archive_restore_committed_bytes,
            geometry_soft_read_bytes,
            decoded_soft_read_bytes,
            geometry_deferred_bytes,
            oversized_requests = self.oversized,
            retained_zlib_states = INFLATE_STATES.load(Ordering::Relaxed),
            private_memory_page_copy_bytes = PRIVATE_PAGE_COPY_BYTES.swap(0, Ordering::Relaxed),
            packed_file_reads_avoided = PACKED_FILE_REUSES.swap(0, Ordering::Relaxed),
            packed_combined_decodes_avoided = PACKED_COMBINED_REUSES.swap(0, Ordering::Relaxed),
            packed_no_match_probes_avoided = PACKED_MISS_REUSES.swap(0, Ordering::Relaxed),
            zlib_scatter_chunks = ZLIB_SCATTER_REQUESTS.swap(0, Ordering::Relaxed),
            zlib_scatter_encoded_bytes = ZLIB_SCATTER_ENCODED.swap(0, Ordering::Relaxed),
            combined_streamed = COMBINED_STREAMED_REQUESTS.swap(0, Ordering::Relaxed),
            combined_intermediate_capacity_avoided = COMBINED_STREAMED_BYTES.swap(0, Ordering::Relaxed),
            packed_file_cache_entries = PACKED_FILE_ENTRIES.load(Ordering::Relaxed),
            geometry_no_match_probes_avoided = GEOMETRY_MISS_REUSES.swap(0, Ordering::Relaxed),
            bcpack_mb = bcpack.0 / 1_000_000,
            bcpack_workers = format_args!("{:.2}", self.bcpack.1.as_secs_f64() / elapsed.as_secs_f64()),
            waiting = self.waiting,
            "dstorage: last {:.1} s",
            elapsed.as_secs_f64()
        );
        let requests = PC_GEOMETRY_READS.swap(0, Ordering::Relaxed);
        let refused = PC_GEOMETRY_REFUSED.swap(0, Ordering::Relaxed);
        let (live_backings, verified_bytes, backing_reuses) = victory_gpu::geometry_package_activity();
        if requests != 0 || refused != 0 || geometry_soft_read_bytes != 0 || geometry_deferred_bytes != 0 || verified_bytes != 0 || backing_reuses != 0 {
            tracing::info!(requests, refused, bytes = PC_GEOMETRY_BYTES.swap(0, Ordering::Relaxed),
                mixed_requests = PC_GEOMETRY_MIXED.swap(0, Ordering::Relaxed),
                archive_reads_avoided = PC_GEOMETRY_REUSES.swap(0, Ordering::Relaxed),
                soft_read_bytes = geometry_soft_read_bytes, deferred_bytes = geometry_deferred_bytes,
                live_backings, verified_bytes, backing_reuses,
                "dstorage: PC geometry loads");
        }
    }
}

impl Lane {
    fn new(priority: i8, capacity: u16) -> Lane {
        Lane {
            class: priority.clamp(-1, 1).wrapping_add(1) as usize,
            capacity: usize::from(capacity),
            clock: 0,
            unsubmitted: Vec::new(),
            reads: VecDeque::new(),
            statuses: VecDeque::new(),
            running: BTreeMap::new(),
            failure: None,
            errors: Arc::new(errors::Errors::default()),
            closed: false,
        }
    }

    /// Requests and status entries held, submitted or not.
    fn entries(&self) -> usize {
        self.unsubmitted.len() + self.reads.len() + self.statuses.len() + self.running.len()
    }

    /// Publishes notifications in sequence and retains signaled fences until
    /// the caller resumes GPU queues outside the scheduler lock.
    fn flush(&mut self) -> Vec<victory_gpu::StorageFence> {
        let mut fences_ready = Vec::new();
        loop {
            let pending = self.reads.front().map(|r| r.0).unwrap_or(u64::MAX);
            let running = self.running.first_key_value().map(|(&seq, _)| seq).unwrap_or(u64::MAX);
            let notification = self.statuses.front().map(|r| r.0).unwrap_or(u64::MAX);
            let next = pending.min(running).min(notification);
            if next == u64::MAX || next == pending { return fences_ready; }
            if next == running {
                if matches!(self.running.first_key_value().unwrap().1, ReadCompletion::Active) { return fences_ready; }
                let (_, ReadCompletion::Done(failure)) = self.running.pop_first().unwrap() else { unreachable!() };
                if let Some(failure) = failure {
                    self.failure.get_or_insert(failure.hr());
                    self.errors.record(*failure);
                }
                continue;
            }
            let (seq, completion) = self.statuses.pop_front().unwrap();
            let status = match completion {
                Completion::Status(status) => status,
                Completion::Signal(fence, value) => {
                    fence.publish(value);
                    fences_ready.push(fence);
                    continue;
                }
            };
            let first = self.failure.take();
            if stream_log::on() {
                let at = stream_log::now();
                stream_log::line(format_args!("S\t{:x}\t{seq}\t{}\t{at}", status.array as usize, status.enqueued));
                status.written().store(at, Ordering::Relaxed);
            }
            status
                .entry()
                .store(first.unwrap_or(S_OK), Ordering::Release);
        }
    }
}

/// Peak temporary ownership reserved before any worker allocation. Page
/// destinations reserve their scatter fallback even when a direct window can
/// avoid it. Borrowed memory and the title's final backing are not staging.
/// Reusable per-thread zlib states and immutable tables have separate bounded
/// lifetimes; they are not per-request buffers (see INFLATE_STATES).
#[derive(Clone, Copy, Default)]
struct StagingPlan {
    peak: u64,
    after_input: u64,
    chunked_scatter: bool,
    packed_miss: bool,
    streamed_combined: bool,
    geometry_peak: u64,
    geometry_chunked_probe: bool,
    seekable_raw: bool,
}

const SEEKABLE_OUTPUT_CHUNK: usize = 256 << 10;

impl StagingPlan {
    fn admit(mut self, available: u64) -> Self {
        if self.geometry_peak != 0 && self.geometry_peak <= available {
            self.peak = self.geometry_peak;
        } else {
            self.geometry_peak = 0;
        }
        self
    }
}

#[cfg(test)]
fn staging_bytes(request: &Request) -> Result<u64, HRESULT> {
    staging_plan_for(request, Io::DEFAULT, false).map(|plan| plan.peak)
}

fn staging_plan_for(request: &Request, mode: Io, packed_miss: bool) -> Result<StagingPlan, HRESULT> {
    let raw_geometry = request.options & !PAGE_DESTINATION == 0 && can_defer_destination(request, request.source_size as usize)
        && request.source_size <= request.destination_size && super::xmem::defer_geometry_backing();
    let geometry = !cfg!(test) && request.options & MEMORY_SOURCE == 0
        && (raw_geometry || request.options & (ZLIB | BCPACK) != 0)
        && victory_gpu::geometry_request_available(PackedFileRead::from_request(request).shape(), request.offset);
    let chunked_scatter = request.options == (ZLIB | PAGE_DESTINATION) && request.source_size as usize > ZLIB_FILE_CHUNK
        && (cfg!(test) || packed_miss || !victory_gpu::packed_texture_shape_available(ZLIB as u8, request.source_size, request.destination_size));
    let compressed = request.options & (ZLIB | BCPACK) != 0;
    let combined = request.options & ZLIB != 0 && request.options & BCPACK != 0;
    let streamed_combined = combined && request.intermediate_size as usize > BCPACK_INFLATE_CHUNK
        && (cfg!(test) || packed_miss || !victory_gpu::packed_texture_shape_possible(
            (request.options & BCPACK) as u8, request.intermediate_size, request.destination_size,
        ));
    let file = request.options & MEMORY_SOURCE == 0;
    let seekable_raw = !compressed && file && request.options & PAGE_DESTINATION != 0
        && !victory_gpu::decoded_texture_size_possible(request.source_size as usize);
    let file_read = if file { u64::from(request.source_size) } else { 0 };
    let input = if compressed { file_read } else { 0 };
    let bounce = direct_scratch(file_read, mode);
    let intermediate = if combined {
        u64::from(request.intermediate_size)
    } else { 0 };
    let output = if request.options & PAGE_DESTINATION != 0 {
        let bytes = u64::from(if compressed { request.destination_size } else { request.source_size });
        if seekable_raw { bytes.min(SEEKABLE_OUTPUT_CHUNK as u64) } else { bytes }
    } else { 0 };
    let bc = ((request.options & BCPACK) >> 1) as u8;
    let scratch = if bc != 0 {
        bcpack::scratch_bytes(bc, request.destination_size as usize).map_err(|_| INVALID_DATA)? as u64
    } else { 0 };
    // A packed-cache miss can open the original file after allocating
    // destination staging. The read buffer does not overlap BC scratch.
    let after_input = intermediate + output + scratch;
    let read_bytes = if combined_file_chunks(request) { zlib_chunk_scratch(mode) } else { input + bounce };
    let read_peak = read_bytes + intermediate + output;
    let decode_peak = if combined { after_input } else { input + output + scratch };
    let classic = read_peak.max(decode_peak);
    let peak = if streamed_combined {
        (input + bounce).max(input + BCPACK_INFLATE_CHUNK as u64 + output + scratch)
    } else if chunked_scatter {
        (input + bounce).max(output + zlib_chunk_scratch(mode))
    } else { classic };
    let peak = if streamed_combined && combined_file_chunks(request) {
        zlib_chunk_scratch(mode) + BCPACK_INFLATE_CHUNK as u64 + output + scratch
    } else { peak };
    let geometry_chunked_probe = geometry && (raw_geometry || chunked_scatter || streamed_combined || combined_file_chunks(request));
    let geometry_peak = if !geometry {
        0
    } else if geometry_chunked_probe {
        // The probe has released its file chunk by the time package output
        // or the original decoder starts. Neither allocation overlaps it.
        peak.max(zlib_chunk_scratch(mode)).max(64 << 10)
    } else {
        // Retain the original input for fallback. Verification uses only
        // one chunk, and only scattered destinations need package staging.
        peak.max(input + (64 << 10).max(output))
    };
    Ok(StagingPlan { peak, after_input, chunked_scatter, packed_miss, streamed_combined, geometry_peak, geometry_chunked_probe, seekable_raw })
}

/// Ends a queue: what was not started is dropped, and this waits for the
/// reads already running (they write title memory).
fn close_lane(id: u64) {
    let Some(scheduler) = scheduler() else {
        return;
    };
    let _resume = ResumeFences(scheduler);
    let mut lanes = scheduler.lock();
    let Some(lane) = lanes.lanes.get_mut(&id) else {
        return;
    };
    lane.closed = true;
    let discarded = (std::mem::take(&mut lane.unsubmitted), std::mem::take(&mut lane.reads),
        std::mem::take(&mut lane.statuses));
    let completed = lane.flush();
    lanes.fences_ready.extend(completed);
    // Closing detached these owners from the scheduler. Release their
    // input ranges and fence references before waiting on unrelated I/O.
    drop(lanes);
    drop(discarded);
    scheduler.finished.notify_all();
    let mut lanes = scheduler.lock();
    while lanes.lanes.get(&id).is_some_and(|l| !l.running.is_empty()) {
        lanes = scheduler
            .finished
            .wait(lanes)
            .unwrap_or_else(|e| e.into_inner());
    }
    lanes.lanes.remove(&id);
    drop(lanes);
    scheduler.finished.notify_all();
}

/// A read request as the title builds it, 0x48 bytes.
#[repr(C)]
#[derive(Clone, Copy)]
struct Request {
    options: u64,
    /// An address, or with `PAGE_DESTINATION` an array of 64 KiB page
    /// numbers.
    destination: *mut c_void,
    /// With `PAGE_DESTINATION`, the low 16 bits are where in the first page
    /// the destination starts.
    page_offset: u64,
    destination_size: u32,
    /// Our file object, or with `MEMORY_SOURCE` an address.
    source: *const c_void,
    offset: u64,
    source_size: u32,
    /// Capacity of the zlib output consumed by the BCPack stage.
    intermediate_size: u32,
    /// Matched by cancellation; the title leaves it 0.
    tag: u64,
    name: *const c_char,
}

// Request options.
/// Inflate zlib (RFC 1950) data.
const ZLIB: u64 = 1;
/// Bits 1-4: decode BCPack data of this BC format number (0: none).
const BCPACK: u64 = 0xf << 1;
const PAGE_DESTINATION: u64 = 1 << 21;
const MEMORY_SOURCE: u64 = 1 << 22;
// Bits 5-20 select a further transform, bit 23 a source in physical pages;
// The title's packages need neither, so requests with them fail.

const PAGE: usize = 64 * 1024;
const ZLIB_FILE_CHUNK: usize = 256 << 10;
const BCPACK_INFLATE_CHUNK: usize = 64 << 10;
static ZLIB_SCATTER_REQUESTS: AtomicU64 = AtomicU64::new(0);
static ZLIB_SCATTER_ENCODED: AtomicU64 = AtomicU64::new(0);
static COMBINED_STREAMED_REQUESTS: AtomicU64 = AtomicU64::new(0);
static COMBINED_STREAMED_BYTES: AtomicU64 = AtomicU64::new(0);

fn zlib_chunk_padding(mode: Io) -> usize {
    if mode == Io::Direct { DIRECT_SECTOR - 1 } else { 0 }
}

fn zlib_chunk_scratch(mode: Io) -> u64 {
    // Congruent file and buffer offsets leave only partial end sectors to
    // bounce. Each full input chunk preserves that alignment for the next.
    (ZLIB_FILE_CHUNK + zlib_chunk_padding(mode) + if mode == Io::Direct { 2 * DIRECT_SECTOR } else { 0 }) as u64
}

fn combined_file_chunks(request: &Request) -> bool {
    request.options & (ZLIB | MEMORY_SOURCE) == ZLIB && request.options & BCPACK != 0
        && request.source_size as usize > ZLIB_FILE_CHUNK
}

enum Command {
    Read(Read),
    Status(Status),
    Signal(victory_gpu::StorageFence, u64),
}

enum Completion {
    Status(Status),
    Signal(victory_gpu::StorageFence, u64),
}

/// An enqueued request, and what the trace knows of it.
struct Read {
    request: Request,
    note: Note,
    source: Option<ReadSource>,
    staging: Result<StagingPlan, HRESULT>,
}

impl Read {
    #[cfg(test)]
    fn new(request: Request, note: Note) -> Self {
        Self::with_source(request, note, None)
    }

    fn with_source(request: Request, note: Note, file: Option<ReadSource>) -> Self {
        let reserve_for_stream = request.options == (ZLIB | PAGE_DESTINATION) && request.source_size as usize > ZLIB_FILE_CHUNK
            || request.options & ZLIB != 0 && request.options & BCPACK != 0 && request.intermediate_size as usize > BCPACK_INFLATE_CHUNK;
        let packed_miss = reserve_for_stream && PACKED_MISS_ENTRIES.load(Ordering::Relaxed) != 0 && file.as_ref().is_some_and(|source| {
            let ReadSource::File(address) = source else { return false; };
            // SAFETY: this command already retains the file instance.
            let file = &unsafe { &*(*address as *const Instance<File>) }.state;
            file.packed_texture_probe(PackedFileRead::from_request(&request)).1
        });
        let private = (request.options & MEMORY_SOURCE != 0)
            .then(|| victory_gpu::retain_private_range(request.source as usize, request.source_size as usize))
            .flatten().map(ReadSource::Private);
        let direct = private.is_some() && request.options == (MEMORY_SOURCE | PAGE_DESTINATION)
            && request.source_size <= request.destination_size;
        let staging = if direct { Ok(StagingPlan::default()) } else { staging_plan_for(&request, Io::chosen(), packed_miss) };
        Self { request, note, source: file.or(private), staging }
    }

    #[cfg(test)]
    fn staging_bytes(&self) -> Result<u64, HRESULT> {
        self.staging.map(|plan| plan.peak)
    }
}

/// The streaming trace (`VICTORY_DSTORAGE_TRACE`): 0 or unset: off; 1: a
/// line for every batch, and for every request whose page list, or whose
/// pages' mapping, changed when it should not have, or whose bytes another
/// running request writes too; 2: a line for every request.
fn trace() -> u8 {
    static ON: OnceLock<u8> = OnceLock::new();
    *ON.get_or_init(|| {
        std::env::var("VICTORY_DSTORAGE_TRACE").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(0)
    })
}

/// When a request was enqueued and submitted, and what its page list held
/// then (a hash; 0 without a list). Only filled in for the trace, but for
/// `early`.
#[derive(Clone, Copy, Default)]
struct Note {
    enqueued: Option<std::time::Instant>,
    at_enqueue: u64,
    submitted: Option<std::time::Instant>,
    at_submit: u64,
    /// Started before the title's submit.
    early: bool,
}

impl Note {
    fn enqueued(request: &Request) -> Note {
        match trace() {
            0 if stream_log::on() || victory_gpu::stream_timing_on() => Note { enqueued: Some(std::time::Instant::now()), ..Note::default() },
            0 => Note::default(),
            _ => Note {
                enqueued: Some(std::time::Instant::now()),
                at_enqueue: list_hash(request),
                ..Note::default()
            },
        }
    }

    fn submitted(&mut self, request: &Request, early: bool) {
        self.early = early;
        if trace() > 0 || stream_log::on() || victory_gpu::stream_timing_on() {
            self.submitted = Some(std::time::Instant::now());
        }
        if trace() > 0 {
            self.at_submit = list_hash(request);
        }
    }
}

/// A hash of the page numbers a request's list holds now; 0 without one.
fn list_hash(request: &Request) -> u64 {
    list_of(request).map_or(0, |pages| {
        // FNV-1a; never 0.
        pages.iter().fold(0xcbf2_9ce4_8422_2325_u64, |h, &p| (h ^ p as u64).wrapping_mul(0x100_0000_01b3)) | 1
    })
}

/// The page numbers a request's list holds now.
fn list_of(request: &Request) -> Option<Vec<usize>> {
    (request.options & PAGE_DESTINATION != 0 && !request.destination.is_null()).then(|| {
        let (offset, len) = Traced::bytes(request);
        read_list(request.destination.cast(), offset, len)
    })
}

/// The trace's line for a batch: how much of it goes to pages, and how many
/// of those lists the title filled in since it enqueued them (its protocol:
/// most of them; a batch started `early` runs on what they held before).
fn trace_batch(queue: u64, commands: &[Command], early: bool) {
    if trace() == 0 {
        return;
    }
    let reads = || {
        commands.iter().filter_map(|c| match c {
            Command::Read(read) => Some(read),
            Command::Status(_) | Command::Signal(_, _) => None,
        })
    };
    let (mut to_pages, mut filled, mut empty) = (0, 0, 0);
    for read in reads().filter(|r| r.request.options & PAGE_DESTINATION != 0) {
        to_pages += 1;
        filled += usize::from(list_hash(&read.request) != read.note.at_enqueue);
        empty += usize::from(list_of(&read.request).is_some_and(|l| l.contains(&0)));
    }
    tracing::info!(
        queue,
        early,
        commands = commands.len(),
        to_pages,
        lists_filled_since_enqueued = filled,
        lists_not_filled = empty,
        oldest_ms = reads().next().and_then(|r| r.note.enqueued).map_or(0, |t| t.elapsed().as_millis() as u64),
        "dstorage trace: a batch"
    );
}

/// The bytes of pages that running requests write, for the trace: by page
/// number, the request and its bytes in the page.
type Writers = HashMap<usize, Vec<(u64, usize, usize)>>;
static WRITERS: Mutex<Option<Writers>> = Mutex::new(None);

/// A running request in the trace.
struct Traced {
    pages: Vec<usize>,
    at_start: u64,
    shown: Vec<(usize, usize)>,
}

impl Traced {
    fn start(job: &Job) -> Option<Traced> {
        if trace() == 0 {
            return None;
        }
        let at_start = list_hash(&job.request);
        let pages = list_of(&job.request).unwrap_or_default();
        let (offset, len) = Traced::bytes(&job.request);
        {
            let mut writers = WRITERS.lock().unwrap_or_else(|e| e.into_inner());
            let writers = writers.get_or_insert_with(Writers::new);
            for (i, &page) in pages.iter().enumerate().filter(|(_, p)| **p != 0) {
                let from = offset.max(i * PAGE) - i * PAGE;
                let to = (offset + len).min((i + 1) * PAGE) - i * PAGE;
                let others = writers.entry(page).or_default();
                for &(other, a, b) in others.iter().filter(|&&(_, a, b)| a < to && from < b) {
                    tracing::warn!(
                        page,
                        from,
                        to,
                        seq = job.seq,
                        other,
                        other_from = a,
                        other_to = b,
                        "dstorage trace: two running requests write the same bytes of a page"
                    );
                }
                others.push((job.seq, from, to));
            }
        }
        let shown = super::xmem::pages_shown(&pages, offset, len);
        Some(Traced { pages, at_start, shown })
    }

    /// Where in its first page a request's destination starts, and its size.
    fn bytes(request: &Request) -> (usize, usize) {
        ((request.page_offset & 0xffff) as usize, request.destination_size as usize)
    }

    fn end(self, job: &Job, result: &Result<(), HRESULT>) {
        let (offset, len) = Traced::bytes(&job.request);
        let at_end = list_hash(&job.request);
        let moved = super::xmem::pages_shown(&self.pages, offset, len) != self.shown;
        {
            let mut writers = WRITERS.lock().unwrap_or_else(|e| e.into_inner());
            let writers = writers.get_or_insert_with(Writers::new);
            for page in &self.pages {
                if let Some(others) = writers.get_mut(page) {
                    others.retain(|w| w.0 != job.seq);
                    if others.is_empty() {
                        writers.remove(page);
                    }
                }
            }
        }
        let note = &job.note;
        // A request of the title's submit: its list is filled in by then,
        // and stays.
        let late = note.at_submit != self.at_start || self.at_start != at_end;
        if trace() < 2 && !late && !moved && !note.early && result.is_ok() {
            return;
        }
        let since = |t: Option<std::time::Instant>| t.map_or(0, |t| t.elapsed().as_millis() as u64);
        tracing::info!(
            seq = job.seq,
            queue = job.lane,
            early = note.early,
            list = format_args!("{:p}", job.request.destination),
            page_offset = job.request.page_offset,
            size = len,
            enqueued_ms_ago = since(note.enqueued),
            submitted_ms_ago = since(note.submitted),
            at_enqueue = format_args!("{:016x}", note.at_enqueue),
            at_submit = format_args!("{:016x}", note.at_submit),
            at_start = format_args!("{:016x}", self.at_start),
            at_end = format_args!("{at_end:016x}"),
            list_changed_late = late,
            mapping_changed = moved,
            first_page = self.pages.first().copied().unwrap_or(0),
            ok = result.is_ok(),
            "dstorage trace: a request"
        );
    }
}

/// A status entry to write, holding a reference on its array.
struct Status {
    array: Array,
    index: u32,
    /// For the log.
    enqueued: u64,
}

impl Drop for Status {
    fn drop(&mut self) {
        release(self.array);
    }
}

impl Status {
    fn entry(&self) -> &AtomicI32 {
        // SAFETY: we hold a reference; the index was checked when enqueued.
        &unsafe { &*self.array }.state.entries[self.index as usize]
    }

    fn written(&self) -> &AtomicU64 {
        // SAFETY: as above.
        &unsafe { &*self.array }.state.written[self.index as usize]
    }
}

extern "system" fn enqueue_request(this: QueueRef, request: *const Request) {
    // SAFETY: the title passes its request (null tolerated).
    let Some(&request) = (unsafe { request.as_ref() }) else {
        return;
    };
    let note = Note::enqueued(&request);
    let file = if request.options & MEMORY_SOURCE == 0 && !request.source.is_null()
        && request.options & !(ZLIB | BCPACK | PAGE_DESTINATION) == 0
    {
        // The caller supplies a live IDStorageFileX for this enqueue.
        // Retain it before the command can block or leave the caller.
        add_ref_instance(request.source.cast::<Instance<File>>());
        Some(ReadSource::File(request.source as usize))
    } else { None };
    queue(this, Command::Read(Read::with_source(request, note, file)));
}

/// IDStorageQueueX::CancelRequestsWithTag(mask, value). Pending matching
/// requests are retired; a request already executing is allowed to finish.
extern "system" fn cancel_requests_with_tag(this: QueueRef, mask: u64, value: u64) {
    // SAFETY: the title owns the queue reference for this method call.
    let id = unsafe { &*this }.state.id;
    let Some(scheduler) = scheduler() else { return };
    let _resume = ResumeFences(scheduler);
    let (_, retired) = scheduler.lock().cancel(id, mask, value);
    drop(retired);
    scheduler.work.notify_one();
    scheduler.finished.notify_all();
}

extern "system" fn enqueue_signal(this: QueueRef, fence: *const c_void, value: u64) {
    if fence.is_null() { return; }
    // SAFETY: the interface requires a live title ID3D12Fence; the command
    // retains it until completion or queue close discards the entry.
    let fence = unsafe { victory_gpu::StorageFence::retain(fence as usize) };
    queue(this, Command::Signal(fence, value));
}

extern "system" fn get_error_event(this: QueueRef) -> *mut c_void {
    // SAFETY: a live queue object owns the shared error state even after Close.
    unsafe { &*this }.state.errors.event()
}

extern "system" fn retrieve_error_record(this: QueueRef, out: *mut errors::Record) {
    if out.is_null() { return; }
    // SAFETY: live queue and writable output provided by the interface caller.
    unsafe { out.write((&*this).state.errors.take()) };
}

/// The public base description has four fields. The extra creation word
/// accepted by this title's factory is not part of DSTORAGE_QUEUE_INFO.
#[repr(C)]
struct QueueBaseDesc {
    source_type: u64,
    capacity: u16,
    priority: i8,
    name: *const c_char,
}

#[repr(C)]
struct QueueInfo {
    description: QueueBaseDesc,
    empty: u16,
    until_submit: u16,
}

extern "system" fn query_queue(this: QueueRef, out: *mut QueueInfo) {
    if out.is_null() { return; }
    // SAFETY: the queue reference remains owned by the caller.
    let queue = &unsafe { &*this }.state;
    let (empty, until_submit) = scheduler().and_then(|scheduler| {
        let lanes = scheduler.lock();
        let lane = lanes.lanes.get(&queue.id).filter(|lane| !lane.closed)?;
        let empty = lane.capacity.saturating_sub(1 + lane.entries());
        let threshold = if half_submits() { (lane.capacity / 2).max(1) } else { lane.capacity };
        Some((empty as u16, threshold.saturating_sub(lane.unsubmitted.len()) as u16))
    }).unwrap_or((0, 0));
    let description = QueueBaseDesc { source_type: queue.source_type, capacity: queue.capacity,
        priority: queue.priority, name: queue.name.as_ref().map_or(std::ptr::null(), |name| name.as_ptr()) };
    // SAFETY: the interface requires room for the base information structure.
    unsafe { out.write(QueueInfo { description, empty, until_submit }) };
}

/// Publish CPU fence values in sequence, but resume GPU queues only after the
/// method's scheduler lock has gone. Guard declaration precedes that lock.
struct ResumeFences(&'static Scheduler);

impl Drop for ResumeFences {
    fn drop(&mut self) {
        let completed = std::mem::take(&mut self.0.lock().fences_ready);
        if !completed.is_empty() { victory_gpu::resume_storage_fences(); }
        drop(completed);
    }
}

extern "system" fn enqueue_status(this: QueueRef, array: Array, index: u32) {
    // SAFETY: the title passes an array we created (null tolerated).
    let Some(entries) = (unsafe { array.as_ref() }).map(|a| &a.state.entries) else {
        return;
    };
    if index as usize >= entries.len() {
        tracing::warn!(index, "dstorage: status entry out of range");
        return;
    }
    add_ref_instance(array);
    let enqueued = stream_log::now();
    queue(this, Command::Status(Status { array, index, enqueued }));
}

/// Whether a queue submits itself once half of it is enqueued
/// (`VICTORY_DSTORAGE_HALF=1`), as DirectStorage for the PC does and as ours
/// did. The title's batches (up to 4,095 requests, in queues of 4,159) hold
/// more than half now and then, and it maps the pages they go to and fills
/// in their page lists in its own submit, after it has enqueued them all
/// (image +0xe88f0: the batch's mapping list first, at +0xf2c470, which
/// writes the page lists at +0x55aa6a0; then the status entry; then our
/// submit). So 2,079 requests, three or four times a load, ran on lists of
/// page 0, or, worse, of the pages the addresses had shown before: their
/// data went into whatever those pages belonged to by then, and the pages it
/// was for stayed as they were.
fn half_submits() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_DSTORAGE_HALF").is_some_and(|v| v == "1"))
}

/// Adds a command to the queue; blocks while the queue is full. A queue
/// that is full of commands nobody submitted submits itself, since nothing
/// else could make room.
fn queue(this: QueueRef, command: Command) {
    // SAFETY: a queue we created and the title still holds.
    let id = unsafe { &*this }.state.id;
    let Some(scheduler) = scheduler() else {
        return;
    };
    let _resume = ResumeFences(scheduler);
    let mut lanes = scheduler.lock();
    loop {
        let Some(lane) = lanes.lanes.get(&id).filter(|l| !l.closed) else {
            return; // closed: dropped (a status releases its array)
        };
        // One slot stays free, as the console's count of empty slots says.
        if lane.entries() + 1 < lane.capacity.max(2) {
            break;
        }
        if !lane.unsubmitted.is_empty() && lane.reads.is_empty() && lane.running.is_empty() {
            tracing::warn!(
                queue = id,
                commands = lane.unsubmitted.len(),
                "dstorage: a queue full of commands that are not submitted submits itself"
            );
            lanes.submit(id, true);
            scheduler.work.notify_one();
            scheduler.finished.notify_all();
            continue;
        }
        lanes = scheduler
            .finished
            .wait(lanes)
            .unwrap_or_else(|e| e.into_inner());
    }
    let Some(lane) = lanes.lanes.get_mut(&id) else {
        return;
    };
    if let Command::Status(status) = &command {
        status.entry().store(E_PENDING, Ordering::Release);
    }
    lane.unsubmitted.push(command);
    if half_submits() && lane.unsubmitted.len() >= (lane.capacity / 2).max(1) {
        lanes.submit(id, true);
        scheduler.work.notify_one();
        scheduler.finished.notify_all();
    }
}

/// The title's submit, where its page lists become valid ([`half_submits`]):
/// the pages are mapped just before, also those under addresses without a
/// list (memory only the CPU sees).
extern "system" fn submit(this: QueueRef) {
    let _called = victory_gpu::timeline::span("the title's DirectStorage Submit");
    // SAFETY: as above.
    let id = unsafe { &*this }.state.id;
    let Some(scheduler) = scheduler() else {
        return;
    };
    let _resume = ResumeFences(scheduler);
    let mut lanes = scheduler.lock();
    let pending = lanes.lanes.get(&id).map_or(0, |l| l.unsubmitted.len());
    tracing::debug!(commands = pending, "dstorage: submit");
    lanes.submit(id, false);
    scheduler.work.notify_one();
    scheduler.finished.notify_all();
}

/// Ends the queue whatever its reference count: what was not started never
/// completes, and this returns once the reads already running have
/// finished. The title calls this, not `Release`.
extern "system" fn close(this: QueueRef) {
    // SAFETY: as above.
    close_lane(unsafe { &*this }.state.id);
}

/// Reads, inflates and/or unpacks, and writes one request.
fn execute(
    request: &Request,
    _packed_reader: &mut victory_gpu::PackedTextureReader,
    private_source: Option<&victory_gpu::PrivateRange>,
    plan: StagingPlan,
    mut release_to: impl FnMut(u64),
) -> Result<(), HRESULT> {
    let options = request.options;
    let fail = |hr: HRESULT, why: &str| {
        tracing::warn!(
            options = format_args!("{options:#x}"),
            offset = request.offset,
            source_size = request.source_size,
            destination_size = request.destination_size,
            intermediate_size = request.intermediate_size,
            tag = request.tag,
            name = text(request.name),
            hr = format_args!("{:#010x}", hr as u32),
            "dstorage: request failed: {why}"
        );
        hr
    };
    if options & !(ZLIB | BCPACK | PAGE_DESTINATION | MEMORY_SOURCE) != 0 {
        return Err(fail(E_NOTIMPL, "unsupported options"));
    }
    if request.source.is_null() || request.destination.is_null() {
        return Err(fail(E_INVALIDARG, "no source or destination"));
    }
    let bc = ((options & BCPACK) >> 1) as u8;
    let size = request.destination_size as usize;
    if plan.packed_miss { PACKED_MISS_REUSES.fetch_add(1, Ordering::Relaxed); }
    if options & (ZLIB | BCPACK) == 0 {
        if request.source_size > request.destination_size {
            return Err(fail(E_INVALIDARG, "source larger than destination"));
        }
        let size = request.source_size as usize;
        if let Some(source) = private_source && options & PAGE_DESTINATION != 0 {
            return copy_private_to_pages(request, size, source)
                .map_err(|hr| fail(hr, "copying private memory to pages"));
        }
        let deferred = if plan.geometry_peak != 0 {
            // SAFETY: geometry admission selected a raw file read.
            let file = &unsafe { &*request.source.cast::<Instance<File>>() }.state;
            let range = PackedFileRead::from_request(request);
            let cached = file.geometry_probe(range);
            let candidate = match cached {
                Some(candidate) => candidate,
                None => {
                    let found = probe_geometry_file(request, range).map_err(|hr| fail(hr, "reading raw geometry source"))?;
                    if found.is_none() { file.remember_geometry_miss(range); }
                    found
                }
            };
            candidate.map(|source| {
                if cached.is_none() { file.remember_geometry(range, source); }
                let archive = file.raw_geometry_archive();
                deferred_request(file, range, super::xmem::DeferredPackage::ArchiveGeometry { archive, start: range.offset })
            })
        } else { None };
        if plan.seekable_raw {
            let mut bounce = Vec::new();
            return into_seekable_destination(request, size, deferred.as_ref(), |from, out| {
                let offset = request.offset.checked_add(from as u64).ok_or(E_INVALIDARG)?;
                read_file_into(request, offset, out, &mut bounce)
            }).map_err(|hr| fail(hr, "copying file into pages"));
        }
        return into_destination_with_source(request, size, deferred.as_ref(), |out, destination| {
            read_into(request, out)?;
            if matches!(destination, victory_gpu::PackedDestination::Scratch) {
                release_to(out.len() as u64);
            }
            Ok((size, None))
        }).map_err(|hr| fail(hr, "copying"));
    }
    let prompt_movie = options & (ZLIB | BCPACK | MEMORY_SOURCE) == ZLIB
        && request.offset == super::key_prompts::ARCHIVE_OFFSET
        && size == super::key_prompts::MOVIE_SIZE
        && super::key_prompts::enabled()
        // SAFETY: this is a file request with a non-null source, as in read_into.
        && unsafe { &*request.source.cast::<Instance<File>>() }.state.prompt_archive;
    let mut prefetched = None;
    if plan.geometry_peak != 0 && !prompt_movie {
        // SAFETY: admission selected only file-backed compressed requests.
        let file = &unsafe { &*request.source.cast::<Instance<File>>() }.state;
        let range = PackedFileRead::from_request(request);
        let cached = file.geometry_probe(range);
        let candidate = if let Some(candidate) = cached {
            candidate
        } else {
            let found = if plan.geometry_chunked_probe {
                probe_geometry_file(request, range).map_err(|hr| fail(hr, "reading geometry source"))?
            } else {
                let input = read_source(request).map_err(|hr| fail(hr, "reading geometry source"))?;
                let found = victory_gpu::packed_geometry_source(range.shape(), |hash| {
                    hash.update(&input);
                    Ok::<(), HRESULT>(())
                })?;
                prefetched = Some(input);
                found
            };
            if found.is_none() { file.remember_geometry_miss(range); }
            found
        };
        let candidate = candidate.filter(|source| {
            if source.can_defer_linear() || plan.packed_miss { return true; }
            // A possible packed DDS match keeps priority over replaying the
            // original decoded bytes, since it can defer the tiled backing.
            if options & ZLIB != 0 && bc != 0 {
                !victory_gpu::packed_texture_shape_possible((options & BCPACK) as u8, request.intermediate_size, request.destination_size)
            } else {
                !victory_gpu::packed_texture_shape_available((options & (ZLIB | BCPACK)) as u8, request.source_size, request.destination_size)
            }
        });
        if let Some(source) = candidate && let Ok(geometry) = source.admit() {
            let linear = source.can_defer_linear();
            let may_match_texture = !linear && victory_gpu::decoded_texture_size_possible(size);
            let defer = !may_match_texture && can_defer_destination(request, size)
                && super::xmem::defer_geometry_backing() && deferred_recovery_fits(range);
            let deferred;
            let geometry = if defer {
                let package = if linear { super::xmem::DeferredPackage::Geometry(geometry) }
                    else { super::xmem::DeferredPackage::Decoded(geometry) };
                deferred = Some(deferred_request(file, range, package));
                match &deferred.as_ref().unwrap().package {
                    super::xmem::DeferredPackage::Geometry(geometry) | super::xmem::DeferredPackage::Decoded(geometry) => geometry,
                    _ => unreachable!(),
                }
            } else {
                deferred = None;
                &geometry
            };
            // A verified package can be read in independent ranges. Retain
            // the decode reservation until every destination retry succeeds,
            // in case a later range requires the original archive path.
            drop(prefetched.take());
            let mut package_failed = false;
            let mut read = |offset, out: &mut [u8]| {
                if geometry.read_range(offset as u64, out).is_err() {
                    package_failed = true;
                    return Err(INVALID_DATA);
                }
                Ok(())
            };
            let published = if may_match_texture {
                into_destination_with_source(request, size, None, |out, _| {
                    read(0, out).map(|()| (size, None))
                })
            } else {
                into_seekable_destination(request, size, deferred.as_ref(), read)
            };
            // A mapping failure keeps the existing request failure
            // semantics. A failed package read can retry the archive
            // while its original decode reservation is still owned.
            if !package_failed {
                if published.is_ok() && cached.is_none() {
                    file.remember_geometry(range, source);
                }
                if published.is_ok() && !linear {
                    PC_GEOMETRY_MIXED.fetch_add(1, Ordering::Relaxed);
                }
                return finish_geometry_load(published, size, cached.is_some());
            }
        }
        if candidate.is_some() {
            PC_GEOMETRY_REFUSED.fetch_add(1, Ordering::Relaxed);
        }
    }
    if plan.chunked_scatter {
        return into_destination_with_source(request, size, None, |out, kind| {
            let staged = matches!(kind, victory_gpu::PackedDestination::Scratch);
            let written = if staged {
                inflate_file_chunks(request, out)
            } else {
                // A native window can write directly into the destination
                // after the complete input is readable. Drop this input
                // before a page-list retry can take the staged path.
                let input = read_source(request).map_err(|hr| fail(hr, "reading the source"))?;
                timed_decode(|| inflate(&input, out))
            }.map_err(|hr| fail(hr, "zlib"))?;
            if prompt_movie && written == size { super::key_prompts::replace(out); }
            if staged {
                release_to(out.len() as u64);
                ZLIB_SCATTER_REQUESTS.fetch_add(1, Ordering::Relaxed);
                ZLIB_SCATTER_ENCODED.fetch_add(u64::from(request.source_size), Ordering::Relaxed);
            }
            Ok((written, None))
        });
    }
    if plan.streamed_combined {
        let tables = bcpack_tables()?;
        let file_chunks = combined_file_chunks(request);
        let source = if file_chunks { None } else {
            Some(read_source(request).map_err(|hr| fail(hr, "reading the source"))?)
        };
        let mut source = source;
        let result = into_destination_with_source(request, size, None, |out, destination| {
            let input = source.as_deref().map_or_else(
                || InflateInput::File(FileInflateInput::new(request)),
                InflateInput::Bytes,
            );
            let result = timed_decode(|| INFLATE.with_borrow_mut(|state| {
                inflate_bcpack(&mut state.0, input, request.intermediate_size as usize, bc, out, None, tables)
            }));
            result.map_err(|hr| fail(hr, "streaming zlib into BCPack"))?;
            if matches!(destination, victory_gpu::PackedDestination::Scratch) {
                drop(source.take());
                release_to(out.len() as u64);
            }
            Ok((out.len(), None))
        });
        if result.is_ok() {
            COMBINED_STREAMED_REQUESTS.fetch_add(1, Ordering::Relaxed);
            COMBINED_STREAMED_BYTES.fetch_add(
                u64::from(request.intermediate_size) - BCPACK_INFLATE_CHUNK as u64, Ordering::Relaxed,
            );
        }
        return result;
    }
    let after_input = plan.after_input;
    let combined = bc != 0 && options & ZLIB != 0;
    let packed_lookup = cfg!(not(test)) && !prompt_movie
        && victory_gpu::packed_texture_lookup_available();
    let codec = (options & (ZLIB | BCPACK)) as u8;
    let archive = (packed_lookup && options & MEMORY_SOURCE == 0).then(|| {
        // SAFETY: a non-null file source that the title keeps open until completion.
        let file = &unsafe { &*request.source.cast::<Instance<File>>() }.state;
        let range = PackedFileRead::from_request(request);
        (file, range)
    });
    let (cached, cached_miss) = archive.map(|(file, range)| file.packed_texture_probe(range)).unwrap_or_default();
    if cached_miss && !plan.packed_miss { PACKED_MISS_REUSES.fetch_add(1, Ordering::Relaxed); }
    if cached.is_some() { drop(prefetched.take()); }
    let mut remember = cached.is_none().then_some(archive).flatten();
    let mut load = || -> Result<Cow<'_, [u8]>, HRESULT> {
        let prefetched = prefetched.take();
        let read = || read_source(request).map_err(|hr| fail(hr, "reading the source"));
        if !combined { return prefetched.map_or_else(read, Ok); }
        // The console's order is zlib then BCPack. The resulting byte stream
        // has the same codec and contents as a standalone BCPack chunk.
        let mut packed = vec![0; request.intermediate_size as usize];
        let n = if let Some(input) = prefetched {
            timed_decode(|| inflate(&input, &mut packed))
        } else if combined_file_chunks(request) {
            inflate_file_chunks(request, &mut packed)
        } else {
            let input = read()?;
            timed_decode(|| inflate(&input, &mut packed))
        }.map_err(|hr| fail(hr, "zlib"))?;
        packed.truncate(n);
        Ok(Cow::Owned(packed))
    };
    let mut opened_original = cached.is_none();
    let mut source = if opened_original { Some(load()?) } else { None };
    if combined && opened_original {
        release_to(after_input);
    }
    let mut candidate = cached.or_else(|| {
        if !packed_lookup || plan.packed_miss || cached_miss { return None; }
        let input = source.as_deref()?;
        let packed_codec = if combined { (options & BCPACK) as u8 } else { codec };
        let found = timed_decode(|| victory_gpu::packed_texture_source(packed_codec, input, size));
        // The archive instance denies writers and the package index is fixed
        // for this process. Failed reads/admissions never reach this record.
        if found.is_none() && let Some((file, range)) = archive {
            remember_packed_miss(&file.packed, range, &PACKED_MISS_ENTRIES);
        }
        found
    });
    let deferred = candidate.zip(archive).and_then(|(source, (file, range))| {
        if !can_defer_destination(request, size)
            || !super::xmem::defer_texture_backing() || !deferred_recovery_fits(range)
        { return None; }
        let package = source.admit_deferred()?;
        Some(deferred_request(file, range, super::xmem::DeferredPackage::Texture(package)))
    });
    let tables = if bc != 0 && candidate.is_none() { Some(bcpack_tables()?) } else { None };
    into_destination_with_source(request, size, deferred.as_ref(), |out, destination| {
        let staged = matches!(destination, victory_gpu::PackedDestination::Scratch);
        if let Some(known) = candidate {
            let restored = timed_decode(|| {
                let admitted = deferred.as_ref().and_then(|deferred| {
                    let super::xmem::DeferredPackage::Texture(texture) = &deferred.package else { unreachable!() };
                    texture.restore_request(out, destination)
                });
                admitted.or_else(|| _packed_reader.restore(known, out, destination))
            });
            if let Some(converted) = restored {
                if let Some((file, range)) = remember.take() {
                    remember_packed(&file.packed, range, known);
                }
                if staged {
                    drop(source.take());
                    release_to(out.len() as u64);
                }
                return Ok((size, Some(converted)));
            }
            candidate = None;
        }
        // A cached range only opens the original input on package fallback.
        // Admission still includes that capacity and no request starts over.
        let input = match &mut source {
            Some(input) => input,
            empty => {
                let input = load()?;
                opened_original = true;
                if combined && staged { release_to(after_input); }
                empty.insert(input)
            }
        };
        let filled = timed_decode(|| {
            if bc != 0 {
                let tables = match tables { Some(tables) => tables, None => bcpack_tables()? };
                bcpack::decode(bc, input, out, tables)
                    .map(|()| (out.len(), None))
                    .map_err(|e| fail(INVALID_DATA, &e.to_string()))
            } else {
                let written = inflate(input, out).map_err(|hr| fail(hr, "zlib"))?;
                if prompt_movie && written == size {
                    super::key_prompts::replace(out);
                }
                Ok((written, None))
            }
        });
        if staged && filled.is_ok() {
            // Scattered destinations retain this completed output through
            // page-list retries. No later write needs the decoder input.
            drop(source.take());
            release_to(out.len() as u64);
        }
        filled
    })?;
    if let Some((file, range)) = remember.take() && let Some(known) = candidate {
        remember_packed(&file.packed, range, known);
    }
    if cached.is_some() && !opened_original {
        PACKED_FILE_REUSES.fetch_add(1, Ordering::Relaxed);
        if combined {
            PACKED_COMBINED_REUSES.fetch_add(1, Ordering::Relaxed);
        }
    }
    tracing::trace!(
        options = format_args!("{options:#x}"),
        offset = request.offset,
        size,
        "dstorage: request done"
    );
    Ok(())
}

fn finish_geometry_load(result: Result<(), HRESULT>, bytes: usize, cached: bool) -> Result<(), HRESULT> {
    if result.is_ok() {
        PC_GEOMETRY_READS.fetch_add(1, Ordering::Relaxed);
        PC_GEOMETRY_BYTES.fetch_add(bytes as u64, Ordering::Relaxed);
        PC_GEOMETRY_REUSES.fetch_add(u64::from(cached), Ordering::Relaxed);
    }
    result
}

fn can_defer_destination(request: &Request, bytes: usize) -> bool {
    if request.options & PAGE_DESTINATION == 0 {
        return super::xmem::may_defer_virtual(request.destination as usize, bytes);
    }
    let within = (request.page_offset & 0xffff) as usize;
    (within + bytes) / PAGE > within.div_ceil(PAGE)
}

fn probe_geometry_file(request: &Request, range: PackedFileRead) -> Result<Option<victory_gpu::PackedGeometrySource>, HRESULT> {
    victory_gpu::packed_geometry_source(range.shape(), |hash| {
        let mut input = FileInflateInput::new(request);
        loop {
            let bytes = input.available()?;
            if bytes.is_empty() { return Ok(()); }
            hash.update(bytes);
            input.at = input.end;
        }
    })
}

fn deferred_recovery_fits(range: PackedFileRead) -> bool {
    // Preserve the existing bound on the amount of serialized recovery work.
    let bc = ((u64::from(range.codec) & BCPACK) >> 1) as u8;
    let scratch = if bc == 0 { 0 } else {
        let Ok(bytes) = bcpack::scratch_bytes(bc, range.decoded as usize) else { return false };
        bytes as u64
    };
    u64::from(range.encoded) + u64::from(range.intermediate) + u64::from(range.decoded) + scratch <= 8 << 20
}

fn deferred_request(file: &File, range: PackedFileRead, package: super::xmem::DeferredPackage) -> Arc<super::xmem::DeferredAssetRequest> {
    let archive_file = file.files.first.clone();
    let archive = move |offset, output: &mut [u8]| {
        restore_archive_page(&archive_file, range, offset, output).is_ok()
    };
    let timing = STREAM_TIMING.get().filter(|_| super::xmem::stream_notice());
    Arc::new(super::xmem::DeferredAssetRequest::new(package, archive, timing))
}

fn restore_archive_page(file: &std::fs::File, read: PackedFileRead, offset: usize, output: &mut [u8]) -> Result<(), HRESULT> {
    let decoded = read.decoded as usize;
    let end = offset.checked_add(output.len()).filter(|&end| end <= decoded).ok_or(INVALID_DATA)?;
    if read.codec == 0 {
        let start = read.offset.checked_add(offset as u64).ok_or(INVALID_DATA)?;
        return read_archive_into(file, start, output);
    }
    let options = u64::from(read.codec);
    let bc = ((options & BCPACK) >> 1) as u8;
    let mut input = FileInflateInput::from_source(FileChunkSource::Archive(file), read.offset, read.encoded);
    if options & ZLIB != 0 {
        let mut state = InflateState::new();
        let source = InflateInput::File(input);
        if bc != 0 {
            return inflate_bcpack(
                &mut state.0, source, read.intermediate as usize, bc, output, Some((decoded, offset)), bcpack_tables()?,
            );
        }
        let mut stream = InflatedChunks::new(&mut state.0, source, decoded);
        let mut chunk = vec![0; decoded.clamp(1, BCPACK_INFLATE_CHUNK)];
        let mut at = 0;
        loop {
            let bytes = stream.pull(&mut chunk)?;
            if bytes == 0 {
                break;
            }
            let from = at.max(offset);
            let to = (at + bytes).min(end);
            if from < to {
                output[from - offset..to - offset].copy_from_slice(&chunk[from - at..to - at]);
            }
            at += bytes;
        }
        if at != decoded {
            return Err(INVALID_DATA);
        }
        return stream.source.verify_tail();
    }
    let mut read_error = None;
    let restored = bcpack::decode_range_from(bc, || {
        if read_error.is_some() {
            return None;
        }
        match input.available() {
            Ok(bytes) => {
                let byte = bytes.first().copied();
                input.at += usize::from(byte.is_some());
                byte
            }
            Err(hr) => {
                read_error = Some(hr);
                None
            }
        }
    }, decoded, offset, output, bcpack_tables()?);
    if let Some(hr) = read_error {
        return Err(hr);
    }
    input.verify_tail()?;
    restored.map_err(|_| INVALID_DATA)
}

/// Inflates a zlib stream into `out`, returning the bytes written. A stream
/// that ends short of `out` passes: the title's chunks fill it exactly, and
/// nothing says that is required.
// One retained codec state per worker that has used zlib; no payload is kept.
// zlib-rs 0.6.8 owns one fixed state + 32 KiB window per instance. These are
// bounded by the worker count and reported separately from temporary staging.
static INFLATE_STATES: AtomicU64 = AtomicU64::new(0);

struct InflateState(zlib_rs::Inflate);

impl InflateState {
    fn new() -> Self {
        let state = zlib_rs::Inflate::new(true, 15);
        INFLATE_STATES.fetch_add(1, Ordering::Relaxed);
        Self(state)
    }
}

impl Drop for InflateState {
    fn drop(&mut self) { INFLATE_STATES.fetch_sub(1, Ordering::Relaxed); }
}

thread_local! {
    static INFLATE: std::cell::RefCell<InflateState> = std::cell::RefCell::new(InflateState::new());
}

fn inflate(source: &[u8], out: &mut [u8]) -> Result<usize, HRESULT> {
    INFLATE.with_borrow_mut(|state| inflate_with(&mut state.0, source, out))
}

fn inflate_with(state: &mut zlib_rs::Inflate, source: &[u8], out: &mut [u8]) -> Result<usize, HRESULT> {
    state.reset(true);
    // `Inflate::decompress` cannot distinguish a valid empty stream from
    // an insufficient buffer when `avail_out == 0`, so use a 1-byte scratch
    // destination and verify `written <= out_len` afterward.
    let out_len = out.len();
    let mut scratch = [0u8; 1];
    let dest = if out_len == 0 { &mut scratch[..] } else { out };
    let (mut in_pos, mut out_pos) = (0usize, 0usize);
    let status = loop {
        match state.decompress(&source[in_pos..], &mut dest[out_pos..], zlib_rs::InflateFlush::NoFlush) {
            Ok(zlib_rs::Status::StreamEnd) => break Ok(zlib_rs::Status::StreamEnd),
            Ok(zlib_rs::Status::Ok) => {
                let next_in = state.total_in() as usize;
                let next_out = state.total_out() as usize;
                if next_in == in_pos && next_out == out_pos {
                    break Ok(zlib_rs::Status::BufError);
                }
                in_pos = next_in;
                out_pos = next_out;
            }
            other => break other,
        }
    };
    let written = state.total_out() as usize;
    match status {
        Ok(zlib_rs::Status::StreamEnd) if written <= out_len => Ok(written),
        other => {
            tracing::debug!(?other, "dstorage: zlib stream");
            Err(INVALID_DATA)
        }
    }
}

#[derive(Clone, Copy)]
enum FileChunkSource<'a> {
    Worker(&'a Files),
    Archive(&'a std::fs::File),
}

struct FileInflateInput<'a> {
    source: FileChunkSource<'a>,
    input: Vec<u8>,
    start: usize,
    at: usize,
    end: usize,
    bounce: Vec<u8>,
    left: usize,
    offset: u64,
}

impl<'a> FileInflateInput<'a> {
    fn new(request: &'a Request) -> Self {
        // SAFETY: the worker has an in-flight file request.
        let files = &unsafe { &*request.source.cast::<Instance<File>>() }.state.files;
        Self::from_source(FileChunkSource::Worker(files), request.offset, request.source_size)
    }

    fn from_source(source: FileChunkSource<'a>, offset: u64, bytes: u32) -> Self {
        let padding = match source { FileChunkSource::Worker(files) => zlib_chunk_padding(files.io), FileChunkSource::Archive(_) => 0 };
        let input = vec![0; (bytes as usize).min(ZLIB_FILE_CHUNK) + padding];
        let start = (offset as usize).wrapping_sub(input.as_ptr() as usize) & padding;
        Self {
            source, input, start, at: 0, end: 0, bounce: Vec::new(),
            left: bytes as usize, offset,
        }
    }

    fn available(&mut self) -> Result<&[u8], HRESULT> {
        if self.at == self.end && self.left != 0 {
            let bytes = self.left.min(ZLIB_FILE_CHUNK);
            let out = &mut self.input[self.start..self.start + bytes];
            match self.source {
                FileChunkSource::Worker(files) => read_files_into(files, self.offset, out, &mut self.bounce, READ_RETRIES),
                FileChunkSource::Archive(file) => read_archive_into(file, self.offset, out),
            }?;
            self.offset += bytes as u64;
            self.left -= bytes;
            self.at = 0;
            self.end = bytes;
        }
        Ok(&self.input[self.start + self.at..self.start + self.end])
    }

    fn verify_tail(mut self) -> Result<(), HRESULT> {
        // Preserve the requirement that the whole declared request is readable,
        // including any file bytes after a complete zlib member.
        while self.left != 0 {
            self.at = self.end;
            self.available()?;
        }
        Ok(())
    }
}

enum InflateInput<'a> {
    Bytes(&'a [u8]),
    File(FileInflateInput<'a>),
}

impl InflateInput<'_> {
    fn available(&mut self) -> Result<&[u8], HRESULT> {
        match self {
            Self::Bytes(bytes) => Ok(bytes),
            Self::File(file) => file.available(),
        }
    }

    fn advance(&mut self, bytes: usize) {
        match self {
            Self::Bytes(input) => *input = &input[bytes..],
            Self::File(file) => file.at += bytes,
        }
    }

    fn verify_tail(self) -> Result<(), HRESULT> {
        match self {
            Self::Bytes(_) => Ok(()),
            Self::File(file) => file.verify_tail(),
        }
    }
}

struct InflatedChunks<'state, 'input> {
    state: &'state mut zlib_rs::Inflate,
    source: InflateInput<'input>,
    limit: usize,
    finished: bool,
}

impl<'state, 'input> InflatedChunks<'state, 'input> {
    fn new(state: &'state mut zlib_rs::Inflate, source: InflateInput<'input>, limit: usize) -> Self {
        state.reset(true);
        Self { state, source, limit, finished: false }
    }

    fn pull(&mut self, chunk: &mut [u8]) -> Result<usize, HRESULT> {
        while !self.finished {
            let before = self.state.total_out() as usize;
            let input_at = self.state.total_in();
            // An exact fill may still need zlib to consume the trailer.
            let room = self.limit - before;
            let space = room.min(chunk.len()).max(1);
            let status = self.state.decompress(
                self.source.available()?, &mut chunk[..space], zlib_rs::InflateFlush::NoFlush,
            );
            let consumed = (self.state.total_in() - input_at) as usize;
            self.source.advance(consumed);
            let produced = self.state.total_out() as usize - before;
            if produced > room {
                return Err(INVALID_DATA);
            }
            match status {
                Ok(zlib_rs::Status::StreamEnd) => self.finished = true,
                Ok(zlib_rs::Status::Ok) if consumed != 0 || produced != 0 => {}
                _ => return Err(INVALID_DATA),
            }
            if produced != 0 {
                return Ok(produced);
            }
        }
        Ok(0)
    }
}

/// Inflate into bounded chunks as BCPack requests them. Finish reading the
/// zlib member even when BCPack leaves padding unread in that member.
fn inflate_bcpack(
    state: &mut zlib_rs::Inflate,
    source: InflateInput<'_>,
    limit: usize,
    bc: u8,
    output: &mut [u8],
    range: Option<(usize, usize)>,
    tables: &Tables,
) -> Result<(), HRESULT> {
    let mut stream = InflatedChunks::new(state, source, limit);
    let mut chunk = vec![0; limit.clamp(1, BCPACK_INFLATE_CHUNK)];
    let (mut at, mut end) = (0, 0);
    let mut error = None;
    let next = || {
        if at == end && error.is_none() {
            match stream.pull(&mut chunk) {
                Ok(bytes) => (at, end) = (0, bytes),
                Err(hr) => error = Some(hr),
            }
        }
        if at == end {
            return None;
        }
        let byte = chunk[at];
        at += 1;
        Some(byte)
    };
    let decoded = match range {
        Some((decoded, offset)) => bcpack::decode_range_from(bc, next, decoded, offset, output, tables),
        None => bcpack::decode_from(bc, next, output, tables),
    };
    if let Some(hr) = error {
        return Err(hr);
    }
    while stream.pull(&mut chunk)? != 0 {}
    stream.source.verify_tail()?;
    decoded.map_err(|error| {
        tracing::debug!(%error, "dstorage: BCPack stream");
        INVALID_DATA
    })
}

/// Inflate a file member into its complete output, with bounded input.
fn inflate_file_chunks(request: &Request, output: &mut [u8]) -> Result<usize, HRESULT> {
    let mut input = FileInflateInput::new(request);
    INFLATE.with_borrow_mut(|state| {
        let state = &mut state.0;
        state.reset(true);
        let mut overflow = [0u8; 1];
        let written = loop {
            let bytes = input.available()?;
            let before_in = state.total_in();
            let before_out = state.total_out() as usize;
            // The member trailer can start in the chunk after an exact fill.
            let dest = if before_out == output.len() { &mut overflow[..] } else { &mut output[before_out..] };
            let status = timed_decode(|| state.decompress(bytes, dest, zlib_rs::InflateFlush::NoFlush));
            let consumed = (state.total_in() - before_in) as usize;
            let now = state.total_out() as usize;
            if now > output.len() { return Err(INVALID_DATA); }
            match status {
                Ok(zlib_rs::Status::StreamEnd) => break now,
                Ok(zlib_rs::Status::Ok) if consumed != 0 || now != before_out => input.at += consumed,
                _ => return Err(INVALID_DATA),
            }
        };
        input.verify_tail()?;
        Ok(written)
    })
}

/// The BCPack format's constant tables, parsed once for the process. If
/// they do not parse every BCPack request fails: one warning, then debug.
fn bcpack_tables() -> Result<&'static Tables, HRESULT> {
    static TABLES: OnceLock<Result<Tables, String>> = OnceLock::new();
    static WARNED: AtomicBool = AtomicBool::new(false);
    match TABLES.get_or_init(load_bcpack_tables) {
        Ok(tables) => Ok(tables),
        Err(why) if !WARNED.swap(true, Ordering::Relaxed) => {
            tracing::warn!("dstorage: BCPack requests fail: {why} (more at debug)");
            Err(E_NOTIMPL)
        }
        Err(_) => {
            tracing::debug!("dstorage: BCPack request failed: no tables");
            Err(E_NOTIMPL)
        }
    }
}

/// The tables VIctory ships with.
#[cfg(not(test))]
fn load_bcpack_tables() -> Result<Tables, String> {
    Tables::builtin().map_err(|e| format!("the built-in BCPack tables: {e}"))
}

/// Tests decode streams made against tables of their own, from this folder.
#[cfg(test)]
static BCPACK_DIR: OnceLock<std::path::PathBuf> = OnceLock::new();

#[cfg(test)]
fn use_bcpack_tables(dir: std::path::PathBuf) {
    let _ = BCPACK_DIR.set(dir);
}

#[cfg(test)]
fn load_bcpack_tables() -> Result<Tables, String> {
    let dir = BCPACK_DIR.get().ok_or("no folder set for the test tables")?;
    let bytes = std::fs::read(dir.join("tables.bin")).map_err(|e| e.to_string())?;
    Tables::parse(&bytes).map_err(|e| e.to_string())
}

/// A compressed request's source: borrowed from memory, or read from the
/// file.
fn read_source(request: &Request) -> Result<Cow<'_, [u8]>, HRESULT> {
    let size = request.source_size as usize;
    if request.options & MEMORY_SOURCE != 0 {
        // SAFETY: the title's source holds `size` bytes until completion.
        let bytes = unsafe { std::slice::from_raw_parts(request.source.cast(), size) };
        return Ok(Cow::Borrowed(bytes));
    }
    let mut bytes = vec![0; size];
    read_into(request, &mut bytes)?;
    Ok(Cow::Owned(bytes))
}

/// Nanoseconds workers spent reading files, for the debug summary.
static READING: AtomicU64 = AtomicU64::new(0);

/// How often a read the host refuses is tried again (about 0.25 s in all).
const READ_RETRIES: u32 = 8;

/// Fills `out` (the source size) from the request's file or memory.
fn read_into(request: &Request, out: &mut [u8]) -> Result<(), HRESULT> {
    if request.options & MEMORY_SOURCE != 0 {
        // SAFETY: the title's source holds `out.len()` bytes until completion.
        out.copy_from_slice(unsafe { std::slice::from_raw_parts(request.source.cast(), out.len()) });
        return Ok(());
    }
    read_file_into(request, request.offset, out, &mut Vec::new())
}

fn read_file_into(request: &Request, offset: u64, out: &mut [u8], bounce: &mut Vec<u8>) -> Result<(), HRESULT> {
    // SAFETY: a file object we created; the title keeps it open.
    let files = &unsafe { &*request.source.cast::<Instance<File>>() }
        .state
        .files;
    read_files_into(files, offset, out, bounce, READ_RETRIES)
}

fn read_files_into(files: &Files, offset: u64, out: &mut [u8], bounce: &mut Vec<u8>, retries: u32) -> Result<(), HRESULT> {
    read_exact_at(offset, out, retries, |out, offset| files.read_at(out, offset, bounce))
}

fn read_archive_into(file: &std::fs::File, offset: u64, out: &mut [u8]) -> Result<(), HRESULT> {
    read_exact_at(offset, out, 0, |out, offset| file.seek_read(out, offset))
}

fn read_exact_at(
    offset: u64, out: &mut [u8], retries: u32, mut read: impl FnMut(&mut [u8], u64) -> std::io::Result<usize>,
) -> Result<(), HRESULT> {
    offset.checked_add(out.len() as u64).ok_or(E_INVALIDARG)?;
    let started = std::time::Instant::now();
    let (mut done, mut tries) = (0, 0);
    let result = loop {
        if done == out.len() {
            break Ok(());
        }
        let error = match read(&mut out[done..], offset + done as u64) {
            Ok(0) => break Err(END_OF_FILE),
            Ok(n) => {
                done += n;
                continue;
            }
            Err(error) => error,
        };
        // Title memory the GPU side guards again in the moment between our
        // opening it and the kernel's write fails the read (and a busy host
        // can refuse one): opened again and tried again, since the title
        // never learns of a failed read.
        tracing::warn!(
            %error,
            offset,
            size = out.len(),
            done,
            tries,
            "dstorage: a read of the file failed"
        );
        if tries == retries {
            break Err(from_win32(&error));
        }
        std::thread::sleep(std::time::Duration::from_millis(1 << tries));
        tries += 1;
        victory_gpu::kernel_will_write(out.as_ptr() as usize + done, out.len() - done);
    };
    let elapsed = started.elapsed();
    READING.fetch_add(elapsed.as_nanos() as u64, Ordering::Relaxed);
    if let Some(mut timing) = STREAM_TIMING.get() {
        timing.read += elapsed;
        STREAM_TIMING.set(Some(timing));
    }
    result
}

thread_local! {
    static STREAM_TIMING: std::cell::Cell<Option<victory_gpu::StreamRequestTiming>> =
        const { std::cell::Cell::new(None) };
}

fn timed_decode<T>(decode: impl FnOnce() -> T) -> T {
    let Some(before) = STREAM_TIMING.get() else { return decode() };
    let began = std::time::Instant::now();
    let result = decode();
    let mut timing = STREAM_TIMING.get().unwrap_or(before);
    timing.decode += began.elapsed()
        .saturating_sub(timing.read.saturating_sub(before.read))
        .saturating_sub(timing.decode.saturating_sub(before.decode));
    STREAM_TIMING.set(Some(timing));
    result
}

/// Runs `fill` on the destination's first `len` bytes; `fill` returns how
/// many it produced. GPU-visible destinations are host memory like the
/// rest (GPU address = CPU address), so an address is written in place;
/// physical pages are too when they are consecutive pages of one
/// allocation, and otherwise go through a buffer.
#[cfg(test)]
fn into_destination(
    request: &Request,
    len: usize,
    mut fill: impl FnMut(&mut [u8]) -> Result<usize, HRESULT>,
) -> Result<(), HRESULT> {
    into_destination_with_source(request, len, None, |out, _| fill(out).map(|bytes| (bytes, None)))
}

type FilledDestination = (usize, Option<victory_gpu::DecodedTextureSource>);

static PRIVATE_PAGE_COPY_BYTES: AtomicU64 = AtomicU64::new(0);

fn copy_private_to_pages(request: &Request, len: usize, _source: &victory_gpu::PrivateRange) -> Result<(), HRESULT> {
    // SAFETY: the request supplies readable source bytes until completion.
    // Its retained private owner keeps them separate from destination sections.
    let source = unsafe { std::slice::from_raw_parts(request.source.cast::<u8>(), len) };
    let converted = victory_gpu::decoded_texture_source(source);
    let copied = with_page_destinations(request, len, |destination, offset| {
        copy_to_pages(destination, offset, source, converted.as_ref())
    });
    if copied.is_ok() {
        PRIVATE_PAGE_COPY_BYTES.fetch_add(len as u64, Ordering::Relaxed);
    }
    copied
}

fn fill_with_source(
    out: &mut [u8],
    destination: victory_gpu::PackedDestination,
    mut fill: impl FnMut(&mut [u8], victory_gpu::PackedDestination) -> Result<FilledDestination, HRESULT>,
) -> Result<FilledDestination, HRESULT> {
    let (bytes, source) = fill(out, destination)?;
    Ok((bytes, source.or_else(|| victory_gpu::decoded_texture_source(&out[..bytes]))))
}

fn into_destination_with_source(
    request: &Request,
    len: usize,
    deferred: Option<&Arc<super::xmem::DeferredAssetRequest>>,
    mut fill: impl FnMut(&mut [u8], victory_gpu::PackedDestination) -> Result<FilledDestination, HRESULT>,
) -> Result<(), HRESULT> {
    if request.options & PAGE_DESTINATION == 0 {
        if let Some(deferred) = deferred
            && super::xmem::defer_virtual_asset(request.destination as usize, len, deferred, STREAM_TIMING.get())
        {
            return Ok(());
        }
        // Raw reads land through the kernel, which does not fault into the
        // GPU side's guard on title buffers; open them first, and until the
        // bytes are there.
        let writing = victory_gpu::kernel_writing(request.destination as usize, len);
        // SAFETY: the title's destination holds `destination_size` bytes, at
        // least `len`, and nothing else writes it until completion.
        let out = unsafe { std::slice::from_raw_parts_mut(request.destination.cast::<u8>(), len) };
        let filled = fill_with_source(out, victory_gpu::PackedDestination::TitleMemory, &mut fill);
        drop(writing);
        // Again now that the bytes are there: a texture looked at in between
        // was uploaded without them (`xmem::pages_written`).
        if super::xmem::stream_notice() {
            victory_gpu::kernel_will_write(request.destination as usize, len);
        } else {
            victory_gpu::title_memory_written(request.destination as usize, len, false);
        }
        return filled.map(|(bytes, converted)| {
            if bytes != 0 && let Some(read) = geometry_archive() {
                victory_gpu::stream_geometry_source(read, &[victory_gpu::ConvertedSourcePart {
                    address: request.destination as usize, bytes, source_offset: 0, section: 0, section_offset: 0,
                }]);
            }
            if let Some(source) = converted {
                source.publish_virtual(request.destination as usize, bytes);
            }
            if super::xmem::stream_notice() && let Some(timing) = STREAM_TIMING.get() {
                victory_gpu::stream_bytes_ready(request.destination as usize, bytes, timing);
            }
        });
    }
    let mut staged = None;
    with_page_destinations(request, len, |destination, offset| {
        if let Some(deferred) = deferred && destination.defer_asset(deferred) {
            destination.publish_deferred_write(deferred, STREAM_TIMING.get());
            return Ok(());
        }
        into_pages(destination, offset, len, &mut fill, &mut staged)
    })
}

fn into_seekable_destination(
    request: &Request,
    len: usize,
    deferred: Option<&Arc<super::xmem::DeferredAssetRequest>>,
    mut read: impl FnMut(usize, &mut [u8]) -> Result<(), HRESULT>,
) -> Result<(), HRESULT> {
    if request.options & PAGE_DESTINATION == 0 {
        return into_destination_with_source(request, len, deferred, |out, _| {
            read(0, out).map(|()| (len, None))
        });
    }
    let mut chunk = Vec::new();
    with_page_destinations(request, len, |destination, offset| {
        if let Some(deferred) = deferred && destination.defer_asset(deferred) {
            destination.publish_deferred_write(deferred, STREAM_TIMING.get());
            return Ok(());
        }
        let written = destination.fill_scattered(&mut read)
            .or_else(|| destination.with_window(|out| read(0, out)))
            .unwrap_or_else(|| {
                chunk.resize(len.min(SEEKABLE_OUTPUT_CHUNK), 0);
                destination.for_each_subrange(SEEKABLE_OUTPUT_CHUNK, |part, from, bytes| {
                    let output = &mut chunk[..bytes];
                    read(from, output)?;
                    write_pages(part, (offset + from) % PAGE, output)
                })
            });
        // Invalidate the attempted destination even if I/O failed partway.
        destination.publish_write(len, written.is_ok().then_some((len, None)), STREAM_TIMING.get());
        written
    })
}

fn with_page_destinations(
    request: &Request,
    len: usize,
    mut write: impl FnMut(&super::xmem::PhysicalDestination, usize) -> Result<(), HRESULT>,
) -> Result<(), HRESULT> {
    let offset = (request.page_offset & 0xffff) as usize;
    let list = request.destination.cast();
    let (mut pages, mut destination) = page_list(list, offset, len).ok_or(E_INVALIDARG)?;
    // The title sees its destination through the pages its list names: if
    // it names others by the time the data is written, they get it as well.
    // (Said aloud: by the title's protocol a submitted request's list stays
    // as it is.)
    for _ in 0..3 {
        write(&destination, offset)?;
        let now = read_list(list, offset, len);
        if now == pages {
            break;
        }
        let Some(next) = super::xmem::physical_destination(&now, offset, len) else {
            break;
        };
        tracing::warn!(
            list = format_args!("{list:p}"),
            offset,
            len,
            first = pages.first(),
            first_now = now.first(),
            "dstorage: a destination's page list changed during the write; written to its new pages too"
        );
        pages = now;
        destination = next;
    }
    Ok(())
}

/// Runs `fill` on `len` bytes of `pages`, from `offset` into the first.
fn into_pages(
    destination: &super::xmem::PhysicalDestination,
    offset: usize,
    len: usize,
    mut fill: impl FnMut(&mut [u8], victory_gpu::PackedDestination) -> Result<FilledDestination, HRESULT>,
    staged: &mut Option<(Vec<u8>, Option<victory_gpu::DecodedTextureSource>)>,
) -> Result<(), HRESULT> {
    if let Some((data, converted)) = staged {
        return copy_to_pages(destination, offset, data, converted.as_ref());
    }
    // Consecutive pages of one allocation (the usual case): written in
    // place through one view.
    if let Some(filled) = destination.with_window(|out| {
        fill_with_source(out, victory_gpu::PackedDestination::TitleMemory, &mut fill)
    }) {
        let completed = filled.as_ref().ok().map(|(bytes, source)| (*bytes, source.as_ref()));
        destination.publish_write(len, completed, STREAM_TIMING.get());
        return filled.map(drop);
    }
    let mut data = vec![0; len];
    let (n, converted) = fill_with_source(&mut data, victory_gpu::PackedDestination::Scratch, fill)?;
    data.truncate(n);
    let (data, converted) = staged.insert((data, converted));
    copy_to_pages(destination, offset, data, converted.as_ref())
}

fn copy_to_pages(
    destination: &super::xmem::PhysicalDestination,
    offset: usize,
    data: &[u8],
    converted: Option<&victory_gpu::DecodedTextureSource>,
) -> Result<(), HRESULT> {
    write_pages(destination, offset, data)?;
    let len = data.len();
    destination.publish_write(len, Some((len, converted)), STREAM_TIMING.get());
    Ok(())
}

fn write_pages(destination: &super::xmem::PhysicalDestination, offset: usize, data: &[u8]) -> Result<(), HRESULT> {
    // Retry commitment or mapping failures against the retained sections.
    let len = data.len();
    static RETRIES: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    let retries = *RETRIES.get_or_init(|| {
        std::env::var("VICTORY_DSTORAGE_RETRIES").ok().and_then(|v| v.parse().ok()).unwrap_or(12)
    });
    let mut written = destination.copy_from(data);
    let mut tries = 0;
    while written.is_none() && tries < retries {
        std::thread::sleep(std::time::Duration::from_millis((2u64 << tries.min(6)).min(128)));
        tries += 1;
        written = destination.copy_from(data);
    }
    if written.is_some() {
        if tries > 0 {
            tracing::info!(offset, len, tries, "dstorage: a destination's physical pages written after a retry");
        }
        Ok(())
    } else {
        tracing::warn!(last_error = std::io::Error::last_os_error().raw_os_error(), "dstorage: retained destination mapping retries used up");
        // Said aloud: the title never reads a request's result
        // (it only polls for completion), so a destination left unwritten
        // is a model or texture that silently holds whatever its pages
        // held before.
        tracing::warn!(
            offset,
            len,
            "dstorage: a destination's physical pages could not be mapped; its request fails"
        );
        Err(E_INVALIDARG)
    }
}

/// The page numbers `list` holds now, one per 64 KiB of destination.
fn read_list(list: *const usize, offset: usize, len: usize) -> Vec<usize> {
    (0..(offset + len).div_ceil(PAGE))
        // SAFETY: the title passes a page number per 64 KiB of
        // destination, which holds at least `len` bytes from `offset`;
        // it may be writing them.
        .map(|i| unsafe { list.add(i).read_volatile() })
        .collect()
}

/// The request's page numbers. A list is the part of the title's own page
/// table (one number per 64 KiB of its address range) that describes the
/// destination, filled in when the title submits the batch, so it is valid
/// here. It is only ever overwritten: an address the title unmapped keeps
/// the number of the page it had, which the title maps elsewhere soon after,
/// so a number the title owns says nothing about whether it is the right
/// one ([`half_submits`]). Page 0 does (an address never mapped yet): a list
/// with a page the title does not own is read again for a while, up to
/// 1.5 s. Retain that exact backing through decode, retries and publication.
fn page_list(list: *const usize, offset: usize, len: usize) -> Option<(Vec<usize>, super::xmem::PhysicalDestination)> {
    let mut pages = read_list(list, offset, len);
    let mut destination = super::xmem::physical_destination(&pages, offset, len);
    if destination.is_some() {
        return destination.map(|destination| (pages, destination));
    }
    // Timed from here: what took long before was the lock on the page table
    // (which the title's mapping calls hold), not the list.
    let started = std::time::Instant::now();
    while destination.is_none() && started.elapsed().as_millis() < 1500 {
        std::thread::sleep(std::time::Duration::from_millis(1));
        pages = read_list(list, offset, len);
        destination = super::xmem::physical_destination(&pages, offset, len);
    }
    tracing::warn!(
        ms = started.elapsed().as_millis() as u64,
        known = destination.is_some(),
        "dstorage: a destination's page list was not filled in yet"
    );
    destination.map(|destination| (pages, destination))
}

/// Slots by the 2020 order, which the argument shapes at
/// the title's call sites match (0x18, 0x20, 0x30 and 0x40 are called).
static QUEUE_VTABLE: Methods<12> = Methods([
    missing::<0> as *const (),
    add_ref_instance::<Queue> as *const (),
    release::<Queue> as *const (),
    enqueue_request as *const (), // 0x18
    enqueue_status as *const (),  // 0x20
    enqueue_signal as *const (), // 0x28
    submit as *const (),          // 0x30
    cancel_requests_with_tag as *const (), // 0x38
    close as *const (),           // 0x40
    get_error_event as *const (), // 0x48
    retrieve_error_record as *const (), // 0x50
    query_queue as *const (), // 0x58
]);

pub(crate) fn module() -> HleModule {
    HleModule {
        name: "dstorage",
        dlls: &["xcrdapi.dll"],
        exports: vec![hle_export!(DStorageGetFactory)],
    }
}

#[cfg(test)]
mod tests {
    use std::os::windows::ffi::OsStrExt;
    use std::time::{Duration, Instant};

    use super::*;
    use crate::modules::xgameruntime::method;

    fn call<F: Copy>(object: *mut c_void, slot: usize) -> F {
        // SAFETY: every object here starts with the runtime header.
        method(unsafe { &*object.cast::<Object>() }, slot)
    }

    fn factory() -> *mut c_void {
        let mut factory = std::ptr::null_mut();
        assert_eq!(DStorageGetFactory(&FACTORY, &mut factory), S_OK);
        factory
    }

    fn open(path: &std::path::Path) -> *mut c_void {
        let wide: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
        let open: extern "system" fn(*mut c_void, *const u16, *const Guid, Out) -> HRESULT =
            call(factory(), 0x20);
        let mut file = std::ptr::null_mut();
        assert_eq!(
            open(factory(), wide.as_ptr(), std::ptr::null(), &mut file),
            S_OK
        );
        file
    }

    fn status_array(capacity: u32) -> *mut c_void {
        let create: extern "system" fn(
            *mut c_void,
            u32,
            *const c_char,
            *const Guid,
            Out,
        ) -> HRESULT = call(factory(), 0x28);
        let mut array = std::ptr::null_mut();
        let name = c"test".as_ptr();
        assert_eq!(
            create(factory(), capacity, name, std::ptr::null(), &mut array),
            S_OK
        );
        array
    }

    fn new_queue(source_type: u64) -> *mut c_void {
        let create: extern "system" fn(*mut c_void, *const QueueDesc, *const Guid, Out) -> HRESULT =
            call(factory(), 0x50);
        let desc = QueueDesc {
            source_type,
            capacity: 0x80,
            priority: 0,
            name: c"test".as_ptr(),
            unknown: 1,
        };
        let mut queue = std::ptr::null_mut();
        assert_eq!(create(factory(), &desc, std::ptr::null(), &mut queue), S_OK);
        queue
    }

    fn request(
        options: u64,
        destination: *mut c_void,
        destination_size: usize,
        source: *const c_void,
        offset: u64,
        source_size: usize,
    ) -> Request {
        Request {
            options,
            destination,
            page_offset: 0,
            destination_size: destination_size as u32,
            source,
            offset,
            source_size: source_size as u32,
            intermediate_size: 0,
            tag: 0,
            name: std::ptr::null(),
        }
    }

    fn enqueue(queue: *mut c_void, request: &Request) {
        let f: extern "system" fn(*mut c_void, *const Request) = call(queue, 0x18);
        f(queue, request);
    }

    fn enqueue_status(queue: *mut c_void, array: *mut c_void, index: u32) {
        let f: extern "system" fn(*mut c_void, *mut c_void, u32) = call(queue, 0x20);
        f(queue, array, index);
    }

    fn void(object: *mut c_void, slot: usize) {
        let f: extern "system" fn(*mut c_void) = call(object, slot);
        f(object);
    }

    fn result(array: *mut c_void, index: u32) -> HRESULT {
        let f: extern "system" fn(*mut c_void, u32) -> HRESULT = call(array, 0x20);
        f(array, index)
    }

    /// Polls as the title does, then returns the entry's result.
    fn wait(array: *mut c_void, index: u32) -> HRESULT {
        let done: extern "system" fn(*mut c_void, u32) -> bool = call(array, 0x18);
        let start = Instant::now();
        while !done(array, index) {
            assert!(start.elapsed() < Duration::from_secs(10), "never completed");
            std::thread::sleep(Duration::from_millis(1));
        }
        result(array, index)
    }

    fn file_with(bytes: &[u8]) -> (tempfile::TempDir, *mut c_void) {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("data.bin");
        std::fs::write(&path, bytes).unwrap();
        let file = open(&path);
        (dir, file)
    }

    fn pattern(n: usize) -> Vec<u8> {
        (0..n).map(|i| (i * 7 + i / 251) as u8).collect()
    }

    #[test]
    fn request_layout_is_the_titles() {
        assert_eq!(size_of::<Request>(), 0x48);
        assert_eq!(std::mem::offset_of!(Request, destination_size), 0x18);
        assert_eq!(std::mem::offset_of!(Request, source), 0x20);
        assert_eq!(std::mem::offset_of!(Request, source_size), 0x30);
        assert_eq!(std::mem::offset_of!(Request, name), 0x40);
        assert_eq!(std::mem::offset_of!(QueueDesc, unknown), 0x18);
    }

    fn compress_zlib(plain: &[u8]) -> Vec<u8> {
        let mut buf = vec![0u8; zlib_rs::compress_bound(plain.len())];
        let (packed, rc) =
            zlib_rs::compress_slice(&mut buf, plain, zlib_rs::DeflateConfig::new(6));
        assert_eq!(rc, zlib_rs::ReturnCode::Ok);
        packed.to_vec()
    }

    #[test]
    fn raw_and_zlib_reads_from_a_file() {
        let plain = pattern(300_000);
        let packed = compress_zlib(&plain);
        let mut contents = plain.clone();
        contents.extend_from_slice(&packed);
        let (_dir, file) = file_with(&contents);
        let (queue, array) = (new_queue(0), status_array(1));

        let mut raw = vec![0u8; 1000];
        let mut inflated = vec![0u8; plain.len()];
        let at = |b: &mut Vec<u8>| b.as_mut_ptr().cast();
        enqueue(queue, &request(0, at(&mut raw), 1000, file, 5000, 1000));
        let offset = plain.len() as u64;
        let zlib = request(
            ZLIB,
            at(&mut inflated),
            plain.len(),
            file,
            offset,
            packed.len(),
        );
        enqueue(queue, &zlib);
        enqueue_status(queue, array, 0);
        assert_eq!(result(array, 0), E_PENDING, "pending until done");
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        assert_eq!(raw, plain[5000..6000]);
        assert_eq!(inflated, plain);
        void(queue, 0x40);
    }

    #[test]
    fn chunked_zlib_file_input_matches_a_complete_input_read() {
        let mut random = 0x9e37_79b9u32;
        let plain: Vec<_> = (0..2 * ZLIB_FILE_CHUNK).map(|_| {
            random ^= random << 13;
            random ^= random >> 17;
            random ^= random << 5;
            random as u8
        }).collect();
        let packed = compress_zlib(&plain);
        assert!(packed.len() > ZLIB_FILE_CHUNK);
        let mut archive = vec![0; 27];
        archive.extend_from_slice(&packed);
        archive.resize(archive.len() + ZLIB_FILE_CHUNK, 0);
        let (_dir, file) = file_with(&archive);
        let mut r = request(ZLIB | 4 << 1, std::ptr::null_mut(), 16, file, 27, archive.len() - 27);
        r.intermediate_size = plain.len() as u32;
        assert_eq!(staging_bytes(&r), Ok((ZLIB_FILE_CHUNK + BCPACK_INFLATE_CHUNK + 10_240) as u64));
        let mut out = vec![0; plain.len()];
        assert_eq!(inflate_file_chunks(&r, &mut out), Ok(plain.len()));
        assert_eq!(out, plain);
        assert_eq!(inflate_file_chunks(&r, &mut out[..plain.len() - 1]), Err(INVALID_DATA));
        r.source_size += 1;
        assert_eq!(inflate_file_chunks(&r, &mut out), Err(END_OF_FILE));
        release::<File>(file.cast());
    }

    #[test]
    fn memory_sources_inflate_too() {
        let plain = pattern(70_000);
        let packed = compress_zlib(&plain);
        let (queue, array) = (new_queue(1), status_array(1));
        let mut out = vec![0u8; plain.len()];
        let options = ZLIB | MEMORY_SOURCE;
        let r = request(
            options,
            out.as_mut_ptr().cast(),
            out.len(),
            packed.as_ptr().cast(),
            0,
            packed.len(),
        );
        enqueue(queue, &r);
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        assert_eq!(out, plain);
    }

    #[test]
    fn statuses_complete_in_order_with_the_first_failure() {
        let contents = pattern(4096);
        let (_dir, file) = file_with(&contents);
        let (queue, array) = (new_queue(0), status_array(3));
        // Requests in flight together run in any order, so none of them
        // shares a destination (failed ones leave theirs undefined).
        let mut buffers = [[0u8; 16]; 5];
        let [failed, failed_too, out, other, bcpack] = buffers.each_mut().map(|b| b.as_mut_ptr().cast());

        // Segment 0: a read past the end, then a bad stream; the first wins.
        enqueue(queue, &request(0, failed, 16, file, 4090, 16));
        enqueue(queue, &request(ZLIB, failed_too, 16, file, 0, 16));
        enqueue_status(queue, array, 0);
        // Segment 1: two reads.
        enqueue(queue, &request(0, other, 16, file, 0, 16));
        enqueue(queue, &request(0, out, 16, file, 100, 16));
        enqueue_status(queue, array, 1);
        void(queue, 0x30);
        // Segment 2: a BCPack request (BC7) whose stream is empty fails.
        with_test_tables();
        enqueue(queue, &request(7 << 1, bcpack, 16, file, 0, 0));
        enqueue_status(queue, array, 2);
        void(queue, 0x30);

        assert_eq!(wait(array, 2), INVALID_DATA);
        assert_eq!(result(array, 0), END_OF_FILE);
        assert_eq!(result(array, 1), S_OK);
        assert_eq!(buffers[2], contents[100..116]);
        assert_eq!(buffers[3], contents[..16]);
    }

    #[test]
    fn half_a_queue_waits_for_the_submit() {
        use crate::modules::xmem;
        // Two pages the title owns: the one its list still names from
        // earlier, and the one it maps for this batch when it submits.
        let mut pages = [0usize; 2];
        let mut n = 2;
        assert_eq!(xmem::XMemAllocatePhysicalPages(0, &mut n, pages.as_mut_ptr()), 1);
        let [stale, right] = pages;
        let plain = pattern(64);
        let mut list = [stale];
        let (queue, array) = (new_queue(1), status_array(1));
        // More than half of the queue's 128.
        for i in 0..100 {
            let mut r = request(
                PAGE_DESTINATION | MEMORY_SOURCE,
                list.as_mut_ptr().cast(),
                plain.len(),
                plain.as_ptr().cast(),
                0,
                plain.len(),
            );
            r.page_offset = i * 64;
            enqueue(queue, &r);
        }
        std::thread::sleep(Duration::from_millis(50));
        // SAFETY: our own list, which a worker may be reading.
        unsafe { std::ptr::write_volatile(list.as_mut_ptr(), right) };
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        let bytes = |page: usize| -> Vec<u8> {
            xmem::page_window(&[page], 0, 6400).unwrap().bytes().to_vec()
        };
        assert!(bytes(stale) == [0; 6400], "written to the page the list named before");
        assert!(bytes(right) == plain.repeat(100), "not written to the page the list names");
    }

    #[test]
    fn a_full_queue_submits_itself() {
        let (_dir, file) = file_with(&pattern(64));
        let create: extern "system" fn(*mut c_void, *const QueueDesc, *const Guid, Out) -> HRESULT =
            call(factory(), 0x50);
        let desc = QueueDesc {
            source_type: 0,
            capacity: 4,
            priority: 1,
            name: c"small".as_ptr(),
            unknown: 1,
        };
        let mut queue = std::ptr::null_mut();
        assert_eq!(create(factory(), &desc, std::ptr::null(), &mut queue), S_OK);
        let array = status_array(1);
        let mut outs = [[0u8; 16]; 4];
        for out in &mut outs[..2] {
            enqueue(queue, &request(0, out.as_mut_ptr().cast(), 16, file, 8, 16));
        }
        enqueue_status(queue, array, 0);
        std::thread::sleep(Duration::from_millis(20));
        assert_eq!(result(array, 0), E_PENDING, "three of four: not submitted");
        // One more than fits: would wait for good.
        for out in &mut outs[2..] {
            enqueue(queue, &request(0, out.as_mut_ptr().cast(), 16, file, 8, 16));
        }
        assert_eq!(wait(array, 0), S_OK);
        void(queue, 0x40);
        assert!(outs[..2].iter().all(|out| out[..] == pattern(64)[8..24]));
    }

    #[test]
    fn a_list_that_changes_during_the_write_has_its_new_pages_written() {
        use crate::modules::xmem;
        let mut pages = [0usize; 4];
        let mut n = 4;
        assert_eq!(xmem::XMemAllocatePhysicalPages(0, &mut n, pages.as_mut_ptr()), 1);
        // In place (consecutive pages) and through a buffer.
        for (old, decodes) in [([pages[0], pages[1]], 2), ([pages[1], pages[0]], 1)] {
            let new = [pages[3], pages[2]];
            let mut list = old;
            let at = list.as_mut_ptr();
            let len = PAGE + 100;
            let r = request(PAGE_DESTINATION, at.cast(), len, std::ptr::null(), 0, len);
            let mut runs = 0;
            let written = into_destination(&r, len, |out| {
                runs += 1;
                out.fill(0xa5);
                // SAFETY: our own list.
                unsafe { at.cast::<[usize; 2]>().write_volatile(new) };
                Ok(out.len())
            });
            assert_eq!((written, runs), (Ok(()), decodes));
            assert!(xmem::page_window(&new[..1], 0, PAGE).unwrap().bytes().iter().all(|&b| b == 0xa5));
            assert!(xmem::page_window(&new[1..], 0, 100).unwrap().bytes().iter().all(|&b| b == 0xa5));
            for page in new {
                xmem::page_window(&[page], 0, PAGE).unwrap().bytes().fill(0);
            }
        }
    }

    #[test]
    fn a_read_into_memory_guarded_for_a_moment_is_tried_again() {
        use windows_sys::Win32::System::Memory::{
            MEM_COMMIT, MEM_RESERVE, PAGE_READWRITE, PAGE_READONLY, VirtualAlloc, VirtualProtect,
        };
        let plain = pattern(3 * 4096);
        let (_dir, file) = file_with(&plain);
        // SAFETY: a fresh allocation; its middle page is read-only until the
        // thread opens it, as a guard of the GPU side's would be.
        let at = unsafe {
            VirtualAlloc(std::ptr::null(), plain.len(), MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE)
        } as usize;
        assert_ne!(at, 0);
        let protect = move |to| {
            let mut old = 0;
            // SAFETY: as above.
            unsafe { VirtualProtect((at + 4096) as *const _, 4096, to, &mut old) }
        };
        assert_ne!(protect(PAGE_READONLY), 0);
        let opener = std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(20));
            protect(PAGE_READWRITE)
        });
        let r = request(0, at as *mut c_void, plain.len(), file, 0, plain.len());
        assert_eq!(execute(&r, &mut victory_gpu::PackedTextureReader::default(), None, StagingPlan::default(), |_| {}), Ok(()));
        assert_ne!(opener.join().unwrap(), 0);
        // SAFETY: as above, all of it readable.
        assert_eq!(unsafe { std::slice::from_raw_parts(at as *const u8, plain.len()) }, plain);
    }

    /// What ways of reading a file give, at `VICTORY_BENCH_FILE` (a file of
    /// the title's, only read): 24 threads, requests of 48 KiB at random,
    /// first from places nobody read lately, then the same once more.
    /// `VICTORY_BENCH_FILE=... cargo test --release -p victory-hle --lib
    /// read_bench -- --ignored --nocapture`
    #[test]
    #[ignore = "a benchmark"]
    fn read_bench() {
        const THREADS: usize = 24;
        const SIZE: usize = 48 << 10;
        const READS: usize = 12_000;
        let path = std::env::var("VICTORY_BENCH_FILE").expect("VICTORY_BENCH_FILE");
        let len = std::fs::metadata(&path).unwrap().len();
        let mut seed = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as u64 | 1;
        let mut random = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for round in 0..2 {
            for mode in [Io::One, Io::Handles, Io::Overlapped, Io::Direct] {
                let file = Files::open_for_test(&path, mode);
                let at: Vec<u64> = (0..READS).map(|_| (random() % (len - SIZE as u64)) & !15).collect();
                for pass in ["cold", "again"] {
                    let next = std::sync::atomic::AtomicUsize::new(0);
                    let busy = AtomicU64::new(0);
                    let start = Instant::now();
                    std::thread::scope(|s| {
                        for _ in 0..THREADS {
                            s.spawn(|| {
                                let mut out = vec![0u8; SIZE];
                                let mut bounce = Vec::new();
                                while let Some(&at) = at.get(next.fetch_add(1, Ordering::Relaxed)) {
                                    let began = Instant::now();
                                    let mut done = 0;
                                    while done < SIZE {
                                        done += file.read_at(&mut out[done..], at + done as u64, &mut bounce).unwrap();
                                    }
                                    busy.fetch_add(began.elapsed().as_micros() as u64, Ordering::Relaxed);
                                }
                            });
                        }
                    });
                    let took = start.elapsed().as_secs_f64();
                    println!(
                        "{round} {mode:?} {pass}: {:.0} MB/s, {:.2} ms a read",
                        (READS * SIZE) as f64 / took / 1e6,
                        busy.load(Ordering::Relaxed) as f64 / READS as f64 / 1e3
                    );
                }
            }
        }
    }

    /// Every way of reading a file gives its bytes, also past its end.
    #[test]
    fn every_way_of_reading_gives_the_same_bytes() {
        let plain = pattern(300_001);
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("data.bin");
        std::fs::write(&path, &plain).unwrap();
        for mode in [Io::One, Io::Handles, Io::Overlapped, Io::Direct] {
            let file = Files::open_for_test(path.to_str().unwrap(), mode);
            let mut bounce = Vec::new();
            for (at, len) in [(0, 4096), (1, 100), (4095, 2), (8192, 200_000), (12_345, 250_000), (299_990, 11), (300_000, 1)] {
                let mut out = vec![0u8; len];
                let mut done = 0;
                while done < len {
                    let n = file.read_at(&mut out[done..], (at + done) as u64, &mut bounce).unwrap();
                    assert_ne!(n, 0, "{mode:?} {at} {len}");
                    done += n;
                }
                assert!(out == plain[at..at + len], "{mode:?} {at} {len}");
            }
            let mut out = [0u8; 16];
            assert_eq!(file.read_at(&mut out, 299_999, &mut bounce).unwrap(), 2, "{mode:?}");
            assert_eq!(file.read_at(&mut out, 300_001, &mut bounce).unwrap(), 0, "{mode:?}");
            assert_eq!(file.read_at(&mut out, 400_000, &mut bounce).unwrap(), 0, "{mode:?}");
        }
    }

    /// Lanes without workers: what `start` picks, and when statuses land.
    fn lanes(staging: u64) -> Lanes {
        Lanes {
            fences_ready: Vec::new(),
            lanes: HashMap::new(),
            next_id: 0,
            next_seq: 0,
            staged: 0,
            staging,
            staging_peak: 0,
            staging_released_early: 0,
            oversized: 0,
            clock: [0; 3],
            now: 0,
            lane_now: [0; 3],
            done: Default::default(),
            refused: 0,
            bcpack: Default::default(),
            since: None,
        }
    }

    fn read(lanes: &mut Lanes, id: u64, options: u64, size: u32) {
        let mut r = request(options, std::ptr::null_mut(), 0, std::ptr::null(), 0, 0);
        (r.destination_size, r.source_size) = (size, size);
        let lane = lanes.lanes.get_mut(&id).unwrap();
        let note = Note::default();
        lane.unsubmitted.push(Command::Read(Read::new(r, note)));
    }

    #[test]
    fn priorities_share_by_bytes_about_tenfold() {
        let mut l = lanes(STAGING);
        l.lanes.insert(0, Lane::new(0, 4096));
        l.lanes.insert(1, Lane::new(1, 4096));
        l.lanes.insert(2, Lane::new(2, 4096)); // real-time: as high
        for _ in 0..400 {
            for id in 0..3 {
                read(&mut l, id, 0, 4096);
            }
        }
        (0..3).for_each(|id| l.submit(id, false));
        let mut started = [0u32; 3];
        for _ in 0..330 {
            let job = l.start().unwrap();
            started[job.lane as usize] += 1;
            l.finish(&job, Ok(()));
        }
        // Normal gets about a tenth of what high and real-time get together.
        assert_eq!(started[1] + started[2], 300, "{started:?}");
        assert_eq!(started[0], 30, "{started:?}");
        assert!(started[1].abs_diff(started[2]) <= 1, "{started:?}");
    }

    #[test]
    fn cancellation_matches_mask_without_touching_running_or_later_requests() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 64));
        for tag in [0x11, 0x12, 0x23] {
            read(&mut l, 0, ZLIB, 30);
            let Some(Command::Read(read)) = l.lanes.get_mut(&0).unwrap().unsubmitted.last_mut() else { unreachable!() };
            read.request.tag = tag;
        }
        l.submit(0, false);
        let running = l.start().unwrap();
        assert_eq!(running.request.tag, 0x11);
        assert_eq!(l.cancel(0, 0xf0, 0x10).0, 1);
        assert_eq!(l.staged, 30, "running destination remains owned");
        read(&mut l, 0, ZLIB, 30);
        let Some(Command::Read(read)) = l.lanes.get_mut(&0).unwrap().unsubmitted.last_mut() else { unreachable!() };
        read.request.tag = 0x12;
        l.submit(0, false);
        l.finish(&running, Ok(()));
        let earlier = l.start().unwrap();
        assert_eq!(earlier.request.tag, 0x23);
        l.finish(&earlier, Ok(()));
        let later = l.start().unwrap();
        assert_eq!(later.request.tag, 0x12, "later enqueue is outside the cancellation cutoff");
        l.finish(&later, Ok(()));
        assert_eq!(l.staged, 0);
    }

    #[test]
    fn out_of_order_finishes_release_payload_budget_but_retain_fifo_queue_slots() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 4));
        for _ in 0..3 { read(&mut l, 0, ZLIB, 10); }
        l.submit(0, false);
        let (first, second, third) = (l.start().unwrap(), l.start().unwrap(), l.start().unwrap());
        l.finish(&second, Ok(()));
        l.finish(&third, Ok(()));
        assert_eq!(l.staged, 10, "finished decode scratch is already released");
        assert_eq!(l.lanes[&0].entries(), 3, "later completions still occupy FIFO slots");
        l.finish(&first, Ok(()));
        assert_eq!((l.staged, l.lanes[&0].entries()), (0, 0));
    }

    #[test]
    fn error_records_retire_in_queue_order_and_do_not_consume_status_failures() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 8));
        read(&mut l, 0, ZLIB, 10);
        read(&mut l, 0, ZLIB, 10);
        l.submit(0, false);
        let (first, second) = (l.start().unwrap(), l.start().unwrap());
        let errors = l.lanes[&0].errors.clone();
        l.finish(&second, Err(-22));
        assert_eq!(errors.take().failure_count, 0, "earlier read has not retired");
        l.finish(&first, Err(-11));
        let record = errors.take();
        assert_eq!((record.failure_count, record.hr), (2, -11));
        let array = status_array(1).cast::<Instance<StatusArray>>();
        unsafe { &*array }.state.entries[0].store(E_PENDING, Ordering::Release);
        add_ref_instance(array);
        l.lanes.get_mut(&0).unwrap().unsubmitted.push(Command::Status(Status { array, index: 0, enqueued: 0 }));
        l.submit(0, false);
        assert_eq!(unsafe { &*array }.state.entries[0].load(Ordering::Acquire), -11);
        release(array);
    }

    #[test]
    fn query_uses_owned_base_description_and_counts_slots_until_close() {
        assert_eq!(std::mem::size_of::<QueueBaseDesc>(), 24);
        assert_eq!(std::mem::size_of::<QueueInfo>(), 32);
        assert_eq!(std::mem::offset_of!(QueueInfo, empty), 24);
        let queue = new_queue(0).cast::<Instance<Queue>>();
        let mut info = std::mem::MaybeUninit::<QueueInfo>::uninit();
        query_queue(queue, info.as_mut_ptr());
        let first = unsafe { info.assume_init() };
        assert_eq!((first.description.capacity, first.empty), (128, 127));
        assert_eq!(unsafe { CStr::from_ptr(first.description.name) }.to_bytes(), b"test");
        let r = request(MEMORY_SOURCE, std::ptr::null_mut(), 0, std::ptr::null(), 0, 0);
        enqueue_request(queue, &r);
        let mut info = std::mem::MaybeUninit::<QueueInfo>::uninit();
        query_queue(queue, info.as_mut_ptr());
        assert_eq!(unsafe { info.assume_init() }.empty, 126);
        close(queue);
        let mut info = std::mem::MaybeUninit::<QueueInfo>::uninit();
        query_queue(queue, info.as_mut_ptr());
        let closed = unsafe { info.assume_init() };
        assert_eq!((closed.empty, closed.until_submit), (0, 0));
        assert_eq!(closed.description.capacity, 128);
        release(queue);
    }

    #[test]
    fn cancellation_keeps_status_entries_and_does_not_report_an_error() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 64));
        read(&mut l, 0, ZLIB, 30);
        let array = status_array(1).cast::<Instance<StatusArray>>();
        unsafe { &*array }.state.entries[0].store(E_PENDING, Ordering::Release);
        add_ref_instance(array);
        l.lanes.get_mut(&0).unwrap().unsubmitted.push(Command::Status(Status { array, index: 0, enqueued: 0 }));
        assert_eq!(l.cancel(0, 0, 1).0, 0, "value bits outside mask cannot match");
        assert_eq!(l.cancel(0, 0, 0).0, 1);
        l.submit(0, false);
        assert!(l.start().is_none());
        assert_eq!(unsafe { &*array }.state.entries[0].load(Ordering::Acquire), S_OK);
        release(array);
    }

    #[test]
    fn staging_bounds_compressed_bytes_in_flight() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 64));
        read(&mut l, 0, ZLIB, 60);
        read(&mut l, 0, ZLIB, 60);
        read(&mut l, 0, 0, 1000); // raw: straight to its destination
        l.submit(0, false);
        let first = l.start().unwrap();
        assert!(l.start().is_none(), "60 + 60 > 100");
        l.finish(&first, Ok(()));
        let second = l.start().unwrap();
        let raw = l.start().unwrap();
        assert_eq!((second.staging, raw.staging), (60, 0));
        // Oversized requests complete as failures without waiting for budget.
        read(&mut l, 0, ZLIB, 500);
        l.submit(0, false);
        let oversized = l.start().unwrap();
        assert_eq!((oversized.staging, oversized.admission_error), (0, Some(E_OUTOFMEMORY)));
        l.finish(&oversized, Err(E_OUTOFMEMORY));
        l.finish(&second, Ok(()));
        l.finish(&raw, Ok(()));
        assert_eq!((l.staged, l.staging_peak, l.oversized), (0, 60, 1));
    }

    #[test]
    fn staging_accounts_for_borrowed_input_combined_decode_and_scatter_output() {
        let mut r = request(0, std::ptr::null_mut(), 16, std::ptr::null(), 0, 32);
        r.intermediate_size = 48;
        for (options, expected) in [(0, 0), (MEMORY_SOURCE, 0), (PAGE_DESTINATION, 32),
            (PAGE_DESTINATION | MEMORY_SOURCE, 32), (ZLIB, 32), (ZLIB | MEMORY_SOURCE, 0),
            (ZLIB | PAGE_DESTINATION, 48), (ZLIB | MEMORY_SOURCE | PAGE_DESTINATION, 16),
            (4 << 1, 32 + 10240), (4 << 1 | MEMORY_SOURCE, 10240),
            (ZLIB | 4 << 1 | PAGE_DESTINATION, 48 + 16 + 10240),
            (ZLIB | 4 << 1 | MEMORY_SOURCE | PAGE_DESTINATION, 48 + 16 + 10240)] {
            r.options = options;
            assert_eq!(staging_bytes(&r), Ok(expected), "options {options:#x}");
        }
        r.options = ZLIB | 4 << 1 | PAGE_DESTINATION;
        r.source_size = 100_000;
        assert_eq!(staging_bytes(&r), Ok(100_064), "cached fallback can overlap input, intermediate and output");
        r.options = 2 << 1;
        assert_eq!(staging_bytes(&r), Err(INVALID_DATA));
        r.options = ZLIB | 4 << 1 | PAGE_DESTINATION;
        r.source_size = 100_000;
        assert_eq!(staging_bytes(&r), Ok(100_064), "the cached fallback phase dominates");
    }

    #[test]
    fn budget_wait_in_one_lane_does_not_block_another_and_failed_jobs_release_budget() {
        let mut l = lanes(100);
        l.lanes.insert(0, Lane::new(0, 64));
        l.lanes.insert(1, Lane::new(0, 64));
        read(&mut l, 0, ZLIB, 80);
        read(&mut l, 0, ZLIB, 80);
        l.submit(0, false);
        let first = l.start().unwrap();
        read(&mut l, 1, ZLIB | MEMORY_SOURCE | PAGE_DESTINATION, 16);
        l.submit(1, false);
        let small = l.start().unwrap();
        assert_eq!((small.lane, l.staged), (1, 96));
        assert!(l.start().is_none());
        l.finish(&small, Err(INVALID_DATA));
        l.finish(&first, Err(INVALID_DATA));
        let last = l.start().unwrap();
        l.finish(&last, Ok(()));
        assert_eq!((l.staged, l.staging_peak), (0, 96));
    }

    #[test]
    fn combined_memory_decode_is_bounded_across_queues_and_close_discards_no_reservation() {
        let charge = 48 + 16 + 10240;
        let mut l = lanes(2 * charge);
        for id in 0..3 {
            l.lanes.insert(id, Lane::new(0, 64));
            let mut r = request(ZLIB | 4 << 1 | MEMORY_SOURCE | PAGE_DESTINATION,
                std::ptr::null_mut(), 16, std::ptr::null(), 0, 32);
            r.intermediate_size = 48;
            l.lanes.get_mut(&id).unwrap().unsubmitted.push(Command::Read(Read::new(r, Note::default())));
            l.submit(id, false);
        }
        let (a, b) = (l.start().unwrap(), l.start().unwrap());
        assert!(l.start().is_none());
        let pending = l.lanes.values_mut().find(|lane| !lane.reads.is_empty()).unwrap();
        pending.closed = true;
        pending.reads.clear();
        l.finish(&a, Err(INVALID_DATA));
        l.finish(&b, Ok(()));
        assert!(l.start().is_none());
        assert_eq!((l.staged, l.staging_peak), (0, 2 * charge));
    }

    #[test]
    fn oversized_request_reports_failure_in_order_and_the_next_request_still_completes() {
        let (queue, array) = (new_queue(1), status_array(2));
        let mut out = [0u8; 4];
        // Null input is safe even if admission regresses: execute would return
        // E_INVALIDARG. E_OUTOFMEMORY proves rejection before decode/read.
        enqueue(queue, &request(ZLIB, out.as_mut_ptr().cast(), out.len(), std::ptr::null(), 0, u32::MAX as usize));
        enqueue_status(queue, array, 0);
        let plain = [3u8, 7, 11, 19];
        enqueue(queue, &request(MEMORY_SOURCE, out.as_mut_ptr().cast(), out.len(), plain.as_ptr().cast(), 0, plain.len()));
        enqueue_status(queue, array, 1);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), E_OUTOFMEMORY);
        assert_eq!(wait(array, 1), S_OK);
        assert_eq!(out, plain);
    }

    #[test]
    fn a_status_waits_for_every_earlier_read() {
        let mut l = lanes(STAGING);
        l.lanes.insert(0, Lane::new(0, 64));
        let array = status_array(2).cast::<Instance<StatusArray>>();
        let status = |index| {
            add_ref_instance(array);
            Command::Status(Status { array, index, enqueued: 0 })
        };
        read(&mut l, 0, 0, 16);
        read(&mut l, 0, 0, 16);
        l.lanes.get_mut(&0).unwrap().unsubmitted.push(status(0));
        read(&mut l, 0, 0, 16);
        l.lanes.get_mut(&0).unwrap().unsubmitted.push(status(1));
        // SAFETY: an array we created.
        for entry in unsafe { &(*array).state.entries }.iter() {
            entry.store(E_PENDING, Ordering::Release);
        }
        l.submit(0, false);
        let jobs: Vec<Job> = (0..3).map(|_| l.start().unwrap()).collect();
        // The last read and the first finish; the second then fails.
        l.finish(&jobs[2], Ok(()));
        l.finish(&jobs[0], Ok(()));
        let results = || (result(array.cast(), 0), result(array.cast(), 1));
        assert_eq!(results(), (E_PENDING, E_PENDING));
        l.finish(&jobs[1], Err(INVALID_DATA));
        assert_eq!(results(), (INVALID_DATA, S_OK));
    }

    #[test]
    fn zlib_then_bcpack() {
        with_test_tables();
        let packed = compress_zlib(&BC4_STREAM);
        let (_dir, file) = file_with(&packed);
        let (queue, array) = (new_queue(0), status_array(1));
        let mut out = [0u8; 16];
        let options = ZLIB | 4 << 1;
        let mut r = request(options, out.as_mut_ptr().cast(), 16, file, 0, packed.len());
        r.intermediate_size = BC4_STREAM.len() as u32;
        enqueue(queue, &r);
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        assert_eq!(out, bc4_blocks());

        // SAFETY: the fixture's file remains open.
        let files = &unsafe { &*file.cast::<Instance<File>>() }.state.files;
        let range = PackedFileRead::from_request(&r);
        let mut restored = [0; 10];
        assert_eq!(restore_archive_page(&files.first, range, 3, &mut restored), Ok(()));
        assert_eq!(restored, out[3..13]);

        let mut padded = BC4_STREAM.to_vec();
        padded.resize(2 * BCPACK_INFLATE_CHUNK + 1, 0);
        let mut archive = compress_zlib(&padded);
        archive.resize(ZLIB_FILE_CHUNK + 32, 0);
        let (_dir, file) = file_with(&archive);
        let (queue, array) = (new_queue(0), status_array(2));
        let mut out = [0u8; 16];
        let mut short = [0u8; 16];
        let mut r = request(options, out.as_mut_ptr().cast(), 16, file, 0, archive.len());
        r.intermediate_size = padded.len() as u32;
        enqueue(queue, &r);
        enqueue_status(queue, array, 0);
        r.destination = short.as_mut_ptr().cast();
        r.source_size += 1;
        enqueue(queue, &r);
        enqueue_status(queue, array, 1);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        assert_eq!(out, bc4_blocks());
        assert_eq!(wait(array, 1), END_OF_FILE);
    }

    #[test]
    fn private_memory_copies_directly_to_scattered_pages() {
        use super::super::xmem;
        let expected: [u8; 16] = std::array::from_fn(|i| i as u8 + 1);
        let source = victory_gpu::allocate_private_watched(PAGE, PAGE).unwrap();
        let mut pages = [0usize; 2];
        for page in &mut pages {
            let mut count = 1;
            assert_eq!(xmem::XMemAllocatePhysicalPages(0, &mut count, page), 1);
        }
        // SAFETY: this fixture owns the private allocation and its contents.
        unsafe { std::ptr::copy_nonoverlapping(expected.as_ptr(), source.as_ptr(), expected.len()) };
        let mut r = request(MEMORY_SOURCE | PAGE_DESTINATION,
            pages.as_mut_ptr().cast(), expected.len(), source.as_ptr().cast(), 0, expected.len());
        r.page_offset = (PAGE - 8) as u64;
        let read = Read::new(r, Note::default());
        assert_eq!(read.staging_bytes(), Ok(0));
        let source_owner = read.source.as_ref().and_then(ReadSource::private).expect("retained source");
        assert_eq!(copy_private_to_pages(&r, expected.len(), source_owner), Ok(()));
        assert_eq!(xmem::page_window(&pages[..1], PAGE - 8, 8).unwrap().bytes(), &expected[..8]);
        assert_eq!(xmem::page_window(&pages[1..], 0, 8).unwrap().bytes(), &expected[8..]);
        assert_eq!(xmem::XMemFreePhysicalPages(2, pages.as_ptr()), 1);
        drop(read);
        // SAFETY: the direct copy and retained source have finished.
        unsafe { victory_gpu::free_private_watched(source) };
    }

    #[test]
    fn combined_memory_decode_writes_scattered_pages_across_an_unaligned_boundary() {
        with_test_tables();
        let mut intermediate = BC4_STREAM.to_vec();
        intermediate.resize(2 * BCPACK_INFLATE_CHUNK + 1, 0);
        let packed = compress_zlib(&intermediate);
        let mut pages = [0usize; 2];
        for page in &mut pages {
            let mut count = 1;
            assert_eq!(super::super::xmem::XMemAllocatePhysicalPages(0, &mut count, page), 1);
        }
        let (queue, array) = (new_queue(1), status_array(1));
        let mut r = request(ZLIB | 4 << 1 | MEMORY_SOURCE | PAGE_DESTINATION,
            pages.as_mut_ptr().cast(), 16, packed.as_ptr().cast(), 0, packed.len());
        r.page_offset = (PAGE - 8) as u64;
        r.intermediate_size = intermediate.len() as u32;
        enqueue(queue, &r);
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        let expected = bc4_blocks();
        assert_eq!(super::super::xmem::page_window(&pages[..1], PAGE - 8, 8).unwrap().bytes(), &expected[..8]);
        assert_eq!(super::super::xmem::page_window(&pages[1..], 0, 8).unwrap().bytes(), &expected[8..]);
        assert_eq!(super::super::xmem::XMemFreePhysicalPages(2, pages.as_ptr()), 1);
    }

    /// BCPack tables we made (uniform models; BC4 index pairs: low 3 bits,
    /// next 3 bits), in a folder kept for the test process.
    fn with_test_tables() {
        static DIR: OnceLock<()> = OnceLock::new();
        DIR.get_or_init(|| {
            let mut t = Vec::new();
            for m in 0..128 {
                let g = m / 16;
                for b in 0..9 {
                    let f: u16 = if b < g + 2 { 1 << (15 - g) } else { 0 };
                    t.extend_from_slice(&f.to_le_bytes());
                }
            }
            t.extend([0; 256 + 64 + 256]);
            t.extend((0..64u8).map(|v| (v & 7) | (v >> 3) << 4));
            t.resize(bcpack::TABLES_SIZE, 0);
            let dir = tempfile::tempdir().unwrap().keep();
            std::fs::write(dir.join("tables.bin"), t).unwrap();
            use_bcpack_tables(dir);
        });
    }

    /// Two BC4 blocks from the format's test encoder: endpoints 10, -3 with
    /// indices p -> p & 7, then the same block plus 1 everywhere.
    const BC4_STREAM: [u8; 88] = [
        0, 0, 0, 0, 0, 0, 0, 0, 5, 5, 5, 5, 4, 4, 4, 4, 1, 1, 1, 1, 0x10, 0x10, 0x10, 0x10, 2, 1,
        0, 0, 0, 0, 0, 0, 0, 0, 0x14, 5, 0x20, 0x68, 0xb0, 0xf8, 3, 3, 2, 2, 0x24, 0x24, 0x24,
        0x24, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 4, 4, 4, 4, 0x10, 0x10, 0x10, 0x10, 0, 0, 0, 0,
        0x20, 0x68, 0xb0, 0xf8, 0x24, 0x24, 0x24, 0x24, 0, 0, 0, 0, 0, 0, 0, 0,
    ];

    /// What `BC4_STREAM` unpacks to.
    fn bc4_blocks() -> [u8; 16] {
        let code = [0u64, 2, 3, 4, 5, 6, 7, 1];
        let block = |e0: u64, e1: u64, add: usize| {
            let bits = (0..16).fold(0, |a, p| a | code[(p + add) & 7] << (16 + 3 * p));
            (e0 | e1 << 8 | bits).to_le_bytes()
        };
        let mut out = [0; 16];
        out[..8].copy_from_slice(&block(138, 125, 0));
        out[8..].copy_from_slice(&block(139, 126, 1));
        out
    }

    #[test]
    fn bcpack_requests_unpack_into_the_destination() {
        with_test_tables();
        let mut contents = pattern(100);
        contents.extend_from_slice(&BC4_STREAM);
        let (_dir, file) = file_with(&contents);
        let (queue, array) = (new_queue(0), status_array(1));
        let mut out = [0u8; 16];
        enqueue(queue, &request(4 << 1, out.as_mut_ptr().cast(), 16, file, 100, 88));
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        assert_eq!(out, bc4_blocks());
    }

    #[test]
    fn a_closed_queue_completes_nothing() {
        let (_dir, file) = file_with(&pattern(64));
        let (queue, array) = (new_queue(0), status_array(1));
        let mut out = [0u8; 16];
        enqueue(queue, &request(0, out.as_mut_ptr().cast(), 16, file, 0, 16));
        enqueue_status(queue, array, 0);
        void(queue, 0x40);
        void(queue, 0x30);
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(result(array, 0), E_PENDING);
        assert_eq!(out, [0; 16]);
    }

    #[test]
    fn physical_page_destinations() {
        use crate::modules::xmem;
        let mut pages = [0usize; 2];
        let mut n = 2;
        assert_eq!(
            xmem::XMemAllocatePhysicalPages(0, &mut n, pages.as_mut_ptr()),
            1
        );
        // Where the title would see them: a reservation of 64 KiB pages.
        let mapped = xmem::XMemVirtualAlloc(
            std::ptr::null_mut(),
            2 * PAGE,
            0x2000 | 0x2040_0000, // reserve, 64 KiB pages
            0,
            0x04,
        );
        assert!(!mapped.is_null());
        assert_eq!(
            xmem::XMemMapPhysicalPages(mapped, 2, pages.as_ptr()),
            mapped
        );

        let plain = pattern(100);
        let (queue, array) = (new_queue(1), status_array(1));
        let mut r = request(
            PAGE_DESTINATION | MEMORY_SOURCE,
            pages.as_mut_ptr().cast(),
            plain.len(),
            plain.as_ptr().cast(),
            0,
            plain.len(),
        );
        r.page_offset = (PAGE - 40) as u64; // across the page boundary
        enqueue(queue, &r);
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        // SAFETY: both pages are mapped read-write.
        let seen = unsafe { std::slice::from_raw_parts(mapped.cast::<u8>().add(PAGE - 40), 100) };
        assert_eq!(seen, plain);
    }
    #[test]
    fn zlib_into_pages_in_place_and_across_allocations() {
        use crate::modules::xmem;
        let allocate = |n: usize| {
            let (mut pages, mut given) = (vec![0usize; n], n);
            assert_eq!(
                xmem::XMemAllocatePhysicalPages(0, &mut given, pages.as_mut_ptr()),
                1
            );
            pages
        };
        let (a, b) = (allocate(3), allocate(1));
        let plain = pattern(2 * PAGE + 100);
        let packed = compress_zlib(&plain);
        // One allocation's pages in order (one window), then pages of two
        // (through a buffer), both from 50 bytes into the first.
        let mut destinations = [a.clone(), vec![a[0], a[1], b[0]]];
        let (queue, array) = (new_queue(1), status_array(1));
        for pages in &mut destinations {
            let mut r = request(
                ZLIB | PAGE_DESTINATION | MEMORY_SOURCE,
                pages.as_mut_ptr().cast(),
                plain.len(),
                packed.as_ptr().cast(),
                0,
                packed.len(),
            );
            r.page_offset = 50;
            enqueue(queue, &r);
        }
        enqueue_status(queue, array, 0);
        void(queue, 0x30);
        assert_eq!(wait(array, 0), S_OK);
        for pages in &destinations {
            let mapped = xmem::XMemVirtualAlloc(
                std::ptr::null_mut(),
                3 * PAGE,
                0x2000 | 0x2040_0000, // reserve, 64 KiB pages
                0,
                0x04,
            );
            assert!(!mapped.is_null());
            assert_eq!(
                xmem::XMemMapPhysicalPages(mapped, 3, pages.as_ptr()),
                mapped
            );
            // SAFETY: all three pages are mapped read-write.
            let seen = unsafe { std::slice::from_raw_parts(mapped.cast::<u8>(), 3 * PAGE) };
            assert!(seen[..50].iter().all(|&b| b == 0));
            assert_eq!(seen[50..50 + plain.len()], plain);
            assert_eq!(
                xmem::XMemMapPhysicalPages(mapped, 3, std::ptr::null()),
                mapped
            );
        }
        assert_eq!(xmem::XMemFreePhysicalPages(3, a.as_ptr()), 1);
        assert_eq!(xmem::XMemFreePhysicalPages(1, b.as_ptr()), 1);
    }

    #[test]
    fn zlib_inflate_handles_short_exact_empty_and_bad_streams() {
        let plain = pattern(65_537);
        let packed = compress_zlib(&plain);

        // Exact fit.
        let mut exact = vec![0u8; plain.len()];
        assert_eq!(inflate(&packed, &mut exact), Ok(plain.len()));
        assert_eq!(exact, plain);

        // Short stream into a larger buffer passes and returns bytes written;
        // guard bytes outside the slice passed to `inflate` stay untouched.
        let mut larger = vec![0xAA; plain.len() + 64];
        assert_eq!(
            inflate(&packed, &mut larger[..plain.len() + 32]),
            Ok(plain.len())
        );
        assert_eq!(&larger[..plain.len()], &plain[..]);
        assert!(larger[plain.len() + 32..].iter().all(|&b| b == 0xAA));

        // Empty valid stream passes for empty or non-empty destinations.
        let empty = compress_zlib(&[]);
        assert_eq!(inflate(&empty, &mut []), Ok(0));
        let mut scratch = [0x55u8; 4];
        assert_eq!(inflate(&empty, &mut scratch), Ok(0));

        // Oversized stream (destination too small, including empty) fails.
        let mut small = vec![0u8; plain.len() - 1];
        assert_eq!(inflate(&packed, &mut small), Err(INVALID_DATA));
        assert_eq!(inflate(&packed, &mut []), Err(INVALID_DATA));

        // Truncated stream (missing trailer or payload bytes) fails.
        let mut out = vec![0u8; plain.len()];
        assert_eq!(
            inflate(&packed[..packed.len() - 1], &mut out),
            Err(INVALID_DATA)
        );
        assert_eq!(
            inflate(&packed[..packed.len() / 2], &mut out),
            Err(INVALID_DATA)
        );
        assert_eq!(inflate(&[], &mut out), Err(INVALID_DATA));

        // Corrupt Adler-32 trailer fails.
        let mut bad_adler = packed.clone();
        *bad_adler.last_mut().unwrap() ^= 1;
        assert_eq!(inflate(&bad_adler, &mut out), Err(INVALID_DATA));

        // Corrupt header/payload fails, and subsequent valid inflate on the
        // same thread still succeeds (verifies thread-local state reset).
        let mut bad_body = packed.clone();
        bad_body[2] ^= 0xFF;
        assert_eq!(inflate(&bad_body, &mut out), Err(INVALID_DATA));
        assert_eq!(inflate(&packed, &mut out), Ok(plain.len()));
        assert_eq!(out, plain);
    }
}
