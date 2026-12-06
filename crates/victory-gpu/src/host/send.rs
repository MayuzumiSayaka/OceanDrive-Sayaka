//! What goes up to copies in the card's memory goes up as it was when its
//! submission was prepared (`VICTORY_SEND_OWN`, on by default; `0`: as
//! before).
//!
//! The sends were copies out of the copies' CPU sides, which the card makes
//! when it comes to the submission. By then later submissions are prepared
//! (two frames of them with `VICTORY_RELAY`), and their refreshes have
//! written the same CPU sides: the earlier submission's shaders then read a
//! later one's bytes. For what the title's CPU writes that is as on the
//! console (it does not write what the card still reads). But the title's
//! own buffer copies are commands in its lists, and those are done by us
//! when a submission is prepared: "a value to a buffer, a draw that reads
//! it" in one submission and the same with another value in the next is
//! ordinary, and both draws read the second value.
//!
//! So each submission's bytes are taken out of the CPU sides into memory of
//! the submission's own when they are taken from the dirty lists, and the
//! card copies them from there. Runs of a few words, which a refresh that
//! sends only what changed makes many of, go as pairs of offset and value,
//! stored by one dispatch per copy; the others as a copy each.

use super::*;
use crate::shadow::Shadow;

pub(super) fn own() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_SEND_OWN").is_none_or(|v| v != "0"))
}

/// Runs up to this many bytes go as pairs.
const SHORT: usize = 256;

/// Whether a run of `len` bytes at offset `at` of a copy goes as pairs.
fn short(at: usize, len: usize) -> bool {
    len <= SHORT && at % 4 == 0 && len % 4 == 0 && at < (1usize << 32) && len <= (1usize << 32) - at
}

/// Whether a run of `len` bytes at offset `at` of a copy in the card's memory
/// is no copy command of its own, but pairs of one dispatch.
pub(crate) fn goes_as_words(at: usize, len: usize) -> bool {
    own() && short(at, len)
}

/// Whether the title's bytes that go in under flights' writes
/// (`Shadow::merge_under_writes`) go in by whole words
/// (`VICTORY_UNDER_WORDS=0`: by the bytes that changed, as before).
///
/// By bytes nearly every run (a float's three low bytes) was a copy command
/// of its own, and a submission with more than 4,096 of them stood until the
/// flights had landed: 4 to 14 ms of a steady frame (session play-1125-0203:
/// "more changed runs than a submission sends up"), for some 20 KB. Whole
/// words are pairs of one dispatch, and are not counted.
///
/// A word is taken to be the title's or the shaders', not shared: where the
/// title changed a byte of a word of which a flight's shader writes another
/// byte, that byte is as it was before the flight. The landing rests on the
/// same ([`crate::shadow::exact_back`]).
pub(crate) fn words_under() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| own() && std::env::var_os("VICTORY_UNDER_WORDS").is_none_or(|v| v != "0"))
}

const SCATTER: &str = r#"
#define RS "RootConstants(num32BitConstants=2, b0), SRV(t0), UAV(u0)"
cbuffer Part : register(b0) { uint at; uint count; };
ByteAddressBuffer pairs : register(t0);
RWByteAddressBuffer card : register(u0);
[RootSignature(RS)]
[numthreads(64, 1, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= count) return;
    uint2 p = pairs.Load2(at + id.x * 8u);
    card.Store(p.x, p.y);
}
"#;

struct Pass {
    root: ID3D12RootSignature,
    pso: ID3D12PipelineState,
}

fn pass(host: &Host) -> Option<&'static Pass> {
    static PASS: OnceLock<Option<Pass>> = OnceLock::new();
    PASS.get_or_init(|| {
        let code = compile(SCATTER, windows::core::s!("main"), windows::core::s!("cs_5_1")).ok()?;
        // SAFETY: the code lives through the calls; the root signature is
        // inside it.
        unsafe {
            let root: ID3D12RootSignature = host.device.CreateRootSignature(0, &code).ok()?;
            let pso: ID3D12PipelineState = host
                .device
                .CreateComputePipelineState(&D3D12_COMPUTE_PIPELINE_STATE_DESC {
                    pRootSignature: std::mem::transmute_copy(&root),
                    CS: D3D12_SHADER_BYTECODE {
                        pShaderBytecode: code.as_ptr().cast(),
                        BytecodeLength: code.len(),
                    },
                    ..Default::default()
                })
                .ok()?;
            name(&pso, || "victory: changed words sent to the card".into());
            Some(Pass { root, pso })
        }
    })
    .as_ref()
}

const SCATTER_THREADS: u32 = 64;
const SCATTER_WORDS: u32 = SCATTER_THREADS * D3D12_CS_DISPATCH_MAX_THREAD_GROUPS_PER_DIMENSION;

/// Two root constants, the destination root UAV, then the dispatch size.
#[repr(C)]
struct ScatterDispatch {
    constants: [u32; 2],
    destination: u64,
    groups: [u32; 3],
    pad: u32,
}

impl ScatterDispatch {
    const STRIDE: u64 = std::mem::size_of::<Self>() as u64;

    fn new(at: u32, words: u32, destination: u64) -> Self {
        Self { constants: [at, words], destination, groups: [words.div_ceil(SCATTER_THREADS), 1, 1], pad: 0 }
    }
}

fn scatter_signature(device: &ID3D12Device, root: &ID3D12RootSignature) -> Option<ID3D12CommandSignature> {
    let arguments = [
        D3D12_INDIRECT_ARGUMENT_DESC {
            Type: D3D12_INDIRECT_ARGUMENT_TYPE_CONSTANT,
            Anonymous: D3D12_INDIRECT_ARGUMENT_DESC_0 {
                Constant: D3D12_INDIRECT_ARGUMENT_DESC_0_1 { RootParameterIndex: 0, Num32BitValuesToSet: 2, DestOffsetIn32BitValues: 0 },
            },
        },
        D3D12_INDIRECT_ARGUMENT_DESC {
            Type: D3D12_INDIRECT_ARGUMENT_TYPE_UNORDERED_ACCESS_VIEW,
            Anonymous: D3D12_INDIRECT_ARGUMENT_DESC_0 {
                UnorderedAccessView: D3D12_INDIRECT_ARGUMENT_DESC_0_4 { RootParameterIndex: 2 },
            },
        },
        D3D12_INDIRECT_ARGUMENT_DESC { Type: D3D12_INDIRECT_ARGUMENT_TYPE_DISPATCH, ..Default::default() },
    ];
    let mut signature = None;
    // SAFETY: the descriptors and root signature stay alive through creation.
    unsafe {
        device.CreateCommandSignature(&D3D12_COMMAND_SIGNATURE_DESC {
            ByteStride: ScatterDispatch::STRIDE as u32,
            NumArgumentDescs: arguments.len() as u32,
            pArgumentDescs: arguments.as_ptr(),
            NodeMask: 0,
        }, root, &mut signature).ok()?;
    }
    signature
}

