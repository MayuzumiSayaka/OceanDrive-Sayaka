// 19acd330dacc8f32, pixel (paired with mesh shaders 0a2ea81ca59d6510 / 29f7805ffefc2e63).
// Exact native SM 6.6 HLSL replacement:
// - Eliminates dead WaveReadLaneFirst/IsHelperLane on 0 and dead branch BB 10952.
// - Eliminates all 123 redundant t253 shift loads, duplicate t252 table loads, and
//   duplicate RawView/CBView buffer loads (hoisted to lowest common dominators + CSE).
// - Eliminates legacy_mul NaN/zero select bloat, FMax/FMin zero-sign select bloat,
//   v_med3_f32 expand bloat, v_cmp_class_f32 expand bloat, and f16 upper-16 VGPR packs.
// - Preserves exact ISG1/OSG1 signatures, interpolation modes, quad ops, and math.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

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

uint table_entry(uint tbl_base, uint byte_off) {
    return table_lists.Load(((tbl_base + byte_off) >> 5u) << 2u);
}

RawView make_cbv(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

RawView make_raw(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(word, SHIFT_MASK) << 2u);
    return v;
}

uint  cbv_load1(RawView v, uint off) { return v.buf.Load(v.base + off); }
uint2 cbv_load2(RawView v, uint off) { return v.buf.Load2(v.base + off); }
uint3 cbv_load3(RawView v, uint off) { return v.buf.Load3(v.base + off); }
uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(v.base + off); }

uint raw_addr_s(uint base, uint off) {
    return base + off;
}

uint  raw_load1_s(RawView v, uint off) { return v.buf.Load(raw_addr_s(v.base, off)); }
uint2 raw_load2_s(RawView v, uint off) { return v.buf.Load2(raw_addr_s(v.base, off)); }
uint3 raw_load3_s(RawView v, uint off) { return v.buf.Load3(raw_addr_s(v.base, off)); }
uint4 raw_load4_s(RawView v, uint off) { return v.buf.Load4(raw_addr_s(v.base, off)); }

Texture2D<float4> heap_tex2d(uint idx) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(idx, VIEW_TITLE_LIMIT)];
    return r;
}

Texture2D<float4> heap_tex2d_nu(uint idx) {
    Texture2D<float4> r = ResourceDescriptorHeap[NonUniformResourceIndex(min(idx, VIEW_TITLE_LIMIT))];
    return r;
}

Texture2DArray<float4> heap_tex2darr(uint idx) {
    Texture2DArray<float4> r = ResourceDescriptorHeap[min(idx, VIEW_TITLE_LIMIT)];
    return r;
}

float max_zero(float x) { return x > 0.0f ? x : 0.0f; }
float quant_f16(float x) { return f16tof32(f32tof16(x)); }
float frac_lt1(float x) { float f = frac(x); return f >= 1.0f ? asfloat(0x3f7fffffu) : f; }
float sin_exact(float x, float turns) { return abs(turns) == 0.5f ? 0.0f : sin(x); }
float cos_exact(float x, float turns) { return abs(turns) == 0.25f ? 0.0f : cos(x); }
float fix_inf_sign(float x) { return isinf(x) ? abs(x) : x; }
float sign_sqrt_abs(float x) { return asfloat((asuint(x) & 0x80000000u) | asuint(sqrt(abs(x)))); }

void voronoi_cell(float2 uv, out uint out_x, out uint out_y) {
    float2 fl = floor(uv);
    float2 fr = float2(frac_lt1(uv.x), frac_lt1(uv.y));
    float best_d2 = 1.0f;
    uint best_x = 0u, best_y = 0u;
    [loop]
    for (int dy = -1; dy <= 1; ++dy) {
        uint cy = uint(float(dy) + fl.y);
        uint hy = (12616645u * (cy & 0xffffffu)) + 1013904223u;
        uint hy_m = 12616645u * (hy & 0xffffffu);
        float off_y = (dy == 0) ? (-0.0f - fr.y) : (float(dy) - fr.y);
        [loop]
        for (int dx = -1; dx <= 1; ++dx) {
            uint cx = uint(float(dx) + fl.x);
            uint hx = (12616645u * (cx & 0xffffffu)) + 1013904223u;
            uint seed = hy_m + hx;
            uint p1 = (12616645u * (seed & 0xffffffu)) + hy;
            uint x1 = (p1 >> 12u) ^ p1;
            uint p2 = (12616645u * (x1 & 0xffffffu)) + ((seed >> 12u) ^ seed);
            uint p3 = (12616645u * (p2 & 0xffffffu)) + x1;
            float off_x = (dx == 0) ? (-0.0f - fr.x) : (float(dx) - fr.x);
            float rx = mad(5.9604645e-08f, float((16777215u & p2) ^ (p2 >> 12u)), off_x);
            float ry = mad(5.9604645e-08f, float((16777215u & p3) ^ (p3 >> 12u)), off_y);
            float d2 = mad(rx, rx, (ry * ry));
            if (d2 <= best_d2) {
                best_d2 = d2;
                best_x = cx;
                best_y = cy;
            }
        }
    }
    out_x = best_x;
    out_y = best_y;
}

void rain_ripple(float2 uv, float thresh, float density2, uint2 k_1660, out float out_a, out float out_nz, out float out_nx, out float out_ny) {
    uint cx, cy;
    voronoi_cell(uv, cx, cy);
    uint h0 = (12616645u * (cy & 0xffffffu)) + 1013904223u;
    uint h1 = ((h0 & 0xffffffu) * 4910730u) + ((12616645u * (cx & 0xffffffu)) + 1013904223u);
    uint h2 = h1 & 0xffffffu;
    uint h3 = (h2 * 4910730u) + h0;
    uint h4 = (h2 * (h3 & 0xffffffu)) + 3125472906u;
    uint h5 = (h3 >> 12u) ^ h3;
    uint h6 = (h4 >> 12u) ^ h4;
    uint h7 = h6 & 0xffffffu;
    uint h8 = ((h5 & 0xffffffu) * h7) + ((h1 >> 12u) ^ h1);
    uint h9 = h8 & 0xffffffu;
    uint h10 = (h9 * h7) + h5;
    if ((5.9604645e-08f * float(16777215u & h8)) < thresh) {
        float p0 = asfloat(k_1660.x);
        float r_u = 5.9604645e-08f * float(16777215u & h10);
        float r_w = mad(p0, saturate(asfloat(k_1660.y) * density2), (1.0f - p0));
        float ang_i = float(16777215u & ((h9 * (h10 & 0xffffffu)) + h6));
        float z_raw = mad((-0.0f - r_u), r_w, 1.0f);
        float denom = mad((r_u * r_w), (-1.0f + sqrt(mad(density2, density2, (-0.0f - min(0.0037408713f, ((density2 * density2) * 0.5f)))))), 1.0f);
        float inv_d = 1.0f / denom;
        float ang_t = mad(5.9604645e-08f, ang_i, (-0.0f - trunc(5.9604645e-08f * ang_i)));
        float turns = (ang_t == 0.0f) ? ang_t : (ang_t - round(ang_t));
        float rad = turns * 6.2831855f;
        float sin_p = sqrt(saturate((((-0.0f - z_raw) * inv_d) + 1.0f)));
        out_a = 1.0f;
        out_nz = sqrt(saturate(z_raw * inv_d));
        out_nx = cos_exact(rad, turns) * sin_p;
        out_ny = sin_exact(rad, turns) * sin_p;
    } else {
        out_a = 0.0f;
        out_nz = 1.0f;
        out_nx = 0.0f;
        out_ny = 0.0f;
    }
}

struct DecalLayerState {
    float c0, c1, c2, c3;
    float ov_g, ov_b, ov_r;
    float ox, oy, oz, ow;
    float eb, er, eg;
    float ns, w_s64, w_gate;
};

void eval_decal_layer(
    RawView rv_5c0, uint layer_word, bool is_layer2,
    SamplerState s71, SamplerState s64,
    float v_33, float v_35, float v_37, float v_39,
    float v_55, float v_57, float v_59, float v_61,
    float v_391, inout DecalLayerState s
) {
    if (layer_word == 0u) return;
    uint base = layer_word * 64u;
    uint4 hdr = raw_load4_s(rv_5c0, base);
    uint tag = hdr.x & 255u;
    bool t_gt2 = tag > 2u;
    bool t_gt3 = (tag > 3u) && t_gt2;
    bool t_eq1 = (tag == 1u) && !t_gt2;
    float bu = t_gt2 ? (t_gt3 ? v_55 : v_59) : (t_eq1 ? v_33 : v_37);
    float bv = t_gt2 ? (t_gt3 ? v_57 : v_61) : (t_eq1 ? v_35 : v_39);
    float u = mad(bu, f16tof32(hdr.z), mad(bv, f16tof32(hdr.z >> 16u), f16tof32(hdr.y)));
    float v = mad(bu, f16tof32(hdr.w), mad(bv, f16tof32(hdr.w >> 16u), f16tof32(hdr.y >> 16u)));
    if (!(0.0f < u && u < 1.0f && 0.0f < v && v < 1.0f)) return;

    uint2 texs = raw_load2_s(rv_5c0, base + 36u);
    uint tex1 = texs.x;
    uint tex2 = texs.y;
    float cur_alpha = 0.0f;
    float w_s64 = s.w_s64;
    if (tex1 != 0u) {
        uint u32 = raw_load1_s(rv_5c0, base + 32u);
        float4 t1 = heap_tex2d_nu(tex1 & 0x07ffffffu).Sample(s71, float2(u, v));
        float k48 = asfloat(raw_load1_s(rv_5c0, base + 48u));
        float d0, d1, d2, d3, e0, e1, e2, ea;
        if ((0.0f < k48) || (0.0f > k48)) {
            uint4 blk = raw_load4_s(rv_5c0, base + 16u);
            float t1x = 0.003921569f * t1.x;
            float t1y = 0.003921569f * t1.y;
            float t1z = 0.003921569f * t1.z;
            float ky_a = 0.003921569f * float(blk.y >> 24u);
            float kz_a = 0.003921569f * float(blk.z >> 24u);
            float kw_a = 0.003921569f * float(blk.w >> 24u);
            float y0 = t1y * float(blk.z & 255u);
            float y1 = t1y * float((blk.z >> 8u) & 255u);
            float y2 = t1y * float((blk.z >> 16u) & 255u);
            float x0 = (t1x * float(blk.y & 255u)) * ky_a;
            float x1 = (t1x * float((blk.y >> 8u) & 255u)) * ky_a;
            float x2 = (t1x * float((blk.y >> 16u) & 255u)) * ky_a;
            float z0 = t1z * float(blk.w & 255u);
            float z1 = t1z * float((blk.w >> 8u) & 255u);
            float z2 = t1z * float((blk.w >> 16u) & 255u);
            float m0 = 0.003921569f * float(u32 & 255u);
            float m1 = 0.003921569f * float((u32 >> 8u) & 255u);
            float m2 = 0.003921569f * float((u32 >> 16u) & 255u);
            float ky_x = ky_a * t1.x;
            float bx = mad(float((blk.x >> 16u) & 255u), (kw_a * t1.z), mad(float((blk.x >> 8u) & 255u), (kz_a * t1.y), (float(blk.x & 255u) * ky_x)));
            float sc = s.oz * s.ns;
            float scw = sc * t1.w;
            d0 = scw * mad(m2, (z1 * kw_a), mad(m1, (y1 * kz_a), (m0 * x1)));
            d1 = scw * mad(m2, (z0 * kw_a), mad(m1, (y0 * kz_a), (m0 * x0)));
            d2 = (0.003921569f * sc) * (t1.w * bx);
            d3 = scw * mad(m2, (z2 * kw_a), mad(m1, (y2 * kz_a), (m0 * x2)));
            e0 = saturate(mad(z0, kw_a, mad(y0, kz_a, x0)) * t1.w);
            e1 = saturate(mad(z1, kw_a, mad(y1, kz_a, x1)) * t1.w);
            e2 = saturate(mad(z2, kw_a, mad(y2, kz_a, x2)) * t1.w);
            ea = saturate(mad(kw_a, t1.z, mad(kz_a, t1.y, ky_x)) * t1.w);
        } else {
            uint k16 = raw_load1_s(rv_5c0, base + 16u);
            float wx = t1.x * t1.w, wy = t1.y * t1.w, wz = t1.z * t1.w;
            float m0 = 0.003921569f * float(u32 & 255u);
            d0 = m0 * wy;
            d1 = m0 * wx;
            d2 = (0.003921569f * t1.w) * float(k16 & 255u);
            d3 = m0 * wz;
            e0 = wx; e1 = wy; e2 = wz; ea = t1.w;
        }
        s.c0 += d0; s.c1 += d1; s.c2 += d2; s.c3 += d3;
        cur_alpha = ea;
        float one_m_a = 1.0f - ea;
        uint flag = (hdr.x << 16u) >> 24u;
        if (flag > 1u) { s.oy *= one_m_a; s.ow *= one_m_a; }
        float rem = ((1.0f - s.oy) - s.ow) * s.w_gate;
        w_s64 = rem;
        s.w_s64 = rem;
        s.w_gate = (flag != 0u) ? one_m_a : 1.0f;
        if (flag > 2u) s.ox *= one_m_a;
        s.oz = (flag == 0u) ? rem : (rem * one_m_a);
        s.eb = mad(ea * e2, rem, s.eb);
        s.er = mad(ea * e0, rem, s.er);
        s.eg = mad(ea * e1, rem, s.eg);
        float ns_base = is_layer2 ? (one_m_a * s.ns) : 1.0f;
        s.ns = (flag == 0u) ? (ns_base * one_m_a) : ns_base;
    }
    if (tex2 != 0u) {
        float4 t2 = heap_tex2d_nu(tex2 & 0x07ffffffu).Sample(s64, float2(u, v));
        float w = ((tex1 != 0u) ? cur_alpha : t2.w) * w_s64;
        s.ov_g = mad(w, t2.y, s.ov_g);
        s.ov_b = mad(w, (t2.z - s.ov_b), s.ov_b);
        s.ov_r = mad(w, t2.x, s.ov_r);
    }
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
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float4 target2 : SV_Target2;
    float4 target3 : SV_Target3;
    float2 target4 : SV_Target4;
    float4 target5 : SV_Target5;
};

