//! Runtime FidelityFX API (`ffx_api`) loader for AMD FSR 3.1 / FSR 4 DLLs.
//!
//! Dynamically loads `amd_fidelityfx_loader_dx12.dll` (and preloads sibling
//! `amd_fidelityfx_upscaler_dx12.dll` / `amd_fidelityfx_framegeneration_dx12.dll`)
//! from `VICTORY_FSR_PATH` (or `VICTORY_FIDELITYFX_DIR`) using `LoadLibraryW`
//! and `GetProcAddress`, with no link-time dependency.

#![allow(non_camel_case_types, non_snake_case)]

use std::ffi::{CStr, c_void};
use std::os::windows::ffi::OsStrExt;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

use windows_sys::Win32::Foundation::{FreeLibrary, HMODULE};
use windows_sys::Win32::System::LibraryLoader::{
    GetProcAddress, LOAD_WITH_ALTERED_SEARCH_PATH, LoadLibraryExW,
};

pub const LOADER_DLL: &str = "amd_fidelityfx_loader_dx12.dll";
pub const UPSCALER_DLL: &str = "amd_fidelityfx_upscaler_dx12.dll";
pub const FRAMEGEN_DLL: &str = "amd_fidelityfx_framegeneration_dx12.dll";

pub const FFX_API_RETURN_OK: u32 = 0;

#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct ffxApiHeader {
    pub type_: u64,
    pub p_next: *mut ffxApiHeader,
}

impl ffxApiHeader {
    #[inline]
    pub const fn new(type_: u64) -> Self {
        Self {
            type_,
            p_next: std::ptr::null_mut(),
        }
    }
}

pub type PfnFfxCreateContext =
    unsafe extern "C" fn(context: *mut *mut c_void, desc: *mut ffxApiHeader, alloc: *const c_void) -> u32;
pub type PfnFfxDestroyContext =
    unsafe extern "C" fn(context: *mut *mut c_void, alloc: *const c_void) -> u32;
pub type PfnFfxConfigure =
    unsafe extern "C" fn(context: *mut *mut c_void, desc: *mut ffxApiHeader) -> u32;
pub type PfnFfxQuery =
    unsafe extern "C" fn(context: *mut *mut c_void, desc: *mut ffxApiHeader) -> u32;
pub type PfnFfxDispatch =
    unsafe extern "C" fn(context: *mut *mut c_void, desc: *mut ffxApiHeader) -> u32;

struct Module(HMODULE);

impl Drop for Module {
    fn drop(&mut self) {
        if !self.0.is_null() {
            // SAFETY: owns the DLL module handle returned by `LoadLibraryExW`.
            unsafe { FreeLibrary(self.0) };
        }
    }
}

// SAFETY: Win32 module handles are process-wide and safe across threads.
unsafe impl Send for Module {}
// SAFETY: as above.
unsafe impl Sync for Module {}

pub struct FfxApi {
    _loader: Module,
    _siblings: Vec<Module>,
    pub ffxCreateContext: PfnFfxCreateContext,
    pub ffxDestroyContext: PfnFfxDestroyContext,
    pub ffxConfigure: PfnFfxConfigure,
    pub ffxQuery: PfnFfxQuery,
    pub ffxDispatch: PfnFfxDispatch,
}

// SAFETY: `FfxApi` holds valid process-lifetime DLL handles and resolved function pointers.
unsafe impl Send for FfxApi {}
// SAFETY: as above.
unsafe impl Sync for FfxApi {}

fn wide_z(path: &Path) -> Vec<u16> {
    path.as_os_str()
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

fn load_module(path: &Path) -> Option<Module> {
    if !path.is_file() {
        return None;
    }
    let w = wide_z(path);
    // SAFETY: `w` is NUL-terminated UTF-16 path.
    let h = unsafe { LoadLibraryExW(w.as_ptr(), std::ptr::null_mut(), LOAD_WITH_ALTERED_SEARCH_PATH) };
    (!h.is_null()).then_some(Module(h))
}

unsafe fn proc_of<T>(module: HMODULE, name: &CStr) -> Option<T> {
    // SAFETY: `module` is a loaded DLL handle and `name` is NUL-terminated ASCII.
    let addr = unsafe { GetProcAddress(module, name.as_ptr().cast()) }?;
    // SAFETY: caller matches the exported `ffx_api` C ABI signature.
    Some(unsafe { std::mem::transmute_copy(&addr) })
}

pub fn search_dir() -> PathBuf {
    if let Some(dir) = std::env::var_os("VICTORY_FSR_PATH")
        .or_else(|| std::env::var_os("VICTORY_FIDELITYFX_DIR"))
        && !dir.is_empty()
    {
        let p = PathBuf::from(dir);
        if p.is_file() {
            return p.parent().map_or_else(|| PathBuf::from("."), Path::to_path_buf);
        }
        return p;
    }
    std::env::current_exe()
        .ok()
        .and_then(|p| p.parent().map(|d| d.join("fidelityfx")))
        .unwrap_or_else(|| PathBuf::from("fidelityfx"))
}

static RUNTIME: OnceLock<Option<FfxApi>> = OnceLock::new();

pub fn load() -> Option<&'static FfxApi> {
    RUNTIME
        .get_or_init(|| {
            let dir = search_dir();
            let loader = load_module(&dir.join(LOADER_DLL))?;
            let mut siblings = Vec::new();
            for dll in [UPSCALER_DLL, FRAMEGEN_DLL] {
                if let Some(m) = load_module(&dir.join(dll)) {
                    siblings.push(m);
                }
            }
            // SAFETY: symbol signatures match official FidelityFX `ffx_api.h`.
            unsafe {
                Some(FfxApi {
                    ffxCreateContext: proc_of(loader.0, c"ffxCreateContext")?,
                    ffxDestroyContext: proc_of(loader.0, c"ffxDestroyContext")?,
                    ffxConfigure: proc_of(loader.0, c"ffxConfigure")?,
                    ffxQuery: proc_of(loader.0, c"ffxQuery")?,
                    ffxDispatch: proc_of(loader.0, c"ffxDispatch")?,
                    _loader: loader,
                    _siblings: siblings,
                })
            }
        })
        .as_ref()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn header_matches_c_abi_layout() {
        assert_eq!(size_of::<ffxApiHeader>(), 16);
        assert_eq!(align_of::<ffxApiHeader>(), 8);
        let h = ffxApiHeader::new(0x1_0001);
        assert_eq!(h.type_, 0x1_0001);
        assert!(h.p_next.is_null());
    }
}
