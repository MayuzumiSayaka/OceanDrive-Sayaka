//! The console's audio hardware (`AcpHal.dll`):
//!
//! * the APU heap: host memory with 32-bit device addresses;
//! * SHAPE context arrays allocated from it;
//! * the audio coprocessor's command and message queues, where every
//!   command completes at once and is acknowledged as the hardware would;
//! * the XMA decoder: enabled XMA contexts are decoded on a thread of ours
//!   into their output rings, like the hardware does.
//!
//! SHAPE's other units (rate conversion, EQ, filters, mixing through
//! flowgraphs) are not emulated, so voices that need them stay silent.
//! Mixed audio leaves through the host's WASAPI, which titles and
//! middleware reach through COM like on PC. fmod's console build sets up
//! the coprocessor inside `System_Create` and waits there for its first
//! command to be acknowledged; the title uses only XMA contexts.
#![allow(non_snake_case)]
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::alloc::Layout;
use std::collections::{BTreeMap, VecDeque};
use std::ffi::c_void;
use std::ops::Range;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, RwLock, RwLockReadGuard, RwLockWriteGuard};
use std::time::Instant;

use super::xasync::E_INVALIDARG;
use super::xgameruntime::{HRESULT, S_OK};
use crate::{HleModule, hle_export};

/// With this module's trace log (diagnostics builds): logs once a second
/// what a `Sleep(1)` takes in this process (the title's millisecond waits
/// get the same).
#[cfg(feature = "diagnostics")]
pub fn timing_probe() {
    if !tracing::enabled!(tracing::Level::TRACE) {
        return;
    }
    let _ = std::thread::Builder::new().name("victory timing probe".into()).spawn(|| {
        loop {
            std::thread::sleep(std::time::Duration::from_secs(1));
            let at = Instant::now();
            // SAFETY: plain wait.
            unsafe { windows_sys::Win32::System::Threading::Sleep(1) };
            let ms = at.elapsed().as_secs_f32() * 1000.0;
            tracing::trace!(ms, "Sleep(1): took");
        }
    });
}

const E_FAIL: HRESULT = 0x8000_4005_u32 as i32;
const E_OUTOFMEMORY: HRESULT = 0x8007_000E_u32 as i32;

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

fn heap_read(m: &RwLock<Heap>) -> RwLockReadGuard<'_, Heap> {
    m.read().unwrap_or_else(|e| e.into_inner())
}

fn heap_write(m: &RwLock<Heap>) -> RwLockWriteGuard<'_, Heap> {
    m.write().unwrap_or_else(|e| e.into_inner())
}

fn mmcss_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        !std::env::var("VICTORY_AUDIO_MMCSS")
            .ok()
            .is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "0" | "off" | "false" | "no"))
    })
}

struct Avrt {
    set_chars: unsafe extern "system" fn(*const u16, *mut u32) -> usize,
    set_prio: Option<unsafe extern "system" fn(usize, i32) -> i32>,
}

fn load_avrt() -> Option<&'static Avrt> {
    use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    static AVRT: OnceLock<Option<Avrt>> = OnceLock::new();
    AVRT.get_or_init(|| {
        const DLL: &[u16] = &[
            b'a' as u16, b'v' as u16, b'r' as u16, b't' as u16, b'.' as u16, b'd' as u16, b'l' as u16, b'l' as u16, 0,
        ];
        // SAFETY: null-terminated ASCII UTF-16 DLL name and exported C symbols.
        unsafe {
            let module = LoadLibraryW(DLL.as_ptr());
            if module.is_null() {
                return None;
            }
            let chars = GetProcAddress(module, c"AvSetMmThreadCharacteristicsW".as_ptr().cast())?;
            let prio = GetProcAddress(module, c"AvSetMmThreadPriority".as_ptr().cast());
            Some(Avrt {
                set_chars: std::mem::transmute::<unsafe extern "system" fn() -> isize, unsafe extern "system" fn(*const u16, *mut u32) -> usize>(chars),
                set_prio: prio.map(|f| std::mem::transmute::<unsafe extern "system" fn() -> isize, unsafe extern "system" fn(usize, i32) -> i32>(f)),
            })
        }
    })
    .as_ref()
}

/// Elevates the current thread to Windows MMCSS "Pro Audio" (high priority),
/// falling back to `THREAD_PRIORITY_HIGHEST` if `avrt.dll` is unavailable.
/// Safe and cheap to call on every audio hot path (guarded by TLS).
pub(crate) fn boost_current_audio_thread() {
    thread_local! {
        static BOOSTED: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
    }
    if BOOSTED.with(|b| b.replace(true)) || !mmcss_enabled() {
        return;
    }
    const PRO_AUDIO: &[u16] = &[
        b'P' as u16, b'r' as u16, b'o' as u16, b' ' as u16, b'A' as u16, b'u' as u16, b'd' as u16, b'i' as u16, b'o' as u16, 0,
    ];
    const AVRT_PRIORITY_HIGH: i32 = 1;
    static SAID: AtomicBool = AtomicBool::new(false);
    if let Some(avrt) = load_avrt() {
        let mut task_index = 0u32;
        // SAFETY: `PRO_AUDIO` is null-terminated UTF-16 and `task_index` is valid writable memory.
        // Handle is intentionally kept open for the lifetime of this audio thread.
        let handle = unsafe { (avrt.set_chars)(PRO_AUDIO.as_ptr(), &mut task_index) };
        if handle != 0 {
            if let Some(set_prio) = avrt.set_prio {
                // SAFETY: live handle returned by `AvSetMmThreadCharacteristicsW`.
                unsafe { set_prio(handle, AVRT_PRIORITY_HIGH) };
            }
            if !SAID.swap(true, Ordering::Relaxed) {
                tracing::info!("audio: MMCSS Pro Audio thread boost enabled");
            }
            return;
        }
    }
    use windows_sys::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_HIGHEST};
    // SAFETY: valid pseudo-handle for current thread.
    unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_HIGHEST) };
    if !SAID.swap(true, Ordering::Relaxed) {
        tracing::info!("audio: elevated audio threads to THREAD_PRIORITY_HIGHEST");
    }
}

// The APU heap.

struct Block {
    host: usize,
    size: usize,
    apu: u32,
    layout: Layout,
}

impl Drop for Block {
    fn drop(&mut self) {
        // SAFETY: heap_alloc owns this allocation. Unmapping drops the heap's
        // Arc, while active decoder Input pins keep the backing memory live.
        unsafe { std::alloc::dealloc(self.host as *mut u8, self.layout) };
    }
}

