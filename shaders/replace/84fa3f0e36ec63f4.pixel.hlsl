// 84fa3f0e36ec63f4, pixel shader (terrain/ground GBuffer + puddle/wetness + road decals).
// Clean native SM 6.6 HLSL replacement:
// - Preserves exact ISG1/OSG1 signatures, interpolation modes, quad derivatives
//   (QuadReadLaneAt(n, 0/1/2) and quad_sum(puddle_mask) > 0), and bindings.
// - Hoists all t252/t253 table & raw-view lookups out of loops and eliminates redundant
//   repeated resolutions across the shader.
// - Eliminates synthetic 128-iteration loop guard, IEEE rcp classification selects,
//   frac < 1.0 guards, GCN sincos turn-wrapping, and T# bit-packing for GetDimensions.
// - Coalesces raw buffer loads into Load2/Load3/Load4.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint byte_addr) {
    return table_lists.Load(min((byte_addr >> 5u) << 2u, MAX_BYTE));
}

RawView resolve_raw(uint byte_addr) {
    uint w = table_word(byte_addr);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(w, SHIFT_MASK) << 2u);
    return v;
}

RawView resolve_cbv(uint byte_addr) {
    uint w = table_word(byte_addr);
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

Texture2D<float4> heap_tex2d(uint slot) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
    return r;
}

struct PSInput {
    noperspective float4 pos   : SV_Position;
    linear        float4 clip0 : SV_ClipDistance0;
    linear        float2 tc0   : TEXCOORD0;
    linear        float3 tc3   : TEXCOORD3;
    linear        float3 tc4   : TEXCOORD4;
    linear        float4 tc8   : TEXCOORD8;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
};

