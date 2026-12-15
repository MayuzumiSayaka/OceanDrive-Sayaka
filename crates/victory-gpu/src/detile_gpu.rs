//! GPU compute detiling for streamed non-XOR block-compressed textures (`VICTORY_GPU_DETILE`).

use std::sync::{OnceLock, atomic::{AtomicBool, Ordering::Relaxed}};

use victory_formats::texture::{GpuDetileParams, Layout};
use windows::Win32::Graphics::Direct3D12::*;
use windows::core::{Interface, s};

/// Minimum total BC blocks across a subresource batch before offloading to GPU compute.
const MIN_GPU_BLOCKS: u64 = 256;

const DETILE_CS_HLSL: &str = r#"
cbuffer Params : register(b0) {
    uint4 p_dims;   // x: width, y: height, z: pitch_blocks, w: block_log2
    uint4 p_tile;   // x: bw_mask, y: bw_shift, z: bh_mask, w: bh_shift
    uint4 p_tail;   // x: tail_x, y: tail_y, z: element_bytes, w: src_base
    uint4 p_dst;    // x: dst_row_pitch, y: 0, z: 0, w: 0
    uint4 p_x0;
    uint4 p_x1;
    uint4 p_y0;
    uint4 p_y1;
};

ByteAddressBuffer tiled_src : register(t0);
RWByteAddressBuffer linear_dst : register(u0);

[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= p_dims.x || dtid.y >= p_dims.y) return;
    uint xs = dtid.x + p_tail.x;
    uint ys = dtid.y + p_tail.y;
    uint lx = xs & p_tile.x;
    uint ly = ys & p_tile.z;
    uint macro_idx = (ys >> p_tile.w) * p_dims.z + (xs >> p_tile.y);
    uint in_blk = 0;
    if (lx & 1u)   in_blk |= p_x0.x;
    if (lx & 2u)   in_blk |= p_x0.y;
    if (lx & 4u)   in_blk |= p_x0.z;
    if (lx & 8u)   in_blk |= p_x0.w;
    if (lx & 16u)  in_blk |= p_x1.x;
    if (lx & 32u)  in_blk |= p_x1.y;
    if (lx & 64u)  in_blk |= p_x1.z;
    if (lx & 128u) in_blk |= p_x1.w;
    if (ly & 1u)   in_blk |= p_y0.x;
    if (ly & 2u)   in_blk |= p_y0.y;
    if (ly & 4u)   in_blk |= p_y0.z;
    if (ly & 8u)   in_blk |= p_y0.w;
    if (ly & 16u)  in_blk |= p_y1.x;
    if (ly & 32u)  in_blk |= p_y1.y;
    if (ly & 64u)  in_blk |= p_y1.z;
    if (ly & 128u) in_blk |= p_y1.w;
    uint src_off = p_tail.w + (macro_idx << p_dims.w) + in_blk;
    uint dst_off = dtid.y * p_dst.x + dtid.x * p_tail.z;
    if (p_tail.z == 16u) {
        linear_dst.Store4(dst_off, tiled_src.Load4(src_off));
    } else {
        linear_dst.Store2(dst_off, tiled_src.Load2(src_off));
    }
}
"#;

pub(crate) fn parse_opt_out(raw: Option<&str>) -> bool {
    !matches!(
        raw.map(str::trim).map(str::to_ascii_lowercase).as_deref(),
        Some("0" | "false" | "off" | "no")
    )
}

pub(crate) fn enabled() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| {
        let on = parse_opt_out(std::env::var("VICTORY_GPU_DETILE").ok().as_deref());
        tracing::info!(enabled = on, "gpu detile: VICTORY_GPU_DETILE");
        on
    })
}

static DISABLED: AtomicBool = AtomicBool::new(false);

struct Pass {
    root: ID3D12RootSignature,
    pso: ID3D12PipelineState,
}

