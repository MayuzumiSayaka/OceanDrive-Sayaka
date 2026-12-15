//! Upload memory for bytes the CPU sends to buffers in the card's memory.
//! A user cuts a piece of `n` bytes, writes the bytes into it, and queues a
//! copy out of it; the submission that takes the copy marks the piece taken
//! by its number. Pieces are cut from arenas of [`ARENA`] bytes, and an arena
//! is cut from again once nothing waits in it and the highest submission
//! that took a piece of it has finished. A piece of more than
//! [`ARENA_PIECE_MOST`] bytes is an upload buffer of its own, which the
//! caller retires once its copy is on a queue.
//!
//! Each user keeps its own [`Staging`] behind its own lock (the buffer
//! objects' uploads, `crate::shadow`; the fed heap, `crate::heapfeed`): the
//! arenas are written only under it.
//!
//! The lock protects the arenas; the host's call that makes upload memory is
//! made with no lock held, since the submitting thread waits for the users'
//! locks. So [`Staging::cut`] never makes memory: where no arena has room
//! and none is free, or the piece is a buffer of its own, it says what is
//! wanted ([`Want`]). The user lets its lock go, has it made
//! ([`Want::make`]), takes the lock again and cuts the piece from what was
//! made ([`Staging::cut_with`]). Arenas are only ever added: one made by a
//! thread that another thread's arena overtook meanwhile is a spare.
//!
//! What the users keep for it: a piece's bytes are read and its copy queued
//! in one section of the user's lock, the cut included, so that a later
//! copy holds later bytes whichever threads make them.

use std::collections::BTreeMap;
use std::sync::{Condvar, Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::ID3D12Resource;

use crate::host::host;

pub(crate) fn arena_shared_enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = crate::detile_gpu::parse_opt_out(std::env::var("VICTORY_UPLOAD_ARENA_SHARED").ok().as_deref());
        tracing::info!(enabled = on, "upload arena: VICTORY_UPLOAD_ARENA_SHARED");
        on
    })
}

pub(crate) struct RawArena {
    pub(crate) buffer: ID3D12Resource,
    pub(crate) data: *mut u8,
}
// SAFETY: `buffer` is free-threaded D3D12 resource and `data` is only written by its exclusive taker.
unsafe impl Send for RawArena {}

/// Single-flight + standby cache keyed by arena byte size, reusable across
/// `staging` (16 MiB) and `texevents` (32 MiB), and testable with synthetic handles.
struct SharedPool<T> {
    state: Mutex<SharedState<T>>,
    create_lock: Mutex<()>,
    prealloc_cv: Condvar,
}

struct SharedState<T> {
    standby: BTreeMap<u64, T>,
    pending_prealloc: Option<(u64, &'static str)>,
}

impl<T> Default for SharedPool<T> {
    fn default() -> Self {
        Self {
            state: Mutex::new(SharedState { standby: BTreeMap::new(), pending_prealloc: None }),
            create_lock: Mutex::new(()),
            prealloc_cv: Condvar::new(),
        }
    }
}

impl<T> SharedPool<T> {
    fn take_standby(&self, bytes: u64) -> Option<T> {
        self.state.lock().unwrap_or_else(|e| e.into_inner()).standby.remove(&bytes)
    }

    fn take_or_create(&self, bytes: u64, create: impl FnOnce() -> Option<T>) -> Option<T> {
        if let Some(hit) = self.take_standby(bytes) {
            return Some(hit);
        }
        let _guard = self.create_lock.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(hit) = self.take_standby(bytes) {
            return Some(hit);
        }
        create()
    }

    fn request_prealloc(&self, bytes: u64, name: &'static str) {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if s.standby.contains_key(&bytes) {
            return;
        }
        s.pending_prealloc = Some((bytes, name));
        self.prealloc_cv.notify_one();
    }

    fn store_if_empty(&self, bytes: u64, item: T) -> Option<T> {
        let mut s = self.state.lock().unwrap_or_else(|e| e.into_inner());
        if let std::collections::btree_map::Entry::Vacant(e) = s.standby.entry(bytes) {
            e.insert(item);
            None
        } else {
            Some(item)
        }
    }
}

