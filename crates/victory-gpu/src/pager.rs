//! The layer's allocator of streamed memory, in place of the title's pager.
//!
//! **What it replaces.** The title's pager hands streamed resources
//! address ranges in two windows (A for the CPU, B for the GPU) and
//! maps pool pages under them with page-mapping calls on its own copy
//! queue. Here the windows are one
//! arena of ordinary title memory, write-watched like any plain reservation
//! (`crate::watch`), and nothing is mapped or unmapped in it: the
//! front end replaces the pager's entry points whole (`apps/victory`
//! `hooks::stream_pager`) and they call this module. `xmem_pager_init`
//! publishes the arena as both windows, so every address the title derives
//! from them (window B to A and back) is the arena address itself; the
//! title's own windows stay reserved and idle.
//!
//! **The arena.** A reservation of the window's size in the title's own
//! window's address range, made by the runtime as the title's plain
//! reservations are (`victory_hle` xmem `XMemVirtualAlloc`, registered in
//! `crate::regions`). A block commits just the prefix covering its chunk,
//! rounded to 64 KiB. Empty small pages and returned blocks can stay
//! committed in a bounded per-order LIFO warm pool until reused or evicted,
//! avoiding synchronous `VirtualAlloc`/`VirtualFree` churn and OS zero-faults
//! under the pager lock during open-world streaming. An evicted block rejoins
//! the buddy allocator only after its off-lock `VirtualFree(MEM_DECOMMIT)`
//! completes.
//!
//! **The shapes.** As the title's pager hands them out:
//! - A chunk of over 61441 bytes gets a block of its own: 64 KiB pages, a
//!   power of two of them, aligned to the block's size, from a buddy
//!   allocator over the arena's pages ([`Buddy`]). Prefers the newest warm
//!   block of that order, then the lowest free address that fits.
//! - A smaller chunk gets 4 KiB slots in a small page (one 64 KiB page of 16
//!   slots); a chunk of the CPU (a resource map's virtual chunk) and one of
//!   the GPU (a physical chunk) never share a page. The first run of free
//!   slots that fits is taken, in the lowest page that has one.
//! - A map with a page count (`small_pages`, the trim of its last virtual
//!   chunk) gives back all of that chunk but its first slots: its page
//!   becomes a small page whose first `small_pages` slots stay handed out.
//!
//! **The budget.** The title's counter `g_mem_stream_pool_used` is kept as
//! the title's pager keeps it, under the title's own lock
//! (`g_xmem_pager_lock`, through the title's lock functions): a block adds
//! its chunk's size rounded to 64 KiB at the map's success, a new small
//! page adds 64 KiB, a small page emptied takes it back. A map whose
//! estimate does not fit under `g_mem_stream_pool_budget` is refused and
//! sets `g_mem_stream_starved`; a new small page is refused when the
//! counter stands at the budget. The peak is kept.
//!
//! **Reads in flight.** A block or emptied small page that a storage read
//! still writes (`IN_FLIGHT`) rests until the read completes, and is never
//! cached, decommitted, or recycled before then.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::atomic::{
    AtomicU64, AtomicUsize,
    Ordering::{self, Relaxed},
};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::Duration;

/// The pager's page and a small page's slot.
pub const PAGE: usize = 64 << 10;
const SLOT: usize = 4 << 10;
/// The smallest chunk that gets a block of its own (the title's
/// `xmem_pager_alloc_resource_map`: a chunk of 0 to 61441 bytes gets slots).
const BIG: u64 = 61442;
/// Orders of the buddy allocator: blocks of 1 to 2^MAX_ORDER pages.
const MAX_ORDER: usize = 20;

// Bounded per-order LIFO warm pool + off-lock decommits (adapted from
// ExzoTikStyle's larpcity/larp#6758 and skuza-oss/vodka v0.7.4).
/// Maximum committed bytes retained in the per-order warm LIFO pool under healthy headroom.
const WARM_CAP_NORMAL: u64 = 512 << 20;
/// Reduced warm pool cap when system commit headroom drops below [`HEADROOM_LOW`].
const WARM_CAP_LOW: u64 = 128 << 20;
/// Warm pool cap when system commit headroom drops below [`HEADROOM_CRITICAL`] or RAM is tight.
const WARM_CAP_CRITICAL: u64 = 0;
const HEADROOM_LOW: u64 = 6 << 30;
const HEADROOM_CRITICAL: u64 = 3 << 30;
const PHYS_RAM_CRITICAL: u64 = 2 << 30;
const HEADROOM_REFRESH: Duration = Duration::from_millis(250);
const MAX_RECLAIM_RETRIES: usize = 2;

static ARENA_GEN: AtomicU64 = AtomicU64::new(0);
static ARENA_LIFECYCLE: Mutex<()> = Mutex::new(());
/// Absolute committed pages that outlived their arena (in-flight storage
/// writes or failed decommits). Only an overlapping reservation adopts them.
static RETIRED_PAGES: Mutex<BTreeSet<usize>> = Mutex::new(BTreeSet::new());
static ACTIVE_DECOMMITS: AtomicUsize = AtomicUsize::new(0);
static DECOMMIT_WAIT: Mutex<()> = Mutex::new(());
static DECOMMIT_CV: Condvar = Condvar::new();
static WARM_CAP_CACHE: Mutex<Option<std::time::Instant>> = Mutex::new(None);
static LAST_WARM_CAP: AtomicU64 = AtomicU64::new(WARM_CAP_NORMAL);

#[cfg(test)]
static TEST_HEADROOM: AtomicU64 = AtomicU64::new(u64::MAX);

fn available_headroom() -> Option<(u64, u64)> {
    use windows_sys::Win32::System::SystemInformation::{GlobalMemoryStatusEx, MEMORYSTATUSEX};
    let mut status = MEMORYSTATUSEX {
        dwLength: size_of::<MEMORYSTATUSEX>() as u32,
        ..Default::default()
    };
    // SAFETY: `dwLength` names the size of the writable output structure.
    (unsafe { GlobalMemoryStatusEx(&mut status) } != 0)
        .then_some((status.ullAvailPageFile, status.ullAvailPhys))
}

fn warm_cap_for_headroom(commit_headroom: Option<u64>, phys_headroom: Option<u64>) -> u64 {
    if phys_headroom.is_some_and(|p| p < PHYS_RAM_CRITICAL) {
        return WARM_CAP_CRITICAL;
    }
    match commit_headroom {
        None => WARM_CAP_NORMAL,
        Some(h) if h < HEADROOM_CRITICAL => WARM_CAP_CRITICAL,
        Some(h) if h < HEADROOM_LOW => WARM_CAP_LOW,
        Some(_) => WARM_CAP_NORMAL,
    }
}

fn configured_warm_cap() -> u64 {
    static LIMIT: OnceLock<u64> = OnceLock::new();
    *LIMIT.get_or_init(|| {
        std::env::var("VICTORY_ARENA_KEEP")
            .ok()
            .and_then(|v| v.trim().parse::<u64>().ok())
            .map_or(WARM_CAP_NORMAL, |mb| mb.saturating_mul(1 << 20))
    })
}

/// Sampled before acquiring either pager lock. Contenders reuse the last
/// sample instead of waiting on a system query.
fn cached_warm_cap() -> u64 {
    #[cfg(test)]
    {
        let headroom = TEST_HEADROOM.load(Relaxed);
        if headroom != u64::MAX {
            return warm_cap_for_headroom(Some(headroom), None);
        }
    }
    let limit = configured_warm_cap();
    if limit == 0 {
        return 0;
    }
    if let Ok(mut checked) = WARM_CAP_CACHE.try_lock() {
        let now = std::time::Instant::now();
        if checked.is_none_or(|last| now.saturating_duration_since(last) >= HEADROOM_REFRESH) {
            let (commit, phys) = match available_headroom() {
                Some((c, p)) => (Some(c), Some(p)),
                None => (None, None),
            };
            let cap = warm_cap_for_headroom(commit, phys);
            LAST_WARM_CAP.store(cap, Relaxed);
            *checked = Some(now);
        }
    }
    LAST_WARM_CAP.load(Relaxed).min(limit)
}

#[derive(Clone, Copy, Debug)]
struct PendingDecommit {
    page: u32,
    order: Option<usize>,
    committed: u32,
}

fn retire_pages(base: usize, page: u32, committed: u32) {
    let start = base + page as usize * PAGE;
    let mut retired = RETIRED_PAGES.lock().unwrap_or_else(|e| e.into_inner());
    retired.extend((0..committed).map(|i| start + i as usize * PAGE));
}

struct DecommitGuard;

impl DecommitGuard {
    fn acquire() -> Self {
        ACTIVE_DECOMMITS.fetch_add(1, Ordering::AcqRel);
        Self
    }
}

impl Drop for DecommitGuard {
    fn drop(&mut self) {
        if ACTIVE_DECOMMITS.fetch_sub(1, Ordering::AcqRel) == 1 {
            let _guard = DECOMMIT_WAIT.lock().unwrap_or_else(|e| e.into_inner());
            DECOMMIT_CV.notify_all();
        }
    }
}

fn wait_pending_decommits() {
    if ACTIVE_DECOMMITS.load(Ordering::Acquire) == 0 {
        return;
    }
    let mut guard = DECOMMIT_WAIT.lock().unwrap_or_else(|e| e.into_inner());
    while ACTIVE_DECOMMITS.load(Ordering::Acquire) != 0 {
        guard = DECOMMIT_CV.wait(guard).unwrap_or_else(|e| e.into_inner());
    }
}

struct PendingBatch {
    base: usize,
    arena_gen: u64,
    items: Vec<PendingDecommit>,
    _guard: DecommitGuard,
}

#[derive(Default)]
struct WarmPool {
    by_order: [VecDeque<WarmBlock>; MAX_ORDER + 1],
    next_age: u64,
    bytes: u64,
}

struct WarmBlock {
    page: u32,
    committed: u32,
    age: u64,
}

impl WarmPool {
    fn push(&mut self, page: u32, order: usize, committed: u32) {
        debug_assert!((1..=1 << order).contains(&committed));
        self.by_order[order].push_back(WarmBlock { page, committed, age: self.next_age });
        self.next_age += 1;
        self.bytes += u64::from(committed) * PAGE as u64;
    }

    fn pop_for(&mut self, order: usize) -> Option<WarmBlock> {
        let block = self.by_order[order].pop_back()?;
        self.bytes -= u64::from(block.committed) * PAGE as u64;
        Some(block)
    }

    fn evict_oldest(&mut self, pending: &mut Vec<PendingDecommit>) -> bool {
        // Only the 21 queue heads can be oldest, independent of pool size.
        let Some((_, order)) = self
            .by_order
            .iter()
            .enumerate()
            .filter_map(|(order, q)| Some((q.front()?.age, order)))
            .min()
        else {
            return false;
        };
        let block = self.by_order[order].pop_front().unwrap();
        self.bytes -= u64::from(block.committed) * PAGE as u64;
        pending.push(PendingDecommit { page: block.page, order: Some(order), committed: block.committed });
        add(WARM_EVICTED, 1);
        true
    }