fn native_scatter() -> bool {
    #[cfg(feature = "diagnostics")]
    if let Some(on) = crate::ab::pick("VICTORY_NATIVE_SEND_SCATTER") {
        return on;
    }
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_NATIVE_SEND_SCATTER").is_none_or(|v| v != "0"))
}

/// Memory a submission's sends come from, mapped.
pub(super) struct Memory {
    buffer: ID3D12Resource,
    data: usize,
    gpu: u64,
    size: u64,
}

// SAFETY: a D3D12 object (free-threaded) and its mapping, with one owner.
unsafe impl Send for Memory {}

impl Drop for Memory {
    fn drop(&mut self) {
        LIVE_BYTES.fetch_sub(self.size, Ordering::Relaxed);
    }
}

static LIVE_BYTES: AtomicU64 = AtomicU64::new(0);

/// What submissions that have run gave back.
static SPARE: Mutex<Spare<(Memory, u64)>> = Mutex::new(Spare::new());

const PRESSURED_SPARE: u64 = 128 << 20;
const IDLE_MS: u64 = 5_000;

/// At most this much is kept (of the card's memory, with [`on_card`]).
fn kept() -> u64 {
    if crate::residency::critical_commit() {
        return 0;
    }
    if crate::residency::reclaim_idle_buffers() {
        return PRESSURED_SPARE;
    }
    256 << 20
}

/// Whether the memory lies in the card's memory, written by the CPU through
/// the bus (`VICTORY_SEND_BAR=1`): the copies on the card's drawing queue, which
/// nothing overlaps, then cross no bus. In a captured frame they took 5.4 ms of
/// the card's 30 (342 copies), and take 0.4 this way; but filling it takes the
/// submitting thread 8-9 ms a frame instead of 3 (73-93 MB, run card-3 against
/// card-1), so it is a loss while the card waits for that thread: off by
/// default.
fn on_card() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_SEND_BAR").is_some_and(|v| v == "1"))
}

/// Whether submission send buffers use CPU write-back (`L0`) memory instead of
/// write-combined upload memory (`VICTORY_SEND_WB=1`; off by default). Large
/// send buffers (16–64 MiB) can evict hotter CPU working sets from L3 when
/// write-back cached, so write-combined upload memory remains the default.
fn writeback() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_SEND_WB").is_some_and(|v| v == "1"))
}

fn memory(host: &Host, size: u64, limit: u64) -> Option<Memory> {
    let minimum = (if crate::residency::reclaim_idle_buffers() { 1 << 20 } else { 8 << 20 }).min(limit);
    let size = size.max(minimum).next_power_of_two();
    POOL_STATS[4].fetch_max(size, Ordering::Relaxed);
    // A changing size class must not trigger native allocations while a
    // suitable completed buffer is idle. Limit excess capacity to one size
    // class and the current part limit; retain its actual size/lifetime.
    if let Some((memory, _)) = SPARE.lock().unwrap_or_else(|e| e.into_inner()).take_fitting(size, size.saturating_mul(2).min(limit)) {
        POOL_STATS[0].fetch_add(1, Ordering::Relaxed);
        if memory.size > size {
            FIT_STATS[0].fetch_add(1, Ordering::Relaxed);
            FIT_STATS[1].fetch_add(memory.size - size, Ordering::Relaxed);
        }
        return Some(memory);
    }
    POOL_STATS[1].fetch_add(1, Ordering::Relaxed);
    let allocating = std::time::Instant::now();
    // By doubles, so that the next of about this size finds it: what
    // submissions send differs from frame to frame.
    let mapped = if on_card() { host.mapped_card_buffer(size, false) } else { None };
    let made = match mapped {
        Some(made) => Some(made),
        None if writeback() => host.writeback_upload_buffer(size).or_else(|| host.upload_buffer(size)),
        None => host.upload_buffer(size),
    };
    POOL_STATS[5].fetch_add(allocating.elapsed().as_micros() as u64, Ordering::Relaxed);
    let (buffer, data) = made?;
    POOL_STATS[2].fetch_add(size, Ordering::Relaxed);
    name(&buffer, || "bytes a submission sends up".into());
    // SAFETY: a live upload/card buffer.
    let gpu = unsafe { buffer.GetGPUVirtualAddress() };
    LIVE_BYTES.fetch_add(size, Ordering::Relaxed);
    Some(Memory {
        buffer,
        data: data as usize,
        gpu,
        size,
    })
}

/// The submission has run.
pub(super) fn give_back(memory: Memory) {
    let freed = {
        let mut spare = SPARE.lock().unwrap_or_else(|e| e.into_inner());
        let size = memory.size;
        spare.bytes += size;
        spare.kept.push(((memory, now_ms()), size));
        spare.trim_oldest(kept())
    };
    POOL_STATS[3].fetch_add(freed.iter().map(|(_, bytes)| *bytes).sum(), Ordering::Relaxed);
    drop(freed);
}

pub(super) fn trim_idle() -> u64 {
    let freed = {
        let mut spare = SPARE.lock().unwrap_or_else(|e| e.into_inner());
        let now = now_ms();
        let expired = spare.kept.partition_point(|&((_, retired), _)| now.saturating_sub(retired) >= IDLE_MS);
        let mut freed: Vec<_> = spare.kept.drain(..expired).collect();
        spare.bytes -= freed.iter().map(|(_, bytes)| *bytes).sum::<u64>();
        freed.extend(spare.trim_oldest(kept()));
        freed
    };
    let bytes = freed.iter().map(|(_, bytes)| *bytes).sum();
    POOL_STATS[3].fetch_add(bytes, Ordering::Relaxed);
    bytes
}

pub(super) fn memory_bytes() -> (u64, u64) {
    let spare = SPARE.lock().unwrap_or_else(|e| e.into_inner());
    let idle = spare.bytes;
    (LIVE_BYTES.load(Ordering::Relaxed).saturating_sub(idle), idle)
}

/// Since the last frame-rate line: bytes copied, runs copied, words stored,
/// microseconds of taking them out of the CPU sides.
pub(super) static STATS: [std::sync::atomic::AtomicU64; 4] = [const { std::sync::atomic::AtomicU64::new(0) }; 4];
pub(super) static NATIVE_STATS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
/// Nanoseconds of successful gathers: layout, memory acquisition, CPU fill,
/// and indirect scatter preparation. These partitions add to STATS[3].
pub(super) static TAKE_PARTS: [AtomicU64; 4] = [const { AtomicU64::new(0) }; 4];
/// Pool hits/misses, allocated/evicted bytes, largest request, allocation us.
pub(super) static POOL_STATS: [AtomicU64; 6] = [const { AtomicU64::new(0) }; 6];
/// Reuse from the next size class, and excess capacity held by those leases.
/// This is traffic per interval, not additional allocation or resident memory.
pub(super) static FIT_STATS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// One copy's sends: its slice of the submission's runs, and its
/// scatter pairs (where in the upload memory, how many).
struct Copy {
    shadow: usize,
    runs: std::ops::Range<usize>,
    pairs: (u64, u32),
    part: usize,
}