PSOutput main(PSInput input) {
    uint tbl0 = ud[2].x;
    uint tbl1 = ud[2].y;
    uint tex_off = ud[3].z;

    Texture2D<float4> tex_hf = heap_tex2d(table_word(tbl0 + 4704u));
    uint hf_w, hf_h;
    tex_hf.GetDimensions(hf_w, hf_h);
    float f_hf_w = float(hf_w);
    float f_hf_h = float(hf_h);

    RawView raw_896  = resolve_raw(tbl0 + 896u);
    RawView raw_2752 = resolve_raw(tbl0 + 2752u);
    RawView cbv_160  = resolve_cbv(tbl1 + 160u);
    RawView raw_1760 = resolve_raw(tbl0 + 1760u);

    uint   decal_count = raw_load1(raw_896, 0u);
    float3 r896_236    = asfloat(raw_load3(raw_896, 236u));
    float4 r896_256    = asfloat(raw_load4(raw_896, 256u));
    float3 r896_272    = asfloat(raw_load3(raw_896, 272u));

    uint4  tex_slots   = raw_load4(raw_2752, tex_off) & 0x07ffffffu;
    float3 cam_pos     = asfloat(raw_load3(cbv_160, 192u));

    float2 r1760_1900  = asfloat(raw_load2(raw_1760, 1900u));
    float3 r1760_1956  = asfloat(raw_load3(raw_1760, 1956u));

    float3 ws_rel  = input.tc3 - cam_pos;
    float2 rel_hf  = ws_rel.xy - r896_236.xy;
    float2 hf_uv   = float2(r896_256.y * rel_hf.x, mad(-rel_hf.y, r896_256.z, 1.0f));
    float4 g_hf    = tex_hf.GatherRed(s0, hf_uv);

    float3 s_a = heap_tex2d(tex_slots.w).Sample(s1, input.tc0).rgb;
    float3 s_b = heap_tex2d(tex_slots.z).Sample(s1, input.tc0).rgb;
    float3 s_r = heap_tex2d(tex_slots.x).Sample(s1, input.tc0).rgb;
    float3 s_g = heap_tex2d(tex_slots.y).Sample(s2, input.tc0).rgb;

    float2 hf_frac = frac(float2(mad(f_hf_w, hf_uv.x, -0.5f), mad(f_hf_h, hf_uv.y, -0.5f)));

    float hf_xz = g_hf.z - g_hf.w;
    float hf_xy = g_hf.x - g_hf.w;
    float hf_d  = (g_hf.y - g_hf.z) - hf_xy;
    float gx    = r896_272.y * mad(hf_d, hf_frac.x, hf_xy);
    float gy    = mad(r896_272.y, g_hf.y, mad(-r896_272.y, hf_xz, -(r896_272.y * g_hf.x)));
    gy          = mad(gy, hf_frac.y, r896_272.y * hf_xz);

    float sx = 2.0f * r896_272.x;
    float sz = 2.0f * r896_256.w;
    float nz_raw = sx * sz;
    float nx_raw = (-sz) * gx;
    float ny_raw = sx * gy;
    float inv_tn = rsqrt(mad(nz_raw, nz_raw, mad(ny_raw, ny_raw, nx_raw * nx_raw)));
    float3 n_terrain = float3(nx_raw * inv_tn, ny_raw * inv_tn, -nz_raw * inv_tn);

    float h0 = mad(hf_xz, hf_frac.x, g_hf.w);
    float h1 = mad(g_hf.y - g_hf.x, hf_frac.x, g_hf.x);
    float terrain_h = mad(r896_256.x, mad(h1 - h0, hf_frac.y, h0), r896_236.z);

    float cam_dist2 = dot(input.tc3, input.tc3);
    float cam_dist  = sqrt(cam_dist2);
    float inv_cdist = rsqrt(cam_dist2);
    float3 view_dir = input.tc3 * inv_cdist;

    float detail_fade = saturate(mad(r1760_1956.x, cam_dist, r1760_1956.y));
    float3 det_n_raw = mad(s_b, 2.0f, -1.0f) - (s_a.g * detail_fade * r1760_1956.z) * view_dir;
    float3 det_n     = det_n_raw * rsqrt(dot(det_n_raw, det_n_raw));
    float  inv_sr_g  = 1.0f - s_r.g;

    float acc_w  = 0.0f;
    float acc_nx = 0.0f;
    float acc_ny = 0.0f;

    if (decal_count != 0u) {
        float h_above = ws_rel.z - terrain_h;
        RawView raw_2656 = resolve_raw(tbl0 + 2656u);

        for (uint i = 0u; i < decal_count; ++i) {
            uint base = i * 144u;
            float3 d0   = asfloat(raw_load3(raw_2656, base + 0u));
            float4 d24  = asfloat(raw_load4(raw_2656, base + 24u));
            float4 d40  = asfloat(raw_load4(raw_2656, base + 40u));
            float4 d56  = asfloat(raw_load4(raw_2656, base + 56u));
            float4 d72  = asfloat(raw_load4(raw_2656, base + 72u));
            float4 d88  = asfloat(raw_load4(raw_2656, base + 88u));
            float4 d104 = asfloat(raw_load4(raw_2656, base + 104u));
            float  d120 = asfloat(raw_load1(raw_2656, base + 120u));
            uint4  d128 = raw_load4(raw_2656, base + 128u);

            float3 dp  = float3(rel_hf.x - d0.x, rel_hf.y - d0.y, ws_rel.z - d0.z);
            float2 uv  = float2(d24.x * dp.x, mad(-dp.y, d24.y, 1.0f));
            float  lod = asfloat(d128.y) * dp.z;
            float3 samp = heap_tex2d(d128.w & 0x07ffffffu).SampleLevel(s3, uv, lod).rgb;

            float m0 = saturate((samp.r - d56.z) * d72.z);
            float m1 = saturate((samp.b - d72.x) * d88.x);
            float m2 = saturate((samp.g - d56.w) * d72.w);

            float cx = mad(m0, d104.z, d88.z);
            float cy = mad(m1, d120,   d104.x);
            float cz = mad(m2, d104.w, d88.w);

            uint norm_mode = d128.z;
            if (norm_mode == 1u) {
                float l2 = mad(cx, cx, cz * cz);
                float r  = (l2 > asfloat(0x38D1B717u)) ? rsqrt(l2) : 0.0f;
                cx *= r;
                cz *= r;
            } else if (norm_mode == 2u) {
                float l2 = mad(cy, cy, mad(cx, cx, cz * cz));
                float r  = (l2 > asfloat(0x38D1B717u)) ? rsqrt(l2) : 0.0f;
                cx *= r;
                cy *= r;
                cz *= r;
            }

            float w_mid  = d40.y * cy;
            float w_hi   = saturate((h_above - d56.x) * d56.y);
            float w_lo   = saturate((d40.z - h_above) * d40.w);
            float w_top  = 1.0f - max(w_hi, w_lo);
            float w_on   = (w_hi < 1.0f) ? asfloat(d128.x) : 0.0f;
            float w_side = (w_hi > 0.0f) ? (d40.x * w_hi) : (d24.w * w_lo);

            acc_w  = mad(w_mid * w_top, w_on, acc_w);
            acc_nx = mad(w_side * cx,   w_on, acc_nx);
            acc_ny = mad(w_side * cz,   w_on, acc_ny);
        }
    }

    float4 r896_160 = asfloat(raw_load4(raw_896, 160u));
    float2 r896_176 = asfloat(raw_load2(raw_896, 176u));
    float3 r896_224 = asfloat(raw_load3(raw_896, 224u));

    float h_blend = saturate(r896_160.w * ws_rel.z);
    float base_sc = mad(r896_176.y - r896_176.x, h_blend, r896_176.x);
    float c_nx    = acc_nx + r896_160.x * base_sc;
    float c_ny    = acc_ny + r896_160.y * base_sc;
    float c_nz    = acc_w  + r896_160.z * base_sc;

    float proj = dot(n_terrain, float3(c_ny, c_nx, c_nz));
    float3 orth = float3(c_ny, c_nx, c_nz) - n_terrain * proj;
    float orth_len2 = dot(orth, orth);
    float2 orth_xy = float2(0.0f, 0.0f);
    if (orth_len2 > asfloat(0x3A83126Fu)) {
        float sc = rsqrt(orth_len2) * sqrt(mad(c_nz, c_nz, mad(c_nx, c_nx, c_ny * c_ny)));
        orth_xy = orth.yx * sc;
    }

    float2 r1760_320  = asfloat(raw_load2(raw_1760, 320u));
    float4 r1760_1852 = asfloat(raw_load4(raw_1760, 1852u));
    float4 r1760_304  = asfloat(raw_load4(raw_1760, 304u));
    float4 r1760_1868 = asfloat(raw_load4(raw_1760, 1868u));
    float4 r1760_1884 = asfloat(raw_load4(raw_1760, 1884u));
    float2 r1760_1932 = asfloat(raw_load2(raw_1760, 1932u));

    float wet_t   = saturate((r1760_1900.y + s_a.r) / (r1760_1900.y + 1.0f));
    float slope_t = saturate((r896_224.x + (terrain_h - ws_rel.z)) * r896_224.y) * r896_224.z;
    float2 adv_dir = float2(mad(slope_t, orth_xy.x - c_nx, c_nx),
                            mad(slope_t, orth_xy.y - c_ny, c_ny));

    float adv_step = max(asfloat(0x3DCCCCCDu), 0.25f * floor(4.0f * wet_t)) * 0.25f * r896_272.z;
    float tile_sz  = r1760_1852.w * (1.0f + floor((r1760_1852.z * cam_dist) / r1760_1852.w));
    float2 uv_4384 = float2(mad(adv_step, adv_dir.x, ws_rel.x), mad(adv_step, adv_dir.y, ws_rel.y)) / tile_sz;
    float3 s_4384  = heap_tex2d(table_word(tbl0 + 4384u)).SampleLevel(s4, uv_4384, 0.0f).rgb;

    float s_lo = mad(r1760_1868.y - r1760_1868.x, saturate(4.0f * wet_t), r1760_1868.x);
    float s_hi = r1760_1868.z + s_lo;
    float w_lo = saturate(s_lo * s_4384.b);
    float w_hi = saturate(s_hi * s_4384.b);
    float wet_mask = saturate((s_a.g - w_lo) / (w_hi - w_lo));

    float det_dist_fade = saturate(mad(cam_dist, r1760_1852.x, r1760_1852.y));
    float wet_n_blend   = saturate(wet_t / r1760_1884.y) * det_dist_fade;
    float wet_col_t     = saturate(asfloat(0x3FAAAAABu) * (wet_t - 0.25f));
    float wet_dark      = mad(r1760_1884.x - r1760_1868.w, wet_col_t, r1760_1868.w) * wet_mask;

    float onb_s = (0.0f >= view_dir.z) ? 1.0f : -1.0f;
    float onb_a = 1.0f / (onb_s - view_dir.z);
    float3 nv   = -view_dir;
    float onb_b = nv.x * onb_s;
    float onb_c = nv.y * onb_a;
    float onb_d = mad(nv.x * onb_b, onb_a, -1.0f);
    float onb_e = nv.x * onb_c;
    float onb_f = onb_e * onb_s;
    float onb_g = mad(onb_c, nv.y, -onb_s);

    float2 n4384 = (s_4384.rg * 2.0f - 1.0f) * r1760_1884.z;
    float n_wet_y = mad(onb_g, n4384.y, mad(onb_f, n4384.x, nv.y));
    float n_wet_x = mad(n4384.y, onb_e, mad(n4384.x, onb_d, nv.x));
    float n_wet_z = mad(nv.y, n4384.y, mad(n4384.x, onb_b, nv.z));
    float inv_nw  = rsqrt(mad(n_wet_z, n_wet_z, mad(n_wet_x, n_wet_x, n_wet_y * n_wet_y)));
    n_wet_y *= inv_nw;
    n_wet_x *= inv_nw;
    n_wet_z *= inv_nw;

    float b1_0 = mad(n_wet_y - det_n.y, wet_mask, det_n.y);
    float b1_1 = mad(n_wet_x - det_n.x, wet_mask, det_n.x);
    float b1_2 = mad(n_wet_z - det_n.z, wet_mask, det_n.z);
    float inv_b1 = rsqrt(mad(b1_2, b1_2, mad(b1_1, b1_1, b1_0 * b1_0)));
    b1_0 *= inv_b1;
    b1_1 *= inv_b1;
    b1_2 *= inv_b1;

    float b2_0 = mad(b1_0 - det_n.y, wet_n_blend, det_n.y);
    float b2_1 = mad(b1_1 - det_n.x, wet_n_blend, det_n.x);
    float b2_2 = mad(b1_2 - det_n.z, wet_n_blend, det_n.z);
    float inv_b2 = rsqrt(mad(b2_2, b2_2, mad(b2_1, b2_1, b2_0 * b2_0)));
    float nm0 = b2_0 * inv_b2;
    float nm1 = b2_1 * inv_b2;
    float nm2 = b2_2 * inv_b2;

    float dist_fade = saturate((cam_dist - r1760_304.z) / (r1760_304.w - r1760_304.z));
    float r320_x = r1760_320.x;
    float sq_x   = sqrt(abs(r320_x));
    float k_gain = (r320_x > 0.0f) ? (1.0f / (1.0f - sq_x)) : (1.0f - sq_x);
    float s_bias = (r1760_320.y - dist_fade) * k_gain;
    float s_val  = (r1760_320.y > dist_fade)
        ? ((r1760_320.y * dist_fade) / (s_bias + dist_fade))
        : mad((1.0f - r1760_320.y) * (dist_fade - 1.0f), 1.0f / ((asfloat(0x3F800008u) - dist_fade) - s_bias), 1.0f);
    float rough_scale = mad(r1760_304.y - r1760_304.x, saturate(s_val), r1760_304.x);

    float n_dot_v = mad(nv.z, nm2, mad(nv.x, nm1, nv.y * nm0));

    RawView raw_1600 = resolve_raw(tbl0 + 1600u);
    uint2  r1600_500 = raw_load2(raw_1600, 500u);
    uint4  r1600_536 = raw_load4(raw_1600, 536u);
    float4 r1600_764 = asfloat(raw_load4(raw_1600, 764u));
    float2 r1600_780 = asfloat(raw_load2(raw_1600, 780u));
    float  r1600_800 = asfloat(raw_load1(raw_1600, 800u));
    float4 r1600_384 = asfloat(raw_load4(raw_1600, 384u));
    float4 r1600_400 = asfloat(raw_load4(raw_1600, 400u));
    float3 r1600_824 = asfloat(raw_load3(raw_1600, 824u));
    float2 r1600_836 = asfloat(raw_load2(raw_1600, 836u));
    uint2  r1600_852 = raw_load2(raw_1600, 852u);
    float  r1600_352 = asfloat(raw_load1(raw_1600, 352u));

    float2 uv_3136 = mad(asfloat(r1600_536.x), ws_rel.xy, 0.5f);
    float2 uv_4256 = (ws_rel.xy * r1600_800) * 2.0f;
    float2 uv_4192 = float2(mad(r1600_384.y, ws_rel.x, r1600_384.w),
                            mad(r1600_384.z, ws_rel.y, r1600_400.x));

    float2 s_3136 = heap_tex2d(table_word(tbl0 + 3136u)).SampleLevel(s4, uv_3136, 0.0f).rg;
    float  s_4256 = heap_tex2d(table_word(tbl0 + 4256u)).SampleLevel(s4, uv_4256, 0.0f).r;
    float  s_4192 = heap_tex2d(table_word(tbl0 + 4192u)).SampleLevel(s3, uv_4192, 0.0f).r;

    float s4256_bipolar = mad(s_4256, 2.0f, -1.0f);
    float wp_weight     = (s4256_bipolar * det_dist_fade) * wet_mask;
    float wet_puddle    = saturate(mad(r1760_1900.x, wp_weight, inv_sr_g));
    float puddle_mask   = saturate(mad(wp_weight, r1760_1884.w, s_a.g));

    float puddle_dist_fade = saturate(mad(cam_dist, r1760_1932.x, r1760_1932.y));

    float nm_fin0 = nm0;
    float nm_fin1 = nm1;
    float nm_fin2 = nm2;
    float ndv_fin = n_dot_v;

    if (puddle_dist_fade != 0.0f) {
        float4 r1760_1940 = asfloat(raw_load4(raw_1760, 1940u));
        float  rip_lod_t  = floor((r1760_1940.x * cam_dist) / r1760_1940.y);
        float2 uv_rip     = (ws_rel.xy + ws_rel.z) / (r1760_1940.x * (1.0f + rip_lod_t));
        float3 s_rip      = heap_tex2d(table_word(tbl0 + 4384u)).SampleLevel(s4, uv_rip, 0.0f).rgb;

        float s_rip_sin, s_rip_cos;
        sincos(asfloat(0x40C90FDBu) * s_rip.g, s_rip_sin, s_rip_cos);

        float r_s = (0.0f <= nm2) ? 1.0f : -1.0f;
        float r_a = 1.0f / (r_s + nm2);
        float r_b = r_s * nm1;
        float r_c = r_a * nm0;
        float r_d = mad(r_b * nm1, r_a, -1.0f);
        float r_e = r_c * nm1;
        float r_f = mad(r_c, nm0, -r_s);
        float r_g = r_e * r_s;

        float k1074 = mad(r_f, nv.y, nv.x * r_e);
        float k1075 = mad(r_g, nv.y, nv.x * r_d);
        float k1076 = mad(nm0, nv.z, k1074);
        float k1077 = mad(r_b, nv.z, k1075);
        float inv_d = rsqrt(mad(n_dot_v, n_dot_v, mad(k1077, k1077, k1076 * k1076)));
        float3 d1082 = float3(k1076, k1077, n_dot_v) * inv_d;

        float p_dot = mad(s_rip_cos, d1082.y, s_rip_sin * d1082.x);
        float p_dp2 = p_dot * p_dot;
        float p_n2  = mad(d1082.z, d1082.z, p_dp2);
        float p_c   = mad(-p_dp2, 1.0f / p_n2, 1.0f) * s_rip.r + (p_dp2 / p_n2);
        float p_sc  = sqrt(p_c);
        float p_ss  = sqrt(1.0f - p_c);

        float rip_x = mad(p_sc, nm0, mad(p_ss * s_rip_sin, r_f, (p_ss * s_rip_cos) * r_g));
        float rip_y = mad(p_sc, nm1, mad(p_ss * s_rip_sin, r_e, (p_ss * s_rip_cos) * r_d));
        float rip_z = mad(p_sc, nm2, mad(p_ss * s_rip_sin, nm0, (p_ss * s_rip_cos) * r_b));
        float3 rip_n = float3(rip_x, rip_y, rip_z) * rsqrt(mad(rip_z, rip_z, mad(rip_y, rip_y, rip_x * rip_x)));

        float rip_blend = (s_rip.b * puddle_dist_fade) * r1760_1940.w * saturate((puddle_mask - r1760_1940.z) / (-r1760_1940.z));
        nm_fin0 = mad(rip_n.x - nm0, rip_blend, nm0);
        nm_fin1 = mad(rip_n.y - nm1, rip_blend, nm1);
        nm_fin2 = mad(rip_n.z - nm2, rip_blend, nm2);
        ndv_fin = mad(nv.z, nm_fin2, mad(nv.x, nm_fin1, nv.y * nm_fin0));
    }

    float fres_pow = saturate(1.0f - ndv_fin);
    float fres2    = fres_pow * fres_pow;
    float fres4    = fres2 * fres2;
    float fres8    = fres4 * fres4;

    float2 f536_z = float2(f16tof32(r1600_536.z & 0xffffu), f16tof32(r1600_536.z >> 16u));
    float2 f536_w = float2(f16tof32(r1600_536.w & 0xffffu), f16tof32(r1600_536.w >> 16u));

    float rain_thresh  = saturate(8.0f * (s_a.b - 0.125f));
    float rain_bipolar = max(0.0f, mad(rain_thresh, 2.0f, -1.0f));
    float s_3136_g_c   = clamp(s_3136.g, f536_z.x, f536_z.y);
    float s_3136_r_c   = clamp(s_3136.r, f536_w.x, f536_w.y);

    float puddle_noise = saturate((s_3136_g_c - asfloat(r1600_536.y)) / (1.0f - asfloat(r1600_536.y)));
    float half_780_y   = saturate(0.5f * r1600_780.y);
    float p_h1  = saturate((nm_fin2 - r1600_764.y) / (1.0f - r1600_764.y)) * rain_thresh;
    float p_h2  = saturate((nm_fin2 - r1600_764.x) / (1.0f - r1600_764.x)) * saturate(20.0f * s_4192);
    float p_w1  = max(p_h1 * half_780_y, p_h2);
    float p_f1  = mad(mad(-puddle_noise, puddle_noise, sqrt(puddle_noise)), rain_bipolar, puddle_noise * puddle_noise);
    float p_c0  = mad(r1600_384.x, rain_bipolar * puddle_noise, mad(r1600_400.w, s4256_bipolar, mad(r1600_400.z - r1600_400.y, s_4192, r1600_400.y)));
    float p_f2  = (p_f1 * saturate(p_c0 * saturate(20.0f * s_4192))) * p_w1;

    float f500_x = f16tof32(r1600_500.x >> 16u);
    float f500_y = f16tof32(r1600_500.y >> 16u);
    float p_f3   = saturate(5.0f * (nm_fin2 - f500_x)) * s_3136_r_c;
    float f500_b = asfloat(0x3F010101u) - f500_y;
    float p_f4   = p_f3 * f500_b;

    float p_top = 1.0f;
    if (0.125f >= s_a.b) {
        uint  u860   = raw_load1(raw_1600, 860u);
        float s_860  = heap_tex2d(table_word(tbl0 + 4256u)).SampleLevel(s4, ws_rel.xy * f16tof32(u860 >> 16u), 0.0f).r;
        float t860_a = saturate(8.0f * s_a.b);
        float t860_b = saturate(mad(t860_a - 1.0f, 1.0f, f16tof32(u860 & 0xffffu)) / f16tof32(u860 & 0xffffu));
        p_top = max(t860_a, saturate(mad(s_860, t860_b, t860_a)));
    }

    float2 f852_x = float2(f16tof32(r1600_852.x & 0xffffu), f16tof32(r1600_852.x >> 16u));
    float2 f852_y = float2(f16tof32(r1600_852.y & 0xffffu), f16tof32(r1600_852.y >> 16u));

    float sat_b25   = saturate(asfloat(0x3FAAAAABu) * (s_a.b - 0.25f));
    float sat_r63   = saturate(mad(nm_fin2, 64.0f, -63.0f));
    float w_s_780   = saturate((nm_fin2 - r1600_780.x) / (1.0f - r1600_780.x)) * half_780_y;
    float w_s_764_c = saturate((sat_r63 + r1600_764.z) * r1600_764.w);
    float w_s_764_m = max(w_s_764_c, w_s_780);

    float w_s_836_1 = saturate((sat_b25 - r1600_824.z) / (1.0f - r1600_836.y));
    float w_s_836_2 = saturate((sat_b25 - r1600_824.y) / (1.0f - r1600_836.x));
    float w_852     = saturate((w_s_836_1 - f852_y.x) / (f852_y.y - f852_y.x));
    float w_852_b   = saturate(r1600_824.x * w_852);
    float p_f5      = saturate(max(f852_x.x, mad(f852_x.y - f852_x.x, w_s_836_2, f852_x.x)));
    float p_f6      = p_f5 * f500_b;
    float p_f7      = max(p_f4, p_f6);
    float p_f8      = mad(mad(p_f5, -f500_b, p_f6), w_852_b, p_f6);
    float p_f9      = saturate(p_f7 * p_top);
    float p_f10     = max(p_f2, w_s_764_m * p_f8);
    float p_f11     = min(p_top, p_f10);
    float p_f12     = saturate(max(p_f9, p_f11));

    uint  u_1520 = raw_load1(raw_1760, 1520u);
    float r_1568 = asfloat(raw_load1(raw_1760, 1568u));
    float2 r_1728 = asfloat(raw_load2(raw_1760, 1728u));
    uint  u_1644 = raw_load1(resolve_raw(tbl1 + 32u), 12u);
    float2 r_1687 = asfloat(raw_load2(resolve_raw(tbl1 + 96u), 68u));

    float u1644_val = float(u_1644 & 255u) * asfloat(0x3B808081u);
    bool  u1644_flg = ((u_1644 >> 11u) & 1u) != 0u;
    float p_f13     = max(p_f12, u1644_flg ? 0.0f : (f500_b * u1644_val));
    float p_f14     = max(r1600_352, u1644_flg ? u1644_val : 0.0f);
    float p_ao      = saturate(mad(10.0f, -p_f13, 1.0f));
    float rain_spec = clamp(mad(-p_ao, p_f14, p_f13), -1.0f, 1.0f);

    float puddle_fres_term = fres2 * mad(2.0f * s_r.b, wet_puddle, -wet_puddle);
    float puddle_spec_term = mad(fres8, puddle_fres_term, wet_puddle);

    float dither_idx = float((u_1520 + 19u) & 63u);
    float dither_a   = frac(mad(asfloat(0x3D897143u), mad(asfloat(0x40B2D2D8u), dither_idx, input.pos.x),
                                asfloat(0x3BBF4590u) * mad(asfloat(0x40B2D2D8u), dither_idx, input.pos.y)));
    float dither_b   = frac(asfloat(0x4253EE82u) * dither_a);
    float dither_n   = mad(dither_b, asfloat(0x3C008081u), asfloat(0xBB808081u));

    float quad_puddle_sum = puddle_mask + QuadReadAcrossX(puddle_mask);
    quad_puddle_sum += QuadReadAcrossY(quad_puddle_sum);
    bool quad_has_puddle = quad_puddle_sum > 0.0f;

    float3 qn0 = float3(QuadReadLaneAt(nm_fin0, 0), QuadReadLaneAt(nm_fin1, 0), QuadReadLaneAt(nm_fin2, 0));
    float3 qn1 = float3(QuadReadLaneAt(nm_fin0, 1), QuadReadLaneAt(nm_fin1, 1), QuadReadLaneAt(nm_fin2, 1));
    float3 qn2 = float3(QuadReadLaneAt(nm_fin0, 2), QuadReadLaneAt(nm_fin1, 2), QuadReadLaneAt(nm_fin2, 2));
    float3 dnx = qn1 - qn0;
    float3 dny = qn2 - qn0;
    float  dn_var = asfloat(0x3E22F983u) * (dot(dnx, dnx) + dot(dny, dny)) * (r_1568 + 1.0f);

    float max_alb   = max(s_g.r, max(s_g.g, s_g.b));
    float spec_t    = saturate((max_alb - r_1728.x) / (r_1728.y - r_1728.x));
    float spec_r    = sqrt(mad(asfloat(0xBD23D70Au), spec_t, 1.0f));
    float spec_out  = sqrt(1.0f - spec_r);
    float rough_val = saturate(1.0f - (puddle_spec_term + sqrt(min(asfloat(0x3E3851ECu), dn_var))));

    float l1 = abs(nm_fin0) + abs(nm_fin1) + abs(nm_fin2);
    float inv_l1 = 1.0f / l1;
    float fold   = saturate(-nm_fin2 * inv_l1);
    float2 oct   = float2(nm_fin0, nm_fin1) * inv_l1 + float2((nm_fin0 >= 0.0f) ? fold : -fold,
                                                              (nm_fin1 >= 0.0f) ? fold : -fold);
    uint oct_x = uint(mad(2047.5f, oct.x, 2047.5f));
    uint oct_y = uint(mad(2047.5f, oct.y, 2047.5f));
    uint oct_packed = (oct_y << 12u) | oct_x;
    float3 oct_rgb = float3(oct_packed & 255u, (oct_packed >> 8u) & 255u, (oct_packed >> 16u) & 255u) * asfloat(0x3B808081u);

    float rough_signed = (puddle_mask * (rough_scale * (s_r.r + asfloat(0xBEFCFCFDu) + wet_dark))) / (asfloat(0x40384A12u) * r1760_304.y);
    float rough_sqrt   = asfloat((asuint(rough_signed) & 0x80000000u) | (asuint(sqrt(abs(rough_signed))) & 0x7fffffffu));
    float rough_gbuf   = saturate(saturate(mad(rough_sqrt, 0.5f, 0.5f)) + dither_n);

    float2 vel = (input.tc8.xy / input.tc8.w) - input.pos.xy + 0.5f * r_1687;

    PSOutput output;
    output.target0 = float4(s_g, quad_has_puddle ? asfloat(0x3F058586u) : asfloat(0x3F008081u));
    output.target1 = float4(rough_val, oct_rgb);
    output.target2 = float4(spec_out, spec_out, spec_out, quad_has_puddle ? puddle_mask : 0.5f);
    output.target3 = float4(rough_gbuf, saturate(rain_spec + dither_n), 1.0f, 1.0f);
    output.target4 = vel;
    return output;
}
