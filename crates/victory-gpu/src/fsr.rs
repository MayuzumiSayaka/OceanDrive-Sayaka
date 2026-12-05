//! AMD FSR 3.1 / FSR 4 upscaling via runtime FidelityFX API (`ffx.rs`).
//!
//! Forwards title FidelityFX upscale descriptors onto host D3D12 objects
//! (`ID3D12Device`, `ID3D12GraphicsCommandList`, and resolved host `ID3D12Resource`s),
//! ensuring inputs are transitioned to `D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE`
//! and the upscaled output to `D3D12_RESOURCE_STATE_UNORDERED_ACCESS` prior to `ffxDispatch`.

#![allow(non_snake_case)]

use std::ffi::c_void;
use std::sync::atomic::{AtomicBool, Ordering};

use windows::Win32::Graphics::Direct3D12::{
    D3D12_RESOURCE_BARRIER, D3D12_RESOURCE_BARRIER_0, D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
    D3D12_RESOURCE_BARRIER_FLAG_NONE, D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
    D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE, D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
    D3D12_RESOURCE_STATES, D3D12_RESOURCE_TRANSITION_BARRIER, ID3D12Device,
    ID3D12GraphicsCommandList, ID3D12Resource,
};
use windows::core::Interface;

use crate::ffx::{self, FFX_API_RETURN_OK, ffxApiHeader};

pub const FFX_API_CREATE_CONTEXT_DESC_TYPE_BACKEND_DX12: u64 = 0x0000_0002;
pub const FFX_API_CREATE_CONTEXT_DESC_TYPE_UPSCALE: u64 = 0x0001_0000;
pub const FFX_API_DISPATCH_DESC_TYPE_UPSCALE: u64 = 0x0001_0001;
pub const FFX_API_QUERY_DESC_TYPE_GET_JITTER_PHASE_COUNT: u64 = 0x0001_0003;
pub const FFX_API_QUERY_DESC_TYPE_GET_JITTER_OFFSET: u64 = 0x0001_0004;

pub const FFX_API_RESOURCE_TYPE_TEXTURE2D: u32 = 2;
pub const FFX_API_RESOURCE_STATE_UNORDERED_ACCESS: u32 = 1 << 1;
pub const FFX_API_RESOURCE_STATE_COMPUTE_READ: u32 = 1 << 2;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxCreateBackendDx12Desc {
    pub header: ffxApiHeader,
    pub device: *mut c_void,
}