fn shared_pool() -> &'static SharedPool<RawArena> {
    static POOL: OnceLock<SharedPool<RawArena>> = OnceLock::new();
    POOL.get_or_init(|| {
        let pool = SharedPool::default();
        let _ = std::thread::Builder::new().name("victory-arena-prealloc".into()).spawn(|| {
            let pool = shared_pool();
            loop {
                let job = {
                    let mut s = pool.state.lock().unwrap_or_else(|e| e.into_inner());
                    while s.pending_prealloc.is_none() {
                        s = pool.prealloc_cv.wait(s).unwrap_or_else(|e| e.into_inner());
                    }
                    s.pending_prealloc.take()
                };
                let Some((bytes, name)) = job else { continue };
                let has_already = pool.state.lock().unwrap_or_else(|e| e.into_inner()).standby.contains_key(&bytes);
                if has_already {
                    continue;
                }
                let _guard = pool.create_lock.lock().unwrap_or_else(|e| e.into_inner());
                let still_needed = !pool.state.lock().unwrap_or_else(|e| e.into_inner()).standby.contains_key(&bytes);
                if !still_needed {
                    continue;
                }
                if let Some(host) = host()
                    && let Some((buffer, data)) = host.upload_buffer(crate::hostmem::Pool::Upload, bytes)
                {
                    crate::host::name(&buffer, || name.into());
                    let spare = pool.store_if_empty(bytes, RawArena { buffer, data });
                    drop(spare);
                }
            }
        });
        pool
    })
}

pub(crate) fn prealloc_shared_arena(bytes: u64, name: &'static str) {
    if arena_shared_enabled() {
        shared_pool().request_prealloc(bytes, name);
    }
}

pub(crate) fn acquire_shared_arena(bytes: u64, name: &'static str, made: fn(bool, u64)) -> Option<RawArena> {
    let host = host()?;
    if !arena_shared_enabled() {
        let (buffer, data) = host.upload_buffer(crate::hostmem::Pool::Upload, bytes)?;
        crate::host::name(&buffer, || name.into());
        made(true, bytes);
        return Some(RawArena { buffer, data });
    }
    let pool = shared_pool();
    let res = pool.take_or_create(bytes, || {
        let (buffer, data) = host.upload_buffer(crate::hostmem::Pool::Upload, bytes)?;
        crate::host::name(&buffer, || name.into());
        made(true, bytes);
        Some(RawArena { buffer, data })
    });
    if res.is_some() {
        pool.request_prealloc(bytes, name);
    }
    res
}

/// Bytes of an upload arena.
const ARENA: u64 = 16 << 20;
/// An upload of more than this gets a buffer of its own.
const ARENA_PIECE_MOST: u64 = 4 << 20;
/// Maximum number of idle spare arenas retained per [`Staging`] after each sweep (#1403).
const MAX_IDLE_ARENAS: usize = 4;
const IDLE_MS: u64 = 5_000;

/// Upload memory cut for one upload: the CPU writes the piece, and the
/// copy of the submission that takes it reads it.
pub(crate) struct Piece {
    pub(crate) buffer: ID3D12Resource,
    /// Where the piece begins in `buffer`.
    pub(crate) offset: u64,
    /// Where the CPU writes it (`buffer`'s mapping at `offset`).
    pub(crate) data: *mut u8,
    /// The arena it was cut from; none for a buffer of its own.
    pub(crate) arena: Option<usize>,
}

/// One arena of upload memory.
struct Arena<B = ID3D12Resource> {
    buffer: B,
    data: *mut u8,
    /// Bytes cut since it was last (re)started.
    used: u64,
    usage: Usage,
}

#[derive(Default)]
struct Usage {
    /// Pieces cut and not yet taken by a submission.
    waiting: u32,
    /// The highest submission that took a piece of it: it is used again
    /// once that one has finished and nothing waits in it.
    sent_in: u64,
    idle_since: Option<u64>,
}

impl Usage {
    fn reusable(&self, finished: u64) -> bool {
        self.waiting == 0 && self.sent_in <= finished
    }

    fn expired(&mut self, finished: u64, now: u64) -> bool {
        self.reusable(finished) && now.saturating_sub(*self.idle_since.get_or_insert(now)) >= IDLE_MS
    }
}

/// A user's arenas.
pub(crate) struct Staging<B = ID3D12Resource> {
    // Keep indices stable while queued pieces still refer to them.
    arenas: Vec<Option<Arena<B>>>,
    /// The arena pieces are cut from now.
    current: Option<usize>,
    /// The name its arenas are given on the host.
    name: &'static str,
    /// Told of every upload buffer made: whether an arena, and its bytes.
    made: fn(bool, u64),
}

// SAFETY: the arenas' mappings are written only by the holder of the
// `Staging` (each user keeps it behind its own lock); D3D12 objects are
// free-threaded.
unsafe impl<B: Send> Send for Staging<B> {}

