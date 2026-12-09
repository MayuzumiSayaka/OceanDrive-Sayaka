// 11f05e25425baf60, pixel shader (multi-layer PBR material + decals + wetness/puddles + Voronoi rain ripples + tire tracks + SpecAA + GBuffer pack).
// Clean native SM 6.6 HLSL replacement:
// - Preserves exact ISG1/OSG1 signatures, semantics, component types, interpolation modes, bindings
//   (b0, t252/t253, SamplerDescriptorHeap[64/67/71/75]), QuadReadLaneAt / quad_sum semantics.
// - Hoists and deduplicates all t252/t253 raw & CBV lookups and coalesces contiguous loads into Load2/Load3/Load4.
// - Hoists all screen-space UV gradients and quad derivatives before divergent control flow (SampleGrad everywhere).
// - Eliminates IEEE rcp classification selects, f16 VGPR bit-packing, signed-zero guards, and dead branches.
// - Keeps NonUniformResourceIndex on dynamically indexed heap textures.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct PSInput {
    noperspective float4 pos   : SV_Position;
    linear        float4 col0  : COLOR0;
    linear        float4 col1  : COLOR1;
    nointerpolation uint col3  : COLOR3;
    nointerpolation uint tc20  : TEXCOORD20;
    nointerpolation uint is_ff : SV_IsFrontFace;
    linear        float4 tc0   : TEXCOORD0;
    linear        float2 tc1   : TEXCOORD1;
    linear        float2 tc2   : TEXCOORD2;
    linear        float3 tc3   : TEXCOORD3;
    linear        float3 tc4   : TEXCOORD4;
    linear        float3 tc13  : TEXCOORD13;
    linear        float4 tc5   : TEXCOORD5;
    linear        float4 tc6   : TEXCOORD6;
    linear        float3 tc7   : TEXCOORD7;
    linear        float3 tc8   : TEXCOORD8;
    linear        float3 tc10  : TEXCOORD10;
    linear        float  tc22  : TEXCOORD22;
    linear        float4 tc19  : TEXCOORD19;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
    float4 target5 : SV_Target5;
};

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

Texture2D<float4> heap_tex2d(uint slot) {
    return ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
}

Texture2D<float4> heap_tex2d_nu(uint slot) {
    return ResourceDescriptorHeap[NonUniformResourceIndex(min(slot, VIEW_TITLE_LIMIT))];
}

Texture2DArray<float4> heap_tex2darr(uint slot) {
    return ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
}

float quant_f16(float x) {
    return f16tof32(f32tof16(x));
}

float frac_lt1(float x) {
    float f = frac(x);
    return (f >= 1.0f) ? asfloat(0x3f7fffffu) : f;
}

float quad_sum_f(float v) {
    float s = v + QuadReadAcrossX(v);
    return s + QuadReadAcrossY(s);
}

uint quad_sum_u(uint v) {
    uint s = v + QuadReadAcrossX(v);
    return s + QuadReadAcrossY(s);
}

uint4 unpack_u8x4(uint v) {
    return uint4(v & 255u, (v >> 8u) & 255u, (v >> 16u) & 255u, v >> 24u);
}

float3 unpack_u8x3(uint v) {
    return float3(float(v & 255u), float((v >> 8u) & 255u), float((v >> 16u) & 255u));
}

float4 unpack_u32_f4(uint v) {
    return float4(unpack_u8x4(v)) * 0.00392156886f;
}

float srgb_to_linear(float c) {
    return (c > 0.04045f) ? exp2(2.4000001f * log2(0.947867334f * (c + 0.055f))) : (0.0773993805f * c);
}

float3 srgb_to_linear3(float3 c) {
    return float3(srgb_to_linear(c.x), srgb_to_linear(c.y), srgb_to_linear(c.z));
}

float eval_smooth_zone(float x, float a, float b) {
    float s = saturate((x - a) / (b - a));
    return s * s * (3.0f - 2.0f * s);
}

float wrap_sincos_turn(float x, out float cs, out float sn) {
    float t = x - trunc(x);
    float r = round(t);
    float p = (t == 0.0f) ? t : (t - r);
    float a = abs(p);
    float rad = p * 6.28318548f;
    cs = (a == 0.25f) ? 0.0f : cos(rad);
    sn = (a == 0.50f) ? 0.0f : sin(rad);
    return p;
}

float2 eval_layer_uv(
    uint4 row, float4 m_row,
    float2 tc0xy, float2 tc0zw, float2 tc1, float2 tc2,
    float2 dx0, float2 dy0, float2 dx0z, float2 dy0z,
    float2 dx1, float2 dy1, float2 dx2, float2 dy2,
    out float2 out_dx, out float2 out_dy)
{
    uint ut = row.x & 255u;
    float2 base_uv = (ut > 2u) ? ((ut > 3u) ? tc2 : tc1) : ((ut == 1u) ? tc0xy : tc0zw);
    float2 base_dx = (ut > 2u) ? ((ut > 3u) ? dx2 : dx1) : ((ut == 1u) ? dx0 : dx0z);
    float2 base_dy = (ut > 2u) ? ((ut > 3u) ? dy2 : dy1) : ((ut == 1u) ? dy0 : dy0z);

    uint w4  = asuint(m_row.x);
    uint w8  = asuint(m_row.y);
    uint w12 = asuint(m_row.z);
    float2 ox = float2(f16tof32(w4),  f16tof32(w4 >> 16u));
    float2 mx = float2(f16tof32(w8),  f16tof32(w8 >> 16u));
    float2 my = float2(f16tof32(w12), f16tof32(w12 >> 16u));

    out_dx = float2(dot(base_dx, mx), dot(base_dx, my));
    out_dy = float2(dot(base_dy, mx), dot(base_dy, my));
    return float2(mad(base_uv.x, mx.x, mad(base_uv.y, mx.y, ox.x)),
                  mad(base_uv.x, my.x, mad(base_uv.y, my.y, ox.y)));
}

float eval_pbr_att(float log_w, float slope, float thresh, uint zero_mask) {
    float p = exp2(log_w * slope);
    return (thresh < p) ? (zero_mask == 0u ? 1.0f : 0.0f) : 0.0f;
}

float3 eval_lut_3zone_u8(RawView v_lut, uint lut_b, uint field_off, float3 k3, bool has_tri) {
    float3 c0 = unpack_u8x3(raw_load1(v_lut, lut_b + field_off)) * k3.x;
    if (has_tri) {
        c0 += unpack_u8x3(raw_load1(v_lut, lut_b + 76u  + field_off)) * k3.y;
        c0 += unpack_u8x3(raw_load1(v_lut, lut_b + 152u + field_off)) * k3.z;
    }
    return c0 * 0.00392156886f;
}

float eval_lut_3zone_u8_w(RawView v_lut, uint lut_b, uint field_off, uint byte_shift, float3 k3, bool has_tri) {
    float c0 = float((raw_load1(v_lut, lut_b + field_off) >> byte_shift) & 255u) * k3.x;
    if (has_tri) {
        c0 += float((raw_load1(v_lut, lut_b + 76u  + field_off) >> byte_shift) & 255u) * k3.y;
        c0 += float((raw_load1(v_lut, lut_b + 152u + field_off) >> byte_shift) & 255u) * k3.z;
    }
    return c0;
}

void build_frisvad_onb(float3 n, out float3 t_out, out float3 b_out) {
    float s = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float a = -1.0f / (s + n.z);
    float b = n.x * n.y * a;
    t_out = float3(1.0f + s * n.x * n.x * a, s * b, -s * n.x);
    b_out = float3(b, s + n.y * n.y * a, -n.y);
}

uint2 quant_oct12(float3 n) {
    float inv_l = 1.0f / (abs(n.x) + abs(n.y) + abs(n.z));
    float2 o = n.xy * inv_l;
    float fold = saturate(-n.z * inv_l);
    o.x += (o.x >= 0.0f) ? fold : -fold;
    o.y += (o.y >= 0.0f) ? fold : -fold;
    return uint2(uint(mad(2047.5f, o.x, 2047.5f)), uint(mad(2047.5f, o.y, 2047.5f)));
}

uint encode_rgb_exp8_u32(float3 c_bgr, float exp_val) {
    float3 c = c_bgr * exp_val;
    float mx = max(c.x, max(c.y, max(c.z, 1e-10f)));
    uint  raw_u = (asuint(mx) + 0x00004000u) & 0x7ffff000u;
    int   e = clamp((int(raw_u >> 23u) - 120), 0, 255);
    float sc = exp2(float(8 - e));
    uint3 q = uint3(saturate(c * sc * 0.00390625f) * 255.0f + 0.5f);
    return (uint(e) << 24u) | (q.z << 16u) | (q.y << 8u) | q.x;
}

void eval_rain_voronoi_level(
    float2 uv, float lod_int, float base_scale, float w_fade, float r_sq,
    float rain_x, float rain_y,
    out float out_alpha, out float out_nx, out float out_ny, out float out_nz)
{
    float scale = exp2(lod_int) * base_scale;
    float2 p = uv / scale;
    float2 pfl = floor(p);
    float2 cf  = float2(frac_lt1(p.x), frac_lt1(p.y));
    int2   ci  = int2(int(pfl.x), int(pfl.y));

    float min_d2 = 1e9f;
    uint  win_ix = 0u, win_iy = 0u;
    [unroll]
    for (int dy = -1; dy <= 1; ++dy) {
        [unroll]
        for (int dx = -1; dx <= 1; ++dx) {
            uint ux = uint(int(pfl.x) + dx);
            uint uy = uint(int(pfl.y) + dy);
            uint hx = ((ux & 0xffffffu) * 12616645u) + 1013904223u;
            uint hy = ((uy & 0xffffffu) * 12616645u) + 1013904223u;
            uint a  = ((hx & 0xffffffu) * 12616645u) + hy;
            uint b  = ((a  & 0xffffffu) * 12616645u) + hx;
            uint c  = a ^ (a >> 12u);
            uint d  = b ^ (b >> 12u);
            uint h2 = ((d  & 0xffffffu) * 12616645u) + c;
            uint h3 = ((h2 & 0xffffffu) * 12616645u) + d;
            float jx = float(h2 & 0xffffffu) * 5.96046448e-8f + (float(dx) - cf.x);
            float jy = float(h3 & 0xffffffu) * 5.96046448e-8f + (float(dy) - cf.y);
            float d2 = jx * jx + jy * jy;
            if (d2 < min_d2) {
                min_d2 = d2;
                win_ix = ux;
                win_iy = uy;
            }
        }
    }
    (void)ci;

    uint whx = ((win_ix & 0xffffffu) * 12616645u) + 1013904223u;
    uint why = ((win_iy & 0xffffffu) * 12616645u) + 1013904223u;
    uint m0  = ((why & 0xffffffu) * 4910730u) + whx;
    uint m1  = ((m0  & 0xffffffu) * 4910730u) + why;
    uint m2  = ((m0  & 0xffffffu) * (m1 & 0xffffffu)) + 0xba4b73aau;
    uint p0  = (m0 >> 12u) ^ m0;
    uint p1  = (m1 >> 12u) ^ m1;
    uint p2  = (m2 >> 12u) ^ m2;
    uint r0  = ((p1 & 0xffffffu) * (p2 & 0xffffffu)) + p0;
    uint r1  = ((r0 & 0xffffffu) * (p2 & 0xffffffu)) + p1;
    uint r2  = ((r0 & 0xffffffu) * (r1 & 0xffffffu)) + p2;

    float prob = float(r0 & 0xffffffu) * 5.96046448e-8f;
    if (prob < w_fade) {
        float t_off = float(r1 & 0xffffffu) * 5.96046448e-8f;
        float k_rad = saturate(rain_y * r_sq);
        float att   = rain_x * k_rad + (1.0f - rain_x);
        float inner = t_off * att;
        float sq    = sqrt(max(0.0f, r_sq - min(0.00374087109f, 0.5f * r_sq * r_sq)));
        float denom = 1.0f + inner * (sq - 1.0f);
        float z_att = saturate(1.0f - (1.0f - inner) / denom);
        float s_att = saturate((1.0f - inner) / denom);
        float cs, sn;
        wrap_sincos_turn(frac_lt1(float(r2 & 0xffffffu) * 5.96046448e-8f), cs, sn);
        float s_r = sqrt(z_att);
        out_nz = sqrt(s_att);
        out_nx = cs * s_r;
        out_ny = sn * s_r;
        out_alpha = 1.0f;
    } else {
        out_alpha = 0.0f;
        out_nz = 1.0f;
        out_nx = 0.0f;
        out_ny = 0.0f;
    }
}

struct HState {
    float3 col3;     // (%8144=R, %8143=G, %8141=B)
    float  fuzz_rgh; // %8142
    float  nx_f;     // %8145
    float  ny_f;     // %8164
    float3 det_c;    // (%8151=R, %8149=G, %8146=B)
    float  ao_64;    // %8147
    uint   cm_u;     // %8148
    float  coat_ior; // %8150
    float  lut_z;    // %8152
    float  mask_w;   // %8153
    float  rgh_f;    // %8154
    uint   spec_b;   // %8155
    float4 spec4;    // (%8156..%8159 -> x,y,z,w)
    float3 alb_f;    // (%8161=R, %8162=G, %8160=B)
    float  m6115;    // %8163
    float3 ext3;     // (%8167=R, %8166=G, %8165=B)
    float  det_s;    // %8168
    uint   flag_8;   // %8169
    float3 c_5581;   // (%8171=R, %8172=G, %8170=B)
    float  pao;      // %8173
    uint   sid_out;  // %8174
};

