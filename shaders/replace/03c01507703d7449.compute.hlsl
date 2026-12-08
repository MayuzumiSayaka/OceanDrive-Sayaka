// 03c01507703d7449, compute: Depth-of-field bokeh/foreground-background gather filter.
// [numthreads(8, 8, 1)], one 8x8 tile per threadgroup (g = group.x + ud[1].z).
//
// Native SM 6.6 replacement:
// - Eliminates WaveReadLaneFirst on already-uniform tile load, legacy_mul zero/NaN select bloat,
//   and 4096-pass count_iteration loop guards on bounded loops.
// - Hoists all t252 (table_lists), t253 (view_shifts), and CBV loads once per scope.
// - Unifies the duplicated sample-accumulation and Shirley-Chiu disk-sampling paths, and merges
//   the 3 unrolled concentric-ring loops in the small-CoC path into a single indexed loop.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = table A, ud[1].y = table B, ud[1].z = group base)
// - s0 space0: immediate sampler (linear/point clamp)
// - t252, t253 space1: descriptor table lists, view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

// Concentric ring offsets (8 + 16 + 24 = 48 samples) for max_tile_coc <= 8.0f.
static const float2 RING_OFFSETS[48] =
{
    float2(asfloat(0xBE715BDDu), asfloat(0xBE715BDDu)),
    float2(0.0f, asfloat(0xBEAAAA9Fu)),
    float2(asfloat(0xBEAAAA9Fu), 0.0f),
    float2(-0.0f, asfloat(0x3EAAAA9Fu)),
    float2(asfloat(0x3E715BDDu), asfloat(0xBE715BDDu)),
    float2(asfloat(0xBE715BDDu), asfloat(0x3E715BDDu)),
    float2(asfloat(0x3EAAAA9Fu), 0.0f),
    float2(asfloat(0x3E715BDDu), asfloat(0x3E715BDDu)),
    float2(asfloat(0x3EF15BFFu), asfloat(0xBEF15BDDu)),
    float2(asfloat(0xBE829F5Au), asfloat(0x3F1DACEFu)),
    float2(asfloat(0xBEF15BDDu), asfloat(0x3EF15BDDu)),
    float2(asfloat(0x3F1DACEFu), asfloat(0x3E829F5Au)),
    float2(asfloat(0xBEF15BFFu), asfloat(0xBEF15BDDu)),
    float2(asfloat(0xBE829F5Au), asfloat(0xBF1DACEFu)),
    float2(0.0f, asfloat(0xBF2AAAB0u)),
    float2(asfloat(0x3E829F5Au), asfloat(0xBF1DACEFu)),
    float2(asfloat(0xBF1DACEFu), asfloat(0x3E829F5Au)),
    float2(asfloat(0x3F2AAAB0u), 0.0f),
    float2(asfloat(0xBF2AAAB0u), 0.0f),
    float2(asfloat(0xBF1DACEFu), asfloat(0xBE829F5Au)),
    float2(asfloat(0x3F1DACEFu), asfloat(0xBE829F5Au)),
    float2(-0.0f, asfloat(0x3F2AAAB0u)),
    float2(asfloat(0x3E829F5Au), asfloat(0x3F1DACEFu)),
    float2(asfloat(0x3EF15BDDu), asfloat(0x3EF15BFFu)),
    float2(asfloat(0xBF7746EDu), asfloat(0xBE8483EDu)),
    float2(asfloat(0x3F7746EDu), asfloat(0xBE8483EDu)),
    float2(asfloat(0xBF3504F7u), asfloat(0x3F3504F7u)),
    float2(asfloat(0xBE8483EDu), asfloat(0x3F7746EDu)),
    float2(asfloat(0x3F3504F7u), asfloat(0xBF3504F7u)),
    float2(asfloat(0xBF5DB3D0u), -0.5f),
    float2(0.5f, asfloat(0xBF5DB3D0u)),
    float2(asfloat(0x3E8483EDu), asfloat(0xBF7746EDu)),
    float2(0.0f, -1.0f),
    float2(asfloat(0x3F7746EDu), asfloat(0x3E8483EDu)),
    float2(asfloat(0xBF5DB3D0u), 0.5f),
    float2(asfloat(0xBE8483EDu), asfloat(0xBF7746EDu)),
    float2(-0.5f, asfloat(0xBF5DB3D0u)),
    float2(-1.0f, 0.0f),
    float2(asfloat(0x3F5DB3D0u), -0.5f),
    float2(1.0f, 0.0f),
    float2(asfloat(0x3F5DB3D0u), 0.5f),
    float2(asfloat(0xBF3504F7u), asfloat(0xBF3504F7u)),
    float2(-0.5f, asfloat(0x3F5DB3D0u)),
    float2(asfloat(0xBF7746EDu), asfloat(0x3E8483EDu)),
    float2(-0.0f, 1.0f),
    float2(asfloat(0x3E8483EDu), asfloat(0x3F7746EDu)),
    float2(0.5f, asfloat(0x3F5DB3D0u)),
    float2(asfloat(0x3F3504F7u), asfloat(0x3F3504F7u)),
};