/// Where a submission's bytes are taken to.
pub(super) struct Own {
    memories: Vec<Memory>,
    // Immutable geometry can be shared by repeated submission layouts.
    layout: std::sync::Arc<UploadLayout>,
    scatter: Option<NativeScatter>,
}

#[derive(Default)]
struct ScatterBatch {
    offset: u64,
    count: u32,
}

struct NativeScatter {
    signature: &'static ID3D12CommandSignature,
    parts: Vec<ScatterBatch>,
}

impl NativeScatter {
    /// Place records after their part's payload and only in already allocated
    /// upload memory. Skip singleton parts and parts without enough slack.
    fn prepare(host: &Host, pass: &Pass, memories: &[Memory], payloads: &[u64], copies: &[Copy], dirty: &[(std::sync::Arc<Shadow>, Vec<(usize, usize)>)], enabled: bool) -> Option<Self> {
        if !enabled {
            return None;
        }
        let mut parts = (0..memories.len()).map(|_| ScatterBatch::default()).collect::<Vec<_>>();
        for copy in copies.iter().filter(|copy| copy.pairs.1 > 0) {
            parts[copy.part].count += copy.pairs.1.div_ceil(SCATTER_WORDS);
        }
        for ((batch, &payload), memory) in parts.iter_mut().zip(payloads).zip(memories) {
            let bytes = u64::from(batch.count) * ScatterDispatch::STRIDE;
            if batch.count < 2 || payload > u64::from(u32::MAX) || payload + bytes > memory.size {
                batch.count = 0;
            }
            batch.offset = payload;
        }
        if parts.iter().all(|part| part.count == 0) {
            return None;
        }
        static SIGNATURE: OnceLock<Option<ID3D12CommandSignature>> = OnceLock::new();
        let signature = SIGNATURE.get_or_init(|| scatter_signature(&host.device, &pass.root)).as_ref()?;
        let mut cursors = parts.iter().map(|part| part.offset).collect::<Vec<_>>();
        for copy in copies.iter().filter(|copy| copy.pairs.1 > 0) {
            let shadow = &dirty[copy.shadow].0;
            if parts[copy.part].count == 0 {
                continue;
            }
            let cursor = &mut cursors[copy.part];
            let (offset, words) = copy.pairs;
            let mut done = 0;
            while done < words {
                let n = (words - done).min(SCATTER_WORDS);
                let record = ScatterDispatch::new(offset as u32 + done * 8, n, shadow.buffer_gpu());
                let at = memories[copy.part].data + *cursor as usize;
                // SAFETY: this part owns the aligned tail after its data. One
                // record per counted chunk fits and no other task writes here.
                unsafe { (at as *mut ScatterDispatch).write(record) };
                *cursor += ScatterDispatch::STRIDE;
                done += n;
            }
        }
        Some(Self { signature, parts })
    }
}

/// Bound every allocation, including sends from one oversized shadow.
/// Pressure-sized parts fit several reusable allocations in the idle pool.
fn part_limit() -> u64 {
    static LIMIT: OnceLock<u64> = OnceLock::new();
    let configured = *LIMIT.get_or_init(|| {
        std::env::var("VICTORY_SEND_PART_MB")
            .ok()
            .and_then(|value| value.trim().parse::<u64>().ok())
            .filter(|&mb| (8..=4096).contains(&mb) && mb.is_power_of_two())
            .unwrap_or(32) << 20
    });
    configured.min(if crate::residency::reclaim_idle_buffers() { 16 << 20 } else { 64 << 20 })
}

struct PairSource {
    shadow: usize,
    from: usize,
    words: usize,
    part: usize,
    to: u64,
}

#[derive(Default)]
struct UploadLayout {
    sizes: Vec<u64>,
    copies: Vec<Copy>,
    runs: Vec<(usize, u64, usize)>,
    pairs: Vec<PairSource>,
    run_bytes: u64,
    pair_words: u64,
}

fn upload_layout<'a>(dirty: impl IntoIterator<Item = &'a [(usize, usize)]>, limit: u64) -> UploadLayout {
    let mut plan = UploadLayout::default();
    let mut at = 0u64;
    for (shadow, ranges) in dirty.into_iter().enumerate() {
        for &(from, to) in ranges.iter().filter(|&&(a, b)| !short(a, b - a)) {
            let mut from = from;
            while from < to {
                if at == limit {
                    plan.sizes.push(at);
                    at = 0;
                }
                let part = plan.sizes.len();
                let bytes = (to - from).min((limit - at) as usize);
                let run = plan.runs.len();
                plan.runs.push((from, at, bytes));
                match plan.copies.last_mut() {
                    Some(copy) if copy.shadow == shadow && copy.part == part && copy.pairs.1 == 0 => copy.runs.end = run + 1,
                    _ => plan.copies.push(Copy { shadow, part, runs: run..run + 1, pairs: (0, 0) }),
                }
                plan.run_bytes += bytes as u64;
                at += (bytes as u64).next_multiple_of(32);
                from += bytes;
            }
        }
        for &(from, to) in ranges.iter().filter(|&&(a, b)| short(a, b - a)) {
            let mut from = from;
            while from < to {
                if at == limit {
                    plan.sizes.push(at);
                    at = 0;
                }
                let part = plan.sizes.len();
                let words = ((to - from) / 4).min(((limit - at) / 8) as usize);
                match plan.copies.last_mut() {
                    Some(copy) if copy.shadow == shadow && copy.part == part && copy.pairs.1 != 0 => copy.pairs.1 += words as u32,
                    _ => {
                        let run = plan.runs.len();
                        plan.copies.push(Copy { shadow, part, runs: run..run, pairs: (at, words as u32) });
                    }
                }
                plan.pairs.push(PairSource { shadow, from, words, part, to: at });
                plan.pair_words += words as u64;
                at += words as u64 * 8;
                from += words * 4;
            }
        }
        at = at.next_multiple_of(32);
    }
    if at != 0 {
        plan.sizes.push(at);
    }
    plan
}

/// Last four layouts on the submission thread, bounded by input range
/// count. Only geometry is cached; payload bytes and GPU addresses are
/// always taken from the current submission's retained shadows.
struct CachedLayout {
    limit: u64,
    ranges: Vec<Vec<(usize, usize)>>,
    plan: std::sync::Arc<UploadLayout>,
}

#[derive(Default)]
struct LayoutCache(std::collections::VecDeque<CachedLayout>);

