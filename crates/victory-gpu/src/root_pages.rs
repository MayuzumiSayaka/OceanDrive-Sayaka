//! Root buffer address translation for scattered title pages. Each entry
//! names a GPU view of its physical source, rather than a 4 MiB host mirror.

use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::sync::atomic::{AtomicBool, AtomicUsize, AtomicU64, Ordering};
use std::collections::{BTreeMap, HashMap, VecDeque};

use crate::host::HostList;
use crate::shadow::Shadow;

const PAGE: u64 = 64 << 10;
/// One registry link per 4 MiB bucket. Invalidation still tests exact pages.
const PLAN_BUCKET_PAGES: u64 = 64;
const TEMPLATE_METADATA_LIMIT: u64 = 16 << 20;
const TEMPLATE_MIRROR_LIMIT: u64 = 128 << 20;
const PHYSICAL_VIEW_LIMIT: usize = 16384;
const PHYSICAL_VIEW_SPAN_LIMIT: u64 = PHYSICAL_VIEW_LIMIT as u64 * PAGE;
const PLAN_IDLE_FRAMES: u64 = 120;

/// Multi-page contiguous root imports (`VICTORY_ROOT_CONTIGUOUS_VIEWS=1`, off
/// by default). Variable-offset multi-MiB spans fragment `SOURCES` and trigger
/// repeated `OpenExistingHeapFromAddress1` stalls during command translation;
/// fixed 64 KiB physical pages are imported once and reused across all plans.
fn contiguous_views() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("VICTORY_ROOT_CONTIGUOUS_VIEWS"))
}

type PhysicalKey = (usize, u64, u64, u64);
struct PhysicalViews {
    entries: BTreeMap<PhysicalKey, Arc<PhysicalView>>,
    bytes: u64,
}

impl PhysicalViews {
    fn remove(&mut self, key: &PhysicalKey) -> Option<Arc<PhysicalView>> {
        let view = self.entries.remove(key)?;
        self.bytes -= key.3;
        Some(view)
    }

    fn covering(&self, key: PhysicalKey, frame: u64) -> Option<Page> {
        let (section, generation, offset, bytes) = key;
        let end = offset.checked_add(bytes)?;
        // Search only nearby starts. A miss is cheap and retains the exact
        // import path. Only complete views can satisfy a different span.
        let (view, shadow, bias) = self.entries.range((section, generation, 0, 0)..=(section, generation, offset, u64::MAX))
            .rev().take(16).filter_map(|(&(_, _, start, size), view)| {
                if end > start.checked_add(size)? { return None; }
                let shadow = view.shadow.get()?.as_ref()?;
                let bias = shadow.offset(shadow.span().0).checked_add(offset - start)?;
                if bias.checked_add(bytes)? > u64::from(u32::MAX) + 1 { return None; }
                Some((size, view, shadow, u32::try_from(bias).ok()?))
            }).min_by_key(|&(size, ..)| size).map(|(_, view, shadow, bias)| (view, shadow, bias))?;
        view.used.fetch_max(frame, Ordering::Relaxed);
        Some(Page { shadow: shadow.clone(), offset: bias })
    }
}

static SOURCES: Mutex<PhysicalViews> = Mutex::new(PhysicalViews { entries: BTreeMap::new(), bytes: 0 });

struct PhysicalView {
    shadow: OnceLock<Option<Arc<Shadow>>>,
    used: AtomicU64,
}

enum PhysicalLookup {
    Ready(Page),
    Import(Option<Arc<PhysicalView>>),
}
static PLANS: Mutex<BTreeMap<u64, Vec<Weak<Validity>>>> = Mutex::new(BTreeMap::new());
static LIVE_INDEXED: AtomicUsize = AtomicUsize::new(0);
type PlanKey = (u64, u64);
#[derive(Default)]
struct Templates {
    plans: HashMap<PlanKey, Arc<Plan>>,
    order: VecDeque<(PlanKey, usize)>,
    metadata: u64,
    mirrors: MirrorRefs,
}
static TEMPLATES: Mutex<Option<Templates>> = Mutex::new(None);
static CACHE_PRESSURE: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static CONTIGUOUS_IMPORTS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static COVERING_REUSES: AtomicU64 = AtomicU64::new(0);

/// Count a mirrored backing once even when several cached plans retain it.
/// Keys identify retained Shadow objects, not title virtual addresses.
#[derive(Default)]
struct MirrorRefs {
    held: HashMap<usize, (usize, u64)>,
    bytes: u64,
}

impl MirrorRefs {
    fn extra(&self, sources: &[(usize, u64)]) -> u64 {
        sources.iter().filter(|(key, _)| !self.held.contains_key(key)).map(|(_, bytes)| bytes).sum()
    }

    fn add(&mut self, sources: &[(usize, u64)]) {
        for &(key, bytes) in sources {
            let entry = self.held.entry(key).or_insert_with(|| { self.bytes += bytes; (0, bytes) });
            entry.0 += 1;
        }
    }

    fn remove(&mut self, sources: &[(usize, u64)]) {
        for &(key, _) in sources {
            let entry = self.held.get_mut(&key).unwrap();
            entry.0 -= 1;
            if entry.0 == 0 {
                self.bytes -= self.held.remove(&key).unwrap().1;
            }
        }
    }
}

impl Templates {
    fn remove(&mut self, key: &PlanKey) -> Option<Arc<Plan>> {
        let plan = self.plans.remove(key)?;
        self.metadata -= plan.metadata_bytes();
        self.mirrors.remove(&plan.cache_mirrors);
        Some(plan)
    }

    fn admit(&mut self, key: PlanKey, plan: Arc<Plan>) -> Vec<Arc<Plan>> {
        self.admit_limited(key, plan, TEMPLATE_METADATA_LIMIT, TEMPLATE_MIRROR_LIMIT, 16384)
    }

