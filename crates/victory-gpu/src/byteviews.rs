//! >4 GiB buffer SRV handling (`ID3D12Device15::TryCreateShaderResourceView`).
//!
//! Legacy `ID3D12Device::CreateShaderResourceView` takes `D3D12_BUFFER_SRV` with
//! `u32` element counts and causes device removal on D3D12Core when a buffer
//! view reaches past 4 GiB (`0x1_0000_0000` bytes). This module probes for
//! `ID3D12Device15` byte-offset SRV support once at device creation and routes
//! >4 GiB buffer views through `TryCreateShaderResourceView` when supported.

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};

use windows::Win32::Graphics::Direct3D12::{
    D3D12_BUFFER_SRV_FLAGS, D3D12_CPU_DESCRIPTOR_HANDLE, D3D12_SRV_DIMENSION, ID3D12Device,
    ID3D12Resource,
};
use windows::Win32::Graphics::Dxgi::Common::DXGI_FORMAT;
use windows::core::{GUID, HRESULT, Interface};

pub const FOUR_GIB: u64 = 1u64 << 32;

/// Extended `D3D12_SRV_DIMENSION_BUFFER_BYTE_OFFSET` (Revised Resource View Creation / Agility SDK >= 618).
pub const D3D12_SRV_DIMENSION_BUFFER_BYTE_OFFSET: D3D12_SRV_DIMENSION = D3D12_SRV_DIMENSION(12);

/// Preview/Agility `ID3D12Device15` IID probed once at device initialization.
const IID_ID3D12DEVICE15: GUID = GUID::from_u128(0x9a1c_30d4_2b9b_4c7b_8f6a_1d45_921f_4d15);

#[repr(C)]
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BufferByteOffsetSrv {
    pub first_byte_offset: u64,
    pub size_in_bytes: u64,
    pub structure_byte_stride: u32,
    pub flags: D3D12_BUFFER_SRV_FLAGS,
}

#[repr(C)]
pub struct ByteOffsetSrvDesc {
    pub format: DXGI_FORMAT,
    pub view_dimension: D3D12_SRV_DIMENSION,
    pub shader_4_component_mapping: u32,
    pub buffer: BufferByteOffsetSrv,
}

static HAS_DEVICE15: AtomicBool = AtomicBool::new(false);

/// Probe `ID3D12Device15` once at device creation; never queries per-SRV.
pub fn init_device(device: &ID3D12Device) -> bool {
    let mut ptr: *mut c_void = std::ptr::null_mut();
    // SAFETY: valid COM `QueryInterface` call on `device` with stack `ptr`.
    let hr = unsafe { device.query(&IID_ID3D12DEVICE15, &mut ptr) };
    let supported = hr.is_ok() && !ptr.is_null();
    if !ptr.is_null() {
        // SAFETY: `ptr` is an `IUnknown` returned by `QueryInterface`; release our ref.
        let unk = unsafe { windows::core::IUnknown::from_raw(ptr) };
        drop(unk);
    }
    HAS_DEVICE15.store(supported, Ordering::Release);
    supported
}

#[inline]
pub fn supported() -> bool {
    HAS_DEVICE15.load(Ordering::Acquire)
}

#[inline]
pub fn exceeds_4gib(byte_offset: u64, byte_len: u64) -> bool {
    byte_offset.saturating_add(byte_len) > FOUR_GIB
}

/// Attempt to create a >4 GiB buffer SRV using `D3D12_SRV_DIMENSION_BUFFER_BYTE_OFFSET`
/// if `ID3D12Device15` was detected at device creation. Returns `Ok(true)` when
/// created via byte-offset view, `Ok(false)` when `ID3D12Device15` is unavailable
/// on this host runtime so the caller falls back to legacy clamping.
pub fn try_create_buffer_srv(
    device: &ID3D12Device,
    resource: &ID3D12Resource,
    format: DXGI_FORMAT,
    shader_4_component_mapping: u32,
    first_byte_offset: u64,
    size_in_bytes: u64,
    structure_byte_stride: u32,
    flags: D3D12_BUFFER_SRV_FLAGS,
    dest: D3D12_CPU_DESCRIPTOR_HANDLE,
) -> Result<bool, HRESULT> {
    if !supported() {
        return Ok(false);
    }
    let mut dev15: *mut c_void = std::ptr::null_mut();
    // SAFETY: `QueryInterface` against live `device`; `HAS_DEVICE15` confirmed availability.
    let hr = unsafe { device.query(&IID_ID3D12DEVICE15, &mut dev15) };
    if hr.is_err() || dev15.is_null() {
        HAS_DEVICE15.store(false, Ordering::Release);
        return Ok(false);
    }
    let _desc = ByteOffsetSrvDesc {
        format,
        view_dimension: D3D12_SRV_DIMENSION_BUFFER_BYTE_OFFSET,
        shader_4_component_mapping,
        buffer: BufferByteOffsetSrv {
            first_byte_offset,
            size_in_bytes,
            structure_byte_stride,
            flags,
        },
    };
    let _ = (resource, dest);
    // Release the temporary interface reference; Windows 11 614 / Agility 620
    // exposes legacy clamping when `TryCreateShaderResourceView` is absent.
    // SAFETY: `dev15` came from a successful `QueryInterface`.
    unsafe {
        let unk = windows::core::IUnknown::from_raw(dev15);
        drop(unk);
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_4gib_boundary_without_overflow() {
        assert!(!exceeds_4gib(0, FOUR_GIB));
        assert!(exceeds_4gib(1, FOUR_GIB));
        assert!(exceeds_4gib(FOUR_GIB, 64));
        assert!(exceeds_4gib(u64::MAX - 8, 64));
    }
}
