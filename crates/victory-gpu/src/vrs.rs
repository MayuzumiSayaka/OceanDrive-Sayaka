//! Blackwell Hardware Variable Rate Shading (Tier 1 per-draw & Tier 2 16x16 SRI).

use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{Mutex, OnceLock};

use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::Graphics::Dxgi::Common::*;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum AdaptiveMax {
    Rate2x2,
    Rate4x2,
    Rate4x4,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum VrsMode {
    Off,
    Constant(D3D12_SHADING_RATE),
    Split { geom: D3D12_SHADING_RATE, hdr: D3D12_SHADING_RATE },
    Adaptive(AdaptiveMax),
    Hybrid,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum VrsScope {
    Geom,
    World,
}

const VIEWS: u32 = 16;
const BLOCK: u32 = 8;

const SRI_CS_HLSL: &str = r#"
cbuffer Params : register(b0)
{
    uint width;
    uint height;
    uint tile_size;
    uint aggressive;
};
Texture2D<float4> src : register(t0);
RWTexture2D<uint> dst : register(u0);

float luma(float3 c) { return dot(saturate(c), float3(0.2126f, 0.7152f, 0.0722f)); }

[numthreads(8, 8, 1)]
void main(uint3 tid : SV_DispatchThreadID)
{
    uint tiles_x = (width + tile_size - 1u) / tile_size;
    uint tiles_y = (height + tile_size - 1u) / tile_size;
    if (tid.x >= tiles_x || tid.y >= tiles_y) return;

    uint x0 = tid.x * tile_size;
    uint y0 = tid.y * tile_size;
    uint step = max(tile_size / 4u, 1u);

    float grid[16];
    float min_l = 1.0f;
    float max_l = 0.0f;
    [unroll]
    for (uint dy = 0; dy < 4; ++dy)
    {
        uint py = min(y0 + dy * step + (step >> 1u), height - 1u);
        [unroll]
        for (uint dx = 0; dx < 4; ++dx)
        {
            uint px = min(x0 + dx * step + (step >> 1u), width - 1u);
            float l = luma(src.Load(int3(px, py, 0)).rgb);
            grid[dy * 4 + dx] = l;
            min_l = min(min_l, l);
            max_l = max(max_l, l);
        }
    }
    float max_grad = 0.0f;
    [unroll]
    for (uint y = 0; y < 4; ++y)
    {
        [unroll]
        for (uint x = 0; x < 4; ++x)
        {
            float c = grid[y * 4 + x];
            if (x + 1 < 4) max_grad = max(max_grad, abs(c - grid[y * 4 + (x + 1)]));
            if (y + 1 < 4) max_grad = max(max_grad, abs(c - grid[(y + 1) * 4 + x]));
        }
    }
    float contrast = max_l - min_l;
    float2 ndc = float2(
        (float(x0) + 0.5f * float(tile_size)) / float(width) * 2.0f - 1.0f,
        (float(y0) + 0.5f * float(tile_size)) / float(height) * 2.0f - 1.0f
    );
    bool center = (abs(ndc.x) < 0.45f) && (abs(ndc.y) < 0.45f);
    float t_fine_c = center ? 0.032f : 0.048f;
    float t_fine_g = center ? 0.018f : 0.028f;
    float t_med_c  = center ? 0.012f : 0.018f;
    float t_med_g  = center ? 0.008f : 0.012f;

    uint rate = 0u;
    if (aggressive >= 3u) {
        if (contrast >= t_fine_c || max_grad >= t_fine_g) {
            rate = 0u;
        } else if ((max_l >= 0.08f) && (contrast >= t_med_c || max_grad >= t_med_g)) {
            rate = 5u;
        } else {
            rate = 9u;
        }
    } else if (aggressive == 2u) {
        rate = (contrast >= t_fine_c || max_grad >= t_fine_g) ? 5u : 10u;
    } else if (contrast >= t_fine_c || max_grad >= t_fine_g) {
        rate = 0u;
    } else if (contrast >= t_med_c || max_grad >= t_med_g) {
        rate = (aggressive != 0u) ? 5u : 4u;
    } else {
        rate = (aggressive != 0u) ? 10u : 5u;
    }
    dst[tid.xy] = rate;
}
"#;

pub(crate) fn parse_vrs_mode(s: &str) -> VrsMode {
    match s.trim().to_ascii_lowercase().as_str() {
        "off" | "0" | "none" => VrsMode::Off,
        "2x1" => VrsMode::Constant(D3D12_SHADING_RATE_2X1),
        "1x2" => VrsMode::Constant(D3D12_SHADING_RATE_1X2),
        "2x2" => VrsMode::Constant(D3D12_SHADING_RATE_2X2),
        "4x2" => VrsMode::Constant(D3D12_SHADING_RATE_4X2),
        "split-hq" | "split_hq" => VrsMode::Split { geom: D3D12_SHADING_RATE_2X1, hdr: D3D12_SHADING_RATE_2X2 },
        "split-4x2" | "split_4x2" => VrsMode::Split { geom: D3D12_SHADING_RATE_2X2, hdr: D3D12_SHADING_RATE_4X2 },
        "split" => VrsMode::Split { geom: D3D12_SHADING_RATE_2X2, hdr: D3D12_SHADING_RATE_4X4 },
        "hybrid" => VrsMode::Hybrid,
        "adaptive" => VrsMode::Adaptive(AdaptiveMax::Rate2x2),
        "adaptive-4x2" | "adaptive_4x2" => VrsMode::Adaptive(AdaptiveMax::Rate4x2),
        "adaptive-max" | "adaptive_max" => VrsMode::Adaptive(AdaptiveMax::Rate4x4),
        _ => VrsMode::Off,
    }
}

pub(crate) fn parse_vrs_scope(s: &str, default: VrsScope) -> VrsScope {
    match s.trim().to_ascii_lowercase().as_str() {
        "geom" | "geometry" => VrsScope::Geom,
        "world" => VrsScope::World,
        _ => default,
    }
}

pub(crate) fn default_vrs_mode() -> VrsMode {
    VrsMode::Off
}

pub(crate) fn mode() -> VrsMode {
    static MODE: OnceLock<VrsMode> = OnceLock::new();
    *MODE.get_or_init(|| {
        let requested = std::env::var("VICTORY_VRS")
            .ok()
            .filter(|s| !s.trim().is_empty())
            .map(|s| parse_vrs_mode(&s))
            .unwrap_or_else(default_vrs_mode);
        if requested == VrsMode::Off {
            return VrsMode::Off;
        }
        let Some((tier, _)) = crate::host::host().map(|h| h.vrs_support()) else {
            return VrsMode::Off;
        };
        if tier == 0 {
            return VrsMode::Off;
        }
        let resolved = match requested {
            VrsMode::Adaptive(AdaptiveMax::Rate2x2) if tier < 2 => VrsMode::Constant(D3D12_SHADING_RATE_2X1),
            VrsMode::Adaptive(_) | VrsMode::Hybrid if tier < 2 => VrsMode::Constant(D3D12_SHADING_RATE_2X2),
            VrsMode::Constant(r) if tier < 2 && r == D3D12_SHADING_RATE_4X2 => {
                VrsMode::Constant(D3D12_SHADING_RATE_2X2)
            }
            VrsMode::Split { geom, hdr }
                if tier < 2 && matches!(hdr, D3D12_SHADING_RATE_4X4 | D3D12_SHADING_RATE_4X2) =>
            {
                VrsMode::Split { geom, hdr: D3D12_SHADING_RATE_2X2 }
            }
            other => other,
        };
        tracing::info!(?resolved, tier, "hardware VRS active");
        resolved
    })
}

pub(crate) fn rate_for_mode(m: VrsMode, s: VrsScope, depth_tested_color: bool, hdr_color_pass: bool) -> D3D12_SHADING_RATE {
    match m {
        VrsMode::Split { geom, hdr } => {
            if depth_tested_color {
                geom
            } else if hdr_color_pass {
                hdr
            } else {
                D3D12_SHADING_RATE_1X1
            }
        }
        VrsMode::Constant(rate) => {
            let ok = match s {
                VrsScope::Geom => depth_tested_color,
                VrsScope::World => depth_tested_color || hdr_color_pass,
            };
            if ok { rate } else { D3D12_SHADING_RATE_1X1 }
        }
        VrsMode::Off | VrsMode::Adaptive(_) | VrsMode::Hybrid => D3D12_SHADING_RATE_1X1,
    }
}

pub(crate) fn rate_for(depth_tested_color: bool, hdr_color_pass: bool) -> D3D12_SHADING_RATE {
    rate_for_mode(mode(), scope(), depth_tested_color, hdr_color_pass)
}

pub(crate) fn scope() -> VrsScope {
    static SCOPE: OnceLock<VrsScope> = OnceLock::new();
    *SCOPE.get_or_init(|| {
        let default = match mode() {
            VrsMode::Adaptive(_) | VrsMode::Hybrid => VrsScope::World,
            _ => VrsScope::Geom,
        };
        std::env::var("VICTORY_VRS_SCOPE").map_or(default, |s| parse_vrs_scope(&s, default))
    })
}

pub(crate) fn uses_sri() -> bool {
    matches!(mode(), VrsMode::Adaptive(_) | VrsMode::Hybrid) && !GIVEN_UP.load(Ordering::Relaxed)
}

pub(crate) fn eligible(depth_tested_color: bool, hdr_color_pass: bool) -> bool {
    match scope() {
        VrsScope::Geom => depth_tested_color,
        VrsScope::World => depth_tested_color || hdr_color_pass,
    }
}

struct Pass {
    views: ID3D12DescriptorHeap,
    cpu: usize,
    gpu: u64,
    step: u32,
    next: AtomicU32,
    root: ID3D12RootSignature,
    pso: ID3D12PipelineState,
    sri: Mutex<Option<SriTarget>>,
}

struct SriTarget {
    width: u32,
    height: u32,
    tile_size: u32,
    tex: ID3D12Resource,
    initialized: bool,
}

// SAFETY: D3D12 COM resources and descriptor heaps are free-threaded.
unsafe impl Send for Pass {}
// SAFETY: as above.
unsafe impl Sync for Pass {}

static GIVEN_UP: AtomicBool = AtomicBool::new(false);
static CURRENT_SRI: Mutex<Option<ID3D12Resource>> = Mutex::new(None);

fn give_up(why: impl std::fmt::Display) {
    if !GIVEN_UP.swap(true, Ordering::Relaxed) {
        tracing::warn!("vrs adaptive sri: disabled ({why})");
        *CURRENT_SRI.lock().unwrap_or_else(|e| e.into_inner()) = None;
    }
}

impl Pass {
    fn new(device: &ID3D12Device) -> windows::core::Result<Self> {
        use windows::core::s;
        let kind = D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV;
        let range = |kind, at| D3D12_DESCRIPTOR_RANGE {
            RangeType: kind,
            NumDescriptors: 1,
            BaseShaderRegister: 0,
            RegisterSpace: 0,
            OffsetInDescriptorsFromTableStart: at,
        };
        let ranges = [range(D3D12_DESCRIPTOR_RANGE_TYPE_SRV, 0), range(D3D12_DESCRIPTOR_RANGE_TYPE_UAV, 1)];
        let params = [
            crate::host::root_param_constants(0, 4),
            D3D12_ROOT_PARAMETER {
                ParameterType: D3D12_ROOT_PARAMETER_TYPE_DESCRIPTOR_TABLE,
                Anonymous: D3D12_ROOT_PARAMETER_0 {
                    DescriptorTable: D3D12_ROOT_DESCRIPTOR_TABLE {
                        NumDescriptorRanges: ranges.len() as u32,
                        pDescriptorRanges: ranges.as_ptr(),
                    },
                },
                ShaderVisibility: D3D12_SHADER_VISIBILITY_ALL,
            },
        ];
        let desc = D3D12_ROOT_SIGNATURE_DESC {
            NumParameters: params.len() as u32,
            pParameters: params.as_ptr(),
            NumStaticSamplers: 0,
            pStaticSamplers: std::ptr::null(),
            Flags: D3D12_ROOT_SIGNATURE_FLAG_NONE,
        };
        let code = crate::host::compile(SRI_CS_HLSL, s!("main"), s!("cs_5_1"))?;
        // SAFETY: descriptor/root signature pointers are valid through the call.
        unsafe {
            let mut blob: Option<windows::Win32::Graphics::Direct3D::ID3DBlob> = None;
            D3D12SerializeRootSignature(&desc, D3D_ROOT_SIGNATURE_VERSION_1, &mut blob, None)?;
            let blob = blob.ok_or_else(windows::core::Error::empty)?;
            let bytes = std::slice::from_raw_parts(blob.GetBufferPointer().cast::<u8>(), blob.GetBufferSize());
            let root: ID3D12RootSignature = device.CreateRootSignature(0, bytes)?;
            let pso = device.CreateComputePipelineState(&D3D12_COMPUTE_PIPELINE_STATE_DESC {
                pRootSignature: std::mem::transmute_copy(&root),
                CS: D3D12_SHADER_BYTECODE { pShaderBytecode: code.as_ptr().cast(), BytecodeLength: code.len() },
                ..Default::default()
            })?;
            let views: ID3D12DescriptorHeap = device.CreateDescriptorHeap(&D3D12_DESCRIPTOR_HEAP_DESC {
                Type: kind,
                NumDescriptors: VIEWS,
                Flags: D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE,
                NodeMask: 0,
            })?;
            Ok(Self {
                cpu: views.GetCPUDescriptorHandleForHeapStart().ptr,
                gpu: views.GetGPUDescriptorHandleForHeapStart().ptr,
                step: device.GetDescriptorHandleIncrementSize(kind),
                views,
                next: AtomicU32::new(0),
                root,
                pso,
                sri: Mutex::new(None),
            })
        }
    }
}

fn pass(device: &ID3D12Device) -> Option<&'static Pass> {
    static PASS: OnceLock<Option<Pass>> = OnceLock::new();
    PASS.get_or_init(|| Pass::new(device).map_err(|e| give_up(format!("init failed: {e}"))).ok())
        .as_ref()
}

fn transition_state(
    res: &ID3D12Resource,
    before: D3D12_RESOURCE_STATES,
    after: D3D12_RESOURCE_STATES,
) -> D3D12_RESOURCE_BARRIER {
    use windows::core::Interface;
    D3D12_RESOURCE_BARRIER {
        Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
        Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
        Anonymous: D3D12_RESOURCE_BARRIER_0 {
            Transition: std::mem::ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                pResource: unsafe { std::mem::transmute_copy(&res.as_raw()) },
                Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                StateBefore: before,
                StateAfter: after,
            }),
        },
    }
}

