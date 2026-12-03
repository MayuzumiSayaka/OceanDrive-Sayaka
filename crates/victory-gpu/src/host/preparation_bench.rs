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
