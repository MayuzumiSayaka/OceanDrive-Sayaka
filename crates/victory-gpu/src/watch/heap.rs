//! Small title allocations packed into write-watched private reservations.

use std::alloc::Layout;
use std::collections::BTreeMap;
use std::ptr::NonNull;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};

use super::{PrivateWatched, allocate_private_watched, free_private_watched, hold_private_watched};

const ARENA_BYTES: usize = 2 << 20;
const ARENA_HEADER: usize = 64;
const SHARDS: usize = 16;

static NEXT_SHARD: AtomicUsize = AtomicUsize::new(0);
thread_local! {
    static SHARD: usize = NEXT_SHARD.fetch_add(1, Ordering::Relaxed) % SHARDS;
}
static HEAPS: [Mutex<Heap>; SHARDS] = [const { Mutex::new(Heap { arenas: BTreeMap::new(), idle: None }) }; SHARDS];

struct Heap {
    arenas: BTreeMap<usize, Arena>,
    idle: Option<usize>,
}

struct Arena {
    owner: Arc<PrivateWatched>,
    free: BTreeMap<usize, usize>,
    tail: usize,
    pending: Vec<(usize, usize)>,
    live: usize,
}

impl Arena {
    fn take(&mut self, bytes: usize, align: usize) -> Option<usize> {
        // One owner here and one in the reservation registry. Any other
        // reference pins the arena for a command recording.
        if Arc::strong_count(&self.owner) == 2 {
            for (at, bytes) in std::mem::take(&mut self.pending) {
                self.give(at, bytes);
            }
        }
        let available = self.free.iter().find_map(|(&at, &len)| {
            let aligned = (at + align - 1) & !(align - 1);
            (aligned + bytes <= at + len).then_some((at, len, aligned))
        });
        let Some((at, len, aligned)) = available else {
            let aligned = (self.tail + align - 1) & !(align - 1);
            let end = aligned + bytes;
            if end > ARENA_BYTES {
                return None;
            }
            if aligned != self.tail {
                self.free.insert(self.tail, aligned - self.tail);
            }
            self.tail = end;
            self.live += 1;
            return Some(aligned);
        };
        self.free.remove(&at);
        if aligned != at {
            self.free.insert(at, aligned - at);
        }
        let end = aligned + bytes;
        if end != at + len {
            self.free.insert(end, at + len - end);
        }
        self.live += 1;
        Some(aligned)
    }

    fn give(&mut self, mut at: usize, mut bytes: usize) {
        if let Some((&before, &len)) = self.free.range(..=at).next_back()
            && before + len == at
        {
            self.free.remove(&before);
            at = before;
            bytes += len;
        }
        if let Some((&after, &len)) = self.free.range(at..).next()
            && at + bytes == after
        {
            self.free.remove(&after);
            bytes += len;
        }
        if at + bytes == self.tail {
            self.tail = at;
        } else {
            self.free.insert(at, bytes);
        }
    }
}

fn pooled_size(layout: Layout) -> Option<usize> {
    let bytes = layout.size().checked_next_multiple_of(layout.align())?;
    (layout.align() <= ARENA_BYTES / 2 && bytes <= ARENA_BYTES / 2).then_some(bytes)
}

/// Allocate title memory without losing CPU write notifications.
pub fn allocate_pooled_watched(layout: Layout) -> Option<NonNull<u8>> {
    allocate::<false>(layout)
}

/// Allocate zeroed title memory with the same write tracking and pin lifetime.
pub fn allocate_pooled_watched_zeroed(layout: Layout) -> Option<NonNull<u8>> {
    allocate::<true>(layout)
}