#[repr(C)]
#[derive(Clone, Copy, Default)]
pub struct FfxResourceDescription {
    pub type_: u32,
    pub format: u32,
    pub width: u32,
    pub height: u32,
    pub depth: u32,
    pub mip_count: u32,
    pub flags: u32,
    pub usage: u32,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxApiResource {
    pub resource: *mut c_void,
    pub description: FfxResourceDescription,
    pub state: u32,
}

impl Default for FfxApiResource {
    fn default() -> Self {
        Self {
            resource: std::ptr::null_mut(),
            description: FfxResourceDescription::default(),
            state: 0,
        }
    }
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxCreateUpscaleDesc {
    pub header: ffxApiHeader,
    pub flags: u32,
    pub max_render_size: [u32; 2],
    pub max_upscale_size: [u32; 2],
    pub fp_message: *const c_void,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxDispatchUpscaleDesc {
    pub header: ffxApiHeader,
    pub command_list: *mut c_void,
    pub color: FfxApiResource,
    pub depth: FfxApiResource,
    pub motion_vectors: FfxApiResource,
    pub exposure: FfxApiResource,
    pub reactive: FfxApiResource,
    pub transparency_and_composition: FfxApiResource,
    pub output: FfxApiResource,
    pub jitter_offset: [f32; 2],
    pub motion_vector_scale: [f32; 2],
    pub render_size: [u32; 2],
    pub upscale_size: [u32; 2],
    pub enable_sharpening: u8,
    pub sharpness: f32,
    pub frame_time_delta: f32,
    pub pre_exposure: f32,
    pub reset: u8,
    pub camera_near: f32,
    pub camera_far: f32,
    pub camera_fov_angle_vertical: f32,
    pub view_space_to_meters_factor: f32,
    pub flags: u32,
}

#[repr(C)]
pub struct FfxQueryJitterPhaseCountDesc {
    pub header: ffxApiHeader,
    pub render_width: u32,
    pub display_width: u32,
    pub out_phase_count: *mut i32,
}

#[repr(C)]
pub struct FfxQueryJitterOffsetDesc {
    pub header: ffxApiHeader,
    pub index: i32,
    pub phase_count: i32,
    pub out_x: *mut f32,
    pub out_y: *mut f32,
}

static ENABLED: AtomicBool = AtomicBool::new(false);

pub fn init_available() -> bool {
    let ok = ffx::load().is_some();
    ENABLED.store(ok, Ordering::Release);
    ok
}

#[inline]
pub fn available() -> bool {
    ENABLED.load(Ordering::Acquire)
}

#[inline]
pub fn wrap_host_texture(resource: Option<&ID3D12Resource>, state: u32) -> FfxApiResource {
    let Some(res) = resource else {
        return FfxApiResource::default();
    };
    // SAFETY: `res` is a live `ID3D12Resource`.
    let d = unsafe { res.GetDesc() };
    FfxApiResource {
        resource: res.as_raw(),
        description: FfxResourceDescription {
            type_: FFX_API_RESOURCE_TYPE_TEXTURE2D,
            format: d.Format.0 as u32,
            width: d.Width as u32,
            height: d.Height,
            depth: u32::from(d.DepthOrArraySize),
            mip_count: u32::from(d.MipLevels),
            flags: 0,
            usage: 0,
        },
        state,
    }
}

/// Transition FSR inputs to `NON_PIXEL_SHADER_RESOURCE` and output to `UNORDERED_ACCESS`.
pub fn transition_for_dispatch(
    list: &ID3D12GraphicsCommandList,
    inputs: &[(&ID3D12Resource, D3D12_RESOURCE_STATES)],
    output: (&ID3D12Resource, D3D12_RESOURCE_STATES),
) {
    let mut barriers = Vec::with_capacity(inputs.len() + 1);
    for &(res, before) in inputs {
        if before != D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE {
            barriers.push(D3D12_RESOURCE_BARRIER {
                Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
                Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
                Anonymous: D3D12_RESOURCE_BARRIER_0 {
                    Transition: std::mem::ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                        pResource: std::mem::ManuallyDrop::new(Some(res.clone())),
                        Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                        StateBefore: before,
                        StateAfter: D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE,
                    }),
                },
            });
        }
    }
    if output.1 != D3D12_RESOURCE_STATE_UNORDERED_ACCESS {
        barriers.push(D3D12_RESOURCE_BARRIER {
            Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
            Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
            Anonymous: D3D12_RESOURCE_BARRIER_0 {
                Transition: std::mem::ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                    pResource: std::mem::ManuallyDrop::new(Some(output.0.clone())),
                    Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                    StateBefore: output.1,
                    StateAfter: D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                }),
            },
        });
    }
    if !barriers.is_empty() {
        // SAFETY: barrier slice holds valid cloned resource refs across the synchronous call.
        unsafe { list.ResourceBarrier(&barriers) };
        for b in &mut barriers {
            // SAFETY: releasing the manually dropped `pResource` COM clones.
            unsafe {
                let t = &mut *b.Anonymous.Transition;
                std::mem::ManuallyDrop::drop(&mut t.pResource);
            }
        }
    }
}

pub fn create_upscale_context(
    device: &ID3D12Device,
    flags: u32,
    max_render: [u32; 2],
    max_output: [u32; 2],
) -> Option<*mut c_void> {
    let api = ffx::load()?;
    let mut backend = FfxCreateBackendDx12Desc {
        header: ffxApiHeader::new(FFX_API_CREATE_CONTEXT_DESC_TYPE_BACKEND_DX12),
        device: device.as_raw(),
    };
    let mut create = FfxCreateUpscaleDesc {
        header: ffxApiHeader {
            type_: FFX_API_CREATE_CONTEXT_DESC_TYPE_UPSCALE,
            p_next: (&raw mut backend).cast(),
        },
        flags,
        max_render_size: max_render,
        max_upscale_size: max_output,
        fp_message: std::ptr::null(),
    };
    let mut ctx: *mut c_void = std::ptr::null_mut();
    // SAFETY: descriptors follow the `ffxApiHeader` chain on stack memory.
    let rc = unsafe { (api.ffxCreateContext)(&mut ctx, (&raw mut create).cast(), std::ptr::null()) };
    (rc == FFX_API_RETURN_OK && !ctx.is_null()).then_some(ctx)
}

pub fn dispatch_upscale(
    context: &mut *mut c_void,
    list: &ID3D12GraphicsCommandList,
    desc: &mut FfxDispatchUpscaleDesc,
) -> u32 {
    let Some(api) = ffx::load() else {
        return 1;
    };
    desc.command_list = list.as_raw();
    // SAFETY: caller supplies valid descriptor with host resource pointers.
    unsafe { (api.ffxDispatch)(context, (&raw mut *desc).cast()) }
}
