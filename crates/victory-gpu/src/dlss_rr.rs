//! NVIDIA DLSS Ray Reconstruction (`VICTORY_DLSS_RR=1`) support:
//! G-buffer conversion compute shader, VRAM-aware Super Resolution fallback
//! preparation, camera-cut reflection history clearing, and clean SR fallback
//! when `nvngx_dlssd.dll` is unavailable.

use std::path::PathBuf;
use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::Relaxed};

use windows::Win32::Graphics::Direct3D12::*;
use windows::core::s;

/// Minimum free VRAM budget (768 MiB) required before keeping a companion SR context
/// resident for instant runtime fallback without out-of-memory pressure.
pub(crate) const SR_FALLBACK_VRAM_THRESHOLD_BYTES: u64 = 768 << 20;

/// Compute shader packing title G-buffer normal/roughness and albedo targets
/// into separated textures compatible with Ray Reconstruction inputs.
pub(crate) const GBUFFER_CONVERT_CS_HLSL: &str = r#"
cbuffer ConvertParams : register(b0) {
    uint2 u_size;
    float u_roughness_bias;
    float u_specular_scale;
};

Texture2D<float4> src_normal_roughness : register(t0);
Texture2D<float4> src_albedo           : register(t1);
Texture2D<float4> src_specular         : register(t2);

RWTexture2D<float4> dst_normals        : register(u0);
RWTexture2D<float>  dst_roughness      : register(u1);
RWTexture2D<float4> dst_diffuse_albedo : register(u2);
RWTexture2D<float4> dst_spec_albedo    : register(u3);

[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= u_size.x || dtid.y >= u_size.y) return;
    int3 coord = int3(dtid.xy, 0);
    float4 nr = src_normal_roughness.Load(coord);
    float4 alb = src_albedo.Load(coord);
    float4 spec = src_specular.Load(coord);

    float3 n = nr.xyz * 2.0f - 1.0f;
    float len = max(length(n), 1e-5f);
    dst_normals[dtid.xy] = float4(n / len, 1.0f);
    dst_roughness[dtid.xy] = saturate(nr.w + u_roughness_bias);
    dst_diffuse_albedo[dtid.xy] = float4(max(alb.rgb, 0.0f), 1.0f);
    dst_spec_albedo[dtid.xy] = float4(max(spec.rgb * u_specular_scale, 0.0f), 1.0f);
}
"#;

pub(crate) fn parse_opt_in(raw: Option<&str>) -> bool {
    matches!(
        raw.map(str::trim).map(str::to_ascii_lowercase).as_deref(),
        Some("1" | "true" | "on" | "yes")
    )
}

pub fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_opt_in(std::env::var("VICTORY_DLSS_RR").ok().as_deref());
        tracing::info!(enabled = on, "DLSS Ray Reconstruction: VICTORY_DLSS_RR");
        on
    })
}

pub(crate) fn should_prepare_sr_fallback(free_vram_bytes: u64) -> bool {
    free_vram_bytes >= SR_FALLBACK_VRAM_THRESHOLD_BYTES
}

pub(crate) fn should_clear_reflection_inputs(reset: bool, camera_cut: bool) -> bool {
    reset || camera_cut
}

pub(crate) fn find_dlssd_in(dirs: &[PathBuf]) -> Option<PathBuf> {
    dirs.iter()
        .map(|d| d.join("nvngx_dlssd.dll"))
        .find(|p| p.is_file())
}

pub(crate) fn candidate_dirs() -> Vec<PathBuf> {
    let mut dirs = Vec::new();
    if let Some(p) = std::env::var_os("VICTORY_DLSS_PATH").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(p));
    }
    if let Some(p) = std::env::var_os("VICTORY_STREAMLINE_DIR").filter(|v| !v.is_empty()) {
        dirs.push(PathBuf::from(p));
    }
    if let Ok(exe) = std::env::current_exe()
        && let Some(exe_dir) = exe.parent()
    {
        dirs.push(exe_dir.join("streamline"));
        dirs.push(exe_dir.join("streamline").join("bin").join("x64"));
    }
    dirs
}