    fn evict_over(&mut self, cap: u64, pending: &mut Vec<PendingDecommit>) {
        while self.bytes > cap {
            if !self.evict_oldest(pending) {
                break;
            }
        }
    }
}

/// Decommits pending blocks outside both `STATE` and `Locked`, then briefly
/// locks `STATE` to return buddy-owned blocks if the same arena generation is
/// still open. Keeping `_guard` alive until all `VirtualFree` calls finish
/// blocks `clear_arena`/`open` from reusing the range.
fn finish_decommits(batch: Option<PendingBatch>) {
    let Some(mut batch) = batch else {
        return;
    };
    for item in &mut batch.items {
        if State::decommit_at(batch.base, item.page, item.committed) {
            item.committed = 0;
        }
    }
    let mut g = state();
    let Some(st) = g.as_mut().filter(|s| s.arena_gen == batch.arena_gen && s.base == batch.base) else {
        drop(g);
        for item in batch.items {
            if item.committed != 0 {
                retire_pages(batch.base, item.page, item.committed);
            }
        }
        return;
    };
    for item in batch.items {
        if let Some(order) = item.order {
            if item.committed == 0 {
                st.buddy.give(item.page, order);
                continue;
            }
        } else if let Some((page, order, prefix)) = st.trimming.remove(&item.page).flatten() {
            // The prefix was freed during an off-lock retry. Reunite it
            // with any tail still committed before making it reusable.
            st.give(page, order, prefix + item.committed);
            st.warm.evict_over(st.warm_cap, &mut st.pending_decommits);
            continue;
        }
        if item.committed != 0 {
            st.pending_decommits.push(item);
        }
    }
}

/// Where the title keeps what the allocator works with: offsets resolved to
/// addresses in its image.
#[derive(Clone, Copy, Debug)]
pub struct Title {
    /// `g_xmem_pager_lock` and the title's functions that take and give
    /// it (`fn(&lock)`).
    pub lock: usize,
    pub lock_fn: usize,
    pub unlock_fn: usize,
    /// `g_mem_stream_pool_used`, `g_mem_stream_pool_budget` (eight bytes
    /// each), `g_mem_stream_starved` (a byte) and the peak of the used
    /// count (eight bytes).
    pub used: usize,
    pub budget: usize,
    pub starved: usize,
    pub peak: usize,
    /// `g_mem_stream_category_budgets`: [`CATEGORIES`] budgets of eight
    /// bytes each.
    pub categories: usize,
}

/// The title's streaming categories, each with a budget of its own.
const CATEGORIES: usize = 10;

/// Where the title keeps the allocator's lock and counters ([`install`]).
static TITLE: OnceLock<Title> = OnceLock::new();
/// The pool budget the launch asked for, in bytes; 0 for the title's own
/// ([`install`], [`lower_budget`]).
static ASKED: AtomicU64 = AtomicU64::new(0);
/// Whether a storage read the layer serves, not finished, writes `[at, at +
/// len)` (`victory_hle` dstorage `destination_in_flight`).
static IN_FLIGHT: OnceLock<fn(usize, usize) -> bool> = OnceLock::new();

/// Writers hold `ARENA_LIFECYCLE`. Keeps the odd interval to two stores so
/// readers never spin on a lock, storage request, or host memory operation.
struct ArenaPublication {
    sequence: AtomicU64,
    base: AtomicUsize,
    reserved: AtomicUsize,
}

impl ArenaPublication {
    const fn new() -> Self {
        Self {
            sequence: AtomicU64::new(0),
            base: AtomicUsize::new(0),
            reserved: AtomicUsize::new(0),
        }
    }

    fn publish(&self, base: usize, reserved: usize) {
        self.sequence.fetch_add(1, Ordering::SeqCst);
        self.base.store(base, Ordering::SeqCst);
        self.reserved.store(reserved, Ordering::SeqCst);
        self.sequence.fetch_add(1, Ordering::SeqCst);
    }

    fn window(&self) -> (usize, usize) {
        loop {
            let before = self.sequence.load(Ordering::SeqCst);
            if before & 1 == 0 {
                let base = self.base.load(Ordering::SeqCst);
                let reserved = self.reserved.load(Ordering::SeqCst);
                if before == self.sequence.load(Ordering::SeqCst) {
                    return (base, reserved);
                }
            }
            std::hint::spin_loop();
        }
    }

    fn arena(&self) -> (usize, usize) {
        let (base, reserved) = self.window();
        (base, reserved / PAGE * PAGE)
    }
}

static ARENA: ArenaPublication = ArenaPublication::new();

/// Whether any of `[at, at + len)` lies in the address range of streamed memory: the
/// reservation published as the pager's windows, `[base, base + its size)` as the title tests
/// an address against them (false before [`open`]).
pub(crate) fn meets_window(at: u64, len: u64) -> bool {
    let (base, size) = ARENA.window();
    let (base, size) = (base as u64, size as u64);
    size != 0 && at < base + size && base < at.saturating_add(len.max(1))
}

/// Whether `[at, at + len)` lies in the arena (none before [`open`]).
pub(crate) fn in_arena(at: usize, len: usize) -> bool {
    let (base, size) = ARENA.arena();
    size != 0 && at >= base && at.checked_add(len).is_some_and(|end| end <= base + size)
}

/// The front end replaced the pager's entry points; `title` is where the
/// title keeps its lock and counters, `in_flight` whether a storage read
/// still writes a range, `budget` the pool budget the launch asked for in
/// place of the title's ([`lower_budget`]). Call before the title runs.
pub fn install(title: Title, in_flight: fn(usize, usize) -> bool, budget: Option<u64>) {
    let _ = TITLE.set(title);
    let _ = IN_FLIGHT.set(in_flight);
    ASKED.store(budget.unwrap_or(0), Relaxed);
}

/// The budget the launch asked for (`victory run --stream-budget`) takes
/// the place of the title's, with the category budgets lowered in its ratio.
fn lower_budget() {
    let asked = ASKED.load(Relaxed) & !0xFFFF;
    if asked == 0 {
        return;
    }
    let t = title();
    // SAFETY: the title's pool budget, eight bytes in its mapped image.
    let own = unsafe { (t.budget as *const u64).read_volatile() };
    if own == 0 || asked >= own {
        tracing::warn!(
            asked_mb = asked >> 20,
            title_mb = own >> 20,
            "streamed memory: the budget asked for (--stream-budget) is not below the title's, which stays"
        );
        return;
    }
    let mut categories = [[0u64; 2]; CATEGORIES];
    for (i, c) in categories.iter_mut().enumerate() {
        let at = (t.categories + i * 8) as *mut u64;
        // SAFETY: the title's ten budgets, eight bytes each, in its mapped image.
        unsafe {
            c[0] = at.read_volatile();
            c[1] = ((u128::from(c[0]) * u128::from(asked) / u128::from(own)) as u64) & !0xFFFF;
            at.write_volatile(c[1]);
        }
    }
    // SAFETY: the title's pool budget, as above.
    unsafe { (t.budget as *mut u64).write_volatile(asked) };
    let mb = |i: usize| categories.iter().map(|c| format!("{:.1}", c[i] as f64 / 1048576.0)).collect::<Vec<_>>().join(", ");
    tracing::info!(
        "streamed memory: the title's pool budget lowered from {} MB to {} MB (--stream-budget), its category budgets from {} MB to {} MB",
        own >> 20,
        asked >> 20,
        mb(0),
        mb(1)
    );
}

fn arena_pages(len: usize) -> Option<u32> {
    let pages = u32::try_from(len / PAGE).ok()?;
    (pages > 0).then_some(pages)
}

fn close_current_arena_locked(_lifecycle: &std::sync::MutexGuard<'_, ()>) {
    let prev = {
        let mut g = state();
        ARENA.publish(0, 0);
        g.take()
    };
    drop(prev);
    wait_pending_decommits();
}

fn clear_arena() {
    let lifecycle = ARENA_LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
    close_current_arena_locked(&lifecycle);
}

/// The arena `[base, base + len)` was reserved (in place of
/// `xmem_pager_init`): hand-outs come from it from now on.
pub fn open(base: usize, len: usize) {
    let Some(pages) = base.checked_add(len).and_then(|_| arena_pages(len)) else {
        tracing::error!(
            base = format_args!("{base:#x}"),
            len = format_args!("{len:#x}"),
            "streamed memory: the pager arena is empty, exceeds the address space, or exceeds the page limit; it stays closed"
        );
        clear_arena();
        return;
    };
    let lifecycle = ARENA_LIFECYCLE.lock().unwrap_or_else(|e| e.into_inner());
    close_current_arena_locked(&lifecycle);
    {
        let mut g = state();
        *g = Some(State::new(base, pages));
        ARENA.publish(base, len);
    }
    drop(lifecycle);
    lower_budget();
    tracing::debug!(
        base = format_args!("{base:#x}"),
        len = format_args!("{:#x}", pages as usize * PAGE),
        warm_cap_mb = configured_warm_cap() >> 20,
        "streamed memory: the layer's allocator serves the pager's hand-outs from this arena (both of the pager's \
         windows)"
    );
    // A structure buffer made before the range was known may meet it (counted).
    crate::rt::window_opened(base as u64, len as u64);
}

/// The arena of `len` bytes could not be reserved: the pager's windows
/// stay unset (said).
pub fn not_reserved(len: usize) {
    clear_arena();
    tracing::error!(
        len = format_args!("{len:#x}"),
        "streamed memory: the arena could not be reserved; the pager's windows stay unset"
    );
}

fn title() -> &'static Title {
    TITLE.get().expect("the allocator is installed before the title runs")
}

/// The title's lock, held while this lives.
struct Locked(&'static Title);

impl Locked {
    fn take() -> Locked {
        let t = title();
        // SAFETY: the title's lock function on its lock, as its pager calls it.
        let lock: extern "system" fn(usize) = unsafe { std::mem::transmute(t.lock_fn) };
        lock(t.lock);
        Locked(t)
    }
}

impl Drop for Locked {
    fn drop(&mut self) {
        // SAFETY: as above.
        let unlock: extern "system" fn(usize) = unsafe { std::mem::transmute(self.0.unlock_fn) };
        unlock(self.0.lock);
    }
}

impl Locked {
    fn used(&self) -> u64 {
        // SAFETY: the title's counter, eight bytes in its image; written
        // under the lock this holds.
        unsafe { (self.0.used as *const u64).read_volatile() }
    }
    fn set_used(&self, v: u64) {
        // SAFETY: as above.
        unsafe { (self.0.used as *mut u64).write_volatile(v) }
    }
    fn budget(&self) -> u64 {
        // SAFETY: as above.
        unsafe { (self.0.budget as *const u64).read_volatile() }
    }
    fn starve(&self) {
        // SAFETY: the title's flag, a byte in its image.
        unsafe { (self.0.starved as *mut u8).write_volatile(1) }
    }
    fn peak(&self) {
        let used = self.used();
        // SAFETY: the title's peak, eight bytes in its image.
        unsafe {
            let peak = self.0.peak as *mut u64;
            if peak.read_volatile() < used {
                peak.write_volatile(used);
            }
        }
    }
}

/// What a block was handed out for.
#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Kind {
    /// A resource map's virtual chunk: the CPU's.
    Cpu,
    /// A physical chunk: the GPU's.
    Gpu,
}

