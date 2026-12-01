//! Offline comparison of serial and parallel write-watch queries. Parallel
//! queries regressed sparse-write workloads on the development machine, so
//! this candidate is test-only and is not enabled in the runtime.

use super::{PAGE, ask_run, kernel_written_into, WatchQuery};
use std::sync::{Arc, OnceLock, mpsc};
use std::sync::atomic::{AtomicUsize, Ordering};

type Answer = (Vec<(usize, usize)>, Vec<(usize, u16)>);
type Job = Box<dyn FnOnce() + Send>;
const CHUNK: usize = (16 << 20) / PAGE;
const MIN_PAGES: usize = (4 << 20) / PAGE;

fn workers() -> &'static [mpsc::Sender<Job>] {
    static WORKERS: OnceLock<Vec<mpsc::Sender<Job>>> = OnceLock::new();
    WORKERS.get_or_init(|| {
        let count = std::thread::available_parallelism().map_or(1, |n| n.get() / 8).clamp(1, 3);
        (0..count).filter_map(|i| {
            let (send, receive) = mpsc::channel::<Job>();
            std::thread::Builder::new().name(format!("victory-watch-{i}")).spawn(move || {
                crate::cores::keep_helper_on_fast_cores("victory-watch");
                for job in receive { job(); }
            }).ok().map(|_| send)
        }).collect()
    })
}

/// Split on journal-page boundaries, so no two jobs reset the same native
/// dirty bits. Keep the original pieces for refused grouped queries.
fn groups(pieces: &[(usize, usize)], runs: &[(usize, usize, usize, usize)]) -> Vec<Vec<(usize, usize)>> {
    let mut groups = Vec::new();
    for (first, last) in super::merged(runs.iter().map(|&(_, _, a, b)| (a, b)).collect()) {
        for from in (first..last).step_by(CHUNK) {
            let to = (from + CHUNK).min(last);
            let group: Vec<_> = pieces.iter().filter_map(|&(a, b)| {
                let range = (a.max(from), b.min(to));
                (range.0 < range.1).then_some(range)
            }).collect();
            if !group.is_empty() { groups.push(group); }
        }
    }
    groups
}

