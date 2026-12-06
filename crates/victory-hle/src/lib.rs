//! Our implementation of the Xbox system API surface.
//!
//! A title imports from three kinds of DLLs, and each gets its own policy:
//!
//! | kind | examples | handled by |
//! |------|----------|------------|
//! | Windows API sets the console shares with PC | `api-ms-win-core-synch-*`, `ws2_32.dll` | host pass-through, overridden here where console behaviour differs (paths, memory) |
//! | console-only system APIs | `xgameruntime.dll`, `xmem.dll`, `d3d12_xs.dll` | implemented here, in [`modules`] |
//! | anything else | | an unimplemented-import stub from the loader |
//!
//! Resolution order for every import: an implementation in [`modules`],
//! then the host if [`HostPolicy`] allows that DLL, then `Missing`.

mod host;
mod image_watch;
#[cfg(all(windows, feature = "diagnostics"))]
pub use victory_gpu::frame_phase;
pub use victory_gpu::frames_begun;

pub mod modules;
#[cfg(windows)]
pub mod mouselook;
mod registry;
pub mod runtime;

pub use host::HostPolicy;
pub use registry::{HleExport, HleModule, registry};
pub use victory_gpu::console;
#[cfg(windows)]
pub use victory_gpu::list::{native_compute_root_entries, native_direct_draw_entries, native_graphics_root_entries, native_graphics_table_entry, native_indirect_entry, set_render_callsite_image};
/// DLSS and frame generation (`VICTORY_DLSS`, `VICTORY_FRAMEGEN`).
#[cfg(windows)]
pub use victory_gpu::streamline;
#[cfg(windows)]
pub use victory_gpu::{nvprofile, reflex};
#[cfg(all(windows, feature = "diagnostics"))]
pub use victory_gpu::replay;

#[cfg(windows)]
pub use victory_gpu::pipeline::known as known_pipelines;
#[cfg(windows)]
pub use victory_gpu::{prepare_converted_geometry, prepare_converted_textures, verify_geometry_package_indexes, verify_texture_package_indexes};

use victory_loader::{ImportResolver, Provenance, Resolution};
use victory_pe::ImportSymbol;

/// Resolves a title's imports against our runtime and the host.
#[derive(Debug, Default)]
pub struct HleResolver {
    pub host: HostPolicy,
}

impl HleResolver {
    pub fn new(host: HostPolicy) -> Self {
        HleResolver { host }
    }

    /// Where an import would come from, without binding anything.
    pub fn classify(&self, dll: &str, symbol: &ImportSymbol) -> Option<Provenance> {
        match self.resolve(dll, symbol) {
            Resolution::Found { provenance, .. } => Some(provenance),
            Resolution::Missing => None,
        }
    }
}

impl ImportResolver for HleResolver {
    fn resolve(&self, dll: &str, symbol: &ImportSymbol) -> Resolution {
        // Ordinal imports look up `#n`.
        if let Some(address) = registry::lookup(dll, &symbol.to_string()) {
            return Resolution::Found {
                address,
                provenance: Provenance::Hle,
            };
        }
        match self.host.resolve(dll, symbol) {
            Some(address) => Resolution::Found {
                address,
                provenance: Provenance::Host,
            },
            None => Resolution::Missing,
        }
    }
}

// The registry is code-only, so the "Missing" outcome can be checked on any
// host; host pass-through itself needs Windows.
#[cfg(test)]
mod tests {
    use super::*;

    /// The caller owns at least len > 0 writable bytes at memory.
    #[cfg(windows)]
    pub(super) unsafe fn assert_watched_zeroed(memory: *mut u8, len: usize) {
        use windows_sys::Win32::System::Memory::GetWriteWatch;
        // SAFETY: the caller owns this live allocation.
        assert!(unsafe { std::slice::from_raw_parts(memory, len) }.iter().all(|&b| b == 0));
        let page = (memory as usize / 4096 * 4096) as *const std::ffi::c_void;
        let mut pages = [std::ptr::null_mut(); 1];
        let mut count = pages.len();
        let mut granularity = 0;
        // SAFETY: this native page belongs to the caller's allocation.
        unsafe {
            assert_eq!(GetWriteWatch(1, page, 4096, pages.as_mut_ptr(), &mut count, &mut granularity), 0);
            memory.write_volatile(31);
            count = pages.len();
            assert_eq!(GetWriteWatch(1, page, 4096, pages.as_mut_ptr(), &mut count, &mut granularity), 0);
            assert_eq!(count, 1);
            assert_eq!(pages[0].cast_const(), page);
            memory.write_volatile(0);
        }
    }

