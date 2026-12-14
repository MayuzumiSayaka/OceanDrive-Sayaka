// 55679a0547649d0b, compute: Nanite instance culling (frustum/cone/HZB/VSM/cascade + LOD fade + node/indirect emit).
// [numthreads(64, 1, 1)], Wave32 native SM 6.6 replacement.
//
// Eliminates:
// - Wave64->32 LDS counter, atomicrmw, and 128-dword wave-exchange barriers (uses SV_GroupIndex + Wave32 intrinsics).
// - All 16 duplicated emit blocks across Pass 1 (mode 0..3) and Pass 2 (impostor + next LOD), plus multi/single-view clones.
// - Redundant t252/t253/t255 heap/shift/stride lookups, packed GetDimensions descriptor repack/unpack, and 4096-iteration loop counters.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (12 dwords: ud[1].x = table A, ud[1].y = table B, ud[1].z = thread base, ud[2].y = group base)
// - t252, t253, t255 space1: descriptor table lists, view buffer byte shifts, view buffer byte strides

cbuffer UserData : register(b0, space0) { uint4 ud[3]; };

ByteAddressBuffer table_lists  : register(t252, space1);
ByteAddressBuffer view_shifts  : register(t253, space1);
ByteAddressBuffer view_strides : register(t255, space1);

static const uint HEAP_VIEW_SLOT = 606783u;
static const uint NULL_SLOT      = 999999u;
static const uint SHIFT_MASK     = 2097151u;
static const uint MAX_BYTE       = 2147483584u;
static const float EPS_DIV       = 3.0517578125e-5f;
static const float RAD_TO_DEG    = 57.2957763671875f;

groupshared uint gs_min_mip;
groupshared uint gs_flags_or;
groupshared uint gs_any_valid;

struct ViewInfo
{
    uint entry;
    uint base;
    bool is_cbv;
};

uint table_entry(uint table_base, uint off)
{
    return table_lists.Load(min(((table_base + off) >> 5u) << 2u, MAX_BYTE));
}

ViewInfo resolve_view(uint e)
{
    ViewInfo v;
    v.entry = e;
    v.is_cbv = (e >> 31u) != 0u;
    v.base = v.is_cbv ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
    return v;
}

ByteAddressBuffer view_srv(ViewInfo v)
{
    return ResourceDescriptorHeap[min(v.is_cbv ? HEAP_VIEW_SLOT : v.entry, NULL_SLOT)];
}

RWByteAddressBuffer rw_uav(uint e)
{
    return ResourceDescriptorHeap[min(e, NULL_SLOT)];
}

uint raw_addr(uint base, uint off)
{
    uint at = off + base;
    return min(at < base ? off : at, MAX_BYTE);
}

uint vload1(ByteAddressBuffer buf, uint base, uint off)  { return buf.Load(raw_addr(base, off)); }
uint2 vload2(ByteAddressBuffer buf, uint base, uint off) { return buf.Load2(raw_addr(base, off)); }
uint3 vload3(ByteAddressBuffer buf, uint base, uint off) { return buf.Load3(raw_addr(base, off)); }
uint4 vload4(ByteAddressBuffer buf, uint base, uint off) { return buf.Load4(raw_addr(base, off)); }

bool hzb_test_rect(uint tex_slot, float2 uv_a, float2 uv_b, float test_depth)
{
    Texture2D<float4> hzb = ResourceDescriptorHeap[min(tex_slot, NULL_SLOT)];
    uint w0, h0, mips;
    hzb.GetDimensions(0, w0, h0, mips);
    float2 uv0 = min(uv_a, uv_b);
    float2 uv1 = max(uv_a, uv_b);
    float2 size_uv = uv1 - uv0;
    uint mip = min((uint)ceil(log2(max(size_uv.x * (float)w0, size_uv.y * (float)h0))), mips - 1u);

    uint mw, mh, mm;
    hzb.GetDimensions(mip, mw, mh, mm);
    float2 fmax_dim = float2((float)(mw - 1u), (float)(mh - 1u));
    uint2 cmin = uint2(clamp(uv0 * float2((float)mw, (float)mh), float2(0.0f, 0.0f), fmax_dim));
    uint2 cmax = uint2(clamp(uv1 * float2((float)mw, (float)mh), float2(0.0f, 0.0f), fmax_dim));

    float d0 = hzb.Load(int3(cmin.x, cmin.y, mip)).x;
    float d1 = hzb.Load(int3(cmax.x, cmin.y, mip)).x;
    float d2 = hzb.Load(int3(cmin.x, cmax.y, mip)).x;
    float d3 = hzb.Load(int3(cmax.x, cmax.y, mip)).x;
    return test_depth >= min(min(d0, d1), min(d2, d3));
}

float cone_falloff(float3 p, float3 origin, float3 axis, float max_dist, float min_val, float span, float inv_scale)
{
    float3 d = p - origin;
    float proj = dot(axis, d);
    float3 perp = d - proj * axis;
    float perp_len = length(perp);
    float t = saturate(max(0.0f, proj - max_dist) * inv_scale);
    float sm = t * t * (3.0f - 2.0f * t);
    float rad = sm * span + min_val;
    float s = saturate(rad * perp_len);
    return 1.0f - (s * s) * (3.0f - 2.0f * s);
}

bool frustum_cull_aabb(
    ByteAddressBuffer cbv75,
    uint base75,
    uint planes_off,
    uint plane_count,
    float w_scale,
    float3 bmin,
    float3 bmax)
{
    for (uint i = 0u; i < plane_count; ++i)
    {
        float4 p = asfloat(vload4(cbv75, base75, planes_off + (i << 4u)));
        float3 ps = p.xyz * w_scale;
        float3 corner = float3(
            ps.x < 0.0f ? bmin.x : bmax.x,
            ps.y < 0.0f ? bmin.y : bmax.y,
            ps.z < 0.0f ? bmin.z : bmax.z);
        if (dot(ps, corner) + p.w * w_scale < 0.0f)
            return false;
    }
    return true;
}

bool extra_planes_cull_aabb(
    ByteAddressBuffer cbv75,
    uint base75,
    uint base_off,
    uint plane_count,
    float3 bmin,
    float3 bmax)
{
    for (uint i = 0u; i < plane_count; ++i)
    {
        uint set_idx = i / 6u;
        uint p_idx = i - set_idx * 6u;
        float4 p = asfloat(vload4(cbv75, base75, base_off + set_idx * 120u + (p_idx << 4u)));
        float3 corner = float3(
            p.x > -0.0f ? bmin.x : bmax.x,
            p.y > -0.0f ? bmin.y : bmax.y,
            p.z > -0.0f ? bmin.z : bmax.z);
        if (-(p.x * corner.x) - (p.y * corner.y) - (p.z * corner.z) - p.w < 0.0f)
            return false;
    }
    return true;
}

