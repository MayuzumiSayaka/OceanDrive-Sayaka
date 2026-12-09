// Clean native SM 6.6 HLSL replacement for hot missing PS 398971d1222d8f95
// (0.159 ms, paired with mesh shader 5bd95fdec765c0d6).
// Eliminates:
// - 9 synthetic count_iteration >= 128 loop bloat blocks and dead BB_7733 discard,
// - duplicate Overlay 1/2/3 IR paths (collapsed into shared eval_overlay_stage helper),
// - unrolled 3x3 Voronoi puddle ripple cell search (clean loop),
// - repeated t252/t253 table lookups, scalarized raw loads, legacy_mul signed-zero selects,
//   dead GetDim virtual-texture bit-packing, and unused loop-carried phis,
// - in-loop QuadReadLaneAt derivative computations in the hex-tile loop (hoisted once before loop),
// while preserving exact ISG1/OSG1 signatures, interpolation modes, and quad semantics.

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint SHIFT_MASK = 2097151u;
static const uint MAX_BYTE   = 2147483584u;
static const uint TEX_MASK   = 0x07ffffffu;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

struct CbvView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry(uint tbl_base, uint byte_off) {
    return table_lists.Load(min(((tbl_base + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_raw_from_word(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? 1u : word];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(min(word, SHIFT_MASK) << 2u, MAX_BYTE));
    return v;
}

RawView make_raw(uint tbl_base, uint byte_off) {
    return make_raw_from_word(table_entry(tbl_base, byte_off));
}

CbvView make_cbv(uint tbl_base, uint byte_off) {
    CbvView v;
    uint word = table_entry(tbl_base, byte_off);
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? 1u : word];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

uint raw_addr(uint base, uint off) {
    uint sum = base + off;
    return min((sum < base) ? off : sum, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint  cbv_load1(CbvView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint4 cbv_load4(CbvView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

Texture2D<float4>      heap_tex2d(uint word)    { return ResourceDescriptorHeap[word & TEX_MASK]; }
Texture2DArray<float4> heap_tex2darr(uint word) { return ResourceDescriptorHeap[word & TEX_MASK]; }
Texture3D<float4>      heap_tex3d(uint word)    { return ResourceDescriptorHeap[word & TEX_MASK]; }

float frac_lt1(float x) {
    float f = frac(x);
    return (f >= 1.0f) ? asfloat(0x3f7fffffu) : f;
}

float ign_dither(float2 sv_pos, uint frame_idx, uint salt) {
    uint idx = (frame_idx + salt) & 63u;
    float2 p = sv_pos + 5.58823776f * float(idx);
    float v = frac_lt1(0.0671105608f * p.x + 0.00583714992f * p.y);
    return frac_lt1(52.9829178f * v);
}

float sign_nz(float x) {
    return (x != 0.0f) ? asfloat((asuint(x) & 0x80000000u) | 0x3f800000u) : 0.0f;
}

float2 sin_cos_turns(float turns, out float sin_val) {
    float t = turns - trunc(turns);
    float wt = (t == 0.0f) ? t : (t - round(t));
    float rad = wt * 6.28318548f;
    sin_val = (abs(wt) == 0.5f)  ? 0.0f : sin(rad);
    float c = (abs(wt) == 0.25f) ? 0.0f : cos(rad);
    return float2(sin_val, c);
}

float3 unpack_rgb8_f(uint w) {
    return float3(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u)) * (1.0f / 255.0f);
}

float3 unpack_rgb8_raw(uint w) {
    return float3(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u));
}

float4 unpack_rgba8_f(uint w) {
    return float4(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u), float(w >> 24u)) * (1.0f / 255.0f);
}

struct PSInput {
    noperspective   float4 pos      : SV_Position0;
    linear          float4 tc0      : TEXCOORD0;
    linear          float4 tc1      : TEXCOORD1;
    linear          float4 tc2      : TEXCOORD2;
    linear          float4 tc3      : TEXCOORD3;
    linear          float3 tc4      : TEXCOORD4;
    linear          float  tc7      : TEXCOORD7;
    linear          float3 tc5      : TEXCOORD5;
    linear          float  tc8      : TEXCOORD8;
    linear          float3 tc6      : TEXCOORD6;
    linear          float  tc14     : TEXCOORD14;
    linear          float4 tc11     : TEXCOORD11;
    linear          float3 tc12     : TEXCOORD12;
    linear          float  tc15     : TEXCOORD15;
    linear          float3 tc13     : TEXCOORD13;
    linear          float  tc16     : TEXCOORD16;
    linear          float4 tc18     : TEXCOORD18;
    linear          float3 tc19     : TEXCOORD19;
    linear          float  col1     : COLOR1;
    nointerpolation uint   is_front : SV_IsFrontFace;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
    float4 target5 : SV_Target5;
};

// Accumulate tangent-space normal perturbation into unit world normal (t1, t5, t6)
float3 apply_tangent_normal_2d(float2 n_scaled_xy, float2 n_raw_xy, float3 b_in, float3 t_in, float3 vnorm) {
    float zz = max(1e-4f, 1.0f - n_raw_xy.x * n_raw_xy.x - n_raw_xy.y * n_raw_xy.y);
    return normalize(n_scaled_xy.x * b_in + n_scaled_xy.y * t_in + sqrt(zz) * vnorm);
}

// =========================================================================
// Stage 1: Biome splatmap + texture array layer blend (BB_692..BB_1140)
// =========================================================================
struct SurfaceState {
    float3 base_rgb;
    float3 norm;
    float  height_acc; // %1145 -> %1162
    float  wet_sum;    // %1152
    float2 splat_dxy;  // (%1154=acc_dec.x, %1153=acc_dec.y)
    float  splat_w;    // %1155
    float  bump_scale; // %1156
};

SurfaceState eval_biome_layers(
    uint A_base, uint B_base,
    uint4 b1a0_32, uint b443,
    float2 bump_xy, float2 scaled_bump, float base_bump_scale,
    float3 vnorm, float3 b_in, float3 t_in, float3 bitan, float3 tan_v,
    float3 in_rgb, float2 uv0, float2 uv18zw,
    uint h186, uint h237, uint h141,
    SamplerState smp75
) {
    SurfaceState st;
    st.base_rgb   = in_rgb;
    st.norm       = apply_tangent_normal_2d(scaled_bump, bump_xy, b_in, t_in, vnorm);
    st.height_acc = 0.0f;
    st.wet_sum    = 0.0f;
    st.splat_dxy  = float2(0.0f, 0.0f);
    st.splat_w    = 1.0f;
    st.bump_scale = base_bump_scale;

    int b680 = asint(b1a0_32.x);
    if (b680 < 0) {
        st.bump_scale = 0.0f;
        return st;
    }

    uint slice_mask = (b443 >> 8u) & 255u;
    if (slice_mask == 0u) {
        return st;
    }

    uint two_minus_flag = 2u - ((b443 >> 25u) & 1u);
    int max_mat = int(slice_mask) - 1;
    RawView rv_B_60 = make_raw(B_base, 0x60u);

    float h_max = 0.0f;
    float w_x = 0.0f, w_y = 0.0f, w_z = 0.0f;
    float acc_cov = 0.0f;

    for (uint sl = 0u; sl < two_minus_flag; ++sl) {
        float3 splat = heap_tex2darr(b1a0_32.y).Sample(s0, float3(uv18zw, float(sl))).xyz;
        if (splat.x <= 0.0f && splat.y <= 0.0f && splat.z <= 0.0f) continue;

        float3 idx_f = heap_tex2darr(b1a0_32.z).SampleLevel(s1, float3(uv18zw, float(sl)), 0.0f).xyz;
        int3 idx = clamp(int3(255.0f * idx_f - 1.0f), int3(0, 0, 0), int3(max_mat, max_mat, max_mat));

        float sx = (idx.x < 0) ? 0.0f : splat.x;
        float sy = (idx.y < 0) ? 0.0f : splat.y;
        float sz = (idx.z < 0) ? 0.0f : splat.z;

        uint row_a0 = raw_load1(rv_B_60, (slice_mask + uint(idx.y >> 1)) * 4u);
        uint row_a1 = raw_load1(rv_B_60, (slice_mask + uint(idx.x >> 1)) * 4u);
        uint row_b0 = raw_load1(rv_B_60, uint(idx.x) * 4u);
        uint row_a2 = raw_load1(rv_B_60, (slice_mask + uint(idx.z >> 1)) * 4u);
        uint row_b1 = raw_load1(rv_B_60, uint(idx.y) * 4u);
        uint row_b2 = raw_load1(rv_B_60, uint(idx.z) * 4u);

        uint sh0 = uint(idx.y & 1) * 16u;
        uint sh1 = uint(idx.x & 1) * 16u;
        uint sh2 = uint(idx.z & 1) * 16u;

        float a0_lo = float((row_a0 >> sh0) & 255u);
        float a0_hi = float((row_a0 >> (sh0 + 8u)) & 255u);
        float a1_lo = float((row_a1 >> sh1) & 255u);
        float a1_hi = float((row_a1 >> (sh1 + 8u)) & 255u);
        float a2_lo = float((row_a2 >> sh2) & 255u);
        float a2_hi = float((row_a2 >> (sh2 + 8u)) & 255u);

        float wy = sy * (1.0f - (sy * (1.0f / 255.0f)) * a0_hi);
        float wx = sx * (1.0f - (sx * (1.0f / 255.0f)) * a1_hi);
        float wz = sz * (1.0f - (sz * (1.0f / 255.0f)) * a2_hi);

        float cov = (a2_lo * (1.0f / 255.0f)) * sz
                  + (a1_lo * (1.0f / 255.0f)) * sx
                  + (a0_lo * (1.0f / 255.0f)) * sy;

        float4 b0 = float4(float(row_b0 & 255u), float((row_b0 >> 8u) & 255u), float((row_b0 >> 16u) & 255u), float(row_b0 >> 24u));
        float4 b1 = float4(float(row_b1 & 255u), float((row_b1 >> 8u) & 255u), float((row_b1 >> 16u) & 255u), float(row_b1 >> 24u));
        float4 b2 = float4(float(row_b2 & 255u), float((row_b2 >> 8u) & 255u), float((row_b2 >> 16u) & 255u), float(row_b2 >> 24u));

        float k1 = wx * (1.0f / 255.0f);
        float k0 = wy * (1.0f / 255.0f);
        float k2 = wz * (1.0f / 255.0f);

        float3 acc3 = k1 * b0.xyz + k0 * b1.xyz + k2 * b2.xyz;
        h_max = max(h_max, max(k1 * b0.w, max(k0 * b1.w, k2 * b2.w)));
        w_x += saturate(acc3.x);
        w_y += saturate(acc3.y);
        w_z += saturate(acc3.z);
        acc_cov += cov;
    }

    st.height_acc = h_max;
    float sat_cov = saturate(acc_cov);

    RawView rv_A_1800 = make_raw(A_base, 0x1800u);
    float param_32y = asfloat(raw_load4(rv_A_1800, 32u).y);
    float param_112w = asfloat(raw_load4(rv_A_1800, 112u).w);

    float2 s_186 = heap_tex2d(h186).Sample(smp75, uv0).xy - 1.0f;
    float  m_237 = heap_tex2d(h237).Sample(s0, uv18zw).x;
    float2 m_a0  = heap_tex2darr(b1a0_32.w).Sample(s0, float3(uv18zw, 0.0f)).xy;
    float2 m_a1  = heap_tex2darr(b1a0_32.w).Sample(s0, float3(uv18zw, 1.0f)).xy;
    float2 m_a2  = heap_tex2darr(b1a0_32.w).Sample(s0, float3(uv18zw, 2.0f)).xy;
    float3 m_141 = heap_tex2d(h141).Sample(s0, uv18zw).xyz * 2.0f - 1.0f;

    st.splat_w = 1.0f - sat_cov * m_237;
    float2 acc_dxy = 0.5f
                   + (s_186 + m_a0) * (w_x * m_237)
                   + (s_186 + m_a1) * (w_y * m_237)
                   + (s_186 + m_a2) * (w_z * m_237);

    float2 comb_uv = acc_dxy + st.splat_w * (bump_xy * 0.5f);
    float2 norm_dec = comb_uv * 2.0f - 1.0f;
    float2 acc_dec  = acc_dxy * 2.0f - 1.0f;
    float2 scaled_n = (base_bump_scale != 1.0f) ? (base_bump_scale * norm_dec) : norm_dec;

    float zz = max(1e-4f, 1.0f - norm_dec.x * norm_dec.x - norm_dec.y * norm_dec.y);
    st.norm = normalize(scaled_n.x * bitan + scaled_n.y * tan_v + sqrt(zz) * vnorm);

    float edge_fade = 1.0f - param_32y * saturate(exp2(param_112w * log2(abs(acc_dec.x) + abs(acc_dec.y))));
    st.base_rgb   = in_rgb * edge_fade;
    st.splat_dxy  = acc_dec;
    st.wet_sum    = m_141.x * w_x + m_141.y * w_y + m_141.z * w_z;
    return st;
}

// =========================================================================
// Stage 2: Hex-Tile stochastic texture bombing (BB_1247..BB_2017)
// =========================================================================
struct HexTileResult {
    float3 rgb;
    float3 norm;
    float3 tan_v;
    float  fuzz_cov;
    float  fuzz_n_w;
    float4 fuzz_p;     // (%2144, %2138, %2141, %2142) before BB_2092 normalize, wait check:
    // Actually keep raw sums (%2035..%2040, %2041..%2043) so BB_2092 runs cleanly!
    float3 hex_raw_t;  // (%2043, %2042, %2041) = (y, x, z)
    float  r2035;
    float  r2036;
    float  r2037;
    float  r2038;
    float  r2039;
    float  r2040;
};

HexTileResult eval_hex_tile_layers(
    uint A_base, uint B_base,
    uint num_layers,
    float2 sv_pos, float2 uv11, float4 uv11_all,
    float3 base_rgb, float3 base_norm,
    float3 vnorm, float3 bitan, float3 tan_v
) {
    HexTileResult res;
    res.rgb       = float3(0.0f, 0.0f, 0.0f);
    res.norm      = float3(0.0f, 0.0f, 0.0f);
    res.tan_v     = float3(0.0f, 0.0f, 0.0f);
    res.fuzz_cov  = 0.0f;
    res.fuzz_n_w  = 0.0f;
    res.fuzz_p    = float4(0.0f, 0.0f, 0.0f, 0.0f);
    res.hex_raw_t = float3(0.0f, 0.0f, 0.0f);
    res.r2035     = 0.0f;
    res.r2036     = 0.0f;
    res.r2037     = 0.0f;
    res.r2038     = 0.0f;
    res.r2039     = 0.0f;
    res.r2040     = 0.0f;
    if (num_layers == 0u) return res;

    // Hoist quad derivatives of TEXCOORD11 outside the dynamic loop!
    float2 duv_dx = ddx_fine(uv11);
    float2 duv_dy = ddy_fine(uv11);

    RawView rv_B_40  = make_raw(B_base, 0x40u);
    RawView rv_A_6e0 = make_raw(A_base, 0x6e0u);
    uint frame_idx   = raw_load1(rv_A_6e0, 1520u);
    float dither     = ign_dither(sv_pos, frame_idx, 5u);

    for (uint i = 0u; i < num_layers; ++i) {
        uint e = i << 7u;
        uint3 tex_hdr = uint3(
            raw_load1(rv_B_40, e + 12u),
            raw_load1(rv_B_40, e + 28u),
            raw_load1(rv_B_40, e + 32u)
        );
        if (tex_hdr.x == 0u || tex_hdr.y == 0u || tex_hdr.z == 0u) continue;

        float4 m11 = heap_tex2d(tex_hdr.z).SampleLevel(s2, uv11, 0.0f);
        float2 p44 = asfloat(raw_load2(rv_B_40, e + 44u));
        uint2  p120 = raw_load2(rv_B_40, e + 120u);
        uint flags = p120.x;
        bool skip_norm = (flags & 1u) == 0u;
        bool flip_u = ((flags >> 2u) & 1u) == 1u;
        bool flip_v = ((flags >> 3u) & 1u) == 1u;

        // Hexagonal grid transform & stochastic simplex dithering
        float hx_s = 3.46409988f * p44.x;
        float inv_hx = 1.0f / hx_s;
        float hy = hx_s * uv11.y;
        float gv = 1.15470052f * hy;
        float gu = hx_s * uv11.x - 0.577350259f * hy;

        float fu = frac_lt1(gu);
        float fv = frac_lt1(gv);
        float delta = (1.0f - fu) - fv;
        int b0 = (0.0f < delta) ? 0 : 1;
        float sgn = (0.0f < delta) ? 1.0f : -1.0f;
        float fb = float(b0);

        float d0 = delta * sgn;
        float d1 = fu * sgn + fb;
        float d2 = fv * sgn + fb;
        float w0 = d0 * exp2(p44.y * log2(d0));
        float w1 = d1 * exp2(p44.y * log2(d1));
        float w2 = d2 * exp2(p44.y * log2(d2));
        float sum01 = w0 + w1;
        float sumW  = sum01 + w2;

        int2 v_off;
        if (dither > sum01 * (1.0f / sumW)) {
            v_off = int2(1 - b0, b0);
        } else if (dither > w0 * (1.0f / sumW)) {
            v_off = int2(b0, 1 - b0);
        } else {
            v_off = int2(b0, b0);
        }

        int2 cell = int2(int(floor(gu)), int(floor(gv))) + v_off;
        float2 c_f = float2(cell);
        float2 hex_center = float2(c_f.x + 0.5f * c_f.y, 0.866025388f * c_f.y) * inv_hx;

        float2 rot_tex = heap_tex2d(tex_hdr.y).Sample(s2, hex_center).xy;
        float sin_h;
        sin_cos_turns((12.9898005f * c_f.x + 78.2330017f * c_f.y) * 0.159154937f, sin_h);
        float rand_off = frac_lt1(43758.5469f * sin_h);

        float2 rvec = rot_tex * 2.0f - 1.0f;
        float rinv = rsqrt(dot(rvec, rvec));
        float ca = -rvec.x * rinv;
        float sa =  rvec.y * rinv;

        float2 rel = uv11 - hex_center;
        float4 p88 = asfloat(raw_load4(rv_B_40, e + 88u));
        float4 p52 = asfloat(raw_load4(rv_B_40, e + 52u));
        float3 p68 = asfloat(raw_load3(rv_B_40, e + 68u));
        float  p104 = asfloat(raw_load1(rv_B_40, e + 104u));

        float2 rot_uv = float2(sa * rel.x - ca * rel.y, ca * rel.x + sa * rel.y);
        float2 samp_uv = (hex_center + rand_off) + p88.y * rot_uv;
        bool neg_ca = ca < 0.0f;
        if (neg_ca && flip_u) samp_uv.x = 1.0f - samp_uv.x;
        if (neg_ca && flip_v) samp_uv.y = 1.0f - samp_uv.y;

        float2 grad_x = p88.y * duv_dx;
        float2 grad_y = p88.y * duv_dy;

        float4 s_alb = heap_tex2d(tex_hdr.x).SampleGrad(s0, samp_uv, grad_x, grad_y);
        float s_aux = 0.0f;
        if (p88.w != 0u) {
            float sc108 = asfloat(raw_load1(rv_B_40, e + 108u));
            s_aux = heap_tex2d(asuint(p88.w)).Sample(s0, uv11 * sc108).y;
        }

        float3 wn_vec = float3(0.0f, 1.0f, 0.0f);
        float3 bt_vec = float3(0.0f, 1.0f, 0.0f);
        if (!skip_norm) {
            uint h_nm = raw_load1(rv_B_40, e + 96u);
            float4 s_nm = heap_tex2d(h_nm).SampleGrad(s0, samp_uv, grad_x, grad_y);
            float3 nm_dec = s_nm.xyz * 2.0f - 1.0f;
            float nrm_inv = rsqrt(ca * ca + sa * sa);
            float nca = -ca * nrm_inv;
            float nsa = -sa * nrm_inv;
            float nx = nm_dec.x * nca + nm_dec.z * nsa;
            float nz = nm_dec.z * nca - nm_dec.x * nsa;
            float3 wn_raw = nm_dec.y * vnorm + nx * tan_v + nz * bitan;
            wn_vec = normalize(wn_raw);

            float nw = s_nm.w * 2.0f - 1.0f;
            float nz_sq = 1.0f - nw * nw;
            float sq_approx = asfloat(0x1fbd1df5 + (asint(nz_sq) >> 1));
            bt_vec = normalize(cross(vnorm, wn_vec) * nw + sq_approx * vnorm);
        }

        float lin_x = exp2(2.20000005f * log2(s_alb.x));
        float lin_z = exp2(2.20000005f * log2(s_alb.z));
        float lin_a = exp2(2.20000005f * log2(s_aux));

        float m_base = (p52.w * m11.y > 1.0f) ? (p68.x * (1.0f - m11.y)) : (p52.w * m11.y);
        float cov1 = saturate((p52.z * (lin_x * 2.0f - 1.0f)) * max(0.0f, m_base) + (p52.x * m11.y + p52.y));

        if (p120.y != 0u) {
            float2 uv_m = ((flags >> 5u) & 1u) != 0u ? uv11_all.zw : uv11_all.xy;
            cov1 *= heap_tex2d(p120.y).Sample(s0, uv_m).y;
        }

        float w_term = saturate(p68.y * m11.x * (1.0f - lin_a * p104) + p68.z);
        float weight = cov1 * lin_z;

        uint p2_u = raw_load1(rv_B_40, e + 4u);
        res.r2039 += (1.52590219e-05f * w_term) * float(p2_u & 65535u);
        res.r2040 += (1.52590219e-05f * w_term) * float(p2_u >> 16u);

        float3 layer_rgb = base_rgb;
        if ((flags & 16u) == 0u) {
            float3 c0 = asfloat(raw_load3(rv_B_40, e + 0u));
            float3 c1 = asfloat(raw_load3(rv_B_40, e + 16u));
            layer_rgb = lerp(c0, c1, lin_x);
        }

        if (weight > 1e-4f) {
            uint pk112 = raw_load1(rv_B_40, e + 112u);
            float w_s = weight * (1.0f / 255.0f);
            float w_rgb = w_s * float((pk112 >> 16u) & 255u);
            res.fuzz_cov += w_rgb;
            res.rgb      += w_rgb * layer_rgb;

            if (!skip_norm) {
                float wn_s = w_s * float(pk112 >> 24u);
                res.fuzz_n_w += wn_s;
                // wn_vec: (wn_vec.x, wn_vec.y, wn_vec.z); check exact original assignment:
                // %1699 (norm.x) -> %1923 (%1285), %1700 (norm.y) -> %1927 (%1286), %1698 (norm.z) -> %1948 (%1282)
                res.norm      += wn_s * (wn_vec - res.norm);
                // %1701 (bt_raw.y = bt.x) -> %1925 (%1295 -> %2043), %1703 (bt_raw.x = bt.y) -> %1930 (%1294 -> %2042), %1702 (bt_raw.z) -> %1946 (%1293 -> %2041)
                res.hex_raw_t += wn_s * (bt_vec - res.hex_raw_t);

                float b0_n = float(pk112 & 255u) * (1.0f / 255.0f);
                float b1_n = float((pk112 >> 8u) & 255u) * (1.0f / 255.0f);
                res.r2038 += wn_s * b0_n;
                res.r2037 += wn_s * b1_n;

                uint pk36 = raw_load1(rv_B_40, e + 36u);
                res.r2035 += (1.52590219e-05f * wn_s) * float(pk36 & 65535u);
                res.r2036 += (1.52590219e-05f * wn_s) * float(pk36 >> 16u);
            }
        }
    }
    return res;
}

// =========================================================================
// Overlay helpers: Tbl(A, 0xa40) + Tbl(A, 0x300) tri-channel blend + HSV
// =========================================================================
float3 ramp3_color_255(uint c_lo, uint c_mid, uint c_hi, float t) {
    float3 lo  = unpack_rgb8_raw(c_lo);
    float3 mid = unpack_rgb8_raw(c_mid);
    float3 hi  = unpack_rgb8_raw(c_hi);
    return (t < 0.5f) ? lerp(lo, mid, t * 2.0f) : lerp(mid, hi, (t - 0.5f) * 2.0f);
}

float3 hsv_sat_scale(float3 rgb, float sat_mul) {
    if (sat_mul == 1.0f) return rgb;
    float gb_max = max(rgb.g, rgb.b);
    float gb_min = min(rgb.g, rgb.b);
    bool g_lt_b = rgb.g < rgb.b;
    float c_min_r = min(rgb.r, gb_max);
    float c_max   = max(rgb.r, gb_max);
    float c_min   = min(c_min_r, gb_min);
    float offset  = (rgb.r < gb_max) ? (g_lt_b ? (2.0f / 3.0f) : (-1.0f / 3.0f)) : (g_lt_b ? -1.0f : 0.0f);
    float span    = c_max - c_min;
    float denom_v = c_max + 1e-10f;
    float denom_h = 6.0f * span + 1e-10f;
    float hue     = abs((c_min_r - gb_min) / denom_h + offset);
    float sat     = sat_mul * (span / denom_v);
    float3 rgb_p = float3(
        saturate(abs(abs(hue * 6.0f - 3.0f) - 1.0f) - 1.0f),
        saturate(2.0f - abs(hue * 6.0f - 2.0f)),
        saturate(2.0f - abs(hue * 6.0f - 4.0f))
    );
    return ((rgb_p - 1.0f) * sat + 1.0f) * c_max;
}

void eval_overlay_tri(
    RawView rv_A_300, uint row_idx, float2 uv,
    SamplerState smp80,
    inout float3 io_rgb, inout float io_mask_out
) {
    uint4 r52 = raw_load4(rv_A_300, row_idx * 100u + 52u);
    uint4 r68 = raw_load4(rv_A_300, row_idx * 100u + 68u);
    uint4 r84 = raw_load4(rv_A_300, row_idx * 100u + 84u);
    uint3 r0  = raw_load3(rv_A_300, row_idx * 100u + 0u);
    uint  r32w = raw_load1(rv_A_300, row_idx * 100u + 32u);

    uint flags = r68.w;
    float sat_mul = asfloat(r52.w);
    uint tex_id = r0.x;
    if ((r0.x | r0.z) == 0u || tex_id == 0u) return;

    float4 smp = ((flags & 1048576u) != 0u)
        ? unpack_rgba8_f(tex_id)
        : heap_tex2d(tex_id).Sample(smp80, uv);

    float alpha_scale = float(r32w >> 24u) * (smp.w * (1.0f / 255.0f));
    if ((flags & 4096u) != 0u) return;

    uint3 stops[3];
    stops[0] = uint3(r52.x, r52.y, r52.z);
    stops[1] = uint3(r68.x, r68.y, r68.z);
    stops[2] = uint3(r84.x, r84.y, r84.z);

    float3 acc_rgb = smp.rgb;
    float acc_m = alpha_scale;
    bool any_stop = false;

    if (stops[0].y >= 16777216u) {
        any_stop = true;
        float w0 = float(stops[0].y >> 24u) * (1.0f / 255.0f);
        acc_rgb = ramp3_color_255(stops[0].x, stops[0].y, stops[0].z, smp.g) * (1.0f / 255.0f) * w0;
        acc_m = 0.0f;
    }
    if (stops[1].y >= 16777216u) {
        if (!any_stop) { any_stop = true; acc_rgb = float3(0.0f, 0.0f, 0.0f); acc_m = 0.0f; }
        float w1 = (float(stops[1].y >> 24u) * (1.0f / 255.0f)) * smp.r;
        float3 c1 = ramp3_color_255(stops[1].x, stops[1].y, stops[1].z, smp.g) * (1.0f / 255.0f);
        acc_rgb = lerp(acc_rgb, c1, w1);
        acc_m   = min(max(acc_m, smp.r), alpha_scale);
    }
    if (stops[2].y >= 16777216u) {
        if (!any_stop) { any_stop = true; acc_rgb = float3(0.0f, 0.0f, 0.0f); acc_m = 0.0f; }
        float w2 = (float(stops[2].y >> 24u) * (1.0f / 255.0f)) * smp.b;
        float3 c2 = ramp3_color_255(stops[2].x, stops[2].y, stops[2].z, smp.g) * (1.0f / 255.0f);
        acc_rgb = lerp(acc_rgb, c2, w2);
        acc_m   = min(max(acc_m, smp.b), alpha_scale);
    }
    if (!any_stop || (stops[1].y < 16777216u && stops[2].y < 16777216u)) {
        acc_m = alpha_scale;
    }

    float3 adj_rgb = hsv_sat_scale(acc_rgb, sat_mul);
    float mul_k = float((r84.w >> 8u) & 255u) * (1.0f / 255.0f);
    float3 tint = lerp(float3(1.0f, 1.0f, 1.0f), io_rgb, mul_k);
    float3 tinted = adj_rgb * tint;

    io_rgb = ((flags & 65536u) == 0u)
        ? lerp(io_rgb, tinted, acc_m)
        : (tinted + (1.0f - acc_m) * io_rgb);
    io_mask_out = acc_m;
}

// =========================================================================
// Rain Puddle Worley Voronoi Ripples (BB_6798..BB_7321)
// =========================================================================
float2 eval_puddle_ripples(
    RawView rv_A_6e0, uint puddle_hdr, uint flags_68w, uint r16_word,
    float2 uv0, float mask_w, SamplerState smp_puddle, float2 base_dxy
) {
    float2 smp = ((flags_68w & 16777216u) != 0u)
        ? float2(float(r16_word & 255u), float((r16_word >> 8u) & 255u)) * (1.0f / 255.0f)
        : heap_tex2d(r16_word).Sample(smp_puddle, uv0).xy;

    if (smp.x <= 0.0f) return base_dxy;

    float3 hdr_f = unpack_rgb8_f(puddle_hdr);
    float density_k = hdr_f.x * smp.x;
    float time_v    = hdr_f.y * smp.y;
    float rad_k     = hdr_f.z;

    float inv_t_sq = 1.0f / max(1e-4f, time_v * time_v);
    float grid_n = ceil(sqrt(max(1.0f, 7698.00439f * inv_t_sq)));
    float2 guv = (256.0f + uv0) * grid_n;
    float2 gcell = floor(guv);
    float2 gfrac = float2(frac_lt1(guv.x), frac_lt1(guv.y));

    float min_d2 = 1e9f;
    uint2 best_cell = uint2(0u, 0u);

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        uint cy = uint(int(gcell.y + float(dy)));
        uint hy = (12616645u * (cy & 0x00ffffffu)) + 1013904223u;
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            uint cx = uint(int(gcell.x + float(dx)));
            uint hx = 12616645u * (cx & 0x00ffffffu) + 1013904223u;
            uint s0_w = (12616645u * (hy & 0x00ffffffu)) + hx;
            uint s1_w = (12616645u * (s0_w & 0x00ffffffu)) + hy;
            uint k0 = s0_w ^ (s0_w >> 12u);
            uint k1 = s1_w ^ (s1_w >> 12u);
            uint m0 = (12616645u * (k1 & 0x00ffffffu)) + k0;
            uint m1 = (12616645u * (m0 & 0x00ffffffu)) + k1;
            uint jx = (m0 & 0x00ffffffu) ^ (m0 >> 12u);
            uint jy = (m1 & 0x00ffffffu) ^ (m1 >> 12u);
            float2 jitter = float2(float(jx), float(jy)) * 5.96046448e-08f;
            float2 diff = float2(float(dx) - gfrac.x + jitter.x, float(dy) - gfrac.y + jitter.y);
            float d2 = dot(diff, diff);
            bool closer = (dx == -1 && dy == -1) ? (d2 <= 1.0f) : (d2 <= min_d2);
            if (closer) {
                min_d2 = d2;
                best_cell = uint2(cx, cy);
            }
        }
    }

    uint c0 = (12616645u * (best_cell.x & 0x00ffffffu)) + 1013904223u;
    uint c1 = (12616645u * (best_cell.y & 0x00ffffffu)) + 1013904223u;
    uint c2 = 4910730u * (c1 & 0x00ffffffu) + c0;
    uint c3 = 4910730u * (c2 & 0x00ffffffu) + c1;
    uint c4 = (c2 & 0x00ffffffu) * (c3 & 0x00ffffffu) + asuint(-1169494390);
    uint k2 = c2 ^ (c2 >> 12u);
    uint k3 = c3 ^ (c3 >> 12u);
    uint k4 = c4 ^ (c4 >> 12u);
    uint p0 = (k3 & 0x00ffffffu) * (k4 & 0x00ffffffu) + k2;
    uint p1 = (p0 & 0x00ffffffu) * (k4 & 0x00ffffffu) + k3;

    float r_prob = float(p0 & 0x00ffffffu) * 5.96046448e-08f;
    if (r_prob < density_k) {
        uint p2 = (p1 & 0x00ffffffu) * (k4 & 0x00ffffffu) + k4;
        float r_a = float(p1 & 0x00ffffffu) * 5.96046448e-08f;
        float r_ph = float(p2 & 0x00ffffffu) * 5.96046448e-08f;
        float2 p_1660 = asfloat(raw_load2(rv_A_6e0, 1660u));
        float r2 = rad_k * rad_k;
        float rad = sqrt(r2 - min(0.00374087133f, r2 * r2 * 0.5f));
        float amp_k = r_a * lerp(1.0f - p_1660.x, 1.0f, saturate(p_1660.y * rad_k));
        float amp = saturate(1.0f - (1.0f - amp_k) / (1.0f + amp_k * (rad - 1.0f)));
        float rs;
        float2 sc = sin_cos_turns(r_ph, rs);
        return base_dxy + mask_w * sqrt(amp) * float2(sc.y, sc.x);
    }
    return base_dxy;
}

void eval_overlays_12(
    uint A_base, uint B_base, uint c329, uint b443, float4 tc2, SamplerState smp80,
    inout float3 st_rgb, out int out_idx_ov
) {
    RawView rv_B_0   = make_raw(B_base, 0x0u);
    RawView rv_A_a40 = make_raw(A_base, 0xa40u);
    RawView rv_A_300 = make_raw(A_base, 0x300u);
    uint mat_a40 = raw_load1(rv_B_0, 72u);
    out_idx_ov = asint(raw_load1(rv_A_a40, (c329 << 8u) + (mat_a40 << 2u)));
    if (out_idx_ov < 0 && ((b443 >> 16u) & 255u) != 255u) {
        out_idx_ov = asint(raw_load1(rv_A_a40, (c329 << 8u) + (((b443 >> 16u) & 255u) << 2u)));
    }
    if (out_idx_ov < 0) return;
    float dummy_m = 0.0f;
    eval_overlay_tri(rv_A_300, uint(out_idx_ov),      tc2.xy, smp80, st_rgb, dummy_m);
    eval_overlay_tri(rv_A_300, uint(out_idx_ov) + 1u, tc2.zw, smp80, st_rgb, dummy_m);
}

void eval_overlay_3(
    uint A_base, RawView rv_A_6e0, int idx_ov, float2 tc0, float3 vnorm, SamplerState smp80,
    inout float3 st_rgb, inout float3 st_norm, inout float2 st_dxy,
    inout float st_det_k, inout float st_coat_w, inout float st_rough,
    inout float st_ao, inout float st_w
) {
    if (idx_ov < 0) return;
    RawView rv_A_300 = make_raw(A_base, 0x300u);
    uint row2 = uint(idx_ov) + 2u;
    uint3 r0   = raw_load3(rv_A_300, row2 * 100u + 0u);
    uint  r16  = raw_load1(rv_A_300, row2 * 100u + 16u);
    uint  r32w = raw_load1(rv_A_300, row2 * 100u + 32u);
    uint4 r68  = raw_load4(rv_A_300, row2 * 100u + 68u);
    if ((r0.x | r0.z) != 0u) {
        float ov2_m = 0.0f;
        eval_overlay_tri(rv_A_300, row2, tc0, smp80, st_rgb, ov2_m);
        uint flags = r68.w;
        if (r0.y != 0u && ov2_m > 0.0f) {
            float2 p_nm = ((flags & 2097152u) != 0u)
                ? float2(float(r0.y & 255u), float((r0.y >> 8u) & 255u)) * (1.0f / 255.0f)
                : heap_tex2d(r0.y).Sample(s2, tc0).xy;
            if (((flags >> 15u) & 1u) == 1u) st_det_k *= (1.0f - ov2_m);
            if ((flags & 512u) != 0u) st_norm = lerp(st_norm, vnorm, ov2_m);
            st_dxy += (p_nm * 2.0f - 1.0f) * ov2_m;
        }
        if (r0.z != 0u) {
            float3 p_rm = ((flags & 4194304u) != 0u)
                ? unpack_rgb8_f(r0.z)
                : heap_tex2d(r0.z).Sample(s2, tc0).xyz;
            st_coat_w = lerp(st_coat_w, p_rm.x, ov2_m);
            st_rough  = mad(p_rm.y, ov2_m, (1.0f - ov2_m) * st_rough);
            st_ao     = min(st_ao, mad(p_rm.z, ov2_m, 1.0f - ov2_m));
        }
        if (r16 != 0u && ov2_m > 0.0f) {
            st_dxy = eval_puddle_ripples(rv_A_6e0, r32w, flags, r16, tc0, ov2_m, s2, st_dxy);
        }
        st_w = mad(ov2_m, 1.0f - st_w, st_w);
    }
}

void eval_overlays(
    uint A_base, uint B_base, RawView rv_A_6e0,
    uint c329, uint b443, float4 tc2, float2 tc0, float3 vnorm, SamplerState smp80,
    inout float3 st_rgb, inout float3 st_norm, inout float2 st_dxy,
    inout float st_det_k, inout float st_coat_w, inout float st_rough,
    inout float st_ao, inout float st_w
) {
    int idx_ov;
    eval_overlays_12(A_base, B_base, c329, b443, tc2, smp80, st_rgb, idx_ov);
    eval_overlay_3(A_base, rv_A_6e0, idx_ov, tc0, vnorm, smp80,
                   st_rgb, st_norm, st_dxy, st_det_k, st_coat_w, st_rough, st_ao, st_w);
}

float3 eval_b_a0_ramp(RawView rv, uint p, uint base_off, float g) {
    bool lo = (g < 0.5f);
    float t = (lo ? g : (g - 0.5f)) * 2.0f;
    float3 a = asfloat(raw_load3(rv, p + base_off + (lo ? 16u : 0u)));
    float3 b = asfloat(raw_load3(rv, p + base_off + (lo ? 0u : 32u)));
    return lerp(a, b, t);
}

float eval_det_slice(float c_176_y, float lodb, RawView rv_B_1a0, CbvView cv_C_0, uint b445) {
    if (c_176_y >= 0.0f) return c_176_y;
    uint ui = uint(0.5f + lodb);
    uint4 m16 = raw_load4(rv_B_1a0, 16u);
    uint3 bits = (m16.x & b445 & m16.y) != 0xffffffffu ? uint3(b445, m16.x, m16.y) : cbv_load4(cv_C_0, 192u).xyz;
    uint sh = (ui << 1u) & 31u;
    uint sl = ((((bits.y >> sh) & 3u) << 2u) | ((bits.x >> sh) & 3u) | (((bits.z >> sh) & 3u) << 4u)) & 255u;
    return float(sl);
}

// =========================================================================
// Main entry
// =========================================================================
PSOutput main(PSInput IN) {
    uint A_base  = ud[2].x;
    uint B_base  = ud[2].y;
    uint C_base  = ud[2].z;
    uint mat_off = ud[3].z;

    RawView rv_A_ac0  = make_raw(A_base, 0xac0u);
    RawView rv_B_20   = make_raw(B_base, 0x20u);
    RawView rv_A_b20  = make_raw(A_base, 0xb20u);
    RawView rv_A_20   = make_raw(A_base, 0x20u);
    RawView rv_B_1a0  = make_raw(B_base, 0x1a0u);
    RawView rv_A_1800 = make_raw(A_base, 0x1800u);
    CbvView cv_C_0    = make_cbv(C_base, 0x0u);

    uint h90         = raw_load1(rv_A_ac0, mat_off);
    uint4 ac0_4      = raw_load4(rv_A_ac0, mat_off + 4u);
    uint4 ac0_20     = raw_load4(rv_A_ac0, mat_off + 20u);
    uint2 ac0_36     = raw_load2(rv_A_ac0, mat_off + 36u);
    uint h237        = raw_load1(rv_A_ac0, mat_off + 44u);

    uint b20_val     = raw_load1(rv_B_20, 20u);
    uint b220        = raw_load1(rv_A_b20, b20_val * 48u + 28u);
    uint b254        = raw_load1(rv_A_b20, (b20_val * 48u) | 4u);
    uint c329        = b254 & 65535u;
    uint obj_slot    = b220 >> 16u;
    uint obj_off     = obj_slot * 416u;

    uint4 c_64       = cbv_load4(cv_C_0, 64u);
    uint4 c_96       = cbv_load4(cv_C_0, 96u);
    uint2 c_128_xy   = cbv_load4(cv_C_0, 128u).xy;
    float base_bump  = asfloat(c_64.w);
    float2 uv_scale  = asfloat(c_128_xy);

    if (uv_scale.x == 0.0f || uv_scale.y == 0.0f) {
        float2 p332 = asfloat(raw_load2(rv_A_20, obj_off + 332u));
        float2 c160 = asfloat(cbv_load4(cv_C_0, 160u).zw);
        uv_scale = mad(mad(p332.x, c160, -1.0f), p332.y, 1.0f);
    }

    SamplerState smp75 = SamplerDescriptorHeap[75];
    SamplerState smp80 = SamplerDescriptorHeap[80];
    SamplerState smp82 = SamplerDescriptorHeap[82];

    float2 bump_xy = heap_tex2d(ac0_20.w).Sample(smp75, IN.tc0.xy).xy * 2.0f - 1.0f;
    float4 c_16_xyzw = cbv_load4(cv_C_0, 16u);
    float4 c_0_xyzw  = cbv_load4(cv_C_0, 0u);
    float4 b1a0_0    = raw_load4(rv_B_1a0, 0u);
    uint b443        = b1a0_0.z;
    uint b445        = b1a0_0.w;

    float2 samp_uv0  = IN.tc0.xy * uv_scale;
    float3 smp_150   = heap_tex2d(ac0_20.x).Sample(s0, IN.tc0.xy).xyz;
    float4 gath_184  = heap_tex2d(ac0_36.x).GatherGreen(s1, IN.tc0.xy);
    float  smp_184_x = heap_tex2d(ac0_36.x).Sample(s0, IN.tc0.xy).x;
    float3 smp_90    = heap_tex2d(h90).Sample(s0, IN.tc0.xy).xyz;
    float3 smp_154   = heap_tex2d(ac0_20.z).Sample(smp82, IN.tc0.xy).xyz;

    float g_max = max(max(gath_184.x, gath_184.z), max(gath_184.y, gath_184.w));
    float g_min = min(min(gath_184.x, gath_184.z), min(gath_184.y, gath_184.w));

    // Tangent frame (tc1 = normal, tc5 = tangent, tc6 = bitangent)
    float3 vnorm = normalize(IN.tc1.xyz);
    float3 b_in  = normalize(IN.tc5.xyz);
    float3 bitan = normalize(b_in - dot(b_in, vnorm) * vnorm);
    float3 t_in  = normalize(IN.tc6.xyz);
    float3 tan_v = normalize(IN.tc6.xyz - dot(IN.tc6.xyz, bitan) * bitan);

    float2 scaled_bump = (base_bump != 1.0f) ? (base_bump * bump_xy) : bump_xy;
    float bump_alpha_k = asfloat(c_0_xyzw.z);
    float v538 = (bump_alpha_k > 0.0f) ? mad(bump_alpha_k, smp_150.z - 1.0f, 1.0f) : 1.0f;
    float v526 = min(asfloat(c_96.z), IN.tc0.z);
    float v536 = saturate(smp_150.x - asfloat(c_96.x));

    // Overlay / brightness tint pass on smp_154
    float tint_k = float(b443 & 255u) * (1.0f / 255.0f);
    float3 rgb0 = smp_154;
    if (tint_k != 0.0f) {
        float w112z = asfloat(raw_load4(rv_A_1800, 112u).z);
        float ov_m = saturate(1.0f - mad(w112z, smp_90.z - 0.5f, 0.5f));
        float3 sq = sqrt(smp_154);
        float3 s1 = saturate(1.0f - sq);
        float3 a = mad(-ov_m, s1, 1.0f);
        float3 b = mad(2.0f, a, -(2.0f * sq * ov_m + 1.0f));
        float3 c = mad(b, round(sq), 2.0f * sq * ov_m);
        rgb0 = mad(c * c - smp_154, tint_k, smp_154);
    }

    if (cbv_load4(cv_C_0, 144u).w != 0u) {
        float3 smp_152 = heap_tex2d(ac0_20.y).Sample(smp82, IN.tc0.xy).xyz;
        float w392 = asfloat(raw_load1(rv_A_20, obj_off + 392u));
        rgb0 = lerp(rgb0, smp_152, w392);
    }

    uint4 b1a0_32 = raw_load4(rv_B_1a0, 32u);
    SurfaceState surf = eval_biome_layers(
        A_base, B_base, b1a0_32, b443, bump_xy, scaled_bump, base_bump,
        vnorm, b_in, t_in, bitan, tan_v, rgb0, IN.tc0.xy, IN.tc18.zw,
        ac0_36.y, h237, ac0_4.z, smp75
    );

    float acc_ao = saturate(surf.wet_sum);
    float acc_cov = saturate(-surf.wet_sum);
    float w388 = asfloat(raw_load1(rv_A_20, obj_off + 388u));
    float w412 = asfloat(raw_load1(rv_A_20, obj_off + 412u));
    float a1800_96w = asfloat(raw_load4(rv_A_1800, 96u).w);
    float4 a1800_96 = asfloat(raw_load4(rv_A_1800, 96u));

    float v1229 = mad(a1800_96.x, smp_90.y - 1.0f, 1.0f) * smp_90.x;
    float v1234 = clamp((0.6f * w412) * mad(0.8f, exp2(0.28f * log2(acc_ao)) - acc_cov, max(2.0f * surf.height_acc, 0.7f * w388)), -1.0f, 1.0f);

    RawView rv_B_180 = make_raw(B_base, 0x180u);
    uint num_hex = raw_load1(rv_B_180, 0u);
    HexTileResult hex = eval_hex_tile_layers(
        A_base, B_base, num_hex,
        IN.pos.xy, IN.tc11.xy, IN.tc11,
        surf.base_rgb, surf.norm, vnorm, bitan, tan_v
    );

    float v2046 = saturate(hex.fuzz_cov);
    float v2082 = saturate(1.0f - saturate(hex.fuzz_n_w) * v2046);
    float v2085 = v1229 * v2082;

    RawView rv_A_6e0 = make_raw(A_base, 0x6e0u);
    uint frame_idx = raw_load1(rv_A_6e0, 1520u);
    bool cond_2090 = saturate(hex.fuzz_n_w) > ign_dither(IN.pos.xy, frame_idx, 56u);

    // BB_2092..BB_2137
    float3 hex_n = float3(0.0f, 1.0f, 0.0f);
    float v2138 = 0.5f, v2141 = 1.0f, v2142 = 1.0f, v2144 = 0.5f;
    if (cond_2090) {
        float inv_f = 1.0f / max(1e-6f, hex.fuzz_n_w);
        v2138 = hex.r2038 * inv_f;
        v2141 = hex.r2035 * inv_f;
        v2142 = hex.r2036 * inv_f;
        v2144 = hex.r2037 * inv_f;
        float3 hnt = normalize(hex.hex_raw_t);
        hex_n = normalize(hex.norm - dot(hex.norm, hnt) * hnt);
    }

    // BB_2155..BB_2224
    uint   b2162 = raw_load1(rv_A_20, obj_off + 356u);
    float2 p2168 = asfloat(raw_load2(rv_A_20, obj_off + 96u));
    uint   c2c0_off = b2162 * 60u;
    RawView rv_A_2c0 = make_raw(A_base, 0x2c0u);
    float4 m2230 = asfloat(raw_load4(rv_A_2c0, c2c0_off + 0u));
    float2 m2252 = asfloat(raw_load2(rv_A_2c0, c2c0_off + 16u));
    float3 m2240 = asfloat(raw_load3(rv_A_2c0, c2c0_off + 36u));

    RawView rv_B_a0 = make_raw(B_base, 0xa0u);
    uint b_a0_32 = raw_load1(rv_B_a0, 32u);

    float base_spec = p2168.x + m2240.y;
    float3 base_rgb_m = surf.base_rgb * m2230.xyz;

    // State carried across b_a0 loops / BB_7761 before unified GBuffer tail
    float3 st_rgb    = base_rgb_m;
    float3 st_norm   = surf.norm;
    float  st_spec   = base_spec;
    float  st_rough  = m2240.x;
    float  st_ao     = v2085;
    float  st_w      = smp_90.y;
    float  st_det_k  = base_bump;
    float2 st_dxy    = float2(0.0f, 0.0f);
    float3 st_sp_rgb = float3(m2230.w, m2252.x, m2252.y);
    float  st_coat_w = 0.0f;
    bool   run_b_a0  = (b_a0_32 & 65535u) != 0u;

    if (run_b_a0) {
        st_det_k = surf.bump_scale;
        bool has_bit1 = (b_a0_32 & 1u) != 0u;
        if (has_bit1) {
            st_spec = asfloat(raw_load1(rv_B_a0, 4u)) + base_spec;
        }
        float v2365 = has_bit1 ? saturate(p2168.y + asfloat(raw_load1(rv_B_a0, 0u))) : p2168.y;
        float2 l3_dxy = float2(0.0f, 0.0f);
        float  l3_w   = 1.0f;

        if ((b_a0_32 & 2u) != 0u) {
            uint h_l3 = raw_load1(rv_B_a0, 8u);
            uint cnt3 = h_l3 >> 28u;
            uint str3 = (h_l3 >> 16u) & 4095u;
            uint ptr3 = h_l3 & 65535u;
            for (uint k = 0u; k < cnt3; ++k) {
                uint p = ptr3 + k * str3;
                float4 p0  = asfloat(raw_load4(rv_B_a0, p + 0u));
                float4 p28 = asfloat(raw_load4(rv_B_a0, p + 28u));
                float  p44 = asfloat(raw_load1(rv_B_a0, p + 44u));
                uint   t_m = asuint(p0.x);
                uint   t_n = asuint(p0.y);
                float2 uv_l = float2(mad(p28.w, IN.tc11.x, p28.y), mad(p44, IN.tc11.y, p28.z));
                float  m_v = (t_m == 0u) ? 1.0f : heap_tex2d(t_m).Sample(s2, IN.tc11.xy).x;
                float  cov = p0.w * saturate(m_v * p0.z);
                float2 snm = (t_n == 0u) ? float2(0.5f, 0.5f) : heap_tex2d(t_n).Sample(s0, uv_l).xy;
                float2 dn  = (snm * 2.0f - 1.0f) * (p28.x * cov);
                l3_dxy = mad(float2(sign_nz(p28.w), sign_nz(p44)) * dn - l3_dxy, cov, l3_dxy);
                l3_w *= (1.0f - cov);
            }
            float2 wxy = l3_dxy * surf.splat_w;
            float3 d_tan = wxy.x * IN.tc13.xyz + wxy.y * IN.tc19.xyz;
            float2 dt_uv = float2(dot(d_tan, tan_v) + surf.splat_dxy.y, dot(d_tan, bitan) + surf.splat_dxy.x);
            float2 base_n = float2(dot(st_norm, tan_v), dot(st_norm, bitan));
            float2 blend_n = lerp(dt_uv * surf.bump_scale, base_n, l3_w);
            float zz = max(1e-4f, 1.0f - dot(blend_n, blend_n));
            st_norm = blend_n.x * tan_v + blend_n.y * bitan + sqrt(zz) * vnorm;
        }

        // Loop 4 (bit 16)
        float l4_alpha = 1.0f;
        float l4_metal = m2240.z;
        float l4_rough = m2240.x;
        float l4_spec  = st_spec;
        if ((b_a0_32 & 16u) != 0u) {
            uint h_l4 = raw_load1(rv_B_a0, 12u);
            uint cnt4 = h_l4 >> 28u;
            uint str4 = (h_l4 >> 16u) & 4095u;
            uint ptr4 = h_l4 & 65535u;
            if (cnt4 != 0u) {
                float tint_a = mad(a1800_96.y, smp_90.y - 1.0f, 1.0f);
                for (uint k = 0u; k < cnt4; ++k) {
                    uint p = ptr4 + k * str4;
                    float4 p0  = asfloat(raw_load4(rv_B_a0, p + 0u));
                    float2 p16 = asfloat(raw_load2(rv_B_a0, p + 16u));
                    uint   t_m = asuint(p0.x);
                    float  m_v = (t_m == 0u) ? 1.0f : heap_tex2d(t_m).Sample(s2, IN.tc11.xy).x;
                    float  c4  = tint_a * (p16.y * saturate(m_v * p16.x));
                    l4_rough += p0.y * c4;
                    l4_metal += p0.z * c4;
                    l4_spec  += p0.w * c4;
                    l4_alpha *= mad(-p16.y * saturate(m_v * p16.x), tint_a, 1.0f);
                }
            }
        }

        // Shared Tbl(A, 0x40) / Tbl(B, 0x100) block (BB_2711..2812)
        uint w2718 = raw_load1(rv_A_20, obj_off + 360u);
        uint w2723 = b1a0_0.z;
        if (w2718 != 0u && w2723 != 0u) {
            uint idx_b100 = table_entry(B_base, 0x100u) & TEX_MASK;
            float3 s_b100 = heap_tex2d(idx_b100).Sample(s2, IN.tc11.xy).xyz;
            uint t_ch = w2723 - 1u;
            float ch = (t_ch == 1u) ? s_b100.y : ((t_ch == 2u) ? s_b100.z : s_b100.x);
            float f_ch = ch * 2.0f - 1.0f;
            RawView rv_A_40 = make_raw(A_base, 0x40u);
            uint a40_off = w2718 * 48u;
            float4 f0 = asfloat(raw_load4(rv_A_40, a40_off + 0u));
            float4 f1 = asfloat(raw_load4(rv_A_40, a40_off + 16u));
            float4 f2 = asfloat(raw_load4(rv_A_40, a40_off + 32u));
            l4_rough  = mad(-saturate(mad(f_ch, -f1.x, f1.y)), f0.w, mad(f0.x, saturate(mad(f_ch, f0.y, f0.z)), l4_rough));
            l4_spec   = mad(-saturate(mad(f_ch, -f2.z, f2.w)), f2.y, mad(f1.z, saturate(mad(f_ch, f1.w, f2.x)), l4_spec));
            l4_alpha *= (1.0f - abs(f_ch));
        }

        float pos_damp = saturate(v1234);
        float neg_damp = saturate(-v1234);
        float l4_val = saturate(max(l4_spec, pos_damp) - neg_damp);
        float v2835 = saturate(mad(saturate(-max(l4_spec, pos_damp) + neg_damp), 0.5f, v2365));

        // Loop 5 (bit 32): Tbl(B, 0xa0)[16]
        float  l5_rough = l4_rough;
        float  l5_metal = l4_metal;
        float  l5_val   = l4_val;
        float  l5_alpha = l4_alpha;
        float  l5_w364  = smp_150.y;
        float2 l5_dxy   = float2(0.0f, 0.0f);
        if ((b_a0_32 & 32u) != 0u) {
            uint h_l5 = raw_load1(rv_B_a0, 16u);
            uint cnt5 = h_l5 >> 28u;
            uint str5 = (h_l5 >> 16u) & 4095u;
            uint ptr5 = h_l5 & 65535u;
            for (uint k = 0u; k < cnt5; ++k) {
                uint p = ptr5 + k * str5;
                uint4  p0  = raw_load4(rv_B_a0, p + 0u);
                float4 p16 = asfloat(raw_load4(rv_B_a0, p + 16u));
                float4 p32 = asfloat(raw_load4(rv_B_a0, p + 32u));
                float4 p48 = asfloat(raw_load4(rv_B_a0, p + 48u));
                uint4  p64 = raw_load4(rv_B_a0, p + 64u);
                uint3  p80 = raw_load3(rv_B_a0, p + 80u);

                float2 m_uv = mad(float2(p32.w, p48.x), float2(p48.z * IN.tc11.x - p48.y * IN.tc11.y, p48.y * IN.tc11.x + p48.z * IN.tc11.y), float2(p32.y, p32.z));
                float m64w = (p64.w == 0u) ? 1.0f : heap_tex2d(p64.w).Sample(s0, m_uv).x;
                float m64z = (p64.z == 0u) ? 1.0f : heap_tex2d(p64.z).Sample(s2, IN.tc11.xy).x;

                float s_m64z = saturate(m64z * p16.x);
                float s_m64w = saturate(m64w * p0.w);
                float denom = saturate(1.0f - (p32.x + exp2(p16.w * log2(s_m64z))));
                float w_blend = mad(asfloat(p64.y) * (p16.y * s_m64z), saturate(s_m64w * (1.0f / denom)), asfloat(p64.x));
                float m_active = (p48.w <= w_blend) ? w_blend : 0.0f;
                float m_cov    = (p48.w <= w_blend) ? w_blend : 0.0f;

                if ((p0.x | p0.y | p0.z) != 0u) {
                    l5_alpha = (1.0f - m_cov) * l5_alpha;
                    l5_rough = mad(m_cov, asfloat(p0.x) + (l4_rough - l5_rough), l5_rough);
                    l5_metal = mad(m_cov, asfloat(p0.y) + (l4_metal - l5_metal), l5_metal);
                    l5_val   = mad(m_cov, asfloat(p0.z) + (l4_val   - l5_val),   l5_val);
                }
                float2 nm5 = (p80.x == 0u) ? float2(0.5f, 0.5f) : heap_tex2d(p80.x).Sample(s0, m_uv).xy;
                float dn_k = p16.z * (((p80.z & 1u) == 1u) ? (p16.y * s_m64z) : m_active);
                float2 dn5 = (nm5 * 2.0f - 1.0f) * dn_k * float2(sign_nz(p32.w), sign_nz(p48.x));
                l5_dxy.x += p48.z * dn5.x + p48.y * dn5.y;
                l5_dxy.y += p48.z * dn5.y - p48.y * dn5.x;
                if (p80.y != 0u) {
                    float s_w = heap_tex2d(p80.y).Sample(s0, m_uv).x;
                    l5_w364 = mad(s_w - l5_w364, m_cov, l5_w364);
                }
            }
        }

        // Tbl(B, 0x120) 3D LUTs (BB_3186..BB_3290)
        Texture3D<float4> lut_b120 = ResourceDescriptorHeap[table_entry(B_base, 0x120u) & TEX_MASK];
        float3 col_a = float3(m2230.w, m2252.x, m2252.y);
        if (m2240.z != l5_metal || m2240.x != (l5_rough - hex.r2040) || m2240.y != (l5_val - hex.r2039)) {
            col_a = lut_b120.Sample(s2, float3(saturate((l5_rough - hex.r2040) * 2.0f), saturate(l5_metal), saturate(l5_val - hex.r2039)), int3(0, 0, 0)).xyz;
        }
        float luma_a = dot(col_a, float3(0.212500006f, 0.715399981f, 0.0720999986f));
        float3 sp_a = lerp(col_a, float3(luma_a, luma_a, luma_a), v2835) * base_rgb_m;

        float3 col_b = float3(m2230.w, m2252.x, m2252.y);
        if (m2240.z != l4_metal || m2240.x != l4_rough || m2240.y != l4_val) {
            col_b = lut_b120.Sample(s2, float3(saturate(l4_rough * 2.0f), saturate(l4_metal), saturate(l4_val)), int3(0, 0, 0)).xyz;
        }
        float luma_b = dot(col_b, float3(0.212500006f, 0.715399981f, 0.072099986f));
        float3 sp_b = lerp(col_b, float3(luma_b, luma_b, luma_b), v2835) * base_rgb_m;

        // Loop 6 (bit 4): Tbl(B, 0xa0)[20]
        float3 l6_sp_rgb = sp_b;
        float  l6_rough  = m2240.x;
        if ((b_a0_32 & 4u) != 0u) {
            uint h_l6 = raw_load1(rv_B_a0, 20u);
            uint cnt6 = h_l6 >> 28u;
            uint str6 = (h_l6 >> 16u) & 4095u;
            uint ptr6 = h_l6 & 65535u;
            for (uint k = 0u; k < cnt6; ++k) {
                uint p = ptr6 + k * str6;
                uint4  p0  = raw_load4(rv_B_a0, p + 0u);
                float4 p16 = asfloat(raw_load4(rv_B_a0, p + 16u));
                float4 p32 = asfloat(raw_load4(rv_B_a0, p + 32u));
                float4 p48 = asfloat(raw_load4(rv_B_a0, p + 48u));

                float2 m_uv = mad(float2(p32.z, p32.w), float2(p48.y * IN.tc11.x - p48.x * IN.tc11.y, p48.x * IN.tc11.x + p48.y * IN.tc11.y), float2(p32.x, p32.y));
                float m0y = (p0.y == 0u) ? 1.0f : heap_tex2d(p0.y).Sample(s0, m_uv).x;
                float m0x = (p0.x == 0u) ? 1.0f : heap_tex2d(p0.x).Sample(s2, IN.tc11.xy).x;
                if (p0.x != 0u) l6_rough = 146.0f;

                float s0x = saturate(m0x * p16.y);
                float s0y = saturate(m0y * p16.x);
                uint u16z = asuint(p16.z);
                float4 p0w_f = unpack_rgba8_f(p0.w);
                float b_k = (float((u16z >> 8u) & 255u) * (1.0f / 255.0f)) * s0x;
                float w6_a = (b_k * s0y) * p0w_f.w;
                float w6_t = float(u16z & 255u) * (1.0f / 255.0f);

                float3 tint6 = (1.0f - w6_t) + w6_t * sp_b;
                l6_sp_rgb = mad(w6_a, (tint6 * p0w_f.xyz - l6_sp_rgb), l6_sp_rgb);

                float2 nm6 = (p0.z == 0u) ? float2(0.5f, 0.5f) : heap_tex2d(p0.z).Sample(s0, m_uv).xy;
                uint u48z = asuint(p48.z);
                float dn_k = p16.w * (((u48z & 1u) == 1u) ? b_k : (b_k * s0y));
                float2 dn6 = (nm6 * 2.0f - 1.0f) * dn_k * float2(sign_nz(p32.z), sign_nz(p32.w));
                l5_dxy.x += p48.y * dn6.x + p48.x * dn6.y;
                l5_dxy.y += p48.y * dn6.y - p48.x * dn6.x;
            }
        }

        // Loop 7 (bit 8): Tbl(B, 0xa0)[24]
        float3 l7_sp_rgb = l6_sp_rgb;
        if ((b_a0_32 & 8u) != 0u) {
            uint h_l7 = raw_load1(rv_B_a0, 24u);
            uint cnt7 = h_l7 >> 28u;
            uint str7 = (h_l7 >> 16u) & 4095u;
            uint ptr7 = h_l7 & 65535u;
            for (uint k = 0u; k < cnt7; ++k) {
                uint p = ptr7 + k * str7;
                uint4  p0  = raw_load4(rv_B_a0, p + 0u);
                float4 p16 = asfloat(raw_load4(rv_B_a0, p + 16u));
                float4 p32 = asfloat(raw_load4(rv_B_a0, p + 32u));
                float2 p40 = asfloat(raw_load2(rv_B_a0, p + 40u));

                float s40 = 1.0f;
                if (asuint(p40.x) != 0u) {
                    float2 uv7 = mad(float2(p16.z, p16.w), float2(p32.y * IN.tc11.x - p32.x * IN.tc11.y, p32.x * IN.tc11.x + p32.y * IN.tc11.y), float2(p16.x, p16.y));
                    s40 = heap_tex2d(asuint(p40.x)).Sample(s0, uv7).x;
                }
                float s0y = (p0.y == 0u) ? 1.0f : heap_tex2d(p0.y).Sample(s2, IN.tc11.xy).x;
                float4 col7 = unpack_rgba8_f(p0.x);
                float w7_k  = float((p0.w >> 8u) & 255u) * (1.0f / 255.0f) * float(p0.x >> 24u) * 1.53787023e-05f;
                float w7    = (w7_k * saturate(s0y * asfloat(p0.z))) * saturate(s40 * p40.y);
                float w7_t  = float(p0.w & 255u) * (1.0f / 255.0f);
                float3 t7   = (1.0f - w7_t) + w7_t * sp_b;
                l7_sp_rgb   = lerp(l7_sp_rgb, col7.xyz * t7, w7);
            }
        }

        // Blend base_rgb -> sp_a -> l7_sp_rgb via sat(l5_alpha) & IN.col1 (BB_3765)
        float m_sp = saturate(l5_alpha);
        st_rgb = mad(lerp(sp_a - base_rgb_m, l7_sp_rgb - sp_a, m_sp), IN.col1, base_rgb_m);
        st_sp_rgb = l7_sp_rgb;
        st_rough  = l5_rough;
        st_w      = l5_w364;
        st_dxy    = l5_dxy;
        st_spec   = l5_val;

        int idx_ov;
        eval_overlays_12(A_base, B_base, c329, b443, IN.tc2, smp80, st_rgb, idx_ov);

        // Loop 8 (bit 64): Tbl(B, 0xa0)[28] (BB_5116..BB_5949)
        if ((b_a0_32 & 64u) != 0u) {
            uint h_l8 = raw_load1(rv_B_a0, 28u);
            uint cnt8 = h_l8 >> 28u;
            uint str8 = (h_l8 >> 16u) & 4095u;
            uint ptr8 = h_l8 & 65535u;
            for (uint k = 0u; k < cnt8; ++k) {
                uint p = ptr8 + k * str8;
                uint4  p0  = raw_load4(rv_B_a0, p + 0u);
                float4 p16 = asfloat(raw_load4(rv_B_a0, p + 16u));
                float4 p32 = asfloat(raw_load4(rv_B_a0, p + 32u));
                float4 p48 = asfloat(raw_load4(rv_B_a0, p + 48u));
                float  p64 = asfloat(raw_load1(rv_B_a0, p + 64u));
                uint   p76 = raw_load1(rv_B_a0, p + 76u);

                float2 uv8 = mad(float2(p32.z, p32.w), float2(p48.y * IN.tc11.x - p48.x * IN.tc11.y, p48.x * IN.tc11.x + p48.y * IN.tc11.y), float2(p32.x, p32.y));
                float4 s_0y = (p0.y == 0u) ? float4(1,1,1,1) : heap_tex2d(p0.y).Sample(s0, uv8);
                float  s_0x = (p0.x == 0u) ? 1.0f : heap_tex2d(p0.x).Sample(s2, IN.tc11.xy).x;

                float s_x = saturate(s_0x * p16.y);
                float s_w = saturate(s_0y.w * p16.x);
                float denom8 = saturate(1.0f - (p48.w + exp2(p48.z * log2(s_x))));
                float u_80 = float((asuint(p16.z) >> 8u) & 255u) * (1.0f / 255.0f) * s_x;
                float l8_w = saturate(s_w * (1.0f / denom8)) * u_80;

                float3 ramp_col;
                if ((p76 & 2u) == 0u) {
                    ramp_col = s_0y.xyz * s_0y.xyz;
                } else {
                    float3 c_a = eval_b_a0_ramp(rv_B_a0, p, 80u,  s_0y.y);
                    float3 c_b = eval_b_a0_ramp(rv_B_a0, p, 128u, s_0y.y);
                    float3 c_c = eval_b_a0_ramp(rv_B_a0, p, 176u, s_0y.y);
                    float3 cb1 = lerp(c_a * asfloat(raw_load1(rv_B_a0, p + 92u)), c_b, asfloat(raw_load1(rv_B_a0, p + 140u)) * s_0y.x);
                    ramp_col   = lerp(cb1, c_c, asfloat(raw_load1(rv_B_a0, p + 188u)) * s_0y.z);
                }

                float t8 = float(asuint(p16.z) & 255u) * (1.0f / 255.0f);
                float3 t8_col = (1.0f - t8) + t8 * st_rgb;
                st_rgb = lerp(st_rgb, ramp_col * t8_col, l8_w);

                if (p0.z != 0u) {
                    float2 nm8 = heap_tex2d(p0.z).Sample(s0, uv8).xy * 2.0f - 1.0f;
                    float nk = p16.w * (((p76 & 1u) == 1u) ? u_80 : l8_w);
                    float2 dn8 = nm8 * nk * float2(sign_nz(p32.z), sign_nz(p32.w));
                    st_dxy.x += p48.y * dn8.x + p48.x * dn8.y;
                    st_dxy.y += p48.y * dn8.y - p48.x * dn8.x;
                }
                if (p0.w != 0u) {
                    st_w = lerp(st_w, heap_tex2d(p0.w).Sample(s0, uv8).x, l8_w);
                }
                st_coat_w = lerp(st_coat_w, p64, l8_w);
                st_ao     = mad(-l8_w, p64, 1.0f) * st_ao;
                if (((p76 >> 2u) & 1u) == 1u) {
                    st_det_k *= (1.0f - l8_w);
                }
            }
        }

        // Overlay 3 (tc0.xy) + puddle ripples (BB_5949..BB_7332)
        eval_overlay_3(A_base, rv_A_6e0, idx_ov, IN.tc0.xy, vnorm, smp80,
                       st_rgb, st_norm, st_dxy, st_det_k, st_coat_w, st_rough, st_ao, st_w);

        // BB_7348..BB_7450 (bit 128)
        if ((b_a0_32 & 128u) != 0u) {
            uint p_128 = b_a0_32 >> 16u;
            uint4  p0  = raw_load4(rv_B_a0, p_128 + 0u);
            float4 p16 = asfloat(raw_load4(rv_B_a0, p_128 + 16u));
            float4 p32 = asfloat(raw_load4(rv_B_a0, p_128 + 32u));
            float2 uv128 = mad(p16.xy, float2(p16.w * IN.tc11.x - p16.z * IN.tc11.y, p16.z * IN.tc11.x + p16.w * IN.tc11.y), p32.xy);
            float  s0y = (p0.y == 0u) ? 1.0f : heap_tex2d(p0.y).Sample(s0, uv128).x;
            float  s0x = (p0.x == 0u) ? 1.0f : heap_tex2d(p0.x).Sample(s2, IN.tc11.xy).x;
            float  w128 = (asfloat(p0.w) * saturate(s0x * p32.w)) * saturate(s0y * p32.z);
            float  s0z = (p0.z == 0u) ? st_rough : heap_tex2d(p0.z).Sample(s0, uv128).x;
            st_rough = lerp(st_rough, s0z, w128);
        }

        // Loop 9 (bit 256): Tbl(B, 0xa0)[36]
        if ((b_a0_32 & 256u) != 0u) {
            uint h_l9 = raw_load1(rv_B_a0, 36u);
            uint cnt9 = h_l9 >> 28u;
            uint str9 = (h_l9 >> 16u) & 4095u;
            uint ptr9 = h_l9 & 65535u;
            for (uint k = 0u; k < cnt9; ++k) {
                uint p = ptr9 + k * str9;
                float4 p0  = asfloat(raw_load4(rv_B_a0, p + 0u));
                uint4  p16 = raw_load4(rv_B_a0, p + 16u);
                uint4  p32 = raw_load4(rv_B_a0, p + 32u);
                float3 p48 = asfloat(raw_load3(rv_B_a0, p + 48u));

                float2 uv9 = mad(p0.xy, float2(p0.w * IN.tc11.x - p0.z * IN.tc11.y, p0.z * IN.tc11.x + p0.w * IN.tc11.y), p48.xy);
                uint   f9  = asuint(p48.z);
                float4 c9  = unpack_rgba8_f(p16.x);
                float  a9  = c9.w;
                if ((f9 & 4u) != 0u) {
                    a9 *= asfloat(raw_load1(rv_A_20, obj_off + 132u));
                }
                float s32y = (p32.y == 0u) ? 1.0f : heap_tex2d(p32.y).Sample(s0, uv9).x;
                float s32x = (p32.x == 0u) ? 1.0f : heap_tex2d(p32.x).Sample(s2, IN.tc11.xy).x;
                float g9   = mad(a1800_96.z, st_w - 1.0f, 1.0f);
                float x9   = saturate(s32x * asfloat(p16.z)) * a9;
                float w9   = (x9 * saturate(s32y * asfloat(p16.y))) * g9;

                st_sp_rgb = lerp(st_sp_rgb, c9.xyz, w9);
                if (p32.z != 0u) {
                    float2 nm9 = heap_tex2d(p32.z).Sample(s0, uv9).xy * 2.0f - 1.0f;
                    float nk9 = asfloat(p16.w) * (((f9 & 1u) == 1u) ? (x9 * g9) : w9);
                    float2 dn9 = nm9 * nk9 * float2(sign_nz(p0.x), sign_nz(p0.y));
                    st_dxy.x += p0.w * dn9.x + p0.z * dn9.y;
                    st_dxy.y += p0.w * dn9.y - p0.z * dn9.x;
                }
                if (p32.w != 0u) {
                    st_rough = lerp(st_rough, heap_tex2d(p32.w).Sample(s0, uv9).x, w9);
                }
                st_coat_w *= (1.0f - w9);
                if (((f9 >> 1u) & 1u) == 1u) {
                    st_det_k *= (1.0f - w9);
                }
                st_w = mad(w9, 1.0f - st_w, st_w);
            }
        }

        st_norm = normalize(st_norm + st_dxy.x * IN.tc13.xyz + st_dxy.y * IN.tc19.xyz);
    } else {
        // BB_7761..BB_10604 fast path when (b_a0_32 & 0xffff) == 0
        float f_rough = m2240.x - hex.r2040;
        float f_spec  = base_spec - hex.r2039;
        uint w7784 = raw_load1(rv_A_20, obj_off + 360u);
        uint w7789 = b1a0_0.z;
        if (w7784 != 0u && w7789 != 0u) {
            uint idx_b100 = table_entry(B_base, 0x100u) & TEX_MASK;
            float3 s_b100 = heap_tex2d(idx_b100).Sample(s2, IN.tc11.xy).xyz;
            uint t_ch = w7789 - 1u;
            float ch = (t_ch == 1u) ? s_b100.y : ((t_ch == 2u) ? s_b100.z : s_b100.x);
            float f_ch = ch * 2.0f - 1.0f;
            RawView rv_A_40 = make_raw(A_base, 0x40u);
            uint a40_off = w7784 * 48u;
            float4 f0 = asfloat(raw_load4(rv_A_40, a40_off + 0u));
            float4 f1 = asfloat(raw_load4(rv_A_40, a40_off + 16u));
            float4 f2 = asfloat(raw_load4(rv_A_40, a40_off + 32u));
            f_rough = mad(-saturate(mad(f_ch, -f1.x, f1.y)), f0.w, mad(f0.x, saturate(mad(f_ch, f0.y, f0.z)), f_rough));
            f_spec  = mad(-saturate(mad(f_ch, -f2.z, f2.w)), f2.y, mad(f1.z, saturate(mad(f_ch, f1.w, f2.x)), f_spec));
        }

        float pos_d = saturate(v1234);
        float neg_d = saturate(-v1234);
        float f_val = saturate(max(f_spec, pos_d) - neg_d);
        float f_w   = saturate(mad(saturate(-max(f_spec, pos_d) + neg_d), 0.5f, p2168.y));

        float3 col_f = float3(m2230.w, m2252.x, m2252.y);
        if (m2240.x != f_rough || m2240.y != f_val) {
            Texture3D<float4> lut_b120 = ResourceDescriptorHeap[table_entry(B_base, 0x120u) & TEX_MASK];
            col_f = lut_b120.Sample(s2, float3(saturate(f_rough * 2.0f), saturate(m2240.z), saturate(f_val)), int3(0, 0, 0)).xyz;
        }
        float luma_f = dot(col_f, float3(0.212500006f, 0.715399981f, 0.0720999986f));
        float3 sp_f = lerp(col_f, float3(luma_f, luma_f, luma_f), f_w) * base_rgb_m;
        st_rgb = lerp(surf.base_rgb, sp_f, IN.col1);
        st_sp_rgb = float3(0.0f, 0.0f, 0.0f);
        st_rough  = smp_150.y;
        st_spec   = f_val;

        eval_overlays(A_base, B_base, rv_A_6e0, c329, b443, IN.tc2, IN.tc0.xy, vnorm, smp80,
                      st_rgb, st_norm, st_dxy, st_det_k, st_coat_w, st_rough, st_ao, st_w);
        st_norm = normalize(st_norm + st_dxy.x * IN.tc13.xyz + st_dxy.y * IN.tc19.xyz);
    }

    // BB_10604..BB_10718: Blend hex-tile fuzz RGB & world wind/micro-normal
    float one_minus_fuzz = 1.0f - v2046;
    float3 fin_rgb = mad(st_rgb, one_minus_fuzz, hex.rgb);

    float3 view_dir = normalize(IN.tc4.xyz);
    float3 fuzz_micro_n = float3(0.0f, 1.0f, 0.0f);
    if (cond_2090) {
        RawView rv_B_140 = make_raw(B_base, 0x140u);
        float3 b140_dir = asfloat(raw_load3(rv_B_140, 160u));
        float d_signed = ign_dither(IN.pos.xy, frame_idx, 18u) * 2.0f - 1.0f;
        float d_orth   = sqrt(saturate(1.0f - d_signed * d_signed));
        float3 perp    = normalize(b140_dir - hex_n * dot(b140_dir, hex_n));
        fuzz_micro_n   = d_orth * perp + d_signed * cross(hex_n, perp);
    }

    // Wetness / puddle / rain darkening & coat pass (BB_10741..BB_11195)
    float cur_rough = st_rough;
    float cur_ao    = st_ao;
    float cur_w     = st_w;
    float cur_spec  = smp_184_x;
    float3 cur_n    = st_norm;
    float3 coat_n   = float3(0.0f, 0.0f, 0.0f);
    float coat_w    = 0.0f;
    float coat_th   = 0.0f;

    if ((raw_load1(rv_A_20, obj_off + 364u) & 32u) != 0u) {
        Texture2D<float4> tex_1100 = ResourceDescriptorHeap[table_entry(A_base, 0x1100u) & TEX_MASK];
        float3 s_wet = tex_1100.Sample(s0, samp_uv0).xyz;
        if (IN.tc3.w > 0.0f) {
            float3 w_col = asfloat(raw_load3(rv_A_20, obj_off + 20u));
            float2 w_276 = asfloat(raw_load2(rv_A_20, obj_off + 276u));
            float2 w_244 = asfloat(raw_load2(rv_A_20, obj_off + 244u));
            float3 luma_k = float3(0.212500006f, 0.715399981f, 0.0720999986f);
            float l_surf  = dot(fin_rgb, luma_k);
            float l_wet   = dot(w_col,   luma_k);
            cur_rough = lerp(st_rough, lerp(w_244.x, w_244.y, s_wet.z), saturate(IN.tc3.w));
            float damp = mad(-1.0f + saturate(l_wet * IN.tc3.w / max(1e-6f, l_surf)),
                             saturate(0.5f * IN.tc3.w * saturate(10.0f * mad(-IN.tc3.w, l_wet, l_surf)) * mad(saturate(l_surf), 2.0f, 1.0f)),
                             1.0f);
            fin_rgb = lerp(fin_rgb * damp, w_col, IN.tc3.w);
            cur_spec *= (1.0f - saturate(IN.tc3.w));
            cur_ao   *= (1.0f - IN.tc3.w);
            cur_w     = mad(1.0f - st_w, IN.tc3.w, st_w);
            coat_w    = saturate(w_276.y * IN.tc3.w);
            float2 wn_xy = (s_wet.xy * 2.0f - 1.0f) * w_276.x;
            float w_zz = sqrt(max(1e-4f, 1.0f - dot(wn_xy, wn_xy)));
            coat_n = wn_xy.x * IN.tc5.xyz + wn_xy.y * IN.tc6.xyz + w_zz * IN.tc1.xyz;
        }

        float3 m_tc78 = asfloat(raw_load3(rv_A_20, obj_off + 212u));
        float  f_cov  = m_tc78.x * IN.tc7 + m_tc78.y * IN.tc8 + m_tc78.z * saturate(100.0f * IN.tc8);
        if (f_cov != 0.0f) {
            Texture2D<float4> tex_f20 = ResourceDescriptorHeap[table_entry(A_base, 0xf20u) & TEX_MASK];
            float4 s_f20 = tex_f20.Sample(s0, samp_uv0);
            uint ch_sel = uint(asfloat(raw_load1(rv_A_20, obj_off + 192u)));
            float f_ch_v = (ch_sel == 1u) ? s_f20.y : ((ch_sel == 2u) ? s_f20.z : ((ch_sel == 3u) ? s_f20.w : s_f20.x));
            float4 p308  = asfloat(raw_load4(rv_A_20, obj_off + 308u));
            float f_s = saturate(1.13999999f * (f_ch_v - 0.125f));
            float3 g_m = mad(-f_s, m_tc78, 1.0f);
            float3 g_s = g_m * g_m - g_m;
            float f_val = saturate(saturate(dot(float2(mad(f_s, m_tc78.x, -p308.x * g_s.x), mad(f_s, m_tc78.y, -p308.y * g_s.y)), float2(IN.tc7, IN.tc8)) + m_tc78.z * f_s - p308.x * g_s.z) / p308.z);
            float th = (f_val > p308.w) ? f_val : 0.0f;
            if (th != 0.0f) {
                coat_th = th;
                float3 c3 = asfloat(raw_load3(rv_A_20, obj_off + 180u));
                float2 w276 = asfloat(raw_load2(rv_A_20, obj_off + 276u));
                float3 w244 = asfloat(raw_load3(rv_A_20, obj_off + 244u));
                float  w112 = asfloat(raw_load1(rv_A_20, obj_off + 112u));
                float3 luma_k = float3(0.212500006f, 0.715399981f, 0.0720999986f);
                float lc = dot(fin_rgb, luma_k);
                float l3 = dot(c3, luma_k);
                float d2 = mad(-1.0f + saturate(l3 * th / max(1e-6f, lc)),
                               saturate(0.5f * th * saturate(10.0f * mad(-th, l3, lc)) * mad(saturate(lc), 2.0f, 1.0f)),
                               1.0f);
                fin_rgb = lerp(fin_rgb * d2, c3, th);
                cur_rough = lerp(cur_rough, lerp(w244.x, w244.y, s_wet.z), saturate(w244.z * th));
                cur_spec *= (1.0f - saturate(w244.z * th));
                cur_ao   *= (1.0f - th * (1.0f - w112));
                cur_w     = mad(th, 1.0f - cur_w, cur_w);
                float cw2 = saturate(w276.y * th);
                float2 wn2 = (s_wet.xy * 2.0f - 1.0f) * w276.x;
                float wz2 = sqrt(max(1e-4f, 1.0f - dot(wn2, wn2)));
                float3 cn2 = wn2.x * IN.tc5.xyz + wn2.y * IN.tc6.xyz + wz2 * IN.tc1.xyz;
                float cw_sum = cw2 + coat_w;
                if (coat_w != 0.0f) cn2 = normalize(lerp(coat_n, cn2, cw2 / cw_sum));
                coat_n = cn2;
                coat_w = saturate(cw_sum);
            }
        }
    }

    if (coat_w > 0.0f) cur_n = normalize(lerp(cur_n, coat_n, coat_w));

    // BB_11195..BB_11521: Detail normal arrays %137/%139
    float4 c_160_f = asfloat(cbv_load4(cv_C_0, 160u));
    float  c_176_y = asfloat(cbv_load4(cv_C_0, 176u).y);
    float  lodb_1 = 16.0f * g_min;
    float  lodb_0 = 16.0f * g_max;
    float2 det_uv = IN.tc0.xy * c_160_f.zw;

    float sl0 = eval_det_slice(c_176_y, lodb_1, rv_B_1a0, cv_C_0, b445);
    float sl_r = round(trunc(sl0));
    float2 det_n = heap_tex2darr(ac0_4.x).Sample(smp75, float3(det_uv, sl_r)).xy * 2.0f - 1.0f;
    float  det_h = heap_tex2darr(ac0_4.y).Sample(smp75, float3(det_uv, sl_r)).x;
    float det_k = asfloat(raw_load1(rv_A_6e0, 12u + (uint(sl0) << 2u)));
    if (lodb_0 != lodb_1) {
        float sl2 = eval_det_slice(c_176_y, lodb_0, rv_B_1a0, cv_C_0, b445);
        float sl2_r = round(trunc(sl2));
        float2 dn2 = heap_tex2darr(ac0_4.x).Sample(smp75, float3(det_uv, sl2_r)).xy * 2.0f - 1.0f;
        float  dh2 = heap_tex2darr(ac0_4.y).Sample(smp75, float3(det_uv, sl2_r)).x;
        det_n = (det_n + dn2) * 0.5f;
        det_h = (det_h + dh2) * 0.5f;
        det_k = (det_k + asfloat(raw_load1(rv_A_6e0, 12u + (uint(sl2) << 2u)))) * 0.5f;
    }

    // BB_11521..BB_11986: Rim/AO, roughness & clearcoat normal + SpecAA
    float4 a1800_m   = asfloat(raw_load4(rv_A_1800, 0u));
    float4 a1800_112 = asfloat(raw_load4(rv_A_1800, 112u));
    float4 p6e0_1460 = asfloat(raw_load4(rv_A_6e0, 1460u));
    float2 p6e0_1476 = asfloat(raw_load2(rv_A_6e0, 1476u));
    RawView rv_B_160 = make_raw(B_base, 0x160u);
    uint4 b160_0 = raw_load4(rv_B_160, 0u);

    float ndotv = -dot(cur_n, view_dir);
    float fres  = saturate(1.0f - ndotv);
    float fres2 = fres * fres;
    float fres5 = fres2 * fres2 * fres2 * fres2 * fres2; // (1-ndotv)^10
    float exp_h = exp2(a1800_112.y * log2(saturate(mad(det_h, a1800_96.w, a1800_112.x))));
    float rim_k = (det_h * 2.0f - 1.0f) * det_k;
    float cav_rough = saturate(mad(rim_k, c_160_f.x * cur_spec, cur_rough));
    float2 uv11_s = IN.tc11.xy * c_160_f.zw;
    float s_12c0 = heap_tex2d(table_entry(A_base, 0x12c0u)).Sample(s0, uv11_s * p6e0_1460.x).x;
    float s_e40  = heap_tex2d(table_entry(A_base, 0xe40u)).SampleBias(s0, IN.tc0.xy * a1800_m.y * c_160_f.zw, a1800_m.w).x;
    float2 s_ba0 = heap_tex2d(table_entry(A_base, 0xba0u)).Sample(s0, IN.tc0.xy * a1800_m.y * c_160_f.zw).xy;

    float k_2c0_56 = asfloat(raw_load1(rv_A_2c0, c2c0_off + 56u));
    float r_hi = mad(k_2c0_56, cav_rough, (a1800_m.x * a1800_m.x) * s_e40 * a1800_m.z);
    float out_rough_0 = mad(min(r_hi, cav_rough) - cav_rough, st_det_k * IN.col1, cav_rough);
    float out_rough_1 = mad(fres5, mad(asfloat(c_16_xyzw.x) + 1.0f, cav_rough, -cav_rough), cav_rough);
    float occ_val = mad(exp_h - 1.0f, c_160_f.x * cur_spec, 1.0f) * cur_w * saturate(mad(asfloat(c_16_xyzw.y), 0.04f, 0.04f));

    float wind_m = mad(p6e0_1460.z, exp2(p6e0_1460.y * log2(s_12c0)), p6e0_1460.w) * v526;
    float snow_k = asfloat(b160_0.w) * saturate(mad(IN.tc0.w, p6e0_1476.x, p6e0_1476.y));
    if (snow_k != 0.0f) {
        float4 b160_32 = asfloat(raw_load4(rv_B_160, 32u));
        float s_3 = 1.0f;
        if (b160_0.z != 0u) {
            float4 b160_16 = asfloat(raw_load4(rv_B_160, 16u));
            float2 uv_w = float2(b160_16.x * (b160_16.w * IN.tc11.x - b160_16.z * IN.tc11.y) + b160_32.x,
                                 b160_16.y * (b160_16.z * IN.tc11.x + b160_16.w * IN.tc11.y) + b160_32.y) * c_160_f.zw;
            s_3 = heap_tex2d(b160_0.z).Sample(s0, uv_w).x;
        }
        float s_0 = (b160_0.x == 0u) ? 1.0f : heap_tex2d(b160_0.x).Sample(s2, IN.tc11.xy).x;
        wind_m = max(wind_m, (saturate(s_0 * b160_32.w) * snow_k) * saturate(s_3 * b160_32.z));
    }
    float clamped_w = min(0.8f, wind_m);
    float w_det = cur_spec * st_det_k * (1.0f - clamped_w);

    float w_364_det = asfloat(raw_load1(rv_A_20, obj_off + 116u));
    float3 n_det = cur_n;
    if (w_364_det != 0.0f) {
        float2 s_143 = heap_tex2d(ac0_4.w).Sample(smp75, IN.tc0.xy).xy * 2.0f - 1.0f;
        float w48 = asfloat(raw_load1(rv_A_20, obj_off + 48u));
        float sc_d = w_364_det * w_det * (1.0f - coat_w) * mad(c_160_f.y - 1.5f, w48, 1.5f);
        float2 dn_tot = s_143 + sc_d * det_n;
        n_det = normalize(cur_n + dn_tot.x * bitan + dn_tot.y * tan_v);
        float c_mul = mad(c_160_f.x * (w_det * rim_k), w_364_det, 1.0f);
        fin_rgb = saturate(fin_rgb * c_mul);
    }

    float det_ba0_k = (1.0f - max(IN.tc3.w, coat_th)) * (st_det_k * IN.col1);
    float3 n_fin = normalize(n_det + a1800_m.x * ((s_ba0.x * 2.0f - 1.0f) * det_ba0_k * bitan + (s_ba0.y * 2.0f - 1.0f) * det_ba0_k * tan_v));

    float w372 = asfloat(raw_load1(rv_A_20, obj_off + 372u));
    float w32  = asfloat(raw_load1(rv_A_20, obj_off + 32u));
    RawView rv_A_640 = make_raw(A_base, 0x640u);
    float c80_w = asfloat(cbv_load4(cv_C_0, 80u).w);
    float r_spec_k = mad(0.503921568f, 1.0f, -f16tof32(raw_load1(rv_A_640, 504u) >> 16u)) * clamped_w;
    float3 fin_rgb_w32 = w32 * fin_rgb;

    float fin_r0 = out_rough_0;
    float fin_r1 = out_rough_1;
    if (c80_w > 0.0f) {
        float3 q_n0 = QuadReadLaneAt(n_det, 0u);
        float3 q_n1 = QuadReadLaneAt(n_det, 1u);
        float3 q_n2 = QuadReadLaneAt(n_det, 2u);
        float3 q_f0 = QuadReadLaneAt(n_fin, 0u);
        float3 q_f1 = QuadReadLaneAt(n_fin, 1u);
        float3 q_f2 = QuadReadLaneAt(n_fin, 2u);
        float3 dn1 = q_n1 - q_n0, dn2 = q_n2 - q_n0;
        float3 df1 = q_f1 - q_f0, df2 = q_f2 - q_f0;
        float aa_k = (c80_w * 0.159154937f) * (asfloat(raw_load1(rv_A_6e0, 1568u)) + 1.0f);
        fin_r0 = saturate(out_rough_0 + sqrt(min(0.18f, aa_k * (dot(df1, df1) + dot(df2, df2)))));
        fin_r1 = saturate(out_rough_1 + sqrt(min(0.18f, aa_k * (dot(dn1, dn1) + dot(dn2, dn2)))));
    }

    // Final GBuffer Pack (BB_12084..BB_12604)
    PSOutput OUT;
    float inv_w16 = 1.0f / IN.tc16;
    float2 proj_xy = float2(IN.tc14, IN.tc15) * inv_w16;
    RawView rv_B_c0 = make_raw(B_base, 0xc0u);
    RawView rv_B_0  = make_raw(B_base, 0x0u);

    if (cond_2090) {
        // Foliage / Fuzz GBuffer path (BB_12110..BB_12289 -> BB_12603)
        float3 fn = fuzz_micro_n;
        float l1_fn = abs(fn.x) + abs(fn.y) + abs(fn.z);
        float l1_hn = abs(hex_n.x) + abs(hex_n.y) + abs(hex_n.z);
        float2 o_fn = float2(fn.x, fn.y) / l1_fn;
        if (fn.z < 0.0f) o_fn = (1.0f - abs(o_fn.yx)) * float2(o_fn.x >= 0.0f ? 1.0f : -1.0f, o_fn.y >= 0.0f ? 1.0f : -1.0f);
        uint qx = uint(mad(2047.5f, o_fn.x, 2047.5f));
        uint qy = uint(mad(2047.5f, o_fn.y, 2047.5f));
        uint p  = (qy << 12u) | qx;

        float3 hn_dir = normalize(hex_n);
        float sg = (fn.z >= 0.0f) ? 1.0f : -1.0f;
        float k_inv = 1.0f / (sg + fn.z);
        float bx = hn_dir.x * (fn.x * fn.y * k_inv) + hn_dir.y * (fn.y * fn.y * k_inv - sg) + hn_dir.z * fn.y;
        float by = hn_dir.x * (sg * fn.x * fn.x * k_inv - 1.0f) + hn_dir.y * (sg * fn.x * fn.y * k_inv) + hn_dir.z * (sg * fn.x);
        float mabs_b = min(abs(bx), abs(by));
        uint oct_b = (bx < 0.0f ? 4u : 0u) | (by < 0.0f ? 2u : 0u) | (abs(bx) < abs(by) ? 1u : 0u);
        uint q4 = uint(mad(15.0f, saturate(v2144), 0.5f));
        uint enc_b = (oct_b << 4u) | q4;

        float2 o_hn = float2(hex_n.x, hex_n.y) / l1_hn;
        if (hex_n.z < 0.0f) {
            float z_k = saturate(-hex_n.z / l1_hn);
            o_hn += float2(o_hn.x >= 0.0f ? z_k : -z_k, o_hn.y >= 0.0f ? z_k : -z_k);
        }
        float2 o_hn_u = o_hn * 0.5f + 0.5f;

        float r0c = 1.0f - out_rough_0;
        float t_sss = 1.0f - saturate(mad(-((saturate(r0c) * 0.3f + 0.7f) - saturate(r0c)), saturate(v526), saturate(out_rough_0)));
        float sss_r = sqrt(1.0f - mad(-0.0464609563f, v2142, 1.0f));
        float2 jit  = asfloat(raw_load2(rv_B_c0, 68u)) * 0.5f;

        OUT.target0 = float4(fin_rgb, (w372 != 0.0f) ? asfloat(1041799321u) : asfloat(1019265217u));
        OUT.target1 = float4(saturate(t_sss),
                             float(p & 255u) * (1.0f / 255.0f),
                             float((p >> 8u) & 255u) * (1.0f / 255.0f),
                             float((p >> 16u) & 255u) * (1.0f / 255.0f));
        OUT.target2 = float4(sss_r, sss_r, sss_r, v2141);
        OUT.target3 = float4(0.5f, saturate(v526) * 0.99f * r_spec_k,
                             float(b20_val & 255u) * (1.0f / 255.0f),
                             float((b20_val >> 8u) & 255u) * (1.0f / 255.0f));
        OUT.target4 = (proj_xy - IN.pos.xy) + jit;
        OUT.target5 = float4(1.41421354f * mabs_b, float(enc_b & 255u) * (1.0f / 255.0f), o_hn_u.x, o_hn_u.y);
    } else {
        // Standard opaque / thin-film / anisotropic GBuffer path (BB_12313..BB_12591)
        float l1_n = abs(n_det.x) + abs(n_det.y) + abs(n_det.z);
        float2 o_n = float2(n_det.x, n_det.y) / l1_n;
        if (n_det.z < 0.0f) {
            float zk = saturate(-n_det.z / l1_n);
            o_n += float2(o_n.x >= 0.0f ? zk : -zk, o_n.y >= 0.0f ? zk : -zk);
        }
        uint qx = uint(mad(2047.5f, o_n.x, 2047.5f));
        uint qy = uint(mad(2047.5f, o_n.y, 2047.5f));
        uint p  = (qy << 12u) | qx;
        float2 dec_n = float2(float(p & 4095u), float((p >> 12u) & 4095u)) * 0.000488400517f - 1.0f;
        float2 s_abs = abs(dec_n);
        float  dz    = (1.0f - s_abs.x) - s_abs.y;
        float  t_d   = saturate(-dz);
        float3 dec_v = normalize(float3(
            dec_n.x + (dec_n.x >= 0.0f ? -t_d : t_d),
            dec_n.y + (dec_n.y >= 0.0f ? -t_d : t_d),
            dz
        ));

        uint b0_80 = raw_load1(rv_B_0, 80u);
        float2 p_1728 = asfloat(raw_load2(rv_A_6e0, 1728u));
        float max_c = max(max(fin_rgb_w32.r, fin_rgb_w32.g), fin_rgb_w32.b);
        float inv_d = 1.0f / (p_1728.y - p_1728.x);
        if (isinf(inv_d)) inv_d = abs(inv_d);
        float sat_c = saturate(inv_d * (max_c - p_1728.x));

        float3 s_sub = mad(st_coat_w, -mad(-occ_val, sat_c, fin_rgb_w32), mad(-occ_val, sat_c, 1.0f));
        float3 sss3  = sqrt(1.0f - sqrt(s_sub));

        bool is_film = (v538 != 1.0f);
        float m_byte = float(((b0_80 & 127u) | (is_film ? 128u : 0u)) & 255u) * (1.0f / 255.0f);

        float t3_x = 1.0f;
        float t3_y = 1.0f;
        if (is_film) {
            t3_x = float(128u | uint(63.0f * v538)) * (1.0f / 255.0f);
            t3_y = 0.0f;
        } else {
            float sg = (dec_v.z >= 0.0f) ? 1.0f : -1.0f;
            float k  = 1.0f / (sg + dec_v.z);
            float u62 = mad(n_fin.z, dec_v.y, mad(n_fin.x, (k * dec_v.y) * dec_v.x, n_fin.y * mad(k * dec_v.y, dec_v.y, -sg)));
            float u64 = mad(n_fin.z, dec_v.x * sg, mad(n_fin.x, mad(k * dec_v.x * sg, dec_v.x, -1.0f), n_fin.y * (k * dec_v.y * dec_v.x * sg)));
            if ((u62 * u62 + u64 * u64) > 0.0f) {
                float tz = mad(n_fin.z, dec_v.z, mad(n_fin.x, dec_v.x, n_fin.y * dec_v.y));
                float inv_l = 1.0f / ((abs(u64) + tz) + abs(u62));
                t3_x = float(floor(mad(63.5f * (u62 + u64), inv_l, 63.5f))) * (1.0f / 255.0f);
                t3_y = float(floor(mad(63.5f * (u64 - u62), inv_l, 63.5f))) * (1.0f / 255.0f);
            }
        }

        float2 jit = asfloat(raw_load2(rv_B_c0, 68u)) * 0.5f;
        OUT.target0 = float4(saturate(1.0f - st_coat_w) * fin_rgb_w32, (w372 != 0.0f) ? asfloat(1047852277u) : asfloat(1038674153u));
        OUT.target1 = float4(1.0f - fin_r1,
                             float(p & 255u) * (1.0f / 255.0f),
                             float((p >> 8u) & 255u) * (1.0f / 255.0f),
                             float((p >> 16u) & 255u) * (1.0f / 255.0f));
        OUT.target2 = float4(sss3.x, sss3.y, sss3.z, r_spec_k);
        OUT.target3 = float4(t3_x, t3_y, float(b20_val & 255u) * (1.0f / 255.0f), float((b20_val >> 8u) & 255u) * (1.0f / 255.0f));
        OUT.target4 = (proj_xy - IN.pos.xy) + jit;
        OUT.target5 = float4(m_byte, fin_r0, sqrt(occ_val), v536);
    }

    return OUT;
}