struct Input {
    _block: Arc<Block>,
    range: Range<usize>,
}

impl Input {
    /// Pins a decoder input packet range so `ApuFree` and overlapping writes
    /// cannot invalidate it while a frame is being extracted.
    unsafe fn pin(apu: u32, len: usize) -> Option<Self> {
        if len == 0 {
            return None;
        }
        let mut heap = heap_write(&HEAP);
        let (block, offset) = heap.lookup(apu, len)?;
        let start = block.host + offset;
        let block = Arc::clone(block);
        let range = start..start + len;
        heap.inputs.push(range.clone());
        Some(Self { _block: block, range })
    }

    fn bytes(&self) -> &[u8] {
        // SAFETY: the Arc pins the checked range, and `writable()` excludes
        // overlapping layer writes while this pin lives.
        unsafe { std::slice::from_raw_parts(self.range.start as *const u8, self.range.len()) }
    }
}

impl Drop for Input {
    fn drop(&mut self) {
        let mut heap = heap_write(&HEAP);
        if let Some(index) = heap.inputs.iter().position(|r| *r == self.range) {
            heap.inputs.swap_remove(index);
        }
    }
}

struct Heap {
    /// By host address.
    blocks: BTreeMap<usize, Arc<Block>>,
    /// Host address by device address.
    by_apu: BTreeMap<u32, usize>,
    /// Free device address ranges, start to end, merged with neighbours.
    free: BTreeMap<u32, u32>,
    /// Host ranges pinned for active decoder frame reads.
    inputs: Vec<Range<usize>>,
    /// Set by `ApuCreateHeap` or the first allocation: the heap exists.
    created: bool,
}

static HEAP: RwLock<Heap> = RwLock::new(Heap {
    blocks: BTreeMap::new(),
    by_apu: BTreeMap::new(),
    free: BTreeMap::new(),
    inputs: Vec::new(),
    created: false,
});

/// Device addresses start above 0, which means "none" to titles.
const APU_BASE: u32 = 0x0001_0000;

fn heap_range_fits(size: usize, offset: usize, len: usize) -> bool {
    offset.checked_add(len).is_some_and(|end| end <= size)
}

impl Heap {
    fn lookup(&self, apu: u32, len: usize) -> Option<(&Arc<Block>, usize)> {
        let (&start, &host) = self.by_apu.range(..=apu).next_back()?;
        let offset = (apu - start) as usize;
        let block = &self.blocks[&host];
        heap_range_fits(block.size, offset, len).then_some((block, offset))
    }

    fn overlaps_input(&self, range: &Range<usize>) -> bool {
        self.inputs.iter().any(|r| r.start < range.end && range.start < r.end)
    }

    fn writable(&self, apu: u32, len: usize) -> Option<usize> {
        let (block, offset) = self.lookup(apu, len)?;
        let start = block.host + offset;
        let range = start..start + len;
        (!self.overlaps_input(&range)).then_some(start)
    }

    /// Writes `1` to a complete, 4-byte-aligned notification word if it lives
    /// in a heap block and does not overlap a pinned decoder input.
    fn notify(&self, apu: u32) -> bool {
        if apu % 4 != 0 {
            return false;
        }
        let Some(host) = self.writable(apu, 4) else {
            return false;
        };
        // SAFETY: aligned, live heap block, non-overlapping with pinned inputs.
        unsafe { (host as *mut u32).write_volatile(1) };
        true
    }
    /// First fit in the free ranges.
    fn take(&mut self, size: u32, align: u32) -> Option<u32> {
        if self.free.is_empty() && !self.created {
            self.free.insert(APU_BASE, u32::MAX);
        }
        self.created = true;
        let (start, end, apu) = self.free.iter().find_map(|(&start, &end)| {
            let apu = start.checked_next_multiple_of(align)?;
            (apu.checked_add(size)? <= end).then_some((start, end, apu))
        })?;
        self.free.remove(&start);
        if start < apu {
            self.free.insert(start, apu);
        }
        if apu + size < end {
            self.free.insert(apu + size, end);
        }
        Some(apu)
    }

    fn give_back(&mut self, mut start: u32, mut end: u32) {
        if let Some((&before, &before_end)) = self.free.range(..start).next_back()
            && before_end == start
        {
            self.free.remove(&before);
            start = before;
        }
        if let Some(after_end) = self.free.remove(&end) {
            end = after_end;
        }
        self.free.insert(start, end);
    }
}

/// Zeroed host memory and its device address.
fn heap_alloc(size: usize, align: usize) -> Option<(*mut u8, u32)> {
    let layout = Layout::from_size_align(size.max(1), align.max(16)).ok()?;
    let apu_size = u32::try_from(layout.size()).ok()?;
    // Allocate and zero outside the heap lock so concurrent decoders are not stalled.
    // SAFETY: non-zero size.
    let ptr = unsafe { std::alloc::alloc_zeroed(layout) };
    if ptr.is_null() {
        return None;
    }
    let mut heap = heap_write(&HEAP);
    let Some(apu) = heap.take(apu_size, align as u32) else {
        drop(heap);
        // SAFETY: allocated above with this layout.
        unsafe { std::alloc::dealloc(ptr, layout) };
        return None;
    };
    let host = ptr as usize;
    heap.blocks.insert(host, Arc::new(Block { host, size, apu, layout }));
    heap.by_apu.insert(apu, host);
    // The big ones are named in the log: they are the title's audio memory
    // given out of our allocator, which the memory line counts as ours.
    if size >= 32 << 20 {
        tracing::debug!(mb = size >> 20, at = ?ptr, "audio memory: given to the title from our allocator");
    }
    Some((ptr, apu))
}

fn heap_free(ptr: *mut u8) {
    let block = {
        let mut heap = heap_write(&HEAP);
        let Some(block) = heap.blocks.remove(&(ptr as usize)) else {
            return;
        };
        heap.by_apu.remove(&block.apu);
        heap.give_back(block.apu, block.apu + block.layout.size() as u32);
        block
    };
    // Drop outside the lock; if a decoder Input still pins this Arc, dealloc waits for it.
    drop(block);
}

