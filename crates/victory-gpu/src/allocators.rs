//! Per-thread, per-frame `ID3D12CommandAllocator` lease pool.
//!
//! Sequential command lists recorded by the same thread within a frame reuse
//! the thread's active allocator once closed; a second allocator is leased only
//! when a thread holds multiple lists open concurrently. Retired allocators
//! are reset and returned to the free pool only once their submission fence
//! completes.

use std::collections::{HashMap, VecDeque};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};

use windows::Win32::Graphics::Direct3D12::{
    D3D12_COMMAND_LIST_TYPE, D3D12_COMMAND_LIST_TYPE_COMPUTE, D3D12_COMMAND_LIST_TYPE_COPY,
    D3D12_COMMAND_LIST_TYPE_DIRECT, ID3D12CommandAllocator, ID3D12Device,
};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct ThreadKey(usize);

fn current_thread_key() -> ThreadKey {
    // Stable unique per-OS-thread token without allocating; address of a TLS byte.
    thread_local! {
        static TOKEN: u8 = 0;
    }
    ThreadKey(TOKEN.with(|b| (b as *const u8) as usize))
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct KindKey(i32);

impl From<D3D12_COMMAND_LIST_TYPE> for KindKey {
    fn from(value: D3D12_COMMAND_LIST_TYPE) -> Self {
        Self(value.0)
    }
}

struct Entry<A> {
    allocator: A,
    list_type: i32,
    frame_id: u64,
    in_use: bool,
    needs_reset: bool,
    retired_fence: u64,
}

/// Pure testable core managing allocator slots independent of D3D12 COM objects.
struct PoolCore<A> {
    entries: Vec<Entry<A>>,
    /// Currently closed (idle) allocator owned by `(thread, list_type)` for `frame_id`.
    thread_idle: HashMap<(ThreadKey, KindKey), usize>,
    /// Free allocators ready for reuse without waiting on a fence, keyed by `list_type`.
    free: HashMap<i32, VecDeque<usize>>,
    /// Allocators released with a pending GPU submission fence.
    retired: VecDeque<usize>,
}

impl<A> Default for PoolCore<A> {
    fn default() -> Self {
        Self {
            entries: Vec::new(),
            thread_idle: HashMap::new(),
            free: HashMap::new(),
            retired: VecDeque::new(),
        }
    }
}

impl<A: Clone> PoolCore<A> {
    fn reclaim_completed<E>(
        &mut self,
        completed_fence: u64,
        mut reset_fn: impl FnMut(&mut A) -> Result<(), E>,
    ) -> usize {
        let mut reclaimed = 0;
        let count = self.retired.len();
        for _ in 0..count {
            let Some(slot) = self.retired.pop_front() else {
                break;
            };
            let entry = &mut self.entries[slot];
            if entry.retired_fence <= completed_fence {
                if entry.needs_reset && reset_fn(&mut entry.allocator).is_err() {
                    self.retired.push_back(slot);
                    continue;
                }
                entry.needs_reset = false;
                self.free.entry(entry.list_type).or_default().push_back(slot);
                reclaimed += 1;
            } else {
                self.retired.push_back(slot);
            }
        }
        reclaimed
    }

    fn acquire<E>(
        &mut self,
        list_type: i32,
        frame_id: u64,
        completed_fence: u64,
        mut reset_fn: impl FnMut(&mut A) -> Result<(), E>,
        mut create_fn: impl FnMut(i32) -> Result<A, E>,
    ) -> Result<(usize, A), E> {
        let tkey = (current_thread_key(), KindKey(list_type));

        // 1. Reuse the calling thread's idle allocator for the same frame without resetting.
        if let Some(&slot) = self.thread_idle.get(&tkey) {
            let entry = &mut self.entries[slot];
            if !entry.in_use && entry.frame_id == frame_id && entry.list_type == list_type {
                self.thread_idle.remove(&tkey);
                entry.in_use = true;
                return Ok((slot, entry.allocator.clone()));
            }
            // Different frame: retire old thread-idle slot once frame advances.
            if let Some(old) = self.thread_idle.remove(&tkey) {
                let e = &mut self.entries[old];
                if e.needs_reset {
                    self.retired.push_back(old);
                } else {
                    self.free.entry(e.list_type).or_default().push_back(old);
                }
            }
        }

        // 2. Reclaim any retired allocators whose fences have landed.
        let _ = self.reclaim_completed(completed_fence, &mut reset_fn);

        // 3. Pop from the free list for `list_type`.
        if let Some(slot) = self.free.get_mut(&list_type).and_then(VecDeque::pop_front) {
            let entry = &mut self.entries[slot];
            if entry.needs_reset {
                reset_fn(&mut entry.allocator)?;
                entry.needs_reset = false;
            }
            entry.frame_id = frame_id;
            entry.in_use = true;
            return Ok((slot, entry.allocator.clone()));
        }

        // 4. Create a fresh allocator (first use or concurrent open list on same thread).
        let allocator = create_fn(list_type)?;
        let slot = self.entries.len();
        self.entries.push(Entry {
            allocator: allocator.clone(),
            list_type,
            frame_id,
            in_use: true,
            needs_reset: false,
            retired_fence: 0,
        });
        Ok((slot, allocator))
    }

    fn release(&mut self, slot: usize, list_type: i32, frame_id: u64, submit_fence: u64) {
        {
            let Some(entry) = self.entries.get_mut(slot) else {
                return;
            };
            entry.in_use = false;
            entry.needs_reset = true;
            if submit_fence == 0 {
                entry.frame_id = frame_id;
            } else {
                entry.retired_fence = submit_fence;
            }
        }

        if submit_fence == 0 {
            let tkey = (current_thread_key(), KindKey(list_type));
            if let Some(prev) = self.thread_idle.insert(tkey, slot)
                && prev != slot
            {
                let ty = self.entries[prev].list_type;
                self.free.entry(ty).or_default().push_back(prev);
            }
            return;
        }

        let tkey = (current_thread_key(), KindKey(list_type));
        if self.thread_idle.get(&tkey).copied() == Some(slot) {
            self.thread_idle.remove(&tkey);
        }
        self.retired.push_back(slot);
    }
}

pub struct Lease {
    pub allocator: ID3D12CommandAllocator,
    slot: usize,
    list_type: D3D12_COMMAND_LIST_TYPE,
    frame_id: u64,
}

impl Lease {
    #[inline]
    pub fn list_type(&self) -> D3D12_COMMAND_LIST_TYPE {
        self.list_type
    }
}

pub struct AllocatorPool {
    device: ID3D12Device,
    completed_fence: AtomicU64,
    core: Mutex<PoolCore<ID3D12CommandAllocator>>,
}

impl AllocatorPool {
    pub fn new(device: ID3D12Device) -> Self {
        Self {
            device,
            completed_fence: AtomicU64::new(0),
            core: Mutex::new(PoolCore::default()),
        }
    }

    /// Update the highest completed GPU fence value and return completed allocators to the free list.
    pub fn advance_completed(&self, completed_fence: u64) -> usize {
        self.completed_fence.fetch_max(completed_fence, Ordering::AcqRel);
        let mut core = self.core.lock().unwrap_or_else(|e| e.into_inner());
        core.reclaim_completed(completed_fence, |alloc| unsafe { alloc.Reset() })
    }

    /// Acquire an allocator not currently recording. Reuses the calling thread's
    /// active frame allocator if idle; otherwise pops a retired allocator whose
    /// fence has completed, or creates a new one.
    pub fn acquire(&self, list_type: D3D12_COMMAND_LIST_TYPE, frame_id: u64) -> Lease {
        let completed = self.completed_fence.load(Ordering::Acquire);
        let mut core = self.core.lock().unwrap_or_else(|e| e.into_inner());
        let device = &self.device;
        let (slot, allocator) = core
            .acquire(
                list_type.0,
                frame_id,
                completed,
                |alloc| unsafe { alloc.Reset() },
                |ty| unsafe {
                    let kind = match ty {
                        x if x == D3D12_COMMAND_LIST_TYPE_COMPUTE.0 => D3D12_COMMAND_LIST_TYPE_COMPUTE,
                        x if x == D3D12_COMMAND_LIST_TYPE_COPY.0 => D3D12_COMMAND_LIST_TYPE_COPY,
                        _ => D3D12_COMMAND_LIST_TYPE_DIRECT,
                    };
                    device.CreateCommandAllocator::<ID3D12CommandAllocator>(kind)
                },
            )
            .expect("ID3D12Device::CreateCommandAllocator failed");
        Lease {
            allocator,
            slot,
            list_type,
            frame_id,
        }
    }

    /// Mark the allocator no longer recording; pass `submit_fence = 0` when closed
    /// for same-thread sequential reuse before submission, or a non-zero submission
    /// fence so `Reset()` is deferred until that fence completes.
    pub fn release(&self, lease: Lease, submit_fence: u64) {
        let mut core = self.core.lock().unwrap_or_else(|e| e.into_inner());
        core.release(lease.slot, lease.list_type.0, lease.frame_id, submit_fence);
    }
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering as AOrdering};

    use super::*;

    #[derive(Clone, Debug)]
    struct MockAllocator {
        id: usize,
        resets: Arc<AtomicUsize>,
    }

    #[test]
    fn reuses_same_thread_frame_allocator_when_closed() {
        let mut core = PoolCore::<MockAllocator>::default();
        let next_id = AtomicUsize::new(0);
        let create = |_| -> Result<MockAllocator, ()> {
            Ok(MockAllocator {
                id: next_id.fetch_add(1, AOrdering::Relaxed),
                resets: Arc::new(AtomicUsize::new(0)),
            })
        };
        let reset = |a: &mut MockAllocator| -> Result<(), ()> {
            a.resets.fetch_add(1, AOrdering::Relaxed);
            Ok(())
        };

        let (s1, a1) = core.acquire(0, 7, 0, reset, create).unwrap();
        // Close for sequential reuse on the same thread & frame (submit_fence = 0).
        core.release(s1, 0, 7, 0);
        let (s2, a2) = core.acquire(0, 7, 0, reset, create).unwrap();

        assert_eq!(s1, s2);
        assert_eq!(a1.id, a2.id);
        assert_eq!(next_id.load(AOrdering::Relaxed), 1);
        assert_eq!(a1.resets.load(AOrdering::Relaxed), 0);
    }

    #[test]
    fn concurrent_lease_takes_second_allocator() {
        let mut core = PoolCore::<MockAllocator>::default();
        let next_id = AtomicUsize::new(0);
        let create = |_| -> Result<MockAllocator, ()> {
            Ok(MockAllocator {
                id: next_id.fetch_add(1, AOrdering::Relaxed),
                resets: Arc::new(AtomicUsize::new(0)),
            })
        };
        let reset = |a: &mut MockAllocator| -> Result<(), ()> {
            a.resets.fetch_add(1, AOrdering::Relaxed);
            Ok(())
        };

        let (s1, a1) = core.acquire(0, 1, 0, reset, create).unwrap();
        let (s2, a2) = core.acquire(0, 1, 0, reset, create).unwrap();
        assert_ne!(s1, s2);
        assert_ne!(a1.id, a2.id);
        assert_eq!(next_id.load(AOrdering::Relaxed), 2);
    }

    #[test]
    fn fence_gates_reset_and_reuse() {
        let mut core = PoolCore::<MockAllocator>::default();
        let next_id = AtomicUsize::new(0);
        let create = |_| -> Result<MockAllocator, ()> {
            Ok(MockAllocator {
                id: next_id.fetch_add(1, AOrdering::Relaxed),
                resets: Arc::new(AtomicUsize::new(0)),
            })
        };
        let reset = |a: &mut MockAllocator| -> Result<(), ()> {
            a.resets.fetch_add(1, AOrdering::Relaxed);
            Ok(())
        };

        let (s1, a1) = core.acquire(0, 5, 0, reset, create).unwrap();
        core.release(s1, 0, 5, 10);

        // Before fence 10 completes, cannot reuse slot 0; must allocate slot 1.
        assert_eq!(core.reclaim_completed(9, reset), 0);
        assert_eq!(a1.resets.load(AOrdering::Relaxed), 0);
        let (s2, _) = core.acquire(0, 5, 9, reset, create).unwrap();
        assert_ne!(s1, s2);

        // Once fence 10 completes, slot 0 is reset and returned to free list.
        assert_eq!(core.reclaim_completed(10, reset), 1);
        assert_eq!(a1.resets.load(AOrdering::Relaxed), 1);
        let (s3, a3) = core.acquire(0, 6, 10, reset, create).unwrap();
        assert_eq!(s3, s1);
        assert_eq!(a3.id, a1.id);
    }
}
