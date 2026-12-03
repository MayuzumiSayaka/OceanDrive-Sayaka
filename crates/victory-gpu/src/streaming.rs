//! Read completion feeds the bounded placed-texture pass and warms first-use
//! buffer backing. Title-memory watches and normal submission ordering still
//! decide which bytes are valid to use.

mod geometry;
mod geometry_package;
pub use geometry::{GeometryArchiveRead, GeometryBinding, install_geometry_capture, stream_geometry_source};
pub(crate) use geometry::observe_geometry;
pub(crate) use geometry_package::trim_geometry_backings;
pub use geometry_package::{
    GeometryBacking, PackedGeometrySource, RawGeometryArchive, geometry_package_activity, geometry_request_available,
    packed_geometry_source, prepare_converted_geometry, verify_geometry_package_indexes,
};

use std::collections::{BTreeMap, VecDeque};
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::{Duration, Instant};

const MOST: usize = 1024;
const MAX_AGE: Duration = Duration::from_secs(3);
const BUFFER_BUDGET: usize = 16 << 20;
pub(crate) const MAX_BUFFER_BYTES: u64 = 2 << 20;
const RESERVED_BUDGET: usize = 64 << 20;
static RESERVED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
static NATIVE_PREFILLED: AtomicU64 = AtomicU64::new(0);
static NATIVE_ADOPTED: AtomicU64 = AtomicU64::new(0);
static NATIVE_PREFILLED_AFTER_CREATION: AtomicU64 = AtomicU64::new(0);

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

#[derive(Clone, Copy)]
pub(crate) enum Match {
    Single(Arrival),
    Split { first_queued: Instant, last_ready: Instant },
}

/// One completed upload may become visible through several descriptor slots.
/// Only the first successful publication contributes a latency sample.
pub(crate) struct Visibility {
    source: Match,
    published: std::sync::atomic::AtomicBool,
}

impl Visibility {
    pub(crate) fn new(source: Match) -> Self {
        Self { source, published: std::sync::atomic::AtomicBool::new(false) }
    }

    pub(crate) fn publish(&self, landed: Instant) {
        if self.published.swap(true, Relaxed) { return; }
        let (ready, stats) = match self.source {
            Match::Single(a) => (a.ready, &VISIBLE_SINGLE),
            Match::Split { last_ready, .. } => (last_ready, &VISIBLE_SPLIT),
        };
        let now = Instant::now();
        stats[0].fetch_add(1, Relaxed);
        stats[1].fetch_add(now.saturating_duration_since(ready).as_micros() as u64, Relaxed);
        stats[2].fetch_add(now.saturating_duration_since(landed).as_micros() as u64, Relaxed);
    }
}

#[derive(Default)]
struct Ready {
    textures: TextureHistory,
    coverage: ReadySpans,
    buffers: VecDeque<BufferWork>,
    recent: BTreeMap<u64, Arrival>,
}

enum BufferWork {
    Arrival(Arrival, Arrival),
    Registration { key: (u64, usize), generation: u64, ready: Instant },
    TextureCreated { resource: usize, serial: u64, start: u64, end: u64, ready: Instant },
}

impl Ready {
    fn queue_buffer(&mut self, work: BufferWork) {
        if self.buffers.len() == MOST {
            self.buffers.pop_front();
            DROPPED.fetch_add(1, Relaxed);
        }
        self.buffers.push_back(work);
    }
}

/// Recent completed ranges, assembled at their producer across separate
/// requests/frames. The oldest constituent controls expiry, so adjoining writes
/// cannot perpetually renew unrelated old coverage. These are priority hints;
/// resource coherency and GPU dependencies still belong to their normal owners.
#[derive(Default)]
struct ReadySpans {
    spans: BTreeMap<u64, (u64, Instant)>,
    ages: BTreeMap<(Instant, u64), ()>,
}

impl ReadySpans {
    fn remove(&mut self, start: u64) -> (u64, Instant) {
        let span = self.spans.remove(&start).unwrap();
        self.ages.remove(&(span.1, start));
        span
    }