void eval_h_material_layer(
    bool is_h4, float w_in, uint sid_rel, float v_init, float fg_cm_in,
    uint idx_off, uint mat_base, float fg_det,
    float2 s305_xy, float3 q_tc4, float3 q_tc3, float3 tc10,
    RawView v_mat, RawView v_surf, RawView v_lut, Texture2DArray<float4> tex_261, SamplerState s64,
    float4 m100, float4 m108, float4 m128, float4 m136, float4 m156, float4 m164,
    inout HState st)
{
    uint  sid      = idx_off + sid_rel;
    uint  surf_flg = raw_load1(v_surf, sid * 100u + 48u);
    uint  lut_base = (sid * 3u) * 76u;

    float v_in = v_init;
    if (is_h4 && st.cm_u == 0u && (surf_flg & 134217728u) != 0u) {
        float4 m56 = asfloat(raw_load4(v_mat, mat_base + 56u));
        float  m72 = asfloat(raw_load1(v_mat, mat_base + 72u));
        v_in = saturate(mad(m56.x, mad(m56.z, tc10.x, mad(m56.w, tc10.y, m72 * tc10.z)), m56.y));
    }

    uint4 l16_28 = raw_load4(v_lut, lut_base + 16u);
    uint  l32_u  = raw_load1(v_lut, lut_base + 32u);
    uint4 l56_68 = raw_load4(v_lut, lut_base + 56u);
    uint  l72    = raw_load1(v_lut, lut_base + 72u);

    bool   has_tri = ((surf_flg >> 28u) & 1u) == 1u;
    float  hm      = v_in - 0.5f;
    float3 k3      = has_tri
        ? float3(saturate(1.0f - v_in * 2.0f), saturate(1.0f - abs(hm) * 2.0f), saturate(hm * 2.0f))
        : float3(1.0f, 0.0f, 0.0f);

    float rem_base = is_h4 ? fg_cm_in : fg_det;
    float log_rem  = log2(w_in * (1.0f - rem_base));

    float k_alb = eval_pbr_att(log_rem, m100.x, m128.x, asuint(m156.x));
    float k_nrm = eval_pbr_att(log_rem, m100.y, m128.y, asuint(m156.y));
    float k_rgh = eval_pbr_att(log_rem, m108.x, m136.x, asuint(m164.x));
    float k_sub = eval_pbr_att(log_rem, m108.y, m136.y, asuint(m164.y));
    float k_ext = eval_pbr_att(log_rem, m108.z, m136.z, asuint(m164.z));
    float k_cc  = eval_pbr_att(log2(w_in), m108.w, m136.w, asuint(m164.w));

    float3 l16_f  = unpack_u8x3(l16_28.x) * 0.00392156886f;
    float  no_l16 = any(l16_f != 0.0f) ? 0.0f : 1.0f;
    st.pao += no_l16 * w_in;

    float3 prev_alb = st.alb_f;
    float  w_l72    = k_alb * 0.00392156886f * float(l72 >> 24u);
    if ((surf_flg & 256u) != 0u)        st.col3 += l16_f * w_l72;
    if ((surf_flg & (1u << 30u)) != 0u) st.col3 += prev_alb * w_l72;

    float3 l4_c = l16_f;
    if ((surf_flg & 805306368u) != 0u) {
        l4_c = eval_lut_3zone_u8(v_lut, lut_base, 4u, k3, has_tri);
        if ((surf_flg & (1u << 29u)) != 0u) st.col3 += l4_c * w_l72;
    }

    float4 S_261 = tex_261.SampleLevel(s64, float3(v_in, (float(l16_28.y & 255u) + 0.5f) * 3.90625e-3f, float((l16_28.y >> 8u) & 255u)), 0.0f);
    float3 mid_c = lerp(l4_c, S_261.rgb, no_l16);
    float3 layer_alb = lerp(mid_c, prev_alb, fg_cm_in);

    if ((surf_flg & 16u) == 0u) {
        if ((surf_flg & 1024u) == 0u) {
            float3 l32_c = eval_lut_3zone_u8(v_lut, lut_base, 32u, k3, has_tri);
            float  has_c = any(l32_c != 0.0f) ? 1.0f : 0.0f;
            st.spec4 += float4(l32_c, has_c) * k_nrm;
        }
    }

    float3 l64_c = eval_lut_3zone_u8(v_lut, lut_base, 64u, k3, has_tri);
    st.c_5581 += l64_c;

    float ao_m   = eval_lut_3zone_u8_w(v_lut, lut_base, 64u, 24u, k3, has_tri) * 0.00392156886f * k_rgh;
    float fuzz_m = eval_lut_3zone_u8_w(v_lut, lut_base, 68u, 16u, k3, has_tri) * 0.00392156886f;
    st.fuzz_rgh += fuzz_m * k_sub;

    // lut[24] / lut[60] roughness, coat & normal scale
    float4 l24_0 = unpack_u8x4(l16_28.z) * 0.00392156886f;
    float  l60_z0 = float((l56_68.y >> 16u) & 255u) * 0.00392156886f;
    bool   b60_0  = (l56_68.y & (1u << 24u)) != 0u;
    float2 rgh24_uv;
    float2 aniso_xy;
    if (has_tri) {
        uint4  l24_1  = unpack_u8x4(raw_load1(v_lut, lut_base + 100u));
        uint4  l24_2  = unpack_u8x4(raw_load1(v_lut, lut_base + 176u));
        uint   l60_1  = raw_load1(v_lut, lut_base + 136u);
        uint   l60_2  = raw_load1(v_lut, lut_base + 212u);
        float4 f24_1  = float4(l24_1) * 0.00392156886f;
        float4 f24_2  = float4(l24_2) * 0.00392156886f;
        float  l60_z1 = float((l60_1 >> 16u) & 255u) * 0.00392156886f;
        float  l60_z2 = float((l60_2 >> 16u) & 255u) * 0.00392156886f;
        bool   b60_1  = ((l60_1 >> 24u) & 1u) != 0u;
        bool   b60_2  = ((l60_2 >> 24u) & 1u) != 0u;
        float  u_val  = (b60_0 ? l60_z0 : l24_0.z) * k3.x + (b60_1 ? l60_z1 : f24_1.z) * k3.y + (b60_2 ? l60_z2 : f24_2.z) * k3.z;
        float  v_val  = (b60_0 ? l60_z0 : l24_0.w) * k3.x + (b60_1 ? l60_z1 : f24_1.w) * k3.y + (b60_2 ? l60_z2 : f24_2.w) * k3.z;
        rgh24_uv = float2(lerp(u_val, v_val, s305_xy.y), lerp(l24_0.x * k3.x + f24_1.x * k3.y + f24_2.x * k3.z, l24_0.y * k3.x + f24_1.y * k3.y + f24_2.y * k3.z, s305_xy.x));
        aniso_xy = eval_lut_3zone_u8(v_lut, lut_base, 60u, k3, true).xy;
    } else {
        float u_val = b60_0 ? l60_z0 : l24_0.z;
        float v_val = b60_0 ? l60_z0 : l24_0.w;
        rgh24_uv = float2(lerp(u_val, v_val, s305_xy.y), lerp(l24_0.x, l24_0.y, s305_xy.x));
        aniso_xy = unpack_u8x4(l56_68.y).xy * 0.00392156886f;
    }

    st.nx_f  += rgh24_uv.y * w_in;
    st.ny_f  += rgh24_uv.x * w_in;
    st.rgh_f += aniso_xy.x * w_in;
    st.m6115 += aniso_xy.y * w_in;
    st.cm_u  |= (l56_68.y >> 27u) & 1u;

    // Beer-Lambert extinction lut[8] / lut[12]
    uint3 l12_u = uint3(raw_load1(v_lut, lut_base + 12u), raw_load1(v_lut, lut_base + 88u), raw_load1(v_lut, lut_base + 164u));
    uint  l8_0  = raw_load1(v_lut, lut_base + 8u);
    float ndot  = max(0.0001f, abs(dot(q_tc4, normalize(q_tc3))));
    float c_sel = (f16tof32(l12_u.y) > 0.0f) ? (1.0f / ndot) : ndot;
    float d_max = max(0.0f, f16tof32(l12_u.z >> 16u));
    float ext_d = max(0.0f, abs(f16tof32(l12_u.y)) * (min(f16tof32(l12_u.y >> 16u), c_sel * d_max) - d_max) + d_max);
    float3 ext_k = float3(f16tof32(l8_0), f16tof32(l8_0 >> 16u), f16tof32(l12_u.z));
    float3 layer_ext = 1.0f + (exp2(-1.442695f * ext_d * ext_k) - 1.0f) * w_in;
    st.ext3 = is_h4 ? lerp(st.ext3, exp2(-1.442695f * ext_d * ext_k), w_in) : layer_ext;

    // lut[72] detail color & scatter
    float w_det = k_ext * 0.00392156886f * float(l72 & 255u);
    float3 alb_out_c = layer_alb;
    if (w_det > 0.01f) {
        float3 sqrt_c = sqrt(max(0.0f, layer_alb));
        float  l72_s  = float((l72 >> 8u) & 255u) * 0.00392156886f;
        float3 l32_c  = unpack_u8x3(l32_u) * 0.00392156886f;
        float3 target_c = ((surf_flg & 16u) != 0u) ? l32_c : sqrt_c;
        st.det_c += target_c * w_det;
        st.det_s  = float((l72 >> 16u) & 255u) * 0.00784313772f - 1.0f;
        st.flag_8 = 8u;
        alb_out_c = layer_alb * l72_s;
    }
    float w_det_alb = w_in * (1.0f - fg_cm_in);
    st.alb_f = prev_alb + w_det_alb * alb_out_c;

    // lut[68] clearcoat IOR & coat_z & specular mask bit
    uint s68 = l56_68.w;
    st.coat_ior += (float(s68 & 255u) * 0.0117647059f - st.coat_ior) * k_cc;
    st.lut_z    += float((s68 >> 8u) & 255u) * (0.0117647059f * k_cc);
    st.spec_b    = s68 >> 24u;
    if ((s68 >> 24u) != 0u) {
        st.mask_w = ao_m;
    }
    if (((surf_flg >> 13u) & 1u) == 1u) {
        st.ao_64 += 0.00392156886f * w_in * float(l56_68.z >> 24u);
        st.sid_out = sid_rel;
    }
}

