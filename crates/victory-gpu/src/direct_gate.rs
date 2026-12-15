//! Zero-copy `D3D12_HEAP_TYPE_GPU_UPLOAD` in-place write gating and WC fencing
//! (`VICTORY_HEAP_DIRECT=1`, `VICTORY_OBJECT_DIRECT=1`).
//!
//! Direct CPU writes into persistently mapped VRAM buffers are allowed **only**
//! when every touched 64 KiB page has:
//! 1. `gpu_busy_until <= finished_submission` (no in-flight GPU work reading it), AND
//! 2. `!has_pending_staged` (no earlier write still waiting in staging / copy queue).
//!
//! Whenever either condition fails, callers fall back to the existing staged
//! copy-queue path and set `has_pending_staged = true` so subsequent writes
//! cannot overtake staged uploads out of chronological order.

use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};

pub(crate) const PAGE_SHIFT: u64 = 16;
pub(crate) const PAGE_SIZE: u64 = 1 << PAGE_SHIFT;

pub(crate) fn parse_opt_in(val: Option<&str>) -> bool {
    val.is_some_and(|v| {
        matches!(
            v.trim().to_ascii_lowercase().as_str(),
            "1" | "on" | "true" | "yes"
        )
    })
}

pub(crate) fn heap_direct_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_opt_in(std::env::var("VICTORY_HEAP_DIRECT").ok().as_deref());
        if on {
            tracing::info!("perf: zero-copy GPU_UPLOAD fed heap enabled (VICTORY_HEAP_DIRECT=1)");
        }
        on
    })
}

pub(crate) fn object_direct_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_opt_in(std::env::var("VICTORY_OBJECT_DIRECT").ok().as_deref());
        if on {
            tracing::info!("perf: zero-copy GPU_UPLOAD buffer objects enabled (VICTORY_OBJECT_DIRECT=1)");
        }
        on
    })
}

static WC_DIRTY: AtomicBool = AtomicBool::new(false);

/// Marks that CPU WC writes to `GPU_UPLOAD` memory occurred since the last
/// GPU submission doorbell.
#[inline]
pub(crate) fn note_wc_write() {
    WC_DIRTY.store(true, Ordering::Release);
}

/// Flushes CPU write-combining buffers (`_mm_sfence`) before `ExecuteCommandLists`
/// if any direct `GPU_UPLOAD` writes happened since the previous submit.
#[inline]
pub(crate) fn flush_wc() {
    if WC_DIRTY.swap(false, Ordering::AcqRel) {
        #[cfg(target_arch = "x86_64")]
        // SAFETY: `_mm_sfence` serializes store buffers globally with no memory UB.
        unsafe {
            std::arch::x86_64::_mm_sfence();
        }
    }
}

/// Per-page / per-object hazard tracker guarding in-place `GPU_UPLOAD` writes.
pub(crate) struct DirectWriteGate {
    paged: bool,
    busy_until: Vec<AtomicU64>,
    has_pending_staged: Vec<AtomicBool>,
    dirty_direct: Mutex<Vec<usize>>,
}

impl DirectWriteGate {
    pub(crate) fn new_paged(bytes: u64) -> Self {
        let pages = bytes.div_ceil(PAGE_SIZE).max(1) as usize;
        Self {
            paged: true,
            busy_until: (0..pages).map(|_| AtomicU64::new(0)).collect(),
            has_pending_staged: (0..pages).map(|_| AtomicBool::new(false)).collect(),
            dirty_direct: Mutex::new(Vec::new()),
        }
    }

    pub(crate) fn new_single() -> Self {
        Self {
            paged: false,
            busy_until: vec![AtomicU64::new(0)],
            has_pending_staged: vec![AtomicBool::new(false)],
            dirty_direct: Mutex::new(Vec::new()),
        }
    }

    fn page_range(&self, offset: u64, len: u64) -> std::ops::RangeInclusive<usize> {
        if !self.paged || self.busy_until.len() <= 1 || len == 0 {
            return 0..=0;
        }
        let last_page = self.busy_until.len() - 1;
        let first = ((offset >> PAGE_SHIFT) as usize).min(last_page);
        let last = (((offset + len - 1) >> PAGE_SHIFT) as usize).min(last_page);
        first..=last
    }

    /// Returns `true` iff every touched page is idle (`busy_until <= finished`)
    /// and has no pending staged upload ahead of it.
    pub(crate) fn can_write_direct(&self, offset: u64, len: u64, finished: u64) -> bool {
        if len == 0 {
            return false;
        }
        for p in self.page_range(offset, len) {
            if self.busy_until[p].load(Ordering::Acquire) > finished
                || self.has_pending_staged[p].load(Ordering::Acquire)
            {
                return false;
            }
        }
        true
    }

    /// Records that a direct in-place write occurred on `[offset, offset + len)`.
    pub(crate) fn mark_direct_written(&self, offset: u64, len: u64) {
        let mut dirty = self.dirty_direct.lock().unwrap_or_else(|e| e.into_inner());
        for p in self.page_range(offset, len) {
            if !dirty.contains(&p) {
                dirty.push(p);
            }
        }
        note_wc_write();
    }

    /// Records that a range fell back to staged copy-queue upload, blocking
    /// subsequent direct writes to touched pages until [`mark_staged_sent`].
    pub(crate) fn mark_staged_queued(&self, offset: u64, len: u64) {
        for p in self.page_range(offset, len) {
            self.has_pending_staged[p].store(true, Ordering::Release);
        }
    }

