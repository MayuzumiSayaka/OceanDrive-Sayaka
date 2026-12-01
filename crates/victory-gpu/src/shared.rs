//! CPU-visible buffer heaps use the title's bytes directly. Resource backing
//! stays alive with recorded GPU work; no mirror, upload or readback is needed.
//! GPU-only heaps keep their device-local copies, and tiled textures keep their
//! layout conversion. The title's queue fences still govern CPU access.

use std::sync::atomic::{AtomicU64, Ordering::Relaxed};

use windows::Win32::Graphics::Direct3D12::*;
use windows_sys::Win32::System::Memory as mem;

const BLOCK: u64 = 64 << 10;
static LIVE: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];
static REFUSED: AtomicU64 = AtomicU64::new(0);

pub(crate) fn eligible(heap: u32, dimension: u32, flags: u32) -> bool {
    // Upload/readback heaps contain buffers, without shader-write views.
    matches!(heap, 2 | 3) && dimension == 1 && flags & 4 == 0
        && crate::toggled!("VICTORY_SHARED_BUFFERS")
}

#[derive(Clone)]
pub(crate) struct Source {
    _memory: crate::resource::Memory,
    start: u64,
    len: u64,
}

// SAFETY: owns the backing allocation. CPU/GPU access follows the title's
// queue fences, as for an ordinary mapped upload or readback heap.
unsafe impl Send for Source {}
unsafe impl Sync for Source {}

impl Source {
    pub(crate) fn new(memory: crate::resource::Memory, start: u64, len: u64) -> Self {
        Self { _memory: memory, start, len }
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
}

impl Buffer {
    pub(crate) fn open(device: &ID3D12Device, source: &Source) -> Option<Self> {
        let at = source.start & !(BLOCK - 1);
        let bytes = source.start.checked_add(source.len)?.checked_next_multiple_of(BLOCK)? - at;
        // Lookup holds the buffer registry lock. Never wait here for a
        // mapping writer that needs that lock to retire old bindings.
        let _mapping = crate::watch::title_memory_reading_now()?;
        let (from, view) = match crate::inplace::cover(at as usize, bytes as usize) {
            crate::inplace::Cover::None => (at as usize, None),
            crate::inplace::Cover::Run(section, offset) => {
                // Use our own alias so the title can still change its views.
                let view = unsafe {
                    mem::MapViewOfFile(section as _, mem::FILE_MAP_WRITE,
                        (offset >> 32) as u32, offset as u32, bytes as usize)
                }.Value as usize;
                if view == 0 { return None; }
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
                if REFUSED.fetch_add(1, Relaxed) < 4 {
                    tracing::info!(%error, bytes, "CPU-visible buffer import refused; retaining its copy");
                }
                return None;
            }
        };
        LIVE[0].fetch_add(1, Relaxed);
        LIVE[1].fetch_add(source.len, Relaxed);
        Some(Self { buffer, _heap: heap, _view: view, _source: source.clone(), bias: source.start - at })
    }
}

impl Drop for Buffer {
    fn drop(&mut self) {
        LIVE[0].fetch_sub(1, Relaxed);
        LIVE[1].fetch_sub(self._source.len, Relaxed);
    }
}

pub(crate) fn log() {
    let [count, bytes] = LIVE.each_ref().map(|n| n.load(Relaxed));
    if count != 0 {
        tracing::info!(count, mib = bytes >> 20,
            "CPU-visible buffers share title storage: no mirror, upload or copy-back");
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn only_cpu_visible_buffers_without_shader_writes_share_storage() {
        assert!(super::eligible(2, 1, 0));
        assert!(super::eligible(3, 1, 0));
        assert!(!super::eligible(1, 1, 0));
        assert!(!super::eligible(2, 3, 0));
        assert!(!super::eligible(2, 1, 4));
    }
}
