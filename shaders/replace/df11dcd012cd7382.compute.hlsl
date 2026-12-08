// df11dcd012cd7382, compute: 8x8 tile TAA / temporal reprojection with 10x10 LDS preload,
// 5-tap Catmull-Rom history filter, YCoCg variance clipping, wave-gated luma/edge modulation,
// and optional secondary buffer temporal clamping + RGB9E5 output packing.
//
// Interface matches the translation's bindings:
// - user data b0 space0, 8 dwords (ud[1].x = table 0, ud[1].y = table 1)
// - table_lists t252 space1, view_shifts t253 space1
// - immediate samplers s0, s1 space0
// - [numthreads(64, 1, 1)], [WaveSize(32)]

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT = 999999u;
static const uint SHIFT_MASK = 2097151u;
static const uint MAX_BYTE = 2147483584u;

// Transposed 10x10 neighborhood around the 8x8 group tile: cell = nx * 10 + ny.
groupshared float4 gs_color[100]; // (Y, Co, Cg, A) after HDR tone-compression
groupshared float  gs_depth[100];
groupshared float  gs_luma[100];  // Perceptual CIE Lab + Helmholtz-Kohlrausch luma * 0.01

uint table_entry(uint table_base, uint byte_off)
{
    return table_lists.Load(min(table_base + byte_off, MAX_BYTE));
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_or_srv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
}

uint4 load_shifted4(ByteAddressBuffer buf, uint base, uint off)
{
    uint at = base + off;
    return buf.Load4(min(at < base ? off : at, MAX_BYTE));
}

uint3 load_shifted3(ByteAddressBuffer buf, uint base, uint off)
{
    uint at = base + off;
    return buf.Load3(min(at < base ? off : at, MAX_BYTE));
}

Texture2D<float4> tex2d_at(uint table_base, uint byte_off)
{
    return ResourceDescriptorHeap[min(table_entry(table_base, byte_off), NULL_SLOT)];
}

RWTexture2D<float4> rwtex2d_at(uint table_base, uint byte_off)
{
    return ResourceDescriptorHeap[min(table_entry(table_base, byte_off), NULL_SLOT)];
}

float med3(float x, float a, float b)
{
    return max(min(x, a), min(max(x, a), b));
}

float compute_hk_luma(float3 rgb)
{
    float X = mad(0.180437505f, rgb.b, mad(0.357576102f, rgb.g, 0.412456393f * rgb.r));
    float Y = mad(0.0721750036f, rgb.b, mad(0.715152204f, rgb.g, 0.212672904f * rgb.r));
    float Z = mad(0.950304091f, rgb.b, mad(0.119191997f, rgb.g, 0.0193339009f * rgb.r));

    float Xn = 1.05218852f * X;
    float Zn = 0.918442369f * Z;

    float fX = (Xn > 0.00885600038f) ? exp(log(abs(Xn)) * 0.333333343f) : mad(8.1933918f, X, 0.137931034f);
    float fY = (Y  > 0.00885600038f) ? exp(log(abs(Y))  * 0.333333343f) : mad(7.78700018f, Y, 0.137931034f);
    float fZ = (Zn > 0.00885600038f) ? exp(log(abs(Zn)) * 0.333333343f) : mad(7.15191078f, Z, 0.137931034f);

    float a = 500.0f * (fX - fY);
    float b = 200.0f * (fY - fZ);
    float C = sqrt(mad(b, b, a * a));

    float ratio = b * (1.0f / a);
    float abs_r = abs(ratio);
    float t = (abs_r > 1.0f) ? (1.0f / abs_r) : abs_r;
    float t2 = t * t;
    float poly = mad(t2, 0.0208350997f, -0.0851330012f);
    poly = mad(poly, t2, 0.180141002f);
    poly = mad(poly, t2, -0.330299497f);
    poly = mad(poly, t2, 0.999866009f);
    float ang = (abs_r > 1.0f) ? mad(-t, poly, 1.57079637f) : (t * poly);
    if (ratio < 0.0f)
        ang = -ang;
    if (a < 0.0f && b >= 0.0f)
        ang = 3.14159274f + ang;
    if (a < 0.0f && b < 0.0f)
        ang = -3.14159274f + ang;
    if (a == 0.0f && b < 0.0f)
        ang = -1.57079637f;
    if (a == 0.0f && b >= 0.0f)
        ang = 1.57079637f;

    float deg = (ang >= 0.0f) ? (57.2957764f * ang) : mad(ang, 57.2957764f, 360.0f);
    float h_in = mad(0.00138888881f, deg - 90.0f, -trunc(0.00138888881f * (deg - 90.0f)));
    float h_rem = (h_in == 0.0f) ? h_in : (h_in - round(h_in));
    float s_val = (abs(h_rem) == 0.5f) ? 0.0f : sin(h_rem * 6.28318548f);

    float L_star = mad(fY, 116.0f, -16.0f);
    float hk = mad(max(0.0f, mad(fY, -2.9000001f, 2.9000001f)) * C, mad(abs(s_val), 0.115999997f, 0.0850000009f), L_star);
    return 0.00999999978f * hk;
}