#[derive(Clone, Copy, Debug)]
struct Block {
    order: u8,
    kind: Kind,
    /// Its first pages that are committed: its chunk's.
    committed: u32,
}

/// A small page: whether it holds GPU chunks, and which of its 16 slots are
/// handed out.
#[derive(Clone, Copy, Debug)]
struct Small {
    gpu: bool,
    used: u16,
}

/// The longest run of free slots in a small page's bitmap: its start and
/// length.
fn longest_free(used: u16) -> (u32, u32) {
    let (mut best, mut at, mut run) = ((0, 0), 0, 0);
    for slot in 0..16 {
        if used >> slot & 1 == 0 {
            if run == 0 {
                at = slot;
            }
            run += 1;
            if run > best.1 {
                best = (at, run);
            }
        } else {
            run = 0;
        }
    }
    best
}

/// The first run of `n` free slots in a small page's bitmap.
fn first_fit(used: u16, n: u32) -> Option<u32> {
    let mask = ((1u32 << n) - 1) as u16;
    (0..=16 - n).find(|&slot| used & (mask << slot) == 0)
}

/// The buddy allocator over the arena's pages: free blocks by order, each
/// at a page aligned to its size.
struct Buddy {
    free: Vec<BTreeSet<u32>>,
}

impl Buddy {
    fn new(pages: u32, reserved: impl Iterator<Item = u32>) -> Buddy {
        let mut free = vec![BTreeSet::new(); MAX_ORDER + 1];
        let mut at = 0u32;
        // Cover each free interval between the sorted, already-committed pages.
        for end in reserved.chain(std::iter::once(pages)) {
            while at < end {
                let order = at.trailing_zeros().min((end - at).ilog2()).min(MAX_ORDER as u32);
                free[order as usize].insert(at);
                at += 1 << order;
            }
            at = end.saturating_add(1);
        }
        Buddy { free }
    }

    /// A block of 2^`order` pages: the lowest free one that fits.
    fn take(&mut self, order: usize) -> Option<u32> {
        let (mut k, at) =
            (order..=MAX_ORDER).filter_map(|k| Some((k, *self.free[k].first()?))).min_by_key(|&(_, at)| at)?;
        self.free[k].remove(&at);
        while k > order {
            k -= 1;
            self.free[k].insert(at + (1 << k));
        }
        Some(at)
    }

    fn give(&mut self, mut at: u32, mut order: usize) {
        while order < MAX_ORDER {
            let buddy = at ^ (1 << order);
            if !self.free[order].remove(&buddy) {
                break;
            }
            at = at.min(buddy);
            order += 1;
        }
        self.free[order].insert(at);
    }
}

/// The order of the block for `bytes`: the power of two of pages that holds
/// them.
fn order_for(bytes: u64) -> usize {
    let pages = bytes.div_ceil(PAGE as u64).max(1);
    pages.next_power_of_two().trailing_zeros() as usize
}

fn round64k(bytes: u64) -> u64 {
    bytes.wrapping_add(0xFFFF) & !0xFFFF
}

/// Settles resting blocks in place, keeping the vector's allocation for later waits.
fn settle_resting(
    resting: &mut Vec<(u32, usize, u32)>,
    mut still_written: impl FnMut(u32, usize) -> bool,
    mut on_settled: impl FnMut(u32, usize, u32),
) {
    let mut keep = 0usize;
    for i in 0..resting.len() {
        let (page, order, committed) = resting[i];
        if still_written(page, order) {
            resting[keep] = (page, order, committed);
            keep += 1;
        } else {
            on_settled(page, order, committed);
        }
    }
    resting.truncate(keep);
}

struct State {
    base: usize,
    pages: u32,
    buddy: Buddy,
    /// Live blocks by first page.
    blocks: BTreeMap<u32, Block>,
    /// Small pages by page, and per class (CPU 0, GPU 1) and longest free
    /// run (1 to 16) the pages that have it.
    small: BTreeMap<u32, Small>,
    runs: [[BTreeSet<u32>; 17]; 2],
    /// Blocks given back while a storage read still wrote them (first
    /// page, order and committed pages): free again once it does not
    /// ([`State::settle_for_take`]).
    resting: Vec<(u32, usize, u32)>,
    /// Pages inherited from earlier reservations. Drain through decommit
    /// before reuse, since a fresh reservation can have the same address.
    inherited: Vec<u32>,
    /// What is handed out, by the allocator's own count: blocks of chunks
    /// (their chunks' bytes rounded to 64 KiB), small pages (64 KiB each).
    counted: u64,
    arena_gen: u64,
    warm: WarmPool,
    /// Sampled outside both locks at the start of each map operation.
    warm_cap: u64,
    pending_decommits: Vec<PendingDecommit>,
    /// Tail start -> prefix returned while its trim was outside `STATE`.
    trimming: BTreeMap<u32, Option<(u32, usize, u32)>>,
}

#[derive(Default)]
struct Attempt {
    allow_reclaim: bool,
    used_warm: bool,
}

#[derive(Debug)]
enum TakeError {
    Budget,
    NoRoom,
    ReclaimAndRetry,
}

static STATE: Mutex<Option<State>> = Mutex::new(None);

fn state() -> std::sync::MutexGuard<'static, Option<State>> {
    STATE.lock().unwrap_or_else(|e| e.into_inner())
}

/// Skip a busy pager on a low-RAM sweep and stage at most 16 decommits off-lock.
#[allow(dead_code)]
pub(crate) fn reclaim_kept() {
    let pending = {
        let Ok(mut guard) = STATE.try_lock() else { return };
        let Some(st) = guard.as_mut() else { return };
        st.settle_inherited(16);
        for _ in st.pending_decommits.len()..16 {
            if !st.warm.evict_oldest(&mut st.pending_decommits) {
                break;
            }
        }
        st.take_pending_up_to(16)
    };
    finish_decommits(pending);
}

impl Drop for State {
    fn drop(&mut self) {
        // The lifecycle lock excludes a reopen. The old state has already
        // been detached from STATE and needs no buddy returns.
        self.resting.extend(self.trimming.values().flatten().copied());
        self.resting.extend(self.inherited.drain(..).map(|page| (page, 0, 1)));
        for (page, order, committed) in self.resting.drain(..) {
            if Self::written_at(self.base, page, order) {
                retire_pages(self.base, page, committed);
            } else {
                self.pending_decommits.push(PendingDecommit { page, order: Some(order), committed });
            }
        }
        self.warm.evict_over(0, &mut self.pending_decommits);
        for item in self.pending_decommits.drain(..) {
            if !Self::decommit_at(self.base, item.page, item.committed) {
                retire_pages(self.base, item.page, item.committed);
            }
        }
    }
}

impl State {
    fn new(base: usize, pages: u32) -> State {
        // Reservations are PAGE-aligned. Split at page granularity so even
        // a shifted or smaller window inherits exactly its overlapping pages.
        let mut retired = RETIRED_PAGES.lock().unwrap_or_else(|e| e.into_inner());
        let inherited: Vec<_> = retired
            .range(base..base + pages as usize * PAGE)
            .map(|&at| ((at - base) / PAGE) as u32)
            .collect();
        for &page in &inherited {
            retired.remove(&(base + page as usize * PAGE));
        }
        drop(retired);
        State {
            base,
            pages,
            buddy: Buddy::new(pages, inherited.iter().copied()),
            blocks: BTreeMap::new(),
            small: BTreeMap::new(),
            runs: std::array::from_fn(|_| std::array::from_fn(|_| BTreeSet::new())),
            resting: Vec::new(),
            inherited,
            counted: 0,
            arena_gen: ARENA_GEN.fetch_add(1, Ordering::AcqRel),
            warm: WarmPool::default(),
            warm_cap: WARM_CAP_NORMAL,
            pending_decommits: Vec::new(),
            trimming: BTreeMap::new(),
        }
    }

    fn take_pending(&mut self) -> Option<PendingBatch> {
        self.take_pending_up_to(usize::MAX)
    }

    fn take_pending_up_to(&mut self, limit: usize) -> Option<PendingBatch> {
        if self.pending_decommits.is_empty() {
            return None;
        }
        let items = if self.pending_decommits.len() <= limit {
            std::mem::take(&mut self.pending_decommits)
        } else {
            self.pending_decommits.drain(..limit).collect()
        };
        for item in &items {
            if item.order.is_none() {
                self.trimming.insert(item.page, None);
            }
        }
        Some(PendingBatch {
            base: self.base,
            arena_gen: self.arena_gen,
            items,
            _guard: DecommitGuard::acquire(),
        })
    }

    /// Absorb an unstarted trim on rollback or a failed trim on release.
    fn absorb_pending_tail(&mut self, page: u32, order: usize, committed: u32) -> u32 {
        if committed == 1 << order {
            return committed;
        }
        let Some(tail_start) = page.checked_add(committed) else {
            return committed;
        };
        let block_end = page.saturating_add(1u32 << order);
        let Some(idx) = self.pending_decommits.iter().position(|item| {
            item.order.is_none()
                && item.page == tail_start
                && item.page.checked_add(item.committed).is_some_and(|end| end <= block_end)
        }) else {
            return committed;
        };
        let tail = self.pending_decommits.swap_remove(idx);
        committed.saturating_add(tail.committed)
    }

    fn address(&self, page: u32) -> usize {
        self.base + page as usize * PAGE
    }

    /// The arena page of `address`, if it lies in the arena.
    fn page_of(&self, address: usize) -> Option<u32> {
        let off = address.checked_sub(self.base)?;
        let page = u32::try_from(off / PAGE).ok()?;
        (page < self.pages).then_some(page)
    }

    fn written_at(base: usize, page: u32, order: usize) -> bool {
        let Some(f) = IN_FLIGHT.get() else { return false };
        let started = std::time::Instant::now();
        let written = f(base + page as usize * PAGE, PAGE << order);
        add(IN_FLIGHT_ASKS, 1);
        add(IN_FLIGHT_NS, started.elapsed().as_nanos() as u64);
        written
    }

    fn written(&self, page: u32, order: usize) -> bool {
        Self::written_at(self.base, page, order)
    }

    /// Never cache, decommit or recycle a destination while storage writes it.
    fn give(&mut self, page: u32, order: usize, committed: u32) {
        // A failed trim can be retried while the map's owner is freeing it.
        // Never let a growing reuse race VirtualFree on that same tail.
        if committed < 1 << order
            && let Some(prefix) = self.trimming.get_mut(&(page + committed))
        {
            *prefix = Some((page, order, committed));
            return;
        }
        let committed = self.absorb_pending_tail(page, order, committed);
        if self.written(page, order) {
            self.resting.push((page, order, committed));
            add(RESTED, 1);
        } else if u64::from(committed) * PAGE as u64 > self.warm_cap {
            self.pending_decommits.push(PendingDecommit { page, order: Some(order), committed });
        } else {
            self.warm.push(page, order, committed);
        }
    }

