//! Lock-free per-frame local VRAM budget & usage snapshot (`QueryVideoMemoryInfo`).
//!
//! Refreshed once per frame on the present path (or periodic host sweep) so
//! worker threads and streaming/pool code can inspect [`figures`] and
//! [`over_target`] without calling into DXGI on hot paths.

use std::sync::atomic::{AtomicU64, Ordering};

use windows::Win32::Graphics::Dxgi::{
    DXGI_MEMORY_SEGMENT_GROUP_LOCAL, DXGI_QUERY_VIDEO_MEMORY_INFO, IDXGIAdapter3,
};

const MIN_HEADROOM: u64 = 256 * 1024 * 1024;
const MAX_HEADROOM: u64 = 512 * 1024 * 1024;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Figures {
    pub budget: u64,
    pub usage: u64,
    pub target: u64,
}

static BUDGET: AtomicU64 = AtomicU64::new(0);
static USAGE: AtomicU64 = AtomicU64::new(0);
static TARGET: AtomicU64 = AtomicU64::new(0);

#[inline]
pub(crate) fn compute_figures(budget: u64, usage: u64) -> Figures {
    let headroom = (budget / 16).clamp(MIN_HEADROOM, MAX_HEADROOM);
    Figures {
        budget,
        usage,
        target: budget.saturating_sub(headroom),
    }
}

#[inline]
fn store_figures(fig: Figures) {
    BUDGET.store(fig.budget, Ordering::Release);
    USAGE.store(fig.usage, Ordering::Release);
    TARGET.store(fig.target, Ordering::Release);
}

#[inline]
fn load_figures() -> Figures {
    Figures {
        budget: BUDGET.load(Ordering::Acquire),
        usage: USAGE.load(Ordering::Acquire),
        target: TARGET.load(Ordering::Acquire),
    }
}

pub fn refresh_frame_figures(adapter: &IDXGIAdapter3) -> Figures {
    let mut info = DXGI_QUERY_VIDEO_MEMORY_INFO::default();
    // SAFETY: `info` is stack-allocated and valid for the duration of the COM call.
    let ok = unsafe {
        adapter
            .QueryVideoMemoryInfo(0, DXGI_MEMORY_SEGMENT_GROUP_LOCAL, &mut info)
            .is_ok()
    };
    if !ok {
        return load_figures();
    }
    let fig = compute_figures(info.Budget, info.CurrentUsage);
    store_figures(fig);
    fig
}

#[inline]
pub fn figures() -> Figures {
    load_figures()
}

#[inline]
pub fn over_target() -> bool {
    let f = figures();
    f.target > 0 && f.usage > f.target
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn target_clamps_headroom_to_256_512_mib() {
        // 2 GiB -> budget/16 = 128 MiB -> clamped up to 256 MiB.
        let small = compute_figures(2 << 30, 1 << 30);
        assert_eq!(small.target, (2 << 30) - MIN_HEADROOM);

        // 6 GiB -> budget/16 = 384 MiB -> inside [256, 512] MiB.
        let mid = compute_figures(6 << 30, 3 << 30);
        assert_eq!(mid.target, (6 << 30) - (6 << 26));

        // 16 GiB -> budget/16 = 1 GiB -> clamped down to 512 MiB.
        let large = compute_figures(16 << 30, 12 << 30);
        assert_eq!(large.target, (16 << 30) - MAX_HEADROOM);
    }

    #[test]
    fn over_target_tracks_snapshot_threshold() {
        let prev = load_figures();
        store_figures(compute_figures(8 << 30, (8 << 30) - MAX_HEADROOM));
        assert!(!over_target());
        store_figures(compute_figures(8 << 30, (8 << 30) - MAX_HEADROOM + 1));
        assert!(over_target());
        store_figures(Figures::default());
        assert!(!over_target());
        store_figures(prev);
    }
}