pub(crate) fn current_sri() -> Option<ID3D12Resource> {
    if !uses_sri() {
        return None;
    }
    CURRENT_SRI.lock().unwrap_or_else(|e| e.into_inner()).clone()
}

/// Generates/updates the 16x16 Tier 2 VRS Shading Rate Image from `src` (already
/// in `D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE`) on the present list.
pub(crate) fn update_from_present(
    host: &crate::host::Host,
    list: &crate::host::HostList,
    src: &ID3D12Resource,
    width: u32,
    height: u32,
    format: DXGI_FORMAT,
) {
    let sri_mode = match mode() {
        VrsMode::Adaptive(AdaptiveMax::Rate2x2) => 0u32,
        VrsMode::Adaptive(AdaptiveMax::Rate4x4) => 1u32,
        VrsMode::Hybrid => 2u32,
        VrsMode::Adaptive(AdaptiveMax::Rate4x2) => 3u32,
        _ => return,
    };
    if GIVEN_UP.load(Ordering::Relaxed) || width == 0 || height == 0 {
        return;
    }
    let (tier, tile_size) = host.vrs_support();
    if tier < 2 || tile_size == 0 {
        return;
    }
    let Some(pass) = pass(&host.device) else {
        return;
    };

    let (tex, prev_state, tiles_x, tiles_y) = {
        let mut guard = pass.sri.lock().unwrap_or_else(|e| e.into_inner());
        let needs_new = !guard
            .as_ref()
            .is_some_and(|t| (t.width, t.height, t.tile_size) == (width, height, tile_size));
        if needs_new {
            let tw = width.div_ceil(tile_size).max(1);
            let th = height.div_ceil(tile_size).max(1);
            let heap = D3D12_HEAP_PROPERTIES { Type: D3D12_HEAP_TYPE_DEFAULT, ..Default::default() };
            let desc = D3D12_RESOURCE_DESC {
                Dimension: D3D12_RESOURCE_DIMENSION_TEXTURE2D,
                Width: u64::from(tw),
                Height: th,
                DepthOrArraySize: 1,
                MipLevels: 1,
                Format: DXGI_FORMAT_R8_UINT,
                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                Layout: D3D12_TEXTURE_LAYOUT_UNKNOWN,
                Flags: D3D12_RESOURCE_FLAG_ALLOW_UNORDERED_ACCESS,
                ..Default::default()
            };
            let mut made: Option<ID3D12Resource> = None;
            // SAFETY: default-heap R8_UINT UAV texture creation.
            let res = unsafe {
                host.device.CreateCommittedResource(
                    &heap,
                    D3D12_HEAP_FLAG_NONE,
                    &desc,
                    D3D12_RESOURCE_STATE_COMMON,
                    None,
                    &mut made,
                )
            };
            let Some(tex) = res.ok().and(made) else {
                give_up("SRI texture creation failed");
                return;
            };
            *guard = Some(SriTarget { width, height, tile_size, tex, initialized: false });
        }
        let target = guard.as_mut().expect("SRI initialized");
        let prev = if target.initialized {
            D3D12_RESOURCE_STATE_SHADING_RATE_SOURCE
        } else {
            D3D12_RESOURCE_STATE_COMMON
        };
        target.initialized = true;
        (target.tex.clone(), prev, width.div_ceil(tile_size).max(1), height.div_ceil(tile_size).max(1))
    };

    let slot = (pass.next.fetch_add(1, Ordering::Relaxed) % (VIEWS / 2)) * 2;
    let cpu = |at: u32| D3D12_CPU_DESCRIPTOR_HANDLE { ptr: pass.cpu + ((slot + at) * pass.step) as usize };
    let read = D3D12_SHADER_RESOURCE_VIEW_DESC {
        Format: format,
        ViewDimension: D3D12_SRV_DIMENSION_TEXTURE2D,
        Shader4ComponentMapping: D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING,
        Anonymous: D3D12_SHADER_RESOURCE_VIEW_DESC_0 {
            Texture2D: D3D12_TEX2D_SRV { MostDetailedMip: 0, MipLevels: 1, ..Default::default() },
        },
    };
    let write = D3D12_UNORDERED_ACCESS_VIEW_DESC {
        Format: DXGI_FORMAT_R8_UINT,
        ViewDimension: D3D12_UAV_DIMENSION_TEXTURE2D,
        Anonymous: D3D12_UNORDERED_ACCESS_VIEW_DESC_0 {
            Texture2D: D3D12_TEX2D_UAV { MipSlice: 0, PlaneSlice: 0 },
        },
    };
    let constants = [width, height, tile_size, sri_mode];
    let l = &list.list;
    // SAFETY: `list` is open on the graphics queue, `src` is in NON_PIXEL_SHADER_RESOURCE,
    // `tex` is transitioned from `prev_state` -> UAV -> SHADING_RATE_SOURCE, and kept alive.
    unsafe {
        host.device.CreateShaderResourceView(src, Some(&read), cpu(0));
        host.device.CreateUnorderedAccessView(&tex, None::<&ID3D12Resource>, Some(&write), cpu(1));
        l.ResourceBarrier(&[transition_state(&tex, prev_state, D3D12_RESOURCE_STATE_UNORDERED_ACCESS)]);
        l.SetDescriptorHeaps(&[Some(pass.views.clone())]);
        l.SetComputeRootSignature(&pass.root);
        l.SetPipelineState(&pass.pso);
        l.SetComputeRoot32BitConstants(0, 4, constants.as_ptr().cast(), 0);
        l.SetComputeRootDescriptorTable(
            1,
            D3D12_GPU_DESCRIPTOR_HANDLE { ptr: pass.gpu + u64::from(slot * pass.step) },
        );
        l.Dispatch(tiles_x.div_ceil(BLOCK), tiles_y.div_ceil(BLOCK), 1);
        l.ResourceBarrier(&[transition_state(
            &tex,
            D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
            D3D12_RESOURCE_STATE_SHADING_RATE_SOURCE,
        )]);
    }
    list.keep(&tex);
    *CURRENT_SRI.lock().unwrap_or_else(|e| e.into_inner()) = Some(tex);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn vrs_mode_and_scope_parsers() {
        assert_eq!(parse_vrs_mode("2x1"), VrsMode::Constant(D3D12_SHADING_RATE_2X1));
        assert_eq!(parse_vrs_mode("1X2"), VrsMode::Constant(D3D12_SHADING_RATE_1X2));
        assert_eq!(parse_vrs_mode("2x2"), VrsMode::Constant(D3D12_SHADING_RATE_2X2));
        assert_eq!(parse_vrs_mode("4x2"), VrsMode::Constant(D3D12_SHADING_RATE_4X2));
        assert_eq!(parse_vrs_mode("split-hq"), VrsMode::Split { geom: D3D12_SHADING_RATE_2X1, hdr: D3D12_SHADING_RATE_2X2 });
        assert_eq!(parse_vrs_mode("split-4x2"), VrsMode::Split { geom: D3D12_SHADING_RATE_2X2, hdr: D3D12_SHADING_RATE_4X2 });
        assert_eq!(parse_vrs_mode("split"), VrsMode::Split { geom: D3D12_SHADING_RATE_2X2, hdr: D3D12_SHADING_RATE_4X4 });
        assert_eq!(parse_vrs_mode("hybrid"), VrsMode::Hybrid);
        assert_eq!(parse_vrs_mode("adaptive"), VrsMode::Adaptive(AdaptiveMax::Rate2x2));
        assert_eq!(parse_vrs_mode("adaptive-4x2"), VrsMode::Adaptive(AdaptiveMax::Rate4x2));
        assert_eq!(parse_vrs_mode("adaptive_4x2"), VrsMode::Adaptive(AdaptiveMax::Rate4x2));
        assert_eq!(parse_vrs_mode("adaptive-max"), VrsMode::Adaptive(AdaptiveMax::Rate4x4));
        assert_eq!(parse_vrs_mode("off"), VrsMode::Off);
        assert_eq!(parse_vrs_mode("0"), VrsMode::Off);
        assert_eq!(parse_vrs_mode("none"), VrsMode::Off);
        assert_eq!(default_vrs_mode(), VrsMode::Off);
        assert_eq!(parse_vrs_scope("geom", VrsScope::World), VrsScope::Geom);
        assert_eq!(parse_vrs_scope("world", VrsScope::Geom), VrsScope::World);
        assert_eq!(parse_vrs_scope("", VrsScope::Geom), VrsScope::Geom);

        let split = VrsMode::Split { geom: D3D12_SHADING_RATE_2X1, hdr: D3D12_SHADING_RATE_2X2 };
        assert_eq!(rate_for_mode(split, VrsScope::Geom, true, true), D3D12_SHADING_RATE_2X1);
        assert_eq!(rate_for_mode(split, VrsScope::Geom, false, true), D3D12_SHADING_RATE_2X2);
        assert_eq!(rate_for_mode(split, VrsScope::Geom, false, false), D3D12_SHADING_RATE_1X1);
    }

    #[test]
    fn vrs_sri_encodings_match_d3d12_constants() {
        assert_eq!(D3D12_SHADING_RATE_1X1.0, 0);
        assert_eq!(D3D12_SHADING_RATE_2X1.0, 4);
        assert_eq!(D3D12_SHADING_RATE_2X2.0, 5);
        assert_eq!(D3D12_SHADING_RATE_4X2.0, 9);
        assert_eq!(D3D12_SHADING_RATE_4X4.0, 10);
    }

    #[test]
    fn sri_compute_shader_compiles_with_fxc() {
        use windows::core::s;
        let bytecode = crate::host::compile(SRI_CS_HLSL, s!("main"), s!("cs_5_1"))
            .expect("VRS SRI compute shader must compile cleanly");
        assert!(!bytecode.is_empty());
    }
}
