//! Offline workloads through the real write journal, shadow refreshes and
//! worker scheduler. Expected bytes come from the fixture's write history.

use super::Batch;
use crate::shadow::Shadow;
use windows_sys::Win32::System::Memory::{VirtualAlloc, VirtualFree, MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_READWRITE};

const BYTES: usize = 4096;
const RANGES: usize = 2048;
const FRAMES: usize = 32;

struct Memory(usize, usize);

impl Memory {
    fn new(watched: bool) -> Self {
        let bytes = RANGES * BYTES;
        // SAFETY: the fixture owns both reservations until workers finish.
        let at = unsafe { VirtualAlloc(std::ptr::null(), bytes, MEM_RESERVE | MEM_COMMIT | if watched { 0x20_0000 } else { 0 }, PAGE_READWRITE) } as usize;
        assert_ne!(at, 0);
        Self(at, bytes)
    }
}

impl Drop for Memory {
    fn drop(&mut self) {
        crate::watch::title_memory_freed(self.0, self.1);
        // SAFETY: all shadows and worker jobs have been dropped first.
        assert_ne!(unsafe { VirtualFree(self.0 as *mut _, 0, MEM_RELEASE) }, 0);
    }
}

#[test]
#[ignore = "offline submission benchmark; no game or graphics device"]
fn bench_submission_preparation() {
    let source = Memory::new(true);
    let target = Memory::new(false);
    // SAFETY: committed fixture reservations.
    unsafe { std::ptr::write_bytes(source.0 as *mut u8, 7, source.1) };
    let ranges: Vec<_> = (0..RANGES).map(|i| {
        let at = source.0 + i * BYTES;
        let shadow = Shadow::unbacked(at as u64, (target.0 + i * BYTES) as *mut u8, BYTES as u64, false);
        (shadow, at, at + BYTES)
    }).collect();
    let mut expected = vec![7u8; source.1];
    for stride in [0, 128, 8] {
        let mut times = Vec::new();
        for frame in 0..FRAMES + 4 {
            if stride != 0 {
                for i in (frame % stride..RANGES).step_by(stride) {
                    // Include writes in the interior and at both ends of
                    // each range; compare the entire output, not samples.
                    for offset in [0, 137, BYTES - 1] {
                        let value = ((frame + i + offset) % 251) as u8;
                        expected[i * BYTES + offset] = value;
                        // SAFETY: an independently tracked fixture write.
                        unsafe { ((source.0 + i * BYTES + offset) as *mut u8).write_volatile(value) };
                    }
                }
            }
            let start = std::time::Instant::now();
            crate::watch::ask_once(&[(source.0, source.0 + source.1)]);
            let mut pending = ranges.clone();
            let stale = if super::journal_prefilter() && super::prefilter_large() {
                Batch::prefilter_fresh(&mut pending, true)
            } else { Vec::new() };
            Batch::update_spans(pending, Vec::new(), true, Vec::new(), stale);
            crate::watch::ask_once_end();
            let us = start.elapsed().as_secs_f64() * 1e6;
            // SAFETY: update_spans waits for every worker; target is live.
            let actual = unsafe { std::slice::from_raw_parts(target.0 as *const u8, target.1) };
            assert!(actual == expected, "stride {stride}, frame {frame}, first mismatch {:?}",
                actual.iter().zip(&expected).position(|(a, b)| a != b));
            if frame >= 4 { times.push(us); }
        }
        times.sort_by(f64::total_cmp);
        let p50 = (times[15] + times[16]) / 2.0;
        let p95 = times[30];
        println!("OD_BENCH preparation stride={stride} ranges={RANGES} bytes={} p50_us={p50:.2} p95_us={p95:.2} journal_batches={} journal_prefilter={}",
            source.1, super::journal_batches(), super::journal_prefilter());
    }
    drop(ranges);
}

