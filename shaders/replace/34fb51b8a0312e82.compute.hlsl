// 34fb51b8a0312e82, compute: Temporal reprojection & variance-guided filter for diffuse/specular GI & AO.
// [numthreads(8, 4, 1)], 0 LDS, 0 barriers, 0 wave ops.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1)
// - s0, s1 space0: immediate samplers
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint NULL_SLOT = 999999u;
static const uint HEAP_VIEW_SLOT = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint SHIFT_MASK = 2097151u;
static const uint MAX_BYTE = 2147483584u;

uint table_slot(uint base, uint off)
{
    return table_lists.Load(base + off);
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
}

uint shifted_load(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load(min(at < base ? off : at, MAX_BYTE));
}

uint2 shifted_load2(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load2(min(at < base ? off : at, MAX_BYTE));
}

uint3 shifted_load3(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load3(min(at < base ? off : at, MAX_BYTE));
}

uint4 shifted_load4(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load4(min(at < base ? off : at, MAX_BYTE));
}

float3 oct_decode(float2 p)
{
    float nz = 1.0f - abs(p.x) - abs(p.y);
    float t = saturate(-nz);
    float nx = p.x + ((p.x >= 0.0f) ? -t : t);
    float ny = p.y + ((p.y >= 0.0f) ? -t : t);
    return normalize(float3(nx, ny, nz));
}

float2 oct_encode(float3 n)
{
    float inv_l1 = 1.0f / (abs(n.x) + abs(n.y) + abs(n.z));
    float2 p = n.xy * inv_l1;
    float fold = saturate(-n.z * inv_l1);
    return p + float2((p.x >= 0.0f) ? fold : -fold, (p.y >= 0.0f) ? fold : -fold);
}

float rec709_luma(float3 c)
{
    return mad(asfloat(0x3D93A92Au), c.b,
           mad(asfloat(0x3E59999Au), c.r, asfloat(0x3F372474u) * c.g));
}

uint pack_r9g9b9e5(float3 rgb)
{
    float3 c = float3(
        isnan(rgb.r) ? 0.0f : clamp(rgb.r, 0.0f, 65408.0f),
        isnan(rgb.g) ? 0.0f : clamp(rgb.g, 0.0f, 65408.0f),
        isnan(rgb.b) ? 0.0f : clamp(rgb.b, 0.0f, 65408.0f));
    float max_c = max(max(c.r, c.g), max(c.b, asfloat(0x37800000u)));
    uint exp_bits = (asuint(max_c) + 0x07804000u) & 0x7f800000u;
    float denom = asfloat(exp_bits);
    uint r9 = asuint(denom + c.r) & 511u;
    uint g9 = asuint(denom + c.g) & 511u;
    uint b9 = asuint(denom + c.b) & 511u;
    return ((exp_bits << 4u) + 0x10000000u) | (b9 << 18u) | (g9 << 9u) | r9;
}

float3 unpack_rgb655(uint v)
{
    return float3(
        saturate(float(v & 63u) * asfloat(0x3C820821u)),
        saturate(float((v >> 6u) & 31u) * asfloat(0x3D042108u)),
        saturate(float((v >> 11u) & 31u) * asfloat(0x3D042108u)));
}

void clear_pixel_outputs(
    uint2 px,
    bool pack_base,
    RWTexture2D<float4> uav_out0,
    RWTexture2D<float4> uav_out1,
    RWTexture2D<float4> uav_out2,
    RWTexture2D<float4> uav_out3,
    RWTexture2D<float4> uav_out4,
    RWTexture2D<float4> uav_out5,
    ByteAddressBuffer cb_t1_0,
    uint cb_t1_0_base)
{
    if (pack_base)
    {
        uav_out3[px] = 0.0f;
        uav_out0[px] = 0.0f;
    }
    else
    {
        uav_out2[px] = 0.0f;
        uav_out1[px] = 0.0f;
    }
    float v56 = asfloat(shifted_load(cb_t1_0, cb_t1_0_base, 56u));
    uav_out4[px] = v56.xxxx;
    uav_out5[px] = 0.0f;
}

struct TapAccum
{
    float sum_w;
    float sum_k;
    float sum_mat;
    float max_norm_reject;
};

