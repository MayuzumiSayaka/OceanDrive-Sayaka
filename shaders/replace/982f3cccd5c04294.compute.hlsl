// 982f3cccd5c04294, compute: Half-res spatial-temporal GI/reflection denoiser + sky/atmosphere/fog composite.
// [numthreads(8, 8, 1)], 512-dword LDS tile (lds_lo / lds_hi), 1 GroupMemoryBarrierWithGroupSync.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].w = group-base x)
// - s0..s3 space0: immediate SamplerState
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint tbl_base, uint byte_off) {
    return table_lists.Load(min(((tbl_base + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_raw(uint tbl_base, uint byte_off) {
    uint w = table_word(tbl_base, byte_off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(min(w, SHIFT_MASK) << 2u, MAX_BYTE));
    return v;
}

RawView make_cbv(uint tbl_base, uint byte_off) {
    uint w = table_word(tbl_base, byte_off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : 0u;
    return v;
}

uint raw_addr(uint base, uint off) {
    uint at = base + off;
    return min((at < base) ? off : at, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load (raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint  cbv_load1(RawView v, uint off) { return v.buf.Load (min(v.base + off, MAX_BYTE)); }
uint2 cbv_load2(RawView v, uint off) { return v.buf.Load2(min(v.base + off, MAX_BYTE)); }
uint3 cbv_load3(RawView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

Texture2D<float4> heap_tex2d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Texture2DArray<float4> heap_tex2d_arr(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Texture1D<float4> heap_tex1d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

RWTexture2D<float4> heap_rwtex2d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Buffer<float4> heap_buf(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

static const int2 kSubOffsets[4] = {
    int2(0, 0), int2(1, 0), int2(1, 1), int2(0, 1)
};

static const int2 kOffsetsA[17] = {
    int2(-1, -2), int2( 1, -2), int2(-2, -1), int2(-1, -1),
    int2( 0, -1), int2( 1, -1), int2( 2, -1), int2(-1,  0),
    int2( 0,  0), int2( 1,  0), int2(-2,  1), int2(-1,  1),
    int2( 0,  1), int2( 1,  1), int2( 2,  1), int2(-1,  2),
    int2( 1,  2)
};

static const int2 kOffsetsB[17] = {
    int2(-2, -2), int2( 0, -2), int2( 2, -2), int2(-1, -1),
    int2( 0, -1), int2( 1, -1), int2(-2,  0), int2(-1,  0),
    int2( 0,  0), int2( 1,  0), int2( 2,  0), int2(-1,  1),
    int2( 0,  1), int2( 1,  1), int2(-2,  2), int2( 0,  2),
    int2( 2,  2)
};

static const int2 kExtraA[8] = {
    int2(-2, -2), int2( 0, -2), int2( 2, -2), int2(-2,  0),
    int2( 2,  0), int2(-2,  2), int2( 0,  2), int2( 2,  2)
};

static const int2 kExtraB[8] = {
    int2(-1, -2), int2( 1, -2), int2(-2, -1), int2( 2, -1),
    int2(-2,  1), int2( 2,  1), int2(-1,  2), int2( 1,  2)
};

groupshared uint4 lds_lo[64];
groupshared uint4 lds_hi[64];

float clamp_frac(float x) {
    float f = frac(x);
    return (f >= 1.0f) ? asfloat(0x3f7fffffu) : f;
}

float fast_acos(float x) {
    float ax = abs(x);
    float r = ((-0.0187292993f * ax + 0.0742610022f) * ax - 0.212114394f) * ax + 1.57072878f;
    float s = sqrt(1.0f - ax);
    float p = s * r;
    float n = 3.14159274f - p;
    return (x < 0.0f) ? n : p;
}

float eval_atmo_scatter(float x, bool active) {
    if (!(x < 1.60000002f && active)) return 0.0f;
    float num = ((0.598172009f * x + 0.81299299f) * x + 1.46522999f) * x;
    float den = (0.160631999f * x - 0.502758026f) * x + 0.413332999f;
    return den / num;
}

float4 compute_gather_weights(
    Texture2D<float4> tex_depth,
    float2 uv,
    float depth_c,
    float z_thresh,
    float d_center_hist,
    bool center_closer
) {
    float4 d4 = tex_depth.GatherRed(s0, uv);
    float4 w_d;
    [unroll]
    for (uint k = 0u; k < 4u; ++k) {
        float dk = d4[k];
        float pass_rel = (abs(dk - depth_c) < (z_thresh * dk)) ? 1.0f : 0.0f;
        w_d[k] = (center_closer && d_center_hist >= dk) ? pass_rel : (center_closer ? 1.0f : pass_rel);
    }
    return w_d;
}

float gather_bilat_quad(
    Texture2D<float4> tex_depth,
    Texture2D<float4> tex_a,
    Texture2D<float4> tex_b,
    float2 uv,
    float2 fxy,
    float depth_c,
    float z_thresh,
    float d_center_hist,
    bool center_closer,
    out float3 out_a,
    out float3 out_b
) {
    out_a = 0.0f;
    out_b = 0.0f;

    float4 w_d = compute_gather_weights(tex_depth, uv, depth_c, z_thresh, d_center_hist, center_closer);

    float4 a0 = tex_a.GatherRed(s0, uv);
    float4 a1 = tex_a.GatherGreen(s0, uv);
    float4 a2 = tex_a.GatherBlue(s0, uv);

    float4 w_f;
    [unroll]
    for (uint j = 0u; j < 4u; ++j) {
        bool all_dark = (a0[j] < 0.0500000007f) && (a1[j] < 0.0500000007f) && (a2[j] < 0.0500000007f);
        w_f[j] = (w_d[j] == 0.0f && all_dark) ? 1.0f : w_d[j];
    }

    float omx = 1.0f - fxy.x;
    float omy = 1.0f - fxy.y;
    float4 wb = float4(omx * fxy.y, fxy.x * fxy.y, fxy.x * omy, omx * omy) * w_f;
    float sum_w = dot(wb, 1.0f);
    if (!(sum_w > 0.0f)) {
        return 0.0f;
    }

    float4 wn = wb / sum_w;
    out_a = float3(dot(a0, wn), dot(a1, wn), dot(a2, wn));

    float4 b0 = tex_b.GatherRed(s0, uv);
    float4 b1 = tex_b.GatherGreen(s0, uv);
    float4 b2 = tex_b.GatherBlue(s0, uv);
    out_b = float3(dot(b0, wn), dot(b1, wn), dot(b2, wn));
    return 1.0f;
}

uint pack_shared_exp_rgb9e5(float3 v) {
    float3 c = clamp(v, 0.0f, 65408.0f);
    float mx = max(max(1.52587891e-05f, c.x), max(c.y, c.z));
    uint exp_bits = (asuint(mx) + 125845504u) & 2139095040u;
    float exp_f = asfloat(exp_bits);
    uint rx = asuint(exp_f + c.x) & 511u;
    uint ry = asuint(exp_f + c.y) << 9u;
    uint rz = asuint(exp_f + c.z) << 18u;
    uint e  = (exp_bits << 4u) + 268435456u;
    return e | rz | ry | rx;
}

[numthreads(8, 8, 1)]
void main(uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID) {
    uint tbl0 = ud[1].x;
    uint tbl1 = ud[1].y;
    uint gx   = gid.x + ud[1].w;

    // Hoist table CBVs and RawViews
    RawView cbv_3232 = make_cbv(tbl0, 3232u);
    RawView raw_y64  = make_raw(tbl1, 64u);
    RawView raw_x192 = make_raw(tbl0, 192u);

    float4 res_info     = asfloat(cbv_load4(cbv_3232, 432u));
    float2 inv_full_res = res_info.xy;
    float2 full_res     = res_info.zw;
    uint2  tile_dims    = cbv_load4(cbv_3232, 2960u).xy;
    uint   tile_idx     = tile_dims.x * tile_dims.y + gx;

    Buffer<float4> tile_buf = heap_buf(tbl1, 32u);
    uint tile_packed = WaveReadLaneFirst(asuint(tile_buf.Load(min(tile_idx, MAX_ELEMENT)).x));
    uint tile_y = tile_packed & 65535u;
    uint tile_x = tile_packed >> 16u;

    uint px_y = (tile_y << 3u) + gtid.y;
    uint px_x = (tile_x << 3u) + gtid.x;
    uint hx_c = px_x >> 1u;
    uint hy_c = px_y >> 1u;
    uint sub_quad = ((px_y << 1u) & 2u) | (gtid.x & 1u);

    Texture2D<float4> tex_y320 = heap_tex2d(tbl1, 320u);
    Texture2D<float4> tex_y480 = heap_tex2d(tbl1, 480u);
    Texture2D<float4> tex_y384 = heap_tex2d(tbl1, 384u);
    Texture2D<float4> tex_y96  = heap_tex2d(tbl1, 96u);
    Texture2D<float4> tex_y288 = heap_tex2d(tbl1, 288u);

    float  center_sub_f = tex_y320.Load(int3(hx_c, hy_c, 0)).x;
    uint   center_sub   = (uint)center_sub_f;
    int2   sub_off      = kSubOffsets[sub_quad];
    int    full_x       = (int)(hx_c << 1u) + sub_off.x;
    int    full_y       = (int)(hy_c << 1u) + sub_off.y;
    float  depth_f      = tex_y480.Load(int3(full_x, full_y, 0)).x;

    // View ray from raw_y64[16..48]
    float4 m0 = asfloat(raw_load4(raw_y64, 16u));
    float4 m1 = asfloat(raw_load4(raw_y64, 32u));
    float3 m2 = asfloat(raw_load3(raw_y64, 48u));

    float2 uv_center_px = float2((float)full_x + 0.5f, (float)full_y + 0.5f) * inv_full_res;
    float2 uv_ndc = float2(uv_center_px.x * 2.0f - 1.0f, uv_center_px.y * -2.0f + 1.0f);
    float3 ray_dir_unorm = float3(
        m0.x * uv_ndc.x + m0.y * uv_ndc.y + m0.z,
        m0.w * uv_ndc.x + m1.x * uv_ndc.y + m1.y,
        m1.z * uv_ndc.x + m1.w * uv_ndc.y + m2.x
    );
    float3 view_dir = ray_dir_unorm * rsqrt(dot(ray_dir_unorm, ray_dir_unorm));

    // Load 8x8 half-res tile (4x4 core + 2 border) into LDS
    uint tid = (gtid.y << 3u) + gtid.x;
    float2 half_res = asfloat(cbv_load4(cbv_3232, 448u).zw);
    int2 tile_base_half = int2((int)(tile_x << 2u) - 2, (int)(tile_y << 2u) - 2);
    int2 load_coord = tile_base_half + int2((int)gtid.x, (int)gtid.y);

    if (load_coord.x >= 0 && load_coord.y >= 0 &&
        (float)load_coord.x < half_res.x && (float)load_coord.y < half_res.y)
    {
        float4 t320 = tex_y320.Load(int3(load_coord, 0));
        float3 t384 = tex_y384.Load(int3(load_coord, 0)).xyz;
        uint3  t96  = asuint(tex_y96.Load(int3(load_coord, 0)).xyz);
        float  hi_scale = asfloat(raw_load1(raw_x192, 0u));

        lds_lo[tid] = uint4(t96, asuint(t320.y));
        lds_hi[tid] = uint4(asuint(t384 * hi_scale), asuint(t320.x));
    } else {
        lds_lo[tid] = 0u;
        lds_hi[tid] = 0u;
    }

    GroupMemoryBarrierWithGroupSync();

    // Spatial 17/25-tap bilateral filter over LDS
    uint  frame_par  = ((uint)asfloat(cbv_load4(cbv_3232, 384u).x)) & 1u;
    int   local_hx   = (int)(gtid.x >> 1u);
    int   local_hy   = (int)(gtid.y >> 1u);
    bool  same_sub   = (sub_quad == center_sub);
    float far_z      = m2.z;
    bool  skip_extra = same_sub || (depth_f <= far_z);
    float neg_depth_sigma = -asfloat(cbv_load4(cbv_3232, 1264u).z);
    float z_thresh   = asfloat(cbv_load4(cbv_3232, 1264u).w);
    float near_z_limit = asfloat(raw_load1(raw_y64, 56u));

    float3 fb_lo = 0.0f, fb_hi = 0.0f;
    float  fb_max_w = 0.0f;
    float3 acc_lo = 0.0f, acc_lo_sq = 0.0f;
    float3 acc_hi = 0.0f, acc_hi_sq = 0.0f;
    float  acc_sum_w = 0.0f;
    float2 mv_best = 0.0f;
    float  mv_max_a = 0.0f;
    float3 bilat_lo = 0.0f, bilat_hi = 0.0f;
    float  bilat_sum_w = 0.0f;

    [loop]
    for (uint iter = 0u; iter < 25u; ++iter) {
        if (iter == 17u && (bilat_sum_w > 0.0f || skip_extra)) {
            break;
        }
        int2 off = (iter < 17u)
            ? (frame_par != 0u ? kOffsetsB[iter] : kOffsetsA[iter])
            : (frame_par != 0u ? kExtraB[iter - 17u] : kExtraA[iter - 17u]);

        int2 samp_half = int2((int)hx_c, (int)hy_c) + off;
        if (samp_half.x >= 0 && samp_half.y >= 0 &&
            (float)samp_half.x < half_res.x && (float)samp_half.y < half_res.y)
        {
            uint lds_idx = (uint)((local_hy + off.y + 2) * 8 + (local_hx + off.x + 2));
            uint4 ld_lo = lds_lo[lds_idx];
            uint4 ld_hi = lds_hi[lds_idx];

            float4 mv4 = tex_y288.Load(int3(samp_half, 0));
            if (mv4.w > mv_max_a) {
                mv_max_a = mv4.w;
                mv_best = mv4.xy;
            }

            uint samp_sub = (uint)asfloat(ld_hi.w);
            int2 samp_full = (samp_half << 1) + kSubOffsets[samp_sub];
            float2 df = float2((float)(full_x - samp_full.x), (float)(full_y - samp_full.y));
            float dist2 = dot(df, df);
            float w_spatial = 1.0f / (1.0f + dist2 * dist2);

            float nz = asfloat(ld_lo.w);
            float dz = nz - depth_f;
            float rel_dz = abs(dz) / nz;

            float3 h_val = asfloat(ld_hi.xyz);
            float3 l_val = asfloat(ld_lo.xyz);

            if (!same_sub) {
                float w_b = saturate(neg_depth_sigma * rel_dz + 1.0f) * w_spatial;
                bilat_sum_w += w_b;
                bilat_hi += w_b * h_val;
                bilat_lo += w_b * l_val;
            }

            float w_z = saturate(-2.0f * rel_dz + 1.0f);
            if (w_z > 0.0f || (near_z_limit < depth_f && near_z_limit < nz)) {
                float w_m = 1.0f / (1.0f + 2.0f * dist2);
                acc_sum_w += w_m;
                acc_hi    += w_m * h_val;
                acc_hi_sq += w_m * (h_val * h_val);
                acc_lo    += w_m * l_val;
                acc_lo_sq += w_m * (l_val * l_val);
            }

            float w_fb = w_spatial / (1.0f + abs(dz));
            if (w_fb > fb_max_w) {
                fb_max_w = w_fb;
                fb_hi = h_val;
                fb_lo = l_val;
            }
        }
    }

    // Resolve spatial estimate
    bool   use_bilat  = !same_sub && (bilat_sum_w > 0.0f);
    float  inv_bilat  = 1.0f / bilat_sum_w;
    float3 cur_hi     = use_bilat ? (bilat_hi * inv_bilat) : fb_hi;
    float3 cur_lo     = use_bilat ? (bilat_lo * inv_bilat) : fb_lo;
    float  confidence = 0.0f;

    // Temporal reprojection & bilateral Catmull-Rom history clamp
    float2 reproj_uv      = mv_best + uv_center_px;
    float  hist_depth_max = asfloat(cbv_load4(cbv_3232, 464u).w);
    if (reproj_uv.x > 0.0f && reproj_uv.y > 0.0f &&
        reproj_uv.x < 1.0f && reproj_uv.y < 1.0f &&
        acc_sum_w > 0.0f && hist_depth_max > 0.0f)
    {
        float2 inv_res = 1.0f / full_res;
        float2 px_pos  = reproj_uv * full_res - 0.5f;
        float2 t0      = floor(px_pos);
        float2 f       = px_pos - t0;
        float2 f2      = f * f;

        float2 w0  = f2 - 0.5f * (f * f2 + f);
        float2 w1  = 1.5f * (f2 * f) - 2.5f * f2 + 1.0f;
        float2 w3  = 0.5f * f * (f2 - f);
        float2 w12 = (1.0f - w3) - w0;
        float2 mid_off = (w12 - w1) / w12;

        float2 uv_left  = (t0 - 0.5f) * inv_res;
        float2 uv_mid   = (t0 + 0.5f + mid_off) * inv_res;
        float2 uv_right = (t0 + 2.5f) * inv_res;

        float2 mid_px  = uv_mid * full_res - 0.5f;
        float2 mid_fl  = floor(mid_px);
        float2 mid_fxy = float2(clamp_frac(mid_px.x), clamp_frac(mid_px.y));
        float2 uv_c    = (mid_fl + 1.0f) * inv_res;

        float2 q0_px   = float2(mid_px.x, uv_left.y * full_res.y - 0.5f);
        float2 q0_uv   = (floor(q0_px) + 1.0f) * inv_res;
        float2 q0_fxy  = float2(clamp_frac(q0_px.x), clamp_frac(q0_px.y));

        float2 q1_px   = float2(uv_left.x * full_res.x - 0.5f, mid_px.y);
        float2 q1_uv   = (floor(q1_px) + 1.0f) * inv_res;
        float2 q1_fxy  = float2(clamp_frac(q1_px.x), clamp_frac(q1_px.y));

        float2 q3_px   = float2(uv_right.x * full_res.x - 0.5f, mid_px.y);
        float2 q3_uv   = (floor(q3_px) + 1.0f) * inv_res;
        float2 q3_fxy  = float2(clamp_frac(q3_px.x), clamp_frac(q3_px.y));

        float2 q4_px   = float2(mid_px.x, uv_right.y * full_res.y - 0.5f);
        float2 q4_uv   = (floor(q4_px) + 1.0f) * inv_res;
        float2 q4_fxy  = float2(clamp_frac(q4_px.x), clamp_frac(q4_px.y));

        Texture2D<float4> tex_y416 = heap_tex2d(tbl1, 416u);
        Texture2D<float4> tex_y352 = heap_tex2d(tbl1, 352u);
        Texture2D<float4> tex_y224 = heap_tex2d(tbl1, 224u);

        float d_center_hist = asfloat(raw_load1(raw_y64, 56u));
        bool  center_closer = (d_center_hist < depth_f);

        float3 q0_a, q0_b, q1_a, q1_b, q2_a, q2_b, q3_a, q3_b, q4_a, q4_b;
        float m0_ok = gather_bilat_quad(tex_y416, tex_y352, tex_y224, q0_uv, q0_fxy, depth_f, z_thresh, d_center_hist, center_closer, q0_a, q0_b);
        float m1_ok = gather_bilat_quad(tex_y416, tex_y352, tex_y224, q1_uv, q1_fxy, depth_f, z_thresh, d_center_hist, center_closer, q1_a, q1_b);
        float m2_ok = gather_bilat_quad(tex_y416, tex_y352, tex_y224, uv_c,  mid_fxy, depth_f, z_thresh, d_center_hist, center_closer, q2_a, q2_b);
        float m3_ok = gather_bilat_quad(tex_y416, tex_y352, tex_y224, q3_uv, q3_fxy, depth_f, z_thresh, d_center_hist, center_closer, q3_a, q3_b);
        float m4_ok = gather_bilat_quad(tex_y416, tex_y352, tex_y224, q4_uv, q4_fxy, depth_f, z_thresh, d_center_hist, center_closer, q4_a, q4_b);

        float qw0 = m0_ok * (w12.x * w0.y);
        float qw1 = m1_ok * (w0.x  * w12.y);
        float qw2 = m2_ok * (w12.x * w12.y);
        float qw3 = m3_ok * (w3.x  * w12.y);
        float qw4 = m4_ok * (w12.x * w3.y);

        float  qw_sum = qw0 + qw1 + qw2 + qw3 + qw4;
        float3 hist_a = q0_a * qw0 + q1_a * qw1 + q2_a * qw2 + q3_a * qw3 + q4_a * qw4;
        float3 hist_b = q0_b * qw0 + q1_b * qw1 + q2_b * qw2 + q3_b * qw3 + q4_b * qw4;
        if (qw_sum != 0.0f) {
            float inv_qw = 1.0f / qw_sum;
            hist_a *= inv_qw;
            hist_b *= inv_qw;
        }
        hist_a = max(0.0f, hist_a);
        hist_b = max(0.0f, hist_b);

        float2 bil_uv   = (t0 + 1.0f) * inv_res;
        float4 w_d5     = compute_gather_weights(tex_y416, bil_uv, depth_f, z_thresh, d_center_hist, center_closer);
        float4 c5_r     = tex_y352.GatherRed(s0, bil_uv);
        float4 c5_g     = tex_y352.GatherGreen(s0, bil_uv);
        float4 c5_b     = tex_y352.GatherBlue(s0, bil_uv);
        float4 w_f5;
        [unroll]
        for (uint j5 = 0u; j5 < 4u; ++j5) {
            bool all_dark = (c5_r[j5] < 0.0500000007f) && (c5_g[j5] < 0.0500000007f) && (c5_b[j5] < 0.0500000007f);
            w_f5[j5] = (w_d5[j5] == 0.0f && all_dark) ? 1.0f : w_d5[j5];
        }
        float2 omf = 1.0f - f;
        float4 wb5 = float4(omf.x * f.y, f.x * f.y, f.x * omf.y, omf.x * omf.y) * w_f5;
        float  sum_w5 = dot(wb5, 1.0f);
        float  conf_raw = 0.0f;
        if (sum_w5 > 0.0f) {
            float4 a5 = tex_y352.GatherAlpha(s0, bil_uv);
            conf_raw = 3.0f * (dot(a5, wb5) / sum_w5) + 1.0f;
        }

        if (conf_raw > 0.0f) {
            float inv_m    = 1.0f / acc_sum_w;
            float3 mean_hi = acc_hi * inv_m;
            float3 mean_lo = acc_lo * inv_m;
            float3 var_hi  = abs(acc_hi_sq * inv_m - mean_hi * mean_hi);
            float3 var_lo  = abs(acc_lo_sq * inv_m - mean_lo * mean_lo);
            float3 std_hi  = sqrt(var_hi);
            float3 std_lo  = sqrt(var_lo);

            int n_samples = min(4, (int)ceil(conf_raw) + (same_sub ? 1 : 0));
            RawView raw_x416 = make_raw(tbl0, 416u);
            float k_clip = asfloat(raw_load1(raw_x416, 0u));

            float3 std_hi2 = 2.0f * std_hi;
            float3 std_lo2 = 2.0f * std_lo;
            float3 clamp_a = clamp(hist_a, mean_hi - std_hi2, mean_hi + std_hi2);
            float3 clamp_b = clamp(hist_b, mean_lo - std_lo2, mean_lo + std_lo2);

            float3 h_a_s = hist_a * k_clip;
            float3 c_a_s = clamp_a * k_clip;
            float lum_h  = dot(h_a_s, float3(0.212500006f, 0.715399981f, 0.0720999986f));
            float lum_c  = dot(c_a_s, float3(0.212500006f, 0.715399981f, 0.0720999986f));
            float lum_s  = dot(std_hi, float3(0.425000012f, 1.43079996f, 0.144199997f));
            float diff_l = saturate((abs(lum_h - lum_c) - lum_s) / lum_s);

            float base_blend = same_sub ? (1.0f - 1.0f / (float)n_samples) : 1.0f;
            float t_blend = diff_l * (0.200000003f - base_blend) + base_blend;

            cur_hi = lerp(cur_hi, clamp_a, t_blend);
            cur_lo = lerp(cur_lo, clamp_b, t_blend);
            confidence = 0.333333343f * (float)(n_samples - 1);
        }
    }

    // Atmosphere / sky / clouds / volumetric fog composite
    float3 out_lo     = cur_lo;
    float3 out_hi     = cur_hi;
    float3 out_lo_sec = cur_lo;
    bool any_lo_pos = (out_lo.x > 0.0f) || (out_lo.y > 0.0f) || (out_lo.z > 0.0f);

    if (any_lo_pos) {
        float g_z = asfloat(raw_load1(raw_y64, 56u));
        if (g_z < depth_f) {
            float4 cb2320 = asfloat(cbv_load4(cbv_3232, 2320u));
            bool is_sky_depth = (depth_f == (cb2320.w + cb2320.w));

            RawView raw_x256  = make_raw(tbl0, 256u);
            RawView cbv_y864  = make_cbv(tbl1, 864u);
            RawView raw_x352  = make_raw(tbl0, 352u);
            Texture1D<float4> tex_x2848 = heap_tex1d(tbl0, 2848u);

            if (is_sky_depth) {
                // Sky + clouds path (Blocks 3025..3667 -> Block 4768 -> 4771)
                RawView raw_x288 = make_raw(tbl0, 288u);
                uint bn_seed = raw_load1(raw_x288, 1520u) & 15u;
                Texture2DArray<float4> tex_x2400 = heap_tex2d_arr(tbl0, 2400u);
                int2 bn_c = int2((int)full_x & 63, (int)full_y & 63);
                float bn0 = tex_x2400.Load(int4(bn_c.x, bn_c.y, 0, 0)).x;
                float bn1 = tex_x2400.Load(int4(bn_c.y, bn_c.x, 0, 0)).x;
                float2 jit = float2(
                    clamp_frac(0.618034005f * (float)bn_seed + bn0) * 0.00150000001f - 0.000750000007f,
                    clamp_frac(0.618034005f * (float)bn_seed + bn1) * 0.00150000001f - 0.000750000007f
                );

                float  roughness_bias = saturate((0.199999988f - max(0.0f, view_dir.z)) * 5.00000048f);
                float4 cb1312 = asfloat(cbv_load4(cbv_3232, 1312u));
                float4 cb1328 = asfloat(cbv_load4(cbv_3232, 1328u));
                float2 sun_xy = asfloat(raw_load2(raw_x256, 600u));
                float3 cam_pos = asfloat(cbv_load4(cbv_y864, 192u).xyz);
                float4 cb1296 = asfloat(cbv_load4(cbv_3232, 1296u));

                float3 rel_pos = float3(-sun_xy.x - cam_pos.x, -sun_xy.y - cam_pos.y, cb2320.z - cam_pos.z);
                float  b_dot   = dot(rel_pos, view_dir);
                float  c_term  = dot(rel_pos, rel_pos);
                float  disc    = b_dot * b_dot + (cb1312.z - c_term);
                float  t_sph   = sqrt(disc) - b_dot;

                float2 hit_xy = cb1312.xy + float2(t_sph * view_dir.x - cam_pos.x, t_sph * view_dir.y - cam_pos.y);
                float2 uv_c0  = hit_xy * cb1296.w + jit;
                float2 uv_c1  = uv_c0 + jit;
                float2 uv_c2  = hit_xy * cb1296.z + jit;

                float2 cb1136 = asfloat(cbv_load4(cbv_3232, 1136u).xy);
                Texture2D<float4> tex_x1408 = heap_tex2d(tbl0, 1408u);
                float3 cld0  = tex_x1408.SampleLevel(s1, uv_c1, 4.0f * roughness_bias).xyz;
                float  cld_a = tex_x1408.SampleLevel(s1, uv_c2, 4.0f * roughness_bias).z;

                float cloud_cov  = saturate((cld0.y * (1.0f - cld_a)) * cb1328.y + (cb1328.x * (cld0.x * cld_a)));
                float cloud_cov2 = cloud_cov * cloud_cov;

                RawView cbv_x3168 = make_cbv(tbl0, 3168u);
                float3 sun_dir  = asfloat(cbv_load4(cbv_x3168, 144u).xyz);
                float3 moon_dir = asfloat(cbv_load4(cbv_x3168, 160u).xyz);
                float3 sun_col  = asfloat(cbv_load4(cbv_3232, 672u).xyz);
                float3 moon_col = asfloat(cbv_load4(cbv_3232, 688u).xyz);

                float L1_dot = dot(view_dir, sun_dir);
                float L2_dot = dot(view_dir, moon_dir);

                float ac_sun  = fast_acos(L1_dot);
                float ac_moon = fast_acos(L2_dot);

                float lut_v0 = saturate((ac_sun - 0.52359879f) * 1.9098593f);
                float lut_v1 = saturate(ac_sun * 2.86478901f);
                float lut_v2 = saturate((ac_moon - 0.52359879f) * 1.9098593f);
                float lut_v3 = saturate(ac_moon * 2.86478901f);

                Texture2D<float4> tex_x1088 = heap_tex2d(tbl0, 1088u);
                float3 s_lut0 = tex_x1088.SampleLevel(s2, float2(L1_dot > 0.0f ? 0.4375f : 0.5625f, lut_v1), 0.0f).xyz;
                float3 sky_sun = 0.0f;
                if (sun_col.x > 0.0f) {
                    sky_sun = sun_col.x * tex_x1088.SampleLevel(s2, float2(0.3125f * sun_col.y, lut_v0), 0.0f).xyz;
                }
                if (sun_col.z > 0.0f) {
                    float w_s = (L1_dot > 0.0f) ? cb1136.x : cb1136.y;
                    sky_sun += (sun_col.z * s_lut0) * w_s;
                }

                float3 s_lut1 = tex_x1088.SampleLevel(s2, float2(L2_dot > 0.0f ? 0.4375f : 0.5625f, lut_v3), 0.0f).xyz;
                float3 sky_moon = 0.0f;
                if (sun_col.x > 0.0f) {
                    sky_moon = sun_col.x * tex_x1088.SampleLevel(s2, float2(0.3125f * sun_col.y, lut_v2), 0.0f).xyz;
                }
                if (sun_col.z > 0.0f) {
                    float w_m = (L2_dot > 0.0f) ? cb1136.x : cb1136.y;
                    sky_moon += (sun_col.z * s_lut1) * w_m;
                }

                float  fog_h       = asfloat(cbv_load4(cbv_3232, 560u).w);
                float3 x352_scaled = asfloat(raw_load3(raw_x352, 72u)) * fog_h;

                float g_hg   = cb1328.z;
                float g2     = g_hg * g_hg + 1.0f;
                float g1_sq  = 1.0f - g_hg * g_hg;
                float gf     = 0.666666687f * g_hg;
                float gf1_sq = 1.0f - gf * gf;

                float ph0_a = (g1_sq / exp2(1.5f * log2(g2 + (-2.0f * L1_dot) * g_hg)))
                            + cloud_cov2 * (gf1_sq / exp2(1.5f * log2((gf * gf + 1.0f) + (-1.33333337f * L1_dot) * gf)));

                float ph0_b = (g1_sq / exp2(1.5f * log2(g2 + (-2.0f * L2_dot) * g_hg)))
                            + cloud_cov2 * (gf1_sq / exp2(1.5f * log2((gf * gf + 1.0f) + (-1.33333337f * L2_dot) * gf)));

                float  atten_u   = exp2(0.25f * log2(0.000125000006f * asfloat(cbv_load4(cbv_3232, 1344u).w)));
                float3 atten_lut = tex_x2848.SampleLevel(s2, atten_u, 0.0f).xyz * asfloat(cbv_load4(cbv_3232, 1104u).xyz);

                float4 raw_1240 = asfloat(raw_load4(raw_x288, 1240u));
                float4 raw_1256 = asfloat(raw_load4(raw_x288, 1256u));
                float  raw_1272 = asfloat(raw_load1(raw_x288, 1272u));
                float  min_sc   = asfloat(cbv_load4(cbv_3232, 2160u).w);

                float3 col_s = raw_1240.xyz * atten_lut;
                float3 col_m = float3(raw_1256.z, raw_1256.w, raw_1272) * atten_lut;

                float3 sky_tot0 = raw_1240.w * (col_s * (sky_sun  + max(min_sc, 0.0795774683f * ph0_a))) + x352_scaled;
                float3 sky_tot1 = raw_1256.x * (col_m * (sky_moon + max(min_sc, 0.0795774683f * ph0_b))) + sky_tot0;

                float3 ext_a = asfloat(cbv_load4(cbv_3232, 960u).xyz);
                float3 ext_b = asfloat(cbv_load4(cbv_3232, 976u).xyz);
                float3 ext_c = asfloat(cbv_load4(cbv_3232, 864u).xyz);
                float3 ext_d = asfloat(cbv_load4(cbv_3232, 880u).xyz);

                float3 sct_0   = ext_c * cloud_cov2;
                float3 tau_0   = ext_a * cloud_cov2;
                float3 tr_tau0 = exp2(-1.44269502f * tau_0);
                float3 sc_in0  = (sct_0 * sky_tot1) * (1.0f - tr_tau0) / max(9.99999997e-07f, tau_0);
                float3 lo_0    = out_lo * tr_tau0;
                float3 hi_0    = out_hi + out_lo * sc_in0;

                float3 moon_lut0 = tex_x1088.SampleLevel(s2, float2(L1_dot > 0.0f ? 0.4375f : 0.5625f, lut_v0), 0.0f).xyz;
                float3 moon_sky0 = 0.0f;
                if (moon_col.x > 0.0f) {
                    moon_sky0 = moon_col.x * tex_x1088.SampleLevel(s2, float2(0.3125f * moon_col.y, lut_v0), 0.0f).xyz;
                }
                if (moon_col.z > 0.0f) {
                    float w_s = (L1_dot > 0.0f) ? cb1136.x : cb1136.y;
                    moon_sky0 += (moon_col.z * moon_lut0) * w_s;
                }

                float3 moon_lut1 = tex_x1088.SampleLevel(s2, float2(L2_dot > 0.0f ? 0.4375f : 0.5625f, lut_v2), 0.0f).xyz;
                float3 moon_sky1 = 0.0f;
                if (moon_col.x > 0.0f) {
                    moon_sky1 = moon_col.x * tex_x1088.SampleLevel(s2, float2(0.3125f * moon_col.y, lut_v2), 0.0f).xyz;
                }
                if (moon_col.z > 0.0f) {
                    float w_m = (L2_dot > 0.0f) ? cb1136.x : cb1136.y;
                    moon_sky1 += (moon_col.z * moon_lut1) * w_m;
                }

                float  amb_base = max(0.0795774683f * ph0_a, 0.100000001f);
                float3 sky2_0   = raw_1240.w * (col_s * (moon_sky0 + amb_base)) + x352_scaled;
                float3 sky2_1   = raw_1256.x * (col_m * (moon_sky1 + amb_base)) + sky2_0;

                float4 cb1232    = asfloat(cbv_load4(cbv_3232, 1232u));
                float  alt_atten = cb1232.z * exp2(cb1232.w * log2(1.0f - max(0.0f, view_dir.z)));
                float3 sct_1     = ext_d * (cloud_cov2 * alt_atten);
                float3 tau_1     = ext_b * (cloud_cov2 * alt_atten);
                float3 tr_tau1   = exp2(-1.44269502f * tau_1);
                float3 sc_in1    = (sct_1 * sky2_1) * (1.0f - tr_tau1) / max(9.99999997e-07f, tau_1);

                out_hi     = hi_0 + lo_0 * sc_in1;
                out_lo_sec = lo_0 * tr_tau1;
            } else {
                // Surface aerial perspective + volumetric fog + sky/cloud reflections (Blocks 3771..4690)
                float3 cam_pos = asfloat(cbv_load4(cbv_y864, 192u).xyz);
                float3 world_p = ray_dir_unorm * depth_f;
                float3 rel_p   = world_p - cam_pos;
                float  inv_gz  = 1.0f / g_z;
                float  inv_gz2 = 2.0f * inv_gz;
                if (isinf(inv_gz))  inv_gz  = abs(inv_gz);
                if (isinf(inv_gz2)) inv_gz2 = abs(inv_gz2);

                float2 x256_580 = asfloat(raw_load2(raw_x256, 580u));
                float  dz_g     = depth_f - 0.5f * g_z;
                float  clamp_vz = clamp(-view_dir.z, 9.99999975e-05f, 1.0f);

                RawView cbv_y832 = make_cbv(tbl1, 832u);
                float4 c528 = asfloat(cbv_load4(cbv_y832, 528u));
                float4 c544 = asfloat(cbv_load4(cbv_y832, 544u));
                float4 c560 = asfloat(cbv_load4(cbv_y832, 560u));

                float3 vol_uvw = float3(
                    dot(c528.xyz, world_p) + c528.w,
                    dot(c544.xyz, world_p) + c544.w,
                    dot(c560.xyz, world_p) + c560.w
                );
                float2 vol_ndc = vol_uvw.xy * 2.0f - 1.0f;

                float  edge_fade = 1.0f;
                float3 vol_samp  = 0.0f;
                if (abs(vol_ndc.x) <= 1.0f && abs(vol_ndc.y) <= 1.0f) {
                    edge_fade = saturate(10.0f * (max(abs(vol_ndc.x), abs(vol_ndc.y)) - 0.899999976f));
                    Texture2D<float4> tex_x2048 = heap_tex2d(tbl0, 2048u);
                    vol_samp = tex_x2048.SampleLevel(s2, vol_uvw.xy, 1.0f).xyz;
                }

                float f_base = saturate(exp2(-1.44269502f * min(vol_samp.z, max(0.0f, vol_samp.y * vol_uvw.z - vol_samp.x))) + x256_580.y);
                float f_vis  = edge_fade * (x256_580.x - f_base) + f_base;

                float3 fog_in = 0.0f;
                float3 fog_tr = 0.0f;
                if (f_vis > 0.0f) {
                    float4 c264  = asfloat(raw_load4(raw_x256, 264u));
                    float3 c1996 = asfloat(raw_load3(raw_x256, 1996u));
                    float3 c236  = asfloat(raw_load3(raw_x256, 236u));
                    float  s8    = asfloat(raw_load1(raw_x192, 8u));
                    float  atten_u2 = exp2(0.25f * log2(0.000125000006f * rel_p.z));
                    float  sh_c  = max(0.00100000005f, f_vis);
                    float2 sh_uv = world_p.xy * c1996.z + c1996.xy;

                    Texture2DArray<float4> tex_x1152 = heap_tex2d_arr(tbl0, 1152u);
                    float4 sh0 = tex_x1152.SampleLevel(s2, float3(sh_uv, 0.0f), 0.0f);
                    float4 sh2 = tex_x1152.SampleLevel(s2, float3(sh_uv, 2.0f), 0.0f);
                    float4 sh1 = tex_x1152.SampleLevel(s2, float3(sh_uv, 1.0f), 0.0f);
                    float4 sh4 = tex_x1152.SampleLevel(s2, float3(sh_uv, 4.0f), 0.0f);
                    float4 sh3 = tex_x1152.SampleLevel(s2, float3(sh_uv, 3.0f), 0.0f);
                    float4 sh5 = tex_x1152.SampleLevel(s2, float3(sh_uv, 5.0f), 0.0f);
                    float3 sh6 = tex_x1152.SampleLevel(s2, float3(sh_uv, 6.0f), 0.0f).xyz;

                    float3 sh_irr = 0.886227548f * sh0.xyz
                                  + (1.02332771f * c236.z) * sh2.xyz
                                  + (1.02332771f * c236.y) * sh1.xyz
                                  + (1.02332771f * c236.x) * float3(sh0.w, sh1.w, sh2.w)
                                  + (0.858085215f * c236.y * c236.z) * sh4.xyz
                                  + (0.858085215f * c236.x * c236.z) * sh3.xyz
                                  + (0.858085215f * c236.x * c236.y) * sh5.xyz
                                  + (0.743124902f * (c236.z * c236.z) - 0.247708291f) * sh6
                                  + (0.429042608f * (c236.x * c236.x - c236.y * c236.y)) * float3(sh3.w, sh4.w, sh5.w);

                    float3 sh_rad = (c264.z * max(0.0f, sh_irr * s8)) / sh_c;

                    float  clamp_vz2 = clamp_vz * clamp_vz;
                    float3 att_lut2  = tex_x2848.SampleLevel(s2, atten_u2, 0.0f).xyz;

                    RawView raw_y0 = make_raw(tbl1, 0u);
                    float3 d272    = asfloat(raw_load3(raw_y0, 272u));
                    float3 d300    = asfloat(raw_load3(raw_y0, 300u));
                    float  d352_84 = asfloat(raw_load1(raw_x352, 84u));

                    float3 l_vec   = -view_dir - d272;
                    float  l_rsq   = rsqrt(dot(l_vec, l_vec));
                    float3 l_dir   = l_vec * l_rsq;
                    float  l_z     = saturate(l_dir.z);
                    float  d272_z  = saturate(-d272.z);
                    float  l_dot   = saturate(dot(-d272, l_dir));

                    float3 base_scat = (d352_84 * d300) * att_lut2;
                    float3 mix_scat  = ((1.0f - f_vis) * c264.w) * (sh_rad - base_scat) + base_scat;
                    float3 sc_col    = mix_scat * f_vis;

                    float fog_t = (c264.x - c264.y) * f_vis + c264.y;
                    float a_mx  = max(0.00100000005f, c264.w * c264.w);
                    float a_v   = sqrt((1.0f - clamp_vz2) * clamp_vz2 + clamp_vz2);
                    if (fog_t > 0.0f) {
                        float k_a = fog_t * (1.0f - c264.w) + c264.w;
                        a_mx = max(0.00999999978f, k_a * k_a);
                        float x_a = (clamp_vz / a_mx) * rsqrt(1.0f - clamp_vz2);
                        a_v = eval_atmo_scatter(x_a, x_a < 1.60000002f);
                    }

                    float x_b = (d272_z / a_mx) * rsqrt(1.0f - d272_z * d272_z);
                    float b_v = eval_atmo_scatter(x_b, x_b < 1.60000002f);

                    float d_one = 1.0f - l_dot;
                    float d_p5  = d_one * d_one * d_one * d_one * d_one;
                    float fres  = d_p5 * 0.980000019f + 0.0199999996f;

                    float a_mx2 = max(9.99999975e-05f, a_mx * a_mx);
                    float l_z2  = max(9.99999975e-05f, l_z * l_z);
                    float exp_g = exp2(1.44269502f * ((1.0f - 1.0f / l_z2) / a_mx2));
                    float geom  = ((1.0f / l_z2) * (0.318309873f * d272_z) / a_mx2) * exp_g;
                    float denom = max(9.99999975e-05f, 4.0f * clamp_vz * d272_z * (1.0f + a_v + b_v));
                    float spec_lobe = (geom * fres) / denom;

                    fog_in = sc_col * spec_lobe;
                    fog_tr = 0.0795774683f * sc_col;
                }

                float inv_len = rsqrt(abs(view_dir.z) * abs(view_dir.z) + view_dir.x * view_dir.x + view_dir.y * view_dir.y);
                float2 oct_uv = view_dir.xy * (inv_len / (abs(view_dir.z) * inv_len + 1.0f)) * 0.5f + 0.5f;

                float4 cb1840 = asfloat(cbv_load4(cbv_3232, 1840u));
                float3 cb1856 = asfloat(cbv_load4(cbv_3232, 1856u).xyz);
                float  cb2336_w = asfloat(cbv_load4(cbv_3232, 2336u).w);
                uint   flags1840 = asuint(cb1840.w);

                Texture2D<float4> tex_x1632 = heap_tex2d(tbl0, 1632u);
                Texture2D<float4> tex_x1248 = heap_tex2d(tbl0, 1248u);
                float2 brdf_lut = tex_x1632.SampleLevel(s3, float2(clamp_vz, cb2336_w), 0.0f).xy;
                float3 amb_lut  = tex_x1248.SampleLevel(s1, oct_uv, 0.0f).xyz;
                float  x192_8   = asfloat(raw_load1(raw_x192, 8u));
                float  brdf_w   = 0.980000019f * brdf_lut.x + 0.0199999996f * brdf_lut.y;

                float3 spec_env = x192_8 * amb_lut + fog_in;
                float3 col_a    = cb1840.xyz;
                float3 col_b    = cb1856;

                if ((flags1840 & 8u) != 0u) {
                    RawView cbv_x3296 = make_cbv(tbl0, 3296u);
                    float4 d0 = asfloat(cbv_load4(cbv_x3296, 0u));
                    float4 d1 = asfloat(cbv_load4(cbv_x3296, 16u));

                    float2 uv0 = float2((rel_p.x - d1.x) / d1.z, 1.0f - ((rel_p.y - d1.y) / d1.w));
                    float2 uv1 = float2((rel_p.x - d0.x) / d0.z, 1.0f - ((rel_p.y - d0.y) / d0.w));

                    Texture2D<float4> tex_x2016 = heap_tex2d(tbl0, 2016u);
                    Texture2D<float4> tex_x864  = heap_tex2d(tbl0, 864u);
                    Texture2D<float4> tex_x2976 = heap_tex2d(tbl0, 2976u);
                    Texture2D<float4> tex_x672  = heap_tex2d(tbl0, 672u);

                    float4 s_a0 = tex_x2016.SampleLevel(s2, uv0, 0.0f);
                    float4 s_a1 = tex_x864 .SampleLevel(s2, uv1, 0.0f);
                    float4 s_b0 = tex_x2976.SampleLevel(s2, uv0, 0.0f);
                    float4 s_b1 = tex_x672 .SampleLevel(s2, uv1, 0.0f);

                    float2 box_d = abs(float2((rel_p.x - 0.5f * d1.z) - d1.x, (rel_p.y - 0.5f * d1.w) - d1.y));
                    float  edge  = saturate((max(saturate(box_d.x / (0.5f * d1.z)), saturate(box_d.y / (0.5f * d1.w))) - 0.800000012f) * 5.00000048f);
                    float  sm    = edge * edge * (-2.0f * edge + 3.0f);

                    float4 m_a = lerp(s_a0, s_a1, sm);
                    float4 m_b = lerp(s_b0, s_b1, sm);
                    col_a = m_a.xyz * m_a.w;
                    col_b = m_b.xyz * m_b.w;
                }

                if ((flags1840 & 40u) == 40u) {
                    col_a *= cb1840.xyz;
                    col_b *= cb1856;
                }

                if ((flags1840 & 16u) != 0u) {
                    float4 cb1792 = asfloat(cbv_load4(cbv_3232, 1792u));
                    float3 cb1808 = asfloat(cbv_load4(cbv_3232, 1808u).xyz);
                    col_a = lerp(col_a, cb1792.xyz, cb1792.w);
                    col_b = lerp(col_b, cb1808,     cb1792.w);
                }

                float3 fog_max = max(col_a, col_b);
                float3 fog_k   = asfloat(raw_load3(raw_x352, 72u));
                float2 cb2576  = asfloat(cbv_load4(cbv_3232, 2576u).xy);
                float  vis_w   = max(0.0500000007f, saturate(depth_f * cb2576.x + cb2576.y));

                float3 exp_m  = exp2(-1442.69507f * fog_max);
                float3 tr_m   = ((1.0f - exp_m) * col_a) * (0.0795774683f * fog_k + fog_tr) / max(9.99999997e-07f, fog_max);
                float  w_brdf = brdf_w * saturate(inv_gz * depth_f);
                float  w_fog  = (1.0f - brdf_w) * saturate(inv_gz2 * dz_g);
                float3 col_f  = w_brdf * spec_env + w_fog * tr_m;

                out_hi     = vis_w * (out_lo * col_f) + out_hi;
                out_lo_sec = 0.0f;
            }
        }
    }

    float inv_exp  = asfloat(raw_load1(raw_x192, 4u));
    float3 final_lo = out_lo * inv_exp;
    float3 final_hi = out_hi * inv_exp;
    uint   out_mode = cbv_load4(cbv_3232, 2400u).w;

    int2 out_coord = int2(full_x, full_y);
    if ((out_mode & 32u) != 0u) {
        float p_lo = asfloat(pack_shared_exp_rgb9e5(final_lo));
        float p_hi = asfloat(pack_shared_exp_rgb9e5(final_hi));
        heap_rwtex2d(tbl1, 768u)[out_coord] = p_lo.xxxx;
        heap_rwtex2d(tbl1, 704u)[out_coord] = p_hi.xxxx;
        heap_rwtex2d(tbl1, 576u)[out_coord] = 0.0f;
    } else {
        heap_rwtex2d(tbl1, 736u)[out_coord] = float4(final_lo, 0.0f);
        heap_rwtex2d(tbl1, 608u)[out_coord] = float4(final_hi, 0.0f);
        heap_rwtex2d(tbl1, 672u)[out_coord] = 0.0f;
    }

    heap_rwtex2d(tbl1, 544u)[out_coord] = float4(out_lo, confidence);
    heap_rwtex2d(tbl1, 800u)[out_coord] = float4(out_lo_sec, confidence);
    heap_rwtex2d(tbl1, 640u)[out_coord] = 1.0f;
}