impl LayoutCache {
    fn get(&mut self, dirty: &[&[(usize, usize)]], limit: u64) -> std::sync::Arc<UploadLayout> {
        if let Some(index) = self.0.iter().position(|entry| entry.limit == limit
            && entry.ranges.len() == dirty.len()
            && entry.ranges.iter().zip(dirty).all(|(a, b)| a.as_slice() == *b)) {
            let entry = self.0.remove(index).unwrap();
            let plan = entry.plan.clone();
            self.0.push_front(entry);
            LAYOUT_CACHE[0].fetch_add(1, Ordering::Relaxed);
            return plan;
        }
        let plan = std::sync::Arc::new(upload_layout(dirty.iter().copied(), limit));
        LAYOUT_CACHE[1].fetch_add(1, Ordering::Relaxed);
        // Avoid retaining a large one-off streaming burst or empty buffers.
        if dirty.len() <= 4096 && dirty.iter().map(|r| r.len()).sum::<usize>() <= 4096 {
            if self.0.len() == 4 { self.0.pop_back(); }
            self.0.push_front(CachedLayout { limit, ranges: dirty.iter().map(|r| r.to_vec()).collect(), plan: plan.clone() });
        }
        plan
    }
}

thread_local! {
    static LAYOUTS: std::cell::RefCell<LayoutCache> = std::cell::RefCell::new(LayoutCache::default());
}

pub(super) static LAYOUT_CACHE: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// Runs whose pairs are one piece of work.
const RUNS_AT_A_TIME: usize = 1024;

/// Target byte size per parallel copy task into upload memory for moderate transfers.
const COPY_TASK_BYTES: usize = 128 << 10;
/// Maximum byte size per parallel copy task when slicing multi-megabyte transfers.
const COPY_TASK_MAX_BYTES: usize = 512 << 10;
/// Minimum total long-run copy bytes to parallelize when there is no scatter work.
const PARALLEL_COPY_MIN_BYTES: u64 = 64 << 10;
/// Minimum copy length to bypass L3 cache with non-temporal AVX2 streaming
/// stores when writing into CPU-cached (`VICTORY_SEND_WB=1`) upload memory.
const STREAM_COPY_MIN_BYTES: usize = 4096;

#[cfg(target_arch = "x86_64")]
#[target_feature(enable = "avx2")]
unsafe fn stream_copy_avx2(src: *const u8, dst: *mut u8, len: usize) {
    use std::arch::x86_64::*;
    let mut off = 0usize;
    let mis = (dst as usize) & 31;
    if mis != 0 {
        let head = (32 - mis).min(len);
        // SAFETY: caller guarantees valid non-overlapping `src` and `dst` of `len` bytes.
        unsafe { std::ptr::copy_nonoverlapping(src, dst, head) };
        off = head;
    }
    while off + 128 <= len {
        // SAFETY: `off + 128 <= len` and `dst.add(off)` is 32-byte aligned.
        unsafe {
            let v0 = _mm256_loadu_si256(src.add(off).cast());
            let v1 = _mm256_loadu_si256(src.add(off + 32).cast());
            let v2 = _mm256_loadu_si256(src.add(off + 64).cast());
            let v3 = _mm256_loadu_si256(src.add(off + 96).cast());
            _mm256_stream_si256(dst.add(off).cast(), v0);
            _mm256_stream_si256(dst.add(off + 32).cast(), v1);
            _mm256_stream_si256(dst.add(off + 64).cast(), v2);
            _mm256_stream_si256(dst.add(off + 96).cast(), v3);
        }
        off += 128;
    }
    while off + 32 <= len {
        // SAFETY: `off + 32 <= len` and `dst.add(off)` is 32-byte aligned.
        unsafe {
            let v = _mm256_loadu_si256(src.add(off).cast());
            _mm256_stream_si256(dst.add(off).cast(), v);
        }
        off += 32;
    }
    if off < len {
        // SAFETY: remaining tail within `len`.
        unsafe { std::ptr::copy_nonoverlapping(src.add(off), dst.add(off), len - off) };
    }
}

/// Copies `len` bytes from `src` to `dst`, bypassing cache via AVX2 streaming
/// stores when `stream && len >= STREAM_COPY_MIN_BYTES`. Returns whether
/// non-temporal stores were issued (requiring [`stream_fence`] afterwards).
unsafe fn copy_upload(src: *const u8, dst: *mut u8, len: usize, stream: bool) -> bool {
    #[cfg(target_arch = "x86_64")]
    if stream && len >= STREAM_COPY_MIN_BYTES {
        static HAS_AVX2: OnceLock<bool> = OnceLock::new();
        if *HAS_AVX2.get_or_init(|| std::arch::is_x86_feature_detected!("avx2")) {
            // SAFETY: AVX2 detected, non-overlapping slices of `len` bytes.
            unsafe { stream_copy_avx2(src, dst, len) };
            return true;
        }
    }
    // SAFETY: caller guarantees valid non-overlapping `src` and `dst` of `len` bytes.
    unsafe { std::ptr::copy_nonoverlapping(src, dst, len) };
    false
}

fn stream_fence() {
    #[cfg(target_arch = "x86_64")]
    // SAFETY: orders prior non-temporal stores before GPU submission reads them.
    unsafe {
        std::arch::x86_64::_mm_sfence();
    }
}

/// Slices large copy runs into `task_bytes` pieces and packs smaller runs
/// into contiguous task ranges `(piece_start, piece_end)` of ~`task_bytes`
/// so parallel workers fill upload memory concurrently without fine-grained
/// claiming overhead.
fn pack_copy_tasks(moves: &[(usize, usize, usize)], task_bytes: usize) -> (Vec<(usize, usize, usize)>, Vec<(usize, usize)>) {
    let mut pieces = Vec::with_capacity(moves.len());
    let mut tasks = Vec::new();
    let mut task_start = 0usize;
    let mut bytes = 0usize;
    for &(mut from, mut to, mut len) in moves {
        while len > task_bytes {
            if bytes > 0 {
                tasks.push((task_start, pieces.len()));
                task_start = pieces.len();
                bytes = 0;
            }
            pieces.push((from, to, task_bytes));
            tasks.push((task_start, pieces.len()));
            task_start = pieces.len();
            from += task_bytes;
            to += task_bytes;
            len -= task_bytes;
        }
        if len > 0 {
            if bytes > 0 && bytes + len > task_bytes {
                tasks.push((task_start, pieces.len()));
                task_start = pieces.len();
                bytes = 0;
            }
            pieces.push((from, to, len));
            bytes += len;
        }
    }
    if task_start < pieces.len() {
        tasks.push((task_start, pieces.len()));
    }
    (pieces, tasks)
}

/// Takes what `dirty` sends up out of the CPU sides.
pub(super) fn take(host: &Host, dirty: &[(std::sync::Arc<Shadow>, Vec<(usize, usize)>)]) -> Option<Own> {
    take_with_limit(host, dirty, part_limit(), native_scatter() && !on_card() && !writeback())
}

