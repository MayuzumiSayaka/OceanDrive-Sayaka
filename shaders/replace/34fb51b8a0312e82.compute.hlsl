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

static const uint HEAP_VIEW_SLOT = 606783u;

uint table_slot(uint base, uint off)
{
    return table_lists.Load(base + off);
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[(e >> 31u) != 0u ? HEAP_VIEW_SLOT : e];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(e << 2u);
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
    float3 c = min(max(rgb, 0.0f), 65408.0f);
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

struct TapAccum
{
    float sum_w;
    float sum_k;
    float sum_mat;
    float sum_col;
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
    bool plane_12,
    float3 normal,
    float norm_thresh,
    float norm_bias,
    float motion_w1,
    inout TapAccum acc,
    out float out_w)
{
    out_w = 0.0f;

    if (tap_xy.x < 0 || tap_xy.y < 0 || tap_xy.x >= max_xy.x || tap_xy.y >= max_xy.y || tap_depth_abs == 0.0f)
        return;

    float depth_diff = tap_depth_abs - lin_z;
    float plane_dist = depth_diff + plane_bias;
    float rel_depth = min(abs(depth_diff), abs(plane_dist)) * inv_denom;
    float depth_w = saturate(rel_depth * depth_thresh_scale);
    float combined_reject = ((tap_gbuf >> 6u) == plane_id) ? depth_w : 1.0f;

    if (norm_thresh > 0.0f)
    {
        float3 tap_n = oct_decode(mad(float2(tap_nx_enc, tap_ny_enc), 2.0f, -1.0f));
        float ndot = dot(tap_n, normal);
        if (plane_12)
            acc.max_norm_reject = max(acc.max_norm_reject, saturate(100.0f * (norm_bias + ndot)));
        else
            acc.max_norm_reject = 1.0f;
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
    acc.sum_col += w * float((tap_gbuf >> 4u) & 3u);
    out_w = w;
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
    float4 c112_16 = asfloat(cb_t1_112.Load4(cb_t1_112_base + 16u));

    float max_x_f = c112_16.x - 1.0f;
    float max_y_f = c112_16.y - 1.0f;
    if (fpx.x > max_x_f || fpx.y > max_y_f)
        return;

    Texture2D<float4> tex_depth = ResourceDescriptorHeap[table_slot(t0_base, 344u)];
    float depth_f = tex_depth.Load(int3(px, 0)).x;

    uint e_t1_0 = table_slot(t1_base, 0u);
    ByteAddressBuffer cb_t1_0 = cbv_view(e_t1_0);
    uint cb_t1_0_base = cbv_shifted_base(e_t1_0);

    uint4 c112_32 = cb_t1_112.Load4(cb_t1_112_base + 32u);
    bool pack_base = (c112_32.w != 0u);

    bool early_clear = (depth_f == 0.0f);
    if (!early_clear)
    {
        uint e_t0_492 = table_slot(t0_base, 492u);
        uint2 c492_2520 = cbv_view(e_t0_492).Load2(cbv_base(e_t0_492) + 2520u);
        if (c492_2520.x != 0u && c492_2520.y != 0u)
        {
            Texture2D<float4> tex_tile = ResourceDescriptorHeap[table_slot(t0_base, 224u)];
            early_clear = (asuint(tex_tile.Load(int3(px >> 4u, 0)).x) != 0u);
        }
    }

    if (early_clear)
    {
        RWTexture2D<float4> uav_base = ResourceDescriptorHeap[table_slot(t1_base, pack_base ? 92u : 88u)];
        RWTexture2D<float4> uav_sec  = ResourceDescriptorHeap[table_slot(t1_base, pack_base ? 80u : 84u)];
        RWTexture2D<float4> uav_out4 = ResourceDescriptorHeap[table_slot(t1_base, 64u)];
        RWTexture2D<float4> uav_out5 = ResourceDescriptorHeap[table_slot(t1_base, 72u)];
        float v56 = asfloat(cb_t1_0.Load(cb_t1_0_base + 56u));
        uav_base[px] = 0.0f;
        uav_sec[px] = 0.0f;
        uav_out4[px] = v56.xxxx;
        uav_out5[px] = 0.0f;
        return;
    }

    float2 uv = saturate((fpx + 0.5f) * c112_16.zw);

    uint4 t1_24_36 = table_lists.Load4(t1_base + 24u); // x=t1_24(24), y=t1_28(28), z=t1_32(32), w=t1_36(36)
    Texture2D<float4> tex_t1_8   = ResourceDescriptorHeap[table_slot(t1_base, 8u)];
    Texture2D<float4> tex_t1_24  = ResourceDescriptorHeap[t1_24_36.x];
    Texture2D<float4> tex_t0_232 = ResourceDescriptorHeap[table_slot(t0_base, 232u)];
    Texture2D<float4> tex_t1_60  = ResourceDescriptorHeap[table_slot(t1_base, 60u)];

    float3 t1_8_rgb = tex_t1_8.Load(int3(px, 0)).xyz;
    uint gbuf1 = asuint(tex_t1_24.Load(int3(px, 0)).x);
    uint gbuf2_y = asuint(tex_t0_232.Load(int3(px, 0)).y);

    uint e_t0_92 = table_slot(t0_base, 92u);
    float2 exposure_pair = asfloat(cbv_view(e_t0_92).Load2(cbv_shifted_base(e_t0_92)));
    float exposure = exposure_pair.x;
    float inv_exposure = exposure_pair.y;

    float3 cur_base = tex_t1_60.Load(int3(px, 0)).xyz * exposure;

    float2 c0_8_xy = asfloat(cb_t1_0.Load2(cb_t1_0_base + 8u));
    float lin_z = c0_8_xy.x * (1.0f / ((c0_8_xy.y + 1.0f) - depth_f));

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

    float2 mv_scale = asfloat(cb_t1_0.Load2(cb_t1_0_base + 76u));
    Texture2D<float4> tex_mv = ResourceDescriptorHeap[table_slot(t0_base, 260u)];
    float2 mv = tex_mv.SampleLevel(s0, uv, 0.0f).xy;
    float2 prev_uv = mad(mv_scale, mv, uv);
    float2 prev_px_center = mad(c112_16.xy, prev_uv, -0.5f);
    float2 prev_gather_uv = (floor(prev_px_center) + 1.0f) * c112_16.zw;

    float3 blended_base = cur_base;
    float4 nw = 0.0f;
    float alpha = 0.0f;
    float prev_w_factor = 1.0f;
    uint sample_count = 1u;
    float neg_max_prev_depth = -0.0f;
    float hist_scale = 0.0f;

    if (c112_32.x != 0u)
    {
        float2 prev_ndc = float2(mad(prev_uv.x, 2.0f, -1.0f), mad(prev_uv.y, -2.0f, 1.0f));
        if (abs(prev_ndc.x) < 1.0f && abs(prev_ndc.y) < 1.0f)
        {
            float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f));
            float4 c0_16 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 16u));
            float4 c0_32 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 32u));
            float  c0_48 = asfloat(cb_t1_0.Load(cb_t1_0_base + 48u));
            float3 ray_dir = float3(
                mad(c0_16.x, ndc.x, mad(c0_16.y, ndc.y, c0_16.z)),
                mad(c0_32.z, ndc.x, mad(c0_32.w, ndc.y, c0_48)),
                mad(c0_16.w, ndc.x, mad(c0_32.x, ndc.y, c0_32.y)));
            float3 view_pos = ray_dir * lin_z;

            uint e_t1_108 = table_slot(t1_base, 108u);
            ByteAddressBuffer cb_t1_108 = cbv_view(e_t1_108);
            uint cb_t1_108_base = cbv_base(e_t1_108);
            float4 m0 = asfloat(cb_t1_108.Load4(cb_t1_108_base + 416u));
            float4 m1 = asfloat(cb_t1_108.Load4(cb_t1_108_base + 432u));
            float4 m2 = asfloat(cb_t1_108.Load4(cb_t1_108_base + 448u));
            float4 m3 = asfloat(cb_t1_108.Load4(cb_t1_108_base + 464u));

            float3 reproj_clip = m0.xyw * view_pos.x + m1.xyw * view_pos.y + m2.xyw * view_pos.z + m3.xyw;
            float2 reproj_ndc = reproj_clip.xy * (1.0f / reproj_clip.z);
            float2 duv = float2(
                mad(-0.5f, reproj_ndc.x, prev_uv.x - 0.5f),
                prev_uv.y - mad(reproj_ndc.y, -0.5f, 0.5f));
            float motion_dist = length(duv);
            float motion_w1 = saturate(motion_dist * asfloat(0x4479FFFFu));
            float motion_w2 = saturate(motion_dist * 250.0f);

            float2 c112_264 = asfloat(cb_t1_112.Load2(cb_t1_112_base + 264u));
            float depth_thresh_scale = (motion_w1 > 0.5f)
                ? c112_264.x
                : asfloat(cb_t1_112.Load(cb_t1_112_base + 124u));
            float norm_thresh = asfloat(cb_t1_112.Load(cb_t1_112_base + 140u));

            Texture2D<float4> tex_prev_depth = ResourceDescriptorHeap[table_slot(t1_base, 4u)];
            Texture2D<float4> tex_prev_norm = ResourceDescriptorHeap[table_slot(t1_base, 56u)];
            Texture2D<float4> tex_prev_gbuf = ResourceDescriptorHeap[table_slot(t1_base, 16u)];

            float4 prev_depths = abs(tex_prev_depth.GatherRed(s0, prev_gather_uv));
            float4 prev_nx_g = tex_prev_norm.GatherRed(s0, prev_gather_uv);
            float4 prev_ny_g = tex_prev_norm.GatherGreen(s0, prev_gather_uv);
            uint4 prev_gbufs = asuint(tex_prev_gbuf.GatherRed(s0, prev_gather_uv));

            float max_prev_depth = max(max(prev_depths.w, prev_depths.z), max(prev_depths.x, prev_depths.y));
            neg_max_prev_depth = -max_prev_depth;

            float fx = min(frac(prev_px_center.x), asfloat(0x3F7FFFFFu));
            float fy = min(frac(prev_px_center.y), asfloat(0x3F7FFFFFu));
            float ifx = 1.0f - fx;
            float ify = 1.0f - fy;

            int2 ipx0 = int2(prev_px_center);
            int2 max_xy = int2(int(max_x_f), int(max_y_f));
            float inv_denom = 1.0f / max(asfloat(0x3727C5ACu), lin_z);
            bool plane_12 = (plane_id - 1u) < 2u;
            float norm_bias = asfloat(0x3C23D70Au) - norm_thresh * motion_w2;

            TapAccum acc = { 0.0f, 0.0f, 0.0f, 0.0f, 0.0f };
            float w0, w1, w2, w3;

            eval_reproj_tap(ipx0 + int2(0, 0), max_xy, prev_depths.w, prev_nx_g.w, prev_ny_g.w, prev_gbufs.w,
                ifx * ify, lin_z, inv_denom, depth_thresh_scale, c112_264.y, plane_id, plane_12, normal, norm_thresh, norm_bias, motion_w1, acc, w0);
            eval_reproj_tap(ipx0 + int2(1, 0), max_xy, prev_depths.z, prev_nx_g.z, prev_ny_g.z, prev_gbufs.z,
                fx * ify, lin_z, inv_denom, depth_thresh_scale, c112_264.y, plane_id, plane_12, normal, norm_thresh, norm_bias, motion_w1, acc, w1);
            eval_reproj_tap(ipx0 + int2(0, 1), max_xy, prev_depths.x, prev_nx_g.x, prev_ny_g.x, prev_gbufs.x,
                ifx * fy, lin_z, inv_denom, depth_thresh_scale, c112_264.y, plane_id, plane_12, normal, norm_thresh, norm_bias, motion_w1, acc, w2);
            eval_reproj_tap(ipx0 + int2(1, 1), max_xy, prev_depths.y, prev_nx_g.y, prev_ny_g.y, prev_gbufs.y,
                fx * fy, lin_z, inv_denom, depth_thresh_scale, c112_264.y, plane_id, plane_12, normal, norm_thresh, norm_bias, motion_w1, acc, w3);

            if (acc.sum_w > 0.0f)
            {
                float inv_sum_w = 1.0f / acc.sum_w;
                nw = float4(w2, w3, w1, w0) * inv_sum_w;
                uint est_samples = 1u + uint(int(mad(acc.sum_mat, inv_sum_w, 0.5f)));
                float reproj_mod = (acc.sum_k * inv_sum_w) * acc.max_norm_reject;
                float avg_col = (acc.sum_col * inv_sum_w) * asfloat(0x3EAAAAABu);

                Texture2D<float4> tex_t1_36 = ResourceDescriptorHeap[t1_24_36.w];
                float4 hist36_r = tex_t1_36.GatherRed(s1, prev_gather_uv);
                float4 hist36_g = tex_t1_36.GatherGreen(s1, prev_gather_uv);
                float4 hist36_b = tex_t1_36.GatherBlue(s1, prev_gather_uv);

                uint e_t0_152 = table_slot(t0_base, 152u);
                hist_scale = asfloat(cbv_view(e_t0_152).Load(cbv_shifted_base(e_t0_152)));
                float3 hist_base = float3(
                    dot(hist36_r, nw),
                    dot(hist36_g, nw),
                    dot(hist36_b, nw)) * hist_scale;

                Texture2D<float4> tex_t1_28 = ResourceDescriptorHeap[t1_24_36.y];
                float4 d28_g = tex_t1_28.GatherGreen(s1, uv);
                float3 c112_512 = asfloat(cb_t1_112.Load3(cb_t1_112_base + 512u));
                float gfx = min(frac(mad(c112_512.x, uv.x, -0.5f)), asfloat(0x3F7FFFFFu));
                float gfy = min(frac(mad(c112_512.y, uv.y, -0.5f)), asfloat(0x3F7FFFFFu));
                float inv_eps = 1.0f / max(asfloat(0x3A83126Fu), lin_z);

                float4 gw = select(abs(d28_g - lin_z) * inv_eps < asfloat(0x3D4CCCCDu),
                    float4((1.0f - gfx) * gfy, gfx * gfy, gfx * (1.0f - gfy), (1.0f - gfx) * (1.0f - gfy)),
                    0.0f);
                float gw_sum = dot(gw, 1.0f);

                float w28 = 1.0f;
                if (gw_sum > 0.0f)
                {
                    float4 d28_r = tex_t1_28.GatherRed(s1, uv);
                    w28 = dot(d28_r, gw) / gw_sum;
                }

                float c112_208_w = asfloat(cb_t1_112.Load(cb_t1_112_base + 220u));
                float var_w = reproj_mod;
                if (((gbuf2_y & 23u) != 3u) && (c112_208_w > 0.0f) && !gbuf1_bit7 && (gbuf2_3 != 5u))
                {
                    float2 c112_184 = asfloat(cb_t1_112.Load2(cb_t1_112_base + 184u));
                    float w28_s = saturate(w28);
                    float w28_2 = w28_s * w28_s;
                    float w28_4 = (w28_2 * w28_2) * reproj_mod;
                    float rough_mod = mad(c112_512.z, r_3bit_norm - 1.0f, 1.0f);
                    float inv_diff = (c112_184.x == c112_184.y) ? asfloat(0x7F800000u) : (1.0f / (c112_184.x - c112_184.y));
                    float col_diff_w = saturate((abs(r_3bit_norm - avg_col) - c112_184.y) * inv_diff);
                    var_w = w28_4 * col_diff_w * rough_mod;
                }

                float rough_spec_mod = rough_spec;
                if (gbuf2_2 == 1u || gbuf2_3 == 2u)
                {
                    float2 c112_400 = asfloat(cb_t1_112.Load2(cb_t1_112_base + 400u));
                    if (c112_400.x > 0.0f)
                        rough_spec_mod = mad(c112_400.y, 1.0f - rough_spec, rough_spec);
                }

                float c112_480_z = asfloat(cb_t1_112.Load(cb_t1_112_base + 488u));
                prev_w_factor = rough_spec_mod * c112_480_z;

                int scaled_n = int(max(1.0f, var_w * 16.0f * prev_w_factor));
                sample_count = uint(min(scaled_n, int(est_samples)));

                uint2 max_samples_pair = cb_t1_112.Load2(cb_t1_112_base + 132u);
                int max_samples = int((gbuf2_2 == 1u || gbuf2_3 == 2u) ? max_samples_pair.y : max_samples_pair.x);
                int capped_n = min(max_samples, int(sample_count));
                alpha = 1.0f - (1.0f / float(capped_n));

                float3 h_c = select(hist_base > 1.0f, sqrt(hist_base), hist_base);
                float3 c_c = select(cur_base > 1.0f, sqrt(cur_base), cur_base);
                float3 b_c = mad(h_c - c_c, alpha, c_c);
                blended_base = select(b_c > 1.0f, b_c * b_c, b_c);
            }
        }
    }

    float3 out_base = blended_base * inv_exposure;
    RWTexture2D<float4> uav_base = ResourceDescriptorHeap[table_slot(t1_base, pack_base ? 92u : 88u)];
    uav_base[px] = pack_base ? asfloat(pack_r9g9b9e5(out_base)).xxxx : float4(out_base, 0.0f);

    Texture2D<float4> tex_t1_32 = ResourceDescriptorHeap[t1_24_36.z];
    uint mask_32 = asuint(tex_t1_32.Load(int3(px, 0)).y);
    bool flag_bit2 = ((mask_32 >> 2u) & 1u) != 0u;
    bool mask_bit3 = ((mask_32 & 8u) != 0u);

    uint4 uav_grp1 = table_lists.Load4(t1_base + 64u);
    RWTexture2D<float4> uav_out4 = ResourceDescriptorHeap[uav_grp1.x];
    RWTexture2D<float4> uav_t1_68 = ResourceDescriptorHeap[uav_grp1.y];
    RWTexture2D<float4> uav_out5 = ResourceDescriptorHeap[uav_grp1.z];

    uav_out4[px] = ((flag_bit2 ? -1.0f : 1.0f) * lin_z).xxxx;

    float2 enc_n = mad(oct_encode(normal), 0.5f, 0.5f);
    uav_out5[px] = float4(enc_n, 0.0f, 0.0f);

    uint r_2bit = uint(float(gbuf1_4_7) * asfloat(0x3EDB6DB8u));
    uint packed_info = (plane_id << 6u) | (r_2bit << 4u) | min(15u, sample_count);
    uav_t1_68[px] = asfloat(packed_info).xxxx;

    uint e_t0_480 = table_slot(t0_base, 480u);
    ByteAddressBuffer cb_t0_480 = cbv_view(e_t0_480);
    uint cb_t0_480_base = cbv_base(e_t0_480);
    bool pack_480 = (cb_t0_480.Load(cb_t0_480_base + 672u) != 0u);

    float luma_scale = 0.0f;
    float blend_w = 0.0f;
    if (flag_bit2 || (mask_bit3 && alpha > 0.0f))
    {
        Texture2D<float4> tex_t0_320 = ResourceDescriptorHeap[table_slot(t0_base, 320u)];
        luma_scale = tex_t0_320.Load(int3(0, 0, 0)).x * asfloat(cb_t0_480.Load(cb_t0_480_base + 144u));

        if (alpha > 0.0f)
        {
            float3 m_prev0 = asfloat(cb_t1_112.Load3(cb_t1_112_base + 336u));
            float3 m_prev1 = asfloat(cb_t1_112.Load3(cb_t1_112_base + 352u));
            float3 m_prev2 = asfloat(cb_t1_112.Load3(cb_t1_112_base + 368u));
            float2 prev_ndc_re = float2(mad(prev_uv.x, 2.0f, -1.0f), mad(prev_uv.y, -2.0f, 1.0f));
            float3 prev_ray = float3(
                mad(m_prev1.x, prev_ndc_re.x, mad(m_prev1.y, prev_ndc_re.y, m_prev1.z)),
                mad(m_prev0.x, prev_ndc_re.x, mad(m_prev0.y, prev_ndc_re.y, m_prev0.z)),
                mad(m_prev2.x, prev_ndc_re.x, mad(m_prev2.y, prev_ndc_re.y, m_prev2.z))) * neg_max_prev_depth;
            float norm_match_w = saturate((dot(normal, normalize(prev_ray)) - 0.995f) * asfloat(0x4348000Du));
            blend_w = (alpha * prev_w_factor) * norm_match_w;
        }
    }

    if (flag_bit2)
    {
        Texture2D<float4> tex_t1_44 = ResourceDescriptorHeap[table_slot(t1_base, 44u)];
        float3 cur_a = tex_t1_44.Load(int3(px, 0)).xyz * exposure;
        float3 tm_a = cur_a * (1.0f / mad(luma_scale, rec709_luma(cur_a), 1.0f));

        if (alpha > 0.0f)
        {
            Texture2D<float4> tex_t1_20 = ResourceDescriptorHeap[table_slot(t1_base, 20u)];
            float4 h20_r = tex_t1_20.GatherRed(s1, prev_gather_uv);
            float4 h20_g = tex_t1_20.GatherGreen(s1, prev_gather_uv);
            float4 h20_b = tex_t1_20.GatherBlue(s1, prev_gather_uv);

            float3 hist_a = float3(
                dot(h20_r, nw),
                dot(h20_g, nw),
                dot(h20_b, nw)) * hist_scale;

            float tm_hist_scale = 1.0f / mad(luma_scale, rec709_luma(hist_a), 1.0f);
            tm_a = mad(hist_a * tm_hist_scale - tm_a, blend_w, tm_a);
        }

        float3 out_a = (tm_a * (1.0f / mad(-luma_scale, rec709_luma(tm_a), 1.0f))) * inv_exposure;
        RWTexture2D<float4> uav_a_pack = ResourceDescriptorHeap[pack_480 ? uav_grp1.w : table_slot(t1_base, 100u)];
        uav_a_pack[px] = pack_480 ? asfloat(pack_r9g9b9e5(out_a)).xxxx : float4(out_a, 0.0f);

        RWTexture2D<float4> uav_t1_96 = ResourceDescriptorHeap[table_slot(t1_base, 96u)];
        uav_t1_96[px] = float4(out_a, 0.0f);
    }

    float4 val_b = 0.0f;
    if (mask_bit3)
    {
        Texture2D<float4> tex_t1_12 = ResourceDescriptorHeap[table_slot(t1_base, 12u)];
        float3 cur_b = tex_t1_12.Load(int3(px, 0)).xyz * exposure;
        float3 out_b_lin = cur_b;

        if (alpha > 0.0f)
        {
            Texture2D<float4> tex_t1_52 = ResourceDescriptorHeap[table_slot(t1_base, 52u)];
            float4 h52_g = tex_t1_52.GatherGreen(s1, prev_gather_uv);
            float4 h52_r = tex_t1_52.GatherRed(s1, prev_gather_uv);
            float4 h52_b = tex_t1_52.GatherBlue(s1, prev_gather_uv);

            float4 wb = select((h52_g + h52_r + h52_b) > 0.0f, nw, 0.0f);
            float wb_sum = dot(wb, 1.0f);

            float3 tm_b = cur_b * (1.0f / mad(luma_scale, rec709_luma(cur_b), 1.0f));
            if (wb_sum > 0.0f)
            {
                float inv_wb = 1.0f / wb_sum;
                float3 avg_b = float3(
                    dot(h52_r, wb),
                    dot(h52_g, wb),
                    dot(h52_b, wb)) * inv_wb;
                if (any(avg_b > 0.0f))
                {
                    float3 hist_b = avg_b * hist_scale;
                    float tm_hist_b_scale = 1.0f / mad(luma_scale, rec709_luma(hist_b), 1.0f);
                    tm_b = mad(hist_b * tm_hist_b_scale - tm_b, blend_w, tm_b);
                }
            }

            out_b_lin = tm_b * (1.0f / mad(-luma_scale, rec709_luma(tm_b), 1.0f));
        }

        float3 out_b = out_b_lin * inv_exposure;
        val_b = pack_480 ? asfloat(pack_r9g9b9e5(out_b)).xxxx : float4(out_b, 0.0f);
    }
    RWTexture2D<float4> uav_b = ResourceDescriptorHeap[table_slot(t1_base, pack_480 ? 80u : 84u)];
    uav_b[px] = val_b;

    if (((px.x | px.y) & 1u) == 0u)
    {
        uint2 hpx = px >> 1u;
        Texture2D<float4> tex_t1_48 = ResourceDescriptorHeap[table_slot(t1_base, 48u)];
        float3 cur_h = unpack_rgb655(asuint(tex_t1_48.Load(int3(hpx, 0)).x));

        float2 uv_sat = saturate(prev_uv);
        if (uv_sat.x == prev_uv.x && uv_sat.y == prev_uv.y)
        {
            uint2 rpx = uint2(round(0.5f * prev_px_center));
            Texture2D<float4> tex_t1_40 = ResourceDescriptorHeap[table_slot(t1_base, 40u)];
            float3 prev_h = unpack_rgb655(asuint(tex_t1_40.Load(int3(rpx, 0)).x));
            cur_h = mad(prev_h - cur_h, alpha, cur_h);
        }

        uint q0 = uint(saturate(cur_h.r) * 63.0f);
        uint q1 = uint(saturate(cur_h.g) * 31.0f);
        uint q2 = uint(saturate(cur_h.b) * 31.0f);
        uint packed16 = (q2 << 11u) | (q1 << 6u) | q0;

        RWTexture2D<float4> uav_t1_104 = ResourceDescriptorHeap[table_slot(t1_base, 104u)];
        uav_t1_104[hpx] = asfloat(packed16).xxxx;
    }
}