    fn settle_inherited(&mut self, limit: usize) {
        self.inherited.retain(|&page| {
            if self.pending_decommits.len() >= limit || Self::written_at(self.base, page, 0) {
                return true;
            }
            self.pending_decommits.push(PendingDecommit { page, order: Some(0), committed: 1 });
            false
        });
    }

    fn settle_for_take(&mut self) {
        self.settle_inherited(usize::MAX);
        let base = self.base;
        settle_resting(
            &mut self.resting,
            |page, order| Self::written_at(base, page, order),
            |page, order, committed| self.warm.push(page, order, committed),
        );
    }

    fn take_pages(&mut self, order: usize, needed: u32, attempt: &mut Attempt) -> Result<u32, TakeError> {
        // A matching block can be reused immediately even on a cap step-down.
        self.settle_for_take();
        let hit = self.warm.pop_for(order);
        self.warm.evict_over(self.warm_cap, &mut self.pending_decommits);
        if let Some(WarmBlock { page, committed, .. }) = hit {
            add(WARM_HITS, 1);
            attempt.used_warm = true;
            if committed < needed {
                if !self.commit(page + committed, needed - committed) {
                    self.pending_decommits.push(PendingDecommit { page, order: Some(order), committed });
                    return Err(TakeError::NoRoom);
                }
            } else if committed > needed {
                // Only the tail is decommitted off-lock. The buddy still belongs
                // to the live prefix, unless rollback absorbs the trim first.
                self.pending_decommits.push(PendingDecommit {
                    page: page + needed,
                    order: None,
                    committed: committed - needed,
                });
            }
            return Ok(page);
        }
        add(WARM_MISSES, 1);
        let Some(page) = self.buddy.take(order) else {
            // An earlier warm hit or cached blocks can block buddy coalescing.
            if attempt.allow_reclaim
                && (1u32 << order) <= self.pages
                && (attempt.used_warm
                    || self.warm.bytes != 0
                    || self.pending_decommits.iter().any(|p| p.order.is_some()))
            {
                return Err(TakeError::ReclaimAndRetry);
            }
            return Err(TakeError::NoRoom);
        };
        if !self.commit(page, needed) {
            self.buddy.give(page, order);
            return Err(TakeError::NoRoom);
        }
        Ok(page)
    }

    /// Commits `pages` uncommitted pages from `page` (including the tail of a growing warm block).
    fn commit(&self, page: u32, pages: u32) -> bool {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, PAGE_READWRITE, VirtualAlloc};
        let _zone = victory_tracy::zone_fine!("streamed: arena pages committed");
        let started = std::time::Instant::now();
        let (at, len) = (self.address(page), pages as usize * PAGE);
        // SAFETY: inside the arena's reservation, which is ours.
        let done = unsafe { VirtualAlloc(at as *const _, len, MEM_COMMIT, PAGE_READWRITE) };
        add(SYSTEM_NS, started.elapsed().as_nanos() as u64);
        if done.is_null() {
            tracing::error!(
                at = format_args!("{at:#x}"),
                len = format_args!("{len:#x}"),
                error = std::io::Error::last_os_error().to_string(),
                "streamed memory: the host refused to commit pages of the arena; the hand-out is refused"
            );
            return false;
        }
        add(COMMITS, 1);
        COMMITTED.fetch_add(len as u64, Relaxed);
        true
    }

    fn decommit_at(base: usize, page: u32, pages: u32) -> bool {
        use windows_sys::Win32::System::Memory::{MEM_DECOMMIT, VirtualFree};
        #[cfg(test)]
        if tests::FAIL_DECOMMIT.swap(false, Relaxed) {
            return false;
        }
        let _zone = victory_tracy::zone_fine!("streamed: arena pages decommitted");
        let started = std::time::Instant::now();
        let (at, len) = (base + page as usize * PAGE, pages as usize * PAGE);
        // SAFETY: pages of the arena's reservation that nothing is handed
        // out in and no storage read writes (`give`, `settle_for_take`).
        let done = unsafe { VirtualFree(at as *mut _, len, MEM_DECOMMIT) } != 0;
        add(SYSTEM_NS, started.elapsed().as_nanos() as u64);
        if !done {
            tracing::error!(
                at = format_args!("{at:#x}"),
                len = format_args!("{len:#x}"),
                error = std::io::Error::last_os_error().to_string(),
                "streamed memory: the host refused to decommit pages of the arena; they stay committed"
            );
            return false;
        }
        add(DECOMMITS, 1);
        COMMITTED.fetch_sub(len as u64, Relaxed);
        true
    }

    /// A block that holds `bytes`, handed out as `kind`: buddy reserves a
    /// power of two, but only whole 64 KiB pages covering `bytes` are committed.
    fn block(&mut self, bytes: u64, kind: Kind, attempt: &mut Attempt) -> Result<usize, TakeError> {
        let order = order_for(bytes);
        if order > MAX_ORDER {
            return Err(TakeError::NoRoom);
        }
        let committed = bytes.div_ceil(PAGE as u64) as u32;
        let page = self.take_pages(order, committed, attempt)?;
        self.blocks.insert(page, Block { order: order as u8, kind, committed });
        self.counted += u64::from(committed) * PAGE as u64;
        Ok(self.address(page))
    }

    /// Gives back the block at `address` that was handed out as `kind` for
    /// `bytes`: its bytes counted, or None (said) if no such block is live.
    fn unblock(&mut self, address: usize, bytes: u64, kind: Kind, what: &str) -> Option<Block> {
        let page = self.page_of(address).filter(|&p| self.address(p) == address);
        let Some((page, b)) = page.and_then(|p| Some((p, *self.blocks.get(&p)?))) else {
            breach(format_args!("{what}: {address:#x}+{bytes:#x} is no block handed out; nothing is given back"));
            return None;
        };
        if b.kind != kind || (PAGE << b.order) < round64k(bytes) as usize {
            breach(format_args!(
                "{what}: {address:#x}+{bytes:#x} does not match the block handed out there ({:?}, {:#x} bytes); \
                 nothing is given back",
                b.kind,
                PAGE << b.order
            ));
            return None;
        }
        self.blocks.remove(&page);
        self.give(page, b.order as usize, b.committed);
        self.counted = self.counted.saturating_sub(u64::from(b.committed) * PAGE as u64);
        // The buffers whose memory lies in it have their pieces released, and the
        // ray-tracing structures named in it end.
        crate::pieces::released(address, PAGE << b.order);
        crate::rt::released(address, PAGE << b.order);
        Some(b)
    }

    fn index(&mut self, page: u32, s: Small, on: bool) {
        let run = if s.used == u16::MAX { 0 } else { longest_free(s.used).1 } as usize;
        if run == 0 {
            return;
        }
        let set = &mut self.runs[usize::from(s.gpu)][run];
        if on {
            set.insert(page);
        } else {
            set.remove(&page);
        }
    }

    fn set_small(&mut self, page: u32, s: Small) {
        if let Some(old) = self.small.insert(page, s) {
            self.index(page, old, false);
        }
        self.index(page, s, true);
    }

    /// `n` slots (1 to 16) in a small page of the class, from an existing
    /// page if one has them; a new page adds 64 KiB to the title's count,
    /// unless it stands at the budget.
    fn slots(&mut self, t: &Locked, n: u32, gpu: bool, attempt: &mut Attempt) -> Result<usize, TakeError> {
        if n <= 15 {
            let found = (n as usize..=16)
                .filter_map(|run| self.runs[usize::from(gpu)][run].first().copied())
                .min();
            if let Some(page) = found {
                let mut s = self.small[&page];
                let slot = first_fit(s.used, n).expect("a page indexed by its longest free run has it");
                s.used |= (((1u32 << n) - 1) as u16) << slot;
                self.set_small(page, s);
                return Ok(self.address(page) + slot as usize * SLOT);
            }
        }
        if t.used().checked_add(PAGE as u64).is_none_or(|u| u > t.budget()) {
            add(REFUSED_BUDGET, 1);
            return Err(TakeError::Budget);
        }
        let page = self.take_pages(0, 1, attempt)?;
        t.set_used(t.used() + PAGE as u64);
        self.counted += PAGE as u64;
        self.set_small(page, Small { gpu, used: ((1u32 << n) - 1) as u16 });
        add(SMALL_PAGES, 1);
        Ok(self.address(page))
    }

    /// Gives back `n` slots from `address` (the title's
    /// `xmem_pager_free_small`): a page handed out as a one-page block
    /// becomes a small page first, all of its slots handed out; a small page
    /// emptied goes back, and takes 64 KiB from the title's count.
    fn unslot(&mut self, t: &Locked, address: usize, n: u32, what: &str) {
        let Some(page) = self.page_of(address) else {
            breach(format_args!("{what}: {address:#x} is outside the arena; nothing is given back"));
            return;
        };
        let slot = ((address - self.address(page)) / SLOT) as u32;
        if n == 0 || slot + n > 16 || address % SLOT != 0 {
            breach(format_args!(
                "{what}: {n} slots from {address:#x} do not lie in one small page; nothing is given back"
            ));
            return;
        }
        if !self.small.contains_key(&page) {
            match self.blocks.get(&page) {
                Some(b) if b.order == 0 => {
                    let gpu = b.kind == Kind::Gpu;
                    self.blocks.remove(&page);
                    // Its 64 KiB stay counted, as the small page's.
                    self.set_small(page, Small { gpu, used: u16::MAX });
                    add(MADE_SMALL, 1);
                }
                _ => {
                    breach(format_args!(
                        "{what}: {n} slots from {address:#x}, a page that is no small page; nothing is given back"
                    ));
                    return;
                }
            }
        }
        let mut s = self.small[&page];
        let mask = (((1u32 << n) - 1) as u16) << slot;
        if s.used & mask != mask {
            breach(format_args!(
                "{what}: {n} slots from {address:#x}, of which some were not handed out (page {:#06x}); nothing is \
                 given back",
                s.used
            ));
            return;
        }
        s.used &= !mask;
        // The buffers whose memory lies in the slots have their pieces
        // released, and the ray-tracing structures named in them end.
        crate::pieces::released(address, (n as usize) << 12);
        crate::rt::released(address, (n as usize) << 12);
        if s.used != 0 {
            self.set_small(page, s);
            return;
        }
        self.index(page, self.small[&page], false);
        self.small.remove(&page);
        self.give(page, 0, 1);
        t.set_used(t.used().wrapping_sub(PAGE as u64));
        self.counted = self.counted.saturating_sub(PAGE as u64);
        add(SMALL_EMPTIED, 1);
        // The title's pager unmaps it for both processors.
        let at = self.address(page);
        crate::texevents::unmapped(at, PAGE);
    }
}

/// A chunk of a resource map, 24 bytes from +16: `{source, destination,
/// size}`; the virtual chunks first.
///
/// # Safety
/// `map` is a live resource map with at least `i + 1` chunks.
unsafe fn chunk(map: *mut u8, i: usize) -> *mut u64 {
    // SAFETY: by the contract.
    unsafe { map.add(16 + 24 * i).cast::<u64>() }
}

