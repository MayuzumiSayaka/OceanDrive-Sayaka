//! Intel XeSS upscaling (`VICTORY_UPSCALER=xess`), dynamically loaded from
//! `libxess.dll` with graceful fallback when the optional runtime DLL is absent.

use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::{ID3D12Device, ID3D12GraphicsCommandList, ID3D12Resource};
use windows::core::Interface;

pub(crate) const XESS_QUALITY_PERFORMANCE: i32 = 101;
pub(crate) const XESS_QUALITY_BALANCED: i32 = 102;
pub(crate) const XESS_QUALITY_QUALITY: i32 = 103;
pub(crate) const XESS_QUALITY_ULTRA_QUALITY: i32 = 104;
pub(crate) const XESS_QUALITY_AA: i32 = 106;

const XESS_RESULT_SUCCESS: i32 = 0;

#[repr(C)]
#[derive(Clone, Copy)]
pub(crate) struct Xess2d {
    pub x: u32,
    pub y: u32,
}

#[repr(C)]
pub(crate) struct XessD3d12InitParams {
    pub output_resolution: Xess2d,
    pub quality_setting: i32,
    pub init_flags: u32,
    pub creation_node_mask: u32,
    pub visible_node_mask: u32,
    pub temp_buffer_heap: *mut c_void,
    pub buffer_heap_offset: u64,
    pub temp_texture_heap: *mut c_void,
    pub texture_heap_offset: u64,
    pub pipeline_library: *mut c_void,
}

#[repr(C)]
pub(crate) struct XessD3d12ExecuteParams {
    pub color_texture: *mut c_void,
    pub velocity_texture: *mut c_void,
    pub depth_texture: *mut c_void,
    pub exposure_scale_texture: *mut c_void,
    pub responsive_pixel_mask_texture: *mut c_void,
    pub output_texture: *mut c_void,
    pub jitter_offset_x: f32,
    pub jitter_offset_y: f32,
    pub exposure_scale: f32,
    pub reset_history: u32,
    pub input_width: u32,
    pub input_height: u32,
    pub input_color_base: Xess2d,
    pub input_motion_base: Xess2d,
    pub input_depth_base: Xess2d,
    pub input_responsive_base: Xess2d,
    pub output_color_base: Xess2d,
    pub descriptor_heap: *mut c_void,
    pub descriptor_heap_offset: u32,
}

const _: () = {
    assert!(size_of::<Xess2d>() == 8);
    assert!(size_of::<XessD3d12InitParams>() == 64);
    assert!(size_of::<XessD3d12ExecuteParams>() == 128);
};

struct XessApi {
    create_context: unsafe extern "C" fn(*mut c_void, *mut *mut c_void) -> i32,
    init: unsafe extern "C" fn(*mut c_void, *const XessD3d12InitParams) -> i32,
    execute: unsafe extern "C" fn(*mut c_void, *mut c_void, *const XessD3d12ExecuteParams) -> i32,
    destroy_context: unsafe extern "C" fn(*mut c_void) -> i32,
}
// SAFETY: XeSS C API function pointers live for the loaded DLL lifetime.
unsafe impl Send for XessApi {}
unsafe impl Sync for XessApi {}

static API: OnceLock<Result<XessApi, String>> = OnceLock::new();

pub(crate) fn quality_mode_for_scale(scale: f32) -> i32 {
    if scale >= 0.98 {
        XESS_QUALITY_AA
    } else if scale >= 0.72 {
        XESS_QUALITY_ULTRA_QUALITY
    } else if scale >= 0.64 {
        XESS_QUALITY_QUALITY
    } else if scale >= 0.56 {
        XESS_QUALITY_BALANCED
    } else {
        XESS_QUALITY_PERFORMANCE
    }
}

fn wide(s: &std::ffi::OsStr) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    s.encode_wide().chain(Some(0)).collect()
}