impl<B> Staging<B> {
    /// Takes spare arenas beyond [`MAX_IDLE_ARENAS`] or unused for [`IDLE_MS`].
    /// Keeps the current arena ready for the next cut. The caller drops the
    /// returned buffers outside its lock.
    pub(crate) fn trim(&mut self, finished: u64, now: u64) -> Vec<B> {
        let mut idle = 0usize;
        let mut released = Vec::new();
        for (i, slot) in self.arenas.iter_mut().enumerate() {
            if Some(i) == self.current {
                continue;
            }
            let Some(arena) = slot.as_mut() else {
                continue;
            };
            if arena.usage.reusable(finished) {
                if arena.usage.expired(finished, now) || idle >= MAX_IDLE_ARENAS {
                    released.push(slot.take().unwrap().buffer);
                } else {
                    idle += 1;
                }
            }
        }
        while self.arenas.last().is_some_and(Option::is_none) {
            self.arenas.pop();
        }
        if self.arenas.is_empty() && self.arenas.capacity() > MAX_IDLE_ARENAS {
            self.arenas.shrink_to_fit();
        }
        released
    }
}

impl Staging {
    /// No arenas yet. `name`: what its arenas are called on the host;
    /// `made`: told of each upload buffer made (whether an arena, bytes).
    pub(crate) const fn new(name: &'static str, made: fn(bool, u64)) -> Staging {
        Staging { arenas: Vec::new(), current: None, name, made }
    }

    /// Upload memory for `len` bytes: from an arena, or a buffer of its own
    /// over [`ARENA_PIECE_MOST`]. Makes nothing: where that takes upload
    /// memory not yet made, what is wanted, which the caller makes with its
    /// lock let go and cuts from with [`Staging::cut_with`].
    pub(crate) fn cut(&mut self, len: u64) -> Result<Piece, Want> {
        let (name, made) = (self.name, self.made);
        let want = |own| Want { len, own, name, made };
        if len > ARENA_PIECE_MOST {
            return Err(want(true));
        }
        let piece = len.max(1).next_multiple_of(16);
        if !self.has_room(piece) {
            let finished = crate::host::finished();
            let free = self
                .arenas
                .iter()
                .position(|a| a.as_ref().is_some_and(|a| a.usage.reusable(finished)));
            let Some(i) = free else {
                return Err(want(false));
            };
            self.arenas[i].as_mut().unwrap().used = 0;
            self.current = Some(i);
        }
        Ok(self.cut_current(piece))
    }

    /// Upload memory for `len` bytes from `made` (a [`Want`]'s, made with
    /// no lock held): a buffer of its own is the piece; an arena is added
    /// to the arenas, becomes the current one if that has no room for the
    /// piece, and the piece is cut from the current one. `Err(made)`, with
    /// nothing changed, where `made` cannot hold the piece (an arena for a
    /// piece over [`ARENA_PIECE_MOST`], a buffer of its own shorter than
    /// `len`): never for the `len` of the [`Want`] it was made for. The
    /// caller drops it with its lock let go.
    pub(crate) fn cut_with(&mut self, len: u64, made: Made) -> Result<Piece, Made> {
        if made.own {
            if made.len < len {
                return Err(made);
            }
            return Ok(Piece { buffer: made.buffer, offset: 0, data: made.data, arena: None });
        }
        if len > ARENA_PIECE_MOST {
            return Err(made);
        }
        let arena = Some(Arena { buffer: made.buffer, data: made.data, used: 0, usage: Usage::default() });
        let i = self.arenas.iter().position(Option::is_none).unwrap_or(self.arenas.len());
        if i == self.arenas.len() {
            self.arenas.push(arena);
        } else {
            self.arenas[i] = arena;
        }
        let piece = len.max(1).next_multiple_of(16);
        if !self.has_room(piece) {
            self.current = Some(i);
        }
        Ok(self.cut_current(piece))
    }

    /// [`Staging::cut_with`] of `made` where there is some and it holds the
    /// piece, else [`Staging::cut`]. What of `made` is not used stays in it,
    /// for the caller to drop with its lock let go.
    pub(crate) fn cut_from(&mut self, len: u64, made: &mut Option<Made>) -> Result<Piece, Want> {
        match made.take().map(|m| self.cut_with(len, m)) {
            Some(Ok(piece)) => Ok(piece),
            Some(Err(m)) => {
                *made = Some(m);
                self.cut(len)
            }
            None => self.cut(len),
        }
    }

    fn has_room(&self, piece: u64) -> bool {
        self.current.is_some_and(|i| self.arenas[i].as_ref().unwrap().used + piece <= ARENA)
    }

    /// A piece of `piece` bytes (on 16) from the current arena, which has
    /// room for it.
    fn cut_current(&mut self, piece: u64) -> Piece {
        let i = self.current.expect("an arena with room is current");
        let a = self.arenas[i].as_mut().unwrap();
        let at = a.used;
        let half = ARENA / 2;
        a.used += piece;
        a.usage.waiting += 1;
        a.usage.idle_since = None;
        if at < half && a.used >= half {
            prealloc_shared_arena(ARENA, self.name);
        }
        // SAFETY: inside the arena's mapping (`ARENA` bytes).
        Piece { buffer: a.buffer.clone(), offset: at, data: unsafe { a.data.add(at as usize) }, arena: Some(i) }
    }

