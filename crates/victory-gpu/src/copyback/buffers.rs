//! Persistent `D3D12_HEAP_TYPE_READBACK` buffers per GPU-written/CPU-read texture.

use std::collections::HashMap;
use std::ptr::NonNull;
use std::sync::{Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::{
    D3D12_HEAP_FLAG_NONE, D3D12_HEAP_PROPERTIES, D3D12_HEAP_TYPE_READBACK,
    D3D12_PLACED_SUBRESOURCE_FOOTPRINT, D3D12_RESOURCE_DESC, D3D12_RESOURCE_DIMENSION_BUFFER,
    D3D12_RESOURCE_FLAG_NONE, D3D12_RESOURCE_STATE_COPY_DEST, D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
    ID3D12Device, ID3D12Resource,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_UNKNOWN, DXGI_SAMPLE_DESC};

pub struct ReadbackBuffer {
    pub resource: ID3D12Resource,
    pub footprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
    pub bytes: u64,
    mapped: NonNull<u8>,
    pub ready_fence: u64,
}

// SAFETY: `mapped` points into a persistently mapped `D3D12_HEAP_TYPE_READBACK`
// resource synchronized by GPU submission fences before CPU reads.
unsafe impl Send for ReadbackBuffer {}
unsafe impl Sync for ReadbackBuffer {}

impl ReadbackBuffer {
    #[inline]
    pub fn as_ptr(&self) -> *const u8 {
        self.mapped.as_ptr()
    }
}

impl Drop for ReadbackBuffer {
    fn drop(&mut self) {
        // SAFETY: `resource` was persistently mapped on creation and unmapped before drop.
        unsafe { self.resource.Unmap(0, None) };
    }
}

static BUFFERS: OnceLock<Mutex<HashMap<usize, ReadbackBuffer>>> = OnceLock::new();

fn map() -> &'static Mutex<HashMap<usize, ReadbackBuffer>> {
    BUFFERS.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn ensure(
    key: usize,
    device: &ID3D12Device,
    texture: &ID3D12Resource,
    subresource: u32,
) -> windows::core::Result<()> {
    let mut guard = map().lock().unwrap_or_else(|e| e.into_inner());
    if guard.contains_key(&key) {
        return Ok(());
    }
    // SAFETY: `texture` is a live resource.
    let tex_desc = unsafe { texture.GetDesc() };
    let mut footprint = D3D12_PLACED_SUBRESOURCE_FOOTPRINT::default();
    let mut bytes = 0u64;
    // SAFETY: valid device & resource desc, stack outputs.
    unsafe {
        device.GetCopyableFootprints(
            &tex_desc,
            subresource,
            1,
            0,
            Some(&mut footprint),
            None,
            None,
            Some(&mut bytes),
        );
    }
    let bytes = bytes.max(256);
    let heap = D3D12_HEAP_PROPERTIES {
        Type: D3D12_HEAP_TYPE_READBACK,
        ..Default::default()
    };
    let buf_desc = D3D12_RESOURCE_DESC {
        Dimension: D3D12_RESOURCE_DIMENSION_BUFFER,
        Width: bytes,
        Height: 1,
        DepthOrArraySize: 1,
        MipLevels: 1,
        Format: DXGI_FORMAT_UNKNOWN,
        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
        Layout: D3D12_TEXTURE_LAYOUT_ROW_MAJOR,
        Flags: D3D12_RESOURCE_FLAG_NONE,
        ..Default::default()
    };
    let mut rb: Option<ID3D12Resource> = None;
    // SAFETY: valid heap & desc parameters.
    unsafe {
        device.CreateCommittedResource(
            &heap,
            D3D12_HEAP_FLAG_NONE,
            &buf_desc,
            D3D12_RESOURCE_STATE_COPY_DEST,
            None,
            &mut rb,
        )?;
    }
    let resource = rb.expect("readback buffer");
    let mut ptr = std::ptr::null_mut();
    // SAFETY: `D3D12_HEAP_TYPE_READBACK` allows persistent `Map(0, None, ...)`.
    unsafe { resource.Map(0, None, Some(&mut ptr))? };
    let mapped = NonNull::new(ptr.cast::<u8>()).expect("mapped readback pointer");
    guard.insert(
        key,
        ReadbackBuffer {
            resource,
            footprint,
            bytes,
            mapped,
            ready_fence: 0,
        },
    );
    Ok(())
}

pub fn with_buffer<R>(key: usize, f: impl FnOnce(&mut ReadbackBuffer) -> R) -> Option<R> {
    let mut guard = map().lock().unwrap_or_else(|e| e.into_inner());
    guard.get_mut(&key).map(f)
}

pub fn remove(key: usize) {
    let mut guard = map().lock().unwrap_or_else(|e| e.into_inner());
    guard.remove(&key);
}
