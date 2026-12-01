//! CPU-visible buffer heaps use the title's bytes directly. Resource backing
//! stays alive with recorded GPU work; no mirror, upload or readback is needed.
//! GPU-only heaps keep their device-local copies, and tiled textures keep their
//! layout conversion. The title's queue fences still govern CPU access.
//! Raw-addressed windows also share owned private storage or committed section
//! views. An independent section alias preserves recorded bindings across remaps;
//! unowned private memory, scattered backing and holes retain their copies.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};
use std::sync::{Arc, Mutex};
use std::collections::BTreeMap;

use windows::Win32::Graphics::Direct3D12::*;
use windows_sys::Win32::System::Memory as mem;

const BLOCK: u64 = 64 << 10;
static LIVE: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static RAW: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static REFUSED: AtomicU64 = AtomicU64::new(0);
static ACCESSES: AtomicU64 = AtomicU64::new(0);
// Import attempts, unowned private, scattered/holes, mapping busy, driver refusal.
static CANDIDATES: [AtomicU64; 5] = [const { AtomicU64::new(0) }; 5];

pub(crate) fn any_storage() -> bool { LIVE[0].load(Relaxed) != 0 }

pub(crate) fn eligible(heap: u32, dimension: u32, flags: u32) -> bool {
    // Upload/readback heaps contain buffers, without shader-write views.
    matches!(heap, 2 | 3) && dimension == 1 && flags & 4 == 0
        && crate::toggled!("VICTORY_SHARED_BUFFERS") && crate::queue::cuts()
}

#[derive(Clone)]
pub(crate) struct Source {
    _owner: Owner,
    start: u64,
    len: u64,
}

#[derive(Clone)]
enum Owner {
    Resource { _memory: crate::resource::Memory },
    Private { _memory: Arc<crate::watch::PrivateWatched> },
    Section,
}

#[derive(Clone, Copy)]
enum Backing {
    Private,
    Section(usize, u64, u64),
}

// SAFETY: resource/private owners retain the allocation. A section source is
// created under the mapping lease and retained only with Buffer's own view.
unsafe impl Send for Source {}
unsafe impl Sync for Source {}

impl Source {
    pub(crate) fn new(memory: crate::resource::Memory, start: u64, len: u64) -> Self {
        Self { _owner: Owner::Resource { _memory: memory }, start, len }
    }
}

struct View(usize);

impl Drop for View {
    fn drop(&mut self) {
        // SAFETY: our alias, after the resource and its heap were released.
        unsafe { mem::UnmapViewOfFile(mem::MEMORY_MAPPED_VIEW_ADDRESS { Value: self.0 as *mut _ }) };
    }
}

pub(crate) struct Buffer {
    // Release in this order: resource, heap, mapped alias, title allocation.
    pub(crate) buffer: ID3D12Resource,
    _heap: ID3D12Heap,
    _view: Option<View>,
    _source: Source,
    pub(crate) bias: u64,
    backing: Backing,
    raw: bool,
}

impl Buffer {
    pub(crate) fn open(device: &ID3D12Device, source: &Source) -> Option<Self> {
        let at = source.start & !(BLOCK - 1);
        let bytes = source.start.checked_add(source.len)?.checked_next_multiple_of(BLOCK)? - at;
        // Lookup holds the buffer registry lock. Never wait here for a
        // mapping writer that needs that lock to retire old bindings.
        let _mapping = crate::watch::title_memory_reading_now()?;
        Self::open_locked(device, source, at, bytes, false)
    }

    /// Raw windows have no resource owner. A private allocation lease or our
    /// own section view must keep every byte alive through recorded GPU work.
    pub(crate) fn raw(device: &ID3D12Device, start: u64, len: u64) -> Option<Self> {
        if !crate::toggled!("VICTORY_SHARED_RAW_BUFFERS") || !crate::queue::cuts() { return None; }
        CANDIDATES[0].fetch_add(1, Relaxed);
        let Some(_mapping) = crate::watch::title_memory_reading_now() else {
            CANDIDATES[3].fetch_add(1, Relaxed);
            return None;
        };
        Self::raw_mapped(device, start, len, &_mapping)
    }

