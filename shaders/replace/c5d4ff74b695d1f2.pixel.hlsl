// Native SM 6.6 pixel shader replacement for c5d4ff74b695d1f2
// Preserves exact ISG1/OSG1 signatures, interpolation modes, SV_Barycentrics,
// QuadReadLaneAt/QuadReadAcross derivative & quad liveness semantics, and bindings.
// Eliminates Wave64 waterfall loops, synthetic 128-iteration loop guards & fake
// discard, legacy_mul/signed-zero selects, IEEE rcp checks, and redundant
// t252/t253/buffer lookups; coalesces raw buffer loads into Load2/Load3/Load4.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const float3 LUMA_W         = float3(0.212500006f, 0.715399981f, 0.0720999986f);

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

SamplerState           s0 : register(s0, space0);
SamplerComparisonState s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerState           s3 : register(s3, space0);
SamplerState           s4 : register(s4, space0);
SamplerState           s5 : register(s5, space0);

struct PSInput {
    noperspective   float4 pos   : SV_Position;
    linear          float4 col0  : COLOR0;
    linear          float4 tc1   : TEXCOORD1;
    linear          float4 tc4   : TEXCOORD4;
    linear          float3 tc7   : TEXCOORD7;
    linear          float3 tc21  : TEXCOORD21;
    linear          float3 tc14  : TEXCOORD14;
    linear          float4 tc9   : TEXCOORD9;
    linear          float2 tc17  : TEXCOORD17;
    linear          float2 tc0   : TEXCOORD0;
    linear          float4 tc3   : TEXCOORD3;
    nointerpolation uint2  col2  : COLOR2;
    linear          float3 tc23  : TEXCOORD23;
    linear          float3 bary  : SV_Barycentrics;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
};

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

uint  raw_load1(RawView v, uint off) { return v.buf.Load (min(v.base + off, MAX_BYTE)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(min(v.base + off, MAX_BYTE)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

Texture1D<float4>      heap_tex1d(uint slot)      { Texture1D<float4>      r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)]; return r; }
Texture2D<float4>      heap_tex2d(uint slot)      { Texture2D<float4>      r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)]; return r; }
Texture2DArray<float4> heap_tex2da(uint slot)     { Texture2DArray<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)]; return r; }
Texture3D<float4>      heap_tex3d(uint slot)      { Texture3D<float4>      r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)]; return r; }
Buffer<float4>         heap_buf(uint slot)        { Buffer<float4>         r = ResourceDescriptorHeap[min(slot, NULL_SLOT)];        return r; }

Texture2D<float4>      heap_tex2d_nu(uint slot)   { Texture2D<float4>      r = ResourceDescriptorHeap[NonUniformResourceIndex(min(slot, VIEW_TITLE_LIMIT))]; return r; }
Texture2DArray<float4> heap_tex2da_nu(uint slot)  { Texture2DArray<float4> r = ResourceDescriptorHeap[NonUniformResourceIndex(min(slot, VIEW_TITLE_LIMIT))]; return r; }
TextureCube<float4>    heap_texcube_nu(uint slot) { TextureCube<float4>    r = ResourceDescriptorHeap[NonUniformResourceIndex(min(slot, VIEW_TITLE_LIMIT))]; return r; }

bool quad_any(bool cond) {
    uint bits = cond ? 1u : 0u;
    bits |= QuadReadAcrossX(bits);
    bits |= QuadReadAcrossY(bits);
    return bits != 0u;
}

bool quad_all(bool cond) {
    uint bits = cond ? 1u : 0u;
    bits &= QuadReadAcrossX(bits);
    bits &= QuadReadAcrossY(bits);
    return bits != 0u;
}

float4 quad_sum(float4 v) {
    v += QuadReadAcrossX(v);
    return v + QuadReadAcrossY(v);
}

float2 oct_encode(float3 d) {
    float2 axy = abs(d.xy);
    float m = max(axy.x, axy.y);
    float n = min(axy.x, axy.y);
    float ratio = n / (m + 5.4210109e-20f);
    float p = mad(ratio, -0.0251390971f, 0.0419038832f);
    p = mad(p, ratio, 0.08817707f);
    p = mad(p, ratio, -0.247333735f);
    p = mad(p, ratio, 0.00615720171f);
    p = mad(p, ratio, 0.636226535f);
    float theta = (axy.y < axy.x) ? mad(-p, ratio, 0.999995947f) : mad(p, ratio, 4.0675855e-06f);
    float r = sqrt(1.0f - abs(d.z));
    float2 q;
    q.x = (d.z < 0.0f) ? mad(-theta, r, 1.0f) : mad(r, -theta, r);
    q.y = (d.z < 0.0f) ? (1.0f - mad(r, -theta, r)) : (theta * r);
    float2 sgn_d = float2(d.y < 0.0f ? -1.0f : 1.0f, d.x < 0.0f ? -1.0f : 1.0f);
    return (q * sgn_d) * 0.5f + 0.5f;
}

float2 transform_decal_uv(uint4 d0, float2 tex0, float2 tex17, float4 tc9) {
    uint uv_mode = d0.x & 255u;
    float2 uv = (uv_mode > 3u) ? tex17 :
                (uv_mode > 2u) ? tc9.zw :
                (uv_mode == 1u) ? tex0 : tc9.xy;
    float2 off = float2(f16tof32(d0.y), f16tof32(d0.y >> 16u));
    float2 c0  = float2(f16tof32(d0.z), f16tof32(d0.z >> 16u));
    float2 c1  = float2(f16tof32(d0.w), f16tof32(d0.w >> 16u));
    return float2(mad(uv.x, c0.x, mad(uv.y, c0.y, off.x)),
                  mad(uv.x, c1.x, mad(uv.y, c1.y, off.y)));
}

void apply_decal_layer(
    RawView rv_x1376,
    uint id,
    bool col2_bit1,
    float2 tex0,
    float2 tex17,
    float4 tc9,
    SamplerState smp_71,
    SamplerState smp_65,
    inout float4 albedo,
    inout float2 norm_xy,
    inout float layer_blend
) {
    if (id == 0u) return;
    uint rec_off = id * 64u;
    uint4 d0 = raw_load4(rv_x1376, rec_off + 0u);
    uint2 d36 = raw_load2(rv_x1376, rec_off + 36u);
    float2 uv = transform_decal_uv(d0, tex0, tex17, tc9);

    uint tex36 = d36.x;
    bool has_tex = (tex36 != 0u);
    if (has_tex) {
        float4 c = heap_tex2d_nu(tex36).Sample(smp_71, uv);
        float4 d48 = asfloat(raw_load4(rv_x1376, rec_off + 48u));
        float3 col = c.xyz;
        float ca = c.w;
        if (d48.x != 0.0f) {
            uint3 m = raw_load3(rv_x1376, rec_off + 20u);
            float4 m0 = float4(m.x & 255u, (m.x >> 8u) & 255u, (m.x >> 16u) & 255u, m.x >> 24u);
            float4 m1 = float4(m.y & 255u, (m.y >> 8u) & 255u, (m.y >> 16u) & 255u, m.y >> 24u);
            float4 m2 = float4(m.z & 255u, (m.z >> 8u) & 255u, (m.z >> 16u) & 255u, m.z >> 24u);
            m0.w *= 0.00392156886f;
            m1.w *= 0.00392156886f;
            m2.w *= 0.00392156886f;
            float3 rgb_255 = (m0.xyz * (col.x * m0.w)) + (m1.xyz * (col.y * m1.w)) + (m2.xyz * (col.z * m2.w));
            col = saturate(rgb_255 * 0.00392156886f);
            ca  = saturate(mad(c.x, m0.w, mad(c.y, m1.w, c.z * m2.w)));
        }
        float b_weight = d48.y;
        if (col2_bit1) {
            uint cw = asuint(d48.w);
            float cw_a = float(cw >> 24u) * 0.00392156886f;
            float3 cw_rgb = float3(cw & 255u, (cw >> 8u) & 255u, (cw >> 16u) & 255u) * 0.00392156886f;
            col = lerp(col, cw_rgb, cw_a);
            b_weight = d48.z;
        }
        float a = ca * b_weight;
        albedo.rgb = lerp(albedo.rgb, col, a);
        albedo.a   = mad(-a, albedo.a, a + albedo.a);
        layer_blend = a;
    }

    uint tex40 = d36.y;
    if (tex40 != 0u) {
        float4 dn = heap_tex2d_nu(tex40).Sample(smp_65, uv);
        float blend_n = has_tex ? layer_blend : dn.w;
        norm_xy = lerp(norm_xy, dn.xy, blend_n);
    }
}