void eval_reproj_tap(
    int2 tap_xy,
    int2 max_xy,
    float tap_depth_abs,
    float tap_nx_enc,
    float tap_ny_enc,
    uint tap_gbuf,
    float bil_w,
    float lin_z,
    float inv_denom,
    float depth_thresh_scale,
    float plane_bias,
    uint plane_id,
    float3 normal,
    float norm_thresh,
    float motion_w1,
    float motion_w2,
    inout TapAccum acc,
    out float out_w,
    out float out_col)
{
    out_w = 0.0f;
    out_col = 0.0f;

    if (tap_xy.x < 0 || tap_xy.y < 0 || tap_xy.x >= max_xy.x || tap_xy.y >= max_xy.y || tap_depth_abs == 0.0f)
        return;

    float depth_diff = tap_depth_abs - lin_z;
    float plane_dist = depth_diff + plane_bias;
    float rel_depth = min(abs(depth_diff) * inv_denom, abs(plane_dist) * inv_denom);
    float depth_w = saturate(rel_depth * depth_thresh_scale);
    float tap_reject = ((tap_gbuf >> 6u) == plane_id) ? depth_w : 1.0f;

    float combined_reject = tap_reject;
    if (norm_thresh > 0.0f)
    {
        float3 tap_n = oct_decode(mad(float2(tap_nx_enc, tap_ny_enc), 2.0f, -1.0f));
        float ndot = dot(tap_n, normal);
        if ((plane_id - 1u) < 2u)
        {
            float nw = saturate(mad(100.0f, (asfloat(0x3C23D70Au) - norm_thresh * motion_w2 + ndot), 0.0f));
            acc.max_norm_reject = max(acc.max_norm_reject, nw);
        }
        else
        {
            acc.max_norm_reject = 1.0f;
        }
        if (ndot < 0.75f)
            combined_reject = 1.0f;
    }

    float keep = 1.0f - combined_reject;
    float w = bil_w * keep;
    float rough_w = saturate(rel_depth * 64.0f);
    float k_mod = mad(-0.5f * rough_w, motion_w1, 1.0f);

    acc.sum_w += w;
    acc.sum_k += w * k_mod;
    acc.sum_mat += w * float(tap_gbuf & 15u);
    out_w = w;
    out_col = float((tap_gbuf >> 4u) & 3u) * asfloat(0x3EAAAAABu);
}