/// Sizes the heap once, before anything is allocated from it. The console
/// reserves both parts up front; we allocate per block, so the sizes only
/// decide whether the call is valid.
// shortcut: the cached and non-cached sizes are not enforced as limits;
// enforce them if a title relies on running out.
pub extern "system" fn ApuCreateHeap(cached: u32, _non_cached: u32) -> HRESULT {
    const ALREADY_ALLOCATED: HRESULT = 0x8ACA_0001_u32 as i32;
    if cached == 0 {
        return E_INVALIDARG;
    }
    let mut heap = heap_write(&HEAP);
    if heap.created {
        return ALREADY_ALLOCATED;
    }
    heap.created = true;
    heap.free.insert(APU_BASE, u32::MAX);
    S_OK
}

/// The host address of a device address, null outside the heap.
pub extern "system" fn ApuMapApuAddress(apu: u32) -> *mut c_void {
    heap_unmap(apu).map_or(std::ptr::null_mut(), |p| p.cast())
}

/// The device address of any byte of a heap block, 0 elsewhere.
fn heap_map(ptr: usize) -> u32 {
    let heap = heap_read(&HEAP);
    match heap.blocks.range(..=ptr).next_back() {
        Some((&start, block)) if ptr < start + block.size.max(1) => {
            block.apu + (ptr - start) as u32
        }
        _ => 0,
    }
}

/// The host address of a device address, if a heap block holds it.
fn heap_unmap(apu: u32) -> Option<*mut u8> {
    let heap = heap_read(&HEAP);
    let (block, offset) = heap.lookup(apu, 1)?;
    Some((block.host + offset) as *mut u8)
}

/// Writes `bytes` into an output ring block while holding the heap read lock
/// so `ApuFree` cannot reclaim the block mid-write and active input pins cannot
/// be overwritten. Checks that the full ring fits inside one block.
fn heap_write_ring_block(ring_apu: u32, ring_blocks: u32, block_index: u32, bytes: &[u8]) -> bool {
    let Some(ring_len) = (ring_blocks as usize).checked_mul(bytes.len()) else {
        return false;
    };
    let Some(block_off) = (block_index as usize).checked_mul(bytes.len()) else {
        return false;
    };
    let heap = heap_read(&HEAP);
    let Some(ring_host) = heap.writable(ring_apu, ring_len) else {
        return false;
    };
    // SAFETY: `writable` checked the entire ring fits inside a live block
    // pinned by the heap read lock and disjoint from active decoder inputs.
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), (ring_host + block_off) as *mut u8, bytes.len());
    }
    true
}

pub extern "system" fn ApuAlloc(
    out: *mut *mut c_void,
    apu: *mut u32,
    size: u32,
    align: u32,
    _flags: u32,
) -> HRESULT {
    if out.is_null() || size == 0 || align < 4 || !align.is_power_of_two() {
        return E_INVALIDARG;
    }
    let Some((ptr, address)) = heap_alloc(size as usize, align as usize) else {
        return E_OUTOFMEMORY;
    };
    // SAFETY: checked non-null; optional out parameter checked below.
    unsafe {
        out.write(ptr.cast());
        if !apu.is_null() {
            apu.write(address);
        }
    }
    S_OK
}

pub extern "system" fn ApuFree(ptr: *mut c_void) {
    heap_free(ptr.cast());
}

pub extern "system" fn ApuMapVirtualAddress(ptr: *const c_void) -> u32 {
    heap_map(ptr as usize)
}

pub extern "system" fn ApuIsVirtualAddressValid(ptr: *const c_void, align: u32) -> bool {
    let apu = heap_map(ptr as usize);
    apu != 0 && (align == 0 || apu.is_multiple_of(align))
}

// SHAPE context arrays.

/// Six counts (rate conversion, EQ/compression, filter/volume, DMA, XMA,
/// PCM), then the six arrays and their device addresses.
#[repr(C, packed)]
pub struct ShapeContexts {
    counts: [u32; 6],
    arrays: [*mut c_void; 6],
    apu: [u32; 6],
}

/// Bytes per context: rate conversion, DMA and XMA as fmod clears them;
/// the others (not seen yet) get a generous upper bound.
const CONTEXT_BYTES: [usize; 6] = [32, 256, 256, 16, 64, 256];

static CONTEXTS: Mutex<Option<[usize; 6]>> = Mutex::new(None);

pub extern "system" fn AcpHalAllocateShapeContexts(contexts: *mut ShapeContexts) -> HRESULT {
    if contexts.is_null() {
        return E_INVALIDARG;
    }
    let mut allocated = lock(&CONTEXTS);
    if allocated.is_some() {
        return E_FAIL;
    }
    // SAFETY: the title passes its request; packed fields are copied out.
    let counts = unsafe { std::ptr::addr_of!((*contexts).counts).read_unaligned() };
    let mut arrays: [*mut c_void; 6] = [std::ptr::null_mut(); 6];
    let mut addresses = [0u32; 6];
    for i in 0..6 {
        if counts[i] == 0 {
            continue;
        }
        let Some((ptr, apu)) = heap_alloc(counts[i] as usize * CONTEXT_BYTES[i], 256) else {
            arrays.iter().for_each(|&p| heap_free(p.cast()));
            return E_OUTOFMEMORY;
        };
        (arrays[i], addresses[i]) = (ptr.cast(), apu);
    }
    // SAFETY: as above.
    unsafe {
        std::ptr::addr_of_mut!((*contexts).arrays).write_unaligned(arrays);
        std::ptr::addr_of_mut!((*contexts).apu).write_unaligned(addresses);
    }
    *allocated = Some(arrays.map(|p| p as usize));
    let mut xma = XMA.write().unwrap_or_else(|e| e.into_inner());
    xma.array = arrays[4] as usize;
    xma.slots = (0..counts[4]).map(|_| Slot { voice: Mutex::new(None), ring: Mutex::new(Taken::default()) }).collect();
    S_OK
}

pub extern "system" fn AcpHalReleaseShapeContexts() -> HRESULT {
    match lock(&CONTEXTS).take() {
        Some(arrays) => {
            *XMA.write().unwrap_or_else(|e| e.into_inner()) = Xma::EMPTY;
            arrays.iter().for_each(|&p| heap_free(p as *mut u8));
            S_OK
        }
        None => E_FAIL,
    }
}