PSOutput main(PSInput input) {
    PSOutput output = (PSOutput)0;

    uint2 px = uint2(uint(input.pos.x), uint(input.pos.y));
    uint quad_lane = ((px.y & 1u) << 1u) | (px.x & 1u);

    uint tbl_A   = ud[2].x;
    uint tbl_B   = ud[2].y;
    uint tbl_C   = ud[2].z;
    uint mat_off = ud[3].z;

    RawView rv_y0 = resolve_raw(tbl_B);
    float4 thresh4 = asfloat(raw_load4(rv_y0, 16u));
    float thresh = (quad_lane == 3u) ? thresh4.w :
                   (quad_lane == 2u) ? thresh4.z :
                   (quad_lane == 1u) ? thresh4.y : thresh4.x;
    bool alive = !(thresh < 1.0f);
    if (!quad_any(alive && !IsHelperLane())) {
        if (!alive) discard;
        return output;
    }

    SamplerState smp_64 = SamplerDescriptorHeap[64];
    SamplerState smp_65 = SamplerDescriptorHeap[65];
    SamplerState smp_66 = SamplerDescriptorHeap[66];
    SamplerState smp_67 = SamplerDescriptorHeap[67];
    SamplerState smp_71 = SamplerDescriptorHeap[71];
    SamplerState smp_75 = SamplerDescriptorHeap[75];
    SamplerState smp_82 = SamplerDescriptorHeap[82];

    uint flag_108 = raw_load1(rv_y0, 108u);
    RawView rv_y96 = resolve_raw(tbl_B + 96u);
    uint2 y96_16 = raw_load2(rv_y96, 16u);

    RawView rv_x2688 = resolve_raw(tbl_A + 2688u);
    uint4 m0 = raw_load4(rv_x2688, mat_off + 0u);
    uint4 m1 = raw_load4(rv_x2688, mat_off + 16u);
    uint2 m2 = raw_load2(rv_x2688, mat_off + 32u);
    uint2 m3 = raw_load2(rv_x2688, mat_off + 48u);
    uint2 m4 = raw_load2(rv_x2688, mat_off + 64u);

    RawView rv_z0 = resolve_cbv(tbl_C);
    float4 z144 = asfloat(raw_load4(rv_z0, 144u));

    RawView rv_x2848 = resolve_raw(tbl_A + 2848u);
    uint mat48 = y96_16.y * 48u;
    uint w36 = raw_load1(rv_x2848, mat48 + 36u);
    uint layer_idx = w36 >> 16u;

    float3 tc1_v = input.tc1.xyz;
    float4 tc4_v = input.tc4;
    float3 cr = cross(tc4_v.xyz, tc1_v) * tc4_v.w;
    bool z144_zero = (z144.x == 0.0f);
    float4 tc9_v = z144_zero ? float4(0.0f, 0.0f, 0.0f, 0.0f) : input.tc9;

    if (flag_108 != 0u) {
        float depth_cmp = 20.0f + input.pos.z;
        Texture2D<float4> tex_x5536 = heap_tex2d(table_word(tbl_A + 5536u));
        float d5536 = tex_x5536.Load(int3(px, 0)).x;
        if (depth_cmp >= d5536 && d5536 != 0.0f) {
            alive = false;
        }
        if (!quad_any(alive && !IsHelperLane())) {
            if (!alive) discard;
            return output;
        }
    }

    bool col2_bit0 = (input.col2.x & 1u) != 0u;
    bool col2_bit1 = ((input.col2.x >> 1u) & 1u) != 0u;

    RawView rv_x1696 = resolve_raw(tbl_A + 1696u);
    RawView rv_y192  = resolve_raw(tbl_B + 192u);
    uint f1324 = raw_load1(rv_x1696, 1324u);
    uint4 v68  = raw_load4(rv_y192, 68u);
    float2 v8  = asfloat(raw_load2(rv_y192, 8u));

    if (f1324 != 0x3f800000u) {
        uint stride_px = uint(asfloat(v68.x));
        uint bit_idx = stride_px * px.y + px.x;
        RawView rv_x2752 = resolve_raw(tbl_A + 2752u);
        uint mask_word = raw_load1(rv_x2752, (bit_idx >> 5u) * 4u);
        if ((mask_word & (1u << (bit_idx & 31u))) != 0u) {
            Texture2D<float4> tex_x3328 = heap_tex2d(table_word(tbl_A + 3328u));
            float d3328 = tex_x3328.Load(int3(px, 0)).x;
            float lin_z = v8.x / ((v8.y + 1.0f) - d3328);
            if (y96_16.x == 0u || (input.pos.w > lin_z)) {
                alive = false;
            }
        }
    }

    float3 nT = normalize(tc4_v.xyz);
    float3 nN = normalize(tc1_v);
    float3 nB = normalize(cr);

    float4 tex_n = heap_tex2d(m2.y).Sample(smp_67, input.tc0);
    float4 tex_m = heap_tex2d(m1.x).Sample(smp_67, input.tc0);
    if (col2_bit0) {
        tex_n = heap_tex2d(m0.z).Sample(smp_67, input.tc0);
        tex_m = heap_tex2d(m0.w).Sample(smp_67, input.tc0);
    }
    float4 tex_a = heap_tex2d(m0.y).Sample(smp_82, input.tc0);
    if (col2_bit0) {
        tex_a = heap_tex2d(m1.y).Sample(smp_82, input.tc0);
    }

    float4 z16  = asfloat(raw_load4(rv_z0, 16u));
    float4 z112 = asfloat(raw_load4(rv_z0, 112u));
    float4 z160 = asfloat(raw_load4(rv_z0, 160u));
    float4 z176 = asfloat(raw_load4(rv_z0, 176u));

    float tc0_w_mod = saturate((1.0f - z176.x) - tex_m.w);
    uint col2_y_hi = (input.col2.y >> 8u) & 255u;
    bool has_tint_h = (input.tc7.z > 0.0f);

    RawView rv_x1536 = resolve_raw(tbl_A + 1536u);
    float m_y = tex_n.y;
    float dielec_mod = z16.z;
    if (z16.w != 0.0f) {
        float2 x988 = asfloat(raw_load2(rv_x1536, 988u));
        float t0 = saturate((m_y - x988.x) / (-x988.x));
        float t1 = saturate((m_y - x988.x) / x988.y);
        float s0_k = t0 * t0 * (3.0f - 2.0f * t0);
        float s1_k = t1 * t1 * (3.0f - 2.0f * t1);
        float k = 1.0f - max(s0_k, s1_k);
        dielec_mod = mad(k, z16.w * (1.0f - z16.z), z16.z);
    }

    RawView rv_y320 = resolve_cbv(tbl_B + 320u);
    uint4 y320 = raw_load4(rv_y320, 0u);
    RawView rv_x2464 = resolve_raw(tbl_A + 2464u);
    uint w_off = layer_idx * 1580u;

    float4 decal_albedo = tex_a;
    float2 decal_nxy = tex_n.xy;
    float decal_blend = 0.0f;

    RawView rv_y128  = resolve_raw(tbl_B + 128u);
    RawView rv_x1376 = resolve_raw(tbl_A + 1376u);
    if ((y320.x & 4096u) == 0u) {
        uint w920 = raw_load1(rv_x2464, w_off + 920u);
        if (w920 != 0u) {
            uint3 decal_ids = raw_load3(rv_y128, col2_y_hi * 16u);
            uint id0 = decal_ids.x & 65535u;
            uint id1 = decal_ids.z & 65535u;
            if (id0 != 0u) {
                apply_decal_layer(rv_x1376, id0, col2_bit1, input.tc0, input.tc17, tc9_v, smp_71, smp_65, decal_albedo, decal_nxy, decal_blend);
                if (id1 != 0u) {
                    apply_decal_layer(rv_x1376, id1, col2_bit1, input.tc0, input.tc17, tc9_v, smp_71, smp_65, decal_albedo, decal_nxy, decal_blend);
                }
            }
        }
    }

    float4 z368 = asfloat(raw_load4(rv_z0, 368u));
    float4 z384 = asfloat(raw_load4(rv_z0, 384u));
    float2 detail_nxy = float2(0.0f, 0.0f);
    if (!(z368.z == 24.0f && z368.w == 24.0f)) {
        float2 det_uv = (input.tc0 * input.tc1.w) * z368.zw;
        float slice_det = round(trunc((z384.y >= 0.0f) ? z384.y : (16.0f * tex_m.y)));
        float4 det_s = heap_tex2da(m1.w).Sample(smp_75, float3(det_uv, slice_det));
        float det_w = z368.y * ((z384.x < 0.0f) ? tex_m.x : z384.x);
        detail_nxy = (det_s.xy * 2.0f - 1.0f) * det_w;
    }

    float4 base_n_s = heap_tex2d(m3.x).Sample(smp_75, input.tc0);
    if (col2_bit0) {
        base_n_s = heap_tex2d(m0.x).Sample(smp_75, input.tc0);
    }
    float2 n_comb = base_n_s.xy * 2.0f - 1.0f;
    float2 blend_uv = (dot(n_comb, -detail_nxy) + 2.0f) * 0.5f * n_comb + detail_nxy;

    float4 z224 = asfloat(raw_load4(rv_z0, 224u));
    float4 z240 = asfloat(raw_load4(rv_z0, 240u));
    float4 z256 = asfloat(raw_load4(rv_z0, 256u));
    float4 z272 = asfloat(raw_load4(rv_z0, 272u));
    float4 z288 = asfloat(raw_load4(rv_z0, 288u));

    float2 enc_n = saturate(blend_uv * 0.5f + 0.498039216f) * 2.0f - 1.0f;
    float nz_sq = max(9.9999998e-05f, 1.0f - dot(enc_n, enc_n));
    float2 scaled_n = (z112.x != 1.0f) ? (enc_n * z112.x) : enc_n;
    float3 world_n = normalize(nT * scaled_n.y + nN * sqrt(nz_sq) + nB * scaled_n.x);

    float cavity_w = z288.x;
    if (z272.w != 0.0f) {
        cavity_w = asfloat(raw_load1(rv_x2464, w_off + 36u));
    }

    uint mode124 = raw_load1(rv_y0, 124u);
    if (mode124 != 0u) {
        Texture2D<float4> tex_x5728 = heap_tex2d(table_word(tbl_A + 5728u));
        uint bit_chk = 0u;
        if ((raw_load1(rv_x1696, 1804u) & 8388608u) != 0u) {
            uint2 x900 = raw_load2(rv_x1696, 900u);
            uint2 c900 = min(uint2(px.x, px.y >> 4u), x900 - 1u);
            uint mword = asuint(tex_x5728.Load(int3(c900, 0)).x);
            bit_chk = ((mword & (1u << (px.y & 15u))) != 0u) ? 1u : 0u;
        }
        int ok1961 = 0;
        if (mode124 == 2u) {
            ok1961 = (bit_chk != 0u) ? -1 : 0;
        } else if ((mode124 == 3u && bit_chk != 0u)) {
            ok1961 = -1;
        } else if ((mode124 == 3u && bit_chk == 0u) || (mode124 == 1u && bit_chk != 0u)) {
            Texture2D<float4> tex_x5760 = heap_tex2d(table_word(tbl_A + 5760u));
            float d5760 = tex_x5760.Load(int3(px, 0)).x;
            ok1961 = (d5760 != 0.0f && input.pos.z <= d5760) ? -1 : 0;
        }
        if (ok1961 != -1) alive = false;
        if (!quad_any(alive && !IsHelperLane())) {
            if (!alive) discard;
            return output;
        }
    }

    RawView rv_y288  = resolve_cbv(tbl_B + 288u);
    RawView rv_x8096 = resolve_cbv(tbl_A + 8096u);
    float4 c8096_1840 = asfloat(raw_load4(rv_x8096, 1840u));
    float4 c8096_1856 = asfloat(raw_load4(rv_x8096, 1856u));
    float4 c288_192   = asfloat(raw_load4(rv_y288, 192u));

    float thickness_2171 = 0.0f;
    if (mode124 != 3u) {
        float4 c8096_2352 = asfloat(raw_load4(rv_x8096, 2352u));
        float3 v40 = asfloat(raw_load3(rv_y192, 40u));
        float2 v76 = asfloat(v68.zw);
        float2 ndc_xy = float2(mad(input.pos.x * 2.0f, v76.x, -1.0f),
                               mad(-input.pos.y * 2.0f, v76.y, 1.0f));
        float plane_z = dot(float3(ndc_xy, 1.0f), v40);
        float dz_pos = input.tc3.z - c288_192.z;
        float bg_z = (c8096_2352.x != -1.0f) ? c8096_2352.x : c8096_1856.w;
        if (bg_z - dz_pos > 0.0f) {
            if (mode124 == 2u) {
                thickness_2171 = max(0.0f, c8096_2352.x - dz_pos);
            } else {
                float d7392 = heap_tex2d(table_word(tbl_A + 7392u)).Load(int3(px, 0)).x;
                float d4480 = heap_tex2d(table_word(tbl_A + 4480u)).Load(int3(px, 0)).x;
                float z_est = -1000.0f;
                if (d7392 > 0.0f || d4480 > 0.0f) {
                    if (d4480 > d7392) {
                        z_est = asfloat(raw_load1(rv_x1696, 880u));
                    } else {
                        z_est = (v8.x / ((v8.y + 1.0f) - d7392)) * plane_z - c288_192.z;
                    }
                }
                float z_sel = (z_est != -1000.0f) ? z_est : bg_z;
                thickness_2171 = max(0.0f, z_sel - dz_pos);
            }
        }
    }

    uint packed_tint_2284 = 0u;
    if (has_tint_h) {
        float2 inv_vp = 1.0f / asfloat(v68.xy);
        float4 tint_s = heap_tex2d(table_word(tbl_A + 5312u)).SampleLevel(smp_67, input.pos.xy * inv_vp, 0.0f);
        float r_cut = f16tof32(raw_load1(rv_x1536, 516u)) - 2.0f;
        float r_sq = dot(input.tc3.xyz, input.tc3.xyz);
        float r_max_sq = (r_cut + 2.0f) * (r_cut + 2.0f);
        float fade = saturate(1.0f - (r_sq - r_cut * r_cut) / (r_max_sq - r_cut * r_cut));
        uint4 b_rgba = uint4(uint(255.0f * tint_s.x), uint(255.0f * tint_s.y), uint(255.0f * tint_s.z), uint((255.0f * tint_s.w) * fade));
        packed_tint_2284 = b_rgba.x | (b_rgba.y << 8u) | (b_rgba.z << 16u) | (b_rgba.w << 24u);
    }

    uint tex_x6688_y = asuint(heap_tex2d(table_word(tbl_A + 6688u)).Load(int3(px, 0)).y);
    int v2329 = 0;
    if (tex_x6688_y != 0u) {
        float lin_w = v8.x / ((v8.y + 1.0f) - asfloat(tex_x6688_y));
        v2329 = (abs(input.pos.w - lin_w) <= 0.01f * input.pos.w) ? -1 : 0;
    }

    // Weather / wetness / puddle pass
    float wet_956 = asfloat(raw_load1(rv_x2464, w_off + 956u));
    float wet_484 = asfloat(raw_load1(rv_x2464, w_off + 484u));
    float2 wet_uv_scale = wet_956 * wet_484;
    float4 wet_Sample = heap_tex2d(m4.y).Sample(smp_67, tc9_v.xy * wet_uv_scale);
    float3 wet_rgb_w = asfloat(raw_load3(rv_x2464, w_off + 8u));
    float rough_2382 = saturate(mad(z144.y, dot(wet_Sample.xyz, wet_rgb_w), decal_nxy.y));
    float alpha_op = saturate(tex_a.w);

    if (z144.x > 0.0f) {
        float2 w392 = asfloat(raw_load2(rv_x2464, w_off + 392u));
        float w404  = asfloat(raw_load1(rv_x2464, w_off + 404u));
        float w_layer = (w392.x > 0.0f) ? w392.x : w404;
        if (w_layer > 0.0f) {
            uint w_id = (raw_load1(rv_y128, col2_y_hi * 16u + 4u)) & 65535u;
            uint w_d0 = raw_load1(rv_x1376, w_id * 64u);
            float4 ws_0 = heap_tex2d(m4.x).Sample(smp_67, tc9_v.xy * wet_uv_scale);
            uint umode = w_d0 & 255u;
            float2 w_uv = (umode > 3u) ? input.tc17 :
                          (umode > 2u) ? tc9_v.zw :
                          (umode == 1u) ? input.tc0 : tc9_v.xy;
            float3 ws_1 = float3(0.0f, 0.0f, 0.0f);
            if ((y320.x & 65536u) == 0u) {
                float w488 = asfloat(raw_load1(rv_x2464, w_off + 488u));
                ws_1 = heap_tex2d(m3.y).Sample(smp_67, tc9_v.zw * (wet_956 * w488)).xyz;
            }
            float  w352 = asfloat(raw_load1(rv_x2464, w_off + 352u));
            float2 w396 = asfloat(raw_load2(rv_x2464, w_off + 396u));
            float4 w512 = asfloat(raw_load4(rv_x2464, w_off + 512u));
            float2 w528 = asfloat(raw_load2(rv_x2464, w_off + 528u));
            float  w776 = asfloat(raw_load1(rv_x2464, w_off + 776u));
            float4 w828 = asfloat(raw_load4(rv_x2464, w_off + 828u));
            float2 w844 = asfloat(raw_load2(rv_x2464, w_off + 844u));

            float h_in = w776 * input.tc7.x;
            float s0 = saturate((h_in - w528.x) / (w528.y - w528.x));
            float s1 = saturate((h_in - w512.z) / (w512.w - w512.z));
            float s2 = saturate((h_in - w512.x) / (w512.y - w512.x));
            float sm0 = s0 * s0 * (3.0f - 2.0f * s0);
            float sm1 = s1 * s1 * (3.0f - 2.0f * s1);
            float sm2 = s2 * s2 * (3.0f - 2.0f * s2);

            float k0 = w_layer * w828.x * pow(sm0, w828.y) * ws_0.x;
            float k1 = w396.x * w828.z * pow(sm1, w828.w) * ws_0.y;
            float k2 = w396.y * w844.x * pow(sm2, w844.y) * ws_0.z;
            float k3 = ((h_in < 0.05f) ? 0.0f : 1.0f) * ws_0.x * w352;
            float km_a = max(k0, k3);
            float km_b = max(k1, k2);

            float3 w_bump = float3(0.0f, 0.0f, 0.0f);
            if ((y320.x & 65536u) == 0u) {
                float h7y = input.tc7.y;
                w_bump.x = (ws_1.x - 0.5f) * saturate((0.5f - h7y) * 2.0f);
                w_bump.y = (ws_1.y - 0.5f) * saturate((h7y - 0.75f) * 4.0f);
                w_bump.z = (ws_1.z - 0.5f) * saturate((h7y - 0.5f) * 2.0f);
            }

            float p_att = 1.0f;
            float2 p_grad = float2(0.0f, 0.0f);
            if (packed_tint_2284 != 0u) {
                float pt_r = float((packed_tint_2284 >> 16u) & 255u) * 0.00392156886f;
                float pt_g = float((packed_tint_2284 >> 8u) & 255u) * 0.00392156886f;
                float pt_b = float(packed_tint_2284 & 255u) * 0.00392156886f;
                bool active_tint = (max(pt_r, pt_g) > 0.0f) && (v2329 == -1);
                float t_a = active_tint ? (pt_r - 0.067f) : 0.0f;
                float t_c = (pt_g <= 0.0f && active_tint) ? t_a : (active_tint ? -0.067f : t_a);
                float pt_x = active_tint ? saturate(t_c) : t_c;
                float pt_z = active_tint ? pt_b : 0.0f;
                uint rcnt = asuint(heap_tex2d(table_word(tbl_A + 6528u)).Load(int3(px, 0)).x);
                float r_cut8 = f16tof32(raw_load1(rv_x1536, 516u) >> 16u) - 8.0f;
                float r_sq = dot(input.tc3.xyz, input.tc3.xyz);
                float fade8 = saturate(1.0f - (r_sq - r_cut8 * r_cut8) / ((r_cut8 + 8.0f) * (r_cut8 + 8.0f) - r_cut8 * r_cut8));
                float f_rcnt = float(rcnt);
                float d_hi = saturate(1.0f - f_rcnt * 0.05f);
                float d_lo = saturate(f_rcnt * 0.05f);
                float2 w448 = asfloat(raw_load2(rv_x2464, w_off + 448u));
                p_grad = w448 * float2(fade8 * pt_z * d_hi, fade8 * pt_x * d_lo);
                p_att = mad(max(0.01f, d_hi) - 1.0f, fade8, 1.0f);
            }

            float w552 = asfloat(raw_load1(rv_x2464, w_off + 552u));
            float w444 = asfloat(raw_load1(rv_x2464, w_off + 444u));
            float3 w428 = asfloat(raw_load3(rv_x2464, w_off + 428u));
            float k_h = w444 * saturate(((1.0f - decal_albedo.z) * 0.5f - w552) / (1.0f - w552));
            float base_w = saturate(mad(max(max(km_a, k_h), km_b) + dot(w428, w_bump), p_att, max(p_grad.x, p_grad.y)));

            uint w_tex = 0u;
            if ((y320.x & 131072u) == 0u && w_id != 0u) {
                uint r36 = raw_load1(rv_x1376, w_id * 64u + 36u);
                if (r36 != 0u) {
                    uint3 rm = raw_load3(rv_x1376, w_id * 64u + 4u);
                    float2 muv;
                    muv.x = mad(w_uv.x, f16tof32(rm.y), mad(w_uv.y, f16tof32(rm.y >> 16u), f16tof32(rm.x)));
                    muv.y = mad(w_uv.x, f16tof32(rm.z), mad(w_uv.y, f16tof32(rm.z >> 16u), f16tof32(rm.x >> 16u)));
                    float w_cov = heap_tex2d_nu(r36).Sample(smp_64, muv).x;
                    base_w = saturate(w_cov * 2.0f + (base_w - 1.0f));
                    w_tex = r36;
                } else {
                    w_bump.z = 0.0f;
                }
            }

            if (base_w > 0.0f) {
                float w792 = asfloat(raw_load1(rv_x2464, w_off + 792u));
                float puddle_p = w792 > base_w ? asfloat(raw_load1(rv_x2464, w_off + 796u)) :
                                 (w_tex == 0u && (y320.x & 131072u) != 0u && w_id != 0u ? tc9_v.w : asfloat(raw_load1(rv_x2464, w_off + 800u)));
                float puddle_w = w792 * pow(base_w / w792, puddle_p);
                float3 w380 = asfloat(raw_load3(rv_x2464, w_off + 380u));
                float w480 = asfloat(raw_load1(rv_x2464, w_off + 480u));
                float w_dn = saturate((puddle_w - w380.x) / (w380.y - w380.x)) * w380.z;
                float det_z = 0.5f;
                if (w_dn != 0.0f) {
                    uint3 x3596 = uint3(raw_load1(rv_x2464, w_off + 712u), raw_load2(rv_x2464, w_off + 592u));
                    float2 s_uv = tc9_v.xy * (wet_956 * w480);
                    float mip_bias = (z384.y >= 0.0f) ? z384.y : float(x3596.x);
                    float4 sn = heap_tex2da(m1.w).Sample(smp_75, float3(s_uv, round(trunc(mip_bias))));
                    float4 sm = heap_tex2da(m2.x).Sample(smp_75, float3(s_uv, float(x3596.x)));
                    float2 sn_sc = asfloat(x3596.yz);
                    float2 d2 = (sn.xy * 2.0f - 1.0f) * sn_sc.y;
                    float d2z = sqrt(max(9.9999998e-05f, 1.0f - dot(d2, d2)));
                    float3 wn_new = float3(
                        mad(mad(d2z, tc1_v.x, -world_n.x) + d2.x, w_dn, world_n.x),
                        mad(mad(d2z, tc1_v.y, -world_n.y),        w_dn, world_n.y),
                        mad(mad(d2z, tc1_v.z, -world_n.z) + d2.y, w_dn, world_n.z)
                    );
                    world_n = normalize(wn_new);
                    det_z = (sm.z - 0.5f) * (sn_sc.x * 2.0f);
                }
                float2 w692 = asfloat(raw_load2(rv_x2464, w_off + 692u));
                float p_smooth = mad(w692.y - w692.x, puddle_w, w692.x);
                if (p_smooth > 0.01f) {
                    float w784 = !col2_bit1 ? asfloat(raw_load1(rv_x2464, w_off + 788u)) : asfloat(raw_load1(rv_x2464, w_off + 784u));
                    float4 w748 = asfloat(raw_load4(rv_x2464, w_off + 748u));
                    float3 w240 = asfloat(raw_load3(rv_x2464, w_off + 240u));
                    float3 w764 = asfloat(raw_load3(rv_x2464, w_off + 764u));
                    float wet_s = saturate((w784 * puddle_w) / tc0_w_mod);
                    float wet_s2 = wet_s * wet_s;
                    float pt = saturate((input.tc7.x - (w748.y - w748.z)) / w748.z);
                    float por = 1.0f - w748.w * (w748.x * (pt * pt * (3.0f - 2.0f * pt)));
                    decal_albedo.rgb = lerp(decal_albedo.rgb, w240 * por, wet_s2);
                    if (w764.z > 0.0f) {
                        float pw2 = puddle_w * puddle_w;
                        tc0_w_mod = lerp(tc0_w_mod, w764.z, pw2 / (alpha_op * alpha_op + pw2));
                    }
                    float4 w324 = asfloat(raw_load4(rv_x2464, w_off + 324u));
                    float2 w676 = asfloat(raw_load2(rv_x2464, w_off + 676u));
                    float2 w660 = asfloat(raw_load2(rv_x2464, w_off + 660u));
                    float  w780 = asfloat(raw_load1(rv_x2464, w_off + 780u));
                    float a1 = saturate((puddle_w - w676.x) / (w676.y - w676.x));
                    float a2 = saturate((puddle_w - w660.x) / (w660.y - w660.x));
                    float s_a1 = a1 * a1 * (3.0f - 2.0f * a1);
                    float s_a2 = a2 * a2 * (3.0f - 2.0f * a2);
                    float target_mask = mad(w324.y - w324.x, det_z, w324.x);
                    float target_r = mad(w764.y - w764.x, det_z, w764.x);
                    rough_2382 = lerp(rough_2382, target_mask, s_a1) + max(0.0f, target_r - target_mask) * (w748.x * (pt * pt * (3.0f - 2.0f * pt)));
                    float target_nxy = mad(w324.w - w324.z, det_z, w324.z);
                    decal_nxy.x = lerp(decal_nxy.x, target_nxy, s_a2);
                    alpha_op = max(alpha_op, w780 * puddle_w);
                    cavity_w = min(cavity_w, (1.0f - puddle_w) * (1.0f - puddle_w));
                }
            }
        }
    }

    // Glow sphere blend
    float4 w272 = asfloat(raw_load4(rv_x2464, w_off + 272u));
    float3 albedo_lit = decal_albedo.rgb;
    float  metallic   = decal_nxy.x;
    float  cav        = cavity_w;
    float  wet_rough  = rough_2382;

    float glow_a = saturate(w272.w);
    if (glow_a > 0.0f) {
        float4 w288 = asfloat(raw_load4(rv_x2464, w_off + 288u));
        float dist_g = length(input.tc23 - w288.xyz);
        float g_f = saturate(mad(dist_g, 1.0f / (-1.5f * w288.w), 1.0f) * 3.33333325f) * glow_a;
        if (g_f > 0.0f) {
            float g_tex = heap_tex2d(table_word(tbl_A + 4800u)).SampleLevel(smp_66, tc9_v.xy, 0.0f).x;
            float lo_t = mad(-0.7f, g_f, 1.0f);
            float hi_t = mad(-0.3f, g_f, 1.0f);
            float w_mix = (g_f * (1.0f - alpha_op)) * saturate((g_tex - lo_t) / (hi_t - lo_t));
            albedo_lit = lerp(albedo_lit, w272.rgb, w_mix);
            alpha_op   = max(alpha_op, saturate(w_mix + w_mix));
        }
    }

    float3 V_neg = normalize(input.tc3.xyz);
    float3 V     = -V_neg;
    float  NdotV_raw = dot(world_n, V);
    float  NdotV     = max(9.9999998e-05f, abs(NdotV_raw));

    float2 b96_0 = asfloat(raw_load2(rv_y96, 0u));
    float  b96_8 = asfloat(raw_load1(rv_y96, 8u));
    float  alpha_cut = saturate(input.col0.y + b96_8);

    float  fres_rim = pow(saturate(1.0f - NdotV_raw), 10.0f);
    float  wet_atten = saturate(z144.y + 1.0f) * wet_rough - wet_rough;
    float  ao_op     = (z288.y < 0.0f) ? (alpha_op * input.col0.w) : alpha_op;
    float  spec_aa_rough = mad(fres_rim, wet_atten, wet_rough);
    if (z160.w > 0.0f) {
        float3 n_q0 = QuadReadLaneAt(world_n, 0u);
        float3 n_q1 = QuadReadLaneAt(world_n, 1u);
        float3 n_q2 = QuadReadLaneAt(world_n, 2u);
        float3 dn1 = n_q1 - n_q0;
        float3 dn2 = n_q2 - n_q0;
        float  n_var = dot(dn1, dn1) + dot(dn2, dn2);
        float  s1568 = asfloat(raw_load1(rv_x1696, 1568u));
        float  aa = sqrt(min(0.18f, (z160.w * 0.159154937f) * n_var * (s1568 + 1.0f)));
        spec_aa_rough = saturate(aa + spec_aa_rough);
    }

    float  dielec_f0   = saturate(mad(0.04f, dielec_mod, 0.04f));
    float  one_minus_m = saturate(1.0f - metallic);
    float3 spec_col    = lerp(dielec_f0.xxx, albedo_lit, metallic);
    float  spec_luma   = saturate(dot(spec_col, float3(16.5f, 16.5f, 16.5f)));

    float absorption_k = 1.0f;
    float coat_w       = 0.0f;
    float sss_k        = 0.0f;
    if (z256.y * tc0_w_mod > 0.0f) {
        float sss_m = saturate(z256.y * tc0_w_mod);
        float denom_s = max(9.9999998e-05f, 0.2f * sss_m);
        float sss_exp = exp2(mad(saturate(sss_m * 2.0f) * saturate(sss_m * 2.0f), 0.0913706869f, -0.0961796716f) / denom_s);
        sss_k = 0.25f * sss_exp * (sss_exp * sss_exp + 3.0f);
        coat_w = 0.9f * saturate((sss_m - 0.5f) * 2.0f);
        absorption_k = mad(-0.6f, saturate(sss_m * 2.0f), 1.0f);
    }

    float  r_lin   = max(0.001f, spec_aa_rough * spec_aa_rough);
    float  sheen_r = saturate((spec_aa_rough - 0.08f) * 1.0869565f);
    float3 env_f0  = spec_col;
    if (thickness_2171 > 0.0f) {
        float3 sq_f0 = sqrt(spec_col);
        float3 ir = saturate((2.32999992f * sq_f0 - 0.330000043f) / (-0.330000043f * sq_f0 + 2.32999992f));
        env_f0 = ir * ir;
    }

    float3 trans_diff_tint = (z224.xyz * input.tc14) * mad(albedo_lit - 1.0f, z224.w, 1.0f);
    float3 trans_col       = mad(z240.xyz * input.tc21, mad(-albedo_lit, z240.w, 1.0f), trans_diff_tint);
    float  raw_thick       = max(0.0f, mad(z256.w, tc0_w_mod, z256.x));
    float  base_thick      = (z288.y < 0.0f) ? raw_thick : mad(raw_thick - z288.y, input.col0.w, z288.y);
    float  nNdotV          = max(9.9999998e-05f, abs(dot(nN, V_neg)));
    float  scale_thick     = ((z272.y > 0.0f) ? (1.0f / nNdotV) : nNdotV) * base_thick;
    float  thick_fade      = max(0.0f, mad(abs(z272.y), min(z272.x, scale_thick) - base_thick, base_thick));
    float  one_m_trans     = saturate((ao_op - cav) / (1.0f - cav));
    float  spec_trans      = saturate(ao_op / z272.z);

    // Fog / aerial perspective + sun shadow
    float3 x576 = asfloat(raw_load3(rv_x1536, 576u));
    float  b_y0_0 = asfloat(raw_load1(rv_y0, 0u));

    RawView rv_y256 = resolve_cbv(tbl_B + 256u);
    float4 cb_sun0 = asfloat(raw_load4(rv_y256, 0u));
    float4 cb_sun1 = asfloat(raw_load4(rv_y256, 16u));
    float4 cb_sun2 = asfloat(raw_load4(rv_y256, 32u));
    uint4  cb_sun3 = raw_load4(rv_y256, 48u);
    float4 cb_sun4 = asfloat(raw_load4(rv_y256, 528u));
    float4 cb_sun5 = asfloat(raw_load4(rv_y256, 544u));
    float4 cb_sun6 = asfloat(raw_load4(rv_y256, 560u));

    float3 fog_uvz = float3(
        dot(float4(input.tc3.xyz, 1.0f), cb_sun4),
        dot(float4(input.tc3.xyz, 1.0f), cb_sun5),
        dot(float4(input.tc3.xyz, 1.0f), cb_sun6)
    );
    Texture2D<float4> tex_x5504 = heap_tex2d(table_word(tbl_A + 5504u));
    bool fog_oob = any(abs(fog_uvz.xy * 2.0f - 1.0f) > 1.0f);
    float3 fog_s0 = float3(0.0f, 0.0f, 0.0f);
    float  fog_f0 = 1.0f;
    if (!fog_oob) {
        fog_s0 = tex_x5504.SampleLevel(s0, fog_uvz.xy, 1.0f).xyz;
        fog_f0 = saturate((max(abs(fog_uvz.x * 2.0f - 1.0f), abs(fog_uvz.y * 2.0f - 1.0f)) - 0.9f) * 10.0f);
    }
    float fog_exp = exp2(-1.44269502f * min(fog_s0.z, max(0.0f, mad(fog_s0.y, fog_uvz.z, -fog_s0.x))));
    float fog_vis = lerp(saturate(fog_exp + x576.z), x576.y, fog_f0);

    uint frame_1520 = raw_load1(rv_x1696, 1520u);
    float ign_jitter = 5.58823776f * float((frame_1520 + 1u) & 63u);

    RawView rv_y64 = resolve_raw(tbl_B + 64u);
    float3 sun_dir = asfloat(raw_load3(rv_y64, 272u));
    float sun_shadow = 0.0f;
    if (cb_sun3.w != 0u) {
        float4 s336 = asfloat(raw_load4(rv_y256, 336u));
        float4 s208 = asfloat(raw_load4(rv_y256, 208u));
        float4 s224 = asfloat(raw_load4(rv_y256, 224u));
        float4 s240 = asfloat(raw_load4(rv_y256, 240u));
        float4 s256 = asfloat(raw_load4(rv_y256, 256u));
        float4 s368 = asfloat(raw_load4(rv_y256, 368u));
        float4 s144 = asfloat(raw_load4(rv_y256, 144u));
        float4 s160 = asfloat(raw_load4(rv_y256, 160u));
        float4 s176 = asfloat(raw_load4(rv_y256, 176u));
        float4 s192 = asfloat(raw_load4(rv_y256, 192u));
        float4 s272 = asfloat(raw_load4(rv_y256, 272u));
        float4 s288 = asfloat(raw_load4(rv_y256, 288u));
        float4 s304 = asfloat(raw_load4(rv_y256, 304u));

        float2 p_sc = float2(int2(input.pos.xy * asfloat(v68.xy))) + ign_jitter;
        float ign0 = frac(mad(0.0671105608f, p_sc.x, 0.00583714992f * p_sc.y));
        ign0 = (ign0 >= 1.0f) ? asfloat(0x3f7fffffu) : ign0;
        float ign1 = frac(52.9829178f * ign0);
        ign1 = (ign1 >= 1.0f) ? asfloat(0x3f7fffffu) : ign1;

        float3 cpos = float3(
            mad(cb_sun0.x, input.tc3.x, mad(cb_sun1.x, input.tc3.y, cb_sun2.x * input.tc3.z)),
            mad(cb_sun0.y, input.tc3.x, mad(cb_sun1.y, input.tc3.y, cb_sun2.y * input.tc3.z)),
            mad(cb_sun0.z, input.tc3.x, mad(cb_sun1.z, input.tc3.y, cb_sun2.z * input.tc3.z))
        );
        float cth = mad(-cb_sun2.w, ign1, mad(-1.5f, s368.z, 0.5f));
        float3 cp0 = s144.xyz * cpos + s208.xyz;
        float3 cp1 = s160.xyz * cpos + s224.xyz;
        float3 cp2 = s176.xyz * cpos + s240.xyz;
        float3 cp3 = s192.xyz * cpos + s256.xyz;
        float4 c_m = float4(
            max(abs(cp0.x), abs(cp0.y)),
            max(abs(cp1.x), abs(cp1.y)),
            max(abs(cp2.x), abs(cp2.y)),
            max(abs(cp3.x), abs(cp3.y))
        );
        uint casc_m = 8u;
        if (c_m.x < cth) casc_m = (f1324 == 0x3f800000u) ? 9u : 8u;
        if (c_m.y < cth) casc_m |= 2u;
        if (c_m.z < cth) casc_m |= 4u;
        uint c_idx = firstbitlow(casc_m);

        float3 cp_sel   = (c_idx == 1u) ? cp1 : (c_idx == 2u) ? cp2 : (c_idx == 3u) ? cp3 : cp0;
        float  s272_sel = (c_idx == 1u) ? s272.y : (c_idx == 2u) ? s272.z : (c_idx == 3u) ? s272.w : s272.x;
        float  s288_sel = (c_idx == 1u) ? s288.y : (c_idx == 2u) ? s288.z : (c_idx == 3u) ? s288.w : s288.x;
        float  s304_sel = (c_idx == 1u) ? s304.y : (c_idx == 2u) ? s304.z : (c_idx == 3u) ? s304.w : s304.x;
        if (c_idx == 3u) {
            float sc448 = asfloat(raw_load1(rv_y256, 448u));
            s272_sel *= sc448;
            s288_sel *= sc448;
        }

        float ndotl_s = saturate(dot(world_n, sun_dir) + 1.0f) / s336.x;
        float cmp_z = cp_sel.z - s272_sel - 0.5f * min(mad(ndotl_s, s288_sel, s272_sel), s304_sel);
        float2 suv = float2(cp_sel.x + 0.5f, 0.25f * (float(c_idx) + 0.5f + cp_sel.y));
        float2 duv = float2(0.5f * s336.z, 0.125f * s336.w);
        Texture2D<float4> tex_x3488 = heap_tex2d(table_word(tbl_A + 3488u));
        float pcf = 0.25f * (
            tex_x3488.SampleCmpLevelZero(s1, float2(suv.x + duv.x, suv.y - duv.y), cmp_z) +
            tex_x3488.SampleCmpLevelZero(s1, float2(suv.x - duv.x, suv.y - duv.y), cmp_z) +
            tex_x3488.SampleCmpLevelZero(s1, float2(suv.x + duv.x, suv.y + duv.y), cmp_z) +
            tex_x3488.SampleCmpLevelZero(s1, float2(suv.x - duv.x, suv.y + duv.y), cmp_z)
        );
        float edge_m = min(min(1.0f, min(c_m.x, c_m.y)), c_m.z);
        float edge_sel = (cb_sun3.w == 3u) ? edge_m : min(edge_m, c_m.w);
        float fade_s = saturate(mad(edge_sel, 16.6666679f, -7.0f));
        sun_shadow = saturate(mad(fade_s, fade_s, pcf));
    }
    float sun_vis = sun_shadow * fog_vis;

    bool skip_tint = (y96_16.x == 65535u);
    uint pf4 = 0u;
    if (!skip_tint) {
        uint w12 = raw_load1(rv_x2848, mat48 + 12u);
        RawView rv_x448 = resolve_raw(tbl_A + 448u);
        pf4 = raw_load1(rv_x448, ((w12 >> 16u) << 5u) | 4u);
    }
    float desat = 0.0f;
    if (!skip_tint && (pf4 & 4u) != 0u) {
        RawView rv_x8128 = resolve_cbv(tbl_A + 8128u);
        desat = asfloat(raw_load4(rv_x8128, 480u)).w;
    }

    // IBL + sky ambient + direct specular/diffuse accumulation
    float3 acc_diff   = float3(0.0f, 0.0f, 0.0f);
    float3 acc_spec   = float3(0.0f, 0.0f, 0.0f);
    float3 acc_transm = float3(0.0f, 0.0f, 0.0f);

    RawView rv_x1216 = resolve_raw(tbl_A + 1216u);
    float   x1216_8  = asfloat(raw_load1(rv_x1216, 8u));
    Texture2DArray<float4> tex_x4128 = heap_tex2da(table_word(tbl_A + 4128u));
    Texture2D<float4>      tex_x5184 = heap_tex2d(table_word(tbl_A + 5184u));

    float3 refl_dir  = mad(-2.0f * dot(V_neg, world_n), world_n, V_neg);
    float3 spec_ao_v = asfloat(raw_load3(rv_y64, 300u));
    float2 hor_5695  = asfloat(raw_load2(rv_x1536, 280u));

    if (sun_vis > 0.0f) {
        float4 sky_264  = asfloat(raw_load4(rv_x1536, 264u));
        float3 sh_x1996 = asfloat(raw_load3(rv_x1536, 1996u));
        float2 sh_uv = sh_x1996.z * input.tc3.xy + sh_x1996.xy;
        float  alt_z = input.tc3.z - c288_192.z;
        float4 sh_0 = tex_x4128.SampleLevel(s0, float3(sh_uv, 0.0f), 0.0f);
        float4 sh_2 = tex_x4128.SampleLevel(s0, float3(sh_uv, 2.0f), 0.0f);
        float4 sh_1 = tex_x4128.SampleLevel(s0, float3(sh_uv, 1.0f), 0.0f);
        float4 sh_3 = tex_x4128.SampleLevel(s0, float3(sh_uv, 3.0f), 0.0f);
        float4 sh_4 = tex_x4128.SampleLevel(s0, float3(sh_uv, 4.0f), 0.0f);
        float4 sh_5 = tex_x4128.SampleLevel(s0, float3(sh_uv, 5.0f), 0.0f);
        float4 sh_6 = tex_x4128.SampleLevel(s0, float3(sh_uv, 6.0f), 0.0f);

        RawView rv_x1952 = resolve_raw(tbl_A + 1952u);
        float x84 = asfloat(raw_load1(rv_x1952, 84u));
        float alt_t = exp2(0.25f * log2(0.000125000006f * alt_z));
        float3 alt_lut = heap_tex1d(table_word(tbl_A + 6784u)).SampleLevel(s0, alt_t, 0.0f).xyz;
        float3 sky_rot = asfloat(raw_load3(rv_x1536, 236u));

        float3 sh_sky = 0.886227548f * sh_0.xyz
                      + (1.02332771f * sky_rot.z) * sh_2.xyz
                      + (1.02332771f * sky_rot.y) * sh_1.xyz
                      + (1.02332771f * sky_rot.x) * float3(sh_0.w, sh_2.w, sh_1.w)
                      + (0.858085215f * sky_rot.y * sky_rot.z) * sh_4.xyz
                      + (0.858085215f * sky_rot.x * sky_rot.z) * sh_3.xyz
                      + (0.858085215f * sky_rot.x * sky_rot.y) * sh_5.xyz
                      + (0.429042608f * (sky_rot.x * sky_rot.x - sky_rot.y * sky_rot.y)) * float3(sh_3.w, sh_4.w, sh_5.w)
                      + (0.743124902f * sky_rot.z * sky_rot.z - 0.247708291f) * sh_6.xyz;

        float3 sky_rad = max(0.0f, x1216_8 * sh_sky) * (sky_264.z / max(0.001f, fog_vis));
        float3 sky_scaled = lerp(x84 * spec_ao_v * alt_lut, sky_rad, sky_264.w * (1.0f - fog_vis)) * sun_vis;
        float3 cav3 = lerp(1.0f, asfloat(raw_load3(rv_y64, 328u)), cav);
        float3 sun_light = sky_scaled * cav3;

        float spec_w_sun = mad(sky_264.x - sky_264.y, fog_vis, sky_264.y);
        if (thickness_2171 > 0.0f && any(sun_light > 0.0f)) {
            float3 s_dir = -sun_dir;
            float s_len = max(9.9999998e-05f, s_dir.z);
            float s_cos = clamp(s_dir.z, 9.9999998e-05f, 1.0f);
            float fres_s = mad(pow(1.0f - s_cos, 5.0f), -0.98f, 0.98f);
            float3 tr = fres_s * exp2((-1.44269502f * max(0.0f, thickness_2171 / s_len)) * trans_col);
            sun_light *= tr;
            spec_w_sun = max(spec_w_sun, mad(max(tr.x, max(tr.y, tr.z)), -0.5f, 0.5f));
        }

        float sun_luma = dot(sun_light, LUMA_W);
        float3 sun_desat = lerp(sun_light, sun_luma.xxx, desat);
        float  ndots = dot(world_n, -sun_dir);
        float  ndots_sg = (ndots < 0.0f ? -1.0f : 1.0f) * sqrt(abs(ndots));
        float2 brdf_s = tex_x5184.SampleLevel(s0, float2(ndots_sg * 0.5f + 0.5f, 1.0f), 0.0f).xy;

        float3 L_bend = V;
        float v_perp = saturate(dot(V, -sun_dir));
        if (hor_5695.y > v_perp) {
            float3 d_l = -sun_dir * (1.0f - v_perp) + V;
            L_bend = normalize(normalize(d_l) * hor_5695.x - sun_dir);
        }

        float3 H_s = normalize(L_bend - V_neg);
        float3 H_raw = normalize(-sun_dir - V_neg);
        float  NdotH = saturate(dot(world_n, H_s));
        float  LdotH = saturate(dot(L_bend, H_s));
        float  NdotL = saturate(ndots);
        float  NdotH_raw = saturate(dot(world_n, H_raw));
        float  r_eff = (spec_w_sun > 0.0f) ? max(0.001f, mad(spec_w_sun, 1.0f - spec_aa_rough, spec_aa_rough) * mad(spec_w_sun, 1.0f - spec_aa_rough, spec_aa_rough)) : r_lin;
        float  r_sq_v = sqrt(mad(-r_eff, r_eff, 1.0f) * (NdotV * NdotV) + r_eff * r_eff);

        float om_v = 1.0f - NdotV;
        float om_l = 1.0f - NdotL;
        float om_v5 = om_v * om_v * om_v * om_v * om_v;
        float om_l5 = om_l * om_l * om_l * om_l * om_l;
        float fd90 = (sss_k == 0.0f) ? mad(r_eff, 0.5f, -1.0f) : -0.5f;
        float  l_pow = LdotH * LdotH;
        float  diff_f = mad(-0.107508637f, r_eff, 0.318309873f) * mad(mad((2.0f * r_eff) * l_pow - 1.0f, om_v5 * om_l5, om_v5 + om_l5), 2.0f * l_pow * r_eff, mad(fd90, om_v5, 1.0f) * mad(fd90, om_l5, 1.0f));
        float3 sss_add = float3(0.0f, 0.0f, 0.0f);
        if (sss_k > 0.0f && thickness_2171 <= 0.0f) {
            diff_f *= absorption_k;
            float inv_sss_d = exp2(1.5f * log2(mad(coat_w * 2.0f, dot(V, -sun_dir), coat_w * coat_w + 1.0f)));
            float sss_att = (0.318309873f * sss_k * mad(-0.920422554f, coat_w, 1.0f) * mad(fd90, om_v5, 1.0f) * mad(fd90, om_l5, 1.0f)) * mad(1.0f - coat_w * coat_w, 1.0f / inv_sss_d, 2.0f);
            sss_add = sss_att * mad(exp2(-1.44269502f * trans_col * thick_fade) - 1.0f, spec_trans, 1.0f);
        }

        float k_ggx = (r_eff * 0.5f) / (sqrt(mad(NdotL * NdotL, mad(-r_eff, r_eff, 1.0f), r_eff * r_eff)) * NdotV + r_sq_v * NdotL);
        float k_ndf = r_eff / mad(r_eff * r_eff - 1.0f, NdotH_raw * NdotH_raw, 1.0f);
        float spec_d = (k_ndf * k_ndf) * (0.318309873f * NdotL) * k_ggx * ((r_eff * r_eff * (NdotH + 0.001f)) / mad(0.25f * sheen_r, mad(3.0f, r_eff, sheen_r), r_eff * r_eff * (NdotH + 0.001f)));
        float spec_f_term = (thickness_2171 > 0.0f && !col2_bit1) ? sqrt(max(0.0f, mad(-1.76890016f, mad(-NdotH, NdotH, 1.0f), 1.0f))) : NdotH;
        float om_vh = 1.0f - spec_f_term;
        float om_vh5 = om_vh * om_vh * om_vh * om_vh * om_vh;
        float3 fres_s_v = mad(om_vh5, spec_luma.xxx - env_f0, env_f0);

        acc_spec   = spec_d * fres_s_v * sun_desat;
        acc_diff   = mad(diff_f * brdf_s.x, 1.0f - fres_s_v, sss_add * brdf_s.y) * sun_desat;
        acc_transm = 0.0795774683f * sun_light;
    }

    // Clustered lighting loop (Wave64 waterfall loops completely eliminated!)
    Buffer<float4> buf_x576 = heap_buf(table_word(tbl_A + 576u));
    float max_cluster_z = f16tof32(asuint(buf_x576.Load(1024).x));

    if (input.pos.w <= max_cluster_z) {
        uint3 clust_dims = raw_load3(rv_x1696, 1296u);
        uint2 c_xy = px / clust_dims.z;
        Texture2D<float4> tex_x5024 = heap_tex2d(table_word(tbl_A + 5024u));
        float tile_z_min = tex_x5024.Load(int3(c_xy, 0)).y;
        float cam_near = asfloat(raw_load1(rv_y192, 52u));
        float clamp_z = max(min(max(tile_z_min, cam_near), max_cluster_z), min(tile_z_min, cam_near));

        uint clamp_z_idx = min(uint(1024.0f * saturate(input.pos.w / max_cluster_z)), 1023u);
        uint2 z_bits = asuint(buf_x576.Load(clamp_z_idx).xy);
        uint  z_bin  = min(uint(float(clust_dims.y) * saturate(input.pos.w / clamp_z)), clust_dims.y - 1u);
        uint  cell_idx = (c_xy.x * clust_dims.y * clust_dims.x) + (c_xy.y * clust_dims.y) + z_bin;
        uint  cluster_off = cell_idx * 13u;

        Buffer<float4> buf_x2496 = heap_buf(table_word(tbl_A + 2496u));
        uint cluster_word0 = asuint(buf_x2496.Load(min(cluster_off, 134217727u)).x);

        if (cluster_word0 != 0u && z_bits.x <= z_bits.y) {
            RawView rv_x1920 = resolve_raw(tbl_A + 1920u);
            RawView rv_x0    = resolve_raw(tbl_A);
            RawView rv_x480  = resolve_raw(tbl_A + 480u);
            RawView rv_x2016 = resolve_raw(tbl_A + 2016u);
            float3  x1536_220 = asfloat(raw_load3(rv_x1536, 220u));
            uint    x2044_u   = raw_load1(rv_x1536, 2044u);
            float2  x2044_f16 = float2(f16tof32(x2044_u), f16tof32(x2044_u >> 16u));

            float2 ign_p = float2(px) + ign_jitter;
            float l_ign0 = frac(mad(0.0671105608f, ign_p.x, 0.00583714992f * ign_p.y));
            l_ign0 = (l_ign0 >= 1.0f) ? asfloat(0x3f7fffffu) : l_ign0;
            float l_ign1 = frac(52.9829178f * l_ign0);
            l_ign1 = (l_ign1 >= 1.0f) ? asfloat(0x3f7fffffu) : l_ign1;
            float s_ang = (l_ign1 - round(l_ign1 - trunc(l_ign1))) * 6.28318548f;
            float s_sin = (abs(l_ign1 - round(l_ign1)) == 0.5f) ? 0.0f : sin(s_ang);
            float s_cos = (abs(l_ign1 - round(l_ign1)) == 0.25f) ? 0.0f : cos(s_ang);

            float3 abs_neg    = -1.44269502f * trans_col;
            float3 tr_s0      = mad(exp2(abs_neg * thick_fade) - 1.0f, spec_trans, 1.0f);
            float  om_nv      = 1.0f - NdotV;
            float  om_nv5     = om_nv * om_nv * om_nv * om_nv * om_nv;
            float  sss_c2     = coat_w + coat_w;
            float  sss_m2     = mad(coat_w, coat_w, 1.0f);
            float  sss_k1     = mad(-coat_w, coat_w, 1.0f);
            float  sss_base   = (0.318309873f * sss_k) * mad(-0.920422554f, coat_w, 1.0f);
            float3 env_diff_f0 = spec_luma.xxx - env_f0;
            bool   no_sss_c   = !(sss_k > 0.0f && thickness_2171 <= 0.0f);
            bool   use_trans_f = (thickness_2171 > 0.0f && !col2_bit1);

            uint word_min = z_bits.x >> 5u;
            uint word_max = z_bits.y >> 5u;
            for (uint w_idx = word_min; w_idx <= word_max; ++w_idx) {
                if (((1u << (w_idx & 31u)) & cluster_word0) == 0u) continue;
                uint w_mask = asuint(buf_x2496.Load(min(cluster_off + 1u + w_idx, 134217727u)).x);
                uint start_b = (w_idx == word_min) ? (z_bits.x & 31u) : 0u;
                uint end_b   = (w_idx == word_max) ? (z_bits.y & 31u) : 31u;
                uint nbits   = end_b - start_b + 1u;
                uint r_mask  = (nbits >= 32u ? 0xFFFFFFFFu : ((1u << nbits) - 1u)) << start_b;
                uint active_mask = w_mask & r_mask;
                while (active_mask != 0u) {
                    uint bit = firstbitlow(active_mask);
                    active_mask &= ~(1u << bit);
                    uint light_idx = (w_idx << 5u) + bit;
                    uint loff = light_idx << 9u;

                    uint4 L0  = raw_load4(rv_x1920, loff + 0u);
                    uint4 L16 = raw_load4(rv_x1920, loff + 16u);
                    uint4 L32 = raw_load4(rv_x1920, loff + 32u);
                    uint4 L64 = raw_load4(rv_x1920, loff + 64u);
                    uint2 L96 = raw_load2(rv_x1920, loff + 96u);

                    float l_rough_bias = float(L64.w >> 24u) * 0.00392156886f;
                    float l_r_aa    = spec_aa_rough;
                    float l_r_lin   = r_lin;
                    float l_sheen_r = sheen_r;
                    if (l_rough_bias > 0.0f) {
                        l_r_aa    = mad(l_rough_bias, 1.0f - spec_aa_rough, spec_aa_rough);
                        l_r_lin   = max(0.001f, l_r_aa * l_r_aa);
                        l_sheen_r = saturate((l_r_aa - 0.08f) * 1.0869565f);
                    }
                    float l_r_sq_v = sqrt(mad(-l_r_lin, l_r_lin, 1.0f) * (NdotV * NdotV) + l_r_lin * l_r_lin);

                    float3 l_pos = asfloat(L0.xyz);
                    float3 to_l  = l_pos - input.tc3.xyz;
                    float  d_sq  = dot(to_l, to_l);
                    float  d_inv = rsqrt(d_sq);
                    float  d_len = sqrt(d_sq);
                    float3 L_dir = to_l * d_inv;

                    float3 l_fwd   = normalize(float3(f16tof32(L16.y), f16tof32(L16.y >> 16u), f16tof32(L16.z)));
                    float3 l_up    = normalize(float3(f16tof32(L32.x), f16tof32(L32.x >> 16u), f16tof32(L32.y)));
                    float3 l_right = cross(l_fwd, l_up);
                    float  l_shape_w = f16tof32(L32.w & 65535u);
                    float  l_shape_h = f16tof32(L32.w >> 16u);
                    uint   l_type    = L16.z >> 30u;
                    bool   l_zero_att = (L16.z & 33685504u) != 0u;

                    float atten_base = 0.0f;
                    if (!l_zero_att) {
                        bool b20 = ((L16.z >> 20u) & 1u) != 0u;
                        bool b21 = ((L16.z >> 21u) & 1u) != 0u;
                        float a_base = b20 ? cav : 1.0f;
                        atten_base = b21 ? ((1.0f - cav) * a_base) : a_base;

                        if ((L16.z & 16777216u) != 0u) {
                            uint4 L48_p = raw_load4(rv_x1920, loff + 48u);
                            uint plane_cnt = L48_p.w >> 24u;
                            float clip_v = 1.0f;
                            for (uint p = 0u; p < plane_cnt; ++p) {
                                float4 pl = asfloat(raw_load4(rv_x1920, loff + 160u + (p << 5u)));
                                float pd = saturate(dot(pl.xyz, -to_l) + pl.w);
                                clip_v *= (pd * pd);
                            }
                            if (((L16.z >> 27u) & 1u) != 0u) clip_v = 1.0f - clip_v;
                            atten_base *= clip_v;
                        }
                    }

                    if (atten_base != 0.0f) {
                        uint  shad_id = (L16.x >> 9u) & 511u;
                        float sh_val  = 1.0f;
                        if (shad_id != 511u) {
                            uint  sh_off = shad_id * 136u;
                            uint4 S0  = raw_load4(rv_x0, sh_off + 0u);
                            uint4 S16 = raw_load4(rv_x0, sh_off + 16u);
                            uint4 S32 = raw_load4(rv_x0, sh_off + 32u);
                            uint4 S48 = raw_load4(rv_x0, sh_off + 48u);
                            float3 S92 = asfloat(raw_load3(rv_x0, sh_off + 92u));
                            bool backfacing_s = (dot(world_n, L_dir) <= 0.0f) && (thickness_2171 > 0.0f);
                            float norm_bias = backfacing_s ? 0.075f : 0.0f;
                            float3 wp_s = input.tc3.xyz + asfloat(S48.yzw) + x1536_220;
                            float4 m_col0 = asfloat(S16);
                            float4 m_col1 = asfloat(S32);
                            float3 w_s = float3(
                                mad(m_col0.x, wp_s.x, mad(m_col0.y, wp_s.y, m_col0.z * wp_s.z)),
                                mad(m_col0.w, wp_s.x, mad(m_col1.x, wp_s.y, m_col1.y * wp_s.z)),
                                mad(m_col1.z, wp_s.x, mad(m_col1.w, wp_s.y, asfloat(S48.x) * wp_s.z))
                            );
                            float s_cmp_raw = 0.0f;
                            if ((S0.x & 3u) == 3u) {
                                float w_div = 1.0f / w_s.z;
                                float proj_x = w_s.x * w_div;
                                float proj_y = w_s.y * w_div;
                                float2 suv_dim = float2(float(((S0.x >> 16u) & 255u) << 7u), float(((S0.x >> 8u) & 255u) << 7u));
                                float2 s_off_uv = float2(mad(asfloat(L96.y), s_sin, 0.5f), asfloat(L96.y) * s_cos);
                                float2 suv2 = float2(mad(-0.5f, proj_x, s_off_uv.x), mad(s_off_uv.y, suv_dim.y / suv_dim.x, mad(proj_y, 0.5f, 0.5f)));
                                float cmp_s = mad(S92.x, length(wp_s) - norm_bias, -S92.z);
                                s_cmp_raw = heap_tex2d_nu(S0.y & 0x07ffffffu).SampleCmpLevelZero(s1, suv2, cmp_s);
                            } else {
                                float3 sv_d = -normalize(w_s);
                                float3 sv_abs = abs(sv_d);
                                bool z_maj = (sv_abs.z >= sv_abs.x) && (sv_abs.z >= sv_abs.y);
                                bool y_maj = (sv_abs.y >= sv_abs.x);
                                float3 major_n = float3(
                                    (sv_d.x != 0.0f) ? (sv_d.x < 0.0f ? -1.0f : 1.0f) : 0.0f,
                                    (sv_d.y != 0.0f) ? (sv_d.y < 0.0f ? -1.0f : 1.0f) : 0.0f,
                                    (sv_d.z != 0.0f) ? (sv_d.z < 0.0f ? -1.0f : 1.0f) : 0.0f
                                );
                                float gx = major_n.x, gy = major_n.y;
                                if (!z_maj) {
                                    float c_gx = (sv_abs.y < sv_abs.x || sv_abs.y < sv_abs.z) ? -gx : gx;
                                    float c_gy = (sv_abs.y < sv_abs.x || sv_abs.y < sv_abs.z) ? 0.0f : gy;
                                    bool cond6865 = !(sv_abs.y < sv_abs.x) && !(sv_abs.y < sv_abs.z);
                                    gx = cond6865 ? 0.0f : c_gx;
                                    gy = cond6865 ? -c_gy : c_gy;
                                }
                                float ax0 = z_maj ? 0.0f : gx;
                                float ax1 = z_maj ? -major_n.z : -gy;
                                float3 o_u = normalize(float3(mad(ax1, sv_d.z, -(ax0 * sv_d.x)), ax0 * sv_d.y, -(sv_d.y * ax1)));
                                float3 s_vec = float3(
                                    mad(o_u.x, sv_d.z, -(o_u.z * sv_d.y)),
                                    mad(o_u.z, sv_d.x, -(o_u.y * sv_d.z)),
                                    mad(o_u.y, sv_d.y, -(o_u.x * sv_d.x))
                                );
                                float jit_r = abs(asfloat(L96.y)) * 1.6f;
                                float2 jit_xy = jit_r * float2(s_sin, s_cos);
                                float3 sd_j = float3(
                                    mad(jit_xy.y, o_u.y, mad(jit_xy.x, s_vec.x, sv_d.x)),
                                    mad(jit_xy.y, o_u.x, mad(jit_xy.x, s_vec.y, sv_d.y)),
                                    mad(jit_xy.y, o_u.z, mad(jit_xy.x, s_vec.z, sv_d.z))
                                );
                                float3 asj = abs(sd_j);
                                bool jz = (asj.z >= asj.x) && (asj.z >= asj.y);
                                bool jy = (asj.y >= asj.x);
                                float maj_c = jz ? sd_j.z : (jy ? sd_j.y : sd_j.x);
                                float inv_maj = 1.0f / abs(maj_c * 2.0f);
                                uint face_i = jz ? (sd_j.z < 0.0f ? 5u : 4u) : (jy ? (sd_j.y < 0.0f ? 3u : 2u) : (sd_j.x < 0.0f ? 1u : 0u));
                                float cu = jz ? (sd_j.z < 0.0f ? -sd_j.x : sd_j.x) : (jy ? sd_j.x : (sd_j.x < 0.0f ? sd_j.z : -sd_j.z));
                                float cv = jz ? -sd_j.y : (jy ? (sd_j.y < 0.0f ? -sd_j.z : sd_j.z) : -sd_j.y);
                                float bias_j = mad((saturate(abs(dot(world_n, L_dir))) - 1.0f) * 0.5f, length(jit_xy), mad(S92.x, length(w_s) - norm_bias, -S92.z));
                                uint slice_idx = face_i >> (((S0.x >> 6u) & 1u) != 0u ? 1u : 0u);
                                s_cmp_raw = heap_tex2da_nu(S0.y & 0x07ffffffu).SampleCmpLevelZero(s1, float3(mad(inv_maj, cu, 0.5f), mad(inv_maj, cv, 0.5f), float(slice_idx)), bias_j);
                            }
                            sh_val = mad(0.00392156886f * (s_cmp_raw - 1.0f), float(L96.x >> 24u), 1.0f);
                        }
                        float atten_shad = mad(0.00392156886f * (sh_val - 1.0f), float(L96.x >> 24u), 1.0f) * atten_base;

                        if (atten_shad != 0.0f) {
                            uint4 L48  = raw_load4(rv_x1920, loff + 48u);
                            uint4 L80  = raw_load4(rv_x1920, loff + 80u);
                            uint3 L112 = raw_load3(rv_x1920, loff + 112u);

                            uint  l_tex_a = L48.x & 16777215u;
                            uint  l_tex_b = L64.w & 16777215u;
                            float l_fade_bias = f16tof32(L48.w & 65535u);
                            float l_ies_rad   = float((L16.x >> 18u) & 15u);
                            float l_soft_r    = l_ies_rad * ((l_type == 1u) ? l_sheen_r : mad(l_r_lin - sqrt(l_r_lin), saturate(mad(x2044_f16.y, l_shape_w, x2044_f16.x)), sqrt(l_r_lin)));
                            float l_d_max_fall = f16tof32(L0.w);

                            float3 l_in      = float3(0.0f, 0.0f, 0.0f);
                            float3 l_dir_sh  = L_dir;
                            float3 g_v       = L_dir;
                            float3 r_v       = L_dir;
                            float  spec_e    = 0.0f;
                            float  spec_ril  = 1.0f;
                            float3 diff_col  = float3(1.0f, 1.0f, 1.0f);
                            float3 ies_diff  = float3(1.0f, 1.0f, 1.0f);
                            float3 ies_spec  = float3(1.0f, 1.0f, 1.0f);
                            float  gw_dist   = d_sq;

                            if (l_type == 1u) {
                                float  fwd_proj = -dot(l_fwd, to_l);
                                float  l_d_fall = saturate(l_d_max_fall * d_len);
                                float  plane_w  = saturate(max(0.0f, fwd_proj - f16tof32(L80.w >> 16u)) * f16tof32(L80.w));
                                float3 l_v_lat  = -to_l - l_fwd * fwd_proj;
                                float  lat_len  = length(l_v_lat);
                                float  cos_spot = saturate(-dot(l_fwd, L_dir));
                                float  spot_a   = saturate(mad(cos_spot, f16tof32(L16.w), f16tof32(L16.w >> 16u)));
                                float  d_s_x    = f16tof32(L64.y) - f16tof32(L64.y >> 16u);
                                float  plane_s  = plane_w * plane_w * (3.0f - 2.0f * plane_w) * d_s_x + f16tof32(L64.y >> 16u);
                                float  s_edge   = saturate(plane_s * lat_len);
                                float  s_fall   = 1.0f - s_edge * s_edge * mad(-2.0f, s_edge, 3.0f);
                                float  l_mask_x = asfloat(raw_load1(rv_x480, light_idx << 3u));
                                float  z_ok     = (l_mask_x >= fwd_proj) ? 1.0f : 0.0f;
                                float  sa2      = spot_a * spot_a;
                                float  sa_curve = mad(sa2 * sa2, mad(-2.0f, sa2, 3.0f), spot_a - sa2);
                                float  l_att    = (z_ok * atten_shad) * (1.0f - l_d_fall * l_d_fall) * (1.0f - l_d_fall * l_d_fall)
                                                * saturate(mad(l_fade_bias, d_sq, asfloat(L48.z))) * spot_a * sa_curve * s_fall;

                                float  l_d_ang  = asfloat(L80.z) / (d_sq + l_shape_w * l_shape_w);
                                float  nd_v     = dot(world_n, L_dir);
                                float  nd_sg    = (nd_v < 0.0f ? -1.0f : 1.0f) * sqrt(abs(nd_v));
                                float2 brdf_l   = tex_x5184.SampleLevel(s0, float2(nd_sg * 0.5f + 0.5f, sqrt(saturate(mad(0.0101010101f, rsqrt((l_shape_w * l_shape_w) / (d_sq + l_shape_w * l_shape_w)), -0.0101010101f)))), 0.0f).xy;
                                float  e_base   = l_d_ang * l_att;
                                l_in = float3(e_base, e_base * brdf_l.x, e_base * brdf_l.y);

                                float  rad_c = float(L64.x >> 24u) * 0.00392156886f;
                                float3 c_pt  = l_pos + l_fwd * rad_c;
                                float3 d_pt  = input.tc3.xyz - c_pt;
                                float  f_d   = fwd_proj - rad_c;
                                if (no_sss_c) {
                                    float  kv2 = 0.001f + saturate(mad(1.1f, dot(l_fwd, V), 0.2f));
                                    float3 rvv = V - l_fwd * kv2;
                                    float3 dv  = d_pt + rvv * (f_d / dot(l_fwd, rvv));
                                    float  w_v = saturate(l_shape_w * rsqrt(dot(dv, dv)));
                                    float3 nv  = mad(dv, w_v, c_pt - input.tc3.xyz);
                                    float  nl  = dot(nv, nv);
                                    if (nl > 9.9999998e-05f) g_v = nv * rsqrt(nl);
                                }
                                float  kr    = 0.001f + saturate(dot(l_fwd, refl_dir));
                                float3 rvr   = refl_dir - l_fwd * kr;
                                float3 dr    = d_pt + rvr * (dot(l_fwd, -d_pt) / dot(l_fwd, rvr));
                                float  w_r   = saturate(l_shape_w * rsqrt(dot(dr, dr)));
                                float3 nr    = mad(dr, w_r, c_pt - input.tc3.xyz);
                                float  nr_l2 = 1e-06f + dot(nr, nr);
                                spec_ril = rsqrt(nr_l2);
                                r_v      = nr * spec_ril;
                                spec_e   = (spec_ril * spec_ril) * e_base;

                                if (l_tex_a != 0u) {
                                    float3 lf_p = float3(dot(l_fwd, L_dir), dot(l_up, L_dir), dot(l_right, L_dir));
                                    float2 gobo_sc  = float2(f16tof32(L112.x), f16tof32(L112.x >> 16u)) * 0.5f;
                                    float2 l_proj_k = float2(f16tof32(L32.z), f16tof32(L32.z >> 16u));
                                    float  den_g    = 1.0f / (lf_p.x * l_proj_k.y);
                                    float2 guv = float2(
                                        mad( gobo_sc.x, (lf_p.z * l_proj_k.x) * den_g, 0.5f),
                                        mad(-gobo_sc.y, (lf_p.y * l_proj_k.x) * den_g, 0.5f)
                                    );
                                    diff_col = heap_tex2d_nu(l_tex_a).SampleLevel(s2, guv, 0.0f).xyz;
                                }
                                if (l_tex_b != 0u) {
                                    float  ies_den = 1.0f / (1.0f + f_d);
                                    float2 ies_c = float2(f16tof32(L112.z), f16tof32(L112.z >> 16u));
                                    float2 ies_s = float2(f16tof32(L112.y), f16tof32(L112.y >> 16u));
                                    float2 iuv1 = float2(mad(-dot(l_right, d_pt) * ies_s.y, ies_den, ies_c.x),
                                                         mad( dot(l_up,    d_pt) * ies_s.x, ies_den, ies_c.y));
                                    float2 iuv2 = float2(mad( dot(l_right, dr),   ies_s.x, ies_c.x),
                                                         mad(-dot(l_up,    dr),   ies_s.y, ies_c.y));
                                    ies_spec = heap_tex2d_nu(l_tex_b).SampleLevel(s3, iuv1, l_ies_rad * saturate(f16tof32(L80.x) * f_d)).xyz;
                                    ies_diff = heap_tex2d_nu(l_tex_b).SampleLevel(s3, iuv2, l_soft_r).xyz;
                                }
                            } else if (l_type == 0u) {
                                float  df_l    = saturate(1.0f - (l_d_max_fall * d_len) * (l_d_max_fall * d_len));
                                float  l_att   = atten_shad * (df_l * df_l) * saturate(mad(l_fade_bias, d_sq, asfloat(L48.z)));
                                float  lt_ang  = dot(world_n, L_dir);
                                float  brdf_x  = (lt_ang < 0.0f ? -1.0f : 1.0f) * sqrt(abs(lt_ang));
                                float  sp_dist = asfloat(L80.z) * (l_shape_w * l_shape_w / d_sq);
                                float2 brdf_l  = tex_x5184.SampleLevel(s0, float2(brdf_x * 0.5f + 0.5f, sqrt(saturate(mad(0.0101010101f, rsqrt(l_shape_w * l_shape_w / d_sq), -0.0101010101f)))), 0.0f).xy;
                                float  e_base  = sp_dist * l_att;
                                l_in = float3(e_base, e_base * brdf_l.x, e_base * brdf_l.y);

                                if (no_sss_c) {
                                    float3 perp = mad(dot(to_l, V_neg), V_neg, -to_l);
                                    g_v = normalize(mad(saturate(l_shape_w * rsqrt(dot(perp, perp))), perp, to_l));
                                }
                                float3 perp_r = mad(dot(to_l, refl_dir), refl_dir, -to_l);
                                float3 r_raw  = mad(saturate(l_shape_w * rsqrt(dot(perp_r, perp_r))), perp_r, to_l);
                                float  r_l2   = dot(r_raw, r_raw);
                                spec_ril = rsqrt(r_l2);
                                r_v      = r_raw * spec_ril;
                                spec_e   = (spec_ril * spec_ril) * e_base;

                                float3 c_dir_a = float3(dot(l_right, L_dir), -dot(l_up, L_dir), dot(l_fwd, L_dir));
                                if (l_tex_a != 0u) {
                                    diff_col = heap_texcube_nu(l_tex_a).SampleLevel(s0, c_dir_a, 0.0f).xyz;
                                }
                                if (l_tex_b != 0u) {
                                    float3 blend_dir = lerp(r_v, L_dir, l_r_aa);
                                    float  b_dot = dot(blend_dir, to_l);
                                    float  t_sph = b_dot - sqrt(mad(b_dot, b_dot, l_shape_w * l_shape_w - d_sq));
                                    float3 s_hit = mad(t_sph, blend_dir, -to_l);
                                    ies_spec = heap_texcube_nu(l_tex_b).SampleLevel(s4, c_dir_a, 40.0f * l_shape_w).xyz;
                                    ies_diff = heap_texcube_nu(l_tex_b).SampleLevel(s4, float3(-dot(l_right, s_hit), dot(l_up, s_hit), -dot(l_fwd, s_hit)), l_soft_r).xyz;
                                }
                            } else if (l_type == 2u) {
                                float  hl = l_shape_h;
                                float3 seg_v    = l_fwd * hl;
                                float3 p_start  = l_pos - l_fwd * (hl * 0.5f);
                                float  t_cl     = saturate(dot(input.tc3.xyz - p_start, seg_v) / (hl * hl));
                                float3 near_pt  = p_start + t_cl * seg_v;
                                float3 d_tube   = near_pt - input.tc3.xyz;
                                float  dt_sq    = dot(d_tube, d_tube);
                                float  dt_inv   = rsqrt(dt_sq);
                                float3 L_t      = d_tube * dt_inv;
                                l_dir_sh = L_t;
                                gw_dist  = dt_sq;

                                float  sp_dist = asfloat(L80.z) * (l_shape_w * l_shape_w / dt_sq);
                                float  df_l    = saturate(1.0f - (l_d_max_fall * dt_sq) * (l_d_max_fall * dt_sq));
                                float  l_att   = atten_shad * (df_l * df_l) * saturate(mad(l_fade_bias, dt_sq, asfloat(L48.z)));
                                float  nt_ang  = dot(world_n, L_t);
                                float  nt_sg   = (nt_ang < 0.0f ? -1.0f : 1.0f) * sqrt(abs(nt_ang));
                                float2 brdf_l  = tex_x5184.SampleLevel(s0, float2(nt_sg * 0.5f + 0.5f, sqrt(saturate(mad(0.0101010101f, rsqrt(l_shape_w * l_shape_w / dt_sq), -0.0101010101f)))), 0.0f).xy;
                                float  e_base  = sp_dist * l_att;
                                l_in = float3(e_base, e_base * brdf_l.x, e_base * brdf_l.y);

                                float3 ds0 = p_start - input.tc3.xyz;
                                float  ds0_dot = dot(seg_v, ds0);
                                g_v = L_t;
                                if (no_sss_c) {
                                    float  b_dot = dot(seg_v, V);
                                    float  tn    = saturate((b_dot * dot(V, ds0) - ds0_dot) / mad(b_dot, -b_dot, hl * hl));
                                    float3 pt    = mad(tn, seg_v, ds0);
                                    float3 pp    = mad(-dot(pt, V), V, pt);
                                    g_v = normalize(mad(saturate(l_shape_w * rsqrt(dot(pp, pp))), pp, pt));
                                }
                                float  br_dot = dot(seg_v, refl_dir);
                                float  tr_n   = saturate((br_dot * dot(refl_dir, ds0) - ds0_dot) / mad(br_dot, -br_dot, hl * hl));
                                float3 ptr    = mad(tr_n, seg_v, ds0);
                                float3 ppr    = mad(-dot(ptr, refl_dir), refl_dir, ptr);
                                float3 rv_t   = normalize(mad(saturate(l_shape_w * rsqrt(dot(ppr, ppr))), ppr, ptr));
                                {
                                    float3 g_r  = lerp(rv_t, L_t, l_r_lin);
                                    float  bg   = dot(g_r, seg_v);
                                    float  tg   = saturate((bg * dot(g_r, ds0) - ds0_dot) / mad(bg, -bg, hl * hl));
                                    float3 ptg  = mad(tg, seg_v, ds0);
                                    float3 ppg  = mad(-dot(ptg, g_r), g_r, ptg);
                                    float3 n_pg = mad(saturate(l_shape_w * rsqrt(9.9999998e-05f + dot(ppg, ppg))), ppg, ptg);
                                    float  il2  = 1.0f / (9.9999998e-05f + dot(n_pg, n_pg));
                                    spec_e   = il2 * e_base;
                                    spec_ril = sqrt(il2);
                                    r_v      = n_pg * spec_ril;
                                }
                                float3 v_tex = lerp(d_tube, l_pos - near_pt, float(L48.x >> 24u) * 0.00392156886f);
                                float3 c_dir_2 = float3(dot(l_right, v_tex), -dot(l_up, v_tex), dot(l_fwd, v_tex));
                                if (l_tex_a != 0u) {
                                    diff_col = heap_texcube_nu(l_tex_a).SampleLevel(s0, c_dir_2, 0.0f).xyz;
                                }
                                if (l_tex_b != 0u) {
                                    float3 blend_dir = lerp(rv_t, L_t, l_r_aa);
                                    float  b_dot = dot(blend_dir, d_tube);
                                    float  t_sph = b_dot - sqrt(mad(b_dot, b_dot, l_shape_w * l_shape_w - dt_sq));
                                    float3 s_hit = mad(t_sph, blend_dir, -d_tube);
                                    ies_spec = heap_texcube_nu(l_tex_b).SampleLevel(s4, c_dir_2, 40.0f * l_shape_w).xyz;
                                    ies_diff = heap_texcube_nu(l_tex_b).SampleLevel(s4, float3(-dot(l_right, s_hit), dot(l_up, s_hit), -dot(l_fwd, s_hit)), l_soft_r).xyz;
                                }
                            } else {
                                // l_type == 3: Rectangular / card area light
                                if (dot(l_fwd, to_l) < 0.0f) {
                                    float3 s_ax = l_right * l_shape_h;
                                    float3 t_ax = l_up    * l_shape_w;
                                    float3 c00 = normalize(to_l - t_ax - s_ax);
                                    float3 c10 = normalize(to_l + t_ax - s_ax);
                                    float3 c11 = normalize(to_l + t_ax + s_ax);
                                    float3 c01 = normalize(to_l - t_ax + s_ax);
                                    float3 n0 = normalize(cross(c00, c10));
                                    float3 n1 = normalize(cross(c10, c11));
                                    float3 n2 = normalize(cross(c11, c01));
                                    float3 n3 = normalize(cross(c01, c00));
                                    float solid_angle = max(0.0f,
                                        acos(clamp(dot(-n0, n1), -1.0f, 1.0f)) +
                                        acos(clamp(dot(-n1, n2), -1.0f, 1.0f)) +
                                        acos(clamp(dot(-n2, n3), -1.0f, 1.0f)) +
                                        acos(clamp(dot(-n3, n0), -1.0f, 1.0f)) - 6.28318548f);

                                    float3 c_d = to_l - l_up * ((dot(l_up, to_l) > 0.0f) ? -l_shape_w : l_shape_w)
                                                      - l_right * ((dot(l_right, to_l) > 0.0f) ? -l_shape_h : l_shape_h);
                                    float x_ed = saturate(mad(-abs(dot(l_up,    c_d)), f16tof32(L16.w), f16tof32(L16.w >> 16u)));
                                    float y_ed = saturate(mad(-abs(dot(l_right, c_d)), f16tof32(L32.z), f16tof32(L32.z >> 16u)));
                                    float d_f3 = saturate(1.0f - (f16tof32(L48.w) * d_len) * (f16tof32(L48.w) * d_len));
                                    float edge_w = (d_f3 * x_ed * y_ed);
                                    float l_att  = atten_shad * saturate(mad(l_fade_bias, d_sq, asfloat(L48.z)))
                                                 * (edge_w * edge_w * edge_w) * mad(-2.0f, x_ed, 3.0f) * mad(-2.0f, y_ed, 3.0f);
                                    float e_base = (solid_angle * asfloat(L80.z)) * l_att;
                                    float nd_avg = saturate(dot(world_n, c00)) + saturate(dot(world_n, c10))
                                                 + saturate(dot(world_n, c11)) + saturate(dot(world_n, c01))
                                                 + 4.0f * saturate(dot(world_n, L_dir));
                                    float nt_avg = saturate(-dot(world_n, c00)) + saturate(-dot(world_n, c10))
                                                 + saturate(-dot(world_n, c11)) + saturate(-dot(world_n, c01));
                                    l_in = float3(e_base, 0.0397887342f * e_base * nd_avg, 0.0795774683f * e_base * nt_avg);

                                    if (no_sss_c) {
                                        float  kv  = 0.001f + saturate(mad(1.1f, dot(l_fwd, V), 0.2f));
                                        float3 rv  = V - l_fwd * kv;
                                        float3 dv  = rv * (dot(l_fwd, to_l) / dot(l_fwd, rv)) - to_l;
                                        float  clx = clamp(dot(l_up,    dv), -l_shape_w, l_shape_w);
                                        float  cly = clamp(dot(l_right, dv), -l_shape_h, l_shape_h);
                                        g_v = normalize(to_l + l_up * clx + l_right * cly);
                                    }
                                    float  kr   = 0.001f + saturate(dot(l_fwd, refl_dir));
                                    float3 rr   = refl_dir - l_fwd * kr;
                                    float3 dr   = rr * (dot(l_fwd, to_l) / dot(l_fwd, rr)) - to_l;
                                    float  clrx = clamp(dot(l_up,    dr), -l_shape_w, l_shape_w);
                                    float  clry = clamp(dot(l_right, dr), -l_shape_h, l_shape_h);
                                    float3 r_vec_raw = to_l + l_up * clrx + l_right * clry;
                                    float  il2  = 1.0f / (1e-06f + dot(r_vec_raw, r_vec_raw));
                                    spec_ril = sqrt(il2);
                                    r_v      = r_vec_raw * spec_ril;
                                    spec_e   = (il2 * e_base) * saturate(-dot(l_fwd, r_v));

                                    if (l_tex_a != 0u) {
                                        float  den_c = 0.5f / (1.0f - dot(l_fwd, to_l));
                                        float2 guv = float2(
                                            mad( dot(l_right, -to_l) * f16tof32(L80.x >> 16u) * f16tof32(L112.x),        den_c, 0.5f),
                                            mad(-dot(l_up,    -to_l) * f16tof32(L80.x)        * f16tof32(L112.x >> 16u), den_c, 0.5f)
                                        );
                                        diff_col = heap_tex2d_nu(l_tex_a).SampleLevel(s0, guv, 0.0f).xyz;
                                    }
                                    if (l_tex_b != 0u) {
                                        float  den_i = 1.0f / (1.0f - dot(l_fwd, to_l));
                                        float2 ies_c = float2(f16tof32(L112.z), f16tof32(L112.z >> 16u));
                                        float2 ies_s = float2(f16tof32(L112.y), f16tof32(L112.y >> 16u));
                                        float2 iuv1 = float2(mad( dot(l_right, -to_l) * ies_s.y, den_i, ies_c.x),
                                                             mad(-dot(l_up,    -to_l) * ies_s.x, den_i, ies_c.y));
                                        float  ilod = l_ies_rad * saturate(-0.5f * dot(l_fwd, to_l) * (f16tof32(L80.x >> 16u) + f16tof32(L80.x)));
                                        float2 iuv2 = float2(mad(dot(l_right, dr), ies_s.x, ies_c.x), mad(-dot(l_up, dr), ies_s.y, ies_c.y));
                                        ies_spec = heap_tex2d_nu(l_tex_b).SampleLevel(s3, iuv1, ilod).xyz;
                                        ies_diff = heap_tex2d_nu(l_tex_b).SampleLevel(s3, iuv2, l_soft_r).xyz;
                                    }
                                }
                            }

                            if (l_in.x > 0.0f) {
                                uint4  l_raw_col = raw_load4(rv_x2016, (L16.x & 511u) << 4u);
                                float3 l_rgb     = asfloat(l_raw_col.xyz) * asfloat(l_raw_col.w);
                                if (l_tex_a != 0u) {
                                    float3 gc = diff_col;
                                    uint c64_bits = L64.x & 16777215u;
                                    if (c64_bits != 0u) {
                                        float3 tc = float3(c64_bits & 255u, (c64_bits >> 8u) & 255u, c64_bits >> 16u);
                                        gc = saturate(mad(0.00392156886f, tc, 1.0f - diff_col.y)) * diff_col.x;
                                    }
                                    float gw = saturate(mad(f16tof32(L48.y), gw_dist, asfloat(L96.y)));
                                    l_rgb *= lerp(gc, float3(1.0f, 1.0f, 1.0f), gw);
                                }
                                bool b18 = ((L16.z >> 18u) & 1u) != 0u;
                                if (thickness_2171 > 0.0f || b18) {
                                    float t_abs = (thickness_2171 > 0.0f) ? min(max(0.1f, thickness_2171 / max(9.9999998e-05f, l_dir_sh.z)), d_len) : d_len;
                                    float3 tr_l = exp2(abs_neg * t_abs);
                                    if (b18 || thickness_2171 > 0.0f) {
                                        float ndl_t = max(0.0f, (b18 ? -1.0f : 1.0f) * l_dir_sh.z);
                                        float tf = b18 ? mad(pow(1.0f - ndl_t, 5.0f), -0.98f, 0.98f) : (ndl_t * ndl_t * ndl_t);
                                        tr_l *= tf;
                                    }
                                    l_rgb *= tr_l;
                                }
                                float3 lc_spec_raw = (l_tex_b != 0u) ? (l_rgb * ies_diff) : l_rgb;
                                float3 lc_spec     = (l_tex_b != 0u) ? (l_rgb * lerp(1.0f, ies_spec, float((L80.y >> 9u) & 255u) * 0.00392156886f)) : l_rgb;
                                float  l_luma      = dot(lc_spec_raw, LUMA_W);
                                float3 lc_diff     = lerp(lc_spec_raw, l_luma.xxx, desat);

                                float3 H_v    = normalize(l_dir_sh - V_neg);
                                float3 H_l    = normalize(r_v - V_neg);
                                float  ndl_l  = saturate(dot(world_n, l_dir_sh));
                                float  nd_rv  = saturate(dot(world_n, r_v));
                                float  ldh_v  = saturate(dot(l_dir_sh, H_v));
                                float  ndh_v  = saturate(dot(world_n, H_v));
                                float  ndh_l  = saturate(dot(world_n, H_l));
                                float  fd90_l = (sss_k == 0.0f) ? mad(l_r_lin, 0.5f, -1.0f) : -0.5f;
                                float  oml5   = pow(1.0f - ndl_l, 5.0f);
                                float  l2h    = ldh_v * ldh_v;
                                float  df     = mad(-0.107508637f, l_r_lin, 0.318309873f)
                                              * mad(mad((2.0f * l_r_lin) * l2h - 1.0f, om_nv5 * oml5, om_nv5 + oml5),
                                                    2.0f * l2h * l_r_lin,
                                                    mad(fd90_l, om_nv5, 1.0f) * mad(fd90_l, oml5, 1.0f));
                                float3 sa = float3(0.0f, 0.0f, 0.0f);
                                if (!no_sss_c) {
                                    float s_den = exp2(1.5f * log2(mad(sss_c2, dot(V, g_v), sss_m2)));
                                    sa = (sss_base * mad(fd90_l, om_nv5, 1.0f) * mad(fd90_l, oml5, 1.0f) * mad(sss_k1, 1.0f / s_den, 2.0f)) * tr_s0;
                                    df *= absorption_k;
                                }
                                float  ggx_l    = (l_r_lin * 0.5f) / (sqrt(mad(nd_rv * nd_rv, mad(-l_r_lin, l_r_lin, 1.0f), l_r_lin * l_r_lin)) * NdotV + l_r_sq_v * nd_rv);
                                float  ndf_l    = l_r_lin / mad(l_r_lin * l_r_lin - 1.0f, ndh_v * ndh_v, 1.0f);
                                float  sh_scale = f16tof32(L64.z >> 16u) * spec_ril;
                                float  sp_l     = (ndf_l * ndf_l) * (0.318309873f * nd_rv) * ggx_l
                                                * ((l_r_lin * l_r_lin * (ndh_l + 0.001f)) / mad(0.25f * sh_scale, mad(3.0f, l_r_lin, sh_scale), l_r_lin * l_r_lin * (ndh_l + 0.001f)));
                                float  fh_v     = use_trans_f ? sqrt(max(0.0f, mad(-1.76890016f, mad(-ndh_l, ndh_l, 1.0f), 1.0f))) : ndh_l;
                                float  f5_l     = pow(1.0f - fh_v, 5.0f);
                                float3 fv_l     = mad(f5_l, env_diff_f0, env_f0);
                                float  sss_w    = float((L48.w >> 16u) & 255u) * 0.00392156886f;

                                acc_spec   += (sp_l * spec_e) * fv_l * lc_spec;
                                acc_diff   += mad(df * l_in.y, 1.0f - fv_l, sa * (l_in.z * sss_w)) * lc_diff;
                                acc_transm += (0.0795774683f * l_in.x) * lc_spec_raw;
                            }
                        }
                    }
                }
            }
        }
    }

    // Specular BRDF LUT lookup + volumetric sky / fog scatter & ambient GI
    float  one_m_r      = 1.0f - r_lin * r_lin;
    float  nv_lut       = sqrt(max(0.0f, mad(-(mad(one_m_trans, -0.330000043f, 1.33000004f) * mad(one_m_trans, -0.330000043f, 1.33000004f)), one_m_r, 1.0f)));
    float  lut_arg      = (thickness_2171 > 0.0f && !col2_bit1) ? nv_lut : NdotV;
    float3 brdf_lut     = heap_tex2d(table_word(tbl_A + 5952u)).SampleLevel(smp_65, float2(lut_arg, spec_aa_rough), 0.0f).xyz;
    float3 env_fres_lut = env_f0 * brdf_lut.y + spec_luma * brdf_lut.x;

    float2 x1024     = asfloat(raw_load2(rv_x1536, 1024u));
    float2 v76_sc    = asfloat(v68.zw);
    float2 screen_uv = input.pos.xy * v76_sc;
    float  vol_z     = max(0.0f, x1024.x * log2(mad(x1024.y, input.pos.w, 1.0f)));
    float  vol_w     = saturate((vol_z - 0.9f) * 10.0f);
    float  vol_w_sm  = vol_w * vol_w * (3.0f - 2.0f * vol_w);

    float3 sh_sky_norm = float3(0.0f, 0.0f, 0.0f);
    float3 sh_sky_diff = float3(0.0f, 0.0f, 0.0f);
    if (vol_w_sm > 0.0f) {
        float3 sh_1996 = asfloat(raw_load3(rv_x1536, 1996u));
        float2 sh_uv = sh_1996.z * input.tc3.xy + sh_1996.xy;
        float4 s0v = tex_x4128.SampleLevel(s0, float3(sh_uv, 0.0f), 0.0f);
        float4 s1v = tex_x4128.SampleLevel(s0, float3(sh_uv, 1.0f), 0.0f);
        float4 s2v = tex_x4128.SampleLevel(s0, float3(sh_uv, 2.0f), 0.0f);
        float4 s3v = tex_x4128.SampleLevel(s0, float3(sh_uv, 3.0f), 0.0f);
        float4 s4v = tex_x4128.SampleLevel(s0, float3(sh_uv, 4.0f), 0.0f);
        float4 s5v = tex_x4128.SampleLevel(s0, float3(sh_uv, 5.0f), 0.0f);
        float4 s6v = tex_x4128.SampleLevel(s0, float3(sh_uv, 6.0f), 0.0f);

        float3 d_ir = 0.886227548f * s0v.xyz;
        sh_sky_diff = max(0.0f, x1216_8 * d_ir);
        float3 n_ir = d_ir
                    + (1.02332771f * world_n.z) * s2v.xyz
                    + (1.02332771f * world_n.y) * s1v.xyz
                    + (1.02332771f * world_n.x) * float3(s0v.w, s1v.w, s2v.w)
                    + (0.858085215f * world_n.y * world_n.z) * s4v.xyz
                    + (0.858085215f * world_n.x * world_n.z) * s3v.xyz
                    + (0.858085215f * world_n.x * world_n.y) * s5v.xyz
                    + (0.429042608f * (world_n.x * world_n.x - world_n.y * world_n.y)) * float3(s3v.w, s4v.w, s5v.w)
                    + (0.743124902f * world_n.z * world_n.z - 0.247708291f) * s6v.xyz;
        sh_sky_norm = max(0.0f, x1216_8 * n_ir);
    }

    if (vol_w_sm < 1.0f) {
        float3 v_a     = heap_tex3d(table_word(tbl_A + 6304u)).SampleLevel(smp_65, float3(screen_uv, vol_z), 0.0f).xyz;
        float3 v_b     = heap_tex3d(table_word(tbl_A + 3200u)).SampleLevel(smp_65, float3(screen_uv, vol_z), 0.0f).xyz;
        float  x1216_0 = asfloat(raw_load1(rv_x1216, 0u));
        float  vlum    = max(9.9999998e-05f, dot(v_a, LUMA_W));
        float3 vnorm   = (v_b * 2.0f - 1.0f) * (1.73205078f * vlum);
        float3 vbase   = 0.886227548f * v_a;
        float3 v_ratio = v_a / vlum;
        float3 v_sh    = max(0.0f, vbase + 1.02332771f * (v_ratio * (vnorm.x * world_n.y + vnorm.y * world_n.z + vnorm.z * world_n.x)));
        float3 d_sh    = max(0.0f, vbase);
        sh_sky_diff = lerp(x1216_0 * d_sh, sh_sky_diff, vol_w_sm);
        sh_sky_norm = lerp(x1216_0 * v_sh, sh_sky_norm, vol_w_sm);
    }

    // DDGI / Voxel GI irradiance (with quad 2x2 bilateral filter)
    bool v2329_match = (v2329 == -1);
    float  albedo_gi = v2329_match ? 1.0f : asfloat(raw_load1(rv_x1536, 2008u));
    float3 gi_irrad  = float3(0.0f, 0.0f, 0.0f);
    if (!quad_all(v2329_match)) {
        float  bn    = heap_tex2da(table_word(tbl_A + 6144u)).Load(int4(int2(px & 63u), 0, 0)).x;
        float3 up_g  = (abs(world_n.z) < 0.99f) ? float3(0.0f, 0.0f, 1.0f) : float3(1.0f, 0.0f, 0.0f);
        float3 tg_ax = normalize(cross(up_g, world_n));
        float3 bt_ax = cross(world_n, tg_ax);
        float2 vw_xy = float2(dot(V, tg_ax), dot(V, bt_ax)) * r_lin;
        float3 nw_v  = normalize(float3(vw_xy, NdotV_raw));
        float  nw_l2 = dot(nw_v.xy, nw_v.xy);
        float2 rot_xy = (nw_l2 > 0.0f) ? float2(-nw_v.y * rsqrt(nw_l2), nw_v.x * rsqrt(nw_l2)) : float2(1.0f, 0.0f);

        uint  s_idx  = uint(mad(16.0f, min(frac(bn), asfloat(0x3f7fffffu)), float(frame_1520))) & 15u;
        float h_rad  = sqrt(0.0625f * (float(s_idx) + 0.5f));
        float h_phi  = frac(float(reversebits(s_idx)) * 2.3283064e-10f);
        float h_s    = sin(h_phi * 6.28318548f);
        float h_c    = cos(h_phi * 6.28318548f);
        float lx0    = h_rad * h_c;
        float ly0    = h_rad * (0.5f * (1.0f + nw_v.z)) * h_s + sqrt(max(0.0f, 1.0f - lx0 * lx0)) * mad(-0.5f, 1.0f + nw_v.z, 1.0f);
        float lz0    = sqrt(max(0.0f, mad(-ly0, ly0, 1.0f - lx0 * lx0)));
        float lx_rot = mad(lz0, nw_v.x, mad(lx0, rot_xy.x, -(ly0 * nw_v.z * rot_xy.y)));
        float ly_rot = mad(lz0, nw_v.y, mad(ly0, rot_xy.x * nw_v.z, lx0 * rot_xy.y));
        float lz_rot = max(0.0f, mad(ly0, mad(rot_xy.y, nw_v.x, -(rot_xy.x * nw_v.y)), lz0 * nw_v.z));
        float3 d_samp = normalize(bt_ax * (lx_rot * r_lin) + tg_ax * (ly_rot * r_lin) + world_n * lz_rot);
        float3 d_half = normalize(V - 2.0f * dot(V, d_samp) * d_samp);
        float2 uv_oct_s = oct_encode(d_half);

        uint   gi_fl52  = raw_load1(rv_y0, 52u) & 8191u;
        float  x1000    = asfloat(raw_load1(rv_x1536, 1000u));
        float2 x1360    = asfloat(raw_load2(rv_x1536, 1360u));
        uint   x1384    = raw_load1(rv_x1536, 1384u);
        uint2  x1416    = raw_load2(rv_x1536, 1416u);
        uint2  x1420    = raw_load2(rv_x1536, 1420u);
        uint   max_casc = raw_load1(rv_x1536, 1836u);

        float3 casc_p;
        {
            float4 c0 = asfloat(raw_load4(rv_x1536, 1200u));
            float  cz = asfloat(raw_load1(rv_x1536, 1292u));
            casc_p = float3(mad(c0.w, input.tc3.x, c0.x), mad(c0.w, input.tc3.y, c0.y), mad(cz, input.tc3.z, c0.z));
        }
        uint casc_idx = 0u;
        [loop]
        while (((max_casc - 1u) > casc_idx) && any(abs(casc_p) > 1.0f)) {
            casc_idx++;
            float4 cn  = asfloat(raw_load4(rv_x1536, 1200u + (casc_idx << 4u)));
            float  cnz = asfloat(raw_load1(rv_x1536, 1292u + (casc_idx << 4u)));
            casc_p = float3(mad(cn.w, input.tc3.x, cn.x), mad(cn.w, input.tc3.y, cn.y), mad(cnz, input.tc3.z, cn.z));
        }

        float4 gi_acc = float4(0.0f, 0.0f, 0.0f, 0.0f);
        if (all(abs(casc_p) < 1.0f)) {
            uint2 p_dims = raw_load2(rv_x1536, 1032u);
            float3 p_uvw  = casc_p * 0.5f + 0.5f;
            float3 grid_f = float3(p_uvw.xy * float(p_dims.x) - 0.5f, p_uvw.z * float(p_dims.y) - 0.5f);
            float3 grid_fr = float3(min(frac(grid_f.x), asfloat(0x3f7fffffu)),
                                    min(frac(grid_f.y), asfloat(0x3f7fffffu)),
                                    min(frac(grid_f.z), asfloat(0x3f7fffffu)));
            int3 grid_i = int3(floor(grid_f));

            uint chk_idx = frame_1520 + quad_lane;
            uint px_bit  = chk_idx & 1u;
            uint py_bit  = (chk_idx >> 1u) & 1u;
            int2 cell_xy = int2(grid_i.x + int(px_bit), grid_i.y + int(py_bit));
            float w_xy   = (px_bit != 0u ? grid_fr.x : (1.0f - grid_fr.x)) * (py_bit != 0u ? grid_fr.y : (1.0f - grid_fr.y));

            Buffer<float4> buf_x2880    = heap_buf(table_word(tbl_A + 2880u));
            Texture2D<float4> tex_x3360 = heap_tex2d(table_word(tbl_A + 3360u));
            Texture2D<float4> tex_probe = heap_tex2d(x1384);
            float4 c_ori = asfloat(raw_load4(rv_x1536, (casc_idx << 4u) + 1040u));
            float  c_oz  = asfloat(raw_load1(rv_x1536, (casc_idx << 4u) + 1132u));

            if ((cell_xy.x | cell_xy.y) >= 0) {
                uint  stride_p = x1416.x + 2u;
                float f_p_sz   = float(x1416.x);
                for (int b = 0; b < 2; ++b) {
                    int cz_i = grid_i.z + b;
                    if ((cell_xy.x | cell_xy.y | cz_i) < 0) continue;
                    if (cell_xy.x >= int(x1420.x) || cell_xy.y >= int(x1420.x) || cz_i >= int(x1420.y)) continue;
                    uint p_buf_idx = casc_idx * p_dims.x * p_dims.x * p_dims.y
                                   + uint(cell_xy.x) * (p_dims.x * p_dims.y)
                                   + uint(cell_xy.y) * p_dims.y
                                   + uint(cz_i);
                    uint p_word = asuint(buf_x2880.Load(min(p_buf_idx, 134217727u)).x);
                    if (p_word == 0xffffffffu || (((p_word >> 29u) & 1u) != 0u)) continue;

                    float3 cell_n = float3(
                        mad((float(cell_xy.x) + 0.5f) / float(p_dims.x), 2.0f, -1.0f),
                        mad((float(cell_xy.y) + 0.5f) / float(p_dims.x), 2.0f, -1.0f),
                        mad((float(cz_i)      + 0.5f) / float(p_dims.y), 2.0f, -1.0f)
                    );
                    float3 probe_wp = float3(mad(c_ori.w, cell_n.x, c_ori.x), mad(c_ori.w, cell_n.y, c_ori.y), mad(c_oz, cell_n.z, c_ori.z));
                    float3 to_p_w   = probe_wp - input.tc3.xyz;
                    float3 off_p    = (world_n - V) * x1000 - input.tc3.xyz + probe_wp;
                    float  dist_op  = length(off_p);
                    float2 uv_oct_d = oct_encode(-off_p / dist_op);

                    uint p_tile = p_word & 127u;
                    uint p_row  = (p_word >> 7u) & 1023u;
                    uint p_tag  = ((p_word >> 29u) & 4u) == 0u ? ((p_word >> 17u) & 4095u) : 8189u;
                    float u_base = float(1u + stride_p * p_tile);
                    float v_base = float(1u + stride_p * p_row);
                    float2 uv_g = x1360 * float2(mad(f_p_sz, uv_oct_d.x, u_base), mad(f_p_sz, uv_oct_d.y, v_base));
                    float2 uv_c = x1360 * float2(mad(f_p_sz, uv_oct_s.x, u_base), mad(f_p_sz, uv_oct_s.y, v_base));

                    float4 dist_g = tex_x3360.GatherRed(smp_65, uv_g);
                    float3 rad_s  = tex_probe.SampleLevel(smp_67, uv_c, 0.0f).xyz * x1216_8;
                    float2 g_fr   = float2(
                        min(frac(mad(f_p_sz, uv_oct_d.x, -0.5f)), asfloat(0x3f7fffffu)),
                        min(frac(mad(f_p_sz, uv_oct_d.y, -0.5f)), asfloat(0x3f7fffffu))
                    );
                    float4 vis_f = float4(max(0.0f, dist_g.x) >= dist_op ? 1.0f : 0.0f,
                                          max(0.0f, dist_g.y) >= dist_op ? 1.0f : 0.0f,
                                          max(0.0f, dist_g.z) >= dist_op ? 1.0f : 0.0f,
                                          max(0.0f, dist_g.w) >= dist_op ? 1.0f : 0.0f);
                    float vis_b = max(0.0f, lerp(lerp(vis_f.w, vis_f.z, g_fr.x), lerp(vis_f.x, vis_f.y, g_fr.x), g_fr.y));
                    float w_dir = vis_b * max(0.0f, dot(world_n, normalize(to_p_w)));
                    if (gi_fl52 != 8191u) {
                        w_dir = (gi_fl52 == 8190u) ? w_dir : (w_dir * (p_tag == gi_fl52 ? 1.0f : 0.0f));
                    } else {
                        w_dir *= (p_tag != 0u && p_tag != 8189u) ? b96_0.x : (1.0f - b96_0.x);
                    }
                    float w_sharpen = (w_dir < 0.2f) ? (24.9999981f * w_dir * w_dir * w_dir) : w_dir;
                    float w_final = w_xy * (b != 0 ? grid_fr.z : (1.0f - grid_fr.z)) * w_sharpen;
                    gi_acc += float4(rad_s * w_final, w_final);
                }
            }
        }
        float4 gi_q = quad_sum(gi_acc);
        float  gi_scale = albedo_gi * mad(-0.9f, alpha_cut, 1.0f);
        if (gi_q.w > 0.0f) gi_q.xyz /= gi_q.w;
        gi_irrad = gi_q.xyz * gi_scale;
    }

    if (!alive) discard;

    // Reflections + ambient composition + fog
    float3 refl_spec_in = gi_irrad;
    if (v2329_match) {
        float x1216_0 = asfloat(raw_load1(rv_x1216, 0u));
        refl_spec_in = heap_tex2d(table_word(tbl_A + 4928u)).SampleLevel(s5, screen_uv, 0.0f).xyz * x1216_0;
    }

    float3 r_desat  = lerp(refl_spec_in, dot(refl_spec_in, LUMA_W).xxx, desat);
    float3 amb_diff = (0.318309873f * brdf_lut.z) * (1.0f - env_fres_lut) * sh_sky_norm;
    float3 amb_spec = r_desat * env_fres_lut;

    if (!skip_tint && ((pf4 >> 1u) & 1u) != 0u) {
        RawView rv_x2912 = resolve_raw(tbl_A + 2912u);
        float4 t144 = asfloat(raw_load4(rv_x2912, 144u));
        float3 t164 = asfloat(raw_load3(rv_x2912, 164u));
        float  t24  = asfloat(raw_load1(rv_x2912, 24u));
        float3 tint_col = float3(asfloat(raw_load1(rv_x2912, 0u)), asfloat(raw_load2(rv_x2912, 4u)));
        float  tf = t24 * (saturate(world_n.z + t164.z) * mad(t144.z - t144.y, saturate(input.pos.w / t144.x), t144.y) * mad(t164.y - t164.x, exp2(t144.w * log2(saturate(1.0f - NdotV))), t164.x));
        amb_diff += tf * tint_col * amb_diff;
        amb_spec += tf * tint_col * amb_spec;
    }

    float3 tot_diff   = amb_diff + acc_diff;
    float3 lit_diff   = lerp(tot_diff, dot(tot_diff, LUMA_W).xxx, desat);
    float3 tot_spec   = amb_spec + acc_spec;
    float3 tot_tr     = (0.318309873f * sh_sky_diff) + acc_transm;

    float3 abs_t      = max(1e-6f, trans_col);
    float3 t_exp      = exp2((-1.44269502f * thick_fade) * abs_t);
    float3 tr_m       = mad(t_exp, mad(-env_fres_lut, spec_trans, 1.0f), -1.0f);
    float3 t_1        = mad(tr_m, spec_trans, 1.0f);
    float  one_m_ot   = 1.0f - one_m_trans;
    float3 t_out      = mad(t_1, one_m_ot, -1.0f);
    float3 tgt1_xyz   = mad(t_out, b_y0_0, 1.0f);
    float  tgt1_max   = max(tgt1_xyz.x, max(tgt1_xyz.y, tgt1_xyz.z));

    float4 x1872      = asfloat(raw_load4(rv_x1536, 1872u));
    float  x1872_k    = mad(x1872.z, saturate(mad(input.pos.w, x1872.x, x1872.y)), x1872.w);
    float3 diff_s_base = ((tot_tr * trans_diff_tint * (1.0f - t_exp)) / abs_t) * (one_m_ot * spec_trans);
    float3 spec_final  = mad(tot_spec * spec_trans, x1872_k, diff_s_base);
    float3 surf_final  = mad(lit_diff, one_m_trans, spec_final);
    float3 surf_lit    = mad(lit_diff * one_m_trans, one_minus_m * albedo_lit, spec_final);

    // Volumetric 3D fog lookup with IGN dither
    float2 x560 = asfloat(raw_load2(rv_x1536, 560u));
    float2 x592 = asfloat(raw_load2(rv_x1536, 592u));
    float4 v1173 = asfloat(v68);
    float2 v_fuv = input.pos.xy * v1173.zw;
    float2 v_ip  = float2(int2(v1173.xy * v_fuv)) + ign_jitter;
    float  vj0   = min(frac(mad(0.0671105608f, v_ip.x, 0.00583714992f * v_ip.y)), asfloat(0x3f7fffffu));
    float  vj1   = min(frac(mad(0.0671105608f, v_ip.y, 0.00583714992f * v_ip.x)), asfloat(0x3f7fffffu));
    float2 f_jit = float2(min(frac(52.9829178f * vj0), asfloat(0x3f7fffffu)),
                          min(frac(52.9829178f * vj1), asfloat(0x3f7fffffu))) * 2.0f - 1.0f;
    float2 fog_3d_uv = mad(x560, f_jit, v_fuv);
    float  fog_3d_z  = x592.x * log2(mad(x592.y, saturate(input.pos.w / x576.x), 1.0f));
    float3 f_in  = heap_tex3d(table_word(tbl_A + 4288u)).SampleLevel(smp_65, float3(fog_3d_uv, fog_3d_z), 0.0f).xyz;
    float3 f_tr  = heap_tex3d(table_word(tbl_A + 6240u)).SampleLevel(smp_65, float3(fog_3d_uv, fog_3d_z), 0.0f).xyz;
    float  f_d   = heap_tex2d(table_word(tbl_A + 6848u)).SampleLevel(s5, v_fuv, 0.0f).x;
    if (isfinite(f_d)) {
        float edge_w = saturate(10.0f * (abs(f_d - input.pos.w) / input.pos.w));
        float x1216_0 = asfloat(raw_load1(rv_x1216, 0u));
        float3 fb_in = heap_tex2d(table_word(tbl_A + 4608u)).SampleLevel(smp_65, v_fuv, 0.0f).xyz;
        float3 fb_tr = heap_tex2d(table_word(tbl_A + 6208u)).SampleLevel(smp_65, v_fuv, 0.0f).xyz * x1216_0;
        f_in = lerp(fb_in, f_in, edge_w);
        f_tr = lerp(fb_tr, f_tr, edge_w);
    }

    // Water / depth-stencil overlay blend
    float4 c8096_2944 = asfloat(raw_load4(rv_x8096, 2944u));
    if (c8096_2944.x > 0.0f && !skip_tint && (pf4 & 32772u) == 4u) {
        uint2 x900 = raw_load2(rv_x1696, 900u);
        uint2 c900 = min(uint2(px.x, px.y >> 4u), x900 - 1u);
        uint mbit  = 1u << (px.y & 15u);
        uint m_a   = asuint(heap_tex2d(table_word(tbl_A + 5728u)).Load(int3(c900, 0)).x) & mbit;
        uint m_b   = asuint(heap_tex2d(table_word(tbl_A + 3616u)).Load(int3(c900, 0)).x) & mbit;
        if ((m_a != 0u) == (m_b != 0u)) {
            float zw_d = max(9.9999998e-05f, c8096_2944.w - c8096_2944.z);
            float zw_k = saturate((input.pos.w - c8096_2944.z) / zw_d);
            float zw_a = c8096_2944.x * mad(c8096_2944.y - 1.0f, zw_k, 1.0f);
            f_in = lerp(f_in, float3(1.0f, 1.0f, 1.0f), zw_a);
            f_tr *= (1.0f - zw_a);
        }
    }

    float  x1216_4   = asfloat(raw_load1(rv_x1216, 4u));
    float3 out_0_rgb = x1216_4 * mad(b_y0_0 * surf_lit, f_in, -(f_tr * (b_y0_0 * t_out)));
    float  f_tr_luma = dot(f_tr, LUMA_W);
    float  surf_luma = dot(b_y0_0 * surf_final, LUMA_W);
    float  out_0_a   = x1216_4 * mad(max(f_in.x, max(f_in.y, f_in.z)), surf_luma, f_tr_luma * (1.0f - tgt1_max));

    output.target0 = float4(out_0_rgb, out_0_a);
    output.target1 = float4(tgt1_xyz, tgt1_max);
    return output;
}