PSOutput main(PSInput input) {
    // Hoist ALL screen-space UV gradients BEFORE any divergent control flow
    float2 tc0xy = input.tc0.xy;
    float2 tc0zw = input.tc0.zw;
    float2 tc1   = input.tc1;
    float2 tc2   = input.tc2;

    float2 ddx_tc0xy = ddx(tc0xy);
    float2 ddy_tc0xy = ddy(tc0xy);
    float2 ddx_tc0zw = ddx(tc0zw);
    float2 ddy_tc0zw = ddy(tc0zw);
    float2 ddx_tc1   = ddx(tc1);
    float2 ddy_tc1   = ddy(tc1);
    float2 ddx_tc2   = ddx(tc2);
    float2 ddy_tc2   = ddy(tc2);

    uint tbl0    = ud[2].x;
    uint tbl1    = ud[2].y;
    uint tbl2    = ud[2].z;
    uint mat_off = ud[3].z;

    RawView v_obj       = make_raw(tbl0, 2848u);
    RawView v_inst      = make_raw(tbl1, 64u);
    RawView v_feat      = make_raw(tbl1, 320u);
    RawView v_mat_tex   = make_raw(tbl0, 2752u);
    RawView v_cbz       = make_cbv(tbl2, 0u);
    RawView v_layers    = make_raw(tbl1, 96u);
    RawView v_layer_tbl = make_raw(tbl0, 1472u);
    RawView v_obj_flags = make_raw(tbl0, 448u);
    RawView v_idx_off   = make_raw(tbl1, 256u);
    RawView v_surf      = make_raw(tbl0, 2720u);
    RawView v_mat       = make_raw(tbl0, 2560u);
    RawView v_lut       = make_raw(tbl0, 1344u);
    RawView v_cam       = make_raw(tbl1, 128u);
    RawView v_rain      = make_raw(tbl0, 1760u);
    RawView v_tire      = make_raw(tbl0, 1600u);
    RawView v_frame     = make_raw(tbl1, 192u);
    RawView v_exp       = make_raw(tbl0, 1312u);

    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s71 = SamplerDescriptorHeap[71];
    SamplerState s75 = SamplerDescriptorHeap[75];

    uint inst_idx   = raw_load1(v_inst, 20u);
    uint obj_base   = inst_idx * 48u;
    uint obj_word12 = raw_load1(v_obj, obj_base + 12u);
    uint obj_word36 = raw_load1(v_obj, obj_base + 36u);
    uint obj_id     = obj_word12 >> 16u;
    uint mat_idx    = obj_word36 >> 16u;
    uint mat_base   = mat_idx * 1580u;

    uint  feat   = raw_load1(v_feat, 0u);
    uint4 cbz0   = cbv_load4(v_cbz, 0u);
    uint4 cbz16  = cbv_load4(v_cbz, 16u);
    uint4 cbz208 = cbv_load4(v_cbz, 208u);
    uint4 cbz240 = cbv_load4(v_cbz, 240u);
    uint4 cbz336 = cbv_load4(v_cbz, 336u);

    float cbz0_z    = asfloat(cbz0.z);
    float cbz0_w    = asfloat(cbz0.w);
    bool  use_zw    = (asfloat(cbz16.y) == 1.0f);
    float2 uv_entry  = use_zw ? tc0zw : tc0xy;
    float2 ddx_entry = use_zw ? ddx_tc0zw : ddx_tc0xy;
    float2 ddy_entry = use_zw ? ddy_tc0zw : ddy_tc0xy;

    // Material texture handles (coalesced)
    uint  tex_wet_id   = raw_load1(v_mat_tex, 0u);
    uint2 tex_tri_ids  = raw_load2(v_mat_tex, mat_off + 12u);
    uint  tex_686_id   = raw_load1(v_mat_tex, mat_off + 20u);
    uint4 tex_32_ids   = raw_load4(v_mat_tex, mat_off + 32u); // .x=261, .y=687, .z=262
    uint2 tex_48_ids   = raw_load2(v_mat_tex, mat_off + 48u); // .x=229, .y=263
    uint  tex_688_id   = raw_load1(v_mat_tex, mat_off + 60u);
    uint  tex_264_id   = raw_load1(v_mat_tex, mat_off + 68u);
    uint4 tex_72_ids   = raw_load4(v_mat_tex, mat_off + 72u); // .x=689, .y=690, .w=691

    Texture2DArray<float4> tex_tri_arr  = heap_tex2darr(tex_tri_ids.x);
    Texture2DArray<float4> tex_tri_arr2 = heap_tex2darr(tex_tri_ids.y);
    Texture2DArray<float4> tex_261      = heap_tex2darr(tex_32_ids.x);

    float4 S_276 = heap_tex2d(tex_48_ids.x).SampleGrad(s75, uv_entry, ddx_entry, ddy_entry);
    float4 S_284 = heap_tex2d(tex_48_ids.y).SampleGrad(s67, uv_entry, ddx_entry, ddy_entry);
    float4 S_295 = heap_tex2d(tex_wet_id).SampleGrad(s75, uv_entry, ddx_entry, ddy_entry);
    float4 S_305 = heap_tex2d(tex_264_id).SampleGrad(s67, uv_entry, ddx_entry, ddy_entry);

    float2 coat_dir      = (saturate(S_276.xy - 0.001960784f) * 2.0f - 1.0f) * cbz0_w;
    float  coat_rgh      = saturate(1.0f - asfloat(cbz240.y) - S_284.w); // %681
    float  one_minus_305w = 1.0f - S_305.w;                              // %678

    uint col3_base_surf = input.col3 & 255u;
    uint layer_slot     = (input.col3 >> 8u) & 255u;
    uint idx_off        = raw_load1(v_idx_off, 1024u);
    uint base_surf_id   = idx_off + col3_base_surf;
    uint base_surf_byte = base_surf_id * 100u;
    float mat_scale_tbl = asfloat(raw_load1(v_mat, mat_base + 956u));

    // Quantized vertex attributes matching IR half-precision rounding
    float q_col1_x = quant_f16(input.col1.x);
    float q_col1_y = quant_f16(input.col1.y);
    float q_col1_z = quant_f16(input.col1.z);
    float q_col0_x = quant_f16(input.col0.x);
    float q_col0_y = quant_f16(input.col0.y);
    float q_col0_z = quant_f16(input.col0.z);
    float q_col0_w = quant_f16(input.col0.w);

    float3 q_tc3 = float3(quant_f16(input.tc3.x), quant_f16(input.tc3.y), quant_f16(input.tc3.z));
    float3 q_tc4 = float3(quant_f16(input.tc4.x), quant_f16(input.tc4.y), quant_f16(input.tc4.z));
    float4 q_tc5 = float4(quant_f16(input.tc5.x), quant_f16(input.tc5.y), quant_f16(input.tc5.z), quant_f16(input.tc5.w));
    float4 q_tc6 = float4(quant_f16(input.tc6.x), quant_f16(input.tc6.y), quant_f16(input.tc6.z), quant_f16(input.tc6.w));
    float3 q_tc7 = float3(quant_f16(input.tc7.x), quant_f16(input.tc7.y), quant_f16(input.tc7.z));
    float3 q_tc8  = float3(quant_f16(input.tc8.x), quant_f16(input.tc8.y), quant_f16(input.tc8.z));
    float3 q_tc13 = float3(quant_f16(input.tc13.x), quant_f16(input.tc13.y), quant_f16(input.tc13.z));

    // Hoisted Pass D & Rain UV quad derivatives in uniform control flow
    uint surf_20_u = raw_load1(v_surf, base_surf_byte + 20u);
    uint surf_36_u = raw_load1(v_surf, base_surf_byte + 36u);
    float det_s0 = f16tof32(surf_20_u) * mat_scale_tbl;
    float det_s1 = f16tof32(surf_36_u) * mat_scale_tbl;
    float2 uv_det0 = float2(
        det_s0 * tc0zw.x + float((surf_20_u >> 16u) & 255u) * 0.00392156886f,
        det_s0 * tc0zw.y + float(surf_20_u >> 24u) * 0.00392156886f
    );
    float2 uv_det1 = float2(
        det_s1 * tc0zw.x + float((surf_36_u >> 16u) & 255u) * 0.00392156886f,
        det_s1 * tc0zw.y + float(surf_36_u >> 24u) * 0.00392156886f
    );
    float2 uv_det1_q0 = QuadReadLaneAt(uv_det1, 0u);
    float2 uv_det1_q1 = QuadReadLaneAt(uv_det1, 1u);
    float2 uv_det1_q2 = QuadReadLaneAt(uv_det1, 2u);
    float2 uv_det1_duv = float2(
        max(abs(uv_det1_q1.x - uv_det1_q0.x), abs(uv_det1_q2.x - uv_det1_q0.x)),
        max(abs(uv_det1_q1.y - uv_det1_q0.y), abs(uv_det1_q2.y - uv_det1_q0.y))
    );
    float  uv_det1_len = length(uv_det1_duv);
    float2 ddx_uvdet0 = ddx_tc0zw * det_s0;
    float2 ddy_uvdet0 = ddy_tc0zw * det_s0;
    float2 ddx_uvdet1 = ddx_tc0zw * det_s1;
    float2 ddy_uvdet1 = ddy_tc0zw * det_s1;

    float2 uv_rain_p  = mat_scale_tbl * tc0zw + 256.0f;
    float2 uv_rain_q0 = QuadReadLaneAt(uv_rain_p, 0u);
    float2 uv_rain_q1 = QuadReadLaneAt(uv_rain_p, 1u);
    float2 uv_rain_q2 = QuadReadLaneAt(uv_rain_p, 2u);
    float  rain_ddx_sum = abs(uv_rain_q1.x - uv_rain_q0.x) + abs(uv_rain_q2.x - uv_rain_q0.x);
    float  rain_ddy_sum = abs(uv_rain_q1.y - uv_rain_q0.y) + abs(uv_rain_q2.y - uv_rain_q0.y);

    uint3 layer_hdr = raw_load3(v_layers, layer_slot * 16u);

    // =========================================================================
    // Pass A: Coat micro-normal
    // =========================================================================
    float2 coat_n_xy = 0.0f;
    float  coat_w_a  = 0.0f;
    if ((feat & 8192u) == 0u) {
        uint id_a1 = layer_hdr.z >> 16u;
        float2 an = 0.0f;
        if (id_a1 != 0u) {
            uint tb = id_a1 * 64u;
            uint t36 = raw_load1(v_layer_tbl, tb + 36u);
            if (t36 != 0u) {
                uint4 row  = raw_load4(v_layer_tbl, tb);
                float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
                float2 ddx_l, ddy_l;
                float2 luv = eval_layer_uv(row, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
                float4 s = heap_tex2d_nu(t36).SampleGrad(s64, luv, ddx_l, ddy_l);
                an = s.xy * 2.0f - 1.0f;
            }
        }
        uint id_a2 = layer_hdr.x >> 16u;
        if (id_a2 != 0u) {
            uint tb = id_a2 * 64u;
            uint t36 = raw_load1(v_layer_tbl, tb + 36u);
            if (t36 != 0u) {
                uint4 row  = raw_load4(v_layer_tbl, tb);
                float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
                float2 ddx_l, ddy_l;
                float2 luv = eval_layer_uv(row, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
                float4 s = heap_tex2d_nu(t36).SampleGrad(s64, luv, ddx_l, ddy_l);
                coat_n_xy = float2(an.y - 1.0f + s.y * 2.0f, an.x - 1.0f + s.x * 2.0f);
                coat_w_a  = s.x;
            } else {
                coat_n_xy = float2(an.y, an.x);
            }
        } else {
            coat_n_xy = float2(an.y, an.x);
        }
    }

    // =========================================================================
    // Pass B: Blend Weights
    // =========================================================================
    float p_b_w   = coat_w_a; // %1339
    float p_b_v1  = 0.0f;     // %1340
    float det_s_b = 0.0f;     // %1341
    float mat_w_b = 0.0f;     // %1342
    float blend_x = 0.0f;     // %1343

    if ((feat & 65556u) != 65556u) {
        uint w_slot = layer_hdr.y & 65535u;
        bool obj_bit17 = (raw_load1(v_obj_flags, (obj_id << 5u) | 24u) & 131072u) != 0u;
        bool surf_bit3 = obj_bit17 && (((raw_load1(v_surf, base_surf_byte + 48u) >> 3u) & 1u) == 1u);
        float s891_mul = surf_bit3 ? 0.0f : 1.0f;
        float m484 = asfloat(raw_load1(v_mat, mat_base + 484u)) * mat_scale_tbl;
        float4 S_891 = heap_tex2d(tex_72_ids.x).SampleGrad(s67, tc0zw * m484, ddx_tc0zw * m484, ddy_tc0zw * m484);

        float3 S_933 = 0.0f;
        if ((feat & 65536u) == 0u) {
            float m488 = asfloat(raw_load1(v_mat, mat_base + 488u)) * mat_scale_tbl;
            S_933 = heap_tex2d(tex_32_ids.y).SampleGrad(s67, tc1 * m488, ddx_tc1 * m488, ddy_tc1 * m488).rgb;
        }
        float3 S_952 = 0.0f;
        if ((feat & 4u) == 0u) {
            S_952 = heap_tex2d(tex_686_id).SampleGrad(s67, tc2, ddx_tc2, ddy_tc2).rgb;
        }

        float4 m496 = asfloat(raw_load4(v_mat, mat_base + 496u));
        float4 m512 = asfloat(raw_load4(v_mat, mat_base + 512u));
        float4 m528 = asfloat(raw_load4(v_mat, mat_base + 528u));
        float4 m392 = asfloat(raw_load4(v_mat, mat_base + 392u));
        float4 m828 = asfloat(raw_load4(v_mat, mat_base + 828u));
        float4 m844 = asfloat(raw_load4(v_mat, mat_base + 844u));
        float  m352 = asfloat(raw_load1(v_mat, mat_base + 352u));

        float e0 = eval_smooth_zone(q_col1_x, m528.x, m528.y);
        float e1 = eval_smooth_zone(q_col1_x, m496.x, m496.y);
        float e2 = eval_smooth_zone(q_col1_x, m512.x, m512.y);
        float e3 = eval_smooth_zone(q_col1_x, m512.z, m512.w);

        float p0 = exp2(log2(e0) * m828.y) * S_891.x * m828.x;
        float p1 = exp2(log2(e1) * m844.w) * S_891.z * m844.z;
        float p2 = exp2(log2(e2) * m828.w) * S_891.y * m828.z;
        float p3 = exp2(log2(e3) * m844.y) * S_891.z * m844.x;

        float q_max0 = max(m392.x * p0, m352 * (S_891.x * s891_mul));
        float f_1100 = m392.w * p1;
        float f_1103 = m392.y * p2;
        float f_1104 = m392.z * p3;

        float3 d12 = 0.0f;
        if ((feat & 65536u) == 0u) {
            d12 = float3(
                saturate((0.5f - q_col1_y) * 2.0f) * (S_933.x - 0.5f),
                saturate((q_col1_y - 0.75f) * 4.0f) * (S_933.y - 0.5f),
                saturate((q_col1_y - 0.5f) * 2.0f) * (S_933.z - 0.5f)
            );
        }
        float d34_a = 0.0f, d34_b = 0.0f;
        if ((feat & 4u) == 0u) {
            uint2 m736 = raw_load2(v_mat, mat_base + 736u);
            float s_a = (m736.x == 2u) ? S_952.z : ((m736.x == 1u) ? S_952.y : S_952.x);
            float s_b = (m736.y == 2u) ? S_952.z : ((m736.y == 1u) ? S_952.y : S_952.x);
            d34_a = (s_a - 0.5f) * saturate((q_col1_z - 0.5f) * 2.0f);
            d34_b = (s_b - 0.5f) * saturate((0.5f - q_col1_z) * 2.0f);
        }
        float  m552 = asfloat(raw_load1(v_mat, mat_base + 552u));
        float4 m412 = asfloat(raw_load4(v_mat, mat_base + 412u));
        float2 m440 = asfloat(raw_load2(v_mat, mat_base + 440u));
        float  wet_rim = saturate(((1.0f - S_295.y) * q_col1_z - m552) / (1.0f - m552));

        float w_sum = max(max(q_max0, m440.y * wet_rim), max(f_1103, f_1104));
        w_sum += m412.x * d34_a + m440.x * d34_b + m412.y * d12.x + m412.z * d12.y + m412.w * d12.z;
        float w_sat = saturate(w_sum);

        if ((feat & 131072u) == 0u && w_slot != 0u) {
            uint tb = w_slot * 64u;
            uint t36 = raw_load1(v_layer_tbl, tb + 36u);
            if (t36 != 0u) {
                uint4  r0   = raw_load4(v_layer_tbl, tb);
                float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
                float2 ddx_l, ddy_l;
                float2 luv = eval_layer_uv(r0, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
                float sx = heap_tex2d_nu(t36).SampleGrad(s64, luv, ddx_l, ddy_l).x;
                w_sat = saturate(w_sat - 1.0f + sx * 2.0f);
            }
        }
        float2 m700 = asfloat(raw_load2(v_mat, mat_base + 700u));
        float m_mx  = max(w_sat, f_1100);
        float m_mix = (m700.y - m700.x) * m_mx + m700.x;
        p_b_w   = f_1100;
        p_b_v1  = d34_a;
        det_s_b = m528.z * f_1100;
        mat_w_b = m528.z * m_mix;
        blend_x = q_col1_x - m512.x;
    }

    // =========================================================================
    // Pass C: Secondary coat/bump mask
    // =========================================================================
    float2 coat_n_xy_c = coat_n_xy;
    float p_c_w = p_b_w;
    float c_m1 = 0.0f, c_m2 = 0.0f;
    if ((feat & 16384u) == 0u) {
        uint id_c = layer_hdr.y >> 16u;
        if (id_c != 0u) {
            uint tb = id_c * 64u;
            uint t36 = raw_load1(v_layer_tbl, tb + 36u);
            if (t36 != 0u) {
                uint4  row  = raw_load4(v_layer_tbl, tb);
                float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
                float2 ddx_l, ddy_l;
                float2 luv = eval_layer_uv(row, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
                float4 s = heap_tex2d_nu(t36).SampleGrad(s64, luv, ddx_l, ddy_l);
                c_m2 = saturate((s.z - 0.5f) * 2.0f);
                c_m1 = saturate(s.z * 2.0f);
                if (c_m2 > 0.1f && c_m2 < 0.9f) {
                    coat_n_xy_c = float2(coat_n_xy.x + s.y * 2.0f - 1.0f, coat_n_xy.y + s.x * 2.0f - 1.0f);
                }
                p_c_w = s.x;
            }
        }
    }
    (void)c_m1;

    // =========================================================================
    // Pass D & E: Base Surface Detail & Micro Overlay
    // =========================================================================
    float2 nrm_g       = coat_n_xy_c; // %2119 (x), %2120 (y)
    bool has_cbz208y   = (asfloat(cbz208.y) != 0.0f);
    float2 v_nrm1565   = has_cbz208y ? coat_dir : float2(0.0f, 0.0f); // (%2121, %2122)
    float  ao_d        = 0.0f;        // %2123
    float  albedo_mask = input.col0.x; // %2124
    float  spec_e_w    = 0.0f;        // %2125
    float  c_m2_d      = c_m2;        // %2126
    float  v_2127      = blend_x;     // %2127
    float  d_col0w     = 0.0f;        // %2128
    float  d_s24x0     = 0.0f;        // %2129
    float  d_pow_r     = 0.0f;        // %2130
    float  d_mat_w     = 0.0f;        // %2131
    float3 d_inv_s     = 0.0f;        // %2132..2134

    float3 vc0_s = float3(q_col0_x, q_col0_y, q_col0_z) * 0.00392156886f;

    if ((feat & 512u) == 0u) {
        uint surf_48 = raw_load1(v_surf, base_surf_byte + 48u);
        if ((surf_48 & 1u) != 0u && mat_w_b < 1.0f) {
            uint4 s24    = raw_load4(v_surf, base_surf_byte + 24u);
            uint2 s64_xy = raw_load2(v_surf, base_surf_byte + 64u);
            uint4 s80_xyz = raw_load4(v_surf, base_surf_byte + 80u);
            uint  s52_u  = raw_load1(v_surf, base_surf_byte + 52u);

            float3 S_1682 = heap_tex2d(tex_32_ids.z).SampleGrad(s67, uv_det1, ddx_uvdet1, ddy_uvdet1).rgb;

            float3 s24x_u = unpack_u8x3(s24.x);
            float3 s24y_u = unpack_u8x3(s24.y);
            float3 s24z_u = unpack_u8x3(s24.z);
            float3 pw_den = max(0.001f, s24z_u * s24z_u * 0.00153787f);
            float3 pw     = 100.0f / pw_den;
            float3 rgb_s  = saturate(vc0_s * (s24x_u * S_1682 + s24y_u));
            float3 s_exp  = saturate(exp2(log2(rgb_s) * pw));
            float  s_lum  = saturate(dot(s_exp, 1.0f));

            float4 s64x = float4(unpack_u8x4(s64_xy.x));
            float4 s64y = float4(unpack_u8x4(s64_xy.y));
            float4 s80x = float4(unpack_u8x4(s80_xyz.x));
            float4 s80y = float4(unpack_u8x4(s80_xyz.y));
            float4 s80z = float4(unpack_u8x4(s80_xyz.z));

            float s52_f = f16tof32(s52_u);
            float g_c  = saturate(((s_exp.y - s64y.x * 0.00392156886f) * 255.0f) / s64y.y);
            float r_c  = saturate(((s_exp.x - s64x.x * 0.00392156886f) * 255.0f) / s64x.y);
            float b_c  = saturate(((s_exp.z - s64y.z * 0.00392156886f) * 255.0f) / s64y.w);
            float m_c0 = saturate((s52_f * S_295.z - s64x.z * 0.00392156886f) * (255.0f / s64x.w));
            float m_d  = saturate(max(c_m2, saturate(m_c0 + saturate(r_c + g_c + b_c))));

            float p1_a = saturate(((s_exp.x - s80x.x * 0.00392156886f) * 255.0f) / s80x.y);
            float p1_b = saturate(((s_exp.y - s80y.x * 0.00392156886f) * 255.0f) / s80y.y);
            float p1_c = saturate(((s_exp.z - s80y.z * 0.00392156886f) * 255.0f) / s80y.w);
            float p1_m = saturate((s52_f * S_295.z - s80x.z * 0.00392156886f) * (255.0f / s80x.w));
            float p1_w = max(saturate(p1_a + p1_b + p1_c), p1_m);

            float m544 = asfloat(raw_load1(v_mat, mat_base + 544u));
            c_m2_d      = m_d;
            d_mat_w     = saturate(m544 * m_d);
            ao_d        = 0.0f;
            spec_e_w    = p1_w;
            albedo_mask = s24y_u.x;
            v_2127      = asfloat(surf_48);
            d_col0w     = vc0_s.z;
            d_s24x0     = s24x_u.x;
            d_pow_r     = pw.x;
            d_inv_s     = float3(255.0f / s80y.y, 255.0f / s80x.y, 255.0f / s80x.w);

            if (s_lum != 0.0f && (surf_48 & 131072u) == 0u) {
                float4 S_1936 = heap_tex2d(tex_32_ids.z).SampleGrad(s67, uv_det1 + float2(uv_det1_len, 0.0f), ddx_uvdet1, ddy_uvdet1);
                float4 S_1942 = heap_tex2d(tex_32_ids.z).SampleGrad(s67, uv_det1 + float2(0.0f, uv_det1_len), ddx_uvdet1, ddy_uvdet1);
                uint s40_u = raw_load1(v_surf, base_surf_byte + 40u);
                float2 s40_b = float2(float((s40_u >> 16u) & 255u), float(s40_u >> 24u));
                float s40_inv = 255.0f / (s40_b.y - s40_b.x);
                float s40_str = f16tof32(s40_u);

                float3 exp_u = saturate(exp2(log2(saturate(vc0_s * (s24x_u * S_1936.rgb + s24y_u))) * pw));
                float3 exp_v = saturate(exp2(log2(saturate(vc0_s * (s24x_u * S_1942.rgb + s24y_u))) * pw));
                float h0 = saturate((s_lum - s40_b.x * 0.00392156886f) * s40_inv);
                float hu = saturate((saturate(dot(exp_u, 1.0f)) - s40_b.x * 0.00392156886f) * s40_inv);
                float hv = saturate((saturate(dot(exp_v, 1.0f)) - s40_b.x * 0.00392156886f) * s40_inv);
                float inv_duv = 1.0f / (uv_det1_len + 0.0001f);
                float dh_u = (hu - h0) * (0.01f * inv_duv);
                float dh_v = (hv - h0) * (0.01f * inv_duv);

                v_nrm1565 = (has_cbz208y ? coat_dir : float2(0.0f, 0.0f)) + float2(dh_u, dh_v) * s40_str;
                nrm_g = float2(coat_n_xy_c.x + dh_v * s40_str, coat_n_xy_c.y + dh_u * s40_str);
                albedo_mask = saturate(exp_u.x + exp_u.y);
                ao_d = -s40_str * saturate((s_lum - s40_b.x * 0.00392156886f) * s40_inv);
            }
        }
    }

    float e_c_m2  = c_m2_d;
    float e_out_w = 0.0f;
    float e_pow_r = d_pow_r;
    float e_c0w   = d_col0w;
    float e_rem_w = 1.0f - c_m2_d;
    if ((feat & 256u) == 0u) {
        uint surf_48 = raw_load1(v_surf, base_surf_byte + 48u);
        if ((surf_48 & 1u) != 0u && d_mat_w < 1.0f) {
            bool use_det_tex = ((surf_48 >> 1u) & 1u) == 1u;
            uint4 s8 = raw_load4(v_surf, base_surf_byte + 8u);
            uint  s72_u = raw_load1(v_surf, base_surf_byte + 72u);
            float4 S_e = use_det_tex
                ? heap_tex2d(tex_32_ids.z).SampleGrad(s67, uv_det1, ddx_uvdet1, ddy_uvdet1)
                : heap_tex2d(tex_72_ids.y).SampleGrad(s67, uv_det0, ddx_uvdet0, ddy_uvdet0);

            float3 s8x = unpack_u8x3(s8.x), s8y = unpack_u8x3(s8.y), s8z = unpack_u8x3(s8.z);
            float3 e_pw = 100.0f / max(0.001f, s8z * s8z * 0.00153787f);
            float2 c_in_g = float2(p_b_v1, p_c_w) * 0.00392156886f;
            float  er = saturate(q_col0_x - (p_b_v1 + p_c_w) * 0.00392156886f * float((s72_u >> 16u) & 255u));
            float  r_e = saturate((s8x.x * S_e.x + s8y.x) * 0.00392156886f * er);
            float  g_e = saturate((s8x.y * S_e.y + s8y.y) * c_in_g.x);
            float  b_e = saturate((s8x.z * S_e.z + s8y.z) * c_in_g.y);
            float3 ee = saturate(exp2(log2(float3(r_e, g_e, b_e)) * e_pw));
            e_c_m2 = max(c_m2_d, saturate(dot(ee, 1.0f)));
            float m548 = asfloat(raw_load1(v_mat, mat_base + 548u));
            e_out_w = m548 * ((1.0f - d_mat_w) * saturate((e_c_m2 - float(s72_u & 255u) * 0.00392156886f) * (255.0f / float((s72_u >> 8u) & 255u))));
            e_pow_r = e_pw.z;
            e_c0w   = S_e.z;
            e_rem_w = (1.0f - c_m2_d) - e_out_w;
        }
    }
    (void)albedo_mask; (void)v_2127; (void)d_s24x0; (void)e_c0w; (void)d_inv_s;

    // =========================================================================
    // Pass F & G: Overlay Decals 0 & 1 (`L2353..L4578`)
    // =========================================================================
    float  fg_cz   = 0.0f, fg_uout = 0.0f, fg_cy = 0.0f, fg_cx = 0.0f;
    float  fg_ao   = S_305.z, fg_nx = nrm_g.x, fg_ny = nrm_g.y;
    float2 fg_cnrm = v_nrm1565;
    float  fg_pao  = ao_d;
    float  fg_rem  = e_rem_w, fg_k = 1.0f, fg_spec = e_pow_r;
    float  fg_det  = det_s_b, fg_cm2 = c_m2_d, fg_out = e_out_w;
    float  fg_wet0 = 0.0f, fg_wet1 = 0.0f;
    float3 fg_tint = 0.0f;

    if ((feat & 4096u) == 0u) {
        uint d0_id = layer_hdr.z & 65535u;
        float f_k2 = e_rem_w, f_ao_w = 1.0f;
        if (d0_id != 0u) {
            uint tb = d0_id * 64u;
            uint4  r0   = raw_load4(v_layer_tbl, tb);
            float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
            float2 ddx_l, ddy_l;
            float2 uv0 = eval_layer_uv(r0, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
            if (uv0.x > 0.0f && uv0.x < 1.0f && uv0.y > 0.0f && uv0.y < 1.0f) {
                uint t36 = raw_load1(v_layer_tbl, tb + 36u);
                if (t36 != 0u) {
                    float4 s0 = heap_tex2d_nu(t36).SampleGrad(s71, uv0, ddx_l, ddy_l);
                    float f48 = asfloat(raw_load1(v_layer_tbl, tb + 48u));
                    float4 lt1 = asfloat(raw_load4(v_layer_tbl, tb + 16u));
                    uint lt2x  = raw_load1(v_layer_tbl, tb + 32u);
                    if (f48 != 0.0f) {
                        uint4 lt1_u = asuint(lt1);
                        float3 sc   = s0.xyz * 0.00392156886f;
                        float3 ma   = float3(float(lt1_u.y >> 24u), float(lt1_u.z >> 24u), float(lt1_u.w >> 24u)) * 0.00392156886f;
                        float3 m0   = unpack_u8x3(lt1_u.y) * (sc.x * ma.x);
                        float3 m1   = unpack_u8x3(lt1_u.z) * (sc.y * ma.y);
                        float3 m2   = unpack_u8x3(lt1_u.w) * (sc.z * ma.z);
                        float3 c_sum = m0 + m1 + m2;
                        float  s_sum = s0.x * ma.x + s0.y * ma.y + s0.z * ma.z;
                        float3 lt1x = unpack_u8x3(lt1_u.x);
                        float  k_ao = s0.x * ma.x * lt1x.x + s0.y * ma.y * lt1x.y + s0.z * ma.z * lt1x.z;
                        float3 lt2v = unpack_u8x3(lt2x) * 0.00392156886f;
                        float3 col_f = (m0 * lt2v.x + m1 * lt2v.y + m2 * lt2v.z) * (e_rem_w * s0.w);
                        fg_cx   = col_f.x; fg_cy = col_f.y; fg_cz = col_f.z;
                        fg_tint = float3(saturate(c_sum.x * s0.w), saturate(c_sum.y * s0.w), saturate(c_sum.z * s0.w));
                        fg_uout = (e_rem_w * 0.00392156886f) * (s0.w * k_ao);
                        f_k2    = e_rem_w * (1.0f - saturate(s_sum * s0.w));
                    } else {
                        uint  lt1x_u = asuint(lt1.x);
                        float3 sc_p = s0.xyz * s0.w;
                        float3 lt2v = unpack_u8x3(lt2x) * 0.00392156886f;
                        float  ao_p = float(lt1x_u & 255u) * 0.00392156886f;
                        float3 col_f = sc_p * lt2v * e_rem_w;
                        fg_cx   = col_f.x; fg_cy = col_f.y; fg_cz = col_f.z;
                        fg_tint = s0.w * float3(1.0f, 1.0f, 1.0f);
                        fg_uout = e_rem_w * s0.w * ao_p;
                        f_k2    = e_rem_w * (1.0f - s0.w);
                    }
                    f_ao_w = 1.0f - s0.w;
                    fg_rem = f_k2;
                }
            }
        }
        uint d1_id = layer_hdr.x & 65535u;
        if (d1_id != 0u) {
            uint tb = d1_id * 64u;
            uint4  r0   = raw_load4(v_layer_tbl, tb);
            float4 mrow = asfloat(raw_load4(v_layer_tbl, tb + 4u));
            float2 ddx_l, ddy_l;
            float2 uv1 = eval_layer_uv(r0, mrow, tc0xy, tc0zw, tc1, tc2, ddx_tc0xy, ddy_tc0xy, ddx_tc0zw, ddy_tc0zw, ddx_tc1, ddy_tc1, ddx_tc2, ddy_tc2, ddx_l, ddy_l);
            if (uv1.x > 0.0f && uv1.x < 1.0f && uv1.y > 0.0f && uv1.y < 1.0f) {
                uint t36 = raw_load1(v_layer_tbl, tb + 36u);
                if (t36 != 0u) {
                    float4 s1 = heap_tex2d_nu(t36).SampleGrad(s71, uv1, ddx_l, ddy_l);
                    float  str = f16tof32(asuint(mrow.w) >> 16u);
                    float2 n1  = (s1.xy * 2.0f - 1.0f) * str;
                    fg_pao += str * (s1.z - 0.5f);
                    fg_wet0 = str * n1.x;
                    fg_wet1 = str * n1.y;
                    if (((raw_load1(v_lut, base_surf_id * 3u * 76u + 36u) >> 7u) & 1u) == 1u) {
                        fg_nx   += n1.y;
                        fg_ny   += n1.x;
                        fg_cnrm += n1;
                    }
                }
            }
        }
        (void)f_k2; (void)f_ao_w;
    }

    // =========================================================================
    // Pass H: Surface Weight Sorting & Blending (`L4593..L4712`)
    // =========================================================================
    float h_w0 = 1.0f - fg_det - fg_out, h_w1 = fg_det;
    uint  h_s0 = col3_base_surf, h_s1 = col3_base_surf;
    float h_v0 = 0.5f, h_v2 = S_305.x, h_v1 = 0.0f, h_ao0 = asfloat(cbz208.x);
    uint  h_flg = 0u;

    if ((feat & 2048u) == 0u) {
        uint f4_hi = layer_hdr.z >> 16u;
        uint tb1   = (layer_hdr.x & 65535u) != 0u ? (layer_hdr.x & 65535u) * 64u : 0u;
        if (tb1 != 0u) {
            uint t44 = raw_load1(v_layer_tbl, tb1 + 44u);
            if (t44 != 0u) {
                uint   ut   = raw_load1(v_layer_tbl, tb1) & 255u;
                float  sc56 = asfloat(raw_load1(v_layer_tbl, tb1 + 56u));
                float  bmul = exp2(asfloat(raw_load1(v_mat, mat_base + 212u)));
                float2 uv_b = (ut == 1u) ? tc0xy : ((ut == 2u) ? tc0zw : tc1);
                float2 dx_b = ((ut == 1u) ? ddx_tc0xy : ((ut == 2u) ? ddx_tc0zw : ddx_tc1)) * (sc56 * bmul);
                float2 dy_b = ((ut == 1u) ? ddy_tc0xy : ((ut == 2u) ? ddy_tc0zw : ddy_tc1)) * (sc56 * bmul);
                float4 m0   = heap_tex2d_nu(t44).SampleGrad(s67, uv_b * sc56, dx_b, dy_b);

                uint4 lt1     = raw_load4(v_layer_tbl, tb1 + 16u);
                uint  s_base1 = raw_load1(v_layer_tbl, tb1 + 32u) - idx_off;
                uint  m_idx0  = uint(m0.z * 16.0f);
                uint  m_bit0  = 1u << (m_idx0 & 31u);
                uint  m_bit0h = 1u << ((16u + m_idx0) & 31u);

                float e_m0   = ((lt1.y & m_bit0) != 0u) ? saturate((m0.x - 0.1f) * 2.5f) : (((lt1.w & m_bit0h) != 0u) ? 1.0f : 0.0f);
                uint  sid0   = s_base1 + m_idx0;
                float w1_0   = fg_rem * e_m0;
                float rem_w0 = fg_rem - w1_0;
                float v1_0   = ((raw_load1(v_layer_tbl, tb1 + 36u) != 0u) && ((lt1.x & m_bit0) != 0u)) ? saturate((m0.x - 0.52f) * 2.084f) : 0.0f;

                float v2_0 = m0.y;
                uint  sw0  = raw_load1(v_surf, (idx_off + sid0) * 100u + 48u);
                if ((sw0 & 128u) == 0u && ((sw0 >> 6u) & 1u) == 1u) {
                    uint   lut_i = sid0 + idx_off;
                    uint   w_l8  = raw_load1(v_lut, lut_i * 228u + 8u);
                    float3 c_l8  = unpack_u8x3(w_l8) * 0.007874016f - 1.0f;
                    float4 c_off = asfloat(cbv_load4(v_cam, 0u));
                    float  d_l   = dot(input.tc10 + c_off.xyz, c_l8);
                    uint   l8bw  = raw_load1(v_lut, (lut_i * 3u + 1u) * 76u + 8u);
                    v2_0 = saturate(d_l * f16tof32(l8bw) + f16tof32(l8bw >> 16u));
                }

                uint t40 = raw_load1(v_layer_tbl, tb1 + 40u);
                uint tb0 = (f4_hi != 0u) ? (f4_hi * 64u) : tb1;
                if (t40 != 0u) {
                    uint   ut2   = raw_load1(v_layer_tbl, tb0) & 255u;
                    float  sc52  = asfloat(raw_load1(v_layer_tbl, tb0 + 52u));
                    float2 uv_b2 = (ut2 == 1u) ? tc0xy : ((ut2 == 2u) ? tc0zw : tc1);
                    float2 dx_b2 = ((ut2 == 1u) ? ddx_tc0xy : ((ut2 == 2u) ? ddx_tc0zw : ddx_tc1)) * (sc52 * bmul);
                    float2 dy_b2 = ((ut2 == 1u) ? ddy_tc0xy : ((ut2 == 2u) ? ddy_tc0zw : ddy_tc1)) * (sc52 * bmul);
                    float4 m1    = heap_tex2d_nu(t40).SampleGrad(s67, uv_b2 * sc52, dx_b2, dy_b2);

                    uint  m_idx1  = uint(m1.z * 16.0f);
                    uint  m_bit1  = 1u << (m_idx1 & 31u);
                    uint  m_bit1h = 1u << ((16u + m_idx1) & 31u);
                    uint  sid1    = (raw_load1(v_layer_tbl, tb0 + 32u) - idx_off) + m_idx1;
                    uint4 lt1_0   = raw_load4(v_layer_tbl, tb0 + 16u);
                    float raw_e   = ((lt1_0.y & m_bit1) != 0u) ? saturate((m1.x - 0.1f) * 2.5f) : (((lt1_0.w & m_bit1h) != 0u) ? 1.0f : 0.0f);
                    float e_m1    = saturate(raw_e - w1_0);
                    float m_v1    = ((lt1_0.x & m_bit1) != 0u) ? max(saturate((m1.x - 0.52f) * 2.084f) - v1_0, 0.0f) : 0.0f;

                    float new_w1  = rem_w0 * e_m1;
                    float new_rem = rem_w0 - new_w1;

                    float v2_1 = m1.y;
                    uint  sw1  = raw_load1(v_surf, (idx_off + sid1) * 100u + 48u);
                    if ((sw1 & 128u) == 0u && ((sw1 >> 6u) & 1u) == 1u) {
                        uint   lut_i = sid1 + idx_off;
                        uint   w_l8  = raw_load1(v_lut, lut_i * 228u + 8u);
                        float3 c_l8  = unpack_u8x3(w_l8) * 0.007874016f - 1.0f;
                        float4 c_off = asfloat(cbv_load4(v_cam, 0u));
                        float  d_l   = dot(input.tc10 + c_off.xyz, c_l8);
                        uint   l8bw  = raw_load1(v_lut, (lut_i * 3u + 1u) * 76u + 8u);
                        v2_1 = saturate(d_l * f16tof32(l8bw) + f16tof32(l8bw >> 16u));
                    }

                    bool nw_gt = (new_w1 > w1_0);
                    if (new_rem > w1_0) {
                        h_w0 = max(new_w1, w1_0);
                        h_s1 = nw_gt ? sid1 : sid0;
                        h_v2 = nw_gt ? v2_1 : v2_0;
                        h_v1 = nw_gt ? m_v1 : v1_0;
                        h_w1 = new_rem; h_s0 = col3_base_surf; h_v0 = 0.5f; h_ao0 = asfloat(cbz208.x); h_flg = 0u;
                    } else {
                        h_s1 = sid0; h_v2 = v2_0; h_v1 = v1_0;
                        h_w1 = max(new_w1, w1_0);
                        h_w0 = nw_gt ? w1_0 : new_rem;
                        h_s0 = nw_gt ? sid1 : col3_base_surf;
                        h_v0 = nw_gt ? v2_1 : 0.5f;
                        h_ao0 = nw_gt ? m_v1 : asfloat(cbz208.x);
                        h_flg = nw_gt ? 1u : 0u;
                    }
                } else {
                    h_w0 = rem_w0; h_s0 = col3_base_surf;
                    h_w1 = w1_0;   h_s1 = sid0; h_v2 = v2_0; h_v1 = v1_0;
                }
            }
        }
    }
    (void)fg_k; (void)fg_spec;

    // =========================================================================
    // Pass H1..H4: Four Material PBR Layers
    // =========================================================================
    float  ph_nx       = fg_nx;
    float  ph_ny       = fg_ny;
    float3 ph_alb      = fg_tint;
    float  ph_rgh_bias = 0.0f;
    float  ph_ao       = 0.0f;

    if ((feat & 512u) == 0u && fg_det > 0.0f) {
        uint  lut2_off = (base_surf_id * 3u + 2u) * 76u;
        uint2 l20_xy   = raw_load2(v_lut, lut2_off + 20u);
        uint  l16      = raw_load1(v_lut, lut2_off + 16u);
        float4 S_261 = tex_261.SampleLevel(s64, float3(saturate(fg_uout + S_295.x), (float(l20_xy.x & 255u) + 0.5f) * 3.90625e-3f, float((l20_xy.x >> 8u) & 255u)), 0.0f);
        float2 d20 = float2(float((l20_xy.y >> 8u) & 255u) - float(l20_xy.y & 255u), float(l20_xy.y >> 24u) - float((l20_xy.y >> 16u) & 255u));
        float2 uv20 = float2(d20.x * S_305.x + float(l20_xy.y & 255u), d20.y * S_305.y + float((l20_xy.y >> 16u) & 255u));
        float3 b16 = unpack_u8x3(l16) * 0.00392156886f;
        float  w1_s = fg_det * 0.00392156886f;
        ph_nx += w1_s * uv20.x;
        ph_ny += w1_s * uv20.y;
        uint s56_w = raw_load1(v_surf, base_surf_byte + 56u);
        ph_rgh_bias = -0.03921569f * fg_det * float(s56_w >> 24u);
        ph_ao  = fg_det * spec_e_w;
        ph_alb += fg_det * ((S_261.rgb - b16) * spec_e_w + b16);
    }
    if ((feat & 256u) == 0u && fg_out > 0.0f) {
        uint  lut1_off = (base_surf_id * 3u + 1u) * 76u;
        uint2 l20_xy   = raw_load2(v_lut, lut1_off + 20u);
        uint  s76_u    = raw_load1(v_surf, base_surf_byte + 76u);
        float4 S_4810 = tex_261.SampleLevel(s64, float3(saturate((fg_uout - float(s76_u & 255u) * 0.00392156886f) * (255.0f / float((s76_u >> 8u) & 255u))), (float(l20_xy.x & 255u) + 0.5f) * 3.90625e-3f, float((l20_xy.x >> 8u) & 255u)), 0.0f);
        float2 d20 = float2(float((l20_xy.y >> 8u) & 255u) - float(l20_xy.y & 255u), float(l20_xy.y >> 24u) - float((l20_xy.y >> 16u) & 255u));
        float2 uv20 = float2(d20.x * S_305.x + float(l20_xy.y & 255u), d20.y * S_305.y + float((l20_xy.y >> 16u) & 255u));
        float  w2_s = fg_out * 0.00392156886f;
        uint s56_w = raw_load1(v_surf, base_surf_byte + 56u);
        ph_nx += w2_s * uv20.x;
        ph_ny += w2_s * uv20.y;
        ph_rgh_bias += -0.03921569f * fg_out * float(s56_w >> 24u);
        ph_alb += S_4810.rgb * fg_out;
    }

    HState hst;
    hst.col3     = float3(fg_cx, fg_cy, fg_cz);
    hst.fuzz_rgh = fg_uout;
    hst.nx_f     = ph_nx;
    hst.ny_f     = ph_ny;
    hst.det_c    = 0.0f;
    hst.ao_64    = 0.0f;
    hst.cm_u     = 0u;
    hst.coat_ior = 1.0f;
    hst.lut_z    = 0.0f;
    hst.mask_w   = 0.0f;
    hst.rgh_f    = ph_rgh_bias;
    hst.spec_b   = 0u;
    hst.spec4    = 0.0f;
    hst.alb_f    = ph_alb;
    hst.m6115    = 0.0f;
    hst.ext3     = 1.0f;
    hst.det_s    = cbz0_z;
    hst.flag_8   = 0u;
    hst.c_5581   = 0.0f;
    hst.pao      = ph_ao;
    hst.sid_out  = 0u;

    // Coalesced material thresholds at v_mat + 100..176
    float4 m100 = asfloat(raw_load4(v_mat, mat_base + 100u));
    float4 m108 = asfloat(raw_load4(v_mat, mat_base + 108u));
    float4 m128 = asfloat(raw_load4(v_mat, mat_base + 128u));
    float4 m136 = asfloat(raw_load4(v_mat, mat_base + 136u));
    float4 m156 = asfloat(raw_load4(v_mat, mat_base + 156u));
    float4 m164 = asfloat(raw_load4(v_mat, mat_base + 164u));

    if (h_w1 > 0.0f) {
        eval_h_material_layer(
            false, h_w1, h_s1, h_v2, fg_cm2, idx_off, mat_base, fg_det,
            S_305.xy, q_tc4, q_tc3, input.tc10, v_mat, v_surf, v_lut, tex_261, s64,
            m100, m108, m128, m136, m156, m164, hst);
    }
    if (h_w0 > 0.0f) {
        eval_h_material_layer(
            true, h_w0, h_s0, h_v0, hst.cm_u != 0u ? 1.0f : fg_cm2, idx_off, mat_base, fg_det,
            S_305.xy, q_tc4, q_tc3, input.tc10, v_mat, v_surf, v_lut, tex_261, s64,
            m100, m108, m128, m136, m156, m164, hst);
    }

    // =========================================================================
    // Pass I & J: Wetness Film, Hue/Sat & Albedo Darkening (`L8177..L8668`)
    // =========================================================================
    float3 ij_alb  = hst.alb_f;
    float  ij_rgh  = hst.rgh_f;
    float  ij_ao   = h_ao0;
    float3 ij_col3 = hst.c_5581;

    float4 wet_ctrl = 0.0f;
    if ((feat & 64u) == 0u) {
        uint   s92_u = raw_load1(v_surf, base_surf_byte + 92u);
        float  sc_w  = float(s92_u >> 24u) * 0.196078435f * mat_scale_tbl;
        float2 m76   = asfloat(raw_load2(v_mat, mat_base + 76u));
        float3 S_8225 = heap_tex2d(tex_72_ids.w).SampleGrad(s67, sc_w * tc0zw + m76, ddx_tc0zw * sc_w, ddy_tc0zw * sc_w).rgb;
        float2 m44   = asfloat(raw_load2(v_mat, mat_base + 44u));
        float3 w_sat = saturate(m44.y * (1.0f - m44.x * (1.0f - S_8225)));

        uint2 s0_xy  = raw_load2(v_surf, base_surf_byte);
        uint  s48_u  = raw_load1(v_surf, base_surf_byte + 48u);
        uint  s60_u  = raw_load1(v_surf, base_surf_byte + 60u);
        uint  s92_lo = raw_load1(v_surf, base_surf_byte + 92u);

        float  w_top = saturate(mad(float(s0_xy.x & 255u), q_col0_w, float((s0_xy.x >> 8u) & 255u)) * 0.00392156886f) * w_sat.y;
        float  w_mid = saturate(mad(float(s0_xy.y & 255u), q_col0_w, float((s0_xy.y >> 8u) & 255u)) * 0.00392156886f) * w_sat.y;
        float  w_bot = w_sat.x * 0.00392156886f * float((s92_lo >> 8u) & 255u);
        float  w_rim = w_sat.z * 0.00392156886f * float((s92_lo >> 16u) & 255u);

        float w_diff = saturate(mad(float((s60_u >> 8u) & 255u) * 0.00784313772f - 1.0f, w_bot, w_top)
                              + (float(s60_u >> 24u) * 0.00784313772f - 1.0f) * w_rim);
        float w_a    = saturate((((s48_u >> 18u) & 1u) != 0u ? w_bot : 0.0f)
                              + (((s48_u >> 21u) & 1u) != 0u ? w_rim : 0.0f)
                              + (((s48_u >> 24u) & 1u) != 0u ? w_mid : 0.0f)) * 0.0392156886f * float(s60_u & 255u);
        float w_b    = saturate((((s48_u >> 19u) & 1u) != 0u ? w_bot : 0.0f)
                              + (((s48_u >> 22u) & 1u) != 0u ? w_rim : 0.0f)
                              + (((s48_u >> 25u) & 1u) != 0u ? w_mid : 0.0f)) * 0.0392156886f * float((s60_u >> 16u) & 255u);
        float w_c    = saturate((((s48_u >> 20u) & 1u) != 0u ? w_bot : 0.0f)
                              + (((s48_u >> 23u) & 1u) != 0u ? w_rim : 0.0f)
                              + (((s48_u >> 26u) & 1u) != 0u ? w_mid : 0.0f));
        wet_ctrl = float4(w_diff, w_a, w_c, w_b);
    }

    // HSV porosity darkening & beer-lambert tint (`L8395..L8668`)
    float  c_mx    = max(ij_alb.x, max(ij_alb.y, ij_alb.z));
    float  c_mn    = min(ij_alb.x, min(ij_alb.y, ij_alb.z));
    float  c_md    = ij_alb.x + ij_alb.y + ij_alb.z - c_mx - c_mn;
    float  c_rng   = c_mx - c_mn;
    bool   r_gt_b  = ij_alb.x < ij_alb.z;
    bool   g_gt_m  = ij_alb.y < max(ij_alb.x, ij_alb.z);
    float  h_base  = g_gt_m ? (r_gt_b ? 0.666666687f : -0.666666687f) : (r_gt_b ? -1.0f : 0.0f);
    float  hue_a   = abs((c_md - c_mn) / (6.0f * c_rng + 1e-10f) + h_base);
    float  sat_c   = c_rng / (c_mx + 1e-10f);

    uint   s56_w   = raw_load1(v_surf, base_surf_byte + 56u);
    float  rgh_w   = saturate(hst.rgh_f - float(s56_w & 255u) * (0.00392156886f * h_w1 * wet_ctrl.y));
    float  ior_w   = saturate(hst.m6115 + float(s56_w & 255u) * (0.00392156886f * h_w1 * wet_ctrl.w));
    float  por_v   = saturate(float(((s56_w & 255u) * h_w1 + ((s56_w >> 8u) & 255u) * h_w0 + ((s56_w >> 16u) & 255u) * fg_out))
                              * (0.00392156886f * wet_ctrl.z) + (hst.rgh_f + wet_ctrl.y * 0.0f + h_w0 * 0.0f));
    float  por_rgh = saturate((dot(float3(float(s56_w & 255u), float((s56_w >> 8u) & 255u), float((s56_w >> 16u) & 255u)),
                                   float3(h_w1, h_w0, fg_out)) * 0.00392156886f) * wet_ctrl.z + (hst.rgh_f + wet_ctrl.y * 0.0f + h_w0 * 0.0f));

    float  film_w  = (1.0f - hst.pao) * ((S_295.y - 0.5f) * 2.0f + fg_out * 0.0f);
    float  v_val   = c_mx;
    float  sat_w   = sat_c;
    float  lut_w28 = 1.0f;
    if (film_w < 0.0f) {
        uint  l28_0 = raw_load1(v_lut, base_surf_id * 228u + 28u);
        uint  l28_1 = raw_load1(v_lut, (base_surf_id * 3u + 1u) * 76u + 28u);
        float f_a   = saturate(-film_w);
        float c28   = (float((l28_0 >> 16u) & 255u) * fg_out + float((l28_1 >> 16u) & 255u) * (h_w1 + h_w0));
        float film  = 1.0f - 0.00392156886f * c28 * f_a;
        sat_w = 1.0f - film * (1.0f - sat_c);
        v_val = film * c_mx;
        float b28   = 1.0f - 0.00392156886f * (float(l28_0 >> 24u) * fg_out + float(l28_1 >> 24u) * (h_w1 + h_w0)) * saturate(film);
        lut_w28 = b28;
        v_val   = b28 * (1.0f - sat_w);
        sat_w   = (1.0f - b28 * (1.0f - sat_w)) * 1.0f;
        float k_film = film * b28;
        // Exact HSV value & sat follow `L8527` (`%8578 = sat`, `%8579 = v`)
        float d28_0 = float((l28_0 >> 8u) & 255u);
        float d28_1 = float((l28_1 >> 8u) & 255u);
        if (abs(wet_ctrl.x) > 0.0f) {
            float k_h = wet_ctrl.x * 0.00392156886f * (d28_0 * fg_out + d28_1 * (h_w1 + h_w0));
            float h_att = 1.0f - 0.00392156886f * k_h;
            sat_w = k_h * 0.0f + sat_w;
            (void)h_att;
        }
        (void)k_film;
    }
    if (abs(wet_ctrl.x) > 0.0f) {
        uint  l28_0 = raw_load1(v_lut, base_surf_id * 228u + 28u);
        uint  l28_1 = raw_load1(v_lut, (base_surf_id * 3u + 1u) * 76u + 28u);
        float h_f   = 1.0f - (float((l28_0 >> 8u) & 255u) * h_w0 + float((l28_1 >> 8u) & 255u) * (h_w1 + fg_out)) * (0.00392156886f * 0.00392156886f * wet_ctrl.x * 255.0f);
        v_val *= saturate(h_f);
        sat_w  = 1.0f - saturate(h_f) * (1.0f - sat_w);
    }
    float3 rgb_hue = float3(
        saturate(2.0f - abs(hue_a * 6.0f - 2.0f)),
        saturate(2.0f - abs(hue_a * 6.0f - 4.0f)),
        saturate(abs(hue_a * 6.0f - 3.0f) - 1.0f)
    );
    ij_alb  = ((rgb_hue - 1.0f) * v_val + 1.0f) * sat_w;
    ij_rgh  = por_rgh;
    (void)por_v; (void)lut_w28; (void)ior_w;

    // =========================================================================
    // Pass K: Puddle & Rain-Drop Pool Accumulation (`L8670..L9392`)
    // =========================================================================
    float3 jk_alb  = ij_alb;
    float3 jk_det  = hst.det_c;
    float2 jk_dir  = coat_dir;
    float2 jk_nrm  = float2(fg_nx, fg_ny);
    float2 jk_cnrm = fg_cnrm;
    float  jk_pao  = fg_pao;
    float  jk_ao   = h_ao0;
    float  jk_rgh  = rgh_w;
    float  jk_spec = hst.m6115;
    float  jk_detm = ij_rgh;
    float3 jk_col3 = ij_col3;
    float  jk_ior  = hst.coat_ior;
    float  jk_lut  = hst.lut_z;
    float  jk_mask = hst.mask_w;
    float  jk_ao64 = hst.ao_64;
    uint   jk_mode = hst.flag_8;
    float  jk_dets = hst.det_s;
    float  jk_cm2  = fg_cm2;

    if ((feat & 4u) == 0u && (fg_det + h_w1) > 0.0f) {
        float w_max = max(fg_det, h_w1);
        float4 m272 = asfloat(raw_load4(v_mat, mat_base + 272u));
        float m272_w = saturate(m272.w);
        if (m272_w > 0.0f && (raw_load1(v_obj_flags, (obj_id << 5u) | 24u) & 131072u) != 0u && ((raw_load1(v_surf, base_surf_byte + 48u) >> 3u) & 1u) == 1u) {
            float4 m288 = asfloat(raw_load4(v_mat, mat_base + 288u));
            float pw_dist = saturate((1.0f - length(input.tc10 - m288.xyz) / m288.w) * 3.33333325f) * m272_w;
            if (pw_dist > 0.0f) {
                uint   m712   = raw_load1(v_mat, mat_base + 712u);
                float  m480   = asfloat(raw_load1(v_mat, mat_base + 480u)) * mat_scale_tbl;
                float  slice  = round(trunc((asfloat(cbz336.y) >= 0.0f) ? asfloat(cbz336.y) : float(m712)));
                float4 S_9186 = tex_tri_arr.SampleGrad(s75, float3(tc0zw * m480, slice), ddx_tc0zw * m480, ddy_tc0zw * m480);

                float3 m596   = asfloat(raw_load3(v_mat, mat_base + 596u)); // .x=scale, .y=min, .z=max
                float  k_pd   = saturate((pw_dist - m596.y) / (m596.z - m596.y));
                float2 n_pd   = (S_9186.xy * 2.0f - 1.0f) * m596.x;

                jk_detm  = saturate(jk_detm - pw_dist);
                jk_rgh   = lerp(jk_rgh, 0.0f, pw_dist);
                jk_det   = jk_det * (1.0f - pw_dist);
                jk_ao    = lerp(jk_ao, 1.0f, pw_dist);
                jk_col3  = lerp(jk_col3, m272.xyz, pw_dist);
                jk_nrm  += (n_pd * k_pd - jk_nrm) * pw_dist;

                float log_p  = log2(pw_dist);
                float att_pw = eval_pbr_att(log_p, asfloat(raw_load1(v_mat, mat_base + 116u)), asfloat(raw_load1(v_mat, mat_base + 144u)), raw_load1(v_mat, mat_base + 172u));
                uint  l72_1  = raw_load1(v_lut, (base_surf_id * 3u + 1u) * 76u + 72u);
                float w_p72  = att_pw * 0.00392156886f * float(l72_1 & 255u);
                if (w_p72 > 0.01f) {
                    uint  l32_1 = raw_load1(v_lut, (base_surf_id * 3u + 1u) * 76u + 32u);
                    float3 l32f = unpack_u8x3(l32_1) * 0.00392156886f;
                    bool  b_s4  = ((raw_load1(v_surf, base_surf_byte + 48u) >> 4u) & 1u) == 1u;
                    float3 sq_j = sqrt(max(0.0f, jk_col3));
                    jk_det  = hst.det_c + (b_s4 ? l32f : sq_j) * w_p72;
                    jk_col3 = jk_col3 * (float((l72_1 >> 8u) & 255u) * 0.00392156886f);
                    jk_dets = float((l72_1 >> 16u) & 255u) * 0.00784313772f - 1.0f;
                    jk_mode = 8u;
                }
            }
        }
        (void)w_max;
    }

    // =========================================================================
    // Pass M: Coat Micro-Normal Texture + 3-Level Voronoi Rain Ripples
    // =========================================================================
    float2 rain_n_xy = 0.0f;
    float  rain_a    = 0.0f;
    uint   rain_flg  = jk_mode;
    if ((feat & 1024u) == 0u && (jk_ao64 > 0.0f || jk_mask > 0.0f)) {
        uint  l44  = raw_load1(v_lut, (hst.sid_out * 3u) * 76u + 44u);
        float m_sc = f16tof32(l44) * mat_scale_tbl;
        float4 s_m = heap_tex2d(tex_688_id).SampleGrad(s75, tc0zw * m_sc, ddx_tc0zw * m_sc, ddy_tc0zw * m_sc);
        rain_n_xy = s_m.xy * 2.0f - 1.0f;
        if (jk_ao64 > 0.0f) rain_flg |= 4u;
    }

    if ((feat & 128u) == 0u && jk_col3.g > 0.0f) {
        rain_flg |= 256u;
        float  lod_w    = max(0.0f, log2(max(0.0001f, asfloat(raw_load1(v_rain, 1656u)) * max(rain_ddx_sum, rain_ddy_sum))));
        float2 rain2    = asfloat(raw_load2(v_rain, 1660u));
        float  w_fade   = jk_col3.g * jk_col3.g * jk_col3.g;
        float  r_sq     = jk_col3.b * jk_col3.b;
        float  base_sc  = eval_pbr_att(log2(jk_detm), asfloat(raw_load1(v_mat, mat_base + 96u)), asfloat(raw_load1(v_mat, mat_base + 124u)), raw_load1(v_mat, mat_base + 152u));
        float  nx_fin = 0.0f, ny_fin = 0.0f;

        if (lod_w < 0.0001f) {
            float a0, nx0, ny0, nz0;
            eval_rain_voronoi_level(float2(uv_rain_p.x, uv_rain_p.y), 0.0f, max(0.0001f, base_sc), w_fade, r_sq, rain2.x, rain2.y, a0, nx0, ny0, nz0);
            rain_a = a0; nx_fin = ny0; ny_fin = nx0;
        } else {
            float lod_fl = floor(lod_w);
            float lod_fr = frac_lt1(lod_w);
            float wt_a   = 1.0f - exp2(-lod_fr);
            float a1, nx1, ny1, nz1, a2, nx2, ny2, nz2;
            float r_sq1 = sqrt(jk_col3.r * jk_col3.r + (w_fade * jk_col3.g) * wt_a);
            float bs_s  = 1.0f / ceil(sqrt(max(1.0f, 7698.00391f / max(0.0001f, jk_col3.b * jk_col3.b))));
            eval_rain_voronoi_level(float2(uv_rain_p.x, uv_rain_p.y), lod_fl,        bs_s, w_fade, r_sq,  rain2.x, rain2.y, a1, nx1, ny1, nz1);
            eval_rain_voronoi_level(float2(uv_rain_p.x, uv_rain_p.y), lod_fl + 1.0f, bs_s, w_fade, r_sq1, rain2.x, rain2.y, a2, nx2, ny2, nz2);
            float3 n_mix = normalize(lerp(float3(nx1, ny1, nz1), float3(nx2, ny2, nz2), lod_fr));
            rain_a = (lod_fr < 0.5f) ? a1 : a2;
            nx_fin = n_mix.x;
            ny_fin = n_mix.y;
        }
        if (rain_a > 0.0f) {
            float k_r = base_sc;
            jk_nrm = float2(jk_nrm.x + ny_fin * k_r, jk_nrm.y + nx_fin * k_r);
        }
    }

    // =========================================================================
    // Pass N: Exact World-Space TBN Reconstruction + Fresnel + Tire Tracks
    // =========================================================================
    float cs_t, sn_t;
    wrap_sincos_turn(q_tc6.w * 0.5f, cs_t, sn_t);
    bool ortho_bit = (feat & 8u) == 0u;

    // Coat / Detail world normal N_coat (`L11212..L11277`)
    float3 N_coat = float3(0.0f, 0.0f, 1.0f);
    if ((feat & 1024u) == 0u && (jk_ao64 > 0.0f || jk_mask > 0.0f)) {
        if (!ortho_bit) {
            float  ty = rain_n_xy.x * q_tc5.w;
            float  rx = rain_n_xy.y * cs_t + ty * sn_t;
            float  ry = ty * cs_t - rain_n_xy.y * sn_t;
            N_coat = normalize(q_tc5.xyz * ry + q_tc6.xyz * rx);
        } else {
            N_coat = normalize(q_tc7 * rain_n_xy.y + q_tc8 * rain_n_xy.x);
        }
    }

    // Base World Normal N_ws (`L11313..L11452`)
    float2 bn = jk_nrm;
    if (!ortho_bit) {
        float ty = jk_nrm.y * q_tc5.w;
        bn = float2(jk_nrm.x * cs_t - ty * sn_t, jk_nrm.x * sn_t + ty * cs_t);
    }
    float nz_w = sqrt(max(0.0001f, 1.0f - dot(bn, bn)));
    float3 N_ws = normalize(q_tc6.xyz * nz_w + q_tc5.xyz * bn.x + (ortho_bit ? q_tc7.xyz : float3(q_tc6.y, q_tc6.z, q_tc6.x)) * bn.y);

    // Clearcoat world normal N_cc & Material flag assembly (`L11462..L11535`)
    bool has_spec4_m = (hst.spec4.w != 0.0f); // %11310
    uint flg_base = ((feat & 256u) == 0u && jk_mask > 0.0f) ? (rain_flg & 507u) : rain_flg;
    if (jk_lut > 0.01f)          flg_base = (jk_mask > 0.0f) ? 98304u : 32768u;
    if (hst.fuzz_rgh > 0.0f)     flg_base = 33280u;
    if (has_spec4_m)             flg_base = 64u;

    uint   flags_pre  = 0u;
    float  cc_w_final = 0.0f;
    float  cc_rgh_fin = 0.0f;
    float3 N_cc       = float3(0.0f, 0.0f, 1.0f);
    if (jk_rgh > 0.0f && flg_base != 0u) {
        flags_pre  = flg_base | 1u;
        cc_w_final = jk_rgh;
        cc_rgh_fin = jk_spec;
        float2 cn  = jk_cnrm;
        if (!ortho_bit) {
            float cty = jk_cnrm.y * q_tc5.w;
            cn = float2(jk_cnrm.x * cs_t - cty * sn_t, jk_cnrm.x * sn_t + cty * cs_t);
        }
        float cnz = sqrt(max(0.0001f, 1.0f - dot(cn, cn)));
        N_cc = normalize(q_tc6.xyz * cnz + q_tc5.xyz * cn.x + (ortho_bit ? q_tc7.xyz : float3(q_tc6.y, q_tc6.z, q_tc6.x)) * cn.y);
    } else {
        flags_pre = flg_base & 131070u;
    }

    // Wetness / Fresnel darkening + Curvature/IOR term (`L11557..L11761`)
    float4 vr304 = asfloat(raw_load4(v_rain, 304u));
    float2 vr320 = asfloat(raw_load2(v_rain, 320u));
    float2 vr1728 = asfloat(raw_load2(v_rain, 1728u));

    float  max_alb    = max(jk_alb.x, max(jk_alb.y, jk_alb.z));
    float  spec_t     = saturate((max_alb - vr1728.x) / (vr1728.y - vr1728.x));
    float  spec_s     = saturate(jk_mask * 0.04f + 0.04f);
    float  spec_base  = spec_t * spec_s;
    float3 spc_mix    = lerp(spec_base.xxx, jk_alb, hst.spec4.x); // (%11620..%11622): metallic blend
    if (any(hst.spec4 != 0.0f)) {
        float3 tint_w = 1.0f - max(hst.spec4.x, max(hst.spec4.y, hst.spec4.z));
        spc_mix = lerp(spc_mix, jk_alb, tint_w);
    }
    float  metal_rem  = saturate(1.0f - hst.spec4.x);
    float3 out_albedo = metal_rem * jk_alb * jk_ao; // -> OUT[0].rgb
    float3 out_spec_c = spc_mix * jk_ao;             // -> OUT[2].xyz

    float3 n_view     = normalize(q_tc3);
    float  ndotv_v    = abs(dot(N_ws, n_view));
    float  ndotv_raw  = saturate((1.0f - vr304.z) / (vr304.w - vr304.z));
    float  water_rgh  = 0.0f;
    float  f_11760    = (vr304.x + (vr304.y - vr304.x) * saturate((vr320.y - ndotv_raw) / max(0.0001f, 1.0f - sqrt(abs(vr320.x))))) * saturate(ndotv_v * 0.5f + 0.5f);
    float  f_11761    = max(0.17364f, ndotv_v);

    // Tire Tracks (`L11775..L12283`)
    if ((feat & 2048u) == 0u && ortho_bit) {
        uint  obj_w24 = raw_load1(v_obj_flags, (obj_id << 5u) | 24u);
        bool  obj_b17 = (obj_w24 & 131072u) != 0u;
        float t_obj   = (obj_b17 && (((raw_load1(v_surf, base_surf_byte + 48u) >> 3u) & 1u) == 1u))
            ? float((obj_w24 >> 8u) & 255u) * 0.00392156886f
            : 1.0f;
        uint2 m188_304 = uint2(raw_load1(v_mat, mat_base + 188u), raw_load1(v_mat, mat_base + 304u));
        float tire_fade = asfloat(m188_304.x) * t_obj;
        if (t_obj > 0.0f && tire_fade > 0.0001f && (raw_load1(v_tire, 532u) & 4u) != 0u) {
            uint2  t480  = raw_load2(v_tire, 480u);
            float3 c0    = asfloat(raw_load3(v_cam, 0u));
            float3 p_cam = input.tc10 + c0;
            float3 a13   = abs(q_tc13);
            bool   z_dom = (a13.z > a13.y) && (a13.z > a13.x);
            bool   x_dom = !z_dom && (a13.x >= a13.y);
            float  sgn_y = (q_tc13.y > 0.0f) ? -1.0f : ((q_tc13.y < 0.0f) ? 1.0f : 0.0f);
            float2 p_box = z_dom ? float2(p_cam.x, p_cam.y * sgn_y)
                                 : float2(x_dom ? p_cam.y : p_cam.x, p_cam.z);
            float  off_y = f16tof32(t480.y >> 16u);
            float2 t_uv  = p_box * f16tof32(t480.x) + off_y;
            float4 t_s0  = heap_tex2d(table_word(tbl0, 3616u)).SampleLevel(s67, t_uv, 0.0f);
            float  m1040 = asfloat(raw_load1(v_mat, mat_base + 1040u));
            float  t_m   = 0.0f;
            if (x_dom && m1040 > 0.3f) {
                float2 t_uv1 = float2(p_cam.z, 1.0f + p_cam.y) * f16tof32(t480.x) + off_y;
                float  t_s1  = heap_tex2d(table_word(tbl0, 3680u)).SampleLevel(s67, t_uv1, 0.0f).x;
                float  w_side = saturate((m1040 * t_obj - 0.3f) * 10.0f);
                float  side_m = saturate((t_s1 - 1.0f + w_side) / (w_side + 0.01f));
                t_m = (side_m > 0.0f && side_m >= t_s0.x) ? (side_m * t_obj) : 0.0f;
            }
            float t_rgh = max(saturate(t_s0.w * 0.594f * saturate(t_obj) * saturate(1.0f - (abs(jk_rgh) - 0.5f) * 10.0f)), t_m);
            water_rgh = max(water_rgh, saturate(t_rgh * 1.66666663f) * saturate((0.503921568f - f16tof32(raw_load1(v_tire, 504u) >> 16u)) * t_obj - 0.05f) * 20.0f * saturate((q_tc6.z + 0.5f) * 10.0f));
        }
    }

    // =========================================================================
    // Pass O: SpecAA, Dither, Oct12 Base Normal & 13-Branch Output Cascade
    // =========================================================================
    uint  frame_idx    = (raw_load1(v_rain, 1520u) + 19u) & 63u;
    float d_x          = frac_lt1((input.pos.x + 5.588238f * float(frame_idx)) * 0.06711056f + (input.pos.y + 5.588238f * float(frame_idx)) * 0.00583715f);
    float dither       = frac_lt1(52.98292f * d_x);
    float specaa_scale = (asfloat(raw_load1(v_rain, 1568u)) + 1.0f) * 0.159154937f;

    float3 nws_q0 = QuadReadLaneAt(N_ws, 0u);
    float3 nws_q1 = QuadReadLaneAt(N_ws, 1u);
    float3 nws_q2 = QuadReadLaneAt(N_ws, 2u);
    float3 nws_dx = nws_q1 - nws_q0;
    float3 nws_dy = nws_q2 - nws_q0;
    float  nws_aa = sqrt(min(0.180000007f, (dot(nws_dx, nws_dx) + dot(nws_dy, nws_dy)) * specaa_scale));

    float3 ncc_q0 = QuadReadLaneAt(N_cc, 0u);
    float3 ncc_q1 = QuadReadLaneAt(N_cc, 1u);
    float3 ncc_q2 = QuadReadLaneAt(N_cc, 2u);
    float3 ncc_dx = ncc_q1 - ncc_q0;
    float3 ncc_dy = ncc_q2 - ncc_q0;
    float  ncc_aa = sqrt(min(0.180000007f, (dot(ncc_dx, ncc_dx) + dot(ncc_dy, ncc_dy)) * specaa_scale));

    bool qcoat  = quad_sum_f(coat_rgh) > 0.0f;
    bool qcc    = quad_sum_f(cc_w_final) > 0.0f;
    bool qdet   = quad_sum_f(abs(jk_dets)) > 0.0f;
    bool qfuzz  = quad_sum_f(hst.fuzz_rgh) > 0.0f;
    bool qspecm = quad_sum_f(jk_lut) > 0.0f;

    uint2 oct_b_q = quant_oct12(N_ws);
    uint  oct_p   = (oct_b_q.y << 12u) | oct_b_q.x;
    float3 t1_oct = float3(float(oct_p & 255u), float((oct_p >> 8u) & 255u), float((oct_p >> 16u) & 255u)) * 0.00392156886f;

    float t308_f    = asfloat(raw_load1(v_tire, 308u));
    float aa_wet    = ((flags_pre & 8u) != 0u) ? saturate(t308_f + nws_aa) : t308_f;
    float cc_rgh_aa = ((flags_pre & 1u) != 0u) ? saturate(cc_rgh_fin + ncc_aa) : cc_rgh_fin;

    float out2_w_def = qcoat ? coat_rgh : ((flags_pre == 0u) ? 0.5f : 0.0f);
    uint  mode_def   = qcoat ? 5u : 0u;
    bool  b9_f = ((flags_pre >> 9u) & 1u) != 0u;
    if (b9_f && qfuzz) {
        out2_w_def = hst.fuzz_rgh;
        mode_def = 9u | ((flags_pre >> 11u) & 16u);
    }

    bool b0  = (flags_pre & 1u) != 0u;
    bool b1  = (flags_pre & 2u) != 0u;
    bool b2  = (flags_pre & 4u) != 0u;
    bool b3  = (flags_pre & 8u) != 0u;
    bool b6  = (flags_pre & 64u) != 0u;
    bool b15 = (flags_pre & 32768u) != 0u;
    bool b16 = (flags_pre & 65536u) != 0u;

    bool has_cc    = b0 && qcc;
    bool has_det   = b2 && qdet;
    bool has_coat  = b1 && qcoat;
    bool has_fuzz  = b6 && b9_f && qfuzz;
    bool has_specm = b15 && qspecm;

    float  exposure = asfloat(raw_load1(v_exp, 4u));
    float4 out5     = 0.0f;
    float  out2_w   = out2_w_def;
    uint   mode_out = mode_def;

    if (has_cc && has_det) {
        // M13
        float3 t_v, b_v;
        build_frisvad_onb(N_ws, t_v, b_v);
        float d_o = dither * 0.03174603f - 0.01587302f;
        float sx = float(int(clamp(dot(N_coat, t_v) * 1.414214f + d_o, -1.0f, 1.0f) * 63.0f)) * 0.01587302f;
        float sy = float(int(clamp(dot(N_coat, b_v) * 1.414214f + d_o, -1.0f, 1.0f) * 63.0f)) * 0.01587302f;
        float pr = sx * sy;
        bool  sw = abs(sy) < abs(sx);
        float3 cc_dot = float3(dot(N_cc, t_v), dot(N_cc, b_v), dot(N_cc, N_ws));
        float  inv_l  = 1.0f / (abs(cc_dot.x) + abs(cc_dot.y) + abs(cc_dot.z));
        out5 = float4(
            min(abs(sx), abs(sy)) * 0.24705882f + 0.2509804f * float((pr < 0.0f ? 2u : 0u) | ((pr < 0.0f ? !sw : sw) ? 1u : 0u)),
            0.5019608f * (hst.cm_u != 0u ? 1.0f : 0.0f) + 0.4980392f * cc_w_final,
            ((cc_dot.x + cc_dot.y) * 0.5f) * inv_l + 0.5f,
            ((cc_dot.y - cc_dot.x) * 0.5f) * inv_l + 0.5f
        );
        mode_out = 13u;
    } else if (has_cc && (has_coat || has_specm)) {
        // M14 / M15
        uint spec_sh = ((hst.spec_b << 3u) + 248u) & 248u;
        float d_o = dither * 0.13333334f - 0.0666666701f;
        uint q1 = uint(saturate(cc_rgh_aa + d_o) * 15.0f);
        uint q2 = uint(saturate(cc_w_final + d_o) * 15.0f);
        uint pq = ((q1 << 4u) | q2) & 255u;
        float lx = abs(N_cc.x) + abs(N_cc.y) + abs(N_cc.z);
        if (!has_coat) {
            out5 = float4(float(spec_sh & 255u) * 0.00392156886f, float((spec_sh | (hst.cm_u != 0u ? 1u : 0u)) & 255u) * 0.00392156886f, ((N_cc.x + N_cc.y) * 0.5f) / lx + 0.5f, ((N_cc.y - N_cc.x) * 0.5f) / lx + 0.5f);
            out2_w = float(pq) * 0.00392156886f;
            mode_out = 14u;
        } else {
            out5 = float4(jk_mask, float((spec_sh | (hst.cm_u != 0u ? 1u : 0u)) & 255u) * 0.00392156886f, ((N_cc.x + N_cc.y) * 0.5f) / lx + 0.5f, ((N_cc.y - N_cc.x) * 0.5f) / lx + 0.5f);
            out2_w = float(pq) * 0.00392156886f;
            mode_out = 15u;
        }
    } else if (has_cc && has_coat) {
        // M16
        float d_o = dither * 0.13333334f - 0.0666666701f;
        uint q1 = uint(saturate(cc_rgh_aa + d_o) * 15.0f);
        uint q2 = uint(saturate(cc_w_final + d_o) * 15.0f);
        uint pq = ((q1 << 4u) | q2) & 255u;
        float lx = abs(N_cc.x) + abs(N_cc.y) + abs(N_cc.z);
        out5 = float4(jk_lut * 0.333333343f, 0.5019608f * (hst.cm_u != 0u ? 1.0f : 0.0f) + 0.4980392f * saturate((jk_ior - 1.0f) * 0.5f), ((N_cc.x + N_cc.y) * 0.5f) / lx + 0.5f, ((N_cc.y - N_cc.x) * 0.5f) / lx + 0.5f);
        out2_w = float(pq) * 0.00392156886f;
        mode_out = 16u;
    } else if (b2 && b3) {
        // M18
        float3 t_v, b_v;
        build_frisvad_onb(N_ws, t_v, b_v);
        float d_n = dither * 0.01574803f - 0.007874016f;
        float d_c = dither * 0.01935484f - 0.009677419f;
        float sx = float(int(clamp(dot(N_coat, t_v) * 1.414214f + d_n, -1.0f, 1.0f) * 127.0f)) * 0.007874016f;
        float sy = float(int(clamp(dot(N_coat, b_v) * 1.414214f + d_n, -1.0f, 1.0f) * 127.0f)) * 0.007874016f;
        float pr = sx * sy;
        bool sw = abs(sy) < abs(sx);
        float det_s_adj = (pr < 0.0f) ? -jk_dets : jk_dets;
        float3 rgb_lin = srgb_to_linear3(saturate(jk_alb + d_c));
        uint3  q5  = uint3(rgb_lin * 31.0f);
        uint   p15 = (q5.z << 10u) | (q5.y << 5u) | q5.x;
        out5 = float4(
            min(abs(sx), abs(sy)),
            0.5019608f * ((pr < 0.0f ? !sw : sw) ? 1.0f : 0.0f) + (0.2490196f * det_s_adj + 0.2490196f),
            float(p15 & 255u) * 0.00392156886f,
            float((p15 >> 8u) & 255u) * 0.00392156886f
        );
        mode_out = 18u;
    } else if (b1 && b3) {
        // M20
        float d_c = dither * 0.01935484f - 0.009677419f;
        float3 rgb_lin = srgb_to_linear3(saturate(jk_alb + d_c));
        uint3  q5  = uint3(rgb_lin * 31.0f);
        uint   p15 = (q5.z << 10u) | (q5.y << 5u) | q5.x;
        out5 = float4(1.0f, jk_lut * 0.333333343f, saturate((jk_ior - 1.0f) * 0.5f), float((p15 >> 8u) & 255u) * 0.00392156886f);
        mode_out = 20u;
    } else if (has_fuzz) {
        // M23
        uint pk = encode_rgb_exp8_u32(float3(jk_alb.z, jk_alb.y, jk_alb.x), exposure);
        out5 = unpack_u32_f4(pk);
        out2_w = 0.0f;
        mode_out = 23u;
    } else if (has_cc) {
        // M1
        uint2 cc_q = quant_oct12(N_cc);
        uint  qp   = (cc_q.y << 12u) | cc_q.x;
        out5 = float4(
            cc_rgh_aa,
            float(qp & 255u) * 0.00392156886f,
            float((qp >> 8u) & 255u) * 0.00392156886f,
            float((qp >> 16u) & 255u) * 0.00392156886f
        );
        out2_w = 0.5019608f * (hst.cm_u != 0u ? 1.0f : 0.0f) + 0.4980392f * cc_w_final;
        mode_out = 1u;
    } else if (b6 && has_specm) {
        // M24
        float3 t_v, b_v;
        build_frisvad_onb(N_ws, t_v, b_v);
        float d_o = dither * 0.06451613f - 0.03225806f;
        float qx = float(int(clamp(dot(N_coat, t_v) * 1.414214f + d_o, -1.0f, 1.0f) * 31.0f)) * 0.03225806f;
        float qy = float(int(clamp(dot(N_coat, b_v) * 1.414214f + d_o, -1.0f, 1.0f) * 31.0f)) * 0.03225806f;
        uint flg3 = (hst.spec_b - 1u) & 7u;
        uint pk_e = encode_rgb_exp8_u32(float3(hst.col3.z, hst.col3.y, hst.col3.x), exposure);
        uint pk_f = (pk_e & 0xfffbfbfcu) | ((flg3 << 8u) & 512u) | ((flg3 << 16u) & 262144u) | (flg3 & 1u);
        out5 = unpack_u32_f4(pk_f);
        out2_w = 0.1254902f * float((qx < 0.0f ? 4u : 0u) | (qy < 0.0f ? 2u : 0u) | (abs(qx) < abs(qy) ? 1u : 0u)) + 0.1215686f * min(abs(qx), abs(qy));
        mode_out = 24u;
    } else if (b3) {
        // FALLBACK
        out5 = float4(jk_alb.z, jk_alb.y, jk_alb.x, aa_wet);
        mode_out = 7u;
    } else if (has_det) {
        // M2
        float3 t_v, b_v;
        build_frisvad_onb(N_ws, t_v, b_v);
        float d_n = dither * 0.01574803f - 0.007874016f;
        float sx = float(int(clamp(dot(N_coat, t_v) * 1.414214f + d_n, -1.0f, 1.0f) * 127.0f)) * 0.007874016f;
        float sy = float(int(clamp(dot(N_coat, b_v) * 1.414214f + d_n, -1.0f, 1.0f) * 127.0f)) * 0.007874016f;
        float pr = sx * sy;
        bool sw = abs(sy) < abs(sx);
        float det_s_adj = (pr < 0.0f) ? -jk_dets : jk_dets;
        out5 = float4(
            min(abs(sx), abs(sy)),
            0.5019608f * ((pr < 0.0f ? !sw : sw) ? 1.0f : 0.0f) + (0.2490196f * det_s_adj + 0.2490196f),
            0.0f,
            0.0f
        );
        mode_out = 2u;
    } else if (has_coat) {
        // M3
        out5 = float4(1.0f, jk_lut * 0.333333343f, saturate((jk_ior - 1.0f) * 0.5f), 1.0f);
        mode_out = 3u;
    } else if (has_specm) {
        float3 t_v, b_v;
        build_frisvad_onb(N_ws, t_v, b_v);
        uint spec_sh = ((hst.spec_b << 3u) + 248u) & 248u;
        float d_o = dither * 0.007843138f - 0.003921569f;
        float qx = float(int(clamp(dot(N_coat, t_v) * 1.414214f + d_o, -1.0f, 1.0f) * 255.0f)) * 0.00392156886f;
        float qy = float(int(clamp(dot(N_coat, b_v) * 1.414214f + d_o, -1.0f, 1.0f) * 255.0f)) * 0.00392156886f;
        uint b_mask = spec_sh | (abs(qx) < abs(qy) ? 1u : 0u) | (qx < 0.0f ? 2u : 0u) | (qy < 0.0f ? 4u : 0u);
        if (!b16) {
            // M11
            out5 = float4(jk_mask, float(b_mask & 255u) * 0.00392156886f, min(abs(qx), abs(qy)), aa_wet);
            mode_out = 11u;
        } else {
            // M12
            out5 = float4(jk_mask, float(spec_sh & 255u) * 0.00392156886f, jk_alb.x, aa_wet);
            mode_out = 12u;
        }
    } else if (b6) {
        // M4
        uint pk = encode_rgb_exp8_u32(float3(hst.col3.z, hst.col3.y, hst.col3.x), exposure);
        out5 = unpack_u32_f4(pk);
        mode_out = 4u;
    } else {
        // ZERO
        out5 = 0.0f;
    }

    if (flags_pre != 0u && mode_out == 0u) {
        out2_w = 0.5f;
    }

    // =========================================================================
    // Final G-Buffer Target Packing (`L15602..L15760`)
    // =========================================================================
    float3 alb_out = out_albedo;
    float3 spc_out = out_spec_c;
    if (b0) {
        float k = 0.00392156886f * (dither * 2.0f - 1.0f);
        alb_out = saturate(out_albedo * hst.ext3 + k * (1.0f - hst.ext3));
        spc_out = saturate(out_spec_c * hst.ext3 + k * (1.0f - hst.ext3));
    }

    float t1_x = 1.0f - aa_wet;
    float3 sp_sq = sqrt(saturate(1.0f - spc_out));
    float3 t2_xyz = sqrt(saturate(1.0f - sp_sq));

    float d_p = dither * 0.00784313772f - 0.00392156886f;
    float ior_norm = f_11760 / (vr304.y * 2.87952089f * f_11761);
    float ior_sgn  = asfloat((asuint(ior_norm) & 0x80000000u) | (asuint(sqrt(abs(ior_norm))) & 0x7fffffffu));

    float2 motion = (float2(input.tc19.x, input.tc19.y) / input.tc19.w) - float2(input.pos.x, input.pos.y) + asfloat(raw_load2(v_frame, 68u)) * 0.5f;

    uint t0_w_byte = mode_out & 255u;
    if ((raw_load1(v_rain, 1804u) & 2097152u) != 0u) {
        if ((raw_load1(v_obj_flags, (obj_id << 5u) | 24u) & 131072u) != 0u) {
            uint surf48_w = raw_load1(v_surf, base_surf_byte + 48u);
            t0_w_byte = (mode_out & 127u) | ((surf48_w << 4u) & 128u);
        } else {
            t0_w_byte = mode_out & 127u;
        }
    }

    PSOutput output;
    output.target0 = float4(alb_out, float(t0_w_byte) * 0.00392156886f);
    output.target1 = float4(t1_x, t1_oct);
    output.target2 = float4(t2_xyz, out2_w);
    output.target3 = float4(
        saturate(saturate(ior_sgn * 0.5f + 0.5f) + d_p),
        saturate(water_rgh + d_p),
        float(inst_idx & 255u) * 0.00392156886f,
        float((inst_idx >> 8u) & 255u) * 0.00392156886f
    );
    output.target4 = motion;
    output.target5 = out5;
    return output;
}