// The XMA decoder.
//
// An XMA context (16 words in the shared context array) names up to two
// input buffers of 2 KiB packets, a ring of 256-byte output blocks the
// hardware fills with 16-bit PCM, and the read offset the title advances
// by command. Words and bit fields, as titles write them:
// 0: input 0 size in packets (0-11), loop count (12-19, 255 forever),
//    valid inputs (20-21), output size in blocks (22-26), write block
//    (27-31, hardware);
// 1: input 1 size (0-11), loop end subframe (12-13), loop start subframes
//    to skip (17-19), subframes to skip at the start (24-26), sample rate
//    (27-28: 24, 32, 44.1, 48 kHz), stereo (29), output writable (31);
// 2: read position in bits (0-25), error status (26-30), error (31);
// 3: loop start in bits (0-25); 4: loop end in bits (0-25), current input
//    (31); 5, 6: input addresses; 7: output address; 8: overlap buffer;
//    9: read block (0-4).
// Titles read back only the write block, "writable" and the read block,
// and take whatever lies between read and write.
// shortcut: each enabled context decodes from a cold state and the overlap
// buffer is ignored (titles copy it between consecutive contexts of one
// voice); keep decoder state there if a title's seams turn out audible.
//
// Locks. The title sends its commands from its time-critical mixer thread,
// and on the console none of them waits for the decoder, which is
// hardware. Here the decoder is a thread of ordinary priority, and a lock
// it holds while it is preempted holds the mixer for as long (a waiter's
// priority is not passed on to the holder). So a context has two locks,
// each held over no more than it guards:
// - `ring`, over the ring's words that both sides write: the read block
//   and "writable" (set) by the read command, the write block and
//   "writable" (cleared) by the decoder. The decoder takes it once a
//   block, when the block's samples are in place, for those words alone.
//   A read command takes no other lock, so it never waits for decoding.
// - `voice`, over the decoding state. The decoder holds it for one output
//   block and then goes on to the next context (`Xma::pump`), so enabling
//   or disabling a context waits for one block's decoding at most, and
//   when many rings are empty at once (after a load) every voice has its
//   first block before any has its second.
// Where both are held, `voice` is taken first.

use victory_formats::xma;

const ENABLE_XMA: u32 = 5;
const ENABLE_XMAS: u32 = 6;
const DISABLE_XMA: u32 = 7;
const DISABLE_XMAS: u32 = 8;
const ADVANCE_XMA_READ: u32 = 18;

const BLOCK_BYTES: usize = 256;
const SAMPLES_PER_BLOCK: usize = BLOCK_BYTES / 2;
/// Error status: the input ran out.
const INPUT_INVALID: u32 = 4;

struct Voice {
    decoder: Option<xma::Decoder>,
    pcm: VecDeque<i16>,
    scratch: Vec<i16>,
    /// Samples per channel still to drop (start or loop subframe skips).
    skip: usize,
    ended: bool,
    trace: Trace,
}

/// What a voice did, for the debug log when it is disabled.
struct Trace {
    since: Instant,
    /// Samples per channel written to the ring.
    produced: usize,
    frames: u32,
    bad_frames: u32,
    /// The loudest sample written.
    peak: i16,
    /// Milliseconds after enabling when the input ran out.
    ended_ms: Option<u128>,
    /// TEMPORARY (phone audio): the stall line was written for this voice.
    stall_said: bool,
}

/// What the title took from a context's ring since it was enabled, for
/// the debug log: blocks (command 18), how often, and how often less than
/// the whole ring.
#[derive(Clone, Copy, Default)]
struct Taken {
    blocks: usize,
    takes: u32,
    partial_takes: u32,
}

/// A context's state on our side, under its two locks (the text above).
struct Slot {
    /// `Some` while the context is enabled.
    voice: Mutex<Option<Voice>>,
    /// Held over every write of the ring's shared words.
    ring: Mutex<Taken>,
}

struct Xma {
    /// Host address of the context array.
    array: usize,
    /// One entry per context.
    slots: Vec<Slot>,
}

impl Xma {
    const EMPTY: Xma = Xma {
        array: 0,
        slots: Vec::new(),
    };
}

/// `m`'s guard for a command of the title's; a diagnostics build keeps the
/// longest wait for one (the report's line).
fn lock_for_command<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    #[cfg(feature = "diagnostics")]
    let at = Instant::now();
    let guard = lock(m);
    #[cfg(feature = "diagnostics")]
    count::WAIT_US.fetch_max(at.elapsed().as_micros() as u64, Ordering::Relaxed);
    guard
}

/// Counts for the diagnostics report's line.
#[cfg(feature = "diagnostics")]
mod count {
    use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

    pub(super) static ENABLES: AtomicU64 = AtomicU64::new(0);
    pub(super) static DISABLES: AtomicU64 = AtomicU64::new(0);
    pub(super) static READS: AtomicU64 = AtomicU64::new(0);
    /// Read commands that left a ring empty while its context had input.
    pub(super) static DRAINED: AtomicU64 = AtomicU64::new(0);
    /// The longest wait of a command for a context's lock.
    pub(super) static WAIT_US: AtomicU64 = AtomicU64::new(0);
    /// The decoder's longest pass, and its longest rest between two passes
    /// after one that found contexts enabled.
    pub(super) static PASS_US: AtomicU64 = AtomicU64::new(0);
    pub(super) static REST_US: AtomicU64 = AtomicU64::new(0);
    /// Contexts enabled at each decoder shard's last pass.
    pub(super) static ACTIVE_SHARDS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];

    /// The report's line (`victory_gpu::on_report`); none while no context is
    /// enabled and no command came.
    pub(super) fn report() {
        let [enables, disables, reads, drained, wait, pass, rest] =
            [&ENABLES, &DISABLES, &READS, &DRAINED, &WAIT_US, &PASS_US, &REST_US].map(|n| n.swap(0, Relaxed));
        let active: u64 = ACTIVE_SHARDS.iter().map(|a| a.load(Relaxed)).sum();
        if active + enables + disables + reads == 0 {
            return;
        }
        tracing::debug!(
            "XMA since the last line: {active} contexts enabled at the decoder's last pass; the title's commands: \
             {enables} enables, {disables} disables, {reads} reads, the longest wait of one for a context's lock \
             {wait} us; {drained} reads left a ring empty whose context had input (the title took all that was \
             decoded); the decoder's longest pass {pass} us, its longest rest between passes with contexts enabled \
             {rest} us (1000 asked)"
        );
    }
}

/// Written only when the context arrays are allocated or released.
static XMA: RwLock<Xma> = RwLock::new(Xma::EMPTY);

fn xma() -> RwLockReadGuard<'static, Xma> {
    XMA.read().unwrap_or_else(|e| e.into_inner())
}

/// A context's words in title memory.
#[derive(Clone, Copy)]
struct Context(*mut u32);