    fn publish(&mut self, arrival: Arrival) -> (Arrival, usize, usize) {
        let mut expired = 0;
        while let Some((&(oldest, start), _)) = self.ages.first_key_value() {
            if arrival.ready.saturating_duration_since(oldest) < MAX_AGE { break; }
            self.remove(start);
            expired += 1;
        }
        let (mut start, mut end, mut oldest) = (arrival.start, arrival.end, arrival.ready);
        let previous = self.spans.range(..=start).next_back()
            .filter(|(_, (end, _))| *end >= start).map(|(&start, _)| start);
        if let Some(before) = previous {
            let (limit, age) = self.remove(before);
            start = before;
            end = end.max(limit);
            oldest = oldest.min(age);
        }
        while let Some((&next, _)) = self.spans.range(start..=end).next() {
            let (limit, age) = self.remove(next);
            end = end.max(limit);
            oldest = oldest.min(age);
        }
        let evicted = if self.spans.len() == MOST {
            let (&(_, first), _) = self.ages.first_key_value().unwrap();
            self.remove(first);
            1
        } else { 0 };
        self.spans.insert(start, (end, oldest));
        self.ages.insert((oldest, start), ());
        (Arrival { start, end, ..arrival }, expired, evicted)
    }
}

/// Stream-ready hints are broadcast to descriptor heaps. A heap advancing its
/// own cursor must not consume another heap's opportunity to promote uploads.
#[derive(Default)]
struct TextureHistory {
    entries: VecDeque<(u64, Arrival)>,
    sequence: u64,
}

impl TextureHistory {
    fn push(&mut self, arrival: Arrival) -> bool {
        self.sequence += 1;
        let replaced = self.entries.len() == MOST;
        if replaced { self.entries.pop_front(); }
        self.entries.push_back((self.sequence, arrival));
        replaced
    }

    fn since(&self, seen: u64, now: Instant) -> (u64, VecDeque<Arrival>, u64) {
        if seen == self.sequence { return (seen, VecDeque::new(), 0); }
        let missed = self.entries.front().map_or(0, |&(first, _)| first.saturating_sub(seen + 1));
        let first = self.entries.partition_point(|&(sequence, _)| sequence <= seen);
        let arrivals = self.entries.range(first..).map(|&(_, arrival)| arrival)
            .filter(|arrival| now.saturating_duration_since(arrival.ready) < MAX_AGE).collect();
        (self.sequence, arrivals, if seen == 0 { 0 } else { missed })
    }
}

static READY: (Mutex<Option<Ready>>, Condvar) = (Mutex::new(None), Condvar::new());
static DROPPED: AtomicU64 = AtomicU64::new(0);
static PRIORITY: AtomicU64 = AtomicU64::new(0);
static WARMED: AtomicU64 = AtomicU64::new(0);
static WARMED_AFTER_REGISTRATION: AtomicU64 = AtomicU64::new(0);
static TEXTURES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
static MESHES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];
static MESH_DRAW_TOTAL: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static FENCES: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
static SPLIT_TEXTURES: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static SPLIT_FENCES: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
static SPLIT_MESHES: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static VISIBLE_SINGLE: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
static VISIBLE_SPLIT: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
static TEXTURE_HINT_MISSES: AtomicU64 = AtomicU64::new(0);
static COVERAGE: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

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
    let (hint, expired, evicted) = work.coverage.publish(arrival);
    COVERAGE[0].fetch_add(u64::from(hint.start != arrival.start || hint.end != arrival.end), Relaxed);
    COVERAGE[1].fetch_add(expired as u64, Relaxed);
    COVERAGE[2].fetch_add(evicted as u64, Relaxed);
    if !stream_uploads_on() { return; }
    if work.textures.push(hint) { DROPPED.fetch_add(1, Relaxed); }
    work.queue_buffer(BufferWork::Arrival(arrival, hint));
    drop(guard);
    wake_buffer_worker();
}

/// An already-completed request acquired an alias after the write. Verify
/// the current section binding while the remap publisher holds its lease.
pub fn stream_mapped_bytes_ready(
    _mapping: &crate::watch::Reading, part: &crate::ConvertedSourcePart, timing: StreamRequestTiming,
) {
    if matches!(crate::inplace::cover(part.address, part.bytes), crate::inplace::Cover::Run(section, offset)
        if section == part.section && offset == part.section_offset)
    {
        stream_bytes_ready(part.address, part.bytes, timing);
    }
}

