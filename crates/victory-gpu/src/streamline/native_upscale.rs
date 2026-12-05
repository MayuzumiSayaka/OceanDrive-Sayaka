//! Single-pass native HLSL compute upscaler + CAS sharpener replacing the
//! title's broken 29-pass emulated `FFX_FSR4` (`NewBE`) fallback when DLSS /
//! host FSR is not active.

use std::sync::OnceLock;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering::Relaxed};

use windows::Win32::Graphics::Direct3D12::*;
use windows::Win32::Graphics::Dxgi::Common::*;

use super::{COLOUR, OUTPUT, Upscale};

const DXIL: &[u8] = include_bytes!("../native_upscale.dxil");
const PAIRS: u32 = 256;

struct State {
    root_sig: ID3D12RootSignature,
    pso: ID3D12PipelineState,
    heap: ID3D12DescriptorHeap,
    inc: u32,
    next_pair: AtomicU32,
}

static STATE: OnceLock<Option<State>> = OnceLock::new();
static SHARPNESS: OnceLock<f32> = OnceLock::new();
static LOGGED: AtomicBool = AtomicBool::new(false);

fn sharpness() -> f32 {
    *SHARPNESS.get_or_init(|| {
        std::env::var("VICTORY_SHARPEN")
            .ok()
            .and_then(|v| v.trim().parse::<f32>().ok())
            .map_or(0.5, |s| s.clamp(0.0, 1.0))
    })
}

fn state(device: &ID3D12Device) -> Option<&'static State> {
    STATE
        .get_or_init(|| match init(device) {
            Ok(s) => Some(s),
            Err(e) => {
                tracing::warn!(error = %e, "native_upscale: D3D12 setup failed; falling back to title upscaler");
                None
            }
        })
        .as_ref()
}

fn init(device: &ID3D12Device) -> windows::core::Result<State> {
    // SAFETY: `DXIL` was compiled via `dxc.exe` with an embedded `[RootSignature]`.
    let root_sig: ID3D12RootSignature = unsafe { device.CreateRootSignature(0, DXIL)? };
    let pso: ID3D12PipelineState = unsafe {
        device.CreateComputePipelineState(&D3D12_COMPUTE_PIPELINE_STATE_DESC {
            pRootSignature: std::mem::transmute_copy(&root_sig),
            CS: D3D12_SHADER_BYTECODE {
                pShaderBytecode: DXIL.as_ptr().cast(),
                BytecodeLength: DXIL.len(),
            },
            ..Default::default()
        })?
    };
    let heap: ID3D12DescriptorHeap = unsafe {
        device.CreateDescriptorHeap(&D3D12_DESCRIPTOR_HEAP_DESC {
            Type: D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV,
            NumDescriptors: PAIRS * 2,
            Flags: D3D12_DESCRIPTOR_HEAP_FLAG_SHADER_VISIBLE,
            NodeMask: 0,
        })?
    };
    let inc = unsafe { device.GetDescriptorHandleIncrementSize(D3D12_DESCRIPTOR_HEAP_TYPE_CBV_SRV_UAV) };
    Ok(State {
        root_sig,
        pso,
        heap,
        inc,
        next_pair: AtomicU32::new(0),
    })
}

fn concrete_format(fmt: DXGI_FORMAT) -> DXGI_FORMAT {
    match fmt {
        DXGI_FORMAT_R16G16B16A16_TYPELESS => DXGI_FORMAT_R16G16B16A16_FLOAT,
        DXGI_FORMAT_R10G10B10A2_TYPELESS => DXGI_FORMAT_R10G10B10A2_UNORM,
        DXGI_FORMAT_R8G8B8A8_TYPELESS => DXGI_FORMAT_R8G8B8A8_UNORM,
        DXGI_FORMAT_B8G8R8A8_TYPELESS => DXGI_FORMAT_B8G8R8A8_UNORM,
        DXGI_FORMAT_R32G32B32A32_TYPELESS => DXGI_FORMAT_R32G32B32A32_FLOAT,
        _ => fmt,
    }
}

/// Validates that `COLOUR` and `OUTPUT` have host copies supporting SRV / UAV.
pub(super) fn validate(up: &Upscale) -> Result<(), &'static str> {
    for i in [COLOUR, OUTPUT] {
        let (resource, state) = up.resources[i];
        if !crate::resource::is_resource(resource) {
            return Err("a texture of the upscaling is no resource of ours");
        }
        let Some(copy) = crate::resource::host_copy(resource) else {
            return Err("a texture of the upscaling has no host copy (a buffer?)");
        };
        let wanted = if i == OUTPUT {
            super::plan::output_state(state)
        } else {
            super::plan::input_state(state)
        };
        if crate::host::legal_state(&copy.texture, wanted) != wanted {
            return Err(if i == OUTPUT {
                "the output cannot be written by a shader (no unordered access)"
            } else {
                "an input cannot be read by a shader"
            });
        }
    }
    Ok(())
}