    fn admit_limited(&mut self, key: PlanKey, plan: Arc<Plan>, metadata_limit: u64, mirror_limit: u64, entries: usize) -> Vec<Arc<Plan>> {
        let mut retired: Vec<_> = self.remove(&key).into_iter().collect();
        let metadata = plan.metadata_bytes();
        let own_mirrors: u64 = plan.cache_mirrors.iter().map(|(_, bytes)| bytes).sum();
        // A caller may need a large plan, but that does not justify retaining
        // it in the cache or evicting useful smaller entries to make it fit.
        if metadata > metadata_limit || own_mirrors > mirror_limit {
            CACHE_PRESSURE[1].fetch_add(1, Ordering::Relaxed);
            return retired;
        }
        while self.plans.len() >= entries || self.metadata + metadata > metadata_limit
            || self.mirrors.bytes + self.mirrors.extra(&plan.cache_mirrors) > mirror_limit
        {
            let (old, id) = self.order.pop_front().expect("template eviction order");
            if self.plans.get(&old).is_some_and(|old| old.id == id) {
                retired.extend(self.remove(&old));
                CACHE_PRESSURE[0].fetch_add(1, Ordering::Relaxed);
            }
        }
        self.metadata += metadata;
        self.mirrors.add(&plan.cache_mirrors);
        self.order.push_back((key, plan.id));
        self.plans.insert(key, plan);
        if self.order.len() > 32768 {
            self.order.retain(|(key, id)| self.plans.get(key).is_some_and(|plan| plan.id == *id));
        }
        retired
    }
}

struct Validity {
    retired: AtomicBool,
    indexed: bool,
    key: PlanKey,
}

fn plan_buckets(first_page: u64, end_page: u64) -> std::ops::Range<u64> {
    first_page / PLAN_BUCKET_PAGES..end_page.div_ceil(PLAN_BUCKET_PAGES)
}

impl Drop for Validity {
    fn drop(&mut self) {
        if self.indexed { LIVE_INDEXED.fetch_sub(1, Ordering::SeqCst); }
    }
}

pub(crate) struct Page {
    pub(crate) shadow: Arc<Shadow>,
    offset: u32,
}

impl Page {
    fn exact(shadow: Arc<Shadow>) -> Self {
        let offset = shadow.offset(shadow.span().0) as u32;
        Self { shadow, offset }
    }
}

pub(crate) struct Plan {
    pub(crate) pages: Vec<Option<Page>>,
    bias: u32,
    len: u32,
    id: usize,
    sources: Vec<(Arc<Shadow>, u64, u64)>,
    cache_mirrors: Vec<(usize, u64)>,
    linear: bool,
    precise_shared: bool,
    validity: Arc<Validity>,
    used: AtomicU64,
}