    /// The page-table builder already holds this lease for its whole plan.
    pub(crate) fn raw_mapped(device: &ID3D12Device, start: u64, len: u64, _mapping: &crate::watch::Reading) -> Option<Self> {
        if !crate::toggled!("VICTORY_SHARED_RAW_BUFFERS") || !crate::queue::cuts() { return None; }
        let at = start & !(BLOCK - 1);
        let bytes = start.checked_add(len)?.checked_next_multiple_of(BLOCK)? - at;
        let owner = match crate::inplace::cover(at as usize, bytes as usize) {
            crate::inplace::Cover::Run(..) => Owner::Section,
            crate::inplace::Cover::None => match crate::watch::hold_private_watched(at as usize, bytes as usize) {
                Some(memory) => Owner::Private { _memory: memory },
                None => {
                    CANDIDATES[1].fetch_add(1, Relaxed);
                    return None;
                }
            },
            _ => {
                CANDIDATES[2].fetch_add(1, Relaxed);
                return None;
            }
        };
        Self::open_locked(device, &Source { _owner: owner, start, len }, at, bytes, true)
    }

    fn open_locked(device: &ID3D12Device, source: &Source, at: u64, bytes: u64, raw: bool) -> Option<Self> {
        let cover = crate::inplace::cover(at as usize, bytes as usize);
        let backing = match cover {
            crate::inplace::Cover::Run(section, offset) => Backing::Section(section,
                crate::inplace::section_generation(section), offset + source.start - at),
            _ => Backing::Private,
        };
        let (from, view) = match cover {
            crate::inplace::Cover::None => (at as usize, None),
            crate::inplace::Cover::Run(section, offset) => {
                // Use our own alias so the title can still change its views.
                let view = unsafe {
                    mem::MapViewOfFile(section as _, mem::FILE_MAP_WRITE,
                        (offset >> 32) as u32, offset as u32, bytes as usize)
                }.Value as usize;
                if view == 0 {
                    if raw { CANDIDATES[4].fetch_add(1, Relaxed); }
                    return None;
                }
                (view, Some(View(view)))
            }
            _ => return None,
        };
        // The driver validates residency and page protections once, here.
        let made = crate::inplace::open(device, crate::inplace::From::Part(from, bytes as usize))
            .and_then(|heap| crate::inplace::place(device, &heap, 0, bytes).map(|buffer| (buffer, heap)));
        let (buffer, heap) = match made {
            Ok(made) => made,
            Err(error) => {
                if raw { CANDIDATES[4].fetch_add(1, Relaxed); }
                if REFUSED.fetch_add(1, Relaxed) < 4 {
                    tracing::info!(%error, bytes, "CPU-visible buffer import refused; retaining its copy");
                }
                return None;
            }
        };
        LIVE[0].fetch_add(1, Relaxed);
        LIVE[1].fetch_add(source.len, Relaxed);
        if raw {
            RAW[0].fetch_add(1, Relaxed);
            RAW[1].fetch_add(source.len, Relaxed);
        }
        Some(Self { buffer, _heap: heap, _view: view, _source: source.clone(), bias: source.start - at,
            backing, raw })
    }

    fn raw_storage(&self) -> bool { self.raw }

    fn physical(&self, from: usize, to: usize) -> (Backing, usize, usize) {
        let backing = match self.backing {
            Backing::Private => Backing::Private,
            Backing::Section(section, generation, offset) => Backing::Section(section, generation,
                offset + from as u64 - self._source.start),
        };
        (backing, from, to)
    }

    pub(crate) fn aliases(&self, ranges: &[(usize, usize)]) -> Vec<(usize, usize)> {
        ranges.iter().flat_map(|&(from, to)| aliases(self.physical(from, to))).collect()
    }