/// The title can create its buffer after storage completed. Queue the
/// registration itself when the existing readiness history covers it.
pub(crate) fn buffer_registered(key: (u64, usize), generation: u64, len: u64) {
    if !stream_uploads_on() || !(4096..=MAX_BUFFER_BYTES).contains(&len) { return; }
    let Ok(mut guard) = READY.0.try_lock() else { return };
    let Some(state) = guard.as_mut() else { return };
    let Some((_, &(end, ready))) = state.coverage.spans.range(..=key.0).next_back() else { return };
    if end < key.0 + len || ready.elapsed() >= MAX_AGE { return; }
    if state.buffers.len() == MOST {
        DROPPED.fetch_add(1, Relaxed);
        return;
    }
    state.queue_buffer(BufferWork::Registration { key, generation, ready });
    drop(guard);
    wake_buffer_worker();
}

/// A storage completion can precede creation of the permanent placed texture.
/// Reuse its recent coverage and the same capped staging worker in that case.
pub(crate) fn placed_texture_created(resource: usize, serial: u64, start: u64) {
    if !crate::texture::stream_prepare_enabled() { return; }
    let Ok(mut guard) = READY.0.try_lock() else { return };
    let Some(state) = guard.as_mut() else { return };
    let Some((_, &(end, ready))) = state.coverage.spans.range(..=start).next_back() else { return };
    if start >= end || ready.elapsed() >= MAX_AGE { return; }
    if state.buffers.len() == MOST {
        DROPPED.fetch_add(1, Relaxed);
        return;
    }
    state.queue_buffer(BufferWork::TextureCreated { resource, serial, start, end, ready });
    drop(guard);
    wake_buffer_worker();
}

fn wake_buffer_worker() {
    static WORKER: OnceLock<()> = OnceLock::new();
    WORKER.get_or_init(|| {
        if let Err(error) = std::thread::Builder::new().name("stream-buffer-warm".into()).spawn(warm) {
            tracing::warn!(%error, "could not start streamed-buffer preparation");
        }
    });
    READY.1.notify_one();
}

pub(crate) fn take_textures(cursor: &AtomicU64) -> VecDeque<Arrival> {
    if !stream_uploads_on() {
        return VecDeque::new();
    }
    let ready = READY.0.lock().unwrap_or_else(|e| e.into_inner());
    let Some(ready) = ready.as_ref() else { return VecDeque::new() };
    let (sequence, arrivals, missed) = ready.textures.since(cursor.load(Relaxed), Instant::now());
    cursor.store(sequence, Relaxed);
    TEXTURE_HINT_MISSES.fetch_add(missed, Relaxed);
    arrivals
}

pub(crate) fn prioritized(slots: usize) {
    PRIORITY.fetch_add(slots as u64, Relaxed);
}