impl Plan {
    pub(crate) fn get(address: u64, len: u64) -> Option<Arc<Self>> {
        let key = (address, len);
        {
            let cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(plan) = cache.as_ref().and_then(|c| c.plans.get(&key)).filter(|p| p.current()) {
                return Some(plan.clone());
            }
        }
        loop {
            // Hold the mapping snapshot across publication. Registration can
            // still invalidate a completed plan before it enters the cache.
            let mut mapping = Some(crate::watch::title_memory_reading());
            let plan = Arc::new(Self::open_mapped(address, len, contiguous_views(), &mut mapping)?);
            let (winner, retired) = {
                let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
                let cache = cache.get_or_insert_with(Templates::default);
                if let Some(existing) = cache.plans.get(&key).filter(|plan| plan.current()) {
                    (Some(existing.clone()), Vec::new())
                } else if plan.current() {
                    (Some(plan.clone()), cache.admit(key, plan.clone()))
                } else {
                    (None, Vec::new())
                }
            };
            drop(mapping);
            drop(retired);
            if winner.is_some() {
                return winner;
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn open(address: u64, len: u64) -> Option<Self> {
        let mut mapping = Some(crate::watch::title_memory_reading());
        Self::open_mapped(address, len, contiguous_views(), &mut mapping)
    }

    #[cfg(test)]
    fn open_contiguous(address: u64, len: u64) -> Option<Self> {
        let mut mapping = Some(crate::watch::title_memory_reading());
        Self::open_mapped(address, len, true, &mut mapping)
    }

    fn open_mapped(
        address: u64, len: u64, allow_contiguous: bool, mapping: &mut Option<crate::watch::Reading>,
    ) -> Option<Self> {
        let end = address.checked_add(len)?;
        let first = address & !(PAGE - 1);
        let span = u32::try_from(end - first).ok()?;
        let limit = end.checked_next_multiple_of(PAGE)?;
        loop {
            let mut registered = crate::shadow::in_buffer(address, len);
            let try_linear = allow_contiguous && u64::from(span) > PAGE && registered.is_none();
            if try_linear
                && let Some(page) = contiguous_view(first, limit - first, mapping)
                && let Some(plan) = crate::shadow::with_unregistered(address, len, || {
                    Self::from_pages(address, len, span, vec![Some(page)], true, false)
                })
            {
                return Some(plan);
            }
            if try_linear {
                // A registered buffer can appear while the import opens.
                registered = crate::shadow::in_buffer(address, len);
            }
            // Index the incomplete plan before letting remaps pass. The
            // existing write-side index invalidates only overlapping plans.
            let validity = Self::track(address, len);
            if registered.is_some() {
                drop(mapping.take());
                let shadow = crate::shadow::find(address, len);
                *mapping = Some(crate::watch::title_memory_reading());
                if validity.retired.load(Ordering::Acquire) { continue; }
                if let Some(shadow) = shadow {
                    let offset = (shadow.offset(address) as u32).wrapping_sub((address - first) as u32);
                    return Some(Self::from_tracked_pages(address, len, span, vec![Some(Page { shadow, offset })], true, true, validity));
                }
            }
            let Some(pages) = scattered_pages(first, limit, allow_contiguous, try_linear, mapping, &validity) else { continue; };
            return Some(Self::from_tracked_pages(address, len, span, pages, false, false, validity));
        }
    }

    fn from_pages(address: u64, len: u64, span: u32, pages: Vec<Option<Page>>, linear: bool, registered: bool) -> Self {
        Self::from_tracked_pages(address, len, span, pages, linear, registered, Self::track(address, len))
    }

    fn from_tracked_pages(address: u64, len: u64, span: u32, pages: Vec<Option<Page>>, linear: bool, registered: bool, validity: Arc<Validity>) -> Self {
        let first = address & !(PAGE - 1);
        static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let mut seen = std::collections::HashSet::new();
        let precise_shared = linear && !registered;
        let sources: Vec<_> = pages.iter().flatten().filter_map(|p| {
            seen.insert(Arc::as_ptr(&p.shadow) as usize).then(|| {
                let (at, bytes) = if registered {
                    (address, len)
                } else if precise_shared && p.shadow.shares_storage() {
                    let (base, imported) = p.shadow.span();
                    let offset = u64::from(p.offset) - p.shadow.offset(base);
                    // Narrow loads read a containing dword. Halfwords also
                    // issue the adjacent load before selecting the result.
                    let from = base + offset + (address - first);
                    let to = ((from + len).next_multiple_of(4) + 4).min(base + imported);
                    (from & !3, to - (from & !3))
                } else { p.shadow.span() };
                (p.shadow.clone(), at, bytes)
            })
        }).collect();
        let cache_mirrors = sources.iter().filter(|(shadow, _, _)| !shadow.shares_storage())
            .map(|(shadow, _, _)| (Arc::as_ptr(shadow) as usize, shadow.width())).collect();
        Self { pages, bias: (address - first) as u32, len: span, id, sources, cache_mirrors, linear, precise_shared, validity,
            used: AtomicU64::new(crate::frame::current()) }
    }

    fn track(address: u64, len: u64) -> Arc<Validity> {
        let indexed = len != 0;
        let validity = Arc::new(Validity { retired: AtomicBool::new(false), indexed, key: (address, len) });
        if indexed {
            LIVE_INDEXED.fetch_add(1, Ordering::SeqCst);
            let mut plans = PLANS.lock().unwrap_or_else(|e| e.into_inner());
            for bucket in plan_buckets(address / PAGE, (address + len).div_ceil(PAGE)) {
                let at = plans.entry(bucket).or_default();
                if at.len() > 64 {
                    at.retain(|p| p.upgrade().is_some_and(|p| !p.retired.load(Ordering::Acquire)));
                }
                at.push(Arc::downgrade(&validity));
            }
        }
        validity
    }

    pub(crate) fn current(&self) -> bool { !self.validity.retired.load(Ordering::Acquire) }

    fn metadata_bytes(&self) -> u64 {
        let (address, len) = self.validity.key;
        let links = if self.validity.indexed {
            let buckets = plan_buckets(address / PAGE, (address + len).div_ceil(PAGE));
            (buckets.end - buckets.start) as usize * std::mem::size_of::<Weak<Validity>>()
        } else { 0 };
        (std::mem::size_of::<Self>() + 2 * std::mem::size_of::<usize>()
            + std::mem::size_of::<Validity>() + 2 * std::mem::size_of::<usize>()
            + links
            + self.pages.capacity() * std::mem::size_of::<Option<Page>>()
            + self.sources.capacity() * std::mem::size_of::<(Arc<Shadow>, u64, u64)>()
            + self.cache_mirrors.capacity() * std::mem::size_of::<(usize, u64)>()) as u64
    }

    /// Header: byte bias, view length, null descriptor, page count. Each
    /// following pair is an absolute descriptor index and its byte offset.
    #[cfg(test)]
    pub(crate) fn directory(&self, base: u32) -> Vec<u32> {
        let null = base + self.pages.len() as u32;
        let mut words = vec![0; self.directory_words()];
        self.write_directory(&mut words, null, |index, _| Some(base + index as u32)).unwrap();
        words
    }

    #[cfg(test)]
    pub(crate) fn directory_slots(&self, slots: &[u32], null: u32) -> Vec<u32> {
        let mut words = vec![0; self.directory_words()];
        self.write_directory(&mut words, null, |index, _| Some(slots[index])).unwrap();
        words
    }

    pub(crate) fn directory_words(&self) -> usize {
        4 + 2 * self.pages.len()
    }

    pub(crate) fn write_directory(
        &self, words: &mut [u32], null: u32, mut slot: impl FnMut(usize, &Page) -> Option<u32>,
    ) -> Option<()> {
        let kind = self.pages.len() as u32 | if self.linear { 1 << 31 } else { 0 };
        words[..4].copy_from_slice(&[self.bias, self.len, null, kind]);
        for (index, (words, page)) in words[4..].chunks_exact_mut(2).zip(&self.pages).enumerate() {
            let entry = match page {
                Some(page) => [slot(index, page)?, page.offset],
                None => [null, 0],
            };
            words.copy_from_slice(&entry);
        }
        Some(())
    }

    pub(crate) fn refresh(&self, list: &HostList) -> bool {
        let first = list.first_use(0xc000_0000_0000_0000 | self.id);
        if first { self.used.store(crate::frame::current(), Ordering::Relaxed); }
        for (shadow, at, bytes) in &self.sources {
            if first && self.precise_shared && shadow.shares_storage() {
                list.defer_shared_root_read(shadow, *at, *bytes);
            } else if first || !shadow.shares_storage() {
                shadow.refresh(list, *at, *bytes);
            }
        }
        first
    }
}

fn physical_key(at: u64, bytes: u64) -> Option<PhysicalKey> {
    let crate::inplace::Cover::Run(section, offset) = crate::inplace::cover(at as usize, bytes as usize) else {
        return None;
    };
    Some((section, crate::inplace::section_generation(section), offset, bytes))
}

fn lookup_view(key: PhysicalKey) -> PhysicalLookup {
    let frame = crate::frame::current();
    let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
    if let Some(view) = sources.entries.get(&key)
        && let Some(Some(shadow)) = view.shadow.get()
    {
        view.used.fetch_max(frame, Ordering::Relaxed);
        return PhysicalLookup::Ready(Page::exact(shadow.clone()));
    }
    if let Some(view) = sources.covering(key, frame) {
        COVERING_REUSES.fetch_add(1, Ordering::Relaxed);
        return PhysicalLookup::Ready(view);
    }
    PhysicalLookup::Import(reserve_view_in(&mut sources, key, frame))
}

fn reserve_view_in(sources: &mut PhysicalViews, key: PhysicalKey, frame: u64) -> Option<Arc<PhysicalView>> {
    if let Some(source) = sources.entries.get(&key) {
        source.used.fetch_max(frame, Ordering::Relaxed);
        return Some(source.clone());
    }
    if sources.entries.len() >= PHYSICAL_VIEW_LIMIT || key.3 > PHYSICAL_VIEW_SPAN_LIMIT - sources.bytes {
        return None;
    }
    let source = Arc::new(PhysicalView { shadow: OnceLock::new(), used: AtomicU64::new(frame) });
    sources.entries.insert(key, source.clone());
    sources.bytes += key.3;
    Some(source)
}

fn open_view(
    key: PhysicalKey, entry: Option<Arc<PhysicalView>>,
    create: impl FnOnce() -> Option<Arc<Shadow>>,
) -> Option<Arc<Shadow>> {
    // Active lists can use a view even when the cache has no room for it.
    let Some(entry) = entry else { return create() };
    let shadow = entry.shadow.get_or_init(create).clone();
    if shadow.is_none() {
        // A transient device/import failure remains retryable. A later
        // holder can remove only this failed reservation, never a successor.
        let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
        if sources.entries.get(&key).is_some_and(|current| Arc::ptr_eq(current, &entry)) {
            sources.remove(&key);
        }
    }
    shadow
}

fn scattered_pages(first: u64, limit: u64, allow_contiguous: bool, tried_full: bool,
    mapping: &mut Option<crate::watch::Reading>, validity: &Validity,
) -> Option<Vec<Option<Page>>> {
    let mut pages = Vec::with_capacity(((limit - first) / PAGE) as usize);
    let mut at = first;
    while at < limit {
        let end = if allow_contiguous {
            crate::inplace::physical_run_end(at as usize, limit as usize)
                .map_or(at + PAGE, |end| end as u64)
        } else {
            at + PAGE
        };
        if allow_contiguous && end - at > PAGE && !(tried_full && at == first && end == limit)
            && let Some(Page { shadow, offset }) = contiguous_view(at, end - at, mapping)
        {
            pages.extend((at..end).step_by(PAGE as usize).map(|page| {
                Some(Page { shadow: shadow.clone(), offset: offset + (page - at) as u32 })
            }));
        } else {
            // Fall back for this entire run after a refused import. Do not
            // retry imports of each successively smaller suffix.
            for page in (at..end).step_by(PAGE as usize) {
                if validity.retired.load(Ordering::Acquire) { return None; }
                let source = contiguous_view(page, PAGE, mapping).or_else(|| {
                    // No physical allocation for a hole. Partially committed
                    // private pages still need an exact mirror for valid bytes.
                    if validity.retired.load(Ordering::Acquire) || !has_bytes(page) { return None; }
                    drop(mapping.take());
                    let mirror = crate::shadow::exact(page, PAGE);
                    *mapping = Some(crate::watch::title_memory_reading());
                    mirror.map(Page::exact)
                });
                pages.push(source);
            }
        }
        at = end;
    }
    (!validity.retired.load(Ordering::Acquire)).then_some(pages)
}

fn contiguous_view(at: u64, bytes: u64, mapping: &mut Option<crate::watch::Reading>) -> Option<Page> {
    let key @ (section, generation, offset, _) = physical_key(at, bytes)?;
    let entry = match lookup_view(key) {
        PhysicalLookup::Ready(page) => return Some(page),
        PhysicalLookup::Import(entry) => entry,
    };
    let captured = crate::shared::SectionImport::capture(at, bytes, section, generation, offset, mapping.as_ref()?);
    // Even a waiter on a concurrent import must release the mapping lease.
    drop(mapping.take());
    let shadow = open_view(key, entry, || Shadow::shared_root_import(at, bytes, captured?));
    *mapping = Some(crate::watch::title_memory_reading());
    if physical_key(at, bytes) != Some(key) {
        CONTIGUOUS_IMPORTS[1].fetch_add(1, Ordering::Relaxed);
        return None;
    }
    if shadow.is_some() {
        CONTIGUOUS_IMPORTS[0].fetch_add(1, Ordering::Relaxed);
    }
    shadow.map(Page::exact)
}
/// Only mapping producers call this. Recorded commands keep their old plan;
/// the next binding makes a new one with the replacement physical pages.
pub(crate) fn changed(at: usize, len: usize) {
    if LIVE_INDEXED.load(Ordering::SeqCst) == 0 { return; }
    let end = if len != 0 { at.saturating_add(len) } else { reservation_end(at) };
    if at >= end { return; }
    let (first_page, end_page) = (at as u64 / PAGE, (end as u64).div_ceil(PAGE));
    let mut guard = PLANS.lock().unwrap_or_else(|e| e.into_inner());
    let mut keys = std::collections::HashSet::new();
    for (_, held) in guard.range_mut(plan_buckets(first_page, end_page)) {
        held.retain(|weak| {
            let Some(plan) = weak.upgrade() else { return false };
            let (start, len) = plan.key;
            if start / PAGE >= end_page || (start + len).div_ceil(PAGE) <= first_page {
                return !plan.retired.load(Ordering::Acquire);
            }
            if !plan.retired.swap(true, Ordering::AcqRel) { keys.insert(plan.key); }
            false
        });
    }
    drop(guard);
    let retired: Vec<_> = {
        let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
        match cache.as_mut() {
            Some(cache) => keys.into_iter().filter_map(|k| {
                // A registration can race another plan being published at the
                // same address. Keep the replacement if it is current.
                if cache.plans.get(&k).is_some_and(|plan| !plan.current()) {
                    cache.remove(&k)
                } else {
                    None
                }
            }).collect(),
            None => Vec::new(),
        }
    };
    drop(retired);
}

fn reservation_end(at: usize) -> usize {
    use windows_sys::Win32::System::Memory as mem;
    let mut end = at;
    loop {
        let mut info: mem::MEMORY_BASIC_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { mem::VirtualQuery(end as *const _, &mut info, size_of_val(&info)) } == 0
            || info.AllocationBase as usize != at { return end; }
        end = info.BaseAddress as usize + info.RegionSize;
    }
}

pub(crate) fn retire_section(section: usize) {
    let retired: Vec<_> = {
        let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<_> = sources.entries.range((section, 0, 0, 0)..=(section, u64::MAX, u64::MAX, u64::MAX))
            .map(|(k, _)| *k).collect();
        keys.into_iter().filter_map(|k| sources.remove(&k)).collect()
    };
    for view in retired { crate::host::retire(view); }
}

pub(crate) fn sweep() {
    let frame = crate::frame::current();
    let old_plans: Vec<_> = {
        let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
        match cache.as_mut() {
            Some(cache) => {
                let keys: Vec<_> = cache.plans.iter().filter(|(_, p)| p.used.load(Ordering::Relaxed).saturating_add(PLAN_IDLE_FRAMES) < frame)
                    .map(|(key, _)| *key).collect();
                keys.into_iter().filter_map(|k| cache.remove(&k)).collect()
            }
            None => Vec::new(),
        }
    };
    for plan in old_plans { crate::host::retire(plan); }
    let (cached, metadata, mirrors, backing) = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner()).as_ref()
        .map_or((0, 0, 0, 0), |cache| (cache.plans.len(), cache.metadata, cache.mirrors.held.len(), cache.mirrors.bytes));
    let [evicted, skipped] = CACHE_PRESSURE.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if cached != 0 || evicted + skipped != 0 {
        tracing::info!(cached, mirrors, evicted, oversized_not_cached = skipped,
            metadata_mib = metadata as f64 / (1 << 20) as f64,
            mirror_span_mib = backing as f64 / (1 << 20) as f64,
            "paged-root cache ownership: 16 MiB plan metadata and 128 MiB distinct mirrored-span limits; active/retired work and other caches remain separate");
    }
    {
        let mut plans = PLANS.lock().unwrap_or_else(|e| e.into_inner());
        plans.retain(|_, held| {
            held.retain(|p| p.upgrade().is_some_and(|p| !p.retired.load(Ordering::Acquire)));
            !held.is_empty()
        });
    }
    let (count, bytes, retired): (usize, u64, Vec<_>) = {
        let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<_> = sources.entries.iter().filter(|(_, view)| {
            view.used.load(Ordering::Relaxed).saturating_add(120) < frame
                && Arc::strong_count(view) == 1
                && view.shadow.get().and_then(Option::as_ref).is_some_and(|shadow| Arc::strong_count(shadow) == 1)
        })
            .take(256).map(|(k, _)| *k).collect();
        let retired = keys.into_iter().filter_map(|k| sources.remove(&k)).collect();
        (sources.entries.len(), sources.bytes, retired)
    };
    for view in retired { crate::host::retire(view); }
    if count != 0 {
        tracing::info!(count, limit = PHYSICAL_VIEW_LIMIT, span_mib = bytes >> 20,
            "Paged roots cache shared physical source views");
    }
    let [ready, invalidated] = CONTIGUOUS_IMPORTS.each_ref().map(|n| n.swap(0, Ordering::Relaxed));
    if ready + invalidated != 0 {
        tracing::info!(ready, invalidated, "Contiguous root views imported outside the mapping lease");
    }
    let reused = COVERING_REUSES.swap(0, Ordering::Relaxed);
    if reused != 0 {
        tracing::info!(reused, "paged root ranges reused a covering physical view");
    }
}

fn has_bytes(at: u64) -> bool {
    use windows_sys::Win32::System::Memory as mem;
    if crate::inplace::shown_bytes(at as usize, PAGE as usize).is_some_and(|n| n != 0) {
        return true;
    }
    let mut next = at as usize;
    let end = next + PAGE as usize;
    while next < end {
        let mut info: mem::MEMORY_BASIC_INFORMATION = unsafe { std::mem::zeroed() };
        if unsafe { mem::VirtualQuery(next as *const _, &mut info, size_of_val(&info)) } == 0 { break; }
        if info.State == mem::MEM_COMMIT && info.Protect & mem::PAGE_NOACCESS == 0 { return true; }
        next = (info.BaseAddress as usize + info.RegionSize).min(end);
    }
    false
}

#[cfg(test)]
mod tests {
    use super::*;
    use windows::Win32::Graphics::Direct3D12::*;
    use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT_R32_TYPELESS;
    use windows::Win32::Graphics::Direct3D::Fxc::D3DCompile;
    use windows::Win32::Graphics::Direct3D::ID3DBlob;
    use windows::core::{Interface, s};
    use windows_sys::Win32::System::Memory as mem;

    #[test]
    fn mirrored_backing_is_counted_once_across_cached_owners() {
        let mut refs = MirrorRefs::default();
        let one = [(1, 64), (2, 128)];
        let two = [(2, 128), (3, 256)];
        assert_eq!(refs.extra(&one), 192);
        refs.add(&one);
        assert_eq!(refs.extra(&two), 256);
        refs.add(&two);
        assert_eq!(refs.bytes, 448);
        refs.remove(&one);
        assert_eq!(refs.bytes, 384, "the second owner retains backing 2");
        refs.remove(&two);
        assert_eq!(refs.bytes, 0);
        assert!(refs.held.is_empty());
    }

    #[test]
    fn byte_pressure_retires_cache_ownership_without_invalidating_active_plans() {
        // Metadata-only model addresses, outside title/process allocations.
        let base = 1u64 << 60;
        let first = Arc::new(Plan::open(base + PAGE, 0).unwrap());
        let second = Arc::new(Plan::open(base + 2 * PAGE, 0).unwrap());
        let limit = first.metadata_bytes();
        let mut cache = Templates::default();
        assert!(cache.admit_limited((base + PAGE, 0), first.clone(), limit, TEMPLATE_MIRROR_LIMIT, 8).is_empty());
        let retired = cache.admit_limited((base + 2 * PAGE, 0), second.clone(), limit, TEMPLATE_MIRROR_LIMIT, 8);
        assert_eq!(retired.len(), 1);
        assert!(Arc::ptr_eq(&retired[0], &first));
        assert_eq!(cache.plans.len(), 1);
        assert!(cache.metadata <= limit);
        assert!(first.current(), "cache pressure does not revoke an active physical-page snapshot");
        let mut oversized = Plan::open(base + 3 * PAGE, 0).unwrap();
        oversized.pages.reserve(128);
        assert!(oversized.metadata_bytes() > limit);
        assert!(cache.admit_limited((base + 3 * PAGE, 0), Arc::new(oversized), limit, TEMPLATE_MIRROR_LIMIT, 8).is_empty());
        assert!(Arc::ptr_eq(&cache.plans[&(base + 2 * PAGE, 0)], &second), "an uncacheable plan does not evict useful smaller entries");
        assert!(cache.remove(&(base + 2 * PAGE, 0)).is_some());
        assert_eq!((cache.metadata, cache.mirrors.bytes), (0, 0));
    }

    #[test]
    fn commits_and_whole_reservation_frees_invalidate_cached_holes() {
        unsafe {
            let base = mem::VirtualAlloc(std::ptr::null(), 2 * PAGE as usize, mem::MEM_RESERVE, mem::PAGE_NOACCESS);
            assert!(!base.is_null());
            let holes = Plan::get(base as u64, 2 * PAGE).unwrap();
            assert!(holes.pages.iter().all(Option::is_none));
            let at = base.cast::<u8>().add(PAGE as usize);
            assert_eq!(mem::VirtualAlloc(at.cast(), PAGE as usize, mem::MEM_COMMIT, mem::PAGE_READWRITE), at.cast());
            crate::watch::title_memory_allocated(at as usize, PAGE as usize);
            assert!(!holes.current());
            let committed = Plan::get(base as u64, 2 * PAGE).unwrap();
            assert!(committed.pages[0].is_none());
            assert!(committed.pages[1].is_some());
            crate::watch::title_memory_freed(base as usize, 0);
            assert!(!committed.current(), "len=0 invalidates the whole reserved allocation");
            assert_ne!(mem::VirtualFree(base, 0, mem::MEM_RELEASE), 0);
        }
    }

    #[test]
    fn contiguous_root_aliases_use_one_shared_gpu_view() {
        let host = crate::host::host().unwrap();
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let bytes = 2 * PAGE as usize;
            let section = mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE, 0, bytes as u32, std::ptr::null());
            assert!(!section.is_null());
            let view = mem::MapViewOfFile(section, mem::FILE_MAP_WRITE, 0, 0, bytes);
            let alias = mem::MapViewOfFile(section, mem::FILE_MAP_WRITE, 0, 0, bytes);
            assert!(!view.Value.is_null() && !alias.Value.is_null());
            crate::inplace::title_memory_section(section as usize, bytes as u64, true);
            for mapped in [view, alias] {
                crate::inplace::title_memory_view(mapped.Value as usize, bytes, section as usize, 0);
            }
            let plan = Plan::open_contiguous(view.Value as u64 + PAGE - 8, 16).unwrap();
            let other = Plan::open_contiguous(alias.Value as u64 + PAGE - 8, 16).unwrap();
            assert!(plan.linear && other.linear);
            assert_eq!(plan.pages.len(), 1);
            let page = plan.pages[0].as_ref().unwrap();
            assert!(page.shadow.shares_storage());
            assert!(Arc::ptr_eq(&page.shadow, &other.pages[0].as_ref().unwrap().shadow));
            assert_eq!(plan.directory(0), [PAGE as u32 - 8, PAGE as u32 + 8, 1, (1 << 31) | 1, 0, 0]);

            let _changing = crate::watch::title_memory_remapping();
            for mapped in [view, alias] {
                crate::watch::title_memory_unmapping(mapped.Value as usize, bytes);
                assert_ne!(mem::UnmapViewOfFile(mapped), 0);
            }
            assert!(!plan.current() && !other.current());
            crate::inplace::title_memory_section_gone(section as usize);
            windows_sys::Win32::Foundation::CloseHandle(section);
        }
    }