const REFUSAL_SPIN_THRESHOLD: u32 = 16;

static FREE_EPOCH: AtomicU64 = AtomicU64::new(0);

thread_local! {
    static REFUSAL_STREAK: std::cell::Cell<(u64, u32)> = const { std::cell::Cell::new((0, 0)) };
}

fn note_refusal(epoch: u64) -> bool {
    REFUSAL_STREAK.with(|cell| {
        let (seen, streak) = cell.get();
        let next = if streak == 0 || seen != epoch { 1 } else { streak.saturating_add(1) };
        cell.set((epoch, next));
        next > REFUSAL_SPIN_THRESHOLD
    })
}

fn reset_refusal_streak() {
    REFUSAL_STREAK.with(|cell| cell.set((0, 0)));
}

/// Yield without parking the title thread for a full OS timer tick when a
/// streaming thread spins on consecutive refusals. Called with both locks dropped.
fn backoff_refusal() {
    if note_refusal(FREE_EPOCH.load(Ordering::Acquire)) {
        std::thread::yield_now();
    }
}

enum Handed {
    Done,
    ReclaimAndRetry,
    Refused,
}

/// In place of `xmem_pager_alloc_resource_map(cmds, map)`: every chunk of
/// the map gets its memory (the destination of each written in the map,
/// the map's base the first chunk's), or none does. True if they did.
///
/// # Safety
/// `map` is the title's resource map (`virtual_count` at +0,
/// `physical_count` at +1, the base at +8, the chunks from +16), alive and
/// the caller's for the call.
pub unsafe fn alloc_map(map: *mut u8) -> bool {
    for attempt in 0..=MAX_RECLAIM_RETRIES {
        let cap = cached_warm_cap();
        let t = Locked::take();
        let mut g = state();
        let Some(st) = g.as_mut() else {
            breach(format_args!("a resource map's hand-out before the arena was opened; it is refused"));
            return false;
        };
        st.warm_cap = cap;
        // SAFETY: the caller's map, with the title's lock held.
        let result = unsafe { alloc_map_locked_inner(&t, st, map, attempt < MAX_RECLAIM_RETRIES) };
        let limit = if matches!(result, Handed::ReclaimAndRetry) { 0 } else { cap };
        st.warm.evict_over(limit, &mut st.pending_decommits);
        let pending = st.take_pending();
        drop(g);
        drop(t);
        finish_decommits(pending);
        match result {
            Handed::Done => {
                reset_refusal_streak();
                return true;
            }
            Handed::ReclaimAndRetry => continue,
            Handed::Refused => {
                backoff_refusal();
                return false;
            }
        }
    }
    unreachable!("the final attempt cannot request reclaim")
}

unsafe fn alloc_map_locked_inner(t: &Locked, st: &mut State, map: *mut u8, allow_reclaim: bool) -> Handed {
    // SAFETY: the map's header and chunks, by the contract.
    let (virtuals, physicals) = unsafe { (usize::from(map.read()), usize::from(map.add(1).read())) };
    let count = virtuals + physicals;
    // SAFETY: as above.
    let size = |i: usize| unsafe { chunk(map, i).add(2).read_unaligned() };
    // The title's estimate before any hand-out: blocks by their 64 KiB, the
    // slots of the small chunks (4 KiB each, summed in 32 bits) by the 64
    // KiB pages they would fill together.
    let (mut slots, mut blocks) = (0u32, 0u64);
    for i in 0..count {
        let s = size(i);
        if s.wrapping_add(4095) < 0x10000 {
            slots = slots.wrapping_add((s.wrapping_add(4095) & 0xF000) as u32);
        } else {
            blocks = blocks.wrapping_add(round64k(s));
        }
    }
    let total = blocks.wrapping_add(u64::from(slots.wrapping_add(0xFFFF) & 0xFFFF_0000));
    if t.used().wrapping_add(total) > t.budget() {
        t.starve();
        add(REFUSED_BUDGET, 1);
        return Handed::Refused;
    }
    t.set_used(t.used().wrapping_add(blocks));
    let mut attempt = Attempt { allow_reclaim, used_warm: false };
    let mut done = 0;
    let mut failure = None;
    for i in 0..count {
        let s = size(i);
        let gpu = i >= virtuals;
        let at = if s < BIG {
            st.slots(t, slots_for(s), gpu, &mut attempt)
        } else {
            st.block(round64k(s), if gpu { Kind::Gpu } else { Kind::Cpu }, &mut attempt)
        };
        let at = match at {
            Ok(at) => at,
            Err(err) => {
                failure = Some(err);
                break;
            }
        };
        // SAFETY: as above.
        unsafe { chunk(map, i).add(1).write_unaligned(at as u64) };
        done += 1;
    }
    if let Some(error) = failure {
        // What was handed out goes back, the last first; small pages update
        // `t.used()` themselves inside `unslot`.
        for i in (0..done).rev() {
            let s = size(i);
            // SAFETY: as above.
            let at = unsafe { chunk(map, i).add(1).read_unaligned() } as usize;
            if s < BIG {
                st.unslot(t, at, slots_for(s), "a refused map's hand-out back");
            } else {
                let kind = if i >= virtuals { Kind::Gpu } else { Kind::Cpu };
                let _ = st.unblock(at, round64k(s), kind, "a refused map's hand-out back");
            }
        }
        t.set_used(t.used().wrapping_sub(blocks));
        match error {
            TakeError::ReclaimAndRetry => return Handed::ReclaimAndRetry,
            TakeError::NoRoom => add(REFUSED_ROOM, 1),
            TakeError::Budget => {}
        }
        add(REFUSED_MAPS, 1);
        return Handed::Refused;
    }
    for i in 0..count {
        let s = size(i);
        let gpu = i >= virtuals;
        if s >= BIG {
            add(if gpu { BLOCKS_GPU } else { BLOCKS_CPU }, 1);
        } else {
            add(if gpu { SLOTS_GPU } else { SLOTS_CPU }, 1);
        }
    }
    t.peak();
    // SAFETY: as above; the title's map takes its first chunk's address as
    // its base (whatever +24 holds when the map is empty).
    unsafe { map.add(8).cast::<u64>().write_unaligned(map.add(24).cast::<u64>().read_unaligned()) };
    Handed::Done
}

/// The slots of a small chunk of `size` bytes; a chunk of no bytes takes
/// one, so that its address is its own.
fn slots_for(size: u64) -> u32 {
    (size.wrapping_add(4095) >> 12).clamp(1, 16) as u32
}

/// In place of `xmem_pager_free_resource_map(cmds, map)`: the map's chunks
/// go back, but with a page count at +2 (`small_pages`) the last virtual
/// chunk keeps its first `small_pages` slots (as a small page), and the
/// title's loop then walks one chunk fewer from the first.
///
/// # Safety
/// As [`alloc_map`].
pub unsafe fn free_map(map: *mut u8) {
    let cap = cached_warm_cap();
    let t = Locked::take();
    // SAFETY: the map's header, by the contract.
    let (mut virtuals, physicals, kept) =
        unsafe { (usize::from(map.read()), usize::from(map.add(1).read()), map.add(2).cast::<u16>().read_unaligned()) };
    // SAFETY: the map's chunks.
    let field = |i: usize, f: usize| unsafe { chunk(map, i).add(f).read_unaligned() };
    let mut g = state();
    let Some(st) = g.as_mut() else {
        breach(format_args!("a resource map's release before the arena was opened; nothing is given back"));
        return;
    };
    st.warm_cap = cap;
    // The first physical chunk, as the header says.
    let first_physical = virtuals;
    if kept != 0 && virtuals != 0 {
        let i = virtuals - 1;
        let (at, size) = (field(i, 1) as usize, field(i, 2));
        trim(st, &t, at, size, kept);
        virtuals -= 1;
    } else if kept != 0 {
        breach(format_args!("a map with a page count and no virtual chunk; the count is not read"));
    }
    if kept != 0 && physicals != 0 {
        breach(format_args!(
            "a map with a page count and {physicals} physical chunks: the title's release walks its chunks from the \
             first to one before the last, as here"
        ));
    }
    for i in 0..virtuals + physicals {
        let (at, size) = (field(i, 1) as usize, field(i, 2));
        let gpu = i >= first_physical;
        if size < BIG {
            st.unslot(&t, at, slots_for(size), "a map's small chunk");
            add(if gpu { FREED_SLOTS_GPU } else { FREED_SLOTS_CPU }, 1);
            continue;
        }
        let bytes = round64k(size);
        if st.unblock(at, bytes, if gpu { Kind::Gpu } else { Kind::Cpu }, "a map's chunk").is_none() {
            continue;
        }
        t.set_used(t.used().wrapping_sub(bytes));
        add(if gpu { FREED_GPU } else { FREED_CPU }, 1);
        if gpu {
            crate::texevents::unmapped(at, bytes as usize);
        }
    }
    st.warm.evict_over(cap, &mut st.pending_decommits);
    let pending = st.take_pending();
    drop(g);
    drop(t);
    finish_decommits(pending);
    FREE_EPOCH.fetch_add(1, Ordering::Release);
}

/// The trim of the chunk at `at`, `size` bytes, to its first `kept` slots
/// (the title's release of a map with a page count): the 64 KiB pages past
/// the kept slots' go back (and leave the title's count), and the kept
/// slots' last page becomes a small page whose slots past them go back.
fn trim(st: &mut State, t: &Locked, at: usize, size: u64, kept: u16) {
    add(TRIMS, 1);
    let keep = (u64::from(kept) << 12).wrapping_add(0xFFFF) & 0x1FFF_0000;
    let gone = (size.wrapping_add(4095) & !0xFFFF).wrapping_sub(keep);
    if size >= BIG {
        let Some(page) = st.page_of(at).filter(|&p| st.address(p) == at) else {
            breach(format_args!("a trim of {at:#x}+{size:#x}, which is no block; nothing is given back"));
            return;
        };
        let Some(b) = st.blocks.get(&page).copied() else {
            breach(format_args!("a trim of {at:#x}+{size:#x}, which is no block; nothing is given back"));
            return;
        };
        if b.order != 0 || gone != 0 {
            // The title's trim writer trims chunks of at most 64 KiB, which
            // are one page.
            breach(format_args!(
                "a trim of {at:#x}+{size:#x} to {kept} slots, a block of {} pages: not a shape the title makes; the \
                 chunk is kept whole",
                1u32 << b.order
            ));
            return;
        }
        if kept & 0xF != 0 {
            st.unslot(t, at + (usize::from(kept) << 12), 16 - u32::from(kept & 0xF), "a trim");
        }
        return;
    }
    if gone != 0 {
        breach(format_args!(
            "a trim of the small chunk {at:#x}+{size:#x} to {kept} slots, which the title's release would mishandle; \
             its slots past those go back"
        ));
    }
    let n = slots_for(size);
    if u32::from(kept) < n {
        st.unslot(t, at + (usize::from(kept) << 12), n - u32::from(kept), "a trim of a small chunk");
    }
}