static const float RING_SCALES[7] = { 1.0f, 3.0f, 1.5f, 1.5f, 1.5f, 1.5f, 1.0f };

uint table_entry(uint table_base, uint off)
{
    return table_lists.Load(min(((table_base + off) >> 5u) << 2u, MAX_BYTE));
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
    uint at = off + base;
    return v.Load(min(at < base ? off : at, MAX_BYTE));
}

struct AccState
{
    float3 bg_rgb;
    float  bg_w;
    float  bg_ring_w;
    float  bg_coc;

    float3 fg_rgb;
    float  fg_w;
    float  fg_ring_w;
    float  fg_coc;

    float3 mid_rgb;
    float  mid_w;
    float  mid_ring_w;
    float  mid_coc;
};

AccState init_acc()
{
    AccState acc;
    acc.bg_rgb = 0.0f;
    acc.bg_w = 0.0f;
    acc.bg_ring_w = 0.0f;
    acc.bg_coc = 0.0f;
    acc.fg_rgb = 0.0f;
    acc.fg_w = 0.0f;
    acc.fg_ring_w = 0.0f;
    acc.fg_coc = 0.0f;
    acc.mid_rgb = 0.0f;
    acc.mid_w = 0.0f;
    acc.mid_ring_w = 0.0f;
    acc.mid_coc = 0.0f;
    return acc;
}

void accum_sample(
    inout AccState acc,
    float4 s,
    float dist,
    bool far_mode,
    float coc_limit,
    float inv_coc_range,
    float center_coc_lo,
    float center_coc_hi)
{
    float coc = s.a;
    if (abs(coc) < dist)
        return;

    bool is_fg;
    bool is_in_range;
    if (far_mode)
    {
        is_fg = (coc < center_coc_lo);
        is_in_range = (coc >= center_coc_lo) && (coc <= center_coc_hi);
    }
    else
    {
        is_fg = (coc < -1.0f);
        is_in_range = (abs(coc) <= coc_limit);
    }

    float w_mid = 0.0f;
    float w_ring = saturate(asfloat(0x3F350481u) / max(asfloat(0x3F350481u), coc * coc));
    if (is_in_range)
    {
        w_mid = far_mode ? 1.0f : saturate(1.0f - (abs(coc) - 1.0f) * inv_coc_range);
        acc.mid_coc = mad(w_mid, coc, acc.mid_coc);
        acc.mid_ring_w = mad(w_ring, w_mid, acc.mid_ring_w);
    }

    float w_out = saturate(1.0f - w_mid);
    float w_out_ring = w_ring * w_out;
    float w_out_coc = w_out * coc;
    if (is_fg)
    {
        acc.fg_ring_w += w_out_ring;
        acc.fg_coc += w_out_coc;
        acc.fg_rgb = mad(w_out, s.rgb, acc.fg_rgb);
        acc.fg_w += w_out;
    }
    else
    {
        acc.bg_ring_w += w_out_ring;
        acc.bg_coc += w_out_coc;
        acc.bg_rgb = mad(w_out, s.rgb, acc.bg_rgb);
        acc.bg_w += w_out;
    }

    acc.mid_rgb = mad(w_mid, s.rgb, acc.mid_rgb);
    acc.mid_w += w_mid;
}