fn take_with_limit(host: &Host, dirty: &[(std::sync::Arc<Shadow>, Vec<(usize, usize)>)], limit: u64, native: bool) -> Option<Own> {
    let began = std::time::Instant::now();
    let ranges: Vec<_> = dirty.iter().map(|(_, ranges)| ranges.as_slice()).collect();
    let layout = LAYOUTS.with(|cache| cache.borrow_mut().get(&ranges, limit));
    let UploadLayout { sizes, copies, runs, pairs, run_bytes, pair_words } = layout.as_ref();
    let (total_run_bytes, total_pair_words) = (*run_bytes, *pair_words);
    if sizes.is_empty() {
        return None;
    }
    let pass = pass(host)?;
    let layout_done = std::time::Instant::now();
    let mut memories = Vec::with_capacity(sizes.len());
    for &size in sizes {
        let Some(part) = memory(host, size, limit) else {
            memories.into_iter().for_each(give_back);
            return None;
        };
        memories.push(part);
    }
    let memory_done = std::time::Instant::now();
    let mut moves: Vec<(usize, usize, usize)> = Vec::with_capacity(runs.len());
    for copy in copies {
        let from = dirty[copy.shadow].0.card_data() as usize;
        let memory = &memories[copy.part];
        moves.extend(runs[copy.runs.clone()].iter().map(|&(a, to, n)| (from + a, memory.data + to as usize, n)));
    }
    let n_scatter = pairs.len().div_ceil(RUNS_AT_A_TIME);
    let run_scatter = |i: usize| {
        let first = i * RUNS_AT_A_TIME;
        for source in &pairs[first..pairs.len().min(first + RUNS_AT_A_TIME)] {
            let from = dirty[source.shadow].0.card_data() as usize;
            let mut to = (memories[source.part].data + source.to as usize) as *mut [u32; 2];
            for word in 0..source.words {
                let offset = source.from + word * 4;
                // SAFETY: the layout assigns disjoint payload ranges and
                // each source word lies inside its retained CPU shadow.
                unsafe {
                    to.write([offset as u32, ((from + offset) as *const u32).read_unaligned()]);
                    to = to.add(1);
                }
            }
        }
    };
    let stream = writeback() && !on_card();
    let parallelize_copies = !moves.is_empty() && (n_scatter != 0 || total_run_bytes >= PARALLEL_COPY_MIN_BYTES);
    if parallelize_copies {
        let task_bytes = ((total_run_bytes as usize) / 16).clamp(COPY_TASK_BYTES, COPY_TASK_MAX_BYTES);
        let (copy_pieces, copy_tasks) = pack_copy_tasks(&moves, task_bytes);
        let total_tasks = n_scatter + copy_tasks.len();
        let one = |i: usize| {
            if i < n_scatter {
                run_scatter(i);
            } else {
                let (lo, hi) = copy_tasks[i - n_scatter];
                let mut streamed = false;
                for &(from, to, len) in &copy_pieces[lo..hi] {
                    // SAFETY: disjoint non-overlapping destination slices in
                    // `memory.data` and read-only CPU-side source mappings.
                    streamed |= unsafe { copy_upload(from as *const u8, to as *mut u8, len, stream) };
                }
                if streamed {
                    stream_fence();
                }
            }
        };
        if total_tasks > 1 {
            crate::land::each_under(total_tasks, &one);
        } else if total_tasks == 1 {
            one(0);
        }
    } else {
        if n_scatter != 0 {
            if n_scatter > 1 {
                crate::land::each_under(n_scatter, &run_scatter);
            } else {
                run_scatter(0);
            }
        }
        let mut streamed = false;
        for &(from, to, len) in &moves {
            // SAFETY: inside the CPU-side mapping and `memory.data`.
            streamed |= unsafe { copy_upload(from as *const u8, to as *mut u8, len, stream) };
        }
        if streamed {
            stream_fence();
        }
    }
    let copy_done = std::time::Instant::now();
    let scatter = NativeScatter::prepare(host, pass, &memories, &sizes, &copies, dirty, native);
    let done = std::time::Instant::now();
    let points = [began, layout_done, memory_done, copy_done, done];
    for (counter, part) in TAKE_PARTS.iter().zip(points.windows(2)) {
        counter.fetch_add(part[1].duration_since(part[0]).as_nanos() as u64, Ordering::Relaxed);
    }
    STATS[0].fetch_add(total_run_bytes, Ordering::Relaxed);
    STATS[1].fetch_add(moves.len() as u64, Ordering::Relaxed);
    STATS[2].fetch_add(total_pair_words, Ordering::Relaxed);
    STATS[3].fetch_add(done.duration_since(began).as_micros() as u64, Ordering::Relaxed);
    Some(Own { memories, layout, scatter })
}

impl Own {
    /// Records the sends into `list`; the copies that `looked` says are in
    /// `COPY_DEST`, the others in the common state. Those with a "before" are
    /// left readable by compute shaders.
    ///
    /// # Safety
    /// An open list of ours, whose compute state is set anew behind this.
    pub(super) unsafe fn record(
        &self,
        host: &Host,
        list: &ID3D12GraphicsCommandList,
        dirty: &[(std::sync::Arc<Shadow>, Vec<(usize, usize)>)],
        looked: impl Fn(&Shadow) -> bool,
    ) {
        let read = D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE;
        let write = D3D12_RESOURCE_STATE_UNORDERED_ACCESS;
        let dest = D3D12_RESOURCE_STATE_COPY_DEST;
        let (mut first, mut last) = (Vec::new(), Vec::new());
        for copies in self.layout.copies.chunk_by(|a, b| a.shadow == b.shadow) {
            let shadow = &dirty[copies[0].shadow].0;
            let has_runs = copies.iter().any(|copy| !copy.runs.is_empty());
            let has_pairs = copies.iter().any(|copy| copy.pairs.1 != 0);
            for copy in copies {
                for &(a, from, n) in &self.layout.runs[copy.runs.clone()] {
                    // SAFETY: live buffers and disjoint bounded payloads.
                    unsafe { list.CopyBufferRegion(&shadow.buffer, a as u64, &self.memories[copy.part].buffer, from, n as u64) };
                }
            }
            let mut state = (looked(shadow) || has_runs).then_some(dest);
            if has_pairs {
                if let Some(was) = state {
                    first.push(transition(&shadow.buffer, was, write));
                }
                state = Some(write);
            }
            let hashed = shadow.card_has_before();
            if let Some(was) = state
                && hashed
                && (has_runs || has_pairs)
            {
                last.push(transition(&shadow.buffer, was, read));
            }
        }
        // SAFETY: the caller's; live objects.
        unsafe {
            if !first.is_empty() {
                list.ResourceBarrier(&first);
            }
            if let Some(pass) = pass(host)
                && self.layout.copies.iter().any(|c| c.pairs.1 > 0)
            {
                list.SetComputeRootSignature(&pass.root);
                list.SetPipelineState(&pass.pso);
                let mut bound_part = None;
                for copy in self.layout.copies.iter().filter(|c| c.pairs.1 > 0) {
                    let shadow = &dirty[copy.shadow].0;
                    let batch = self.scatter.as_ref().and_then(|native| {
                        let batch = &native.parts[copy.part];
                        (batch.count != 0).then_some((native.signature, batch))
                    });
                    if bound_part != Some(copy.part) {
                        list.SetComputeRootShaderResourceView(1, self.memories[copy.part].gpu);
                        bound_part = Some(copy.part);
                        if let Some((signature, batch)) = batch {
                            list.ExecuteIndirect(signature, batch.count, &self.memories[copy.part].buffer, batch.offset, None::<&ID3D12Resource>, 0);
                            NATIVE_STATS[0].fetch_add(1, Ordering::Relaxed);
                            NATIVE_STATS[1].fetch_add(u64::from(batch.count), Ordering::Relaxed);
                        }
                    }
                    if batch.is_some() {
                        continue;
                    }
                    list.SetComputeRootUnorderedAccessView(2, shadow.buffer_gpu());
                    let (at, words) = copy.pairs;
                    let mut done = 0;
                    while done < words {
                        let n = (words - done).min(SCATTER_WORDS);
                        let constants = [at as u32 + done * 8, n];
                        list.SetComputeRoot32BitConstants(0, 2, constants.as_ptr().cast(), 0);
                        list.Dispatch(n.div_ceil(SCATTER_THREADS), 1, 1);
                        done += n;
                    }
                }
            }
            if !last.is_empty() {
                list.ResourceBarrier(&last);
            }
        }
    }