/// Something the allocator was asked that does not match what it holds:
/// said loudly (the first [`SAID`] of them), counted for the report.
fn breach(what: std::fmt::Arguments) {
    const SAID: u64 = 64;
    let n = BREACHES.fetch_add(1, Relaxed);
    if n < SAID {
        tracing::error!("streamed memory: {what} (an invariant of the allocator broken; {} so far)", n + 1);
    } else if n == SAID {
        tracing::error!("streamed memory: further broken invariants are counted in the report only");
    }
}

// Per-frame counts.
const BLOCKS_CPU: usize = 0;
const BLOCKS_GPU: usize = 1;
const SLOTS_CPU: usize = 2;
const SLOTS_GPU: usize = 3;
const FREED_CPU: usize = 5;
const FREED_GPU: usize = 6;
const FREED_SLOTS_CPU: usize = 7;
const FREED_SLOTS_GPU: usize = 8;
const SMALL_PAGES: usize = 10;
const SMALL_EMPTIED: usize = 11;
const MADE_SMALL: usize = 12;
const TRIMS: usize = 13;
const REFUSED_BUDGET: usize = 14;
const REFUSED_MAPS: usize = 15;
const REFUSED_ROOM: usize = 16;
const RESTED: usize = 21;
const COMMITS: usize = 22;
const DECOMMITS: usize = 23;
/// Nanoseconds in the system's commits and decommits.
const SYSTEM_NS: usize = 24;
/// Asks whether a storage read writes a block ([`State::written`]), and
/// the nanoseconds in them.
const IN_FLIGHT_ASKS: usize = 25;
const IN_FLIGHT_NS: usize = 26;
const WARM_HITS: usize = 27;
const WARM_MISSES: usize = 28;
const WARM_EVICTED: usize = 29;
const COUNTS: usize = 30;

static FRAME: [AtomicU64; COUNTS] = [const { AtomicU64::new(0) }; COUNTS];
static BREACHES: AtomicU64 = AtomicU64::new(0);
/// Bytes of the arena committed now.
static COMMITTED: AtomicU64 = AtomicU64::new(0);

fn add(i: usize, n: u64) {
    FRAME[i].fetch_add(n, Relaxed);
}

