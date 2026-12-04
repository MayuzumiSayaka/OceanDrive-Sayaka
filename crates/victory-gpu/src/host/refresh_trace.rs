//! Live trigger-file full CPU-submission trace recorder.
//!
//! Drop `C:\OceanCaptures\trace-submit` while in-game to capture 100 flushes
//! (~5-6 dense-city frames) of EVERY submission argument and output:
//! - `flush`: `Batch::flush_refreshes` items `(shadow_id, buf_start, buf_len, from, to, is_card, is_clean)` + elapsed µs
//! - `card_dirty`: `card_dirty` outputs `(shadow_id, range_count, total_bytes)` + elapsed µs
//! - `joinable`: `joinable` `(ahead_len, next_len, joined)` decisions
//! - `step`: `Step::Copy`, `Step::Fill`, `Step::GpuWrite`, `Step::Move`, `Step::Texture`, `Step::Plane` arguments
//!
//! Writes to `C:\OceanCaptures\submit-trace.jsonl`, then deletes the trigger file.
//! Zero overhead when idle (1 relaxed atomic + 1 stat every 64 flushes).

use std::io::Write;
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::sync::Mutex;

const TRIGGER_PATH: &str = r"C:\OceanCaptures\trace-submit";
const OUTPUT_PATH: &str = r"C:\OceanCaptures\submit-trace.jsonl";
const CAPTURE_MS: u64 = 30_000;

/// 0 = idle, 1 = recording
static STATE: AtomicU8 = AtomicU8::new(0);
static POLL_COUNT: AtomicU64 = AtomicU64::new(0);
static RECORDED: AtomicU64 = AtomicU64::new(0);
static START_MS: AtomicU64 = AtomicU64::new(0);

struct Recorder {
    file: std::io::BufWriter<std::fs::File>,
}

static RECORDER: Mutex<Option<Recorder>> = Mutex::new(None);

#[inline]
pub(super) fn is_recording() -> bool {
    STATE.load(Ordering::Relaxed) == 1
}

#[inline]
pub(super) fn active() -> bool {
    if STATE.load(Ordering::Relaxed) == 1 {
        return true;
    }
    let n = POLL_COUNT.fetch_add(1, Ordering::Relaxed);
    if (n & 63) != 0 {
        return false;
    }
    if std::path::Path::new(TRIGGER_PATH).exists() {
        let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
        if STATE.load(Ordering::Relaxed) == 0 {
            if let Ok(file) = std::fs::File::create(OUTPUT_PATH) {
                *guard = Some(Recorder {
                    file: std::io::BufWriter::new(file),
                });
                RECORDED.store(0, Ordering::Relaxed);
                START_MS.store(super::now_ms(), Ordering::Relaxed);
                STATE.store(1, Ordering::Release);
                tracing::info!("submit_trace: started recording for {}s to {OUTPUT_PATH}", CAPTURE_MS / 1000);
                return true;
            }
        }
    }
    false
}

pub(super) struct Snapshot {
    pub(super) flush_id: u64,
    pub(super) items: Vec<(u64, u64, u64, usize, usize, bool, bool)>,
}

pub(super) fn capture_before(
    refreshes: &[(std::sync::Arc<crate::shadow::Shadow>, usize, usize)],
) -> Option<Snapshot> {
    if !active() {
        return None;
    }
    if super::now_ms().saturating_sub(START_MS.load(Ordering::Relaxed)) >= CAPTURE_MS {
        finish();
        return None;
    }
    let flush_id = RECORDED.fetch_add(1, Ordering::Relaxed);
    let light = crate::watch::light();
    let mut items = Vec::with_capacity(refreshes.len());
    for (shadow, from, to) in refreshes {
        let (buf_start, buf_len) = shadow.span();
        let is_card = shadow.card_sides().is_some();
        let is_clean = light && shadow.nothing_new(*from, to.saturating_sub(*from));
        items.push((shadow.id(), buf_start, buf_len, *from, *to, is_card, is_clean));
    }
    Some(Snapshot { flush_id, items })
}