uint pack_rgb9e5(float3 rgb)
{
    float3 c = clamp(rgb, 0.0f, 65408.0f);
    float m = max(max(max(1.52587891e-05f, c.r), c.g), c.b);
    uint exp_bits = (asuint(m) + 125845504u) & 0x7f800000u;
    float f_bias = asfloat(exp_bits);
    uint r_b = asuint(f_bias + c.r);
    uint g_b = asuint(f_bias + c.g);
    uint b_b = asuint(f_bias + c.b);
    return ((exp_bits << 4u) + 0x10000000u) | (b_b << 18u) | (g_b << 9u) | (r_b & 511u);
}

[numthreads(64, 1, 1)]
[WaveSize(32)]
void main(uint3 group : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;

    uint lx = tid & 7u;
    uint ly = (tid >> 3u) & 7u;
    uint gx = (group.x << 3u) + lx;
    uint gy = (group.y << 3u) + ly;

    // Hoisted constant-buffer handles and scalar parameters.
    Texture2D<float4> tex_gain = tex2d_at(t1_base, 36u);
    float hdr_gain = tex_gain.Load(int3(0, 0, 0)).x;

    uint cb1_88_e = table_entry(t1_base, 88u);
    ByteAddressBuffer cb1_88 = cbv_view(cb1_88_e);
    uint cb1_88_base = cbv_base(cb1_88_e);

    float4 cb_176 = asfloat(cb1_88.Load4(min(cb1_88_base + 176u, MAX_BYTE)));
    float hdr_scale = mad(cb_176.y, hdr_gain, cb_176.z);

    uint cb0_16_e = table_entry(t0_base, 16u);
    ByteAddressBuffer cb0_16 = cbv_view(cb0_16_e);
    uint cb0_16_base = cbv_or_srv_base(cb0_16_e);
    float curr_exp = asfloat(cb0_16.Load(min(cb0_16_base, MAX_BYTE)));

    Texture2D<float4> tex_color = tex2d_at(t1_base, 28u);
    Texture2D<float4> tex_depth = tex2d_at(t1_base, 16u);

    // Preload 10x10 neighborhood around the 8x8 tile into LDS.
    for (uint idx = tid; idx < 100u; idx += 64u)
    {
        uint ny = idx / 10u;
        uint nx = idx - ny * 10u;
        int2 p = int2(group.xy * 8u) - 1 + int2(nx, ny);

        float4 raw_c = tex_color.Load(int3(p, 0));
        float raw_d = tex_depth.Load(int3(p, 0)).x;

        float4 c = max(0.0f, raw_c * curr_exp);
        float y = mad(0.25f, c.r + c.b, 0.5f * c.g);
        float co = 0.5f * (c.r - c.b);
        float cg = mad(-0.25f, c.b, mad(0.5f, c.g, -0.25f * c.r));
        float inv_w = 1.0f / mad(y, hdr_scale, 1.0f);

        uint cell = nx * 10u + ny;
        gs_color[cell] = float4(y * inv_w, co * inv_w, cg * inv_w, c.a);
        gs_depth[cell] = raw_d;
        gs_luma[cell] = compute_hk_luma(c.rgb * hdr_scale);
    }

    GroupMemoryBarrierWithGroupSync();

    // Load per-frame parameters from cb1_88.
    float4 cb_0   = asfloat(cb1_88.Load4(min(cb1_88_base + 0u,   MAX_BYTE)));
    float4 cb_32  = asfloat(cb1_88.Load4(min(cb1_88_base + 32u,  MAX_BYTE)));
    float4 cb_48  = asfloat(cb1_88.Load4(min(cb1_88_base + 48u,  MAX_BYTE)));
    uint4  cb_64  = cb1_88.Load4(min(cb1_88_base + 64u,  MAX_BYTE));
    float4 cb_80  = asfloat(cb1_88.Load4(min(cb1_88_base + 80u,  MAX_BYTE)));
    uint4  cb_96u = cb1_88.Load4(min(cb1_88_base + 96u,  MAX_BYTE));
    float4 cb_96  = asfloat(cb_96u);
    float4 cb_112 = asfloat(cb1_88.Load4(min(cb1_88_base + 112u, MAX_BYTE)));
    float4 cb_128 = asfloat(cb1_88.Load4(min(cb1_88_base + 128u, MAX_BYTE)));
    float4 cb_144 = asfloat(cb1_88.Load4(min(cb1_88_base + 144u, MAX_BYTE)));
    uint4  cb_160u = cb1_88.Load4(min(cb1_88_base + 160u, MAX_BYTE));
    float  cb_160_x = asfloat(cb_160u.x);
    uint   cb_160_y = cb_160u.y;

    float2 inv_hres = float2(1.0f / cb_32.x, 1.0f / cb_32.y);
    float2 uv = cb_32.zw * (float2(gx, gy) + 0.5f);
    int2 center_coord = int2(floor(cb_0.xy * uv));
    int2 max_coord = int2(cb_0.xy - 1.0f);

    // Read 3x3 neighborhood from LDS.
    uint base_c = lx * 10u + ly;
    float4 c00 = gs_color[base_c + 0u];
    float4 c01 = gs_color[base_c + 1u];
    float4 c02 = gs_color[base_c + 2u];
    float4 c10 = gs_color[base_c + 10u];
    float4 c11 = gs_color[base_c + 11u];
    float4 c12 = gs_color[base_c + 12u];
    float4 c20 = gs_color[base_c + 20u];
    float4 c21 = gs_color[base_c + 21u];
    float4 c22 = gs_color[base_c + 22u];

    float d00 = gs_depth[base_c + 0u];
    float d01 = gs_depth[base_c + 1u];
    float d02 = gs_depth[base_c + 2u];
    float d10 = gs_depth[base_c + 10u];
    float d11 = gs_depth[base_c + 11u];
    float d12 = gs_depth[base_c + 12u];
    float d20 = gs_depth[base_c + 20u];
    float d21 = gs_depth[base_c + 21u];
    float d22 = gs_depth[base_c + 22u];

    // Clamped integer coordinates for the 3x3 window and depth argmax (nearest depth).
    int cx_m1 = clamp(center_coord.x - 1, 0, max_coord.x);
    int cx_0  = clamp(center_coord.x,     0, max_coord.x);
    int cx_p1 = clamp(center_coord.x + 1, 0, max_coord.x);
    int cy_m1 = clamp(center_coord.y - 1, 0, max_coord.y);
    int cy_0  = clamp(center_coord.y,     0, max_coord.y);
    int cy_p1 = clamp(center_coord.y + 1, 0, max_coord.y);

    float best_d = -3.402823466e+38f;
    int2 best_coord = int2(0, 0);
    if (d00 > best_d) { best_d = d00; best_coord = int2(cx_m1, cy_m1); }
    if (d01 > best_d) { best_d = d01; best_coord = int2(cx_m1, cy_0); }
    if (d02 > best_d) { best_d = d02; best_coord = int2(cx_m1, cy_p1); }
    if (d10 > best_d) { best_d = d10; best_coord = int2(cx_0,  cy_m1); }
    if (d11 > best_d) { best_d = d11; best_coord = int2(cx_0,  cy_0); }
    if (d12 > best_d) { best_d = d12; best_coord = int2(cx_0,  cy_p1); }
    if (d20 > best_d) { best_d = d20; best_coord = int2(cx_p1, cy_m1); }
    if (d21 > best_d) { best_d = d21; best_coord = int2(cx_p1, cy_0); }
    if (d22 > best_d) { best_d = d22; best_coord = int2(cx_p1, cy_p1); }

    // Motion vectors and thin-feature override.
    Texture2D<float4> tex_motion = tex2d_at(t1_base, 40u);
    float2 vel_nearest = tex_motion.Load(int3(best_coord, 0)).xy;
    if (max(abs(vel_nearest.x), abs(vel_nearest.y)) <= 0.00999999978f)
        vel_nearest = 0.0f;

    float2 vel_center = tex_motion.Load(int3(center_coord, 0)).xy;
    if (max(abs(vel_center.x), abs(vel_center.y)) <= 0.00999999978f)
        vel_center = 0.0f;

    Texture2D<float4> tex_t1_20 = tex2d_at(t1_base, 20u);
    float4 t1_20_val = tex_t1_20.SampleLevel(s0, uv, 0.0f);
    bool has_t1_20_w = t1_20_val.w > 0.0f;

    float vel_nearest_len = length(vel_nearest * cb_0.zw);
    bool use_center_vel = (vel_nearest_len > abs(cb_160_x)) || has_t1_20_w;
    int2 picked_coord = use_center_vel ? center_coord : best_coord;
    float picked_depth = use_center_vel ? d11 : best_d;
    float2 picked_vel = use_center_vel ? vel_center : vel_nearest;
    float2 uv_prev = mad(picked_vel, cb_0.zw, uv);

    // 3x3 YCoCg weighted filter, unweighted mean/std, and min/max bounding box.
    float w0 = cb_96.w;
    float w1 = cb_112.x, w2 = cb_112.y, w3 = cb_112.z, w4 = cb_112.w;
    float w5 = cb_128.x, w6 = cb_128.y, w7 = cb_128.z, w8 = cb_128.w;
    float inv_w_sum = 1.0f / max(1.0f, w0 + w1 + w2 + w3 + w4 + w5 + w6 + w7 + w8);

    float3 sum_ycc = c00.xyz + c01.xyz + c02.xyz + c10.xyz + c11.xyz + c12.xyz + c20.xyz + c21.xyz + c22.xyz;
    float3 sum_sq = c00.xyz * c00.xyz + c01.xyz * c01.xyz + c02.xyz * c02.xyz
                  + c10.xyz * c10.xyz + c11.xyz * c11.xyz + c12.xyz * c12.xyz
                  + c20.xyz * c20.xyz + c21.xyz * c21.xyz + c22.xyz * c22.xyz;
    float3 mean_ycc = 0.111111112f * sum_ycc;
    float3 std_ycc = sqrt(abs(mad(0.111111112f, sum_sq, -(mean_ycc * mean_ycc))));

    float3 min_ycc = min(min(min(c00.xyz, c01.xyz), min(c02.xyz, c10.xyz)),
                         min(min(c11.xyz, c12.xyz), min(min(c20.xyz, c21.xyz), c22.xyz)));
    float3 max_ycc = max(max(max(c00.xyz, c01.xyz), max(c02.xyz, c10.xyz)),
                         max(max(c11.xyz, c12.xyz), max(max(c20.xyz, c21.xyz), c22.xyz)));

    float3 wsum_ycc;
    wsum_ycc.x = w0 * c00.x + w1 * c01.x + w2 * c02.x + w3 * c10.x + w4 * c11.x + w5 * c12.x + w6 * c20.x + w7 * c21.x + w8 * c22.x;
    wsum_ycc.y = w0 * c00.y + w1 * c01.y + w2 * c02.y + w3 * c10.y + w4 * c11.y + w5 * c12.y + w6 * c21.y + w7 * c20.y + w8 * c22.y;
    wsum_ycc.z = w0 * c00.z + w1 * c01.z + w2 * c02.z + w3 * c10.z + w4 * c11.z + w5 * c12.z + w6 * c20.z + w7 * c21.z + w8 * c22.z;
    float  wsum_a = w0 * c00.w + w1 * c01.w + w2 * c02.w + w3 * c10.w + w4 * c11.w + w5 * c12.w + w6 * c21.w + w7 * c20.w + w8 * c22.w;

    float3 filt_ycc;
    filt_ycc.x = med3(wsum_ycc.x * inv_w_sum, min_ycc.x, max_ycc.x);
    filt_ycc.y = med3(wsum_ycc.y * inv_w_sum, min_ycc.y, max_ycc.y);
    filt_ycc.z = med3(wsum_ycc.z * inv_w_sum, min_ycc.z, max_ycc.z);
    float filt_a = wsum_a * inv_w_sum;

    // 5-tap bicubic Catmull-Rom history sample.
    float2 pos_h = mad(cb_32.xy, uv_prev, -0.5f);
    float2 f_h = floor(pos_h);
    float2 t_h = cb_32.xy * uv_prev - (f_h + 0.5f);
    float2 t_h2 = t_h * t_h;
    float2 t_h3 = t_h2 * t_h;

    float2 w0_h = -0.5f * t_h + t_h2 - 0.5f * t_h3;
    float2 w1_h = 1.0f - 2.5f * t_h2 + 1.5f * t_h3;
    float2 w3_h = 0.5f * (t_h3 - t_h2);
    float2 w12_h = 1.0f + 0.5f * t_h - 0.5f * t_h2;
    float2 w2_h = w12_h - w1_h;
    float2 tc12_h = (w2_h / w12_h) + (f_h + 0.5f);

    float2 uv0_h  = (f_h - 0.5f) * inv_hres;
    float2 uv12_h = tc12_h * inv_hres;
    float2 uv3_h  = (f_h + 2.5f) * inv_hres;

    float cw0 = w12_h.x * w0_h.y;
    float cw1 = w0_h.x  * w12_h.y;
    float cw2 = w12_h.x * w12_h.y;
    float cw3 = w3_h.x  * w12_h.y;
    float cw4 = w12_h.x * w3_h.y;
    float inv_cw = 1.0f / (cw0 + cw1 + cw2 + cw3 + cw4);

    Texture2D<float4> tex_history = tex2d_at(t1_base, 56u);
    float4 hist_accum = tex_history.SampleLevel(s0, float2(uv12_h.x, uv0_h.y), 0.0f) * cw0
                      + tex_history.SampleLevel(s0, float2(uv0_h.x,  uv12_h.y), 0.0f) * cw1
                      + tex_history.SampleLevel(s0, float2(uv12_h.x, uv12_h.y), 0.0f) * cw2
                      + tex_history.SampleLevel(s0, float2(uv3_h.x,  uv12_h.y), 0.0f) * cw3
                      + tex_history.SampleLevel(s0, float2(uv12_h.x, uv3_h.y),  0.0f) * cw4;
    float4 hist_raw = max(0.0f, hist_accum * inv_cw);

    uint cb0_28_e = table_entry(t0_base, 28u);
    float hist_exp = asfloat(cbv_view(cb0_28_e).Load(min(cbv_or_srv_base(cb0_28_e), MAX_BYTE)));
    float3 hist_rgb = hist_raw.rgb * hist_exp;

    float hy  = mad(0.25f, hist_rgb.r + hist_rgb.b, 0.5f * hist_rgb.g);
    float hco = 0.5f * (hist_rgb.r - hist_rgb.b);
    float hcg = mad(-0.25f, hist_rgb.b, mad(0.5f, hist_rgb.g, -0.25f * hist_rgb.r));
    float inv_hw = 1.0f / mad(hy, hdr_scale, 1.0f);
    float3 hist_ycc = float3(hy, hco, hcg) * inv_hw;

    // Color difference confidence & secondary texture modulation.
    float3 diff_ycc_h = (hist_ycc - filt_ycc) * hdr_scale;
    float hist_diff_s = saturate(length(diff_ycc_h) * 4.0f);
    float t1_52_sample = tex2d_at(t1_base, 52u).SampleLevel(s0, float2(picked_coord) * cb_0.zw, 0.0f).x;
    float mod_52 = mad(-0.5f * t1_20_val.x, hist_diff_s, 1.0f) * t1_52_sample;

    // Camera reprojection & velocity disocclusion.
    uint cb1_0_e = table_entry(t1_base, 0u);
    ByteAddressBuffer cb1_0 = cbv_view(cb1_0_e);
    uint cb1_0_base = cbv_or_srv_base(cb1_0_e);
    float4 p0_8  = asfloat(load_shifted4(cb1_0, cb1_0_base, 8u));
    float4 p0_24 = asfloat(load_shifted4(cb1_0, cb1_0_base, 24u));
    float3 p0_40 = asfloat(load_shifted3(cb1_0, cb1_0_base, 40u));

    float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f));
    float lin_z = p0_8.x / ((p0_8.y + 1.0f) - picked_depth);
    float3 view_ray = float3(
        mad(p0_8.z,  ndc.x, mad(p0_8.w,  ndc.y, p0_24.x)),
        mad(p0_24.y, ndc.x, mad(p0_24.z, ndc.y, p0_24.w)),
        mad(p0_40.x, ndc.x, mad(ndc.y,   p0_40.y, p0_40.z)));
    float3 world_pos = mad(view_ray, lin_z, cb_48.xyz);

    uint cb1_84_e = table_entry(t1_base, 84u);
    ByteAddressBuffer cb1_84 = cbv_view(cb1_84_e);
    uint cb1_84_base = cbv_base(cb1_84_e);
    float4 m0 = asfloat(cb1_84.Load4(min(cb1_84_base + 416u, MAX_BYTE)));
    float4 m1 = asfloat(cb1_84.Load4(min(cb1_84_base + 432u, MAX_BYTE)));
    float4 m2 = asfloat(cb1_84.Load4(min(cb1_84_base + 448u, MAX_BYTE)));
    float4 m3 = asfloat(cb1_84.Load4(min(cb1_84_base + 464u, MAX_BYTE)));

    float3 prev_clip_a = mad(m0.xyw, world_pos.x, mad(m1.xyw, world_pos.y, mad(m2.xyw, world_pos.z, m3.xyw)));
    float2 prev_ndc_a = prev_clip_a.xy / prev_clip_a.z;
    float2 prev_uv_a = float2(mad(prev_ndc_a.x, 0.5f, 0.5f), mad(prev_ndc_a.y, -0.5f, 0.5f));

    float4 n0 = asfloat(cb1_84.Load4(min(cb1_84_base + 352u, MAX_BYTE)));
    float4 n1 = asfloat(cb1_84.Load4(min(cb1_84_base + 368u, MAX_BYTE)));
    float4 n2 = asfloat(cb1_84.Load4(min(cb1_84_base + 384u, MAX_BYTE)));
    float4 n3 = asfloat(cb1_84.Load4(min(cb1_84_base + 400u, MAX_BYTE)));

    float3 prev_clip_b = mad(n0.xyw, world_pos.x, mad(n1.xyw, world_pos.y, mad(n2.xyw, world_pos.z, n3.xyw)));
    float2 prev_ndc_b = prev_clip_b.xy / prev_clip_b.z;
    float2 prev_uv_b = float2(mad(prev_ndc_b.x, 0.5f, 0.5f), mad(prev_ndc_b.y, -0.5f, 0.5f));

    float2 cam_vel_a = (uv - prev_uv_a) * cb_0.xy * cb_0.zw * float2(2560.0f, 1440.0f);
    float  cam_vel_a_len = length(cam_vel_a);
    float2 cam_vel_b = (uv - prev_uv_b) * cb_0.xy * cb_0.zw * float2(2560.0f, 1440.0f);
    float  cam_vel_b_len = length(cam_vel_b);

    uint gbuf_flags = asuint(tex2d_at(t0_base, 44u).Load(int3(center_coord, 0)).y);
    float vel_denom = ((gbuf_flags & 23u) == 16u) ? 0.100000001f : 5.0f;
    float vel_f = max(saturate(max(1.0e-6f, cam_vel_a_len) / vel_denom),
                      saturate(0.0500000007f * max(1.0e-6f, cam_vel_b_len)));

    float base_box = has_t1_20_w ? 1.0f : (((asuint(cb_80.w) >> 2u) & 1u) == 1u ? 2.5f : 2.0f);
    float box_scale = mad(vel_f, (has_t1_20_w ? 0.5f : 1.0f) - base_box, base_box);

    float4 g_vals = tex2d_at(t1_base, 44u).Gather(s0, uv);
    float g_max = max(max(g_vals.x, g_vals.y), max(g_vals.z, g_vals.w));
    float g_sat = saturate(10.0f * g_max);
    box_scale = mad(g_sat, 0.5f - box_scale, box_scale);
    box_scale = mad(min(cb_176.x, box_scale) - box_scale, t1_20_val.z, box_scale);

    float cam_vel_b_px = length((uv - prev_uv_b) * cb_0.xy);
    float thin_damp = has_t1_20_w ? saturate(cam_vel_b_px) : 0.0f;
    box_scale = mad(0.25f - box_scale, thin_damp, box_scale);

    float mod_final = has_t1_20_w ? min(cb_144.x, mod_52) : mod_52;

    float picked_vel_len = length(picked_vel * cb_0.zw * float2(2560.0f, 1440.0f));
    float dist_fade = saturate(mad(0.0666666701f, -lin_z, 1.0f));
    float box_extent_scale = mad(saturate(0.00999999978f * max(1.0e-6f, picked_vel_len)) * (0.25f - box_scale),
                                 dist_fade, box_scale);

    float3 box_extent = mad(std_ycc * cb_144.z, box_extent_scale, 9.99999994e-9f);
    float3 hist_delta = hist_ycc - mean_ycc;
    float3 norm_delta = abs(hist_delta) / box_extent;
    float max_axis = max(norm_delta.x, max(norm_delta.y, norm_delta.z));
    float3 clipped_ycc = (max_axis > 1.0f) ? mad(hist_delta, 1.0f / max_axis, mean_ycc) : hist_ycc;

    // Wave-level check for luma variance / thin-edge pass.
    float2 uv_center_prev = mad(vel_center, cb_0.zw, uv);
    float curr_vel_mag = saturate(max(1.0e-6f, length(vel_center * cb_0.zw * float2(2560.0f, 1440.0f))));
    float out_vel_clamp = max(0.0f, float(cb_96u.x));

    bool wave_has_low_vel = WaveActiveAnyTrue(curr_vel_mag < 1.0f);
    bool wave_has_geom = wave_has_low_vel ? WaveActiveAnyTrue(d11 != 0.0f) : false;

    float out_t1_72 = 0.0f;
    float out_t1_68_a = 0.0f;
    float out_vel_weight = out_vel_clamp;
    float out_edge_high = 0.0f;

    if (cb_160_y != 0u && wave_has_geom)
    {
        float l00 = gs_luma[base_c + 0u];
        float l01 = gs_luma[base_c + 1u];
        float l02 = gs_luma[base_c + 2u];
        float l10 = gs_luma[base_c + 10u];
        float l11 = gs_luma[base_c + 11u];
        float l12 = gs_luma[base_c + 12u];
        float l20 = gs_luma[base_c + 20u];
        float l21 = gs_luma[base_c + 21u];
        float l22 = gs_luma[base_c + 22u];

        float l_min = min(min(min(l00, l01), min(l02, l10)), min(min(l11, l12), min(min(l20, l21), l22)));
        float l_max = max(max(max(l00, l01), max(l02, l10)), max(max(l11, l12), max(max(l20, l21), l22)));
        float inv_l_range = 1.0f / (l_max - l_min);

        float l_sum = l00 + l01 + l02 + l10 + l11 + l12 + l20 + l21 + l22;
        float l_sq = l00 * l00 + l01 * l01 + l02 * l02 + l10 * l10 + l11 * l11 + l12 * l12 + l20 * l20 + l21 * l21 + l22 * l22;
        float l_mean = 0.111111112f * l_sum;
        float l_std = sqrt(abs(mad(0.111111112f, l_sq, -(l_mean * l_mean))));

        uint mask = 16u;
        if (abs(l00 - l11) * inv_l_range <= 0.75f) mask |= 1u;
        if (abs(l01 - l11) * inv_l_range <= 0.75f) mask |= 2u;
        if (abs(l02 - l11) * inv_l_range <= 0.75f) mask |= 4u;
        if (abs(l10 - l11) * inv_l_range <= 0.75f) mask |= 8u;
        if (abs(l12 - l11) * inv_l_range <= 0.75f) mask |= 32u;
        if (abs(l20 - l11) * inv_l_range <= 0.75f) mask |= 64u;
        if (abs(l21 - l11) * inv_l_range <= 0.75f) mask |= 128u;
        if (abs(l22 - l11) * inv_l_range <= 0.75f) mask |= 256u;

        bool is_thin_edge = !has_t1_20_w
                         && (mask != 16u)
                         && ((mask & 54u)  != 54u)
                         && ((mask & 27u)  != 27u)
                         && ((mask & 216u) != 216u)
                         && ((mask & 432u) != 432u)
                         && ((mask & 495u) != 495u);
        float edge_flag = is_thin_edge ? 1.0f : 0.0f;
        float edge_weight = saturate(saturate(3.0f * l_std) * edge_flag);

        float prev_t1_12 = tex2d_at(t1_base, 12u).SampleLevel(s0, uv_center_prev, 0.0f).x;
        float mod_clamped = clamp(mod_final, 0.0f, 0.9f);
        float blended_edge = mad(mod_clamped, prev_t1_12 - edge_weight, edge_weight);

        float sky_cam_nz = ((d11 == 0.0f) && any(abs(cb_48) > 0.0f)) ? 1.0f : 0.0f;
        float x_pos_flag = (t1_20_val.x > 0.0f) ? 1.0f : 0.0f;
        float g_pos_flag = (g_sat > 0.0f) ? 1.0f : 0.0f;
        float max_a = max(max(curr_vel_mag, sky_cam_nz), x_pos_flag);
        float max_b = max(max(0.100000001f * edge_flag, saturate(10.0f * t1_20_val.z)), g_pos_flag);
        float suppress = max(max_a, max_b);

        out_t1_68_a = (1.0f - suppress) * (0.333333343f + hist_raw.a);
        out_t1_72 = saturate(out_t1_68_a) * blended_edge;
        out_edge_high = (out_t1_72 > 0.100000001f) ? 1.0f : 0.0f;
        out_vel_weight = max(out_vel_clamp, out_edge_high);
    }

    // Final temporal blend (or fall back to unweighted 3x3 mean if uv_prev is out of bounds).
    float3 final_ycc;
    if (uv_prev.x >= 0.0f && uv_prev.y >= 0.0f && uv_prev.x <= 1.0f && uv_prev.y <= 1.0f)
    {
        float z_fade = saturate(mad(499.999969f, -picked_depth, 1.0f));
        float min_blend = mad(saturate(mad(10.0f, -max(1.0e-6f, picked_vel_len), 1.0f)) * z_fade,
                              cb_144.y - cb_144.x, cb_144.x);
        float max_blend = cb_144.w * mod_final;
        float upper_blend = mad(mad(0.980000019f, max_blend, -min_blend), out_edge_high, min_blend);
        float final_blend = med3(max_blend, 0.0f, upper_blend);

        float hist_damp = saturate(mad(-2.0f, cam_vel_a_len, 1.0f)) * (out_vel_weight * mod_final);
        float3 new_ycc  = mad(max_blend, filt_ycc - mean_ycc, mean_ycc);
        float3 hist_mix = mad(hist_damp, hist_ycc - clipped_ycc, clipped_ycc);
        final_ycc = mad(final_blend, hist_mix - new_ycc, new_ycc);
    }
    else
    {
        final_ycc = mean_ycc;
    }

    // Convert back from tone-compressed YCoCg to linear RGB and apply output exposure.
    float out_exp = asfloat(cb0_16.Load(min(cb0_16_base + 4u, MAX_BYTE)));
    float inv_out_t = 1.0f / mad(-final_ycc.x, hdr_scale, 1.0f);
    float3 out_rgb = float3(
        (final_ycc.x + final_ycc.y) - final_ycc.z,
        final_ycc.x + final_ycc.z,
        (final_ycc.x - final_ycc.y) - final_ycc.z) * (inv_out_t * out_exp);

    // Optional secondary buffers (masked / clamped against 5-tap cross neighborhoods).
    float4 out_15 = 0.0f;
    float2 out_16 = 0.0f;
    if (cb_64.z != 0u)
    {
        Texture2D<float4> tex_t1_4 = tex2d_at(t1_base, 4u);
        uint mask_flag = asuint(tex_t1_4.Load(int3(picked_coord, 0)).y);
        float2 uv_sel = (((mask_flag >> 7u) & 1u) == 1u) ? uv : uv_prev;
        int2 coord_sel = int2(uv_sel * cb_0.xy);

        uint packed1 = asuint(tex2d_at(t1_base, 8u).Load(int3(coord_sel, 0)).x);
        float4 c4;
        if (int(cb_64.w) < 0)
        {
            c4 = saturate(float4(
                packed1 & 15u,
                (packed1 >> 4u) & 15u,
                (packed1 >> 8u) & 15u,
                (packed1 >> 12u) & 15u) * 0.0666666701f);
        }
        else
        {
            float v = saturate(float(packed1 & 255u) * 0.00392156886f);
            c4 = v.xxxx;
        }

        if (cb_96u.x == 0u)
        {
            Texture2D<float4> tex_t1_48 = tex2d_at(t1_base, 48u);
            float4 s_c = tex_t1_48.SampleLevel(s1, uv, 0.0f);
            float4 s_u = tex_t1_48.SampleLevel(s1, float2(uv.x, uv.y - cb_0.w), 0.0f);
            float4 s_l = tex_t1_48.SampleLevel(s1, float2(uv.x - cb_0.z, uv.y), 0.0f);
            float4 s_r = tex_t1_48.SampleLevel(s1, float2(uv.x + cb_0.z, uv.y), 0.0f);
            float4 s_d = tex_t1_48.SampleLevel(s1, float2(uv.x, uv.y + cb_0.w), 0.0f);
            float4 lo4 = min(min(min(s_c, s_u), s_l), min(s_r, s_d));
            float4 hi4 = max(max(max(s_c, s_u), s_l), max(s_r, s_d));
            float4 clamped4 = clamp(c4, lo4, hi4);
            c4 = mad(cb_80.y, clamped4 - s_c, s_c);
        }
        out_15 = c4;

        uint packed2 = asuint(tex2d_at(t1_base, 32u).Load(int3(coord_sel, 0)).x);
        float2 c2;
        if (int(cb_80.x) < 0)
        {
            c2 = saturate(float2(packed2 & 15u, (packed2 >> 4u) & 15u) * 0.0666666701f);
        }
        else
        {
            float v = saturate(float(packed2 & 255u) * 0.00392156886f);
            c2 = v.xx;
        }

        if (cb_96u.x == 0u)
        {
            Texture2D<float4> tex_t1_24 = tex2d_at(t1_base, 24u);
            float2 s_c = tex_t1_24.SampleLevel(s1, uv, 0.0f).xy;
            float2 s_u = tex_t1_24.SampleLevel(s1, float2(uv.x, uv.y - cb_0.w), 0.0f).xy;
            float2 s_l = tex_t1_24.SampleLevel(s1, float2(uv.x - cb_0.z, uv.y), 0.0f).xy;
            float2 s_r = tex_t1_24.SampleLevel(s1, float2(uv.x + cb_0.z, uv.y), 0.0f).xy;
            float2 s_d = tex_t1_24.SampleLevel(s1, float2(uv.x, uv.y + cb_0.w), 0.0f).xy;
            float2 lo2 = min(min(min(s_c, s_u), s_l), min(s_r, s_d));
            float2 hi2 = max(max(max(s_c, s_u), s_l), max(s_r, s_d));
            float2 clamped2 = clamp(c2, lo2, hi2);
            c2 = mad(cb_80.z, clamped2 - s_c, s_c);
        }
        out_16 = c2;
    }

    uint2 out_px = uint2(gx, gy);
    rwtex2d_at(t1_base, 80u)[out_px] = float4(out_rgb, filt_a);

    if (cb_160_y != 0u)
        rwtex2d_at(t1_base, 72u)[out_px] = out_t1_72.xxxx;

    if (cb_96u.z != 0u)
        rwtex2d_at(t1_base, 76u)[out_px] = asfloat(pack_rgb9e5(out_rgb)).xxxx;
    else
        rwtex2d_at(t1_base, 68u)[out_px] = float4(out_rgb, out_t1_68_a);

    rwtex2d_at(t1_base, 60u)[out_px] = out_15;
    rwtex2d_at(t1_base, 64u)[out_px] = out_16.xyxx;
}