    /// Clears pending staged flags on all pages and marks them busy until
    /// `submission` when staged copies are submitted on `copy_queue`.
    pub(crate) fn mark_staged_sent(&self, offset: u64, len: u64, submission: u64) {
        for p in self.page_range(offset, len) {
            self.has_pending_staged[p].store(false, Ordering::Release);
            let _ = self.busy_until[p].fetch_max(submission, Ordering::AcqRel);
        }
    }

    /// Stamps `busy_until = submission` on every page directly written since
    /// the last submit.
    pub(crate) fn on_submit(&self, submission: u64) {
        let mut dirty = self.dirty_direct.lock().unwrap_or_else(|e| e.into_inner());
        for p in dirty.drain(..) {
            let _ = self.busy_until[p].fetch_max(submission, Ordering::AcqRel);
        }
    }
}

/// Persistently mapped `GPU_UPLOAD` VRAM region with hazard tracking.
pub(crate) struct DirectRegion {
    ptr: *mut u8,
    len: u64,
    pub(crate) gate: DirectWriteGate,
}

// SAFETY: `ptr` points to a persistently mapped buffer kept alive by the owning
// `Shadow`, and writes through `DirectRegion` occur only while external callers
// serialize under their lock and pass `DirectWriteGate` hazard checks.
unsafe impl Send for DirectRegion {}
unsafe impl Sync for DirectRegion {}

impl DirectRegion {
    pub(crate) fn new_paged(ptr: *mut u8, len: u64) -> Self {
        Self {
            ptr,
            len,
            gate: DirectWriteGate::new_paged(len),
        }
    }

    pub(crate) fn new_single(ptr: *mut u8, len: u64) -> Self {
        Self {
            ptr,
            len,
            gate: DirectWriteGate::new_single(),
        }
    }

    /// Attempts to copy `[src, src + len)` directly into mapped `GPU_UPLOAD` VRAM at
    /// `offset`, using `read_fn` so title reads stay safe against remaps/faults.
    /// Returns `true` if written directly, `false` if busy/pending-staged/out-of-bounds.
    pub(crate) fn try_write_with(
        &self,
        offset: u64,
        len: u64,
        finished: u64,
        read_fn: impl FnOnce(&mut [u8]) -> bool,
    ) -> bool {
        let Some(end) = offset.checked_add(len) else {
            return false;
        };
        if self.ptr.is_null() || end > self.len || !self.gate.can_write_direct(offset, len, finished) {
            return false;
        }
        // SAFETY: `offset + len <= self.len` and no GPU hazard exists per `can_write_direct`.
        let dst = unsafe { std::slice::from_raw_parts_mut(self.ptr.add(offset as usize), len as usize) };
        if !read_fn(dst) {
            dst.fill(0);
        }
        self.gate.mark_direct_written(offset, len);
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_opt_in_variants() {
        assert!(!parse_opt_in(None));
        assert!(!parse_opt_in(Some("0")));
        assert!(!parse_opt_in(Some("off")));
        assert!(parse_opt_in(Some("1")));
        assert!(parse_opt_in(Some("on")));
        assert!(parse_opt_in(Some("true")));
    }

    #[test]
    fn paged_gate_enforces_inflight_and_pending_staged_hazards() {
        let gate = DirectWriteGate::new_paged(4 * PAGE_SIZE);
        // Fresh page 1 is idle at finished = 0.
        assert!(gate.can_write_direct(PAGE_SIZE, 256, 0));
        gate.mark_direct_written(PAGE_SIZE, 256);
        gate.on_submit(5);

        // In flight while finished < 5 -> direct forbidden on page 1, allowed on page 2.
        assert!(!gate.can_write_direct(PAGE_SIZE, 256, 4));
        assert!(gate.can_write_direct(2 * PAGE_SIZE, 256, 4));

        // Falls back to staged upload on page 1 -> sets pending staged flag.
        gate.mark_staged_queued(PAGE_SIZE, 256);
        // Even if submission 5 finishes, pending staged copy blocks direct write!
        assert!(!gate.can_write_direct(PAGE_SIZE, 256, 5));

        // Once staged upload drains on copy queue for submission 6 -> busy until 6.
        gate.mark_staged_sent(PAGE_SIZE, 256, 6);
        assert!(!gate.can_write_direct(PAGE_SIZE, 256, 5));
        assert!(gate.can_write_direct(PAGE_SIZE, 256, 6));
    }

    #[test]
    fn multi_page_write_rejects_if_any_page_busy() {
        let gate = DirectWriteGate::new_paged(3 * PAGE_SIZE);
        gate.mark_direct_written(PAGE_SIZE, 64);
        gate.on_submit(2);

        // Write straddling page 0 (free) and page 1 (busy) must fail direct check.
        assert!(!gate.can_write_direct(PAGE_SIZE - 32, 64, 1));
        // Pure page 0 succeeds.
        assert!(gate.can_write_direct(0, PAGE_SIZE, 1));
    }

    #[test]
    fn direct_region_writes_in_place_when_safe_and_flushes_wc() {
        let mut backing = vec![0xAAu8; 4096];
        let region = DirectRegion::new_single(backing.as_mut_ptr(), backing.len() as u64);
        assert!(region.try_write_with(128, 4, 0, |dst| {
            dst.copy_from_slice(&[1, 2, 3, 4]);
            true
        }));
        assert_eq!(&backing[128..132], &[1, 2, 3, 4]);
        flush_wc();
        region.gate.on_submit(1);
        assert!(!region.try_write_with(128, 4, 0, |_| true));
        assert!(region.try_write_with(128, 4, 1, |dst| {
            dst.copy_from_slice(&[9, 8, 7, 6]);
            true
        }));
        assert_eq!(&backing[128..132], &[9, 8, 7, 6]);
    }
}