impl Context {
    fn word(self, word: usize) -> &'static AtomicU32 {
        // SAFETY: context arrays are allocated 64-byte aligned in the APU heap
        // and each word is accessed atomically across decoder and title threads.
        unsafe { &*self.0.add(word).cast::<AtomicU32>() }
    }

    fn get(self, word: usize) -> u32 {
        self.word(word).load(Ordering::Acquire)
    }

    fn field(self, word: usize, shift: u32, bits: u32) -> u32 {
        (self.get(word) >> shift) & ((1 << bits) - 1)
    }

    fn set_field(self, word: usize, shift: u32, bits: u32, value: u32) {
        let mask = ((1u32 << bits) - 1) << shift;
        let bits_val = (value << shift) & mask;
        let _ = self.word(word).fetch_update(Ordering::AcqRel, Ordering::Acquire, |cur| {
            Some((cur & !mask) | bits_val)
        });
    }

    fn channels(self) -> usize {
        1 + self.field(1, 29, 1) as usize
    }
}

impl Xma {
    fn context(&self, index: u32) -> Option<Context> {
        ((index as usize) < self.slots.len() && self.array != 0)
            .then(|| Context((self.array + index as usize * 64) as *mut u32))
    }

    fn enable(&self, index: u32) {
        let Some(context) = self.context(index) else {
            return;
        };
        let slot = &self.slots[index as usize];
        let mut voice = lock_for_command(&slot.voice);
        context.set_field(2, 26, 6, 0);
        tracing::trace!(
            index,
            words = ?(0..10).map(|w| format!("{:08x}", context.get(w))).collect::<Vec<_>>(),
            "XMA voice: enabled"
        );
        *voice = Some(Voice {
            decoder: None,
            pcm: VecDeque::new(),
            scratch: Vec::with_capacity(xma::FRAME_SAMPLES * 2),
            skip: context.field(1, 24, 3) as usize * xma::SUBFRAME_SAMPLES,
            ended: false,
            trace: Trace {
                since: Instant::now(),
                produced: 0,
                frames: 0,
                bad_frames: 0,
                peak: 0,
                ended_ms: None,
                stall_said: false,
            },
        });
        *lock(&slot.ring) = Taken::default();
        drop(voice);
        #[cfg(feature = "diagnostics")]
        count::ENABLES.fetch_add(1, Ordering::Relaxed);
        wake_decoder(Some(index));
    }

    fn disable(&self, index: u32) {
        let Some(context) = self.context(index) else {
            return;
        };
        let slot = &self.slots[index as usize];
        let (voice, taken) = {
            let mut voice = lock_for_command(&slot.voice);
            (voice.take(), *lock(&slot.ring))
        };
        #[cfg(feature = "diagnostics")]
        count::DISABLES.fetch_add(1, Ordering::Relaxed);
        let Some(voice) = voice else {
            return;
        };
        let t = &voice.trace;
        // TEMPORARY (phone audio): a voice that decoded bad frames or wrote nothing but zeros.
        {
            static SAID: AtomicU32 = AtomicU32::new(0);
            if (t.bad_frames > 0 || t.peak == 0) && SAID.fetch_add(1, Ordering::Relaxed) < 200 {
                tracing::debug!(
                    index,
                    ms = t.since.elapsed().as_millis(),
                    produced = t.produced,
                    frames = t.frames,
                    bad_frames = t.bad_frames,
                    peak = t.peak,
                    input_ended_ms = ?t.ended_ms,
                    "XMA voice: disabled with bad frames or no sound"
                );
            }
        }
        tracing::trace!(
            index,
            ms = t.since.elapsed().as_millis(),
            produced = t.produced,
            taken = taken.blocks * SAMPLES_PER_BLOCK / context.channels(),
            takes = taken.takes,
            partial_takes = taken.partial_takes,
            frames = t.frames,
            bad_frames = t.bad_frames,
            peak = t.peak,
            input_ended_ms = ?t.ended_ms,
            read_bit = context.field(2, 0, 26),
            input_bits = context.field(0, 0, 12) * xma::PACKET_BYTES as u32 * 8,
            "XMA voice: disabled"
        );
    }

    /// Moves the title's read block on, which frees output space.
    fn advance_read(&self, index: u32, blocks: u32) {
        let Some(context) = self.context(index) else {
            return;
        };
        // The decoder writes "writable" too, and its write block against
        // this read block.
        let mut taken = lock_for_command(&self.slots[index as usize].ring);
        let size = context.field(0, 22, 5).max(1);
        // The count is the title's: reduced first, so the sum stays small.
        let read = (context.field(9, 0, 5) + blocks % size) % size;
        context.set_field(9, 0, 5, read);
        if blocks > 0 {
            context.set_field(1, 31, 1, 1);
        }
        taken.blocks += blocks as usize;
        taken.takes += 1;
        taken.partial_takes += u32::from(blocks < size);
        #[cfg(feature = "diagnostics")]
        {
            count::READS.fetch_add(1, Ordering::Relaxed);
            // Empty (writable, and the write block at the read block) before the input ran out.
            if context.field(1, 31, 1) == 1 && context.field(0, 27, 5) == read && context.field(2, 31, 1) == 0 {
                count::DRAINED.fetch_add(1, Ordering::Relaxed);
            }
        }
        drop(taken);
        wake_decoder(Some(index));
    }

    /// Fills enabled contexts owned by `shard` (out of `shards` workers) as far as
    /// each has room, going round a block at a time with zero cross-worker lock contention.
    /// Returns how many contexts in this shard are enabled.
    fn pump_shard(&self, shard: usize, shards: usize, busy: &mut Vec<u32>) -> u32 {
        let start = Instant::now();
        busy.clear();
        busy.extend((shard as u32..self.slots.len() as u32).step_by(shards));
        let mut active = 0;
        let mut first = true;
        // Each round keeps the contexts it wrote a block for.
        while !busy.is_empty() {
            busy.retain(|&index| {
                let Some(context) = self.context(index) else {
                    return false;
                };
                let slot = &self.slots[index as usize];
                let mut voice = lock(&slot.voice);
                let Some(voice) = &mut *voice else {
                    return false;
                };
                active += u32::from(first);
                step(index, context, voice, &slot.ring)
            });
            first = false;
        }
        let took = start.elapsed();
        if took.as_millis() >= 4 {
            tracing::debug!(shard, active, ms = took.as_millis(), "XMA decoding: a slow pass");
        }
        #[cfg(feature = "diagnostics")]
        {
            count::PASS_US.fetch_max(took.as_micros() as u64, Ordering::Relaxed);
            if let Some(slot) = count::ACTIVE_SHARDS.get(shard) {
                slot.store(u64::from(active), Ordering::Relaxed);
            }
        }
        active
    }
}

