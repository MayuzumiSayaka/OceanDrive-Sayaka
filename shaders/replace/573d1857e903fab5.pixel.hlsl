// 573d1857e903fab5, pixel shader (GBuffer surface + puddle/wetness + stochastic detail + SpecAA).
// Clean native SM 6.6 HLSL replacement:
// - Preserves exact ISG1/OSG1 signatures, interpolation modes, bindings (b0, s0/s1, t252/t253,
//   SamplerDescriptorHeap[66/67/75/82]), and QuadReadLaneAt / quad_sum semantics.
// - Hoists and deduplicates all t252/t253 raw & CBV lookups (8 RawViews + 2 CbvViews) and coalesces
//   contiguous loads into Load2/Load3/Load4.
// - Eliminates dead constant-0 QuadOp, IEEE rcp classification selects, frac >= 1.0 selects,
//   f16 upper-16 VGPR bit-packing, and signed-zero negation bloat.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

SamplerComparisonState s0 : register(s0, space0);
SamplerState           s1 : register(s1, space0);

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

uint  cbv_load1(RawView v, uint off) { return v.buf.Load (min(v.base + off, MAX_BYTE)); }
uint2 cbv_load2(RawView v, uint off) { return v.buf.Load2(min(v.base + off, MAX_BYTE)); }
uint3 cbv_load3(RawView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }
uint  raw_load1(RawView v, uint off) { return v.buf.Load (raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

Texture2D<float4> heap_tex2d(uint slot) {
    return ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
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

float srgb_to_linear(float c) {
    return (c > 0.04045f) ? exp2(2.4000001f * log2(0.947867334f * (c + 0.055f))) : (0.0773993805f * c);
}

float quad_sum_f(float v) {
    float s = v + QuadReadAcrossX(v);
    return s + QuadReadAcrossY(s);
}

uint quad_sum_u(uint v) {
    uint s = v + QuadReadAcrossX(v);
    return s + QuadReadAcrossY(s);
}

struct PSInput {
    noperspective float4 pos  : SV_Position;
    linear        float4 col0 : COLOR0;
    linear        float4 col1 : COLOR1;
    linear        float4 tc0  : TEXCOORD0;
    linear        float3 tc1  : TEXCOORD1;
    linear        float4 tc4  : TEXCOORD4;
    linear        float3 tc3  : TEXCOORD3;
    linear        float  tc9  : TEXCOORD9;
    linear        float4 tc10 : TEXCOORD10;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
};

PSOutput main(PSInput input) {
    uint tbl0    = ud[2].x;
    uint tbl1    = ud[2].y;
    uint tbl2    = ud[2].z;
    uint mat_off = ud[3].z;

    RawView rv_x448  = make_raw(tbl0, 448u);
    RawView rv_x2752 = make_raw(tbl0, 2752u);
    RawView rv_x1600 = make_raw(tbl0, 1600u);
    RawView rv_y32   = make_raw(tbl1, 32u);
    RawView rv_y96   = make_raw(tbl1, 96u);
    RawView rv_x2848 = make_raw(tbl0, 2848u);
    RawView cbv_z0   = make_cbv(tbl2, 0u);
    RawView cbv_y160 = make_cbv(tbl1, 160u);
    RawView rv_x1760 = make_raw(tbl0, 1760u);

    SamplerState s_66 = SamplerDescriptorHeap[66];
    SamplerState s_67 = SamplerDescriptorHeap[67];
    SamplerState s_75 = SamplerDescriptorHeap[75];
    SamplerState s_82 = SamplerDescriptorHeap[82];

    uint  slot_0   = raw_load1(rv_x2752, mat_off + 0u);
    uint  slot_4   = raw_load1(rv_x2752, mat_off + 4u);
    uint2 slots_12 = raw_load2(rv_x2752, mat_off + 12u);
    uint2 slots_20 = raw_load2(rv_x2752, mat_off + 20u);

    uint2 r1600_532 = raw_load2(rv_x1600, 532u);
    uint  r1600_504 = raw_load1(rv_x1600, 504u);
    uint  u_y32_20  = raw_load1(rv_y32, 20u);

    float4 r96_16 = asfloat(raw_load4(rv_y96, 16u));
    float4 r96_32 = asfloat(raw_load4(rv_y96, 32u));
    float  r96_48 = asfloat(raw_load1(rv_y96, 48u));
    float4 r96_68 = asfloat(raw_load4(rv_y96, 68u));

    float2 z0_224  = asfloat(cbv_load2(cbv_z0, 232u));
    float3 cam_pos = asfloat(cbv_load3(cbv_y160, 192u));

    uint2 u2848_12 = raw_load2(rv_x2848, u_y32_20 * 48u + 12u);

    float3 T_in   = float3(quant_f16(input.tc1.x), quant_f16(input.tc1.y), quant_f16(input.tc1.z));
    float3 N_in   = float3(quant_f16(input.tc4.x), quant_f16(input.tc4.y), quant_f16(input.tc4.z));
    float  B_sign = quant_f16(input.tc4.w);

    float3 B_raw = cross(N_in, T_in) * B_sign;
    float3 T_n   = T_in * rsqrt(dot(T_in, T_in));
    float3 N_n   = N_in * rsqrt(dot(N_in, N_in));
    float3 B_n   = B_raw * rsqrt(dot(B_raw, B_raw));

    float scr_y = mad(-2.0f * input.pos.y, r96_68.w, 1.0f);
    float scr_x = mad(2.0f * input.pos.x, r96_68.z, -1.0f);
    float3 ws_pos = float3(
        mad(r96_16.x, scr_x, mad(scr_y, r96_16.y, r96_16.z)),
        mad(r96_16.w, scr_x, mad(scr_y, r96_32.x, r96_32.y)),
        mad(r96_32.z, scr_x, mad(scr_y, r96_32.w, r96_48))
    ) * input.pos.w;
    float3 ws_rel = input.tc3 - cam_pos;

    float shadow_val;
    if ((r1600_532.x & 1u) != 0u) {
        float4 r1600_172 = asfloat(raw_load4(rv_x1600, 172u));
        float2 r1600_188 = asfloat(raw_load2(rv_x1600, 188u));
        uint2  r1600_468 = raw_load2(rv_x1600, 468u);

        float2 suv = float2(mad(r1600_172.x, ws_rel.x, r1600_172.w), mad(r1600_172.y, ws_rel.y, r1600_188.x));
        float  sz  = saturate(mad(r1600_172.z, ws_rel.z, r1600_188.y));
        float  sd  = heap_tex2d(table_word(tbl0, 5184u)).Sample(s1, suv).r;

        float h_lo = f16tof32(r1600_468.y);
        float h_hi = f16tof32(r1600_468.y >> 16u);
        float p_lo = f16tof32(r1600_468.x);
        float p_sc = f16tof32(r1600_468.x >> 16u);
        float c_lo = f16tof32(r1600_504);

        float t_exp = saturate(((sz - sd) - h_hi) / (h_lo - h_hi));
        float e_val = exp2((-1.44269502f * t_exp) * p_sc);
        shadow_val  = saturate((e_val - c_lo) / (p_lo - c_lo));
    } else {
        float4 r1600_148 = asfloat(raw_load4(rv_x1600, 148u));
        float2 r1600_164 = asfloat(raw_load2(rv_x1600, 164u));
        float2 suv = float2(mad(r1600_148.x, ws_rel.x, r1600_148.w), mad(r1600_148.y, ws_rel.y, r1600_164.x));
        float  cmp = saturate(mad(r1600_148.z, ws_rel.z, r1600_164.y));
        shadow_val = heap_tex2d(table_word(tbl0, 5216u)).SampleCmpLevelZero(s0, suv, cmp);
    }

    float4 z0_32  = asfloat(cbv_load4(cbv_z0, 32u));
    float4 z0_48  = asfloat(cbv_load4(cbv_z0, 48u));
    float4 z0_96  = asfloat(cbv_load4(cbv_z0, 96u));
    float  z0_112 = asfloat(cbv_load1(cbv_z0, 112u));
    float  z0_188 = asfloat(cbv_load1(cbv_z0, 188u));
    float3 z0_260 = asfloat(cbv_load3(cbv_z0, 260u));
    float4 z0_272 = asfloat(cbv_load4(cbv_z0, 272u));
    float3 z0_288 = asfloat(cbv_load3(cbv_z0, 288u));

    float4 s_t4  = heap_tex2d(slot_4).Sample(s_67, input.tc0.xy);
    float3 s_t0  = heap_tex2d(slot_0).Sample(s_82, input.tc0.xy).rgb;
    float2 s_t20 = heap_tex2d(slots_20.x).Sample(s_67, input.tc0.xy).rg;

    float2 uv_macro = float2(mad(z0_32.x, input.tc0.z, z0_32.z), z0_32.w + mad(-z0_32.y, 1.0f - input.tc0.w, 1.0f));
    float4 s_macro  = heap_tex2d(slots_12.x).Sample(s_75, uv_macro);
    float2 s_t24    = heap_tex2d(slots_20.y).Sample(s_75, input.tc0.xy).rg;

    float base_rough = 1.0f - s_t4.a;
    float rough_wet  = saturate(base_rough - z0_224.x);
    float mask_inv   = 1.0f - base_rough * z0_224.x;
    float mask_ao    = saturate(z0_112 + rough_wet);

    float2 det_tc = input.tc0.xy;
    if (asuint(z0_272.w) != 0u) {
        float turns_raw = z0_272.w * 0.00277777761f;
        float turns_f   = turns_raw - trunc(turns_raw);
        float turns     = (turns_f == 0.0f) ? turns_f : (turns_f - round(turns_f));
        float rad       = turns * 6.28318548f;
        float sa        = (abs(turns) == 0.5f)  ? 0.0f : sin(rad);
        float ca        = (abs(turns) == 0.25f) ? 0.0f : cos(rad);
        det_tc = float2(mad(ca, input.tc0.x, -(sa * input.tc0.y)), mad(ca, input.tc0.y, sa * input.tc0.x));
    }

    float2 det_nxy = 0.0f;
    float  det_nz  = 0.5f;
    if (!(z0_260.y == 24.0f && z0_260.z == 24.0f)) {
        float det_blend = (z0_272.x < 0.0f) ? s_t4.r : z0_272.x;

        float slice_raw = z0_272.y;
        if (z0_272.y < 0.0f) {
            uint3 z0_320 = raw_load3(cbv_z0, 320u);
            uint  sh     = (uint(16.0f * s_t4.g) * 2u) & 31u;
            uint  bits   = ((z0_320.x >> sh) & 3u) | (((z0_320.y >> sh) & 3u) << 2u) | (((z0_320.z >> sh) & 3u) << 4u);
            slice_raw    = float(bits);
        }
        float slice_idx = round(trunc(slice_raw));

        float2 det_uv = float2(z0_260.y * input.tc9, z0_260.z * input.tc9) * det_tc;
        Texture2DArray<float4> tex_det = heap_tex2darr(slots_12.y);

        float3 det_s;
        if (z0_272.z != 0.0f) {
            float2 duv_dx = float2(QuadReadLaneAt(det_uv.x, 1u) - QuadReadLaneAt(det_uv.x, 0u),
                                   QuadReadLaneAt(det_uv.y, 1u) - QuadReadLaneAt(det_uv.y, 0u));
            float2 duv_dy = float2(QuadReadLaneAt(det_uv.x, 2u) - QuadReadLaneAt(det_uv.x, 0u),
                                   QuadReadLaneAt(det_uv.y, 2u) - QuadReadLaneAt(det_uv.y, 0u));
            float s_noise = heap_tex2darr(table_word(tbl0, 5056u)).SampleLevel(s_66, float3(0.0199999996f * det_uv, 0.0f), 0.0f).r;
            float n8 = 8.0f * s_noise;
            float nf = frac_lt1(n8);
            float n0 = floor(n8);
            float n1 = n0 + 1.0f;

            float t0 = (0.477464795f * n0) - trunc(0.477464795f * n0);
            t0 = (t0 == 0.0f) ? t0 : (t0 - round(t0));
            float off0 = (abs(t0) == 0.5f) ? 0.0f : sin(t0 * 6.28318548f);

            float t1 = (0.477464795f * n1) - trunc(0.477464795f * n1);
            t1 = (t1 == 0.0f) ? t1 : (t1 - round(t1));
            float off1 = (abs(t1) == 0.5f) ? 0.0f : sin(t1 * 6.28318548f);

            float3 ds0 = tex_det.SampleGrad(s_75, float3(det_uv + off0, slice_idx), duv_dx, duv_dy).rgb;
            float3 ds1 = tex_det.SampleGrad(s_75, float3(det_uv + off1, slice_idx), duv_dx, duv_dy).rgb;
            float w_blend = saturate(mad(-0.100000001f, ((ds0.x + ds0.y + ds0.z) - ds1.z - ds1.x - ds1.y), nf));
            det_s = lerp(ds0, ds1, w_blend);
        } else {
            det_s = tex_det.Sample(s_75, float3(det_uv, slice_idx)).rgb;
        }

        det_nxy = mad(det_s.xy, 2.0f, -1.0f) * (z0_260.x * det_blend);
        det_nz  = mad(det_s.z - 0.5f, det_blend, 0.5f);
    }

    float  rough_val = saturate(det_nz);
    float3 z0_240    = asfloat(cbv_load3(cbv_z0, 240u));
    float  z0_316    = asfloat(cbv_load1(cbv_z0, 316u));

    float mac_b   = s_t4.b;
    float mac_2   = mac_b * 2.0f;
    float mac_k   = (0.5f > mac_b) ? mad(mac_2, rough_val, -mac_b) : mad(-(2.0f * (1.0f - mac_b)), 1.0f - rough_val, mad(-mac_2, rough_val, 1.0f));
    float mac_g   = z0_316 * mac_k;

    float wet_ao  = saturate(1.0f - z0_224.x * base_rough);
    float wet_ao2 = saturate(2.0f * wet_ao);
    float wet_s1  = mad(z0_224.y, mad(wet_ao2 * wet_ao2, mad(-2.0f, wet_ao2, 3.0f), -wet_ao), wet_ao);

    float mask_edge = saturate(2.0f * (0.5f - z0_224.x * base_rough));
    float wet_s2    = z0_224.y * ((mask_edge * mask_edge) * mad(-2.0f, mask_edge, 3.0f));

    float  alb_scale = mad(mad(2.0f, rough_val, -1.0f), z0_288.x, 1.0f);
    float3 alb_base  = s_t0 * alb_scale;

    float sat_1   = saturate(mad(rough_val, -2.0f, 1.0f));
    float sat_2   = saturate(mad(rough_val, 2.0f, -1.0f));
    float wet_mix = saturate(mad(0.5f * sat_2, z0_288.z, mad(z0_288.y, sat_1, s_t20.y)));

    float2 n24      = mad(s_t24, 2.0f, -1.0f);
    float  n24_k    = (mad(n24.x, -det_nxy.x, -(n24.y * det_nxy.y)) + 2.0f) * 0.5f;
    float2 n_tan_xy = float2(mad(n24_k, n24.x, det_nxy.x), mad(n24_k, n24.y, det_nxy.y));
    float  n_tan_z  = sqrt(max(9.99999975e-05f, mad(-n_tan_xy.y, n_tan_xy.y, mad(-n_tan_xy.x, n_tan_xy.x, 1.0f))));

    float2 n_sc_xy = (z0_188 != 1.0f) ? (z0_188 * n_tan_xy) : n_tan_xy;
    float3 world_n = normalize(T_n * n_tan_z + B_n * n_sc_xy.x + N_n * n_sc_xy.y);

    float3 tint_lin = float3(srgb_to_linear(z0_240.x), srgb_to_linear(z0_240.y), srgb_to_linear(z0_240.z));
    float2 z0_64    = asfloat(cbv_load2(cbv_z0, 64u));

    float3 m_rgb = s_macro.rgb;
    if (z0_64.y != 0.0f) {
        RawView rv_x1120 = make_raw(tbl0, 1120u);
        int lut_idx = int(raw_load1(rv_x1120, (u2848_12.y & 0xffffu) * 8u));
        if (lut_idx >= 0) {
            RawView rv_x1632 = make_raw(tbl0, 1632u);
            float3 z0_80 = asfloat(cbv_load3(cbv_z0, 80u));
            uint lb = uint(lut_idx) * 36u;
            float4 l0 = asfloat(raw_load4(rv_x1632, lb + 0u));
            float4 l1 = asfloat(raw_load4(rv_x1632, lb + 16u));
            float  l2 = asfloat(raw_load1(rv_x1632, lb + 32u));

            float luma = mad(0.0720999986f, s_macro.b, mad(0.212500006f, s_macro.r, 0.715399981f * s_macro.g));
            float t_a  = saturate(max(0.0f, luma - z0_80.x) / max(9.99999975e-05f, z0_80.y - z0_80.x));
            float t_b  = saturate(max(0.0f, luma - z0_80.y) / max(9.99999975e-05f, z0_80.z - z0_80.y));
            float3 c_mid = lerp(l0.xyz, float3(l0.w, l1.xy), t_a);
            m_rgb = lerp(c_mid, float3(l1.z, l2, l1.w), t_b);
        }
    }

    uint   b_448 = raw_load1(rv_x448, (u2848_12.x >> 16u) * 32u);
    float  op_b  = float((b_448 >> 16u) & 255u) * 0.00392156886f;
    float4 z0_16 = asfloat(cbv_load4(cbv_z0, 16u));
    float  z0_0w = asfloat(cbv_load1(cbv_z0, 12u));
    if (!(op_b < 1.0f)) {
        op_b = z0_16.y;
    }

    float vc_a   = s_macro.a * input.col0.w;
    float op_w   = (z0_16.w == 0.0f) ? (vc_a * op_b) : saturate(z0_16.z * ((vc_a - 1.0f) + op_b));
    float spec_w = z0_64.x * op_w;

    float3 m_tinted = m_rgb;
    if (z0_48.w != 0.0f) {
        float  m_lum = mad(0.0720999986f, m_rgb.b, mad(0.212500006f, m_rgb.r, 0.715399981f * m_rgb.g));
        float3 m_sat = mad(m_lum - m_rgb, spec_w, m_rgb);
        float3 c_lo  = m_rgb * 2.0f * m_sat;
        float3 c_hi  = mad(-(2.0f * (1.0f - m_rgb)), 1.0f - m_sat, 1.0f);
        m_tinted = select(m_rgb < 0.5f, c_lo, c_hi);
    }

    float3 tint_base = mad(wet_s1, input.col1.rgb - 1.0f, 1.0f);
    float3 alb_t1    = mad(tint_lin - tint_base, wet_s2, tint_base) * alb_base;
    float3 alb_final = mad(m_tinted - alb_t1, spec_w, alb_t1);

    float3 v_dir   = -normalize(ws_pos);
    float  ndotv_w = dot(world_n, v_dir);
    float  fres1   = saturate(1.0f - ndotv_w);
    float  fres2   = fres1 * fres1;
    float  fres4   = fres2 * fres2;
    float  fres9   = fres4 * fres4 * fres2;
    float  rough_fres    = mad(fres9, mad(z0_96.y + 1.0f, wet_mix, -wet_mix), wet_mix);
    float  rough_out_pre = saturate(mad(z0_48.x, op_w, rough_fres));
    float  metallic      = saturate(mad(op_w, -z0_48.z, s_t20.x));
    float  water_mask    = mad(-z0_48.y, op_w, 1.0f) * mask_ao;

    float4 r1760_312   = asfloat(raw_load4(rv_x1760, 312u));
    float  r1600_232   = asfloat(raw_load1(rv_x1600, 232u));
    uint   r1600_548_b = raw_load1(rv_x1600, 548u);

    uint4  r_y32_0    = raw_load4(rv_y32, 0u);
    float2 r1760_304  = asfloat(raw_load2(rv_x1760, 304u));
    uint   r1760_1520 = raw_load1(rv_x1760, 1520u);

    float2 uv_3136  = mad(ws_pos.xy - cam_pos.xy, asfloat(r1600_532.y), 0.5f);
    float  s_3136_r = heap_tex2d(table_word(tbl0, 3136u)).SampleLevel(s_66, uv_3136, 0.0f).r;

    float puddle_s = saturate(1.53846157f * (s_t4.b - r1600_232));
    float rain_h   = 0.503921568f - f16tof32(r1600_504 >> 16u);
    float s3136_c  = clamp(s_3136_r, f16tof32(r1600_548_b), f16tof32(r1600_548_b >> 16u));

    uint  u_y32_12 = r_y32_0.w;
    float u_y32_v  = float(u_y32_12 & 255u) * 0.00392156886f;
    bool  u_y32_f  = ((u_y32_12 >> 11u) & 1u) == 1u;

    float p_a = (asfloat(r_y32_0.x) <= 0.0f) ? (s3136_c * shadow_val * puddle_s * rain_h) : 0.0f;
    float p_b = u_y32_f ? 0.0f : (u_y32_v * rain_h);
    float p_m = max(p_a, p_b);
    float p_ao = saturate(mad(10.0f, -p_m, 1.0f));
    float p_hi = max(z0_96.x, u_y32_f ? u_y32_v : 0.0f);
    float rain_spec = clamp(mad(-p_ao, p_hi, p_m), -1.0f, 1.0f);

    float ndotv_v = max(0.173639998f, dot(T_in, v_dir));
    float curv_n  = (mad(-0.494117647f + s_t4.b, 1.0f, mac_g)) * z0_0w;

    float depth_t = saturate((input.pos.w - r1760_312.x) / (r1760_312.y - r1760_312.x));
    float sq_z    = sqrt(abs(r1760_312.z));
    float k_gain  = (r1760_312.z > 0.0f) ? (1.0f / (1.0f - sq_z)) : (1.0f - sq_z);
    float s_bias  = (r1760_312.w - depth_t) * k_gain;
    float s_curve = (r1760_312.w > depth_t)
        ? ((r1760_312.w * depth_t) / (s_bias + depth_t))
        : mad((1.0f - r1760_312.w) * (depth_t - 1.0f), 1.0f / ((1.00000095f - depth_t) - s_bias), 1.0f);
    float rim_rough = lerp(r1760_304.x, r1760_304.y, saturate(s_curve));

    float dither_idx = float((r1760_1520 + 19u) & 63u);
    float dither_a = frac_lt1(mad(0.0671105608f, mad(5.58823776f, dither_idx, input.pos.x),
                                  0.00583714992f * mad(5.58823776f, dither_idx, input.pos.y)));
    float dither_b = frac_lt1(52.9829178f * dither_a);
    float dither_n = mad(dither_b, 0.00784313772f, -0.00392156886f);

    float inv_op     = 1.0f - op_w;
    uint  tint_idx   = (0.5f < (inv_op * s_t4.a)) ? uint(z0_96.z) : 0u;
    bool  quad_water = quad_sum_f(water_mask) > 0.0f;
    bool  quad_tint  = quad_sum_u(tint_idx) != 0u;

    float z0_208_y = asfloat(cbv_load1(cbv_z0, 212u));
    float rough_aa = rough_out_pre;
    if (z0_208_y > 0.0f) {
        float3 qn0 = float3(QuadReadLaneAt(world_n.x, 0u), QuadReadLaneAt(world_n.y, 0u), QuadReadLaneAt(world_n.z, 0u));
        float3 qn1 = float3(QuadReadLaneAt(world_n.x, 1u), QuadReadLaneAt(world_n.y, 1u), QuadReadLaneAt(world_n.z, 1u));
        float3 qn2 = float3(QuadReadLaneAt(world_n.x, 2u), QuadReadLaneAt(world_n.y, 2u), QuadReadLaneAt(world_n.z, 2u));
        float3 dnx = qn1 - qn0;
        float3 dny = qn2 - qn0;
        float  r1760_1568 = asfloat(raw_load1(rv_x1760, 1568u));
        float  dn_var = (0.159154937f * (dot(dnx, dnx) + dot(dny, dny))) * (r1760_1568 + 1.0f) * z0_208_y;
        rough_aa = saturate(rough_out_pre + sqrt(min(0.180000007f, dn_var)));
    }

    float  l1     = abs(world_n.x) + abs(world_n.y) + abs(world_n.z);
    float  inv_l1 = 1.0f / l1;
    float  fold   = saturate(-world_n.z * inv_l1);
    float2 oct    = float2(mad(world_n.x, inv_l1, (world_n.x >= 0.0f) ? fold : -fold),
                           mad(world_n.y, inv_l1, (world_n.y >= 0.0f) ? fold : -fold));
    uint   oct_x  = uint(mad(2047.5f, oct.x, 2047.5f));
    uint   oct_y  = uint(mad(2047.5f, oct.y, 2047.5f));
    uint   oct_pk = (oct_y << 12u) | oct_x;

    uint  out_model = quad_water ? 5u : 0u;
    float out_t2w   = quad_water ? water_mask : 0.5f;
    if (quad_tint) {
        out_model = quad_water ? 27u : 26u;
        if (quad_water) {
            uint q4 = uint(15.0f * saturate(mad(0.13333334f, rough_aa, -0.0666666701f + water_mask)));
            out_t2w = float(((q4 << 4u) | tint_idx) & 255u) * 0.00392156886f;
        } else {
            out_t2w = float(tint_idx) * 0.00392156886f;
        }
    }

    float2 r1760_1728 = asfloat(raw_load2(rv_x1760, 1728u));
    float  max_alb    = max(alb_final.r, max(alb_final.g, alb_final.b));
    float  spec_t     = saturate((max_alb - r1760_1728.x) / (r1760_1728.y - r1760_1728.x));
    float  spec_s     = saturate(z0_96.w * 0.0399999991f + 0.0399999991f);
    float  spec_base  = mad(-spec_t, spec_s, 1.0f);

    float3 sss_enc = sqrt(1.0f - sqrt(float3(
        mad(metallic, -(alb_final.r - spec_t * spec_s), spec_base),
        mad(metallic, -(alb_final.g - spec_t * spec_s), spec_base),
        mad(metallic, -(alb_final.b - spec_t * spec_s), spec_base)
    )));

    float3 alb_out = (1.0f - metallic) * alb_final;

    float curv_raw  = (rim_rough * (z0_16.x + curv_n)) / (2.87952089f * ndotv_v * r1760_304.y);
    float curv_sqrt = asfloat((asuint(curv_raw) & 0x80000000u) | (asuint(sqrt(abs(curv_raw))) & 0x7fffffffu));
    float curv_enc  = saturate(saturate(mad(curv_sqrt, 0.5f, 0.5f)) + dither_n);

    float2 vel = (input.tc10.xy / input.tc10.w) - input.pos.xy + 0.5f * r96_68.xy;

    PSOutput output;
    output.target0 = float4(alb_out, float(out_model & 255u) * 0.00392156886f);
    output.target1 = float4(1.0f - rough_aa,
                            float(oct_pk & 255u) * 0.00392156886f,
                            float((oct_pk >> 8u) & 255u) * 0.00392156886f,
                            float((oct_pk >> 16u) & 255u) * 0.00392156886f);
    output.target2 = float4(sss_enc, out_t2w);
    output.target3 = float4(curv_enc,
                            saturate(dither_n + rain_spec),
                            float(u_y32_20 & 255u) * 0.00392156886f,
                            float((u_y32_20 >> 8u) & 255u) * 0.00392156886f);
    output.target4 = vel;
    return output;
}
