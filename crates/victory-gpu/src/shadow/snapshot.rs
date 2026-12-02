//! Private CPU references for GPU-written ranges. Offsets stay stable, but
//! untouched parts of a large buffer have no committed snapshot backing.

use std::ptr::NonNull;
use std::sync::atomic::{AtomicU64, Ordering};

use windows_sys::Win32::System::Memory::{
    MEM_COMMIT, MEM_RELEASE, MEM_RESERVE, PAGE_NOACCESS, PAGE_READWRITE, VirtualAlloc, VirtualFree,
};

const GRAIN: usize = 1 << 16;
static RESERVED: AtomicU64 = AtomicU64::new(0);
static COMMITTED: AtomicU64 = AtomicU64::new(0);

pub(super) struct Snapshot {
    at: NonNull<u8>,
    capacity: usize,
    pages: Vec<u64>,
    committed: usize,
}

// SAFETY: owns its private allocation. All access and transfer use the
// enclosing snapshot/pool locks; published landing pointers keep that owner.
unsafe impl Send for Snapshot {}

impl Snapshot {
    pub(super) fn new(n: usize) -> Self {
        let capacity = n.max(1).next_multiple_of(GRAIN);
        // SAFETY: reserve a private address range, initially inaccessible.
        let at = unsafe { VirtualAlloc(std::ptr::null(), capacity, MEM_RESERVE, PAGE_NOACCESS) }.cast::<u8>();
        let at = NonNull::new(at).unwrap_or_else(|| allocation_failed(capacity));
        RESERVED.fetch_add(capacity as u64, Ordering::Relaxed);
        Self { at, capacity, pages: vec![0; (capacity / GRAIN).div_ceil(64)], committed: 0 }
    }

    pub(super) fn capacity(&self) -> usize {
        self.capacity
    }

    pub(super) fn committed_bytes(&self) -> usize {
        self.committed
    }

    pub(super) fn as_ptr(&self) -> *const u8 {
        self.at.as_ptr()
    }

    pub(super) fn as_mut_ptr(&mut self) -> *mut u8 {
        self.at.as_ptr()
    }

    /// Called under the owner's lock before publishing pointers or writing
    /// any new declared range. Existing ranges remain committed until Drop.
    pub(super) fn prepare(&mut self, ranges: &[(usize, usize)]) {
        for &(from, to) in ranges {
            let end = to.div_ceil(GRAIN);
            let mut page = from / GRAIN;
            if from == to {
                continue;
            }
            while page < end {
                if self.pages[page / 64] & (1 << (page % 64)) != 0 {
                    page += 1;
                    continue;
                }
                let first = page;
                while page < end && self.pages[page / 64] & (1 << (page % 64)) == 0 {
                    page += 1;
                }
                let bytes = (page - first) * GRAIN;
                // SAFETY: the producer supplies offsets within this buffer;
                // grain rounding stays inside its rounded reservation.
                let at = unsafe { self.at.as_ptr().add(first * GRAIN) };
                let committed = unsafe { VirtualAlloc(at.cast(), bytes, MEM_COMMIT, PAGE_READWRITE) };
                if committed.is_null() {
                    allocation_failed(bytes);
                }
                for p in first..page {
                    self.pages[p / 64] |= 1 << (p % 64);
                }
                self.committed += bytes;
                COMMITTED.fetch_add(bytes as u64, Ordering::Relaxed);
            }
        }
    }
}

fn allocation_failed(bytes: usize) -> ! {
    std::alloc::handle_alloc_error(std::alloc::Layout::from_size_align(bytes, GRAIN).unwrap())
}

impl Drop for Snapshot {
    fn drop(&mut self) {
        // SAFETY: release exactly our original reservation after its last owner.
        unsafe { VirtualFree(self.at.as_ptr().cast(), 0, MEM_RELEASE) };
        RESERVED.fetch_sub(self.capacity as u64, Ordering::Relaxed);
        COMMITTED.fetch_sub(self.committed as u64, Ordering::Relaxed);
    }
}

pub(super) fn totals() -> (u64, u64) {
    (RESERVED.load(Ordering::Relaxed), COMMITTED.load(Ordering::Relaxed))
}