bool extra_planes_cull_sphere(
    ByteAddressBuffer cbv75,
    uint base75,
    uint base_off,
    uint plane_count,
    float3 center_w,
    float neg_radius)
{
    for (uint i = 0u; i < plane_count; ++i)
    {
        float4 p = asfloat(vload4(cbv75, base75, base_off + (i << 4u)));
        if (dot(p.xyz, center_w) + p.w < neg_radius)
            return false;
    }
    return true;
}

struct SphereRect
{
    bool valid_proj;
    float2 uv_max;
    float2 uv_duv;
    float near_z;
    float c_clip_w;
    float r_ndc_y;
};

SphereRect project_view_sphere(
    float3 cv,
    float r,
    float4 pc0,
    float4 pc1,
    float4 pc2,
    float4 pc3,
    bool is_ortho,
    bool flip_y)
{
    SphereRect o;
    o.uv_max = 0.0f;
    o.uv_duv = 0.0f;
    o.near_z = 0.0f;
    o.c_clip_w = 1.0f;
    o.r_ndc_y = 0.0f;
    o.valid_proj = (length(cv) >= r);
    if (!o.valid_proj)
        return o;

    float4 cc = pc0 * cv.x + pc1 * cv.y + pc2 * cv.z + pc3;
    float inv_cw = 1.0f / cc.w;
    o.c_clip_w = cc.w;
    float2 ndc = cc.xy * inv_cw;

    if (!is_ortho)
    {
        float rsq = rsqrt(dot(cv, cv));
        float3 nv = cv - (r * rsq) * cv;
        float4 nc = pc0 * nv.x + pc1 * nv.y + pc2 * nv.z + pc3;
        o.near_z = nc.z;

        float inv_p11 = 1.0f / pc1.y;
        float aspect = pc0.x * inv_p11;
        float rny = r / (cv.z * (-inv_p11));
        float rnx = rny * aspect;
        o.uv_max = float2(mad(0.5f, ndc.x, mad(-0.5f * aspect, rny, 0.5f)), mad(-0.5f, ndc.y, mad(-0.5f, rny, 0.5f)));
        o.uv_duv = float2(rnx, rny);
        o.r_ndc_y = rny;
    }
    else
    {
        float p32s = flip_y ? pc3.z : -pc3.z;
        float p22s = flip_y ? pc2.z : (-1.0f - pc2.z);
        o.near_z = (cv.z + r) * p22s + cv.y * pc1.z + cv.x * pc0.z + p32s;
        float rx = pc0.x * r + pc0.w;
        float ry = pc1.y * r + pc1.w;
        o.uv_max = float2(mad(0.5f, ndc.x, mad(-0.5f, rx, 0.5f)), mad(-0.5f, ndc.y, mad(-0.5f, ry, 0.5f)));
        o.uv_duv = float2(rx, ry);
        o.r_ndc_y = ry;
    }
    return o;
}

uint pack_inst_word(float fade_a, float fade_b, uint local_idx)
{
    uint a = fade_a >= 0.0f ? (((uint)(255.0f * fade_a)) << 16u) & 0x00ff0000u : 0x00ff0000u;
    uint b = ((uint)(255.0f * fade_b)) << 24u;
    return b | a | (local_idx & 0xffffu);
}

void emit_draw_pass(
    ByteAddressBuffer cbv75,
    uint base75,
    uint sentinel,
    uint2 local_range,
    bool single_view,
    uint4 sub_mask,
    uint batch_count,
    uint packed_inst_word,
    uint uav0_stats_base,
    uint uav0_indirect_base,
    uint inst_packed_w,
    uint inst_shift_w,
    uint inst_hier_base,
    uint max_local_views,
    uint base_view_idx,
    uint sub_view_stride,
    uint uav2_view_bias,
    uint local_idx,
    ViewInfo uav0_v,
    ViewInfo uav1_v,
    ViewInfo uav2_v,
    ViewInfo uav3_v)
{
    if (sentinel == 0xffffffffu || local_range.y <= local_range.x)
        return;

    RWByteAddressBuffer uav0 = rw_uav(uav0_v.entry);
    RWByteAddressBuffer uav1 = rw_uav(uav1_v.entry);
    RWByteAddressBuffer uav2 = rw_uav(uav2_v.entry);
    RWByteAddressBuffer uav3 = rw_uav(uav3_v.entry);

    uint inst_w1_hi = (inst_packed_w & 0x7fffffffu) | ((inst_packed_w >> 10u) & 0x00200000u);
    uint inst_w3_id = ((int)inst_packed_w >= 0) ? (((local_idx << 6u) + inst_shift_w) >> 4u) : local_idx;

    uint outer_limit = single_view ? 1u : 4u;
    for (uint sub = 0u; sub < outer_limit; ++sub)
    {
        if (!single_view && sub_mask[sub] == 0u)
            continue;

        uint sub_off = sub * sub_view_stride;
        uint old_slot = 0u;

        for (uint k = local_range.x; k < local_range.y; ++k)
        {
            uint abs_view = sub_off + k + base_view_idx;
            uint slot_ret = 1u;
            uav0.InterlockedAdd(raw_addr(uav0_v.base, (uav0_stats_base + 4u) + abs_view * 20u), 1u, slot_ret);
            if (k == local_range.x)
                old_slot = slot_ret;

            if (k < max_local_views)
            {
                uint3 h = vload3(cbv75, base75, inst_hier_base + k * 12u);
                uint count = h.y & 0x00ffffffu;
                uint shift24 = h.y >> 24u;
                uint view_with_bias = abs_view + uav2_view_bias;

                if (h.x == 0u)
                {
                    uav0.InterlockedAdd(raw_addr(uav0_v.base, uav0_indirect_base + abs_view * 16u), count);
                }
                else
                {
                    uint wave_total = WaveActiveSum(count);
                    uint wave_base = 0u;
                    if (WaveIsFirstLane())
                        uav1.InterlockedAdd(raw_addr(uav1_v.base, 0u), wave_total, wave_base);
                    wave_base = WaveReadLaneFirst(wave_base);
                    uint lane_off = wave_base + WavePrefixSum(count);

                    uav2.InterlockedAdd(raw_addr(uav2_v.base, view_with_bias * 4u), h.z);

                    if (count != 0u)
                    {
                        uint w0 = (h.z & 0x80000000u) | h.x | (shift24 << 21u);
                        uint w1 = inst_w1_hi | (view_with_bias << 22u);
                        uint w2 = ((view_with_bias << 14u) & 0xff000000u) | inst_w3_id;
                        uint w3_hi = old_slot << 16u;
                        for (uint n = 0u; n < count; ++n)
                        {
                            uint byte_off = (lane_off + n) * 16u;
                            uav3.Store4(raw_addr(uav3_v.base, byte_off), uint4(w0, w1, w2, (n << 6u) | w3_hi));
                        }
                    }
                }
            }

            if (k == local_range.x)
            {
                uint inst_slot = sub * batch_count + old_slot;
                uav0.Store(raw_addr(uav0_v.base, sentinel + inst_slot * 4u), packed_inst_word);
            }
        }
    }
}