pub(crate) fn find_dll_in(dirs: &[PathBuf]) -> Option<PathBuf> {
    for dir in dirs {
        let candidate = if dir.is_file() { dir.clone() } else { dir.join("libxess.dll") };
        if candidate.is_file() {
            return Some(candidate);
        }
    }
    None
}

fn candidate_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(p) = std::env::var_os("VICTORY_XESS_PATH").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(p));
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(exe_dir) = exe.parent()
    {
        dirs.push(exe_dir.to_path_buf());
        dirs.push(exe_dir.join("xess"));
    }
    dirs
}

fn load_from_path(path: &Path) -> Result<XessApi, String> {
    use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};
    if !path.is_file() {
        return Err(format!("{} not found", path.display()));
    }
    let w = wide(path.as_os_str());
    // SAFETY: NUL-terminated path to an existing DLL.
    let module = unsafe { LoadLibraryW(w.as_ptr()) };
    if module.is_null() {
        return Err(format!("LoadLibraryW failed for {}: {}", path.display(), std::io::Error::last_os_error()));
    }
    let sym = |name: &std::ffi::CStr| {
        // SAFETY: loaded module + NUL-terminated symbol name.
        unsafe { GetProcAddress(module, name.as_ptr().cast()) }
            .map(|p| p as *mut c_void)
            .ok_or_else(|| format!("libxess.dll missing export {}", name.to_string_lossy()))
    };
    // SAFETY: exports match Intel XeSS SDK C ABI.
    unsafe {
        Ok(XessApi {
            create_context: std::mem::transmute(sym(c"xessD3D12CreateContext")?),
            init: std::mem::transmute(sym(c"xessD3D12Init")?),
            execute: std::mem::transmute(sym(c"xessD3D12Execute")?),
            destroy_context: std::mem::transmute(sym(c"xessDestroyContext")?),
        })
    }
}

pub fn prepare() -> Result<String, String> {
    API.get_or_init(|| {
        let Some(path) = find_dll_in(&candidate_dirs()) else {
            return Err("libxess.dll not found beside victory.exe or in VICTORY_XESS_PATH".to_owned());
        };
        load_from_path(&path)
    });
    match API.get() {
        Some(Ok(_)) => Ok("Intel XeSS runtime loaded (libxess.dll)".to_owned()),
        Some(Err(why)) => Err(why.clone()),
        None => Err("XeSS uninitialized".to_owned()),
    }
}

pub fn ready() -> bool {
    matches!(API.get(), Some(Ok(_)))
}

pub(crate) fn status() -> Option<String> {
    match API.get() {
        Some(Err(why)) => Some(why.clone()),
        _ => None,
    }
}

pub(crate) struct Context {
    handle: Mutex<usize>,
    init_key: Mutex<Option<(u32, u32, i32)>>,
}

impl Drop for Context {
    fn drop(&mut self) {
        let handle = *self.handle.get_mut().unwrap_or_else(|e| e.into_inner());
        if handle != 0
            && let Some(Ok(api)) = API.get()
        {
            // SAFETY: valid XeSS context handle destroyed once on drop.
            unsafe { (api.destroy_context)(handle as *mut c_void) };
        }
    }
}

