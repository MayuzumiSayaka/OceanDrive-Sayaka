use super::{AT_PHASES, BUSY, HOLD, Pending, WAITING};
use std::collections::{HashSet, VecDeque};
use std::sync::{
    Mutex, OnceLock,
    atomic::{AtomicU64, Ordering::Relaxed},
};
use std::time::Duration;

const GIB: u64 = 1 << 30;
const MAX_HISTORY: usize = 4096;
static HISTORY: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());
static DIRTY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static RETAINED: AtomicU64 = AtomicU64::new(0);
static SHADOWS: AtomicU64 = AtomicU64::new(0);
static BLOCKED_US: AtomicU64 = AtomicU64::new(0);
static LONGEST_US: AtomicU64 = AtomicU64::new(0);
static MISSES: AtomicU64 = AtomicU64::new(0);
static LAST_REPORT: AtomicU64 = AtomicU64::new(0);

struct Policy {
    normal: usize,
    urgent: usize,
    keep: u64,
    hitch: u64,
}
fn option(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.trim().parse().ok())
        .unwrap_or(default)
}
fn limits(logical: usize, requested: usize) -> (usize, usize) {
    let normal = if requested == 0 {
        logical
    } else {
        requested.min(logical)
    }
    .max(1);
    (normal, normal.max((logical / 3).clamp(2, 4)))
}
fn policy() -> &'static Policy {
    static POLICY: OnceLock<Policy> = OnceLock::new();
    POLICY.get_or_init(|| {
        let logical = std::thread::available_parallelism().map_or(4, usize::from);
        let (normal, urgent) = limits(
            logical,
            option("VICTORY_GAME_WORKERS", (logical / 6).clamp(1, 3) as u64) as usize,
        );
        let keep = option("VICTORY_KEEP_GRAPHICS", 1024).min(MAX_HISTORY as u64);
        let hitch = option("VICTORY_HITCH_MS", 65).saturating_mul(1000);
        tracing::info!(
            logical,
            normal,
            urgent,
            keep,
            hitch_us = hitch,
            "Ocean 0.9.41: adaptive pipelines"
        );
        Policy {
            normal,
            urgent,
            keep,
            hitch,
        }
    })
}
fn memory() -> Option<u64> {
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    // SAFETY: the documented struct size is supplied and the output is read only on success.
    unsafe {
        let mut m: MEMORYSTATUSEX = std::mem::zeroed();
        m.dwLength = std::mem::size_of::<MEMORYSTATUSEX>() as u32;
        (GlobalMemoryStatusEx(&mut m) != 0).then_some(m.ullAvailPhys.min(m.ullAvailPageFile))
    }
}
fn bulk() -> bool {
    HOLD.load(Relaxed) || AT_PHASES.load(Relaxed)
}
pub(super) fn capacity(urgent: bool) -> usize {
    let p = policy();
    if bulk() {
        usize::MAX
    } else if urgent {
        p.urgent
    } else {
        p.normal
    }
}
fn file() -> Option<std::path::PathBuf> {
    Some(super::super::blobs::dir()?.join("ocean-used-041.txt"))
}
fn read_keys(s: &str) -> HashSet<String> {
    s.lines()
        .filter(|s| s.len() == 32 && s.bytes().all(|b| b.is_ascii_hexdigit()))
        .take(MAX_HISTORY)
        .map(str::to_owned)
        .collect()
}
pub(super) fn previous() -> HashSet<String> {
    let set = file()
        .and_then(|path| std::fs::read_to_string(path).ok())
        .map(|s| read_keys(&s))
        .unwrap_or_default();
    tracing::info!(previous = set.len(), "Ocean: loaded graphics history");
    set
}
pub(super) fn note(p: &Pending) {
    if p.computes() || policy().keep == 0 {
        return;
    }
    let mut keys = HISTORY.lock().unwrap_or_else(|e| e.into_inner());
    if keys.len() == MAX_HISTORY {
        keys.pop_front();
    }
    keys.push_back(p.key.clone());
    DIRTY.store(true, Relaxed);
}
pub(crate) fn dirty() -> bool {
    DIRTY.load(Relaxed)
}
pub(crate) fn save() {
    static WRITE: Mutex<()> = Mutex::new(());
    let _guard = WRITE.lock().unwrap_or_else(|e| e.into_inner());
    let Some(path) = file() else { return };
    if !DIRTY.swap(false, Relaxed) {
        return;
    }
    let body = {
        let keys = HISTORY.lock().unwrap_or_else(|e| e.into_inner());
        keys.iter()
            .rev()
            .map(String::as_str)
            .collect::<Vec<_>>()
            .join("\n")
    };
    let tmp = path.with_extension(format!("{}.tmp", std::process::id()));
    if let Err(e) = std::fs::write(&tmp, body).and_then(|_| std::fs::rename(tmp, path)) {
        DIRTY.store(true, Relaxed);
        tracing::warn!(error=%e,"Ocean: graphics history write failed");
    }
}
fn eligible(headroom: Option<u64>, seen: bool) -> bool {
    headroom.is_some_and(|free| free >= if seen { 4 * GIB } else { 6 * GIB })
}
pub(super) fn retain(p: &Pending) -> bool {
    let tier = p.preload.load(Relaxed);
    let limit = policy().keep;
    if tier == 0 || !bulk() || RETAINED.load(Relaxed) >= limit || !eligible(memory(), tier == 2) {
        return false;
    }
    if tier == 1
        && SHADOWS
            .fetch_update(Relaxed, Relaxed, |n| (n < limit / 4).then_some(n + 1))
            .is_err()
    {
        return false;
    }
    RETAINED
        .fetch_update(Relaxed, Relaxed, |n| (n < limit).then_some(n + 1))
        .is_ok()
}
pub(super) fn wait(d: Duration) {
    let us = d.as_micros() as u64;
    BLOCKED_US.fetch_add(us, Relaxed);
    LONGEST_US.fetch_max(us, Relaxed);
    MISSES.fetch_add(1, Relaxed);
}
pub(crate) fn present(us: u32, draws: u64) {
    let threshold = policy().hitch;
    if threshold == 0 {
        return;
    }
    let total = BLOCKED_US.swap(0, Relaxed);
    let max = LONGEST_US.swap(0, Relaxed);
    let count = MISSES.swap(0, Relaxed);
    if u64::from(us) < threshold {
        return;
    }
    let now = crate::host::now_ms();
    if now.saturating_sub(LAST_REPORT.load(Relaxed)) < 500 {
        return;
    }
    LAST_REPORT.store(now, Relaxed);
    tracing::info!(
        frame = crate::frame::current(),
        interval_us = us,
        draws,
        waits = count,
        thread_wait_us = total,
        longest_wait_us = max,
        queued = WAITING.load(Relaxed),
        active = BUSY.load(Relaxed),
        retained = RETAINED.load(Relaxed),
        shadows = SHADOWS.load(Relaxed),
        bulk = bulk(),
        "Ocean hitch: present interval (thread waits can overlap)"
    );
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn gameplay_limits() {
        assert_eq!(limits(16, 2), (2, 4));
        assert_eq!(limits(16, 0), (16, 16));
        assert_eq!(limits(8, 99), (8, 8));
    }
    #[test]
    fn preload_memory() {
        assert!(!eligible(None, true));
        assert!(!eligible(Some(4 * GIB - 1), true));
        assert!(eligible(Some(4 * GIB), true));
        assert!(!eligible(Some(5 * GIB), false));
        assert!(eligible(Some(6 * GIB), false));
    }
    #[test]
    fn history_format() {
        let k = "a".repeat(32);
        assert_eq!(
            read_keys(&format!("{k}\n{k}\nbad\n{}", "z".repeat(32))),
            HashSet::from([k])
        );
    }
}