/// The allocator's frame line, in every build, beside the line of changes
/// of title memory's mapping (`crate::host`).
pub(crate) fn line(frames: f64) {
    let (base, size) = ARENA.arena();
    if size == 0 {
        return;
    }
    let c: [f64; COUNTS] = std::array::from_fn(|i| FRAME[i].swap(0, Relaxed) as f64 / frames);
    let (counted, resting, warm) = state().as_ref().map_or((0, 0, 0), |s| {
        (s.counted, s.resting.len() + s.inherited.len(), s.warm.bytes)
    });
    let t = title();
    // SAFETY: the title's counters, eight bytes each in its image; read
    // without its lock, for the log.
    let (used, budget) =
        unsafe { ((t.used as *const u64).read_volatile(), (t.budget as *const u64).read_volatile()) };
    let mb = |b: u64| b as f64 / (1 << 20) as f64;
    let (textures, texture_bytes, texture_pages) = crate::texevents::placed_in(base as u64, size as u64);
    tracing::debug!(
        "streamed memory per frame (the layer's allocator): handed out {:.1} CPU blocks, {:.1} GPU blocks, {:.1} CPU \
         slot runs, {:.1} GPU slot runs ({:.1} new small pages); given back {:.1} CPU blocks, {:.1} GPU blocks, \
         {:.1} CPU slot runs, {:.1} GPU slot runs ({:.1} small pages emptied, {:.2} trims, {:.2} blocks made small \
         pages); refused {:.2} for the budget, {:.2} maps undone, {:.2} for room in the arena; blocks given back \
         under a read {:.2} (resting now {}); now in use {:.1} MB by its count, {:.1} MB by the title's \
         (g_mem_stream_pool_used, budget {:.1} MB), arena committed {:.1} MB ({:.1} commits and {:.1} decommits a \
         frame, {:.3} ms in them); warm pool {:.1} MB ({:.1} hits, {:.1} misses, {:.1} evicted); \
         {:.1} asks whether a storage read writes a block, {:.3} ms in them; \
         textures placed in it now {} of \
         {:.1} MB, {:.1} MB of that on pages that hold nothing else; loaded textures' pages given up to the system \
         since the start {:.1} MB; broken invariants since the start {}",
        c[BLOCKS_CPU],
        c[BLOCKS_GPU],
        c[SLOTS_CPU],
        c[SLOTS_GPU],
        c[SMALL_PAGES],
        c[FREED_CPU],
        c[FREED_GPU],
        c[FREED_SLOTS_CPU],
        c[FREED_SLOTS_GPU],
        c[SMALL_EMPTIED],
        c[TRIMS],
        c[MADE_SMALL],
        c[REFUSED_BUDGET],
        c[REFUSED_MAPS],
        c[REFUSED_ROOM],
        c[RESTED],
        resting,
        mb(counted),
        mb(used),
        mb(budget),
        mb(COMMITTED.load(Relaxed)),
        c[COMMITS],
        c[DECOMMITS],
        c[SYSTEM_NS] / 1e6,
        mb(warm),
        c[WARM_HITS],
        c[WARM_MISSES],
        c[WARM_EVICTED],
        c[IN_FLIGHT_ASKS],
        c[IN_FLIGHT_NS] / 1e6,
        textures,
        mb(texture_bytes),
        mb(texture_pages),
        mb(crate::mips::given_up_bytes()),
        BREACHES.load(Relaxed),
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, AtomicU8};

    static TEST_SERIAL: Mutex<()> = Mutex::new(());
    static TEST_TITLE_LOCK: AtomicBool = AtomicBool::new(false);
    static TEST_WRITING: AtomicUsize = AtomicUsize::new(0);
    pub(super) static FAIL_DECOMMIT: AtomicBool = AtomicBool::new(false);
    static TEST_USED: AtomicU64 = AtomicU64::new(0);
    static TEST_BUDGET: AtomicU64 = AtomicU64::new(0);
    static TEST_STARVED: AtomicU8 = AtomicU8::new(0);
    static TEST_PEAK: AtomicU64 = AtomicU64::new(0);
    static TEST_CATEGORIES: [AtomicU64; CATEGORIES] = [const { AtomicU64::new(0) }; CATEGORIES];

    extern "system" fn test_lock(addr: usize) {
        let flag = unsafe { &*(addr as *const AtomicBool) };
        while flag.compare_exchange_weak(false, true, Ordering::Acquire, Ordering::Relaxed).is_err() {
            std::hint::spin_loop();
        }
    }

    extern "system" fn test_unlock(addr: usize) {
        let flag = unsafe { &*(addr as *const AtomicBool) };
        flag.store(false, Ordering::Release);
    }

    struct TestArena {
        base: usize,
    }

    impl TestArena {
        fn open(pages: usize, budget: u64) -> Self {
            use windows_sys::Win32::System::Memory::{MEM_RESERVE, PAGE_NOACCESS, VirtualAlloc};
            TEST_HEADROOM.store(8 << 30, Relaxed);
            TEST_TITLE_LOCK.store(false, Ordering::Release);
            TEST_USED.store(0, Relaxed);
            TEST_BUDGET.store(budget, Relaxed);
            TEST_STARVED.store(0, Relaxed);
            TEST_PEAK.store(0, Relaxed);
            install(
                Title {
                    lock: std::ptr::addr_of!(TEST_TITLE_LOCK) as usize,
                    lock_fn: (test_lock as extern "system" fn(usize)) as usize,
                    unlock_fn: (test_unlock as extern "system" fn(usize)) as usize,
                    used: TEST_USED.as_ptr() as usize,
                    budget: TEST_BUDGET.as_ptr() as usize,
                    starved: TEST_STARVED.as_ptr() as usize,
                    peak: TEST_PEAK.as_ptr() as usize,
                    categories: TEST_CATEGORIES[0].as_ptr() as usize,
                },
                |at, len| (at..at + len).contains(&TEST_WRITING.load(Relaxed)),
                None,
            );
            let len = pages * PAGE;
            // SAFETY: reserves a test-only arena; released in `Drop`.
            let ptr = unsafe { VirtualAlloc(std::ptr::null(), len, MEM_RESERVE, PAGE_NOACCESS) };
            assert!(!ptr.is_null(), "VirtualAlloc reserve failed");
            let base = ptr as usize;
            open(base, len);
            Self { base }
        }
    }

    impl Drop for TestArena {
        fn drop(&mut self) {
            use windows_sys::Win32::System::Memory::{MEM_RELEASE, VirtualFree};
            FAIL_DECOMMIT.store(false, Relaxed);
            TEST_WRITING.store(0, Relaxed);
            clear_arena();
            TEST_HEADROOM.store(u64::MAX, Relaxed);
            // SAFETY: `clear_arena` drained all batches before release.
            let ok = unsafe { VirtualFree(self.base as *mut _, 0, MEM_RELEASE) };
            assert_ne!(ok, 0, "VirtualFree release failed");
        }
    }

    fn resource_map(virtuals: u8, sizes: &[u64]) -> Vec<u64> {
        let physicals = (sizes.len() - usize::from(virtuals)) as u8;
        let mut map = vec![0u64; 2 + sizes.len() * 3];
        map[0] = u64::from(virtuals) | (u64::from(physicals) << 8);
        for (i, &size) in sizes.iter().enumerate() {
            map[2 + i * 3 + 2] = size;
        }
        map
    }

    fn single_virtual_map(size: u64) -> [u8; 40] {
        let words = resource_map(1, &[size]);
        let mut bytes = [0u8; 40];
        for (i, w) in words.iter().enumerate() {
            bytes[i * 8..(i + 1) * 8].copy_from_slice(&w.to_le_bytes());
        }
        bytes
    }

    fn map_dest(map: &[u8; 40]) -> usize {
        u64::from_le_bytes(map[24..32].try_into().unwrap()) as usize
    }

    fn query_page_state(addr: usize) -> u32 {
        use windows_sys::Win32::System::Memory::{MEMORY_BASIC_INFORMATION, VirtualQuery};
        let mut mbi = std::mem::MaybeUninit::<MEMORY_BASIC_INFORMATION>::uninit();
        // SAFETY: `mbi` is writable for `size_of::<MEMORY_BASIC_INFORMATION>()`.
        let queried = unsafe { VirtualQuery(addr as *const _, mbi.as_mut_ptr(), size_of::<MEMORY_BASIC_INFORMATION>()) };
        assert_ne!(queried, 0, "VirtualQuery failed");
        // SAFETY: initialized by `VirtualQuery`.
        unsafe { mbi.assume_init() }.State
    }

    #[test]
    fn warm_cap_scales_with_system_commit_and_physical_headroom() {
        assert_eq!(warm_cap_for_headroom(None, None), WARM_CAP_NORMAL);
        assert_eq!(warm_cap_for_headroom(Some(16 << 30), Some(16 << 30)), WARM_CAP_NORMAL);
        assert_eq!(warm_cap_for_headroom(Some(HEADROOM_LOW), Some(PHYS_RAM_CRITICAL)), WARM_CAP_NORMAL);
        assert_eq!(warm_cap_for_headroom(Some(HEADROOM_LOW - 1), Some(8 << 30)), WARM_CAP_LOW);
        assert_eq!(warm_cap_for_headroom(Some(HEADROOM_CRITICAL), Some(8 << 30)), WARM_CAP_LOW);
        assert_eq!(warm_cap_for_headroom(Some(HEADROOM_CRITICAL - 1), Some(8 << 30)), WARM_CAP_CRITICAL);
        assert_eq!(warm_cap_for_headroom(Some(16 << 30), Some(PHYS_RAM_CRITICAL - 1)), WARM_CAP_CRITICAL);
    }

    #[test]
    fn warm_pool_reuses_lifo_within_order_and_evicts_oldest_globally() {
        let mut pool = WarmPool::default();
        assert_eq!(pool.bytes, 0);
        pool.push(1, 0, 1);
        pool.push(2, 1, 2);
        pool.push(5, 0, 1);
        assert_eq!(pool.bytes, 4 * PAGE as u64);

        assert_eq!(pool.pop_for(0).map(|b| (b.page, b.committed)), Some((5, 1)));
        assert_eq!(pool.bytes, 3 * PAGE as u64);

        pool.push(8, 2, 4);
        assert_eq!(pool.bytes, 7 * PAGE as u64);
        let mut pending = Vec::new();
        assert!(pool.evict_oldest(&mut pending));
        assert!(pool.evict_oldest(&mut pending));
        assert_eq!(
            pending.iter().map(|p| (p.page, p.order, p.committed)).collect::<Vec<_>>(),
            vec![(1, Some(0), 1), (2, Some(1), 2)]
        );
        assert_eq!(pool.bytes, 4 * PAGE as u64);

        pool.evict_over(0, &mut pending);
        assert_eq!(pool.bytes, 0);
        assert_eq!(pending.len(), 3);
    }

    #[test]
    fn warm_pool_reuses_real_arena_blocks_and_small_pages_without_commit_churn() {
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let _arena = TestArena::open(8, 16 * PAGE as u64);

        let commits0 = FRAME[COMMITS].load(Relaxed);
        let decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let hits0 = FRAME[WARM_HITS].load(Relaxed);
        let misses0 = FRAME[WARM_MISSES].load(Relaxed);
        let committed0 = COMMITTED.load(Relaxed);

        let mut map = resource_map(2, &[2 * PAGE as u64, SLOT as u64]);
        assert!(unsafe { alloc_map(map.as_mut_ptr().cast()) });
        let first_block = map[3];
        let first_small = map[6];
        assert_eq!(FRAME[WARM_MISSES].load(Relaxed), misses0 + 2);
        assert_eq!(FRAME[COMMITS].load(Relaxed), commits0 + 2);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);

        unsafe { free_map(map.as_mut_ptr().cast()) };
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);

        let mut map2 = resource_map(2, &[2 * PAGE as u64, SLOT as u64]);
        assert!(unsafe { alloc_map(map2.as_mut_ptr().cast()) });
        assert_eq!(map2[3], first_block);
        assert_eq!(map2[6], first_small);
        assert_eq!(FRAME[WARM_HITS].load(Relaxed), hits0 + 2);
        assert_eq!(FRAME[COMMITS].load(Relaxed), commits0 + 2);
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0);

        unsafe { free_map(map2.as_mut_ptr().cast()) };
    }

    #[test]
    fn warm_pool_handles_partial_tail_commit_and_shrinking_reuse() {
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let _arena = TestArena::open(8, 16 * PAGE as u64);

        let commits0 = FRAME[COMMITS].load(Relaxed);
        let decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let hits0 = FRAME[WARM_HITS].load(Relaxed);
        let committed0 = COMMITTED.load(Relaxed);

        let mut grow_map = resource_map(1, &[3 * PAGE as u64]);
        assert!(unsafe { alloc_map(grow_map.as_mut_ptr().cast()) });
        let base_addr = grow_map[3];
        unsafe { free_map(grow_map.as_mut_ptr().cast()) };
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);

        let mut full_map = resource_map(1, &[4 * PAGE as u64]);
        assert!(unsafe { alloc_map(full_map.as_mut_ptr().cast()) });
        assert_eq!(full_map[3], base_addr);
        assert_eq!(FRAME[WARM_HITS].load(Relaxed), hits0 + 1);
        assert_eq!(FRAME[COMMITS].load(Relaxed), commits0 + 2);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 4 * PAGE as u64);
        unsafe { free_map(full_map.as_mut_ptr().cast()) };

        let mut shrink_map = resource_map(1, &[3 * PAGE as u64]);
        assert!(unsafe { alloc_map(shrink_map.as_mut_ptr().cast()) });
        assert_eq!(shrink_map[3], base_addr);
        assert_eq!(FRAME[WARM_HITS].load(Relaxed), hits0 + 2);
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0 + 1);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);

        unsafe { free_map(shrink_map.as_mut_ptr().cast()) };
        assert_eq!(state().as_ref().expect("open").counted, 0);
    }

    #[test]
    fn warm_pool_evicts_on_critical_headroom_and_drains_on_buddy_miss_and_drop() {
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let arena = TestArena::open(4, 16 * PAGE as u64);
        let committed0 = COMMITTED.load(Relaxed);

        let mut four_ones = resource_map(4, &[PAGE as u64, PAGE as u64, PAGE as u64, PAGE as u64]);
        assert!(unsafe { alloc_map(four_ones.as_mut_ptr().cast()) });
        unsafe { free_map(four_ones.as_mut_ptr().cast()) };
        assert_eq!(state().as_ref().expect("open").warm.bytes, 4 * PAGE as u64);

        let decommits_before_drain = FRAME[DECOMMITS].load(Relaxed);
        let refused_room0 = FRAME[REFUSED_ROOM].load(Relaxed);
        let mut whole = resource_map(1, &[4 * PAGE as u64]);
        assert!(unsafe { alloc_map(whole.as_mut_ptr().cast()) });
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits_before_drain + 4);
        assert_eq!(FRAME[REFUSED_ROOM].load(Relaxed), refused_room0);
        assert_eq!(state().as_ref().expect("open").warm.bytes, 0);

        TEST_HEADROOM.store(HEADROOM_CRITICAL - 1, Relaxed);
        let decommits_before_crit = FRAME[DECOMMITS].load(Relaxed);
        unsafe { free_map(whole.as_mut_ptr().cast()) };
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits_before_crit + 1);
        assert_eq!(COMMITTED.load(Relaxed), committed0);

        TEST_HEADROOM.store(8 << 30, Relaxed);
        let mut rewarm = resource_map(1, &[2 * PAGE as u64]);
        assert!(unsafe { alloc_map(rewarm.as_mut_ptr().cast()) });
        unsafe { free_map(rewarm.as_mut_ptr().cast()) };
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 2 * PAGE as u64);

        drop(arena);
        assert_eq!(COMMITTED.load(Relaxed), committed0);
    }

    #[test]
    fn shrinking_reuse_rollback_absorbs_pending_tail_and_success_trims_outside_locks() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE};

        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let _arena = TestArena::open(8, 16 * PAGE as u64);
        let committed0 = COMMITTED.load(Relaxed);

        let mut four = resource_map(1, &[4 * PAGE as u64]);
        assert!(unsafe { alloc_map(four.as_mut_ptr().cast()) });
        let base_addr = four[3] as usize;
        unsafe { free_map(four.as_mut_ptr().cast()) };

        let decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let mut fail_after_shrink = resource_map(2, &[3 * PAGE as u64, 10 * PAGE as u64]);
        assert!(!unsafe { alloc_map(fail_after_shrink.as_mut_ptr().cast()) });
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 4 * PAGE as u64);
        assert_eq!(state().as_ref().expect("open").warm.bytes, 4 * PAGE as u64);

        let mut three = resource_map(1, &[3 * PAGE as u64]);
        assert!(unsafe { alloc_map(three.as_mut_ptr().cast()) });
        assert_eq!(three[3] as usize, base_addr);
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0 + 1);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);
        for p in 0..3 {
            assert_eq!(query_page_state(base_addr + p * PAGE), MEM_COMMIT);
        }
        assert_eq!(query_page_state(base_addr + 3 * PAGE), MEM_RESERVE);

        unsafe { free_map(three.as_mut_ptr().cast()) };
    }

    #[test]
    fn storage_destination_stays_committed_and_unavailable_until_write_finishes() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE};
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let arena = TestArena::open(1, PAGE as u64);
        TEST_HEADROOM.store(0, Relaxed);
        let mut map = single_virtual_map(SLOT as u64);
        assert!(unsafe { alloc_map(map.as_mut_ptr()) });
        TEST_WRITING.store(arena.base + SLOT - 1, Relaxed);
        unsafe { free_map(map.as_mut_ptr()) };
        reclaim_kept();
        assert!(!unsafe { alloc_map(map.as_mut_ptr()) });
        assert_eq!(query_page_state(arena.base), MEM_COMMIT);
        assert_eq!(TEST_USED.load(Relaxed), 0);
        TEST_WRITING.store(0, Relaxed);
        assert!(unsafe { alloc_map(map.as_mut_ptr()) });
        assert_eq!(map_dest(&map), arena.base);
        unsafe { free_map(map.as_mut_ptr()) };
        assert_eq!(query_page_state(arena.base), MEM_RESERVE);
    }

    #[test]
    fn publication_keeps_window_and_whole_page_lengths_with_their_base() {
        let publication = ArenaPublication::new();
        let start = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            scope.spawn(|| {
                start.wait();
                for _ in 0..10_000 {
                    publication.publish(PAGE, PAGE + 1);
                    publication.publish(0, 0);
                    publication.publish(4 * PAGE, 2 * PAGE + 3);
                }
            });
            start.wait();
            for _ in 0..10_000 {
                assert!([(0, 0), (PAGE, PAGE + 1), (4 * PAGE, 2 * PAGE + 3)].contains(&publication.window()));
                assert!([(0, 0), (PAGE, PAGE), (4 * PAGE, 2 * PAGE)].contains(&publication.arena()));
            }
        });
        assert_eq!(publication.window(), (4 * PAGE, 2 * PAGE + 3));
        assert_eq!(publication.arena(), (4 * PAGE, 2 * PAGE));
    }

    #[test]
    fn reopening_same_base_preserves_a_storage_destination() {
        use windows_sys::Win32::System::Memory::MEM_COMMIT;
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let arena = TestArena::open(2, 2 * PAGE as u64);
        let committed0 = COMMITTED.load(Relaxed);
        let mut first = single_virtual_map(PAGE as u64);
        assert!(unsafe { alloc_map(first.as_mut_ptr()) });
        TEST_WRITING.store(arena.base + SLOT, Relaxed);
        unsafe { free_map(first.as_mut_ptr()) };

        open(arena.base, 2 * PAGE);
        let mut second = single_virtual_map(PAGE as u64);
        assert!(unsafe { alloc_map(second.as_mut_ptr()) });
        assert_eq!(map_dest(&second), arena.base + PAGE);
        assert!(!unsafe { alloc_map(first.as_mut_ptr()) });
        assert_eq!(query_page_state(arena.base), MEM_COMMIT);
        TEST_WRITING.store(0, Relaxed);
        assert!(unsafe { alloc_map(first.as_mut_ptr()) });
        assert_eq!(map_dest(&first), arena.base);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 2 * PAGE as u64);
        unsafe {
            free_map(first.as_mut_ptr());
            free_map(second.as_mut_ptr());
        }
        drop(arena);
        assert_eq!(COMMITTED.load(Relaxed), committed0);
    }

    #[test]
    fn failed_decommits_and_free_during_tail_retry_preserve_ownership() {
        use windows_sys::Win32::System::Memory::{MEM_COMMIT, MEM_RESERVE};
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let arena = TestArena::open(4, 4 * PAGE as u64);
        let committed0 = COMMITTED.load(Relaxed);
        let mut four = single_virtual_map(4 * PAGE as u64);
        let mut three = single_virtual_map(3 * PAGE as u64);

        assert!(unsafe { alloc_map(four.as_mut_ptr()) });
        unsafe { free_map(four.as_mut_ptr()) };
        FAIL_DECOMMIT.store(true, Relaxed);
        assert!(unsafe { alloc_map(three.as_mut_ptr()) });
        let tail = arena.base + 3 * PAGE;
        assert_eq!(query_page_state(tail), MEM_COMMIT);
        reclaim_kept();
        assert_eq!(query_page_state(tail), MEM_RESERVE);
        assert_eq!(COMMITTED.load(Relaxed), committed0 + 3 * PAGE as u64);
        unsafe { free_map(three.as_mut_ptr()) };
        reclaim_kept();
        assert_eq!(COMMITTED.load(Relaxed), committed0);

        // Free during an off-lock tail trim retry cannot race growing reuse.
        for fail_retry in [false, true] {
            assert!(unsafe { alloc_map(four.as_mut_ptr()) });
            unsafe { free_map(four.as_mut_ptr()) };
            FAIL_DECOMMIT.store(true, Relaxed);
            assert!(unsafe { alloc_map(three.as_mut_ptr()) });
            let retry = state().as_mut().unwrap().take_pending().unwrap();
            unsafe { free_map(three.as_mut_ptr()) };
            assert!(!unsafe { alloc_map(four.as_mut_ptr()) });
            FAIL_DECOMMIT.store(fail_retry, Relaxed);
            finish_decommits(Some(retry));
            let pages = if fail_retry { 4 } else { 3 };
            assert_eq!(COMMITTED.load(Relaxed), committed0 + pages * PAGE as u64);
            assert!(unsafe { alloc_map(four.as_mut_ptr()) });
            assert_eq!(map_dest(&four), arena.base);
            assert_eq!(COMMITTED.load(Relaxed), committed0 + 4 * PAGE as u64);
            unsafe { free_map(four.as_mut_ptr()) };
            reclaim_kept();
            assert_eq!(COMMITTED.load(Relaxed), committed0);
        }
    }

    #[test]
    fn warm_reuse_by_earlier_chunk_reclaims_for_buddy_coalescing_without_refusal() {
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let arena = TestArena::open(4, 16 * PAGE as u64);

        let mut p0 = resource_map(1, &[PAGE as u64]);
        let mut p1 = resource_map(1, &[PAGE as u64]);
        let mut p2 = resource_map(1, &[PAGE as u64]);
        let mut p3 = resource_map(1, &[PAGE as u64]);
        assert!(unsafe { alloc_map(p0.as_mut_ptr().cast()) });
        assert!(unsafe { alloc_map(p1.as_mut_ptr().cast()) });
        assert!(unsafe { alloc_map(p2.as_mut_ptr().cast()) });
        assert!(unsafe { alloc_map(p3.as_mut_ptr().cast()) });

        TEST_HEADROOM.store(HEADROOM_CRITICAL - 1, Relaxed);
        unsafe {
            free_map(p0.as_mut_ptr().cast());
            free_map(p3.as_mut_ptr().cast());
        }
        TEST_HEADROOM.store(8 << 30, Relaxed);
        unsafe { free_map(p2.as_mut_ptr().cast()) };
        assert_eq!(state().as_ref().expect("open").warm.bytes, PAGE as u64);

        let decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let refused_room0 = FRAME[REFUSED_ROOM].load(Relaxed);
        let refused_maps0 = FRAME[REFUSED_MAPS].load(Relaxed);

        let mut req = resource_map(2, &[PAGE as u64, 2 * PAGE as u64]);
        assert!(unsafe { alloc_map(req.as_mut_ptr().cast()) });
        assert_eq!(req[3] as usize, arena.base);
        assert_eq!(req[6] as usize, arena.base + 2 * PAGE);
        assert_eq!(FRAME[DECOMMITS].load(Relaxed), decommits0 + 1);
        assert_eq!(FRAME[REFUSED_ROOM].load(Relaxed), refused_room0);
        assert_eq!(FRAME[REFUSED_MAPS].load(Relaxed), refused_maps0);

        unsafe {
            free_map(req.as_mut_ptr().cast());
            free_map(p1.as_mut_ptr().cast());
        }
    }

    #[test]
    fn reopening_same_base_waits_for_in_flight_decommit_batch() {
        use windows_sys::Win32::System::Memory::MEM_COMMIT;
        for fail in [false, true] {
            let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
            let arena = TestArena::open(1, PAGE as u64);
            let committed0 = COMMITTED.load(Relaxed);
            let base = arena.base;
            let mut first = single_virtual_map(PAGE as u64);
            assert!(unsafe { alloc_map(first.as_mut_ptr()) });
            unsafe { free_map(first.as_mut_ptr()) };
            let batch = {
                let mut g = state();
                let st = g.as_mut().unwrap();
                st.warm.evict_over(0, &mut st.pending_decommits);
                st.take_pending().unwrap()
            };
            assert_eq!(ACTIVE_DECOMMITS.load(Ordering::Acquire), 1);
            let old_gen = batch.arena_gen;
            let worker = std::thread::spawn(move || open(base, PAGE));
            let deadline = std::time::Instant::now() + Duration::from_secs(5);
            while state().is_some() {
                assert!(std::time::Instant::now() < deadline);
                std::thread::yield_now();
            }
            assert!(!worker.is_finished());
            assert_eq!(query_page_state(base), MEM_COMMIT);
            FAIL_DECOMMIT.store(fail, Relaxed);
            finish_decommits(Some(batch));
            worker.join().unwrap();
            assert_eq!(ACTIVE_DECOMMITS.load(Ordering::Acquire), 0);
            assert_ne!(state().as_ref().unwrap().arena_gen, old_gen);
            assert!(unsafe { alloc_map(first.as_mut_ptr()) });
            assert_eq!(map_dest(&first), base);
            assert_eq!(query_page_state(base), MEM_COMMIT);
            assert_eq!(COMMITTED.load(Relaxed), committed0 + PAGE as u64);
            unsafe { free_map(first.as_mut_ptr()) };
            drop(arena);
            assert_eq!(COMMITTED.load(Relaxed), committed0);
        }
    }

    #[test]
    fn refusal_streak_yields_only_after_threshold_and_resets_on_epoch_change() {
        reset_refusal_streak();
        for _ in 0..REFUSAL_SPIN_THRESHOLD {
            assert!(!note_refusal(4));
        }
        assert!(note_refusal(4));
        assert!(!note_refusal(5));
        reset_refusal_streak();
    }

    #[test]
    fn warm_pool_eliminates_commit_decommit_syscalls_and_page_faults_under_streaming_churn() {
        let _serial = TEST_SERIAL.lock().unwrap_or_else(|e| e.into_inner());
        let _arena = TestArena::open(256, 256 * PAGE as u64);
        let sizes = [PAGE as u64, 2 * PAGE as u64, 4 * PAGE as u64, 8 * PAGE as u64];
        const ITERS: usize = 500;

        // Cold path (warm cap = 0): every alloc commits + faults pages, every free decommits.
        TEST_HEADROOM.store(HEADROOM_CRITICAL - 1, Relaxed);
        let cold_commits0 = FRAME[COMMITS].load(Relaxed);
        let cold_decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let t_cold = std::time::Instant::now();
        for _ in 0..ITERS {
            let mut map = resource_map(4, &sizes);
            assert!(unsafe { alloc_map(map.as_mut_ptr().cast()) });
            // Touch one byte per 4 KiB page as DirectStorage / decompression writes into it.
            for idx in 0..4 {
                let ptr = map[2 + idx * 3 + 1] as *mut u8;
                let bytes = sizes[idx] as usize;
                for off in (0..bytes).step_by(4096) {
                    // SAFETY: freshly committed writable arena block.
                    unsafe { ptr.add(off).write_volatile(0xAB) };
                }
            }
            unsafe { free_map(map.as_mut_ptr().cast()) };
        }
        let cold_elapsed = t_cold.elapsed();
        let cold_syscalls =
            (FRAME[COMMITS].load(Relaxed) - cold_commits0) + (FRAME[DECOMMITS].load(Relaxed) - cold_decommits0);

        // Warm path (healthy headroom): 4 initial commits, then 0 syscalls & 0 OS page zero-faults.
        TEST_HEADROOM.store(8 << 30, Relaxed);
        let warm_commits0 = FRAME[COMMITS].load(Relaxed);
        let warm_decommits0 = FRAME[DECOMMITS].load(Relaxed);
        let warm_hits0 = FRAME[WARM_HITS].load(Relaxed);
        let t_warm = std::time::Instant::now();
        for _ in 0..ITERS {
            let mut map = resource_map(4, &sizes);
            assert!(unsafe { alloc_map(map.as_mut_ptr().cast()) });
            for idx in 0..4 {
                let ptr = map[2 + idx * 3 + 1] as *mut u8;
                let bytes = sizes[idx] as usize;
                for off in (0..bytes).step_by(4096) {
                    // SAFETY: live warm writable arena block.
                    unsafe { ptr.add(off).write_volatile(0xCD) };
                }
            }
            unsafe { free_map(map.as_mut_ptr().cast()) };
        }
        let warm_elapsed = t_warm.elapsed();
        let warm_syscalls =
            (FRAME[COMMITS].load(Relaxed) - warm_commits0) + (FRAME[DECOMMITS].load(Relaxed) - warm_decommits0);
        let warm_hits = FRAME[WARM_HITS].load(Relaxed) - warm_hits0;

        eprintln!(
            "pager streaming churn ({ITERS}x 4-chunk maps = {} MiB touched): cold={cold_elapsed:?} ({cold_syscalls} syscalls) vs warm={warm_elapsed:?} ({warm_syscalls} syscalls, {warm_hits} warm hits, {:.1}x faster)",
            (ITERS * 15 * PAGE) >> 20,
            cold_elapsed.as_secs_f64() / warm_elapsed.as_secs_f64().max(1e-9),
        );
        assert_eq!(cold_syscalls, (ITERS * 8) as u64);
        assert_eq!(warm_syscalls, 4);
        assert_eq!(warm_hits, ((ITERS - 1) * 4) as u64);
        assert!(warm_elapsed < cold_elapsed, "warm reuse must be faster than cold commit/decommit");
    }
}
