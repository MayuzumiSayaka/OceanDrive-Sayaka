//! Intel XeSS Frame Generation (`VICTORY_FRAME_GENERATOR=xefg`), dynamically
//! loaded from `libxess_fg.dll` with graceful fallback when the DLL is absent.

use std::ffi::c_void;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;

struct XefgApi {
    _create_ctx: *mut c_void,
    _destroy_ctx: *mut c_void,
    _set_enabled: *mut c_void,
}
// SAFETY: loaded for process lifetime.
unsafe impl Send for XefgApi {}
unsafe impl Sync for XefgApi {}

static API: OnceLock<Result<XefgApi, String>> = OnceLock::new();

fn wide(s: &std::ffi::OsStr) -> Vec<u16> {
    use std::os::windows::ffi::OsStrExt;
    s.encode_wide().chain(Some(0)).collect()
}

pub(crate) fn find_dll_in(dirs: &[PathBuf]) -> Option<PathBuf> {
    for dir in dirs {
        let candidate = if dir.is_file() {
            dir.with_file_name("libxess_fg.dll")
        } else {
            dir.join("libxess_fg.dll")
        };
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

fn load_from_path(path: &Path) -> Result<XefgApi, String> {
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
            .ok_or_else(|| format!("libxess_fg.dll missing export {}", name.to_string_lossy()))
    };
    Ok(XefgApi {
        _create_ctx: sym(c"xefgSwapChainD3D12CreateContext")?,
        _destroy_ctx: sym(c"xefgSwapChainDestroy")?,
        _set_enabled: sym(c"xefgSwapChainSetEnabled")?,
    })
}

pub(crate) fn prepare() -> Result<u32, String> {
    let res = API.get_or_init(|| {
        let Some(path) = find_dll_in(&candidate_dirs()) else {
            return Err("libxess_fg.dll not found beside victory.exe or in VICTORY_XESS_PATH".to_owned());
        };
        load_from_path(&path)
    });
    match res {
        Ok(_) => Ok(1),
        Err(why) => Err(why.clone()),
    }
}

pub(crate) fn available() -> bool {
    matches!(API.get(), Some(Ok(_)))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_libxess_fg_falls_back_gracefully() {
        let missing = PathBuf::from(r"Z:\nonexistent_victory_xefg_dir");
        assert!(find_dll_in(&[missing]).is_none());
        let err = load_from_path(Path::new(r"Z:\nonexistent_victory_xefg_dir\libxess_fg.dll")).err().unwrap();
        assert!(err.contains("not found"));
    }
}