pub(crate) fn create_context(device: &ID3D12Device) -> Option<Context> {
    let Ok(api) = API.get()?.as_ref() else { return None };
    let mut handle: *mut c_void = std::ptr::null_mut();
    // SAFETY: live D3D12 device pointer and stack out-pointer.
    let res = unsafe { (api.create_context)(device.as_raw(), &mut handle) };
    if res != XESS_RESULT_SUCCESS || handle.is_null() {
        tracing::warn!(result = res, "XeSS: xessD3D12CreateContext failed");
        return None;
    }
    Some(Context {
        handle: Mutex::new(handle as usize),
        init_key: Mutex::new(None),
    })
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn dispatch(
    ctx: &Context,
    list: &ID3D12GraphicsCommandList,
    color: &ID3D12Resource,
    depth: &ID3D12Resource,
    vectors: &ID3D12Resource,
    exposure: Option<&ID3D12Resource>,
    reactive: Option<&ID3D12Resource>,
    output: &ID3D12Resource,
    render: [u32; 2],
    upscale: [u32; 2],
    jitter: [f32; 2],
    reset: bool,
) -> bool {
    let Some(Ok(api)) = API.get() else { return false };
    let handle = *ctx.handle.lock().unwrap_or_else(|e| e.into_inner());
    if handle == 0 {
        return false;
    }
    let quality = quality_mode_for_scale(render[0] as f32 / upscale[0].max(1) as f32);
    let key = (upscale[0], upscale[1], quality);
    {
        let mut init_key = ctx.init_key.lock().unwrap_or_else(|e| e.into_inner());
        if *init_key != Some(key) {
            let init_params = XessD3d12InitParams {
                output_resolution: Xess2d { x: upscale[0], y: upscale[1] },
                quality_setting: quality,
                init_flags: 0x01 | 0x04, // HIGH_RES_MV / ENABLE_AUTOEXPOSURE fallback-safe
                creation_node_mask: 1,
                visible_node_mask: 1,
                temp_buffer_heap: std::ptr::null_mut(),
                buffer_heap_offset: 0,
                temp_texture_heap: std::ptr::null_mut(),
                texture_heap_offset: 0,
                pipeline_library: std::ptr::null_mut(),
            };
            // SAFETY: valid XeSS handle and stack init params.
            let res = unsafe { (api.init)(handle as *mut c_void, &init_params) };
            if res != XESS_RESULT_SUCCESS {
                tracing::warn!(result = res, "XeSS: xessD3D12Init failed");
                return false;
            }
            *init_key = Some(key);
        }
    }
    let params = XessD3d12ExecuteParams {
        color_texture: color.as_raw(),
        velocity_texture: vectors.as_raw(),
        depth_texture: depth.as_raw(),
        exposure_scale_texture: exposure.map_or(std::ptr::null_mut(), ID3D12Resource::as_raw),
        responsive_pixel_mask_texture: reactive.map_or(std::ptr::null_mut(), ID3D12Resource::as_raw),
        output_texture: output.as_raw(),
        jitter_offset_x: jitter[0],
        jitter_offset_y: jitter[1],
        exposure_scale: 1.0,
        reset_history: u32::from(reset),
        input_width: render[0],
        input_height: render[1],
        input_color_base: Xess2d { x: 0, y: 0 },
        input_motion_base: Xess2d { x: 0, y: 0 },
        input_depth_base: Xess2d { x: 0, y: 0 },
        input_responsive_base: Xess2d { x: 0, y: 0 },
        output_color_base: Xess2d { x: 0, y: 0 },
        descriptor_heap: std::ptr::null_mut(),
        descriptor_heap_offset: 0,
    };
    // SAFETY: live XeSS context, open command list, and resource pointers.
    unsafe { (api.execute)(handle as *mut c_void, list.as_raw(), &params) == XESS_RESULT_SUCCESS }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_libxess_falls_back_gracefully() {
        let missing = PathBuf::from(r"Z:\nonexistent_victory_xess_dir");
        assert!(find_dll_in(&[missing]).is_none());
        let err = load_from_path(Path::new(r"Z:\nonexistent_victory_xess_dir\libxess.dll")).err().unwrap();
        assert!(err.contains("not found"));
    }

    #[test]
    fn quality_mode_matches_scale_tiers() {
        assert_eq!(quality_mode_for_scale(1.0), XESS_QUALITY_AA);
        assert_eq!(quality_mode_for_scale(0.77), XESS_QUALITY_ULTRA_QUALITY);
        assert_eq!(quality_mode_for_scale(0.667), XESS_QUALITY_QUALITY);
        assert_eq!(quality_mode_for_scale(0.58), XESS_QUALITY_BALANCED);
        assert_eq!(quality_mode_for_scale(0.5), XESS_QUALITY_PERFORMANCE);
    }
}
