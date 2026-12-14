// Clean native SM 6.6 pixel shader replacement for 74d016634e50b80e.
// - Preserves exact ISG1/OSG1 signatures, interpolation modes, resource bindings
//   (b0 space0, t252/t253 space1, SamplerDescriptorHeap[64/67/71/75]), and exact math.
// - Eliminates all t253 shift-lookup diamonds per load via hoisted RawView/CbvView handles
//   and coalesces scalar loads into Load2/Load3/Load4.
// - Eliminates all IsSpecialFloat safe-rcp expansions, redundant WaveReadLaneFirst/IsHelperLane
//   scalarization on constant zero, and half-precision VGPR packing round-trips.
// - Hoists screen-space ddx/ddy derivatives and quad-uniform tc0.zw / normal steps before
//   divergent branches and uses SampleGrad for divergent texture lookups.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

cbuffer UserData : register(b0, space0)
{
    uint4 ud[4];
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct RawView
{
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry(uint tbl_base, uint byte_off)
{
    return table_lists.Load(min(((tbl_base + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_cbv(uint word)
{
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf  = ResourceDescriptorHeap[in_heap ? 1u : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

RawView make_raw(uint word)
{
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf  = ResourceDescriptorHeap[in_heap ? 1u : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(word, SHIFT_MASK) << 2u);
    return v;
}

uint raw_addr(uint base, uint off)
{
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

Texture2D<float4> heap_tex2d(uint slot)
{
    Texture2D<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
    return r;
}

Texture2DArray<float4> heap_tex2darr(uint slot)
{
    Texture2DArray<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
    return r;
}

float3 unpack_u8_rgb(uint p)
{
    return float3(float(p & 255u), float((p >> 8u) & 255u), float((p >> 16u) & 255u));
}

float4 unpack_u8_rgba(uint p)
{
    return float4(float(p & 255u), float((p >> 8u) & 255u), float((p >> 16u) & 255u), float(p >> 24u));
}

float smooth01(float x, float lo, float hi)
{
    float t = saturate((x - lo) / (hi - lo));
    return t * t * mad(-2.0f, t, 3.0f);
}

float2 turns_sincos(float turns_raw)
{
    float f = turns_raw - trunc(turns_raw);
    float t = (f == 0.0f) ? f : (f - round(f));
    float a = t * asfloat(0x40c90fdbu);
    float s, c;
    sincos(a, s, c);
    return float2((abs(t) == 0.5f) ? 0.0f : s, (abs(t) == 0.25f) ? 0.0f : c);
}

float linear_to_srgb_ch(float c)
{
    return (c > asfloat(0x3b4d2e1cu))
        ? mad(exp2(asfloat(0x3ed55555u) * log2(c)), asfloat(0x3f870a3du), asfloat(0xbd6147aeu))
        : (asfloat(0x414eb852u) * c);
}

struct PSInput
{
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
    linear          float3 tc7      : TEXCOORD7;
    linear          float3 tc8      : TEXCOORD8;
    linear          float3 tc10     : TEXCOORD10;
    linear          float  tc22     : TEXCOORD22;
    linear          float4 tc19     : TEXCOORD19;
    linear          float3 bary     : SV_Barycentrics;
};

struct PSOutput
{
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
    float4 target5 : SV_Target5;
};

struct UvSetsGrad
{
    float4 tc0;
    float2 tc1;
    float2 tc2;
    float2 ddx_tc0_xy, ddy_tc0_xy;
    float2 ddx_tc0_zw, ddy_tc0_zw;
    float2 ddx_tc1_xy, ddy_tc1_xy;
    float2 ddx_tc2_xy, ddy_tc2_xy;
};

float2 eval_decal_uv(
    uint4 d0,
    UvSetsGrad uvg,
    out float2 out_ddx,
    out float2 out_ddy)
{
    uint uv_sel = d0.x & 255u;
    float2 base_uv, b_ddx, b_ddy;
    if (uv_sel > 2u)
    {
        if (uv_sel > 3u) { base_uv = uvg.tc2; b_ddx = uvg.ddx_tc2_xy; b_ddy = uvg.ddy_tc2_xy; }
        else             { base_uv = uvg.tc1; b_ddx = uvg.ddx_tc1_xy; b_ddy = uvg.ddy_tc1_xy; }
    }
    else
    {
        if (uv_sel == 1u) { base_uv = uvg.tc0.xy; b_ddx = uvg.ddx_tc0_xy; b_ddy = uvg.ddy_tc0_xy; }
        else              { base_uv = uvg.tc0.zw; b_ddx = uvg.ddx_tc0_zw; b_ddy = uvg.ddy_tc0_zw; }
    }

    float2 row0 = float2(f16tof32(d0.z), f16tof32(d0.z >> 16u));
    float2 row1 = float2(f16tof32(d0.w), f16tof32(d0.w >> 16u));
    float2 off  = float2(f16tof32(d0.y), f16tof32(d0.y >> 16u));

    out_ddx = float2(dot(row0, b_ddx), dot(row1, b_ddx));
    out_ddy = float2(dot(row0, b_ddy), dot(row1, b_ddy));
    return float2(mad(base_uv.x, row0.x, mad(base_uv.y, row0.y, off.x)),
                  mad(base_uv.x, row1.x, mad(base_uv.y, row1.y, off.y)));
}

void eval_clamped_decal(
    uint idx,
    bool has_prev_state,
    RawView rv_A_1472,
    SamplerState smp_64,
    SamplerState smp_71,
    UvSetsGrad uvg,
    float inv_ao,
    float one_minus_a_prev,
    float rem_prev,
    float h_prev,
    float r_prev,
    float m_prev,
    float w_prev,
    inout float3 acc_rgb,
    inout float acc_e,
    inout float3 col_rgb,
    inout float out_r,
    inout float out_w,
    inout float out_m,
    inout float out_h,
    inout float out_rem,
    inout float out_one_minus_a,
    inout float out_a_last,
    inout float out_ny,
    inout float out_nx,
    inout float out_inv_ao,
    inout float3 ramp_aux)
{
    if (idx == 0u)
        return;

    uint base = idx * 64u;
    uint4 d0 = raw_load4(rv_A_1472, base);
    float2 uv_ddx, uv_ddy;
    float2 uv = eval_decal_uv(d0, uvg, uv_ddx, uv_ddy);
    if (uv.x <= 0.0f || uv.x >= 1.0f || uv.y <= 0.0f || uv.y >= 1.0f)
    {
        if (has_prev_state)
            out_a_last = asfloat(d0.w);
        return;
    }

    uint4 d16 = raw_load4(rv_A_1472, base + 16u);
    uint2 d32_36 = raw_load2(rv_A_1472, base + 32u);
    uint tex_col = d32_36.y;
    uint2 d40_48 = uint2(raw_load1(rv_A_1472, base + 40u), raw_load1(rv_A_1472, base + 48u));

    float v_e = asfloat(d40_48.y);
    float3 v_rgb = float3(0.0f, 0.0f, 0.0f);
    float a_cur = asfloat(d0.w);
    float s_a = 0.0f;
    float3 s_rgb = float3(0.0f, 0.0f, 0.0f);
    float3 c_rgb = float3(inv_ao, 0.0f, 1.0f);

    if (tex_col != 0u)
    {
        float4 s = heap_tex2d(tex_col).SampleGrad(smp_71, uv, uv_ddx, uv_ddy);
        bool use_ramp = asfloat(d40_48.y) != 0.0f;
        if (use_ramp)
        {
            float3 s3 = s.xyz * asfloat(0x3b808081u);
            float3 p0_a = unpack_u8_rgb(d16.y);
            float  p0_w = float(d16.y >> 24u) * asfloat(0x3b808081u);
            float3 p1_a = unpack_u8_rgb(d16.z);
            float  p1_w = float(d16.z >> 24u) * asfloat(0x3b808081u);
            float3 p2_a = unpack_u8_rgb(d16.w);
            float  p2_w = float(d16.w >> 24u) * asfloat(0x3b808081u);

            float3 c_r = (p0_a * s3.x) * p0_w;
            float3 c_g = p1_a * s3.y;
            float3 c_b = p2_a * s3.z;
            float3 d16x_rgb = unpack_u8_rgb(d16.x);
            float  e_s = mad(d16x_rgb.z, p2_w * s.z, mad(d16x_rgb.y, p1_w * s.y, d16x_rgb.x * (p0_w * s.x)));

            float3 r32_w = unpack_u8_rgb(d32_36.x) * asfloat(0x3b808081u);
            float3 c_b_w = c_b * p2_w;
            float3 col_add = float3(
                mad(r32_w.z, c_b_w.x, mad(r32_w.y, p1_w * c_g.x, r32_w.x * c_r.x)),
                mad(r32_w.z, c_b_w.y, mad(r32_w.y, p1_w * c_g.y, r32_w.x * c_r.y)),
                mad(r32_w.z, c_b_w.z, mad(r32_w.y, p1_w * c_g.z, r32_w.x * c_r.z))
            );
            float  base_m = one_minus_a_prev * rem_prev;
            v_e   = one_minus_a_prev * (asfloat(0x3b808081u) * base_m) * s.w * e_s;
            v_rgb = (has_prev_state ? (one_minus_a_prev * base_m) : base_m) * col_add * s.w;

            c_rgb = saturate(float3(
                mad(c_b.x, p2_w, mad(c_g.x, p1_w, c_r.x)),
                mad(c_b.y, p2_w, mad(c_g.y, p1_w, c_r.y)),
                mad(c_b.z, p2_w, mad(c_g.z, p1_w, c_r.z))
            ) * s.w);
            a_cur = saturate(mad(p2_w, s.z, mad(p1_w, s.y, p0_w * s.x)) * s.w);
            ramp_aux = float3(c_b_w.x, c_b_w.y, c_b_w.z);
        }
        else
        {
            float3 sw = s.xyz * s.w;
            float r32_0 = float(d32_36.x & 255u) * asfloat(0x3b808081u);
            v_e   = (asfloat(0x3b808081u) * s.w) * float(d16.x & 255u);
            v_rgb = r32_0 * sw;
            c_rgb = sw;
            a_cur = s.w;
        }
        s_a = a_cur;
        s_rgb = c_rgb;
    }

    uint layer_mode = (d0.x >> 16u) & 255u;
    float omt = 1.0f - s_a;
    float r_next = (layer_mode > 2u) ? (omt * r_prev) : r_prev;
    float h_next = (layer_mode > 1u) ? (omt * h_prev) : h_prev;
    float m_next = (layer_mode > 1u) ? (omt * m_prev) : m_prev;
    float rem_next = 1.0f - h_next - m_next;
    float one_minus_a_next = (layer_mode == 0u) ? (one_minus_a_prev * omt) : one_minus_a_prev;

    acc_e   += v_e;
    acc_rgb += v_rgb;
    float c_scale = s_a * rem_next;
    col_rgb = mad(c_scale.xxx, c_rgb, col_rgb);

    if (tex_col != 0u)
    {
        out_a_last = s_a * a_cur;
        out_r = r_next;
        out_h = h_next;
        out_m = m_next;
        out_rem = rem_next;
        out_one_minus_a = one_minus_a_next;
        out_w = (layer_mode == 0u) ? one_minus_a_next : (omt * rem_next);
        out_ny = s_rgb.y;
        out_nx = s_rgb.z;
    }
    else
    {
        out_a_last = a_cur;
        out_r = r_next;
        out_h = h_next;
        out_m = m_next;
        out_rem = rem_next;
        out_one_minus_a = one_minus_a_next;
        out_w = (layer_mode == 0u) ? one_minus_a_next : rem_next;
    }

    uint tex_nrm = d40_48.x;
    if (tex_nrm != 0u)
    {
        float4 sn = heap_tex2d(tex_nrm).SampleGrad(smp_64, uv, uv_ddx, uv_ddy);
        float wn = ((tex_col != 0u) ? s_a : sn.w) * rem_next;
        out_nx = mad(wn, sn.x, out_nx);
        out_ny = mad(wn, sn.y, out_ny);
        out_inv_ao = mad(wn, sn.z - out_inv_ao, out_inv_ao);
    }
}

// Shared Voronoi cell & GBuffer packing helpers
void voronoi_closest_cell(float2 p_vu, out uint2 best_cell_uv, out float best_d2, out float n6_d2)
{
    float2 fl = floor(p_vu);
    float2 f  = frac(p_vu);
    f = float2((f.x >= 1.0f) ? asfloat(0x3f7fffffu) : f.x,
               (f.y >= 1.0f) ? asfloat(0x3f7fffffu) : f.y);

    best_d2 = 1.0f;
    best_cell_uv = uint2(0u, 0u);
    n6_d2 = 1.0f;

    [unroll]
    for (int du = -1; du <= 1; ++du)
    {
        uint cu = uint(fl.x + float(du));
        uint ax = (cu & 0xFFFFFFu) * 12616645u + 1013904223u;
        [unroll]
        for (int dv = -1; dv <= 1; ++dv)
        {
            uint cv = uint(fl.y + float(dv));
            uint ay = (cv & 0xFFFFFFu) * 12616645u + 1013904223u;
            uint s0 = (ax & 0xFFFFFFu) * 12616645u + ay;
            uint s1 = (s0 & 0xFFFFFFu) * 12616645u + ax;
            uint x0 = s0 ^ (s0 >> 12u);
            uint x1 = s1 ^ (s1 >> 12u);
            uint h0 = (x0 & 0xFFFFFFu) * 12616645u + x1;
            uint h1 = (h0 & 0xFFFFFFu) * 12616645u + x0;
            float jv = mad(asfloat(0x33800000u), float((h1 & 0xFFFFFFu) ^ (h1 >> 12u)), float(dv) - f.y);
            float ju = mad(asfloat(0x33800000u), float((h0 & 0xFFFFFFu) ^ (h0 >> 12u)), float(du) - f.x);
            float d2 = mad(ju, ju, jv * jv);
            if (du == 1 && dv == -1)
                n6_d2 = d2;
            if (d2 <= best_d2)
            {
                best_d2 = d2;
                best_cell_uv = uint2(cu, cv);
            }
        }
    }
}

void voronoi_cell_rand(uint2 cell_uv, out uint out_h_c1, out uint out_h_c2, out uint out_r1_raw, out float r0_f, out uint r1_u, out uint r2_u)
{
    uint bu = (cell_uv.x & 0xFFFFFFu) * 12616645u + 1013904223u;
    uint bv = (cell_uv.y & 0xFFFFFFu) * 12616645u + 1013904223u;
    uint c0 = (bu & 0xFFFFFFu) * 4910730u + bv;
    uint c1 = (c0 & 0xFFFFFFu) * 4910730u + bu;
    uint c2 = (c0 & 0xFFFFFFu) * (c1 & 0xFFFFFFu) + 0xBA4B7B0Au;
    uint x0 = c0 ^ (c0 >> 12u);
    uint x1 = c1 ^ (c1 >> 12u);
    uint x2 = c2 ^ (c2 >> 12u);
    uint r0 = (x0 & 0xFFFFFFu) * (x1 & 0xFFFFFFu) + x2;
    uint r1 = (r0 & 0xFFFFFFu) * (x1 & 0xFFFFFFu) + x0;
    uint r2 = (r0 & 0xFFFFFFu) * (r1 & 0xFFFFFFu) + x1;
    out_h_c1 = x2;
    out_h_c2 = r0;
    out_r1_raw = r1;
    r0_f = float(r0 & 0xFFFFFFu) * asfloat(0x33800000u);
    r1_u = r1 & 0xFFFFFFu;
    r2_u = r2 & 0xFFFFFFu;
}

float4 voronoi_octave1(float2 p_vu, float thresh_m3, float b_sq, float2 a1660)
{
    uint2 cell;
    float d2, n6;
    voronoi_closest_cell(p_vu, cell, d2, n6);
    uint hc1, hc2, hr1, r1_u, r2_u;
    float r0_f;
    voronoi_cell_rand(cell, hc1, hc2, hr1, r0_f, r1_u, r2_u);
    if (!(r0_f < thresh_m3))
        return float4(0.0f, 0.0f, 1.0f, 0.0f);

    float m2  = min(asfloat(0x3b752968u), 0.5f * (b_sq * b_sq));
    float ds  = sqrt(mad(b_sq, b_sq, -m2));
    float wt  = mad(a1660.x, saturate(a1660.y * b_sq), 1.0f - a1660.x);
    float r1f = float(r1_u) * asfloat(0x33800000u);
    float r2f = frac(float(r2_u) * asfloat(0x33800000u));
    float r1s = mad(-r1f, wt, 1.0f);
    float dn  = mad(r1f * wt, ds - 1.0f, 1.0f);
    float2 sc = turns_sincos(r2f);
    float mag = sqrt(saturate(mad(-r1s, 1.0f / dn, 1.0f)));
    return float4(sc.y * mag, sc.x * mag, sqrt(saturate(r1s / dn)), 1.0f);
}

float toksvig_aa_diff_sq(float3 n)
{
    float3 n0 = float3(QuadReadLaneAt(n.x, 0), QuadReadLaneAt(n.y, 0), QuadReadLaneAt(n.z, 0));
    float3 n1 = float3(QuadReadLaneAt(n.x, 1), QuadReadLaneAt(n.y, 1), QuadReadLaneAt(n.z, 1));
    float3 n2 = float3(QuadReadLaneAt(n.x, 2), QuadReadLaneAt(n.y, 2), QuadReadLaneAt(n.z, 2));
    float3 dx = n1 - n0;
    float3 dy = n2 - n0;
    return dot(dx, dx) + dot(dy, dy);
}

void frisvad_basis(float3 n_oct, bool active_flag, out float3 t_x, out float3 t_y)
{
    float s = (n_oct.z >= 0.0f && active_flag) ? 1.0f : -1.0f;
    float a = 1.0f / (s + n_oct.z);
    float b = a * n_oct.y;
    float c = b * n_oct.x;
    t_x = float3(mad((n_oct.x * s) * n_oct.x, a, -1.0f), c * s, s * n_oct.x);
    t_y = float3(c, mad(n_oct.y * n_oct.y, a, -s), n_oct.y);
}

float3 nrm_oct_l1(float3 v)
{
    float l1 = 1.0f / (abs(v.x) + abs(v.y) + abs(v.z));
    float t  = saturate(-v.z * l1);
    float2 xy = float2(mad(v.x, l1, (v.x * l1 >= 0.0f) ? t : -t),
                       mad(v.y, l1, (v.y * l1 >= 0.0f) ? t : -t));
    return float3(xy, l1);
}

uint encode_rgbe8_u32(float3 hdr_rgb)
{
    float3 c = float3(
        max(min(hdr_rgb.x, 0.0f), min(max(min(65000.0f, hdr_rgb.x), 0.0f), 65408.0f)),
        max(min(hdr_rgb.y, 0.0f), min(max(min(65000.0f, hdr_rgb.y), 0.0f), 65408.0f)),
        max(min(hdr_rgb.z, 0.0f), min(max(min(65000.0f, hdr_rgb.z), 0.0f), 65408.0f))
    );
    uint m_bits = asuint(max(max(max(asfloat(0x37800000u), c.x), c.y), c.z));
    uint exp_b  = (m_bits + 125845504u) & 2139095040u;
    float exp_f = asfloat(exp_b);
    uint lo = ((asuint(exp_f + c.z) << 18u) | ((exp_b << 4u) + 268435456u))
            | (asuint(exp_f + c.y) << 9u);
    return (lo & 0xFFFBFC00u) | (asuint(exp_f + c.x) & 510u);
}

void frisvad_project_quant(
    float3 v_w, float3 n_oct, bool active_flag,
    float dith_val, float q_steps, float q_inv,
    out float min_abs, out float2 q_out, out uint oct_bits)
{
    float3 tx, ty;
    frisvad_basis(n_oct, active_flag, tx, ty);
    float2 o = clamp(mad(asfloat(0x3fb504f3u), float2(dot(v_w, ty), dot(v_w, tx)), dith_val), -1.0f, 1.0f);
    q_out = q_inv * float2(float(int(q_steps * o.x)), float(int(q_steps * o.y)));
    float2 aq = abs(q_out);
    min_abs = min(aq.x, aq.y);
    oct_bits = ((aq.x < aq.y) ? 1u : 0u)
             | ((q_out.x * q_out.y < 0.0f) ? 2u : 0u)
             | ((q_out.y < 0.0f) ? 4u : 0u);
}

float2 frisvad_hemi_pack(float3 v_w, float3 n_oct, bool active_flag)
{
    float3 tx, ty;
    frisvad_basis(n_oct, active_flag, tx, ty);
    float3 c = float3(dot(v_w, ty), dot(v_w, tx), dot(v_w, n_oct));
    float inv = 1.0f / (abs(c.x) + c.z + abs(c.y));
    return float2(mad(0.5f * (c.x + c.y), inv, 0.5f),
                  mad(0.5f * (c.y - c.x), inv, 0.5f));
}

PSOutput main(PSInput input)
{
    uint tbl_A   = ud[2].x;
    uint tbl_B   = ud[2].y;
    uint tbl_C   = ud[2].z;
    uint mat_off = ud[3].z;

    // Immediate samplers via descriptor heap
    SamplerState smp_64 = SamplerDescriptorHeap[64];
    SamplerState smp_67 = SamplerDescriptorHeap[67];
    SamplerState smp_71 = SamplerDescriptorHeap[71];
    SamplerState smp_75 = SamplerDescriptorHeap[75];

    // Hoist all screen-space UV gradients & quad-uniform tc0.zw BEFORE any discard/branches
    UvSetsGrad uvg;
    uvg.tc0 = input.tc0;
    uvg.tc1 = input.tc1;
    uvg.tc2 = input.tc2;
    uvg.ddx_tc0_xy = ddx(input.tc0.xy); uvg.ddy_tc0_xy = ddy(input.tc0.xy);
    uvg.ddx_tc0_zw = ddx(input.tc0.zw); uvg.ddy_tc0_zw = ddy(input.tc0.zw);
    uvg.ddx_tc1_xy = ddx(input.tc1.xy); uvg.ddy_tc1_xy = ddy(input.tc1.xy);
    uvg.ddx_tc2_xy = ddx(input.tc2.xy); uvg.ddy_tc2_xy = ddy(input.tc2.xy);

    float2 q_tc0zw_0 = QuadReadLaneAt(input.tc0.zw, 0);
    float2 q_tc0zw_1 = QuadReadLaneAt(input.tc0.zw, 1);
    float2 q_tc0zw_2 = QuadReadLaneAt(input.tc0.zw, 2);
    float2 q_tc0zw_dx = abs(q_tc0zw_1 - q_tc0zw_0);
    float2 q_tc0zw_dy = abs(q_tc0zw_2 - q_tc0zw_0);

    // Stage 1: Early alpha clip
    RawView rv_A_2752 = make_raw(table_entry(tbl_A, 2752u));
    RawView rv_C_0    = make_cbv(table_entry(tbl_C, 0u));
    RawView rv_A_1600 = make_raw(table_entry(tbl_A, 1600u));

    uint  tex_s0 = raw_load1(rv_A_2752, mat_off) & 0x07ffffffu;
    uint4 c16    = cbv_load4(rv_C_0, 16u);
    float4 c304  = asfloat(cbv_load4(rv_C_0, 304u));

    bool   use_uv_xy = (c16.y == 1065353216u);
    float2 uv0       = use_uv_xy ? input.tc0.xy : input.tc0.zw;
    float2 uv0_ddx   = use_uv_xy ? uvg.ddx_tc0_xy : uvg.ddx_tc0_zw;
    float2 uv0_ddy   = use_uv_xy ? uvg.ddy_tc0_xy : uvg.ddy_tc0_zw;

    float4 s143 = heap_tex2d(tex_s0).SampleGrad(smp_75, uv0, uv0_ddx, uv0_ddy);
    float  alpha_clip = asfloat(raw_load1(rv_A_1600, 4u));
    float  alpha_term = (s143.w - alpha_clip) / (asfloat(0x3dcccccd) * (1.0f - alpha_clip)) - s143.w;
    bool   alpha_fail = (alpha_clip >= mad(c304.z, alpha_term, s143.w));
    bool   alpha_pass = !alpha_fail;

    uint lane_alive = (alpha_pass && !IsHelperLane()) ? 1u : 0u;
    uint quad_alive = lane_alive
                    | QuadReadLaneAt(lane_alive, 0) | QuadReadLaneAt(lane_alive, 1)
                    | QuadReadLaneAt(lane_alive, 2) | QuadReadLaneAt(lane_alive, 3);
    if (quad_alive == 0u)
    {
        discard;
        return (PSOutput)0;
    }

    // Hoist remaining RawViews and Stage 1 material reads
    uint4 tex_s14 = raw_load4(rv_A_2752, mat_off + 48u) & 0x07ffffffu;
    uint2 tex_m3  = raw_load2(rv_A_2752, mat_off + 68u) & 0x07ffffffu;
    uint3 tex_m1  = raw_load3(rv_A_2752, mat_off + 12u) & 0x07ffffffu;
    uint3 tex_m2  = raw_load3(rv_A_2752, mat_off + 32u) & 0x07ffffffu;
    uint3 tex_m4  = raw_load3(rv_A_2752, mat_off + 76u) & 0x07ffffffu;

    float4 c0   = asfloat(cbv_load4(rv_C_0, 0u));
    float4 c240 = asfloat(cbv_load4(rv_C_0, 240u));

    RawView rv_B_320 = make_cbv(table_entry(tbl_B, 320u));
    uint flags = cbv_load4(rv_B_320, 0u).x;

    float4 s272 = heap_tex2d(tex_s14.x).SampleGrad(smp_75, uv0, uv0_ddx, uv0_ddy);
    float4 s280 = heap_tex2d(tex_s14.y).SampleGrad(smp_67, uv0, uv0_ddx, uv0_ddy);
    float4 s285 = heap_tex2d(tex_m3.x).SampleGrad(smp_67, uv0, uv0_ddx, uv0_ddy);

    RawView rv_B_64   = make_cbv(table_entry(tbl_B, 64u));
    uint b64_20       = cbv_load1(rv_B_64, 20u);
    RawView rv_A_2848 = make_raw(table_entry(tbl_A, 2848u));
    uint mesh_off     = b64_20 * 48u;
    uint mat_grp_idx  = raw_load1(rv_A_2848, mesh_off + 36u) >> 16u;
    uint obj_id       = raw_load1(rv_A_2848, mesh_off + 12u) >> 16u;

    uint col3_lo   = input.col3 & 255u;
    uint decal_grp = (input.col3 >> 8u) & 255u;

    float2 n_base = c0.w * (saturate(s272.xy + asfloat(0xbb008081u)) * 2.0f - 1.0f);

    RawView rv_B_96   = make_raw(table_entry(tbl_B, 96u));
    RawView rv_A_1472 = make_raw(table_entry(tbl_A, 1472u));
    uint3 b96 = raw_load3(rv_B_96, decal_grp * 16u);

    // Stage 1 Decal Pass A & B
    float d1_ny = 0.0f, d1_nx = 0.0f, d1_last_y = 0.0f;
    if ((flags & 8192u) == 0u)
    {
        uint d1a = b96.z >> 16u;
        if (d1a != 0u)
        {
            uint tex_d1a = raw_load1(rv_A_1472, d1a * 64u + 36u);
            if (tex_d1a != 0u)
            {
                uint4 d1a_hdr = raw_load4(rv_A_1472, d1a * 64u);
                float2 d1a_ddx, d1a_ddy;
                float2 d1a_uv = eval_decal_uv(d1a_hdr, uvg, d1a_ddx, d1a_ddy);
                float4 s582 = heap_tex2d(tex_d1a).SampleGrad(smp_64, d1a_uv, d1a_ddx, d1a_ddy);
                d1_nx = mad(s582.x, 2.0f, -1.0f);
                d1_ny = mad(s582.y, 2.0f, -1.0f);
                d1_last_y = s582.y;
            }
        }
        uint d1b = b96.x >> 16u;
        if (d1b != 0u)
        {
            uint tex_d1b = raw_load1(rv_A_1472, d1b * 64u + 36u);
            if (tex_d1b != 0u)
            {
                uint4 d1b_hdr = raw_load4(rv_A_1472, d1b * 64u);
                float2 d1b_ddx, d1b_ddy;
                float2 d1b_uv = eval_decal_uv(d1b_hdr, uvg, d1b_ddx, d1b_ddy);
                float4 s698 = heap_tex2d(tex_d1b).SampleGrad(smp_64, d1b_uv, d1b_ddx, d1b_ddy);
                d1_nx = mad(2.0f, s698.x, d1_nx - 1.0f);
                d1_ny = mad(2.0f, s698.y, d1_ny - 1.0f);
                d1_last_y = s698.y;
            }
        }
    }

    float inv_ao_1 = 1.0f - s285.w;
    float h_base   = saturate(1.0f - c240.y - s280.w);

    RawView rv_A_448  = make_raw(table_entry(tbl_A, 448u));
    RawView rv_B_256  = make_cbv(table_entry(tbl_B, 256u));
    RawView rv_A_2720 = make_raw(table_entry(tbl_A, 2720u));
    RawView rv_A_2560 = make_raw(table_entry(tbl_A, 2560u));

    uint a448_24 = raw_load1(rv_A_448, (obj_id << 5u) | 24u);
    bool has_custom_tbl = (a448_24 & 131072u) != 0u;
    uint palette_base = cbv_load1(rv_B_256, 1024u);
    uint mbase = mat_grp_idx * 1580u;
    float a2560_956 = asfloat(raw_load1(rv_A_2560, mbase + 956u));

    // Stage 2: Mask-blended material + decals 2 & 3
    float st2_rgh = 0.0f, st2_rgh_scale = 0.0f, st2_ao = 0.0f, st2_mask_z = 0.0f;
    float st2_h_b = d1_last_y, st2_ny = 0.0f, st2_nx = 0.0f;
    float s2_a = 0.0f, s2_b = 0.0f, s2_c = 0.0f, s2_d = 0.0f;
    float3 st2_alb_acc = float3(0.0f, 0.0f, 0.0f);
    float3 st2_ramp_aux = float3(0.0f, 0.0f, 0.0f);
    float4 c208 = asfloat(cbv_load4(rv_C_0, 208u));
    float2 b15_nz = float2(0.0f, 0.0f);
    float  ao_cur_3 = inv_ao_1;

    float3 s988_990 = float3(0.0f, 0.0f, 0.0f);
    float3 s1007_09 = float3(0.0f, 0.0f, 0.0f);

    // Pre-track Stage 2 accumulated fields (mirrors %3432..%3450)
    float3 acc2_rgb = float3(0.0f, 0.0f, 0.0f);
    float  acc2_e   = 0.0f;
    float  acc2_inv_ao = s285.z;
    float  acc2_ny = 0.0f, acc2_nx = 0.0f;
    float  acc2_w  = 0.0f;
    float  acc2_r  = 0.0f, acc2_h = 0.0f, acc2_m = 0.0f, acc2_rem = 0.0f, acc2_one_minus_a = 1.0f;
    float3 col2_rgb = float3(0.0f, 0.0f, 0.0f);

    if ((flags & 65556u) != 65556u)
    {
        uint d_lo_idx = b96.y & 65535u;
        uint4 d_lo_hdr = raw_load4(rv_A_1472, d_lo_idx * 64u);
        float2 d_lo_ddx, d_lo_ddy;
        float2 d_lo_uv = eval_decal_uv(d_lo_hdr, uvg, d_lo_ddx, d_lo_ddy);

        bool no_rgh_floor = false;
        if (has_custom_tbl)
            no_rgh_floor = ((raw_load1(rv_A_2720, (palette_base + col3_lo) * 100u + 48u) >> 3u) & 1u) != 0u;

        float s_922_484 = a2560_956 * asfloat(raw_load1(rv_A_2560, mbase + 484u));
        float4 s936 = heap_tex2d(tex_m3.y).SampleGrad(smp_67, s_922_484 * input.tc0.zw, s_922_484 * uvg.ddx_tc0_zw, s_922_484 * uvg.ddy_tc0_zw);

        if ((flags & 65536u) == 0u)
        {
            float s_973 = a2560_956 * asfloat(raw_load1(rv_A_2560, mbase + 488u));
            float4 s979 = heap_tex2d(tex_m2.y).SampleGrad(smp_67, s_973 * input.tc1, s_973 * uvg.ddx_tc1_xy, s_973 * uvg.ddy_tc1_xy);
            s988_990 = s979.xyz;
        }
        if ((flags & 4u) == 0u)
        {
            float4 s998 = heap_tex2d(tex_m1.z).SampleGrad(smp_67, input.tc2, uvg.ddx_tc2_xy, uvg.ddy_tc2_xy);
            s1007_09 = s998.xyz;
        }

        float3 a528 = asfloat(raw_load3(rv_A_2560, mbase + 528u));
        float2 a496 = asfloat(raw_load2(rv_A_2560, mbase + 496u));
        float4 a512 = asfloat(raw_load4(rv_A_2560, mbase + 512u));
        float4 a828 = asfloat(raw_load4(rv_A_2560, mbase + 828u));
        float4 a844 = asfloat(raw_load4(rv_A_2560, mbase + 844u));
        float4 a392 = asfloat(raw_load4(rv_A_2560, mbase + 392u));
        float  a352 = asfloat(raw_load1(rv_A_2560, mbase + 352u));

        float c1_x = input.col1.x;
        float sm_a = smooth01(c1_x, a528.x, a528.y);
        float sm_b = smooth01(c1_x, a496.x, a496.y);
        float sm_c = smooth01(c1_x, a512.z, a512.w);
        float sm_d = smooth01(c1_x, a512.x, a512.y);

        float r_floor = no_rgh_floor ? 0.0f : s936.x;
        float p_a = max(a392.x * a828.x * exp2(a828.y * log2(sm_a)) * s936.x, a352 * r_floor);
        float p_b = a392.w * a844.z * exp2(a844.w * log2(sm_b)) * s936.z;
        float p_c = a392.y * a828.z * exp2(a828.w * log2(sm_c)) * s936.y;
        float p_d = a392.z * a844.x * exp2(a844.y * log2(sm_d)) * s936.z;

        float3 d_988 = float3(0.0f, 0.0f, 0.0f);
        if ((flags & 65536u) == 0u)
        {
            d_988.x = saturate(mad(-2.0f, input.col1.y, 1.0f)) * (s988_990.x - 0.5f);
            d_988.y = saturate(mad(4.0f, input.col1.y, -3.0f)) * (s988_990.y - 0.5f);
            d_988.z = saturate(mad(2.0f, input.col1.y, -1.0f)) * (s988_990.z - 0.5f);
        }
        float d1223 = 0.0f, d1224 = 0.0f;
        if ((flags & 4u) == 0u)
        {
            uint2 a736 = raw_load2(rv_A_2560, mbase + 736u);
            float v_r = (a736.x == 2u) ? s1007_09.z : ((a736.x == 1u) ? s1007_09.y : s1007_09.x);
            float v_g = (a736.y == 2u) ? s1007_09.z : ((a736.y == 1u) ? s1007_09.y : s1007_09.x);
            d1224 = (v_r - 0.5f) * saturate(mad(2.0f, input.col1.z, -1.0f));
            d1223 = (v_g - 0.5f) * saturate(mad(-2.0f, input.col1.z, 1.0f));
        }

        float  a552 = asfloat(raw_load1(rv_A_2560, mbase + 552u));
        float2 a440 = asfloat(raw_load2(rv_A_2560, mbase + 440u));
        float4 a412 = asfloat(raw_load4(rv_A_2560, mbase + 412u));
        float  p_mask = saturate(((1.0f - s143.y) * input.col1.z - a552) / (1.0f - a552));
        float  m_max  = max(max(p_a, a440.y * p_mask), max(p_c, p_d));
        float  m_blend = saturate(mad(a412.w, d_988.z, mad(a412.z, d_988.y, mad(a412.y, d_988.x, mad(a440.x, d1223, mad(a412.x, d1224, m_max))))));

        if ((flags & 131072u) == 0u && d_lo_idx != 0u)
        {
            uint tex_dlo = raw_load1(rv_A_1472, d_lo_idx * 64u + 36u);
            if (tex_dlo != 0u)
            {
                float4 s1349 = heap_tex2d(tex_dlo).SampleGrad(smp_64, d_lo_uv, d_lo_ddx, d_lo_ddy);
                m_blend = saturate(mad(s1349.x, 2.0f, m_blend - 1.0f));
            }
        }
        float  m_total = max(m_blend, p_b);
        float2 a700    = asfloat(raw_load2(rv_A_2560, mbase + 700u));
        st2_rgh_scale  = a528.z * p_b;
        st2_ao         = a528.z * mad(a700.y - a700.x, m_total, a700.x);
        st2_h_b        = p_b;
        st2_rgh        = d1224;
        st2_mask_z     = s936.z;
    }

    // Stage 2 Mid Decal (%1394..%1539)
    float mid_d_1538 = 0.0f, mid_d_1539 = 0.0f;
    float d2_nx = d1_nx, d2_ny = d1_ny, d2_last_y = st2_h_b;
    if ((flags & 16384u) == 0u)
    {
        uint d_mid_idx = b96.y >> 16u;
        if (d_mid_idx != 0u)
        {
            uint tex_dmid = raw_load1(rv_A_1472, d_mid_idx * 64u + 36u);
            if (tex_dmid != 0u)
            {
                uint4 dmid_hdr = raw_load4(rv_A_1472, d_mid_idx * 64u);
                float2 dmid_ddx, dmid_ddy;
                float2 dmid_uv = eval_decal_uv(dmid_hdr, uvg, dmid_ddx, dmid_ddy);
                float4 s1499 = heap_tex2d(tex_dmid).SampleGrad(smp_64, dmid_uv, dmid_ddx, dmid_ddy);
                float sat_z = saturate((s1499.z - 0.5f) * 2.0f);
                if (sat_z > asfloat(0x3dcccccd) && sat_z < asfloat(0x3f666666))
                {
                    d2_nx = mad(2.0f, s1499.x, d1_nx - 1.0f);
                    d2_ny = mad(2.0f, s1499.y, d1_ny - 1.0f);
                }
                d2_last_y  = s1499.y;
                mid_d_1538 = saturate(s1499.z + s1499.z);
                mid_d_1539 = sat_z;
            }
        }
    }

    // Stage 2 Palette Material & Micro-Detail Normal (%1550..%2372)
    uint  base_mat_off = (palette_base + col3_lo) * 100u;
    bool  has_c208_n   = c208.y != 0.0f;
    float2 det_n0      = has_c208_n ? n_base : float2(0.0f, 0.0f);

    uint  p20_word = raw_load1(rv_A_2720, base_mat_off + 20u);
    uint  p36_word = raw_load1(rv_A_2720, base_mat_off + 36u);
    float s_p20 = a2560_956 * f16tof32(p20_word);
    float s_p36 = a2560_956 * f16tof32(p36_word);
    float2 uv_p20 = float2(mad(asfloat(0x3b808081u), float((p20_word >> 16u) & 255u), s_p20 * input.tc0.z),
                           mad(asfloat(0x3b808081u), float(p20_word >> 24u),          s_p20 * input.tc0.w));
    float2 uv_p36 = float2(mad(asfloat(0x3b808081u), float((p36_word >> 16u) & 255u), s_p36 * input.tc0.z),
                           mad(asfloat(0x3b808081u), float(p36_word >> 24u),          s_p36 * input.tc0.w));

    float st2_w_512 = mid_d_1539;
    float st2_w_256 = mid_d_1538;
    float det_extra_b = 0.0f;
    float det_extra_c = 0.0f;
    float det_ny_out = d2_ny, det_nx_out = d2_nx;
    float det_bnx = det_n0.x, det_bny = det_n0.y;
    float det_rgh_mod = 0.0f;
    float det_2169 = d2_last_y;
    float st2_col_w = 0.0f;
    float st2_col_rgb_unused = input.col0.x;

    if ((flags & 512u) == 0u)
    {
        uint  p48_w = raw_load1(rv_A_2720, base_mat_off + 48u);
        bool  skip_512 = ((p48_w & 1u) == 1u) && (st2_ao >= 1.0f);
        if (!skip_512)
        {
            uint3 p24_3 = raw_load3(rv_A_2720, base_mat_off + 24u);
            uint2 p52_56_raw = raw_load2(rv_A_2720, base_mat_off + 52u); // 52, 56
            uint2 p64_2 = raw_load2(rv_A_2720, base_mat_off + 64u);
            uint3 p80_3 = raw_load3(rv_A_2720, base_mat_off + 80u);
            float4 s1732 = heap_tex2d(tex_m2.z).SampleGrad(smp_67, uv_p36, s_p36 * uvg.ddx_tc0_zw, s_p36 * uvg.ddy_tc0_zw);

            float3 ramp_slope = float3(float((p24_3.x >> 8u) & 255u), float((p24_3.y >> 8u) & 255u), float((p24_3.z >> 8u) & 255u));
            float3 ramp_bias  = float3(float(p24_3.x & 255u), float(p24_3.y & 255u), float(p24_3.z & 255u));
            // Wait: verify component packing of p24_3 in s2.txt lines 218-227!
            // %1738=p24.x>>8, %1741=p24.y>>8, %1744=p24.z>>8; %1746=p24.z&255, %1749=p24.z>>16, %1752=p24.y>>16, %1754=p24.y&255, %1759=p24.x&255, %1767=p24.x>>16
            float k_x = float(p24_3.z & 255u);
            float k_y = float((p24_3.z >> 8u) & 255u);
            float k_z = float((p24_3.z >> 16u) & 255u);
            float3 d_div = float3(
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * k_x * k_x),
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * k_y * k_y),
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * k_z * k_z)
            );
            float3 vcol_w = input.col0.xyz * asfloat(0x3b808081u);
            float h_y = saturate(exp2(log2(saturate(vcol_w.y * mad(float((p24_3.x >> 8u)  & 255u), s1732.y, float((p24_3.y >> 8u)  & 255u)))) * d_div.y));
            float h_x = saturate(exp2(log2(saturate(vcol_w.x * mad(float( p24_3.x         & 255u), s1732.x, float( p24_3.y         & 255u)))) * d_div.x));
            float h_z = saturate(exp2(log2(saturate(vcol_w.z * mad(float((p24_3.x >> 16u) & 255u), s1732.z, float((p24_3.y >> 16u) & 255u)))) * d_div.z));

            float h_sum = saturate(h_y + h_x + h_z);
            float a544  = asfloat(raw_load1(rv_A_2560, mbase + 544u));
            float d52_f = f16tof32(p52_56_raw.x);

            float s1898 = saturate(asfloat(0x437effffu) / float((p64_2.y >> 8u) & 255u)  * mad(asfloat(0xbb808081u), float(p64_2.y & 255u), h_y))
                        + saturate(asfloat(0x437effffu) / float((p64_2.x >> 8u) & 255u)  * mad(asfloat(0xbb808081u), float(p64_2.x & 255u), h_x));
            float s1915 = s1898 + saturate(asfloat(0x437effffu) / float(p64_2.y >> 24u) * mad(asfloat(0xbb808081u), float((p64_2.y >> 16u) & 255u), h_z));
            float s1914 = saturate(asfloat(0x437effffu) / float(p64_2.x >> 24u) * mad(d52_f, s143.z, -asfloat(0x3b808081u) * float((p64_2.x >> 16u) & 255u)));
            st2_w_512 = a544 * max(mid_d_1539, saturate(s1914 + saturate(s1915)));

            float s1928 = (asfloat(0x437effffu) / float((p80_3.y >> 8u) & 255u) * mad(asfloat(0xbb808081u), float(p80_3.y & 255u), h_y))
                        * (asfloat(0x437effffu) / float((p80_3.z >> 8u) & 255u));
            float s1938 = saturate(s1928) + saturate(
                (asfloat(0x437effffu) / float((p80_3.x >> 8u) & 255u) * mad(asfloat(0xbb808081u), float(p80_3.x & 255u), h_x))
              * (asfloat(0x437effffu) / float(p80_3.z & 255u)));
            float s1936 = (asfloat(0x437effffu) / float(p80_3.y >> 24u) * mad(asfloat(0xbb808081u), float((p80_3.y >> 16u) & 255u), h_z))
                        * (asfloat(0x437effffu) / float((p80_3.z >> 16u) & 255u));
            float s1941 = (asfloat(0x437effffu) / float(p80_3.x >> 24u) * mad(d52_f, s143.z, -asfloat(0x3b808081u) * float((p80_3.x >> 16u) & 255u)))
                        * (asfloat(0x437effffu) / float(p80_3.z >> 24u));
            det_extra_b = max(saturate(s1938 + saturate(s1936)), saturate(s1941));
            det_extra_c = saturate(st2_w_512);

            if (h_sum != 0.0f)
            {
                bool has_bump = (p48_w & 131072u) == 0u;
                float s_step_x = abs(s_p36) * max(q_tc0zw_dx.x, q_tc0zw_dy.x);
                float s_step_y = abs(s_p36) * max(q_tc0zw_dx.y, q_tc0zw_dy.y);
                float s_step   = sqrt(mad(s_step_y, s_step_y, s_step_x * s_step_x));
                uint  p40_w    = raw_load1(rv_A_2720, base_mat_off + 40u);
                float p40_lo   = float((p40_w >> 16u) & 255u);
                float p40_hi   = float(p40_w >> 24u);
                float p40_scl  = f16tof32(p40_w);

                if (has_bump)
                {
                    float4 s1983 = heap_tex2d(tex_m2.z).SampleGrad(smp_67, float2(uv_p36.x + s_step, uv_p36.y), s_p36 * uvg.ddx_tc0_zw, s_p36 * uvg.ddy_tc0_zw);
                    float4 s1989 = heap_tex2d(tex_m2.z).SampleGrad(smp_67, float2(uv_p36.x, uv_p36.y + s_step), s_p36 * uvg.ddx_tc0_zw, s_p36 * uvg.ddy_tc0_zw);

                    float hy_x = saturate(exp2(log2(saturate(vcol_w.y * mad(float((p24_3.x >> 8u)  & 255u), s1983.y, float((p24_3.y >> 8u)  & 255u)))) * d_div.y));
                    float hx_x = saturate(exp2(log2(saturate(vcol_w.x * mad(float( p24_3.x         & 255u), s1983.x, float( p24_3.y         & 255u)))) * d_div.x));
                    float hz_x = saturate(exp2(log2(saturate(vcol_w.z * mad(float((p24_3.x >> 16u) & 255u), s1983.z, float((p24_3.y >> 16u) & 255u)))) * d_div.z));

                    float hy_y = saturate(exp2(log2(saturate(vcol_w.y * mad(float((p24_3.x >> 8u)  & 255u), s1989.y, float((p24_3.y >> 8u)  & 255u)))) * d_div.y));
                    float hx_y = saturate(exp2(log2(saturate(vcol_w.x * mad(float( p24_3.x         & 255u), s1989.x, float( p24_3.y         & 255u)))) * d_div.x));
                    float hz_y = saturate(exp2(log2(saturate(vcol_w.z * mad(float((p24_3.x >> 16u) & 255u), s1989.z, float((p24_3.y >> 16u) & 255u)))) * d_div.z));

                    float h0_r = mad(asfloat(0xbb808081u), p40_lo, h_sum);
                    float hx_r = mad(asfloat(0xbb808081u), p40_lo, saturate(hy_x + hx_x + hz_x));
                    float hy_r = mad(asfloat(0xbb808081u), p40_lo, saturate(hy_y + hx_y + hz_y));
                    float s_inv = 1.0f / (asfloat(0x38d1b717u) + s_step);
                    float r_inv = asfloat(0x437effffu) / (p40_hi - p40_lo);
                    float sh_0  = saturate(h0_r * r_inv);
                    float sh_x  = saturate(hx_r * r_inv);
                    float sh_y  = saturate(hy_r * r_inv);
                    float dy_b  = (asfloat(0x3c23d70bu) * s_inv) * (sh_y - sh_0);
                    float dx_b  = (10.0f * (sh_x - sh_0)) * (asfloat(0x3a83126fu) * s_inv);
                    det_ny_out = mad(dy_b, p40_scl, d2_ny);
                    det_nx_out = mad(dx_b, p40_scl, d2_nx);
                    det_bny    = mad(dy_b, p40_scl, det_n0.y);
                    det_bnx    = mad(dx_b, p40_scl, det_n0.x);
                }
                else
                {
                    float h0_r = mad(asfloat(0xbb808081u), p40_lo, h_sum);
                    det_rgh_mod = saturate(h0_r * (asfloat(0x437effffu) / (p40_hi - p40_lo))) * (-p40_scl);
                }
            }
        }
    }

    // %2174: Stage 2 AlbedoTint (flags & 256 == 0)
    if ((flags & 256u) == 0u)
    {
        uint p48_w2 = raw_load1(rv_A_2720, base_mat_off + 48u);
        if (!(((p48_w2 & 1u) == 1u) && (det_extra_c >= 1.0f)))
        {
            uint3 p8_3  = raw_load3(rv_A_2720, base_mat_off + 8u);
            uint  p72_w = raw_load1(rv_A_2720, base_mat_off + 72u);
            float4 s_m2 = heap_tex2d(tex_m2.z).SampleGrad(smp_67, uv_p36, s_p36 * uvg.ddx_tc0_zw, s_p36 * uvg.ddy_tc0_zw);
            float4 s_m4 = heap_tex2d(tex_m4.x).SampleGrad(smp_67, uv_p20, s_p20 * uvg.ddx_tc0_zw, s_p20 * uvg.ddy_tc0_zw);
            bool use_m2 = ((p48_w2 >> 1u) & 1u) == 1u;
            float3 s_src = use_m2 ? s_m2.xyz : s_m4.xyz;

            float3 c_wt = unpack_u8_rgb(p8_3.x) * s_src + unpack_u8_rgb(p8_3.y);
            float3 p_dv = float3(
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * float(p8_3.z & 255u) * float(p8_3.z & 255u)),
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * float((p8_3.z >> 8u) & 255u) * float((p8_3.z >> 8u) & 255u)),
                100.0f / max(asfloat(0x3a83126fu), asfloat(0x3ac9925du) * float((p8_3.z >> 16u) & 255u) * float((p8_3.z >> 16u) & 255u))
            );
            float e0 = saturate(exp2(log2(saturate((asfloat(0x3b808081u) * c_wt.x) * saturate(mad(-(input.col0.z + input.col0.y) * asfloat(0x3b808081u), float((p72_w >> 16u) & 255u), input.col0.x)))) * p_dv.x));
            float e1 = saturate(exp2(log2(saturate((asfloat(0x3b808081u) * input.col0.y) * c_wt.y)) * p_dv.y));
            float e2 = saturate(exp2(log2(saturate((asfloat(0x3b808081u) * input.col0.z) * c_wt.z)) * p_dv.z));
            float mix_2349 = max(mid_d_1538, saturate(e0 + e1 + e2));
            st2_w_256 = mix_2349;
            float a548 = asfloat(raw_load1(rv_A_2560, mbase + 548u));
            st2_col_w = a548 * saturate(mad(asfloat(0xbb808081u), float(p72_w & 255u), mix_2349) * (asfloat(0x437effffu) / float((p72_w >> 8u) & 255u))) * (1.0f - st2_w_512);
        }
    }

    acc2_r = st2_rgh;
    acc2_h = st2_w_512;
    acc2_m = st2_col_w;
    acc2_rem = 1.0f - acc2_h - acc2_m;
    float st2_ao_out = st2_ao;
    float st2_w_out  = acc2_rem;
    float st2_one_minus_a = 1.0f;
    float st2_ny_out = det_ny_out, st2_nx_out = det_nx_out;

    // Clamped Decal 2 & 3 (flags & 4096 == 0)
    if ((flags & 4096u) == 0u)
    {
        float d_r = acc2_r, d_w = acc2_rem, d_m = acc2_m, d_h = acc2_h, d_rem = acc2_rem, d_oma = 1.0f;
        float d_ao = st2_ao_out, d_alast = det_2169, d_ny = 0.0f, d_nx = 0.0f, d_inv_ao = s285.z;
        eval_clamped_decal(
            b96.z & 65535u, false, rv_A_1472, smp_64, smp_71, uvg, s285.z,
            1.0f, acc2_rem, acc2_h, acc2_r, acc2_m, acc2_rem,
            acc2_rgb, acc2_e, col2_rgb,
            d_r, d_w, d_m, d_h, d_rem, d_oma, d_alast, d_ny, d_nx, d_inv_ao, st2_ramp_aux);

        float3 d3_ramp_unused = float3(0.0f, 0.0f, 0.0f);
        eval_clamped_decal(
            b96.x & 65535u, true, rv_A_1472, smp_64, smp_71, uvg, d_inv_ao,
            d_oma, d_rem, d_h, d_r, d_m, d_w,
            acc2_rgb, acc2_e, col2_rgb,
            acc2_r, st2_w_out, acc2_m, acc2_h, acc2_rem, st2_one_minus_a, det_2169, acc2_ny, acc2_nx, acc2_inv_ao, d3_ramp_unused);
        st2_ao_out = d_ao;
    }

    // Stage 3: Layering, slope triplanar, LUT, micro-ripples & biome layers (flags & 2 == 0)
    float3 ref_tc4_t = float3(input.tc4.x, input.tc4.y, input.tc4.z);
    float3 vtx_tc3   = input.tc3;
    float3 col_tc4_n = normalize(vtx_tc3);
    float4 c336      = asfloat(cbv_load4(rv_C_0, 336u));

    RawView rv_A_1344 = make_raw(table_entry(tbl_A, 1344u));
    RawView rv_B_128  = make_cbv(table_entry(tbl_B, 128u));
    float3 b128_off   = asfloat(cbv_load3(rv_B_128, 0u));

    float s3_ny = d2_ny, s3_nx = d2_nx, s3_bnx = det_bnx, s3_bny = det_bny, s3_rgh_mod = det_rgh_mod;
    float s3_acc_ny = acc2_ny, s3_acc_e = acc2_e;
    float3 s3_col2 = col2_rgb;
    float s3_acc_nx = acc2_nx;
    float s3_slope_w = 0.0f, s3_ao_w = 0.0f;

    uint  lay_mat0  = col3_lo;
    uint  lay_mat1  = 0u;
    float lay_w0    = 0.0f;
    float lay_w1    = 0.0f;
    float4 lay_vcol = float4(1.0f, 0.0f, 0.5f, 0.0f);
    float lay_c208  = c208.x;
    uint  lay_vflag = 0u;
    float lay_d5    = 0.5f;
    float lay_d7    = 0.5f;
    float s3_w_sum  = 0.0f;
    float s3_n_ao   = acc2_inv_ao;
    float s3_base_h = acc2_h;
    float s3_rem    = acc2_rem;
    float s3_slope_d_out = 0.0f;
    float4 s3_s143_mod = float4(s143.xyz, 0.0f);

    if ((flags & 2u) == 0u)
    {
        uint id_top = input.col3 >> 24u;
        uint id_mid = (input.col3 >> 16u) & 255u;
        uint a936   = raw_load1(rv_A_2560, mbase + 936u);
        uint m_idx_hi = (id_top != 255u && a936 != 0u) ? (a936 + id_top) : 0u;
        uint m_idx_lo = (id_mid != 255u && a936 != 0u) ? (a936 + id_mid) : 0u;

        if ((m_idx_hi | m_idx_lo) != 0u)
        {
            uint4 hdr_hi = raw_load4(rv_A_1472, m_idx_hi * 64u);
            uint2 hi_uv_sel = uint2((hdr_hi.x & 65280u) == 256u ? 1u : 0u, (hdr_hi.x & 65280u) == 512u ? 1u : 0u);
            float2 buv_hi = hi_uv_sel.x != 0u ? input.tc0.xy : (hi_uv_sel.y != 0u ? input.tc0.zw : input.tc1);
            float2 ddx_hi = hi_uv_sel.x != 0u ? uvg.ddx_tc0_xy : (hi_uv_sel.y != 0u ? uvg.ddx_tc0_zw : uvg.ddx_tc1_xy);
            float2 ddy_hi = hi_uv_sel.x != 0u ? uvg.ddy_tc0_xy : (hi_uv_sel.y != 0u ? uvg.ddy_tc0_zw : uvg.ddy_tc1_xy);
            float2 r0 = float2(f16tof32(hdr_hi.z), f16tof32(hdr_hi.z >> 16u));
            float2 r1 = float2(f16tof32(hdr_hi.w), f16tof32(hdr_hi.w >> 16u));
            float2 of = float2(f16tof32(hdr_hi.y), f16tof32(hdr_hi.y >> 16u));
            float2 hi_uv = float2(mad(buv_hi.x, r0.x, mad(buv_hi.y, r0.y, of.x)), mad(buv_hi.x, r1.x, mad(buv_hi.y, r1.y, of.y)));
            bool in_hi = (saturate(hi_uv.x) == hi_uv.x && hi_uv.y >= 0.0f && hi_uv.y <= 1.0f);
            if (in_hi)
            {
                uint tex_hi36 = raw_load1(rv_A_1472, m_idx_hi * 64u + 36u);
                float3 s3670 = float3(1.0f, 0.0f, 0.5f);
                if (tex_hi36 != 0u)
                {
                    float scl_hi = asfloat(raw_load1(rv_A_1472, m_idx_hi * 64u + 48u));
                    float2 g_ddx = scl_hi * float2(dot(r0, ddx_hi), dot(r1, ddx_hi));
                    float2 g_ddy = scl_hi * float2(dot(r0, ddy_hi), dot(r1, ddy_hi));
                    s3670 = heap_tex2d(tex_hi36).SampleGrad(smp_67, scl_hi * hi_uv, g_ddx, g_ddy).xyz;
                }
                lay_vcol.xyz = s3670;

                float a_mid0 = 0.0f, a_mid1 = 0.0f, a_mid2 = 0.0f, h_mid_d = 0.5f;
                int mat_mid_i = 0;
                float mid_blend_sum = s3_rem;
                float mid_b_x = 0.0f, mid_b_z = 0.0f;

                if (m_idx_lo != 0u)
                {
                    uint tex_lo44 = raw_load1(rv_A_1472, m_idx_lo * 64u + 44u);
                    if (tex_lo44 != 0u)
                    {
                        uint lo_hdr0 = raw_load1(rv_A_1472, m_idx_lo * 64u);
                        uint lo_32   = raw_load1(rv_A_1472, m_idx_lo * 64u + 32u);
                        float lo_scl = asfloat(raw_load1(rv_A_1472, m_idx_lo * 64u + 56u));
                        float lo_bias = asfloat(raw_load1(rv_A_2560, mbase + 212u));
                        uint sel_lo  = lo_hdr0 & 255u;
                        float2 l_uv  = (sel_lo == 1u) ? input.tc0.xy : ((sel_lo == 2u) ? input.tc0.zw : input.tc1);
                        float2 l_ddx = (sel_lo == 1u) ? uvg.ddx_tc0_xy : ((sel_lo == 2u) ? uvg.ddx_tc0_zw : uvg.ddx_tc1_xy);
                        float2 l_ddy = (sel_lo == 1u) ? uvg.ddy_tc0_xy : ((sel_lo == 2u) ? uvg.ddy_tc0_zw : uvg.ddy_tc1_xy);
                        float  b_mul = exp2(lo_bias) * lo_scl;
                        float4 s3771 = heap_tex2d(tex_lo44).SampleGrad(smp_67, lo_scl * l_uv, b_mul * l_ddx, b_mul * l_ddy);

                        uint band = uint(16.0f * s3771.z);
                        float ramp_a = saturate(2.084f * (s3771.x + asfloat(0xbf051eb8u))); // 0x40056042
                        uint b_bit0 = 1u << (band & 31u);
                        uint b_bit1 = 1u << ((band + 16u) & 31u);
                        if (tex_hi36 != 0u)
                        {
                            uint m16 = raw_load1(rv_A_1472, m_idx_lo * 64u + 16u);
                            a_mid0 = ((m16 & b_bit0) != 0u) ? ramp_a : 0.0f;
                        }
                        uint m20 = raw_load1(rv_A_1472, m_idx_lo * 64u + 20u);
                        float ramp_b = saturate(2.5f * (s3771.x + asfloat(0xbdcccccd)));
                        float a_3861 = ((m20 & b_bit0) == 0u) ? ramp_b : (((raw_load1(rv_A_1472, m_idx_lo * 64u + 28u) & b_bit1) != 0u) ? ramp_a : a_mid0);
                        uint m24 = raw_load1(rv_A_1472, m_idx_lo * 64u + 24u);
                        a_mid1 = ((m24 & b_bit0) != 0u) ? ramp_b : 0.0f;
                        a_mid2 = ((m24 & b_bit1) != 0u) ? ramp_b : 0.0f;

                        mat_mid_i = int(lo_32 + band) - int(palette_base);
                        uint mat_u32 = lo_32 + band;
                        uint lo_e48 = raw_load1(rv_A_2720, mat_u32 * 100u + 48u);
                        mid_b_x = s3_rem * a_3861;
                        mid_blend_sum = mad(s3_rem, -a_3861, s3_rem);

                        if ((lo_e48 & 128u) != 0u)
                        {
                            uint bit6 = (lo_e48 >> 6u) & 1u;
                            float d_y = s3771.y;
                            uint sub_k = (bit6 == 1u) ? asuint(ref_tc4_t.y * col_tc4_n.y) : bit6;
                            if (bit6 == 1u)
                                d_y = saturate(-dot(col_tc4_n, ref_tc4_t));
                            uint p8_a = raw_load1(rv_A_1344, (sub_k * 3u) * 76u + 8u);
                            uint p8_b = raw_load1(rv_A_1344, (sub_k * 3u + 1u) * 76u + 8u);
                            float3 n_w = float3(
                                mad(asfloat(0x3c010204u), float( p8_a        & 255u), -1.0f),
                                mad(asfloat(0x3c010204u), float((p8_a >> 8u) & 255u), -1.0f),
                                mad(asfloat(0x3c010204u), float((p8_a >> 16u)& 255u), -1.0f)
                            );
                            h_mid_d = saturate(mad(dot(input.tc10 + b128_off, n_w), f16tof32(p8_b), f16tof32(p8_b >> 16u)));
                        }
                        else
                        {
                            h_mid_d = s3771.y;
                        }
                    }
                }

                // Second sublayer (%4027..%4331)
                uint tex_hi40 = raw_load1(rv_A_1472, m_idx_hi * 64u + 40u);
                if (tex_hi40 != 0u)
                {
                    uint lo2_32 = raw_load1(rv_A_1472, m_idx_hi * 64u + 32u);
                    float scl2  = asfloat(raw_load1(rv_A_1472, m_idx_hi * 64u + 52u));
                    float bias2 = asfloat(raw_load1(rv_A_2560, mbase + 212u));
                    uint sel2   = hdr_hi.x & 255u;
                    float2 u2   = (sel2 == 1u) ? input.tc0.xy : ((sel2 == 2u) ? input.tc0.zw : input.tc1);
                    float2 d2x  = (sel2 == 1u) ? uvg.ddx_tc0_xy : ((sel2 == 2u) ? uvg.ddx_tc0_zw : uvg.ddx_tc1_xy);
                    float2 d2y  = (sel2 == 1u) ? uvg.ddy_tc0_xy : ((sel2 == 2u) ? uvg.ddy_tc0_zw : uvg.ddy_tc1_xy);
                    float b2m   = exp2(bias2) * scl2;
                    float4 s4105 = heap_tex2d(tex_hi40).SampleGrad(smp_67, scl2 * u2, b2m * d2x, b2m * d2y);

                    uint band2 = uint(16.0f * s4105.z);
                    uint mat2_u32 = lo2_32 + band2;
                    int mat2_i = int(mat2_u32) - int(palette_base);
                    uint b2_0 = 1u << (band2 & 31u);
                    float r2_a = saturate(asfloat(0x40056042u) * (s4105.x + asfloat(0xbf051eb8u)));
                    float c2_a = (tex_hi36 != 0u && (raw_load1(rv_A_1472, m_idx_hi * 64u + 16u) & b2_0) != 0u) ? (r2_a - a_mid1) : 0.0f;
                    float r2_b = saturate(2.5f * (s4105.x + asfloat(0xbdcccccd)));
                    float c2_b = saturate(((raw_load1(rv_A_1472, m_idx_hi * 64u + 20u) & b2_0) != 0u) ? (r2_b - a_mid2) : c2_a);

                    float w2_on  = c2_b * mid_blend_sum;
                    float w2_off = mad(-c2_b, mid_blend_sum, mid_blend_sum);

                    uint hi2_e48 = raw_load1(rv_A_2720, mat2_u32 * 100u + 48u);
                    float h2_d = s4105.y;
                    if ((hi2_e48 & 128u) != 0u)
                    {
                        uint bit6_2 = (hi2_e48 >> 6u) & 1u;
                        uint sub_k2 = (bit6_2 == 1u) ? asuint(ref_tc4_t.y * col_tc4_n.y) : bit6_2;
                        if (bit6_2 == 1u)
                            h2_d = saturate(-dot(col_tc4_n, ref_tc4_t));
                        uint p8_a = raw_load1(rv_A_1344, (sub_k2 * 3u) * 76u + 8u);
                        uint p8_b = raw_load1(rv_A_1344, (sub_k2 * 3u + 1u) * 76u + 8u);
                        float3 n_w = float3(
                            mad(asfloat(0x3c010204u), float( p8_a        & 255u), -1.0f),
                            mad(asfloat(0x3c010204u), float((p8_a >> 8u) & 255u), -1.0f),
                            mad(asfloat(0x3c010204u), float((p8_a >> 16u)& 255u), -1.0f)
                        );
                        h2_d = saturate(mad(dot(input.tc10 + b128_off, n_w), f16tof32(p8_b), f16tof32(p8_b >> 16u)));
                    }

                    bool pick_mid = w2_off > mid_b_x;
                    float max_hi = max(w2_on, mid_b_x);
                    lay_w1     = pick_mid ? max_hi : mid_b_x;
                    lay_mat1   = uint(pick_mid ? ((w2_on > mid_b_x) ? mat2_i : mat_mid_i) : mat_mid_i);
                    lay_d7     = pick_mid ? ((w2_on > mid_b_x) ? h2_d : h_mid_d) : h_mid_d;
                    s3_ao_w    = pick_mid ? ((w2_on > mid_b_x) ? c2_a : a_mid0) : a_mid0;

                    s3_rem     = pick_mid ? w2_off : max(w2_on, w2_off);
                    bool pick2 = !pick_mid && (w2_on > w2_off);
                    lay_mat0   = pick2 ? uint(mat2_i) : col3_lo;
                    lay_d5     = pick2 ? h2_d : 0.5f;
                    lay_c208   = pick2 ? c2_a : c208.x;
                    lay_vflag  = pick2 ? 1u : 0u;
                }
                else
                {
                    s3_rem   = mid_blend_sum;
                    lay_w1   = mid_b_x;
                    lay_mat1 = uint(mat_mid_i);
                    lay_d7   = h_mid_d;
                    s3_ao_w  = a_mid0;
                }
                lay_w0 = mid_b_x;
            }
        }
    }
    lay_w0 = lay_w1; // wait: %4356 = %4342 = %4308 = lay_w1, %4350 = %4336 = s3_rem!!
    // Fix exact mapping: %4350 = s3_rem (%4320), %4351 = lay_mat0 (%4324), %4355 = lay_mat1 (%4312), %4356 = lay_w1 (%4308)!

    // Micro ripples / wet offset (%4366..%4612)
    if (input.tc22 > asfloat(0x38d1b717u) && (flags & 32u) != 0u)
    {
        uint e48_m = raw_load1(rv_A_2720, (palette_base + lay_mat0) * 100u + 48u);
        if (((e48_m >> 9u) & 1u) == 1u)
        {
            uint tex_4064_id = table_entry(tbl_A, 4064u);
            uint tex_5504_id = table_entry(tbl_A, 5504u);
            float2 a1556 = asfloat(raw_load2(rv_A_2560, mbase + 1556u));
            float  r_log = exp2(5.0f * input.tc22);
            float  w_r1  = saturate(trunc(a1556.x * r_log) * a1556.y);
            float4 s4420 = heap_tex2d(tex_4064_id).SampleGrad(smp_67, asfloat(0x3ef5c28fu) * input.tc0.zw, asfloat(0x3ef5c28fu) * uvg.ddx_tc0_zw, asfloat(0x3ef5c28fu) * uvg.ddy_tc0_zw);
            float2 r_uv  = input.tc0.zw + mad(s4420.y, asfloat(0x3d9374bcu), asfloat(0xbd1374bcu));
            float  slice_92 = float(raw_load1(rv_A_2720, (palette_base + lay_mat0) * 100u + 92u) & 255u);
            float  a1576 = asfloat(raw_load1(rv_A_2560, mbase + 1576u));

            if (w_r1 > 0.0f)
            {
                float a1552 = asfloat(raw_load1(rv_A_2560, mbase + 1552u));
                float4 s4487 = heap_tex2darr(tex_5504_id).SampleGrad(smp_67, float3(a1552 * r_uv, round(slice_92 * asfloat(0x3b808081u))), a1552 * uvg.ddx_tc0_zw, a1552 * uvg.ddy_tc0_zw);
                float2 dn = mad(s4487.xy, 2.0f, -1.0f);
                s3_ny  = mad(dn.y, w_r1, s3_ny);
                s3_nx  = mad(dn.x, w_r1, s3_nx);
                s3_bnx = mad(dn.x, w_r1, s3_bnx);
                s3_bny = mad(dn.y, w_r1, s3_bny);
                s3_rgh_mod = mad(a1576, mad(s4487.w, 2.0f, -1.0f) * w_r1, s3_rgh_mod);
            }
            float2 a1568 = asfloat(raw_load2(rv_A_2560, mbase + 1568u));
            float  w_r2  = saturate(trunc(a1568.x * r_log) * a1568.y);
            if (w_r2 > 0.0f)
            {
                float a1564 = asfloat(raw_load1(rv_A_2560, mbase + 1564u));
                float4 s4581 = heap_tex2darr(tex_5504_id).SampleGrad(smp_67, float3(a1564 * r_uv, round(slice_92 * asfloat(0x3b808081u))), a1564 * uvg.ddx_tc0_zw, a1564 * uvg.ddy_tc0_zw);
                float2 dn = mad(s4581.xy, 2.0f, -1.0f);
                s3_ny  = mad(dn.y, w_r2, s3_ny);
                s3_nx  = mad(dn.x, w_r2, s3_nx);
                s3_bnx = mad(dn.x, w_r2, s3_bnx);
                s3_bny = mad(dn.y, w_r2, s3_bny);
                s3_rgh_mod = mad(a1576, mad(s4581.w, 2.0f, -1.0f) * w_r2, s3_rgh_mod);
            }
        }
    }

    // Triplanar slope blend (%4619..%4880)
    float s3_slope_y = 0.0f;
    if ((flags & 8u) == 0u)
    {
        bool hi_rem = (acc2_h > acc2_rem);
        uint mat_slp = (lay_w1 > s3_rem && lay_vflag == 0u) ? lay_mat1 : lay_mat0;
        float e4645 = hi_rem ? min(saturate(mad(acc2_rem, -2.0f, 1.0f)), acc2_h) : min(saturate(mad(acc2_h, -2.0f, 1.0f)), acc2_rem);
        uint e48_slp = raw_load1(rv_A_2720, (palette_base + mat_slp) * 100u + 48u);
        uint sub_s = (palette_base + mat_slp) * 3u;
        uint p52_s = raw_load1(rv_A_1344, sub_s * 76u + 52u);
        uint3 p36_s = raw_load3(rv_A_1344, sub_s * 76u + 36u);
        uint p0_s = raw_load1(rv_A_1344, sub_s * 76u);

        bool flip_uv = ((e48_slp >> 16u) & 1u) == 1u;
        float2 slp_s = float2(a2560_956 * f16tof32(p0_s >> 16u), a2560_956 * f16tof32(p0_s));
        float2 uv_t  = flip_uv ? input.tc0.wz : input.tc0.zw;
        float2 dx_t  = flip_uv ? uvg.ddx_tc0_zw.yx : uvg.ddx_tc0_zw;
        float2 dy_t  = flip_uv ? uvg.ddy_tc0_zw.yx : uvg.ddy_tc0_zw;

        float sl_0 = float(p52_s & 127u);
        float sl_1 = float(p36_s.x & 127u);
        float sl_o0 = round(trunc((c336.y >= 0.0f) ? c336.y : sl_0));
        float sl_o1 = round(trunc((c336.y >= 0.0f) ? c336.y : sl_1));

        float4 s4738 = heap_tex2darr(tex_m2.x).SampleGrad(smp_75, float3(slp_s.x * uv_t, sl_0),   slp_s.x * dx_t, slp_s.x * dy_t);
        float4 s4751 = heap_tex2darr(tex_m1.x).SampleGrad(smp_75, float3(slp_s.x * uv_t, sl_o0),  slp_s.x * dx_t, slp_s.x * dy_t);
        float4 s4754 = heap_tex2darr(tex_m2.x).SampleGrad(smp_75, float3(slp_s.y * uv_t, sl_1),   slp_s.y * dx_t, slp_s.y * dy_t);
        float4 s4758 = heap_tex2darr(tex_m1.x).SampleGrad(smp_75, float3(slp_s.y * uv_t, sl_o1),  slp_s.y * dx_t, slp_s.y * dy_t);

        float a540 = asfloat(raw_load1(rv_A_2560, mbase + 540u));
        float w_f0 = float((p52_s >> 8u) & 255u) * asfloat(0x3b808081u);
        float w_f1 = float((p36_s.x >> 8u) & 255u) * asfloat(0x3b808081u);
        float2 dn_s = float2(
            mad(mad(s4758.x, 2.0f, -1.0f), w_f1, mad(s4751.x, 2.0f, -1.0f) * w_f0),
            mad(mad(s4758.y, 2.0f, -1.0f), w_f1, mad(s4751.y, 2.0f, -1.0f) * w_f0)
        ) * e4645;
        float k24_0 = mad(asfloat(0x3c010204u), float(p52_s >> 24u), -1.0f) * (s4738.y + asfloat(0xbf008073u));
        float k16_0 = mad(asfloat(0x3c010204u), float((p52_s >> 16u) & 255u), -1.0f) * (s4738.z + asfloat(0xbf008073u));
        float k24_1 = mad(mad(asfloat(0x3c010204u), float(p36_s.x >> 24u), -1.0f), (s4754.y + asfloat(0xbf008073u)), k24_0);
        float k16_1 = mad(mad(asfloat(0x3c010204u), float((p36_s.x >> 16u) & 255u), -1.0f), (s4754.z + asfloat(0xbf008073u)), k16_0);
        float e2_d  = e4645 + e4645;
        s3_rgh_mod = mad(a540, e2_d * (s4754.x + asfloat(0xbf008073u)) * mad(asfloat(0x3c010204u), float((p36_s.z >> 16u) & 255u), -1.0f), s3_rgh_mod);
        s3_slope_d_out = a540 * (e2_d * k24_1);
        s3_slope_y     = a540 * (e2_d * k16_1);

        float2 add_nx_ny = a540 * (flip_uv ? dn_s.yx : dn_s.xy);
        bool en_tri = (((e48_slp >> 12u) & 1u) != 1u) || (((p36_s.x >> 7u) & 1u) != 0u);
        if (en_tri)
        {
            if (hi_rem) { s3_nx += add_nx_ny.x; s3_ny += add_nx_ny.y; }
            if (!hi_rem) { s3_bnx += add_nx_ny.x; s3_bny += add_nx_ny.y; }
        }
    }

    // Wet/water LUT layers (%4885..%5135)
    Texture2DArray<float4> tex_4885 = heap_tex2darr(tex_m2.x);
    float s3_w5010 = 0.0f, s3_w5015 = 0.0f;
    if ((flags & 512u) == 0u && acc2_h > 0.0f)
    {
        uint sub2_m = (palette_base + col3_lo) * 3u + 2u;
        uint2 l20_2 = raw_load2(rv_A_1344, sub2_m * 76u + 20u);
        uint  l16_w = raw_load1(rv_A_1344, sub2_m * 76u + 16u);
        uint  p56_w = raw_load1(rv_A_2720, base_mat_off + 56u);
        float4 lut1 = tex_4885.SampleLevel(
            smp_64,
            float3(saturate(s3_slope_d_out + s143.x), float(l20_2.x & 255u) * 0.00390625f + 0.001953125f, float((l20_2.x >> 8u) & 255u)),
            0.0f);
        float4 lut1_b = unpack_u8_rgba(l20_2.y);
        float3 l16_c  = unpack_u8_rgb(l16_w);
        float3 c_m1 = float3(
            mad(mad(asfloat(0xbb808081u), l16_c.x, lut1.x), st2_ao_out, asfloat(0x3b808081u) * l16_c.x),
            mad(mad(asfloat(0xbb808081u), l16_c.y, lut1.y), st2_ao_out, asfloat(0x3b808081u) * l16_c.y),
            mad(mad(asfloat(0xbb808081u), l16_c.z, lut1.z), st2_ao_out, asfloat(0x3b808081u) * l16_c.z)
        );
        s3_acc_ny = mad(asfloat(0x3b808081u) * acc2_h, mad(lut1_b.y - lut1_b.x, s285.x, lut1_b.x), s3_acc_ny);
        s3_acc_nx = mad(asfloat(0x3b808081u) * acc2_h, mad(lut1_b.w - lut1_b.z, s285.y, lut1_b.z), s3_acc_nx);
        s3_w5010  = (asfloat(0xbd20a0a1u) * acc2_h) * float(p56_w >> 24u);
        col2_rgb.z = mad(c_m1.z, acc2_h, col2_rgb.z);
        col2_rgb.y = mad(c_m1.x, acc2_h, col2_rgb.y);
        det_extra_b = mad(c_m1.y, acc2_h, det_extra_b);
        s3_w5015   = acc2_h * st2_ao_out;
    }

    float st3_ny_5130 = s3_acc_ny, st3_e_5131 = s3_w5010, st3_z_5132 = col2_rgb.z, st3_y_5133 = col2_rgb.y, st3_g_5134 = det_extra_b, st3_nx_5135 = s3_acc_nx;
    if ((flags & 256u) == 0u && acc2_m > 0.0f)
    {
        uint sub1_m = (palette_base + col3_lo) * 3u + 1u;
        uint2 l20_2 = raw_load2(rv_A_1344, sub1_m * 76u + 20u);
        uint  p56_w = raw_load1(rv_A_2720, base_mat_off + 56u);
        uint  p76_w = raw_load1(rv_A_2720, base_mat_off + 76u);
        float4 lut2_b = unpack_u8_rgba(l20_2.y);
        float u2_l = saturate(mad(asfloat(0xbb808081u), float(p76_w & 255u), st2_w_256) * (asfloat(0x437effffu) / float((p76_w >> 8u) & 255u)));
        float4 lut2 = tex_4885.SampleLevel(
            smp_64,
            float3(u2_l, float(l20_2.x & 255u) * 0.00390625f + 0.001953125f, float((l20_2.x >> 8u) & 255u)),
            0.0f);
        st3_e_5131  = mad(asfloat(0xbd20a0a1u) * acc2_m, float(p56_w >> 24u), s3_w5010);
        st3_ny_5130 = mad(asfloat(0x3b808081u) * acc2_m, mad(lut2_b.y - lut2_b.x, s285.x, lut2_b.x), s3_acc_ny);
        st3_nx_5135 = mad(asfloat(0x3b808081u) * acc2_m, mad(lut2_b.w - lut2_b.z, s285.y, lut2_b.z), s3_acc_nx);
        st3_z_5132  = mad(lut2.z, acc2_m, st3_z_5132);
        st3_y_5133  = mad(lut2.x, acc2_m, st3_y_5133);
        st3_g_5134  = mad(lut2.y, acc2_m, st3_g_5134);
    }

    // Shared Stage 3B & Stage 4A Biome Layer Blending
    float4 a2560_108 = asfloat(raw_load4(rv_A_2560, mbase + 108u));
    float4 a2560_136 = asfloat(raw_load4(rv_A_2560, mbase + 136u));
    float3 a2560_156_160_164 = float3(asfloat(raw_load1(rv_A_2560, mbase + 156u)), asfloat(raw_load1(rv_A_2560, mbase + 160u)), asfloat(raw_load1(rv_A_2560, mbase + 164u)));
    float3 a2560_168_172_176 = float3(asfloat(raw_load1(rv_A_2560, mbase + 168u)), asfloat(raw_load1(rv_A_2560, mbase + 172u)), asfloat(raw_load1(rv_A_2560, mbase + 176u)));
    float  a2560_100 = asfloat(raw_load1(rv_A_2560, mbase + 100u));
    float  a2560_128 = asfloat(raw_load1(rv_A_2560, mbase + 128u));
    float  a2560_104 = asfloat(raw_load1(rv_A_2560, mbase + 104u));
    float  a2560_132 = asfloat(raw_load1(rv_A_2560, mbase + 132u));

    float3 b_beer_8487 = float3(1.0f, 1.0f, 1.0f); // %8487, %8488, %8489
    float4 b_c32_r     = float4(acc2_rgb.zyx, acc2_e); // %8465=R, %8464=G, %8463=B, %8466=W(%3435)
    float  b_ny_5130   = st3_ny_5130, b_nx_5135 = st3_nx_5135, b_e_5131 = st3_e_5131;
    float  b_nx_8486   = 0.0f; // %6752/%8486
    float3 b_col_8482  = float3(st3_y_5133, st3_g_5134, st3_z_5132); // R=%8483, G=%8484, B=%8482
    float4 b_wat_8477  = float4(0.0f, 0.0f, 0.0f, 0.0f); // (%8480=x, %8479=y, %8478=z, %8477=w)
    float3 b_emi_8476  = float3(0.0f, 0.0f, 0.0f); // (%8473=R, %8470=G, %8468=B)
    float3 b_sss_8492  = float3(0.0f, 0.0f, 0.0f); // .x=%8492(B), .y=%8493(R), .z=%8494(G)
    float  b_spec_8469 = 0.0f;
    uint   b_bit27_8471 = 0u, b_p68_hi_8481 = 0u, b_tint_m = 0u, b_mat_8496 = 0u;
    float  b_ao_8472   = 1.0f, b_dp_8474 = 0.0f, b_emi_flg_8475 = 0.0f;
    float  b_tint_z    = c0.z, b_wsum = s3_w5015;
    float  b_em_main   = 0.0f; // %8467

    float one_minus_h = 1.0f - s3_base_h; // 1.0 - %3439
    float s3_w_ao     = (flags & 4096u) != 0u ? 1.0f : st2_one_minus_a; // %3447

    for (int pass_i = 0; pass_i < 2; ++pass_i)
    {
        bool is_s4 = (pass_i == 1);
        float pw = is_s4 ? s3_rem : lay_w1;
        if (!is_s4 && ((flags & 2u) != 0u || lay_w1 <= 0.0f)) continue;
        if ( is_s4 && s3_rem <= 0.0f) continue;

        uint pm = is_s4 ? lay_mat0 : lay_mat1;
        uint pe_idx = palette_base + pm;
        uint sub0 = pe_idx * 3u, sub1 = sub0 + 1u, sub2 = sub0 + 2u;
        uint pe48 = raw_load1(rv_A_2720, pe_idx * 100u + 48u);

        float d_ramp = is_s4 ? lay_d5 : lay_d7;
        if (is_s4 && lay_vflag == 0u)
        {
            if ((pe48 & 134217728u) != 0u)
            {
                float3 p56_64_72 = float3(
                    asfloat(raw_load1(rv_A_2560, mbase + 64u)),
                    asfloat(raw_load1(rv_A_2560, mbase + 68u)),
                    asfloat(raw_load1(rv_A_2560, mbase + 72u))
                );
                float a56 = asfloat(raw_load1(rv_A_2560, mbase + 56u));
                float a60 = asfloat(raw_load1(rv_A_2560, mbase + 60u));
                d_ramp = saturate(mad(a56, dot(input.tc10, p56_64_72), a60));
            }
            else
                d_ramp = saturate(s3_slope_d_out + s143.y);
        }

        uint lut_p = raw_load1(rv_A_1344, sub0 * 76u + 20u);
        uint c16_0 = raw_load1(rv_A_1344, sub0 * 76u + 16u);
        uint c72_0 = raw_load1(rv_A_1344, sub0 * 76u + 72u);
        float4 lut = tex_4885.SampleLevel(
            smp_64,
            float3(d_ramp, float(lut_p & 255u) * 0.00390625f + 0.001953125f, float((lut_p >> 8u) & 255u)),
            0.0f);

        float3 base_c = unpack_u8_rgb(c16_0) * asfloat(0x3b808081u);
        float  c_w = any(base_c != 0.0f) ? 0.0f : 1.0f;
        b_wsum = mad(c_w, pw, b_wsum);

        float pw_ao     = pw * one_minus_h;
        float log_pw_ao = log2(pw_ao);
        float s_b       = exp2(a2560_100 * log_pw_ao);
        float w_col     = (a2560_128 < s_b) ? ((a2560_156_160_164.x == 0.0f) ? s_b : 1.0f) : 0.0f;
        float alpha_c   = (asfloat(0x3b808081u) * w_col) * float(c72_0 >> 24u);

        bool  use_ramp = ((pe48 >> 28u) & 1u) != 0u;
        float w0 = use_ramp ? saturate(mad(d_ramp, -2.0f, 1.0f)) : 1.0f;
        float dh = d_ramp - 0.5f;
        float w1 = use_ramp ? saturate(mad(abs(dh), -2.0f, 1.0f)) : 0.0f;
        float w2 = use_ramp ? saturate(dh + dh) : 0.0f;

        if ((pe48 & 256u) != 0u)
            b_c32_r.xyz = mad(alpha_c.xxx, base_c.zyx, b_c32_r.xyz);
        float3 src_vtx = (!is_s4 || lay_vflag != 0u) ? lay_vcol.xyz : s143.xyz;
        if (((pe48 >> 30u) & 1u) != 0u)
            b_c32_r.xyz = mad(alpha_c.xxx, src_vtx.zyx, b_c32_r.xyz);

        float3 ram_c = base_c;
        if ((pe48 & 805306368u) != 0u)
        {
            float3 c0_m = unpack_u8_rgb(raw_load1(rv_A_1344, sub0 * 76u + 4u));
            float3 c1_m = unpack_u8_rgb(raw_load1(rv_A_1344, sub1 * 76u + 4u));
            float3 c2_m = unpack_u8_rgb(raw_load1(rv_A_1344, sub2 * 76u + 4u));
            float3 c_mix = (c0_m * w0 + c1_m * w1 + c2_m * w2) * asfloat(0x3b808081u);
            if (use_ramp) ram_c = c_mix;
            if (((pe48 >> 29u) & 1u) != 0u)
                b_c32_r.xyz = mad(c_mix.zyx, alpha_c.xxx, b_c32_r.xyz);
        }

        float3 cur_b   = lerp(ram_c, lut.xyz, c_w);
        float  mix_f   = is_s4 ? lay_c208 : s3_ao_w;
        float3 final_b = lerp(cur_b, src_vtx, mix_f);

        if ((pe48 & 16u) != 0u)
        {
            float s_w   = exp2(a2560_104 * log_pw_ao);
            float w_wat = (a2560_132 < s_w) ? ((a2560_156_160_164.y == 0.0f) ? s_w : 1.0f) : 0.0f;
            float4 w_mix = 0.0f.xxxx;
            if ((pe48 & 1024u) != 0u)
            {
                float3 wc0_r = unpack_u8_rgb(raw_load1(rv_A_1344, sub0 * 76u + 32u)) * asfloat(0x3b808081u);
                if (any(wc0_r != 0.0f)) w_mix = float4(wc0_r, 1.0f);
            }
            if (use_ramp)
            {
                float3 wc1_r = unpack_u8_rgb(raw_load1(rv_A_1344, sub1 * 76u + 32u)) * asfloat(0x3b808081u);
                float3 wc2_r = unpack_u8_rgb(raw_load1(rv_A_1344, sub2 * 76u + 32u)) * asfloat(0x3b808081u);
                float a1 = any(wc1_r != 0.0f) ? 1.0f : 0.0f;
                float a2 = any(wc2_r != 0.0f) ? 1.0f : 0.0f;
                w_mix = float4(w_mix.xyz * w0 + (a1 > 0.0f ? wc1_r : 0.0f.xxx) * w1 + (a2 > 0.0f ? wc2_r : 0.0f.xxx) * w2,
                               w_mix.w * w0 + a1 * w1 + a2 * w2);
            }
            b_wat_8477 += w_mix * w_wat;
        }

        uint p64_0 = raw_load1(rv_A_1344, sub0 * 76u + 64u);
        float3 sc0 = unpack_u8_rgb(p64_0);
        float3 sc_m = sc0;
        if (use_ramp)
        {
            float3 sc1 = unpack_u8_rgb(raw_load1(rv_A_1344, sub1 * 76u + 64u));
            float3 sc2 = unpack_u8_rgb(raw_load1(rv_A_1344, sub2 * 76u + 64u));
            sc_m = sc0 * w0 + sc1 * w1 + sc2 * w2;
        }
        b_sss_8492 = mad(asfloat(0x3b808081u).xxx, sc_m.zyx, b_sss_8492);

        float s_sc   = exp2(a2560_108.x * log_pw_ao);
        float w_spec = (a2560_136.x < s_sc) ? ((a2560_156_160_164.z == 0.0f) ? s_sc : 1.0f) : 0.0f;
        float spec_a = float(p64_0 >> 24u);
        if (use_ramp)
        {
            float sa1 = float(raw_load1(rv_A_1344, sub1 * 76u + 64u) >> 24u);
            float sa2 = float(raw_load1(rv_A_1344, sub2 * 76u + 64u) >> 24u);
            spec_a = spec_a * w0 + sa1 * w1 + sa2 * w2;
        }
        b_spec_8469 = mad(asfloat(0x3b808081u) * spec_a, w_spec, b_spec_8469);

        float s_ao = exp2(a2560_108.y * log_pw_ao);
        float w_ao = (a2560_136.y < s_ao) ? ((a2560_168_172_176.x == 0.0f) ? s_ao : 1.0f) : 0.0f;
        uint p68_0 = raw_load1(rv_A_1344, sub0 * 76u + 68u);
        float ao_m = float((p68_0 >> 16u) & 255u);
        if (use_ramp)
        {
            float ao1 = float((raw_load1(rv_A_1344, sub1 * 76u + 68u) >> 16u) & 255u);
            float ao2 = float((raw_load1(rv_A_1344, sub2 * 76u + 68u) >> 16u) & 255u);
            ao_m = ao_m * w0 + ao1 * w1 + ao2 * w2;
        }
        b_c32_r.w = mad(asfloat(0x3b808081u) * ao_m, w_ao, b_c32_r.w);

        uint p24_0 = raw_load1(rv_A_1344, sub0 * 76u + 24u);
        uint p60_0 = raw_load1(rv_A_1344, sub0 * 76u + 60u);
        float rm0_r = float(p24_0 & 255u), rm0_g = float((p24_0 >> 8u) & 255u), rm0_b = float((p24_0 >> 16u) & 255u);
        float rm0_a = float(p24_0 >> 24u) * asfloat(0x3b808081u);
        float p60_m0 = float((p60_0 >> 16u) & 255u) * asfloat(0x3b808081u);
        bool no_mask0 = (p60_0 & 16777216u) == 0u;

        float rgh_m, met_m;
        if (use_ramp)
        {
            uint p24_1 = raw_load1(rv_A_1344, sub1 * 76u + 24u), p60_1 = raw_load1(rv_A_1344, sub1 * 76u + 60u);
            uint p24_2 = raw_load1(rv_A_1344, sub2 * 76u + 24u), p60_2 = raw_load1(rv_A_1344, sub2 * 76u + 60u);
            float z0 = (no_mask0 ? (rm0_b * asfloat(0x3b808081u)) : p60_m0) * w0;
            float z1 = (((p60_1 >> 24u) & 1u) == 1u ? float((p60_1 >> 16u) & 255u) : float((p24_1 >> 16u) & 255u)) * asfloat(0x3b808081u) * w1;
            float z2 = (((p60_2 >> 24u) & 1u) == 1u ? float((p60_2 >> 16u) & 255u) : float((p24_2 >> 16u) & 255u)) * asfloat(0x3b808081u) * w2;
            float a0 = no_mask0 ? rm0_a : p60_m0;
            float a1 = (((p60_1 >> 24u) & 1u) == 1u ? float((p60_1 >> 16u) & 255u) : float(p24_1 >> 24u)) * asfloat(0x3b808081u);
            float a2 = (((p60_2 >> 24u) & 1u) == 1u ? float((p60_2 >> 16u) & 255u) : float(p24_2 >> 24u)) * asfloat(0x3b808081u);
            float base_z = z0 + z1 + z2;
            rgh_m = mad((a0 * w0 + a1 * w1 + a2 * w2) - base_z, s285.y, base_z);
            float mr = rm0_r * w0 + float(p24_1 & 255u) * w1 + float(p24_2 & 255u) * w2;
            float mg = rm0_g * w0 + float((p24_1 >> 8u) & 255u) * w1 + float((p24_2 >> 8u) & 255u) * w2;
            met_m = mad(mg - mr, s285.x, mr) * asfloat(0x3b808081u);
        }
        else
        {
            float base_z = no_mask0 ? (rm0_b * asfloat(0x3b808081u)) : p60_m0;
            rgh_m = mad((no_mask0 ? rm0_a : p60_m0) - base_z, s285.y, base_z);
            met_m = mad(rm0_g - rm0_r, s285.x, rm0_r) * asfloat(0x3b808081u);
        }
        b_ny_5130 = mad(pw, met_m, b_ny_5130);
        b_nx_5135 = mad(rgh_m, pw, b_nx_5135);

        float nym = float(p60_0 & 255u) * asfloat(0x3b808081u);
        float nxm = float((p60_0 >> 8u) & 255u) * asfloat(0x3b808081u);
        if (use_ramp)
        {
            uint p60_1b = raw_load1(rv_A_1344, sub1 * 76u + 60u);
            uint p60_2b = raw_load1(rv_A_1344, sub2 * 76u + 60u);
            nym = mad(asfloat(0x3b808081u), mad(float(p60_2b & 255u), w2, float(p60_1b & 255u) * w1), nym * w0);
            nxm = mad(asfloat(0x3b808081u), mad(float((p60_2b >> 8u) & 255u), w2, float((p60_1b >> 8u) & 255u) * w1), nxm * w0);
        }
        b_e_5131     = mad(nym, pw, b_e_5131);
        b_nx_8486    = mad(nxm, pw, b_nx_8486);
        b_bit27_8471 |= ((p60_0 >> 27u) & 1u);

        uint p12_0 = raw_load1(rv_A_1344, sub0 * 76u + 12u);
        uint p12_1 = raw_load1(rv_A_1344, sub1 * 76u + 12u);
        uint p12_2 = raw_load1(rv_A_1344, sub2 * 76u + 12u);
        float ndt = max(asfloat(0x38d1b717u), abs(dot(ref_tc4_t, col_tc4_n)));
        float e1l = f16tof32(p12_2), e1h = f16tof32(p12_2 >> 16u), e2h = max(0.0f, f16tof32(p12_1 >> 16u));
        float b_ex = asfloat(0xbfb8aa3bu) * max(0.0f, mad(abs(e1l), min(e1h, ((e1l > 0.0f) ? (1.0f / ndt) : ndt) * e2h) - e2h, e2h));
        float3 abs_l = exp2(b_ex * float3(f16tof32(p12_1), f16tof32(p12_0 >> 16u), f16tof32(p12_0)));
        b_beer_8487 = mad(abs_l - b_beer_8487, pw.xxx, b_beer_8487);

        float s_em = exp2(a2560_108.z * log_pw_ao);
        float w_em = (a2560_136.z < s_em) ? ((a2560_168_172_176.y == 0.0f) ? s_em : 1.0f) : 0.0f;
        float e_mask = (asfloat(0x3b808081u) * w_em) * float(c72_0 & 255u);
        if (e_mask > asfloat(0x3c23d70au))
        {
            uint c32_e = raw_load1(rv_A_1344, sub0 * 76u + 32u);
            float3 sq_b = sqrt(final_b);
            float em_use = ((pe48 & 16u) != 0u) ? 1.0f : 0.0f;
            float3 e_col = float3(
                mad(em_use, mad(asfloat(0x3b808081u), float( c32_e        & 255u), -sq_b.x), sq_b.x),
                mad(em_use, mad(asfloat(0x3b808081u), float((c32_e >> 8u) & 255u), -sq_b.y), sq_b.y),
                mad(em_use, mad(asfloat(0x3b808081u), float((c32_e >> 16u)& 255u), -sq_b.z), sq_b.z)
            );
            b_emi_8476 += e_col * e_mask;
            b_tint_z    = mad(asfloat(0x3c008081u), float((c72_0 >> 16u) & 255u), -1.0f);
            b_tint_m    = 8u;
            float em_a  = asfloat(0x3b808081u) * float((c72_0 >> 8u) & 255u);
            final_b     = final_b * em_a;
        }

        float s_dp = exp2(a2560_108.w * log2(pw));
        float w_dp = (a2560_136.w < s_dp) ? ((a2560_168_172_176.z == 0.0f) ? s_dp : 1.0f) : 0.0f;
        b_p68_hi_8481  = p68_0 >> 24u;
        b_ao_8472      = mad(mad(asfloat(0x3c40c0c2u), float(p68_0 & 255u), -b_ao_8472), w_dp, b_ao_8472);
        b_dp_8474      = mad(asfloat(0x3c40c0c2u) * w_dp, float((p68_0 >> 8u) & 255u), b_dp_8474);
        b_emi_flg_8475 = (b_p68_hi_8481 != 0u) ? pw_ao : 0.0f;
        if (((pe48 >> 13u) & 1u) != 0u)
        {
            uint p64_t = raw_load1(rv_A_1344, sub0 * 76u + 64u);
            b_spec_8469 = mad(asfloat(0x3b808081u) * pw, float(p64_t >> 24u), b_spec_8469);
            b_mat_8496  = pm;
        }
        b_col_8482 = mad((pw * s3_w_ao).xxx, final_b, b_col_8482);
    }

    // Stage 4B: Radial Color Mask (flags & 64 == 0) + HSV Saturation Adjust
    float m8698 = 0.0f, m8699 = 0.0f, m8700 = 0.0f, m8701 = 0.0f;
    if ((flags & 64u) == 0u)
    {
        uint  p92_m = raw_load1(rv_A_2720, base_mat_off + 92u);
        uint2 p0_m  = raw_load2(rv_A_2720, base_mat_off);
        uint  p48_m = raw_load1(rv_A_2720, base_mat_off + 48u);
        uint  p60_m = raw_load1(rv_A_2720, base_mat_off + 60u);
        float2 a76_m = asfloat(raw_load2(rv_A_2560, mbase + 76u));
        float2 a44_m = asfloat(raw_load2(rv_A_2560, mbase + 44u));

        float r_sc = a2560_956 * asfloat(0x3e48c8cau) * float(p92_m >> 24u);
        float4 s8548 = heap_tex2d(tex_m4.z).SampleGrad(smp_67, mad(r_sc, input.tc0.zw, a76_m), r_sc * uvg.ddx_tc0_zw, r_sc * uvg.ddy_tc0_zw);
        float3 k_mask = saturate(a44_m.y * mad(-a44_m.x, 1.0f - s8548.xyz, 1.0f));
        float  w_c0 = saturate(mad(float(p0_m.y & 255u), input.col0.w, float((p0_m.y >> 8u) & 255u)) * asfloat(0x3b808081u) * k_mask.y);
        float  w_c1 = float((p92_m >> 8u)  & 255u) * (asfloat(0x3b808081u) * k_mask.x);
        float  w_c2 = float((p92_m >> 16u) & 255u) * (asfloat(0x3b808081u) * k_mask.z);
        float  w_c3 = float( p0_m.x        & 255u) * input.col0.w + float((p0_m.x >> 8u) & 255u);

        float t1 = mad(mad(asfloat(0x3c008081u), float(p60_m >> 24u), -1.0f), w_c2,
                       mad(mad(asfloat(0x3c008081u), float((p60_m >> 8u) & 255u), -1.0f), w_c1, (asfloat(0x3b808081u) * w_c3) * k_mask.y));
        m8698 = clamp(t1, -1.0f, 1.0f);

        float3 ch0 = float3(((p48_m >> 21u) & 1u) != 0u ? w_c2 : 0.0f, ((p48_m >> 18u) & 1u) != 0u ? w_c1 : 0.0f, ((p48_m >> 24u) & 1u) != 0u ? w_c0 : 0.0f);
        float3 ch1 = float3(((p48_m >> 22u) & 1u) != 0u ? w_c2 : 0.0f, ((p48_m >> 19u) & 1u) != 0u ? w_c1 : 0.0f, ((p48_m >> 25u) & 1u) != 0u ? w_c0 : 0.0f);
        float3 ch2 = float3(((p48_m >> 23u) & 1u) != 0u ? w_c2 : 0.0f, ((p48_m >> 20u) & 1u) != 0u ? w_c1 : 0.0f, ((p48_m >> 26u) & 1u) != 0u ? w_c0 : 0.0f);
        m8699 = asfloat(0x3d20a0a1u) * saturate(ch0.x + ch0.y + ch0.z) * float(p60_m & 255u);
        m8701 = asfloat(0x3d20a0a1u) * saturate(ch1.x + ch1.y + ch1.z) * float((p60_m >> 16u) & 255u);
        m8700 = saturate(ch2.x + ch2.y + ch2.z);
    }

    // HSV Saturation & Color Tint Adjust (%8707..%8993)
    uint  p56_base = raw_load1(rv_A_2720, base_mat_off + 56u);
    float b_w56    = asfloat(0x3b808081u) * acc2_rem;
    float s8775    = saturate(mad(-b_w56 * m8699, float(p56_base & 255u), b_e_5131));
    float s8779    = saturate(mad( b_w56 * m8701, float(p56_base & 255u), b_nx_8486));
    float f_p0     = float( p56_base        & 255u) * acc2_rem;
    float f_p1     = float((p56_base >> 8u) & 255u) * acc2_m;
    float f_p2     = float((p56_base >> 16u)& 255u) * acc2_h;
    float a_f1     = asfloat(0x3b808081u) * mad(float(p56_base & 255u), acc2_rem, mad(float((p56_base >> 8u) & 255u), acc2_m, f_p2));
    float s8788    = saturate(mad(a_f1, m8700, b_nx_5135 + s3_slope_y));

    float rgb_r = b_col_8482.x, rgb_g = b_col_8482.y, rgb_b = b_col_8482.z;
    bool  g_lt_b = (rgb_g < rgb_b);
    float gb_max = max(rgb_g, rgb_b), gb_min = min(rgb_g, rgb_b);
    float r_gb_min = min(rgb_r, gb_max), v_hsv = max(rgb_r, gb_max), mn_hsv = min(r_gb_min, gb_min);
    float c_hsv = v_hsv - mn_hsv;
    float hue_base = (rgb_r < gb_max) ? (g_lt_b ? asfloat(0x3f2aaaabu) : asfloat(0xbeaaab2bu)) : (g_lt_b ? -1.0f : 0.0f);
    float h_hsv = abs(mad(r_gb_min - gb_min, 1.0f / mad(6.0f, c_hsv, asfloat(0x2edbe6ffu)), hue_base));
    float s_hsv = c_hsv / (v_hsv + asfloat(0x2edbe6ffu));

    float hsv_t_orig = (1.0f - b_wsum) * mad(2.0f, s143.y - 0.5f, s3_slope_d_out);
    float v_out = v_hsv;
    float s_out = s_hsv;
    float hsv_t = hsv_t_orig;
    uint sub2_base = (palette_base + col3_lo) * 3u + 2u;
    uint p28_0 = (hsv_t_orig > 0.0f || hsv_t_orig < 0.0f || m8698 != 0.0f) ? raw_load1(rv_A_1344, (palette_base + col3_lo) * 3u * 76u + 28u) : 0u;
    uint p28_2 = (hsv_t_orig > 0.0f || hsv_t_orig < 0.0f || m8698 != 0.0f) ? raw_load1(rv_A_1344, sub2_base * 76u + 28u) : 0u;

    if (hsv_t_orig < 0.0f)
    {
        float k_l = mad(mad(asfloat(0xbb808081u), mad(float((p28_0 >> 16u) & 255u), acc2_m + acc2_rem, float((p28_2 >> 16u) & 255u) * acc2_h), 0.0f), saturate(-hsv_t_orig), 1.0f);
        s_out = mad(-k_l, 1.0f - s_hsv, 1.0f);
        v_out = k_l * v_hsv;
        hsv_t = k_l;
    }
    else
    {
        float k_h = mad(mad(asfloat(0xbb808081u), mad(float(p28_0 >> 24u), acc2_m + acc2_rem, float(p28_2 >> 24u) * acc2_h), 0.0f), saturate(hsv_t), 1.0f);
        v_out = mad(-k_h, 1.0f - v_hsv, 1.0f);
        s_out = k_h * s_hsv;
    }
    if (m8698 != 0.0f)
    {
        float k_t = mad(-asfloat(0x3b808081u) * mad(float((p28_2 >> 8u) & 255u), acc2_h, float((p28_0 >> 8u) & 255u) * (acc2_rem + acc2_m)),
                        m8698 * (f_p2 + f_p0 + f_p1), 1.0f);
        v_out = mad(-k_t, 1.0f - v_out, 1.0f);
        s_out = k_t * s_out;
    }
    float3 s4_rgb = float3(
        mad(saturate(abs(mad(h_hsv, 6.0f, -3.0f)) - 1.0f) - 1.0f, s_out, 1.0f) * v_out, // R (%8992)
        mad(saturate(2.0f - abs(mad(6.0f, h_hsv, -2.0f))) - 1.0f, s_out, 1.0f) * v_out, // G (%8988)
        mad(saturate(2.0f - abs(mad(6.0f, h_hsv, -4.0f))) - 1.0f, s_out, 1.0f) * v_out  // B (%8990)
    );

    // Stage 5: Micro-detail blend + Spherical radial decal (flags & 4 == 0) + 1024 detail normal
    float  s5_d2ny   = s3_ny, s5_d2nx = s3_nx, s5_nby = n_base.y, s5_nbx = n_base.x;
    float  s5_bnx    = s3_bnx, s5_bny = s3_bny, s5_rghm = s3_rgh_mod, s5_nao = s3_n_ao;
    float3 s5_rgb    = s4_rgb;
    float3 s5_emi    = b_emi_8476; // (R=%9738, G=%9737, B=%9736)
    float  s5_em_m   = b_em_main;
    float  s5_rgh    = s8788;
    float  s5_met    = s8775;
    float  s5_spec   = s8779;
    float  s5_rem    = acc2_rem;
    float  s5_tint_z = b_tint_z;
    uint   s5_tint_m = b_tint_m;

    if ((flags & 4u) == 0u)
    {
        if (s3_base_h + st2_rgh_scale > 0.0f)
        {
            float  a480  = asfloat(raw_load1(rv_A_2560, mbase + 480u));
            uint   a712  = raw_load1(rv_A_2560, mbase + 712u);
            float4 a324  = asfloat(raw_load4(rv_A_2560, mbase + 324u));
            float4 a660  = asfloat(raw_load4(rv_A_2560, mbase + 660u));
            float2 a692  = asfloat(raw_load2(rv_A_2560, mbase + 692u));
            float  a872  = asfloat(raw_load1(rv_A_2560, mbase + 872u));
            float4 a748  = asfloat(raw_load4(rv_A_2560, mbase + 748u));
            float4 a592  = asfloat(raw_load4(rv_A_2560, mbase + 592u));
            float  a620  = asfloat(raw_load1(rv_A_2560, mbase + 620u));
            float2 a764  = asfloat(raw_load2(rv_A_2560, mbase + 764u));
            float2 a556  = asfloat(raw_load2(rv_A_2560, mbase + 556u));
            float3 a240  = asfloat(raw_load3(rv_A_2560, mbase + 240u));
            float  a40_s = asfloat(raw_load1(rv_A_2560, mbase + 40u));
            float  a200  = asfloat(raw_load1(rv_A_2560, mbase + 200u));

            float sc5   = a2560_956 * a480;
            float sl5   = float(a712);
            float sl5_o = round(trunc((c336.y >= 0.0f) ? c336.y : sl5));
            float4 s9114 = heap_tex2darr(tex_m2.x).SampleGrad(smp_75, float3(sc5 * input.tc0.zw, sl5),   sc5 * uvg.ddx_tc0_zw, sc5 * uvg.ddy_tc0_zw);
            float4 s9145 = heap_tex2darr(tex_m1.x).SampleGrad(smp_75, float3(sc5 * input.tc0.zw, sl5_o), sc5 * uvg.ddx_tc0_zw, sc5 * uvg.ddy_tc0_zw);

            float h_max = max(s3_base_h, st2_rgh_scale);
            float k9132 = saturate((input.col1.x - (a748.y - a748.z)) / a748.z);
            float k9184 = k9132 * k9132 * mad(k9132, -2.0f, 3.0f);
            float k9192 = k9184 * max(a748.x, a620 * st2_rgh_scale);
            float k9208 = mad(-a748.w, k9192, 1.0f);

            float k9141 = saturate((h_max - a872) / (1.0f - a872));
            float k9181 = k9141 * k9141;
            float k9229 = mad(k9141, -2.0f, 3.0f);
            float k9169 = saturate((h_max - a660.z) / (a660.w - a660.z));
            float k9189 = saturate((h_max - a660.x) / (a660.y - a660.x));
            float k9195 = saturate((h_max - a692.x) / (a692.y - a692.x));
            float k9210 = k9195 * k9195 * mad(k9195, -2.0f, 3.0f);
            float k9205 = saturate((h_max - a592.z) / (a592.w - a592.z));

            float h_r   = st2_rgh_scale - a556.x;
            float r_dv  = 1.0f / (a556.y - a556.x);
            float k9174 = saturate(h_r * r_dv);
            float k9198 = saturate(mad(-h_r, r_dv, 1.0f));

            s5_nbx   *= k9198;
            s5_nby   *= k9198;
            s5_bnx   *= k9198;
            s5_bny   *= k9198;
            s5_rghm  = mad(-k9174, s5_rghm, s5_rghm);
            s5_nao   = mad(k9174, 1.0f - s3_n_ao, s3_n_ao);
            s5_rem   = (1.0f - h_max) * acc2_rem;

            float z9228 = (s9114.z - 0.5f) * (a592.x + a592.x);
            float z9232 = mad(a324.y - a324.x, z9228, a324.x);
            float z9233 = mad(a324.w - a324.z, z9228, a324.z - b_em_main);
            float z9251 = mad(a764.y - a764.x, z9228, a764.x - z9232);

            s5_met   = saturate(mad(-a40_s * k9181, k9229, s8775));
            s5_spec  = saturate(mad( a200  * k9181, k9229, s8779));
            s5_rgb   = mad(mad(k9208.xxx, a240, -s4_rgb), k9210, s4_rgb);
            s5_em_m  = mad(k9189 * k9189 * z9233, mad(k9189, -2.0f, 3.0f), b_em_main);
            s5_rgh   = mad(k9169 * k9169 * mad(k9192, z9251, z9232 - s8788), mad(k9169, -2.0f, 3.0f), s8788);
            s5_d2nx  = mad(mad(a592.y * mad(s9145.x, 2.0f, -1.0f), k9205, -s3_nx), h_max, s3_nx);
            s5_d2ny  = mad(mad(a592.y * mad(s9145.y, 2.0f, -1.0f), k9205, -s3_ny), h_max, s3_ny);

            if (st2_rgh_scale > 0.0f)
            {
                float3 a720 = asfloat(raw_load3(rv_A_2560, mbase + 720u));
                float3 a632 = asfloat(raw_load3(rv_A_2560, mbase + 632u));
                float  s_r5 = a2560_956 * a720.z;
                float  sl_r = round(trunc((c336.y >= 0.0f) ? c336.y : float(asuint(a720.x))));
                float4 s9305 = heap_tex2darr(tex_m1.x).SampleGrad(smp_75, float3(s_r5 * input.tc0.zw, sl_r), s_r5 * uvg.ddx_tc0_zw, s_r5 * uvg.ddy_tc0_zw);
                float  k9321 = saturate((st2_rgh_scale - a632.y) / (a632.z - a632.y));
                float2 dn_r  = a632.x * mad(s9305.xy, 2.0f, -1.0f) * k9321;
                s5_nbx += dn_r.x; s5_nby += dn_r.y;
                s5_bnx += dn_r.x; s5_bny += dn_r.y;
            }
        }

        // Spherical radial decal (%9361..%9720)
        float4 a272 = asfloat(raw_load4(rv_A_2560, mbase + 272u));
        float  w_sph = saturate(a272.w);
        if (w_sph > 0.0f)
        {
            uint r_a448 = raw_load1(rv_A_448, (obj_id << 5u) | 24u);
            bool allow_sph = ((r_a448 & 131072u) != 0u) && (((raw_load1(rv_A_2720, (palette_base + col3_lo) * 100u + 48u) >> 3u) & 1u) != 0u);
            if (allow_sph)
            {
                float4 a288 = asfloat(raw_load4(rv_A_2560, mbase + 288u));
                float3 dp   = input.tc10 - a288.xyz;
                float  w_rad = saturate(mad(-length(dp), 1.0f / a288.w, 1.0f) * asfloat(0x40555555u)) * w_sph;
                if (w_rad > 0.0f)
                {
                    uint   a712_d = raw_load1(rv_A_2560, mbase + 712u);
                    float  a480_d = asfloat(raw_load1(rv_A_2560, mbase + 480u));
                    float  sc_d   = a2560_956 * a480_d;
                    float  sl_d   = round(trunc((c336.y >= 0.0f) ? c336.y : float(a712_d)));
                    float4 s9513  = heap_tex2darr(tex_m1.x).SampleGrad(smp_75, float3(sc_d * input.tc0.zw, sl_d), sc_d * uvg.ddx_tc0_zw, sc_d * uvg.ddy_tc0_zw);
                    float3 a596   = asfloat(raw_load3(rv_A_2560, mbase + 596u));
                    float  a116_s = asfloat(raw_load1(rv_A_2560, mbase + 116u));
                    float  a144_s = asfloat(raw_load1(rv_A_2560, mbase + 144u));

                    float k9544 = saturate((w_rad - a596.y) / (a596.z - a596.y));
                    float e9545 = exp2(a116_s * log2(w_rad));
                    s5_rem  = saturate(s5_rem - w_rad);
                    s5_em_m = mad(-w_rad, s5_em_m, s5_em_m);
                    s5_rgh  = mad(w_rad, 1.0f - s5_rgh, s5_rgh);
                    s5_rgb  = mad(a272.xyz - s5_rgb, w_rad.xxx, s5_rgb);
                    s5_d2nx = mad(mad(a596.x * mad(s9513.x, 2.0f, -1.0f), k9544, -s5_d2nx), w_rad, s5_d2nx);
                    s5_d2ny = mad(mad(a596.x * mad(s9513.y, 2.0f, -1.0f), k9544, -s5_d2ny), w_rad, s5_d2ny);

                    float w_sph_e = (a144_s < e9545) ? ((a2560_168_172_176.y == 0.0f) ? e9545 : 1.0f) : 0.0f;
                    uint  base_c72 = raw_load1(rv_A_1344, (palette_base + col3_lo) * 3u * 76u + 72u);
                    float em_sp = (asfloat(0x3b808081u) * w_sph_e) * float(base_c72 & 255u);
                    if (em_sp > asfloat(0x3c23d70au))
                    {
                        uint c32_s = raw_load1(rv_A_1344, (palette_base + col3_lo) * 3u * 76u + 32u);
                        float3 sq_s = sqrt(s5_rgb);
                        float  e_u  = (((raw_load1(rv_A_2720, (palette_base + col3_lo) * 100u + 48u) >> 4u) & 1u) != 0u) ? 1.0f : 0.0f;
                        float3 ec_s = mad(e_u.xxx, unpack_u8_rgb(c32_s) * asfloat(0x3b808081u) - sq_s, sq_s);
                        s5_emi   += ec_s * em_sp;
                        s5_tint_z = mad(asfloat(0x3c008081u), float((base_c72 >> 16u) & 255u), -1.0f);
                        s5_tint_m = 8u;
                        s5_rgb   *= (asfloat(0x3b808081u) * float((base_c72 >> 8u) & 255u));
                    }
                }
            }
        }
    }

    // 1024 detail normal (%9744..%9807)
    uint  det_act = 0u;
    float det_nx  = 1.0f, det_ny = 0.0f;
    uint  det_flg = s5_tint_m;
    if ((flags & 1024u) == 0u && !(b_emi_flg_8475 > 0.0f || !(b_spec_8469 > 0.0f)))
    {
        det_flg |= 4u;
        uint p44_d = raw_load1(rv_A_1344, (palette_base + b_mat_8496) * 3u * 76u + 44u);
        float sc_d = a2560_956 * f16tof32(p44_d);
        float4 s9788 = heap_tex2darr(tex_s14.w).SampleGrad(smp_75, float3(sc_d * input.tc0.zw, float(p44_d >> 24u)), sc_d * uvg.ddx_tc0_zw, sc_d * uvg.ddy_tc0_zw);
        det_act = 1u;
        det_nx  = mad(s9788.x, 2.0f, -1.0f);
        det_ny  = mad(s9788.y, 2.0f, -1.0f);
    }

    // Hoist quad steps for Voronoi glint unconditionally BEFORE divergent branch
    float v_v_coord = mad(a2560_956, input.tc0.z, 256.0f);
    float v_u_coord = mad(a2560_956, input.tc0.w, 256.0f);
    float vv0 = QuadReadLaneAt(v_v_coord, 0), vv1 = QuadReadLaneAt(v_v_coord, 1), vv2 = QuadReadLaneAt(v_v_coord, 2);
    float vu0 = QuadReadLaneAt(v_u_coord, 0), vu1 = QuadReadLaneAt(v_u_coord, 1), vu2 = QuadReadLaneAt(v_u_coord, 2);

    // Stage 6: 2-Octave Voronoi Glint (%9825..%11511)
    RawView rv_A_1760 = make_raw(table_entry(tbl_A, 1760u));
    float  g_ny = s5_d2ny, g_nx = s5_d2nx, g_rgh = s5_rgh;
    uint   g_flags = det_flg;
    if ((flags & 128u) == 0u && b_sss_8492.y > 0.0f)
    {
        g_flags |= 256u;
        float a96  = asfloat(raw_load1(rv_A_2560, mbase + 96u));
        float a124 = asfloat(raw_load1(rv_A_2560, mbase + 124u));
        float e9853 = exp2(a96 * log2(s5_rem));
        float w_gl  = (a124 < e9853) ? ((asfloat(raw_load1(rv_A_2560, mbase + 152u)) == 0.0f) ? e9853 : 1.0f) : 0.0f;

        float a1656 = asfloat(raw_load1(rv_A_1760, 1656u));
        float2 a1660 = asfloat(raw_load2(rv_A_1760, 1660u));

        float cell_n = float(uint(ceil(sqrt(max(1.0f, asfloat(0x45f09009u) / max(asfloat(0x38d1b717u), b_sss_8492.z * b_sss_8492.z))))));
        float inv_c  = 1.0f / cell_n;
        float span_m = max((abs(vv2 - vv0) + abs(vv1 - vv0)) * cell_n, (abs(vu2 - vu0) + abs(vu1 - vu0)) * cell_n);
        float mip_l  = max(0.0f, log2(max(asfloat(0x38d1b717u), a1656 * span_m)));
        float m3_d   = b_sss_8492.y * b_sss_8492.y * b_sss_8492.y;
        float b2_c   = b_sss_8492.x * b_sss_8492.x;

        if (!(mip_l < asfloat(0x38d1b717u)))
        {
            uint2 cell0; float best0_d2, n6_d2;
            voronoi_closest_cell(float2(v_u_coord * cell_n, v_v_coord * cell_n), cell0, best0_d2, n6_d2);
            uint h0_c1, h0_c2, h0_r1_raw, r1_0, r2_0; float r0_0;
            voronoi_cell_rand(cell0, h0_c1, h0_c2, h0_r1_raw, r0_0, r1_0, r2_0);

            // Carry exact %10450..%10459 state into octave 1 matching orig.ll
            float p1_p0 = m3_d, p1_p1 = b2_c, p1_p2 = asfloat(h0_c1), p1_p3 = asfloat(h0_c2);
            float p1_p4 = asfloat(h0_r1_raw);
            float p1_p5 = r0_0, p1_p6 = 0.0f, p1_p7 = 0.0f, p1_p8 = 0.0f, p1_p9 = n6_d2;

            if (r0_0 < m3_d)
            {
                float m2_0 = min(asfloat(0x3b752968u), 0.5f * (b2_c * b2_c));
                float d0   = sqrt(mad(b2_c, b2_c, -m2_0));
                float w_t  = mad(a1660.x, saturate(a1660.y * b2_c), 1.0f - a1660.x);
                float r1_f = float(r1_0) * asfloat(0x33800000u);
                float r2_f = frac(float(r2_0) * asfloat(0x33800000u));
                float r1_s = mad(-r1_f, w_t, 1.0f);
                float d_n  = mad(r1_f * w_t, d0 - 1.0f, 1.0f);
                float2 sc  = turns_sincos(r2_f);
                float mag  = sqrt(saturate(mad(-r1_s, 1.0f / d_n, 1.0f)));
                p1_p0 = mag; p1_p1 = sc.x; p1_p2 = sc.y; p1_p3 = r1_s;
                p1_p5 = float(r1_0); p1_p6 = 1.0f; p1_p7 = sc.x * mag; p1_p8 = sc.y * mag;
            }

            float exp_neg = exp2(-p1_p5);
            g_rgh = sqrt(mad(p1_p1 * p1_p0, 1.0f - exp_neg, s5_rgh * s5_rgh));
            float t_sq = (exp_neg * p1_p9) * (exp_neg * p1_p9);
            float fl_act = 1.0f, fl_nx = 0.0f, fl_ny = 0.0f;

            if (asfloat(0x38d1b717u) <= t_sq)
            {
                float fl_l = floor(p1_p5), fr_l = frac(p1_p5);
                if (fr_l >= 1.0f) fr_l = asfloat(0x3f7fffffu);
                float inv_l0 = 1.0f / (exp2(fl_l) * p1_p4);
                float inv_l1 = 1.0f / (exp2(fl_l + 1.0f) * p1_p4);

                float4 o_a = voronoi_octave1(float2(p1_p3 * inv_l0, p1_p2 * inv_l0), p1_p0, t_sq, a1660);
                float4 o_b = voronoi_octave1(float2(p1_p2 * inv_l1, p1_p3 * inv_l1), p1_p0, t_sq, a1660);
                float3 o_m = lerp(o_a.xyz, o_b.xyz, fr_l);
                float  rn  = rsqrt(dot(o_m, o_m));
                fl_act = (0.5f > fr_l) ? o_a.w : o_b.w;
                fl_nx  = rn * o_m.y;
                fl_ny  = rn * o_m.x;
            }
            if (fl_act > 0.0f)
            {
                g_nx = mad(fl_nx, w_gl, s5_d2nx);
                g_ny = mad(fl_ny, w_gl, s5_d2ny);
            }
        }
        else
        {
            g_nx = mad(vu1 - vu0, w_gl, s5_d2nx);
            g_ny = mad(vu0, w_gl, s5_d2ny);
        }
    }

    // Tangent-space rotation & world-space TBN transform (%11512..%11871)
    float2 rot_sc = turns_sincos(0.5f * input.tc6.w); // (sin, cos)
    float3 n_det_t = float3(0.0f, 0.0f, 1.0f);
    if ((flags & 1024u) == 0u && (b_emi_flg_8475 > 0.0f || b_spec_8469 > 0.0f))
    {
        if ((flags & 8u) == 0u)
        {
            n_det_t = normalize(mad(det_ny.xxx, float3(input.tc8.x, input.tc8.y, input.tc8.z),
                                    det_nx.xxx * float3(input.tc7.x, input.tc7.y, input.tc7.z)));
        }
        else
        {
            float dt_x = det_ny * input.tc5.w;
            float r_a  = mad(dt_x, rot_sc.y, det_nx * rot_sc.x);
            float r_b  = mad(det_nx, rot_sc.y, -(dt_x * rot_sc.x));
            n_det_t = normalize(float3(
                mad(r_b, input.tc5.x, r_a * input.tc6.x),
                mad(r_b, input.tc5.y, r_a * input.tc6.y),
                mad(r_b, input.tc5.z, r_a * input.tc6.z)
            ));
        }
    }

    bool   has_c_emi_8475 = b_emi_flg_8475 > 0.0f;
    uint   m_c32_sel = (b_c32_r.w > 0.0f) ? 33280u : (has_c_emi_8475 ? ((b_p68_hi_8481 > 32u) ? 98304u : 32768u)
                      : ((b_dp_8474 <= asfloat(0x3c23d70au)) ? ((det_act != 0u) ? g_flags : (g_flags & 507u)) : 2u));
    bool   any_c32_rgb = any(b_c32_r.xyz != 0.0f);
    uint   m_flg_11645 = any_c32_rgb ? 0u : (1u ^ ((b_c32_r.w > 0.0f) ? 1u : 0u));
    uint   m_flg_11646 = any_c32_rgb ? 64u : m_c32_sel;

    float2 n_m_xy = float2(s5_nbx, s5_nby);
    if ((flags & 8u) != 0u)
    {
        float nt_x = g_ny * input.tc5.w;
        n_m_xy = float2(mad(-nt_x, rot_sc.x, mad(g_nx, rot_sc.y, s5_nbx)),
                        mad(nt_x,  rot_sc.y, mad(g_nx, rot_sc.x, s5_nby)));
    }
    float nz_m = sqrt(max(asfloat(0x38d1b717u), 1.0f - dot(n_m_xy, n_m_xy)));
    float3 n_main_w = float3(
        mad(nz_m, input.tc4.x, mad(n_m_xy.y, input.tc6.x, n_m_xy.x * input.tc5.x)),
        mad(nz_m, input.tc4.y, mad(n_m_xy.y, input.tc6.y, n_m_xy.x * input.tc5.y)),
        mad(nz_m, input.tc4.z, mad(n_m_xy.y, input.tc6.z, n_m_xy.x * input.tc5.z))
    );
    float3 n_up_w   = float3(input.tc6.x, input.tc6.y, input.tc6.z);
    float3 n_side_w = float3(input.tc5.x, input.tc5.y, input.tc5.z);
    if ((flags & 8u) == 0u)
    {
        float3 b_ct   = cross(input.tc7.xyz, input.tc8.xyz);
        float  k_dot  = dot(col_tc4_n, normalize(b_ct));
        float3 w_ct_s = k_dot * normalize(cross(input.tc8.xyz, n_main_w));
        float3 t_ct   = cross(n_main_w, w_ct_s);
        float  k_t    = rsqrt(dot(t_ct, t_ct)) * k_dot;
        n_up_w   = k_t * t_ct;
        n_side_w = w_ct_s;
        float nz_b = sqrt(max(asfloat(0x38d1b717u), 1.0f - g_ny * g_ny - g_nx * g_nx));
        n_main_w = n_up_w * g_nx + nz_b * n_main_w + n_side_w * g_ny;
    }

    bool   has_coat_11795 = (m_flg_11645 != 0u);
    float  s_coat_met  = has_coat_11795 ? s5_met  : 0.0f;
    float  s_coat_spec = has_coat_11795 ? s5_spec : 0.0f;
    float3 s_coat_beer = has_coat_11795 ? b_beer_8487 : float3(1.0f, 1.0f, 1.0f);
    uint   flags_out   = has_coat_11795 ? m_flg_11646 : (m_flg_11646 & 131070u);

    float3 n_coat_w = float3(0.0f, 0.0f, 1.0f);
    if (m_flg_11645 != 0u && s_coat_met > 0.0f)
    {
        flags_out |= 1u;
        if ((flags & 8u) == 0u)
        {
            float nz_c = sqrt(max(asfloat(0x38d1b717u), 1.0f - s5_bnx * s5_bnx - s5_bny * s5_bny));
            n_coat_w = mad(nz_c.xxx, input.tc4.xyz, n_up_w * s5_bny + n_side_w * s5_bnx);
        }
        else
        {
            float  ct_x = s5_bny * input.tc5.w;
            float2 c_xy = float2(mad(ct_x, rot_sc.y, s5_bnx * rot_sc.x),
                                 mad(s5_bnx, rot_sc.y, -(ct_x * rot_sc.x)));
            float  nz_c = sqrt(max(asfloat(0x38d1b717u), 1.0f - dot(c_xy, c_xy)));
            n_coat_w = mad(nz_c.xxx, input.tc4.xyz, c_xy.y * input.tc5.xyz + c_xy.x * input.tc6.xyz);
        }
    }

    // Stage 7: Wetness, Porosity, Puddles & Rain Ripples (%11876..%12604)
    float  alb_max   = max(max(s5_rgb.x, s5_rgb.y), s5_rgb.z);
    float  emi_neg   = saturate(1.0f - s5_em_m);
    float2 a1760_320 = asfloat(raw_load2(rv_A_1760, 320u));
    float  poro_s    = saturate(mad(asfloat(0x3d23d70au), s5_tint_z, asfloat(0x3d23d70au)));
    float  por_t     = saturate((alb_max - a1760_320.x) / (a1760_320.y - a1760_320.x));
    float3 wet_rgb   = float3(
        mad(mad(poro_s, -por_t, s5_rgb.x), s5_em_m, por_t * poro_s),
        mad(mad(poro_s, -por_t, s5_rgb.y), s5_em_m, por_t * poro_s),
        mad(mad(poro_s, -por_t, s5_rgb.z), s5_em_m, por_t * poro_s)
    );
    if (any(b_wat_8477 != 0.0f))
    {
        wet_rgb = mad(b_wat_8477.xyz - wet_rgb, b_wat_8477.w.xxx, wet_rgb);
        emi_neg = mad(saturate(1.0f - max(max(b_wat_8477.x, b_wat_8477.y), b_wat_8477.z)) - emi_neg, b_wat_8477.w, emi_neg);
    }
    float3 dry_rgb_ao  = (emi_neg * s5_rgb) * s5_nao;
    float3 wet_rgb_ao  = wet_rgb * s5_nao;
    float4 a1760_304   = asfloat(raw_load4(rv_A_1760, 304u));
    float2 a1760_1728  = asfloat(raw_load2(rv_A_1760, 1728u));
    float  fog_d       = saturate((input.pos.w - a1760_304.z) / (a1760_304.w - a1760_304.z));
    float  w_root      = 1.0f - sqrt(abs(a1760_1728.x));
    float  k_w         = (a1760_1728.x > 0.0f) ? (1.0f / w_root) : w_root;
    float  f_12063     = (a1760_1728.y - fog_d) * k_w;
    float  f_12078;
    if (a1760_1728.y > fog_d)
        f_12078 = (a1760_1728.y * fog_d) / (f_12063 + fog_d);
    else
        f_12078 = mad((1.0f - a1760_1728.y) * (fog_d - 1.0f), 1.0f / ((asfloat(0x3f800008u) - fog_d) - f_12063), 1.0f);
    float  k_12089     = mad(a1760_304.y - a1760_304.x, saturate(f_12078), a1760_304.x);
    float  w_12093     = k_12089 * (mad(0.5f, s5_rghm + 1.0f, asfloat(0xbefcfcfdu)));
    float  w_12094     = max(asfloat(0x3e31ceafu), mad(-input.tc4.x, col_tc4_n.x, mad(-col_tc4_n.y, col_tc4_n.y, -input.tc4.z * col_tc4_n.z)));

    float rain_w = 0.0f;
    if ((flags & 2048u) == 0u && (flags & 8u) == 0u)
    {
        uint  a448_p = raw_load1(rv_A_448, (obj_id << 5u) | 24u);
        bool  is_p_en = ((a448_p & 131072u) != 0u) && (((raw_load1(rv_A_2720, (palette_base + col3_lo) * 100u + 48u) >> 3u) & 1u) != 0u);
        float p_mask  = is_p_en ? (float((a448_p >> 8u) & 255u) * asfloat(0x3b808081u)) : 1.0f;
        float a188_r  = asfloat(raw_load1(rv_A_2560, mbase + 188u));
        uint  a304_r  = raw_load1(rv_A_2560, mbase + 304u);
        float a188_s  = a188_r * p_mask;
        bool  r_bit0  = (a304_r & 1u) == 1u;
        bool  r_act   = (p_mask > 0.0f) && (r_bit0 || (a188_s > asfloat(0x38d1b717u)));
        if (r_act)
        {
            float3 w_p = input.tc10 + b128_off;
            float  p496_f = f16tof32(raw_load1(rv_A_1600, 496u));
            float  k12261 = r_bit0 ? 0.0f : saturate(mad(20.0f, -mad(-f16tof32(a304_r >> 16u), p_mask, w_p.z), 1.0f));
            float  k12264 = max((p496_f < 0.0f) ? a188_s : p496_f, k12261);
            if ((raw_load1(rv_A_1600, 532u) & 4u) != 0u)
            {
                float r_c = f16tof32(raw_load1(rv_A_1600, 492u) >> 16u);
                float k_r = saturate(1.0f - (1.0f / mad(r_c + 1.0f, r_c + 1.0f, -(r_c * r_c))) * mad(-r_c, r_c, dot(col_tc4_n, col_tc4_n))); // %3483 = dot(tc3_n, tc3_n) = 1
                if (k_r > asfloat(0x3a83126fu))
                {
                    float3 tc13_r = input.tc13;
                    bool z_dom  = (abs(tc13_r.z) > abs(tc13_r.y)) && (abs(tc13_r.z) > abs(tc13_r.x));
                    float s_ax  = z_dom ? (w_p.y * (tc13_r.y > 0.0f ? -1.0f : 1.0f)) : max(abs(w_p.z), 0.0f);
                    float a_12354 = z_dom ? w_p.x : abs(tc13_r.x);
                    float u_p0  = z_dom ? w_p.x : ((abs(tc13_r.z) <= abs(tc13_r.y) && a_12354 < abs(tc13_r.y)) ? w_p.x : w_p.y);
                    float u_p1  = z_dom ? s_ax : w_p.z;
                    uint  a480_2 = raw_load2(rv_A_1600, 480u).x;
                    float a1040 = asfloat(raw_load1(rv_A_2560, mbase + 1040u));
                    float uv_s0 = f16tof32(a480_2 >> 16u), uv_o = f16tof32(raw_load2(rv_A_1600, 480u).y >> 16u);
                    float uv_s1 = f16tof32(a480_2);
                    float4 s12434 = heap_tex2d(table_entry(tbl_A, 3616u)).SampleLevel(smp_67, float2(mad(uv_s0, u_p0, uv_o), mad(uv_s0, s_ax, uv_o)), 0.0f);
                    float  k12383 = mad(asfloat(0xbf733333u), k12264, 1.0f);
                    float  r12443 = (s12434.x < k12383) ? 0.0f : s12434.x;
                    float  v_12481 = a1040, v_12482 = 0.0f;
                    if (!z_dom && abs(tc13_r.z) <= abs(tc13_r.y) && a_12354 >= abs(tc13_r.y) && a1040 > asfloat(0x3e99999au))
                    {
                        float4 s12460 = heap_tex2d(table_entry(tbl_A, 3680u)).SampleLevel(smp_67, float2(mad(uv_s1, u_p1, uv_o), mad(uv_s1, w_p.y + 1.0f, uv_o)), 0.0f);
                        float k12464  = saturate(mad(a1040, k12264, asfloat(0xbe99999au)) * 10.0f);
                        float k12471  = saturate((k12464 + s12460.x - 1.0f) / (asfloat(0x3c23d700u) + k12464));
                        v_12481 = k12464;
                        v_12482 = (k12471 > 0.0f && k12471 >= r12443) ? (k12471 * k12264) : 0.0f;
                    }
                    float k12563 = r12443;
                    if (v_12482 != 0.0f || s12434.w != 0.0f)
                    {
                        float p500 = f16tof32(raw_load1(rv_A_1600, 500u));
                        float k12518 = saturate(mad(asfloat(0xbee66667u) * (1.0f - v_12481), p500, asfloat(0x3f19999au)));
                        float k12498 = saturate(mad(asfloat(0x411ffffeu), -(abs(n_main_w.z) - 0.5f), 1.0f));
                        float k12553 = saturate((1.0f / (asfloat(0x3f19999au) - k12518)) * mad(asfloat(0x3f181063u) * s12434.w * k12264, k12498, -k12518));
                        float k12554 = max(k12553, v_12482);
                        k12563 = (k12554 > 0.0f) ? saturate(asfloat(0x3fd55555u) * k12554) : r12443;
                    }
                    float k12588 = mad(asfloat(0x3f010101u), 1.0f, -f16tof32(raw_load1(rv_A_1600, 504u) >> 16u));
                    float k12591 = saturate(20.0f * mad(k12588, k12264, asfloat(0xbd4ccccdu)));
                    rain_w = k12563 * k_r * k12591 * saturate(10.0f * (0.5f + n_main_w.z));
                }
            }
        }
    }

    // Stage 8 & 9: Hoist ALL Quad ops BEFORE final alpha_fail discard & GBuffer branches
    uint q_fail = alpha_fail ? 1u : 0u;
    uint q_sum_x = q_fail + QuadReadAcrossX(q_fail);
    bool all_quad_live = (q_sum_x + QuadReadAcrossY(q_sum_x)) == 0u;

    RawView rv_B_192 = make_cbv(table_entry(tbl_B, 192u));
    float2  b192_68  = asfloat(cbv_load2(rv_B_192, 68u));
    uint    a1760_1520 = raw_load1(rv_A_1760, 1520u);
    float   dith_base = frac(mad(asfloat(0x3d897143u), mad(asfloat(0x40b2d2d8u), float((a1760_1520 + 19u) & 63u), input.pos.x),
                                 asfloat(0x3bbf4590u) * mad(asfloat(0x40b2d2d8u), float((a1760_1520 + 19u) & 63u), input.pos.y)));
    float   dith_f   = frac(asfloat(0x4253ee82u) * dith_base);
    float   dith_u   = mad(dith_f, 2.0f, -1.0f);

    // Quad material flag reductions (B 12675 vs B 12774)
    bool q_em, q1, q2, q3, q4, q5, q_mode5;
    if (all_quad_live)
    {
        float3 c32_t = b_c32_r.xyz + float3(QuadReadAcrossX(b_c32_r.x), QuadReadAcrossX(b_c32_r.y), QuadReadAcrossX(b_c32_r.z));
        q_em = ((c32_t.x + QuadReadAcrossY(c32_t.x)) > 0.0f)
            || ((c32_t.y + QuadReadAcrossY(c32_t.y)) > 0.0f)
            || ((c32_t.z + QuadReadAcrossY(c32_t.z)) > 0.0f);

        float dp_t = b_dp_8474 + QuadReadAcrossX(b_dp_8474);
        q1 = (dp_t + QuadReadAcrossY(dp_t)) > 0.0f;

        float cm_t = s_coat_met + QuadReadAcrossX(s_coat_met);
        q2 = (cm_t + QuadReadAcrossY(cm_t)) > 0.0f;

        float sp_a = abs(b_spec_8469) + QuadReadAcrossX(abs(b_spec_8469));
        q3 = (sp_a + QuadReadAcrossY(sp_a)) > 0.0f;

        float cw_t = b_c32_r.w + QuadReadAcrossX(b_c32_r.w);
        q4 = (cw_t + QuadReadAcrossY(cw_t)) > 0.0f;

        uint hi_x = b_p68_hi_8481 + QuadReadAcrossX(b_p68_hi_8481);
        q5 = ((hi_x + QuadReadAcrossY(hi_x)) != 0u);

        float hm_t = h_base + QuadReadAcrossX(h_base);
        q_mode5 = (hm_t + QuadReadAcrossY(hm_t)) > 0.0f;
    }
    else
    {
        q_em    = any(b_c32_r.xyz != 0.0f);
        q1      = b_dp_8474 > 0.0f;
        q2      = s_coat_met > 0.0f;
        q3      = b_spec_8469 != 0.0f;
        q4      = b_c32_r.w > 0.0f;
        q5      = b_p68_hi_8481 != 0u;
        q_mode5 = h_base > 0.0f;
    }

    // Hoist Toksvig AA quad normal derivatives unconditionally BEFORE Stage 9 branches
    float aa_coat_sq = toksvig_aa_diff_sq(n_coat_w);
    float aa_main_sq = toksvig_aa_diff_sq(n_main_w);

    float a1760_1568 = asfloat(raw_load1(rv_A_1760, 1568u));
    float rgh_coat   = ((flags_out & 1u) != 0u)
        ? saturate(sqrt(min(asfloat(0x3e3851ecu), (asfloat(0x3e22f983u) * aa_coat_sq) * (a1760_1568 + 1.0f))) + s_coat_spec)
        : s_coat_spec;

    float a1600_308 = asfloat(raw_load1(rv_A_1600, 308u));
    float rgh_main  = g_rgh;
    float det_rgh   = a1600_308;
    if ((flags_out & 8u) == 0u)
    {
        if ((flags_out & 128u) == 0u)
            rgh_main = saturate(sqrt(min(asfloat(0x3e3851ecu), (asfloat(0x3e22f983u) * aa_main_sq) * (a1760_1568 + 1.0f))) + g_rgh);
    }
    else
    {
        det_rgh = saturate(sqrt(min(asfloat(0x3e3851ecu), (asfloat(0x3e22f983u) * aa_main_sq) * (a1760_1568 + 1.0f))) + a1600_308);
    }

    // Main GBuffer octahedral normal (%13020..%13095)
    float  ao_out    = 1.0f - rgh_main;
    float3 main_oct  = nrm_oct_l1(n_main_w);
    uint   n_pk0     = uint(mad(asfloat(0x44ffe000u), main_oct.x, asfloat(0x44ffe000u)));
    uint   n_pk1     = uint(mad(asfloat(0x44ffe000u), main_oct.y, asfloat(0x44ffe000u)));
    uint   n_or      = (n_pk1 << 12u) | n_pk0;
    float3 n_unp_f   = float3(float(n_pk0 & 255u), float((n_or >> 8u) & 255u), float((n_or >> 16u) & 255u));
    float3 n_tgt1    = n_unp_f * asfloat(0x3b808081u);
    uint   n_pk_re   = (uint(n_unp_f.z) << 16u) | (uint(n_unp_f.y) << 8u) | uint(n_unp_f.x);
    float2 n_rec     = mad(asfloat(0x3a000801u), float2(float(n_pk_re & 4095u), float((n_pk_re >> 12u) & 4095u)), -1.0f);
    float  n_rec_z   = (1.0f - abs(n_rec.x)) - abs(n_rec.y);
    float  n_rec_t   = saturate(-n_rec_z);
    float2 n_rec_xy  = n_rec + float2((n_rec.x >= 0.0f) ? -n_rec_t : n_rec_t, (n_rec.y >= 0.0f) ? -n_rec_t : n_rec_t);
    float3 n_oct     = normalize(float3(n_rec_xy, n_rec_z));

    // Pre-cascade default aux & mode (%13117..%13138)
    float aux_pre  = q_mode5 ? h_base : ((flags_out == 0u) ? 0.5f : 0.0f);
    uint  mode_pre = q_mode5 ? 5u : 0u;
    if ((flags_out & 512u) != 0u && q4)
    {
        aux_pre  = b_c32_r.w;
        mode_pre = (((flags_out >> 11u) & 16u) | 9u);
    }

    // Stage 9 Priority Cascade (14 reachable modes matching s8.txt & s9.txt 100%)
    bool b0  = (flags_out & 1u)     != 0u;
    bool b1  = (flags_out & 2u)     != 0u;
    bool b2  = (flags_out & 4u)     != 0u;
    bool b3  = (flags_out & 8u)     != 0u;
    bool b6  = (flags_out & 64u)    != 0u;
    bool b9  = (flags_out & 512u)   != 0u;
    bool b15 = (flags_out & 32768u) != 0u;
    bool b16 = (flags_out & 65536u) != 0u;

    float4 t5_out = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float  t2_w   = aux_pre;
    uint   mode_g = mode_pre;

    RawView rv_A_1312 = make_raw(table_entry(tbl_A, 1312u));

    if (b0 && b2 && q2 && q3)
    {
        // M13 (%13146)
        float  min_q13; float2 q13; uint s13;
        frisvad_project_quant(n_det_t, n_oct, true, mad(dith_f, asfloat(0x3d020821u), asfloat(0xbc820821u)),
                              63.0f, asfloat(0x3c820821u), min_q13, q13, s13);
        float2 c13_h = frisvad_hemi_pack(n_coat_w, n_oct, true);
        float  t5_x13 = mad(asfloat(0x3e808081u), float(s13 & 3u), asfloat(0x3e7cfcfdu) * min_q13);
        t5_out = float4(t5_x13, rgh_coat, c13_h.x, c13_h.y);
        t2_w   = mad(asfloat(0x3efefeffu), s_coat_met, mad(asfloat(0x3f008081u), (b_bit27_8471 != 0u) ? 1.0f : 0.0f, 0.0f));
        mode_g = 13u;
    }
    else if (b0 && b15 && q2 && q5)
    {
        // M14 / M15 (%13260..%13426)
        uint b_hi = ((b_p68_hi_8481 << 3u) + 248u) & 248u;
        if (!b16)
        {
            // M14
            float min_q14; float2 q14; uint s14;
            frisvad_project_quant(n_coat_w, n_oct, true, mad(dith_f, asfloat(0x3c008081u), asfloat(0xbb808081u)),
                                  255.0f, asfloat(0x3b808081u), min_q14, q14, s14);
            float y14 = asfloat(0x3b808081u) * float(b_hi | s14);
            t5_out = float4(s5_nao, y14, min_q14, rgh_coat);
            t2_w   = mad(asfloat(0x3efefeffu), s_coat_met, mad(asfloat(0x3f008081u), (b_bit27_8471 != 0u) ? 1.0f : 0.0f, 0.0f));
            mode_g = 14u;
        }
        else
        {
            // M15
            float  y15   = asfloat(0x3b808081u) * float((b_hi | (b_bit27_8471 != 0u ? 1u : 0u)) & 255u);
            float2 c15_h = frisvad_hemi_pack(n_coat_w, n_oct, false);
            float  dt15  = mad(dith_f, asfloat(0x3e088889u), asfloat(0xbd888889u));
            uint   b15_v = (uint(15.0f * saturate(rgh_coat + dt15)) << 4u) | uint(15.0f * saturate(s_coat_met + dt15));
            t5_out = float4(s5_nao, y15, c15_h.x, c15_h.y);
            t2_w   = asfloat(0x3b808081u) * float(b15_v & 255u);
            mode_g = 15u;
        }
    }
    else if (b0 && b1 && q1 && q2)
    {
        // M16 (%13450..%13525)
        float2 c16_h = frisvad_hemi_pack(n_coat_w, n_oct, false);
        float  l16   = saturate(0.5f * (b_ao_8472 - 1.0f));
        float  dt16  = mad(dith_f, asfloat(0x3e088889u), asfloat(0xbd888889u));
        uint   b16_v = (uint(15.0f * saturate(rgh_coat + dt16)) << 4u) | uint(15.0f * saturate(s_coat_met + dt16));
        float  y16   = mad(asfloat(0x3efefeffu), l16, (b_bit27_8471 != 0u) ? asfloat(0x3f008081u) : 0.0f);
        t5_out = float4(asfloat(0x3eaaaaabu) * b_dp_8474, y16, c16_h.x, c16_h.y);
        t2_w   = asfloat(0x3b808081u) * float(b16_v & 255u);
        mode_g = 16u;
    }
    else if (b2 && b3)
    {
        // M18 (%13633..%13766)
        float min_q18; float2 q18; uint s18;
        frisvad_project_quant(n_det_t, n_oct, false, mad(dith_f, asfloat(0x3c810204u), asfloat(0xbc010204u)),
                              127.0f, asfloat(0x3c010204u), min_q18, q18, s18);
        bool  flip18_s = (q18.x * q18.y) < 0.0f;
        bool  flip18_b = flip18_s ? (abs(q18.x) >= abs(q18.y)) : (abs(q18.x) < abs(q18.y));
        float y18      = mad(asfloat(0x3f008081u), flip18_b ? 1.0f : 0.0f,
                             mad(asfloat(0x3e7efeffu), flip18_s ? -b_spec_8469 : b_spec_8469, asfloat(0x3e7efeffu)));
        float dc18     = mad(dith_f, asfloat(0x3c9e8e0au), asfloat(0xbc1e8e0au));
        uint  rg56     = (uint(31.0f * linear_to_srgb_ch(saturate(s5_emi.y + dc18))) << 5u)
                       |  uint(31.0f * linear_to_srgb_ch(saturate(s5_emi.x + dc18)));
        uint  b5       = (uint(31.0f * linear_to_srgb_ch(saturate(s5_emi.z + dc18))) << 10u) | rg56;
        t5_out = float4(min_q18, y18, asfloat(0x3b808081u) * float(rg56 & 255u), asfloat(0x3b808081u) * float((b5 >> 8u) & 255u));
        t2_w   = aux_pre;
        mode_g = 18u;
    }
    else if (b1 && b3)
    {
        // M20 (%13779..%13806)
        t5_out = float4(1.0f, asfloat(0x3eaaaaabu) * b_dp_8474, saturate(0.5f * (b_ao_8472 - 1.0f)), 1.0f - s285.w);
        t2_w   = aux_pre;
        mode_g = 20u;
    }
    else if (b6 && b9 && q4 && q_em)
    {
        // M23 (%13826..%13905)
        float  s23 = asfloat(raw_load1(rv_A_1312, 4u));
        uint   e23 = encode_rgbe8_u32(s23 * b_c32_r.xyz);
        t5_out = unpack_u8_rgba(e23) * asfloat(0x3b808081u);
        t2_w   = aux_pre;
        mode_g = 23u;
    }
    else if (b6 && b15 && q5)
    {
        // M24 (%13934..%14101)
        float  s24 = asfloat(raw_load1(rv_A_1312, 4u));
        uint   e24 = encode_rgbe8_u32(s24 * b_c32_r.xyz);
        float  min_q24; float2 q24; uint s24_bits;
        frisvad_project_quant(n_det_t, n_oct, false, mad(dith_f, asfloat(0x3d842108u), asfloat(0xbd042108u)),
                              31.0f, asfloat(0x3d042108u), min_q24, q24, s24_bits);
        uint   k24  = (b_p68_hi_8481 - 1u) & 7u;
        uint   u24  = (((k24 << 8u) & 512u) | (k24 & 1u) | ((k24 << 16u) & 262144u) | (e24 & 510u)) | (e24 & 0xFFFBFC00u);
        t5_out = unpack_u8_rgba(u24) * asfloat(0x3b808081u);
        t2_w   = mad(asfloat(0x3e008081u), float(s24_bits), asfloat(0x3df8f8f9u) * min_q24);
        mode_g = 24u;
    }
    else if (b0 && q2)
    {
        // M1 (%14185..%14270)
        float3 c_oct = nrm_oct_l1(n_coat_w);
        uint   p1_0  = uint(mad(asfloat(0x44ffe000u), c_oct.x, asfloat(0x44ffe000u)));
        uint   p1_1  = uint(mad(asfloat(0x44ffe000u), c_oct.y, asfloat(0x44ffe000u)));
        uint   or1   = (p1_1 << 12u) | p1_0;
        t5_out = float4(rgh_coat, asfloat(0x3b808081u) * float(p1_0 & 255u), asfloat(0x3b808081u) * float((or1 >> 8u) & 255u), asfloat(0x3b808081u) * float((or1 >> 16u) & 255u));
        t2_w   = mad(asfloat(0x3efefeffu), s_coat_met, mad(asfloat(0x3f008081u), (b_bit27_8471 != 0u) ? 1.0f : 0.0f, 0.0f));
        mode_g = 1u;
    }
    else if (b3)
    {
        // M7 (%14564)
        t5_out = float4(s5_emi.x, s5_emi.y, s5_emi.z, det_rgh);
        t2_w   = aux_pre;
        mode_g = 7u;
    }
    else if (b2 && q3)
    {
        // M2 (%14432)
        float min_q2; float2 q2_r; uint s2_bits;
        frisvad_project_quant(n_det_t, n_oct, false, mad(dith_f, asfloat(0x3c810204u), asfloat(0xbc010204u)),
                              127.0f, asfloat(0x3c010204u), min_q2, q2_r, s2_bits);
        bool  flip2_s = (q2_r.x * q2_r.y) < 0.0f;
        bool  flip2_b = flip2_s ? (abs(q2_r.x) >= abs(q2_r.y)) : (abs(q2_r.x) < abs(q2_r.y));
        float y2      = mad(asfloat(0x3f008081u), flip2_b ? 1.0f : 0.0f,
                            mad(asfloat(0x3e7efeffu), flip2_s ? -b_spec_8469 : b_spec_8469, asfloat(0x3e7efeffu)));
        t5_out = float4(min_q2, y2, 0.0f, 0.0f);
        t2_w   = aux_pre;
        mode_g = 2u;
    }
    else if (b1 && q1)
    {
        // M3 (%14763)
        t5_out = float4(1.0f, asfloat(0x3eaaaaabu) * b_dp_8474, saturate(0.5f * (b_ao_8472 - 1.0f)), 1.0f);
        t2_w   = aux_pre;
        mode_g = 3u;
    }
    else if (b15 && q5)
    {
        // M11 / M12 (%14973..%15359)
        uint hi11 = ((b_p68_hi_8481 << 3u) + 248u) & 248u;
        if (!b16)
        {
            float min_q11; float2 q11; uint s11;
            frisvad_project_quant(n_det_t, n_oct, false, mad(dith_f, asfloat(0x3c008081u), asfloat(0xbb808081u)),
                                  255.0f, asfloat(0x3b808081u), min_q11, q11, s11);
            float y11 = asfloat(0x3b808081u) * float(hi11 | s11);
            t5_out = float4(s5_nao, y11, min_q11, det_rgh);
            t2_w   = aux_pre;
            mode_g = 11u;
        }
        else
        {
            float y12 = asfloat(0x3b808081u) * float(hi11);
            t5_out = float4(s5_nao, y12, s5_emi.z, det_rgh);
            t2_w   = aux_pre;
            mode_g = 12u;
        }
    }
    else if (b6 && q_em)
    {
        // M4 (%15540..%15608)
        float  s4_e = asfloat(raw_load1(rv_A_1312, 4u));
        uint   e4_u = encode_rgbe8_u32(s4_e * b_c32_r.xyz);
        t5_out = unpack_u8_rgba(e4_u) * asfloat(0x3b808081u);
        t2_w   = aux_pre;
        mode_g = 4u;
    }

    float t2_aux = (flags_out != 0u && mode_g == 0u) ? 0.5f : t2_w;

    // Final dithering & GBuffer packing (%15935..%16129)
    float3 tgt0_xyz = saturate(dry_rgb_ao);
    float3 tgt_wet  = saturate(wet_rgb_ao);
    if ((flags_out & 1u) != 0u && q2)
    {
        float3 d_base = (asfloat(0x3b808081u) * (1.0f - s_coat_beer)) * dith_u;
        tgt0_xyz = saturate(mad(s_coat_beer, dry_rgb_ao, d_base));
        tgt_wet  = saturate(mad(s_coat_beer, wet_rgb_ao, d_base));
    }

    float  inv_15992 = 1.0f / (a1760_304.y * (asfloat(0x40384a12u) * w_12094));
    float  w_16017   = w_12093 * inv_15992;
    float  dt_fin    = mad(dith_f, asfloat(0x3c008081u), asfloat(0xbb808081u));
    float  sgn_w     = asfloat((asuint(w_16017) & 0x80000000u) | (asuint(sqrt(abs(w_16017))) & 0x7FFFFFFFu));
    float  sat_16050 = saturate(mad(sgn_w, 0.5f, 0.5f));

    uint a1760_1804  = raw_load1(rv_A_1760, 1804u);
    uint t0_w_byte   = mode_g & 255u;
    if ((a1760_1804 & 2097152u) != 0u)
    {
        bool hi_flag = ((raw_load1(rv_A_448, (obj_id << 5u) | 24u) & 131072u) != 0u)
                    && (((raw_load1(rv_A_2720, (palette_base + col3_lo) * 100u + 48u) >> 3u) & 1u) != 0u);
        t0_w_byte = (t0_w_byte & 127u) | (hi_flag ? 128u : 0u);
    }

    if (alpha_fail)
        discard;

    PSOutput O;
    O.target0 = float4(tgt0_xyz, asfloat(0x3b808081u) * float(t0_w_byte));
    O.target1 = float4(ao_out, n_tgt1);
    O.target2 = float4(sqrt(1.0f - sqrt(1.0f - tgt_wet.x)),
                       sqrt(1.0f - sqrt(1.0f - tgt_wet.y)),
                       sqrt(1.0f - sqrt(1.0f - tgt_wet.z)),
                       t2_aux);
    O.target3 = float4(saturate(sat_16050 + dt_fin),
                       saturate(rain_w + dt_fin),
                       asfloat(0x3b808081u) * float(b64_20 & 255u),
                       asfloat(0x3b808081u) * float((b64_20 >> 8u) & 255u));
    float inv_tc19_w = 1.0f / input.tc19.w;
    O.target4 = float2(mad(input.tc19.x, inv_tc19_w, -input.pos.x) + 0.5f * b192_68.x,
                       mad(input.tc19.y, inv_tc19_w, -input.pos.y) + 0.5f * b192_68.y);
    O.target5 = t5_out;
    return O;
}