[numthreads(8, 4, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint2 px = uint2((group.x << 3u) + tid.x, (group.y << 2u) + tid.y);
    float2 fpx = float2(px);

    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;

    uint e_t1_112 = table_slot(t1_base, 112u);
    ByteAddressBuffer cb_t1_112 = cbv_view(e_t1_112);
    uint cb_t1_112_base = cbv_base(e_t1_112);
    float4 c112_16 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 16u, MAX_BYTE)));

    float max_x_f = c112_16.x - 1.0f;
    float max_y_f = c112_16.y - 1.0f;
    if (fpx.x > max_x_f || fpx.y > max_y_f)
        return;

    Texture2D<float4> tex_depth = ResourceDescriptorHeap[min(table_slot(t0_base, 344u), NULL_SLOT)];
    float depth_f = tex_depth.Load(int3(px, 0)).x;

    uint4 uav_grp0 = table_lists.Load4(t1_base + 80u);
    uint3 uav_grp1 = table_lists.Load3(t1_base + 64u);
    RWTexture2D<float4> uav_out0 = ResourceDescriptorHeap[min(uav_grp0.x, NULL_SLOT)];
    RWTexture2D<float4> uav_out1 = ResourceDescriptorHeap[min(uav_grp0.y, NULL_SLOT)];
    RWTexture2D<float4> uav_out2 = ResourceDescriptorHeap[min(uav_grp0.z, NULL_SLOT)];
    RWTexture2D<float4> uav_out3 = ResourceDescriptorHeap[min(uav_grp0.w, NULL_SLOT)];
    RWTexture2D<float4> uav_out4 = ResourceDescriptorHeap[min(uav_grp1.x, NULL_SLOT)];
    RWTexture2D<float4> uav_out5 = ResourceDescriptorHeap[min(uav_grp1.z, NULL_SLOT)];

    uint e_t1_0 = table_slot(t1_base, 0u);
    ByteAddressBuffer cb_t1_0 = cbv_view(e_t1_0);
    uint cb_t1_0_base = cbv_shifted_base(e_t1_0);

    uint4 c112_32 = cb_t1_112.Load4(min(cb_t1_112_base + 32u, MAX_BYTE));
    bool pack_base = (c112_32.w != 0u);

    if (depth_f == 0.0f)
    {
        clear_pixel_outputs(px, pack_base, uav_out0, uav_out1, uav_out2, uav_out3, uav_out4, uav_out5, cb_t1_0, cb_t1_0_base);
        return;
    }

    float2 uv = saturate((fpx + 0.5f) * c112_16.zw);

    uint e_t0_492 = table_slot(t0_base, 492u);
    uint4 c492_2512 = cbv_view(e_t0_492).Load4(min(cbv_base(e_t0_492) + 2512u, MAX_BYTE));
    if (c492_2512.z != 0u && c492_2512.w != 0u)
    {
        Texture2D<float4> tex_tile = ResourceDescriptorHeap[min(table_slot(t0_base, 224u), NULL_SLOT)];
        uint tile_val = asuint(tex_tile.Load(int3(px >> 4u, 0)).x);
        if (tile_val != 0u)
        {
            clear_pixel_outputs(px, pack_base, uav_out0, uav_out1, uav_out2, uav_out3, uav_out4, uav_out5, cb_t1_0, cb_t1_0_base);
            return;
        }
    }

    float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f));

    Texture2D<float4> tex_t1_8 = ResourceDescriptorHeap[min(table_slot(t1_base, 8u), NULL_SLOT)];
    float3 t1_8_rgb = tex_t1_8.Load(int3(px, 0)).xyz;

    Texture2D<float4> tex_t1_24 = ResourceDescriptorHeap[min(table_slot(t1_base, 24u), NULL_SLOT)];
    uint gbuf1 = asuint(tex_t1_24.Load(int3(px, 0)).x);

    uint e_t0_92 = table_slot(t0_base, 92u);
    float2 exposure_pair = asfloat(shifted_load2(cbv_view(e_t0_92), cbv_shifted_base(e_t0_92), 0u));
    float exposure = exposure_pair.x;
    float inv_exposure = exposure_pair.y;

    Texture2D<float4> tex_t0_232 = ResourceDescriptorHeap[min(table_slot(t0_base, 232u), NULL_SLOT)];
    uint gbuf2_y = asuint(tex_t0_232.Load(int3(px, 0)).y);

    Texture2D<float4> tex_t1_60 = ResourceDescriptorHeap[min(table_slot(t1_base, 60u), NULL_SLOT)];
    float3 cur_base = tex_t1_60.Load(int3(px, 0)).xyz * exposure;

    float4 c0_8 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 8u));
    float4 c0_24 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 24u));
    float3 c0_40 = asfloat(shifted_load3(cb_t1_0, cb_t1_0_base, 40u));

    float lin_z = c0_8.x * (1.0f / ((c0_8.y + 1.0f) - depth_f));
    float3 ray_dir = float3(
        mad(c0_8.z, ndc.x, mad(c0_8.w, ndc.y, c0_24.x)),
        mad(c0_40.x, ndc.x, mad(c0_40.y, ndc.y, c0_40.z)),
        mad(c0_24.y, ndc.x, mad(c0_24.z, ndc.y, c0_24.w)));
    float3 view_pos = ray_dir * lin_z;

    uint rgb_u = (uint(t1_8_rgb.b * 255.0f) << 16u) | (uint(t1_8_rgb.g * 255.0f) << 8u) | uint(t1_8_rgb.r * 255.0f);
    float2 oct_xy = mad(asfloat(0x3A000801u), float2(rgb_u & 4095u, (rgb_u >> 12u) & 4095u), -1.0f);
    float3 normal = oct_decode(oct_xy);

    uint gbuf1_4_7 = (gbuf1 >> 4u) & 7u;
    float r_3bit_norm = float(gbuf1_4_7) * asfloat(0x3E124925u);
    bool gbuf1_bit7 = ((gbuf1 >> 7u) & 1u) != 0u;
    float rough_spec = float(gbuf1 & 15u) * asfloat(0x3D888889u);

    uint gbuf2_3 = gbuf2_y & 7u;
    uint gbuf2_2 = gbuf2_y & 3u;
    uint plane_id = (gbuf2_2 == 1u) ? 1u : (gbuf2_3 == 2u) ? 2u : ((gbuf2_3 == 3u || ((gbuf2_y >> 6u) & 1u) != 0u) ? 3u : 0u);

    float2 mv_scale = asfloat(shifted_load2(cb_t1_0, cb_t1_0_base, 76u));
    Texture2D<float4> tex_mv = ResourceDescriptorHeap[min(table_slot(t0_base, 260u), NULL_SLOT)];
    float2 mv = tex_mv.SampleLevel(s0, uv, 0.0f).xy;
    float2 prev_uv = mad(mv_scale, mv, uv);
    float2 prev_px_center = mad(c112_16.xy, prev_uv, -0.5f);
    float2 prev_gather_uv = (floor(prev_px_center) + 1.0f) * c112_16.zw;

    uint e_t0_152 = table_slot(t0_base, 152u);
    ByteAddressBuffer cb_t0_152 = cbv_view(e_t0_152);
    uint cb_t0_152_base = cbv_shifted_base(e_t0_152);

    float3 blended_base = cur_base;
    float nw0 = 0.0f, nw1 = 0.0f, nw2 = 0.0f, nw3 = 0.0f;
    float alpha = 0.0f;
    float prev_w_factor = 1.0f;
    uint sample_count = 1u;
    float neg_max_prev_depth = -0.0f;

    if (c112_32.x != 0u)
    {
        float2 prev_ndc = float2(mad(prev_uv.x, 2.0f, -1.0f), mad(prev_uv.y, -2.0f, 1.0f));
        if (abs(prev_ndc.x) < 1.0f && abs(prev_ndc.y) < 1.0f)
        {
            Texture2D<float4> tex_prev_depth = ResourceDescriptorHeap[min(table_slot(t1_base, 4u), NULL_SLOT)];
            Texture2D<float4> tex_prev_norm = ResourceDescriptorHeap[min(table_slot(t1_base, 56u), NULL_SLOT)];
            Texture2D<float4> tex_prev_gbuf = ResourceDescriptorHeap[min(table_slot(t1_base, 16u), NULL_SLOT)];

            float4 prev_depths = abs(tex_prev_depth.GatherRed(s0, prev_gather_uv));
            float4 prev_nx_g = tex_prev_norm.GatherRed(s0, prev_gather_uv);
            float4 prev_ny_g = tex_prev_norm.GatherGreen(s0, prev_gather_uv);
            uint4 prev_gbufs = asuint(tex_prev_gbuf.GatherRed(s0, prev_gather_uv));

            uint e_t1_108 = table_slot(t1_base, 108u);
            ByteAddressBuffer cb_t1_108 = cbv_view(e_t1_108);
            uint cb_t1_108_base = cbv_base(e_t1_108);
            float4 m0 = asfloat(cb_t1_108.Load4(min(cb_t1_108_base + 416u, MAX_BYTE)));
            float4 m1 = asfloat(cb_t1_108.Load4(min(cb_t1_108_base + 432u, MAX_BYTE)));
            float4 m2 = asfloat(cb_t1_108.Load4(min(cb_t1_108_base + 448u, MAX_BYTE)));
            float4 m3 = asfloat(cb_t1_108.Load4(min(cb_t1_108_base + 464u, MAX_BYTE)));

            float3 reproj_clip = m0.xyw * view_pos.x + m1.xyw * view_pos.y + m2.xyw * view_pos.z + m3.xyw;
            float2 reproj_ndc = reproj_clip.xy * (1.0f / reproj_clip.z);
            float2 duv = float2(
                mad(-0.5f, reproj_ndc.x, prev_uv.x - 0.5f),
                prev_uv.y - mad(reproj_ndc.y, -0.5f, 0.5f));
            float motion_dist = length(duv);
            float motion_w1 = saturate(motion_dist * asfloat(0x4479FFFFu));
            float motion_w2 = saturate(motion_dist * 250.0f);

            float max_prev_depth = max(max(prev_depths.w, prev_depths.z), max(prev_depths.x, prev_depths.y));
            neg_max_prev_depth = -max_prev_depth;

            float4 c112_256 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 256u, MAX_BYTE)));
            float depth_thresh_scale = (motion_w1 > 0.5f)
                ? c112_256.z
                : asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 112u, MAX_BYTE)).w);
            uint4 c112_128 = cb_t1_112.Load4(min(cb_t1_112_base + 128u, MAX_BYTE));
            float norm_thresh = asfloat(c112_128.w);

            float fx = min(frac(prev_px_center.x), asfloat(0x3F7FFFFFu));
            float fy = min(frac(prev_px_center.y), asfloat(0x3F7FFFFFu));
            float ifx = 1.0f - fx;
            float ify = 1.0f - fy;

            int2 ipx0 = int2(prev_px_center);
            int2 max_xy = int2(int(max_x_f), int(max_y_f));
            float inv_denom = 1.0f / max(asfloat(0x3727C5ACu), lin_z);

            TapAccum acc = { 0.0f, 0.0f, 0.0f, 0.0f };
            float w0, w1, w2, w3;
            float col0, col1, col2, col3;

            eval_reproj_tap(ipx0 + int2(0, 0), max_xy, prev_depths.w, prev_nx_g.w, prev_ny_g.w, prev_gbufs.w,
                ifx * ify, lin_z, inv_denom, depth_thresh_scale, c112_256.w, plane_id, normal, norm_thresh, motion_w1, motion_w2, acc, w0, col0);
            eval_reproj_tap(ipx0 + int2(1, 0), max_xy, prev_depths.z, prev_nx_g.z, prev_ny_g.z, prev_gbufs.z,
                fx * ify, lin_z, inv_denom, depth_thresh_scale, c112_256.w, plane_id, normal, norm_thresh, motion_w1, motion_w2, acc, w1, col1);
            eval_reproj_tap(ipx0 + int2(0, 1), max_xy, prev_depths.x, prev_nx_g.x, prev_ny_g.x, prev_gbufs.x,
                ifx * fy, lin_z, inv_denom, depth_thresh_scale, c112_256.w, plane_id, normal, norm_thresh, motion_w1, motion_w2, acc, w2, col2);
            eval_reproj_tap(ipx0 + int2(1, 1), max_xy, prev_depths.y, prev_nx_g.y, prev_ny_g.y, prev_gbufs.y,
                fx * fy, lin_z, inv_denom, depth_thresh_scale, c112_256.w, plane_id, normal, norm_thresh, motion_w1, motion_w2, acc, w3, col3);

            bool valid_reproj = (acc.sum_w > 0.0f);
            float reproj_mod = 1.0f;
            uint est_samples = 1u;
            if (valid_reproj)
            {
                float inv_sum_w = 1.0f / acc.sum_w;
                nw0 = w0 * inv_sum_w;
                nw1 = w1 * inv_sum_w;
                nw2 = w2 * inv_sum_w;
                nw3 = w3 * inv_sum_w;
                est_samples = 1u + uint(int(mad(acc.sum_mat, inv_sum_w, 0.5f)));
                reproj_mod = (acc.sum_k * inv_sum_w) * acc.max_norm_reject;
            }

            Texture2D<float4> tex_t1_36 = ResourceDescriptorHeap[min(table_slot(t1_base, 36u), NULL_SLOT)];
            float4 hist36_r = tex_t1_36.GatherRed(s1, prev_gather_uv);
            float4 hist36_g = tex_t1_36.GatherGreen(s1, prev_gather_uv);
            float4 hist36_b = tex_t1_36.GatherBlue(s1, prev_gather_uv);

            float hist_scale = asfloat(shifted_load(cb_t0_152, cb_t0_152_base, 0u));
            float3 hist_base = float3(
                (nw0 > 0.0f ? hist36_r.w * nw0 : 0.0f) + (nw1 > 0.0f ? hist36_r.z * nw1 : 0.0f) + (nw2 > 0.0f ? hist36_r.x * nw2 : 0.0f) + (nw3 > 0.0f ? hist36_r.y * nw3 : 0.0f),
                (nw0 > 0.0f ? hist36_g.w * nw0 : 0.0f) + (nw1 > 0.0f ? hist36_g.z * nw1 : 0.0f) + (nw2 > 0.0f ? hist36_g.x * nw2 : 0.0f) + (nw3 > 0.0f ? hist36_g.y * nw3 : 0.0f),
                (nw0 > 0.0f ? hist36_b.w * nw0 : 0.0f) + (nw1 > 0.0f ? hist36_b.z * nw1 : 0.0f) + (nw2 > 0.0f ? hist36_b.x * nw2 : 0.0f) + (nw3 > 0.0f ? hist36_b.y * nw3 : 0.0f)
            ) * hist_scale;

            Texture2D<float4> tex_t1_28 = ResourceDescriptorHeap[min(table_slot(t1_base, 28u), NULL_SLOT)];
            float4 d28_g = tex_t1_28.GatherGreen(s1, uv);
            float4 c112_512 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 512u, MAX_BYTE)));
            float gfx = min(frac(mad(c112_512.x, uv.x, -0.5f)), asfloat(0x3F7FFFFFu));
            float gfy = min(frac(mad(c112_512.y, uv.y, -0.5f)), asfloat(0x3F7FFFFFu));
            float inv_eps = 1.0f / max(asfloat(0x3A83126Fu), lin_z);

            float gw_x = (abs(d28_g.x - lin_z) * inv_eps < asfloat(0x3D4CCCCDu)) ? ((1.0f - gfx) * gfy) : 0.0f;
            float gw_y = (abs(d28_g.y - lin_z) * inv_eps < asfloat(0x3D4CCCCDu)) ? (gfx * gfy) : 0.0f;
            float gw_z = (abs(d28_g.z - lin_z) * inv_eps < asfloat(0x3D4CCCCDu)) ? (gfx * (1.0f - gfy)) : 0.0f;
            float gw_w = (abs(d28_g.w - lin_z) * inv_eps < asfloat(0x3D4CCCCDu)) ? ((1.0f - gfx) * (1.0f - gfy)) : 0.0f;
            float gw_sum = gw_x + gw_y + gw_z + gw_w;

            float w28 = 1.0f;
            if (gw_sum > 0.0f)
            {
                float4 d28_r = tex_t1_28.GatherRed(s1, uv);
                w28 = (d28_r.x * gw_x + d28_r.y * gw_y + d28_r.z * gw_z + d28_r.w * gw_w) / gw_sum;
            }

            float4 c112_176 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 176u, MAX_BYTE)));
            float c112_208_w = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 208u, MAX_BYTE)).w);

            float w28_4 = pow(saturate(w28), 4.0f) * reproj_mod;
            float avg_col = (nw0 * col0) + (nw1 * col1) + (nw2 * col2) + (nw3 * col3);
            float rough_mod = mad(c112_512.z, r_3bit_norm - 1.0f, 1.0f);

            float inv_diff = 1.0f / (c112_176.z - c112_176.w);
            if (isinf(inv_diff))
                inv_diff = abs(inv_diff);
            float col_diff_w = saturate((abs(r_3bit_norm - avg_col) - c112_176.w) * inv_diff);

            bool use_col_mod = ((gbuf2_y & 23u) != 3u) && valid_reproj && (c112_208_w > 0.0f) && !gbuf1_bit7 && (gbuf2_3 != 5u);
            float var_w = use_col_mod ? (w28_4 * col_diff_w * rough_mod) : reproj_mod;

            float rough_spec_mod = rough_spec;
            if (gbuf2_2 == 1u || gbuf2_3 == 2u)
            {
                float4 c112_400 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 400u, MAX_BYTE)));
                if (c112_400.x > 0.0f)
                    rough_spec_mod = mad(c112_400.y, 1.0f - rough_spec, rough_spec);
            }

            float c112_480_z = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 480u, MAX_BYTE)).z);
            prev_w_factor = rough_spec_mod * c112_480_z;

            if (valid_reproj)
            {
                int scaled_n = int(max(1.0f, var_w * 16.0f * prev_w_factor));
                sample_count = uint(min(scaled_n, int(est_samples)));
            }

            int max_samples = int((gbuf2_2 == 1u || gbuf2_3 == 2u) ? c112_128.z : c112_128.y);
            int capped_n = min(max_samples, int(sample_count));
            alpha = 1.0f - (1.0f / float(capped_n));

            float3 h_c = float3(
                hist_base.r > 1.0f ? sqrt(hist_base.r) : hist_base.r,
                hist_base.g > 1.0f ? sqrt(hist_base.g) : hist_base.g,
                hist_base.b > 1.0f ? sqrt(hist_base.b) : hist_base.b);
            float3 c_c = float3(
                cur_base.r > 1.0f ? sqrt(cur_base.r) : cur_base.r,
                cur_base.g > 1.0f ? sqrt(cur_base.g) : cur_base.g,
                cur_base.b > 1.0f ? sqrt(cur_base.b) : cur_base.b);
            float3 b_c = mad(h_c - c_c, alpha, c_c);
            blended_base = float3(
                b_c.r > 1.0f ? b_c.r * b_c.r : b_c.r,
                b_c.g > 1.0f ? b_c.g * b_c.g : b_c.g,
                b_c.b > 1.0f ? b_c.b * b_c.b : b_c.b);
        }
    }

    float3 out_base = blended_base * inv_exposure;
    if (pack_base)
        uav_out3[px] = asfloat(pack_r9g9b9e5(out_base)).xxxx;
    else
        uav_out2[px] = float4(out_base, 0.0f);

    Texture2D<float4> tex_t1_32 = ResourceDescriptorHeap[min(table_slot(t1_base, 32u), NULL_SLOT)];
    uint mask_32 = asuint(tex_t1_32.Load(int3(px, 0)).y);
    bool flag_bit2 = ((mask_32 >> 2u) & 1u) != 0u;

    float3 m_prev0 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 336u, MAX_BYTE)).xyz);
    float3 m_prev1 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 352u, MAX_BYTE)).xyz);
    float3 m_prev2 = asfloat(cb_t1_112.Load4(min(cb_t1_112_base + 368u, MAX_BYTE)).xyz);
    float2 prev_ndc_re = float2(mad(prev_uv.x, 2.0f, -1.0f), mad(prev_uv.y, -2.0f, 1.0f));
    float3 prev_ray = float3(
        mad(m_prev1.x, prev_ndc_re.x, mad(m_prev1.y, prev_ndc_re.y, m_prev1.z)),
        mad(m_prev0.x, prev_ndc_re.x, mad(m_prev0.y, prev_ndc_re.y, m_prev0.z)),
        mad(m_prev2.x, prev_ndc_re.x, mad(m_prev2.y, prev_ndc_re.y, m_prev2.z))) * neg_max_prev_depth;
    float norm_match_w = saturate((dot(normal, normalize(prev_ray)) - 0.995f) * asfloat(0x4348000Du));

    uav_out4[px] = ((flag_bit2 ? -1.0f : 1.0f) * lin_z).xxxx;

    float2 enc_n = mad(oct_encode(normal), 0.5f, 0.5f);
    uav_out5[px] = float4(enc_n, 0.0f, 0.0f);

    RWTexture2D<float4> uav_t1_68 = ResourceDescriptorHeap[min(table_slot(t1_base, 68u), NULL_SLOT)];
    uint r_2bit = uint(float(gbuf1_4_7) * asfloat(0x3EDB6DB8u));
    uint packed_info = (plane_id << 6u) | (r_2bit << 4u) | min(15u, sample_count);
    uav_t1_68[px] = asfloat(packed_info).xxxx;

    Texture2D<float4> tex_t0_320 = ResourceDescriptorHeap[min(table_slot(t0_base, 320u), NULL_SLOT)];
    uint e_t0_480 = table_slot(t0_base, 480u);
    ByteAddressBuffer cb_t0_480 = cbv_view(e_t0_480);
    uint cb_t0_480_base = cbv_base(e_t0_480);
    bool pack_480 = (cb_t0_480.Load(min(cb_t0_480_base + 672u, MAX_BYTE)) != 0u);

    float luma_scale = tex_t0_320.Load(int3(0, 0, 0)).x * asfloat(cb_t0_480.Load(min(cb_t0_480_base + 144u, MAX_BYTE)));
    float blend_w = (alpha * prev_w_factor) * norm_match_w;

    if (flag_bit2)
    {
        Texture2D<float4> tex_t1_44 = ResourceDescriptorHeap[min(table_slot(t1_base, 44u), NULL_SLOT)];
        float3 cur_a = tex_t1_44.Load(int3(px, 0)).xyz * exposure;
        float3 tm_a = cur_a * (1.0f / mad(luma_scale, rec709_luma(cur_a), 1.0f));

        if (alpha > 0.0f)
        {
            Texture2D<float4> tex_t1_20 = ResourceDescriptorHeap[min(table_slot(t1_base, 20u), NULL_SLOT)];
            float4 h20_r = tex_t1_20.GatherRed(s1, prev_gather_uv);
            float4 h20_g = tex_t1_20.GatherGreen(s1, prev_gather_uv);
            float4 h20_b = tex_t1_20.GatherBlue(s1, prev_gather_uv);
            float hist_scale = asfloat(shifted_load(cb_t0_152, cb_t0_152_base, 0u));

            float3 hist_a = float3(
                (nw0 > 0.0f ? h20_r.w * nw0 : 0.0f) + (nw1 > 0.0f ? h20_r.z * nw1 : 0.0f) + (nw2 > 0.0f ? h20_r.x * nw2 : 0.0f) + (nw3 > 0.0f ? h20_r.y * nw3 : 0.0f),
                (nw0 > 0.0f ? h20_g.w * nw0 : 0.0f) + (nw1 > 0.0f ? h20_g.z * nw1 : 0.0f) + (nw2 > 0.0f ? h20_g.x * nw2 : 0.0f) + (nw3 > 0.0f ? h20_g.y * nw3 : 0.0f),
                (nw0 > 0.0f ? h20_b.w * nw0 : 0.0f) + (nw1 > 0.0f ? h20_b.z * nw1 : 0.0f) + (nw2 > 0.0f ? h20_b.x * nw2 : 0.0f) + (nw3 > 0.0f ? h20_b.y * nw3 : 0.0f)
            ) * hist_scale;

            float tm_hist_scale = 1.0f / mad(luma_scale, rec709_luma(hist_a), 1.0f);
            tm_a = mad(hist_a * tm_hist_scale - tm_a, blend_w, tm_a);
        }

        float3 out_a = (tm_a * (1.0f / mad(-luma_scale, rec709_luma(tm_a), 1.0f))) * inv_exposure;
        if (pack_480)
        {
            RWTexture2D<float4> uav_t1_76 = ResourceDescriptorHeap[min(table_slot(t1_base, 76u), NULL_SLOT)];
            uav_t1_76[px] = asfloat(pack_r9g9b9e5(out_a)).xxxx;
        }
        else
        {
            RWTexture2D<float4> uav_t1_100 = ResourceDescriptorHeap[min(table_slot(t1_base, 100u), NULL_SLOT)];
            uav_t1_100[px] = float4(out_a, 0.0f);
        }
        RWTexture2D<float4> uav_t1_96 = ResourceDescriptorHeap[min(table_slot(t1_base, 96u), NULL_SLOT)];
        uav_t1_96[px] = float4(out_a, 0.0f);
    }

    if ((mask_32 & 8u) == 0u)
    {
        if (pack_480)
            uav_out0[px] = 0.0f;
        else
            uav_out1[px] = 0.0f;
    }
    else
    {
        Texture2D<float4> tex_t1_12 = ResourceDescriptorHeap[min(table_slot(t1_base, 12u), NULL_SLOT)];
        float3 cur_b = tex_t1_12.Load(int3(px, 0)).xyz * exposure;
        float3 out_b_lin = cur_b;

        if (alpha > 0.0f)
        {
            Texture2D<float4> tex_t1_52 = ResourceDescriptorHeap[min(table_slot(t1_base, 52u), NULL_SLOT)];
            float4 h52_g = tex_t1_52.GatherGreen(s1, prev_gather_uv);
            float4 h52_r = tex_t1_52.GatherRed(s1, prev_gather_uv);
            float4 h52_b = tex_t1_52.GatherBlue(s1, prev_gather_uv);

            float4 sum_52 = h52_g + h52_r + h52_b;
            float wb_w = (sum_52.w > 0.0f) ? nw0 : 0.0f;
            float wb_z = (sum_52.z > 0.0f) ? nw1 : 0.0f;
            float wb_x = (sum_52.x > 0.0f) ? nw2 : 0.0f;
            float wb_y = (sum_52.y > 0.0f) ? nw3 : 0.0f;
            float inv_wb = 1.0f / (wb_w + wb_z + wb_x + wb_y);

            float3 avg_b = float3(
                ((wb_z > 0.0f ? h52_r.z * wb_z : 0.0f) + (wb_w > 0.0f ? h52_r.w * wb_w : 0.0f) + (wb_y > 0.0f ? h52_r.y * wb_y : 0.0f) + (wb_x > 0.0f ? h52_r.x * wb_x : 0.0f)) * inv_wb,
                ((wb_z > 0.0f ? h52_g.z * wb_z : 0.0f) + (wb_w > 0.0f ? h52_g.w * wb_w : 0.0f) + (wb_y > 0.0f ? h52_g.y * wb_y : 0.0f) + (wb_x > 0.0f ? h52_g.x * wb_x : 0.0f)) * inv_wb,
                ((wb_z > 0.0f ? h52_b.z * wb_z : 0.0f) + (wb_w > 0.0f ? h52_b.w * wb_w : 0.0f) + (wb_y > 0.0f ? h52_b.y * wb_y : 0.0f) + (wb_x > 0.0f ? h52_b.x * wb_x : 0.0f)) * inv_wb);

            float3 tm_b = cur_b * (1.0f / mad(luma_scale, rec709_luma(cur_b), 1.0f));
            if (avg_b.r > 0.0f || avg_b.g > 0.0f || avg_b.b > 0.0f)
            {
                float hist_scale = asfloat(shifted_load(cb_t0_152, cb_t0_152_base, 0u));
                float3 hist_b = avg_b * hist_scale;
                float tm_hist_b_scale = 1.0f / mad(luma_scale, rec709_luma(hist_b), 1.0f);
                tm_b = mad(hist_b * tm_hist_b_scale - tm_b, blend_w, tm_b);
            }

            out_b_lin = tm_b * (1.0f / mad(-luma_scale, rec709_luma(tm_b), 1.0f));
        }

        float3 out_b = out_b_lin * inv_exposure;
        if (pack_480)
            uav_out0[px] = asfloat(pack_r9g9b9e5(out_b)).xxxx;
        else
            uav_out1[px] = float4(out_b, 0.0f);
    }

    if (((px.x | px.y) & 1u) == 0u)
    {
        uint2 hpx = px >> 1u;
        Texture2D<float4> tex_t1_48 = ResourceDescriptorHeap[min(table_slot(t1_base, 48u), NULL_SLOT)];
        float3 cur_h = unpack_rgb655(asuint(tex_t1_48.Load(int3(hpx, 0)).x));

        float2 uv_sat = saturate(prev_uv);
        if (uv_sat.x == prev_uv.x && uv_sat.y == prev_uv.y)
        {
            uint2 rpx = uint2(round(0.5f * prev_px_center));
            Texture2D<float4> tex_t1_40 = ResourceDescriptorHeap[min(table_slot(t1_base, 40u), NULL_SLOT)];
            float3 prev_h = unpack_rgb655(asuint(tex_t1_40.Load(int3(rpx, 0)).x));
            cur_h = mad(prev_h - cur_h, alpha, cur_h);
        }

        uint q0 = uint(saturate(cur_h.r) * 63.0f);
        uint q1 = uint(saturate(cur_h.g) * 31.0f);
        uint q2 = uint(saturate(cur_h.b) * 31.0f);
        uint packed16 = (q2 << 11u) | (q1 << 6u) | q0;

        RWTexture2D<float4> uav_t1_104 = ResourceDescriptorHeap[min(table_slot(t1_base, 104u), NULL_SLOT)];
        uav_t1_104[hpx] = asfloat(packed16).xxxx;
    }
}