impl Pass {
    fn new(device: &ID3D12Device) -> windows::core::Result<Self> {
        let root_desc = |kind, shader_register| D3D12_ROOT_PARAMETER {
            ParameterType: kind,
            Anonymous: D3D12_ROOT_PARAMETER_0 {
                Descriptor: D3D12_ROOT_DESCRIPTOR { ShaderRegister: shader_register, RegisterSpace: 0 },
            },
            ShaderVisibility: D3D12_SHADER_VISIBILITY_ALL,
        };
        let params = [
            crate::host::root_param_constants(0, 32),
            root_desc(D3D12_ROOT_PARAMETER_TYPE_SRV, 0),
            root_desc(D3D12_ROOT_PARAMETER_TYPE_UAV, 0),
        ];
        let desc = D3D12_ROOT_SIGNATURE_DESC {
            NumParameters: params.len() as u32,
            pParameters: params.as_ptr(),
            NumStaticSamplers: 0,
            pStaticSamplers: std::ptr::null(),
            Flags: D3D12_ROOT_SIGNATURE_FLAG_NONE,
        };
        let code = crate::host::compile(DETILE_CS_HLSL, s!("main"), s!("cs_5_1"))?;
        // SAFETY: root signature and compute shader descriptors point to live arrays through the call.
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
            Ok(Self { root, pso })
        }
    }
}

fn pass(device: &ID3D12Device) -> Option<&'static Pass> {
    static PASS: OnceLock<Option<Pass>> = OnceLock::new();
    if DISABLED.load(Relaxed) {
        return None;
    }
    PASS.get_or_init(|| {
        Pass::new(device)
            .map_err(|e| {
                DISABLED.store(true, Relaxed);
                tracing::warn!(error = %e, "gpu detile: compute pipeline init failed, falling back to CPU");
            })
            .ok()
    })
    .as_ref()
}

pub(crate) fn available() -> bool {
    if !enabled() || DISABLED.load(Relaxed) {
        return false;
    }
    crate::host::host().is_some_and(|h| pass(&h.device).is_some())
}

/// Planned GPU detile work for one upload item.
pub(crate) struct PlanPart {
    pub(crate) subresource: u32,
    pub(crate) footprint: D3D12_PLACED_SUBRESOURCE_FOOTPRINT,
    pub(crate) params: GpuDetileParams,
    pub(crate) src_rel_offset: u64,
}

pub(crate) struct Plan {
    pub(crate) span_start: u64,
    pub(crate) span_len: u64,
    pub(crate) linear_total: u64,
    pub(crate) parts: Vec<PlanPart>,
}

/// Returns a GPU detile plan if `enabled()`, every subresource is non-XOR BC
/// and fits `[span_start, span_start + span_len)`, and total blocks >= `MIN_GPU_BLOCKS`.
pub(crate) fn plan_parts(
    layout: &Layout,
    parts: &[crate::texture::Part],
    subresources: &[u32],
    span_start: u64,
    span_len: u64,
    linear_total: u64,
) -> Option<Plan> {
    if !enabled() || parts.is_empty() || parts.len() != subresources.len() {
        return None;
    }
    let span_start_aligned = span_start & !3;
    let span_end = span_start.checked_add(span_len)?;
    let adjusted_len = span_end.checked_sub(span_start_aligned)?.next_multiple_of(4);
    let mut blocks = 0u64;
    let mut out = Vec::with_capacity(parts.len());
    for (p, &subresource) in parts.iter().zip(subresources) {
        if p.footprint.Footprint.Depth != 1 || p.rows == 0 {
            return None;
        }
        let params = layout.gpu_detile_params(p.mip, p.slice)?;
        if !params.bw.is_power_of_two() || !params.bh.is_power_of_two() || !params.pitch.is_multiple_of(params.bw) {
            return None;
        }
        let src_rel_offset = params.slice_base.checked_sub(span_start_aligned)?;
        blocks += u64::from(params.width) * u64::from(params.height);
        out.push(PlanPart { subresource, footprint: p.footprint, params, src_rel_offset });
    }
    if blocks < MIN_GPU_BLOCKS {
        return None;
    }
    Some(Plan { span_start: span_start_aligned, span_len: adjusted_len, linear_total, parts: out })
}

#[repr(C)]
#[derive(Clone, Copy)]
struct ShaderConstants {
    dims: [u32; 4],
    tile: [u32; 4],
    tail: [u32; 4],
    dst: [u32; 4],
    x0: [u32; 4],
    x1: [u32; 4],
    y0: [u32; 4],
    y1: [u32; 4],
}

fn build_constants(p: &GpuDetileParams, src_base: u32, dst_row_pitch: u32) -> ShaderConstants {
    ShaderConstants {
        dims: [p.width, p.height, p.pitch / p.bw, p.block_log2],
        tile: [p.bw - 1, p.bw.trailing_zeros(), p.bh - 1, p.bh.trailing_zeros()],
        tail: [p.tail_x, p.tail_y, p.element_bytes, src_base],
        dst: [dst_row_pitch, 0, 0, 0],
        x0: [p.x_masks[0], p.x_masks[1], p.x_masks[2], p.x_masks[3]],
        x1: [p.x_masks[4], p.x_masks[5], p.x_masks[6], p.x_masks[7]],
        y0: [p.y_masks[0], p.y_masks[1], p.y_masks[2], p.y_masks[3]],
        y1: [p.y_masks[4], p.y_masks[5], p.y_masks[6], p.y_masks[7]],
    }
}

