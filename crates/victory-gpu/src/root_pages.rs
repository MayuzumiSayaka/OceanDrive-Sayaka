//! Root buffer address translation for scattered title pages. Each entry
//! names a GPU view of its physical source, rather than a 4 MiB host mirror.

use std::sync::{Arc, Mutex, Weak};
use std::sync::atomic::{AtomicBool, AtomicUsize, AtomicU64, Ordering};
use std::collections::{BTreeMap, HashMap, VecDeque};

use crate::host::HostList;
use crate::shadow::Shadow;

const PAGE: u64 = 64 << 10;

type PhysicalKey = (usize, u64, u64);
static SOURCES: Mutex<BTreeMap<PhysicalKey, (Arc<Shadow>, u64)>> = Mutex::new(BTreeMap::new());
static PLANS: Mutex<Option<HashMap<u64, Vec<Weak<Validity>>>>> = Mutex::new(None);
static LIVE_INDEXED: AtomicUsize = AtomicUsize::new(0);
type PlanKey = (u64, u64);
#[derive(Default)]
struct Templates {
    plans: HashMap<PlanKey, Arc<Plan>>,
    order: VecDeque<(PlanKey, usize)>,
}
static TEMPLATES: Mutex<Option<Templates>> = Mutex::new(None);

struct Validity {
    retired: AtomicBool,
    indexed: bool,
    key: PlanKey,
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

pub(crate) struct Plan {
    pub(crate) pages: Vec<Option<Page>>,
    bias: u32,
    len: u32,
    id: usize,
    sources: Vec<(Arc<Shadow>, u64, u64)>,
    linear: bool,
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
        let plan = Arc::new(Self::open(address, len)?);
        let retired = {
            let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
            let cache = cache.get_or_insert_with(Templates::default);
            let mut retired: Vec<_> = cache.plans.insert(key, plan.clone()).into_iter().collect();
            cache.order.push_back((key, plan.id));
            while cache.plans.len() > 16384 {
                let (key, id) = cache.order.pop_front().expect("template eviction order");
                if cache.plans.get(&key).is_some_and(|p| p.id == id) {
                    retired.extend(cache.plans.remove(&key));
                }
            }
            if cache.order.len() > 32768 {
                cache.order.retain(|(key, id)| cache.plans.get(key).is_some_and(|p| p.id == *id));
            }
            retired
        };
        drop(retired);
        Some(plan)
    }

    pub(crate) fn open(address: u64, len: u64) -> Option<Self> {
        // Mapping producers invalidate plans under the writer. Publish the
        // complete snapshot before releasing this lease, with no cache held.
        let mapping = crate::watch::title_memory_reading();
        let end = address.checked_add(len)?;
        let first = address & !(PAGE - 1);
        let mut pages = Vec::new();
        let registered = crate::shadow::in_buffer(address, len)
            .and_then(|_| crate::shadow::find(address, len));
        let linear = registered.is_some();
        if let Some(shadow) = &registered {
            pages.push(Some(Page { shadow: shadow.clone(),
                offset: (shadow.offset(address) as u32).wrapping_sub((address - first) as u32) }));
        }
        for at in (first..if linear { first } else { end }).step_by(PAGE as usize) {
            let shadow = source_page(at, &mapping).or_else(|| {
                    // A hole needs no physical allocation. Partially committed
                    // private pages retain an exact mirror for their valid bytes.
                    has_bytes(at).then(|| crate::shadow::exact(at, PAGE)).flatten()
                });
            pages.push(shadow.map(|shadow| {
                // A cached physical page may have first appeared at another
                // title alias. Its GPU offset is independent of that address.
                let offset = shadow.offset(shadow.span().0) as u32;
                Page { shadow, offset }
            }));
        }
        static NEXT: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(1);
        let id = NEXT.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let mut seen = std::collections::HashSet::new();
        let sources: Vec<_> = pages.iter().flatten().filter_map(|p| {
            seen.insert(Arc::as_ptr(&p.shadow) as usize).then(|| {
                let (at, bytes) = if linear { (address, len) } else { p.shadow.span() };
                (p.shadow.clone(), at, bytes)
            })
        }).collect();
        let indexed = len != 0;
        let validity = Arc::new(Validity { retired: AtomicBool::new(false), indexed, key: (address, len) });
        if indexed {
            LIVE_INDEXED.fetch_add(1, Ordering::SeqCst);
            let mut plans = PLANS.lock().unwrap_or_else(|e| e.into_inner());
            let plans = plans.get_or_insert_with(HashMap::new);
            for page in first / PAGE..end.div_ceil(PAGE) {
                let at = plans.entry(page).or_default();
                if at.len() > 64 { at.retain(|p| p.strong_count() != 0); }
                at.push(Arc::downgrade(&validity));
            }
        }
        Some(Self { pages, bias: (address - first) as u32, len: u32::try_from(end - first).ok()?, id, sources, linear, validity,
            used: AtomicU64::new(crate::frame::current()) })
    }