/// Decodes and writes one output block of an enabled context whose ring
/// has room; false when it wrote none (the ring full, the input used up,
/// or nothing decoded this time).
fn step(index: u32, context: Context, voice: &mut Voice, ring: &Mutex<Taken>) -> bool {
    let size = context.field(0, 22, 5);
    if size == 0 {
        return false;
    }
    // TEMPORARY (phone audio): the title disables a context once it has taken the samples it
    // expects (`aud_xma_voice_update`); one whose input is used up and that stays enabled was
    // given fewer than that, and its voice never finishes.
    let t = &mut voice.trace;
    if voice.ended
        && voice.pcm.is_empty()
        && !t.stall_said
        && t.ended_ms.is_some_and(|ended| t.since.elapsed().as_millis() > ended + 1000)
    {
        t.stall_said = true;
        tracing::debug!(
            index,
            produced = t.produced,
            taken = lock(ring).blocks * SAMPLES_PER_BLOCK / context.channels(),
            frames = t.frames,
            bad_frames = t.bad_frames,
            input_ended_ms = ?t.ended_ms,
            read_bit = context.field(2, 0, 26),
            input_bits = context.field(0, 0, 12) * xma::PACKET_BYTES as u32 * 8,
            "XMA voice: input used up and still enabled 1 s later (expected 0)"
        );
    }
    // Full. Only the decoder clears "writable", so room seen here without the ring's lock is
    // still there when the block is written.
    if context.field(1, 31, 1) == 0 {
        return false;
    }
    // One decode step can leave less than a block (a switch of input buffer, a start skip
    // of whole subframes), so it is repeated until a block is there or the stream ends; a
    // tail shorter than a block still goes out. Sixteen steps without a sample give up.
    let mut empty_steps = 0u32;
    while voice.pcm.len() < SAMPLES_PER_BLOCK {
        let before = voice.pcm.len();
        if !decode(context, voice) {
            if voice.pcm.is_empty() {
                return false;
            }
            break;
        }
        if voice.pcm.len() == before {
            empty_steps += 1;
            if empty_steps > 16 {
                return false;
            }
        } else {
            empty_steps = 0;
        }
    }
    // The write block is the decoder's alone to move, and the title takes nothing past it:
    // the samples go in before the ring's lock.
    let write = context.field(0, 27, 5);
    let mut block = [0u8; BLOCK_BYTES];
    for pair in block.as_chunks_mut::<2>().0 {
        let sample = voice.pcm.pop_front().unwrap_or(0);
        voice.trace.peak = voice.trace.peak.max(sample.saturating_abs());
        pair.copy_from_slice(&sample.to_le_bytes());
    }
    if !heap_write_ring_block(context.get(7), size, write, &block) {
        return false;
    }
    voice.trace.produced += SAMPLES_PER_BLOCK / context.channels();
    let write = (write + 1) % size;
    let _ring = lock(ring);
    context.set_field(0, 27, 5, write);
    if write == context.field(9, 0, 5) {
        // Full: nothing more until the title advances its read block.
        context.set_field(1, 31, 1, 0);
    }
    true
}

/// Decodes the next frame of the current input into `voice.pcm`; false
/// when there is nothing left to decode.
fn decode(context: Context, voice: &mut Voice) -> bool {
    if voice.ended {
        return false;
    }
    let channels = context.channels();
    let mut current = context.field(4, 31, 1);
    let valid = context.field(0, 20, 2);
    if valid & (1 << current) == 0 {
        if valid & (1 << (1 - current)) == 0 {
            // Out of input: the overlap tail, then nothing.
            if let Some(decoder) = &mut voice.decoder {
                let mut tail = Vec::new();
                decoder.flush(&mut tail);
                voice.pcm.extend(tail);
            }
            voice.ended = true;
            voice.trace.ended_ms = Some(voice.trace.since.elapsed().as_millis());
            context.set_field(2, 26, 5, INPUT_INVALID);
            context.set_field(2, 31, 1, 1);
            return !voice.pcm.is_empty();
        }
        current = 1 - current;
        context.set_field(4, 31, 1, current);
        context.set_field(2, 0, 26, 0);
    }
    let (address, packets) = match current {
        0 => (context.get(5), context.field(0, 0, 12)),
        _ => (context.get(6), context.field(1, 0, 12)),
    };
    // SAFETY: `Input::pin` holds the backing block's Arc and records the pinned
    // range until dropped after frame extraction completes.
    let Some(input) = (unsafe { Input::pin(address & !0x7ff, packets as usize * xma::PACKET_BYTES) }) else {
        context.set_field(0, 20 + current, 1, 0);
        return true;
    };
    let data = input.bytes();
    let mut at = context.field(2, 0, 26) as usize;
    if at < 32 {
        at = 32 + xma::packet(data, 0).map_or(0, |p| p.first_frame_bit as usize);
    }
    let Some(frame) = xma::read_frame(data, at) else {
        // This input is used up.
        context.set_field(0, 20 + current, 1, 0);
        return true;
    };
    drop(input);
    let decoder = voice.decoder.get_or_insert_with(|| {
        const RATES: [u32; 4] = [24_000, 32_000, 44_100, 48_000];
        xma::Decoder::new(channels, RATES[context.field(1, 27, 2) as usize])
    });
    voice.scratch.clear();
    voice.trace.frames += 1;
    if let Err(e) = decoder.decode(&frame.data, frame.bits, &mut voice.scratch) {
        voice.trace.bad_frames += 1;
        if voice.trace.bad_frames <= 2 {
            tracing::debug!(
                at,
                bits = frame.bits,
                head = ?&frame.data[..frame.data.len().min(8)],
                %e,
                "XMA frame: did not decode"
            );
        }
    }
    let mut next = frame.next.unwrap_or(0);
    let loops = context.field(0, 12, 8);
    let loop_end = context.field(4, 0, 26) as usize;
    let ends_loop = loop_end != 0
        && (frame.start == loop_end
            || (frame.start < loop_end && frame.next.is_none_or(|n| loop_end < n)));
    // The loop start's skip belongs to the next frame: this frame's own skip is used first.
    let mut next_skip = None;
    if loops > 0 && ends_loop {
        let keep = (context.field(1, 12, 2) as usize + 1) * xma::SUBFRAME_SAMPLES * channels;
        voice.scratch.truncate(keep);
        next = context.field(3, 0, 26) as usize;
        next_skip = Some(context.field(1, 17, 3) as usize * xma::SUBFRAME_SAMPLES);
        if loops != 255 {
            context.set_field(0, 12, 8, loops - 1);
        }
    }
    let skip = (voice.skip * channels).min(voice.scratch.len());
    voice.skip -= skip / channels;
    voice.pcm.extend(&voice.scratch[skip..]);
    if let Some(skip) = next_skip {
        voice.skip = skip;
    }
    if next == 0 {
        context.set_field(0, 20 + current, 1, 0);
    }
    context.set_field(2, 0, 26, next as u32);
    true
}