PSOutput main(PSInput stage_input) {
    PSOutput stage_output = (PSOutput)0;
    uint tbl_A = ud[2].x;
    uint tbl_B = ud[2].y;
    uint tbl_C = ud[2].z;
    uint mat_off = ud[3].z;
    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s67 = SamplerDescriptorHeap[67];
    SamplerState s71 = SamplerDescriptorHeap[71];
    SamplerState s75 = SamplerDescriptorHeap[75];

    float v_542 = 0.0f;
    float v_543 = 0.0f;
    float v_661 = 0.0f;
    float v_662 = 0.0f;
    float v_666 = 0.0f;
    float v_667 = 0.0f;
    uint v_892 = 0u;
    float v_998 = 0.0f;
    float v_999 = 0.0f;
    float v_1000 = 0.0f;
    float v_1017 = 0.0f;
    float v_1018 = 0.0f;
    float v_1019 = 0.0f;
    float v_1311 = 0.0f;
    float v_1312 = 0.0f;
    float v_1313 = 0.0f;
    float v_1367 = 0.0f;
    float v_1368 = 0.0f;
    float v_1534 = 0.0f;
    float v_1580 = 0.0f;
    float v_1581 = 0.0f;
    float v_1719 = 0.0f;
    float v_1720 = 0.0f;
    float v_1722 = 0.0f;
    float v_1723 = 0.0f;
    float v_1726 = 0.0f;
    float v_1727 = 0.0f;
    float v_1729 = 0.0f;
    float v_1730 = 0.0f;
    float v_2545 = 0.0f;
    float v_2546 = 0.0f;
    float v_2547 = 0.0f;
    float v_2548 = 0.0f;
    uint v_2549 = 0u;
    float v_2553 = 0.0f;
    float v_2554 = 0.0f;
    float v_2555 = 0.0f;
    float v_2556 = 0.0f;
    float v_2601 = 0.0f;
    float v_2602 = 0.0f;
    float v_2603 = 0.0f;
    float v_2604 = 0.0f;
    uint v_2605 = 0u;
    float v_2606 = 0.0f;
    float v_2610 = 0.0f;
    float v_2611 = 0.0f;
    float v_2612 = 0.0f;
    float v_2613 = 0.0f;
    float v_2614 = 0.0f;
    float v_2617 = 0.0f;
    float v_2618 = 0.0f;
    float v_2619 = 0.0f;
    float v_2620 = 0.0f;
    float v_2621 = 0.0f;
    float v_2622 = 0.0f;
    float v_2626 = 0.0f;
    float v_2627 = 0.0f;
    float v_2628 = 0.0f;
    float v_2629 = 0.0f;
    float v_2630 = 0.0f;
    float v_2908 = 0.0f;
    float v_2912 = 0.0f;
    float v_2913 = 0.0f;
    float v_2914 = 0.0f;
    float v_2915 = 0.0f;
    float v_2918 = 0.0f;
    float v_2922 = 0.0f;
    float v_2923 = 0.0f;
    float v_2924 = 0.0f;
    float v_2925 = 0.0f;
    float v_3367 = 0.0f;
    float v_3368 = 0.0f;
    float v_3369 = 0.0f;
    float v_3370 = 0.0f;
    float v_3371 = 0.0f;
    float v_3372 = 0.0f;
    float v_3373 = 0.0f;
    float v_3374 = 0.0f;
    float v_3375 = 0.0f;
    float v_3376 = 0.0f;
    float v_3453 = 0.0f;
    float v_3454 = 0.0f;
    float v_3455 = 0.0f;
    float v_3456 = 0.0f;
    float v_3457 = 0.0f;
    float v_3458 = 0.0f;
    float v_3459 = 0.0f;
    float v_3460 = 0.0f;
    float v_3534 = 0.0f;
    float v_3535 = 0.0f;
    float v_3536 = 0.0f;
    float v_3537 = 0.0f;
    float v_3538 = 0.0f;
    float v_3539 = 0.0f;
    float v_3541 = 0.0f;
    float v_3542 = 0.0f;
    float v_3543 = 0.0f;
    float v_3544 = 0.0f;
    float v_3545 = 0.0f;
    float v_3546 = 0.0f;
    float v_3547 = 0.0f;
    float v_3548 = 0.0f;
    float v_3549 = 0.0f;
    float v_3550 = 0.0f;
    float v_3551 = 0.0f;
    float v_3609 = 0.0f;
    float v_3610 = 0.0f;
    float v_3611 = 0.0f;
    float v_3612 = 0.0f;
    float v_3613 = 0.0f;
    float v_3614 = 0.0f;
    float v_3615 = 0.0f;
    float v_3616 = 0.0f;
    float v_3617 = 0.0f;
    float v_3621 = 0.0f;
    float v_3622 = 0.0f;
    float v_3623 = 0.0f;
    float v_3624 = 0.0f;
    float v_3625 = 0.0f;
    float v_3626 = 0.0f;
    float v_3627 = 0.0f;
    float v_3628 = 0.0f;
    float v_3629 = 0.0f;
    float v_3630 = 0.0f;
    float v_3631 = 0.0f;
    float v_3638 = 0.0f;
    float v_3639 = 0.0f;
    float v_3640 = 0.0f;
    float v_3641 = 0.0f;
    float v_3642 = 0.0f;
    float v_3643 = 0.0f;
    float v_3644 = 0.0f;
    float v_3645 = 0.0f;
    float v_3646 = 0.0f;
    float v_3650 = 0.0f;
    float v_3651 = 0.0f;
    float v_3652 = 0.0f;
    float v_3653 = 0.0f;
    float v_3654 = 0.0f;
    float v_3655 = 0.0f;
    float v_3656 = 0.0f;
    float v_3657 = 0.0f;
    float v_3658 = 0.0f;
    float v_3659 = 0.0f;
    float v_3660 = 0.0f;
    float v_4116 = 0.0f;
    float v_4117 = 0.0f;
    float v_4118 = 0.0f;
    float v_4119 = 0.0f;
    float v_4120 = 0.0f;
    float v_4121 = 0.0f;
    float v_4122 = 0.0f;
    float v_4123 = 0.0f;
    float v_4200 = 0.0f;
    float v_4201 = 0.0f;
    float v_4202 = 0.0f;
    float v_4203 = 0.0f;
    float v_4204 = 0.0f;
    float v_4205 = 0.0f;
    float v_4206 = 0.0f;
    float v_4207 = 0.0f;
    float v_4309 = 0.0f;
    float v_4310 = 0.0f;
    float v_4311 = 0.0f;
    float v_4312 = 0.0f;
    float v_4313 = 0.0f;
    float v_4315 = 0.0f;
    float v_4319 = 0.0f;
    float v_4320 = 0.0f;
    float v_4321 = 0.0f;
    float v_4322 = 0.0f;
    float v_4323 = 0.0f;
    float v_4324 = 0.0f;
    float v_4325 = 0.0f;
    float v_4326 = 0.0f;
    float v_4381 = 0.0f;
    float v_4382 = 0.0f;
    float v_4383 = 0.0f;
    float v_4384 = 0.0f;
    float v_4385 = 0.0f;
    float v_4386 = 0.0f;
    float v_4387 = 0.0f;
    float v_4393 = 0.0f;
    float v_4394 = 0.0f;
    float v_4395 = 0.0f;
    float v_4396 = 0.0f;
    float v_4397 = 0.0f;
    float v_4398 = 0.0f;
    float v_4399 = 0.0f;
    float v_4400 = 0.0f;
    float v_4402 = 0.0f;
    float v_4403 = 0.0f;
    float v_4404 = 0.0f;
    float v_4405 = 0.0f;
    float v_4406 = 0.0f;
    float v_4407 = 0.0f;
    float v_4408 = 0.0f;
    float v_4415 = 0.0f;
    float v_4416 = 0.0f;
    float v_4417 = 0.0f;
    float v_4418 = 0.0f;
    float v_4419 = 0.0f;
    float v_4420 = 0.0f;
    float v_4421 = 0.0f;
    float v_4422 = 0.0f;
    float v_4613 = 0.0f;
    float v_4614 = 0.0f;
    float v_4616 = 0.0f;
    float v_4619 = 0.0f;
    float v_4620 = 0.0f;
    float v_4621 = 0.0f;
    float v_4622 = 0.0f;
    float v_4751 = 0.0f;
    float v_4752 = 0.0f;
    float v_4754 = 0.0f;
    float v_4755 = 0.0f;
    float v_4756 = 0.0f;
    float v_4757 = 0.0f;
    float v_4852 = 0.0f;
    float v_5012 = 0.0f;
    float v_5170 = 0.0f;
    float v_5171 = 0.0f;
    float v_5172 = 0.0f;
    float v_5173 = 0.0f;
    float v_5174 = 0.0f;
    float v_5175 = 0.0f;
    float v_5176 = 0.0f;
    float v_5177 = 0.0f;
    float v_5255 = 0.0f;
    float v_5316 = 0.0f;
    float v_5317 = 0.0f;
    float v_5318 = 0.0f;
    float v_5319 = 0.0f;
    uint v_5450 = 0u;
    float v_5451 = 0.0f;
    float v_5452 = 0.0f;
    float v_5453 = 0.0f;
    float v_5454 = 0.0f;
    float v_5513 = 0.0f;
    float v_5514 = 0.0f;
    float v_5515 = 0.0f;
    float v_5516 = 0.0f;
    float v_5544 = 0.0f;
    float v_5545 = 0.0f;
    float v_5546 = 0.0f;
    float v_5547 = 0.0f;
    float v_5548 = 0.0f;
    float v_5640 = 0.0f;
    float v_5641 = 0.0f;
    float v_5642 = 0.0f;
    float v_5643 = 0.0f;
    float v_5713 = 0.0f;
    float v_5775 = 0.0f;
    float v_5815 = 0.0f;
    float v_5881 = 0.0f;
    float v_6085 = 0.0f;
    uint v_6086 = 0u;
    float v_6087 = 0.0f;
    float v_6088 = 0.0f;
    float v_6089 = 0.0f;
    float v_6090 = 0.0f;
    float v_6118 = 0.0f;
    uint v_6119 = 0u;
    uint v_6120 = 0u;
    float v_6121 = 0.0f;
    float v_6218 = 0.0f;
    float v_6219 = 0.0f;
    float v_6431 = 0.0f;
    float v_6530 = 0.0f;
    float v_6531 = 0.0f;
    float v_6532 = 0.0f;
    float v_6533 = 0.0f;
    uint v_6534 = 0u;
    float v_6535 = 0.0f;
    float v_6536 = 0.0f;
    float v_6537 = 0.0f;
    float v_6570 = 0.0f;
    float v_6637 = 0.0f;
    uint v_6638 = 0u;
    float v_6660 = 0.0f;
    float v_6661 = 0.0f;
    float v_6662 = 0.0f;
    float v_6663 = 0.0f;
    float v_6664 = 0.0f;
    float v_6665 = 0.0f;
    float v_6666 = 0.0f;
    float v_6667 = 0.0f;
    float v_6668 = 0.0f;
    uint v_6669 = 0u;
    float v_6670 = 0.0f;
    float v_6671 = 0.0f;
    float v_6672 = 0.0f;
    float v_6673 = 0.0f;
    uint v_6674 = 0u;
    float v_6675 = 0.0f;
    float v_6676 = 0.0f;
    float v_6677 = 0.0f;
    float v_6678 = 0.0f;
    float v_6679 = 0.0f;
    float v_6680 = 0.0f;
    float v_6681 = 0.0f;
    float v_6682 = 0.0f;
    float v_6683 = 0.0f;
    float v_6684 = 0.0f;
    uint v_6685 = 0u;
    float v_6686 = 0.0f;
    float v_6687 = 0.0f;
    float v_6688 = 0.0f;
    float v_6689 = 0.0f;
    float v_6690 = 0.0f;
    float v_6691 = 0.0f;
    float v_6692 = 0.0f;
    uint v_6693 = 0u;
    float v_6952 = 0.0f;
    float v_6953 = 0.0f;
    float v_6954 = 0.0f;
    float v_6955 = 0.0f;
    float v_7164 = 0.0f;
    float v_7165 = 0.0f;
    float v_7166 = 0.0f;
    float v_7167 = 0.0f;
    float v_7232 = 0.0f;
    float v_7233 = 0.0f;
    float v_7310 = 0.0f;
    float v_7311 = 0.0f;
    float v_7832 = 0.0f;
    float v_7833 = 0.0f;
    float v_7834 = 0.0f;
    float v_7835 = 0.0f;
    float v_7836 = 0.0f;
    float v_7837 = 0.0f;
    float v_7838 = 0.0f;
    float v_7839 = 0.0f;
    float v_7840 = 0.0f;
    float v_7841 = 0.0f;
    float v_7842 = 0.0f;
    float v_7843 = 0.0f;
    float v_7844 = 0.0f;
    float v_7845 = 0.0f;
    float v_7846 = 0.0f;
    float v_7847 = 0.0f;
    uint v_7923 = 0u;
    float v_8123 = 0.0f;
    float v_8255 = 0.0f;
    float v_8256 = 0.0f;
    float v_8257 = 0.0f;
    float v_8258 = 0.0f;
    float v_8259 = 0.0f;
    float v_8260 = 0.0f;
    float v_8261 = 0.0f;
    float v_8262 = 0.0f;
    float v_8263 = 0.0f;
    float v_8264 = 0.0f;
    float v_8265 = 0.0f;
    float v_8266 = 0.0f;
    uint v_8267 = 0u;
    float v_8271 = 0.0f;
    float v_8272 = 0.0f;
    float v_8273 = 0.0f;
    float v_8274 = 0.0f;
    float v_8275 = 0.0f;
    float v_8276 = 0.0f;
    float v_8277 = 0.0f;
    float v_8278 = 0.0f;
    float v_8279 = 0.0f;
    float v_8280 = 0.0f;
    float v_8281 = 0.0f;
    float v_8282 = 0.0f;
    float v_8283 = 0.0f;
    float v_8284 = 0.0f;
    float v_8285 = 0.0f;
    float v_8286 = 0.0f;
    float v_8287 = 0.0f;
    float v_8288 = 0.0f;
    float v_8289 = 0.0f;
    float v_8290 = 0.0f;
    uint v_8291 = 0u;
    uint v_8352 = 0u;
    float v_8353 = 0.0f;
    float v_8354 = 0.0f;
    uint v_8355 = 0u;
    uint v_8358 = 0u;
    float v_8359 = 0.0f;
    float v_8360 = 0.0f;
    uint v_8361 = 0u;
    float v_8439 = 0.0f;
    float v_9088 = 0.0f;
    float v_9089 = 0.0f;
    uint v_9090 = 0u;
    float v_9091 = 0.0f;
    uint v_9092 = 0u;
    float v_9093 = 0.0f;
    float v_9094 = 0.0f;
    float v_9095 = 0.0f;
    float v_9097 = 0.0f;
    float v_9098 = 0.0f;
    float v_9099 = 0.0f;
    float v_9100 = 0.0f;
    float v_9101 = 0.0f;
    float v_9102 = 0.0f;
    float v_9103 = 0.0f;
    float v_9104 = 0.0f;
    float v_9105 = 0.0f;
    float v_9106 = 0.0f;
    float v_9675 = 0.0f;
    float v_9676 = 0.0f;
    float v_9677 = 0.0f;
    float v_9678 = 0.0f;
    float v_10209 = 0.0f;
    float v_10210 = 0.0f;
    float v_10211 = 0.0f;
    float v_10212 = 0.0f;
    float v_10244 = 0.0f;
    float v_10245 = 0.0f;
    float v_10246 = 0.0f;
    float v_10247 = 0.0f;
    float v_10263 = 0.0f;
    float v_10264 = 0.0f;
    float v_10265 = 0.0f;
    uint v_10266 = 0u;
    float v_10323 = 0.0f;
    float v_10324 = 0.0f;
    float v_10325 = 0.0f;
    float v_10327 = 0.0f;
    float v_10328 = 0.0f;
    float v_10329 = 0.0f;
    uint v_10470 = 0u;
    float v_10471 = 0.0f;
    float v_10472 = 0.0f;
    float v_10473 = 0.0f;
    float v_10706 = 0.0f;
    uint v_10969 = 0u;
    float v_10970 = 0.0f;
    uint v_10971 = 0u;
    uint v_10972 = 0u;
    uint v_10973 = 0u;
    uint v_10974 = 0u;
    uint v_10975 = 0u;
    uint v_10976 = 0u;
    float v_11058 = 0.0f;
    float v_11059 = 0.0f;
    float v_11137 = 0.0f;
    float v_11139 = 0.0f;
    float v_11140 = 0.0f;
    float v_11211 = 0.0f;
    float v_11346 = 0.0f;
    uint v_11347 = 0u;
    float v_11369 = 0.0f;
    uint v_11370 = 0u;
    float v_11534 = 0.0f;
    uint v_11535 = 0u;
    float v_11536 = 0.0f;
    float v_11537 = 0.0f;
    float v_11538 = 0.0f;
    float v_11539 = 0.0f;
    float v_11540 = 0.0f;
    float v_11541 = 0.0f;
    float v_11542 = 0.0f;
    float v_11543 = 0.0f;
    float v_11544 = 0.0f;
    uint v_11545 = 0u;
    uint v_11694 = 0u;
    float v_11695 = 0.0f;
    float v_11696 = 0.0f;
    float v_11697 = 0.0f;
    float v_11698 = 0.0f;
    float v_11699 = 0.0f;
    float v_11700 = 0.0f;
    float v_11701 = 0.0f;
    uint v_11702 = 0u;
    uint v_11781 = 0u;
    float v_11782 = 0.0f;
    float v_11783 = 0.0f;
    float v_11784 = 0.0f;
    float v_11785 = 0.0f;
    float v_11786 = 0.0f;
    float v_11787 = 0.0f;
    uint v_11788 = 0u;
    float v_11789 = 0.0f;
    uint v_11790 = 0u;
    float v_11791 = 0.0f;
    uint v_11794 = 0u;
    uint v_11795 = 0u;
    float v_11796 = 0.0f;
    float v_11797 = 0.0f;
    float v_11798 = 0.0f;
    float v_11799 = 0.0f;
    float v_11800 = 0.0f;
    float v_11801 = 0.0f;
    float v_11802 = 0.0f;
    uint v_11803 = 0u;
    float v_11804 = 0.0f;
    uint v_11932 = 0u;
    uint v_11933 = 0u;
    float v_11934 = 0.0f;
    float v_11935 = 0.0f;
    float v_11936 = 0.0f;
    float v_11937 = 0.0f;
    float v_11938 = 0.0f;
    float v_11939 = 0.0f;
    float v_11940 = 0.0f;
    float v_11941 = 0.0f;
    uint v_11942 = 0u;
    float v_11943 = 0.0f;
    uint v_12044 = 0u;
    uint v_12045 = 0u;
    float v_12046 = 0.0f;
    float v_12047 = 0.0f;
    float v_12048 = 0.0f;
    float v_12049 = 0.0f;
    float v_12050 = 0.0f;
    float v_12051 = 0.0f;
    float v_12052 = 0.0f;
    uint v_12053 = 0u;
    uint v_12279 = 0u;
    uint v_12280 = 0u;
    float v_12281 = 0.0f;
    float v_12282 = 0.0f;
    float v_12283 = 0.0f;
    float v_12284 = 0.0f;
    float v_12285 = 0.0f;
    float v_12286 = 0.0f;
    uint v_12287 = 0u;
    float v_12288 = 0.0f;
    uint v_12495 = 0u;
    float v_12496 = 0.0f;
    float v_12497 = 0.0f;
    float v_12498 = 0.0f;
    float v_12499 = 0.0f;
    uint v_12500 = 0u;
    float v_12501 = 0.0f;
    uint v_12812 = 0u;
    float v_12813 = 0.0f;
    float v_12814 = 0.0f;
    float v_12815 = 0.0f;
    float v_12816 = 0.0f;
    float v_12817 = 0.0f;
    float v_12818 = 0.0f;
    float v_12819 = 0.0f;
    float v_12820 = 0.0f;
    uint v_12821 = 0u;
    uint v_12822 = 0u;
    float v_12823 = 0.0f;
    uint v_12824 = 0u;
    float v_12825 = 0.0f;
    float v_12999 = 0.0f;
    float v_13000 = 0.0f;
    float v_13001 = 0.0f;
    float v_13002 = 0.0f;
    float v_13003 = 0.0f;
    float v_13004 = 0.0f;
    uint v_13005 = 0u;
    float v_13344 = 0.0f;
    float v_13345 = 0.0f;
    float v_13346 = 0.0f;
    float v_13347 = 0.0f;
    float v_13348 = 0.0f;
    uint v_13349 = 0u;
    float v_13350 = 0.0f;
    float v_13351 = 0.0f;
    float v_14077 = 0.0f;
    float v_14078 = 0.0f;
    uint v_14079 = 0u;
    uint v_14080 = 0u;
    float v_14081 = 0.0f;
    float v_14082 = 0.0f;
    uint v_14083 = 0u;
    float v_14193 = 0.0f;
    float v_14194 = 0.0f;
    float v_14195 = 0.0f;
    float v_14196 = 0.0f;
    float v_14197 = 0.0f;
    uint v_14198 = 0u;
    uint v_14515 = 0u;
    float v_14516 = 0.0f;
    float v_14517 = 0.0f;
    float v_14518 = 0.0f;
    uint v_14519 = 0u;
    float v_14520 = 0.0f;
    float v_15051 = 0.0f;
    float v_15052 = 0.0f;
    float v_15053 = 0.0f;
    uint v_15054 = 0u;
    float v_15055 = 0.0f;
    float v_15060 = 0.0f;
    float v_15061 = 0.0f;
    uint v_15062 = 0u;
    float v_15063 = 0.0f;
    float v_15064 = 0.0f;
    float v_15067 = 0.0f;
    float v_15068 = 0.0f;
    float v_15069 = 0.0f;
    uint v_15070 = 0u;
    float v_15071 = 0.0f;
    float v_15074 = 0.0f;
    float v_15075 = 0.0f;
    float v_15076 = 0.0f;
    float v_15077 = 0.0f;
    uint v_15078 = 0u;
    float v_15079 = 0.0f;
    uint v_15083 = 0u;
    float v_15084 = 0.0f;
    float v_15085 = 0.0f;
    float v_15086 = 0.0f;
    uint v_15087 = 0u;
    float v_15088 = 0.0f;
    uint v_15093 = 0u;
    uint v_15094 = 0u;
    float v_15095 = 0.0f;
    float v_15096 = 0.0f;
    uint v_15097 = 0u;
    float v_15098 = 0.0f;
    uint v_15102 = 0u;
    float v_15103 = 0.0f;
    float v_15104 = 0.0f;
    float v_15105 = 0.0f;
    uint v_15106 = 0u;
    float v_15107 = 0.0f;
    float v_15110 = 0.0f;
    uint v_15111 = 0u;
    float v_15112 = 0.0f;
    float v_15113 = 0.0f;
    uint v_15114 = 0u;
    float v_15115 = 0.0f;
    float v_15171 = 0.0f;
    float v_15172 = 0.0f;
    float v_15173 = 0.0f;
    float v_15174 = 0.0f;
    float v_15175 = 0.0f;
    float v_15176 = 0.0f;
    uint v_15309 = 0u;
    float v_15317 = 0.0f;

    float v_1 = stage_input.pos.x;
    float v_2 = stage_input.pos.y;
    float v_3 = stage_input.pos.w;
    uint v_10 = mat_off + 48u;
    uint v_11 = mat_off + 32u;
    uint v_12 = mat_off + 68u;
    uint v_13 = mat_off + 12u;
    float v_33 = stage_input.tc0.x;
    float v_35 = stage_input.tc0.y;
    float v_37 = stage_input.tc0.z;
    float v_39 = stage_input.tc0.w;
    float v_41 = stage_input.tc6.w;
    float v_43 = stage_input.tc5.z;
    uint v_44 = stage_input.col3.x;
    float v_45 = stage_input.tc6.y;
    float v_47 = stage_input.tc6.z;
    float v_49 = stage_input.tc5.x;
    float v_50 = stage_input.tc5.y;
    float v_52 = stage_input.tc5.w;
    float v_53 = stage_input.tc6.x;
    float v_55 = stage_input.tc2.x;
    float v_57 = stage_input.tc2.y;
    float v_59 = stage_input.tc1.x;
    float v_61 = stage_input.tc1.y;
    float v_63 = stage_input.col1.x;
    float v_64 = stage_input.col1.z;
    float v_66 = stage_input.col1.y;
    float v_68 = stage_input.col0.x;
    float v_70 = stage_input.col0.y;
    float v_71 = stage_input.col0.z;
    float v_73 = stage_input.tc3.y;
    float v_74 = stage_input.tc3.x;
    float v_75 = stage_input.tc3.z;
    float v_76 = stage_input.tc4.z;
    float v_77 = stage_input.tc10.z;
    float v_78 = stage_input.tc10.y;
    float v_79 = stage_input.tc10.x;
    float v_80 = stage_input.tc4.y;
    float v_81 = stage_input.tc4.x;
    float v_82 = stage_input.col0.w;
    float v_84 = stage_input.tc19.x;
    float v_85 = stage_input.tc19.w;
    float v_86 = stage_input.tc19.y;
    float qf_45 = quant_f16(v_45);
    float qf_47 = quant_f16(v_47);
    float qf_52 = quant_f16(v_52);
    float qf_53 = quant_f16(v_53);
    float qf_68 = quant_f16(v_68);
    float qf_70 = quant_f16(v_70);
    float qf_71 = quant_f16(v_71);
    float qf_76 = quant_f16(v_76);
    float qf_80 = quant_f16(v_80);
    float qf_81 = quant_f16(v_81);
    RawView rv_B_40 = make_raw(table_entry(tbl_B, 0x40u));
    uint v_101 = raw_load1_s(rv_B_40, 20u);
    uint v_102 = v_101;
    RawView rv_A_ac0 = make_raw(table_entry(tbl_A, 0xac0u));
    RawView rv_B_140 = make_cbv(table_entry(tbl_B, 0x140u));
    RawView rv_C_0 = make_cbv(table_entry(tbl_C, 0x0u));
    uint4 v_131 = raw_load4_s(rv_A_ac0, v_10);
    uint v_132 = v_131.x;
    uint v_138 = raw_load1_s(rv_A_ac0, mat_off);
    uint v_139 = v_138;
    uint v_141 = mat_off + 72u;
    uint3 v_146 = raw_load3_s(rv_A_ac0, v_11);
    uint v_147 = v_146.x;
    uint v_149 = v_146.z;
    uint v_151 = v_131.y;
    uint v_157 = raw_load1_s(rv_A_ac0, v_12);
    uint v_158 = v_157;
    uint4 v_175 = cbv_load4(rv_B_140, 0u);
    uint v_176 = v_175.x;
    uint4 v_192 = cbv_load4(rv_C_0, 0u);
    uint v_193 = v_192.z;
    uint v_195 = v_192.w;
    uint4 v_198 = cbv_load4(rv_C_0, 16u);
    uint v_199 = v_198.y;
    uint4 v_203 = cbv_load4(rv_C_0, 240u);
    float v_204 = asfloat(v_203.y);
    uint3 v_209 = raw_load3_s(rv_A_ac0, v_13);
    uint v_210 = v_209.x;
    uint v_212 = v_209.y;
    uint v_214 = v_209.z;
    uint v_216 = v_102 * 48u;
    uint v_217 = v_146.y;
    uint v_219 = v_131.w;
    uint v_221 = v_216 + 36u;
    RawView rv_A_b20 = make_raw(table_entry(tbl_A, 0xb20u));
    uint v_250 = raw_load1_s(rv_A_b20, v_221);
    uint v_259 = v_250 >> 16u;
    bool v_260 = v_199 == 1065353216u;
    uint v_265 = raw_load1_s(rv_A_b20, (v_216 | 12u));
    uint v_266 = v_265;
    uint v_273 = f32tof16(v_43) & 65535u;
    float v_274 = quant_f16(v_41);
    float v_275 = mad(v_274, 0.5f, 0.0f);
    float v_281 = v_260 ? v_33 : v_37;
    float v_282 = v_260 ? v_35 : v_39;
    float4 v_283 = heap_tex2d((v_132 & 0x07ffffffu)).Sample(s75, float2(v_281, v_282));
    float v_284 = v_283.x;
    float v_285 = v_283.y;
    RawView rv_A_5c0 = make_raw(table_entry(tbl_A, 0x5c0u));
    RawView rv_B_60 = make_raw(table_entry(tbl_B, 0x60u));
    uint4 v_300 = raw_load4_s(rv_A_ac0, v_141);
    uint v_301 = v_300.x;
    uint v_303 = v_300.y;
    uint v_305 = v_300.w;
    float v_310 = mad(v_274, 0.5f, (-0.0f - trunc(v_275)));
    uint v_331 = 255u & v_44;
    uint v_333 = (v_44 >> 8u) & 255u;
    uint3 b60_row = raw_load3_s(rv_B_60, v_333 * 16u);
    float v_338 = ((v_310 == 0.0f) ? v_310 : (v_310 - round(v_310))) * 6.2831855f;
    float v_342 = sin_exact(v_338, ((v_310 == 0.0f) ? v_310 : (v_310 - round(v_310))));
    float v_349 = cos_exact(v_338, ((v_310 == 0.0f) ? v_310 : (v_310 - round(v_310))));
    float v_351 = quant_f16(v_49);
    float v_353 = quant_f16(v_50);
    float v_354 = f16tof32(v_273);
    float v_367 = asfloat(v_195) * mad(saturate((-0.0019607844f + v_284)), 2.0f, -1.0f);
    float4 v_374 = heap_tex2d((v_151 & 0x07ffffffu)).Sample(s67, float2(v_281, v_282));
    float v_375 = v_374.w;
    float4 v_379 = heap_tex2d((v_139 & 0x07ffffffu)).Sample(s75, float2(v_281, v_282));
    float v_380 = v_379.x;
    float v_382 = v_379.y;
    float v_384 = v_379.z;
    float4 v_388 = heap_tex2d((v_158 & 0x07ffffffu)).Sample(s67, float2(v_281, v_282));
    float v_389 = v_388.x;
    float v_390 = v_388.y;
    float v_391 = v_388.z;
    float v_393 = v_388.w;
    float v_397 = asfloat(v_195) * mad(saturate((-0.0019607844f + v_285)), 2.0f, -1.0f);
    if (((v_176 & 8192u) != 0u)) {
        v_666 = 0.0f;
        v_667 = 0.0f;
    } else {
        uint v_426 = v_333 * 16u;
        uint v_427 = v_426 + 8u;
        uint v_443 = b60_row.z;
        uint v_446 = v_443 >> 16u;
        if ((0u != v_446)) {
            uint v_450 = v_446 * 64u;
            uint v_451 = v_450 + 36u;
            uint v_467 = raw_load1_s(rv_A_5c0, v_451);
            uint v_468 = v_467;
            if ((0u != v_468)) {
                uint4 v_487 = raw_load4_s(rv_A_5c0, v_450);
                uint v_488 = v_487.x;
                uint v_492 = (v_488 << 24u) >> 24u;
                bool v_493 = v_492 > 2u;
                bool v_495 = (v_492 > 3u) && v_493;
                float v_496 = v_495 ? v_55 : v_59;
                bool v_503 = (((asuint((v_493 ? v_496 : asfloat(v_488))) << 24u) >> 24u) == 1u) && !v_493;
                float v_505 = v_493 ? v_496 : (v_503 ? v_33 : v_37);
                float v_507 = v_493 ? (v_495 ? v_57 : v_61) : (v_503 ? v_35 : v_39);
                uint v_508 = v_487.y;
                uint v_510 = v_487.z;
                uint v_512 = v_487.w;
                float v_526 = mad(v_505, f16tof32(v_510), mad(v_507, f16tof32((v_510 >> 16u)), f16tof32(v_508)));
                float v_528 = mad(v_505, f16tof32(v_512), mad(v_507, f16tof32((v_512 >> 16u)), f16tof32((v_508 >> 16u))));
                float4 v_533 = heap_tex2d_nu((v_468 & 0x07ffffffu)).Sample(s64, float2(v_526, v_528));
                float v_534 = v_533.x;
                float v_535 = v_533.y;
                v_542 = mad(v_534, 2.0f, -1.0f);
                v_543 = mad(v_535, 2.0f, -1.0f);
            } else {
                v_542 = 0.0f;
                v_543 = 0.0f;
            }
        } else {
            v_542 = 0.0f;
            v_543 = 0.0f;
        }
        uint v_558 = b60_row.x;
        uint v_561 = v_558 >> 16u;
        if ((0u != v_561)) {
            uint v_565 = v_561 * 64u;
            uint v_566 = v_565 + 36u;
            uint v_582 = raw_load1_s(rv_A_5c0, v_566);
            uint v_583 = v_582;
            if ((0u != v_583)) {
                uint4 v_602 = raw_load4_s(rv_A_5c0, v_565);
                uint v_603 = v_602.x;
                uint v_607 = (v_603 << 24u) >> 24u;
                bool v_608 = v_607 > 2u;
                bool v_610 = (v_607 > 3u) && v_608;
                float v_611 = v_610 ? v_55 : v_59;
                bool v_618 = (((asuint((v_608 ? v_611 : asfloat(v_603))) << 24u) >> 24u) == 1u) && !v_608;
                float v_620 = v_608 ? v_611 : (v_618 ? v_33 : v_37);
                float v_622 = v_608 ? (v_610 ? v_57 : v_61) : (v_618 ? v_35 : v_39);
                uint v_623 = v_602.y;
                uint v_625 = v_602.z;
                uint v_627 = v_602.w;
                float v_641 = mad(v_620, f16tof32(v_625), mad(v_622, f16tof32((v_625 >> 16u)), f16tof32(v_623)));
                float v_643 = mad(v_620, f16tof32(v_627), mad(v_622, f16tof32((v_627 >> 16u)), f16tof32((v_623 >> 16u))));
                float4 v_648 = heap_tex2d_nu((v_583 & 0x07ffffffu)).Sample(s64, float2(v_641, v_643));
                float v_649 = v_648.x;
                float v_650 = v_648.y;
                v_661 = mad(2.0f, v_649, (-1.0f + v_542));
                v_662 = mad(2.0f, v_650, (-1.0f + v_543));
            } else {
                v_661 = v_542;
                v_662 = v_543;
            }
        } else {
            v_661 = v_542;
            v_662 = v_543;
        }
        v_666 = v_661;
        v_667 = v_662;
    }
    float v_670 = 1.0f - v_393;
    float v_673 = saturate(((1.0f - v_204) - v_375));
    uint v_677 = f32tof16(v_63) & 65535u;
    uint v_685 = v_266 >> 16u;
    RawView rv_A_1c0 = make_raw(table_entry(tbl_A, 0x1c0u));
    RawView rv_A_640 = make_raw(table_entry(tbl_A, 0x640u));
    RawView rv_A_a00 = make_raw(table_entry(tbl_A, 0xa00u));
    RawView rv_A_aa0 = make_raw(table_entry(tbl_A, 0xaa0u));
    RawView rv_B_100 = make_raw(table_entry(tbl_B, 0x100u));
    uint v_713 = raw_load1_s(rv_A_640, 308u);
    uint v_g1c0 = raw_load1_s(rv_A_1c0, (v_685 << 5u) | 24u);
    uint v_1768 = raw_load1_s(rv_B_100, 1024u);
    uint v_1748 = raw_load1_s(rv_A_a00, (v_259 * 1580u) + 956u);
    float v_714 = asfloat(v_713);
    if (((v_176 & 65556u) == 65556u)) {
        v_1580 = 0.0f;
        v_1581 = 0.0f;
    } else {
        uint v_768 = (v_333 * 16u) + 4u;
        uint v_784 = b60_row.y;
        uint v_787 = 65535u & v_784;
        uint v_788 = v_787 * 64u;
        uint v_804 = raw_load1_s(rv_A_5c0, v_788);
        uint v_805 = v_804;
        uint v_808 = (v_805 << 24u) >> 24u;
        bool v_809 = v_808 > 2u;
        bool v_811 = (v_808 > 3u) && v_809;
        float v_812 = v_811 ? v_55 : v_59;
        bool v_819 = (((asuint((v_809 ? v_812 : asfloat(v_805))) << 24u) >> 24u) == 1u) && !v_809;
        float v_821 = v_809 ? v_812 : (v_819 ? v_33 : v_37);
        float v_823 = v_809 ? (v_811 ? v_57 : v_61) : (v_819 ? v_35 : v_39);
        uint v_825 = (v_685 << 5u) | 24u;
        uint v_841 = v_g1c0;
        if (((v_841 & 131072u) == 0u)) {
            v_892 = 0u;
        } else {
            uint v_862 = v_1768;
            uint v_867 = ((v_862 + v_331) * 100u) + 48u;
            uint v_883 = raw_load1_s(rv_A_aa0, v_867);
            v_892 = ((1u == (1u & (v_883 >> 3u))) ? 4294967295u : 0u);
        }
        uint v_893 = v_259 * 1580u;
        uint v_894 = v_893 + 484u;
        uint v_895 = v_893 + 956u;
        uint v_911 = v_1748;
        uint v_912 = v_911;
        uint v_917 = raw_load1_s(rv_A_a00, v_894);
        float v_923 = asfloat(v_912) * asfloat(v_917);
        float4 v_936 = heap_tex2d((v_301 & 0x07ffffffu)).Sample(s67, float2((v_923 * v_37), (v_923 * v_39)));
        float v_937 = v_936.x;
        float v_938 = v_936.y;
        float v_939 = v_936.z;
        uint v_940 = v_176 & 65536u;
        bool v_942 = v_940 == 0u;
        float v_952 = quant_f16(v_64);
        float v_954 = quant_f16(v_66);
        if ((v_940 != 0u)) {
            v_998 = 0.0f;
            v_999 = 0.0f;
            v_1000 = 0.0f;
        } else {
            uint v_956 = v_893 + 488u;
            uint v_971 = raw_load1_s(rv_A_a00, v_956);
            float v_976 = asfloat(v_912) * asfloat(v_971);
            float4 v_989 = heap_tex2d((v_217 & 0x07ffffffu)).Sample(s67, float2((v_976 * v_59), (v_976 * v_61)));
            v_998 = v_989.x;
            v_999 = v_989.y;
            v_1000 = v_989.z;
        }
        uint v_1001 = v_176 & 4u;
        bool v_1003 = v_1001 == 0u;
        if ((v_1001 != 0u)) {
            v_1017 = 0.0f;
            v_1018 = 0.0f;
            v_1019 = 0.0f;
        } else {
            float4 v_1008 = heap_tex2d((v_214 & 0x07ffffffu)).Sample(s67, float2(v_55, v_57));
            v_1017 = v_1008.x;
            v_1018 = v_1008.y;
            v_1019 = v_1008.z;
        }
        uint v_1020 = v_893 + 528u;
        uint v_1021 = v_893 + 496u;
        uint3 v_1036 = raw_load3_s(rv_A_a00, v_1020);
        float v_1037 = asfloat(v_1036.x);
        uint v_1039 = v_1036.z;
        uint2 v_1045 = raw_load2_s(rv_A_a00, v_1021);
        float v_1046 = asfloat(v_1045.x);
        uint4 v_1052 = raw_load4_s(rv_A_a00, (v_893 + 512u));
        float v_1053 = asfloat(v_1052.x);
        float v_1055 = asfloat(v_1052.z);
        float v_1067 = f16tof32(v_677);
        uint4 v_1085 = raw_load4_s(rv_A_a00, (v_893 + 828u));
        uint4 v_1095 = raw_load4_s(rv_A_a00, (v_893 + 844u));
        float v_1106 = saturate((mad((-0.0f - v_1037), 1.0f, v_1067) * (1.0f / (asfloat(v_1036.y) - v_1037))));
        float v_1113 = saturate((mad((-0.0f - v_1046), 1.0f, v_1067) * (1.0f / (asfloat(v_1045.y) - v_1046))));
        float v_1121 = saturate((mad((-0.0f - v_1055), 1.0f, v_1067) * (1.0f / (asfloat(v_1052.w) - v_1055))));
        float v_1134 = saturate((mad((-0.0f - v_1053), 1.0f, v_1067) * (1.0f / (asfloat(v_1052.y) - v_1053))));
        uint4 v_1168 = raw_load4_s(rv_A_a00, (v_893 + 392u));
        uint v_1177 = raw_load1_s(rv_A_a00, (v_893 + 352u));
        float v_1206 = asfloat(v_1085.x) * (exp2((asfloat(v_1085.y) * log2(((v_1106 * v_1106) * mad(v_1106, -2.0f, 3.0f))))) * v_937);
        float v_1236 = max((asfloat(v_1168.x) * v_1206), (asfloat(v_1177) * (v_937 * ((4294967295u == v_892) ? 0.0f : 1.0f))));
        float v_1246 = asfloat(v_1095.x) * (exp2((asfloat(v_1095.y) * log2(((v_1134 * v_1134) * mad(v_1134, -2.0f, 3.0f))))) * v_939);
        float v_1251 = asfloat(v_1095.z) * (exp2((asfloat(v_1095.w) * log2(((v_1113 * v_1113) * mad(-2.0f, v_1113, 3.0f))))) * v_939);
        float v_1256 = asfloat(v_1085.z) * (exp2((asfloat(v_1085.w) * log2(((v_1121 * v_1121) * mad(v_1121, -2.0f, 3.0f))))) * v_938);
        float v_1261 = asfloat(v_1168.z) * v_1246;
        float v_1267 = asfloat(v_1168.w) * v_1251;
        float v_1273 = asfloat(v_1168.y) * v_1256;
        if (v_942) {
            v_1311 = (saturate(((v_954 + -0.5f) * 2.0f)) * (-0.5f + v_1000));
            v_1312 = (saturate(((0.5f - v_954) * 2.0f)) * (-0.5f + v_998));
            v_1313 = (saturate(((-0.75f + v_954) * 4.0f)) * (-0.5f + v_999));
        } else {
            v_1311 = 0.0f;
            v_1312 = 0.0f;
            v_1313 = 0.0f;
        }
        if (v_1003) {
            uint v_1316 = v_893 + 736u;
            uint2 v_1331 = raw_load2_s(rv_A_a00, v_1316);
            uint v_1332 = v_1331.x;
            uint v_1334 = v_1331.y;
            float v_1358 = (-0.5f + ((v_1332 == 2u) ? v_1019 : ((v_1332 == 1u) ? v_1018 : v_1017))) * saturate(((v_952 + -0.5f) * 2.0f));
            float v_1364 = (-0.5f + ((v_1334 == 2u) ? v_1019 : ((v_1334 == 1u) ? v_1018 : v_1017))) * saturate(((0.5f - v_952) * 2.0f));
            v_1367 = v_1364;
            v_1368 = v_1358;
        } else {
            v_1367 = 0.0f;
            v_1368 = 0.0f;
        }
        uint v_1369 = v_893 + 552u;
        float v_1370 = 1.0f - v_382;
        uint v_1385 = raw_load1_s(rv_A_a00, v_1369);
        float v_1386 = asfloat(v_1385);
        uint2 v_1393 = raw_load2_s(rv_A_a00, (v_893 + 440u));
        uint4 v_1401 = raw_load4_s(rv_A_a00, (v_893 + 412u));
        float v_1436 = max(v_1236, (asfloat(v_1393.y) * saturate((mad(v_1370, v_952, (-0.0f - v_1386)) * (1.0f / (1.0f - v_1386))))));
        float v_1450 = mad(asfloat(v_1393.x), v_1367, mad(asfloat(v_1401.x), v_1368, max(v_1436, max(v_1273, v_1261))));
        float v_1456 = mad(asfloat(v_1401.w), v_1311, mad(asfloat(v_1401.z), v_1313, mad(asfloat(v_1401.y), v_1312, v_1450)));
        float v_1457 = saturate(v_1456);
        if ((((v_176 & 131072u) == 0u) ? !(0u != v_787) : true)) {
            v_1534 = v_1457;
        } else {
            uint v_1462 = v_788 + 36u;
            uint v_1477 = raw_load1_s(rv_A_5c0, v_1462);
            uint v_1478 = v_1477;
            if ((0u != v_1478)) {
                uint v_1483 = v_788 + 4u;
                uint3 v_1498 = raw_load3_s(rv_A_5c0, v_1483);
                uint v_1499 = v_1498.x;
                uint v_1501 = v_1498.y;
                uint v_1503 = v_1498.z;
                float v_1518 = mad(v_821, f16tof32(v_1501), mad(v_823, f16tof32((v_1501 >> 16u)), f16tof32(v_1499)));
                float v_1520 = mad(v_821, f16tof32(v_1503), mad(v_823, f16tof32((v_1503 >> 16u)), f16tof32((v_1499 >> 16u))));
                float4 v_1525 = heap_tex2d_nu((v_1478 & 0x07ffffffu)).Sample(s64, float2(v_1518, v_1520));
                float v_1526 = v_1525.x;
                v_1534 = saturate(mad(v_1526, 2.0f, (-1.0f + v_1457)));
            } else {
                v_1534 = v_1457;
            }
        }
        uint v_1535 = v_893 + 700u;
        float v_1543 = max(v_1534, v_1267);
        uint2 v_1558 = raw_load2_s(rv_A_a00, v_1535);
        float v_1559 = asfloat(v_1558.x);
        v_1580 = (asfloat(v_1039) * v_1267);
        v_1581 = (asfloat(v_1039) * mad((asfloat(v_1558.y) - v_1559), v_1543, v_1559));
    }
    if (((v_176 & 16384u) != 0u)) {
        v_1726 = v_666;
        v_1727 = v_667;
        v_1729 = 0.0f;
        v_1730 = 0.0f;
    } else {
        uint v_1586 = (v_333 * 16u) + 4u;
        uint v_1602 = b60_row.y;
        uint v_1605 = v_1602 >> 16u;
        if ((0u != v_1605)) {
            uint v_1609 = v_1605 * 64u;
            uint v_1610 = v_1609 + 36u;
            uint v_1626 = raw_load1_s(rv_A_5c0, v_1610);
            uint v_1627 = v_1626;
            if ((0u != v_1627)) {
                uint4 v_1646 = raw_load4_s(rv_A_5c0, v_1609);
                uint v_1647 = v_1646.x;
                uint v_1651 = (v_1647 << 24u) >> 24u;
                bool v_1652 = v_1651 > 2u;
                bool v_1654 = (v_1651 > 3u) && v_1652;
                float v_1655 = v_1654 ? v_55 : v_59;
                bool v_1662 = (((asuint((v_1652 ? v_1655 : asfloat(v_1647))) << 24u) >> 24u) == 1u) && !v_1652;
                float v_1664 = v_1652 ? v_1655 : (v_1662 ? v_33 : v_37);
                float v_1666 = v_1652 ? (v_1654 ? v_57 : v_61) : (v_1662 ? v_35 : v_39);
                uint v_1667 = v_1646.y;
                uint v_1669 = v_1646.z;
                uint v_1671 = v_1646.w;
                float v_1685 = mad(v_1664, f16tof32(v_1669), mad(v_1666, f16tof32((v_1669 >> 16u)), f16tof32(v_1667)));
                float v_1688 = mad(v_1664, f16tof32(v_1671), mad(v_1666, f16tof32((v_1671 >> 16u)), f16tof32((v_1667 >> 16u))));
                float4 v_1693 = heap_tex2d_nu((v_1627 & 0x07ffffffu)).Sample(s64, float2(v_1685, v_1688));
                float v_1694 = v_1693.x;
                float v_1695 = v_1693.y;
                float v_1696 = v_1693.z;
                float v_1700 = saturate(((v_1696 + -0.5f) * 2.0f));
                bool v_1707 = (0.9f > v_1700) && (0.1f < v_1700);
                v_1719 = (v_1707 ? mad(2.0f, v_1694, (-1.0f + v_666)) : v_666);
                v_1720 = (v_1707 ? mad(2.0f, v_1695, (-1.0f + v_667)) : v_667);
                v_1722 = saturate((v_1696 + v_1696));
                v_1723 = v_1700;
            } else {
                v_1719 = v_666;
                v_1720 = v_667;
                v_1722 = 0.0f;
                v_1723 = 0.0f;
            }
        } else {
            v_1719 = v_666;
            v_1720 = v_667;
            v_1722 = 0.0f;
            v_1723 = 0.0f;
        }
        v_1726 = v_1719;
        v_1727 = v_1720;
        v_1729 = v_1722;
        v_1730 = v_1723;
    }
    uint v_1731 = v_259 * 1580u;
    uint v_1732 = v_1731 + 956u;
    float v_1749 = asfloat(v_1748);
    uint v_1750 = v_176 & 512u;
    bool v_1751 = v_1750 != 0u;
    bool v_1752 = v_1750 == 0u;
    uint v_1769 = v_1768;
    uint4 v_1773 = cbv_load4(rv_C_0, 208u);
    float v_1774 = asfloat(v_1773.x);
    float v_1775 = asfloat(v_1773.y);
    uint v_1776 = v_1769 + v_331;
    bool v_1779 = (v_1775 < 0.0f) || (v_1775 > 0.0f);
    uint v_1780 = v_1776 * 100u;
    uint v_1781 = v_1780 + 20u;
    uint v_1797 = raw_load1_s(rv_A_aa0, v_1781);
    uint v_1798 = v_1797;
    uint v_1805 = raw_load1_s(rv_A_aa0, (v_1780 + 36u));
    uint4 g_aa0_48 = raw_load4_s(rv_A_aa0, v_1780 + 48u);
    uint v_1806 = v_1805;
    float v_1808 = v_1779 ? v_367 : 0.0f;
    float v_1809 = v_1779 ? v_397 : 0.0f;
    float v_1811 = mad(v_1749, f16tof32(v_1798), 0.0f);
    float v_1813 = mad(v_1749, f16tof32(v_1806), 0.0f);
    float v_1844 = mad(0.003921569f, float(((v_1798 >> 16u) & 255u)), (v_1811 * v_37));
    float v_1853 = mad(0.003921569f, float(((v_1806 >> 16u) & 255u)), (v_1813 * v_37));
    float v_1855 = mad(0.003921569f, float((v_1806 >> 24u)), (v_1813 * v_39));
    float v_1857 = mad(0.003921569f, float((v_1798 >> 24u)), (v_1811 * v_39));
    uint v_1858 = v_149 & 0x07ffffffu;
    Texture2D<float4> tex_1 = heap_tex2d(v_1858);
    if (v_1751) {
        v_2617 = v_1726;
        v_2618 = v_1727;
        v_2619 = v_1808;
        v_2620 = v_1809;
        v_2621 = 0.0f;
        v_2622 = 0.0f;
        v_2626 = 0.0f;
        v_2627 = 0.0f;
        v_2628 = 0.0f;
        v_2629 = v_1730;
        v_2630 = 0.0f;
    } else {
        uint v_1862 = v_1780 + 48u;
        uint v_1877 = g_aa0_48.x;
        uint v_1878 = v_1877;
        if (((1u == (1u & v_1878)) ? !(1.0f > v_1581) : true)) {
            v_2601 = v_1726;
            v_2602 = v_1727;
            v_2603 = v_1808;
            v_2604 = v_1809;
            v_2605 = 0u;
            v_2606 = 0.0f;
            v_2610 = 0.0f;
            v_2611 = 0.0f;
            v_2612 = 0.0f;
            v_2613 = v_1730;
            v_2614 = 0.0f;
        } else {
            uint v_1887 = v_1780 + 24u;
            uint3 v_1902 = raw_load3_s(rv_A_aa0, v_1887);
            uint v_1903 = v_1902.x;
            uint v_1905 = v_1902.y;
            uint v_1907 = v_1902.z;
            uint v_1914 = g_aa0_48.y;
            uint v_1915 = v_1914;
            uint2 v_1922 = raw_load2_s(rv_A_aa0, (v_1780 + 64u));
            uint v_1923 = v_1922.x;
            uint v_1925 = v_1922.y;
            uint3 v_1932 = raw_load3_s(rv_A_aa0, (v_1780 + 80u));
            uint v_1933 = v_1932.x;
            uint v_1935 = v_1932.y;
            uint v_1937 = v_1932.z;
            float4 v_1939 = tex_1.Sample(s67, float2(v_1853, v_1855));
            float v_1940 = v_1939.x;
            float v_1941 = v_1939.y;
            float v_1942 = v_1939.z;
            uint v_1943 = v_1731 + 544u;
            uint v_1958 = raw_load1_s(rv_A_a00, v_1943);
            float v_1962 = float(((v_1903 >> 8u) & 255u));
            float v_1966 = float(((v_1905 >> 8u) & 255u));
            float v_1970 = float(((v_1907 >> 8u) & 255u));
            float v_1972 = float((v_1907 & 255u));
            float v_1975 = float(((v_1907 >> 16u) & 255u));
            float v_1978 = float(((v_1905 >> 16u) & 255u));
            float v_1980 = float((v_1905 & 255u));
            float v_1985 = float((v_1903 & 255u));
            float v_1988 = mad(qf_68, 0.003921569f, 0.0f);
            float v_1999 = float(((v_1903 >> 16u) & 255u));
            float v_2006 = mad(qf_70, 0.003921569f, 0.0f);
            float v_2034 = mad(qf_71, 0.003921569f, 0.0f);
            float v_2080 = 100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_1972 * v_1972))));
            float v_2083 = 100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_1970 * v_1970))));
            float v_2104 = 100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_1975 * v_1975))));
            float v_2124 = saturate(exp2((log2(saturate((v_2006 * mad(v_1962, v_1941, v_1966)))) * v_2083)));
            float v_2134 = saturate(exp2((log2(saturate((v_1988 * mad(v_1985, v_1940, v_1980)))) * v_2080)));
            float v_2146 = saturate(exp2((log2(saturate((v_2034 * mad(v_1999, v_1942, v_1978)))) * v_2104)));
            float v_2175 = (254.99998f * (1.0f / float(((v_1923 >> 8u) & 255u)))) * mad(-0.003921569f, float((v_1923 & 255u)), v_2134);
            float v_2182 = (254.99998f * (1.0f / float(((v_1925 >> 8u) & 255u)))) * mad(-0.003921569f, float((v_1925 & 255u)), v_2124);
            float v_2187 = f16tof32(v_1915);
            float v_2195 = mad(-0.003921569f, float(((v_1925 >> 16u) & 255u)), v_2146) * (254.99998f * (1.0f / float((v_1925 >> 24u))));
            float v_2199 = saturate(((v_2124 + v_2134) + v_2146));
            float v_2213 = mad(v_2187, v_384, (-0.0f - (0.003921569f * float(((v_1923 >> 16u) & 255u))))) * (254.99998f * (1.0f / float((v_1923 >> 24u))));
            float v_2224 = (254.99998f * (1.0f / float(((v_1933 >> 8u) & 255u)))) * mad(-0.003921569f, float((v_1933 & 255u)), v_2134);
            float v_2232 = (254.99998f * (1.0f / float(((v_1935 >> 8u) & 255u)))) * mad(-0.003921569f, float((v_1935 & 255u)), v_2124);
            float v_2239 = saturate((saturate(v_2213) + saturate(((saturate(v_2182) + saturate(v_2175)) + saturate(v_2195)))));
            float v_2248 = mad(-0.003921569f, float(((v_1935 >> 16u) & 255u)), v_2146) * (254.99998f * (1.0f / float((v_1935 >> 24u))));
            float v_2273 = mad(v_2187, v_384, (-0.0f - (0.003921569f * float(((v_1933 >> 16u) & 255u))))) * (254.99998f * (1.0f / float((v_1933 >> 24u))));
            float v_2277 = saturate((v_2232 * (254.99998f * (1.0f / float(((v_1937 >> 8u) & 255u)))))) + saturate((v_2224 * (254.99998f * (1.0f / float((v_1937 & 255u))))));
            float v_2288 = asfloat(v_1958) * max(v_1730, v_2239);
            float v_2298 = saturate((v_2277 + saturate((v_2248 * (254.99998f * (1.0f / float(((v_1937 >> 16u) & 255u))))))));
            float v_2306 = max(v_2298, saturate((v_2273 * (254.99998f * (1.0f / float((v_1937 >> 24u)))))));
            float v_2312 = saturate(v_2288);
            if ((0u != asuint(v_2199))) {
                uint v_2317 = 131072u & v_1878;
                bool v_2318 = 0u == v_2317;
                if (v_2318) {
                    float v_2321 = QuadReadLaneAt(v_1853, 1u);
                    float v_2322 = QuadReadLaneAt(v_1853, 0u);
                    float v_2323 = QuadReadLaneAt(v_1853, 2u);
                    float v_2324 = QuadReadLaneAt(v_1855, 1u);
                    float v_2325 = QuadReadLaneAt(v_1855, 2u);
                    float v_2326 = QuadReadLaneAt(v_1855, 0u);
                    float v_2345 = max(abs((v_2321 - v_2322)), abs((v_2323 - v_2322)));
                    float v_2359 = max(abs((v_2324 - v_2326)), abs((v_2325 - v_2326)));
                    float v_2361 = sqrt(mad(v_2359, v_2359, (v_2345 * v_2345)));
                    float4 v_2363 = tex_1.Sample(s67, float2((v_2361 + v_1853), v_1855));
                    float v_2364 = v_2363.x;
                    float v_2365 = v_2363.y;
                    float v_2366 = v_2363.z;
                    float v_2368 = 0.0001f + v_2361;
                    float4 v_2369 = tex_1.Sample(s67, float2(v_1853, (v_2361 + v_1855)));
                    float v_2370 = v_2369.x;
                    float v_2371 = v_2369.y;
                    float v_2372 = v_2369.z;
                    uint v_2373 = v_1780 + 40u;
                    uint v_2388 = raw_load1_s(rv_A_aa0, v_2373);
                    uint v_2389 = v_2388;
                    float v_2391 = 1.0f / v_2368;
                    float v_2423 = log2(saturate((v_2006 * mad(v_1962, v_2365, v_1966))));
                    float v_2432 = float(((v_2389 >> 16u) & 255u));
                    float v_2435 = mad(-0.003921569f, v_2432, v_2199);
                    float v_2454 = float((v_2389 >> 24u)) - v_2432;
                    float v_2478 = saturate(exp2((v_2423 * v_2083))) + saturate(exp2((log2(saturate((v_1988 * mad(v_1985, v_2364, v_1980)))) * v_2080)));
                    float v_2484 = saturate(exp2((log2(saturate((v_2006 * mad(v_1962, v_2371, v_1966)))) * v_2083))) + saturate(exp2((log2(saturate((v_1988 * mad(v_1985, v_2370, v_1980)))) * v_2080)));
                    float v_2486 = saturate((v_2478 + saturate(exp2((log2(saturate((v_2034 * mad(v_1999, v_2366, v_1978)))) * v_2104)))));
                    float v_2489 = 254.99998f * (1.0f / v_2454);
                    float v_2492 = saturate((v_2484 + saturate(exp2((log2(saturate((v_2034 * mad(v_1999, v_2372, v_1978)))) * v_2104)))));
                    float v_2498 = saturate((v_2435 * v_2489));
                    float v_2525 = (0.010000001f * v_2391) * (saturate((mad(-0.003921569f, v_2432, v_2492) * v_2489)) - v_2498);
                    float v_2530 = (10.0f * (saturate((mad(-0.003921569f, v_2432, v_2486) * v_2489)) - v_2498)) * (0.001f * v_2391);
                    float v_2531 = f16tof32(v_2389);
                    v_2545 = mad(v_2530, v_2531, v_1726);
                    v_2546 = mad(v_2525, v_2531, v_1727);
                    v_2547 = mad(v_2530, v_2531, (v_1779 ? v_367 : 0.0f));
                    v_2548 = mad(v_2525, v_2531, (v_1779 ? v_397 : 0.0f));
                    v_2549 = 0u;
                    v_2553 = v_2432;
                    v_2554 = v_2454;
                    v_2555 = v_2423;
                    v_2556 = v_2435;
                } else {
                    v_2545 = v_1726;
                    v_2546 = v_1727;
                    v_2547 = v_1808;
                    v_2548 = v_1809;
                    v_2549 = v_2317;
                    v_2553 = v_2034;
                    v_2554 = v_1985;
                    v_2555 = v_1999;
                    v_2556 = v_2199;
                }
                if (v_2318) {
                    v_2601 = v_2545;
                    v_2602 = v_2546;
                    v_2603 = v_2547;
                    v_2604 = v_2548;
                    v_2605 = v_2549;
                    v_2606 = v_2306;
                    v_2610 = v_2553;
                    v_2611 = v_2554;
                    v_2612 = v_2555;
                    v_2613 = v_2288;
                    v_2614 = v_2312;
                } else {
                    uint v_2558 = v_1780 + 40u;
                    uint v_2573 = raw_load1_s(rv_A_aa0, v_2558);
                    uint v_2574 = v_2573;
                    float v_2578 = float(((v_2574 >> 16u) & 255u));
                    float v_2593 = saturate((mad(-0.003921569f, v_2578, v_2556) * (254.99998f * (1.0f / (float((v_2574 >> 24u)) - v_2578)))));
                    v_2601 = v_2545;
                    v_2602 = v_2546;
                    v_2603 = v_2547;
                    v_2604 = v_2548;
                    v_2605 = asuint(mad(v_2593, (-0.0f - f16tof32(v_2574)), 0.0f));
                    v_2606 = v_2306;
                    v_2610 = v_2553;
                    v_2611 = v_2554;
                    v_2612 = v_2555;
                    v_2613 = v_2288;
                    v_2614 = v_2312;
                }
            } else {
                v_2601 = v_1726;
                v_2602 = v_1727;
                v_2603 = v_1808;
                v_2604 = v_1809;
                v_2605 = 0u;
                v_2606 = v_2306;
                v_2610 = v_2034;
                v_2611 = v_1985;
                v_2612 = v_1999;
                v_2613 = v_2288;
                v_2614 = v_2312;
            }
        }
        v_2617 = v_2601;
        v_2618 = v_2602;
        v_2619 = v_2603;
        v_2620 = v_2604;
        v_2621 = asfloat(v_2605);
        v_2622 = v_2606;
        v_2626 = v_2610;
        v_2627 = v_2611;
        v_2628 = v_2612;
        v_2629 = v_2613;
        v_2630 = v_2614;
    }
    uint v_2631 = v_176 & 256u;
    bool v_2633 = v_2631 == 0u;
    if ((v_2631 != 0u)) {
        v_2918 = v_1729;
        v_2922 = v_2626;
        v_2923 = v_2627;
        v_2924 = v_2628;
        v_2925 = 0.0f;
    } else {
        uint v_2635 = v_1780 + 48u;
        uint v_2650 = g_aa0_48.x;
        uint v_2651 = v_2650;
        if (((1u == (1u & v_2651)) ? !(1.0f > v_2630) : true)) {
            v_2908 = v_1729;
            v_2912 = v_2626;
            v_2913 = v_2627;
            v_2914 = v_2628;
            v_2915 = 0.0f;
        } else {
            float v_2660 = qf_71;
            float v_2661 = qf_70;
            float v_2662 = mad(v_2660, 1.0f, v_2661);
            uint v_2663 = v_1780 + 8u;
            uint3 v_2678 = raw_load3_s(rv_A_aa0, v_2663);
            uint v_2679 = v_2678.x;
            uint v_2681 = v_2678.y;
            uint v_2683 = v_2678.z;
            float v_2687 = 0.003921569f * v_2662;
            float v_2689 = mad(v_2660, 0.003921569f, 0.0f);
            uint v_2696 = raw_load1_s(rv_A_aa0, (v_1780 + 72u));
            uint v_2697 = v_2696;
            uint v_2699 = v_2651 >> 1u;
            float v_2700 = mad(v_2661, 0.003921569f, 0.0f);
            uint v_2701 = v_1731 + 548u;
            float v_2703 = 1.0f - v_2629;
            uint v_2719 = raw_load1_s(rv_A_a00, v_2701);
            float4 v_2725 = heap_tex2d((v_303 & 0x07ffffffu)).Sample(s67, float2(v_1844, v_1857));
            float4 v_2730 = tex_1.Sample(s67, float2(v_1853, v_1855));
            bool v_2734 = 1u == (1u & v_2699);
            float v_2740 = float((v_2683 & 255u));
            float v_2743 = float(((v_2683 >> 8u) & 255u));
            float v_2746 = float(((v_2683 >> 16u) & 255u));
            float v_2793 = 0.003921569f * mad(float((v_2679 & 255u)), (v_2734 ? v_2730.x : v_2725.x), float((v_2681 & 255u)));
            float v_2813 = saturate((v_2793 * saturate(mad((-0.0f - v_2687), float(((v_2697 >> 16u) & 255u)), qf_68))));
            float v_2815 = mad(float(((v_2679 >> 8u) & 255u)), (v_2734 ? v_2730.y : v_2725.y), float(((v_2681 >> 8u) & 255u)));
            float v_2817 = mad(float(((v_2679 >> 16u) & 255u)), (v_2734 ? v_2730.z : v_2725.z), float(((v_2681 >> 16u) & 255u)));
            float v_2854 = log2(saturate((v_2700 * v_2815))) * (100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_2743 * v_2743)))));
            float v_2856 = saturate(exp2((log2(v_2813) * (100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_2740 * v_2740))))))));
            float v_2861 = log2(saturate((v_2689 * v_2817))) * (100.0f * (1.0f / max(0.001f, (0.0015378703f * (v_2746 * v_2746)))));
            float v_2880 = max(v_1729, saturate(((saturate(exp2(v_2854)) + v_2856) + saturate(exp2(v_2861)))));
            float v_2893 = mad(-0.003921569f, float((v_2697 & 255u)), v_2880) * (254.99998f * (1.0f / float(((v_2697 >> 8u) & 255u))));
            v_2908 = v_2880;
            v_2912 = v_2687;
            v_2913 = v_2689;
            v_2914 = v_2703;
            v_2915 = (asfloat(v_2719) * (saturate(v_2893) * v_2703));
        }
        v_2918 = v_2908;
        v_2922 = v_2912;
        v_2923 = v_2913;
        v_2924 = v_2914;
        v_2925 = v_2915;
    }
    uint v_2928 = v_176 & 4096u;
    bool v_2929 = v_2928 != 0u;
    bool v_2930 = v_2928 == 0u;
    float v_2932 = (1.0f - v_2629) - v_2925;
    DecalLayerState ds;
    ds.c0 = 0.0f; ds.c1 = 0.0f; ds.c2 = 0.0f; ds.c3 = 0.0f;
    ds.ov_g = 0.0f; ds.ov_b = v_391; ds.ov_r = 0.0f;
    ds.ox = v_1581; ds.oy = v_2629; ds.oz = v_2932; ds.ow = v_2925;
    ds.eb = 0.0f; ds.er = 0.0f; ds.eg = 0.0f;
    ds.ns = 1.0f; ds.w_s64 = v_2932; ds.w_gate = 1.0f;
    if (!v_2929) {
        eval_decal_layer(rv_A_5c0, 65535u & b60_row.z, false, s71, s64, v_33, v_35, v_37, v_39, v_55, v_57, v_59, v_61, v_391, ds);
        eval_decal_layer(rv_A_5c0, 65535u & b60_row.x, true,  s71, s64, v_33, v_35, v_37, v_39, v_55, v_57, v_59, v_61, v_391, ds);
    }
    v_4402 = ds.c0;
    v_4403 = ds.c1;
    v_4404 = ds.c2;
    v_4405 = ds.c3;
    v_4406 = ds.ov_g;
    v_4407 = ds.ov_b;
    v_4408 = ds.ov_r;
    v_4415 = ds.ox;
    v_4416 = ds.oy;
    v_4417 = ds.oz;
    v_4418 = ds.ow;
    v_4419 = ds.eb;
    v_4420 = ds.er;
    v_4421 = ds.eg;
    v_4422 = ds.ns;
    RawView rv_A_540 = make_raw(table_entry(tbl_A, 0x540u));
    float v_4437 = quant_f16(v_73);
    float v_4439 = quant_f16(v_74);
    float v_4441 = quant_f16(v_75);
    float v_4443 = rsqrt(mad(v_4441, v_4441, mad(v_4439, v_4439, mad(v_4437, v_4437, 0.0f))));
    uint v_4447 = v_147 & 0x07ffffffu;
    Texture2DArray<float4> tex_2 = heap_tex2darr(v_4447);
    if (((0.0f < v_4416) ? !v_1752 : true)) {
        v_4613 = v_4406;
        v_4614 = v_4408;
        v_4616 = 0.0f;
        v_4619 = v_4419;
        v_4620 = v_4420;
        v_4621 = v_4421;
        v_4622 = 0.0f;
    } else {
        float v_4466 = 0.003921569f * v_4416;
        float v_4469 = -0.039215688f * v_4416;
        uint v_4470 = 2u + ((v_1776 << 1u) + v_1776);
        uint v_4471 = v_1780 + 56u;
        uint v_4486 = g_aa0_48.z;
        uint v_4487 = v_4486;
        float v_4493 = v_4416 * v_2622;
        uint v_4495 = v_4470 * 76u;
        uint3 v_540_4495 = raw_load3_s(rv_A_540, v_4495 + 16u);
        uint v_4528 = v_540_4495.x;
        uint v_4512 = v_540_4495.y;
        uint v_4513 = v_4512;
        uint v_4520 = v_540_4495.z;
        uint v_4521 = v_4520;
        uint v_4529 = v_4528;
        float v_4539 = float((v_4529 & 255u));
        float v_4542 = float(((v_4529 >> 8u) & 255u));
        float v_4546 = float(((v_4529 >> 16u) & 255u));
        float v_4554 = float((v_4521 & 255u));
        float v_4560 = float(((v_4521 >> 16u) & 255u));
        float4 v_4573 = tex_2.SampleLevel(s64, float3(saturate(v_380), (0.00390625f * (0.5f + float((v_4513 & 255u)))), float(((v_4513 >> 8u) & 255u))), 0.0f);
        v_4613 = mad(v_4466, mad((float((v_4521 >> 24u)) - v_4560), v_390, v_4560), v_4406);
        v_4614 = mad(v_4466, mad((float(((v_4521 >> 8u) & 255u)) - v_4554), v_389, v_4554), v_4408);
        v_4616 = (v_4469 * float((v_4487 >> 24u)));
        v_4619 = mad(mad(mad(-0.003921569f, v_4546, v_4573.z), v_2622, (0.003921569f * v_4546)), v_4416, v_4419);
        v_4620 = mad(mad(mad(-0.003921569f, v_4539, v_4573.x), v_2622, (0.003921569f * v_4539)), v_4416, v_4420);
        v_4621 = mad(mad(mad(-0.003921569f, v_4542, v_4573.y), v_2622, (0.003921569f * v_4542)), v_4416, v_4421);
        v_4622 = v_4493;
    }
    if (((0.0f < v_4418) ? !v_2633 : true)) {
        v_4751 = v_4613;
        v_4752 = v_4614;
        v_4754 = v_4616;
        v_4755 = v_4619;
        v_4756 = v_4620;
        v_4757 = v_4621;
    } else {
        uint v_4629 = (v_1776 << 1u) + v_1776;
        uint v_4630 = v_1780 + 56u;
        uint v_4645 = g_aa0_48.z;
        uint v_4646 = v_4645;
        uint v_4653 = raw_load1_s(rv_A_aa0, (v_1780 + 76u));
        uint v_4654 = v_4653;
        float v_4659 = 0.003921569f * v_4418;
        float v_4662 = -0.039215688f * v_4418;
        uint v_4664 = ((1u + v_4629) * 76u) + 20u;
        uint2 v_4680 = raw_load2_s(rv_A_540, v_4664);
        uint v_4681 = v_4680.x;
        uint v_4683 = v_4680.y;
        float v_4707 = float((v_4683 & 255u));
        float v_4718 = mad(-0.003921569f, float((v_4654 & 255u)), v_2918) * (254.99998f * (1.0f / float(((v_4654 >> 8u) & 255u))));
        float v_4725 = float(((v_4683 >> 16u) & 255u));
        float4 v_4726 = tex_2.SampleLevel(s64, float3(saturate(v_4718), (0.00390625f * (0.5f + float((v_4681 & 255u)))), float(((v_4681 >> 8u) & 255u))), 0.0f);
        v_4751 = mad(v_4659, mad((float((v_4683 >> 24u)) - v_4725), v_390, v_4725), v_4613);
        v_4752 = mad(v_4659, mad((float(((v_4683 >> 8u) & 255u)) - v_4707), v_389, v_4707), v_4614);
        v_4754 = mad(v_4662, float((v_4646 >> 24u)), v_4616);
        v_4755 = mad(v_4726.z, v_4418, v_4619);
        v_4756 = mad(v_4726.x, v_4418, v_4620);
        v_4757 = mad(v_4726.y, v_4418, v_4621);
    }
    if ((0.0f < v_4417)) {
        uint v_4774 = v_1780 + 48u;
        uint v_4789 = g_aa0_48.x;
        uint v_4790 = v_4789;
        if ((1u == (1u & (v_4790 >> 27u)))) {
            uint4 v_a00_56 = raw_load4_s(rv_A_a00, v_1731 + 56u);
            uint v_4833 = v_a00_56.x;
            uint v_4840 = v_a00_56.y;
            uint v_4812 = v_a00_56.z;
            uint v_4819 = v_a00_56.w;
            uint v_4826 = raw_load1_s(rv_A_a00, (v_1731 + 72u));
            float v_4849 = mad(asfloat(v_4833), mad(asfloat(v_4826), v_77, mad(asfloat(v_4812), v_79, (asfloat(v_4819) * v_78))), asfloat(v_4840));
            v_4852 = v_4849;
        } else {
            v_4852 = v_382;
        }
        uint v_4854 = (v_1776 << 1u) + v_1776;
        float v_4860 = saturate(v_4852);
        uint v_4861 = v_4854 * 76u;
        uint4 v_540_4861_12 = raw_load4_s(rv_A_540, v_4861 + 12u);
        uint4 v_540_4861_60 = raw_load4_s(rv_A_540, v_4861 + 60u);
        uint v_4878 = v_540_4861_12.z;
        uint v_4879 = v_4878;
        uint v_4886 = v_540_4861_12.y;
        uint v_4887 = v_4886;
        float v_4889 = -0.5f + v_4860;
        float v_4901 = float(((v_4887 >> 8u) & 255u));
        float4 v_4902 = tex_2.SampleLevel(s64, float3(v_4860, (0.00390625f * (0.5f + float((v_4879 & 255u)))), float(((v_4879 >> 8u) & 255u))), 0.0f);
        float v_4903 = v_4902.x;
        float v_4904 = v_4902.y;
        float v_4905 = v_4902.z;
        uint v_4906 = v_1731 + 100u;
        float v_4908 = 1.0f - v_4415;
        uint v_4923 = raw_load1_s(rv_A_a00, v_4906);
        float v_4929 = 0.003921569f * v_4901;
        float v_4936 = v_4417 * v_4908;
        float v_4943 = 0.003921569f * float((v_4887 & 255u));
        uint v_4949 = raw_load1_s(rv_A_a00, (v_1731 + 128u));
        float v_4954 = log2(v_4936);
        float v_4957 = 0.003921569f * float(((v_4887 >> 16u) & 255u));
        float v_4964 = saturate(mad(v_4860, -2.0f, 1.0f));
        bool v_4974 = 1u == (1u & (v_4790 >> 28u));
        bool v_4976 = ((0.0f < v_4957) || (0.0f > v_4957)) || (((0.0f < v_4943) || (0.0f > v_4943)) || ((0.0f < v_4929) || (0.0f > v_4929)));
        float v_4978 = saturate((v_4889 + v_4889));
        float v_4979 = exp2((asfloat(v_4923) * v_4954));
        float v_4983 = saturate(mad(abs(v_4889), -2.0f, 1.0f));
        float v_4984 = v_4976 ? 0.0f : 1.0f;
        float v_4986 = mad(v_4984, v_4417, v_4622);
        if ((asfloat(v_4949) < v_4979)) {
            uint v_4991 = v_1731 + 156u;
            uint v_5006 = raw_load1_s(rv_A_a00, v_4991);
            v_5012 = ((v_5006 == 0u) ? v_4979 : 1.0f);
        } else {
            v_5012 = 0.0f;
        }
        uint v_5013 = v_4861 + 72u;
        uint v_5028 = v_540_4861_60.w;
        uint v_5029 = v_5028;
        float v_5038 = float((v_5029 >> 24u));
        float v_5044 = (0.003921569f * v_5012) * v_5038;
        bool v_5045 = 1u == (1u & (v_4790 >> 8u));
        float v_5048 = v_5045 ? mad(v_5044, v_4943, v_4403) : v_4403;
        float v_5051 = v_5045 ? mad(v_5044, v_4929, v_4402) : v_4402;
        float v_5054 = v_5045 ? mad(v_5044, v_4957, v_4405) : v_4405;
        bool v_5057 = 1u == (1u & (v_4790 >> 30u));
        float v_5059 = v_5057 ? mad(v_5044, v_380, v_5048) : v_5048;
        float v_5062 = v_5057 ? mad(v_5044, v_382, v_5051) : v_5051;
        float v_5065 = v_5057 ? mad(v_5044, v_384, v_5054) : v_5054;
        if ((0u != (805306368u & v_4790))) {
            uint v_5071 = v_4861 + 4u;
            uint v_5086 = raw_load1_s(rv_A_540, v_5071);
            uint v_5087 = v_5086;
            uint v_5097 = raw_load1_s(rv_A_540, (((1u + v_4854) * 76u) + 4u));
            uint v_5098 = v_5097;
            uint v_5106 = raw_load1_s(rv_A_540, (((2u + v_4854) * 76u) + 4u));
            uint v_5107 = v_5106;
            float v_5139 = mad(float((v_5107 & 255u)), v_4978, mad(float((v_5098 & 255u)), v_4983, (float((v_5087 & 255u)) * v_4964)));
            float v_5141 = mad(float(((v_5107 >> 8u) & 255u)), v_4978, mad(float(((v_5098 >> 8u) & 255u)), v_4983, (float(((v_5087 >> 8u) & 255u)) * v_4964)));
            float v_5142 = mad(float(((v_5107 >> 16u) & 255u)), v_4978, mad(float(((v_5098 >> 16u) & 255u)), v_4983, (float(((v_5087 >> 16u) & 255u)) * v_4964)));
            float v_5145 = 0.003921569f * v_5139;
            uint v_5147 = 1u & (v_4790 >> 29u);
            float v_5150 = 0.003921569f * v_5141;
            float v_5154 = 0.003921569f * v_5142;
            bool v_5159 = 1u == v_5147;
            v_5170 = (v_5159 ? mad(v_5150, v_5044, v_5062) : v_5062);
            v_5171 = (v_5159 ? mad(v_5145, v_5044, v_5059) : v_5059);
            v_5172 = (v_5159 ? mad(v_5154, v_5044, v_5065) : v_5065);
            v_5173 = v_5150;
            v_5174 = asfloat(v_5147);
            v_5175 = (v_4974 ? v_5150 : v_4929);
            v_5176 = (v_4974 ? v_5145 : v_4943);
            v_5177 = (v_4974 ? v_5154 : v_4957);
        } else {
            v_5170 = v_5062;
            v_5171 = v_5059;
            v_5172 = v_5065;
            v_5173 = v_5038;
            v_5174 = 1.0f;
            v_5175 = v_4929;
            v_5176 = v_4943;
            v_5177 = v_4957;
        }
        float v_5179 = v_4903 - v_5176;
        float v_5185 = mad(v_5179, v_4984, v_5176);
        float v_5186 = mad((v_4904 - v_5175), v_4984, v_5175);
        float v_5187 = mad((v_4905 - v_5177), v_4984, v_5177);
        float v_5191 = mad(v_1774, (v_380 - v_5185), v_5185);
        float v_5193 = mad(v_1774, (v_382 - v_5186), v_5186);
        float v_5195 = mad(v_1774, (v_384 - v_5187), v_5187);
        uint v_5197 = 16u & v_4790;
        if ((0u == v_5197)) {
            uint v_5201 = v_1731 + 104u;
            uint v_5202 = v_1731 + 132u;
            uint v_5217 = raw_load1_s(rv_A_a00, v_5201);
            uint v_5223 = raw_load1_s(rv_A_a00, v_5202);
            float v_5229 = exp2((asfloat(v_5217) * v_4954));
            if ((asfloat(v_5223) < v_5229)) {
                uint v_5234 = v_1731 + 160u;
                uint v_5249 = raw_load1_s(rv_A_a00, v_5234);
                v_5255 = ((v_5249 == 0u) ? v_5229 : 1.0f);
            } else {
                v_5255 = 0.0f;
            }
            uint v_5256 = 1024u & v_4790;
            bool v_5257 = 0u == v_5256;
            if (v_4974) {
                if (v_5257) {
                    v_5316 = 0.0f;
                    v_5317 = 0.0f;
                    v_5318 = 0.0f;
                    v_5319 = 0.0f;
                } else {
                    uint v_5261 = v_4861 + 32u;
                    uint v_5276 = raw_load1_s(rv_A_540, v_5261);
                    uint v_5277 = v_5276;
                    float v_5289 = 0.003921569f * float((v_5277 & 255u));
                    float v_5293 = 0.003921569f * float(((v_5277 >> 8u) & 255u));
                    float v_5297 = 0.003921569f * float(((v_5277 >> 16u) & 255u));
                    bool v_5309 = ((0.0f < v_5297) || (0.0f > v_5297)) || (((0.0f < v_5293) || (0.0f > v_5293)) || ((0.0f < v_5289) || (0.0f > v_5289)));
                    v_5316 = (v_5309 ? v_5297 : 0.0f);
                    v_5317 = (v_5309 ? v_5293 : 0.0f);
                    v_5318 = (v_5309 ? v_5289 : 0.0f);
                    v_5319 = (v_5309 ? 1.0f : 0.0f);
                }
                uint v_5321 = 2u + v_4854;
                float v_5327 = v_5318 * v_4964;
                float v_5332 = v_5317 * v_4964;
                float v_5337 = v_5316 * v_4964;
                uint v_5339 = ((1u + v_4854) * 76u) + 32u;
                uint v_5354 = raw_load1_s(rv_A_540, v_5339);
                uint v_5355 = v_5354;
                uint v_5363 = raw_load1_s(rv_A_540, ((v_5321 * 76u) + 32u));
                uint v_5364 = v_5363;
                float v_5381 = 0.003921569f * float(((v_5355 >> 8u) & 255u));
                float v_5384 = 0.003921569f * float((v_5355 & 255u));
                float v_5390 = 0.003921569f * float(((v_5355 >> 16u) & 255u));
                float v_5393 = 0.003921569f * float((v_5364 & 255u));
                float v_5397 = 0.003921569f * float(((v_5364 >> 8u) & 255u));
                float v_5406 = 0.003921569f * float(((v_5364 >> 16u) & 255u));
                bool v_5425 = ((0.0f < v_5390) || (0.0f > v_5390)) || (((0.0f < v_5381) || (0.0f > v_5381)) || ((0.0f < v_5384) || (0.0f > v_5384)));
                bool v_5431 = ((0.0f < v_5406) || (0.0f > v_5406)) || (((0.0f < v_5397) || (0.0f > v_5397)) || ((0.0f < v_5393) || (0.0f > v_5393)));
                v_5450 = asuint(mad((v_5431 ? v_5406 : 0.0f), v_4978, mad((v_5425 ? v_5390 : 0.0f), v_4983, v_5337)));
                v_5451 = mad((v_5431 ? v_5397 : 0.0f), v_4978, mad((v_5425 ? v_5381 : 0.0f), v_4983, v_5332));
                v_5452 = mad((v_5431 ? v_5393 : 0.0f), v_4978, mad((v_5425 ? v_5384 : 0.0f), v_4983, v_5327));
                v_5453 = mad((v_5431 ? 1.0f : 0.0f), v_4978, mad((v_5425 ? 1.0f : 0.0f), v_4983, (v_5319 * v_4964)));
                v_5454 = (v_5431 ? v_5393 : 0.0f);
            } else {
                v_5450 = v_5256;
                v_5451 = v_5179;
                v_5452 = 0.0f;
                v_5453 = v_5173;
                v_5454 = v_5174;
            }
            if (v_4974) {
                v_5513 = asfloat(v_5450);
                v_5514 = v_5451;
                v_5515 = v_5452;
                v_5516 = v_5453;
            } else {
                if (v_5257) {
                    v_5513 = 0.0f;
                    v_5514 = 0.0f;
                    v_5515 = 0.0f;
                    v_5516 = 0.0f;
                } else {
                    uint v_5457 = v_4861 + 32u;
                    uint v_5472 = raw_load1_s(rv_A_540, v_5457);
                    uint v_5473 = v_5472;
                    float v_5485 = 0.003921569f * float((v_5473 & 255u));
                    float v_5489 = 0.003921569f * float(((v_5473 >> 8u) & 255u));
                    float v_5493 = 0.003921569f * float(((v_5473 >> 16u) & 255u));
                    bool v_5505 = ((0.0f < v_5493) || (0.0f > v_5493)) || (((0.0f < v_5489) || (0.0f > v_5489)) || ((0.0f < v_5485) || (0.0f > v_5485)));
                    v_5513 = (v_5505 ? v_5493 : 0.0f);
                    v_5514 = (v_5505 ? v_5489 : 0.0f);
                    v_5515 = (v_5505 ? v_5485 : 0.0f);
                    v_5516 = (v_5505 ? 1.0f : 0.0f);
                }
            }
            v_5544 = (v_5516 * v_5255);
            v_5545 = (v_5513 * v_5255);
            v_5546 = (v_5514 * v_5255);
            v_5547 = (v_5515 * v_5255);
            v_5548 = v_5454;
        } else {
            v_5544 = 0.0f;
            v_5545 = 0.0f;
            v_5546 = 0.0f;
            v_5547 = 0.0f;
            v_5548 = v_5174;
        }
        uint v_5549 = v_4861 + 64u;
        uint v_5564 = v_540_4861_60.y;
        uint v_5565 = v_5564;
        float v_5568 = float((v_5565 & 255u));
        float v_5572 = float(((v_5565 >> 8u) & 255u));
        float v_5576 = float(((v_5565 >> 16u) & 255u));
        uint2 v_540_1_64 = uint2(0u, 0u);
        uint2 v_540_2_64 = uint2(0u, 0u);
        if (v_4974) {
            v_540_1_64 = raw_load2_s(rv_A_540, ((1u + v_4854) * 76u) + 64u);
            v_540_2_64 = raw_load2_s(rv_A_540, ((2u + v_4854) * 76u) + 64u);
            uint v_5581 = 2u + v_4854;
            float v_5582 = v_5576 * v_4964;
            float v_5583 = v_5572 * v_4964;
            float v_5584 = v_5568 * v_4964;
            uint v_5586 = ((1u + v_4854) * 76u) + 64u;
            uint v_5601 = v_540_1_64.x;
            uint v_5602 = v_5601;
            uint v_5610 = v_540_2_64.x;
            uint v_5611 = v_5610;
            float v_5628 = float(((v_5611 >> 8u) & 255u));
            float v_5637 = mad(float(((v_5611 >> 16u) & 255u)), v_4978, mad(float(((v_5602 >> 16u) & 255u)), v_4983, v_5582));
            v_5640 = mad(float((v_5611 & 255u)), v_4978, mad(float((v_5602 & 255u)), v_4983, v_5584));
            v_5641 = mad(v_5628, v_4978, mad(float(((v_5602 >> 8u) & 255u)), v_4983, v_5583));
            v_5642 = v_5637;
            v_5643 = v_5628;
        } else {
            v_5640 = v_5568;
            v_5641 = v_5572;
            v_5642 = v_5576;
            v_5643 = v_5548;
        }
        uint v_5644 = v_1731 + 108u;
        float v_5646 = 0.003921569f * v_5640;
        uint4 v_5662 = raw_load4_s(rv_A_a00, v_5644);
        uint v_5664 = v_5662.y;
        uint v_5665 = v_5662.z;
        uint v_5666 = v_5662.w;
        float v_5669 = 0.003921569f * v_5642;
        uint4 v_5675 = raw_load4_s(rv_A_a00, (v_1731 + 136u));
        float v_5677 = asfloat(v_5675.y);
        float v_5678 = asfloat(v_5675.z);
        float v_5679 = asfloat(v_5675.w);
        float v_5681 = 0.003921569f * v_5641;
        float v_5687 = exp2((asfloat(v_5662.x) * v_4954));
        if ((asfloat(v_5675.x) < v_5687)) {
            uint v_5692 = v_1731 + 164u;
            uint v_5707 = raw_load1_s(rv_A_a00, v_5692);
            v_5713 = ((v_5707 == 0u) ? v_5687 : 1.0f);
        } else {
            v_5713 = 0.0f;
        }
        float v_5732 = float((v_5564 >> 24u));
        if (v_4974) {
            uint v_5737 = 2u + v_4854;
            float v_5738 = v_5732 * v_4964;
            uint v_5740 = ((1u + v_4854) * 76u) + 64u;
            uint v_5755 = v_540_1_64.x;
            uint v_5764 = v_540_2_64.x;
            v_5775 = mad(float((v_5764 >> 24u)), v_4978, mad(float((v_5755 >> 24u)), v_4983, v_5738));
        } else {
            v_5775 = v_5732;
        }
        float v_5782 = exp2((asfloat(v_5664) * v_4954));
        float v_5789 = (0.003921569f * v_5775) * v_5713;
        if ((v_5677 < v_5782)) {
            uint v_5794 = v_1731 + 168u;
            uint v_5809 = raw_load1_s(rv_A_a00, v_5794);
            v_5815 = ((v_5809 == 0u) ? v_5782 : 1.0f);
        } else {
            v_5815 = 0.0f;
        }
        uint v_5816 = v_4861 + 68u;
        uint v_5831 = v_540_4861_60.z;
        float v_5836 = float(((v_5831 >> 16u) & 255u));
        if (v_4974) {
            uint v_5841 = 2u + v_4854;
            float v_5842 = v_5836 * v_4964;
            uint v_5844 = ((1u + v_4854) * 76u) + 68u;
            uint v_5859 = v_540_1_64.y;
            uint v_5868 = v_540_2_64.y;
            float v_5878 = mad(float(((v_5868 >> 16u) & 255u)), v_4978, mad(float(((v_5859 >> 16u) & 255u)), v_4983, v_5842));
            v_5881 = v_5878;
        } else {
            v_5881 = v_5836;
        }
        float v_5886 = mad((0.003921569f * v_5881), v_5815, v_4404);
        uint v_5888 = v_4861 + 24u;
        uint v_5903 = v_540_4861_12.w;
        uint v_5904 = v_5903;
        uint v_5906 = v_4861 + 60u;
        uint v_5911 = v_540_4861_60.x;
        uint v_5912 = v_5911;
        float v_5921 = 0.003921569f * float((v_5904 >> 24u));
        float v_5926 = 0.003921569f * float(((v_5904 >> 16u) & 255u));
        bool v_5928 = 0u == (16777216u & v_5912);
        float v_5930 = float((v_5904 & 255u));
        float v_5934 = float(((v_5904 >> 8u) & 255u));
        uint v_5979 = 0u;
        uint v_6033 = 0u;
        if (v_4974) {
            float v_5944 = 0.003921569f * (v_5928 ? v_5926 : float(((v_5912 >> 16u) & 255u)));
            float v_5945 = v_5928 ? v_5921 : v_5944;
            uint v_5946 = 1u + v_4854;
            float v_5947 = v_5934 * v_4964;
            float v_5948 = v_5930 * v_4964;
            float v_5954 = (v_5928 ? v_5926 : v_5944) * v_4964;
            uint v_5955 = v_5946 * 76u;
            uint v_5956 = v_5955 + 24u;
            uint v_5971 = raw_load1_s(rv_A_540, v_5956);
            uint v_5972 = v_5971;
            v_5979 = raw_load1_s(rv_A_540, (v_5955 + 60u));
            uint v_5980 = v_5979;
            float v_5990 = float(((v_5972 >> 16u) & 255u));
            bool v_6004 = 1u == (1u & (v_5980 >> 24u));
            float v_6011 = 0.003921569f * (v_6004 ? float(((v_5980 >> 16u) & 255u)) : v_5990);
            uint v_6013 = 2u + v_4854;
            float v_6014 = float((v_5972 & 255u)) * v_4983;
            uint v_6019 = v_6013 * 76u;
            uint v_6025 = raw_load1_s(rv_A_540, (v_6019 + 24u));
            uint v_6026 = v_6025;
            v_6033 = raw_load1_s(rv_A_540, (v_6019 + 60u));
            float v_6034 = asfloat(v_6033);
            bool v_6055 = 1u == (1u & (asuint(v_6034) >> 24u));
            float v_6062 = 0.003921569f * (v_6055 ? float(((asuint(v_6034) >> 16u) & 255u)) : v_6034);
            float v_6067 = mad((v_6055 ? v_6062 : (0.003921569f * float(((v_6026 >> 16u) & 255u)))), v_4978, mad((v_6004 ? v_6011 : (0.003921569f * v_5990)), v_4983, v_5954));
            float v_6068 = mad((v_6055 ? v_6062 : (0.003921569f * float((v_6026 >> 24u)))), v_4978, mad((v_6004 ? v_6011 : (0.003921569f * float((v_5972 >> 24u)))), v_4983, (v_5945 * v_4964)));
            float v_6069 = mad(float((v_6026 & 255u)), v_4978, (v_6014 + v_5948));
            float v_6070 = mad(float(((v_6026 >> 8u) & 255u)), v_4978, ((float(((v_5972 >> 8u) & 255u)) * v_4983) + v_5947));
            float v_6071 = v_6068 - v_6067;
            v_6085 = mad(v_6071, v_390, v_6067);
            v_6086 = v_5946;
            v_6087 = asfloat(v_6013);
            v_6088 = v_6071;
            v_6089 = mad((0.003921569f * (v_6070 - v_6069)), v_389, (0.003921569f * v_6069));
            v_6090 = v_6014;
        } else {
            v_6085 = v_5926;
            v_6086 = v_5912;
            v_6087 = v_5934;
            v_6088 = v_5930;
            v_6089 = v_5643;
            v_6090 = v_5921;
        }
        if (v_4974) {
            v_6118 = v_6085;
            v_6119 = v_6086;
            v_6120 = asuint(v_6087);
            v_6121 = v_6089;
        } else {
            float v_6099 = 0.003921569f * (v_5928 ? v_6085 : float(((v_6086 >> 16u) & 255u)));
            float v_6105 = v_5928 ? v_6085 : v_6099;
            v_6118 = mad(((v_5928 ? v_6090 : v_6099) - v_6105), v_390, v_6105);
            v_6119 = (1u + v_4854);
            v_6120 = (2u + v_4854);
            v_6121 = (0.003921569f * mad((v_6087 - v_6088), v_389, v_6088));
        }
        uint v_6137 = v_5911;
        float v_6141 = mad(v_4417, v_6121, v_4752);
        float v_6145 = mad(v_6118, v_4417, v_4751);
        float v_6154 = 0.003921569f * float((v_6137 & 255u));
        float v_6158 = 0.003921569f * float(((v_6137 >> 8u) & 255u));
        if (v_4974) {
            uint v_6163 = (v_6120 * 76u) + 60u;
            uint v_6178 = v_6033;
            uint v_6179 = v_6178;
            uint v_6187 = v_5979;
            uint v_6188 = v_6187;
            float v_6213 = mad(0.003921569f, mad(float((v_6179 & 255u)), v_4978, (float((v_6188 & 255u)) * v_4983)), (v_6154 * v_4964));
            float v_6215 = mad(0.003921569f, mad(float(((v_6179 >> 8u) & 255u)), v_4978, (float(((v_6188 >> 8u) & 255u)) * v_4983)), (v_6158 * v_4964));
            v_6218 = v_6215;
            v_6219 = v_6213;
        } else {
            v_6218 = v_6158;
            v_6219 = v_6154;
        }
        uint v_6220 = v_4861 + 12u;
        uint v_6235 = v_540_4861_12.x;
        uint v_6236 = v_6235;
        uint v_6244 = raw_load1_s(rv_A_540, ((v_6120 * 76u) + 12u));
        uint v_6245 = v_6244;
        uint v_6253 = raw_load1_s(rv_A_540, ((v_6119 * 76u) + 12u));
        uint v_6254 = v_6253;
        float v_6258 = mad(v_6219, v_4417, v_4754);
        float v_6261 = v_4437;
        float v_6272 = v_6218 * v_4417;
        uint v_6275 = (v_6137 >> 27u) & 1u;
        float v_6281 = v_4439;
        float v_6290 = exp2((asfloat(v_5665) * v_4954));
        float v_6293 = v_4441;
        float v_6304 = rsqrt(quant_f16(mad(v_6293, v_6293, quant_f16(mad(v_6281, v_6281, quant_f16((v_6261 * v_6261)))))));
        float v_6311 = quant_f16(v_6304);
        float v_6336 = mad(qf_81, quant_f16(mad(v_6311, v_6281, 0.0f)), mad(qf_80, quant_f16(mad(v_6311, v_6261, 0.0f)), 0.0f));
        float v_6348 = max(0.0001f, abs(mad(qf_76, quant_f16(mad(v_6311, v_6293, 0.0f)), v_6336)));
        float v_6362 = max_zero(f16tof32((v_6254 >> 16u)));
        float v_6375 = min(f16tof32((v_6245 >> 16u)), (((0.0f < f16tof32((v_6245 & 65535u))) ? (1.0f / v_6348) : v_6348) * v_6362));
        float v_6387 = -1.442695f * max_zero(mad(abs(f16tof32(v_6245)), (v_6375 - v_6362), v_6362));
        float v_6400 = mad((-1.0f + exp2(mad(v_6387, f16tof32(v_6236), 0.0f))), v_4417, 1.0f);
        float v_6403 = mad((-1.0f + exp2(mad(v_6387, f16tof32((v_6236 >> 16u)), 0.0f))), v_4417, 1.0f);
        float v_6405 = mad((-1.0f + exp2(mad(v_6387, f16tof32(v_6254), 0.0f))), v_4417, 1.0f);
        if ((v_5678 < v_6290)) {
            uint v_6410 = v_1731 + 172u;
            uint v_6425 = raw_load1_s(rv_A_a00, v_6410);
            v_6431 = ((v_6425 == 0u) ? v_6290 : 1.0f);
        } else {
            v_6431 = 0.0f;
        }
        float v_6442 = (0.003921569f * v_6431) * float((v_5029 & 255u));
        if ((0.01f < v_6442)) {
            uint v_6446 = v_4861 + 32u;
            uint v_6461 = raw_load1_s(rv_A_540, v_6446);
            uint v_6462 = v_6461;
            float v_6464 = sqrt(v_5191);
            float v_6472 = sqrt(v_5193);
            float v_6475 = 0.003921569f * float(((v_5029 >> 8u) & 255u));
            float v_6476 = sqrt(v_5195);
            float v_6509 = (0u != v_5197) ? 1.0f : 0.0f;
            float v_6522 = mad(v_6509, mad(0.003921569f, float(((v_6462 >> 8u) & 255u)), (-0.0f - v_6472)), v_6472) * v_6442;
            float v_6527 = mad(v_6509, mad(0.003921569f, float(((v_6462 >> 16u) & 255u)), (-0.0f - v_6476)), v_6476) * v_6442;
            v_6530 = v_6527;
            v_6531 = v_6522;
            v_6532 = (mad(v_6509, mad(0.003921569f, float((v_6462 & 255u)), (-0.0f - v_6464)), v_6464) * v_6442);
            v_6533 = mad(0.007843138f, float(((v_5029 >> 16u) & 255u)), -1.0f);
            v_6534 = 8u;
            v_6535 = (v_6475 * v_5193);
            v_6536 = (v_6475 * v_5191);
            v_6537 = (v_6475 * v_5195);
        } else {
            v_6530 = 0.0f;
            v_6531 = 0.0f;
            v_6532 = 0.0f;
            v_6533 = asfloat(v_193);
            v_6534 = 0u;
            v_6535 = v_5193;
            v_6536 = v_5191;
            v_6537 = v_5195;
        }
        float v_6544 = exp2((asfloat(v_5666) * log2(v_4417)));
        if ((v_5679 < v_6544)) {
            uint v_6549 = v_1731 + 176u;
            uint v_6564 = raw_load1_s(rv_A_a00, v_6549);
            v_6570 = ((v_6564 == 0u) ? v_6544 : 1.0f);
        } else {
            v_6570 = 0.0f;
        }
        uint v_6586 = v_5831;
        uint v_6596 = v_6586 >> 24u;
        float v_6606 = (0.011764707f * v_6570) * float(((v_6586 >> 8u) & 255u));
        float v_6608 = mad(mad(0.011764707f, float((v_6586 & 255u)), -1.0f), v_6570, 1.0f);
        float v_6609 = (0u != v_6596) ? v_4936 : 0.0f;
        if ((1u == (1u & (v_4790 >> 13u)))) {
            v_6637 = mad((0.003921569f * v_4417), float((v_5564 >> 24u)), v_5789);
            v_6638 = v_331;
        } else {
            v_6637 = v_5789;
            v_6638 = 0u;
        }
        float v_6643 = v_4422 * v_4417;
        v_6660 = v_5170;
        v_6661 = v_5171;
        v_6662 = v_5886;
        v_6663 = v_5172;
        v_6664 = v_6145;
        v_6665 = v_6141;
        v_6666 = v_6609;
        v_6667 = v_6637;
        v_6668 = v_6530;
        v_6669 = v_6275;
        v_6670 = v_6531;
        v_6671 = (0.5f * (-1.0f + v_6608));
        v_6672 = v_6532;
        v_6673 = v_6606;
        v_6674 = v_6596;
        v_6675 = v_6258;
        v_6676 = v_5544;
        v_6677 = v_5545;
        v_6678 = v_5546;
        v_6679 = v_5547;
        v_6680 = v_6272;
        v_6681 = v_6405;
        v_6682 = v_6403;
        v_6683 = v_6400;
        v_6684 = v_6533;
        v_6685 = v_6534;
        v_6686 = mad(v_6643, v_6537, v_4755);
        v_6687 = mad(v_6643, v_6536, v_4756);
        v_6688 = mad(v_6643, v_6535, v_4757);
        v_6689 = v_5669;
        v_6690 = v_5646;
        v_6691 = v_5681;
        v_6692 = v_4986;
        v_6693 = v_6638;
    } else {
        v_6660 = v_4402;
        v_6661 = v_4403;
        v_6662 = v_4404;
        v_6663 = v_4405;
        v_6664 = v_4751;
        v_6665 = v_4752;
        v_6666 = 0.0f;
        v_6667 = 0.0f;
        v_6668 = 0.0f;
        v_6669 = 0u;
        v_6670 = 0.0f;
        v_6671 = 0.0f;
        v_6672 = 0.0f;
        v_6673 = 0.0f;
        v_6674 = 0u;
        v_6675 = v_4754;
        v_6676 = 0.0f;
        v_6677 = 0.0f;
        v_6678 = 0.0f;
        v_6679 = 0.0f;
        v_6680 = 0.0f;
        v_6681 = 1.0f;
        v_6682 = 1.0f;
        v_6683 = 1.0f;
        v_6684 = asfloat(v_193);
        v_6685 = 0u;
        v_6686 = v_4755;
        v_6687 = v_4756;
        v_6688 = v_4757;
        v_6689 = 0.0f;
        v_6690 = 0.0f;
        v_6691 = 0.0f;
        v_6692 = v_4622;
        v_6693 = 0u;
    }
    if (((v_176 & 64u) != 0u)) {
        v_6952 = 0.0f;
        v_6953 = 0.0f;
        v_6954 = 0.0f;
        v_6955 = 0.0f;
    } else {
        uint v_6697 = v_1780 + 60u;
        uint v_6712 = g_aa0_48.w;
        uint v_6713 = v_6712;
        uint2 v_6719 = raw_load2_s(rv_A_aa0, v_1780);
        uint v_6720 = v_6719.x;
        uint v_6727 = g_aa0_48.x;
        uint v_6728 = v_6727;
        uint v_6730 = v_6719.y;
        uint v_6737 = raw_load1_s(rv_A_aa0, (v_1780 + 92u));
        uint v_6738 = v_6737;
        uint v_6740 = v_1731 + 76u;
        uint2 v_6755 = raw_load2_s(rv_A_a00, v_6740);
        float v_6782 = quant_f16(v_82);
        float v_6789 = v_1749 * (0.19607845f * float((v_6738 >> 24u)));
        float4 v_6807 = heap_tex2d((v_305 & 0x07ffffffu)).Sample(s67, float2(mad(v_6789, v_37, asfloat(v_6755.x)), mad(v_6789, v_39, asfloat(v_6755.y))));
        uint2 v_6816 = raw_load2_s(rv_A_a00, (v_1731 + 44u));
        uint v_6818 = v_6816.y;
        float v_6832 = -0.0f - asfloat(v_6816.x);
        float v_6851 = saturate((asfloat(v_6818) * mad(v_6832, (1.0f - v_6807.y), 1.0f)));
        float v_6867 = saturate(((0.003921569f * mad(float((v_6730 & 255u)), v_6782, float(((v_6730 >> 8u) & 255u)))) * v_6851));
        float v_6876 = (0.003921569f * saturate((asfloat(v_6818) * mad(v_6832, (1.0f - v_6807.z), 1.0f)))) * float(((v_6738 >> 16u) & 255u));
        float v_6881 = (0.003921569f * saturate((asfloat(v_6818) * mad(v_6832, (1.0f - v_6807.x), 1.0f)))) * float(((v_6738 >> 8u) & 255u));
        float v_6894 = ((1u == (1u & (v_6728 >> 21u))) ? v_6876 : 0.0f) + ((1u == (1u & (v_6728 >> 18u))) ? v_6881 : 0.0f);
        float v_6898 = ((1u == (1u & (v_6728 >> 22u))) ? v_6876 : 0.0f) + ((1u == (1u & (v_6728 >> 19u))) ? v_6881 : 0.0f);
        float v_6901 = mad(mad(0.007843138f, float(((v_6713 >> 8u) & 255u)), -1.0f), v_6881, ((0.003921569f * mad(float((v_6720 & 255u)), v_6782, float(((v_6720 >> 8u) & 255u)))) * v_6851));
        float v_6917 = ((1u == (1u & (v_6728 >> 23u))) ? v_6876 : 0.0f) + ((1u == (1u & (v_6728 >> 20u))) ? v_6881 : 0.0f);
        float v_6934 = (0.039215688f * saturate((v_6894 + ((1u == (1u & (v_6728 >> 24u))) ? v_6867 : 0.0f)))) * float((v_6713 & 255u));
        float v_6942 = clamp(mad(mad(0.007843138f, float((v_6713 >> 24u)), -1.0f), v_6876, v_6901), -1.0f, 1.0f);
        float v_6948 = (0.039215688f * saturate((v_6898 + ((1u == (1u & (v_6728 >> 25u))) ? v_6867 : 0.0f)))) * float(((v_6713 >> 16u) & 255u));
        v_6952 = v_6942;
        v_6953 = v_6948;
        v_6954 = saturate((v_6917 + ((1u == (1u & (v_6728 >> 26u))) ? v_6867 : 0.0f)));
        v_6955 = v_6934;
    }
    float v_6964 = max(v_6688, v_6686);
    float v_6968 = min(v_6688, v_6686);
    bool v_6970 = v_6688 < v_6686;
    uint v_6971 = v_1780 + 56u;
    uint v_6986 = g_aa0_48.z;
    uint v_6987 = v_6986;
    float v_6995 = min(v_6687, v_6964);
    float v_7000 = max(v_6687, v_6964);
    float v_7013 = 0.003921569f * v_4417;
    float v_7016 = v_7000 - min(v_6995, v_6968);
    uint v_7033 = (v_1776 << 1u) + v_1776;
    float v_7036 = mad((v_6995 - v_6968), (1.0f / mad(6.0f, v_7016, 1e-10f)), ((v_6687 < v_6964) ? (v_6970 ? 0.6666667f : -0.33333334f) : (v_6970 ? -1.0f : 0.0f)));
    float v_7043 = float(((v_6987 >> 8u) & 255u));
    float v_7045 = float((v_6987 & 255u));
    float v_7053 = v_7016 * (1.0f / (1e-10f + v_7000));
    float v_7059 = float(((v_6987 >> 16u) & 255u)) * v_4416;
    float v_7063 = saturate(mad((-0.0f - (v_7013 * v_6955)), v_7045, v_6675));
    float v_7069 = (-0.5f + v_382) * ((1.0f - v_6692) * 2.0f);
    uint v_7071 = 2147483647u & asuint(v_7036);
    float v_7075 = saturate(mad((v_7013 * v_6953), v_7045, v_6680));
    float v_7081 = v_7043 * v_4418;
    float v_7085 = v_7045 * v_4417;
    float v_7093 = saturate(mad((0.003921569f * mad(v_7045, v_4417, mad(v_7043, v_4418, v_7059))), v_6954, v_6664));
    uint v_7095 = 2u + v_7033;
    bool v_7096 = 0.0f > v_7069;
    uint v_7033_28 = raw_load1_s(rv_A_540, (v_7033 * 76u) + 28u);
    uint v_7095_28 = raw_load1_s(rv_A_540, (v_7095 * 76u) + 28u);
    if (v_7096) {
        float v_7105 = saturate((-0.0f - v_7069));
        uint v_7107 = (v_7095 * 76u) + 28u;
        uint v_7123 = v_7095_28;
        uint v_7132 = v_7033_28;
        float v_7136 = 1.0f - v_7053;
        float v_7148 = mad(float(((v_7132 >> 16u) & 255u)), (v_4418 + v_4417), (float(((v_7123 >> 16u) & 255u)) * v_4416));
        float v_7152 = mad((-0.003921569f * v_7148), v_7105, 1.0f);
        v_7164 = (v_7152 * v_7000);
        v_7165 = mad((-0.0f - v_7152), v_7136, 1.0f);
        v_7166 = v_7136;
        v_7167 = v_7152;
    } else {
        v_7164 = v_7000;
        v_7165 = v_6954;
        v_7166 = v_7053;
        v_7167 = v_7069;
    }
    if (v_7096) {
        v_7232 = v_7164;
        v_7233 = v_7165;
    } else {
        float v_7174 = saturate(v_7167);
        uint v_7176 = (v_7095 * 76u) + 28u;
        uint v_7192 = v_7095_28;
        uint v_7201 = v_7033_28;
        float v_7218 = -0.003921569f * mad(float((v_7201 >> 24u)), (v_4418 + v_4417), (float((v_7192 >> 24u)) * v_4416));
        float v_7219 = mad(v_7218, v_7174, 1.0f);
        v_7232 = mad((-0.0f - v_7219), (1.0f - v_7164), 1.0f);
        v_7233 = (v_7219 * v_7166);
    }
    if (((0.0f < v_6952) || (0.0f > v_6952))) {
        float v_7240 = v_7059 + v_7085;
        uint v_7242 = (v_7095 * 76u) + 28u;
        uint v_7258 = v_7095_28;
        uint v_7267 = v_7033_28;
        float v_7293 = mad(float(((v_7258 >> 8u) & 255u)), v_4416, (float(((v_7267 >> 8u) & 255u)) * (v_4417 + v_4418)));
        float v_7298 = mad((-0.0f - (0.003921569f * v_7293)), ((0.003921569f * v_6952) * (v_7240 + v_7081)), 1.0f);
        v_7310 = mad((-0.0f - v_7298), (1.0f - v_7232), 1.0f);
        v_7311 = (v_7298 * v_7233);
    } else {
        v_7310 = v_7232;
        v_7311 = v_7233;
    }
    float v_7339 = mad((-1.0f + saturate((2.0f - abs(mad(6.0f, asfloat(v_7071), -2.0f))))), v_7311, 1.0f) * v_7310;
    float v_7344 = mad((-1.0f + saturate((2.0f - abs(mad(6.0f, asfloat(v_7071), -4.0f))))), v_7311, 1.0f) * v_7310;
    float v_7349 = mad((-1.0f + saturate((abs(mad(asfloat(v_7071), 6.0f, -3.0f)) + -1.0f))), v_7311, 1.0f) * v_7310;
    if (((v_176 & 4u) != 0u)) {
        v_8271 = v_397;
        v_8272 = v_367;
        v_8273 = v_2617;
        v_8274 = v_2618;
        v_8275 = v_2619;
        v_8276 = v_2620;
        v_8277 = v_2621;
        v_8278 = v_7093;
        v_8279 = v_4407;
        v_8280 = v_6665;
        v_8281 = v_6668;
        v_8282 = v_6670;
        v_8283 = v_6672;
        v_8284 = v_7339;
        v_8285 = v_7349;
        v_8286 = v_7344;
        v_8287 = v_7063;
        v_8288 = v_7075;
        v_8289 = v_6684;
        v_8290 = v_4417;
        v_8291 = v_6685;
    } else {
        uint v_7356 = v_210 & 0x07ffffffu;
        Texture2DArray<float4> tex_3 = heap_tex2darr(v_7356);
        if ((0.0f < (v_4415 + v_1580))) {
            uint v_7361 = v_1731 + 480u;
            uint v_7362 = v_1731 + 712u;
            uint v_7377 = raw_load1_s(rv_A_a00, v_7361);
            uint v_7383 = raw_load1_s(rv_A_a00, v_7362);
            uint4 v_7392 = raw_load4_s(rv_A_a00, (v_1731 + 748u));
            float v_7396 = asfloat(v_7392.z);
            uint4 v_7402 = raw_load4_s(rv_A_a00, (v_1731 + 592u));
            float v_7403 = asfloat(v_7402.x);
            uint v_7404 = v_7402.y;
            float v_7405 = asfloat(v_7402.z);
            uint4 v_7415 = raw_load4_s(rv_A_a00, (v_1731 + 324u));
            float v_7416 = asfloat(v_7415.x);
            float v_7418 = asfloat(v_7415.z);
            uint4 v_7424 = raw_load4_s(rv_A_a00, (v_1731 + 660u));
            float v_7425 = asfloat(v_7424.x);
            float v_7427 = asfloat(v_7424.z);
            uint2 v_7433 = raw_load2_s(rv_A_a00, (v_1731 + 692u));
            float v_7434 = asfloat(v_7433.x);
            uint v_7440 = raw_load1_s(rv_A_a00, (v_1731 + 872u));
            float v_7441 = asfloat(v_7440);
            uint2 v_7448 = raw_load2_s(rv_A_a00, (v_1731 + 764u));
            float v_7449 = asfloat(v_7448.x);
            uint4 v_7453 = cbv_load4(rv_C_0, 336u);
            float v_7454 = asfloat(v_7453.y);
            float v_7461 = max(v_4415, v_1580);
            float v_7467 = v_1749 * asfloat(v_7377);
            uint v_7472 = raw_load1_s(rv_A_a00, (v_1731 + 620u));
            uint3 v_7480 = raw_load3_s(rv_A_a00, (v_1731 + 240u));
            uint v_7488 = raw_load1_s(rv_A_a00, (v_1731 + 40u));
            uint v_7494 = raw_load1_s(rv_A_a00, (v_1731 + 200u));
            float v_7499 = v_7467 * v_37;
            float v_7500 = float(v_7383);
            float v_7503 = v_7467 * v_39;
            uint2 v_7511 = raw_load2_s(rv_A_a00, (v_1731 + 556u));
            float v_7512 = asfloat(v_7511.x);
            bool v_7514 = v_7454 >= 0.0f;
            float4 v_7518 = heap_tex2darr((v_212 & 0x07ffffffu)).Sample(s75, float3(v_7499, v_7503, v_7500));
            float4 v_7523 = tex_3.Sample(s75, float3(v_7499, v_7503, round(trunc((v_7514 ? v_7454 : v_7500)))));
            float v_7536 = saturate(((v_7461 - v_7441) * (1.0f / (1.0f - v_7441))));
            float v_7537 = v_7536 * v_7536;
            float v_7538 = mad(v_7536, -2.0f, 3.0f);
            float v_7550 = saturate(mad((-0.0f - (asfloat(v_7488) * v_7537)), v_7538, v_7063));
            float v_7553 = saturate(mad((asfloat(v_7494) * v_7537), v_7538, v_7075));
            float v_7566 = saturate((mad(f16tof32(v_677), 1.0f, (-0.0f - (asfloat(v_7392.y) - v_7396))) * (1.0f / v_7396)));
            float v_7573 = saturate(((v_7461 - v_7434) * (1.0f / (asfloat(v_7433.y) - v_7434))));
            float v_7598 = ((v_7566 * v_7566) * mad(v_7566, -2.0f, 3.0f)) * max(asfloat(v_7392.x), (asfloat(v_7472) * v_1580));
            float v_7605 = (v_7573 * v_7573) * mad(v_7573, -2.0f, 3.0f);
            float v_7607 = mad((-0.0f - asfloat(v_7392.w)), v_7598, 1.0f);
            float v_7610 = mad(mad(v_7607, asfloat(v_7480.x), (-0.0f - v_7349)), v_7605, v_7349);
            float v_7616 = mad(mad(v_7607, asfloat(v_7480.y), (-0.0f - v_7339)), v_7605, v_7339);
            float v_7618 = mad(mad(v_7607, asfloat(v_7480.z), (-0.0f - v_7344)), v_7605, v_7344);
            float v_7629 = saturate(((v_7461 - v_7425) * (1.0f / (asfloat(v_7424.y) - v_7425))));
            float v_7635 = (-0.5f + v_7518.z) * (v_7403 + v_7403);
            float v_7647 = mad(((v_7629 * v_7629) * mad((asfloat(v_7415.w) - v_7418), v_7635, (v_7418 - v_6665))), mad(v_7629, -2.0f, 3.0f), v_6665);
            float v_7650 = mad((asfloat(v_7415.y) - v_7416), v_7635, v_7416);
            float v_7664 = saturate(((v_7461 - v_7427) * (1.0f / (asfloat(v_7424.w) - v_7427))));
            float v_7671 = (v_7664 * v_7664) * mad(v_7598, mad((asfloat(v_7448.y) - v_7449), v_7635, (v_7449 - v_7650)), (v_7650 - v_7093));
            float v_7672 = mad(v_7671, mad(v_7664, -2.0f, 3.0f), v_7093);
            float v_7675 = v_1580 - v_7512;
            float v_7676 = 1.0f / (asfloat(v_7511.y) - v_7512);
            float v_7682 = saturate((v_7675 * v_7676));
            float v_7689 = saturate((((-0.0f - v_7675) * v_7676) + 1.0f));
            float v_7693 = mad((-0.0f - v_7682), v_2621, v_2621);
            float v_7699 = v_7689 * v_367;
            float v_7705 = v_7689 * v_397;
            float v_7711 = v_7689 * v_2619;
            float v_7717 = v_7689 * v_2620;
            float v_7733 = saturate(((v_7461 - v_7405) * (1.0f / (asfloat(v_7402.w) - v_7405))));
            float v_7742 = mad(mad((asfloat(v_7404) * mad(v_7523.x, 2.0f, -1.0f)), v_7733, (-0.0f - v_2617)), v_7461, v_2617);
            float v_7745 = mad(v_7682, (1.0f - v_4407), v_4407);
            float v_7747 = mad(mad((asfloat(v_7404) * mad(v_7523.y, 2.0f, -1.0f)), v_7733, (-0.0f - v_2618)), v_7461, v_2618);
            float v_7752 = (1.0f - v_7461) * v_4417;
            if ((0.0f < v_1580)) {
                uint v_7757 = v_1731 + 720u;
                uint3 v_7772 = raw_load3_s(rv_A_a00, v_7757);
                float v_7781 = v_1749 * asfloat(v_7772.z);
                uint3 v_7786 = raw_load3_s(rv_A_a00, (v_1731 + 632u));
                uint v_7787 = v_7786.x;
                float v_7788 = asfloat(v_7786.y);
                float4 v_7800 = tex_3.Sample(s75, float3((v_7781 * v_37), (v_7781 * v_39), round(trunc((v_7514 ? v_7454 : float(v_7772.x))))));
                float v_7811 = saturate(((v_1580 - v_7788) * (1.0f / (asfloat(v_7786.z) - v_7788))));
                float v_7818 = asfloat(v_7787) * mad(v_7800.x, 2.0f, -1.0f);
                float v_7822 = asfloat(v_7787) * mad(v_7800.y, 2.0f, -1.0f);
                v_7832 = mad(v_7822, v_7811, v_7705);
                v_7833 = mad(v_7818, v_7811, v_7699);
                v_7834 = v_7742;
                v_7835 = v_7747;
                v_7836 = mad(v_7818, v_7811, v_7711);
                v_7837 = mad(v_7822, v_7811, v_7717);
                v_7838 = v_7693;
                v_7839 = v_7672;
                v_7840 = v_7745;
                v_7841 = v_7647;
                v_7842 = v_7616;
                v_7843 = v_7610;
                v_7844 = v_7618;
                v_7845 = v_7550;
                v_7846 = v_7553;
                v_7847 = v_7752;
            } else {
                v_7832 = v_7705;
                v_7833 = v_7699;
                v_7834 = v_7742;
                v_7835 = v_7747;
                v_7836 = v_7711;
                v_7837 = v_7717;
                v_7838 = v_7693;
                v_7839 = v_7672;
                v_7840 = v_7745;
                v_7841 = v_7647;
                v_7842 = v_7616;
                v_7843 = v_7610;
                v_7844 = v_7618;
                v_7845 = v_7550;
                v_7846 = v_7553;
                v_7847 = v_7752;
            }
        } else {
            v_7832 = v_397;
            v_7833 = v_367;
            v_7834 = v_2617;
            v_7835 = v_2618;
            v_7836 = v_2619;
            v_7837 = v_2620;
            v_7838 = v_2621;
            v_7839 = v_7093;
            v_7840 = v_4407;
            v_7841 = v_6665;
            v_7842 = v_7339;
            v_7843 = v_7349;
            v_7844 = v_7344;
            v_7845 = v_7063;
            v_7846 = v_7075;
            v_7847 = v_4417;
        }
        uint v_7848 = v_1731 + 272u;
        uint4 v_7863 = raw_load4_s(rv_A_a00, v_7848);
        float v_7864 = asfloat(v_7863.x);
        float v_7865 = asfloat(v_7863.y);
        float v_7866 = asfloat(v_7863.z);
        float v_7873 = saturate(asfloat(v_7863.w));
        if ((0.0f >= v_7873)) {
            v_8271 = v_7832;
            v_8272 = v_7833;
            v_8273 = v_7834;
            v_8274 = v_7835;
            v_8275 = v_7836;
            v_8276 = v_7837;
            v_8277 = v_7838;
            v_8278 = v_7839;
            v_8279 = v_7840;
            v_8280 = v_7841;
            v_8281 = v_6668;
            v_8282 = v_6670;
            v_8283 = v_6672;
            v_8284 = v_7842;
            v_8285 = v_7843;
            v_8286 = v_7844;
            v_8287 = v_7845;
            v_8288 = v_7846;
            v_8289 = v_6684;
            v_8290 = v_7847;
            v_8291 = v_6685;
        } else {
            uint v_7877 = (v_685 << 5u) | 24u;
            uint v_7893 = v_g1c0;
            if (((v_7893 & 131072u) == 0u)) {
                v_7923 = 0u;
            } else {
                uint v_7899 = v_1780 + 48u;
                uint v_7914 = g_aa0_48.x;
                v_7923 = ((1u == (1u & (v_7914 >> 3u))) ? 4294967295u : 0u);
            }
            if ((4294967295u == v_7923)) {
                uint v_7927 = v_1731 + 288u;
                uint4 v_7942 = raw_load4_s(rv_A_a00, v_7927);
                float v_7947 = v_78 - asfloat(v_7942.y);
                float v_7948 = v_79 - asfloat(v_7942.x);
                float v_7949 = v_77 - asfloat(v_7942.z);
                float v_7956 = mad((-0.0f - sqrt(mad(v_7949, v_7949, mad(v_7948, v_7948, (v_7947 * v_7947))))), (1.0f / asfloat(v_7942.w)), 1.0f);
                float v_7961 = saturate((3.3333333f * v_7956)) * v_7873;
                if ((0.0f < v_7961)) {
                    uint v_7965 = v_1731 + 712u;
                    uint v_7966 = v_1731 + 480u;
                    uint v_7981 = raw_load1_s(rv_A_a00, v_7965);
                    float v_7991 = mad((-0.0f - v_7961), v_7841, v_7841);
                    float v_7995 = saturate((v_7847 - v_7961));
                    float v_7997 = mad((v_7866 - v_7844), v_7961, v_7844);
                    float v_7999 = mad(v_7961, (1.0f - v_7839), v_7839);
                    uint4 v_8003 = cbv_load4(rv_C_0, 336u);
                    float v_8004 = asfloat(v_8003.y);
                    uint v_8009 = raw_load1_s(rv_A_a00, v_7966);
                    float v_8017 = v_1749 * asfloat(v_8009);
                    float4 v_8028 = tex_3.Sample(s75, float3((v_8017 * v_37), (v_8017 * v_39), round(trunc(((v_8004 >= 0.0f) ? v_8004 : float(v_7981))))));
                    uint3 v_8038 = raw_load3_s(rv_A_a00, (v_1731 + 596u));
                    uint v_8039 = v_8038.x;
                    float v_8040 = asfloat(v_8038.y);
                    uint v_8049 = raw_load1_s(rv_A_a00, (v_1731 + 116u));
                    float v_8051 = mad((v_7864 - v_7843), v_7961, v_7843);
                    float v_8053 = mad((v_7865 - v_7842), v_7961, v_7842);
                    uint v_8062 = raw_load1_s(rv_A_a00, (v_1731 + 144u));
                    float v_8075 = saturate(((v_7961 - v_8040) * (1.0f / (asfloat(v_8038.z) - v_8040))));
                    float v_8076 = exp2((asfloat(v_8049) * log2(v_7961)));
                    float v_8095 = mad(mad((asfloat(v_8039) * mad(v_8028.x, 2.0f, -1.0f)), v_8075, (-0.0f - v_7834)), v_7961, v_7834);
                    float v_8097 = mad(mad((asfloat(v_8039) * mad(v_8028.y, 2.0f, -1.0f)), v_8075, (-0.0f - v_7835)), v_7961, v_7835);
                    if ((asfloat(v_8062) < v_8076)) {
                        uint v_8102 = v_1731 + 172u;
                        uint v_8117 = raw_load1_s(rv_A_a00, v_8102);
                        v_8123 = ((v_8117 == 0u) ? v_8076 : 1.0f);
                    } else {
                        v_8123 = 0.0f;
                    }
                    uint v_8124 = v_7033 * 76u;
                    uint v_8125 = v_8124 + 72u;
                    uint v_8141 = raw_load1_s(rv_A_540, v_8125);
                    uint v_8142 = v_8141;
                    float v_8154 = (0.003921569f * v_8123) * float((v_8142 & 255u));
                    if ((0.01f < v_8154)) {
                        uint v_8158 = v_1780 + 48u;
                        uint v_8173 = raw_load1_s(rv_A_aa0, v_8158);
                        uint v_8174 = v_8173;
                        uint v_8176 = v_8124 + 32u;
                        uint v_8191 = raw_load1_s(rv_A_540, v_8176);
                        uint v_8192 = v_8191;
                        float v_8197 = sqrt(v_8051);
                        float v_8203 = 0.003921569f * float(((v_8142 >> 8u) & 255u));
                        float v_8204 = sqrt(v_8053);
                        float v_8213 = sqrt(v_7997);
                        float v_8241 = (1u == (1u & (v_8174 >> 4u))) ? 1.0f : 0.0f;
                        float v_8246 = mad(mad(v_8241, mad(0.003921569f, float((v_8192 & 255u)), (-0.0f - v_8197)), v_8197), v_8154, v_6672);
                        float v_8249 = mad(mad(v_8241, mad(0.003921569f, float(((v_8192 >> 8u) & 255u)), (-0.0f - v_8204)), v_8204), v_8154, v_6670);
                        float v_8252 = mad(mad(v_8241, mad(0.003921569f, float(((v_8192 >> 16u) & 255u)), (-0.0f - v_8213)), v_8213), v_8154, v_6668);
                        v_8255 = v_8095;
                        v_8256 = v_8097;
                        v_8257 = v_7999;
                        v_8258 = v_7991;
                        v_8259 = v_8252;
                        v_8260 = v_8249;
                        v_8261 = v_8246;
                        v_8262 = (v_8203 * v_8053);
                        v_8263 = (v_8203 * v_8051);
                        v_8264 = (v_8203 * v_7997);
                        v_8265 = mad(0.007843138f, float(((v_8142 >> 16u) & 255u)), -1.0f);
                        v_8266 = v_7995;
                        v_8267 = 8u;
                    } else {
                        v_8255 = v_8095;
                        v_8256 = v_8097;
                        v_8257 = v_7999;
                        v_8258 = v_7991;
                        v_8259 = v_6668;
                        v_8260 = v_6670;
                        v_8261 = v_6672;
                        v_8262 = v_8053;
                        v_8263 = v_8051;
                        v_8264 = v_7997;
                        v_8265 = v_6684;
                        v_8266 = v_7995;
                        v_8267 = v_6685;
                    }
                } else {
                    v_8255 = v_7834;
                    v_8256 = v_7835;
                    v_8257 = v_7839;
                    v_8258 = v_7841;
                    v_8259 = v_6668;
                    v_8260 = v_6670;
                    v_8261 = v_6672;
                    v_8262 = v_7842;
                    v_8263 = v_7843;
                    v_8264 = v_7844;
                    v_8265 = v_6684;
                    v_8266 = v_7847;
                    v_8267 = v_6685;
                }
            } else {
                v_8255 = v_7834;
                v_8256 = v_7835;
                v_8257 = v_7839;
                v_8258 = v_7841;
                v_8259 = v_6668;
                v_8260 = v_6670;
                v_8261 = v_6672;
                v_8262 = v_7842;
                v_8263 = v_7843;
                v_8264 = v_7844;
                v_8265 = v_6684;
                v_8266 = v_7847;
                v_8267 = v_6685;
            }
            v_8271 = v_7832;
            v_8272 = v_7833;
            v_8273 = v_8255;
            v_8274 = v_8256;
            v_8275 = v_7836;
            v_8276 = v_7837;
            v_8277 = v_7838;
            v_8278 = v_8257;
            v_8279 = v_7840;
            v_8280 = v_8258;
            v_8281 = v_8259;
            v_8282 = v_8260;
            v_8283 = v_8261;
            v_8284 = v_8262;
            v_8285 = v_8263;
            v_8286 = v_8264;
            v_8287 = v_7845;
            v_8288 = v_7846;
            v_8289 = v_8265;
            v_8290 = v_8266;
            v_8291 = v_8267;
        }
    }
    uint v_8292 = v_176 & 1024u;
    bool v_8294 = v_8292 == 0u;
    if ((v_8292 != 0u)) {
        v_8358 = 0u;
        v_8359 = 1.0f;
        v_8360 = 0.0f;
        v_8361 = v_8291;
    } else {
        bool v_8297 = 0.0f < v_6667;
        if (((0.0f < v_6666) ? false : !v_8297)) {
            v_8352 = 0u;
            v_8353 = 1.0f;
            v_8354 = 0.0f;
            v_8355 = v_8291;
        } else {
            uint v_8303 = v_1769 + v_6693;
            uint v_8307 = (((v_8303 << 1u) + v_8303) * 76u) + 44u;
            uint v_8323 = raw_load1_s(rv_A_540, v_8307);
            uint v_8324 = v_8323;
            float v_8327 = mad(v_1749, f16tof32(v_8324), 0.0f);
            float4 v_8340 = heap_tex2darr((v_219 & 0x07ffffffu)).Sample(s75, float3((v_8327 * v_37), (v_8327 * v_39), float((v_8324 >> 24u))));
            v_8352 = (v_8297 ? 1u : 0u);
            v_8353 = mad(v_8340.x, 2.0f, -1.0f);
            v_8354 = mad(v_8340.y, 2.0f, -1.0f);
            v_8355 = (v_8297 ? (4u | v_8291) : v_8291);
        }
        v_8358 = v_8352;
        v_8359 = v_8353;
        v_8360 = v_8354;
        v_8361 = v_8355;
    }
    RawView rv_A_6e0 = make_raw(table_entry(tbl_A, 0x6e0u));
    if ((((v_176 & 128u) == 0u) ? !(0.0f < v_6690) : true)) {
        v_10263 = v_8273;
        v_10264 = v_8274;
        v_10265 = v_8278;
        v_10266 = v_8361;
    } else {
        uint v_8381 = v_1731 + 96u;
        float v_8383 = log2(v_8290);
        uint v_8398 = raw_load1_s(rv_A_a00, v_8381);
        uint v_8401 = 256u | v_8361;
        uint v_8406 = raw_load1_s(rv_A_a00, (v_1731 + 124u));
        float v_8413 = exp2((asfloat(v_8398) * v_8383));
        if ((asfloat(v_8406) < v_8413)) {
            uint v_8418 = v_1731 + 152u;
            uint v_8433 = raw_load1_s(rv_A_a00, v_8418);
            v_8439 = ((v_8433 == 0u) ? v_8413 : 1.0f);
        } else {
            v_8439 = 0.0f;
        }
        float v_8441 = v_6691 * v_6691;
        float v_8443 = mad(v_1749, v_39, 256.0f);
        float v_8445 = mad(v_1749, v_37, 256.0f);
        uint3 v_rain_6e0 = raw_load3_s(rv_A_6e0, 1656u);
        uint v_8462 = v_rain_6e0.x;
        float v_8471 = QuadReadLaneAt(v_8443, 1u);
        float v_8472 = QuadReadLaneAt(v_8443, 0u);
        float v_8473 = QuadReadLaneAt(v_8445, 1u);
        float v_8474 = QuadReadLaneAt(v_8445, 0u);
        float v_8476 = QuadReadLaneAt(v_8443, 2u);
        float v_8490 = v_8471 - v_8472;
        float v_8497 = QuadReadLaneAt(v_8445, 2u);
        float v_8500 = 1.0f / float(uint(ceil(sqrt(max(1.0f, (7698.0044f * (1.0f / max(0.0001f, v_8441))))))));
        float v_8509 = 1.0f / v_8500;
        float v_8530 = max(((abs((v_8497 - v_8474)) + abs((v_8473 - v_8474))) * v_8509), ((abs((v_8476 - v_8472)) + abs(v_8490)) * v_8509));
        float v_8550 = max_zero(log2(max(0.0001f, (asfloat(v_8462) * v_8530))));
        float v_8556 = (v_6690 * v_6690) * v_6690;
        float v_8559 = v_6689 * v_6689;
        bool v_8561 = 0.0001f > v_8550;
        if (v_8561) {
            float v_9103, v_9104, v_9105, _unused_nz;
            rain_ripple(float2(v_8445 * v_8509, v_8443 * v_8509), v_8556, v_8559, v_rain_6e0.yz, v_9104, _unused_nz, v_9105, v_9103);
            v_10244 = v_8278;
            v_10245 = v_9103;
            v_10246 = v_9104;
            v_10247 = v_9105;
        } else {
            float v_9110 = exp2((-0.0f - v_8550));
            float v_9127 = v_9110 * v_6689;
            float v_9128 = sqrt(mad((v_8559 * v_8556), (1.0f - v_9110), (v_8278 * v_8278)));
            float v_9130 = v_9127 * v_9127;
            if ((0.0001f <= v_9130)) {
                float v_9134 = floor(v_8550);
                float v_9137 = frac_lt1(v_8550);
                float v_9146 = 1.0f / (exp2(v_9134) * v_8500);
                float v_9675, v_9676, v_9677, v_9678;
                rain_ripple(float2(v_8445 * v_9146, v_8443 * v_9146), v_8556, v_9130, v_rain_6e0.yz, v_9675, v_9676, v_9678, v_9677);
                float v_9684 = 1.0f / (exp2(1.0f + v_9134) * v_8500);
                float v_10209, v_10210, v_10211, v_10212;
                rain_ripple(float2(v_8443 * v_9684, v_8445 * v_9684), v_8556, v_9130, v_rain_6e0.yz, v_10209, v_10210, v_10211, v_10212);
                float v_10220 = mad((v_10212 - v_9677), v_9137, v_9677);
                float v_10224 = mad((v_10211 - v_9678), v_9137, v_9678);
                float v_10226 = mad((v_10210 - v_9676), v_9137, v_9676);
                float v_10229 = rsqrt(mad(v_10226, v_10226, mad(v_10224, v_10224, (v_10220 * v_10220))));
                v_10244 = v_9128;
                v_10245 = (v_10229 * v_10220);
                v_10246 = ((0.5f > v_9137) ? v_9675 : v_10209);
                v_10247 = (v_10229 * v_10224);
            } else {
                v_10244 = v_9128;
                v_10245 = 0.0f;
                v_10246 = 1.0f;
                v_10247 = 0.0f;
            }
        }
        bool v_10249 = 0.0f < v_10246;
        v_10263 = (v_10249 ? mad(v_10247, v_8439, v_8273) : v_8273);
        v_10264 = (v_10249 ? mad(v_10245, v_8439, v_8274) : v_8274);
        v_10265 = v_10244;
        v_10266 = v_8401;
    }
    if (v_8294) {
        if (((0.0f < v_6666) ? false : !(0.0f < v_6667))) {
            v_10323 = 1.0f;
            v_10324 = 0.0f;
            v_10325 = 0.0f;
        } else {
            float v_10278 = mad(v_8360, qf_52, 0.0f);
            float v_10289 = mad(v_10278, v_349, (v_8359 * v_342));
            float v_10291 = mad(v_8359, v_349, (-0.0f - (v_10278 * v_342)));
            float v_10298 = mad(v_10291, v_353, mad(v_10289, qf_45, 0.0f));
            float v_10299 = mad(v_10291, v_351, mad(v_10289, qf_53, 0.0f));
            float v_10300 = mad(v_10291, v_354, mad(v_10289, qf_47, 0.0f));
            float v_10304 = rsqrt(mad(v_10300, v_10300, mad(v_10299, v_10299, (v_10298 * v_10298))));
            v_10323 = (v_10304 * v_10300);
            v_10324 = (v_10304 * v_10298);
            v_10325 = (v_10304 * v_10299);
        }
        v_10327 = v_10323;
        v_10328 = v_10324;
        v_10329 = v_10325;
    } else {
        v_10327 = 1.0f;
        v_10328 = 0.0f;
        v_10329 = 0.0f;
    }
    float v_10331 = qf_52;
    float v_10332 = mad(v_10264, v_10331, 0.0f);
    float v_10347 = mad(v_10332, v_349, mad(v_10263, v_342, v_8271));
    float v_10362 = mad(v_10263, v_349, (-0.0f - (v_10332 * v_342))) + v_8272;
    float v_10364 = qf_81;
    float v_10366 = qf_76;
    float v_10368 = qf_80;
    bool v_10373 = 0.0f < v_6662;
    uint v_10374 = (0.0f < v_6666) ? ((32u < v_6674) ? 98304u : 32768u) : ((0.01f >= v_6673) ? ((0u != v_8358) ? v_10266 : (507u & v_10266)) : 2u);
    float v_10383 = qf_45;
    bool v_10396 = ((0.0f < v_6661) || (0.0f > v_6661)) || (((0.0f < v_6663) || (0.0f > v_6663)) || ((0.0f < v_6660) || (0.0f > v_6660)));
    uint v_10397 = v_10396 ? 0u : (1u ^ (v_10373 ? 1u : 0u));
    uint v_10398 = v_10396 ? 64u : (v_10373 ? 33280u : v_10374);
    float v_10399 = sqrt(max(0.0001f, mad((-0.0f - v_10362), v_10362, mad((-0.0f - v_10347), v_10347, 1.0f))));
    float v_10400 = qf_53;
    float v_10402 = qf_47;
    bool v_10404 = 0u != v_10397;
    float v_10408 = v_10404 ? v_8288 : 0.0f;
    float v_10409 = v_10404 ? v_6682 : 1.0f;
    float v_10410 = qf_80;
    float v_10411 = mad(v_10399, v_10410, mad(v_10362, v_353, mad(v_10347, v_10383, 0.0f)));
    float v_10414 = mad(v_10399, qf_81, mad(v_10362, v_351, mad(v_10347, v_10400, 0.0f)));
    float v_10416 = v_10404 ? v_8287 : 0.0f;
    float v_10418 = mad(v_10399, qf_76, mad(v_10362, v_354, mad(v_10347, v_10402, 0.0f)));
    float v_10421 = v_10404 ? v_6683 : 1.0f;
    float v_10424 = v_10404 ? v_6681 : 1.0f;
    uint v_10425 = v_10404 ? v_10398 : (99326u & v_10398);
    if ((!(0.0f < v_10416) || (0u == v_10397))) {
        v_10470 = v_10425;
        v_10471 = 0.0f;
        v_10472 = 1.0f;
        v_10473 = 0.0f;
    } else {
        float v_10429 = mad(v_8276, v_10331, 0.0f);
        float v_10440 = mad(v_10429, v_349, (v_8275 * v_342));
        float v_10442 = mad(v_8275, v_349, (-0.0f - (v_10429 * v_342)));
        float v_10461 = sqrt(max(0.0001f, mad((-0.0f - v_10442), v_10442, mad((-0.0f - v_10440), v_10440, 1.0f))));
        v_10470 = (1u | v_10425);
        v_10471 = mad(v_10461, v_10364, mad(v_10442, v_351, mad(v_10440, v_10400, 0.0f)));
        v_10472 = mad(v_10461, v_10366, mad(v_10442, v_354, mad(v_10440, v_10402, 0.0f)));
        v_10473 = mad(v_10461, v_10368, mad(v_10442, v_353, mad(v_10440, v_10383, 0.0f)));
    }
    uint2 v_10489 = raw_load2_s(rv_A_6e0, 1728u);
    float v_10490 = asfloat(v_10489.x);
    float v_10522 = saturate(mad(0.04f, v_8289, 0.04f));
    float v_10552 = fix_inf_sign((1.0f / (asfloat(v_10489.y) - v_10490)));
    float v_10563 = saturate((v_10552 * (max(max(v_8285, v_8284), v_8286) - v_10490)));
    float v_10564 = v_10563 * v_10522;
    float v_10565 = -0.0f - v_10563;
    float v_10571 = saturate((1.0f - v_8280));
    float v_10572 = mad(mad(v_10522, v_10565, v_8284), v_8280, v_10564);
    float v_10573 = mad(mad(v_10522, v_10565, v_8285), v_8280, v_10564);
    float v_10574 = mad(mad(v_10522, v_10565, v_8286), v_8280, v_10564);
    bool v_10576 = ((0.0f < v_6677) || (0.0f > v_6677)) || (((0.0f < v_6678) || (0.0f > v_6678)) || ((0.0f < v_6679) || (0.0f > v_6679)));
    bool v_10577 = ((0.0f < v_6676) || (0.0f > v_6676)) || v_10576;
    float v_10606 = v_10577 ? mad((saturate((1.0f - max(max(v_6679, v_6678), v_6677))) - v_10571), v_6676, v_10571) : v_10571;
    uint4 v_10611 = raw_load4_s(rv_A_6e0, 304u);
    float v_10612 = asfloat(v_10611.x);
    float v_10613 = asfloat(v_10611.y);
    float v_10614 = asfloat(v_10611.z);
    uint2 v_10620 = raw_load2_s(rv_A_6e0, 320u);
    float v_10621 = asfloat(v_10620.x);
    float v_10622 = asfloat(v_10620.y);
    float v_10631 = (v_10577 ? mad((v_6679 - v_10573), v_6676, v_10573) : v_10573) * v_8279;
    float v_10636 = (v_10577 ? mad((v_6678 - v_10572), v_6676, v_10572) : v_10572) * v_8279;
    float v_10641 = (v_10606 * v_8286) * v_8279;
    float v_10646 = (v_10606 * v_8284) * v_8279;
    float v_10651 = (v_10606 * v_8285) * v_8279;
    float v_10656 = (v_10577 ? mad((v_6677 - v_10574), v_6676, v_10574) : v_10574) * v_8279;
    float v_10660 = (v_8277 + 1.0f) * 0.5f;
    float v_10689 = fix_inf_sign((1.0f / (asfloat(v_10611.w) - v_10614)));
    float v_10696 = saturate((v_10689 * (v_3 - v_10614)));
    float v_10699 = 1.0f - sqrt(abs(v_10621));
    if ((v_10621 > 0.0f)) {
        v_10706 = (1.0f / v_10699);
    } else {
        v_10706 = v_10699;
    }
    float v_10707 = v_10622 - v_10696;
    float v_10713 = v_10707 * v_10706;
    bool v_10714 = v_10622 > v_10696;
    float v_10723 = 1.0f / (v_10714 ? (v_10713 + v_10696) : v_10713);
    float v_10729 = (v_10714 ? (v_10622 * v_10696) : v_10696) * (v_10714 ? v_10723 : v_10713);
    float v_10743 = mad(((v_10714 ? v_10707 : (1.0f - v_10622)) * (v_10714 ? v_10729 : (-1.0f + v_10696))), (1.0f / (v_10714 ? v_10723 : ((1.000001f - v_10696) - v_10713))), 1.0f);
    float v_10744 = v_10714 ? v_10729 : v_10743;
    uint v_10760 = raw_load1_s(rv_A_6e0, 1520u);
    uint v_10761 = v_10760;
    float v_10774 = mad((v_10613 - v_10612), saturate(v_10744), v_10612);
    float v_10777 = mad(v_10364, (-0.0f - mad(v_4439, v_4443, 0.0f)), (-0.0f - mad(v_10410, mad(v_4437, v_4443, 0.0f), 0.0f)));
    float v_10778 = -0.49411765f + v_10660;
    float v_10780 = mad((-0.0f - v_10366), mad(v_4441, v_4443, 0.0f), v_10777);
    RawView rv_B_c0 = make_raw(table_entry(tbl_B, 0xc0u));
    uint2 v_10809 = raw_load2_s(rv_B_c0, 68u);
    float v_10816 = v_10774 * v_10778;
    float v_10826 = max(0.17364f, v_10780);
    float v_10827 = float(((v_10761 + 19u) & 63u));
    float v_10837 = asfloat(v_10809.x) * 0.5f;
    float v_10841 = frac_lt1(mad(0.06711056f, mad(5.588238f, v_10827, v_1), (0.00583715f * mad(5.588238f, v_10827, v_2))));
    float v_10845 = 1.0f / v_85;
    float v_10848 = frac_lt1((52.982918f * v_10841));
    float v_10853 = v_84 * v_10845;
    float v_10857 = v_86 * v_10845;
    float v_10860 = asfloat(v_10809.y) * 0.5f;
    float v_10861 = mad(v_10848, 2.0f, -1.0f);
    float v_10863 = QuadReadAcrossX(v_673);
    float v_10865 = QuadReadAcrossX(v_6662);
    float v_10866 = QuadReadAcrossX(v_10416);
    float v_10868 = v_10863 + v_673;
    float v_10871 = QuadReadAcrossX(asfloat((2147483647u & asuint(v_6667))));
    float v_10873 = v_10865 + v_6662;
    float v_10876 = v_10866 + v_10416;
    float v_10878 = QuadReadAcrossY(v_10868);
    float v_10883 = v_10871 + abs(v_6667);
    float v_10885 = QuadReadAcrossY(v_10873);
    float v_10886 = QuadReadAcrossY(v_10876);
    float v_10892 = QuadReadAcrossY(v_10883);
    float v_10895 = QuadReadAcrossX(v_6661);
    float v_10897 = QuadReadAcrossX(v_6660);
    float v_10903 = v_10895 + v_6661;
    uint v_10907 = QuadReadAcrossX(v_6674);
    uint v_10910 = v_10907 + v_6674;
    float v_10916 = QuadReadAcrossX(v_6663);
    float v_10917 = QuadReadAcrossX(v_6673);
    float v_10921 = v_10897 + v_6660;
    float v_10924 = v_10916 + v_6663;
    float v_10926 = QuadReadAcrossY(v_10903);
    float v_10928 = v_10917 + v_6673;
    float v_10931 = QuadReadAcrossY(v_10921);
    float v_10932 = QuadReadAcrossY(v_10924);
    float v_10935 = QuadReadAcrossY(v_10928);
    uint v_10936 = QuadReadAcrossY(v_10910);
    v_10969 = ((0.0f < (v_10868 + v_10878)) ? 1u : 0u);
    v_10970 = v_10932;
    v_10971 = ((0.0f < (v_10928 + v_10935)) ? 1u : 0u);
    v_10972 = ((0.0f < (v_10873 + v_10885)) ? 1u : 0u);
    v_10973 = ((0.0f < (v_10876 + v_10886)) ? 1u : 0u);
    v_10974 = ((0.0f < (v_10883 + v_10892)) ? 1u : 0u);
    v_10975 = (((0.0f < (v_10932 + v_10924)) || ((0.0f < (v_10931 + v_10921)) || (0.0f < (v_10926 + v_10903)))) ? 1u : 0u);
    v_10976 = ((v_10910 != (0u - v_10936)) ? 1u : 0u);
    uint v_10977 = (v_10975 != 0u) ? 1u : 0u;
    uint v_10980 = 1u & v_10470;
    float v_10984 = false ? 0.0f : v_10265;
    uint v_6e0_1568 = raw_load1_s(rv_A_6e0, 1568u);
    if ((1u == v_10980)) {
        float v_10988 = QuadReadLaneAt(v_10473, 0u);
        float v_10989 = QuadReadLaneAt(v_10473, 1u);
        float v_10990 = QuadReadLaneAt(v_10473, 2u);
        float v_10991 = QuadReadLaneAt(v_10471, 0u);
        float v_10992 = QuadReadLaneAt(v_10471, 1u);
        float v_10993 = QuadReadLaneAt(v_10471, 2u);
        float v_10994 = QuadReadLaneAt(v_10472, 0u);
        float v_10995 = QuadReadLaneAt(v_10472, 1u);
        float v_10996 = QuadReadLaneAt(v_10472, 2u);
        uint v_11011 = v_6e0_1568;
        float v_11015 = v_10989 - v_10988;
        float v_11017 = v_10990 - v_10988;
        float v_11020 = v_10992 - v_10991;
        float v_11022 = v_10993 - v_10991;
        float v_11027 = v_10995 - v_10994;
        float v_11029 = v_10996 - v_10994;
        float v_11035 = mad(v_11029, v_11029, mad(v_11022, v_11022, (v_11017 * v_11017))) + mad(v_11027, v_11027, mad(v_11020, v_11020, (v_11015 * v_11015)));
        v_11058 = v_11029;
        v_11059 = saturate((sqrt(min(0.18f, ((0.15915494f * v_11035) * (asfloat(v_11011) + 1.0f)))) + v_10408));
    } else {
        v_11058 = v_10970;
        v_11059 = v_10408;
    }
    bool v_11061 = 0u == (8u & v_10470);
    if (v_11061) {
        if ((0u == (128u & v_10470))) {
            float v_11068 = QuadReadLaneAt(v_10411, 0u);
            float v_11069 = QuadReadLaneAt(v_10411, 1u);
            float v_11070 = QuadReadLaneAt(v_10411, 2u);
            float v_11071 = QuadReadLaneAt(v_10414, 0u);
            float v_11072 = QuadReadLaneAt(v_10414, 1u);
            float v_11073 = QuadReadLaneAt(v_10414, 2u);
            float v_11074 = QuadReadLaneAt(v_10418, 0u);
            float v_11075 = QuadReadLaneAt(v_10418, 1u);
            float v_11076 = QuadReadLaneAt(v_10418, 2u);
            uint v_11091 = v_6e0_1568;
            float v_11095 = v_11069 - v_11068;
            float v_11097 = v_11070 - v_11068;
            float v_11100 = v_11072 - v_11071;
            float v_11102 = v_11073 - v_11071;
            float v_11107 = v_11075 - v_11074;
            float v_11109 = v_11076 - v_11074;
            float v_11114 = mad(v_11109, v_11109, mad(v_11102, v_11102, (v_11097 * v_11097))) + mad(v_11107, v_11107, mad(v_11100, v_11100, (v_11095 * v_11095)));
            v_11137 = saturate((sqrt(min(0.18f, ((0.15915494f * v_11114) * (asfloat(v_11091) + 1.0f)))) + v_10984));
        } else {
            v_11137 = v_10984;
        }
        v_11139 = v_11137;
        v_11140 = v_714;
    } else {
        v_11139 = v_10984;
        v_11140 = v_11058;
    }
    if (v_11061) {
        v_11211 = v_11140;
    } else {
        float v_11142 = QuadReadLaneAt(v_10411, 0u);
        float v_11143 = QuadReadLaneAt(v_10411, 1u);
        float v_11144 = QuadReadLaneAt(v_10411, 2u);
        float v_11145 = QuadReadLaneAt(v_10414, 0u);
        float v_11146 = QuadReadLaneAt(v_10414, 1u);
        float v_11147 = QuadReadLaneAt(v_10414, 2u);
        float v_11148 = QuadReadLaneAt(v_10418, 0u);
        float v_11149 = QuadReadLaneAt(v_10418, 1u);
        float v_11150 = QuadReadLaneAt(v_10418, 2u);
        uint v_11165 = v_6e0_1568;
        float v_11169 = v_11143 - v_11142;
        float v_11171 = v_11144 - v_11142;
        float v_11174 = v_11146 - v_11145;
        float v_11176 = v_11147 - v_11145;
        float v_11181 = v_11149 - v_11148;
        float v_11183 = v_11150 - v_11148;
        float v_11188 = mad(v_11183, v_11183, mad(v_11176, v_11176, (v_11171 * v_11171))) + mad(v_11181, v_11181, mad(v_11174, v_11174, (v_11169 * v_11169)));
        v_11211 = saturate((sqrt(min(0.18f, ((0.15915494f * v_11188) * (asfloat(v_11165) + 1.0f)))) + v_714));
    }
    float v_11216 = 1.0f - v_11139;
    float v_11219 = 1.0f / ((abs(v_10411) + abs(v_10414)) + abs(v_10418));
    float v_11235 = saturate((v_10418 * (-0.0f - v_11219)));
    float v_11238 = -0.0f - v_11235;
    float v_11243 = mad(2047.5f, mad(v_10414, v_11219, ((0.0f <= (v_10414 * v_11219)) ? v_11235 : v_11238)), 2047.5f);
    float v_11244 = mad(2047.5f, mad(v_10411, v_11219, ((0.0f <= (v_10411 * v_11219)) ? v_11235 : v_11238)), 2047.5f);
    uint v_11245 = uint(v_11243);
    float v_11248 = float((v_11245 & 255u));
    uint v_11250 = (uint(v_11244) << 12u) | v_11245;
    float v_11253 = 0.003921569f * v_11248;
    float v_11256 = float(((v_11250 >> 8u) & 255u));
    float v_11259 = float(((v_11250 >> 16u) & 255u));
    float v_11263 = 0.003921569f * v_11256;
    float v_11267 = 0.003921569f * v_11259;
    uint v_11269 = (uint(v_11256) << 8u) | uint(v_11248);
    float v_11278 = mad(0.0004884005f, float((4095u & v_11269)), -1.0f);
    float v_11279 = mad(0.0004884005f, float(((((uint(v_11259) << 16u) | v_11269) >> 12u) & 4095u)), -1.0f);
    float v_11285 = (1.0f - abs(v_11278)) - abs(v_11279);
    float v_11292 = saturate((-0.0f - v_11285));
    float v_11293 = -0.0f - v_11292;
    float v_11297 = ((0.0f <= v_11278) ? v_11293 : v_11292) + v_11278;
    float v_11298 = ((0.0f <= v_11279) ? v_11293 : v_11292) + v_11279;
    float v_11302 = rsqrt(mad(v_11285, v_11285, mad(v_11297, v_11297, (v_11298 * v_11298))));
    float v_11307 = v_11297 * v_11302;
    float v_11311 = v_11298 * v_11302;
    float v_11316 = v_11302 * v_11285;
    bool b69 = (0u != v_10969);
    bool b71 = (0u != v_10971);
    bool b72 = (0u != v_10972);
    bool b73 = (0u != v_10973);
    bool b74 = (0u != v_10974);
    bool b76 = (0u != v_10976);
    bool b80 = (0u != v_10980);
    bool b0  = (v_10470 & 1u) != 0u;
    bool b1  = (v_10470 & 2u) != 0u;
    bool b2  = (v_10470 & 4u) != 0u;
    bool b3  = (v_10470 & 8u) != 0u;
    bool b6  = (v_10470 & 64u) != 0u;
    bool b9  = (v_10470 & 512u) != 0u;
    bool b15 = (v_10470 & 32768u) != 0u;
    bool b16 = (v_10470 & 65536u) != 0u;
    bool b18 = (v_10470 & 262144u) != 0u;

    bool v_11375 = !b73;
    v_11369 = (b9 && b72) ? v_6662 : (b69 ? v_673 : ((0u == v_10470) ? 0.5f : 0.0f));
    v_11370 = (b9 && b72) ? (b15 ? 25u : 9u) : (b69 ? 5u : 0u);

    if (b0 && b2 && b73 && b74) {
        // Model 13
        float v_11380 = mad(v_10848, 0.031746034f, -0.015873017f);
        float v_11381 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_11387 = v_11307 * v_11381;
        float v_11388 = 1.0f / (v_11381 + v_11316);
        float v_11397 = v_11388 * v_11311;
        float v_11398 = mad((v_11387 * v_11307), v_11388, -1.0f);
        float v_11402 = v_11397 * v_11307;
        float v_11404 = mad(v_11397, v_11311, (-0.0f - v_11381));
        float v_11408 = v_11402 * v_11381;
        float v_11436 = mad(v_10472, v_11311, mad(v_10471, v_11402, (v_10473 * v_11404)));
        float v_11439 = mad(1.4142135f, mad(v_10327, v_11311, mad(v_10329, v_11402, (v_10328 * v_11404))), v_11380);
        float v_11441 = mad(v_10472, v_11387, mad(v_10471, v_11398, (v_10473 * v_11408)));
        float v_11450 = clamp(v_11439, -1.0f, 1.0f);
        float v_11457 = clamp(mad(1.4142135f, mad(v_10327, v_11387, mad(v_10329, v_11398, (v_10328 * v_11408))), v_11380), -1.0f, 1.0f);
        float v_11471 = mad(v_10472, v_11316, mad(v_10471, v_11307, (v_10473 * v_11311)));
        float v_11476 = 0.015873017f * float(int(uint(int((63.0f * v_11450)))));
        float v_11481 = 0.015873017f * float(int(uint(int((63.0f * v_11457)))));
        float v_11489 = abs(v_11476);
        float v_11490 = abs(v_11481);
        bool v_11491 = v_11489 < v_11490;
        float v_11504 = (v_11436 + v_11441) * 0.5f;
        bool v_11506 = 0.0f > (v_11481 * v_11476);
        uint v_11516 = v_11506 ? 2u : 0u;
        float v_11520 = 1.0f / ((abs(v_11441) + v_11471) + abs(v_11436));
        float v_11524 = float(((((v_11506 ? !v_11491 : v_11491) ? 1u : 0u) | v_11516) & 255u));
        v_15110 = mad(((v_11441 - v_11436) * 0.5f), v_11520, 0.5f);
        v_15111 = asuint(mad(v_11504, v_11520, 0.5f));
        v_15112 = mad(0.2509804f, v_11524, (0.24705882f * min(v_11489, v_11490)));
        v_15113 = mad(0.49803922f, v_10416, (0.5019608f * float((v_6669 & 255u))));
        v_15114 = 13u;
        v_15115 = v_11059;
    } else if (b0 && b15 && b73 && b76) {
        // Models 14 & 15
        float v_11561 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_11567 = v_11307 * v_11561;
        float v_11569 = 1.0f / (v_11561 + v_11316);
        float v_11581 = v_11569 * v_11311;
        uint v_11583 = 248u & ((v_6674 << 3u) + 248u);
        float v_11584 = mad((v_11567 * v_11307), v_11569, -1.0f);
        float v_11589 = v_11581 * v_11307;
        float v_11594 = v_11589 * v_11561;
        float v_11597 = mad(v_11581, v_11311, (-0.0f - v_11561));
        float v_11613 = mad(v_10848, 0.007843138f, -0.003921569f);
        float v_11622 = mad(1.4142135f, mad(v_10327, v_11567, mad(v_10329, v_11584, (v_10328 * v_11594))), v_11613);
        float v_11630 = clamp(mad(1.4142135f, mad(v_10327, v_11311, mad(v_10329, v_11589, (v_10328 * v_11597))), v_11613), -1.0f, 1.0f);
        float v_11637 = clamp(v_11622, -1.0f, 1.0f);
        float v_11650 = 0.003921569f * float(int(uint(int((255.0f * v_11630)))));
        float v_11653 = 0.003921569f * float(int(uint(int((255.0f * v_11637)))));
        float v_11654 = abs(v_11650);
        float v_11655 = abs(v_11653);
        uint v_11671 = (0.0f > v_11650) ? 2u : 0u;
        float v_11674 = float((v_6669 & 255u));
        uint v_11677 = (0.0f > v_11653) ? 4u : 0u;
        float v_11686 = float((((((v_11654 < v_11655) ? 1u : 0u) | v_11583) | v_11671) | v_11677) & 255u);
        uint v_11694 = asuint(v_11686);
        float v_11695 = min(v_11654, v_11655);
        float v_11696 = (0.003921569f * v_11686);
        float v_11701 = mad(0.49803922f, v_10416, (0.5019608f * v_11674));
        if (!b16) {
            v_15110 = v_11059;
            v_15111 = asuint(v_11695);
            v_15112 = v_6666;
            v_15113 = v_11701;
            v_15114 = 14u;
            v_15115 = v_11696;
        } else {
            float v_11716 = mad(v_10848, 0.13333334f, -0.06666667f);
            float v_11728 = float(((v_11694 | v_6669) & 255u));
            float v_11733 = mad(v_10472, v_11316, mad(v_10471, v_11307, (v_10473 * v_11311)));
            float v_11736 = mad(v_10472, v_11695, mad(v_10471, v_11674, (v_10473 * asfloat(v_11671))));
            float v_11747 = mad(v_10472, v_11311, mad(v_10471, v_11696, (v_10473 * asfloat(v_11677))));
            float v_11755 = 1.0f / ((abs(v_11736) + v_11733) + abs(v_11747));
            uint v_11757 = (uint((15.0f * saturate((v_11059 + v_11716)))) << 4u) | uint((15.0f * saturate((v_11716 + v_10416))));
            float v_11759 = (v_11747 + v_11736) * 0.5f;
            float v_11762 = (v_11736 - v_11747) * 0.5f;
            float v_11765 = float((v_11757 & 255u));
            v_15110 = mad(v_11762, v_11755, 0.5f);
            v_15111 = asuint(mad(v_11759, v_11755, 0.5f));
            v_15112 = v_6666;
            v_15113 = (0.003921569f * v_11765);
            v_15114 = 15u;
            v_15115 = (0.003921569f * v_11728);
        }
    } else if (b0 && b1 && b71 && b73) {
        // Model 16
        float v_11831 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_11837 = v_11307 * v_11831;
        float v_11839 = mad(v_10472, v_11316, mad(v_10471, v_11307, (v_10473 * v_11311)));
        float v_11841 = 1.0f / (v_11831 + v_11316);
        float v_11849 = v_11841 * v_11311;
        float v_11854 = v_11849 * v_11307;
        float v_11861 = mad(v_10848, 0.13333334f, -0.06666667f);
        float v_11881 = mad(v_10472, v_11837, mad(v_10471, mad((v_11837 * v_11307), v_11841, -1.0f), (v_10473 * (v_11854 * v_11831))));
        float v_11889 = mad(v_10472, v_11311, mad(v_10471, v_11854, (v_10473 * mad(v_11849, v_11311, (-0.0f - v_11831)))));
        float v_11895 = saturate(v_6671);
        uint v_11906 = (uint((15.0f * saturate((v_10977 + v_11861)))) << 4u) | uint((15.0f * saturate((v_11861 + v_10416))));
        float v_11907 = 1.0f / ((abs(v_11881) + v_11839) + abs(v_11889));
        float v_11915 = (v_11889 + v_11881) * 0.5f;
        float v_11918 = (v_11881 - v_11889) * 0.5f;
        v_15110 = mad(v_11918, v_11907, 0.5f);
        v_15111 = asuint(mad(v_11915, v_11907, 0.5f));
        v_15112 = (0.33333334f * v_6673);
        v_15113 = (0.003921569f * float((v_11906 & 255u)));
        v_15114 = 16u;
        v_15115 = mad(0.49803922f, v_11895, (0.5019608f * float((v_6669 & 255u))));
    } else if (b2 && b3) {
        // Model 18
        float v_12080 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_12086 = v_11307 * v_12080;
        float v_12087 = 1.0f / (v_12080 + v_11316);
        float v_12097 = v_12087 * v_11311;
        float v_12099 = mad(v_10848, 0.015748031f, -0.007874016f);
        float v_12103 = v_12097 * v_11307;
        float v_12124 = mad(v_10327, v_11311, mad(v_10329, v_12103, (v_10328 * mad(v_12097, v_11311, (-0.0f - v_12080)))));
        float v_12125 = mad(v_10327, v_12086, mad(v_10329, mad((v_12086 * v_11307), v_12087, -1.0f), (v_10328 * (v_12103 * v_12080))));
        float v_12136 = clamp(mad(1.4142135f, v_12124, v_12099), -1.0f, 1.0f);
        float v_12143 = clamp(mad(1.4142135f, v_12125, v_12099), -1.0f, 1.0f);
        float v_12144 = mad(v_10848, 0.019354839f, -0.009677419f);
        float v_12154 = saturate((v_12144 + v_8282));
        float v_12161 = 0.007874016f * float(int(uint(int((127.0f * v_12136)))));
        float v_12165 = 0.007874016f * float(int(uint(int((127.0f * v_12143)))));
        float v_12169 = saturate((v_12144 + v_8283));
        float v_12175 = abs(v_12161);
        float v_12176 = abs(v_12165);
        bool v_12177 = v_12175 < v_12176;
        bool v_12187 = 0.0f > (v_12165 * v_12161);
        bool v_12194 = v_12187 ? !v_12177 : v_12177;
        float v_12199 = saturate((v_12144 + v_8281));
        float v_12201 = mad(0.5019608f, (v_12194 ? 1.0f : 0.0f), mad(0.24901961f, (v_12187 ? (-0.0f - v_6667) : v_6667), 0.24901961f));
        bool v_12203 = 0.0031308f < v_12169;
        float v_12212 = v_12203 ? mad(exp2((0.41666666f * log2(v_12169))), 1.055f, -0.055f) : (12.92f * v_12169);
        bool v_12218 = 0.0031308f < v_12154;
        float v_12227 = v_12218 ? mad(exp2((0.41666666f * log2(v_12154))), 1.055f, -0.055f) : (12.92f * v_12154);
        bool v_12233 = 0.0031308f < v_12199;
        float v_12242 = v_12233 ? mad(exp2((0.41666666f * log2(v_12199))), 1.055f, -0.055f) : (12.92f * v_12199);
        uint v_12258 = uint((31.0f * v_12227));
        uint v_12261 = (v_12258 << 5u) | uint((31.0f * v_12212));
        uint v_12266 = ((uint((31.0f * v_12242)) << 10u) | v_12261) >> 8u;
        v_15110 = (0.003921569f * float((v_12266 & 255u)));
        v_15111 = asuint((0.003921569f * float((v_12261 & 255u))));
        v_15112 = min(v_12175, v_12176);
        v_15113 = v_11369;
        v_15114 = 18u;
        v_15115 = v_12201;
    } else if (b1 && b3) {
        // Model 20
        v_15110 = (0.33333334f * v_6673);
        v_15111 = asuint(saturate(v_6671));
        v_15112 = 1.0f;
        v_15113 = v_11369;
        v_15114 = 20u;
        v_15115 = v_670;
    } else if (b6 && b9 && b72) {
        // Model 23
        float v_12358 = asfloat(raw_load1_s(make_raw(table_entry(tbl_A, 0x520u)), 4u));
        float v_12405 = clamp(min(65000.0f, (v_12358 * v_6660)), 0.0f, 65408.0f);
        float v_12413 = clamp(min(65000.0f, (v_12358 * v_6661)), 0.0f, 65408.0f);
        float v_12421 = clamp(min(65000.0f, (v_12358 * v_6663)), 0.0f, 65408.0f);
        uint v_12448 = 2139095040u & (125845504u + asuint(max(max(max(1.5258789e-05f, v_12413), v_12405), v_12421)));
        uint v_12462 = ((asuint((asfloat(v_12448) + v_12421)) << 18u) | ((v_12448 << 4u) + 268435456u)) | (asuint((asfloat(v_12448) + v_12405)) << 9u);
        uint v_12464 = (v_12462 & 4294704128u) | (510u & asuint((asfloat(v_12448) + v_12413)));
        float v_12469 = float(((v_12464 >> 8u) & 255u));
        float v_12473 = float(((v_12464 >> 16u) & 255u));
        v_15110 = (0.003921569f * float((v_12464 >> 24u)));
        v_15111 = asuint((0.003921569f * v_12473));
        v_15112 = (0.003921569f * float((v_12464 & 255u)));
        v_15113 = v_6662;
        v_15114 = 23u;
        v_15115 = (0.003921569f * v_12469);
    } else if (b6 && b15 && b76) {
        // Model 24
        float v_12539 = asfloat(raw_load1_s(make_raw(table_entry(tbl_A, 0x520u)), 4u));
        float v_12556 = mad(v_10848, 0.06451613f, -0.032258064f);
        float v_12557 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_12563 = v_11307 * v_12557;
        float v_12565 = 1.0f / (v_12557 + v_11316);
        uint v_12570 = uint(float((7u & (4294967295u + v_6674))));
        float v_12595 = v_12565 * v_11311;
        float v_12621 = v_12595 * v_11307;
        float v_12630 = clamp(min(65000.0f, (v_12539 * v_6661)), 0.0f, 65408.0f);
        float v_12638 = clamp(min(65000.0f, (v_12539 * v_6660)), 0.0f, 65408.0f);
        float v_12646 = clamp(min(65000.0f, (v_12539 * v_6663)), 0.0f, 65408.0f);
        float v_12672 = max(max(1.5258789e-05f, v_12630), v_12638);
        float v_12690 = mad(v_10327, v_11311, mad(v_10329, v_12621, (v_10328 * mad(v_12595, v_11311, (-0.0f - v_12557)))));
        float v_12692 = mad(v_10327, v_12563, mad(v_10329, mad((v_12563 * v_11307), v_12565, -1.0f), (v_10328 * (v_12621 * v_12557))));
        float v_12694 = mad(1.4142135f, v_12690, v_12556);
        uint v_12699 = 2139095040u & (125845504u + asuint(max(v_12672, v_12646)));
        float v_12707 = clamp(v_12694, -1.0f, 1.0f);
        uint v_12708 = 512u & (v_12570 << 8u);
        float v_12715 = clamp(mad(1.4142135f, v_12692, v_12556), -1.0f, 1.0f);
        uint v_12725 = (v_12699 << 4u) + 268435456u;
        uint v_12739 = ((asuint((asfloat(v_12699) + v_12646)) << 18u) | v_12725) | (asuint((asfloat(v_12699) + v_12638)) << 9u);
        float v_12745 = 0.032258064f * float(int(uint(int((31.0f * v_12707)))));
        float v_12749 = 0.032258064f * float(int(uint(int((31.0f * v_12715)))));
        uint v_12751 = ((v_12708 | (1u & v_12570)) | (262144u & (v_12570 << 16u))) | (510u & asuint((asfloat(v_12699) + v_12630)));
        uint v_12752 = v_12751 | (4294704128u & v_12739);
        float v_12755 = abs(v_12745);
        float v_12756 = abs(v_12749);
        float v_12767 = float((v_12752 & 255u));
        uint v_12782 = (((0.0f > v_12745) ? 2u : 0u) | ((v_12755 < v_12756) ? 1u : 0u)) | ((0.0f > v_12749) ? 4u : 0u);
        float v_12785 = float(((v_12752 >> 8u) & 255u));
        float v_12789 = float(((v_12752 >> 16u) & 255u));
        float v_12794 = float((v_12782 & 255u));
        v_15110 = (0.003921569f * float((v_12752 >> 24u)));
        v_15111 = asuint((0.003921569f * v_12789));
        v_15112 = (0.003921569f * v_12767);
        v_15113 = mad(0.1254902f, v_12794, (0.12156863f * min(v_12755, v_12756)));
        v_15114 = 24u;
        v_15115 = (0.003921569f * v_12785);
    } else if (b73 && b80) {
        // Model 1
        float v_12902 = 1.0f / ((abs(v_10473) + abs(v_10471)) + abs(v_10472));
        float v_12914 = saturate((v_10472 * (-0.0f - v_12902)));
        float v_12955 = -0.0f - v_12914;
        float v_12963 = mad(2047.5f, mad(v_10471, v_12902, ((0.0f <= (v_10471 * v_12902)) ? v_12914 : v_12955)), 2047.5f);
        uint v_12968 = uint(v_12963);
        float v_12969 = mad(2047.5f, mad(v_10473, v_12902, ((0.0f <= (v_10473 * v_12902)) ? v_12914 : v_12955)), 2047.5f);
        uint v_12974 = (uint(v_12969) << 12u) | v_12968;
        float v_12979 = float(((v_12974 >> 8u) & 255u));
        float v_12983 = float(((v_12974 >> 16u) & 255u));
        v_15110 = (0.003921569f * v_12983);
        v_15111 = asuint((0.003921569f * v_12979));
        v_15112 = v_10977;
        v_15113 = mad(0.49803922f, v_10416, (0.5019608f * float((v_6669 & 255u))));
        v_15114 = 1u;
        v_15115 = (0.003921569f * float((v_12968 & 255u)));
    } else if (b3) {
        // Model 7
        v_15110 = v_11211;
        v_15111 = asuint(v_8282);
        v_15112 = v_8283;
        v_15113 = v_11369;
        v_15114 = 7u;
        v_15115 = v_8281;
    } else if (b2 && b74) {
        // Model 2
        float v_13230 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_13236 = v_11307 * v_13230;
        float v_13237 = 1.0f / (v_13230 + v_11316);
        float v_13247 = v_13237 * v_11311;
        float v_13252 = v_13247 * v_11307;
        float v_13257 = v_13252 * v_13230;
        float v_13274 = mad(v_10848, 0.015748031f, -0.007874016f);
        float v_13276 = mad(v_10327, v_13236, mad(v_10329, mad((v_13236 * v_11307), v_13237, -1.0f), (v_10328 * v_13257)));
        float v_13277 = mad(v_10327, v_11311, mad(v_10329, v_13252, (v_10328 * mad(v_13247, v_11311, (-0.0f - v_13230)))));
        float v_13288 = clamp(mad(1.4142135f, v_13276, v_13274), -1.0f, 1.0f);
        float v_13295 = clamp(mad(1.4142135f, v_13277, v_13274), -1.0f, 1.0f);
        float v_13308 = 0.007874016f * float(int(uint(int((127.0f * v_13288)))));
        float v_13311 = 0.007874016f * float(int(uint(int((127.0f * v_13295)))));
        float v_13316 = v_13308 * v_13311;
        float v_13318 = abs(v_13311);
        float v_13319 = abs(v_13308);
        bool v_13320 = v_13318 < v_13319;
        bool v_13330 = 0.0f > v_13316;
        float v_13340 = mad(0.5019608f, ((v_13330 ? !v_13320 : v_13320) ? 1.0f : 0.0f), mad(0.24901961f, (v_13330 ? (-0.0f - v_6667) : v_6667), 0.24901961f));
        v_15110 = 0.0f;
        v_15111 = asuint(v_13340);
        v_15112 = min(v_13318, v_13319);
        v_15113 = v_11369;
        v_15114 = 2u;
        v_15115 = 0.0f;
    } else if (b1 && b71) {
        // Model 3
        v_15110 = 1.0f;
        v_15111 = asuint((0.33333334f * v_6673));
        v_15112 = 1.0f;
        v_15113 = v_11369;
        v_15114 = 3u;
        v_15115 = saturate(v_6671);
    } else if (!b6 && b15 && b76) {
        // Models 11 & 12
        uint v_13755 = 248u & ((v_6674 << 3u) + 248u);
        float v_13964 = (0.0f <= v_11316) ? 1.0f : -1.0f;
        float v_13970 = v_11307 * v_13964;
        float v_13971 = 1.0f / (v_13964 + v_11316);
        float v_13981 = v_13971 * v_11311;
        float v_13983 = mad(v_10848, 0.007843138f, -0.003921569f);
        float v_13987 = v_13981 * v_11307;
        float v_14008 = mad(v_10327, v_11311, mad(v_10329, v_13987, (v_10328 * mad(v_13981, v_11311, (-0.0f - v_13964)))));
        float v_14009 = mad(v_10327, v_13970, mad(v_10329, mad((v_13970 * v_11307), v_13971, -1.0f), (v_10328 * (v_13987 * v_13964))));
        float v_14020 = clamp(mad(1.4142135f, v_14008, v_13983), -1.0f, 1.0f);
        float v_14027 = clamp(mad(1.4142135f, v_14009, v_13983), -1.0f, 1.0f);
        float v_14040 = 0.003921569f * float(int(uint(int((255.0f * v_14020)))));
        float v_14043 = 0.003921569f * float(int(uint(int((255.0f * v_14027)))));
        float v_14045 = abs(v_14040);
        float v_14046 = abs(v_14043);
        uint v_14058 = (v_14045 < v_14046) ? 1u : 0u;
        uint v_14065 = (0.0f > v_14043) ? 4u : 0u;
        float v_14069 = float(((((v_14058 | v_13755) | ((0.0f > v_14040) ? 2u : 0u)) | v_14065) & 255u));
        v_15110 = v_11211;
        v_15111 = asuint(min(v_14045, v_14046));
        v_15112 = v_6662;
        v_15113 = v_11369;
        v_15114 = b16 ? 12u : 11u;
        v_15115 = b16 ? (0.003921569f * float((asuint(v_14069) & 255u))) : (0.003921569f * v_14069);
    } else if (b6) {
        // Model 4
        float v_14379 = asfloat(raw_load1_s(make_raw(table_entry(tbl_A, 0x520u)), 4u));
        float v_14426 = clamp(min(65000.0f, (v_14379 * v_6660)), 0.0f, 65408.0f);
        float v_14434 = clamp(min(65000.0f, (v_14379 * v_6661)), 0.0f, 65408.0f);
        float v_14442 = clamp(min(65000.0f, (v_14379 * v_6663)), 0.0f, 65408.0f);
        uint v_14469 = 2139095040u & (125845504u + asuint(max(max(max(1.5258789e-05f, v_14434), v_14426), v_14442)));
        uint v_14483 = ((asuint((asfloat(v_14469) + v_14442)) << 18u) | ((v_14469 << 4u) + 268435456u)) | (asuint((asfloat(v_14469) + v_14426)) << 9u);
        uint v_14485 = (v_14483 & 4294704128u) | (510u & asuint((asfloat(v_14469) + v_14434)));
        float v_14495 = float((v_14485 >> 24u));
        v_15110 = (0.003921569f * v_14495);
        v_15111 = asuint((0.003921569f * float(((v_14485 >> 16u) & 255u))));
        v_15112 = (0.003921569f * float((v_14485 & 255u)));
        v_15113 = v_11369;
        v_15114 = 4u;
        v_15115 = (0.003921569f * float(((v_14485 >> 8u) & 255u)));
    } else {
        // Default models: 28 / 25 / 9 / 5 / 0
        v_15110 = 0.0f;
        v_15111 = 0u;
        v_15112 = 0.0f;
        v_15113 = v_11369;
        v_15114 = b18 ? 28u : v_11370;
        v_15115 = 0.0f;
    }
    float v_15120 = ((0u != v_10470) && (0u == v_15114)) ? 0.5f : v_15113;
    if (((0u != v_10980) ? v_11375 : true)) {
        v_15171 = v_10651;
        v_15172 = v_10646;
        v_15173 = v_10641;
        v_15174 = v_10656;
        v_15175 = v_10636;
        v_15176 = v_10631;
    } else {
        float v_15142 = (0.003921569f * (1.0f - v_10421)) * v_10861;
        float v_15146 = (0.003921569f * (1.0f - v_10409)) * v_10861;
        float v_15150 = (0.003921569f * (1.0f - v_10424)) * v_10861;
        v_15171 = saturate(mad(v_10421, v_10651, v_15142));
        v_15172 = saturate(mad(v_10409, v_10646, v_15146));
        v_15173 = saturate(mad(v_10424, v_10641, v_15150));
        v_15174 = saturate(mad(v_10656, v_10424, v_15150));
        v_15175 = saturate(mad(v_10636, v_10409, v_15146));
        v_15176 = saturate(mad(v_10631, v_10421, v_15142));
    }
    float v_15179 = 2.879521f * v_10826;
    float v_15181 = 1.0f - v_15176;
    float v_15183 = 1.0f - v_15175;
    float v_15185 = 1.0f - v_15174;
    uint v_15200 = raw_load1_s(rv_A_6e0, 1804u);
    float v_15215 = mad(v_10848, 0.007843138f, -0.003921569f);
    float v_15218 = float((v_15114 & 255u));
    float v_15222 = 0.003921569f * float(((v_102 >> 8u) & 255u));
    float v_15223 = (v_10853 - v_1) + v_10837;
    float v_15242 = 0.003921569f * float((v_102 & 255u));
    float v_15245 = sqrt((1.0f - sqrt(v_15181)));
    float v_15248 = sign_sqrt_abs((v_10816 * (1.0f / (v_10613 * v_15179))));
    float v_15249 = sqrt((1.0f - sqrt(v_15183)));
    float v_15253 = sqrt((1.0f - sqrt(v_15185)));
    float v_15254 = (v_10857 - v_2) + v_10860;
    float v_15259 = saturate(v_15215);
    float v_15261 = saturate((saturate(mad(v_15248, 0.5f, 0.5f)) + v_15215));
    if (((v_15200 & 2097152u) == 0u)) {
        v_15317 = v_15218;
    } else {
        uint v_15264 = (v_685 << 5u) | 24u;
        uint v_15265 = uint(v_15218);
        uint v_15281 = v_g1c0;
        if (((v_15281 & 131072u) == 0u)) {
            v_15309 = 0u;
        } else {
            uint v_15287 = v_1780 + 48u;
            uint v_15302 = g_aa0_48.x;
            v_15309 = (128u & (v_15302 << 4u));
        }
        v_15317 = float((((v_15265 & 127u) | v_15309) & 255u));
    }
    stage_output.target0.x = v_15171;
    stage_output.target0.y = v_15172;
    stage_output.target0.z = v_15173;
    stage_output.target0.w = (0.003921569f * v_15317);
    stage_output.target1.x = v_11216;
    stage_output.target1.y = v_11253;
    stage_output.target1.z = v_11263;
    stage_output.target1.w = v_11267;
    stage_output.target2.x = v_15245;
    stage_output.target2.y = v_15249;
    stage_output.target2.z = v_15253;
    stage_output.target2.w = v_15120;
    stage_output.target3.x = v_15261;
    stage_output.target3.y = v_15259;
    stage_output.target3.z = v_15242;
    stage_output.target3.w = v_15222;
    stage_output.target4.x = v_15223;
    stage_output.target4.y = v_15254;
    stage_output.target5.x = v_15112;
    stage_output.target5.y = v_15115;
    stage_output.target5.z = asfloat(v_15111);
    stage_output.target5.w = v_15110;
    return stage_output;
}
