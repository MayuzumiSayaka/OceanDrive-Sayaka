//! Opt-in wall/CPU accounting for the complete submission and present path.
//! Enabled by the live benchmark, without the diagnostics feature's other work.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::time::Instant;

#[derive(Clone, Copy)]
pub(crate) enum Phase { Submit, Present, PresentSetup, PresentRecord, PresentApi, Meter, ListWait, Signal, SharedCut, CardCut, HostSubmit, AfterSend, TitleCopy, TitleMove, MappingWait, UploadFill, MaterializeSource, MaterializeDestination, MappingAcquire, AliasResolve, ReadDrain, CopyBytes, RemapAcquire, RemapHold, MappedGeometryWait, CardCollect, CardHashSetup, CardPayload, CardRecord, Translate }
const NAMES: [&str; 30] = ["submit", "present", "present_setup", "present_record", "present_api", "meter", "list_wait", "signal", "shared_cut", "card_cut", "host_submit", "after_send", "title_copy", "title_move", "mapping_wait", "upload_fill", "materialize_source", "materialize_destination", "mapping_acquire", "alias_resolve", "read_drain", "copy_bytes", "remap_acquire", "remap_hold", "mapped_geometry_wait", "card_collect", "card_hash_setup", "card_payload", "card_record", "translate"];
// Calls, wall microseconds, CPU microseconds, maximum wall microseconds.
static TIMES: [[AtomicU64; 4]; NAMES.len()] = [const { [const { AtomicU64::new(0) }; 4] }; NAMES.len()];

pub(crate) fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| std::env::var_os("VICTORY_STALL_BENCH").is_some_and(|v| v == "1"))
}

fn cpu_us() -> u64 {
    use windows_sys::Win32::Foundation::FILETIME;
    use windows_sys::Win32::System::Threading::{GetCurrentThread, GetThreadTimes};
    let mut times = [FILETIME { dwLowDateTime: 0, dwHighDateTime: 0 }; 4];
    // SAFETY: our own live thread and four independent output records.
    unsafe {
        let p = times.as_mut_ptr();
        GetThreadTimes(GetCurrentThread(), p, p.add(1), p.add(2), p.add(3));
    }
    times[2..].iter().map(|t| ((t.dwHighDateTime as u64) << 32) | t.dwLowDateTime as u64).sum::<u64>() / 10
}

pub(crate) struct Scope { phase: Phase, start: Instant, cpu: u64 }

pub(crate) fn begin(phase: Phase) -> Option<Scope> {
    enabled().then(|| Scope { phase, start: Instant::now(), cpu: cpu_us() })
}

impl Drop for Scope {
    fn drop(&mut self) {
        let cpu = cpu_us().saturating_sub(self.cpu);
        let wall = self.start.elapsed().as_micros() as u64;
        let counters = &TIMES[self.phase as usize];
        counters[0].fetch_add(1, Relaxed);
        counters[1].fetch_add(wall, Relaxed);
        counters[2].fetch_add(cpu, Relaxed);
        counters[3].fetch_max(wall, Relaxed);
    }
}

pub(crate) fn line(frames: f64) {
    if !enabled() { return; }
    crate::host::benchmark_memory_line();
    crate::pipeline::benchmark_warm_blobs();
    for (name, counters) in NAMES.iter().zip(&TIMES) {
        let [calls, wall, cpu, longest] = counters.each_ref().map(|c| c.swap(0, Relaxed));
        tracing::info!(phase = *name, calls_per_frame = calls as f64 / frames,
            wall_ms = wall as f64 / 1000.0 / frames, cpu_ms = cpu as f64 / 1000.0 / frames,
            longest_ms = longest as f64 / 1000.0, "stall benchmark");
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn sleeping_is_wall_time_without_matching_thread_cpu_time() {
        let start = std::time::Instant::now();
        let cpu = super::cpu_us();
        std::thread::sleep(std::time::Duration::from_millis(40));
        let wall = start.elapsed().as_micros() as u64;
        let worked = super::cpu_us() - cpu;
        assert!(wall >= 40_000);
        assert!(worked < wall, "wall {wall} us, CPU {worked} us");
    }
}
