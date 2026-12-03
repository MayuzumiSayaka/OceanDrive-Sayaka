//! Local evidence for offline conversion of linear streamed mesh buffers.

use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::sync::{Mutex, OnceLock};
use std::time::Instant;
use victory_formats::pc_geometry::{MAX_BINDINGS, MAX_VIEW};

use crate::ConvertedSourcePart;

const MAX_SPANS: usize = 8192;
const HASH_BUDGET: usize = 256 << 20;
const MAX_PIECES_PER_OBSERVATION: usize = 32;

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct GeometryArchiveRead {
    pub file: u64,
    pub offset: u64,
    pub encoded: u32,
    pub intermediate: u32,
    pub decoded: u32,
    pub codec: u8,
}

#[derive(Clone, Copy, PartialEq, Eq, Hash)]
pub struct GeometryBinding {
    pub read: GeometryArchiveRead,
    pub offset: u32,
    pub bytes: u32,
    pub index: bool,
    /// Vertex stride or index DXGI format.
    pub layout: u32,
}

#[derive(Clone, Copy)]
struct Span {
    end: usize,
    read: GeometryArchiveRead,
    offset: usize,
    ready: Instant,
}

#[derive(Default)]
struct Capture {
    spans: BTreeMap<usize, Span>,
    ages: BTreeSet<(Instant, usize)>,
    bindings: HashSet<GeometryBinding>,
    bytes: usize,
}

impl Capture {
    fn remove_span(&mut self, base: usize) -> Span {
        let span = self.spans.remove(&base).unwrap();
        self.ages.remove(&(span.ready, base));
        span
    }

    fn insert_span(&mut self, base: usize, span: Span) {
        self.spans.insert(base, span);
        self.ages.insert((span.ready, base));
    }

    fn publish(&mut self, base: usize, end: usize, read: GeometryArchiveRead, offset: usize, ready: Instant) {
        if let Some((&start, old)) = self.spans.range(..base).next_back()
            && old.end > base
        {
            let old = self.remove_span(start);
            self.insert_span(start, Span { end: base, ..old });
            if old.end > end {
                self.insert_span(end, Span { offset: old.offset + end - start, ..old });
            }
        }
        while let Some((&start, _)) = self.spans.range(base..end).next() {
            let old = self.remove_span(start);
            if old.end > end {
                self.insert_span(end, Span { offset: old.offset + end - start, ..old });
            }
        }
        self.insert_span(base, Span { end, read, offset, ready });
        while let Some(&(written, oldest)) = self.ages.first() {
            if self.spans.len() <= MAX_SPANS && ready.saturating_duration_since(written) <= super::MAX_AGE { break; }
            self.remove_span(oldest);
        }
    }

    fn next_piece(&self, cursor: usize, origin: usize, end: usize, alignment: usize, now: Instant)
        -> Option<(usize, Option<(usize, Span, usize)>)>
    {
        let (&base, &first) = self.spans.range(..=cursor).next_back()
            .filter(|(_, span)| span.end > cursor)
            .or_else(|| self.spans.range(cursor..end).next())?;
        if now.saturating_duration_since(first.ready) > super::MAX_AGE {
            return Some((first.end.min(end), None));
        }
        let start = cursor.max(base);
        let limit = start.saturating_add(MAX_VIEW as usize).min(end);
        let mut extent = first.end;
        while extent < limit {
            let Some(next) = self.spans.get(&extent) else { break };
            if next.read != first.read || next.offset != first.offset + extent - base
                || now.saturating_duration_since(next.ready) > super::MAX_AGE
            {
                break;
            }
            extent = next.end;
        }
        let bound = extent.min(limit);
        let aligned_start = start.saturating_add((alignment - (start - origin) % alignment) % alignment);
        let aligned_end = bound - (bound - origin) % alignment;
        if aligned_end <= aligned_start { return Some((bound, None)); }
        let count = aligned_end - aligned_start;
        let source_offset = first.offset + aligned_start - base;
        let next = if extent > bound && bound < end { aligned_end } else { bound };
        Some((next, Some((aligned_start, Span { offset: source_offset, ..first }, count))))
    }
}

static RECORD: OnceLock<fn(GeometryBinding, &str)> = OnceLock::new();
static CAPTURE: Mutex<Option<Capture>> = Mutex::new(None);

pub fn install_geometry_capture(record: fn(GeometryBinding, &str)) {
    let _ = RECORD.set(record);
}

pub fn stream_geometry_source(read: GeometryArchiveRead, parts: &[ConvertedSourcePart]) {
    if parts.is_empty() { return; }
    let mut capture = CAPTURE.lock().unwrap_or_else(|error| error.into_inner());
    let ready = Instant::now();
    let state = capture.get_or_insert_with(Capture::default);
    for part in parts {
        if part.bytes == 0 { continue; }
        state.publish(part.address, part.address + part.bytes, read, part.source_offset, ready);
    }
}

pub(crate) fn observe_geometry(address: u64, bytes: u32, index: bool, layout: u32) {
    let Some(record) = RECORD.get() else { return };
    let bytes = bytes as usize;
    let alignment = match (index, layout) {
        (true, 42) => 4,
        (true, 57) => 2,
        (false, 1..=2048) => 1,
        _ => return,
    };
    if bytes == 0 || bytes % alignment != 0 { return; }
    let address = address as usize;
    let Some(end) = address.checked_add(bytes) else { return };
    let mut pending = [None; MAX_PIECES_PER_OBSERVATION];
    {
        let Ok(mut capture) = CAPTURE.try_lock() else { return };
        let Some(state) = capture.as_mut() else { return };
        let now = Instant::now();
        let mut cursor = address;
        let mut observation_bytes = 0;
        for slot in &mut pending {
            if cursor == end || state.bindings.len() >= MAX_BINDINGS { break; }
            let Some((next, piece)) = state.next_piece(cursor, address, end, alignment, now) else { break };
            cursor = next;
            let Some((start, span, count)) = piece else { continue };
            let Ok(offset) = u32::try_from(span.offset) else { continue };
            let count_u32 = count as u32;
            if offset.checked_add(count_u32).is_none_or(|end| end > span.read.decoded) { continue; }
            let binding = GeometryBinding { read: span.read, offset, bytes: count_u32, index, layout };
            if state.bindings.contains(&binding) { continue; }
            if state.bytes + count > HASH_BUDGET || observation_bytes + count > MAX_VIEW as usize { continue; }
            state.bindings.insert(binding);
            state.bytes += count;
            observation_bytes += count;
            *slot = Some((start, binding));
        }
    }
    for (start, binding) in pending.into_iter().flatten() {
        record_piece(*record, start, binding);
    }
}

fn record_piece(record: fn(GeometryBinding, &str), address: usize, binding: GeometryBinding) {
    // The archive span is a candidate. The converter must independently
    // match this observed digest before emitting a geometry payload.
    let bytes = binding.bytes as usize;
    let mut digest = blake3::Hasher::new();
    let mut scratch = [0; 4096];
    for offset in (0..bytes).step_by(scratch.len()) {
        let len = scratch.len().min(bytes - offset);
        if !crate::host::read_into((address + offset) as *const u8, &mut scratch[..len]) {
            // Keep the budget charge for work attempted and let the
            // same binding be observed after its view becomes readable.
            let mut capture = CAPTURE.lock().unwrap_or_else(|error| error.into_inner());
            let state = capture.as_mut().unwrap();
            state.bindings.remove(&binding);
            state.bytes -= bytes - offset - len;
            return;
        }
        digest.update(&scratch[..len]);
    }
    record(binding, digest.finalize().to_hex().as_str());
}