    fn name(n: &str) -> ImportSymbol {
        ImportSymbol::Name {
            hint: 0,
            name: n.into(),
        }
    }

    #[test]
    fn console_api_resolves_to_hle() {
        let r = HleResolver::new(HostPolicy::none());
        assert_eq!(
            r.classify("XGameRuntime.dll", &name("XGameRuntimeInitialize")),
            Some(Provenance::Hle)
        );
    }

    #[cfg(windows)]
    #[test]
    fn read_tracking_hooks_resolve_through_title_api_sets() {
        let resolver = HleResolver::new(HostPolicy::none());
        for (dll, symbols) in [
            ("api-ms-win-core-file-l1-1-0.dll", &["ReadFile", "ReadFileEx"][..]),
            ("api-ms-win-core-io-l1-1-0.dll", &["GetOverlappedResult", "GetOverlappedResultEx", "GetQueuedCompletionStatus", "GetQueuedCompletionStatusEx"][..]),
            ("api-ms-win-core-synch-l1-1-0.dll", &["WaitForSingleObject", "WaitForSingleObjectEx"][..]),
            ("api-ms-win-core-synch-l1-2-1.dll", &["WaitForMultipleObjects", "WaitForMultipleObjectsEx"][..]),
            ("api-ms-win-core-memory-l1-1-0.dll", &["VirtualAlloc", "VirtualFree", "VirtualProtect"][..]),
        ] {
            for symbol in symbols {
                assert_eq!(resolver.classify(dll, &name(symbol)), Some(Provenance::Hle), "{dll}!{symbol}");
            }
        }
    }

    #[test]
    fn strict_policy_reports_missing() {
        let r = HleResolver::new(HostPolicy::none());
        assert_eq!(
            r.classify("api-ms-win-core-synch-l1-1-0.dll", &name("Sleep")),
            None
        );
    }

    #[cfg(windows)]
    #[test]
    fn shared_api_sets_pass_through_to_host() {
        let r = HleResolver::default();
        assert_eq!(
            r.classify("api-ms-win-core-synch-l1-2-0.dll", &name("Sleep")),
            Some(Provenance::Host)
        );
        // Console-only DLLs never pass through.
        assert_eq!(
            r.classify("xmem.dll", &name("XMemSetAllocationHooks")),
            None
        );
    }

    #[cfg(windows)]
    #[test]
    fn overrides_win_over_host() {
        let r = HleResolver::default();
        assert_eq!(
            r.classify(
                "api-ms-win-core-libraryloader-l1-2-0.dll",
                &name("GetModuleHandleW")
            ),
            Some(Provenance::Hle)
        );
    }

    // #510: the RPC runtime's GUID calls are ours, so the DLL itself stays
    // outside the host policy (its own `ws2_32` imports would be a network
    // path `modules::net` never sees).
    #[test]
    fn the_rpc_runtime_is_implemented_here() {
        let r = HleResolver::new(HostPolicy::none());
        for call in [
            "UuidCreate",
            "UuidCreateSequential",
            "UuidFromStringA",
            "UuidFromStringW",
            "UuidToStringA",
            "UuidToStringW",
            "RpcStringFreeA",
            "RpcStringFreeW",
        ] {
            assert_eq!(
                r.classify("rpcrt4.dll", &name(call)),
                Some(Provenance::Hle),
                "{call}"
            );
        }
        // A call we do not implement is not passed to the host either.
        assert_eq!(r.classify("rpcrt4.dll", &name("RpcServerRegisterIf")), None);
    }
}