    /// A piece cut from arena `arena` (a [`Piece`]'s) is taken by
    /// submission `number`: the arena is used again once that one has
    /// finished. Nothing for a buffer of its own.
    pub(crate) fn taken(&mut self, arena: Option<usize>, number: u64) {
        if let Some(i) = arena {
            let usage = &mut self.arenas[i].as_mut().unwrap().usage;
            usage.waiting = usage.waiting.saturating_sub(1);
            usage.sent_in = usage.sent_in.max(number);
        }
    }
}

/// Upload memory a [`Staging::cut`] wants made: an arena, or a buffer of
/// its own of `len` bytes.
pub(crate) struct Want {
    len: u64,
    own: bool,
    name: &'static str,
    made: fn(bool, u64),
}

impl Want {
    /// Makes it on the host, with no lock of the user's held (the host's
    /// call may wait). `None` if the host made no upload buffer.
    pub(crate) fn make(self) -> Option<Made> {
        let host = host()?;
        if !self.own {
            let RawArena { buffer, data } = acquire_shared_arena(ARENA, self.name, self.made)?;
            return Some(Made { buffer, data, own: false, len: ARENA });
        }
        let bytes = self.len;
        let (buffer, data) = host.upload_buffer(crate::hostmem::Pool::Upload, bytes)?;
        (self.made)(false, bytes);
        Some(Made { buffer, data, own: true, len: bytes })
    }
}

/// Upload memory made for a [`Want`], for [`Staging::cut_with`].
pub(crate) struct Made {
    buffer: ID3D12Resource,
    data: *mut u8,
    own: bool,
    len: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_spare_waits_for_every_piece_and_its_last_submission() {
        let mut usage = Usage { waiting: 1, sent_in: 12, idle_since: None };
        assert!(!usage.expired(12, 0));
        usage.waiting = 0;
        assert!(!usage.expired(11, 0));
        assert!(!usage.expired(12, 100));
        assert!(!usage.expired(12, 100 + IDLE_MS - 1));
        assert!(usage.expired(12, 100 + IDLE_MS));
    }

    #[test]
    fn trim_evicts_excess_idle_arenas_and_pops_trailing_none() {
        let make_arena = |id: usize, waiting: u32, sent_in: u64, idle_since: Option<u64>| {
            Some(Arena {
                buffer: id,
                data: std::ptr::null_mut(),
                used: ARENA,
                usage: Usage { waiting, sent_in, idle_since },
            })
        };
        let mut staging = Staging {
            arenas: vec![
                None,
                make_arena(1, 1, 5, Some(0)),
                make_arena(2, 0, 11, Some(0)),
                make_arena(3, 0, 5, Some(0)),
                make_arena(4, 0, 5, Some(0)),
                make_arena(5, 0, 5, Some(IDLE_MS)),
                make_arena(6, 0, 5, Some(IDLE_MS)),
                make_arena(7, 0, 5, Some(IDLE_MS)),
                make_arena(8, 0, 5, Some(IDLE_MS)),
                make_arena(9, 0, 5, Some(IDLE_MS)),
                make_arena(10, 0, 5, Some(IDLE_MS)),
                None,
            ],
            current: Some(3),
            name: "test upload",
            made: |_, _| {},
        };
        let released = staging.trim(10, IDLE_MS + 1);
        assert_eq!(released, vec![4, 9, 10]);
        assert_eq!(staging.arenas.len(), 9);
        assert!(staging.arenas[0].is_none());
        assert!(staging.arenas[4].is_none());
    }

    #[test]
    fn shared_pool_serializes_concurrent_creations_and_reuses_standby() {
        use std::sync::{
            Arc, Barrier,
            atomic::{AtomicUsize, Ordering},
        };
        let pool = Arc::new(SharedPool::<usize>::default());
        assert!(pool.store_if_empty(16, 42).is_none());
        assert_eq!(pool.store_if_empty(16, 99), Some(99));

        let creates = Arc::new(AtomicUsize::new(0));
        let barrier = Arc::new(Barrier::new(8));
        let handles: Vec<_> = (0..8)
            .map(|_| {
                let pool = pool.clone();
                let creates = creates.clone();
                let barrier = barrier.clone();
                std::thread::spawn(move || {
                    barrier.wait();
                    pool.take_or_create(16, || Some(creates.fetch_add(1, Ordering::SeqCst) + 100))
                        .unwrap()
                })
            })
            .collect();
        let results: Vec<usize> = handles.into_iter().map(|h| h.join().unwrap()).collect();
        assert!(results.contains(&42));
        assert_eq!(creates.load(Ordering::SeqCst), 7);
    }
}