fn allocate<const ZEROED: bool>(layout: Layout) -> Option<NonNull<u8>> {
    // Dedicated reservations are already zeroed by Windows on commit.
    let Some(bytes) = pooled_size(layout) else {
        return allocate_private_watched(layout.size(), layout.align());
    };
    let memory = SHARD.with(|&shard| {
        let mut heap = HEAPS[shard].lock().unwrap_or_else(|e| e.into_inner());
        let available = heap.arenas.iter_mut().find_map(|(&base, arena)| {
            arena.take(bytes, layout.align()).map(|at| (base, at))
        });
        if let Some((base, at)) = available {
            if heap.idle == Some(base) {
                heap.idle = None;
            }
            return NonNull::new((base + at) as *mut u8);
        }
        let memory = allocate_private_watched(ARENA_BYTES, ARENA_BYTES)?;
        let base = memory.as_ptr() as usize;
        let owner = hold_private_watched(base, ARENA_BYTES).expect("new watched reservation");
        // SAFETY: the arena owns this header for its whole lifetime.
        unsafe { memory.as_ptr().cast::<usize>().write(shard) };
        let mut arena = Arena {
            owner,
            free: BTreeMap::new(),
            tail: ARENA_HEADER,
            pending: Vec::new(),
            live: 0,
        };
        // Pooled layouts fit in half an arena, including alignment padding.
        let at = arena.take(bytes, layout.align()).expect("pooled layout fits");
        heap.arenas.insert(base, arena);
        NonNull::new((base + at) as *mut u8)
    })?;
    if ZEROED {
        // SAFETY: this allocation owns layout.size() writable bytes and no
        // recording can still refer to a pooled block selected for reuse.
        unsafe { memory.as_ptr().write_bytes(0, layout.size()) };
    }
    Some(memory)
}