pub(crate) fn model_available() -> bool {
    static HAS_DLL: OnceLock<bool> = OnceLock::new();
    let has_dll = *HAS_DLL.get_or_init(|| find_dlssd_in(&candidate_dirs()).is_some());
    has_dll || crate::streamline::dlss_rr_supported()
}

pub(crate) fn active() -> bool {
    crate::rr::ready()
}

static CAMERA_RESETS_CLEARED: AtomicU64 = AtomicU64::new(0);
static FALLBACK_LOGGED: AtomicBool = AtomicBool::new(false);

/// Checks RR runtime availability on dispatch; logs a single clear fallback notice
/// to Super Resolution when `VICTORY_DLSS_RR=1` is requested without `nvngx_dlssd.dll`.
pub(crate) fn note_dispatch(reset: bool, camera_cut: bool) -> bool {
    if !enabled() {
        return false;
    }
    if !model_available() {
        if !FALLBACK_LOGGED.swap(true, Relaxed) {
            tracing::warn!(
                "DLSS Ray Reconstruction enabled (VICTORY_DLSS_RR=1) but nvngx_dlssd.dll / sl.dlss_d is absent; \
                 falling back cleanly to DLSS Super Resolution"
            );
        }
        return false;
    }
    if should_clear_reflection_inputs(reset, camera_cut) {
        CAMERA_RESETS_CLEARED.fetch_add(1, Relaxed);
    }
    true
}

/// Clears stale reflection/history UAV targets to zero on camera resets so RR does
/// not reproject pre-cut reflections.
pub(crate) fn clear_uav_zero(
    list: &ID3D12GraphicsCommandList,
    gpu_handle: D3D12_GPU_DESCRIPTOR_HANDLE,
    cpu_handle: D3D12_CPU_DESCRIPTOR_HANDLE,
    resource: &ID3D12Resource,
) {
    let values = [0.0f32; 4];
    // SAFETY: live UAV handles and resource on an open graphics command list.
    unsafe {
        list.ClearUnorderedAccessViewFloat(gpu_handle, cpu_handle, resource, &values, &[]);
    }
}

pub(crate) fn resets_cleared() -> u64 {
    CAMERA_RESETS_CLEARED.load(Relaxed)
}

pub(crate) fn compile_gbuffer_converter() -> windows::core::Result<Vec<u8>> {
    crate::host::compile(GBUFFER_CONVERT_CS_HLSL, s!("main"), s!("cs_5_1"))
}

pub(crate) fn status_note() -> &'static str {
    if crate::rr::ready() {
        "Ray Reconstruction active"
    } else if !enabled() {
        ""
    } else if model_available() {
        "Ray Reconstruction active"
    } else {
        "Ray Reconstruction requested (VICTORY_DLSS_RR=1), nvngx_dlssd.dll absent: using DLSS SR"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn gbuffer_convert_shader_compiles_with_fxc() {
        let bytecode = compile_gbuffer_converter().expect("GBUFFER_CONVERT_CS_HLSL should compile with cs_5_1");
        assert!(!bytecode.is_empty());
    }

    #[test]
    fn parse_opt_in_variants() {
        assert!(!parse_opt_in(None));
        assert!(!parse_opt_in(Some("0")));
        assert!(!parse_opt_in(Some("off")));
        assert!(!parse_opt_in(Some("false")));
        assert!(parse_opt_in(Some("1")));
        assert!(parse_opt_in(Some("true")));
        assert!(parse_opt_in(Some("on")));
    }

    #[test]
    fn sr_fallback_vram_policy() {
        assert!(!should_prepare_sr_fallback(256 << 20));
        assert!(!should_prepare_sr_fallback((768 << 20) - 1));
        assert!(should_prepare_sr_fallback(768 << 20));
        assert!(should_prepare_sr_fallback(2 << 30));
    }

    #[test]
    fn camera_reset_clears_reflection_history() {
        assert!(!should_clear_reflection_inputs(false, false));
        assert!(should_clear_reflection_inputs(true, false));
        assert!(should_clear_reflection_inputs(false, true));
        assert!(should_clear_reflection_inputs(true, true));
    }

    #[test]
    fn missing_dlssd_falls_back_gracefully() {
        let missing = PathBuf::from(r"Z:\nonexistent_victory_rr_dir");
        assert!(find_dlssd_in(&[missing]).is_none());
    }
}