pub(super) fn ask(pieces: &[(usize, usize)], runs: &[(usize, usize, usize, usize)], parallel: bool) -> Answer {
    if !parallel || runs.iter().map(|&(_, _, a, b)| b - a).sum::<usize>() < MIN_PAGES {
        let (mut asked, mut written) = (Vec::new(), Vec::new());
        for &(i, k, ..) in runs { ask_run(&pieces[i..k], &mut asked, &mut written); }
        return (asked, written);
    }
    let groups = Arc::new(groups(pieces, runs));
    let next = Arc::new(AtomicUsize::new(0));
    let work = move || {
        let (mut asked, mut written) = (Vec::new(), Vec::new());
        loop {
            let i = next.fetch_add(1, Ordering::Relaxed);
            let Some(group) = groups.get(i) else { break };
            let first = group[0].0;
            let last = group.iter().map(|r| r.1).max().expect("nonempty group");
            if kernel_written_into(first, last, &mut written, WatchQuery::Grouped) {
                asked.push((first, last));
            } else {
                // Preserve the existing fallback for holes and different
                // reservations. Unanswered single ranges go to ask_rest.
                let (a, b) = group.split_at(group.len() / 2);
                ask_run(a, &mut asked, &mut written);
                ask_run(b, &mut asked, &mut written);
            }
        }
        (asked, written)
    };
    let (send, receive) = mpsc::channel();
    for worker in workers() {
        let (work, send) = (work.clone(), send.clone());
        worker.send(Box::new(move || { send.send(work()).expect("query receiver"); })).expect("query worker");
    }
    let (mut asked, mut written) = work();
    drop(send);
    for (a, w) in receive { asked.extend(a); written.extend(w); }
    // All these queries completed under the caller's page holds and enter
    // the journal with one version. Their union is valid coverage, including
    // across chunk boundaries; ask_rest must not query the whole span again.
    (super::merged(asked), written)
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::System::Memory::{VirtualAlloc, VirtualFree, MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_READWRITE};

    struct Memory(usize, usize);

    impl Memory {
        fn new(bytes: usize, watched: bool) -> Self {
            // SAFETY: independent test reservation, released by Drop.
            let at = unsafe { VirtualAlloc(std::ptr::null(), bytes, MEM_RESERVE | MEM_COMMIT | if watched { 0x20_0000 } else { 0 }, PAGE_READWRITE) } as usize;
            assert_ne!(at, 0);
            Self(at, bytes)
        }

        fn dirty(&self, stride: usize) -> Vec<(usize, u16)> {
            let mut expected = std::collections::BTreeMap::<usize, u16>::new();
            for offset in (0..self.1).step_by(stride * 4096) {
                // SAFETY: each byte is inside this test's reservation.
                unsafe { ((self.0 + offset) as *mut u8).write_volatile(17) };
                *expected.entry((self.0 + offset) / PAGE).or_default() |= 1 << ((self.0 + offset) % PAGE / 4096);
            }
            expected.into_iter().collect()
        }

        fn pieces(&self) -> Vec<(usize, usize)> {
            vec![(self.0 / PAGE, (self.0 + self.1) / PAGE); 2]
        }
    }

    impl Drop for Memory {
        fn drop(&mut self) {
            // SAFETY: the reservation belongs exclusively to this fixture.
            assert_ne!(unsafe { VirtualFree(self.0 as *mut _, 0, MEM_RELEASE) }, 0);
        }
    }

    #[test]
    fn chunks_of_overlapping_runs_never_reset_the_same_page_twice() {
        let pieces = [(0, CHUNK * 3), (CHUNK, CHUNK * 4), (CHUNK * 5, CHUNK * 6)];
        let runs = [(0, 1, 0, CHUNK * 3), (1, 2, CHUNK, CHUNK * 4), (2, 3, CHUNK * 5, CHUNK * 6)];
        let groups = groups(&pieces, &runs);
        let spans: Vec<_> = groups.iter().map(|g| (g[0].0, g.iter().map(|r| r.1).max().unwrap())).collect();
        assert!(spans.windows(2).all(|w| w[0].1 <= w[1].0));
        assert_eq!(super::super::merged(spans), [(0, CHUNK * 4), (CHUNK * 5, CHUNK * 6)]);
    }

    #[test]
    fn parallel_queries_preserve_dirty_parts_and_whole_span_coverage() {
        let memory = Memory::new(48 << 20, true);
        let pieces = memory.pieces();
        let runs = [(0, pieces.len(), pieces[0].0, pieces[0].1)];
        for stride in [1, 17, 257] {
            for parallel in [false, true] {
                let expected = memory.dirty(stride);
                let (asked, mut written) = ask(&pieces, &runs, parallel);
                written.sort_unstable();
                assert_eq!(written, expected, "stride {stride}, parallel {parallel}");
                let coverage = super::super::AskedRanges::from_queries(asked);
                assert!(coverage.covers(pieces[0].0, pieces[0].1), "chunk boundaries must not cause another whole-span query");
                assert!(ask(&pieces, &runs, parallel).1.is_empty(), "dirty bits were reset exactly once");
            }
        }
    }

    #[test]
    fn refused_queries_publish_no_coverage_or_dirty_pages() {
        let memory = Memory::new(32 << 20, false);
        let pieces = memory.pieces();
        let runs = [(0, pieces.len(), pieces[0].0, pieces[0].1)];
        for parallel in [false, true] {
            let (asked, written) = ask(&pieces, &runs, parallel);
            assert!(asked.is_empty());
            assert!(written.is_empty());
        }
    }

    #[test]
    #[ignore = "CPU benchmark; allocates 174 MiB of private test memory"]
    fn bench_submission_write_watch() {
        let memory = Memory::new(174 << 20, true);
        let pieces = memory.pieces();
        let runs = [(0, pieces.len(), pieces[0].0, pieces[0].1)];
        // Start workers and fault in all native pages outside timed regions.
        memory.dirty(1);
        ask(&pieces, &runs, true);
        for stride in [1, 16, 256] {
            let mut samples: [Vec<f64>; 2] = Default::default();
            for round in 0..12 {
                for parallel in [round % 2 == 1, round % 2 == 0] {
                    let expected = memory.dirty(stride);
                    let start = std::time::Instant::now();
                    let (asked, mut written) = ask(&pieces, &runs, parallel);
                    let us = start.elapsed().as_secs_f64() * 1e6;
                    written.sort_unstable();
                    assert_eq!(written, expected);
                    assert!(super::super::AskedRanges::from_queries(asked).covers(pieces[0].0, pieces[0].1));
                    samples[usize::from(parallel)].push(us);
                }
            }
            let [serial, parallel] = samples.map(|mut times| {
                times.sort_by(f64::total_cmp);
                (times[5] + times[6]) / 2.0
            });
            println!("OD_BENCH write_watch stride={stride} bytes={} serial_us={serial:.2} parallel_us={parallel:.2} speedup={:.3}", memory.1, serial / parallel);
        }
    }
}