    pub(crate) fn current(&self) -> bool { !self.validity.retired.load(Ordering::Acquire) }

    /// Header: byte bias, view length, null descriptor, page count. Each
    /// following pair is an absolute descriptor index and its byte offset.
    #[cfg(test)]
    pub(crate) fn directory(&self, base: u32) -> Vec<u32> {
        let null = base + self.pages.len() as u32;
        self.directory_slots(&(0..self.pages.len() as u32).map(|i| base + i).collect::<Vec<_>>(), null)
    }

    pub(crate) fn directory_slots(&self, slots: &[u32], null: u32) -> Vec<u32> {
        let kind = self.pages.len() as u32 | if self.linear { 1 << 31 } else { 0 };
        let mut words = vec![self.bias, self.len, null, kind];
        for (index, page) in self.pages.iter().enumerate() {
            words.extend(page.as_ref().map_or([null, 0], |p| [slots[index], p.offset]));
        }
        words
    }

    pub(crate) fn refresh(&self, list: &HostList) -> bool {
        let first = list.first_use(0xc000_0000_0000_0000 | self.id);
        if first { self.used.store(crate::frame::current(), Ordering::Relaxed); }
        for (shadow, at, bytes) in &self.sources {
            if first || !shadow.shares_storage() {
                shadow.refresh(list, *at, *bytes);
            }
        }
        first
    }
}

fn source_page(at: u64, mapping: &crate::watch::Reading) -> Option<Arc<Shadow>> {
    let crate::inplace::Cover::Run(section, offset) = crate::inplace::cover(at as usize, PAGE as usize) else {
        return None;
    };
    let key = (section, crate::inplace::section_generation(section), offset);
    let frame = crate::frame::current();
    let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((shadow, used)) = sources.get_mut(&key) {
        *used = frame;
        return Some(shadow.clone());
    }
    let shadow = Shadow::shared_page(at, mapping)?;
    sources.insert(key, (shadow.clone(), frame));
    Some(shadow)
}

/// Only mapping producers call this. Recorded commands keep their old plan;
/// the next binding makes a new one with the replacement physical pages.
pub(crate) fn changed(at: usize, len: usize) {
    if LIVE_INDEXED.load(Ordering::SeqCst) == 0 { return; }
    let end = if len != 0 { at.saturating_add(len) } else { reservation_end(at) };
    let mut guard = PLANS.lock().unwrap_or_else(|e| e.into_inner());
    let Some(plans) = guard.as_mut() else { return };
    let mut keys = std::collections::HashSet::new();
    for page in at as u64 / PAGE..(end as u64).div_ceil(PAGE) {
        if let Some(held) = plans.get_mut(&page) {
            held.retain(|weak| {
                let Some(plan) = weak.upgrade() else { return false };
                plan.retired.store(true, Ordering::Release);
                keys.insert(plan.key);
                true
            });
        }
    }
    drop(guard);
    let retired: Vec<_> = {
        let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
        match cache.as_mut() {
            Some(cache) => keys.into_iter().filter_map(|k| cache.plans.remove(&k)).collect(),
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
        let keys: Vec<_> = sources.range((section, 0, 0)..=(section, u64::MAX, u64::MAX)).map(|(k, _)| *k).collect();
        keys.into_iter().filter_map(|k| sources.remove(&k).map(|s| s.0)).collect()
    };
    for shadow in retired { crate::host::retire(shadow); }
}

pub(crate) fn sweep() {
    let frame = crate::frame::current();
    let old_plans: Vec<_> = {
        let mut cache = TEMPLATES.lock().unwrap_or_else(|e| e.into_inner());
        match cache.as_mut() {
            Some(cache) => {
                let keys: Vec<_> = cache.plans.iter().filter(|(_, p)| p.used.load(Ordering::Relaxed).saturating_add(8) < frame)
                    .map(|(key, _)| *key).collect();
                keys.into_iter().filter_map(|k| cache.plans.remove(&k)).collect()
            }
            None => Vec::new(),
        }
    };
    for plan in old_plans { crate::host::retire(plan); }
    {
        let mut plans = PLANS.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(plans) = plans.as_mut() {
            plans.retain(|_, held| {
                held.retain(|p| p.upgrade().is_some_and(|p| !p.retired.load(Ordering::Acquire)));
                !held.is_empty()
            });
        }
    }
    let (count, retired): (usize, Vec<_>) = {
        let mut sources = SOURCES.lock().unwrap_or_else(|e| e.into_inner());
        let keys: Vec<_> = sources.iter().filter(|(_, (s, used))| used.saturating_add(120) < frame && Arc::strong_count(s) == 1)
            .take(256).map(|(k, _)| *k).collect();
        let retired = keys.into_iter().filter_map(|k| sources.remove(&k).map(|s| s.0)).collect();
        (sources.len(), retired)
    };
    for shadow in retired { crate::host::retire(shadow); }
    if count != 0 { tracing::info!(count, mib = count as u64 * PAGE >> 20, "Paged roots share scattered physical source pages"); }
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
