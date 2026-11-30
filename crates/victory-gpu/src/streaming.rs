//! Read completion feeds the bounded placed-texture pass and warms first-use
//! buffer backing. Title-memory watches and normal submission ordering still
//! decide which bytes are valid to use.

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

const MOST: usize = 1024;
const MAX_AGE: Duration = Duration::from_secs(3);
const BUFFER_BUDGET: usize = 16 << 20;
const RESERVED_BUDGET: usize = 64 << 20;
static RESERVED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

#[derive(Clone, Copy)]
pub struct StreamRequestTiming {
    pub queued: Instant,
    pub started: Instant,
    pub read: Duration,
    pub decode: Duration,
}

#[derive(Clone, Copy)]
pub(crate) struct Arrival {
    pub start: u64,
    pub end: u64,
    timing: StreamRequestTiming,
    ready: Instant,
}

#[derive(Default)]
struct Ready {
    textures: VecDeque<Arrival>,
    buffers: VecDeque<Arrival>,
    recent: BTreeMap<u64, Arrival>,
}

static READY: (Mutex<Option<Ready>>, Condvar) = (Mutex::new(None), Condvar::new());
static DROPPED: AtomicU64 = AtomicU64::new(0);
static PRIORITY: AtomicU64 = AtomicU64::new(0);
static WARMED: AtomicU64 = AtomicU64::new(0);
static TEXTURES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
static MESHES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
static FENCES: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

pub fn stream_uploads_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_STREAM_UPLOADS"))
}

pub fn stream_timing_on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| stream_uploads_on() || crate::switch::on("VICTORY_STREAM_TIMING"))
}

/// Call only after a successful write and the corresponding coherency
/// notification. Ranges are byte-exact, including sub-page requests.
pub fn stream_bytes_ready(at: usize, len: usize, timing: StreamRequestTiming) {
    if !stream_timing_on() || len == 0 {
        return;
    }
    let Some(end) = at.checked_add(len) else { return };
    let ready = Instant::now();
    let arrival = Arrival { start: at as u64, end: end as u64, timing, ready };
    let mut guard = READY.0.lock().unwrap_or_else(|e| e.into_inner());
    let work = guard.get_or_insert_with(Ready::default);
    if work.recent.len() >= MOST {
        work.recent.retain(|_, old| ready.saturating_duration_since(old.ready) < MAX_AGE);
        if work.recent.len() >= MOST {
            work.recent.clear();
        }
    }
    work.recent.insert(arrival.start, arrival);
    if !stream_uploads_on() {
        return;
    }
    for queue in [&mut work.textures, &mut work.buffers] {
        if queue.len() == MOST {
            queue.pop_front();
            DROPPED.fetch_add(1, Relaxed);
        }
        queue.push_back(arrival);
    }
    drop(guard);
    static WORKER: OnceLock<()> = OnceLock::new();
    WORKER.get_or_init(|| {
        if let Err(error) = std::thread::Builder::new().name("stream-buffer-warm".into()).spawn(warm) {
            tracing::warn!(%error, "could not start streamed-buffer preparation");
        }
    });
    READY.1.notify_one();
}

pub(crate) fn take_textures() -> VecDeque<Arrival> {
    if !stream_uploads_on() {
        return VecDeque::new();
    }
    let mut ready = READY.0.lock().unwrap_or_else(|e| e.into_inner());
    let mut textures = ready.as_mut().map(|r| std::mem::take(&mut r.textures)).unwrap_or_default();
    textures.retain(|arrival| arrival.ready.elapsed() < MAX_AGE);
    textures
}

pub(crate) fn prioritized(slots: usize) {
    PRIORITY.fetch_add(slots as u64, Relaxed);
}