float2 disk_offset(float a, float b, float b_eps, float inv_b_eps, float max_coc)
{
    bool use_a = (a * a) > (b * b);
    float phi = use_a
        ? (asfloat(0x3F490FDBu) * (b / a))
        : ((b != 0.0f) ? mad(a * inv_b_eps, asfloat(0xBF490FDBu), asfloat(0x3FC90FDBu)) : 0.0f);
    float r = (use_a ? a : b) * max_coc;
    float sn, cs;
    sincos(phi, sn, cs);
    return float2(r * cs, r * sn);
}

void sample_rounded_px(
    inout AccState acc,
    Texture2D<float4> tex_src,
    float2 uv,
    float2 off,
    float2 uv_per_px,
    float2 px_per_uv,
    float coc_dist_scale,
    bool far_mode,
    float coc_limit,
    float inv_coc_range,
    float center_coc_lo,
    float center_coc_hi)
{
    float2 px_off = round(off);
    float2 sample_uv = mad(uv_per_px, px_off, uv);
    float2 duv = uv_per_px * px_off;
    float2 dpx = px_per_uv * duv;
    float dist = coc_dist_scale * sqrt(mad(dpx.x, dpx.x, dpx.y * dpx.y));
    float4 s = tex_src.SampleLevel(s0, sample_uv, 0.0f);
    accum_sample(acc, s, dist, far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
}

void sample_unrounded_uv(
    inout AccState acc,
    Texture2D<float4> tex_src,
    float2 uv,
    float2 off,
    float2 uv_per_px,
    float2 px_per_uv,
    float coc_dist_scale,
    bool far_mode,
    float coc_limit,
    float inv_coc_range,
    float center_coc_lo,
    float center_coc_hi)
{
    float2 sample_uv = mad(uv_per_px, off, uv);
    float2 duv = uv_per_px * off;
    float2 dpx = px_per_uv * round(duv);
    float dist = coc_dist_scale * sqrt(mad(dpx.x, dpx.x, dpx.y * dpx.y));
    float4 s = tex_src.SampleLevel(s0, sample_uv, 0.0f);
    accum_sample(acc, s, dist, far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
}

[numthreads(8, 8, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint table_a = ud[1].x;
    uint table_b = ud[1].y;
    uint g = group.x + ud[1].z;

    RWBuffer<float4> tiles = ResourceDescriptorHeap[min(table_entry(table_b, 128u), NULL_SLOT)];
    uint tile = asuint(tiles[min(g, MAX_ELEMENT)].x);
    uint x = (tile & 0xffffu) + tid.x;
    uint y = (tile >> 16u) + tid.y;

    uint ce_y100 = table_entry(table_b, 256u);
    ByteAddressBuffer cb_y100 = cbv_view(ce_y100);
    uint base_y100 = cbv_base(ce_y100);
    float4 c_y100_0 = asfloat(cb_y100.Load4(min(base_y100, MAX_BYTE)));
    float2 inv_tex_size = asfloat(cb_y100.Load4(min(base_y100 + 16u, MAX_BYTE))).zw;
    float2 uv_per_px = c_y100_0.xy;
    float2 px_per_uv = c_y100_0.zw;

    float2 uv = float2(float(x) + 0.5f, float(y) + 0.5f) * inv_tex_size;
    Texture2D<float4> tex_src = ResourceDescriptorHeap[min(table_entry(table_b, 64u), NULL_SLOT)];
    float4 center = tex_src.SampleLevel(s0, uv, 0.0f);

    uint ce_ye0 = table_entry(table_b, 224u);
    ByteAddressBuffer cb_ye0 = cbv_view(ce_ye0);
    uint base_ye0 = cbv_base(ce_ye0);
    int2 max_coc_coord = asint(cb_ye0.Load4(min(base_ye0 + 176u, MAX_BYTE))).zw;
    uint4 raw_ye0_c0 = cb_ye0.Load4(min(base_ye0 + 192u, MAX_BYTE));
    int2 coc_tex_size = asint(raw_ye0_c0.xy);
    float coc_dist_scale = asfloat(raw_ye0_c0.z);
    float coc_radius_scale = asfloat(raw_ye0_c0.w);
    float aspect_x = asfloat(cb_ye0.Load4(min(base_ye0 + 224u, MAX_BYTE)).x);
    float3 c_ye0_f0 = asfloat(cb_ye0.Load4(min(base_ye0 + 240u, MAX_BYTE)).xyz);

    int2 coc_coord = min(max_coc_coord, int2(floor(floor(float2(coc_tex_size) * uv) * asfloat(0x3D2AAAABu))));
    Texture2D<float4> tex_coc = ResourceDescriptorHeap[min(table_entry(table_b, 96u), NULL_SLOT)];
    float max_tile_coc = tex_coc.Load(int3(coc_coord, 0)).x;

    bool far_mode = (c_ye0_f0.y > 0.0f);
    float coc_limit = far_mode ? 1.0f : 2.0f;
    float inv_coc_range = 1.0f / (coc_limit - 1.0f);
    float center_coc_lo = center.a - coc_limit;
    float center_coc_hi = center.a + coc_limit;

    AccState acc = init_acc();

    if (max_tile_coc > 8.0f)
    {
        uint ce_xc0 = table_entry(table_a, 192u);
        uint frame_idx = shifted_load(cbv_view(ce_xc0), cbv_shifted_base(ce_xc0), 1520u);
        int2 px_i = int2(px_per_uv * uv);
        uint jitter_idx = ((frame_idx << 14u) & 114688u) | ((uint(px_i.y) << 7u) & 16256u) | (uint(px_i.x) & 127u);
        Buffer<float4> buf_jitter = ResourceDescriptorHeap[min(table_entry(table_a, 256u), NULL_SLOT)];
        uint packed_jitter = asuint(buf_jitter[min(jitter_idx, MAX_ELEMENT)].x);
        float2 jitter = mad(0.00390625f, float2(float(packed_jitter & 255u) + 0.5f, float((packed_jitter >> 8u) & 255u) + 0.5f), -0.5f);

        if (c_ye0_f0.x > 0.0f)
        {
            float step_r = max(4.0f, asfloat(0x3E924925u) * max_tile_coc);
            float r_init = mad(step_r, 0.5f, -max_tile_coc);
            if (r_init < max_tile_coc)
            {
                float2 jitter_bias = mad(c_ye0_f0.z * step_r, jitter, max_tile_coc);
                float inv_2coc = 1.0f / (2.0f * max_tile_coc);

                for (float ry = r_init; ry < max_tile_coc; ry += step_r)
                {
                    float v_norm = (jitter_bias.y + ry) * inv_2coc;
                    float b_eps = mad(v_norm, 2.0f, asfloat(0xBF7FFFFEu));
                    float b = mad(v_norm, 2.0f, -1.0f);
                    float inv_b_eps = 1.0f / b_eps;

                    for (float rx = r_init; rx < max_tile_coc; rx += step_r)
                    {
                        float u_norm = (jitter_bias.x + rx) * inv_2coc;
                        float a = mad(u_norm, 2.0f, -1.0f);
                        float2 d = disk_offset(a, b, b_eps, inv_b_eps, max_tile_coc) * coc_radius_scale;
                        d.x *= aspect_x;
                        sample_rounded_px(
                            acc, tex_src, uv, d, uv_per_px, px_per_uv, coc_dist_scale,
                            far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
                    }
                }
            }
        }
        else
        {
            float2 j_scaled = c_ye0_f0.z * jitter;
            float ring_scale = c_ye0_f0.y * coc_radius_scale;
            for (uint iy = 0u; iy < 7u; ++iy)
            {
                float fy = float(iy) + j_scaled.y;
                float b_eps = mad(fy, asfloat(0x3EAAAAABu), asfloat(0xBF7FFFFEu));
                float b = mad(asfloat(0x3EAAAAABu), fy, -1.0f);
                float inv_b_eps = 1.0f / b_eps;

                for (uint ix = 0u; ix < 7u; ++ix)
                {
                    float fx = float(ix) + j_scaled.x;
                    float a = mad(asfloat(0x3EAAAAABu), fx, -1.0f);
                    float2 d = disk_offset(a, b, b_eps, inv_b_eps, max_tile_coc) * ring_scale;
                    d.x *= aspect_x;
                    sample_unrounded_uv(
                        acc, tex_src, uv, d, uv_per_px, px_per_uv, coc_dist_scale,
                        far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
                }
            }
        }

        if (acc.mid_ring_w == 0.0f)
        {
            accum_sample(acc, center, 0.0f, far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
        }
    }
    else
    {
        int ring_idx = clamp(int(floor(0.5f + max_tile_coc)), 0, 6);
        accum_sample(acc, center, 0.0f, far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);

        uint sample_count = (ring_idx == 0) ? 0u : (ring_idx == 1) ? 8u : (ring_idx < 6) ? 24u : 48u;
        float rad_px = RING_SCALES[ring_idx] * max_tile_coc;
        float2 scale = float2(aspect_x, 1.0f) * (c_ye0_f0.y * rad_px);
        float2 uv_px = uv_per_px * px_per_uv;

        for (uint i = 0u; i < sample_count; ++i)
        {
            float2 off = (RING_OFFSETS[i] * scale) * uv_px;
            sample_rounded_px(
                acc, tex_src, uv, off, uv_per_px, px_per_uv, coc_dist_scale,
                far_mode, coc_limit, inv_coc_range, center_coc_lo, center_coc_hi);
        }
    }

    float eps = asfloat(0x3727C5ACu);
    float inv_fg_w = 1.0f / max(eps, acc.fg_w);
    float inv_mid_w = 1.0f / max(eps, acc.mid_w);
    float inv_total_w = 1.0f / (acc.fg_w + acc.bg_w + acc.mid_w);

    float3 fg_avg_rgb = acc.fg_rgb * inv_fg_w;
    float fg_avg_coc_signed = acc.fg_coc * inv_fg_w;
    float fg_avg_coc = abs(fg_avg_coc_signed);

    float3 mid_avg_rgb = acc.mid_rgb * inv_mid_w;
    float mid_avg_coc_signed = acc.mid_coc * inv_mid_w;
    float mid_avg_coc = abs(mid_avg_coc_signed);

    float fg_frac = acc.fg_w * inv_total_w;

    float3 out_rgb;
    float out_coc;
    float out_coc_signed;
    if (acc.bg_w == 0.0f)
    {
        out_rgb = mad(fg_frac, fg_avg_rgb - mid_avg_rgb, mid_avg_rgb);
        out_coc = mad(fg_avg_coc - mid_avg_coc, fg_frac, mid_avg_coc);
        out_coc_signed = mid_avg_coc_signed;
    }
    else
    {
        float inv_bg_w = 1.0f / max(eps, acc.bg_w);
        float inv_ring_denom = 1.0f / mad(23.0f, acc.fg_ring_w + acc.bg_ring_w + acc.mid_ring_w, asfloat(0x3300D959u));
        float ring_mid_ratio = mad(acc.mid_ring_w, 23.0f, asfloat(0x322BCC77u)) * inv_ring_denom;
        float mid_frac = acc.mid_w * inv_total_w;
        float blend_mid = max(ring_mid_ratio, mid_frac);

        float3 bg_avg_rgb = acc.bg_rgb * inv_bg_w;
        float bg_avg_coc_signed = acc.bg_coc * inv_bg_w;
        float bg_avg_coc = abs(bg_avg_coc_signed);

        float3 bg_mid_rgb = mad(blend_mid, mid_avg_rgb - bg_avg_rgb, bg_avg_rgb);
        float bg_mid_coc = mad(mid_avg_coc - bg_avg_coc, blend_mid, bg_avg_coc);
        out_coc_signed = mad(mid_avg_coc_signed - bg_avg_coc_signed, blend_mid, bg_avg_coc_signed);

        out_rgb = mad(fg_frac, fg_avg_rgb - bg_mid_rgb, bg_mid_rgb);
        out_coc = mad(fg_avg_coc - bg_mid_coc, fg_frac, bg_mid_coc);
    }

    float final_coc_signed = mad(fg_avg_coc_signed - out_coc_signed, fg_frac, out_coc_signed);
    float sign_coc = (final_coc_signed < 0.0f) ? -1.0f : 1.0f;
    float out_alpha = mad(sign_coc, saturate(out_coc), 1.0f);

    RWTexture2D<float4> dst_rgb = ResourceDescriptorHeap[min(table_entry(table_b, 160u), NULL_SLOT)];
    RWTexture2D<float4> dst_alpha = ResourceDescriptorHeap[min(table_entry(table_b, 192u), NULL_SLOT)];
    dst_rgb[uint2(x, y)] = float4(out_rgb, 1.0f);
    dst_alpha[uint2(x, y)] = out_alpha.xxxx;
}