/// Retain only completed snapshots, with a strict committed-byte budget.
/// An oversized entry cannot displace smaller entries that fit.
pub(super) fn retain(pool: &mut Vec<Snapshot>, count: usize, limit: usize, pressured: bool) -> Vec<Snapshot> {
    pool.sort_by_key(|v| if pressured { v.committed_bytes() } else { usize::MAX - v.committed_bytes() });
    let mut total = 0;
    let mut kept = 0;
    for i in 0..pool.len() {
        let bytes = pool[i].committed_bytes();
        if kept < count && bytes <= limit - total {
            total += bytes;
            pool.swap(kept, i);
            kept += 1;
        }
    }
    pool.split_off(kept)
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::System::Memory::{MEMORY_BASIC_INFORMATION, VirtualQuery};

    #[test]
    fn sparse_snapshot_commits_only_declared_grains_and_keeps_offsets() {
        let mut snapshot = Snapshot::new(128 << 20);
        let base = snapshot.as_ptr();
        assert_eq!(snapshot.committed_bytes(), 0);
        snapshot.prepare(&[(7, 19), ((127 << 20) + 3, (127 << 20) + 10)]);
        assert_eq!(snapshot.committed_bytes(), 2 * GRAIN);
        assert_eq!(snapshot.as_ptr(), base);
        // SAFETY: both declared ranges were committed above; the gap is queried only.
        unsafe {
            snapshot.as_mut_ptr().add(7).write(0x5a);
            snapshot.as_mut_ptr().add((127 << 20) + 3).write(0xa5);
            assert_eq!(base.add(7).read(), 0x5a);
            assert_eq!(base.add((127 << 20) + 3).read(), 0xa5);
            let mut gap: MEMORY_BASIC_INFORMATION = std::mem::zeroed();
            assert_ne!(VirtualQuery(base.add(64 << 20).cast(), &mut gap, std::mem::size_of_val(&gap)), 0);
            assert_eq!(gap.State, MEM_RESERVE);
        }
        snapshot.prepare(&[(0, 23)]);
        assert_eq!(snapshot.committed_bytes(), 2 * GRAIN);
        // SAFETY: preparing an already committed grain preserves its contents.
        unsafe { assert_eq!(base.add(7).read(), 0x5a) };
    }

    #[test]
    fn overlapping_ranges_commit_once_including_partial_tail_and_empty_range() {
        let mut snapshot = Snapshot::new(4 * GRAIN + 1);
        snapshot.prepare(&[(1, 3 * GRAIN), (GRAIN, 2 * GRAIN), (4 * GRAIN, 4 * GRAIN + 1), (3 * GRAIN + 1, 3 * GRAIN + 1)]);
        assert_eq!(snapshot.committed_bytes(), 4 * GRAIN);
        snapshot.prepare(&[(0, 2 * GRAIN)]);
        assert_eq!(snapshot.committed_bytes(), 4 * GRAIN);
        // SAFETY: the final byte is in a declared, committed range.
        unsafe { snapshot.as_mut_ptr().add(4 * GRAIN).write(42) };
    }

    fn with_grains(grains: usize) -> Snapshot {
        let mut snapshot = Snapshot::new(128 << 20);
        snapshot.prepare(&[(0, grains * GRAIN)]);
        snapshot
    }

    #[test]
    fn pool_budget_skips_oversized_entry_and_preserves_reusable_backing() {
        let small = with_grains(1);
        let at = small.as_ptr();
        let mut pool = vec![with_grains(4), small, with_grains(2)];
        let gone = retain(&mut pool, 8, 3 * GRAIN, false);
        assert_eq!(gone.len(), 1);
        assert_eq!(pool.iter().map(Snapshot::committed_bytes).sum::<usize>(), 3 * GRAIN);
        let reused = pool.iter_mut().find(|v| v.as_ptr() == at).unwrap();
        reused.prepare(&[(5, 6)]);
        assert_eq!(reused.committed_bytes(), GRAIN);
        assert_eq!(reused.as_ptr(), at);
    }

    #[test]
    fn pressure_prefers_smaller_snapshots_and_enforces_count_and_byte_limits() {
        let mut pool = vec![with_grains(4), with_grains(1), with_grains(2)];
        let gone = retain(&mut pool, 1, 3 * GRAIN, true);
        assert_eq!(pool.len(), 1);
        assert_eq!(pool[0].committed_bytes(), GRAIN);
        assert_eq!(gone.len(), 2);
        assert_eq!(retain(&mut pool, 0, 0, true).len(), 1);
        assert!(pool.is_empty());
    }
}