fn warm() {
    let mut window = Instant::now();
    let mut bytes = 0;
    loop {
        let arrival = {
            let mut ready = READY.0.lock().unwrap_or_else(|e| e.into_inner());
            loop {
                if let Some(arrival) = ready.as_mut().and_then(|r| r.buffers.pop_front()) {
                    break arrival;
                }
                ready = READY.1.wait(ready).unwrap_or_else(|e| e.into_inner());
            }
        };
        if window.elapsed() >= Duration::from_millis(250) {
            window = Instant::now();
            bytes = 0;
        }
        if arrival.ready.elapsed() >= MAX_AGE || bytes == BUFFER_BUDGET
            || !crate::residency::allow_staging_growth(false) || !crate::resource::room_lately()
        {
            continue;
        }
        let (spent, prepared) = crate::shadow::warm_streamed(arrival, BUFFER_BUDGET - bytes);
        bytes += spent;
        WARMED.fetch_add(prepared as u64, Relaxed);
    }
}

pub(crate) fn reserve_buffer(bytes: usize) -> bool {
    RESERVED.fetch_update(Relaxed, Relaxed, |used| {
        (bytes <= RESERVED_BUDGET - used).then_some(used + bytes)
    }).is_ok()
}

pub(crate) fn release_buffer(bytes: usize) {
    if bytes != 0 {
        RESERVED.fetch_sub(bytes, Relaxed);
    }
}

pub(crate) fn matching(at: u64, len: u64) -> Option<Arrival> {
    if !stream_timing_on() || len == 0 {
        return None;
    }
    let end = at.checked_add(len)?;
    let ready = READY.0.try_lock().ok()?;
    ready.as_ref()?.recent.range(..=at).rev().take(8).map(|(_, a)| a)
        .find(|a| a.end >= end && a.ready.elapsed() < MAX_AGE).copied()
}

pub(crate) fn texture_queued(arrival: Arrival, at: Instant) {
    record(&TEXTURES, arrival, at);
}

pub(crate) fn texture_uploaded(arrival: Arrival, began: Instant) {
    FENCES[0].fetch_add(1, Relaxed);
    FENCES[1].fetch_add(began.elapsed().as_micros() as u64, Relaxed);
    FENCES[2].fetch_add(arrival.timing.queued.elapsed().as_micros() as u64, Relaxed);
}

pub(crate) fn mesh_recorded(arrival: Arrival) {
    record(&MESHES, arrival, Instant::now());
}

fn record(stats: &[AtomicU64; 5], a: Arrival, at: Instant) {
    stats[0].fetch_add(1, Relaxed);
    for (sum, duration) in stats[1..].iter().zip([
        a.timing.started.saturating_duration_since(a.timing.queued),
        a.timing.read,
        a.timing.decode,
        at.saturating_duration_since(a.ready),
    ]) {
        sum.fetch_add(duration.as_micros() as u64, Relaxed);
    }
}

pub(crate) fn line() {
    if !stream_timing_on() {
        return;
    }
    let [textures, queue, read, decode, handoff] = TEXTURES.each_ref().map(|v| v.swap(0, Relaxed));
    let [meshes, mq, mr, md, bind] = MESHES.each_ref().map(|v| v.swap(0, Relaxed));
    let [landed, fence, total] = FENCES.each_ref().map(|v| v.swap(0, Relaxed));
    let slots = PRIORITY.swap(0, Relaxed);
    let warmed = WARMED.swap(0, Relaxed);
    let drops = DROPPED.swap(0, Relaxed);
    if textures + meshes + slots + warmed + drops + landed == 0 {
        return;
    }
    let avg = |us: u64, n: u64| us as f64 / n.max(1) as f64 / 1000.0;
    tracing::info!(
        slots, dropped_hints = drops, warmed_mib = warmed as f64 / 1048576.0,
        matched_textures = textures, matched_mesh_bindings = meshes,
        texture_request_queue_ms = avg(queue, textures),
        texture_read_ms = avg(read, textures),
        texture_decode_ms = avg(decode, textures),
        texture_ready_to_upload_queue_ms = avg(handoff, textures),
        texture_upload_queue_to_fence_ms = avg(fence, landed),
        texture_request_to_fence_ms = avg(total, landed),
        mesh_request_queue_ms = avg(mq, meshes),
        mesh_read_ms = avg(mr, meshes),
        mesh_decode_ms = avg(md, meshes),
        mesh_ready_to_first_binding_ms = avg(bind, meshes),
        "streamed assets since the last frame log"
    );
}
