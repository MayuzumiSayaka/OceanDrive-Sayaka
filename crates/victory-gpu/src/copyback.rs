//! Non-stalling texture readbacks via persistently-mapped `D3D12_HEAP_TYPE_READBACK` buffers.
//!
//! Each GPU-written/CPU-read texture keeps a dedicated readback buffer
//! ([`buffers`]). At the end of a submission that writes the texture,
//! [`append_copy`] records `CopyTextureRegion` into that buffer; once the
//! submission fence lands, title CPU readers read directly from the mapped
//! readback memory ([`try_read`]) without synchronous queue flushes.

pub mod buffers;
pub mod readbacks;

use std::sync::{Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::{
    D3D12_TEXTURE_COPY_LOCATION, D3D12_TEXTURE_COPY_LOCATION_0,
    D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT, D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
    ID3D12Device, ID3D12GraphicsCommandList, ID3D12Resource,
};

static QUEUE: OnceLock<Mutex<readbacks::ReadbackQueue>> = OnceLock::new();

fn queue() -> &'static Mutex<readbacks::ReadbackQueue> {
    QUEUE.get_or_init(|| Mutex::new(readbacks::ReadbackQueue::default()))
}

pub fn append_copy(
    key: usize,
    device: &ID3D12Device,
    list: &ID3D12GraphicsCommandList,
    src_texture: &ID3D12Resource,
    subresource: u32,
    submit_fence: u64,
) -> windows::core::Result<()> {
    buffers::ensure(key, device, src_texture, subresource)?;
    buffers::with_buffer(key, |rb| {
        let dst = D3D12_TEXTURE_COPY_LOCATION {
            pResource: std::mem::ManuallyDrop::new(Some(rb.resource.clone())),
            Type: D3D12_TEXTURE_COPY_TYPE_PLACED_FOOTPRINT,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                PlacedFootprint: rb.footprint,
            },
        };
        let src = D3D12_TEXTURE_COPY_LOCATION {
            pResource: std::mem::ManuallyDrop::new(Some(src_texture.clone())),
            Type: D3D12_TEXTURE_COPY_TYPE_SUBRESOURCE_INDEX,
            Anonymous: D3D12_TEXTURE_COPY_LOCATION_0 {
                SubresourceIndex: subresource,
            },
        };
        // SAFETY: `dst` and `src` hold cloned COM references alive across the synchronous copy call.
        unsafe { list.CopyTextureRegion(&dst, 0, 0, 0, &src, None) };
        let mut dst_res = dst.pResource;
        let mut src_res = src.pResource;
        // SAFETY: releasing the manually-wrapped local COM clones.
        unsafe {
            std::mem::ManuallyDrop::drop(&mut dst_res);
            std::mem::ManuallyDrop::drop(&mut src_res);
        }
        rb.ready_fence = submit_fence;
    });
    let mut q = queue().lock().unwrap_or_else(|e| e.into_inner());
    q.push(readbacks::PendingReadback {
        texture_key: key,
        subresource,
        submit_fence,
    });
    Ok(())
}

/// Complete any readbacks whose fences have landed and return ready items.
pub fn poll_ready(completed_fence: u64) -> Vec<readbacks::PendingReadback> {
    let mut q = queue().lock().unwrap_or_else(|e| e.into_inner());
    q.drain_ready(completed_fence)
}

/// Access persistently-mapped readback bytes if the latest recorded fence has landed.
pub fn try_read<R>(
    key: usize,
    completed_fence: u64,
    f: impl FnOnce(&[u8], u32) -> R,
) -> Option<R> {
    buffers::with_buffer(key, |rb| {
        if rb.ready_fence == 0 || rb.ready_fence > completed_fence {
            return None;
        }
        // SAFETY: `rb.mapped` is persistently mapped for `rb.bytes` and GPU copy fence has landed.
        let slice = unsafe { std::slice::from_raw_parts(rb.as_ptr(), rb.bytes as usize) };
        Some(f(slice, rb.footprint.Footprint.RowPitch))
    })
    .flatten()
}
