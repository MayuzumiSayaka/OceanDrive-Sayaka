static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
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

RawView make_raw(uint list_byte_offset)
{
    RawView v;
    uint w = asuint(table_lists.Load((list_byte_offset >> 5u) << 2u));
    bool in_heap = (w >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u)
                     : asuint(view_shifts.Load(min(min(w, SHIFT_MASK) << 2u, MAX_BYTE)));
    return v;
}

RawView make_cbv(uint list_byte_offset)
{
    RawView v;
    uint w = asuint(table_lists.Load((list_byte_offset >> 5u) << 2u));
    bool in_heap = (w >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : 0u;
    return v;
}

float raw_load1(RawView v, uint off) { return asfloat(v.buf.Load(v.base + off)); }
float2 raw_load2(RawView v, uint off) { return asfloat(v.buf.Load2(v.base + off)); }
float3 raw_load3(RawView v, uint off) { return asfloat(v.buf.Load3(v.base + off)); }
float4 raw_load4(RawView v, uint off) { return asfloat(v.buf.Load4(v.base + off)); }

SamplerState s64() { return SamplerDescriptorHeap[64]; }
SamplerState s67() { return SamplerDescriptorHeap[67]; }
SamplerState s71() { return SamplerDescriptorHeap[71]; }
SamplerState s75() { return SamplerDescriptorHeap[75]; }

float quant_f16(float x) { return f16tof32(f32tof16(x)); }

float3 quant_f16_3(float3 v)
{
    return float3(quant_f16(v.x), quant_f16(v.y), quant_f16(v.z));
}

float frac_lt1(float x)
{
    float f = frac(x);
    return (f >= 1.0f) ? 0.99999994f : f;
}

float unorm8(uint bits)
{
    return 0.0039215689f * (float)(bits & 255u);
}

float snorm8(uint bits)
{
    return mad(0.0078740157f, (float)(bits & 255u), -1.0f);
}

float2 eval_uv_affine(float2 base_uv, uint off_xy, uint col_u_hi_v_u, uint col_u_hi_v_v)
{
    float2 o = float2(f16tof32(off_xy), f16tof32(off_xy >> 16u));
    float2 u_row = float2(f16tof32(col_u_hi_v_u), f16tof32(col_u_hi_v_u >> 16u));
    float2 v_row = float2(f16tof32(col_u_hi_v_v), f16tof32(col_u_hi_v_v >> 16u));
    return float2(
        mad(base_uv.x, u_row.x, mad(base_uv.y, u_row.y, o.x)),
        mad(base_uv.x, v_row.x, mad(base_uv.y, v_row.y, o.y)));
}

float2 xform_grad(float2 g, uint col_u_hi_v_u, uint col_u_hi_v_v)
{
    float2 u_row = float2(f16tof32(col_u_hi_v_u), f16tof32(col_u_hi_v_u >> 16u));
    float2 v_row = float2(f16tof32(col_u_hi_v_v), f16tof32(col_u_hi_v_v >> 16u));
    return float2(dot(g, u_row), dot(g, v_row));
}

float2 sample_overlay_normal(RawView v_a_1472, uint entry_off,
                             float4 tc0, float2 tc1, float2 tc2,
                             float2 ddx_0x, float2 ddy_0x,
                             float2 ddx_0z, float2 ddy_0z,
                             float2 ddx_1,  float2 ddy_1,
                             float2 ddx_2,  float2 ddy_2,
                             float2 base_nrm)
{
    uint tex_slot = asuint(raw_load1(v_a_1472, entry_off + 36u));
    if (tex_slot == 0u)
    {
        return base_nrm;
    }

    uint4 hdr = asuint(raw_load4(v_a_1472, entry_off));
    uint sel = hdr.x & 255u;
    float2 raw_uv, gdx, gdy;
    if (sel > 2u)
    {
        if (sel > 3u) { raw_uv = tc2;    gdx = ddx_2;  gdy = ddy_2; }
        else          { raw_uv = tc1;    gdx = ddx_1;  gdy = ddy_1; }
    }
    else if (sel == 1u) { raw_uv = tc0.xy; gdx = ddx_0x; gdy = ddy_0x; }
    else                { raw_uv = tc0.zw; gdx = ddx_0z; gdy = ddy_0z; }

    float2 uv = eval_uv_affine(raw_uv, hdr.y, hdr.z, hdr.w);
    float2 uv_dx = xform_grad(gdx, hdr.z, hdr.w);
    float2 uv_dy = xform_grad(gdy, hdr.z, hdr.w);

    Texture2D<float4> tex = ResourceDescriptorHeap[NonUniformResourceIndex(min(tex_slot, VIEW_TITLE_LIMIT))];
    float4 s = tex.SampleGrad(s64(), uv, uv_dx, uv_dy);
    return float2(mad(2.0f, s.x, -1.0f + base_nrm.x),
                  mad(2.0f, s.y, -1.0f + base_nrm.y));
}

struct DecalState
{
    float roughness;
    float2 nrm_over;
    float ao;
    float3 col_bgr; // x=b, y=r, z=g (matches %3013..%3015)
    float2 nrm_mul;
    float weight_a;
    float weight_b;
    float weight_c;
    float weight_d;
};

void apply_decal_layer(RawView v_a_1472, uint idx,
                       float4 tc0, float2 tc1, float2 tc2,
                       float2 ddx_0x, float2 ddy_0x,
                       float2 ddx_0z, float2 ddy_0z,
                       float2 ddx_1,  float2 ddy_1,
                       float2 ddx_2,  float2 ddy_2,
                       bool accumulate,
                       inout DecalState st)
{
    if (idx == 0u)
    {
        return;
    }

    uint base_off = idx * 64u;
    uint4 hdr = asuint(raw_load4(v_a_1472, base_off));
    uint sel = hdr.x & 255u;
    float2 raw_uv, gdx, gdy;
    if (sel > 2u)
    {
        if (sel > 3u) { raw_uv = tc2;    gdx = ddx_2;  gdy = ddy_2; }
        else          { raw_uv = tc1;    gdx = ddx_1;  gdy = ddy_1; }
    }
    else if (sel == 1u) { raw_uv = tc0.xy; gdx = ddx_0x; gdy = ddy_0x; }
    else                { raw_uv = tc0.zw; gdx = ddx_0z; gdy = ddy_0z; }

    float2 uv = eval_uv_affine(raw_uv, hdr.y, hdr.z, hdr.w);
    float2 uv_dx = xform_grad(gdx, hdr.z, hdr.w);
    float2 uv_dy = xform_grad(gdy, hdr.z, hdr.w);

    if (!(uv.x > 0.0f && uv.x < 1.0f && uv.y > 0.0f && uv.y < 1.0f))
    {
        return;
    }

    uint tex_albedo = asuint(raw_load1(v_a_1472, base_off + 36u));
    float layer_alpha = 0.0f;
    bool has_albedo = (tex_albedo != 0u);

    if (has_albedo)
    {
        Texture2D<float4> t_alb = ResourceDescriptorHeap[NonUniformResourceIndex(min(tex_albedo, VIEW_TITLE_LIMIT))];
        float4 smp = t_alb.SampleGrad(s71(), uv, uv_dx, uv_dy);

        float pal_flag = raw_load1(v_a_1472, base_off + 48u);
        bool use_pal = (pal_flag < 0.0f || pal_flag > 0.0f);

        float out_w;
        float3 out_col;
        if (use_pal)
        {
            uint3 pal = asuint(raw_load3(v_a_1472, base_off + 20u));
            float3 s_u = smp.xyz * 0.0039215689f;
            float3 m_a = float3(unorm8(pal.x >> 24u), unorm8(pal.y >> 24u), unorm8(pal.z >> 24u));
            float3 row_w = m_a * smp.xyz;
            float3 row_r = float3(
                s_u.x * (float)(pal.x & 255u) * m_a.x,
                s_u.y * (float)(pal.y & 255u) * m_a.y,
                s_u.z * (float)(pal.z & 255u) * m_a.z);
            float3 row_g = float3(
                s_u.x * (float)((pal.x >> 8u) & 255u) * m_a.x,
                s_u.y * (float)((pal.y >> 8u) & 255u) * m_a.y,
                s_u.z * (float)((pal.z >> 8u) & 255u) * m_a.z);
            float3 row_b = float3(
                s_u.x * (float)((pal.x >> 16u) & 255u) * m_a.x,
                s_u.y * (float)((pal.y >> 16u) & 255u) * m_a.y,
                s_u.z * (float)((pal.z >> 16u) & 255u) * m_a.z);

            out_w      = saturate((row_w.x + row_w.y + row_w.z) * smp.w);
            out_col.x  = saturate((row_r.x + row_r.y + row_r.z) * smp.w);
            out_col.y  = saturate((row_g.x + row_g.y + row_g.z) * smp.w);
            out_col.z  = saturate((row_b.x + row_b.y + row_b.z) * smp.w);
        }
        else
        {
            out_w   = smp.w;
            out_col = smp.xyz * smp.w;
        }

        layer_alpha = out_w;
        float inv_a = 1.0f - out_w;
        uint blend_mode = (hdr.x >> 16u) & 255u;

        if (blend_mode > 2u)
        {
            st.roughness *= inv_a;
        }
        if (blend_mode > 1u)
        {
            st.ao *= inv_a;
        }

        float one_minus_ao = 1.0f - st.ao;
        float mul_w = one_minus_ao * st.weight_d;
        float3 scaled_col = (out_w * out_col) * mul_w;
        if (accumulate)
        {
            st.col_bgr = float3(
                mad(out_w * out_col.z, mul_w, st.col_bgr.x),
                mad(out_w * out_col.x, mul_w, st.col_bgr.y),
                mad(out_w * out_col.y, mul_w, st.col_bgr.z));
        }
        else
        {
            st.col_bgr = float3(scaled_col.z, scaled_col.x, scaled_col.y);
        }

        bool mode0 = (blend_mode == 0u);
        float new_wc = inv_a * st.weight_b;
        st.weight_b = mode0 ? (new_wc * inv_a) : new_wc;
        st.weight_a = mode0 ? mul_w : (mul_w * inv_a);
        st.weight_c = mul_w;
    }

    uint tex_nrm = asuint(raw_load1(v_a_1472, base_off + 40u));
    if (tex_nrm != 0u)
    {
        Texture2D<float4> t_nrm = ResourceDescriptorHeap[NonUniformResourceIndex(min(tex_nrm, VIEW_TITLE_LIMIT))];
        float4 sn = t_nrm.SampleGrad(s64(), uv, uv_dx, uv_dy);
        float na = has_albedo ? layer_alpha : sn.w;
        float nw = na * st.weight_c;
        if (accumulate)
        {
            st.nrm_over += nw * sn.xy;
        }
        else
        {
            st.nrm_over = nw * sn.xy;
        }
    }
    else if (!accumulate)
    {
        st.nrm_over = float2(0.0f, 0.0f);
    }
}

float quad_sum(float x)
{
    float s = x + QuadReadAcrossX(x);
    return s + QuadReadAcrossY(s);
}

struct PSInput
{
    noperspective float4 pos     : SV_Position;
    linear float4        col0    : COLOR0;
    linear float4        col1    : COLOR1;
    nointerpolation uint col3    : COLOR3;
    nointerpolation uint tc20    : TEXCOORD20;
    nointerpolation uint fface   : SV_IsFrontFace;
    linear float4        tc0     : TEXCOORD0;
    linear float2        tc1     : TEXCOORD1;
    linear float2        tc2     : TEXCOORD2;
    linear float3        tc3     : TEXCOORD3;
    linear float3        tc4     : TEXCOORD4;
    linear float3        tc13    : TEXCOORD13;
    linear float4        tc5     : TEXCOORD5;
    linear float4        tc6     : TEXCOORD6;
    linear float3        tc7     : TEXCOORD7;
    linear float3        tc8     : TEXCOORD8;
    linear float3        tc10    : TEXCOORD10;
    linear float3        tc11    : TEXCOORD11;
    linear float3        tc12    : TEXCOORD12;
    linear float4        tc19    : TEXCOORD19;
    nointerpolation float4 tc23  : TEXCOORD23;
};

struct PSOutput
{
    float4 t0 : SV_Target0;
    float4 t1 : SV_Target1;
    float4 t2 : SV_Target2;
    float4 t3 : SV_Target3;
    float2 t4 : SV_Target4;
};

PSOutput main(PSInput input)
{
    uint mat_off = ud[3].z;
    RawView v_a_2752 = make_raw(ud[2].x + 2752u);
    uint4 a2752_0  = asuint(raw_load4(v_a_2752, mat_off));
    uint  a2752_16 = asuint(raw_load1(v_a_2752, mat_off + 16u));
    uint4 a2752_28 = asuint(raw_load4(v_a_2752, mat_off + 28u));
    uint2 a2752_48 = asuint(raw_load2(v_a_2752, mat_off + 48u));
    uint  a2752_68 = asuint(raw_load1(v_a_2752, mat_off + 68u));
    uint4 a2752_80 = asuint(raw_load4(v_a_2752, mat_off + 80u));

    RawView v_b_32 = make_raw(ud[2].y + 32u);
    uint b32_20 = asuint(raw_load1(v_b_32, 20u));

    float col1_w_q = quant_f16(input.col1.w);
    uint col1_sel  = (col1_w_q >= 0.39215687f) ? 1u : 0u;
    bool col1_low  = (0.39215687f > col1_w_q);

    float3 tc3_q  = quant_f16_3(input.tc3);
    float3 tc4_q  = quant_f16_3(input.tc4);
    float4 tc5_q  = float4(quant_f16(input.tc5.x), quant_f16(input.tc5.y), quant_f16(input.tc5.z), quant_f16(input.tc5.w));
    float4 tc6_q  = float4(quant_f16(input.tc6.x), quant_f16(input.tc6.y), quant_f16(input.tc6.z), quant_f16(input.tc6.w));
    float3 tc7_q  = quant_f16_3(input.tc7);
    float3 tc8_q  = quant_f16_3(input.tc8);
    float3 col0_q = quant_f16_3(input.col0.xyz);
    float  col0w_q = quant_f16(input.col0.w);
    float3 col1_q = quant_f16_3(input.col1.xyz);

    float rot_half = mad(tc6_q.w, 0.5f, -trunc(tc6_q.w * 0.5f));
    float rot_wrap = (rot_half == 0.0f) ? rot_half : (rot_half - round(rot_half));
    float rot_rad  = rot_wrap * 6.2831855f;
    float rot_abs  = abs(rot_wrap);
    float rot_sin  = (rot_abs == 0.5f)  ? 0.0f : sin(rot_rad);
    float rot_cos  = (rot_abs == 0.25f) ? 0.0f : cos(rot_rad);

    uint byte0 = input.col3 & 255u;
    uint byte1 = (input.col3 >> 8u) & 255u;

    RawView v_b_96 = make_raw(ud[2].y + 96u);
    uint b96_off = col1_sel * 16u;
    uint3 b96_tex = asuint(raw_load3(v_b_96, b96_off));

    RawView v_a_2848 = make_raw(ud[2].x + 2848u);
    uint mat48 = b32_20 * 48u;
    uint a2848_36 = asuint(raw_load1(v_a_2848, mat48 + 36u));
    uint a2848_12 = asuint(raw_load1(v_a_2848, mat48 + 12u));
    uint idx_2560 = a2848_36 >> 16u;
    uint idx_448  = a2848_12 >> 16u;

    RawView v_c_0 = make_cbv(ud[2].z);
    float4 c0_0   = raw_load4(v_c_0, 0u);
    uint4  c0_16  = asuint(raw_load4(v_c_0, 16u));
    float4 c0_224 = raw_load4(v_c_0, 224u);

    bool use_tc0_xy = (c0_16.y == 1065353216u);
    float2 uv01 = use_tc0_xy ? input.tc0.xy : input.tc0.zw;
    float2 ddx_uv01 = ddx(uv01);
    float2 ddy_uv01 = ddy(uv01);

    SamplerState samp64 = SamplerDescriptorHeap[64];
    SamplerState samp67 = SamplerDescriptorHeap[67];
    SamplerState samp75 = SamplerDescriptorHeap[75];

    float4 samp_mask;
    {
        Texture2D<float4> t = ResourceDescriptorHeap[min(a2752_48.y, VIEW_TITLE_LIMIT)];
        samp_mask = t.Sample(samp67, uv01);
    }

    float3 base_albedo = float3(0.0f, 0.0f, 0.0f);
    if (b96_tex.x == 0u)
    {
        uint slot = col1_low ? a2752_0.x : a2752_28.x;
        Texture2D<float4> t = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
        base_albedo = t.SampleGrad(samp75, uv01, ddx_uv01, ddy_uv01).xyz;
    }
    else
    {
        Texture2D<float4> t = ResourceDescriptorHeap[NonUniformResourceIndex(min(b96_tex.x, VIEW_TITLE_LIMIT))];
        base_albedo = t.SampleGrad(samp75, uv01, ddx_uv01, ddy_uv01).xyz;
    }

    float2 nrm_rg;
    if (b96_tex.z == 0u)
    {
        uint slot = col1_low ? a2752_48.x : a2752_80.z;
        Texture2D<float4> t = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
        nrm_rg = t.SampleGrad(samp75, uv01, ddx_uv01, ddy_uv01).xy;
    }
    else
    {
        Texture2D<float4> t = ResourceDescriptorHeap[NonUniformResourceIndex(min(b96_tex.z, VIEW_TITLE_LIMIT))];
        nrm_rg = t.SampleGrad(samp75, uv01, ddx_uv01, ddy_uv01).xy;
    }

    float3 base_pbr = float3(0.0f, 0.0f, 0.0f);
    if (b96_tex.y == 0u)
    {
        uint slot = col1_low ? a2752_68 : a2752_0.z;
        Texture2D<float4> t = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
        base_pbr = t.SampleGrad(samp67, uv01, ddx_uv01, ddy_uv01).xyz;
    }
    else
    {
        Texture2D<float4> t = ResourceDescriptorHeap[NonUniformResourceIndex(min(b96_tex.y, VIEW_TITLE_LIMIT))];
        base_pbr = t.SampleGrad(samp67, uv01, ddx_uv01, ddy_uv01).xyz;
    }

    float base_nx = c0_0.w * mad(saturate(nrm_rg.y - 0.0019607844f), 2.0f, -1.0f);
    float base_ny = c0_0.w * mad(saturate(nrm_rg.x - 0.0019607844f), 2.0f, -1.0f);

    RawView v_b_448 = make_cbv(ud[2].y + 448u);
    uint flags = asuint(raw_load4(v_b_448, 0u)).x;
    bool flag8_zero = (flags & 8u) == 0u;

    // Precompute gradients for planar/triplanar & detail texcoords
    float2 ddx_0x = ddx(input.tc0.xy), ddy_0x = ddy(input.tc0.xy);
    float2 ddx_0z = ddx(input.tc0.zw), ddy_0z = ddy(input.tc0.zw);
    float2 ddx_1  = ddx(input.tc1),    ddy_1  = ddy(input.tc1);
    float2 ddx_2  = ddx(input.tc2),    ddy_2  = ddy(input.tc2);
    float3 ddx_tc11 = ddx(input.tc11);
    float3 ddy_tc11 = ddy(input.tc11);

    float tri_u = 0.0f, tri_v = 0.0f;
    float2 ddx_tri = float2(0.0f, 0.0f), ddy_tri = float2(0.0f, 0.0f);
    float3 tri_w = float3(0.0f, 0.0f, 0.0f);
    float3 proj_pos = float3(0.0f, 0.0f, 0.0f);
    float tri_dom_w = 0.0f;
    uint use_tri = 0u;
    if (flag8_zero)
    {
        uint b96_12 = asuint(raw_load1(v_b_96, 12u));
        float3 n_abs = rsqrt(mad(input.tc12.z, input.tc12.z, mad(input.tc12.x, input.tc12.x, input.tc12.y * input.tc12.y))) * abs(input.tc12);
        float3 n2 = n_abs * n_abs;
        float3 n4 = n2 * n2;
        float inv_n4 = 1.0f / max(1e-5f, n4.x + n4.y + n4.z);
        tri_w = n4 * inv_n4; // x->%679, y->%678, z->%677

        bool y_gt_z = n_abs.y > n_abs.z;
        bool x_dom  = (n_abs.x > n_abs.y) && (n_abs.x > n_abs.z);
        tri_u   = x_dom ? input.tc11.y : (y_gt_z ? input.tc11.z : input.tc11.y);
        tri_v   = x_dom ? input.tc11.z : input.tc11.x;
        ddx_tri = x_dom ? ddx_tc11.yz  : (y_gt_z ? ddx_tc11.zx  : ddx_tc11.yx);
        ddy_tri = x_dom ? ddy_tc11.yz  : (y_gt_z ? ddy_tc11.zx  : ddy_tc11.yx);
        tri_dom_w = x_dom ? tri_w.x : (y_gt_z ? tri_w.y : tri_w.z);
        proj_pos = input.tc11; // .x->%683, .y->%681, .z->%680
        use_tri = (unorm8(b96_12 >> 16u) > 0.5f) ? 1u : 0u;
    }

    RawView v_b_160  = make_raw(ud[2].y + 160u);
    RawView v_a_1472 = make_raw(ud[2].x + 1472u);
    uint3 b160 = uint3(0u, 0u, 0u);
    if ((flags & 8192u) == 0u || (flags & 65556u) != 65556u || (flags & 16384u) == 0u || (flags & 4096u) == 0u)
    {
        b160 = asuint(raw_load3(v_b_160, byte1 * 16u));
    }

    float2 nrm_dx_dy = float2(0.0f, 0.0f);
    if ((flags & 8192u) == 0u)
    {
        uint idx_a = b160.z >> 16u;
        if (idx_a != 0u)
        {
            nrm_dx_dy = sample_overlay_normal(v_a_1472, idx_a * 64u,
                                              input.tc0, input.tc1, input.tc2,
                                              ddx_0x, ddy_0x, ddx_0z, ddy_0z, ddx_1, ddy_1, ddx_2, ddy_2,
                                              nrm_dx_dy);
        }
        uint idx_b = b160.x >> 16u;
        if (idx_b != 0u)
        {
            nrm_dx_dy = sample_overlay_normal(v_a_1472, idx_b * 64u,
                                              input.tc0, input.tc1, input.tc2,
                                              ddx_0x, ddy_0x, ddx_0z, ddy_0z, ddx_1, ddy_1, ddx_2, ddy_2,
                                              nrm_dx_dy);
        }
    }

    float wet_mask = saturate((1.0f - c0_224.w) - samp_mask.w);

    RawView v_a_448  = make_raw(ud[2].x + 448u);
    RawView v_b_384  = make_raw(ud[2].y + 384u);
    RawView v_a_2720 = make_raw(ud[2].x + 2720u);
    RawView v_a_2560 = make_raw(ud[2].x + 2560u);

    uint a448_24 = asuint(raw_load1(v_a_448, (idx_448 << 5u) | 24u));
    uint b384_1024 = asuint(raw_load1(v_b_384, 1024u));
    uint layer_base = (b384_1024 + byte0) * 100u;
    uint a2720_48 = asuint(raw_load1(v_a_2720, layer_base + 48u));
    uint a2560_base = idx_2560 * 1580u;

    float vtx_mask = 0.0f;
    float detail_blend = 0.0f;
    if ((flags & 65556u) != 65556u)
    {
        uint ov_idx = b160.y & 65535u;
        uint ov_hdr_x = 0u;
        if (ov_idx != 0u)
        {
            ov_hdr_x = asuint(raw_load1(v_a_1472, ov_idx * 64u));
        }

        bool use_wet_vtx_mask = ((a448_24 & 131072u) != 0u) && ((a2720_48 & 8u) != 0u);

        float scale0 = raw_load1(v_a_2560, a2560_base + 484u) * input.tc23.w;
        Texture2D<float4> t_msk0 = ResourceDescriptorHeap[min(a2752_80.x, VIEW_TITLE_LIMIT)];
        float4 smp_msk0 = t_msk0.Sample(samp67, scale0 * input.tc0.zw);

        bool flag65536_zero = (flags & 65536u) == 0u;
        float3 col_delta = float3(0.0f, 0.0f, 0.0f);
        if (flag65536_zero)
        {
            float scale1 = raw_load1(v_a_2560, a2560_base + 488u) * input.tc23.w;
            Texture2D<float4> t_msk1 = ResourceDescriptorHeap[min(a2752_28.z, VIEW_TITLE_LIMIT)];
            float3 smp_msk1 = t_msk1.SampleGrad(samp67, scale1 * input.tc1,
                                                scale1 * ddx_1, scale1 * ddy_1).xyz;
            col_delta.x = saturate((0.5f - col1_q.y) * 2.0f) * (smp_msk1.x - 0.5f);
            col_delta.y = saturate((col1_q.y - 0.75f) * 4.0f) * (smp_msk1.y - 0.5f);
            col_delta.z = saturate((col1_q.y - 0.5f)  * 2.0f) * (smp_msk1.z - 0.5f);
        }

        float4 blk_a = raw_load4(v_a_2560, a2560_base + 504u);
        float4 blk_b = raw_load4(v_a_2560, a2560_base + 520u);
        float2 blk_c = raw_load2(v_a_2560, a2560_base + 860u);
        float4 blk_d = raw_load4(v_a_2560, a2560_base + 828u);
        float2 blk_e = raw_load2(v_a_2560, a2560_base + 844u);
        float3 blk_f = raw_load3(v_a_2560, a2560_base + 392u);
        float  f352  = raw_load1(v_a_2560, a2560_base + 352u);
        float  f408  = raw_load1(v_a_2560, a2560_base + 408u);

        float t0 = saturate((col1_q.x - blk_a.x) / (blk_a.y - blk_a.x));
        float t1 = saturate((col1_q.x - blk_a.z) / (blk_a.w - blk_a.z));
        float t2 = saturate((col1_q.x - blk_b.x) / (blk_b.y - blk_b.x));
        float t3 = saturate((col1_q.x - blk_b.z) / (blk_b.w - blk_b.z));

        float s0 = t0 * t0 * mad(-2.0f, t0, 3.0f);
        float s1 = t1 * t1 * mad(-2.0f, t1, 3.0f);
        float s2 = t2 * t2 * mad(-2.0f, t2, 3.0f);
        float s3 = t3 * t3 * mad(-2.0f, t3, 3.0f);

        float w_a = blk_d.x * exp2(log2(s3) * blk_d.y) * smp_msk0.x;
        float w_b = blk_d.z * exp2(log2(s2) * blk_d.w) * smp_msk0.y;
        float w_c = blk_c.x * exp2(log2(s0) * blk_c.y) * smp_msk0.z;
        float w_d = blk_e.x * exp2(log2(s1) * blk_e.y) * smp_msk0.z;

        float h_a = max(blk_f.x * w_a, f352 * (use_wet_vtx_mask ? 0.0f : smp_msk0.x));
        float h_b = max(blk_f.y * w_b, blk_f.z * w_d);
        float mask_mul = f408 * w_c;

        float f552 = raw_load1(v_a_2560, a2560_base + 552u);
        float f444 = raw_load1(v_a_2560, a2560_base + 444u);
        float3 f416 = raw_load3(v_a_2560, a2560_base + 416u);

        float h_c = f444 * saturate(((1.0f - base_albedo.y) * col1_q.z - f552) / (1.0f - f552));
        float h_mix = saturate(mad(f416.z, col_delta.z, mad(f416.y, col_delta.y, mad(f416.x, col_delta.x, max(max(h_a, h_c), h_b)))));

        if (((flags & 131072u) == 0u) && (ov_idx != 0u))
        {
            uint ov_tex = asuint(raw_load1(v_a_1472, ov_idx * 64u + 36u));
            if (ov_tex != 0u)
            {
                uint3 ov_xf = asuint(raw_load3(v_a_1472, ov_idx * 64u + 4u));
                uint sel = ov_hdr_x & 255u;
                float2 raw_uv, gdx, gdy;
                if (sel > 2u)
                {
                    if (sel > 3u) { raw_uv = input.tc2;    gdx = ddx_2;  gdy = ddy_2; }
                    else          { raw_uv = input.tc1;    gdx = ddx_1;  gdy = ddy_1; }
                }
                else if (sel == 1u) { raw_uv = input.tc0.xy; gdx = ddx_0x; gdy = ddy_0x; }
                else                { raw_uv = input.tc0.zw; gdx = ddx_0z; gdy = ddy_0z; }

                float2 uv = eval_uv_affine(raw_uv, ov_xf.x, ov_xf.y, ov_xf.z);
                float2 uv_dx = xform_grad(gdx, ov_xf.y, ov_xf.z);
                float2 uv_dy = xform_grad(gdy, ov_xf.y, ov_xf.z);
                Texture2D<float4> t_ov = ResourceDescriptorHeap[NonUniformResourceIndex(min(ov_tex, VIEW_TITLE_LIMIT))];
                float4 s_ov = t_ov.SampleGrad(samp64, uv, uv_dx, uv_dy);
                h_mix = saturate(mad(s_ov.x, 2.0f, h_mix - 1.0f));
            }
        }

        uint b96_p = asuint(raw_load1(v_b_96, b96_off + 12u));
        float2 f908 = raw_load2(v_a_2560, a2560_base + 908u);
        float f536  = raw_load1(v_a_2560, a2560_base + 536u);
        float blend_t = mad(f908.y - f908.x, max(h_mix, mask_mul), f908.x);
        vtx_mask     = f536 * unorm8(b96_p >> 8u) * mask_mul;
        detail_blend = f536 * unorm8(b96_p) * blend_t * saturate(1.85f * base_albedo.y);
    }

    float dec_mask = 0.0f;
    if ((flags & 16384u) == 0u)
    {
        uint idx_d = b160.y >> 16u;
        if (idx_d != 0u)
        {
            uint entry = idx_d * 64u;
            uint tex_slot = asuint(raw_load1(v_a_1472, entry + 36u));
            if (tex_slot != 0u)
            {
                uint4 hdr = asuint(raw_load4(v_a_1472, entry));
                uint sel = hdr.x & 255u;
                float2 raw_uv, gdx, gdy;
                if (sel > 2u)
                {
                    if (sel > 3u) { raw_uv = input.tc2;    gdx = ddx_2;  gdy = ddy_2; }
                    else          { raw_uv = input.tc1;    gdx = ddx_1;  gdy = ddy_1; }
                }
                else if (sel == 1u) { raw_uv = input.tc0.xy; gdx = ddx_0x; gdy = ddy_0x; }
                else                { raw_uv = input.tc0.zw; gdx = ddx_0z; gdy = ddy_0z; }

                float2 uv = eval_uv_affine(raw_uv, hdr.y, hdr.z, hdr.w);
                float2 uv_dx = xform_grad(gdx, hdr.z, hdr.w);
                float2 uv_dy = xform_grad(gdy, hdr.z, hdr.w);
                Texture2D<float4> t = ResourceDescriptorHeap[NonUniformResourceIndex(min(tex_slot, VIEW_TITLE_LIMIT))];
                float4 smp = t.SampleGrad(samp64, uv, uv_dx, uv_dy);
                float h = saturate((smp.z - 0.5f) * 2.0f);
                dec_mask = h;
                if (h > 0.1f && h < 0.9f)
                {
                    nrm_dx_dy = float2(mad(2.0f, smp.x, nrm_dx_dy.x - 1.0f),
                                       mad(2.0f, smp.y, nrm_dx_dy.y - 1.0f));
                }
            }
        }
    }

    float3 f_pbr = base_pbr;
    float2 f_nrm_base = float2(base_nx, base_ny);
    float2 f_nrm_dx_dy = nrm_dx_dy;
    float  f_ao = detail_blend;
    float  f_smooth_mask = 0.0f;

    if ((flags & 512u) == 0u)
    {
        uint lyr_36 = asuint(raw_load1(v_a_2720, layer_base + 36u));
        float lyr_scale = f16tof32(lyr_36) * input.tc23.w;
        float2 lyr_uv = float2(
            mad(unorm8(lyr_36 >> 16u), 1.0f, lyr_scale * input.tc0.z),
            mad(unorm8(lyr_36 >> 24u), 1.0f, lyr_scale * input.tc0.w));
        float2 ddx_lyr = ddx(lyr_uv);
        float2 ddy_lyr = ddy(lyr_uv);

        bool allow_sub = !((a2720_48 & 1u) != 0u && !(1.0f > detail_blend));
        float h_saturate = 0.0f;
        if (allow_sub)
        {
            uint3 lyr_24 = uint3(
                asuint(raw_load1(v_a_2720, layer_base + 24u)),
                asuint(raw_load1(v_a_2720, layer_base + 52u)),
                asuint(raw_load1(v_a_2720, layer_base + 84u)));
            uint2 lyr_28 = asuint(raw_load2(v_a_2720, layer_base + 28u));
            uint2 lyr_64 = asuint(raw_load2(v_a_2720, layer_base + 64u));
            uint3 lyr_80 = asuint(raw_load3(v_a_2720, layer_base + 80u));
            float a2560_544 = raw_load1(v_a_2560, a2560_base + 544u);

            Texture2D<float4> t_sub = ResourceDescriptorHeap[min(a2752_80.w, VIEW_TITLE_LIMIT)];
            float4 s_sub = t_sub.SampleGrad(samp67, lyr_uv, ddx_lyr, ddy_lyr);

            float3 c_scale = float3((float)(lyr_24.x & 255u), (float)((lyr_24.x >> 8u) & 255u), (float)((lyr_24.x >> 16u) & 255u));
            float3 c_bias  = float3((float)(lyr_28.x & 255u), (float)((lyr_28.x >> 8u) & 255u), (float)((lyr_28.x >> 16u) & 255u));
            float3 c_pow_r = float3(
                100.0f / max(0.001f, 0.0015378703f * pow((float)(lyr_28.y & 255u), 2.0f)),
                100.0f / max(0.001f, 0.0015378703f * pow((float)((lyr_28.y >> 8u) & 255u), 2.0f)),
                100.0f / max(0.001f, 0.0015378703f * pow((float)((lyr_28.y >> 16u) & 255u), 2.0f)));

            float3 vcol_s = col0_q * 0.0039215689f;
            float3 m_c = saturate(exp2(log2(saturate(vcol_s * mad(c_scale, s_sub.xyz, c_bias))) * c_pow_r));
            float h_sum = saturate(m_c.x + m_c.y + m_c.z);

            float t_r = saturate((m_c.x - unorm8(lyr_64.x)) * (254.99998f / (float)((lyr_64.x >> 8u) & 255u)));
            float t_g = saturate((m_c.y - unorm8(lyr_64.y)) * (254.99998f / (float)((lyr_64.y >> 8u) & 255u)));
            float t_b = saturate((m_c.z - unorm8(lyr_64.y >> 16u)) * (254.99998f / (float)(lyr_64.y >> 24u)));
            float t_a = saturate(mad(f16tof32(lyr_24.y), base_albedo.z, -unorm8(lyr_64.x >> 16u)) * (254.99998f / (float)(lyr_64.x >> 24u)));
            float h_max = a2560_544 * max(dec_mask, saturate(t_r + t_g + t_b + t_a));

            float g1 = saturate(saturate((m_c.x - unorm8(lyr_80.x)) * (254.99998f / (float)((lyr_80.x >> 8u) & 255u))) * (254.99998f / (float)(lyr_80.z & 255u))
                              + saturate((m_c.y - unorm8(lyr_80.y)) * (254.99998f / (float)((lyr_80.y >> 8u) & 255u))) * (254.99998f / (float)((lyr_80.z >> 8u) & 255u))
                              + saturate((m_c.z - unorm8(lyr_80.y >> 16u)) * (254.99998f / (float)(lyr_80.y >> 24u))) * (254.99998f / (float)((lyr_80.z >> 16u) & 255u)));
            float g2 = saturate(mad(f16tof32(lyr_24.y), base_albedo.z, -unorm8(lyr_80.x >> 16u)) * (254.99998f / (float)(lyr_80.x >> 24u)) * (254.99998f / (float)(lyr_80.z >> 24u)));
            f_smooth_mask = max(g1, g2);
            f_ao = h_max;
            h_saturate = saturate(h_max);

            if (asuint(h_sum) != 0u)
            {
                if ((a2720_48 & 131072u) == 0u)
                {
                    float du = max(abs(QuadReadLaneAt(lyr_uv.x, 1u) - QuadReadLaneAt(lyr_uv.x, 0u)),
                                   abs(QuadReadLaneAt(lyr_uv.x, 2u) - QuadReadLaneAt(lyr_uv.x, 0u)));
                    float dv = max(abs(QuadReadLaneAt(lyr_uv.y, 1u) - QuadReadLaneAt(lyr_uv.y, 0u)),
                                   abs(QuadReadLaneAt(lyr_uv.y, 2u) - QuadReadLaneAt(lyr_uv.y, 0u)));
                    float step_uv = sqrt(mad(dv, dv, du * du));
                    float4 s_u = t_sub.SampleGrad(samp67, float2(lyr_uv.x + step_uv, lyr_uv.y), ddx_lyr, ddy_lyr);
                    float4 s_v = t_sub.SampleGrad(samp67, float2(lyr_uv.x, lyr_uv.y + step_uv), ddx_lyr, ddy_lyr);

                    uint lyr_40 = asuint(raw_load1(v_a_2720, layer_base + 40u));
                    float lo40 = (float)((lyr_40 >> 16u) & 255u);
                    float inv_r40 = 254.99998f / ((float)(lyr_40 >> 24u) - lo40);
                    float inv_s = 1.0f / (1e-4f + step_uv);
                    float b_str = f16tof32(lyr_40);

                    float hc = saturate(mad(-0.0039215689f, lo40, h_sum) * inv_r40);
                    float3 mc_u = saturate(exp2(log2(saturate(vcol_s * mad(c_scale, s_u.xyz, c_bias))) * c_pow_r));
                    float3 mc_v = saturate(exp2(log2(saturate(vcol_s * mad(c_scale, s_v.xyz, c_bias))) * c_pow_r));
                    float hu = saturate(mad(-0.0039215689f, lo40, saturate(mc_u.x + mc_u.y + mc_u.z)) * inv_r40);
                    float hv = saturate(mad(-0.0039215689f, lo40, saturate(mc_v.x + mc_v.y + mc_v.z)) * inv_r40);

                    f_nrm_dx_dy.x = mad((10.0f * (hu - hc)) * (0.001f * inv_s), b_str, nrm_dx_dy.x);
                    f_nrm_dx_dy.y = mad((0.01f * inv_s) * (hv - hc), b_str, nrm_dx_dy.y);
                }
                else
                {
                    uint lyr_40 = asuint(raw_load1(v_a_2720, layer_base + 40u));
                    float lo40 = (float)((lyr_40 >> 16u) & 255u);
                    float inv_r40 = 254.99998f / ((float)(lyr_40 >> 24u) - lo40);
                    float w_pbr = saturate(mad(-0.0039215689f, lo40, h_sum) * inv_r40);
                    f_pbr.z = mad(-f16tof32(lyr_40), w_pbr, base_pbr.z);
                }
            }
        }
        else
        {
            f_ao = dec_mask;
        }

        float blend_a = saturate(h_saturate + mad(-input.tc23.z, (float)col1_sel, input.tc23.z));
        float inv_ab = 1.0f - base_albedo.z;
        float b_n1 = mad(col0w_q, 2.0f, -1.0f);
        f_pbr.z = mad(mad(f_pbr.z - col0w_q, inv_ab, col0w_q - f_pbr.z), blend_a, f_pbr.z);
        f_nrm_base.x = mad(blend_a, mad(base_nx - b_n1, inv_ab, b_n1 - base_nx), base_nx);
        f_nrm_base.y = mad(blend_a, mad(base_ny - b_n1, inv_ab, b_n1 - base_ny), base_ny);
    }

    DecalState dec;
    dec.roughness = detail_blend;
    dec.nrm_over  = float2(0.0f, 0.0f);
    dec.ao        = f_ao;
    dec.col_bgr   = float3(0.0f, 0.0f, 0.0f);
    dec.nrm_mul   = float2(0.0f, 0.0f);
    dec.weight_a  = 1.0f - f_ao;
    dec.weight_b  = 1.0f;
    dec.weight_c  = 1.0f - f_ao;
    dec.weight_d  = 1.0f;

    if ((flags & 4096u) == 0u)
    {
        apply_decal_layer(v_a_1472, b160.z & 65535u,
                          input.tc0, input.tc1, input.tc2,
                          ddx_0x, ddy_0x, ddx_0z, ddy_0z, ddx_1, ddy_1, ddx_2, ddy_2,
                          false, dec);
        apply_decal_layer(v_a_1472, b160.x & 65535u,
                          input.tc0, input.tc1, input.tc2,
                          ddx_0x, ddy_0x, ddx_0z, ddy_0z, ddx_1, ddy_1, ddx_2, ddy_2,
                          true, dec);
    }

    float3 n_vert = quant_f16_3(input.tc3);
    float inv_n_vert = rsqrt(dot(n_vert, n_vert));

    float  fin_r     = dec.col_bgr.y;
    float  fin_g     = dec.col_bgr.z;
    float  fin_b     = dec.col_bgr.x;
    float  fin_rough = dec.roughness;
    float  fin_ao    = dec.ao;
    float  fin_wa    = dec.weight_a;
    float  fin_wb    = dec.weight_b;
    float2 fin_nrm_ov = dec.nrm_over;
    float2 fin_nrm_ml = dec.nrm_mul;

    float cur_pbr_z = f_pbr.z;
    float2 cur_nrm_dx_dy = f_nrm_dx_dy;
    float2 cur_nrm_base  = float2(0.0f, 0.0f);

    float4 c0_320 = raw_load4(v_c_0, 320u);

    if (flag8_zero)
    {
        bool ao_gt_wa = fin_ao > fin_wa;
        float blend_s = ao_gt_wa ? min(saturate(mad(fin_wa, -2.0f, 1.0f)), fin_ao)
                                 : min(saturate(mad(fin_ao, -2.0f, 1.0f)), fin_wa);
        uint lyr_blk = (b384_1024 + byte0) * 3u + (ao_gt_wa ? 2u : 0u);
        uint lyr_off = lyr_blk * 76u;

        RawView v_a_1344 = make_raw(ud[2].x + 1344u);
        uint l1344_0  = asuint(raw_load1(v_a_1344, lyr_off));
        uint4 l1344_36 = asuint(raw_load4(v_a_1344, lyr_off + 36u));
        uint l1344_52 = asuint(raw_load1(v_a_1344, lyr_off + 52u));

        bool swap_uv = ((a2720_48 >> 16u) & 1u) != 0u;
        float uv_su = f16tof32(l1344_0 >> 16u) * input.tc23.w;
        float uv_sv = f16tof32(l1344_0)        * input.tc23.w;
        float2 uv_arr_0 = float2(uv_su * (swap_uv ? tri_u : tri_v), uv_su * (swap_uv ? tri_v : tri_u));
        float2 uv_arr_1 = float2(uv_sv * (swap_uv ? tri_u : tri_v), uv_sv * (swap_uv ? tri_v : tri_u));
        float slice_0 = (float)(l1344_52 & 127u);
        float slice_1 = (float)(l1344_36.x & 127u);

        Texture2DArray<float4> t_arr0 = ResourceDescriptorHeap[min(a2752_16, VIEW_TITLE_LIMIT)];
        Texture2DArray<float4> t_arr1 = ResourceDescriptorHeap[min(a2752_0.w, VIEW_TITLE_LIMIT)];

        float sl_o0 = (c0_320.y >= 0.0f) ? c0_320.y : slice_0;
        float sl_o1 = (c0_320.y >= 0.0f) ? c0_320.y : slice_1;
        float4 smp0 = t_arr0.Sample(samp75, float3(uv_arr_0, slice_0));
        float4 smp1 = t_arr1.Sample(samp75, float3(uv_arr_0, round(trunc(sl_o0))));
        float4 smp2 = t_arr0.Sample(samp75, float3(uv_arr_1, slice_1));
        float4 smp3 = t_arr1.Sample(samp75, float3(uv_arr_1, round(trunc(sl_o1))));

        float a2560_540 = raw_load1(v_a_2560, a2560_base + 540u);
        float tw = tri_dom_w * (blend_s + blend_s);
        float w_n0 = unorm8(l1344_52 >> 8u);
        float w_n1 = unorm8(l1344_36.x >> 8u);
        float2 dn_0 = mad(smp1.xy, 2.0f, -1.0f) * w_n0 + mad(smp3.xy, 2.0f, -1.0f) * w_n1;
        dn_0 *= blend_s;

        float3 d_col = float3(
            snorm8(l1344_36.z >> 16u) * (smp2.x - 0.50195998f),
            mad(snorm8(l1344_36.x >> 24u), smp2.y - 0.50195998f, snorm8(l1344_52 >> 24u) * (smp0.y - 0.50195998f)),
            mad(snorm8(l1344_36.x >> 16u), smp2.z - 0.50195998f, snorm8(l1344_52 >> 16u) * (smp0.z - 0.50195998f)));

        cur_pbr_z = mad(a2560_540, tw * d_col.x, cur_pbr_z);
        cur_nrm_base = a2560_540 * tw * d_col.yz;

        float2 dn_ordered = swap_uv ? float2(dn_0.y, dn_0.x) : dn_0;
        if (((a2720_48 >> 12u) & 1u) == 0u || ((asuint(raw_load1(v_a_1344, ((b384_1024 + byte0) * 3u) * 76u + 36u)) >> 7u) & 1u) == 0u || ao_gt_wa)
        {
            cur_nrm_dx_dy += a2560_540 * dn_ordered;
        }
    }

    float cur_r = fin_r, cur_g = fin_g, cur_b = fin_b;
    float cur_pbr_x = fin_nrm_ov.x, cur_pbr_y = fin_nrm_ml.y;
    float cur_ao_mask = 0.0f;

    if (fin_ao > 0.0f && ((flags & 512u) == 0u))
    {
        uint lyr2 = ((b384_1024 + byte0) * 3u + 2u) * 76u;
        RawView v_a_1344 = make_raw(ud[2].x + 1344u);
        uint3 l1344_16 = asuint(raw_load3(v_a_1344, lyr2 + 16u));

        float lut_u = saturate(cur_nrm_base.x + base_albedo.x);
        float lut_v = 0.00390625f * ((float)(l1344_16.y & 255u) + 0.5f);
        float lut_s = (float)((l1344_16.y >> 8u) & 255u);
        Texture2DArray<float4> t_lut = ResourceDescriptorHeap[min(a2752_28.y, VIEW_TITLE_LIMIT)];
        float4 s_lut = t_lut.SampleLevel(samp64, float3(lut_u, lut_v, lut_s), 0.0f);

        float3 c16 = float3(unorm8(l1344_16.x), unorm8(l1344_16.x >> 8u), unorm8(l1344_16.x >> 16u));
        float3 b_lut = mad(s_lut.xyz - c16, fin_nrm_ml.x, c16);
        cur_r = mad(b_lut.x, fin_ao, fin_r);
        cur_g = mad(b_lut.y, fin_ao, fin_g);
        cur_b = mad(b_lut.z, fin_ao, fin_b);

        float blend_n = mad(fin_ao, (float)base_pbr.x - (float)base_pbr.y, (float)base_pbr.y); // Wait: %579=%3316 uses %579-%580!
        // Exact %3316 = %579 - %580 = base_pbr.x - base_pbr.y
        cur_pbr_x = mad(0.0039215689f * fin_ao, (float)(l1344_16.z & 255u), fin_nrm_ov.x);
        float v_r = mad((float)(l1344_16.z >> 24u) - (float)((l1344_16.z >> 16u) & 255u),
                        mad(fin_ao, base_pbr.x - base_pbr.y, base_pbr.y),
                        (float)((l1344_16.z >> 16u) & 255u));
        cur_pbr_y = mad(0.0039215689f * fin_ao, v_r, fin_nrm_ml.y);
        cur_ao_mask = fin_ao * fin_nrm_ml.x;
    }

    float cur_rough = fin_rough;
    if (fin_wa > 0.0f)
    {
        bool use_wet_puddle = (a2720_48 & 134217728u) != 0u;
        float puddle_in;
        if (use_wet_puddle)
        {
            float4 p_wts = raw_load4(v_a_2560, a2560_base + 56u);
            float  p_z   = raw_load1(v_a_2560, a2560_base + 72u);
            puddle_in = mad(p_wts.x, mad(p_wts.z, input.tc10.x, mad(p_wts.w, input.tc10.y, p_z * input.tc10.z)), p_wts.y);
        }
        else
        {
            puddle_in = cur_nrm_base.x + base_albedo.y;
        }
        float p_val = saturate(puddle_in);

        uint lyr_p = ((b384_1024 + byte0) * 3u) * 76u;
        RawView v_a_1344 = make_raw(ud[2].x + 1344u);
        uint4 l_top = asuint(raw_load4(v_a_1344, lyr_p + 16u));

        float p_lut_u = p_val;
        float p_lut_v = 0.00390625f * ((float)(l_top.y & 255u) + 0.5f);
        float p_lut_s = (float)((l_top.y >> 8u) & 255u);
        Texture2DArray<float4> t_lut = ResourceDescriptorHeap[min(a2752_28.y, VIEW_TITLE_LIMIT)];
        float4 s_plut = t_lut.SampleLevel(samp64, float3(p_lut_u, p_lut_v, p_lut_s), 0.0f);

        float3 c_top = float3(unorm8(l_top.x), unorm8(l_top.x >> 8u), unorm8(l_top.x >> 16u));
        bool no_col_top = !(c_top.x != 0.0f || c_top.y != 0.0f || c_top.z != 0.0f);
        float no_col_f = no_col_top ? 1.0f : 0.0f;
        cur_ao_mask = mad(no_col_f, fin_wa, cur_ao_mask);

        float3 p_rgb = c_top;
        if ((a2720_48 & 805306368u) != 0u)
        {
            uint3 w_t = uint3(
                asuint(raw_load1(v_a_1344, (((b384_1024 + byte0) * 3u + 0u) * 76u) + 4u)),
                asuint(raw_load1(v_a_1344, (((b384_1024 + byte0) * 3u + 1u) * 76u) + 4u)),
                asuint(raw_load1(v_a_1344, (((b384_1024 + byte0) * 3u + 2u) * 76u) + 4u)));
            float p_sub = p_val - 0.5f;
            float w0 = saturate(mad(p_val, -2.0f, 1.0f));
            float w1 = saturate(mad(abs(p_sub), -2.0f, 1.0f));
            float w2 = saturate(p_sub + p_sub);
            float3 bl = float3(
                0.0039215689f * mad((float)(w_t.z & 255u), w2, mad((float)(w_t.y & 255u), w1, (float)(w_t.x & 255u) * w0)),
                0.0039215689f * mad((float)((w_t.z >> 8u) & 255u), w2, mad((float)((w_t.y >> 8u) & 255u), w1, (float)((w_t.x >> 8u) & 255u) * w0)),
                0.0039215689f * mad((float)((w_t.z >> 16u) & 255u), w2, mad((float)((w_t.y >> 16u) & 255u), w1, (float)((w_t.x >> 16u) & 255u) * w0)));
            if (((a2720_48 >> 28u) & 1u) != 0u)
            {
                p_rgb = float3(bl.x, bl.y, bl.z);
            }
        }
        p_rgb = mad(s_plut.xyz - p_rgb, no_col_f, p_rgb);
        float c0_192_z = raw_load4(v_c_0, 192u).z;
        p_rgb = mad(c0_192_z, base_albedo - p_rgb, p_rgb);

        uint top_m0 = l_top.z;
        uint top_f0 = asuint(raw_load1(v_a_1344, lyr_p + 60u));
        bool m0_flag = (top_f0 & 16777216u) == 0u;
        bool has_3_layers = ((a2720_48 >> 28u) & 1u) != 0u;

        float r_hi, r_lo, met;
        if (has_3_layers)
        {
            float p_sub = p_val - 0.5f;
            float w0 = saturate(mad(p_val, -2.0f, 1.0f));
            float w1 = saturate(mad(abs(p_sub), -2.0f, 1.0f));
            float w2 = saturate(p_sub + p_sub);

            uint lyr1 = ((b384_1024 + byte0) * 3u + 1u) * 76u;
            uint lyr2 = ((b384_1024 + byte0) * 3u + 2u) * 76u;
            uint m1 = asuint(raw_load1(v_a_1344, lyr1 + 24u));
            uint f1 = asuint(raw_load1(v_a_1344, lyr1 + 60u));
            uint m2 = asuint(raw_load1(v_a_1344, lyr2 + 24u));
            uint f2 = asuint(raw_load1(v_a_1344, lyr2 + 60u));

            float r0_lo = m0_flag ? unorm8(top_m0 >> 16u) : unorm8(top_f0 >> 16u);
            float r0_hi = m0_flag ? unorm8(top_m0 >> 24u) : unorm8(top_f0 >> 16u);
            bool  f1_b  = ((f1 >> 24u) & 1u) != 0u;
            float r1_lo = f1_b ? unorm8(f1 >> 16u) : unorm8(m1 >> 16u);
            float r1_hi = f1_b ? unorm8(f1 >> 16u) : unorm8(m1 >> 24u);
            bool  f2_b  = ((f2 >> 24u) & 1u) != 0u;
            float r2_lo = f2_b ? unorm8(f2 >> 16u) : unorm8(m2 >> 16u);
            float r2_hi = f2_b ? unorm8(f2 >> 16u) : unorm8(m2 >> 24u);

            float lo_m = mad(r2_lo, w2, mad(r1_lo, w1, r0_lo * w0));
            float hi_m = mad(r2_hi, w2, mad(r1_hi, w1, r0_hi * w0));
            r_lo = mad(hi_m - lo_m, base_pbr.y, lo_m);

            float mt_raw = mad((float)(m2 & 255u), w2, (float)(m1 & 255u) * w1 + (float)(top_m0 & 255u) * w0);
            float mn_raw = mad((float)((m2 >> 8u) & 255u), w2, (float)((m1 >> 8u) & 255u) * w1 + (float)((top_m0 >> 8u) & 255u) * w0);
            met = mad(0.0039215689f * (mn_raw - mt_raw), base_pbr.x, 0.0039215689f * mt_raw);
        }
        else
        {
            float lo_v = m0_flag ? unorm8(top_m0 >> 16u) : unorm8(top_f0 >> 16u);
            float hi_v = m0_flag ? unorm8(top_m0 >> 24u) : unorm8(top_f0 >> 16u);
            r_lo = mad(hi_v - lo_v, base_pbr.y, lo_v);
            met = 0.0039215689f * mad((float)((top_m0 >> 8u) & 255u) - (float)(top_m0 & 255u), base_pbr.x, (float)(top_m0 & 255u));
        }

        float w_fw = fin_wb * fin_wa;
        cur_pbr_x = mad(fin_wa, met, cur_pbr_x);
        cur_rough = mad(r_lo, fin_wa, cur_rough);
        cur_r = mad(w_fw, p_rgb.x, cur_r);
        cur_g = mad(w_fw, p_rgb.y, cur_g);
        cur_b = mad(w_fw, p_rgb.z, cur_b);
    }

    float f_tweak_ao = 0.0f, f_tweak_mask = 0.0f;
    if ((flags & 64u) == 0u)
    {
        uint lyr92 = asuint(raw_load1(v_a_2720, layer_base + 92u));
        float3 f76 = raw_load3(v_a_2560, a2560_base + 76u);
        float3 f44 = raw_load3(v_a_2560, a2560_base + 44u);
        float sc_t = (0.19607845f * input.tc23.w) * (float)(lyr92 >> 24u);
        float2 uv_t = float2(mad(sc_t, input.tc0.z, f76.x), mad(sc_t, input.tc0.w, f76.y));

        Texture2D<float4> t_twk = ResourceDescriptorHeap[min(a2752_80.w, VIEW_TITLE_LIMIT)];
        float4 s_twk = t_twk.Sample(samp67, uv_t);

        uint3 lyr0_12 = asuint(raw_load3(v_a_2720, layer_base));
        uint lyr_60   = asuint(raw_load1(v_a_2720, layer_base + 60u));

        float3 m_twk = saturate(f44.y * mad(-f44.x, 1.0f - s_twk.xyz, 1.0f));
        float  w_twk0 = 0.0039215689f * m_twk.x * (float)((lyr92 >> 8u) & 255u);
        float  w_twk1 = 0.0039215689f * m_twk.z * (float)((lyr92 >> 16u) & 255u);
        float  w_twk2 = saturate(0.0039215689f * (float)(((lyr0_12.y >> 8u) & 255u) + (lyr0_12.y & 255u)) * m_twk.y);
        float  s_x    = saturate(0.0039215689f * (float)(((lyr0_12.x >> 8u) & 255u) + (lyr0_12.x & 255u)) * m_twk.y);

        float val_t = mad(mad(0.0078431377f, (float)(lyr_60 >> 24u), -1.0f), w_twk1,
                          mad(mad(0.0078431377f, (float)((lyr_60 >> 8u) & 255u), -1.0f), w_twk0, s_x));
        f_tweak_ao = clamp(val_t, -1.0f, 1.0f);

        uint b20 = (a2720_48 >> 20u) & 1u;
        uint b23 = (a2720_48 >> 23u) & 1u;
        uint b26 = (a2720_48 >> 26u) & 1u;
        f_tweak_mask = saturate(((b23 != 0u) ? w_twk1 : 0.0f) + ((b20 != 0u) ? w_twk0 : 0.0f) + ((b26 != 0u) ? w_twk2 : 0.0f));
    }

    uint lyr_56 = asuint(raw_load1(v_a_2720, layer_base + 56u));
    float cmax = max(cur_r, max(cur_g, cur_b));
    float cmin_gb = min(cur_g, cur_b);
    float cmax_gb = max(cur_g, cur_b);
    float cmin_rgb = min(cur_r, cmax_gb);
    float cdelta = cmax - min(cmin_rgb, cmin_gb);
    float h_off = (cur_r < cmax_gb) ? ((cur_g < cur_b) ? 0.66666669f : -0.33333334f)
                                    : ((cur_g < cur_b) ? -1.0f : 0.0f);
    float hsv_h = abs(mad(cmin_rgb - cmin_gb, 1.0f / mad(6.0f, cdelta, 1e-10f), h_off));

    float hsv_s = cdelta / (1e-10f + cmax);
    float hsv_v = cmax;
    float tint_k = (1.0f - cur_ao_mask) * mad(2.0f, base_albedo.y - 0.5f, cur_nrm_base.x);

    uint lyr_base3 = (b384_1024 + byte0) * 3u;
    float f_pbr_y_twk = saturate((cur_pbr_y + f_pbr.y) + mad(0.0039215689f * mad((float)(lyr_56 & 255u), fin_wa, (float)((lyr_56 >> 16u) & 255u) * fin_ao), f_tweak_mask, 0.0f));

    {
        RawView v_a_1344 = make_raw(ud[2].x + 1344u);
        uint l_top28 = asuint(raw_load1(v_a_1344, (lyr_base3 * 76u) + 28u));
        uint l_bot28 = asuint(raw_load1(v_a_1344, ((lyr_base3 + 2u) * 76u) + 28u));

        if (0.0f > tint_k)
        {
            float m_v = mad(-0.0039215689f * mad((float)((l_bot28 >> 16u) & 255u), fin_ao, (float)((l_top28 >> 16u) & 255u) * fin_wa),
                            saturate(-tint_k), 1.0f);
            hsv_s = mad(-m_v, 1.0f - hsv_s, 1.0f);
            hsv_v = m_v * cmax;
        }
        else
        {
            float m_v = mad(-0.0039215689f * mad((float)(l_bot28 >> 24u), fin_ao, (float)(l_top28 >> 24u) * fin_wa),
                            saturate(tint_k), 1.0f);
            hsv_s = mad(-m_v, 1.0f - hsv_s, 1.0f);
            hsv_v = m_v * cmax;
        }

        if (f_tweak_ao != 0.0f)
        {
            float m_raw = mad((float)((l_bot28 >> 8u) & 255u), fin_ao, (float)((l_top28 >> 8u) & 255u) * fin_wa);
            float m_v = mad(-0.0039215689f * m_raw, (0.0039215689f * f_tweak_ao) * mad((float)(lyr_56 & 255u), fin_wa, (float)((lyr_56 >> 16u) & 255u) * fin_ao), 1.0f);
            hsv_s = mad(-m_v, 1.0f - hsv_s, 1.0f);
            hsv_v = m_v * hsv_v;
        }
    }

    float3 rgb_hsv = float3(
        mad(saturate(abs(mad(hsv_h, 6.0f, -3.0f)) - 1.0f) - 1.0f, hsv_s, 1.0f) * hsv_v,
        mad(saturate(2.0f - abs(mad(6.0f, hsv_h, -2.0f))) - 1.0f, hsv_s, 1.0f) * hsv_v,
        mad(saturate(2.0f - abs(mad(6.0f, hsv_h, -4.0f))) - 1.0f, hsv_s, 1.0f) * hsv_v);

    // Base coat / multi-layer blend if (flags & 4) == 0
    float bc_pbr_z    = cur_pbr_z;
    float bc_nrm_x    = f_nrm_base.x;
    float bc_nrm_y    = f_nrm_base.y;
    float2 bc_nrm_ov  = float2(cur_nrm_dx_dy.x, cur_nrm_dx_dy.y);
    float bc_pbr_w    = cur_pbr_y;
    float bc_rough    = f_pbr_y_twk;
    float3 bc_rgb     = rgb_hsv;
    float2 bc_extra   = float2(vtx_mask, detail_blend);
    float bc_met      = cur_pbr_x;
    uint  bc_a2560_o  = a2560_base;

    if ((flags & 4u) == 0u)
    {
        float layer_blend_sum = fin_ao + vtx_mask;
        bool has_blend = layer_blend_sum > 0.0f;
        if (has_blend)
        {
            float layer_max = max(fin_ao, vtx_mask);
            float l492 = raw_load1(v_a_2560, a2560_base + 492u);
            uint  l716 = asuint(raw_load1(v_a_2560, a2560_base + 716u));
            float4 l748 = raw_load4(v_a_2560, a2560_base + 748u);

            float uv_sc = l492 * input.tc23.w;
            float sl = (float)l716;
            float sl_o = (c0_320.y >= 0.0f) ? c0_320.y : sl;
            Texture2DArray<float4> t_arr0 = ResourceDescriptorHeap[min(a2752_16, VIEW_TITLE_LIMIT)];
            Texture2DArray<float4> t_arr1 = ResourceDescriptorHeap[min(a2752_0.w, VIEW_TITLE_LIMIT)];

            float2 uv_arr = float2(uv_sc * tri_v, uv_sc * tri_u);
            float2 uv_dx_arr = uv_sc * float2(ddx_tri.y, ddx_tri.x);
            float2 uv_dy_arr = uv_sc * float2(ddy_tri.y, ddy_tri.x);

            float4 sa0 = t_arr0.SampleGrad(samp75, float3(uv_arr, sl), uv_dx_arr, uv_dy_arr);
            float4 sa1 = t_arr1.SampleGrad(samp75, float3(uv_arr, round(trunc(sl_o))), uv_dx_arr, uv_dy_arr);

            float2 l592 = raw_load2(v_a_2560, a2560_base + 592u);
            float4 l660 = raw_load4(v_a_2560, a2560_base + 660u);
            float2 l692 = raw_load2(v_a_2560, a2560_base + 692u);
            float4 l324 = raw_load4(v_a_2560, a2560_base + 324u);
            float  l628 = raw_load1(v_a_2560, a2560_base + 628u);
            float2 l608 = raw_load2(v_a_2560, a2560_base + 608u);
            float2 l564 = raw_load2(v_a_2560, a2560_base + 564u);
            float2 l764 = raw_load2(v_a_2560, a2560_base + 764u);
            float3 l240 = raw_load3(v_a_2560, a2560_base + 240u);

            float st_h = saturate((col1_q.x - (l748.y - l748.z)) / l748.z);
            float mask_d = st_h * st_h * mad(st_h, -2.0f, 3.0f) * max(l748.x, l628 * vtx_mask);
            float d_fade = mad(-l748.w, mask_d, 1.0f);

            float sw0 = saturate((layer_max - l692.x) / (l692.y - l692.x));
            float sw0_s = sw0 * sw0 * mad(sw0, -2.0f, 3.0f);
            float sw1 = saturate((layer_max - l660.z) / (l660.w - l660.z));
            float sw2 = saturate((layer_max - l660.x) / (l660.y - l660.x));
            float sw3 = saturate((layer_max - l608.x) / (l608.y - l608.x));

            float h_noise = (sa0.z - 0.5f) * (l592.x + l592.x);
            float base_y_b = mad(l324.y - l324.x, h_noise, l324.x);
            float f4526 = mad(l324.w - l324.z, h_noise, l324.z - cur_pbr_y);
            float f4533 = mad(l764.y - l764.x, h_noise, l764.x - base_y_b);
            float f4542 = mad(mask_d, f4533, base_y_b - f_pbr_y_twk);

            float t_l564 = saturate((vtx_mask - l564.x) / (l564.y - l564.x));
            float inv_t564 = saturate(mad(-vtx_mask + l564.x, 1.0f / (l564.y - l564.x), 1.0f));

            bc_pbr_z = mad(t_l564, 0.49411765f - cur_pbr_z, cur_pbr_z);
            bc_nrm_x = inv_t564 * f_nrm_base.x;
            bc_nrm_y = inv_t564 * f_nrm_base.y;
            bc_rgb   = mad(mad(d_fade, l240, -rgb_hsv), sw0_s, rgb_hsv);
            bc_met   = mad(sw2 * sw2 * f4526, mad(sw2, -2.0f, 3.0f), cur_pbr_x);
            bc_rough = mad(sw1 * sw1 * f4542, mad(sw1, -2.0f, 3.0f), f_pbr_y_twk);

            float nw = l592.y * tri_dom_w;
            bc_nrm_ov.x = mad(mad(nw * mad(sa1.x, 2.0f, -1.0f), sw3, -cur_nrm_dx_dy.x), layer_max, cur_nrm_dx_dy.x);
            bc_nrm_ov.y = mad(mad(nw * mad(sa1.y, 2.0f, -1.0f), sw3, -cur_nrm_dx_dy.y), layer_max, cur_nrm_dx_dy.y);

            if (vtx_mask > 0.0f)
            {
                float3 l724 = raw_load3(v_a_2560, a2560_base + 724u);
                float  l644 = raw_load1(v_a_2560, a2560_base + 644u);
                float2 l648 = raw_load2(v_a_2560, a2560_base + 648u);
                float sc_n = l724.z * input.tc23.w;
                float sl_n = (c0_320.y >= 0.0f) ? c0_320.y : (float)asuint(l724.x);
                float sl_n_r = round(trunc(sl_n));

                float2 gn;
                if (use_tri == 0u)
                {
                    float2 uv_f = float2(sc_n * tri_u, sc_n * tri_v);
                    float4 sn0 = t_arr1.SampleGrad(samp75, float3(uv_f, sl_n_r),
                                                   sc_n * ddx_tri, sc_n * ddy_tri);
                    gn = l644 * tri_dom_w * mad(sn0.xy, 2.0f, -1.0f);
                }
                else
                {
                    float2 uv_xy = float2(sc_n * proj_pos.x, sc_n * proj_pos.y);
                    float2 uv_zx = float2(sc_n * proj_pos.z, sc_n * proj_pos.x);
                    float2 uv_zy = float2(sc_n * proj_pos.z, sc_n * proj_pos.y);
                    float4 s0 = t_arr1.SampleGrad(samp75, float3(uv_xy, sl_n_r), sc_n * ddx_tc11.xy, sc_n * ddy_tc11.xy);
                    float4 s1 = t_arr1.SampleGrad(samp75, float3(uv_zx, sl_n_r), sc_n * ddx_tc11.zx, sc_n * ddy_tc11.zx);
                    float4 s2 = t_arr1.SampleGrad(samp75, float3(uv_zy, sl_n_r), sc_n * ddx_tc11.zy, sc_n * ddy_tc11.zy);
                    gn = l644 * (tri_w.z * mad(s0.xy, 2.0f, -1.0f)
                               + tri_w.y * mad(s1.xy, 2.0f, -1.0f)
                               + tri_w.x * mad(s2.xy, 2.0f, -1.0f));
                }
                float f4703 = saturate((vtx_mask - l648.x) / (l648.y - l648.x));
                bc_extra = float2(f4703 * gn.y, f4703 * gn.x);
            }
            else
            {
                bc_extra = float2(0.0f, 0.0f);
            }
        }
        else
        {
            bc_nrm_ov = float2(cur_nrm_dx_dy.x, cur_nrm_dx_dy.y);
            bc_extra  = float2(0.0f, 0.0f);
        }

        // Dynamic decal/impact projection at a2560_base + 272 (eliminated redundant WaveReadLaneFirst/IsHelperLane)
        float4 d272 = raw_load4(v_a_2560, a2560_base + 272u);
        float d_rad = saturate(d272.w);
        if (d_rad > 0.0f)
        {
            bool has_imp_flag = ((a448_24 & 131072u) != 0u) && ((a2720_48 & 8u) != 0u);
            if (!has_imp_flag)
            {
                float4 sph = raw_load4(v_a_2560, a2560_base + 288u);
                float falloff = saturate(mad(-length(input.tc10 - sph.xyz), 1.0f / sph.w, 1.0f) * 3.3333333f) * d_rad;
                if (falloff > 0.0f)
                {
                    uint sl_imp = asuint(raw_load1(v_a_2560, a2560_base + 716u));
                    float sc_imp = raw_load1(v_a_2560, a2560_base + 492u) * input.tc23.w;
                    Texture2DArray<float4> t_arr1 = ResourceDescriptorHeap[min(a2752_0.w, VIEW_TITLE_LIMIT)];
                    float sl_f = (c0_320.y >= 0.0f) ? c0_320.y : (float)sl_imp;
                    float4 s_imp = t_arr1.SampleGrad(samp75,
                                                     float3(sc_imp * tri_v, sc_imp * tri_u, round(trunc(sl_f))),
                                                     sc_imp * float2(ddx_tri.y, ddx_tri.x),
                                                     sc_imp * float2(ddy_tri.y, ddy_tri.x));
                    float2 l608_i = raw_load2(v_a_2560, a2560_base + 608u);
                    float  l596_i = raw_load1(v_a_2560, a2560_base + 596u);
                    float  w_imp  = saturate((falloff - l608_i.x) / (l608_i.y - l608_i.x));

                    bc_met   = mad(-falloff, bc_met, bc_met);
                    bc_rough = mad(falloff, 1.0f - bc_rough, bc_rough);
                    bc_rgb   = mad(d272.xyz - bc_rgb, falloff, bc_rgb);
                    bc_nrm_ov.x = mad(mad(l596_i * mad(s_imp.x, 2.0f, -1.0f), w_imp, -bc_nrm_ov.x), falloff, bc_nrm_ov.x);
                    bc_nrm_ov.y = mad(mad(l596_i * mad(s_imp.y, 2.0f, -1.0f), w_imp, -bc_nrm_ov.y), falloff, bc_nrm_ov.y);
                    // Wait: %4955 goes to %4971 -> %4999 -> used in %5035 low-bits (unused!). Keep exact math just in case.
                }
            }
        }
    }

    // Rotate tangent normal when (flags & 8) != 0
    float2 rot_nrm = float2(bc_nrm_x, bc_nrm_y);
    if (!flag8_zero)
    {
        float ny_rot = bc_nrm_ov.y * tc5_q.w;
        rot_nrm.y = mad(-ny_rot, rot_sin, mad(bc_nrm_ov.x, rot_cos, bc_nrm_y));
        rot_nrm.x = mad(ny_rot,  rot_cos, mad(bc_nrm_ov.x, rot_sin, bc_nrm_x));
    }

    float n_z = sqrt(max(1e-4f, mad(-rot_nrm.y, rot_nrm.y, mad(-rot_nrm.x, rot_nrm.x, 1.0f))));
    float3 t_x = tc6_q.xyz;
    float3 t_y = tc5_q.xyz;
    float3 t_z = tc4_q;

    float3 ws_nrm = float3(
        mad(n_z, t_z.x, mad(rot_nrm.x, t_x.x, rot_nrm.y * t_y.x)),
        mad(n_z, t_z.y, mad(rot_nrm.x, t_x.y, rot_nrm.y * t_y.y)),
        mad(n_z, t_z.z, mad(rot_nrm.x, t_x.z, rot_nrm.y * t_y.z)));

    // Apply vtx normal offset if (vtx_mask > 0 && (flags & 8) == 0)
    if (flag8_zero && (vtx_mask > 0.0f))
    {
        float nz_e = sqrt(max(1e-4f, mad(-bc_extra.y, bc_extra.y, mad(-bc_extra.x, bc_extra.x, 1.0f))));
        float3 o_vec = float3(
            mad(nz_e, t_z.x, mad(bc_extra.y, tc8_q.x, mad(bc_extra.x, tc7_q.x, -t_z.x))),
            mad(nz_e, t_z.y, mad(bc_extra.y, tc8_q.y, mad(bc_extra.x, tc7_q.y, -t_z.y))),
            mad(nz_e, t_z.z, mad(bc_extra.y, tc8_q.z, mad(bc_extra.x, tc7_q.z, -t_z.z))));
        float d_no = dot(ws_nrm, o_vec);
        float3 bent = ws_nrm + vtx_mask * (o_vec - 0.25f * d_no * ws_nrm);
        ws_nrm = bent * rsqrt(dot(bent, bent));
    }

    // Anisotropic/tangent-basis twist when (flags & 8) == 0
    if (flag8_zero)
    {
        float3 c1 = normalize(cross(tc7_q, tc8_q));
        float  h_aniso = dot(t_z, c1);
        float3 c2_u = normalize(cross(tc8_q, ws_nrm));
        float3 c3_s = cross(ws_nrm, c2_u * h_aniso);
        float3 c3_u = c3_s * rsqrt(dot(c3_s, c3_s));
        float  nz_ov = sqrt(max(1e-4f, mad(-bc_nrm_ov.y, bc_nrm_ov.y, mad(-bc_nrm_ov.x, bc_nrm_ov.x, 1.0f))));
        ws_nrm = (h_aniso * bc_nrm_ov.y) * c3_u + nz_ov * ws_nrm + (h_aniso * bc_nrm_ov.x) * c2_u;
    }

    // SpecAA + Wetness / Puddle + Finalize GBuffer
    RawView v_a_1760 = make_raw(ud[2].x + 1760u);
    float4 a1760_304  = raw_load4(v_a_1760, 304u);
    float2 a1760_320  = raw_load2(v_a_1760, 320u);
    uint   a1760_1520 = asuint(raw_load1(v_a_1760, 1520u));
    float  a1760_1568 = raw_load1(v_a_1760, 1568u);
    float2 a1760_1728 = raw_load2(v_a_1760, 1728u);
    uint   a1760_1804 = asuint(raw_load1(v_a_1760, 1804u));

    RawView v_b_256 = make_raw(ud[2].y + 256u);
    float2 b256_68 = raw_load2(v_b_256, 68u);

    float depth_w = saturate((input.pos.w - a1760_304.z) * abs(1.0f / (a1760_304.w - a1760_304.z)));
    float depth_s = (a1760_320.x > 0.0f) ? (1.0f / (1.0f - sqrt(abs(a1760_320.x)))) : (1.0f - sqrt(abs(a1760_320.x)));
    float depth_d = (a1760_320.y - depth_w) * depth_s;
    float depth_atten;
    if (a1760_320.y > depth_w)
    {
        depth_atten = saturate((a1760_320.y * depth_w) / (depth_d + depth_w));
    }
    else
    {
        depth_atten = saturate(mad((1.0f - a1760_320.y) * (depth_w - 1.0f), 1.0f / ((1.000001f - depth_w) - depth_d), 1.0f));
    }

    float wet_ao = (bc_pbr_z - 0.49411765f) * 0.4f;
    float wet_rough_gain = wet_ao * mad(a1760_304.y - a1760_304.x, depth_atten, a1760_304.x);

    float3 vn_unit = n_vert * inv_n_vert;
    float nv_abs = max(0.17364f, -dot(ws_nrm, vn_unit)); // Wait check signs!
    // Lines 736-768 of a6_s5.txt: -t_z.x*vn_unit.x - t_z.y*vn_unit.y - t_z.z*vn_unit.z! Yes, -dot(t_z, vn_unit)!
    float fresnel_den = a1760_304.y * (2.8795209f * max(0.17364f, -dot(t_z, vn_unit)));
    float sss_raw = wet_rough_gain / fresnel_den;
    float sss_val = asfloat((asuint(sss_raw) & 0x80000000u) | (asuint(sqrt(abs(sss_raw))) & 0x7fffffffu));

    float frame_jit = (float)((a1760_1520 + 19u) & 63u);
    float dither = mad(frac_lt1(52.982918f * frac_lt1(mad(0.067110561f, mad(5.5882378f, frame_jit, input.pos.x), 0.0058371499f * mad(5.5882378f, frame_jit, input.pos.y)))),
                       0.0078431377f, -0.0039215689f);

    bool quad_wet = quad_sum(wet_mask) > 0.0f;

    // Octahedral normal + quad derivatives for SpecAA
    float3 n_q0 = float3(QuadReadLaneAt(ws_nrm.x, 0u), QuadReadLaneAt(ws_nrm.y, 0u), QuadReadLaneAt(ws_nrm.z, 0u));
    float3 n_q1 = float3(QuadReadLaneAt(ws_nrm.x, 1u), QuadReadLaneAt(ws_nrm.y, 1u), QuadReadLaneAt(ws_nrm.z, 1u));
    float3 n_q2 = float3(QuadReadLaneAt(ws_nrm.x, 2u), QuadReadLaneAt(ws_nrm.y, 2u), QuadReadLaneAt(ws_nrm.z, 2u));
    float3 dn_x = n_q1 - n_q0;
    float3 dn_y = n_q2 - n_q0;
    float n_var = dot(dn_x, dn_x) + dot(dn_y, dn_y);
    float spec_aa = sqrt(min(0.18f, 0.15915494f * n_var * (a1760_1568 + 1.0f)));

    float inv_l1 = 1.0f / (abs(ws_nrm.x) + abs(ws_nrm.y) + abs(ws_nrm.z));
    float oct_wrap = saturate(-ws_nrm.z * inv_l1);
    float oct_x = mad(ws_nrm.x, inv_l1, (ws_nrm.x * inv_l1 >= 0.0f) ? oct_wrap : -oct_wrap);
    float oct_y = mad(ws_nrm.y, inv_l1, (ws_nrm.y * inv_l1 >= 0.0f) ? oct_wrap : -oct_wrap);
    uint oct_xi = (uint)mad(2047.5f, oct_x, 2047.5f);
    uint oct_yi = (uint)mad(2047.5f, oct_y, 2047.5f);
    uint oct_pk = (oct_yi << 12u) | oct_xi;

    float fog_w = saturate((input.pos.w - a1760_304.z) * 0.04f + 0.04f); // Wait: %5235 used %383=%382.y!
    // Check line 6253: mad(%382.y, 0.04, 0.04)! Yes:
    fog_w = saturate(mad(c0_0.y, 0.04f, 0.04f));
    float f0_f = saturate(abs(1.0f / (a1760_1728.y - a1760_1728.x)) * (max(bc_rgb.x, max(bc_rgb.y, bc_rgb.z)) - a1760_1728.x));
    float3 spec_c = sqrt(1.0f - sqrt(mad(bc_met, -mad(-f0_f, fog_w, bc_rgb), mad(-f0_f, fog_w, 1.0f))));

    float t0_w;
    if ((a1760_1804 & 2097152u) == 0u)
    {
        t0_w = quad_wet ? 0.019607844f : 0.0f;
    }
    else
    {
        uint b_low = (uint)(255.0f * (quad_wet ? 0.019607844f : 0.0f));
        uint b_hi  = ((a448_24 & 131072u) != 0u) ? ((a2720_48 << 4u) & 128u) : 0u;
        t0_w = unorm8((b_low & 127u) | b_hi);
    }

    float dielec = saturate(1.0f - bc_met);
    float inv_tc19w = 1.0f / input.tc19.w;

    PSOutput output;
    output.t0 = float4(dielec * bc_rgb, t0_w);
    output.t1 = float4(saturate(1.0f - (spec_aa + bc_rough)), unorm8(oct_xi), unorm8(oct_pk >> 8u), unorm8(oct_pk >> 16u));
    output.t2 = float4(spec_c, quad_wet ? wet_mask : 0.5f);
    output.t3 = float4(saturate(saturate(mad(sss_val, 0.5f, 0.5f)) + dither), saturate(dither), unorm8(b32_20), unorm8(b32_20 >> 8u));
    output.t4 = float2((input.tc19.x * inv_tc19w - input.pos.x) + b256_68.x * 0.5f,
                       (input.tc19.y * inv_tc19w - input.pos.y) + b256_68.y * 0.5f);
    return output;
}