    pub(crate) fn writing(&self, id: u64, range: (usize, usize), submission: u64) {
        self.access(id, range, submission, true);
    }

    pub(crate) fn reading(&self, id: u64, submission: u64) {
        let from = self._source.start as usize;
        self.access(id, (from, from + self._source.len as usize), submission, false);
    }

    fn access(&self, id: u64, range: (usize, usize), submission: u64, wrote: bool) {
        let physical = self.physical(range.0, range.1);
        {
            let mut writes = WRITES.lock().unwrap_or_else(|e| e.into_inner());
            if writes.insert((id, range, wrote, submission), physical).is_some() { return; }
            ACCESSES.fetch_add(1, Relaxed);
        }
        if wrote { crate::watch::gpu_written(&aliases(physical)); }
    }

    pub(crate) fn read_done(&self, id: u64, submission: u64) {
        let mut writes = WRITES.lock().unwrap_or_else(|e| e.into_inner());
        let before = writes.len();
        writes.retain(|&(owner, _, wrote, number), _| owner != id || number != submission || wrote);
        ACCESSES.fetch_sub((before - writes.len()) as u64, Relaxed);
    }

    pub(crate) fn finished(&self, id: u64, ranges: &[(usize, usize)]) {
        // Each fence retires one claim per range, even if a later flight is
        // writing the same physical bytes. Publish again after the GPU fence.
        {
            let mut writes = WRITES.lock().unwrap_or_else(|e| e.into_inner());
            for range in ranges {
                let key = writes.range((id, *range, true, 0)..=(id, *range, true, u64::MAX))
                    .next().map(|(key, _)| *key);
                if let Some(key) = key {
                    writes.remove(&key);
                    ACCESSES.fetch_sub(1, Relaxed);
                }
            }
        }
        crate::watch::gpu_written(&self.aliases(ranges));
    }
}

// Owner, original range, write/read, submission -> physical identity.
type Accesses = BTreeMap<(u64, (usize, usize), bool, u64), (Backing, usize, usize)>;
static WRITES: Mutex<Accesses> = Mutex::new(BTreeMap::new());

fn aliases((backing, from, to): (Backing, usize, usize)) -> Vec<(usize, usize)> {
    match backing {
        Backing::Private => vec![(from, to)],
        Backing::Section(section, generation, offset) => crate::inplace::shared_section_views(section, generation, offset, to - from)
            .into_iter().map(|(at, bytes)| (at, at + bytes)).collect(),
    }
}

/// Mapping producers attach new aliases to the pending GPU dependency. A
/// remapped virtual address must never inherit the old binding's writes.
pub(crate) fn mapped(at: usize, len: usize, section: usize, offset: u64) {
    if ACCESSES.load(Relaxed) == 0 { return; }
    let generation = crate::inplace::section_generation(section);
    let accesses: Vec<_> = {
        let writes = WRITES.lock().unwrap_or_else(|e| e.into_inner());
        writes.iter().filter_map(|(&(_, _, wrote, _), &physical)| {
            let (Backing::Section(s, g, start), from, to) = physical else { return None };
            if s != section || g != generation { return None; }
            let lo = start.max(offset);
            let hi = (start + (to - from) as u64).min(offset + len as u64);
            (lo < hi).then(|| ((at + (lo - offset) as usize, at + (hi - offset) as usize), wrote))
        }).collect()
    };
    if !accesses.is_empty() {
        let written: Vec<_> = accesses.iter().filter_map(|&(range, wrote)| wrote.then_some(range)).collect();
        if !written.is_empty() { crate::watch::gpu_written(&written); }
        let reads: Vec<_> = accesses.into_iter().filter_map(|(range, wrote)| (!wrote).then_some(range)).collect();
        crate::host::shared_aliases(&reads, &written);
    }
}