fn worker_count() -> usize {
    std::thread::available_parallelism().map_or(2, |n| (n.get() / 4).clamp(2, 4))
}

/// Starts the sharded XMA decoding pool on the first enabled voice and wakes
/// the worker owning `index` (or all workers when `index` is `None`).
fn wake_decoder(index: Option<u32>) {
    static WORKERS: OnceLock<Vec<std::thread::Thread>> = OnceLock::new();
    let workers = WORKERS.get_or_init(|| {
        let shards = worker_count();
        (0..shards)
            .filter_map(|shard| {
                std::thread::Builder::new()
                    .name(format!("victory XMA decoder {shard}"))
                    .spawn(move || {
                        boost_current_audio_thread();
                        #[cfg(feature = "diagnostics")]
                        if shard == 0 {
                            victory_gpu::on_report(count::report);
                        }
                        let mut busy = Vec::new();
                        loop {
                            let active = xma().pump_shard(shard, shards, &mut busy);
                            #[cfg(feature = "diagnostics")]
                            let rested = Instant::now();
                            // 1 ms while voices are active (48 kHz stereo consumes 1 block every 1.33 ms),
                            // 4 ms when idle.
                            let sleep = std::time::Duration::from_millis(if active > 0 { 1 } else { 4 });
                            std::thread::park_timeout(sleep);
                            #[cfg(feature = "diagnostics")]
                            if active > 0 {
                                count::REST_US.fetch_max(rested.elapsed().as_micros() as u64, Ordering::Relaxed);
                            }
                        }
                    })
                    .ok()
                    .map(|h| h.thread().clone())
            })
            .collect()
    });
    match index {
        Some(i) if !workers.is_empty() => workers[(i as usize) % workers.len()].unpark(),
        _ => {
            for w in workers {
                w.unpark();
            }
        }
    }
}

/// Runs an XMA command; false for one this does not know.
fn xma_command(command: u32, word: impl Fn(usize) -> Option<u32>) -> bool {
    let xma = xma();
    match command {
        ENABLE_XMA => xma.enable(word(0).unwrap_or(u32::MAX)),
        DISABLE_XMA => xma.disable(word(0).unwrap_or(u32::MAX)),
        ENABLE_XMAS | DISABLE_XMAS => {
            for i in 0..xma.slots.len() as u32 {
                if word(i as usize / 32).unwrap_or(0) & (1 << (i % 32)) != 0 {
                    match command {
                        ENABLE_XMAS => xma.enable(i),
                        _ => xma.disable(i),
                    }
                }
            }
        }
        ADVANCE_XMA_READ => xma.advance_read(word(0).unwrap_or(u32::MAX), word(1).unwrap_or(0)),
        _ => return false,
    }
    true
}

// The audio coprocessor.

const LOAD_FLOWGRAPH: u32 = 1;
const REGISTER_MESSAGES: u32 = 2;
const UNREGISTER_MESSAGES: u32 = 3;

const FLOWGRAPH_COMPLETED: u32 = 0x02;
const COMMAND_COMPLETED: u32 = 0x10;
const DISCONNECTED: u32 = 0x80;

/// Audio frames of 128 samples at 48 kHz.
const FRAMES_PER_SECOND: u64 = 375;

#[repr(C, packed)]
#[derive(Clone, Copy)]
struct Message {
    kind: u32,
    dropped: u32,
    usec: u32,
    data: [u8; 16],
}

struct State {
    connected: bool,
    /// Message kinds the title registered for.
    mask: u32,
    messages: VecDeque<Message>,
    /// Queue size given to `connect`.
    capacity: usize,
    /// Messages lost to a full queue since the last one queued.
    dropped: u32,
    since: Instant,
}

impl State {
    fn usec(&self) -> u64 {
        self.since.elapsed().as_micros() as u64
    }

    fn frame(&self) -> u32 {
        (self.usec() * FRAMES_PER_SECOND / 1_000_000) as u32
    }

    /// Queues a registered message; a full queue drops it and counts it in
    /// the next one that fits.
    fn post(&mut self, kind: u32, data: &[u8]) {
        if self.mask & kind == 0 {
            return;
        }
        if self.messages.len() >= self.capacity {
            self.dropped = self.dropped.saturating_add(1);
            tracing::trace!(kind, dropped = self.dropped, "audio coprocessor: message dropped");
            return;
        }
        let mut message = Message {
            kind,
            dropped: std::mem::take(&mut self.dropped),
            usec: self.usec() as u32,
            data: [0; 16],
        };
        message.data[..data.len()].copy_from_slice(data);
        self.messages.push_back(message);
    }
}

/// The interface object: its method table, then our state.
#[repr(C)]
pub struct Acp {
    vtable: &'static AcpMethods,
    state: Mutex<State>,
}

#[repr(C)]
struct AcpMethods {
    connect: extern "system" fn(*mut Acp, u32, u32) -> HRESULT,
    disconnect: extern "system" fn(*mut Acp) -> HRESULT,
    submit: extern "system" fn(*mut Acp, u32, u64, u32, *const c_void, u32) -> HRESULT,
    pop_message: extern "system" fn(*mut Acp, *mut Message) -> bool,
    message_count: extern "system" fn(*mut Acp) -> u32,
    release: extern "system" fn(*mut Acp),
}

static ACP_METHODS: AcpMethods = AcpMethods {
    connect,
    disconnect,
    submit,
    pop_message,
    message_count,
    release,
};

fn state(this: *mut Acp) -> MutexGuard<'static, State> {
    // SAFETY: title code calls methods on the object `AcpHalCreate` made,
    // which lives until `release`.
    lock(unsafe { &(*this).state })
}

extern "system" fn connect(this: *mut Acp, commands: u32, messages: u32) -> HRESULT {
    if commands == 0 {
        return E_INVALIDARG;
    }
    let mut state = state(this);
    state.connected = true;
    state.capacity = messages as usize;
    S_OK
}