pub(super) fn record_after(snap: Snapshot, elapsed_us: u64) {
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = write!(
            rec.file,
            "{{\"kind\":\"flush\",\"id\":{},\"us\":{},\"n\":{},\"items\":[",
            snap.flush_id,
            elapsed_us,
            snap.items.len()
        );
        for (i, &(id, bs, bl, from, to, card, clean)) in snap.items.iter().enumerate() {
            if i != 0 {
                let _ = rec.file.write_all(b",");
            }
            let _ = write!(
                rec.file,
                "[{},{},{},{},{},{},{}]",
                id,
                bs,
                bl,
                from,
                to,
                u8::from(card),
                u8::from(clean)
            );
        }
        let _ = rec.file.write_all(b"]}\n");
    }
    drop(guard);
    if super::now_ms().saturating_sub(START_MS.load(Ordering::Relaxed)) >= CAPTURE_MS {
        finish();
    }
}

pub(super) fn record_card_dirty(
    sent_as: u64,
    elapsed_us: u64,
    dirty: &[(std::sync::Arc<crate::shadow::Shadow>, Vec<(usize, usize)>)],
) {
    if !is_recording() {
        return;
    }
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = write!(
            rec.file,
            "{{\"kind\":\"card_dirty\",\"sent_as\":{},\"us\":{},\"copies\":[",
            sent_as, elapsed_us
        );
        for (i, (shadow, ranges)) in dirty.iter().enumerate() {
            if i != 0 {
                let _ = rec.file.write_all(b",");
            }
            let bytes: usize = ranges.iter().map(|&(a, b)| b.saturating_sub(a)).sum();
            let _ = write!(rec.file, "[{},{},{}]", shadow.id(), ranges.len(), bytes);
        }
        let _ = rec.file.write_all(b"]}\n");
    }
}

pub(super) fn record_joinable(ahead: usize, next: usize, joined: bool) {
    if !is_recording() {
        return;
    }
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = writeln!(
            rec.file,
            "{{\"kind\":\"joinable\",\"ahead\":{},\"next\":{},\"joined\":{}}}",
            ahead,
            next,
            u8::from(joined)
        );
    }
}

pub(super) fn record_ask_once(ranges: &[(usize, usize)], elapsed_us: u64) {
    if !is_recording() {
        return;
    }
    let total_bytes: usize = ranges.iter().map(|&(a, b)| b.saturating_sub(a)).sum();
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = write!(
            rec.file,
            "{{\"kind\":\"ask_once\",\"us\":{},\"n\":{},\"bytes\":{},\"ranges\":[",
            elapsed_us,
            ranges.len(),
            total_bytes
        );
        for (i, &(a, b)) in ranges.iter().enumerate() {
            if i != 0 {
                let _ = rec.file.write_all(b",");
            }
            let _ = write!(rec.file, "[{},{}]", a, b);
        }
        let _ = rec.file.write_all(b"]}\n");
    }
}

pub(super) fn record_mapped_card(size: u64, written: bool, elapsed_us: u64) {
    if !is_recording() {
        return;
    }
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = writeln!(
            rec.file,
            "{{\"kind\":\"mapped_card\",\"size\":{},\"written\":{},\"us\":{}}}",
            size,
            u8::from(written),
            elapsed_us
        );
    }
}

pub(super) fn record_card_record(
    dirty_copies: usize,
    total_ranges: usize,
    total_bytes: u64,
    compared_ranges: usize,
    elapsed_us: u64,
) {
    if !is_recording() {
        return;
    }
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = writeln!(
            rec.file,
            "{{\"kind\":\"card_record\",\"copies\":{},\"ranges\":{},\"bytes\":{},\"compared\":{},\"us\":{}}}",
            dirty_copies, total_ranges, total_bytes, compared_ranges, elapsed_us
        );
    }
}

pub(super) fn record_step(op: &str, a: usize, b: usize, len: usize, elapsed_us: u64) {
    if !is_recording() {
        return;
    }
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(rec) = guard.as_mut() {
        let _ = writeln!(
            rec.file,
            "{{\"kind\":\"step\",\"op\":\"{}\",\"a\":{},\"b\":{},\"len\":{},\"us\":{}}}",
            op, a, b, len, elapsed_us
        );
    }
}

fn finish() {
    let mut guard = RECORDER.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(mut rec) = guard.take() {
        let _ = rec.file.flush();
    }
    STATE.store(0, Ordering::Release);
    let _ = std::fs::remove_file(TRIGGER_PATH);
    let flushes = RECORDED.load(Ordering::Relaxed);
    tracing::info!("submit_trace: finished recording {flushes} flushes ({}s) to {OUTPUT_PATH}", CAPTURE_MS / 1000);
}