    /// The upload buffers stay alive until the submission has run.
    pub(super) fn memories(self) -> Vec<Memory> {
        self.memories
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "offline upload layout cache benchmark"]
    fn bench_upload_layout_cache() {
        let ranges: Vec<Vec<(usize, usize)>> = (0..64).map(|i| {
            (0..32).map(|n| (i * 4096 + n * 128, i * 4096 + n * 128 + 64)).collect()
        }).collect();
        let dirty: Vec<_> = ranges.iter().map(Vec::as_slice).collect();
        let mut cache = LayoutCache::default();
        let reference = cache.get(&dirty, 16 << 20);
        let began = std::time::Instant::now();
        for _ in 0..1000 { std::hint::black_box(upload_layout(dirty.iter().copied(), 16 << 20)); }
        let uncached = began.elapsed().as_secs_f64() * 1000.0;
        let began = std::time::Instant::now();
        for _ in 0..1000 { assert!(std::sync::Arc::ptr_eq(&reference, &cache.get(&dirty, 16 << 20))); }
        let cached = began.elapsed().as_secs_f64() * 1000.0;
        println!("OD_BENCH upload_layout ranges=2048 uncached_us={uncached:.2} cached_us={cached:.2}");
    }

    #[test]
    fn cached_layouts_match_offsets_limits_and_buffer_order_without_caching_payloads() {
        let mut cache = LayoutCache::default();
        let a = [(0, 128), (256, 264)];
        let b = [(64, 192)];
        let first = cache.get(&[&a, &b], 256);
        assert!(std::sync::Arc::ptr_eq(&first, &cache.get(&[&a, &b], 256)));
        assert!(!std::sync::Arc::ptr_eq(&first, &cache.get(&[&a, &b], 512)));
        assert!(!std::sync::Arc::ptr_eq(&first, &cache.get(&[&b, &a], 256)));
        let changed = [(0, 132), (256, 264)];
        assert!(!std::sync::Arc::ptr_eq(&first, &cache.get(&[&changed, &b], 256)));
        for i in 0..16 { cache.get(&[&[(i, i + 4)]], 256); }
        assert_eq!(cache.0.len(), 4);
        // In-flight submissions retain their immutable plan after eviction.
        assert_eq!(first.run_bytes + first.pair_words * 4, 264);
        let huge = vec![(0, 4); 4097];
        cache.get(&[&huge], 65536);
        assert_eq!(cache.0.len(), 4);
    }

    #[test]
    fn layout_bounds_single_buffers_and_preserves_every_source_byte() {
        let ranges = [vec![(0, 8193), (16384, 16448), (16452, 16548)], vec![(3, 262)] ];
        let plan = upload_layout(ranges.iter().map(Vec::as_slice), 128);
        assert!(plan.sizes.iter().all(|&size| size > 0 && size <= 128 && size % 32 == 0));
        assert!(plan.copies.len() > ranges.len());
        let mut actual = vec![vec![0u8; 17000]; ranges.len()];
        let mut expected = actual.clone();
        let mut payloads = plan.sizes.iter().map(|&size| vec![false; size as usize]).collect::<Vec<_>>();
        for (shadow, ranges) in ranges.iter().enumerate() {
            for &(from, to) in ranges { expected[shadow][from..to].fill(1); }
        }
        for copy in &plan.copies {
            for &(from, to, len) in &plan.runs[copy.runs.clone()] {
                for flag in &mut payloads[copy.part][to as usize..to as usize + len] {
                    assert!(!*flag); *flag = true;
                }
                for byte in &mut actual[copy.shadow][from..from + len] { *byte += 1; }
            }
        }
        for source in &plan.pairs {
            for flag in &mut payloads[source.part][source.to as usize..source.to as usize + source.words * 8] {
                assert!(!*flag); *flag = true;
            }
            for byte in &mut actual[source.shadow][source.from..source.from + source.words * 4] { *byte += 1; }
        }
        assert_eq!(actual, expected);
        assert_eq!(plan.run_bytes + plan.pair_words * 4, ranges.iter().flatten().map(|&(a, b)| (b-a) as u64).sum::<u64>());
        assert!(upload_layout([&[][..]], 128).sizes.is_empty());
        let wide = [(1usize << 32, (1usize << 32) + 4)];
        let plan = upload_layout([wide.as_slice()], 128);
        assert!(plan.pairs.is_empty(), "scatter offsets must fit their 32-bit wire format");
        assert_eq!(plan.runs, [(1usize << 32, 0, 4)]);
    }