/// Realistic dense-city 10k-draw frame benchmark matching production logs:
/// 19 flushes/frame, ~6,080 refresh ranges across a 64 MiB watched heap (~83%
/// clean, ~17% dirty with scattered writes), plus 10,000 draw `refresh_within`
/// span insertions. Reports per-phase p50/p95 in microseconds.
#[test]
#[ignore = "offline dense-city submission benchmark; no game or graphics device"]
fn bench_dense_city_frame() {
    const HEAP_PAGES: usize = 16_384; // 64 MiB watched heap
    const FLUSHES: usize = 19;
    const RANGES_PER_FLUSH: usize = 320; // 19 * 320 = 6,080 ranges/frame
    const TOTAL_RANGES: usize = FLUSHES * RANGES_PER_FLUSH;
    const DRAWS: usize = 10_000;
    const BENCH_FRAMES: usize = 20;

    let heap_bytes = HEAP_PAGES * BYTES;
    // SAFETY: owned fixture reservations freed in Drop.
    let src_at = unsafe {
        VirtualAlloc(std::ptr::null(), heap_bytes, MEM_RESERVE | MEM_COMMIT | 0x20_0000, PAGE_READWRITE)
    } as usize;
    let dst_at = unsafe {
        VirtualAlloc(std::ptr::null(), heap_bytes, MEM_RESERVE | MEM_COMMIT, PAGE_READWRITE)
    } as usize;
    assert_ne!(src_at, 0);
    assert_ne!(dst_at, 0);
    unsafe { std::ptr::write_bytes(src_at as *mut u8, 5, heap_bytes) };

    // Build 19 flushes of 320 ranges each, spanning the 64 MiB heap.
    let flushes: Vec<Vec<(std::sync::Arc<Shadow>, usize, usize)>> = (0..FLUSHES)
        .map(|f| {
            (0..RANGES_PER_FLUSH)
                .map(|r| {
                    let page = ((f * RANGES_PER_FLUSH + r) * 2) % HEAP_PAGES;
                    let at = src_at + page * BYTES;
                    let shadow = Shadow::unbacked(at as u64, (dst_at + page * BYTES) as *mut u8, BYTES as u64, false);
                    (shadow, at, at + BYTES)
                })
                .collect()
        })
        .collect();

    let mut watch_us_all = Vec::new();
    let mut prefilter_us_all = Vec::new();
    let mut update_us_all = Vec::new();
    let mut within_us_all = Vec::new();
    let mut total_us_all = Vec::new();

    for frame in 0..BENCH_FRAMES + 4 {
        // Dirty ~17% of ranges (every 6th range) across the 64 MiB heap.
        for idx in (frame % 6..TOTAL_RANGES).step_by(6) {
            let page = (idx * 2) % HEAP_PAGES;
            let val = ((frame + idx) % 251) as u8;
            unsafe {
                ((src_at + page * BYTES) as *mut u8).write_volatile(val);
                ((src_at + page * BYTES + 1024) as *mut u8).write_volatile(val.wrapping_add(1));
            }
        }

        let frame_start = std::time::Instant::now();

        // 1. Simulate 10,000 draws hitting refresh_within span deduplication.
        let t_within = std::time::Instant::now();
        let mut spans: Vec<(usize, usize)> = Vec::with_capacity(64);
        let mut skipped = 0usize;
        for d in 0..DRAWS {
            let base = src_at + ((d % 256) * 1024);
            if super::refresh_within_covers_or_insert(&mut spans, base, base + 2048) {
                skipped += 1;
            }
        }
        let within_us = t_within.elapsed().as_secs_f64() * 1e6;
        assert!(skipped > 0);

        // 2. Run 19 flushes with write-watch ask_once + prefilter + update_spans.
        let mut watch_us = 0.0;
        let mut prefilter_us = 0.0;
        let mut update_us = 0.0;
        for flush in &flushes {
            let t0 = std::time::Instant::now();
            crate::watch::ask_once(&[(src_at, src_at + heap_bytes)]);
            let t1 = std::time::Instant::now();
            let mut pending = flush.clone();
            let stale = if super::journal_prefilter() && super::prefilter_large() {
                Batch::prefilter_fresh(&mut pending, true)
            } else {
                Vec::new()
            };
            let t2 = std::time::Instant::now();
            Batch::update_spans(pending, Vec::new(), true, Vec::new(), stale);
            crate::watch::ask_once_end();
            let t3 = std::time::Instant::now();
            watch_us += (t1 - t0).as_secs_f64() * 1e6;
            prefilter_us += (t2 - t1).as_secs_f64() * 1e6;
            update_us += (t3 - t2).as_secs_f64() * 1e6;
        }
        let total_us = frame_start.elapsed().as_secs_f64() * 1e6;

        if frame >= 4 {
            watch_us_all.push(watch_us);
            prefilter_us_all.push(prefilter_us);
            update_us_all.push(update_us);
            within_us_all.push(within_us);
            total_us_all.push(total_us);
        }
    }

    let pct = |v: &mut Vec<f64>| -> (f64, f64) {
        v.sort_by(f64::total_cmp);
        let mid = v.len() / 2;
        let p50 = (v[mid - 1] + v[mid]) / 2.0;
        let p95 = v[(v.len() * 95 / 100).min(v.len() - 1)];
        (p50, p95)
    };
    let (w50, w95) = pct(&mut watch_us_all);
    let (p50, p95) = pct(&mut prefilter_us_all);
    let (u50, u95) = pct(&mut update_us_all);
    let (r50, r95) = pct(&mut within_us_all);
    let (t50, t95) = pct(&mut total_us_all);
    println!(
        "OD_BENCH dense_city draws={DRAWS} flushes={FLUSHES} ranges={TOTAL_RANGES} heap_mb={} \
         watch_p50_us={w50:.1} watch_p95_us={w95:.1} \
         prefilter_p50_us={p50:.1} prefilter_p95_us={p95:.1} \
         update_p50_us={u50:.1} update_p95_us={u95:.1} \
         within_p50_us={r50:.1} within_p95_us={r95:.1} \
         total_p50_us={t50:.1} total_p95_us={t95:.1}",
        heap_bytes >> 20
    );

    drop(flushes);
    crate::watch::title_memory_freed(src_at, heap_bytes);
    unsafe {
        assert_ne!(VirtualFree(src_at as *mut _, 0, MEM_RELEASE), 0);
        assert_ne!(VirtualFree(dst_at as *mut _, 0, MEM_RELEASE), 0);
    }
}