/// Records the single-pass compute upscale into `host`. Returns `true` when
/// executed (so the caller resets cached root/PSO/heap state).
pub(super) fn record(host: &crate::host::HostList, up: &Upscale) -> bool {
    let Some(gpu) = crate::host::host() else { return false };
    let Some(st) = state(&gpu.device) else { return false };

    let wanted_src = D3D12_RESOURCE_STATE_NON_PIXEL_SHADER_RESOURCE.0 as u32;
    let wanted_dst = D3D12_RESOURCE_STATE_UNORDERED_ACCESS.0 as u32;

    let Some((src_tex, legal_src)) = crate::external::host_texture(host, up.resources[COLOUR].0, wanted_src, true) else {
        return false;
    };
    if legal_src != wanted_src {
        return false;
    }
    let Some((dst_tex, legal_dst)) = crate::external::host_texture(host, up.resources[OUTPUT].0, wanted_dst, false) else {
        return false;
    };
    if legal_dst != wanted_dst {
        return false;
    }

    // SAFETY: live textures held by `host` until `reset()`.
    let (src_desc, dst_desc) = unsafe { (src_tex.GetDesc(), dst_tex.GetDesc()) };
    let srv_fmt = concrete_format(src_desc.Format);
    let dst_fmt = concrete_format(dst_desc.Format);

    let pair = st.next_pair.fetch_add(1, Relaxed) % PAIRS;
    let base_idx = pair * 2;
    let inc = st.inc as usize;

    // SAFETY: `st.heap` stays alive for the lifetime of the process and has `PAIRS * 2` slots.
    let (cpu_start, gpu_start) = unsafe {
        (
            st.heap.GetCPUDescriptorHandleForHeapStart(),
            st.heap.GetGPUDescriptorHandleForHeapStart(),
        )
    };
    let srv_cpu = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: cpu_start.ptr + (base_idx as usize) * inc };
    let uav_cpu = D3D12_CPU_DESCRIPTOR_HANDLE { ptr: srv_cpu.ptr + inc };
    let srv_gpu = D3D12_GPU_DESCRIPTOR_HANDLE { ptr: gpu_start.ptr + u64::from(base_idx) * u64::from(st.inc) };
    let uav_gpu = D3D12_GPU_DESCRIPTOR_HANDLE { ptr: srv_gpu.ptr + u64::from(st.inc) };

    let srv_desc = D3D12_SHADER_RESOURCE_VIEW_DESC {
        Format: srv_fmt,
        ViewDimension: D3D12_SRV_DIMENSION_TEXTURE2D,
        Shader4ComponentMapping: D3D12_DEFAULT_SHADER_4_COMPONENT_MAPPING,
        Anonymous: D3D12_SHADER_RESOURCE_VIEW_DESC_0 {
            Texture2D: D3D12_TEX2D_SRV {
                MostDetailedMip: 0,
                MipLevels: 1,
                PlaneSlice: 0,
                ResourceMinLODClamp: 0.0,
            },
        },
    };
    let uav_desc = D3D12_UNORDERED_ACCESS_VIEW_DESC {
        Format: dst_fmt,
        ViewDimension: D3D12_UAV_DIMENSION_TEXTURE2D,
        Anonymous: D3D12_UNORDERED_ACCESS_VIEW_DESC_0 {
            Texture2D: D3D12_TEX2D_UAV { MipSlice: 0, PlaneSlice: 0 },
        },
    };

    let render = up.camera.render;
    let output = up.camera.output;
    let params: [u32; 6] = [
        render[0],
        render[1],
        output[0],
        output[1],
        sharpness().to_bits(),
        0,
    ];

    host.flush_barriers();
    #[cfg(feature = "diagnostics")]
    host.note_op(|| "dispatch [layer native_upscale]".into());
    // SAFETY: open command list, valid descriptors and live textures retained by `host`.
    unsafe {
        gpu.device.CreateShaderResourceView(&src_tex, Some(&srv_desc), srv_cpu);
        gpu.device.CreateUnorderedAccessView(&dst_tex, None, Some(&uav_desc), uav_cpu);
        host.list.SetDescriptorHeaps(&[Some(st.heap.clone())]);
        host.list.SetComputeRootSignature(&st.root_sig);
        host.list.SetPipelineState(&st.pso);
        host.list.SetComputeRoot32BitConstants(0, 6, params.as_ptr().cast(), 0);
        host.list.SetComputeRootDescriptorTable(1, srv_gpu);
        host.list.SetComputeRootDescriptorTable(2, uav_gpu);
        host.list.Dispatch(output[0].div_ceil(8), output[1].div_ceil(8), 1);
    }

    let uav = D3D12_RESOURCE_BARRIER {
        Type: D3D12_RESOURCE_BARRIER_TYPE_UAV,
        Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
        Anonymous: D3D12_RESOURCE_BARRIER_0 {
            UAV: std::mem::ManuallyDrop::new(D3D12_RESOURCE_UAV_BARRIER {
                // SAFETY: borrowed reference; `external::host_texture` retains `dst_tex` until reset.
                pResource: unsafe { std::mem::transmute_copy(&dst_tex) },
            }),
        },
    };
    host.push_barriers(&[uav]);
    crate::external::output_written(up.resources[OUTPUT].0);

    if !LOGGED.swap(true, Relaxed) {
        tracing::info!(
            ?render,
            ?output,
            src_fmt = src_desc.Format.0,
            dst_fmt = dst_desc.Format.0,
            sharpness = sharpness(),
            "native 1-pass upscale replaced FFX_FSR4 NewBE fallback"
        );
    }
    true
}