    #[test]
    fn bounded_uploads_preserve_gpu_bytes_and_reuse_completed_parts() {
        use windows::Win32::Foundation::{CloseHandle, WAIT_OBJECT_0};
        use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};
        let host = host().expect("Direct3D 12 device");
        const LEN: usize = 1024;
        let mut source = (0..3).map(|n| (0..LEN).map(|i| ((i * 17 + n * 31) % 251) as u8).collect::<Vec<_>>()).collect::<Vec<_>>();
        let outputs = (0..3).map(|_| host.uav_buffer(LEN as u64).unwrap()).collect::<Vec<_>>();
        let shadows = outputs.iter().zip(&mut source).map(|(buffer, bytes)| Shadow::with_test_buffer(buffer.clone(), bytes.as_mut_ptr(), LEN as u64)).collect::<Vec<_>>();
        let dirty = vec![
            (shadows[0].clone(), vec![(0, 513), (768, 800), (804, 836)]),
            (shadows[1].clone(), (0..64).map(|i| (i * 8, i * 8 + 4)).collect()),
            (shadows[2].clone(), vec![(0, 16)]),
        ];
        let mut expected = vec![vec![0xa5u8; LEN]; 3];
        for (i, (_, ranges)) in dirty.iter().enumerate() {
            for &(a, b) in ranges { expected[i][a..b].copy_from_slice(&source[i][a..b]); }
        }
        let (clear, bytes) = host.upload_buffer(LEN as u64).unwrap();
        let readback = host.read_back_buffer((3 * LEN) as u64).unwrap();
        let (allocator, list) = host.make_prelude().unwrap();
        // SAFETY: every upload/output is live through its completion fence;
        // the fixture reads only LEN bytes in each read-back footprint.
        unsafe {
            bytes.write_bytes(0xa5, LEN);
            for native in [false, true] {
                let misses = POOL_STATS[1].load(Ordering::Relaxed);
                let mut own = take_with_limit(host, &dirty, 512, true).unwrap();
                assert!(own.memories.len() > 1);
                assert!(own.memories.iter().all(|memory| memory.size <= 512));
                assert!(own.scatter.is_some(), "a shared partial part has room for native records");
                if native {
                    assert_eq!(POOL_STATS[1].load(Ordering::Relaxed), misses, "completed allocations must be reused");
                } else {
                    own.scatter = None;
                }
                allocator.Reset().unwrap();
                list.Reset(&allocator, None).unwrap();
                if native {
                    let barriers = outputs.iter().map(|buffer| transition(buffer, D3D12_RESOURCE_STATE_COPY_SOURCE, D3D12_RESOURCE_STATE_COPY_DEST)).collect::<Vec<_>>();
                    list.ResourceBarrier(&barriers);
                }
                for output in &outputs { list.CopyBufferRegion(output, 0, &clear, 0, LEN as u64); }
                own.record(host, &list, &dirty, |_| true);
                let barriers = outputs.iter().map(|buffer| transition(buffer, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE)).collect::<Vec<_>>();
                list.ResourceBarrier(&barriers);
                for (i, output) in outputs.iter().enumerate() {
                    list.CopyBufferRegion(&readback, (i * LEN) as u64, output, 0, LEN as u64);
                }
                list.Close().unwrap();
                let fence: ID3D12Fence = host.device.CreateFence(0, D3D12_FENCE_FLAG_NONE).unwrap();
                let event = CreateEventW(None, false, false, None).unwrap();
                host.queue.ExecuteCommandLists(&[Some(list.cast::<ID3D12CommandList>().unwrap())]);
                host.queue.Signal(&fence, 1).unwrap();
                fence.SetEventOnCompletion(1, event).unwrap();
                let status = WaitForSingleObject(event, 5000);
                CloseHandle(event).unwrap();
                assert_eq!(status, WAIT_OBJECT_0);
                let mut data = std::ptr::null_mut();
                readback.Map(0, None, Some(&mut data)).unwrap();
                for (i, expected) in expected.iter().enumerate() {
                    assert_eq!(std::slice::from_raw_parts(data.cast::<u8>().add(i * LEN), LEN), expected, "native={native}, shadow={i}");
                }
                readback.Unmap(0, None);
                own.memories().into_iter().for_each(give_back);
            }
            assert!(host.device.GetDeviceRemovedReason().is_ok());
        }
    }

    #[test]
    fn native_scatter_matches_direct_dispatches() {
        use windows::Win32::Foundation::{CloseHandle, WAIT_OBJECT_0};
        use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};

        let host = host().expect("Direct3D 12 device");
        let pass = pass(host).unwrap();
        let signature = scatter_signature(&host.device, &pass.root).unwrap();
        let (upload, data) = host.upload_buffer(4096).unwrap();
        let outputs: Vec<_> = (0..4).map(|_| host.uav_buffer(64).unwrap()).collect();
        let readback = host.read_back_buffer(256).unwrap();
        let (allocator, list) = host.make_prelude().unwrap();
        let pairs = [[4u32, 12], [48, 17], [0, 21], [56, 27]];
        const RECORDS: u64 = 256;
        // SAFETY: live D3D12 buffers and disjoint offsets within the upload
        // allocation; all output resources remain alive through the fence.
        unsafe {
            data.write_bytes(0xa5, 64);
            data.add(64).cast::<[[u32; 2]; 4]>().write(pairs);
            let records = data.add(RECORDS as usize).cast::<ScatterDispatch>();
            records.write(ScatterDispatch::new(64, 2, outputs[2].GetGPUVirtualAddress()));
            records.add(1).write(ScatterDispatch::new(80, 2, outputs[3].GetGPUVirtualAddress()));
            list.Reset(&allocator, None).unwrap();
            for output in &outputs {
                list.CopyBufferRegion(output, 0, &upload, 0, 64);
            }
            let to_write = outputs.iter().map(|output| transition(output, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_RESOURCE_STATE_UNORDERED_ACCESS)).collect::<Vec<_>>();
            list.ResourceBarrier(&to_write);
            list.SetComputeRootSignature(&pass.root);
            list.SetPipelineState(&pass.pso);
            list.SetComputeRootShaderResourceView(1, upload.GetGPUVirtualAddress());
            for (i, output) in outputs[..2].iter().enumerate() {
                let constants = [64 + 16 * i as u32, 2];
                list.SetComputeRoot32BitConstants(0, 2, constants.as_ptr().cast(), 0);
                list.SetComputeRootUnorderedAccessView(2, output.GetGPUVirtualAddress());
                list.Dispatch(1, 1, 1);
            }
            list.ExecuteIndirect(&signature, 2, &upload, RECORDS, None::<&ID3D12Resource>, 0);
            let to_read = outputs.iter().map(|output| transition(output, D3D12_RESOURCE_STATE_UNORDERED_ACCESS, D3D12_RESOURCE_STATE_COPY_SOURCE)).collect::<Vec<_>>();
            list.ResourceBarrier(&to_read);
            for (i, output) in outputs.iter().enumerate() {
                list.CopyBufferRegion(&readback, i as u64 * 64, output, 0, 64);
            }
            list.Close().unwrap();
            let fence: ID3D12Fence = host.device.CreateFence(0, D3D12_FENCE_FLAG_NONE).unwrap();
            let event = CreateEventW(None, false, false, None).unwrap();
            host.queue.ExecuteCommandLists(&[Some(list.cast::<ID3D12CommandList>().unwrap())]);
            host.queue.Signal(&fence, 1).unwrap();
            fence.SetEventOnCompletion(1, event).unwrap();
            let status = WaitForSingleObject(event, 5000);
            CloseHandle(event).unwrap();
            assert_eq!(status, WAIT_OBJECT_0);
            let mut pointer = std::ptr::null_mut();
            readback.Map(0, None, Some(&mut pointer)).unwrap();
            let read = pointer.cast::<[u32; 16]>();
            let mut expected = [[0xa5a5a5a5u32; 16]; 2];
            for (i, [at, value]) in pairs.into_iter().enumerate() {
                expected[i / 2][at as usize / 4] = value;
            }
            assert_eq!([read.read(), read.add(1).read()], expected);
            assert_eq!([read.add(2).read(), read.add(3).read()], expected);
            readback.Unmap(0, None);
            assert!(host.device.GetDeviceRemovedReason().is_ok());
        }
    }

    #[test]
    #[ignore = "D3D12 CPU command recording benchmark"]
    fn bench_native_scatter_recording() {
        const COUNT: u32 = 128;
        const SAMPLES: usize = 10;
        const REPEATS: usize = 100;
        const RECORDS: u64 = 4096;
        let host = host().expect("Direct3D 12 device");
        let pass = pass(host).unwrap();
        let signature = scatter_signature(&host.device, &pass.root).unwrap();
        let (upload, data) = host.upload_buffer(RECORDS + u64::from(COUNT) * ScatterDispatch::STRIDE).unwrap();
        let output = host.uav_buffer(u64::from(COUNT) * 16).unwrap();
        let (allocator, list) = host.make_prelude().unwrap();
        let mut samples: [Vec<f64>; 2] = Default::default();
        // SAFETY: the lists are recorded and discarded, so the allocator
        // can be reset as soon as each list closes. All bindings are live.
        unsafe {
            let gpu = output.GetGPUVirtualAddress();
            let records = data.add(RECORDS as usize).cast::<ScatterDispatch>();
            for sample in 0..SAMPLES {
                for batched in [sample % 2 != 0, sample % 2 == 0] {
                    let mut elapsed = std::time::Duration::ZERO;
                    for _ in 0..REPEATS {
                        allocator.Reset().unwrap();
                        list.Reset(&allocator, Some(&pass.pso)).unwrap();
                        list.SetComputeRootSignature(&pass.root);
                        list.SetComputeRootShaderResourceView(1, upload.GetGPUVirtualAddress());
                        let began = std::time::Instant::now();
                        if batched {
                            for i in 0..COUNT {
                                records.add(i as usize).write(ScatterDispatch::new(i * 8, 1, gpu + u64::from(i) * 16));
                            }
                            list.ExecuteIndirect(&signature, COUNT, &upload, RECORDS, None::<&ID3D12Resource>, 0);
                        } else {
                            for i in 0..COUNT {
                                let constants = [i * 8, 1u32];
                                list.SetComputeRootUnorderedAccessView(2, gpu + u64::from(i) * 16);
                                list.SetComputeRoot32BitConstants(0, 2, constants.as_ptr().cast(), 0);
                                list.Dispatch(1, 1, 1);
                            }
                        }
                        list.Close().unwrap();
                        elapsed += began.elapsed();
                    }
                    samples[usize::from(batched)].push(elapsed.as_secs_f64() * 1e6 / REPEATS as f64);
                }
            }
            assert!(host.device.GetDeviceRemovedReason().is_ok());
        }
        let [direct, native] = samples.map(|mut sample| {
            sample.sort_by(f64::total_cmp);
            (sample[SAMPLES / 2 - 1] + sample[SAMPLES / 2]) / 2.0
        });
        println!("{COUNT} dispatches: {direct:.2} us direct, {native:.2} us native, including argument writes and list close");
    }

    #[test]
    fn stream_copy_handles_unaligned_dst_src_and_tails() {
        let sizes = [0usize, 1, 31, 32, 127, 4096, 4096 + 17, 16384 + 131];
        let max_len = *sizes.iter().max().unwrap();
        let src_buf: Vec<u8> = (0..(max_len + 64)).map(|i| ((i * 131 + 17) & 0xff) as u8).collect();
        for src_mis in [0usize, 1, 15, 16, 31] {
            for dst_mis in [0usize, 1, 16, 31] {
                for &len in &sizes {
                    let guard = 64usize;
                    let mut dst_buf = vec![0xA5u8; len + guard * 2 + 64];
                    let base = dst_buf.as_ptr() as usize;
                    let aligned_off = (32 - (base & 31)) & 31;
                    let dst_start = aligned_off + guard + dst_mis;
                    // SAFETY: disjoint non-overlapping slices within `src_buf` and `dst_buf`.
                    let used_stream = unsafe {
                        copy_upload(
                            src_buf.as_ptr().add(src_mis),
                            dst_buf.as_mut_ptr().add(dst_start),
                            len,
                            true,
                        )
                    };
                    if used_stream {
                        stream_fence();
                    }
                    assert_eq!(
                        &dst_buf[dst_start..dst_start + len],
                        &src_buf[src_mis..src_mis + len],
                        "mismatch for src_mis={src_mis} dst_mis={dst_mis} len={len}"
                    );
                    assert!(
                        dst_buf[..dst_start].iter().all(|&b| b == 0xA5),
                        "prefix clobbered for dst_mis={dst_mis} len={len}"
                    );
                    assert!(
                        dst_buf[dst_start + len..].iter().all(|&b| b == 0xA5),
                        "suffix clobbered for dst_mis={dst_mis} len={len}"
                    );
                }
            }
        }
    }

    #[test]
    fn pack_copy_tasks_splits_large_and_groups_small() {
        let moves = vec![
            (0x1000, 0x2000, 4096),
            (0x3000, 0x4000, 8192),
            (0x10_0000, 0x20_0000, COPY_TASK_BYTES * 2 + 5000),
            (0x90_0000, 0xa0_0000, 1024),
        ];
        let (pieces, tasks) = pack_copy_tasks(&moves, COPY_TASK_BYTES);
        assert!(tasks.len() >= 3);
        let mut covered = 0usize;
        let mut reconstructed = Vec::new();
        for &(lo, hi) in &tasks {
            assert!(lo < hi);
            assert_eq!(lo, covered);
            covered = hi;
            for &p in &pieces[lo..hi] {
                reconstructed.push(p);
            }
        }
        assert_eq!(covered, pieces.len());
        let expected_bytes: usize = moves.iter().map(|m| m.2).sum();
        let actual_bytes: usize = reconstructed.iter().map(|m| m.2).sum();
        assert_eq!(actual_bytes, expected_bytes);
        // Verify contiguous reconstruction of the large split move
        assert_eq!(reconstructed[2], (0x10_0000, 0x20_0000, COPY_TASK_BYTES));
        assert_eq!(reconstructed[3], (0x10_0000 + COPY_TASK_BYTES, 0x20_0000 + COPY_TASK_BYTES, COPY_TASK_BYTES));
        assert_eq!(reconstructed[4], (0x10_0000 + COPY_TASK_BYTES * 2, 0x20_0000 + COPY_TASK_BYTES * 2, 5000));
    }
}