impl Drop for Buffer {
    fn drop(&mut self) {
        LIVE[0].fetch_sub(1, Relaxed);
        LIVE[1].fetch_sub(self._source.len, Relaxed);
        if self.raw_storage() {
            RAW[0].fetch_sub(1, Relaxed);
            RAW[1].fetch_sub(self._source.len, Relaxed);
        }
    }
}

pub(crate) fn log() {
    let [count, bytes] = LIVE.each_ref().map(|n| n.load(Relaxed));
    if count != 0 {
        let [raw_count, raw_bytes] = RAW.each_ref().map(|n| n.load(Relaxed));
        tracing::info!(count, mib = bytes >> 20, raw_count, raw_mib = raw_bytes >> 20,
            "CPU-visible buffers share title storage: no mirror, upload or copy-back");
    }
    let [attempts, unowned, scattered, busy, refused] = CANDIDATES.each_ref().map(|n| n.load(Relaxed));
    if attempts != 0 {
        tracing::info!(attempts, unowned, scattered, busy, refused,
            "Raw buffer sharing: fallback reasons since startup");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn scattered_section_import_is_probed_without_removing_the_device() {
        use windows::core::Interface;
        let host = crate::host::host().expect("D3D12 device");
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let process = windows_sys::Win32::System::Threading::GetCurrentProcess();
            let section = || mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE | mem::SEC_RESERVE, 0, BLOCK as u32, std::ptr::null());
            let sections = [section(), section()];
            assert!(sections.iter().all(|s| !s.is_null()));
            let base = mem::VirtualAlloc2(process, std::ptr::null(), 2 * BLOCK as usize,
                mem::MEM_RESERVE | mem::MEM_RESERVE_PLACEHOLDER, mem::PAGE_NOACCESS, std::ptr::null_mut(), 0);
            assert!(!base.is_null());
            assert_ne!(mem::VirtualFree(base, BLOCK as usize, mem::MEM_RELEASE | mem::MEM_PRESERVE_PLACEHOLDER), 0);
            let mut mapped = Vec::new();
            for (index, handle) in sections.into_iter().enumerate() {
                let at = base.cast::<u8>().add(index * BLOCK as usize);
                let view = mem::MapViewOfFile3(handle, process, at.cast(), 0, BLOCK as usize,
                    mem::MEM_REPLACE_PLACEHOLDER, mem::PAGE_READWRITE, std::ptr::null_mut(), 0);
                assert_eq!(view.Value, at.cast());
                assert_eq!(mem::VirtualAlloc(view.Value, BLOCK as usize, mem::MEM_COMMIT, mem::PAGE_READWRITE), view.Value);
                at.write_bytes(if index == 0 { 7 } else { 23 }, BLOCK as usize);
                mapped.push(view);
            }
            let opened = crate::inplace::open(&host.device, crate::inplace::From::Part(base as usize, 2 * BLOCK as usize));
            let result: windows::core::Result<()> = match opened {
                Ok(heap) => {
                    let buffer = crate::inplace::place(&host.device, &heap, 0, 2 * BLOCK).unwrap();
                    let mut rig = crate::inplace::Rig::new(&host.device).unwrap();
                    let bytes = rig.fetch(&buffer, BLOCK - 16, 32).unwrap();
                    assert_eq!(bytes, [vec![7; 16], vec![23; 16]].concat());
                    rig.store(&buffer, BLOCK - 16, &[31; 32]).unwrap();
                    assert_eq!(std::slice::from_raw_parts(base.cast::<u8>().add(BLOCK as usize - 16), 32), [31; 32]);
                    eprintln!("GPU imported two separately mapped section pages as one buffer");
                    drop(buffer);
                    drop(heap);
                    Ok(())
                }
                Err(error) => {
                    eprintln!("stitched CPU views cannot be imported as one heap: {error}");
                    host.device.GetDeviceRemovedReason().unwrap();
                    Ok(())
                }
            };
            for view in mapped {
                assert_ne!(mem::UnmapViewOfFile2(process, view, mem::MEM_PRESERVE_PLACEHOLDER), 0);
                assert_ne!(mem::VirtualFree(view.Value, 0, mem::MEM_RELEASE), 0);
            }
            for handle in sections { windows_sys::Win32::Foundation::CloseHandle(handle); }
            result.expect("one heap over stitched section views");
        }
    }

    #[test]
    fn raw_private_storage_without_an_owner_keeps_its_copy() {
        let host = crate::host::host().expect("D3D12 device");
        unsafe {
            let memory = mem::VirtualAlloc(std::ptr::null(), BLOCK as usize,
                mem::MEM_RESERVE | mem::MEM_COMMIT, mem::PAGE_READWRITE);
            assert!(!memory.is_null());
            assert!(Buffer::raw(&host.device, memory as u64, BLOCK).is_none());
            assert_ne!(mem::VirtualFree(memory, 0, mem::MEM_RELEASE), 0, "no GPU heap pinned unowned pages");
        }
    }

    #[test]
    fn raw_section_writes_follow_physical_pages_after_remapping() {
        use windows::core::Interface;
        let host = crate::host::host().expect("D3D12 device");
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        unsafe {
            let section = || mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE, 0, BLOCK as u32, std::ptr::null());
            let (first, second) = (section(), section());
            assert!(!first.is_null() && !second.is_null());
            let original = mem::MapViewOfFile(first, mem::FILE_MAP_WRITE, 0, 0, BLOCK as usize);
            let other = mem::MapViewOfFile(first, mem::FILE_MAP_WRITE, 0, 0, BLOCK as usize);
            let at = original.Value as usize;
            assert!(at != 0 && !other.Value.is_null());
            crate::inplace::title_memory_section(first as usize, BLOCK, true);
            crate::inplace::title_memory_section(second as usize, BLOCK, true);
            crate::inplace::title_memory_view(at, BLOCK as usize, first as usize, 0);
            crate::inplace::title_memory_view(other.Value as usize, BLOCK as usize, first as usize, 0);
            original.Value.cast::<u8>().write_bytes(7, BLOCK as usize);
            let buffer = Buffer::raw(&host.device, at as u64, BLOCK).unwrap();
            let range = (at + 16, at + 48);
            buffer.writing(u64::MAX - 1, range, 1);
            buffer.writing(u64::MAX - 1, range, 1);
            buffer.writing(u64::MAX - 1, range, 2);
            assert_eq!(WRITES.lock().unwrap().keys().filter(|k| k.0 == u64::MAX - 1).count(), 2);
            let added = mem::MapViewOfFile(first, mem::FILE_MAP_WRITE, 0, 0, BLOCK as usize);
            assert!(!added.Value.is_null());
            crate::inplace::title_memory_view(added.Value as usize, BLOCK as usize, first as usize, 0);
            {
                let _changing = crate::watch::title_memory_remapping();
                crate::watch::title_memory_unmapping(at, BLOCK as usize);
                assert_ne!(mem::UnmapViewOfFile(original), 0);
                let replacement = mem::MapViewOfFileEx(second, mem::FILE_MAP_WRITE, 0, 0,
                    BLOCK as usize, at as *const _);
                assert_eq!(replacement.Value as usize, at);
                crate::watch::title_memory_remapped(at, BLOCK as usize);
                crate::inplace::title_memory_view(at, BLOCK as usize, second as usize, 0);
                replacement.Value.cast::<u8>().write_bytes(23, BLOCK as usize);
            }
            let aliases = buffer.aliases(&[range]);
            assert!(aliases.iter().any(|&(from, to)| from <= other.Value as usize && (other.Value as usize) < to));
            assert!(aliases.iter().any(|&(from, to)| from <= added.Value as usize && (added.Value as usize) < to));
            assert!(!aliases.iter().any(|&(from, to)| from <= at && at < to), "new pages at the old address are unrelated");
            let mut rig = crate::inplace::Rig::new(&host.device).unwrap();
            rig.store(&buffer.buffer, buffer.bias + 16, &[31; 32]).unwrap();
            buffer.finished(u64::MAX - 1, &[range]);
            assert_eq!(WRITES.lock().unwrap().keys().filter(|k| k.0 == u64::MAX - 1).count(), 1, "later flight keeps its claim");
            assert_eq!(std::slice::from_raw_parts(other.Value.cast::<u8>().add(16), 32), [31; 32]);
            assert_eq!(std::slice::from_raw_parts(added.Value.cast::<u8>().add(16), 32), [31; 32]);
            assert_eq!(std::slice::from_raw_parts((at + 16) as *const u8, 32), [23; 32]);
            buffer.finished(u64::MAX - 1, &[range]);
            assert!(!WRITES.lock().unwrap().keys().any(|k| k.0 == u64::MAX - 1));
            drop(buffer);
            for view in [mem::MEMORY_MAPPED_VIEW_ADDRESS { Value: at as *mut _ }, other, added] {
                crate::watch::title_memory_unmapping(view.Value as usize, BLOCK as usize);
                assert_ne!(mem::UnmapViewOfFile(view), 0);
            }
            for handle in [first, second] {
                crate::inplace::title_memory_section_gone(handle as usize);
                windows_sys::Win32::Foundation::CloseHandle(handle);
            }
        }
        assert_eq!(host.log_messages(), None, "D3D12 validation errors");
    }

    #[test]
    fn raw_section_storage_reads_and_writes_through_reserved_pool_views() {
        use windows::core::Interface;
        let host = crate::host::host().expect("D3D12 device");
        if host.device.cast::<ID3D12Device13>().is_err() { return; }
        let bytes = 4 << 20;
        // A reserved pool is how XMemAllocatePhysicalPages creates backing.
        // Import the committed view, rather than the reserved whole section.
        unsafe {
            let section = mem::CreateFileMappingW(-1isize as _, std::ptr::null(),
                mem::PAGE_READWRITE | mem::SEC_RESERVE, 0, bytes as u32, std::ptr::null());
            assert!(!section.is_null());
            let view = mem::MapViewOfFile(section, mem::FILE_MAP_WRITE, 0, 0, bytes);
            assert!(!view.Value.is_null());
            assert_eq!(mem::VirtualAlloc(view.Value, bytes, mem::MEM_COMMIT, mem::PAGE_READWRITE), view.Value);
            let at = view.Value as usize;
            crate::inplace::title_memory_section(section as usize, bytes as u64, false);
            crate::inplace::title_memory_view(at, bytes, section as usize, 0);
            (at as *mut u8).write_bytes(7, bytes);
            let buffer = Buffer::raw(&host.device, at as u64, bytes as u64).expect("committed part of reserved pool");
            let mut rig = crate::inplace::Rig::new(&host.device).unwrap();
            assert_eq!(rig.fetch(&buffer.buffer, buffer.bias, 64).unwrap(), [7; 64]);
            buffer.writing(u64::MAX, (at + 16, at + 48), 1);
            rig.store(&buffer.buffer, buffer.bias + 16, &[31; 32]).unwrap();
            buffer.finished(u64::MAX, &[(at + 16, at + 48)]);
            assert_eq!(std::slice::from_raw_parts((at + 16) as *const u8, 32), [31; 32]);
            crate::watch::title_memory_unmapping(at, bytes);
            assert_ne!(mem::UnmapViewOfFile(view), 0, "GPU owns an independent alias");
            drop(buffer);
            crate::inplace::title_memory_section_gone(section as usize);
            windows_sys::Win32::Foundation::CloseHandle(section);
        }
        assert_eq!(host.log_messages(), None, "D3D12 validation errors");
    }

    #[test]
    fn only_cpu_visible_buffers_without_shader_writes_share_storage() {
        assert!(super::eligible(2, 1, 0));
        assert!(super::eligible(3, 1, 0));
        assert!(!super::eligible(1, 1, 0));
        assert!(!super::eligible(2, 3, 0));
        assert!(!super::eligible(2, 1, 4));
    }
}