[numthreads(64, 1, 1)]
void main(uint3 gid : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint table_a = ud[1].x;
    uint table_b = ud[1].y;
    uint gid_x = gid.x + ud[2].y;
    uint flat_id = ud[1].z + (gid_x << 6u) + tid;

    if (tid == 0u)
    {
        gs_min_mip = 0x0f00u;
        gs_flags_or = 0u;
        gs_any_valid = 0u;
    }
    GroupMemoryBarrierWithGroupSync();

    ViewInfo batch_v = resolve_view(table_entry(table_b, 0u));
    uint batch_off = vload1(view_srv(batch_v), batch_v.base, gid_x << 2u);

    ViewInfo v75 = resolve_view(table_entry(table_a, 2752u));
    ByteAddressBuffer cbv75 = view_srv(v75);
    uint base75 = v75.base;

    uint2 start_count = vload2(cbv75, base75, batch_off + 60u);
    uint local_idx = flat_id - start_count.x;
    bool valid = local_idx < start_count.y;

    bool tail_write = false;
    uint prim_id = 0u;
    ViewInfo prim_v = (ViewInfo)0;

    if (WaveActiveAnyTrue(valid))
    {
        if (WaveIsFirstLane())
            gs_any_valid = 1u;

        uint3 offs = vload3(cbv75, base75, batch_off);
        uint view_off = offs.x;
        uint cull_off = offs.y;
        uint pass_off = offs.z;

        uint vis_mask_off = vload1(cbv75, base75, batch_off + 52u);
        uint prim_batch_idx = vload1(cbv75, base75, batch_off + 56u);
        uint inst_slot_packed = vload1(cbv75, base75, batch_off + 40u);
        uint inline_off = vload1(cbv75, base75, batch_off + 44u);

        float4 pass_k = asfloat(vload4(cbv75, base75, pass_off + 8u));
        float4 pass_b0 = asfloat(vload4(cbv75, base75, pass_off + 24u));
        float2 pass_b1 = asfloat(vload2(cbv75, base75, pass_off + 40u));
        float view_280 = asfloat(vload1(cbv75, base75, view_off + 280u));

        ViewInfo inst_batch_v = resolve_view(table_entry(table_a, 2848u));
        uint prim_packed = vload1(view_srv(inst_batch_v), inst_batch_v.base, prim_batch_idx * 48u + 36u);
        prim_id = prim_packed & 0xffffu;

        float4 fade_params = asfloat(vload4(cbv75, base75, pass_off + 88u));
        uint2 view_0 = vload2(cbv75, base75, view_off);
        float w_scale = asfloat(view_0.x);
        uint plane_count = view_0.y;

        uint4 inst_r0 = (uint4)0, inst_r1 = (uint4)0, inst_r2 = (uint4)0, inst_r3 = (uint4)0;
        if (valid)
        {
            if (inst_slot_packed != 0u)
            {
                uint inst_slot = (inst_slot_packed << 5u) >> 5u;
                uint inst_stride = view_strides.Load(min(inst_slot, SHIFT_MASK) << 2u);
                ViewInfo inst_v = resolve_view(inst_slot);
                ByteAddressBuffer inst_buf = view_srv(inst_v);
                uint ioff = local_idx * inst_stride;
                inst_r0 = vload4(inst_buf, inst_v.base, ioff);
                inst_r1 = vload4(inst_buf, inst_v.base, ioff + 16u);
                inst_r2 = vload4(inst_buf, inst_v.base, ioff + 32u);
                inst_r3 = vload4(inst_buf, inst_v.base, ioff + 48u);
            }
            else if (inline_off != 0xffffffffu)
            {
                uint ioff = inline_off + (local_idx << 6u);
                inst_r0 = vload4(cbv75, base75, ioff);
                inst_r1 = vload4(cbv75, base75, ioff + 16u);
                inst_r2 = vload4(cbv75, base75, ioff + 32u);
                inst_r3 = vload4(cbv75, base75, ioff + 48u);
            }
        }

        float min_bound_s = min(asfloat(inst_r3.x), asfloat(inst_r3.z));
        float rcp_bound_s = 1.0f / min_bound_s;
        uint min_scale_f16 = inst_r3.w;

        float4 view_pos_flags = asfloat(vload4(cbv75, base75, view_off + 264u));
        float3 cam_pos = view_pos_flags.xyz;
        uint cull_flags = asuint(view_pos_flags.w);
        float draw_dist_scale = asfloat(vload1(cbv75, base75, view_off + 872u));

        prim_v = resolve_view(table_entry(table_a, 800u));
        ByteAddressBuffer prim_buf = view_srv(prim_v);

        bool no_draw_dist = (cull_flags & 16u) != 0u;
        float prim_draw_dist = no_draw_dist ? -1.0f : asfloat(vload1(prim_buf, prim_v.base, prim_id * 76u + 52u)) * draw_dist_scale;

        float3 inst_origin = asfloat(uint3(inst_r0.w, inst_r1.w, inst_r2.w));
        float draw_fade_out = 1.0f;
        if ((cull_flags & 8u) == 0u)
        {
            float3 dv = cam_pos - inst_origin;
            float dist_c = length(dv);
            float d_fade_s = min(fade_params.x, fade_params.y - EPS_DIV);

            if (prim_draw_dist <= 0.0f)
            {
                bool bit_set = false;
                if (vis_mask_off != 0xffffffffu)
                {
                    uint mword = vload1(cbv75, base75, vis_mask_off + ((local_idx >> 3u) & 0x1ffffffcu));
                    bit_set = (mword & (1u << (local_idx & 31u))) != 0u;
                }
                if (bit_set)
                {
                    float s16 = f16tof32(min_scale_f16);
                    float thr = max(s16 * fade_params.w + fade_params.z, s16 * fade_params.w + EPS_DIV);
                    float u_lo = s16 * fade_params.w;
                    float u_hi = thr;
                    float out_f = 1.0f;
                    if (dist_c > thr)
                    {
                        float d0 = min(fade_params.x, fade_params.y - EPS_DIV);
                        if (dist_c >= d0)
                        {
                            out_f = saturate(1.0f - (dist_c - d0) / (fade_params.y - d0));
                            u_hi = dist_c - d0;
                        }
                        else
                        {
                            u_hi = d0;
                        }
                    }
                    float base_f = (dist_c > thr) ? out_f : u_lo;
                    float top_f = (dist_c > thr) ? u_hi : thr;
                    float t_span = !(dist_c > thr) ? saturate((dist_c - base_f) / (top_f - base_f)) : base_f;
                    draw_fade_out = (dist_c >= min(fade_params.x, fade_params.y - EPS_DIV))
                        ? saturate(1.0f - (dist_c - d_fade_s) / (fade_params.y - d_fade_s))
                        : ((dist_c > thr) ? saturate(1.0f - (dist_c - d_fade_s) / (fade_params.y - d_fade_s)) : t_span);
                }
                else
                {
                    draw_fade_out = (dist_c >= d_fade_s) ? saturate(1.0f - (dist_c - d_fade_s) / (fade_params.y - d_fade_s)) : 1.0f;
                }
            }
            else
            {
                float inv_e = max(1.0f, rcp_bound_s);
                float dist_scaled = dist_c / inv_e;
                float d0 = min(fade_params.x, fade_params.y - EPS_DIV);
                draw_fade_out = saturate(1.0f - (dist_scaled - d0) / (fade_params.y - d0));
            }
        }

        // Local bounds -> world & view space
        float3 bmin_l = float3(pass_b0.x, pass_b0.y, pass_b0.z);
        float3 bmax_l = float3(pass_b0.w, pass_b1.x, pass_b1.y);
        float3 l_cen = 0.5f * (bmax_l + bmin_l);
        float3 l_ext = 0.5f * (bmax_l - bmin_l);

        float3 m0 = asfloat(inst_r0.xyz);
        float3 m1 = asfloat(inst_r1.xyz);
        float3 m2 = asfloat(inst_r2.xyz);

        float3 world_cen = m0 * l_cen.x + m1 * l_cen.y + m2 * l_cen.z + inst_origin;
        float3 world_ext = abs(m0) * l_ext.x + abs(m1) * l_ext.y + abs(m2) * l_ext.z;
        float3 world_bmin = world_cen - world_ext;
        float3 world_bmax = world_cen + world_ext;
        float world_radius = length(world_ext);

        ViewInfo uview = resolve_view(table_entry(table_b, 160u));
        ByteAddressBuffer vbuf = view_srv(uview);
        uint vb = uview.base;

        float3 w2v0 = asfloat(vload4(vbuf, vb, 0u)).xyz;
        float3 w2v1 = asfloat(vload4(vbuf, vb, 16u)).xyz;
        float3 w2v2 = asfloat(vload4(vbuf, vb, 32u)).xyz;
        float3 w2v3 = asfloat(vload4(vbuf, vb, 48u)).xyz;
        float4 view_rect = asfloat(vload4(vbuf, vb, 208u));

        int tile_x = ((int)(asuint(view_rect.w) << 16u)) >> 16;
        int tile_y = ((int)((asuint(view_rect.w) >> 16u) << 16u)) >> 16;
        float tx_tile = trunc(0.03125f * world_cen.x);
        float ty_tile = trunc(0.03125f * world_cen.y);
        float3 rel_tw = float3(
            mad(32.0f, tx_tile - (float)tile_x, mad(-32.0f, tx_tile, world_cen.x - view_rect.x)),
            mad(32.0f, ty_tile - (float)tile_y, mad(-32.0f, ty_tile, world_cen.y - view_rect.y)),
            world_cen.z - view_rect.z);
        float3 center_v = w2v0 * rel_tw.x + w2v1 * rel_tw.y + w2v2 * rel_tw.z + w2v3;

        float4 p_col0 = asfloat(vload4(vbuf, vb, 64u));
        float4 p_col1 = asfloat(vload4(vbuf, vb, 80u));
        float4 p_col2 = asfloat(vload4(vbuf, vb, 96u));
        float4 p_col3 = asfloat(vload4(vbuf, vb, 112u));
        bool flip_y = (cull_flags & 64u) == 0u;
        bool is_ortho = (view_280 == 1.0f);

        float2 uv_max = 0.0f, uv_duv = 0.0f;
        float near_clip_z = 0.0f;
        bool proj_inside = (length(center_v) >= world_radius);

        if (proj_inside)
        {
            if (!is_ortho)
            {
                SphereRect sr = project_view_sphere(center_v, world_radius, p_col0, p_col1, p_col2, p_col3, false, flip_y);
                uv_max = sr.uv_max;
                uv_duv = sr.uv_duv;
                near_clip_z = sr.near_z;
            }
            else if ((cull_flags & 1026u) == 1026u)
            {
                float3 v_dir = asfloat(vload4(vbuf, vb, 160u)).xyz;
                float vz_x = asfloat(vload4(vbuf, vb, 352u).z);
                float vz_y = asfloat(vload4(vbuf, vb, 368u).z);
                float vz_z = asfloat(vload4(vbuf, vb, 384u).z);
                float vz_w = asfloat(vload4(vbuf, vb, 400u).z);
                float3 d_tw = world_cen + v_dir * world_radius;
                near_clip_z = d_tw.x * vz_x + d_tw.y * vz_y + d_tw.z * vz_z + vz_w;
                SphereRect sr = project_view_sphere(center_v, world_radius, p_col0, p_col1, p_col2, p_col3, true, flip_y);
                uv_max = sr.uv_max;
                uv_duv = sr.uv_duv;
            }
            else
            {
                SphereRect sr = project_view_sphere(center_v, world_radius, p_col0, p_col1, p_col2, p_col3, true, flip_y);
                uv_max = sr.uv_max;
                uv_duv = sr.uv_duv;
                near_clip_z = sr.near_z;
            }
        }

        uint2 view_flags2 = vload2(cbv75, base75, view_off + 884u);
        float err_thresh = pass_k.w * rcp_bound_s;
        float min_screen = asfloat(view_flags2.x);
        uint mv_flags = view_flags2.y;

        bool bPrimVis = valid;
        if (valid && (cull_flags & 4u) != 0u)
        {
            float4 cull_sph = asfloat(vload4(cbv75, base75, view_off + 488u));
            if (cull_sph.w <= 0.0f)
            {
                bPrimVis = false;
            }
            else
            {
                float d_sph = length(world_cen - cull_sph.xyz);
                bPrimVis = (d_sph <= cull_sph.w + err_thresh);
                if (bPrimVis && (mv_flags & 32768u) != 0u)
                {
                    float3 box_d = max(0.0f, abs(cull_sph.xyz - world_cen) - world_ext);
                    float max_d2 = dot(box_d, box_d);
                    float cone_val = asfloat(vload1(cbv75, base75, view_off + 284u));
                    bPrimVis = (max_d2 <= cull_sph.w * cull_sph.w);
                    if (cone_val >= 1.0f)
                        bPrimVis = (max_d2 < (cull_sph.w * err_thresh) * (cull_sph.w * err_thresh));
                }
            }
        }

        if (bPrimVis)
        {
            float4 cone_p = asfloat(vload4(cbv75, base75, view_off + 952u));
            if (asuint(cone_p.y) == 0u)
            {
                float3 cone_n = asfloat(vload3(cbv75, base75, view_off + 940u));
                float3 cull_orig = asfloat(vload4(cbv75, base75, view_off + 488u)).xyz;
                float3 ray_d = world_cen - cull_orig;
                float proj_n = dot(cone_n, ray_d);
                float3 perp = ray_d - proj_n * cone_n;
                float len_perp = length(perp);
                float step_len = min(len_perp, min_screen);
                float3 n_perp = perp * rsqrt(max(dot(perp, perp), 1e-38f));
                float3 p0 = world_cen - step_len * n_perp;
                float span = cone_p.z - cone_p.w;
                float f0 = cone_falloff(p0, cull_orig, cone_n, cone_p.z, cone_p.w, span, cone_p.x);
                if (f0 <= 0.0f)
                {
                    float3 p1 = p0 + min_screen * cone_n;
                    float f1 = cone_falloff(p1, cull_orig, cone_n, cone_p.z, cone_p.w, span, cone_p.x);
                    if (f1 <= 0.0f)
                    {
                        float3 p2 = p0 - min_screen * cone_n;
                        float f2 = cone_falloff(p2, cull_orig, cone_n, cone_p.z, cone_p.w, span, cone_p.x);
                        bPrimVis = (f2 > 0.0f);
                    }
                }
            }
        }

        uint extra_planes_count = vload1(cbv75, base75, view_off + 888u);
        uint extra_planes_off = view_off + 392u;
        if (bPrimVis)
        {
            if (((cull_flags & 4u) == 0u && ((mv_flags >> 8u) & 1u) != 0u) ||
                ((cull_flags & 4u) != 0u && (mv_flags & 128u) != 0u))
            {
                bPrimVis = frustum_cull_aabb(cbv75, base75, view_off + 8u, plane_count, w_scale, world_bmin, world_bmax);
                if (bPrimVis && extra_planes_count != 0u)
                    bPrimVis = extra_planes_cull_aabb(cbv75, base75, extra_planes_off, extra_planes_count, world_bmin, world_bmax);
            }
            else
            {
                if (plane_count != 0u)
                {
                    for (uint i = 0u; i < plane_count; ++i)
                    {
                        float4 p = asfloat(vload4(cbv75, base75, view_off + 8u + (i << 4u)));
                        if (dot(p.xyz * w_scale, world_cen) + p.w * w_scale < -min_screen)
                        {
                            bPrimVis = false;
                            break;
                        }
                    }
                }
                if (bPrimVis && extra_planes_count != 0u)
                    bPrimVis = extra_planes_cull_sphere(cbv75, base75, extra_planes_off, extra_planes_count, world_cen, -min_screen);
            }
        }

        ViewInfo hzb_cbv = resolve_view(table_entry(table_a, 512u));
        bool bPrimaryHVis = bPrimVis;
        if (((cull_flags >> 5u) & 1u) == 0u && bPrimVis)
        {
            uint hzb_slot1 = vload1(cbv75, base75, view_off + 924u);
            uint hzb_slot2 = vload1(cbv75, base75, view_off + 928u);
            bool hvis = true;
            if (proj_inside)
            {
                float2 uv0 = uv_max + uv_duv;
                float2 uv1 = uv_max;
                if (hzb_slot1 != 0u)
                    hvis = hzb_test_rect((hzb_slot1 << 5u) >> 5u, uv0, uv1, 1.0f / (max(EPS_DIV, near_clip_z) * view_280));
                if (hzb_slot2 != 0u)
                {
                    float3 hzb_p = asfloat(vload3(view_srv(hzb_cbv), hzb_cbv.base, 8u));
                    float zv = mad(hzb_p.z, -1.0f / (view_280 * max(EPS_DIV, near_clip_z)), hzb_p.x);
                    hvis = hzb_test_rect((hzb_slot2 << 5u) >> 5u, uv0, uv1, zv / (zv - hzb_p.y));
                }
            }
            if ((mv_flags & 1u) != 0u)
                hvis = !hvis;
            if ((cull_flags & 258u) != 258u)
                bPrimaryHVis = hvis;
        }

        uint4 sub_mask = uint4(1u, 1u, 1u, 1u);
        bool bAnyVis = bPrimaryHVis;

        if ((cull_flags & 2u) != 0u)
        {
            bool bCheckSub = ((cull_flags >> 7u) & 1u) != 0u && bPrimaryHVis;
            int sub_flag = asint(vload1(cbv75, base75, cull_off + 276u));
            bool bSubHzbVis = false;

            if (bCheckSub && sub_flag < 0)
            {
                float3 vdir_160 = asfloat(vload4(vbuf, vb, 160u)).xyz;
                uint2 c0_cnt = vload2(cbv75, base75, cull_off);
                float c0_scale = asfloat(c0_cnt.x);
                uint c0_planes = c0_cnt.y;
                float3 ray_dir_n = -rsqrt(dot(vdir_160, vdir_160)) * vdir_160;
                float min_t_proj = -3.40282347e+38f;
                float max_t_proj =  3.40282347e+38f;

                for (uint i = 0u; i < c0_planes; ++i)
                {
                    float4 p = asfloat(vload4(cbv75, base75, cull_off + 8u + (i << 4u)));
                    float3 ps = p.xyz * c0_scale;
                    float denom = dot(ps, ray_dir_n);
                    float d0 = dot(ps, world_cen) + p.w * c0_scale;
                    if (denom > 0.0f && d0 < 0.0f)
                        min_t_proj = max(min_t_proj, -d0 / denom);
                    if (denom < 0.0f && d0 > 0.0f)
                        max_t_proj = min(max_t_proj, -d0 / denom);
                }

                if (max_t_proj < 3.40282347e+38f)
                {
                    float3 c264 = asfloat(vload3(cbv75, base75, cull_off + 264u));
                    float c296 = asfloat(vload1(cbv75, base75, cull_off + 296u));
                    float c308 = asfloat(vload1(cbv75, base75, cull_off + 308u));
                    float c320 = asfloat(vload1(cbv75, base75, cull_off + 320u));
                    float3 p_min = world_cen + max_t_proj * ray_dir_n;
                    float3 p_max = world_cen + min_t_proj * ray_dir_n;
                    float p1 = dot(float3(c296, c308, c320), p_min - c264);
                    float p2 = dot(float3(c296, c308, c320), p_max - c264);
                    if (p1 <= 0.0f && p2 <= 0.0f)
                    {
                        float3 seg_a = p_max - c264;
                        float seg_d = clamp(dot(seg_a, ray_dir_n), 0.0f, max_t_proj);
                        float3 close_d = seg_a - seg_d * ray_dir_n;
                        if (dot(close_d, close_d) <= min_screen * min_screen)
                        {
                            float4 c288 = asfloat(vload4(cbv75, base75, cull_off + 288u));
                            float4 c304 = asfloat(vload4(cbv75, base75, cull_off + 304u));
                            float c280 = asfloat(vload1(cbv75, base75, cull_off + 280u));
                            float4 c324 = asfloat(vload4(cbv75, base75, cull_off + 324u));
                            float4 c340 = asfloat(vload4(cbv75, base75, cull_off + 340u));
                            float4 c356 = asfloat(vload4(cbv75, base75, cull_off + 356u));
                            float4 c372 = asfloat(vload4(cbv75, base75, cull_off + 372u));
                            bool sub_flag64 = ((asuint(sub_flag) >> 6u) & 1u) != 0u;
                            bool sub_ortho = (c280 == 1.0f);

                            float3 d_min = p_min - c264;
                            float3 d_max = p_max - c264;
                            float3 va = float3(
                                dot(float3(c288.x, c288.w, c304.z), d_min),
                                dot(float3(c288.y, c304.x, c304.w), d_min),
                                p1);
                            float3 vb_sub = float3(
                                dot(float3(c288.x, c288.w, c304.z), d_max),
                                dot(float3(c288.y, c304.x, c304.w), d_max),
                                p2);

                            SphereRect sa = project_view_sphere(va, min_screen, c324, c340, c356, c372, sub_ortho, !sub_flag64);
                            SphereRect sb = project_view_sphere(vb_sub, min_screen, c324, c340, c356, c372, sub_ortho, !sub_flag64);

                            if (sa.valid_proj && sb.valid_proj)
                            {
                                uint2 s_hzb = vload2(cbv75, base75, cull_off + 924u);
                                uint slot0 = (s_hzb.x << 5u) >> 5u;
                                uint slot1 = (s_hzb.y << 5u) >> 5u;
                                float2 a0 = sa.uv_max + sa.uv_duv, a1 = sa.uv_max;
                                float2 b0 = sb.uv_max + sb.uv_duv, b1 = sb.uv_max;
                                float za = sa.near_z, zb = sb.near_z;
                                float iwa = 1.0f / za, iwb = 1.0f / zb;

                                for (uint st = 0u; st < 4u; ++st)
                                {
                                    float t0 = 0.25f * (float)st;
                                    float t1 = 0.25f * (float)(st + 1u);
                                    float z0 = sub_ortho ? lerp(za, zb, t0) : (1.0f / lerp(iwa, iwb, t0));
                                    float z1 = sub_ortho ? lerp(za, zb, t1) : (1.0f / lerp(iwa, iwb, t1));
                                    float z_lo = min(z0, z1), z_hi = max(z0, z1);
                                    float2 uv_lo = min(lerp(a1, b1, t0), lerp(a1, b1, t1));
                                    float2 uv_hi = max(lerp(a0, b0, t0), lerp(a0, b0, t1));

                                    bool step_vis = true;
                                    if (slot1 != 0u)
                                    {
                                        float depth_v = 1.0f / (max(EPS_DIV, (sub_flag64 ? z_lo : z_hi)) * c280);
                                        float3 hzb_p = asfloat(vload3(view_srv(hzb_cbv), hzb_cbv.base, 8u));
                                        float zv = mad(hzb_p.z, -depth_v, hzb_p.x);
                                        step_vis = hzb_test_rect(slot1, uv_lo, uv_hi, zv / (zv - hzb_p.y));
                                    }
                                    else if (slot0 != 0u)
                                    {
                                        float depth_v = 1.0f / (max(EPS_DIV, (sub_flag64 ? z_lo : z_hi)) * c280);
                                        step_vis = hzb_test_rect(slot0, uv_lo, uv_hi, depth_v);
                                    }
                                    if (step_vis)
                                    {
                                        bSubHzbVis = true;
                                        break;
                                    }
                                }
                            }
                        }
                    }
                }
            }

            if ((mv_flags & 1u) != 0u)
                bSubHzbVis = !bSubHzbVis;

            bool bDoMV = (((cull_flags >> 8u) & (mv_flags >> 16u)) & 1u) == 1u;
            bool run_mv = bDoMV ? (bSubHzbVis || !bPrimVis) : bSubHzbVis;

            uint4 ov_k = uint4(0u, 0u, 0u, 0u);
            uint4 in_k = uint4(0u, 0u, 0u, 0u);
            if (run_mv)
            {
                float4 bx0 = asfloat(vload4(cbv75, base75, view_off + 288u));
                float4 bx1 = asfloat(vload4(cbv75, base75, view_off + 304u));
                uint mv_cnt = vload1(cbv75, base75, view_off + 388u);
                if (mv_cnt != 0u)
                {
                    float bx2z = asfloat(vload1(cbv75, base75, view_off + 320u));
                    float3 r0 = bx0.xyz;
                    float3 r1 = float3(bx0.w, bx1.xy);
                    float3 r2 = float3(bx1.zw, bx2z);
                    float ae_x = dot(abs(r0), world_ext);
                    float ae_y = dot(abs(r1), world_ext);
                    float ae_z = -dot(abs(r2), world_ext);
                    float px = dot(r0, world_cen);
                    float py = dot(r1, world_cen);
                    float pz = dot(r2, world_cen);
                    bool do_z = ((mv_flags >> 3u) & 1u) == 0u;
                    for (uint k = 0u; k < mv_cnt; ++k)
                    {
                        float4 cp = asfloat(vload4(cbv75, base75, view_off + 488u + k * 120u));
                        float dx_c = abs(cp.y - py) - cp.z;
                        float dy_c = abs(cp.x - px) - cp.z;
                        uint ov = (ae_y >= dx_c && ae_x >= dy_c) ? 1u : 0u;
                        uint ct = (-ae_y >= dx_c && -ae_x >= dy_c) ? 1u : 0u;
                        if (do_z)
                        {
                            float ez = asfloat(vload1(cbv75, base75, view_off + 504u + k * 120u));
                            float cz = asfloat(vload1(cbv75, base75, view_off + 508u + k * 120u));
                            ct = ((abs(cz - pz) - ez) <= ae_z && ct != 0u) ? 1u : 0u;
                        }
                        if (k == 0u) { ov_k.x = ov; in_k.x = ct; }
                        else if (k == 1u) { ov_k.y = ov; in_k.y = ct; }
                        else if (k == 2u) { ov_k.z = ov; in_k.z = ct; }
                        else if (k == 3u) { ov_k.w = ov; in_k.w = ct; }
                    }
                }
            }

            if (run_mv && (mv_flags & 4u) != 0u)
            {
                uint in01 = in_k.x | in_k.y;
                uint in012 = (in01 | in_k.z) & (bDoMV ? 0u : 1u);
                ov_k.z = (ov_k.z != 0u && in01 == 0u) ? 1u : 0u;
                ov_k.y = (ov_k.y != 0u && in_k.x == 0u) ? 1u : 0u;
                ov_k.w = (ov_k.w != 0u && in012 == 0u) ? 1u : 0u;
            }

            if (run_mv && !bDoMV && ov_k.w != 0u)
            {
                float len_cv = length(center_v);
                float deg_z = (len_cv == 0.0f)
                    ? (center_v.z >= 0.0f ? 90.0f : -90.0f)
                    : acos(clamp(abs(center_v.z) * rsqrt(dot(center_v, center_v)), 0.0f, 1.0f)) * RAD_TO_DEG * (center_v.z < 0.0f ? -1.0f : 1.0f);
                ov_k.w = (deg_z > 10.0f) ? 1u : 0u;
            }

            if (run_mv && !bDoMV && (mv_flags & 2u) != 0u)
            {
                float2 th = asfloat(vload2(cbv75, base75, view_off + 932u));
                float max_p = abs(p_col0.x * world_ext.x) + abs(p_col0.y * world_ext.y) + abs(p_col0.z * world_ext.z);
                if (th.x >= max_p) ov_k.z = 0u;
                if (th.y >= max_p) ov_k.w = 0u;
            }

            if (run_mv && (mv_flags & 16u) != 0u)
            {
                uint ep_cnt = (((mv_flags >> 4u) & 2u) ^ 6u);
                if (ov_k.x != 0u && !bDoMV && !extra_planes_cull_sphere(cbv75, base75, view_off + 392u, ep_cnt, world_cen, -min_screen))
                    ov_k.x = 0u;
                if (ov_k.y != 0u && !bDoMV && !extra_planes_cull_sphere(cbv75, base75, view_off + 512u, ep_cnt, world_cen, -min_screen))
                    ov_k.y = 0u;
                if (ov_k.z != 0u && !bDoMV && !extra_planes_cull_sphere(cbv75, base75, view_off + 632u, ep_cnt, world_cen, -min_screen))
                    ov_k.z = 0u;
                if (ov_k.w != 0u && !bDoMV && !extra_planes_cull_sphere(cbv75, base75, view_off + 752u, ep_cnt, world_cen, -min_screen))
                    ov_k.w = 0u;
            }

            bool allow_mv = bSubHzbVis && bPrimaryHVis;
            sub_mask = uint4(
                (ov_k.x != 0u && allow_mv) ? 1u : 0u,
                (ov_k.y != 0u && allow_mv) ? 1u : 0u,
                (ov_k.z != 0u && allow_mv) ? 1u : 0u,
                (ov_k.w != 0u && allow_mv) ? 1u : 0u);
            bool any_or_256 = ((cull_flags & 256u) != 0u) || bSubHzbVis;
            bAnyVis = any_or_256 ? (ov_k.x != 0u || ((ov_k.y != 0u || ov_k.z != 0u || ov_k.w != 0u) && allow_mv))
                                 : ((ov_k.y != 0u || ov_k.z != 0u || ov_k.w != 0u) && allow_mv);
        }

        if (valid && bAnyVis && rcp_bound_s > 0.0f && draw_fade_out > 0.0f)
        {
            float4 lod_dist = asfloat(vload4(cbv75, base75, pass_off + 72u));
            uint num_lods = (lod_dist.w >= 0.0f) ? 3u : (lod_dist.z >= 0.0f ? 2u : (lod_dist.y >= 0.0f ? 1u : 0u));
            float dist_to_cam = length(cam_pos - world_cen);
            uint lod_idx = num_lods;
            float t_lod = -1.0f;

            if (num_lods > 0u && lod_dist.y >= 0.0f)
            {
                if (lod_dist.x >= 0.0f && lod_dist.x > dist_to_cam)
                {
                    lod_idx = 0u;
                    float fr = asfloat(vload1(cbv75, base75, pass_off + 48u));
                    float df = lod_dist.x - dist_to_cam;
                    t_lod = (df < fr) ? (df / fr) : -1.0f;
                }
                else
                {
                    for (uint k = 1u; k < num_lods; ++k)
                    {
                        float d_k = (k == 2u) ? lod_dist.z : ((k == 3u) ? lod_dist.w : lod_dist.y);
                        if (d_k >= 0.0f && d_k > dist_to_cam)
                        {
                            lod_idx = k;
                            if (k != 3u)
                            {
                                float3 fades = asfloat(vload3(cbv75, base75, pass_off + 48u));
                                float fr = (k == 2u) ? fades.z : ((k == 1u) ? fades.y : fades.x);
                                float df = d_k - dist_to_cam;
                                t_lod = (df < fr) ? (df / fr) : -1.0f;
                            }
                            break;
                        }
                    }
                }
            }

            uint3 cfg60 = vload3(cbv75, base75, pass_off + 60u);
            float min_sz = asfloat(cfg60.x);
            float max_sz = asfloat(cfg60.y);
            uint cfg_flags = cfg60.z;
            if ((cfg_flags & 1u) != 0u && t_lod > -1.0f)
            {
                if (t_lod < 0.5f && lod_idx < num_lods)
                    lod_idx += 1u;
                t_lod = -1.0f;
            }
            if (t_lod >= 0.0f)
            {
                if (t_lod < (1.0f / 255.0f))
                {
                    t_lod = -1.0f;
                    if (lod_idx < num_lods)
                        lod_idx += 1u;
                }
                else if (t_lod > (254.0f / 255.0f))
                {
                    t_lod = -1.0f;
                }
            }
            float fade_u = (t_lod >= 0.0f && lod_idx < num_lods) ? t_lod : 1.0f;

            float imp_fade = 0.0f;
            uint mode = lod_idx;
            float view_876 = asfloat(vload1(cbv75, base75, view_off + 876u));
            float p_off4 = asfloat(vload1(cbv75, base75, pass_off + 4u));
            float ref_sz = (((cull_flags >> 1u) & 1u) == 1u) ? max_sz : min_sz;
            float d0_base = max(0.0f, dist_to_cam - p_off4 - view_876);

            if (view_876 < 0.0f && vis_mask_off != 0xffffffffu)
            {
                uint mw = vload1(cbv75, base75, vis_mask_off + ((local_idx >> 3u) & 0x1ffffffcu));
                if ((mw & (1u << (local_idx & 31u))) != 0u && prim_draw_dist > 0.0f)
                {
                    float inv_d = 1.0f / min(min_sz, max_sz);
                    float w_imp = saturate((d0_base - (max(1.0f, min_screen * inv_d) * (ref_sz - min_sz))) / ref_sz);
                    float prim56 = no_draw_dist ? -1.0f : asfloat(vload1(prim_buf, prim_v.base, prim_id * 76u + 56u));
                    float w2 = saturate(1.0f - (d0_base + ref_sz - prim56) / ref_sz) * w_imp;
                    if (w2 > 0.0f && w2 >= 1.0f)
                    {
                        mode = 999u;
                        imp_fade = 1.0f;
                    }
                    else
                    {
                        imp_fade = w2;
                    }
                }
            }

            bool has_imp = imp_fade > 0.0f;
            uint lflags = has_imp ? 19u : 3u;
            {
                float s56 = no_draw_dist ? -1.0f : asfloat(vload1(prim_buf, prim_v.base, prim_id * 76u + 56u));
                float w_a = saturate(1.0f - (d0_base + ref_sz - s56) / ref_sz);
                if (has_imp || w_a > 0.0f)
                    lflags |= 4u;
            }
            InterlockedOr(gs_flags_or, lflags);
            if (((lflags >> 4u) & 1u) != 0u)
            {
                ViewInfo v288 = resolve_view(table_entry(table_a, 288u));
                float scale_288 = asfloat(vload1(view_srv(v288), v288.base, 8u));
                uint tex_res = vload1(prim_buf, prim_v.base, prim_id * 76u + 68u);
                float ratio = ((float)tex_res / scale_288) * ((1.0f / p_col1.y) * (2.0f * d0_base) / (2.0f * world_radius));
                uint mip_q = (uint)(256.0f * max(0.0f, log2(ratio)));
                InterlockedMin(gs_min_mip, mip_q);
            }

            float sat_one_minus_imp = saturate(1.0f - imp_fade);
            float f_p1 = saturate(2.0f * fade_u) * sat_one_minus_imp * saturate((no_draw_dist ? 2.0f : 1.0f) * draw_fade_out);
            float f_p2b = saturate((1.0f - fade_u) * 2.0f) * draw_fade_out * sat_one_minus_imp;

            uint4 sentinels123 = vload3(cbv75, base75, batch_off + 16u).xyzz;
            sentinels123.w = vload1(cbv75, base75, batch_off + 28u);
            uint sentinel0 = vload1(cbv75, base75, batch_off + 12u);
            uint uav0_stats_base = vload1(cbv75, base75, batch_off + 36u);
            uint uav0_indirect_base = vload1(cbv75, base75, batch_off + 88u);
            uint4 batch68 = vload4(cbv75, base75, batch_off + 68u);
            uint base_view_idx = vload1(cbv75, base75, pass_off + 104u);
            uint3 pass128 = vload3(cbv75, base75, pass_off + 128u);

            uint arr0 = vload1(cbv75, base75, pass_off + 108u);
            uint arr1 = vload1(cbv75, base75, pass_off + 112u);
            uint arr2 = vload1(cbv75, base75, pass_off + 116u);
            uint arr3 = vload1(cbv75, base75, pass_off + 120u);
            uint arr4 = vload1(cbv75, base75, pass_off + 124u);

            ViewInfo uav0_v = resolve_view(table_entry(table_a, 5920u));
            ViewInfo uav1_v = resolve_view(table_entry(table_b, 32u));
            ViewInfo uav2_v = resolve_view(table_entry(table_b, 96u));
            ViewInfo uav3_v = resolve_view(table_entry(table_b, 64u));
            bool single_view = ((cull_flags & 2u) == 0u);

            if ((f_p1 * draw_fade_out) > 0.03125f && mode <= 3u)
            {
                uint s = (mode == 0u) ? sentinel0 : ((mode == 1u) ? sentinels123.x : ((mode == 2u) ? sentinels123.y : sentinels123.z));
                uint2 rng = (mode == 0u) ? uint2(0u, arr0) : ((mode == 1u) ? uint2(arr0, arr1) : ((mode == 2u) ? uint2(arr1, arr2) : uint2(arr2, arr3)));
                uint pw = pack_inst_word(f_p1, draw_fade_out, local_idx);
                emit_draw_pass(cbv75, base75, s, rng, single_view, sub_mask, start_count.y, pw,
                    uav0_stats_base, uav0_indirect_base, batch68.x, batch68.y, batch68.z, batch68.w,
                    base_view_idx, pass128.x, pass128.z, local_idx, uav0_v, uav1_v, uav2_v, uav3_v);
            }

            if (imp_fade > 0.0f)
            {
                float f2a = saturate(imp_fade) * draw_fade_out;
                uint pw = pack_inst_word(f2a, draw_fade_out, local_idx);
                emit_draw_pass(cbv75, base75, sentinels123.w, uint2(arr3, arr4), single_view, sub_mask, start_count.y, pw,
                    uav0_stats_base, uav0_indirect_base, batch68.x, batch68.y, batch68.z, batch68.w,
                    base_view_idx, pass128.x, pass128.z, local_idx, uav0_v, uav1_v, uav2_v, uav3_v);
            }

            if ((f_p2b * draw_fade_out) > 0.03125f && mode <= 2u)
            {
                uint s = (mode == 0u) ? sentinels123.x : ((mode == 1u) ? sentinels123.y : sentinels123.z);
                uint2 rng = (mode == 0u) ? uint2(arr0, arr1) : ((mode == 1u) ? uint2(arr1, arr2) : uint2(arr2, arr3));
                uint pw = pack_inst_word(f_p2b, draw_fade_out, local_idx);
                emit_draw_pass(cbv75, base75, s, rng, single_view, sub_mask, start_count.y, pw,
                    uav0_stats_base, uav0_indirect_base, batch68.x, batch68.y, batch68.z, batch68.w,
                    base_view_idx, pass128.x, pass128.z, local_idx, uav0_v, uav1_v, uav2_v, uav3_v);
            }
        }

        tail_write = valid && !no_draw_dist && (prim_draw_dist > 0.0f);
    }

    GroupMemoryBarrierWithGroupSync();

    if (tid == 0u && gs_any_valid != 0u && tail_write)
    {
        uint prim_out_idx = vload1(view_srv(prim_v), prim_v.base, prim_id * 76u + 64u);
        ViewInfo uav_end = resolve_view(table_entry(table_b, 128u));
        RWByteAddressBuffer uav_tail = rw_uav(uav_end.entry);
        uav_tail.InterlockedOr(raw_addr(uav_end.base, prim_out_idx * 8u), gs_flags_or);
        uav_tail.InterlockedMin(raw_addr(uav_end.base, prim_out_idx * 8u + 4u), gs_min_mip);
    }
}
