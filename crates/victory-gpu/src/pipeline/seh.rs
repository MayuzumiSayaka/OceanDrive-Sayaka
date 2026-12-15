//! Windows SEH compiler safeguard around D3D12 PSO creation (`VICTORY_PSO_SEH`).
//! Catches driver shader-compiler read access violations (e.g. inside `amdxc64.dll`),
//! logs the faulting module name cleanly, and turns the fault into an `Err` rather
//! than terminating the process.

use std::ffi::c_void;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::sync::OnceLock;

use windows::Win32::Foundation::E_FAIL;

unsafe extern "C" {
    fn victory_pso_seh_call(
        f: unsafe extern "C" fn(*mut c_void),
        ctx: *mut c_void,
        mod_buf: *mut u16,
        mod_cap: usize,
        fault_addr: *mut u64,
        fault_ip: *mut u64,
    ) -> i32;
    #[cfg(test)]
    fn victory_pso_seh_trigger_test_read_av(out_sink: *mut c_void);
}

pub(crate) fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = crate::detile_gpu::parse_opt_out(std::env::var("VICTORY_PSO_SEH").ok().as_deref());
        tracing::info!(enabled = on, "pipeline safeguard: VICTORY_PSO_SEH");
        on
    })
}

fn format_module_name(buf: &[u16]) -> String {
    let end = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    if end == 0 {
        return "unknown module".to_owned();
    }
    let full = String::from_utf16_lossy(&buf[..end]);
    std::path::Path::new(&full)
        .file_name()
        .map_or_else(|| full.clone(), |n| n.to_string_lossy().into_owned())
}

/// Calls D3D12 PSO creation `f` under an MSVC SEH guard when `VICTORY_PSO_SEH` is on.
/// Returns `E_FAIL` and logs the faulting module if a read access violation is caught.
pub(crate) fn guarded_pso<F, T>(kind: &str, f: F) -> windows::core::Result<T>
where
    F: FnOnce() -> windows::core::Result<T>,
{
    if !enabled() {
        return f();
    }
    struct State<F, T> {
        f: Option<F>,
        res: Option<std::thread::Result<windows::core::Result<T>>>,
    }
    unsafe extern "C" fn trampoline<F, T>(ctx: *mut c_void)
    where
        F: FnOnce() -> windows::core::Result<T>,
    {
        // SAFETY: `ctx` points to stack-pinned `State<F, T>` valid for the call.
        let state = unsafe { &mut *ctx.cast::<State<F, T>>() };
        if let Some(f) = state.f.take() {
            state.res = Some(catch_unwind(AssertUnwindSafe(f)));
        }
    }

    let mut state = State::<F, T> { f: Some(f), res: None };
    let mut mod_buf = [0u16; 260];
    let mut fault_addr = 0u64;
    let mut fault_ip = 0u64;
    // SAFETY: `state`, `mod_buf`, `fault_addr`, and `fault_ip` live on stack through the C SEH call.
    let caught = unsafe {
        victory_pso_seh_call(
            trampoline::<F, T>,
            (&raw mut state).cast(),
            mod_buf.as_mut_ptr(),
            mod_buf.len(),
            &raw mut fault_addr,
            &raw mut fault_ip,
        )
    };
    if caught != 0 {
        let module = format_module_name(&mod_buf);
        tracing::error!(
            kind,
            module = %module,
            fault_ip = format_args!("{fault_ip:#x}"),
            fault_addr = format_args!("{fault_addr:#x}"),
            "pipeline: caught driver read access violation during PSO creation; skipping faulty pipeline"
        );
        return Err(windows::core::Error::from(E_FAIL));
    }
    match state.res {
        Some(Ok(r)) => r,
        Some(Err(payload)) => std::panic::resume_unwind(payload),
        None => Err(windows::core::Error::from(E_FAIL)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catches_read_access_violation_and_reports_module() {
        let mut sink = 0u32;
        let mut mod_buf = [0u16; 260];
        let mut fault_addr = 0u64;
        let mut fault_ip = 0u64;
        // SAFETY: `victory_pso_seh_trigger_test_read_av` deliberately reads 0x10 inside `__try` to verify SEH recovery.
        let caught = unsafe {
            victory_pso_seh_call(
                victory_pso_seh_trigger_test_read_av,
                (&raw mut sink).cast(),
                mod_buf.as_mut_ptr(),
                mod_buf.len(),
                &raw mut fault_addr,
                &raw mut fault_ip,
            )
        };
        assert_eq!(caught, 1);
        assert_eq!(fault_addr, 0x10);
        assert_ne!(fault_ip, 0);
        let module = format_module_name(&mod_buf);
        assert!(!module.is_empty() && module != "unknown module");

        let res: windows::core::Result<()> = guarded_pso("test", || {
            // SAFETY: controlled read AV inside `guarded_pso`.
            unsafe { victory_pso_seh_trigger_test_read_av((&raw mut sink).cast()) };
            Ok(())
        });
        assert!(res.is_err());
    }
}
