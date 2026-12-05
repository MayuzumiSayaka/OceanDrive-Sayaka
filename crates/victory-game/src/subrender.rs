//! Scalable parallel render-recording worker tables and TLS worker indexing.
//!
//! Titles compiled for fixed console hardware pre-size static per-worker (5)
//! and per-slot (6: render thread + 5 workers) tables. On high-core-count PCs,
//! relocating those tables to heap-allocated buffers and allocating TLS worker
//! indices above the built-in range removes the 5-worker bottleneck cleanly.

use std::sync::atomic::{AtomicU8, Ordering};

pub const BUILTIN_WORKERS: usize = 5;
pub const BUILTIN_SLOTS: usize = 6;

/// Heap-allocated per-worker and per-slot tables sized for `total_workers`.
#[derive(Debug)]
pub struct SubrenderTables {
    total_workers: usize,
    per_worker: Vec<u64>,
    per_slot: Vec<u64>,
    next_worker_index: AtomicU8,
}

impl SubrenderTables {
    pub fn new(total_workers: usize) -> Self {
        let workers = total_workers.max(BUILTIN_WORKERS);
        let slots = workers + 1;
        Self {
            total_workers: workers,
            per_worker: vec![0; workers],
            per_slot: vec![0; slots],
            next_worker_index: AtomicU8::new(BUILTIN_WORKERS as u8),
        }
    }

    /// Relocate existing built-in 5-worker / 6-slot entries into the enlarged tables.
    pub fn migrate_builtin(&mut self, old_workers: &[u64; BUILTIN_WORKERS], old_slots: &[u64; BUILTIN_SLOTS]) {
        self.per_worker[..BUILTIN_WORKERS].copy_from_slice(old_workers);
        self.per_slot[..BUILTIN_SLOTS].copy_from_slice(old_slots);
    }

    /// Assign an unused TLS worker-index byte past the built-in `[0..5)` workers
    /// without colliding with slot `0` (the main render thread) or workers `1..=5`.
    pub fn allocate_extra_worker_index(&self) -> Option<u8> {
        loop {
            let cur = self.next_worker_index.load(Ordering::Acquire);
            if usize::from(cur) >= self.total_workers {
                return None;
            }
            if self
                .next_worker_index
                .compare_exchange_weak(cur, cur + 1, Ordering::AcqRel, Ordering::Acquire)
                .is_ok()
            {
                return Some(cur);
            }
        }
    }

    /// Slot index for a worker index (`slot = worker + 1`, slot `0` reserved for render thread).
    #[inline]
    pub const fn slot_for_worker(worker_index: u8) -> usize {
        (worker_index as usize) + 1
    }

    #[inline]
    pub fn worker_count(&self) -> usize {
        self.total_workers
    }

    #[inline]
    pub fn slot_count(&self) -> usize {
        self.per_slot.len()
    }

    #[inline]
    pub fn per_worker_ptr(&mut self) -> *mut u64 {
        self.per_worker.as_mut_ptr()
    }

    #[inline]
    pub fn per_slot_ptr(&mut self) -> *mut u64 {
        self.per_slot.as_mut_ptr()
    }
}

/// Recommended worker thread count for host logical cores, honoring `VICTORY_SUBRENDER_THREADS`.
pub fn desired_worker_count() -> usize {
    if let Some(n) = std::env::var("VICTORY_SUBRENDER_THREADS")
        .ok()
        .and_then(|v| v.trim().parse::<usize>().ok())
    {
        return n.clamp(BUILTIN_WORKERS, 32);
    }
    let hw = std::thread::available_parallelism().map_or(8, |n| n.get());
    (hw / 2).clamp(BUILTIN_WORKERS, 16)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocates_non_colliding_worker_indices_past_builtin_slots() {
        let mut tables = SubrenderTables::new(12);
        let old_w = [11, 22, 33, 44, 55];
        let old_s = [100, 101, 102, 103, 104, 105];
        tables.migrate_builtin(&old_w, &old_s);
        assert_eq!(&tables.per_worker[..BUILTIN_WORKERS], &old_w);
        assert_eq!(&tables.per_slot[..BUILTIN_SLOTS], &old_s);

        let mut assigned = Vec::new();
        while let Some(idx) = tables.allocate_extra_worker_index() {
            assert!(usize::from(idx) >= BUILTIN_WORKERS);
            assert!(SubrenderTables::slot_for_worker(idx) >= BUILTIN_SLOTS);
            assigned.push(idx);
        }
        assert_eq!(assigned, vec![5, 6, 7, 8, 9, 10, 11]);
    }
}