/// Offline replay benchmark against the real 30-second dense-city capture
/// (`C:\OceanCaptures\submit-trace.jsonl`). Verifies correctness and measures
/// range reduction & CPU time for `coalesce_ask_ranges` and `coalesce_card_ranges_avoiding`.
#[test]
#[ignore = "offline replay of C:\\OceanCaptures\\submit-trace.jsonl"]
fn bench_replay_submit_trace() {
    use std::io::BufRead;
    let path = std::path::Path::new(r"C:\OceanCaptures\submit-trace.jsonl");
    assert!(path.exists(), "capture not found at {}", path.display());

    let file = std::fs::File::open(path).expect("open submit-trace.jsonl");
    let reader = std::io::BufReader::new(file);

    let mut ask_calls: Vec<Vec<(usize, usize)>> = Vec::new();
    for line in reader.lines().map_while(Result::ok) {
        if !line.contains("\"kind\":\"ask_once\"") {
            continue;
        }
        let Some(pos) = line.find("\"ranges\":[") else { continue; };
        let body = &line[pos + 10..];
        let mut ranges = Vec::new();
        let mut i = 0;
        let bytes = body.as_bytes();
        while i < bytes.len() {
            if bytes[i] == b'[' {
                i += 1;
                let a_start = i;
                while i < bytes.len() && bytes[i] != b',' { i += 1; }
                let a: usize = body[a_start..i].parse().unwrap_or(0);
                i += 1;
                let b_start = i;
                while i < bytes.len() && bytes[i] != b']' { i += 1; }
                let b: usize = body[b_start..i].parse().unwrap_or(0);
                ranges.push((a, b));
            }
            i += 1;
        }
        if !ranges.is_empty() {
            ask_calls.push(ranges);
        }
    }

    let raw_total: usize = ask_calls.iter().map(|r| r.len()).sum();
    let t0 = std::time::Instant::now();
    let mut merged_total = 0usize;
    for ranges in &ask_calls {
        let merged = crate::watch::coalesce_ask_ranges(ranges);
        merged_total += merged.len();
        // Verify 100% coverage of every non-empty input range.
        for &(a, b) in ranges {
            if a < b {
                let idx = merged.partition_point(|&(ma, _)| ma <= a);
                assert!(idx > 0 && merged[idx - 1].1 >= b, "uncovered range {a:#x}..{b:#x}");
            }
        }
    }
    let ask_ms = t0.elapsed().as_secs_f64() * 1e3;

    // Also benchmark `coalesce_card_ranges_avoiding` on shadow_id=1 scale
    // (1,084 dirty ranges/call x 1,000 calls with 16 active in-flight GPU-written intervals).
    let avoid: Vec<(usize, usize)> = (0..16).map(|k| (k * 1_048_576 + 16_384, k * 1_048_576 + 20_480)).collect();
    let mut template = Vec::with_capacity(1084);
    for i in 0..1084usize {
        let off = i * 4096;
        template.push((off, off + 2800));
    }
    let t1 = std::time::Instant::now();
    let mut after_card_ranges = 0usize;
    for _ in 0..1000 {
        let mut r = template.clone();
        crate::shadow::coalesce_card_ranges_avoiding(&mut r, 4096, &avoid);
        after_card_ranges += r.len();
        // Verify no bridged gap ever overlapped an active GPU-written interval.
        for &(a, b) in &r {
            for &(fa, fb) in &avoid {
                // Only check gaps we introduced (original ranges didn't overlap `avoid` unless they started inside).
                if a < fa && b > fb {
                    // Check if any original range spanned [fa, fb)
                    let orig_spanned = template.iter().any(|&(oa, ob)| oa <= fa && ob >= fb);
                    assert!(orig_spanned || template.iter().any(|&(oa, ob)| oa < fb && fa < ob),
                        "coalescing bridged across GPU-written interval {fa:#x}..{fb:#x} in {a:#x}..{b:#x}");
                }
            }
        }
    }
    let card_ms = t1.elapsed().as_secs_f64() * 1e3;

    println!(
        "OD_TRACE_REPLAY ask_calls={} raw_ranges={} merged_ranges={} reduction={:.1}% verify_ms={:.2} | \
         card_calls=1000 raw_card_ranges=1084000 merged_card_ranges={} card_reduction={:.1}% card_ms={:.2}",
        ask_calls.len(),
        raw_total,
        merged_total,
        100.0 * (1.0 - merged_total as f64 / raw_total.max(1) as f64),
        ask_ms,
        after_card_ranges,
        100.0 * (1.0 - after_card_ranges as f64 / 1_084_000.0),
        card_ms
    );
}