extern "system" fn disconnect(this: *mut Acp) -> HRESULT {
    let mut state = state(this);
    if !state.connected {
        return E_FAIL;
    }
    state.post(DISCONNECTED, &[]);
    state.connected = false;
    S_OK
}

/// Done at once: message registrations take effect, a flowgraph completes
/// unprocessed, a command with an id is acknowledged, and its notification
/// word is set.
extern "system" fn submit(
    this: *mut Acp,
    command: u32,
    id: u64,
    _frame: u32,
    data: *const c_void,
    notification: u32,
) -> HRESULT {
    boost_current_audio_thread();
    static SEEN: Mutex<u64> = Mutex::new(0);
    if command < 64 && *lock(&SEEN) & 1 << command == 0 {
        *lock(&SEEN) |= 1 << command;
        tracing::debug!(command, "audio coprocessor: first command of this kind");
    }
    let word = |at: usize| -> Option<u32> {
        // SAFETY: the command's data starts with these u32 fields.
        (!data.is_null()).then(|| unsafe { data.cast::<u32>().add(at).read_unaligned() })
    };
    // The state's lock guards the registrations and the message queue,
    // which an XMA command does not touch, so it is not held across one:
    // the title's other calls on the object (its message reads) do not
    // wait behind a context's lock.
    match command {
        REGISTER_MESSAGES => {
            state(this).mask |= word(0).unwrap_or(0);
        }
        UNREGISTER_MESSAGES => {
            state(this).mask &= !word(0).unwrap_or(0);
        }
        LOAD_FLOWGRAPH => {
            let flowgraph = word(1).unwrap_or(0);
            state(this).post(FLOWGRAPH_COMPLETED, &flowgraph.to_le_bytes());
        }
        _ if xma_command(command, word) => {}
        // shortcut: context updates and the other SHAPE units' commands are
        // acknowledged but not carried out; add them when a title sends
        // them (each kind is logged once above).
        _ => {}
    }
    if id != 0 {
        let mut state = state(this);
        let mut done = [0u8; 16];
        done[..4].copy_from_slice(&command.to_le_bytes());
        done[4..12].copy_from_slice(&id.to_le_bytes());
        done[12..].copy_from_slice(&state.frame().to_le_bytes());
        state.post(COMMAND_COMPLETED, &done);
    }
    if notification != 0 {
        let ok = heap_read(&HEAP).notify(notification);
        if !ok {
            return E_INVALIDARG;
        }
    }
    S_OK
}

extern "system" fn pop_message(this: *mut Acp, out: *mut Message) -> bool {
    let Some(message) = state(this).messages.pop_front() else {
        return false;
    };
    if !out.is_null() {
        // SAFETY: the title passes room for one message.
        unsafe { out.write_unaligned(message) };
    }
    true
}

extern "system" fn message_count(this: *mut Acp) -> u32 {
    state(this).messages.len() as u32
}

extern "system" fn release(this: *mut Acp) {
    // SAFETY: made by `AcpHalCreate` with `Box::into_raw`; released once.
    drop(unsafe { Box::from_raw(this) });
}

pub extern "system" fn AcpHalCreate(out: *mut *mut Acp) -> HRESULT {
    if out.is_null() {
        return E_INVALIDARG;
    }
    let acp = Box::new(Acp {
        vtable: &ACP_METHODS,
        state: Mutex::new(State {
            connected: false,
            mask: 0,
            messages: VecDeque::new(),
            capacity: 0,
            dropped: 0,
            since: Instant::now(),
        }),
    });
    // SAFETY: checked non-null.
    unsafe { out.write(Box::into_raw(acp)) };
    S_OK
}

pub(crate) fn module() -> HleModule {
    HleModule {
        name: "audio",
        dlls: &["acphal.dll"],
        exports: vec![
            hle_export!(AcpHalAllocateShapeContexts),
            hle_export!(AcpHalReleaseShapeContexts),
            hle_export!(AcpHalCreate),
            hle_export!(ApuAlloc),
            hle_export!(ApuCreateHeap),
            hle_export!(ApuFree),
            hle_export!(ApuIsVirtualAddressValid),
            hle_export!(ApuMapApuAddress),
            hle_export!(ApuMapVirtualAddress),
        ],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn heap_rwlock_alloc_map_read_free() {
        let (ptr, apu) = heap_alloc(4096, 64).expect("heap alloc");
        assert!(apu >= APU_BASE);
        assert_eq!(heap_map(ptr as usize), apu);
        assert_eq!(heap_unmap(apu), Some(ptr));
        let payload = [0x5Au8; 16];
        assert!(heap_write_ring_block(apu, 1, 0, &payload));
        let pin = unsafe { Input::pin(apu + 4, 8) }.expect("pin subslice");
        assert_eq!(pin.bytes(), &[0x5Au8; 8]);
        drop(pin);

        heap_free(ptr);
        assert_eq!(heap_unmap(apu), None);
    }

    #[test]
    fn pinned_input_survives_free_and_blocks_overlapping_writes() {
        let (ptr, apu) = heap_alloc(4096, 64).expect("heap alloc");
        let payload = [0xA5u8; 64];
        assert!(heap_write_ring_block(apu, 4, 0, &payload));
        let pin = unsafe { Input::pin(apu, 64) }.expect("pin input");
        assert_eq!(pin.bytes(), &payload);
        // Overlapping writes and notifications are rejected while pinned.
        assert!(!heap_write_ring_block(apu, 4, 0, &[0x11; 64]));
        assert!(!heap_read(&HEAP).notify(apu));
        // Unmapping removes the device range while the pinned Arc keeps bytes alive.
        heap_free(ptr);
        assert_eq!(heap_unmap(apu), None);
        assert_eq!(pin.bytes(), &payload);
        drop(pin);
    }

    #[test]
    fn notifications_require_complete_aligned_word() {
        let (ptr, apu) = heap_alloc(8, 16).expect("heap alloc");
        assert!(!heap_read(&HEAP).notify(apu + 2), "unaligned word rejected");
        assert!(!heap_read(&HEAP).notify(apu + 8), "out-of-bounds word rejected");
        assert!(heap_read(&HEAP).notify(apu), "aligned in-bounds word accepted");
        assert_eq!(unsafe { ptr.cast::<u32>().read_volatile() }, 1);
        heap_free(ptr);
    }

    #[test]
    fn worker_count_bounds() {
        let count = worker_count();
        assert!((2..=4).contains(&count));
    }
}