fn warm() {
    let mut window = Instant::now();
    let mut bytes = 0;
    loop {
        let work = {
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
        let ready = match &work {
            BufferWork::Arrival(arrival, _) => arrival.ready,
            BufferWork::Registration { ready, .. } | BufferWork::TextureCreated { ready, .. } => *ready,
        };
        if ready.elapsed() >= MAX_AGE || !crate::resource::room_lately() {
            continue;
        }
        let can_grow = crate::residency::allow_staging_growth(false);
        match work {
            BufferWork::Arrival(arrival, coverage) => {
                if can_grow && bytes < BUFFER_BUDGET {
                    let (spent, prepared) = crate::shadow::warm_streamed(arrival, coverage, BUFFER_BUDGET - bytes);
                    bytes += spent;
                    WARMED.fetch_add(prepared as u64, Relaxed);
                }
                if crate::residency::admit_texture_pass(false) {
                    let prefilled = crate::texture::prepare_streamed(arrival, coverage);
                    if prefilled != 0 { NATIVE_PREFILLED.fetch_add(prefilled, Relaxed); }
                }
            }
            BufferWork::Registration { key, generation, .. } if can_grow && bytes < BUFFER_BUDGET => {
                let (spent, prepared) = crate::shadow::warm_registered(key, generation, BUFFER_BUDGET - bytes);
                bytes += spent;
                WARMED.fetch_add(prepared as u64, Relaxed);
                WARMED_AFTER_REGISTRATION.fetch_add(prepared as u64, Relaxed);
            }
            BufferWork::Registration { .. } => {}
            BufferWork::TextureCreated { resource, serial, start, end, .. } => {
                if crate::residency::admit_texture_pass(false) {
                    let bytes = crate::texture::prepare_created(resource, serial, start, end);
                    NATIVE_PREFILLED.fetch_add(bytes, Relaxed);
                    NATIVE_PREFILLED_AFTER_CREATION.fetch_add(bytes, Relaxed);
                }
            }
        }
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

pub(crate) fn native_adopted(bytes: u64) {
    if bytes != 0 { NATIVE_ADOPTED.fetch_add(bytes, Relaxed); }
}

pub(crate) fn matching(at: u64, len: u64) -> Option<Match> {
    if !stream_timing_on() || len == 0 {
        return None;
    }
    let end = at.checked_add(len)?;
    let guard = READY.0.try_lock().ok()?;
    let ready = guard.as_ref()?;
    if let Some(&arrival) = ready.recent.range(..=at).rev().take(8).map(|(_, a)| a)
        .find(|a| a.end >= end && a.ready.elapsed() < MAX_AGE)
    {
        return Some(Match::Single(arrival));
    }
    let (&start, &(known_end, oldest)) = ready.coverage.spans.range(..=at).next_back()?;
    if known_end < end || oldest.elapsed() >= MAX_AGE { return None; }
    // Coverage can merge writes that completed in different requests. Count
    // only the recent component reads that prove this specific range, and
    // bound the extra analysis so it cannot stall the storage producer.
    let now = Instant::now();
    let (mut upto, mut first, mut last) = (at, now, None::<Instant>);
    for (_, arrival) in ready.recent.range(start..end).take(32) {
        if arrival.end <= upto || now.saturating_duration_since(arrival.ready) >= MAX_AGE { continue; }
        if arrival.start > upto { return None; }
        if arrival.start <= at && arrival.end >= end { return Some(Match::Single(*arrival)); }
        upto = arrival.end;
        first = first.min(arrival.timing.queued);
        let latest = last.map_or(arrival.ready, |last| last.max(arrival.ready));
        last = Some(latest);
        if upto >= end { return Some(Match::Split { first_queued: first, last_ready: latest }); }
    }
    None
}

pub(crate) fn texture_queued(arrival: Match, at: Instant) {
    match arrival {
        Match::Single(a) => record(&TEXTURES, a, at),
        Match::Split { last_ready, .. } => record_split(&SPLIT_TEXTURES, last_ready, at),
    }
}

pub(crate) fn texture_uploaded(arrival: Match, began: Instant) {
    let (fences, queued) = match arrival {
        Match::Single(a) => (&FENCES, a.timing.queued),
        Match::Split { first_queued, .. } => (&SPLIT_FENCES, first_queued),
    };
    fences[0].fetch_add(1, Relaxed);
    fences[1].fetch_add(began.elapsed().as_micros() as u64, Relaxed);
    fences[2].fetch_add(queued.elapsed().as_micros() as u64, Relaxed);
}

pub(crate) fn mesh_recorded(arrival: Match, now: Instant) {
    match arrival {
        Match::Single(a) => {
            record(&MESHES, a, now);
            MESH_DRAW_TOTAL[0].fetch_add(now.saturating_duration_since(a.timing.queued).as_micros() as u64, Relaxed);
        }
        Match::Split { first_queued, last_ready } => {
            record_split(&SPLIT_MESHES, last_ready, now);
            MESH_DRAW_TOTAL[1].fetch_add(now.saturating_duration_since(first_queued).as_micros() as u64, Relaxed);
        }
    }
}

fn record_split(stats: &[AtomicU64; 2], ready: Instant, at: Instant) {
    stats[0].fetch_add(1, Relaxed);
    stats[1].fetch_add(at.saturating_duration_since(ready).as_micros() as u64, Relaxed);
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
    let [split_textures, split_handoff] = SPLIT_TEXTURES.each_ref().map(|v| v.swap(0, Relaxed));
    let [split_landed, split_fence, split_total] = SPLIT_FENCES.each_ref().map(|v| v.swap(0, Relaxed));
    let [split_meshes, split_bind] = SPLIT_MESHES.each_ref().map(|v| v.swap(0, Relaxed));
    let [mesh_total, split_mesh_total] = MESH_DRAW_TOTAL.each_ref().map(|v| v.swap(0, Relaxed));
    let [visible, ready_to_visible, fence_to_visible] = VISIBLE_SINGLE.each_ref().map(|v| v.swap(0, Relaxed));
    let [split_visible, split_ready_to_visible, split_fence_to_visible] = VISIBLE_SPLIT.each_ref().map(|v| v.swap(0, Relaxed));
    let slots = PRIORITY.swap(0, Relaxed);
    let warmed = WARMED.swap(0, Relaxed);
    let after_registration = WARMED_AFTER_REGISTRATION.swap(0, Relaxed);
    if after_registration != 0 {
        tracing::info!(bytes = after_registration, "streaming: buffer bytes prepared after late registration");
    }
    let drops = DROPPED.swap(0, Relaxed);
    let missed = TEXTURE_HINT_MISSES.swap(0, Relaxed);
    let prefilled = NATIVE_PREFILLED.swap(0, Relaxed);
    let prefilled_after_creation = NATIVE_PREFILLED_AFTER_CREATION.swap(0, Relaxed);
    let adopted = NATIVE_ADOPTED.swap(0, Relaxed);
    let prefill_no_slice = crate::pool::prefill_staging_no_slice();
    let [assembled, expired, evicted] = COVERAGE.each_ref().map(|v| v.swap(0, Relaxed));
    if textures + meshes + slots + warmed + drops + landed + missed + assembled + expired + evicted + prefilled + adopted
        + split_textures + split_landed + split_meshes + visible + split_visible + prefill_no_slice == 0
    {
        return;
    }
    let avg = |us: u64, n: u64| us as f64 / n.max(1) as f64 / 1000.0;
    tracing::info!(
        slots, replaced_history_or_buffer_hints = drops, missed_texture_hints = missed,
        assembled_texture_hints = assembled, expired_ready_spans = expired, evicted_ready_spans = evicted,
        warmed_mib = warmed as f64 / 1048576.0,
        native_prefilled_bytes = prefilled,
        native_prefilled_after_creation_bytes = prefilled_after_creation,
        native_adopted_bytes = adopted,
        native_prefill_no_slice = prefill_no_slice,
        matched_textures = textures, matched_mesh_draws = meshes,
        texture_request_queue_ms = avg(queue, textures),
        texture_read_ms = avg(read, textures),
        texture_decode_ms = avg(decode, textures),
        texture_ready_to_upload_queue_ms = avg(handoff, textures),
        texture_fence_matched = landed,
        texture_upload_queue_to_fence_ms = avg(fence, landed),
        texture_request_to_fence_ms = avg(total, landed),
        mesh_request_queue_ms = avg(mq, meshes),
        mesh_read_ms = avg(mr, meshes),
        mesh_decode_ms = avg(md, meshes),
        mesh_ready_to_recorded_draw_ms = avg(bind, meshes),
        mesh_request_to_recorded_draw_ms = avg(mesh_total, meshes),
        texture_split_matched = split_textures,
        texture_split_last_ready_to_upload_queue_ms = avg(split_handoff, split_textures),
        texture_split_fence_matched = split_landed,
        texture_split_queue_to_fence_ms = avg(split_fence, split_landed),
        texture_split_first_request_to_fence_ms = avg(split_total, split_landed),
        texture_visible = visible,
        texture_ready_to_descriptor_ms = avg(ready_to_visible, visible),
        texture_fence_to_descriptor_ms = avg(fence_to_visible, visible),
        texture_split_visible = split_visible,
        texture_split_last_ready_to_descriptor_ms = avg(split_ready_to_visible, split_visible),
        texture_split_fence_to_descriptor_ms = avg(split_fence_to_visible, split_visible),
        mesh_split_draw_matched = split_meshes,
        mesh_split_last_ready_to_recorded_draw_ms = avg(split_bind, split_meshes),
        mesh_split_first_request_to_recorded_draw_ms = avg(split_mesh_total, split_meshes),
        "streamed assets since the last frame log"
    );
}

#[cfg(test)]
mod tests {
    use super::*;

    fn arrival(start: u64, ready: Instant) -> Arrival {
        Arrival { start, end: start + 16, ready, timing: StreamRequestTiming {
            queued: ready, started: ready, read: Duration::ZERO, decode: Duration::ZERO,
        } }
    }

    #[test]
    fn ready_texture_hints_reach_every_heap_once_per_cursor() {
        let now = Instant::now();
        let mut history = TextureHistory::default();
        history.push(arrival(4096, now));
        history.push(arrival(8192, now));
        let (one, first, missed) = history.since(0, now);
        let (two, second, _) = history.since(0, now);
        assert_eq!(first.iter().map(|a| a.start).collect::<Vec<_>>(), [4096, 8192]);
        assert_eq!(second.iter().map(|a| a.start).collect::<Vec<_>>(), [4096, 8192]);
        assert_eq!(missed, 0);
        assert!(history.since(one, now).1.is_empty());
        history.push(arrival(12288, now));
        assert_eq!(history.since(one, now).1.front().unwrap().start, 12288);
        assert_eq!(history.since(two, now).1.front().unwrap().start, 12288);
        assert_eq!(history.entries.len(), 3, "one heap never drains another's history");
    }

    #[test]
    fn stalled_heap_observes_bounded_rollover_and_advances_past_expired_hints() {
        let now = Instant::now();
        let mut history = TextureHistory::default();
        history.push(arrival(0, now));
        let (seen, _, _) = history.since(0, now);
        for i in 0..MOST + 3 { history.push(arrival((i as u64 + 1) * 4096, now)); }
        let (current, arrivals, missed) = history.since(seen, now);
        assert_eq!(history.entries.len(), MOST);
        assert_eq!(arrivals.len(), MOST);
        assert_eq!(missed, 3);
        let (expired, arrivals, _) = history.since(seen, now + MAX_AGE);
        assert!(arrivals.is_empty());
        assert_eq!(expired, current);
        assert!(history.since(expired, now + MAX_AGE).1.is_empty());
        history.push(arrival(0x1000000, now + MAX_AGE));
        let (_, fresh, missed) = history.since(expired, now + MAX_AGE);
        assert_eq!(fresh.len(), 1);
        assert_eq!(missed, 0);
    }

    #[test]
    fn separate_frame_chunks_bridge_only_after_the_gap_finishes() {
        let now = Instant::now();
        let mut coverage = ReadySpans::default();
        let mut history = TextureHistory::default();
        let (first, _, _) = coverage.publish(arrival(0, now));
        history.push(first);
        let (cursor, _, _) = history.since(0, now);
        let (last, _, _) = coverage.publish(arrival(32, now + Duration::from_millis(16)));
        assert_eq!((last.start, last.end), (32, 48), "a missing chunk cannot be covered");
        history.push(last);
        let (bridge, _, _) = coverage.publish(arrival(16, now + Duration::from_millis(32)));
        assert_eq!((bridge.start, bridge.end), (0, 48));
        history.push(bridge);
        let (_, hints, _) = history.since(cursor, now + Duration::from_millis(32));
        assert!(hints.iter().any(|hint| hint.start == 0 && hint.end == 48),
            "a heap that already consumed the first chunk must see the completed range");
    }

    #[test]
    fn assembled_coverage_matches_an_independent_byte_union() {
        let now = Instant::now();
        let mut coverage = ReadySpans::default();
        let mut present = [false; 128];
        let mut seed = 0x7f4a7c15u32;
        for _ in 0..400 {
            seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
            let from = seed as usize % present.len();
            let count = (1 + (seed >> 16) as usize % 12).min(present.len() - from);
            let to = from + count;
            present[from..to].fill(true);
            let mut expected_from = from;
            while expected_from > 0 && present[expected_from - 1] { expected_from -= 1; }
            let mut expected_to = to;
            while expected_to < present.len() && present[expected_to] { expected_to += 1; }
            let input = Arrival { start: from as u64, end: to as u64, ..arrival(0, now) };
            let (hint, expired, evicted) = coverage.publish(input);
            assert_eq!((hint.start, hint.end), (expected_from as u64, expected_to as u64));
            assert_eq!((expired, evicted), (0, 0));
            assert_eq!(coverage.spans.len(), coverage.ages.len());
        }
    }

    #[test]
    fn adjacent_writes_do_not_renew_old_coverage_forever() {
        let now = Instant::now();
        let mut coverage = ReadySpans::default();
        coverage.publish(arrival(0, now));
        let (joined, _, _) = coverage.publish(arrival(16, now + Duration::from_secs(2)));
        assert_eq!((joined.start, joined.end), (0, 32));
        assert_eq!(coverage.spans[&0].1, now);
        let (new, expired, _) = coverage.publish(arrival(32, now + MAX_AGE));
        assert_eq!((new.start, new.end), (32, 48));
        assert_eq!(expired, 1);
    }

    #[test]
    fn disconnected_coverage_keeps_a_bounded_age_index() {
        let now = Instant::now();
        let mut coverage = ReadySpans::default();
        let mut evicted = 0;
        for i in 0..MOST + 5 {
            evicted += coverage.publish(arrival(i as u64 * 32, now)).2;
            assert!(coverage.spans.len() <= MOST);
            assert_eq!(coverage.spans.len(), coverage.ages.len());
        }
        assert_eq!(evicted, 5);
        for (&start, &(_, age)) in &coverage.spans { assert!(coverage.ages.contains_key(&(age, start))); }
    }
}
