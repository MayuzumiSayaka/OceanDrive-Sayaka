// Replacement for missing PS 8866d7d19733564c (0.161 ms, paired with mesh 867e520305f703b2).
// Eliminates WaveReadLaneFirst/IsHelperLane scalarization, dead constant-0 QuadOps,
// signed-zero/NaN selects, duplicate t252/t253 view lookups, and unrolled Voronoi /
// GBuffer select cascades while preserving exact ISG1/OSG1 signatures and quad semantics.

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

struct CbvView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry(uint tbl_word_off, uint byte_off) {
    return table_lists.Load(min(((tbl_word_off + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_raw_from_word(uint word) {
    RawView v;
    bool in_heap = (word & 0x80000000u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? 1u : word];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(min(word, SHIFT_MASK) << 2u, MAX_BYTE));
    return v;
}

RawView make_raw(uint tbl_word_off, uint byte_off) {
    return make_raw_from_word(table_entry(tbl_word_off, byte_off));
}

CbvView make_cbv(uint tbl_word_off, uint byte_off) {
    CbvView v;
    uint word = table_entry(tbl_word_off, byte_off);
    bool in_heap = (word & 0x80000000u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? 1u : word];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

uint raw_addr(uint base, uint off) {
    uint sum = base + off;
    return min(sum < base ? off : sum, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint  cbv_load1(CbvView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint4 cbv_load4(CbvView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

Texture2D<float4> heap_tex2d(uint slot) {
    return ResourceDescriptorHeap[(slot < VIEW_TITLE_LIMIT || slot == HEAP_VIEW_SLOT) ? slot : NULL_SLOT];
}

Texture2D<float4> heap_tex2d_nu(uint slot) {
    uint clamped = (slot < VIEW_TITLE_LIMIT || slot == HEAP_VIEW_SLOT) ? slot : NULL_SLOT;
    return ResourceDescriptorHeap[NonUniformResourceIndex(clamped)];
}

Texture2DArray<float4> heap_tex2darr(uint slot) {
    return ResourceDescriptorHeap[(slot < VIEW_TITLE_LIMIT || slot == HEAP_VIEW_SLOT) ? slot : NULL_SLOT];
}

float quant_f16(float x) { return f16tof32(f32tof16(x)); }
float frac_lt1(float x) { float f = frac(x); return f >= 1.0f ? asfloat(0x3f7fffffu) : f; }
float sin_exact(float x, float turns) { return abs(turns) == 0.5f ? 0.0f : sin(x); }
float cos_exact(float x, float turns) { return abs(turns) == 0.25f ? 0.0f : cos(x); }
float sign_sqrt_abs(float x) { return asfloat((asuint(x) & 0x80000000u) | asuint(sqrt(abs(x)))); }
float smooth01(float t) { return t * t * (3.0f - 2.0f * t); }

float3 unpack_rgb8(uint w) {
    return float3(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u)) * (1.0f / 255.0f);
}

float4 unpack_rgba8(uint w) {
    return float4(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u), float(w >> 24u)) * (1.0f / 255.0f);
}

float4 unpack_rgba8_raw(uint w) {
    return float4(float(w & 255u), float((w >> 8u) & 255u), float((w >> 16u) & 255u), float(w >> 24u));
}

struct PSInput {
    noperspective   float4 pos      : SV_Position;
    linear          float4 col0     : COLOR0;
    linear          float4 col1     : COLOR1;
    nointerpolation uint   col3     : COLOR3;
    nointerpolation uint   tc20     : TEXCOORD20;
    nointerpolation uint   is_front : SV_IsFrontFace;
    linear          float4 tc0      : TEXCOORD0;
    linear          float2 tc1      : TEXCOORD1;
    linear          float2 tc2      : TEXCOORD2;
    linear          float3 tc3      : TEXCOORD3;
    linear          float3 tc4      : TEXCOORD4;
    linear          float3 tc13     : TEXCOORD13;
    linear          float4 tc5      : TEXCOORD5;
    linear          float4 tc6      : TEXCOORD6;
    linear          float3 tc10     : TEXCOORD10;
    linear          float4 tc19     : TEXCOORD19;
    nointerpolation float4 tc23     : TEXCOORD23;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
    float4 target5 : SV_Target5;
};

float2 select_layer_uv(uint mode_word, PSInput inp) {
    uint chan = mode_word & 255u;
    if (chan > 2u) {
        return (chan > 3u) ? inp.tc2 : inp.tc1;
    }
    return (chan == 1u) ? inp.tc0.xy : inp.tc0.zw;
}

float2 transform_uv(float2 uv, uint3 xform_words, float flip_u_flag) {
    float u = (flip_u_flag == 1.0f) ? (1.0f - uv.x) : uv.x;
    float v = uv.y;
    float2 off = float2(f16tof32(xform_words.x), f16tof32(xform_words.x >> 16u));
    float2 ax  = float2(f16tof32(xform_words.y), f16tof32(xform_words.y >> 16u));
    float2 ay  = float2(f16tof32(xform_words.z), f16tof32(xform_words.z >> 16u));
    return float2(u * ax.x + v * ax.y + off.x, u * ay.x + v * ay.y + off.y);
}

// Samples a Tbl(A,0x5c0) detail normal entry when slot != 0 and applies -1..1 unpack.
float2 eval_detail_normal(RawView rv_A_5c0, uint slot_idx, float2 base_dxy, PSInput inp, SamplerState s64) {
    if (slot_idx == 0u) return base_dxy;
    uint base = slot_idx * 64u;
    uint tex_id = raw_load1(rv_A_5c0, base + 36u);
    if (tex_id == 0u) return base_dxy;
    uint4 hdr = raw_load4(rv_A_5c0, base);
    float2 xuv = transform_uv(select_layer_uv(hdr.x, inp), hdr.yzw, inp.tc23.z);
    float4 smp = heap_tex2d_nu(tex_id).Sample(s64, xuv);
    return base_dxy + (smp.xy * 2.0f - 1.0f);
}

struct CoatState {
    float3 emissive;
    float  ao_mask;
    float3 norm;
    float  last_alpha_src;
    float  last_norm_tex;
    float  rem;
    float  alpha0;
    float  alpha1;
    float  inv_ao;
    float  alpha2;
    float3 tint;
    float  ao_mul;
};

// Evaluates and composites one coat layer (Coat 1 or Coat 2) from Tbl(A,0x5c0).
CoatState apply_coat_layer(
    RawView rv_A_5c0, uint slot_idx, CoatState st, float base_spec_z,
    PSInput inp, SamplerState s71, SamplerState s64)
{
    if (slot_idx == 0u) return st;
    uint base = slot_idx * 64u;
    uint4 hdr = raw_load4(rv_A_5c0, base);
    float2 xuv = transform_uv(select_layer_uv(hdr.x, inp), hdr.yzw, inp.tc23.z);
    if (!(0.0f < xuv.x && xuv.x < 1.0f && 0.0f < xuv.y && xuv.y < 1.0f)) return st;

    uint mask_tex = raw_load1(rv_A_5c0, base + 36u);
    float norm_mul = st.ao_mul;

    if (mask_tex != 0u) {
        float4 ms = heap_tex2d_nu(mask_tex).Sample(s71, xuv);
        float c32 = asfloat(raw_load1(rv_A_5c0, base + 48u));

        float  rough_val;
        float3 tint_val;
        float3 emis_val;
        float  ao_val;
        float  alpha;

        if (c32 < 0.0f || c32 > 0.0f) {
            uint4 p16 = raw_load4(rv_A_5c0, base + 16u);
            uint  p32 = raw_load1(rv_A_5c0, base + 32u);
            float4 p16x = unpack_rgba8_raw(p16.x);
            float4 u1 = unpack_rgba8(p16.y);
            float4 u2 = unpack_rgba8(p16.z);
            float4 u3 = unpack_rgba8(p16.w);
            float4 p32u = unpack_rgba8(p32);

            float3 w_rgb = ms.xyz * float3(u1.w, u2.w, u3.w);
            float  w_sum = w_rgb.x + w_rgb.y + w_rgb.z;
            float3 col   = float3(
                ms.x * u1.x * u1.w + ms.y * u2.x * u2.w + ms.z * u3.x * u3.w,
                ms.x * u1.y * u1.w + ms.y * u2.y * u2.w + ms.z * u3.y * u3.w,
                ms.x * u1.z * u1.w + ms.y * u2.z * u2.w + ms.z * u3.z * u3.w);
            float rough_sum = dot(w_rgb, p16x.xyz);

            rough_val = (st.rem * (1.0f / 255.0f)) * ms.w * rough_sum;
            tint_val  = saturate(col * ms.w);
            emis_val  = (st.rem * ms.w) * (col * p32u.xyz);
            ao_val    = saturate(w_sum * ms.w);
            alpha     = ms.w;
        } else {
            uint b16 = raw_load1(rv_A_5c0, base + 16u) & 255u;
            uint b32 = raw_load1(rv_A_5c0, base + 32u) & 255u;
            float3 ms_w = ms.xyz * ms.w;
            rough_val = (ms.w * (1.0f / 255.0f)) * float(b16);
            emis_val  = (float(b32) * (1.0f / 255.0f)) * ms_w;
            tint_val  = ms_w;
            ao_val    = ms.w;
            alpha     = ms.w;
        }

        float inv_a = 1.0f - alpha;
        uint mode_b = (hdr.x >> 8u) & 255u;
        float a0 = (mode_b > 2u) ? (inv_a * st.alpha0) : st.alpha0;
        float a1 = (mode_b > 1u) ? (inv_a * st.alpha1) : st.alpha1;
        float a2 = (mode_b > 1u) ? (inv_a * st.alpha2) : st.alpha2;
        float rem_new = (1.0f - a1 - a2) * st.inv_ao;

        st.ao_mask += rough_val;
        st.emissive += emis_val;
        float w_tint = ao_val * rem_new;
        st.tint += tint_val * w_tint;
        st.alpha0 = a0;
        st.alpha1 = a1;
        st.alpha2 = a2;
        st.rem = (mode_b != 0u) ? (rem_new * inv_a) : rem_new;
        st.inv_ao = (mode_b != 0u) ? (st.inv_ao * inv_a) : st.inv_ao;
        st.ao_mul = (mode_b != 0u) ? 1.0f : inv_a;
        norm_mul = st.ao_mul;
    }

    uint norm_tex = raw_load1(rv_A_5c0, base + 40u);
    if (norm_tex != 0u) {
        float4 sn = heap_tex2d_nu(norm_tex).Sample(s64, xuv);
        float w_n = ((mask_tex != 0u) ? norm_mul : sn.w) * st.rem;
        st.norm.xy += sn.xy * w_n;
        st.norm.z  += (sn.z - base_spec_z) * w_n;
        st.last_alpha_src = sn.z;
        st.last_norm_tex  = sn.w;
    } else {
        st.last_norm_tex = float(mask_tex);
    }
    return st;
}

float eval_tri_u8_byte(RawView rv_A_540, uint base0, uint base1, uint base2, uint shift, bool is_tri, float3 w) {
    float v0 = float((raw_load1(rv_A_540, base0) >> shift) & 255u);
    if (!is_tri) return v0;
    float v1 = float((raw_load1(rv_A_540, base1) >> shift) & 255u);
    float v2 = float((raw_load1(rv_A_540, base2) >> shift) & 255u);
    return v0 * w.x + v1 * w.y + v2 * w.z;
}

float3 eval_tri_rgb(RawView rv_A_540, uint base0, uint base1, uint base2, bool is_tri, float3 w) {
    float3 f0 = unpack_rgba8_raw(raw_load1(rv_A_540, base0)).xyz;
    if (!is_tri) return f0;
    float3 f1 = unpack_rgba8_raw(raw_load1(rv_A_540, base1)).xyz;
    float3 f2 = unpack_rgba8_raw(raw_load1(rv_A_540, base2)).xyz;
    return f0 * w.x + f1 * w.y + f2 * w.z;
}

float eval_exp_curve(RawView rv_A_a00, float pow_c, float thresh_c, uint off_flag, float log_x) {
    float val = exp2(pow_c * log_x);
    if (thresh_c < val) {
        return (raw_load1(rv_A_a00, off_flag) == 0u) ? val : 1.0f;
    }
    return 0.0f;
}

// Reads Tbl(A,0x540)+60 across up to 3 biome slots for snow specular/alpha/roughness.
float2 eval_snow_pair(RawView rv_A_540, uint r0, uint r1, uint r2, bool is_tri, float3 w) {
    uint w0 = raw_load1(rv_A_540, r0);
    bool b0 = (w0 & 16777216u) != 0u;
    float4 c0 = unpack_rgba8(w0);
    if (!is_tri) {
        float sa = b0 ? c0.z : c0.w;
        float sb = b0 ? c0.z : c0.z;
        return float2(sa, lerp(sb, c0.z, 0.0f));
    }
    uint w1 = raw_load1(rv_A_540, r1);
    uint w2 = raw_load1(rv_A_540, r2);
    float4 c1 = unpack_rgba8(w1);
    float4 c2 = unpack_rgba8(w2);
    bool b1 = (w1 & 16777216u) != 0u;
    bool b2 = (w2 & 16777216u) != 0u;
    float t0_x = b0 ? c0.z : c0.w, t0_y = b0 ? c0.z : c0.z;
    float t1_x = b1 ? c1.z : c1.w, t1_y = b1 ? c1.z : c1.z;
    float t2_x = b2 ? c2.z : c2.w, t2_y = b2 ? c2.z : c2.z;
    float x = t0_x * w.x + t1_x * w.y + t2_x * w.z;
    float y = t0_y * w.x + t1_y * w.y + t2_y * w.z;
    return float2(x, y);
}

uint lcg24(uint v, uint mul_c, uint add_c) {
    return (v & 0xffffffu) * mul_c + add_c;
}

struct VoronoiCell {
    bool   hit;
    float2 normal_xy;
    float  nz;
    float  u0;
};

VoronoiCell eval_voronoi_octave(float2 uv_scaled, float thresh, float density_sq, float2 sparkle_cfg) {
    VoronoiCell out_c = (VoronoiCell)0;
    float2 base_fl = floor(uv_scaled);
    float2 f = float2(frac_lt1(uv_scaled.x), frac_lt1(uv_scaled.y));
    uint bx = uint(base_fl.x);
    uint by = uint(base_fl.y);

    float min_d2 = 100.0f;
    uint win_x = bx;
    uint win_y = by;

    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        uint cy = uint(int(by) + dy);
        uint ly = lcg24(cy, 12616645u, 1013904223u);
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            uint cx = uint(int(bx) + dx);
            uint lx = lcg24(cx, 12616645u, 1013904223u);
            uint h0 = lcg24(lx, 12616645u, ly);
            uint h1 = lcg24(h0, 12616645u, lx);
            uint r0 = h0 ^ (h0 >> 12u);
            uint r1 = h1 ^ (h1 >> 12u);
            uint h2 = lcg24(r1, 12616645u, r0);
            uint h3 = lcg24(h2, 12616645u, r1);
            float jx = float((h3 ^ (h3 >> 12u)) & 0xffffffu) * 5.96046448e-08f;
            float jy = float((h2 ^ (h2 >> 12u)) & 0xffffffu) * 5.96046448e-08f;
            float2 diff = float2(float(dx), float(dy)) + float2(jx, jy) - f;
            float d2 = dot(diff, diff);
            if (d2 <= min_d2) {
                min_d2 = d2;
                win_x = cx;
                win_y = cy;
            }
        }
    }

    uint p0 = lcg24(win_y, 12616645u, 1013904223u);
    uint p1 = lcg24(win_x, 12616645u, 1013904223u);
    uint m0 = lcg24(p1, 4910730u, p0);
    uint m1 = lcg24(m0, 4910730u, p1);
    uint m2 = (m0 & 0xffffffu) * (m1 & 0xffffffu) + 0xba4aef7au;
    uint q0 = m0 ^ (m0 >> 12u);
    uint q1 = m1 ^ (m1 >> 12u);
    uint q2 = m2 ^ (m2 >> 12u);
    uint q3 = (q1 & 0xffffffu) * (q2 & 0xffffffu) + q0;
    float u0 = float(q3 & 0xffffffu) * 5.96046448e-08f;
    out_c.u0 = u0;

    if (u0 < thresh) {
        out_c.hit = true;
        uint q4 = (q3 & 0xffffffu) * (q2 & 0xffffffu) + q1;
        uint q5 = (q4 & 0xffffffu) * (q2 & 0xffffffu) + q2;
        float u1 = float(q4 & 0xffffffu) * 5.96046448e-08f;
        float u2 = float(q5 & 0xffffffu) * 5.96046448e-08f;

        float sq2 = density_sq * density_sq;
        float cone = sqrt(sq2 - min(0.00374087133f, 0.5f * sq2));
        float blend = sparkle_cfg.x * saturate(sparkle_cfg.y * density_sq) + (1.0f - sparkle_cfg.x);
        float z_num = 1.0f - u1 * blend;
        float rdenom = 1.0f / (1.0f + u1 * blend * (cone - 1.0f));
        float nr_sq = saturate(z_num * rdenom);
        float nz_sq = saturate(1.0f - z_num * rdenom);

        float turns = u2 - trunc(u2);
        float t = (turns == 0.0f) ? turns : (turns - round(turns));
        float rad = t * 6.28318548f;
        float r_amp = sqrt(nr_sq);
        out_c.normal_xy = float2(cos_exact(rad, t), sin_exact(rad, t)) * r_amp;
        out_c.nz = sqrt(nz_sq);
    } else {
        out_c.nz = 1.0f;
    }
    return out_c;
}

float quad_sum_f(float v) {
    float s = QuadReadAcrossX(v) + v;
    return QuadReadAcrossY(s) + s;
}

int quad_sum_i(int v) {
    int s = QuadReadAcrossX(v) + v;
    return QuadReadAcrossY(s) + s;
}

float3 oct_encode_l1(float3 v) {
    float inv_l1 = 1.0f / (abs(v.x) + abs(v.y) + abs(v.z));
    float2 uv = v.xy * inv_l1;
    float fold = saturate(-v.z * inv_l1);
    float2 out_uv = float2(
        uv.x + (uv.x >= 0.0f ? fold : -fold),
        uv.y + (uv.y >= 0.0f ? fold : -fold));
    return float3(out_uv, inv_l1);
}

// Projects vector v onto quantized normal's Householder tangent plane and returns 2D plane coords.
float2 householder_project(float3 dec_n, float3 v) {
    float s = (dec_n.z >= 0.0f) ? 1.0f : -1.0f;
    float inv_z = 1.0f / (s + dec_n.z);
    float m00 = s * dec_n.x * dec_n.x * inv_z - 1.0f;
    float m01 = dec_n.x * dec_n.y * inv_z;
    float m10 = s * m01;
    float m11 = dec_n.y * dec_n.y * inv_z - s;
    float px = v.y * m11 + v.x * m01 + v.z * dec_n.y;
    float py = v.y * m10 + v.x * m00 + v.z * (s * dec_n.x);
    return float2(px, py);
}

void quantize_tangent_2d(
    float2 p, float dither, float dither_scale, float dither_bias, float qmax, float inv_qmax,
    out float2 out_q, out uint out_oct_bits, out float out_min_abs)
{
    float d = mad(dither, dither_scale, dither_bias);
    float2 s_p = clamp(mad(1.41421354f, p, d), -1.0f, 1.0f);
    int2 qi = int2(s_p * qmax);
    out_q = float2(qi) * inv_qmax;
    out_oct_bits = ((0.0f > out_q.x) ? 2u : 0u) | ((abs(out_q.x) < abs(out_q.y)) ? 1u : 0u);
    out_min_abs = min(abs(out_q.x), abs(out_q.y));
}

float srgb_encode(float c) {
    return (c > 0.00313080009f) ? (exp2(0.416666657f * log2(c)) * 1.05499995f - 0.0549999997f) : (12.9200001f * c);
}

float spec_aa_rough(float3 vec, float base_rough, float str) {
    float3 v0 = QuadReadLaneAt(vec, 0u);
    float3 d1 = QuadReadLaneAt(vec, 1u) - v0;
    float3 d2 = QuadReadLaneAt(vec, 2u) - v0;
    float dsq = dot(d1, d1) + dot(d2, d2);
    return saturate(base_rough + sqrt(min(0.180000007f, 0.159154937f * dsq * (str + 1.0f))));
}

float micro_chan_range(float v, uint packed, uint shift_lo, uint shift_hi) {
    float lo = float((packed >> shift_lo) & 255u) * (1.0f / 255.0f);
    float hi = float((packed >> shift_hi) & 255u);
    return saturate((v - lo) * (254.999985f / hi));
}

// Fast reciprocal with sign-preserving saturation check matching original FDiv guards.
float safe_rcp_range(float span) {
    float r = 1.0f / span;
    uint b = asuint(r);
    uint e = (b >> 23u) & 255u;
    if (e == 255u && (b & 0x7fffffu) != 0u) return abs(r);
    return r;
}

PSOutput main(PSInput inp) {
    PSOutput out_ps = (PSOutput)0;
    uint tbl_A   = ud[2].x;
    uint tbl_B   = ud[2].y;
    uint tbl_C   = ud[2].z;
    uint mat_off = ud[3].z;

    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s71 = SamplerDescriptorHeap[71];
    SamplerState s75 = SamplerDescriptorHeap[75];

    // Hoist all top-level table views once.
    RawView rv_B_20  = make_raw(tbl_B, 0x20u);
    RawView rv_A_ac0 = make_raw(tbl_A, 0xac0u);
    CbvView cv_B_1a0 = make_cbv(tbl_B, 0x1a0u);
    CbvView cv_C_0   = make_cbv(tbl_C, 0x0u);
    RawView rv_A_b20 = make_raw(tbl_A, 0xb20u);
    RawView rv_B_60  = make_raw(tbl_B, 0x60u);
    RawView rv_A_5c0 = make_raw(tbl_A, 0x5c0u);
    RawView rv_A_640 = make_raw(tbl_A, 0x640u);
    RawView rv_A_1c0 = make_raw(tbl_A, 0x1c0u);
    RawView rv_B_160 = make_raw(tbl_B, 0x160u);
    RawView rv_A_aa0 = make_raw(tbl_A, 0xaa0u);
    RawView rv_A_a00 = make_raw(tbl_A, 0xa00u);
    RawView rv_B_c0  = make_raw(tbl_B, 0xc0u);
    RawView rv_A_540 = make_raw(tbl_A, 0x540u);
    RawView rv_A_6e0 = make_raw(tbl_A, 0x6e0u);
    RawView rv_B_e0  = make_raw(tbl_B, 0xe0u);
    RawView rv_A_520 = make_raw(tbl_A, 0x520u);

    uint  b20_val  = raw_load1(rv_B_20, 20u);
    uint  mat_0    = raw_load1(rv_A_ac0, mat_off);
    uint3 mat_12   = raw_load3(rv_A_ac0, mat_off + 12u);
    uint3 mat_32   = raw_load3(rv_A_ac0, mat_off + 32u);
    uint4 mat_48   = raw_load4(rv_A_ac0, mat_off + 48u);
    uint  mat_68   = raw_load1(rv_A_ac0, mat_off + 68u);
    uint4 mat_80   = raw_load4(rv_A_ac0, mat_off + 80u);

    uint  b1a0_0   = cbv_load1(cv_B_1a0, 0u);
    uint4 c_0      = cbv_load4(cv_C_0, 0u);
    float c_0_z    = asfloat(c_0.z);
    float c_0_w    = asfloat(c_0.w);
    uint4 c_16     = cbv_load4(cv_C_0, 16u);
    float4 c_224   = asfloat(cbv_load4(cv_C_0, 224u));

    uint a_b20_36 = raw_load1(rv_A_b20, b20_val * 48u + 36u);
    uint a00_slot = a_b20_36 >> 16u;
    uint a00_base = a00_slot * 1580u;
    uint a_b20_12 = raw_load1(rv_A_b20, b20_val * 48u + 12u);
    uint slot_1c0 = a_b20_12 >> 16u;

    float2 base_uv   = (asfloat(c_16.y) == 1.0f) ? inp.tc0.xy : inp.tc0.zw;
    float4 smp_norm  = heap_tex2d(mat_48.x).Sample(s75, base_uv);
    float4 smp_mask  = heap_tex2d(mat_48.y).Sample(s67, base_uv);
    float4 smp_col   = heap_tex2d(mat_0).Sample(s75, base_uv);
    float4 smp_spec  = heap_tex2d(mat_68).Sample(s67, base_uv);

    float q6w = quant_f16(inp.tc6.w);
    float turns0 = q6w * 0.5f - trunc(q6w * 0.5f);
    float sin_q6 = sin_exact(turns0 * 6.28318548f, turns0);
    float cos_q6 = cos_exact(turns0 * 6.28318548f, turns0);

    float3 T_q = float3(quant_f16(inp.tc6.x), quant_f16(inp.tc6.y), quant_f16(inp.tc6.z));
    float3 B_q = float3(quant_f16(inp.tc5.x), quant_f16(inp.tc5.y), quant_f16(inp.tc5.z));
    float  B_sign = quant_f16(inp.tc5.w);
    float3 N_q = float3(quant_f16(inp.tc4.x), quant_f16(inp.tc4.y), quant_f16(inp.tc4.z));

    uint col3_mid = (inp.col3 >> 8u) & 255u;
    uint col3_lo  = inp.col3 & 255u;
    uint3 b60_entry = raw_load3(rv_B_60, col3_mid * 16u);

    float n_x = c_0_w * (saturate(smp_norm.x - 0.00196078443f) * 2.0f - 1.0f);
    float n_y = c_0_w * (saturate(smp_norm.y - 0.00196078443f) * 2.0f - 1.0f);

    float2 det_n = float2(0.0f, 0.0f);
    if ((b1a0_0 & 8192u) == 0u) {
        det_n = eval_detail_normal(rv_A_5c0, b60_entry.z >> 16u, float2(0.0f, 0.0f), inp, s64);
        det_n = eval_detail_normal(rv_A_5c0, b60_entry.x >> 16u, det_n, inp, s64);
    }

    float base_metal_w = saturate(1.0f - c_224.z - smp_mask.w);
    float inv_base_ao  = 1.0f - smp_spec.w;
    float col1x_f16    = quant_f16(inp.col1.x);
    float col1y_f16    = quant_f16(inp.col1.y);
    float col1z_f16    = quant_f16(inp.col1.z);

    float v_a640_r  = asfloat(raw_load1(rv_A_640, 308u));
    uint  b160_1024 = raw_load1(rv_B_160, 1024u);
    uint  layer_row = b160_1024 + col3_lo;

    // BB_710..BB_1428: Weather / Micro-detail layer
    float p_1429 = 0.0f, p_1430 = 0.0f, p_1431 = 0.0f, p_1432 = 0.0f;
    float p_1433 = 0.0f, p_1434 = 0.0f, p_1435 = 0.0f, p_1436 = 0.0f;
    if ((b1a0_0 & 65556u) != 65556u) {
        uint idx_790 = b60_entry.y & 65535u;
        uint hdr_807 = raw_load1(rv_A_5c0, idx_790 * 64u);
        float2 uv_826 = select_layer_uv(hdr_807, inp);

        bool suppress_895 = false;
        if ((raw_load1(rv_A_1c0, (slot_1c0 << 5u) | 24u) & 131072u) != 0u) {
            suppress_895 = ((raw_load1(rv_A_aa0, layer_row * 100u + 48u) >> 3u) & 1u) == 1u;
        }

        float  s_914 = asfloat(raw_load1(rv_A_a00, a00_base + 484u)) * inp.tc23.w;
        float3 s921  = heap_tex2d(mat_80.x).Sample(s67, inp.tc0.zw * s_914).xyz;

        float3 s966 = float3(0.0f, 0.0f, 0.0f);
        if ((b1a0_0 & 65536u) == 0u) {
            float s_959 = asfloat(raw_load1(rv_A_a00, a00_base + 488u)) * inp.tc23.w;
            s966 = heap_tex2d(mat_32.y).Sample(s67, inp.tc1 * s_959).xyz;
        }
        float3 s985 = float3(0.0f, 0.0f, 0.0f);
        if ((b1a0_0 & 4u) == 0u) {
            s985 = heap_tex2d(mat_12.z).Sample(s67, inp.tc2).xyz;
        }

        float4 a00_504 = asfloat(raw_load4(rv_A_a00, a00_base + 504u));
        float4 a00_520 = asfloat(raw_load4(rv_A_a00, a00_base + 520u));
        float4 a00_828 = asfloat(raw_load4(rv_A_a00, a00_base + 828u));
        float2 a00_844 = asfloat(raw_load2(rv_A_a00, a00_base + 844u));
        float2 a00_860 = asfloat(raw_load2(rv_A_a00, a00_base + 860u));
        float3 a00_392 = asfloat(raw_load3(rv_A_a00, a00_base + 392u));
        float  a00_352 = asfloat(raw_load1(rv_A_a00, a00_base + 352u));
        float4 a00_408 = asfloat(raw_load4(rv_A_a00, a00_base + 408u));

        float w_1047 = s921.x * (suppress_895 ? 0.0f : 1.0f);
        float c1_sm0 = smooth01(saturate((col1x_f16 - a00_520.z) / (a00_520.w - a00_520.z)));
        float c1_sm1 = smooth01(saturate((col1x_f16 - a00_504.x) / (a00_504.y - a00_504.x)));
        float c1_sm2 = smooth01(saturate((col1x_f16 - a00_520.x) / (a00_520.y - a00_520.x)));
        float c1_sm3 = smooth01(saturate((col1x_f16 - a00_504.z) / (a00_504.w - a00_504.z)));

        float t0 = a00_392.x * (a00_828.x * (s921.x * exp2(a00_828.y * log2(c1_sm0))));
        float t1 = a00_408.x * (a00_860.x * (s921.z * exp2(a00_860.y * log2(c1_sm1))));
        float t2 = a00_392.y * (a00_828.z * (s921.y * exp2(a00_828.w * log2(c1_sm2))));
        float t3 = a00_392.z * (a00_844.x * (s921.z * exp2(a00_844.y * log2(c1_sm3))));
        float m1145 = max(t0, a00_352 * w_1047);

        float v1170 = 0.0f, v1171 = 0.0f, v1172 = 0.0f;
        if ((b1a0_0 & 65536u) == 0u) {
            float m1 = saturate((0.5f - col1y_f16) * 2.0f);
            float m2 = saturate((col1y_f16 - 0.75f) * 4.0f);
            float m3 = saturate((0.75f - col1y_f16) * 4.0f) * saturate(col1y_f16 * 4.0f);
            float m4 = saturate((0.5f - col1y_f16) * 4.0f) * saturate((col1y_f16 - 0.25f) * 4.0f);
            v1172 = (s966.x - 0.5f) * m1;
            v1171 = (s966.y - 0.5f) * m3;
            v1170 = (s966.z - 0.5f) * (m4 + m2);
        }

        float v1218 = 0.0f, v1219 = 0.0f;
        if ((b1a0_0 & 4u) == 0u) {
            uint2 sel_ch = raw_load2(rv_A_a00, a00_base + 736u);
            float s_a = (sel_ch.x == 1u) ? s985.y : ((sel_ch.x == 2u) ? s985.z : s985.x);
            float s_b = (sel_ch.y == 1u) ? s985.y : ((sel_ch.y == 2u) ? s985.z : s985.x);
            v1219 = (s_a - 0.5f) * saturate((col1z_f16 - 0.5f) * 2.0f);
            v1218 = (s_b - 0.5f) * saturate((0.5f - col1z_f16) * 2.0f);
        }

        float  a00_552 = asfloat(raw_load1(rv_A_a00, a00_base + 552u));
        float2 a00_440 = asfloat(raw_load2(rv_A_a00, a00_base + 440u));
        float  a00_424 = asfloat(raw_load1(rv_A_a00, a00_base + 424u));
        float  w_comb = saturate(
            max(max(m1145, a00_440.y * saturate(((1.0f - smp_col.y) * col1z_f16 - a00_552) / (1.0f - a00_552))),
                max(t2, t3))
            + a00_408.y * v1219 + a00_440.x * v1218 + a00_408.z * v1172 + a00_408.w * v1171 + a00_424 * v1170);

        float v1353 = w_comb, v1354 = v1218;
        if ((mat_80.x & 131072u) == 0u && idx_790 != 0u) {
            uint tex_97 = raw_load1(rv_A_5c0, idx_790 * 64u + 36u);
            if (tex_97 != 0u) {
                uint3 x3 = raw_load3(rv_A_5c0, idx_790 * 64u + 4u);
                float2 xuv2 = transform_uv(uv_826, x3, inp.tc23.z);
                float s_val = heap_tex2d_nu(tex_97).Sample(s64, xuv2).x;
                v1353 = saturate(s_val * 2.0f + w_comb - 1.0f);
                v1354 = asfloat(x3.z);
            }
        }
        float2 a00_908 = asfloat(raw_load2(rv_A_a00, a00_base + 908u));
        float  a00_536 = asfloat(raw_load1(rv_A_a00, a00_base + 536u));
        uint   b_c0_20 = raw_load1(rv_B_c0, 20u);
        float  w_1381  = max(v1353, t1);
        float  blend_p = lerp(a00_908.x, a00_908.y, w_1381);
        p_1429 = v1354;
        p_1430 = v1171;
        p_1431 = a00_536 * (t1 * (1.0f / 255.0f) * float((b_c0_20 >> 8u) & 255u));
        p_1432 = (a00_536 * (1.0f / 255.0f)) * blend_p * float(b_c0_20 & 255u);
        p_1433 = s966.z;
        p_1434 = s921.x;
        p_1435 = s921.y;
        p_1436 = col1x_f16 - a00_504.w;
    }

    // BB_1439..BB_1583: Detail normal overlay 2
    float d_x = det_n.x, d_y = det_n.y, m_1586 = 0.0f, m_1587 = 0.0f;
    if ((b1a0_0 & 16384u) == 0u) {
        uint idx_14 = b60_entry.y >> 16u;
        if (idx_14 != 0u) {
            uint base14 = idx_14 * 64u;
            uint t14 = raw_load1(rv_A_5c0, base14 + 36u);
            if (t14 != 0u) {
                uint4 h14 = raw_load4(rv_A_5c0, base14);
                float2 xuv14 = transform_uv(select_layer_uv(h14.x, inp), h14.yzw, inp.tc23.z);
                float4 s14 = heap_tex2d_nu(t14).Sample(s64, xuv14);
                float sz = saturate((s14.z - 0.5f) * 2.0f);
                m_1586 = saturate(s14.z * 2.0f);
                m_1587 = sz;
                if (0.100000001f < sz && sz < 0.899999976f) {
                    d_x = det_n.x + (s14.x * 2.0f - 1.0f);
                    d_y = det_n.y + (s14.y * 2.0f - 1.0f);
                }
            }
        }
    }

    // BB_1583..BB_2427: Micro-pattern + secondary weave blend
    float4 c_192 = asfloat(cbv_load4(cv_C_0, 192u));
    bool c192_z_nz = (c_192.z < 0.0f || c_192.z > 0.0f);
    float micro_nx = c192_z_nz ? n_x : 0.0f;
    float micro_ny = c192_z_nz ? n_y : 0.0f;

    uint aa_1635 = raw_load1(rv_A_aa0, layer_row * 100u + 20u);
    uint aa_1643 = raw_load1(rv_A_aa0, layer_row * 100u + 36u);
    float sc1635 = f16tof32(aa_1635) * inp.tc23.w;
    float sc1643 = f16tof32(aa_1643) * inp.tc23.w;
    float2 uv_1670 = float2(sc1635 * inp.tc0.z + float((aa_1635 >> 16u) & 255u) * (1.0f / 255.0f),
                            sc1635 * inp.tc0.w + float(aa_1635 >> 24u) * (1.0f / 255.0f));
    float2 uv_1679 = float2(sc1643 * inp.tc0.z + float((aa_1643 >> 16u) & 255u) * (1.0f / 255.0f),
                            sc1643 * inp.tc0.w + float(aa_1643 >> 24u) * (1.0f / 255.0f));

    float v_2203 = d_x, v_2204 = d_y, v_2205 = micro_nx, v_2206 = micro_ny;
    float v_2207 = 0.0f, v_2208 = 0.0f;
    float v_2209 = p_1433, v_2210 = p_1434, v_2211 = p_1435, v_2212 = m_1587;
    float v_2213 = p_1436, v_2214 = 0.0f, v_2215 = 0.0f;

    float3 col0_f16 = float3(quant_f16(inp.col0.x), quant_f16(inp.col0.y), quant_f16(inp.col0.z));
    float3 col_q    = col0_f16 * (1.0f / 255.0f);
    uint aa_1703    = raw_load1(rv_A_aa0, layer_row * 100u + 48u);

    float2 duv_1679_dx = ddx(uv_1679);
    float2 duv_1679_dy = ddy(uv_1679);
    if ((b1a0_0 & 512u) == 0u && (aa_1703 & 1u) != 0u && 1.0f > p_1432) {
        uint3 aa_24 = raw_load3(rv_A_aa0, layer_row * 100u + 24u);
        uint  aa_52 = raw_load1(rv_A_aa0, layer_row * 100u + 52u);
        uint2 aa_64 = raw_load2(rv_A_aa0, layer_row * 100u + 64u);
        uint3 aa_80 = raw_load3(rv_A_aa0, layer_row * 100u + 80u);
        float3 s1765 = heap_tex2d(mat_32.z).Sample(s67, uv_1679).xyz;
        float  a00_544 = asfloat(raw_load1(rv_A_a00, a00_base + 544u));

        float3 mul_0 = unpack_rgba8_raw(aa_24.x).xyz;
        float3 off_0 = unpack_rgba8_raw(aa_24.y).xyz;
        float3 g_vec = unpack_rgba8_raw(aa_24.z).xyz;
        float3 p_val = saturate(col_q * (s1765 * mul_0 + off_0));
        float3 k_exp = 100.0f / max(0.00100000005f, g_vec * g_vec * 0.00153787027f);
        float3 p_pow = saturate(exp2(log2(p_val) * k_exp));

        float w_y = micro_chan_range(p_pow.y, aa_64.y, 0u, 8u);
        float w_x = micro_chan_range(p_pow.x, aa_64.x, 0u, 8u);
        float w_z = micro_chan_range(p_pow.z, aa_64.y, 16u, 24u);
        float w_extra = micro_chan_range(f16tof32(aa_52) * smp_col.z, aa_64.x, 16u, 24u);

        float v_1943 = saturate(p_pow.y + p_pow.x + p_pow.z);
        float w_tot  = saturate(saturate(w_y + w_x) + w_z);
        float w_all  = saturate(w_tot + w_extra);
        float mask_1975 = saturate(a00_544 * max(m_1587, w_all));

        float r_a = saturate(micro_chan_range(p_pow.y, aa_80.x, 0u, 8u) * (254.999985f / float((aa_80.z >> 8u) & 255u)));
        float r_b = saturate(micro_chan_range(p_pow.x, aa_80.y, 0u, 8u) * (254.999985f / float(aa_80.z & 255u)));
        float r_c = saturate(micro_chan_range(p_pow.z, aa_80.y, 16u, 24u) * (254.999985f / float((aa_80.z >> 16u) & 255u)));
        float r_d = saturate((f16tof32(aa_52) * smp_col.z - float((aa_80.x >> 16u) & 255u) * (1.0f / 255.0f))
                             * (254.999985f / float(aa_80.x >> 24u)) * (254.999985f / float(aa_80.z >> 24u)));
        float v_1981 = max(saturate((r_a + r_b) + r_c), r_d);

        v_2209 = off_0.x; v_2210 = mul_0.y; v_2212 = mask_1975;
        v_2213 = off_0.z; v_2214 = k_exp.y;
        v_2208 = v_1981;

        if (v_1943 != 0.0f) {
            uint aa_40 = raw_load1(rv_A_aa0, layer_row * 100u + 40u);
            float f_lo = float((aa_40 >> 16u) & 255u);
            float f_hi = float(aa_40 >> 24u);
            float amp_40 = f16tof32(aa_40);
            float d_r = 254.999985f / (f_hi - f_lo);
            float base_l = saturate((v_1943 - f_lo * (1.0f / 255.0f)) * d_r);

            if ((aa_1703 & 131072u) == 0u) {
                float q_u0 = QuadReadLaneAt(uv_1679.x, 0u);
                float q_u1 = QuadReadLaneAt(uv_1679.x, 1u);
                float q_u2 = QuadReadLaneAt(uv_1679.x, 2u);
                float q_v0 = QuadReadLaneAt(uv_1679.y, 0u);
                float q_v1 = QuadReadLaneAt(uv_1679.y, 1u);
                float q_v2 = QuadReadLaneAt(uv_1679.y, 2u);
                float du = max(abs(q_u1 - q_u0), abs(q_u2 - q_u0));
                float dv = max(abs(q_v1 - q_v0), abs(q_v2 - q_v0));
                float step_uv = sqrt(du * du + dv * dv);
                float inv_step = 1.0f / (step_uv + 9.99999975e-05f);
                float3 sx = heap_tex2d(mat_32.z).SampleGrad(s67, float2(uv_1679.x + step_uv, uv_1679.y), duv_1679_dx, duv_1679_dy).xyz;
                float3 sy = heap_tex2d(mat_32.z).SampleGrad(s67, float2(uv_1679.x, uv_1679.y + step_uv), duv_1679_dx, duv_1679_dy).xyz;
                float3 px = saturate(exp2(log2(saturate(col_q * (mul_0 * sx + off_0))) * k_exp));
                float3 py = saturate(exp2(log2(saturate(col_q * (mul_0 * sy + off_0))) * k_exp));
                float lx = saturate((saturate(px.x + px.y + px.z) - f_lo * (1.0f / 255.0f)) * d_r);
                float ly = saturate((saturate(py.x + py.y + py.z) - f_lo * (1.0f / 255.0f)) * d_r);
                float dlx = ((lx - base_l) * 10.0f) * (0.00100000005f * inv_step) * amp_40;
                float dly = ((ly - base_l) * (0.0100000007f * inv_step)) * amp_40;
                v_2203 += dlx;
                v_2204 += dly;
                v_2205 = micro_nx + dlx;
                v_2206 = micro_ny + dly;
                v_2209 = px.x + px.y;
                v_2210 = d_r * (1.0f / 254.999985f);
                v_2211 = asfloat(aa_40);
                v_2213 = px.x;
                v_2214 = f_lo;
            } else {
                v_2207 = -amp_40 * base_l;
            }
        }
    }

    // BB_2219..BB_2427: Secondary blend layer
    float p_2421 = m_1586, p_2422 = v_2209, p_2423 = v_2210, p_2424 = v_2211;
    float p_2425 = v_2213, p_2426 = v_2214, p_2427 = 0.0f;
    if ((b1a0_0 & 256u) == 0u && (aa_1703 & 1u) != 0u && !(1.0f > v_2215)) {
        uint3 aa_8  = raw_load3(rv_A_aa0, layer_row * 100u + 8u);
        uint  aa_72 = raw_load1(rv_A_aa0, layer_row * 100u + 72u);
        float a00_548 = asfloat(raw_load1(rv_A_a00, a00_base + 548u));
        float3 s2309 = heap_tex2d(mat_80.y).Sample(s67, uv_1670).xyz;
        float3 s2315 = heap_tex2d(mat_32.z).Sample(s67, uv_1679).xyz;
        float3 sv = ((aa_72 & 1u) == 1u) ? s2315 : s2309;

        float3 m8 = unpack_rgba8_raw(aa_8.x).xyz;
        float3 o8 = unpack_rgba8_raw(aa_8.y).xyz;
        float3 g8 = unpack_rgba8_raw(aa_8.z).xyz;
        float3 k8 = 100.0f / max(0.00100000005f, g8 * g8 * 0.00153787027f);
        float  sum_yz = col0_f16.z + col0_f16.y;
        float  c0_x_r = saturate(col0_f16.x - sum_yz * (1.0f / 255.0f) * float((aa_72 >> 16u) & 255u));
        float3 p2 = saturate(float3(c0_x_r, col_q.y, col_q.z) * (m8 * sv + o8));
        float3 p2e = saturate(exp2(log2(p2) * k8));
        float  m2_max = max(m_1586, saturate(p2e.x + p2e.y + p2e.z));
        float  w_sec = saturate((m2_max - float(aa_72 & 255u) * (1.0f / 255.0f))
                                * (254.999985f / float((aa_72 >> 8u) & 255u)));
        p_2421 = m2_max;
        p_2422 = float((aa_72 >> 16u) & 255u);
        p_2423 = sv.y;
        p_2424 = sv.z;
        p_2425 = asfloat(aa_72);
        p_2426 = sum_yz * (1.0f / 255.0f);
        p_2427 = a00_548 * w_sec * (1.0f - v_2212);
    }

    // BB_2438..BB_3489: Coat Layers 1 & 2
    CoatState coat = (CoatState)0;
    coat.norm = float3(0.0f, 0.0f, smp_spec.z);
    coat.last_alpha_src = inp.tc23.z;
    coat.last_norm_tex = float(col3_mid);
    coat.rem = 1.0f - v_2212 - p_2427;
    coat.alpha0 = p_1432;
    coat.alpha1 = v_2212;
    coat.inv_ao = 1.0f;
    coat.alpha2 = p_2427;
    coat.ao_mul = 1.0f;
    if ((b1a0_0 & 4096u) == 0u) {
        coat = apply_coat_layer(rv_A_5c0, b60_entry.z & 65535u, coat, smp_spec.z, inp, s71, s64);
        coat = apply_coat_layer(rv_A_5c0, b60_entry.x & 65535u, coat, smp_spec.z, inp, s71, s64);
    }

    // BB_3489..BB_5856: Layer 3 / Climate / Moss / Snow
    // Emissive accumulation layout: coat_e = (emissive.x, emissive.y, emissive.z)
    float3 coat_e = coat.emissive;
    float  v_5330 = coat.ao_mask;
    float  v_5332 = coat.norm.y;
    float  v_5335 = coat.norm.x;
    float  v_5343 = coat.norm.z;
    float  v_5333 = 0.0f, v_5334 = 0.0f;
    float3 moss_rgb = float3(0.0f, 0.0f, 0.0f);
    uint   v_5338 = 0u, v_5339 = 0u, v_5350 = 0u;
    float  v_5341 = 0.0f, v_5342 = 0.0f, v_5348 = c_0_z, v_5349 = 0.0f;
    float4 spec_col_l3 = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float3 l3_alb = coat.tint;
    float  v_5354 = 0.0f, v_5355 = 0.0f, v_5356 = 0.0f, v_5357 = coat.last_alpha_src;

    if (coat.alpha1 > 0.0f && (b1a0_0 & 512u) == 0u) {
        uint cl_w = raw_load1(rv_A_aa0, layer_row * 100u + 56u);
        uint r_cl0 = (layer_row * 2u + 2u) * 76u;
        uint r_cl1 = (layer_row * 2u + 1u) * 76u;
        uint2 cl0_16_20 = raw_load2(rv_A_540, r_cl0 + 16u);
        uint  cl0_20    = cl0_16_20.y;
        uint  cl0_16    = cl0_16_20.x;
        float4 c20_raw  = unpack_rgba8_raw(cl0_20);
        float4 c16_rgb  = unpack_rgba8(cl0_16);
        float3 tex_cl0  = heap_tex2darr(mat_32.x).SampleLevel(
            s64, float3(saturate(smp_col.x), (float(cl0_16 & 255u) + 0.5f) * 0.00390625f, float((cl0_16 >> 8u) & 255u)), 0.0f).xyz;

        float3 r16_rgb = unpack_rgba8(raw_load1(rv_A_540, r_cl0 + 16u)).xyz; // note cl0_16 == r_cl0+16: match BB_3605!
        float3 delta_cl0 = (tex_cl0 - r16_rgb) * v_2208 + r16_rgb;
        float u_cl0 = lerp(c20_raw.x, c20_raw.y, smp_spec.x);
        float v_cl0 = lerp(c20_raw.z, c20_raw.w, smp_spec.y);

        float cl0_x = coat.norm.x + (0.00392156886f * coat.alpha1) * u_cl0;
        float cl0_y = coat.norm.y + (0.00392156886f * coat.alpha1) * v_cl0;
        float cl0_z = -0.0392156877f * coat.alpha1 * float(cl_w >> 24u);
        l3_alb += delta_cl0 * coat.alpha1;
        v_5357 = coat.alpha1 * v_2208;

        if (coat.alpha2 > 0.0f && (b1a0_0 & 256u) == 0u) {
            uint cl2_w = raw_load1(rv_A_aa0, layer_row * 100u + 76u);
            uint2 r1_16_20 = raw_load2(rv_A_540, r_cl1 + 16u);
            float4 r1_uv = unpack_rgba8_raw(r1_16_20.y);
            float t_l = saturate((p_2421 - float(cl2_w & 255u) * (1.0f / 255.0f)) * (254.999985f / float((cl2_w >> 8u) & 255u)));
            float3 tex_cl1 = heap_tex2darr(mat_32.x).SampleLevel(
                s64, float3(t_l, (float(r1_16_20.x & 255u) + 0.5f) * 0.00390625f, float((r1_16_20.x >> 8u) & 255u)), 0.0f).xyz;
            cl0_x += (0.00392156886f * coat.alpha2) * lerp(r1_uv.x, r1_uv.y, smp_spec.x);
            cl0_y += (0.00392156886f * coat.alpha2) * lerp(r1_uv.z, r1_uv.w, smp_spec.y);
            cl0_z += -0.0392156877f * coat.alpha2 * float(cl_w >> 24u);
            l3_alb += tex_cl1 * coat.alpha2;
        }
        v_5332 = cl0_y;
        v_5335 = cl0_x;
        v_5343 = cl0_z;
    }

    if (coat.rem > 0.0f) {
        uint row3 = layer_row * 3u;
        uint r0 = row3 * 76u, r1 = (row3 + 1u) * 76u, r2 = (row3 + 2u) * 76u;
        uint aa_48 = raw_load1(rv_A_aa0, layer_row * 100u + 48u);
        bool is_tri_pos = ((aa_48 >> 27u) & 1u) == 1u;
        bool flag_b28   = ((aa_48 >> 28u) & 1u) == 1u;

        float m_top = smp_spec.y;
        if (is_tri_pos) {
            float ks = asfloat(raw_load1(rv_A_a00, a00_base + 56u));
            float kb = asfloat(raw_load1(rv_A_a00, a00_base + 60u));
            float3 kvec = float3(
                asfloat(raw_load1(rv_A_a00, a00_base + 64u)),
                asfloat(raw_load1(rv_A_a00, a00_base + 68u)),
                asfloat(raw_load1(rv_A_a00, a00_base + 72u)));
            m_top = ks * dot(inp.tc10, kvec) + kb;
        }
        float m_sat = saturate(m_top);
        float3 tri_w = float3(
            saturate(1.0f - m_sat * 2.0f),
            saturate(1.0f - abs(m_sat - 0.5f) * 2.0f),
            saturate(m_sat * 2.0f - 1.0f));

        uint cl_r0_16 = raw_load1(rv_A_540, r0 + 16u);
        uint cl_r0_20 = raw_load1(rv_A_540, r0 + 20u);
        float3 tex_arr = heap_tex2darr(mat_32.x).SampleLevel(
            s64, float3(m_sat, (float(cl_r0_20 & 255u) + 0.5f) * 0.00390625f, float((cl_r0_20 >> 8u) & 255u)), 0.0f).xyz;

        float4 p_100 = asfloat(raw_load4(rv_A_a00, a00_base + 100u));
        float4 p_128 = asfloat(raw_load4(rv_A_a00, a00_base + 128u));
        float4 p_108 = asfloat(raw_load4(rv_A_a00, a00_base + 108u));
        float4 p_136 = asfloat(raw_load4(rv_A_a00, a00_base + 136u));

        float rem_inv_ao = coat.rem * (1.0f - coat.alpha0);
        float log_rem    = log2(rem_inv_ao);

        float3 c_r0_16 = unpack_rgba8(cl_r0_16).xyz;
        bool c16_nz = any(c_r0_16 != 0.0f);
        float3 c_tri = c_r0_16;
        if (flag_b28) {
            c_tri = eval_tri_rgb(rv_A_540, r0 + 4u, r1 + 4u, r2 + 4u, true, tri_w) * (1.0f / 255.0f);
        }
        float3 base_alb = c16_nz ? float3(0.0f, 0.0f, 0.0f) : tex_arr;
        float3 col_arr_mix = lerp(tex_arr, c_tri, c16_nz ? 1.0f : 0.0f);
        float3 base_layer_alb = lerp(col_arr_mix, smp_col.xyz, coat.alpha0);

        float e0 = eval_exp_curve(rv_A_a00, p_100.x, p_128.x, a00_base + 156u, log_rem);
        float w_e0 = (e0 * (1.0f / 255.0f)) * float(raw_load1(rv_A_540, r0 + 72u) >> 24u);
        if (((aa_48 >> 8u) & 1u) == 1u)  coat_e += w_e0 * c_r0_16;
        if (((aa_48 >> 30u) & 1u) == 1u) coat_e += w_e0 * smp_col.xyz;
        if (((aa_48 >> 29u) & 1u) == 1u && flag_b28) coat_e += w_e0 * c_tri;

        float e1 = ((aa_48 & 16u) == 0u) ? eval_exp_curve(rv_A_a00, p_100.y, p_128.y, a00_base + 160u, log_rem) : 0.0f;
        float4 col_e1 = float4(0.0f, 0.0f, 0.0f, 0.0f);
        if (e1 > 0.0f) {
            if ((aa_48 & 1024u) != 0u) {
                float3 r32 = eval_tri_rgb(rv_A_540, r0 + 32u, r1 + 32u, r2 + 32u, flag_b28, tri_w) * (1.0f / 255.0f);
                if (any(r32 != 0.0f)) col_e1 = float4(r32, 1.0f) * e1;
            }
        }
        spec_col_l3 = col_e1;

        float3 r64_c = eval_tri_rgb(rv_A_540, r0 + 64u, r1 + 64u, r2 + 64u, flag_b28, tri_w) * (1.0f / 255.0f);
        float a_64   = eval_tri_u8_byte(rv_A_540, r0 + 64u, r1 + 64u, r2 + 64u, 24u, flag_b28, tri_w) * (1.0f / 255.0f);
        v_5354 = r64_c.z; v_5355 = r64_c.x; v_5356 = r64_c.y;

        float e2 = eval_exp_curve(rv_A_a00, p_108.x, p_136.x, a00_base + 164u, log_rem);
        float e3 = eval_exp_curve(rv_A_a00, p_108.y, p_136.y, a00_base + 168u, log_rem);
        float e4 = eval_exp_curve(rv_A_a00, p_108.z, p_136.z, a00_base + 172u, log_rem);
        float e5 = eval_exp_curve(rv_A_a00, p_108.w, p_136.w, a00_base + 176u, log2(coat.rem));

        float a_68_b2 = eval_tri_u8_byte(rv_A_540, r0 + 68u, r1 + 68u, r2 + 68u, 16u, flag_b28, tri_w) * (1.0f / 255.0f);
        v_5330 += a_68_b2 * e3;

        float2 sp = eval_snow_pair(rv_A_540, r0 + 60u, r1 + 60u, r2 + 60u, flag_b28, tri_w);
        float2 uv_5014 = float2(
            eval_tri_u8_byte(rv_A_540, r0 + 24u, r1 + 24u, r2 + 24u, 16u, flag_b28, tri_w) * (1.0f / 255.0f),
            sp.y);
        if (flag_b28) {
            uv_5014.x = sp.x;
        }
        v_5332 += uv_5014.x * coat.rem;
        v_5335 += uv_5014.y * coat.rem;

        float2 r60_lo = float2(
            eval_tri_u8_byte(rv_A_540, r0 + 60u, r1 + 60u, r2 + 60u, 0u, flag_b28, tri_w),
            eval_tri_u8_byte(rv_A_540, r0 + 60u, r1 + 60u, r2 + 60u, 8u, flag_b28, tri_w)) * (1.0f / 255.0f);
        v_5343 += r60_lo.x * coat.rem;
        v_5349  = r60_lo.y * coat.rem;
        v_5338  = (raw_load1(rv_A_540, r0 + 60u) >> 27u) & 1u;

        uint w_r68 = raw_load1(rv_A_540, r0 + 68u);
        float s_e5_0 = (float(w_r68 & 255u) * 0.011764707f - 1.0f) * e5 + 1.0f;
        float s_e5_1 = float((w_r68 >> 8u) & 255u) * (0.011764707f * e5);
        v_5339 = w_r68 >> 24u;
        v_5333 = (v_5339 != 0u) ? rem_inv_ao : 0.0f;
        v_5341 = 0.5f * (s_e5_0 - 1.0f);
        v_5342 = s_e5_1;

        float m_4724 = a_64 * e2;
        v_5334 = (((aa_48 >> 13u) & 1u) == 1u) ? (m_4724 + (0.00392156886f * coat.rem) * float(raw_load1(rv_A_540, r0 + 64u) >> 24u)) : m_4724;

        float e4_w = (e4 * (1.0f / 255.0f)) * float(raw_load1(rv_A_540, r0 + 72u) & 255u);
        float3 moss_n = base_layer_alb * r60_lo.y;
        if (e4_w > 0.00999999978f) {
            float3 mc = unpack_rgb8(raw_load1(rv_A_540, r0 + 32u));
            if ((aa_48 & 16u) == 0u) {
                mc = lerp(sqrt(base_layer_alb), mc, 1.0f);
            } else {
                mc = sqrt(base_layer_alb);
            }
            moss_rgb = mc * e4_w;
            v_5350 = 8u;
            v_5348 = float((raw_load1(rv_A_540, r0 + 72u) >> 16u) & 255u) * 0.00784313772f - 1.0f;
            float sc_l3 = unpack_rgba8(raw_load1(rv_A_540, r0 + 72u)).y;
            moss_n = base_layer_alb * sc_l3;
        }
        l3_alb += moss_n * (coat.ao_mul * coat.rem);
        v_5357 = (c16_nz || (m_top > 0.0f && e4_w > 0.0f)) ? v_5357 : (coat.rem + v_5357);
    }

    // BB_5361..BB_5856: Snow / ice surface overlay & RGB-HSV tint adjust
    float p_6531 = n_y, p_6532 = n_x;
    float p_6533 = v_2203, p_6534 = v_2204;
    float p_6535 = v_2205, p_6536 = v_2206, p_6537 = v_2207;
    float p_6538 = 0.0f, p_6539 = coat.norm.z, p_6540 = v_5335;
    float3 p_moss = moss_rgb;
    float3 p_alb  = l3_alb;
    float  p_6547 = v_5354, p_6548 = v_5355, p_6549 = v_5348, p_6550 = 0.0f;
    uint   p_6551 = v_5350;
    float  p_6552 = v_5356;

    {
        float f_5564 = 0.0f, f_5565 = 0.0f, f_5566 = 0.0f, f_5567 = 0.0f;
        if ((b1a0_0 & 64u) == 0u) {
            uint aa_0 = raw_load1(rv_A_aa0, layer_row * 100u);
            uint aa_4 = raw_load1(rv_A_aa0, layer_row * 100u + 4u);
            uint aa_48s = raw_load1(rv_A_aa0, layer_row * 100u + 48u);
            uint aa_60 = raw_load1(rv_A_aa0, layer_row * 100u + 60u);
            uint aa_92 = raw_load1(rv_A_aa0, layer_row * 100u + 92u);
            float2 a00_44 = asfloat(raw_load2(rv_A_a00, a00_base + 44u));
            float2 a00_76 = asfloat(raw_load2(rv_A_a00, a00_base + 76u));
            float  col0_w_f16 = quant_f16(inp.col0.w);
            float2 s_uv = inp.tc0.zw * (0.196078449f * inp.tc23.w * float(aa_92 >> 24u)) + a00_76;
            float3 s5472 = heap_tex2d(mat_80.w).Sample(s67, s_uv).xyz;

            float3 c_d = saturate((1.0f - a00_44.x * (1.0f - s5472)) * a00_44.y);
            float  k_b = float(aa_4 & 255u) * col0_w_f16 + float((aa_4 >> 8u) & 255u);
            float  k_a = float(aa_0 & 255u) * col0_w_f16 + float((aa_0 >> 8u) & 255u);
            float  g0 = saturate(c_d.y * (k_b * (1.0f / 255.0f)));
            float  g1 = g0 * k_a;
            float  r0 = c_d.x * (1.0f / 255.0f) * float((aa_92 >> 8u) & 255u);
            float  b0 = c_d.z * (1.0f / 255.0f) * float((aa_92 >> 16u) & 255u);
            float  sh_1 = float((aa_60 >> 8u) & 255u) * 0.00784313772f - 1.0f;
            float  sh_2 = float(aa_60 >> 24u) * 0.00784313772f - 1.0f;
            f_5564 = clamp(g1 + sh_1 * r0 + sh_2 * b0, -1.0f, 1.0f);

            uint bits = aa_48s >> 18u;
            float w_s0 = ((bits & 1u) != 0u ? r0 : 0.0f) + ((bits & 4u) != 0u ? b0 : 0.0f) + ((bits & 64u) != 0u ? g0 : 0.0f);
            float w_s1 = ((bits & 2u) != 0u ? r0 : 0.0f) + ((bits & 8u) != 0u ? b0 : 0.0f) + ((bits & 128u) != 0u ? g0 : 0.0f);
            float w_s2 = ((bits & 16u) != 0u ? r0 : 0.0f) + ((bits & 32u) != 0u ? b0 : 0.0f) + ((bits & 256u) != 0u ? g0 : 0.0f);
            f_5565 = (0.0392156877f * saturate(w_s0)) * float((aa_60 >> 16u) & 255u);
            f_5566 = saturate(w_s1);
            f_5567 = (0.0392156877f * saturate(w_s2)) * float(aa_60 & 255u);
        }

        // RGB -> HSV + brightness/contrast adjustments for layer 3 albedo
        uint aa_56 = raw_load1(rv_A_aa0, layer_row * 100u + 56u);
        float c_max = max(l3_alb.x, max(l3_alb.y, l3_alb.z));
        float c_min = min(l3_alb.x, min(l3_alb.y, l3_alb.z));
        float d_mm  = c_max - c_min;
        float h_raw = (l3_alb.x >= max(l3_alb.y, l3_alb.z)) ? 0.0f
                    : ((l3_alb.y >= l3_alb.z) ? 2.0f : 4.0f);
        // Exact HSV hue branch matching L3442..3466:
        float h_branch;
        if (l3_alb.x >= max(l3_alb.z, l3_alb.y)) {
            h_branch = ((l3_alb.z < l3_alb.y ? 0.0f : -6.0f) + (l3_alb.y - l3_alb.z)) / (6.0f * d_mm + 1.00000001e-10f);
            // note original L3461: %5570 = max(z, y), %5607 = x < max(z,y)
        }
        float max_zy = max(l3_alb.z, l3_alb.y);
        float min_zy = min(l3_alb.z, l3_alb.y);
        float c_hi = max(l3_alb.x, max_zy);
        float c_lo = min(min(l3_alb.x, max_zy), min_zy);
        float delta = c_hi - c_lo;
        float hue_off = (l3_alb.x < max_zy) ? ((l3_alb.z < l3_alb.y) ? 0.333333343f : -0.333333343f)
                                            : ((l3_alb.z < l3_alb.y) ? -1.0f : 0.0f);
        float hue = ((min(l3_alb.x, max_zy) - min_zy) / (6.0f * delta + 1.00000001e-10f)) + hue_off;
        float sat = delta / (c_hi + 1.00000001e-10f);

        float3 aa56_u = unpack_rgba8_raw(aa_56).xyz;
        float r_mod = f_5565 * (0.00392156886f * coat.rem) * aa56_u.x + v_5349;
        float w_add = ((aa56_u.z * coat.alpha1 + aa56_u.y * coat.alpha2 + aa56_u.x * coat.rem) * 0.00392156886f) * f_5566 + v_5332;
        float h_final = abs(hue + 2.0f * (1.0f - v_5357) * (smp_col.y - 0.5f));
        float sat_adj = clamp(c_hi * 1.0f, 0.0f, 1.0f); // updated below:
        float v_5633 = c_hi + (f_5567 * (0.00392156886f * coat.rem) * (smp_col.y - 0.5f)); // L3481 uses %5597 = smp_col.y - 0.5f
        float s_val = sat;
        float v_val = c_hi;

        uint row3 = layer_row * 3u;
        uint r0_28 = row3 * 76u + 28u;
        uint r2_28 = (row3 + 2u) * 76u + 28u;
        float m_t = 0.0f;
        if (v_5633 < 0.0f) {
            float k = -0.00392156886f * (float((raw_load1(rv_A_540, r2_28) >> 16u) & 255u) * coat.alpha1
                                       + float((raw_load1(rv_A_540, r0_28) >> 16u) & 255u) * (coat.alpha2 + coat.rem));
            float s2 = 1.0f + k * saturate(-v_5633);
            v_val = s2 * c_hi;
            s_val = 1.0f - (1.0f - sat) * s2;
            v_5633 = k;
        }
        if (!(v_5633 < 0.0f)) {
            float k = -0.00392156886f * (float(raw_load1(rv_A_540, r2_28) >> 24u) * coat.alpha1
                                       + float(raw_load1(rv_A_540, r0_28) >> 24u) * (coat.alpha2 + coat.rem));
            float s2 = 1.0f + k * saturate(v_5633);
            s_val = 1.0f - (1.0f - v_val) * s2;
            v_val = s2 * s_val;
        }
        if (f_5564 != 0.0f) {
            float k = 0.00392156886f * (float((raw_load1(rv_A_540, r2_28) >> 8u) & 255u) * coat.alpha1
                                      + float((raw_load1(rv_A_540, r0_28) >> 8u) & 255u) * (coat.alpha2 + coat.rem));
            float s2 = 1.0f - k * ((0.00392156886f * f_5564) * (aa56_u.z * coat.alpha1 + aa56_u.y * coat.alpha2 + aa56_u.x * coat.rem));
            v_val = 1.0f - (1.0f - v_val) * s2;
            s_val = s2 * s_val;
        }

        // HSV -> RGB (exact mapping to %5852=R, %5850=G, %5854=B)
        float rgb_r = ((saturate(abs(6.0f * h_final - 3.0f) - 1.0f) - 1.0f) * s_val + 1.0f) * v_val;
        float rgb_g = ((saturate(2.0f - abs(6.0f * h_final - 2.0f)) - 1.0f) * s_val + 1.0f) * v_val;
        float rgb_b = ((saturate(2.0f - abs(6.0f * h_final - 4.0f)) - 1.0f) * s_val + 1.0f) * v_val;
        p_alb = float3(rgb_r, rgb_g, rgb_b);
        p_6538 = saturate(w_add);
        p_6550 = saturate(r_mod);

        // BB_5856..BB_6529: Rain & Puddle layers
        if ((b1a0_0 & 4u) == 0u) {
            float wet_sum = coat.alpha2 + v_2212;
            if (wet_sum > 0.0f) {
                float wet_max = max(coat.alpha2, v_2212);
                uint   a5865 = raw_load1(rv_A_a00, a00_base + 716u);
                float  a5866 = asfloat(raw_load1(rv_A_a00, a00_base + 592u));
                float  a5889 = asfloat(raw_load1(rv_A_a00, a00_base + 628u));
                float4 a5890 = asfloat(raw_load4(rv_A_a00, a00_base + 660u));
                float2 a5885 = asfloat(raw_load2(rv_A_a00, a00_base + 692u));
                float3 a5891 = asfloat(raw_load3(rv_A_a00, a00_base + 240u));
                float2 a5892 = asfloat(raw_load2(rv_A_a00, a00_base + 564u));
                float  a5921 = asfloat(raw_load1(rv_A_a00, a00_base + 872u));
                float4 a5886 = asfloat(raw_load4(rv_A_a00, a00_base + 324u));
                float2 a5887 = asfloat(raw_load2(rv_A_a00, a00_base + 764u));
                float4 a5888 = asfloat(raw_load4(rv_A_a00, a00_base + 748u));
                float  a5943 = asfloat(raw_load1(rv_A_a00, a00_base + 200u));
                float  a5980 = asfloat(raw_load1(rv_A_a00, a00_base + 40u));

                float r_smp = heap_tex2darr(mat_12.y).Sample(s75, float3(0.0f, 0.0f, float(a5865))).z;
                float t_s0 = smooth01(saturate((col1x_f16 - (a5888.y - a5888.z)) / a5888.z)) * max(a5888.x, a5889 * v_2212);
                float t_s1 = smooth01(saturate((wet_max - a5890.z) / (a5890.w - a5890.z)));
                float t_s2 = smooth01(saturate((wet_max - a5890.x) / (a5890.y - a5890.x)));
                float t_s3 = smooth01(saturate((wet_max - a5885.x) / (a5885.y - a5885.x)));
                float t_s4 = smooth01(saturate((wet_max - a5943) / (1.0f - a5943)));
                float t_n  = saturate((v_2212 - a5892.x) / (a5892.y - a5892.x));
                float t_n_inv = saturate(1.0f - (v_2212 - a5892.x) / (a5892.y - a5892.x));

                p_6531 = t_n_inv * n_y;
                p_6532 = t_n_inv * n_x;
                p_6535 = t_n_inv * v_2205;
                p_6536 = t_n_inv * v_2206;
                p_6537 = (1.0f - t_n) * v_2207;
                p_6539 = lerp(coat.norm.z, 1.0f, t_n);
                p_6552 = (1.0f - wet_max) * coat.rem;

                float sh_r = (r_smp - 0.5f) * a5866 * 2.0f;
                float v_m0 = mad(a5886.y - a5886.x, sh_r, a5886.x);
                float v_m1 = mad(a5886.w - a5886.z, sh_r, a5886.z);
                float v_m2 = mad(a5887.y - a5887.x, sh_r, a5887.x);
                float d_rough = t_s1 * ((v_m1 - v_m0) * sh_r + v_m0);

                float wet_f0 = 1.0f - a5888.w * t_s0;
                p_alb = lerp(p_alb, a5891 * wet_f0, t_s3);
                float sm_t4 = smooth01(t_s4);
                p_6547 = saturate(p_6547 - a5980 * t_s4 * t_s4 * sm_t4);
                p_6550 = saturate(p_6550 + a5943 * t_s4 * t_s4 * sm_t4);
                float sm_t2 = smooth01(t_s2);
                p_6548 = coat.alpha1; // unused outside BB_5876 unless overwritten below
                p_6540 = mad(t_s2 * t_s2, (v_m1 - v_5335) * sh_r + (v_m1 - v_5335), v_5335); // see L3755
                p_6538 = mad(t_s1 * t_s1, smooth01(t_s1) * (mad(a5887.y - a5887.x, sh_r, (a5887.x - v_m0)) - (v_m0 - saturate(w_add))), saturate(w_add));
                p_6540 = saturate(v_5335 + (t_s2 * t_s2 * sm_t2) * (v_m1 - v_5335));
            }

            // BB_6144..BB_6514: Puddle ripples (no WaveReadLaneFirst needed — direct a00_base)
            float4 a6134 = asfloat(raw_load4(rv_A_a00, a00_base + 272u));
            float puddle_base = saturate(a6134.w);
            if (puddle_base > 0.0f) {
                if ((raw_load1(rv_A_1c0, (slot_1c0 << 5u) | 24u) & 131072u) != 0u &&
                    ((raw_load1(rv_A_aa0, layer_row * 100u + 48u) >> 3u) & 1u) == 1u)
                {
                    float4 sphere = asfloat(raw_load4(rv_A_a00, a00_base + 288u));
                    float puddle_fade = saturate((1.0f - length(inp.tc10 - sphere.xyz) / sphere.w) * 3.33333325f) * puddle_base;
                    if (puddle_fade > 0.0f) {
                        uint   p_idx  = raw_load1(rv_A_a00, a00_base + 704u);
                        float  p_flt  = asfloat(raw_load1(rv_A_a00, a00_base + 596u));
                        float2 p_rng  = asfloat(raw_load2(rv_A_a00, a00_base + 608u));
                        float  p_pow  = asfloat(raw_load1(rv_A_a00, a00_base + 116u));
                        float  p_str  = asfloat(raw_load1(rv_A_a00, a00_base + 144u));
                        float  p_cmp  = asfloat(raw_load1(rv_A_a00, a00_base + 172u));
                        float  c320_y = asfloat(cbv_load4(cv_C_0, 320u).y);
                        float  slice  = round(trunc((c320_y >= 0.0f) ? c320_y : float(p_idx)));
                        float2 rip    = heap_tex2darr(mat_12.x).Sample(s75, float3(0.0f, 0.0f, slice)).xy * 2.0f - 1.0f;
                        float  t_rip  = saturate((puddle_fade - p_rng.x) / (p_rng.y - p_rng.x));
                        p_6533 = mad(mad(p_flt, rip.x, -p_6533) * t_rip + (-p_6533 + p_6533), puddle_fade, p_6533); // exact L3903:
                        p_6533 = lerp(v_2203, p_flt * rip.x, t_rip * puddle_fade);
                        p_6534 = lerp(v_2204, p_flt * rip.y, t_rip * puddle_fade);
                        p_6538 = lerp(p_6538, 1.0f, puddle_fade);
                        p_6540 = p_6540 * (1.0f - puddle_fade);
                        p_alb  = lerp(p_alb, a6134.xyz, puddle_fade);
                        p_6552 = saturate(p_6552 - puddle_fade);

                        float p_exp = exp2(p_pow * log2(puddle_fade));
                        float p_e_m = (p_cmp < p_exp) ? ((raw_load1(rv_A_a00, a00_base + 640u) == 0u) ? p_exp : 1.0f) : 0.0f;
                        uint  p_r72 = raw_load1(rv_A_540, layer_row * 3u * 76u + 72u);
                        float w_pud = (p_e_m * (1.0f / 255.0f)) * float(p_r72 & 255u);
                        if (w_pud > 0.00999999978f) {
                            uint p_r32 = raw_load1(rv_A_540, layer_row * 3u * 76u + 32u);
                            float3 pa_sq = sqrt(p_alb);
                            float3 pm_sq = sqrt(unpack_rgb8(p_r32));
                            bool b_48_4 = ((raw_load1(rv_A_aa0, layer_row * 100u + 48u) >> 4u) & 1u) == 1u;
                            float3 p_fin = b_48_4 ? (unpack_rgb8(p_r32) * (1.0f / 255.0f)) : pa_sq;
                            p_moss += (b_48_4 ? unpack_rgb8(p_r32) : pa_sq) * w_pud;
                            p_6549 = float((p_r72 >> 16u) & 255u) * 0.00784313772f - 1.0f;
                            p_6548 = 0.0f; // scale unused for p_alb
                            p_alb *= float((p_r72 >> 8u) & 255u) * (1.0f / 255.0f);
                            p_6551 = 8u;
                        }
                    }
                }
            }
        }
    }

    // BB_6556..BB_6609: Wind / Extra map
    uint   v_6610 = 0u;
    float2 wind_n = float2(1.0f, 0.0f);
    uint   v_6613 = p_6551;
    if ((b1a0_0 & 1024u) == 0u) {
        if (v_5334 > 0.0f || v_5333 > 0.0f) {
            if (v_5334 > 0.0f) v_6613 |= 4u;
            uint b_wind = raw_load1(rv_A_540, ((b160_1024 + v_5338) * 2u) * 76u + 44u);
            float2 ws = heap_tex2darr(mat_48.w).Sample(s75, float3(0.0f, 0.0f, float(b_wind >> 24u))).xy;
            v_6610 = (v_5334 > 0.0f) ? 1u : 0u;
            wind_n = ws * 2.0f - 1.0f;
        }
    }

    // BB_6619..BB_8341: Sparkle (Voronoi 3-octave LOD)
    float  s_dx = p_6533, s_dy = p_6534, s_rough = p_6538;
    uint   s_flags = v_6613;
    if ((b1a0_0 & 128u) == 0u && v_5355 > 0.0f) {
        s_flags |= 256u;
        float e_sp = eval_exp_curve(rv_A_a00, asfloat(raw_load1(rv_A_a00, a00_base + 96u)),
                                    asfloat(raw_load1(rv_A_a00, a00_base + 124u)), a00_base + 152u, log2(p_6552));
        float sp_dens_scale = asfloat(raw_load1(rv_A_a00, a00_base + 956u));
        float inv_d_min = 1.0f / max(0.0001f, v_5356 * v_5356);
        float2 sp_uv_base = float2(sp_dens_scale * inp.tc0.z + 256.0f, sp_dens_scale * inp.tc0.w + 256.0f);
        float cell_div = ceil(sqrt(max(1.0f, 7698.00439f * inv_d_min)));
        float base_cell_sz = 1.0f / cell_div;

        float sp_lod_str = asfloat(raw_load1(rv_A_6e0, 1656u));
        float du = abs(QuadReadLaneAt(sp_uv_base.x, 1u) - QuadReadLaneAt(sp_uv_base.x, 0u))
                 + abs(QuadReadLaneAt(sp_uv_base.x, 2u) - QuadReadLaneAt(sp_uv_base.x, 0u));
        float dv = abs(QuadReadLaneAt(sp_uv_base.y, 1u) - QuadReadLaneAt(sp_uv_base.y, 0u))
                 + abs(QuadReadLaneAt(sp_uv_base.y, 2u) - QuadReadLaneAt(sp_uv_base.y, 0u));
        float sp_lod = max(0.0f, log2(max(0.0001f, sp_lod_str * max(du, dv) * cell_div)));

        float sp_thresh = v_5355 * v_5355 * v_5355;
        float sp_rsq    = v_5354 * v_5354;
        float2 sp_cfg   = asfloat(raw_load2(rv_A_6e0, 1660u));

        if (sp_lod < 0.0001f) {
            VoronoiCell c1 = eval_voronoi_octave(sp_uv_base * cell_div, sp_thresh, sp_rsq, sp_cfg);
            if (c1.hit) {
                s_dx += c1.normal_xy.y * e_sp;
                s_dy += c1.normal_xy.x * e_sp;
            }
        } else {
            float decay = exp2(-sp_lod);
            float sp_r_oct = decay * v_5354;
            float sp_oct_sq = sp_r_oct * sp_r_oct;
            s_rough = sqrt(p_6538 * p_6538 + (1.0f - decay) * (sp_rsq * sp_thresh));
            if (sp_oct_sq >= 0.0001f) {
                float fl_lod = floor(sp_lod);
                float fr_lod = frac_lt1(sp_lod);
                float sc2 = 1.0f / (exp2(fl_lod) * base_cell_sz);
                float sc3 = 1.0f / (exp2(fl_lod + 1.0f) * base_cell_sz);
                VoronoiCell c2 = eval_voronoi_octave(sp_uv_base * sc2, sp_thresh, sp_oct_sq, sp_cfg);
                VoronoiCell c3 = eval_voronoi_octave(sp_uv_base * sc3, sp_thresh, sp_oct_sq, sp_cfg);
                float3 n_mix = normalize(lerp(float3(c2.normal_xy.y, c2.normal_xy.x, c2.nz),
                                              float3(c3.normal_xy.y, c3.normal_xy.x, c3.nz), fr_lod));
                bool hit_mix = (fr_lod < 0.5f) ? c2.hit : c3.hit;
                if (hit_mix) {
                    s_dx += n_mix.x * e_sp;
                    s_dy += n_mix.y * e_sp;
                }
            }
        }
    }

    // BB_8341..BB_8723: Tangent/Normal frame, Final Albedo/Specular, SpecAA
    float3 wind_bitan = float3(0.0f, 0.0f, 1.0f);
    if ((b1a0_0 & 1024u) == 0u && (v_5334 > 0.0f || v_5333 > 0.0f)) {
        float wb = wind_n.y * B_sign;
        float2 wrot = float2(wind_n.x * sin_q6 + wb * cos_q6, wind_n.x * cos_q6 - wb * sin_q6);
        wind_bitan = normalize(T_q * wrot.x + B_q * wrot.y);
    }

    // Exact final g_flags from BB_8389 (L5652..5764):
    uint g_flags = (v_6610 != 0u) ? s_flags : (s_flags & 507u);
    bool any_coat_e = (coat_e.x != 0.0f || coat_e.y != 0.0f || coat_e.z != 0.0f);
    if (v_5330 > 0.0f) {
        g_flags = 33280u;
    } else if (v_5333 > 0.0f) {
        g_flags = (v_5339 > 32u) ? 98304u : 32768u;
    } else {
        g_flags = (v_5342 <= 0.00999999978f) ? 2u : g_flags;
    }
    if (any_coat_e) g_flags = 64u;

    float nb = s_dy * B_sign;
    float2 n_rot = float2(nb * cos_q6 + s_dx * sin_q6 + p_6532, s_dx * cos_q6 - nb * sin_q6 + p_6531);
    float  nz_sq = max(9.99999975e-05f, 1.0f - dot(n_rot, n_rot));
    float  nz    = sqrt(nz_sq);
    float3 world_norm = T_q * n_rot.x + B_q * n_rot.y + N_q * nz;

    uint bit_8462 = any_coat_e ? 0u : ((v_5330 > 0.0f) ? 0u : 1u);
    float v_8473 = (bit_8462 != 0u) ? p_6547 : 0.0f;
    float v_8487 = (bit_8462 != 0u) ? p_6550 : 0.0f;
    uint  final_flags = (bit_8462 != 0u) ? g_flags : (g_flags & 99326u);

    float3 world_tan = float3(0.0f, 0.0f, 1.0f);
    if (bit_8462 != 0u && v_8473 > 0.0f) {
        final_flags |= 1u;
        float tb = v_2206 * B_sign;
        float2 t_rot = float2(tb * cos_q6 + v_2205 * sin_q6, v_2205 * cos_q6 - tb * sin_q6);
        float  tz = sqrt(max(9.99999975e-05f, 1.0f - dot(t_rot, t_rot)));
        world_tan = T_q * t_rot.x + B_q * t_rot.y + N_q * tz;
    }

    // Final albedo & metallic/SSS blend (BB_8532, L5767..5921)
    float2 a_1728 = asfloat(raw_load2(rv_A_6e0, 1728u));
    float  c_lum  = max(p_alb.x, max(p_alb.y, p_alb.z));
    float  lum_t  = saturate((c_lum - a_1728.x) * safe_rcp_range(a_1728.y - a_1728.x));
    float  sc_f   = saturate(0.0399999991f * p_6549 + 0.0399999991f) * lum_t;
    float3 alb_s  = mad(p_alb - sc_f, p_6540, sc_f);
    float  spec_inv = saturate(1.0f - p_6540);

    bool has_e1_tint = any(spec_col_l3.rgb != 0.0f) || (spec_col_l3.w != 0.0f);
    float3 alb_final = has_e1_tint ? lerp(alb_s, spec_col_l3.rgb, spec_col_l3.w) : alb_s;
    float  e1_inv_max = saturate(1.0f - max(spec_col_l3.x, max(spec_col_l3.y, spec_col_l3.z)));
    float  sss_out   = has_e1_tint ? lerp(spec_inv, e1_inv_max, spec_col_l3.w) : spec_inv;

    float4 a_304 = asfloat(raw_load4(rv_A_6e0, 304u));
    float2 a_320 = asfloat(raw_load2(rv_A_6e0, 320u));
    float3 fin_rgb = sss_out * alb_final * p_6539;
    float3 sss_rgb = alb_final * p_6539;

    float depth_t = saturate((inp.pos.w - a_304.z) * safe_rcp_range(a_304.w - a_304.z));
    float curve_k = 1.0f - sqrt(abs(a_320.x));
    if (a_320.x > 0.0f) curve_k = 1.0f / curve_k;
    float curve_s = (a_320.y - depth_t) * curve_k;
    float roughness_out = (a_320.y > depth_t)
        ? (a_320.y * depth_t / (curve_s + depth_t))
        : (1.0f + ((1.0f - a_320.y) * (depth_t - 1.0f)) / ((1.00000095f - depth_t) - curve_s));
    float rim_rough = mad(a_304.y - a_304.x, saturate(roughness_out), a_304.x);

    // Dither + velocity
    uint  a_1520 = raw_load1(rv_A_6e0, 1520u);
    float2 jitter = asfloat(raw_load2(rv_B_e0, 68u)) * 0.5f;
    float dither_h = frac_lt1(mad(5.58823776f, float((a_1520 + 19u) & 63u), inp.pos.y) * 0.00583714992f
                              + mad(5.58823776f, float((a_1520 + 19u) & 63u), inp.pos.x) * 0.0671105608f);
    float dither = frac_lt1(52.9829178f * dither_h);

    float ndotv = max(0.173639998f, -dot(normalize(inp.tc3), N_q));

    bool q10 = quad_sum_f(v_5342) > 0.0f;
    bool q11 = quad_sum_f(base_metal_w) > 0.0f;
    bool q12 = quad_sum_f(v_8473) > 0.0f;
    bool q13 = quad_sum_f(abs(v_5334)) > 0.0f;
    bool q14 = quad_sum_f(coat_e.y) > 0.0f;
    bool q15 = (quad_sum_f(coat_e.x) > 0.0f) || (quad_sum_f(coat_e.z) > 0.0f) || (quad_sum_f(v_5330) > 0.0f);
    bool q16 = quad_sum_i(int(v_5339)) != 0;

    // SpecAA + 12-bit octahedral normal encode & reconstruct (BB_8907..BB_9189)
    float specaa_str = asfloat(raw_load1(rv_A_6e0, 1568u));
    float specaa_t = ((final_flags & 1u) != 0u) ? spec_aa_rough(world_tan, v_8487, specaa_str) : v_8487;
    float specaa_n = ((final_flags & 8u) != 0u) ? spec_aa_rough(world_norm, p_6548, specaa_str) : p_6548;

    float3 oct_n_res = oct_encode_l1(world_norm);
    uint qn_x = uint(mad(2047.5f, oct_n_res.x, 2047.5f));
    uint qn_y = uint(mad(2047.5f, oct_n_res.y, 2047.5f));
    uint qn_packed = (qn_y << 12u) | qn_x;
    uint3 qn_bytes = uint3(qn_packed & 255u, (qn_packed >> 8u) & 255u, (qn_packed >> 16u) & 255u);
    float3 dec_n;
    {
        float2 u = float2(float(qn_packed & 4095u), float((qn_packed >> 12u) & 4095u)) * 0.000488400517f - 1.0f;
        float dz = 1.0f - abs(u.x) - abs(u.y);
        float t = saturate(-dz);
        dec_n = normalize(float3(u.x + (u.x >= 0.0f ? -t : t), u.y + (u.y >= 0.0f ? -t : t), dz));
    }

    // GBuffer Shading Model Priority Cascade (exact clean reduction, 0 dead branches)
    uint  out_model = 0u;
    float4 t5 = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float  t2_w = ((final_flags & 512u) != 0u && q14) ? v_5330
                : (q11 ? base_metal_w : (final_flags == 0u ? 0.5f : 0.0f));
    float  t1_x = 1.0f - s_rough;

    if ((final_flags & 5u) == 5u && q13 && q12) {
        out_model = 13u;
        float2 qt; uint oct_b; float mabs;
        quantize_tangent_2d(householder_project(dec_n, wind_bitan), dither, 0.0317460336f, -0.0158730168f, 63.0f, 0.0158730168f, qt, oct_b, mabs);
        float2 qs = oct_encode_l1(world_tan).xy;
        uint b_hi = uint(saturate(v_8473) * 15.0f);
        uint b_lo = uint(saturate(specaa_t) * 15.0f);
        t5 = float4(mad(0.250980407f, float(oct_b), 0.247058824f * mabs), mad(0.498039216f, v_8473, 0.501960814f * float(v_5338 & 255u)), qs.y * 0.5f + 0.5f, qs.x * 0.5f + 0.5f);
        t2_w = (float(((b_lo << 4u) | b_hi) & 255u)) * (1.0f / 255.0f);
    } else if ((final_flags & 32769u) == 32769u && q16 && q12) {
        bool is_15 = (final_flags & 65536u) != 0u;
        out_model = is_15 ? 15u : 14u;
        float2 q14; uint oct14; float mabs14;
        quantize_tangent_2d(householder_project(dec_n, wind_bitan), dither, 0.00784313772f, -0.00392156886f, 255.0f, 0.00392156886f, q14, oct14, mabs14);
        uint b_val = ((v_5339 << 3u) + 248u) & 248u;
        uint enc14 = b_val | oct14;
        if (!is_15) {
            t5 = float4(v_8473, q14.y, float(enc14 & 255u) * (1.0f / 255.0f), mabs14);
            t2_w = mad(0.498039216f, v_8473, 0.501960814f * float(v_5338 & 255u));
        } else {
            float2 pt15 = householder_project(dec_n, world_tan);
            float inv_l1_15 = 1.0f / (abs(pt15.x) + abs(pt15.y) + abs(dot(world_tan, dec_n)));
            float2 oct15 = float2(pt15.x - pt15.y, pt15.x + pt15.y) * (0.5f * inv_l1_15) + 0.5f;
            float db15 = mad(dither, 0.13333334f, -0.0666666701f);
            uint p4 = (uint(15.0f * saturate(specaa_t + db15)) << 4u) | uint(15.0f * saturate(v_8473 + db15));
            t5 = float4(v_8473, oct15.y, float((enc14 | v_5338) & 255u) * (1.0f / 255.0f), oct15.x);
            t2_w = float(p4 & 255u) * (1.0f / 255.0f);
        }
    } else if ((final_flags & 3u) == 3u && q10 && q12) {
        out_model = 16u;
        float2 pt16 = householder_project(dec_n, world_tan);
        float inv_l1_16 = 1.0f / (abs(pt16.x) + abs(pt16.y) + abs(dot(world_tan, dec_n)));
        float2 oct16 = float2(pt16.x - pt16.y, pt16.x + pt16.y) * (0.5f * inv_l1_16) + 0.5f;
        float db16 = mad(dither, 0.13333334f, -0.0666666701f);
        uint p4 = (uint(15.0f * saturate(specaa_t + db16)) << 4u) | uint(15.0f * saturate(v_8473 + db16));
        t5 = float4(saturate(v_5341), oct16.y, mad(0.498039216f, saturate(v_8473), 0.501960814f * float(v_5338 & 255u)), oct16.x);
        t2_w = float(p4 & 255u) * (1.0f / 255.0f);
    } else if ((final_flags & 12u) == 12u) {
        out_model = 18u;
        float2 qt; uint oct_b; float mabs;
        quantize_tangent_2d(householder_project(dec_n, float3(wind_bitan.x, dec_n.y, wind_bitan.z)), dither, 0.0157480314f, -0.00787401572f, 127.0f, 0.00787401572f, qt, oct_b, mabs);
        float db = mad(dither, 0.0193548389f, -0.00967741944f);
        uint r5 = uint(31.0f * srgb_encode(saturate(p_moss.x + db)));
        uint g5 = uint(31.0f * srgb_encode(saturate(p_moss.z + db)));
        uint b5 = uint(31.0f * srgb_encode(saturate(p_moss.y + db)));
        uint rgb555 = (b5 << 10u) | (g5 << 5u) | r5;
        float sign_5334 = ((oct_b & 2u) != 0u) ? -v_5334 : v_5334;
        float bit0 = ((oct_b == 1u || oct_b == 2u) ? 1.0f : 0.0f); // exact L6833..6835
        t5 = float4(mabs, float((rgb555 >> 8u) & 255u) * (1.0f / 255.0f), float(rgb555 & 255u) * (1.0f / 255.0f), mad(0.501960814f, bit0, mad(0.249019608f, sign_5334, 0.249019608f)));
    } else if ((final_flags & 10u) == 10u) {
        out_model = 20u;
        t5 = float4(1.0f, saturate(v_5341), 0.0f, 0.333333343f * v_5342);
    } else if ((final_flags & 576u) == 576u && q14 && q15) {
        out_model = 23u;
        t5 = float4(coat_e.x, coat_e.z, coat_e.y, v_5330);
    } else if ((final_flags & 32832u) == 32832u && q16) {
        out_model = 24u;
        float3 col_s = clamp(float3(p_moss.x, p_moss.z, p_moss.y) * asfloat(raw_load1(rv_A_520, 4u)), 0.0f, 65000.0f);
        float m_c = max(1.52587891e-05f, max(col_s.x, max(col_s.z, col_s.y)));
        uint exp_u = (asuint(m_c) + 125845504u) & 2139095040u;
        float exp_f = asfloat(exp_u);
        uint sh_hdr = (exp_u << 4u) + 268435456u;
        uint pk_hi = sh_hdr | (asuint(col_s.z + exp_f) << 18u) | (asuint(col_s.y + exp_f) << 9u);
        uint sw_idx = (v_5339 - 1u) & 7u;
        uint pk_lo = (sw_idx & 1u) | ((sw_idx << 8u) & 512u) | ((sw_idx << 16u) & 262144u) | (asuint(col_s.x + exp_f) & 510u);
        uint packed = pk_lo | (pk_hi & 0xfffbfcc0u);
        float2 qt; uint oct_b; float mabs;
        quantize_tangent_2d(householder_project(dec_n, wind_bitan), dither, 0.0645161271f, -0.0322580636f, 31.0f, 0.0322580636f, qt, oct_b, mabs);
        uint oct_24 = ((oct_b & 2u) | (oct_b & 1u) | (((0.0f > qt.y) ? 4u : 0u)));
        float4 p_col = unpack_rgba8(packed);
        t5 = float4(p_col.y, p_col.z, p_col.w, mad(0.125490203f, float(oct_24 & 255u), 0.121568628f * mabs));
        t2_w = p_col.x;
    } else if ((final_flags & 1u) != 0u && q12) {
        out_model = 1u;
        float2 o_t = oct_encode_l1(world_tan).xy;
        uint qx = uint(mad(2047.5f, o_t.x, 2047.5f));
        uint qy = uint(mad(2047.5f, o_t.y, 2047.5f));
        uint p  = (qy << 12u) | qx;
        t5 = float4(0.0f, float((p >> 16u) & 255u) * (1.0f / 255.0f), float((p >> 8u) & 255u) * (1.0f / 255.0f), float(p & 255u) * (1.0f / 255.0f));
        t2_w = mad(0.498039216f, v_8473, 0.501960814f * float(v_5338 & 255u));
    } else if ((final_flags & 4u) != 0u && q13) {
        out_model = 2u;
        float2 qt; uint oct_b; float mabs;
        quantize_tangent_2d(householder_project(dec_n, wind_bitan), dither, 0.0157480314f, -0.00787401572f, 127.0f, 0.00787401572f, qt, oct_b, mabs);
        t5 = float4(0.0f, 0.0f, 0.0f, mad(0.501960814f, ((oct_b == 1u || oct_b == 2u) ? 1.0f : 0.0f), mad(0.249019608f, ((oct_b & 2u) != 0u ? -v_5334 : v_5334), 0.249019608f)));
    } else if ((final_flags & 2u) != 0u && q10) {
        out_model = 3u;
        t5 = float4(0.0f, v_5342, 1.0f, saturate(v_5341));
    } else if ((final_flags & 8u) != 0u) {
        out_model = 7u;
        t5 = float4(p_moss.y, p_moss.z, p_moss.x, specaa_n);
    } else if ((final_flags & 32768u) != 0u && q16) {
        bool is_12 = (final_flags & 65536u) != 0u;
        out_model = is_12 ? 12u : 11u;
        if (!is_12) {
            float2 qt; uint oct_b; float mabs;
            quantize_tangent_2d(householder_project(dec_n, wind_bitan), dither, 0.00784313772f, -0.00392156886f, 255.0f, 0.00392156886f, qt, oct_b, mabs);
            uint enc_b = (((v_5339 << 3u) + 248u) & 248u) | oct_b;
            t5 = float4(float(enc_b & 255u) * (1.0f / 255.0f), qt.y, 0.0f, float(enc_b & 255u) * (1.0f / 255.0f));
        } else {
            uint enc_b = ((v_5339 << 3u) + 248u) & 248u;
            t5 = float4(float(enc_b & 255u) * (1.0f / 255.0f), 0.0f, 0.0f, 0.0f);
        }
    } else if ((final_flags & 64u) != 0u && q15) {
        out_model = 4u;
        t5 = float4(coat_e.x, coat_e.z, coat_e.y, v_5330);
    } else if ((final_flags & 262144u) == 0u) {
        out_model = (((final_flags >> 9u) & 1u) != 0u && q14) ? (((final_flags >> 11u) & 16u) | 9u) : (q11 ? 5u : 0u);
    } else {
        out_model = 28u;
    }

    // Final BB_12312..BB_12441 GBuffer target packing
    if (out_model == 0u && final_flags != 0u) t2_w = 0.5f;
    uint m_pack = out_model & 255u;
    if ((raw_load1(rv_A_6e0, 1804u) & 2097152u) != 0u) {
        if ((raw_load1(rv_A_1c0, (slot_1c0 << 5u) | 24u) & 131072u) != 0u) {
            uint aa_48_end = raw_load1(rv_A_aa0, layer_row * 100u + 48u);
            m_pack = ((m_pack & 127u) | ((aa_48_end << 4u) & 128u)) & 255u;
        }
    }

    float t3_w_val = float((b20_val >> 8u) & 255u) * (1.0f / 255.0f);
    float t3_z_val = float(b20_val & 255u) * (1.0f / 255.0f);
    float curv_raw = rim_rough * ((p_6537 + 1.0f) * 0.5f - 0.494117647f) / (a_304.y * 2.87952089f * ndotv);
    float curv_enc = saturate(mad(sign_sqrt_abs(curv_raw), 0.5f, 0.5f) + mad(dither, 0.00784313772f, -0.00392156886f));
    float dither_y = saturate(mad(dither, 0.00784313772f, -0.00392156886f));

    float2 tc19_xy = inp.tc19.xy / inp.tc19.w;
    float2 motion  = (tc19_xy - inp.pos.xy) + jitter;

    out_ps.target0 = float4(fin_rgb.x, fin_rgb.y, fin_rgb.z, float(m_pack) * (1.0f / 255.0f));
    out_ps.target1 = float4(t1_x, float(qn_bytes.x) * (1.0f / 255.0f), float(qn_bytes.y) * (1.0f / 255.0f), float(qn_bytes.z) * (1.0f / 255.0f));
    out_ps.target2 = float4(sqrt(1.0f - sqrt(1.0f - sss_rgb.x)),
                            sqrt(1.0f - sqrt(1.0f - sss_rgb.y)),
                            sqrt(1.0f - sqrt(1.0f - sss_rgb.z)),
                            t2_w);
    out_ps.target3 = float4(curv_enc, dither_y, t3_z_val, t3_w_val);
    out_ps.target4 = motion;
    out_ps.target5 = t5;
    return out_ps;
}