    #[test]
    fn default_root_plans_share_64k_physical_pages_across_overlapping_spans() {
        let host = crate::host::host().unwrap();
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let bytes = 3 * PAGE as usize;
            let section = mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE, 0, bytes as u32, std::ptr::null());
            assert!(!section.is_null());
            let view = mem::MapViewOfFile(section, mem::FILE_MAP_WRITE, 0, 0, bytes);
            assert!(!view.Value.is_null());
            crate::inplace::title_memory_section(section as usize, bytes as u64, true);
            crate::inplace::title_memory_view(view.Value as usize, bytes, section as usize, 0);

            let late = Plan::get(view.Value as u64 + PAGE, 2 * PAGE).unwrap();
            let early = Plan::get(view.Value as u64, 3 * PAGE).unwrap();
            assert!(!late.linear && !early.linear);
            assert_eq!(late.pages.len(), 2);
            assert_eq!(early.pages.len(), 3);
            assert!(Arc::ptr_eq(
                &late.pages[0].as_ref().unwrap().shadow,
                &early.pages[1].as_ref().unwrap().shadow,
            ));
            assert!(Arc::ptr_eq(
                &late.pages[1].as_ref().unwrap().shadow,
                &early.pages[2].as_ref().unwrap().shadow,
            ));

            let _changing = crate::watch::title_memory_remapping();
            crate::watch::title_memory_unmapping(view.Value as usize, bytes);
            assert_ne!(mem::UnmapViewOfFile(view), 0);
            assert!(!late.current() && !early.current());
            crate::inplace::title_memory_section_gone(section as usize);
            windows_sys::Win32::Foundation::CloseHandle(section);
        }
    }

    #[test]
    fn scattered_root_spans_reuse_descriptors_inside_each_section() {
        let host = crate::host::host().unwrap();
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let process = windows_sys::Win32::System::Threading::GetCurrentProcess();
            let base = mem::VirtualAlloc2(process, std::ptr::null(), 3 * PAGE as usize,
                mem::MEM_RESERVE | mem::MEM_RESERVE_PLACEHOLDER, mem::PAGE_NOACCESS, std::ptr::null_mut(), 0);
            assert!(!base.is_null());
            assert_ne!(mem::VirtualFree(base, 2 * PAGE as usize, mem::MEM_RELEASE | mem::MEM_PRESERVE_PLACEHOLDER), 0);
            let mut views = Vec::new();
            for (from, bytes) in [(0, 2 * PAGE), (2 * PAGE, PAGE)] {
                let at = base.cast::<u8>().add(from as usize);
                let section = mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                    mem::PAGE_READWRITE, 0, bytes as u32, std::ptr::null());
                assert!(!section.is_null());
                let view = mem::MapViewOfFile3(section, process, at.cast(), 0, bytes as usize,
                    mem::MEM_REPLACE_PLACEHOLDER, mem::PAGE_READWRITE, std::ptr::null_mut(), 0);
                assert_eq!(view.Value, at.cast());
                crate::inplace::title_memory_section(section as usize, bytes, true);
                crate::inplace::title_memory_view(at as usize, bytes as usize, section as usize, 0);
                views.push((section, view, bytes));
            }
            let plan = Plan::open_contiguous(base as u64, 3 * PAGE).unwrap();
            assert!(!plan.linear);
            assert_eq!(plan.sources.len(), 2);
            let first = plan.pages[0].as_ref().unwrap();
            let second = plan.pages[1].as_ref().unwrap();
            let third = plan.pages[2].as_ref().unwrap();
            assert!(Arc::ptr_eq(&first.shadow, &second.shadow));
            assert!(!Arc::ptr_eq(&first.shadow, &third.shadow));
            assert_eq!(plan.directory_slots(&[3, 3, 4], 5),
                [0, 3 * PAGE as u32, 5, 3, 3, 0, 3, PAGE as u32, 4, 0]);

            let _changing = crate::watch::title_memory_remapping();
            for (section, view, bytes) in views {
                crate::watch::title_memory_unmapping(view.Value as usize, bytes as usize);
                assert_ne!(mem::UnmapViewOfFile(view), 0);
                crate::inplace::title_memory_section_gone(section as usize);
                windows_sys::Win32::Foundation::CloseHandle(section);
            }
            assert!(!plan.current());
        }
    }

    #[test]
    fn gpu_reads_scattered_original_pages_across_a_page_boundary_without_mirrors() {
        let host = crate::host::host().unwrap();
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let process = windows_sys::Win32::System::Threading::GetCurrentProcess();
            let section = || mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE, 0, PAGE as u32, std::ptr::null());
            let sections = [section(), section(), section()];
            assert!(sections.iter().all(|s| !s.is_null()));
            let base = mem::VirtualAlloc2(process, std::ptr::null(), 2 * PAGE as usize,
                mem::MEM_RESERVE | mem::MEM_RESERVE_PLACEHOLDER, mem::PAGE_NOACCESS, std::ptr::null_mut(), 0);
            assert!(!base.is_null());
            assert_ne!(mem::VirtualFree(base, PAGE as usize, mem::MEM_RELEASE | mem::MEM_PRESERVE_PLACEHOLDER), 0);
            let mut views = Vec::new();
            for (index, handle) in sections[..2].iter().copied().enumerate() {
                let at = base.cast::<u8>().add(index * PAGE as usize);
                let view = mem::MapViewOfFile3(handle, process, at.cast(), 0, PAGE as usize,
                    mem::MEM_REPLACE_PLACEHOLDER, mem::PAGE_READWRITE, std::ptr::null_mut(), 0);
                assert_eq!(view.Value, at.cast());
                crate::inplace::title_memory_section(handle as usize, PAGE, true);
                crate::inplace::title_memory_view(at as usize, PAGE as usize, handle as usize, 0);
                at.write_bytes(if index == 0 { 7 } else { 23 }, PAGE as usize);
                views.push(view);
            }
            assert_eq!(crate::inplace::cover(base as usize, 2 * PAGE as usize), crate::inplace::Cover::Scattered);
            let address = base as u64 + PAGE - 8;
            let plan = Plan::get(address, 16).unwrap();
            assert!(Arc::ptr_eq(&plan, &Plan::get(address, 16).unwrap()), "reuse an unchanged mapping");
            assert!(plan.pages.iter().flatten().all(|p| p.shadow.shares_storage()));
            let words = plan.directory(0);
            let (directory, mapped) = host.shared_buffer(65536).unwrap();
            std::ptr::copy_nonoverlapping(words.as_ptr(), mapped.cast::<u32>(), words.len());
            let make_heap = |plan: &Plan| {
                let heap: ID3D12DescriptorHeap = host.device.CreateDescriptorHeap(&D3D12_DESCRIPTOR_HEAP_DESC {
                    Type: D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV, NumDescriptors: 3,
                    Flags: D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE, ..Default::default()
                }).unwrap();
                let step = host.device.GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV) as usize;
                for (index, page) in plan.pages.iter().enumerate() {
                    let page = page.as_ref().unwrap();
                    let desc = D3D12_SHADER_RESOURCE_VIEW_DESC {
                        Format: DXGI_FORMAT_R32_TYPELESS, ViewDimension: D3D12_SRV_DIMENSION_BUFFER,
                        Shader4ComponentMapping: D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING,
                        Anonymous: D3D12_SHADER_RESOURCE_VIEW_DESC_0 { Buffer: D3D12_BUFFER_SRV {
                            NumElements: (page.shadow.width() / 4) as u32, Flags: D3D12_BUFFER_SRV_FLAG_RAW,
                            ..Default::default()
                        } },
                    };
                    let mut handle = heap.GetCPUDescriptorHandleForHeapStart();
                    handle.ptr += index * step;
                    host.device.CreateShaderResourceView(&page.shadow.buffer, Some(&desc), handle);
                }
                heap
            };
            let heap = make_heap(&plan);
            const SOURCE: &str = r#"
