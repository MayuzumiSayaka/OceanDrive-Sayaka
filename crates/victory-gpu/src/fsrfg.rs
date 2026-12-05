//! Manual AMD FSR Frame Generation (2x) without swap-chain replacement.
//!
//! Uses `FFX_FRAMEGENERATION_FLAG_NO_SWAPCHAIN_CONTEXT_NOTIFY` so the layer
//! preserves its own swap chain and executes the strict 3-step FSR 4 sequence:
//! 1. Configure & prepare camera / frame-gen inputs
//! 2. Dispatch optical flow / frame generation
//! 3. Present pacing of real + generated frames

#![allow(non_snake_case)]

use std::ffi::c_void;

use windows::Win32::Graphics::Direct3D12::ID3D12GraphicsCommandList;
use windows::core::Interface;

use crate::ffx::{self, FFX_API_RETURN_OK, ffxApiHeader};
use crate::fsr::FfxApiResource;

pub const FFX_FRAMEGENERATION_FLAG_NO_SWAPCHAIN_CONTEXT_NOTIFY: u32 = 1 << 6;

pub const FFX_API_CONFIGURE_DESC_TYPE_FRAMEGENERATION: u64 = 0x0002_0002;
pub const FFX_API_DISPATCH_DESC_TYPE_FRAMEGENERATION_PREPARE: u64 = 0x0002_000c;
pub const FFX_API_DISPATCH_DESC_TYPE_FRAMEGENERATION: u64 = 0x0002_0003;

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxConfigureFrameGenDesc {
    pub header: ffxApiHeader,
    pub swap_chain: *mut c_void,
    pub present_callback: *const c_void,
    pub present_callback_user_ctx: *mut c_void,
    pub frame_generation_callback: *const c_void,
    pub frame_generation_callback_user_ctx: *mut c_void,
    pub frame_generation_enabled: u8,
    pub allow_async_workloads: u8,
    pub hudless_backbuffer: FfxApiResource,
    pub flags: u32,
    pub only_present_generated: u8,
    pub generation_core_rect: [i32; 4],
    pub frame_id: u64,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxDispatchFrameGenPrepareDesc {
    pub header: ffxApiHeader,
    pub frame_id: u64,
    pub flags: u32,
    pub command_list: *mut c_void,
    pub render_size: [u32; 2],
    pub jitter_offset: [f32; 2],
    pub motion_vector_scale: [f32; 2],
    pub frame_time_delta: f32,
    pub reset: u8,
    pub camera_near: f32,
    pub camera_far: f32,
    pub camera_fov_angle_vertical: f32,
    pub view_space_to_meters_factor: f32,
    pub depth: FfxApiResource,
    pub motion_vectors: FfxApiResource,
}

#[repr(C)]
#[derive(Clone, Copy)]
pub struct FfxDispatchFrameGenDesc {
    pub header: ffxApiHeader,
    pub command_list: *mut c_void,
    pub present_color: FfxApiResource,
    pub outputs: [FfxApiResource; 4],
    pub num_generated_frames: u32,
    pub reset: u8,
    pub backbuffer_format: u32,
    pub frame_id: u64,
}

/// Execute FSR 4 manual frame-generation steps 1 & 2 (configure/prepare -> dispatch).
pub fn dispatch_manual_2x(
    fg_context: &mut *mut c_void,
    list: &ID3D12GraphicsCommandList,
    cfg: &mut FfxConfigureFrameGenDesc,
    prep: &mut FfxDispatchFrameGenPrepareDesc,
    disp: &mut FfxDispatchFrameGenDesc,
) -> Result<(), u32> {
    let api = ffx::load().ok_or(1u32)?;
    cfg.flags |= FFX_FRAMEGENERATION_FLAG_NO_SWAPCHAIN_CONTEXT_NOTIFY;
    cfg.frame_generation_enabled = 1;
    prep.command_list = list.as_raw();
    disp.command_list = list.as_raw();
    disp.num_generated_frames = disp.num_generated_frames.max(1);

    // Step 1: configure & prepare camera + motion/depth inputs.
    // SAFETY: `cfg` and `prep` are valid repr(C) `ffxApiHeader` chains.
    let rc_cfg = unsafe { (api.ffxConfigure)(fg_context, (&raw mut cfg.header).cast()) };
    if rc_cfg != FFX_API_RETURN_OK {
        return Err(rc_cfg);
    }
    // SAFETY: as above.
    let rc_prep = unsafe { (api.ffxDispatch)(fg_context, (&raw mut prep.header).cast()) };
    if rc_prep != FFX_API_RETURN_OK {
        return Err(rc_prep);
    }

    // Step 2: dispatch optical flow & frame generation.
    // SAFETY: as above.
    let rc_disp = unsafe { (api.ffxDispatch)(fg_context, (&raw mut disp.header).cast()) };
    if rc_disp != FFX_API_RETURN_OK {
        return Err(rc_disp);
    }
    Ok(())
}

/// Step 3: Present pacing of generated + real frames.
#[inline]
pub fn present_pacing_enabled(frame_gen_enabled: bool, only_generated: bool) -> u32 {
    if !frame_gen_enabled {
        1
    } else if only_generated {
        1
    } else {
        2
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn no_swapchain_notify_flag_and_pacing_count() {
        assert_eq!(FFX_FRAMEGENERATION_FLAG_NO_SWAPCHAIN_CONTEXT_NOTIFY, 1 << 6);
        assert_eq!(present_pacing_enabled(true, false), 2);
        assert_eq!(present_pacing_enabled(false, false), 1);
    }
}