/// # Safety
/// The block must be a live allocation from allocate_pooled_watched with
/// the same layout, and must not be freed more than once.
pub unsafe fn free_pooled_watched(block: NonNull<u8>, layout: Layout) {
    let Some(bytes) = pooled_size(layout) else {
        // SAFETY: large layouts use the dedicated allocator above.
        unsafe { free_private_watched(block) };
        return;
    };
    let address = block.as_ptr() as usize;
    let base = address & !(ARENA_BYTES - 1);
    // SAFETY: every pooled block belongs to an arena with this owned header.
    let shard = unsafe { (base as *const usize).read() };
    let mut heap = HEAPS[shard].lock().unwrap_or_else(|e| e.into_inner());
    let arena = heap.arenas.get_mut(&base).expect("live pooled allocation");
    arena.live -= 1;
    let pinned = Arc::strong_count(&arena.owner) != 2;
    if pinned {
        arena.pending.push((address - base, bytes));
    } else {
        arena.give(address - base, bytes);
    }
    let empty = arena.live == 0;
    let retired = if empty && (pinned || heap.idle.is_some()) {
        heap.arenas.remove(&base)
    } else {
        if empty {
            heap.idle = Some(base);
        }
        None
    };
    drop(heap);
    if let Some(arena) = retired {
        // Removing the registry owner prevents new pins. Existing recordings
        // retain the reservation until their last use, just like dedicated
        // watched allocations.
        unsafe { free_private_watched(NonNull::new_unchecked(base as *mut u8)) };
        drop(arena);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zeroed_allocations_clear_recycled_bytes_without_clearing_pinned_objects() {
        let layout = Layout::from_size_align(1024, 256).unwrap();
        let keeper = allocate_pooled_watched(layout).unwrap();
        let first = allocate_pooled_watched(layout).unwrap();
        unsafe { first.as_ptr().write_bytes(77, layout.size()) };
        let before = super::super::private_revision(first.as_ptr() as usize, layout.size()).unwrap();
        unsafe { free_pooled_watched(first, layout) };
        let zeroed = allocate_pooled_watched_zeroed(layout).unwrap();
        assert_eq!(zeroed, first);
        assert!(unsafe { std::slice::from_raw_parts(zeroed.as_ptr(), layout.size()) }.iter().all(|&b| b == 0));
        assert_ne!(super::super::private_revision(zeroed.as_ptr() as usize, layout.size()), Some(before));

        let pin = hold_private_watched(zeroed.as_ptr() as usize, layout.size()).unwrap();
        unsafe {
            zeroed.as_ptr().write_bytes(91, layout.size());
            free_pooled_watched(zeroed, layout);
        }
        let during = allocate_pooled_watched_zeroed(layout).unwrap();
        assert_ne!(during, zeroed);
        assert!(unsafe { std::slice::from_raw_parts(during.as_ptr(), layout.size()) }.iter().all(|&b| b == 0));
        assert!(unsafe { std::slice::from_raw_parts(zeroed.as_ptr(), layout.size()) }.iter().all(|&b| b == 91));
        drop(pin);
        unsafe {
            free_pooled_watched(during, layout);
            free_pooled_watched(keeper, layout);
        }

        for layout in [
            Layout::from_size_align(ARENA_BYTES + 37, 64 << 10).unwrap(),
            Layout::from_size_align(37, ARENA_BYTES).unwrap(),
        ] {
            let block = allocate_pooled_watched_zeroed(layout).unwrap();
            assert_eq!(block.as_ptr() as usize % layout.align(), 0);
            assert!(unsafe { std::slice::from_raw_parts(block.as_ptr(), layout.size()) }.iter().all(|&b| b == 0));
            let before = super::super::private_revision(block.as_ptr() as usize, layout.size()).unwrap();
            unsafe { block.as_ptr().write_volatile(31) };
            assert_ne!(super::super::private_revision(block.as_ptr() as usize, layout.size()), Some(before));
            unsafe { free_pooled_watched(block, layout) };
        }
    }

    #[test]
    fn small_objects_share_pages_keep_alignment_and_report_cpu_writes() {
        let layout = Layout::from_size_align(48, 32).unwrap();
        let mut blocks = Vec::new();
        for i in 0..1000 {
            let block = allocate_pooled_watched(layout).unwrap();
            assert_eq!(block.as_ptr() as usize % layout.align(), 0);
            // SAFETY: each allocation contains layout.size() bytes.
            unsafe { block.as_ptr().write_bytes(i as u8, layout.size()) };
            blocks.push(block);
        }
        let base = blocks[0].as_ptr() as usize & !(ARENA_BYTES - 1);
        assert!(blocks.iter().all(|p| p.as_ptr() as usize & !(ARENA_BYTES - 1) == base));
        for (i, block) in blocks.iter().enumerate() {
            assert_eq!(unsafe { *block.as_ptr() }, i as u8);
        }
        let at = blocks[0].as_ptr() as usize;
        let before = super::super::private_revision(at, layout.size()).expect("watched pooled bytes");
        unsafe { blocks[0].as_ptr().write_volatile(91) };
        assert_ne!(super::super::private_revision(at, layout.size()), Some(before));
        for block in blocks {
            unsafe { free_pooled_watched(block, layout) };
        }
    }

    #[test]
    fn freed_suballocations_wait_for_recording_pins_before_reuse() {
        let layout = Layout::from_size_align(1024, 16).unwrap();
        let first = allocate_pooled_watched(layout).unwrap();
        let pin = hold_private_watched(first.as_ptr() as usize, layout.size()).unwrap();
        let keeper = allocate_pooled_watched(layout).unwrap();
        unsafe { free_pooled_watched(first, layout) };
        let during = allocate_pooled_watched(layout).unwrap();
        assert_ne!(during, first);
        drop(pin);
        let after = allocate_pooled_watched(layout).unwrap();
        assert_eq!(after, first);
        for block in [keeper, during, after] {
            unsafe { free_pooled_watched(block, layout) };
        }
    }

    #[test]
    fn mixed_layouts_keep_live_bytes_intact_across_fragmentation_and_pins() {
        let mut slots: Vec<Option<(NonNull<u8>, Layout, u8)>> = (0..128).map(|_| None).collect();
        let mut seed = 41u64;
        let mut pins = Vec::new();
        for step in 0..4000 {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1);
            let index = (seed >> 32) as usize % slots.len();
            if let Some((block, layout, byte)) = slots[index].take() {
                assert!(unsafe { std::slice::from_raw_parts(block.as_ptr(), layout.size()) }.iter().all(|&b| b == byte));
                unsafe { free_pooled_watched(block, layout) };
            } else {
                let layout = Layout::from_size_align((seed as usize >> 8) % 4096 + 1, 1 << (4 + (seed >> 24) % 8)).unwrap();
                let block = allocate_pooled_watched(layout).unwrap();
                assert_eq!(block.as_ptr() as usize % layout.align(), 0);
                let byte = (step % 251) as u8;
                unsafe { block.as_ptr().write_bytes(byte, layout.size()) };
                slots[index] = Some((block, layout, byte));
                if step == 512 {
                    pins.push(hold_private_watched(block.as_ptr() as usize, layout.size()).unwrap());
                }
            }
            if step == 3000 {
                pins.clear();
            }
        }
        for (block, layout, byte) in slots.into_iter().flatten() {
            assert!(unsafe { std::slice::from_raw_parts(block.as_ptr(), layout.size()) }.iter().all(|&b| b == byte));
            unsafe { free_pooled_watched(block, layout) };
        }
    }

    #[test]
    fn cross_thread_free_keeps_an_empty_arena_alive_until_its_last_pin() {
        let layout = Layout::from_size_align(128, 16).unwrap();
        let block = allocate_pooled_watched(layout).unwrap();
        let address = block.as_ptr() as usize;
        let pin = hold_private_watched(address, layout.size()).unwrap();
        unsafe { block.as_ptr().write_volatile(69) };
        std::thread::spawn(move || unsafe {
            free_pooled_watched(NonNull::new_unchecked(address as *mut u8), layout);
        }).join().unwrap();
        assert!(hold_private_watched(address, layout.size()).is_none());
        assert_eq!(unsafe { (address as *const u8).read_volatile() }, 69);
        drop(pin);
    }

    #[test]
    #[ignore = "allocator throughput benchmark"]
    fn pooled_allocator_throughput() {
        let layout = Layout::from_size_align(128, 16).unwrap();
        let run = |pooled: bool| {
            let began = std::time::Instant::now();
            for _ in 0..128 {
                let mut blocks = Vec::with_capacity(1024);
                for i in 0..1024 {
                    let pointer = if pooled {
                        allocate_pooled_watched(layout).unwrap().as_ptr()
                    } else {
                        unsafe { std::alloc::alloc(layout) }
                    };
                    assert!(!pointer.is_null());
                    unsafe { pointer.write_volatile(std::hint::black_box(i as u8)) };
                    blocks.push(pointer);
                }
                for pointer in blocks.into_iter().rev() {
                    if pooled {
                        unsafe { free_pooled_watched(NonNull::new_unchecked(pointer), layout) };
                    } else {
                        unsafe { std::alloc::dealloc(pointer, layout) };
                    }
                }
            }
            began.elapsed()
        };
        let baseline = run(false);
        let pooled = run(true);
        eprintln!("131072 allocations and frees, host heap {baseline:?}, watched pool {pooled:?}");
    }

    #[test]
    fn oversized_alignment_uses_a_dedicated_watched_reservation() {
        let layout = Layout::from_size_align(64, ARENA_BYTES).unwrap();
        let block = allocate_pooled_watched(layout).unwrap();
        assert_eq!(block.as_ptr() as usize % ARENA_BYTES, 0);
        assert!(hold_private_watched(block.as_ptr() as usize, layout.size()).is_some());
        unsafe { free_pooled_watched(block, layout) };
        assert!(hold_private_watched(block.as_ptr() as usize, layout.size()).is_none());
    }
}