#define RS "DescriptorTable(SRV(t0,numDescriptors=2)),SRV(t2),UAV(u0)"
ByteAddressBuffer pages[2] : register(t0);
ByteAddressBuffer directory : register(t2);
RWByteAddressBuffer output : register(u0);
[RootSignature(RS)] [numthreads(4,1,1)] void main(uint3 id : SV_DispatchThreadID) {
    uint byte = id.x * 4 + directory.Load(0);
    uint2 entry = directory.Load2(16 + (byte >> 16) * 8);
    output.Store(id.x * 4, pages[entry.x].Load(entry.y + (byte & 65535)));
}"#;
            let mut code: Option<ID3DBlob> = None;
            D3DCompile(SOURCE.as_ptr().cast(), SOURCE.len(), s!("paged-root"), None, None,
                s!("main"), s!("cs_5_1"), 0, 0, &mut code, None).unwrap();
            let code = code.unwrap();
            let bytes = std::slice::from_raw_parts(code.GetBufferPointer().cast::<u8>(), code.GetBufferSize());
            let root: ID3D12RootSignature = host.device.CreateRootSignature(0, bytes).unwrap();
            let pso: ID3D12PipelineState = host.device.CreateComputePipelineState(&D3D12_COMPUTE_PIPELINE_STATE_DESC {
                pRootSignature: std::mem::transmute_copy(&root),
                CS: D3D12_SHADER_BYTECODE { pShaderBytecode: bytes.as_ptr().cast(), BytecodeLength: bytes.len() },
                ..Default::default()
            }).unwrap();
            let output = host.uav_buffer(65536).unwrap();
            let mut rig = crate::inplace::Rig::new(&host.device).unwrap();
            let run = |rig: &mut crate::inplace::Rig, heap: &ID3D12DescriptorHeap| {
                rig.run(|list| {
                    list.SetDescriptorHeaps(&[Some(heap.clone())]);
                    list.SetComputeRootSignature(&root);
                    list.SetPipelineState(&pso);
                    list.SetComputeRootDescriptorTable(0, heap.GetGPUDescriptorHandleForHeapStart());
                    list.SetComputeRootShaderResourceView(1, directory.GetGPUVirtualAddress());
                    list.SetComputeRootUnorderedAccessView(2, output.GetGPUVirtualAddress());
                    list.Dispatch(1, 1, 1);
                }).unwrap();
                rig.fetch(&output, 0, 16).unwrap()
            };
            assert_eq!(run(&mut rig, &heap), [vec![7; 8], vec![23; 8]].concat());
            base.cast::<u8>().add(PAGE as usize).write_bytes(31, 8);
            assert_eq!(run(&mut rig, &heap), [vec![7; 8], vec![31; 8]].concat(), "CPU updates require no refresh copy");
            {
                let _changing = crate::watch::title_memory_remapping();
                let at = base.cast::<u8>().add(PAGE as usize);
                crate::watch::title_memory_unmapping(at as usize, PAGE as usize);
                assert_ne!(mem::UnmapViewOfFile2(process, views[1], mem::MEM_PRESERVE_PLACEHOLDER), 0);
                let replacement = mem::MapViewOfFile3(sections[2], process, at.cast(), 0, PAGE as usize,
                    mem::MEM_REPLACE_PLACEHOLDER, mem::PAGE_READWRITE, std::ptr::null_mut(), 0);
                assert_eq!(replacement.Value, at.cast());
                crate::inplace::title_memory_section(sections[2] as usize, PAGE, true);
                crate::watch::title_memory_remapped(at as usize, PAGE as usize);
                crate::inplace::title_memory_view(at as usize, PAGE as usize, sections[2] as usize, 0);
                at.write_bytes(55, PAGE as usize);
                views[1] = replacement;
            }
            assert!(!plan.current(), "mapping producer invalidates the recorded page plan");
            let replacement = Plan::get(address, 16).unwrap();
            assert!(!Arc::ptr_eq(&plan, &replacement));
            assert!(Arc::ptr_eq(&plan.pages[0].as_ref().unwrap().shadow, &replacement.pages[0].as_ref().unwrap().shadow));
            assert!(!Arc::ptr_eq(&plan.pages[1].as_ref().unwrap().shadow, &replacement.pages[1].as_ref().unwrap().shadow));
            let replacement_heap = make_heap(&replacement);
            assert_eq!(run(&mut rig, &heap), [vec![7; 8], vec![31; 8]].concat(), "old GPU bindings retain original physical backing after remap");
            assert_eq!(run(&mut rig, &replacement_heap), [vec![7; 8], vec![55; 8]].concat(), "next binding sees replacement backing");
            // A second virtual alias must reuse the same physical import;
            // its view offset cannot depend on the first title address.
            let alias = mem::MapViewOfFile(sections[0], mem::FILE_MAP_WRITE, 0, 0, PAGE as usize);
            assert!(!alias.Value.is_null());
            crate::watch::title_memory_remapped(alias.Value as usize, PAGE as usize);
            crate::inplace::title_memory_view(alias.Value as usize, PAGE as usize, sections[0] as usize, 0);
            let alias_plan = Plan::get(alias.Value as u64, PAGE).unwrap();
            assert!(Arc::ptr_eq(&plan.pages[0].as_ref().unwrap().shadow, &alias_plan.pages[0].as_ref().unwrap().shadow));
            assert_eq!(alias_plan.pages[0].as_ref().unwrap().offset, plan.pages[0].as_ref().unwrap().offset);
            crate::watch::title_memory_unmapping(alias.Value as usize, PAGE as usize);
            assert_ne!(mem::UnmapViewOfFile(alias), 0);
            eprintln!("scattered root: 128 KiB of original backing, {} directory bytes, zero mirrored source bytes", words.len() * 4);
            drop((plan, replacement, alias_plan));
            for view in views {
                crate::watch::title_memory_unmapping(view.Value as usize, PAGE as usize);
                assert_ne!(mem::UnmapViewOfFile2(process, view, mem::MEM_PRESERVE_PLACEHOLDER), 0);
                assert_ne!(mem::VirtualFree(view.Value, 0, mem::MEM_RELEASE), 0);
            }
            for handle in sections {
                crate::inplace::title_memory_section_gone(handle as usize);
                windows_sys::Win32::Foundation::CloseHandle(handle);
            }
            assert_eq!(host.log_messages(), None);
        }
    }
}
