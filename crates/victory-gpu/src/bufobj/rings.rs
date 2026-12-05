//! Lightweight fence-retired `D3D12_HEAP_TYPE_UPLOAD` ring for upload-only buffers.

use std::collections::VecDeque;
use std::ptr::NonNull;

use windows::Win32::Graphics::Direct3D12::{
    D3D12_HEAP_FLAG_NONE, D3D12_HEAP_PROPERTIES, D3D12_HEAP_TYPE_UPLOAD,
    D3D12_RESOURCE_DESC, D3D12_RESOURCE_DIMENSION_BUFFER, D3D12_RESOURCE_FLAG_NONE,
    D3D12_RESOURCE_STATE_GENERIC_READ, D3D12_TEXTURE_LAYOUT_ROW_MAJOR, ID3D12Device,
    ID3D12Resource,
};
use windows::Win32::Graphics::Dxgi::Common::{DXGI_FORMAT_UNKNOWN, DXGI_SAMPLE_DESC};

pub const DEFAULT_CHUNK_BYTES: u64 = 4 << 20;

pub struct UploadSlice {
    pub resource: ID3D12Resource,
    pub offset: u64,
    pub cpu: NonNull<u8>,
    pub size: usize,
}

struct Chunk {
    resource: ID3D12Resource,
    base: NonNull<u8>,
    capacity: u64,
    cursor: u64,
    retired_fence: u64,
}

// SAFETY: Upload chunks are persistently mapped CPU-visible write-combined memory
// guarded by the enclosing ring mutex and submission-fence retirement.
unsafe impl Send for Chunk {}
unsafe impl Sync for Chunk {}

impl Drop for Chunk {
    fn drop(&mut self) {
        // SAFETY: `resource` was mapped for its full lifetime with no written range.
        unsafe { self.resource.Unmap(0, None) };
    }
}

pub struct UploadRing {
    active: Option<Chunk>,
    retired: VecDeque<Chunk>,
    free: VecDeque<Chunk>,
    chunk_bytes: u64,
}

impl Default for UploadRing {
    fn default() -> Self {
        Self::new(DEFAULT_CHUNK_BYTES)
    }
}

impl UploadRing {
    pub fn new(chunk_bytes: u64) -> Self {
        Self {
            active: None,
            retired: VecDeque::new(),
            free: VecDeque::new(),
            chunk_bytes: chunk_bytes.max(64 << 10),
        }
    }

    pub fn reclaim(&mut self, completed_fence: u64) {
        while let Some(front) = self.retired.front() {
            if front.retired_fence > completed_fence {
                break;
            }
            if let Some(mut c) = self.retired.pop_front() {
                c.cursor = 0;
                c.retired_fence = 0;
                self.free.push_back(c);
            }
        }
    }

    pub fn finish_submission(&mut self, submit_fence: u64) {
        if let Some(mut chunk) = self.active.take()
            && chunk.cursor > 0
        {
            chunk.retired_fence = submit_fence;
            self.retired.push_back(chunk);
        }
    }

    pub fn alloc(
        &mut self,
        device: &ID3D12Device,
        bytes: usize,
        align: u64,
        completed_fence: u64,
    ) -> windows::core::Result<UploadSlice> {
        self.reclaim(completed_fence);
        let align = align.max(16);
        let need = bytes as u64;

        if let Some(chunk) = self.active.as_mut() {
            let aligned = chunk.cursor.next_multiple_of(align);
            if aligned.saturating_add(need) <= chunk.capacity {
                chunk.cursor = aligned + need;
                // SAFETY: `aligned + need <= capacity` within mapped upload buffer.
                let cpu = unsafe { NonNull::new_unchecked(chunk.base.as_ptr().add(aligned as usize)) };
                return Ok(UploadSlice {
                    resource: chunk.resource.clone(),
                    offset: aligned,
                    cpu,
                    size: bytes,
                });
            }
        }

        if let Some(prev) = self.active.take()
            && prev.cursor > 0
        {
            self.retired.push_back(prev);
        }

        let want = self.chunk_bytes.max(need.next_power_of_two());
        if let Some(pos) = self.free.iter().position(|c| c.capacity >= need)
            && let Some(mut recycled) = self.free.remove(pos)
        {
            recycled.cursor = need;
            let cpu = recycled.base;
            let slice = UploadSlice {
                resource: recycled.resource.clone(),
                offset: 0,
                cpu,
                size: bytes,
            };
            self.active = Some(recycled);
            return Ok(slice);
        }

        let chunk = create_chunk(device, want)?;
        let slice = UploadSlice {
            resource: chunk.resource.clone(),
            offset: 0,
            cpu: chunk.base,
            size: bytes,
        };
        let mut active = chunk;
        active.cursor = need;
        self.active = Some(active);
        Ok(slice)
    }
}

fn create_chunk(device: &ID3D12Device, bytes: u64) -> windows::core::Result<Chunk> {
    let heap = D3D12_HEAP_PROPERTIES {
        Type: D3D12_HEAP_TYPE_UPLOAD,
        ..Default::default()
    };
    let desc = D3D12_RESOURCE_DESC {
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
    let mut resource: Option<ID3D12Resource> = None;
    // SAFETY: valid device and stack structs.
    unsafe {
        device.CreateCommittedResource(
            &heap,
            D3D12_HEAP_FLAG_NONE,
            &desc,
            D3D12_RESOURCE_STATE_GENERIC_READ,
            None,
            &mut resource,
        )?;
    }
    let resource = resource.expect("upload ring buffer");
    let mut ptr = std::ptr::null_mut();
    // SAFETY: newly created upload buffer supports persistent Map(0, None).
    unsafe { resource.Map(0, None, Some(&mut ptr))? };
    let base = NonNull::new(ptr.cast::<u8>()).expect("mapped upload pointer");
    Ok(Chunk {
        resource,
        base,
        capacity: bytes,
        cursor: 0,
        retired_fence: 0,
    })
}