/// One queued GPU detile job: tiled bytes are at `(src_buffer, src_offset)` and
/// detiled output for each part goes at `dst_base + part.footprint.Offset` in `uav`.
pub(crate) struct Job<'a> {
    pub(crate) src_buffer: &'a ID3D12Resource,
    pub(crate) src_offset: u64,
    pub(crate) plan: &'a Plan,
    pub(crate) dst_base: u64,
}

/// Allocates a single transient `DEFAULT` UAV scratch buffer for `jobs`, dispatches
/// the compute detiler for every part, transitions the scratch buffer to `COPY_SOURCE`,
/// and returns `(scratch_buffer, jobs_count)` so callers can `CopyTextureRegion`
/// from `(scratch_buffer, job.dst_base + part.footprint.Offset)`.
/// The caller must `host::retire(scratch_buffer)` after recording copies.
pub(crate) fn dispatch_batch(
    host: &crate::host::Host,
    list: &ID3D12GraphicsCommandList,
    jobs: &[Job<'_>],
    total_linear_bytes: u64,
) -> Option<ID3D12Resource> {
    if jobs.is_empty() || total_linear_bytes == 0 {
        return None;
    }
    let pass = pass(&host.device)?;
    let scratch = host.uav_buffer(crate::hostmem::Pool::Upload, total_linear_bytes.max(512))?;
    crate::host::name(&scratch, || "gpu detile linear scratch".into());
    // SAFETY: `scratch` and all `src_buffer`s stay live through list retirement; offsets are 4+ byte aligned.
    unsafe {
        let scratch_va = scratch.GetGPUVirtualAddress();
        list.SetComputeRootSignature(&pass.root);
        list.SetPipelineState(&pass.pso);
        for job in jobs {
            let src_va = job.src_buffer.GetGPUVirtualAddress().wrapping_add(job.src_offset);
            for part in &job.plan.parts {
                let aligned_rel = part.src_rel_offset & !3;
                let src_base = (part.src_rel_offset & 3) as u32;
                let constants = build_constants(&part.params, src_base, part.footprint.Footprint.RowPitch);
                list.SetComputeRoot32BitConstants(0, 32, (&raw const constants).cast(), 0);
                list.SetComputeRootShaderResourceView(1, src_va.wrapping_add(aligned_rel));
                list.SetComputeRootUnorderedAccessView(
                    2,
                    scratch_va.wrapping_add(job.dst_base).wrapping_add(part.footprint.Offset),
                );
                let gx = part.params.width.div_ceil(8);
                let gy = part.params.height.div_ceil(8);
                list.Dispatch(gx, gy, 1);
            }
        }
        let barrier = D3D12_RESOURCE_BARRIER {
            Type: D3D12_RESOURCE_BARRIER_TYPE_TRANSITION,
            Flags: D3D12_RESOURCE_BARRIER_FLAG_NONE,
            Anonymous: D3D12_RESOURCE_BARRIER_0 {
                Transition: std::mem::ManuallyDrop::new(D3D12_RESOURCE_TRANSITION_BARRIER {
                    pResource: std::mem::transmute_copy(&scratch.as_raw()),
                    Subresource: D3D12_RESOURCE_BARRIER_ALL_SUBRESOURCES,
                    StateBefore: D3D12_RESOURCE_STATE_UNORDERED_ACCESS,
                    StateAfter: D3D12_RESOURCE_STATE_COPY_SOURCE,
                }),
            },
        };
        list.ResourceBarrier(&[barrier]);
    }
    Some(scratch)
}

#[cfg(test)]
mod tests {
    use victory_formats::texture::{Desc, Dimension, Layout, Swizzle};

    use super::*;

    /// Exact Rust reference model of `DETILE_CS_HLSL` for bit-exact parity testing against `Layout::detile`.
    fn emulate_shader(
        params: &GpuDetileParams,
        tiled: &[u8],
        src_rel_offset: u64,
        linear: &mut [u8],
        dst_row_pitch: usize,
    ) {
        let c = build_constants(params, (src_rel_offset & 3) as u32, dst_row_pitch as u32);
        let tiled_base = (src_rel_offset & !3) as usize;
        let pitch_blocks = c.dims[2];
        let block_log2 = c.dims[3];
        let bw_mask = c.tile[0];
        let bw_shift = c.tile[1];
        let bh_mask = c.tile[2];
        let bh_shift = c.tile[3];
        let tail_x = c.tail[0];
        let tail_y = c.tail[1];
        let elem = c.tail[2] as usize;
        let src_base = c.tail[3];
        for y in 0..c.dims[1] {
            for x in 0..c.dims[0] {
                let xs = x + tail_x;
                let ys = y + tail_y;
                let lx = xs & bw_mask;
                let ly = ys & bh_mask;
                let macro_idx = (ys >> bh_shift) * pitch_blocks + (xs >> bw_shift);
                let mut in_blk = 0u32;
                for b in 0..8u32 {
                    if (lx & (1u32 << b)) != 0 {
                        in_blk |= params.x_masks[b as usize];
                    }
                    if (ly & (1u32 << b)) != 0 {
                        in_blk |= params.y_masks[b as usize];
                    }
                }
                let src_off = tiled_base + (src_base + (macro_idx << block_log2) + in_blk) as usize;
                let dst_off = y as usize * c.dst[0] as usize + x as usize * elem;
                linear[dst_off..dst_off + elem].copy_from_slice(&tiled[src_off..src_off + elem]);
            }
        }
    }

    #[test]
    fn detile_compute_shader_compiles_with_fxc() {
        let bytecode = crate::host::compile(DETILE_CS_HLSL, s!("main"), s!("cs_5_1"))
            .expect("DETILE_CS_HLSL should compile cleanly with fxc cs_5_1");
        assert!(!bytecode.is_empty());
    }

    #[test]
    fn parse_opt_out_defaults_on_and_disables_on_zero() {
        assert!(parse_opt_out(None));
        assert!(parse_opt_out(Some("")));
        assert!(parse_opt_out(Some("1")));
        assert!(parse_opt_out(Some("true")));
        assert!(!parse_opt_out(Some("0")));
        assert!(!parse_opt_out(Some("false")));
        assert!(!parse_opt_out(Some("off")));
        assert!(!parse_opt_out(Some("no")));
    }

    #[test]
    fn gpu_detile_params_matches_cpu_detile_across_bc_modes_and_mips() {
        let cases = [
            (Swizzle::SW_256B_S, 8u32, 128u32, 128u32, 1u32, 4u32),
            (Swizzle::SW_4KB_S, 8u32, 200u32, 144u32, 1u32, 6u32),
            (Swizzle::SW_4KB_D, 16u32, 192u32, 160u32, 2u32, 5u32),
            (Swizzle::SW_64KB_S, 8u32, 256u32, 256u32, 1u32, 8u32),
            (Swizzle::SW_64KB_D, 16u32, 300u32, 220u32, 3u32, 7u32),
        ];
        for (swizzle, elem_bytes, w_blk, h_blk, slices, mips) in cases {
            let desc = Desc {
                dimension: Dimension::Tex2d,
                width: w_blk,
                height: h_blk,
                depth: slices,
                mips,
                element_bytes: elem_bytes,
                block: 4,
                samples: 1,
                swizzle,
            };
            let layout = Layout::new(&desc).expect("valid BC layout");
            let mut tiled = vec![0u8; layout.size as usize];
            for (i, byte) in tiled.iter_mut().enumerate() {
                *byte = ((i as u64).wrapping_mul(1315423911).wrapping_add(i as u64 >> 3) & 0xff) as u8;
            }
            for mip in 0..mips {
                for slice in 0..slices {
                    let params = layout.gpu_detile_params(mip, slice).expect("gpu params");
                    let row_pitch = ((params.width * elem_bytes) as usize).next_multiple_of(256);
                    let len = row_pitch * params.height as usize;
                    let mut cpu = vec![0xAAu8; len];
                    let mut gpu = vec![0xAAu8; len];
                    layout.detile(&tiled, mip, slice, &mut cpu, row_pitch, len).expect("cpu detile");
                    emulate_shader(&params, &tiled, params.slice_base, &mut gpu, row_pitch);
                    assert_eq!(
                        gpu, cpu,
                        "mismatch for swizzle={:?}, elem={}, mip={}, slice={}",
                        swizzle, elem_bytes, mip, slice
                    );
                }
            }
        }
    }
}
