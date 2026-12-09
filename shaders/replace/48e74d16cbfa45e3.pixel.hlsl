// 48e74d16cbfa45e3, pixel (paired with vertex shader 25ebc92075b62822).
// Exact native SM 6.6 HLSL replacement optimized for Blackwell (RTX 5080):
// - Scalarizes all draw-uniform table/CBV/raw loads and uniform handles via WaveReadLaneFirst (reducing VGPR pressure -> UR).
// - Eliminates redundant object-table loads, duplicate luminance computations, and unused type-punning casts.
// - Reorders light-loop culling and shadow checks before loading full light payloads or computing basis/roughness/LTC/MRP.
// - Early-outs on zero light contribution (atten/shadow/cone/NdotL) before LTC and NonUniformResourceIndex texture samples.
// - Restructures rect/capsule/spot/point light math and delays optional fields (fog, texture params) to narrow peak live ranges.

cbuffer UserData : register(b0, space0) { uint4 ud[3]; };

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry_u(uint tbl_base, uint byte_off) {
    return WaveReadLaneFirst(table_lists.Load(tbl_base + (byte_off >> 3u)));
}

RawView make_cbv_u(uint tbl_base, uint byte_off) {
    uint word = table_entry_u(tbl_base, byte_off);
    RawView v;
    if ((word >> 31u) != 0u) {
        v.buf = ResourceDescriptorHeap[HEAP_VIEW_SLOT];
        v.base = word << 4u;
    } else {
        v.buf = ResourceDescriptorHeap[min(word, NULL_SLOT)];
        v.base = 0u;
    }
    return v;
}

RawView make_raw_u(uint tbl_base, uint byte_off) {
    uint word = table_entry_u(tbl_base, byte_off);
    RawView v;
    if ((word >> 31u) != 0u) {
        v.buf = ResourceDescriptorHeap[HEAP_VIEW_SLOT];
        v.base = word << 4u;
    } else {
        v.buf = ResourceDescriptorHeap[min(word, NULL_SLOT)];
        v.base = WaveReadLaneFirst(view_shifts.Load(min(word, SHIFT_MASK) << 2u));
    }
    return v;
}

uint  u_load1(RawView v, uint off) { return WaveReadLaneFirst(v.buf.Load(v.base + off)); }
uint2 u_load2(RawView v, uint off) { return WaveReadLaneFirst(v.buf.Load2(v.base + off)); }
uint3 u_load3(RawView v, uint off) { return WaveReadLaneFirst(v.buf.Load3(v.base + off)); }
uint4 u_load4(RawView v, uint off) { return WaveReadLaneFirst(v.buf.Load4(v.base + off)); }

uint  raw_load1(RawView v, uint off) { return v.buf.Load(v.base + off); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(v.base + off); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(v.base + off); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(v.base + off); }

Texture1D<float4>   heap_tex1d_u(uint tbl_base, uint byte_off) { return ResourceDescriptorHeap[min(table_entry_u(tbl_base, byte_off), NULL_SLOT)]; }
Texture2D<float4>   heap_tex2d_u(uint tbl_base, uint byte_off) { return ResourceDescriptorHeap[min(table_entry_u(tbl_base, byte_off), NULL_SLOT)]; }
Texture3D<float4>   heap_tex3d_u(uint tbl_base, uint byte_off) { return ResourceDescriptorHeap[min(table_entry_u(tbl_base, byte_off), NULL_SLOT)]; }
Texture2D<float4>   heap_tex2d_nu(uint idx)   { return ResourceDescriptorHeap[NonUniformResourceIndex(min(idx, VIEW_TITLE_LIMIT))]; }
TextureCube<float4> heap_texcube_nu(uint idx) { return ResourceDescriptorHeap[NonUniformResourceIndex(min(idx, VIEW_TITLE_LIMIT))]; }

float max_zero(float x) { return max(x, 0.0f); }
float fix_inf_sign(float x) { return isinf(x) ? abs(x) : x; }

float rect_edge_angle(float d) {
    float x = abs(d);
    float p = mad(mad(mad(mad(mad(-0.00436013239f, x, 0.0194674674f), x, -0.0451302677f), x, 0.087973088f), x, -0.214532927f), x, 1.57079637f);
    float sq = sqrt(1.0f - x);
    return (-0.0f > d) ? (p * sq) : mad(-p, sq, 3.14159274f);
}

float3 norm_cross(float3 a, float3 b) {
    float3 c = cross(a, b);
    return c * rsqrt(dot(c, c));
}

float ltc_sample(Texture2D<float4> tex, float ndotl, float r2_over_d2) {
    float sq = sqrt(abs(ndotl));
    float u = mad((0.0f > ndotl) ? -sq : sq, 0.5f, 0.5f);
    float v = sqrt(saturate(mad(rsqrt(r2_over_d2), 0.0101010101f, -0.0101010101f)));
    return tex.SampleLevel(s0, float2(u, v), 0.0f).x;
}

struct RoughTerms {
    float r2;
    float vis_v;
    float r_eff;
};

RoughTerms calc_rough_terms(float r, float ndotv2) {
    RoughTerms o;
    o.r_eff = r;
    o.r2 = max(0.00100000005f, r * r);
    o.vis_v = sqrt(mad(ndotv2, mad(-o.r2, o.r2, 1.0f), o.r2 * o.r2));
    return o;
}

float3 unpack_f16_vec3(uint lo_pair, uint hi_pair) {
    return float3(
        f16tof32(lo_pair & 65535u),
        f16tof32(lo_pair >> 16u),
        f16tof32(hi_pair & 65535u));
}

struct PSInput {
    noperspective float4 pos : SV_Position;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    uint   target1 : SV_Target1;
};

PSOutput main(PSInput stage_input)
{
    PSOutput stage_output = (PSOutput)0;

    uint tbl_A = (ud[2].x >> 5u) << 2u;
    uint tbl_B = (ud[2].y >> 5u) << 2u;

    uint pix_x = uint(stage_input.pos.x);
    uint pix_y = uint(stage_input.pos.y);
    float pix_xf = float(pix_x);
    float pix_yf = float(pix_y);
    float pix_xc = 0.5f + pix_xf;
    float pix_yc = 0.5f + pix_yf;

    // Uniform camera / screen params (rv_B_80 dies right after world_pos & screen_uv)
    RawView rv_B_80 = make_raw_u(tbl_B, 0x80u);
    float4 u_b80_68 = asfloat(u_load4(rv_B_80, 68u)); // x: w, y: h, z: inv_w, w: inv_h
    float4 u_b80_16 = asfloat(u_load4(rv_B_80, 16u));
    float4 u_b80_32 = asfloat(u_load4(rv_B_80, 32u));
    float3 u_b80_48 = asfloat(u_load3(rv_B_80, 48u));

    float ndc_x = mad(pix_xc + pix_xc, u_b80_68.z, -1.0f);
    float ndc_y = mad(-(pix_yc + pix_yc), u_b80_68.w, 1.0f);
    float2 screen_uv = float2(u_b80_68.z * pix_xc, u_b80_68.w * pix_yc);

    float3 view_ray_dir;
    view_ray_dir.x = mad(u_b80_16.x, ndc_x, mad(u_b80_16.y, ndc_y, u_b80_16.z));
    view_ray_dir.y = mad(u_b80_16.w, ndc_x, mad(u_b80_32.x, ndc_y, u_b80_32.y));
    view_ray_dir.z = mad(u_b80_32.z, ndc_x, mad(u_b80_32.w, ndc_y, u_b80_48.x));

    float depth_n = u_b80_48.y;
    float depth_f = u_b80_48.z;
    float depth_diff = depth_f - depth_n;
    float depth_prod = depth_f * depth_n;

    // Uniform rv_A_300 loads hoisted before rv_A_300 dies
    RawView rv_A_300 = make_raw_u(tbl_A, 0x300u);
    uint2 u_300_900 = u_load2(rv_A_300, 900u);
    uint u_300_1804 = u_load1(rv_A_300, 1804u);
    bool flag_no_obj_rough = ((u_300_1804 & 2097152u) == 0u);
    float3 u_300_1588 = asfloat(u_load3(rv_A_300, 1588u));
    uint u_300_1520 = u_load1(rv_A_300, 1520u);
    float u_300_1544 = asfloat(u_load1(rv_A_300, 1544u));
    uint u_300_2044 = u_load1(rv_A_300, 2044u);
    float u_spot_r_bias = f16tof32(u_300_2044 & 65535u);
    float u_spot_r_scale = f16tof32(u_300_2044 >> 16u);

    int3 pix_i3 = int3(int(pix_x), int(pix_y), 0);

    // GBuffer loads
    float4 gb_1240 = heap_tex2d_u(tbl_A, 0x1240u).Load(pix_i3);
    float v_258 = 1.0f - gb_1240.x;
    float3 N;
    {
        uint packed_n = (uint(255.0f * gb_1240.w) << 16u) | (uint(255.0f * gb_1240.z) << 8u) | uint(255.0f * gb_1240.y);
        float nx = mad(0.000488400517f, float(packed_n & 4095u), -1.0f);
        float ny = mad(0.000488400517f, float((packed_n >> 12u) & 4095u), -1.0f);
        float nz = (1.0f - abs(nx)) - abs(ny);
        float fold = saturate(-nz);
        float fold_neg = -fold;
        float ox = (0.0f <= nx ? fold_neg : fold) + nx;
        float oy = (0.0f <= ny ? fold_neg : fold) + ny;
        float inv_len = rsqrt(mad(ox, ox, mad(oy, oy, nz * nz)));
        N = float3(ox * inv_len, oy * inv_len, nz * inv_len);
    }

    float4 gb_fa0 = heap_tex2d_u(tbl_A, 0xfa0u).Load(pix_i3);
    uint v_260 = (uint(255.0f * gb_fa0.w) << 8u) | uint(255.0f * gb_fa0.z);

    uint v_121 = asuint(heap_tex2d_u(tbl_A, 0x6c0u).Load(pix_i3).y);
    bool v_242 = (1u == ((v_121 >> 3u) & 1u));

    float3 gb_bc0 = heap_tex2d_u(tbl_A, 0xbc0u).Load(pix_i3).xyz;
    float3 f0_sq = gb_bc0 * gb_bc0;
    float3 f0_raw = f0_sq * mad(-gb_bc0, gb_bc0, 2.0f);

    uint tile_y_sub = pix_y >> 4u;
    uint clamped_ty = min(u_300_900.y - 1u, tile_y_sub);
    uint clamped_tx = min(u_300_900.x - 1u, pix_x);
    uint mask_7a0 = asuint(heap_tex2d_u(tbl_A, 0x7a0u).Load(int3(int(clamped_tx), int(clamped_ty), 0)).x);
    bool v_288 = (0u != (mask_7a0 & (1u << (15u & pix_y))));

    float depth_raw = asfloat(asuint(heap_tex2d_u(tbl_A, 0xf80u).Load(pix_i3).x) & 2147483647u);
    float lin_depth = depth_prod / mad(depth_diff, depth_raw, depth_n);
    float3 world_pos = lin_depth * view_ray_dir;

    float4 gb_920 = heap_tex2d_u(tbl_A, 0x920u).Load(pix_i3);

    // Uniform camera world pos & view-dependent AOV / fog params
    RawView rv_B_180 = make_raw_u(tbl_B, 0x180u);
    float3 cam_pos = asfloat(u_load3(rv_B_180, 192u));

    RawView rv_A_1620 = make_cbv_u(tbl_A, 0x1620u);
    float4 u_1620_1840 = asfloat(u_load4(rv_A_1620, 1840u));
    float4 u_1620_1856 = asfloat(u_load4(rv_A_1620, 1856u));
    uint u_1620_flags = asuint(u_1620_1840.w);

    float v_536 = 0.0f;
    if (v_288) {
        float cb_2352 = asfloat(u_load4(rv_A_1620, 2352u).x);
        float fallback_h = ((cb_2352 < -1.0f) || (cb_2352 > -1.0f)) ? cb_2352 : u_1620_1856.w;
        float d_1480 = heap_tex2d_u(tbl_A, 0x1480u).Load(pix_i3).x;
        float d_a60 = heap_tex2d_u(tbl_A, 0xa60u).Load(pix_i3).x;
        float h_sample;
        if (!(0.0f < d_1480) && !(0.0f < d_a60)) {
            h_sample = -1000.0f;
        } else if (d_a60 > d_1480) {
            h_sample = asfloat(u_load1(rv_A_300, 880u));
        } else {
            float d_eff = depth_prod / mad(depth_diff, d_1480, depth_n);
            h_sample = mad(d_eff, view_ray_dir.z, -cam_pos.z);
        }
        float h_chosen = ((-1000.0f < h_sample) || (-1000.0f > h_sample)) ? h_sample : fallback_h;
        v_536 = max(max_zero((cam_pos.z - world_pos.z) + h_chosen), 9.99999975e-05f);
    }

    float3 fog_a, fog_b;
    if ((u_1620_flags & 8u) == 0u) {
        fog_a = u_1620_1840.zyx;
        fog_b = u_1620_1856.xyz;
    } else {
        RawView rv_A_1680 = make_cbv_u(tbl_A, 0x1680u);
        float4 c0 = asfloat(u_load4(rv_A_1680, 0u));
        float4 c1 = asfloat(u_load4(rv_A_1680, 16u));
        float2 rel = world_pos.xy - cam_pos.xy;
        float2 uv_1 = float2((rel.x - c1.x) / c1.z, mad(-(rel.y - c1.y), 1.0f / c1.w, 1.0f));
        float2 uv_0 = float2((rel.x - c0.x) / c0.z, mad(-(rel.y - c0.y), 1.0f / c0.w, 1.0f));
        float4 s_e80 = heap_tex2d_u(tbl_A, 0xe80u).SampleLevel(s0, uv_1, 0.0f);
        float4 s_860 = heap_tex2d_u(tbl_A, 0x860u).SampleLevel(s0, uv_0, 0.0f);
        float4 s_1380 = heap_tex2d_u(tbl_A, 0x1380u).SampleLevel(s0, uv_1, 0.0f);
        float4 s_6e0 = heap_tex2d_u(tbl_A, 0x6e0u).SampleLevel(s0, uv_0, 0.0f);
        float2 half_s = c1.zw * 0.5f;
        float edge_t = saturate((max(saturate(abs((rel.x - half_s.x) - c1.x) / half_s.x),
                                     saturate(abs((rel.y - half_s.y) - c1.y) / half_s.y)) - 0.800000012f) * 5.00000048f);
        float blend = (edge_t * edge_t) * mad(-2.0f, edge_t, 3.0f);
        float4 m0 = mad(blend, s_860 - s_e80, s_e80);
        float4 m1 = mad(blend, s_6e0 - s_1380, s_1380);
        fog_a = m0.zyx * m0.w;
        fog_b = m1.xyz * m1.w;
    }
    if ((u_1620_flags & 40u) == 40u) {
        fog_a *= u_1620_1840.zyx;
        fog_b *= u_1620_1856.xyz;
    }
    if ((u_1620_flags & 16u) != 0u) {
        float4 c_1792 = asfloat(u_load4(rv_A_1620, 1792u));
        float3 c_1808 = asfloat(u_load3(rv_A_1620, 1808u));
        fog_a = mad(c_1792.w, c_1792.zyx - fog_a, fog_a);
        fog_b = mad(c_1792.w, c_1808 - fog_b, fog_b);
    }
    float v_877 = max(fog_b.x, fog_a.z);
    float v_898 = max(fog_b.y, fog_a.y);
    float v_907 = max(fog_b.z, fog_a.x);

    float ray_inv_len = rsqrt(dot(view_ray_dir, view_ray_dir));
    float3 V = ray_inv_len * view_ray_dir;
    float v_940 = world_pos.z - cam_pos.z;

    float v_944 = saturate(16.5f * (f0_raw.x + f0_raw.y + f0_raw.z));
    float roughness = mad(u_300_1588.z, u_300_1588.y - saturate(v_258 + u_300_1588.x), saturate(v_258 + u_300_1588.x));
    float ndotv_raw = dot(N, V); // wait: v_971 = dot(N, V); v_970 = -dot(N, V)!
    float ndotv_signed = -ndotv_raw;
    float v_984 = max(9.99999975e-05f, abs(ndotv_signed));
    float two_ndotv = ndotv_raw * 2.0f;
    float3 R = mad(ray_inv_len, view_ray_dir, -(two_ndotv * N));

    float3 f0_eff;
    if (0.0f < v_536) {
        float3 s = sqrt(f0_raw);
        float3 num = mad(2.32999992f, s, -0.330000043f);
        float3 den = mad(-0.330000043f, s, 2.32999992f);
        float3 r = saturate(num / den);
        f0_eff = r * r; // (.x=v_1073, .y=v_1072, .z=v_1071)
    } else {
        f0_eff = f0_raw;
    }

    RawView rv_A_1640 = make_cbv_u(tbl_A, 0x1640u);
    float4 g_cbv_480 = asfloat(u_load4(rv_A_1640, 480u));
    float4 v_1151 = asfloat(u_load4(rv_A_1640, 464u));

    bool v_1074 = (65535u == v_260);
    RawView rv_A_e0 = make_raw_u(tbl_A, 0xe0u);
    uint g_obj_word = 0u;
    uint g_mat_word = 0u;
    float v_1136 = 0.0f;
    float v_387 = 0.0f;
    uint v_323 = 7u & v_121;
    bool need_obj_rough = !flag_no_obj_rough && (2u != v_323) && ((3u & v_121) == 1u || v_323 == 0u);
    if (!v_1074 || need_obj_rough) {
        g_obj_word = raw_load1(make_raw_u(tbl_A, 0x540u), (v_260 * 48u) + 12u);
    }
    uint obj_hi = g_obj_word >> 16u;
    if (!v_1074) {
        g_mat_word = raw_load1(rv_A_e0, (obj_hi * 32u) + 4u);
        if (1u == ((g_mat_word >> 2u) & 1u)) {
            v_1136 = g_cbv_480.w;
        }
    }
    if (!flag_no_obj_rough) {
        if (2u == v_323) {
            v_387 = float((uint(255.0f * gb_920.w) >> 7u) & 1u);
        } else if (need_obj_rough) {
            uint v_376 = raw_load1(rv_A_e0, (obj_hi * 32u) + 24u);
            v_387 = 0.00392156886f * float(v_376 & 255u);
        }
    }

    float v_1145 = heap_tex2d_u(tbl_A, 0x1400u).Load(pix_i3).x;
    float v_1163 = max(v_242 ? 1.0f : 0.0f, v_1145);

    float v_2029 = 0.0f;
    float v_2031 = 0.0f;
    if (!(v_1151.z <= 0.0f && v_1151.w <= 0.0f)) {
        uint4 g_bits = asuint(heap_tex2d_u(tbl_B, 0x120u).GatherRed(s0, float2(u_b80_68.z * (1.0f + pix_xf), u_b80_68.w * (1.0f + pix_yf))));
        float4 wA = saturate(0.0322580636f * float4((g_bits >> 6u) & 31u));
        float4 wB = saturate(0.0322580636f * float4((g_bits >> 11u) & 31u));
        if (any(wA > 0.0f) || any(wB > 0.0f)) {
            Texture2D<float4> tex2d_A_dc0 = heap_tex2d_u(tbl_A, 0xdc0u);
            uint max_x = uint(u_b80_68.x + -1.0f);
            uint max_y = uint(u_b80_68.y + -1.0f);
            uint x0 = min(max_x, pix_x & 0xfffffffeu);
            uint x1 = min(max_x, (pix_x & 0xfffffffeu) + 2u);
            uint y0 = min(max_y, pix_y & 0xfffffffeu);
            uint y1 = min(max_y, (pix_y & 0xfffffffeu) + 2u);
            float d11 = tex2d_A_dc0.Load(int3(int(x1), int(y1), 0)).x;
            float d00 = tex2d_A_dc0.Load(int3(int(x0), int(y0), 0)).x;
            float d01 = tex2d_A_dc0.Load(int3(int(x0), int(y1), 0)).x;
            float d10 = tex2d_A_dc0.Load(int3(int(x1), int(y0), 0)).x;

            float fx = frac(0.5f * pix_xf); fx = (fx >= 1.0f) ? 0.99999994f : fx;
            float fy = frac(0.5f * pix_yf); fy = (fy >= 1.0f) ? 0.99999994f : fy;
            float4 wC = saturate(0.0158730168f * float4(g_bits & 63u));

            float d_thresh = 0.125f * max(9.99999975e-06f, lin_depth);
            float4 d_vals = float4(d11, d00, d01, d10);
            float4 lin_d = depth_prod / mad(depth_diff, d_vals, depth_n);
            float k_11 = (fy * fx) * ((abs(lin_d.x - lin_depth) < d_thresh) ? 1.0f : 0.0f);
            float k_00 = ((1.0f - fy) * (1.0f - fx)) * ((abs(lin_d.y - lin_depth) < d_thresh) ? 1.0f : 0.0f);
            float k_01 = ((1.0f - fx) * fy) * ((abs(lin_d.z - lin_depth) < d_thresh) ? 1.0f : 0.0f);
            float k_10 = ((1.0f - fy) * fx) * ((abs(lin_d.w - lin_depth) < d_thresh) ? 1.0f : 0.0f);

            float k_sum = (k_01 + k_11) + (k_10 + k_00);
            float inv_k = 1.0f / k_sum;
            // Original mapping: wC.y->k_11, wC.x->k_01, wC.w->k_00, wC.z->k_10
            float c_acc = mad(wC.z, k_10, mad(wC.w, k_00, mad(wC.x, k_01, wC.y * k_11)));
            // wA.y->k_11, wA.x->k_01, wA.w->k_00, wA.z->k_10
            float a_acc = mad(wA.z, k_10, mad(wA.w, k_00, mad(wA.x, k_01, wA.y * k_11)));
            float b_acc = mad(wB.z, k_10, mad(wB.w, k_00, mad(wB.x, k_01, wB.y * k_11)));

            float c_norm = saturate(c_acc * inv_k);
            float c_inv = saturate(mad(-c_acc, inv_k, 1.0f));
            float a_norm = saturate(a_acc * inv_k);
            float b_norm = saturate(b_acc * inv_k);
            float c_p = 0.200000003f + c_norm;
            float f_val = mad(g_cbv_480.z, (mad(1.0f / (c_p * c_p), 0.0399999991f, -0.0285999998f) - c_inv), c_inv);
            float w_2031 = (v_1151.z * a_norm) * f_val;
            float w_2029 = v_1151.w * (c_inv * b_norm);
            if (!(0.0f < w_2031) && !(0.0f < w_2029)) {
                v_2029 = w_2029;
                v_2031 = w_2031;
            } else {
                float nz_w = saturate((abs(N.z) - 0.5f) * 2.0f);
                float nx_w = saturate((abs(N.x) - 0.5f) * 2.0f);
                float ny_w = saturate((abs(N.y) - 0.5f) * 2.0f);
                float j_off = 5.58823776f * float(u_300_1520 & 63u);
                float h1 = frac(mad(0.0671105608f, j_off + pix_xf, 0.00583714992f * (j_off + pix_yf)));
                if (h1 >= 1.0f) h1 = 0.99999994f;
                float h2 = frac(52.9829178f * h1);
                if (h2 >= 1.0f) h2 = 0.99999994f;
                float nxy_w = nx_w + ny_w;
                float pick = (nxy_w + nz_w) * h2;
                bool use_z_alt = (pick < nx_w);
                bool use_y_alt = use_z_alt || (pick < nxy_w);

                float4 u_1620_1888 = asfloat(u_load4(rv_A_1620, 1888u));
                float u_1620_1872w = asfloat(u_load4(rv_A_1620, 1872u).w);
                float u_1620_2752w = asfloat(u_load4(rv_A_1620, 2752u).w);
                float z_proj = exp2(mad(-g_cbv_480.y, c_norm, -0.5f)) * v_940;
                float rel_x = world_pos.x - cam_pos.x;
                float rel_y = world_pos.y - cam_pos.y;
                float px = use_z_alt ? rel_y : rel_x;
                float py = use_y_alt ? z_proj : rel_y;

                float phase = 0.0238732416f * u_300_1544;
                float2 d_uv = heap_tex2d_u(tbl_A, 0xa80u).SampleLevel(s2, float2(0.075000003f * (u_1620_1888.y * px), 0.075000003f * mad(u_1620_1888.y, py, phase)), 0.0f).yz;
                float lod = max_zero(log2(mad(u_1620_2752w * c_norm, u_1620_1888.w, 1.0f)));
                Texture2D<float4> tex2d_A_1360 = heap_tex2d_u(tbl_A, 0x1360u);
                float s1_v = tex2d_A_1360.SampleLevel(s2, float2((mad(u_1620_1888.y, px, 0.5f) - phase) - d_uv.x, mad(u_1620_1888.y, py, 0.5f) - d_uv.y), lod).z;
                float s2_v = tex2d_A_1360.SampleLevel(s2, float2(mad(u_1620_1888.y, px, phase) + d_uv.x, mad(u_1620_1888.y, py, d_uv.y)), lod).z;
                float c_scale = u_1620_1872w * ((s1_v + s2_v) * 0.5f);
                v_2029 = c_scale * w_2029;
                v_2031 = c_scale * w_2031;
            }
        }
    }

    float3 diff_acc = float3(0.0f, 0.0f, 0.0f);
    float3 amb_acc = float3(0.0f, 0.0f, 0.0f);
    float3 spec_acc = float3(0.0f, 0.0f, 0.0f);

    if (0.0f < v_2031) {
        float t_arg = exp2(0.25f * log2(0.000125000006f * v_940));
        float u_3a0_84 = asfloat(u_load1(make_raw_u(tbl_A, 0x3a0u), 84u));
        RawView rv_B_0 = make_raw_u(tbl_B, 0x0u);
        float3 u_b0_272 = asfloat(u_load3(rv_B_0, 272u));
        float3 u_b0_300 = asfloat(u_load3(rv_B_0, 300u));
        float3 tex_val = heap_tex1d_u(tbl_A, 0x1320u).SampleLevel(s0, t_arg, 0.0f).xyz;
        float ndotl_u = saturate(mad(u_b0_272.z, N.z, mad(-u_b0_272.x, N.y, -u_b0_272.y * N.x)));
        float one_minus = 1.0f - abs(u_b0_272.z);
        float om2 = one_minus * one_minus;
        float fres = 0.0199999996f + ((0.980000019f * one_minus) * (om2 * om2));
        float w = fres * ((0.318309873f * v_2031) * ndotl_u);
        diff_acc = ((u_3a0_84 * u_b0_300) * tex_val) * w;
    }

    // Tile light loop
    Texture3D<float4> tex3d_B_140 = heap_tex3d_u(tbl_B, 0x140u);
    uint tile_x = pix_x >> 3u;
    uint tile_y = pix_y >> 3u;
    uint word_range = asuint(tex3d_B_140.Load(int4(int(tile_x), int(tile_y), 0, 0)).x);
    if (0xffffffffu != word_range) {
        uint word_min = 65535u & word_range;
        uint word_max = word_range >> 16u;
        if (word_min <= word_max) {
            RawView rv_A_360 = make_raw_u(tbl_A, 0x360u);
            RawView rv_B_60 = make_raw_u(tbl_B, 0x60u);
            RawView rv_A_140 = make_raw_u(tbl_A, 0x140u);
            RawView rv_A_3c0 = make_raw_u(tbl_A, 0x3c0u);
            Texture2D<float4> tex2d_A_f20 = heap_tex2d_u(tbl_A, 0xf20u);
            Texture2D<float4> tex2d_A_1220 = heap_tex2d_u(tbl_A, 0x1220u);
            Texture2D<float4> tex2d_A_c80 = heap_tex2d_u(tbl_A, 0xc80u);

            // Hoist diffuse probe lookup into light loop (skipped when tile has 0 lights)
            float3 probe_diff;
            {
                float z_f = max_zero(15.0f * gb_920.z);
                float z0 = floor(z_f);
                float u_base = mad(gb_920.x, 0.05859375f, 0.001953125f);
                float v_coord = mad(gb_920.y, 0.9375f, 0.03125f);
                Texture2D<float4> tex2d_A_ba0 = heap_tex2d_u(tbl_A, 0xba0u);
                float3 p0 = tex2d_A_ba0.SampleLevel(s1, float2(mad(0.0625f, z0, u_base), v_coord), 0.0f).xyz;
                float3 p1 = tex2d_A_ba0.SampleLevel(s1, float2(mad(0.0625f, 1.0f + z0, u_base), v_coord), 0.0f).xyz;
                float z_frac = frac(z_f);
                if (z_frac >= 1.0f) z_frac = 0.99999994f;
                probe_diff = 0.318309873f * mad(p1 - p0, z_frac, p0);
            }

            // Hoist uniform shadow parameters out of the light loop
            uint u_cb128z = u_load4(rv_A_1640, 128u).z;
            uint u_sh_bit = 1u & u_cb128z;
            bool u_sh_b1 = (u_sh_bit == 1u);
            uint u_sh_div = u_sh_bit + 1u;
            float u_sh_scale = 1.0f / (u_sh_b1 ? 15.0f : 255.0f);
            uint u_sh_mask = ((u_cb128z << 2u) & 4u) ^ 7u;
            uint u_sh_mul = (((u_cb128z << 2u) & 4u) ^ 4u) + 4u;
            uint u_cb80x = u_load4(rv_A_1640, 80u).x;
            uint u_cb80_recip;
            {
                uint r0 = uint(4.29496678e+09f * (1.0f / float(u_cb80x)));
                uint rem = (0u - u_cb80x) * r0;
                u_cb80_recip = r0 + uint((uint64_t(r0) * uint64_t(rem)) >> 32u);
            }
            uint u_pix_x_masked = (pix_x >> u_sh_bit) & u_sh_mask;

            // Precompute base roughness terms inside active light block
            float ndotv2 = v_984 * v_984;
            RoughTerms base_rt = calc_rough_terms(roughness, ndotv2);

            bool mat_flag_1 = (1u == (3u & v_121));
            bool mat_not_1 = !mat_flag_1;
            bool mat_mask_cond = (mat_flag_1 ? false : flag_no_obj_rough);
            float3 fog_k = float3(-1.44269502f * v_877, -1.44269502f * v_898, -1.44269502f * v_907);

            for (uint word_idx = word_min; word_idx <= word_max; ++word_idx) {
                uint word_mask = asuint(tex3d_B_140.Load(int4(int(tile_x), int(tile_y), int(word_idx + 1u), 0)).x);
                while (word_mask != 0u) {
                    uint bit_idx = firstbitlow(word_mask);
                    word_mask &= ~(1u << bit_idx);
                    uint light_idx = bit_idx + (word_idx << 5u);
                    uint l_base = light_idx << 9u;

                    // Stage A: load offset 16u and cull by material flags
                    uint4 l_16 = raw_load4(rv_A_360, l_base + 16u);
                    uint l_flags = l_16.z;
                    bool f_17 = ((131072u & l_flags) == 0u);
                    if (f_17 ? false : mat_not_1) continue;
                    bool f_26 = (1u == (1u & (l_flags >> 26u)));
                    bool c_26 = (f_17 ? mat_flag_1 : true);
                    if (f_26 && c_26) continue;

                    // Stage B: load position (offset 0u) and compute clip-plane attenuation
                    float4 l_0 = asfloat(raw_load4(rv_A_360, l_base));
                    float3 delta = l_0.xyz - world_pos;

                    float clip_atten;
                    {
                        bool cond_a = (f_26 ? (f_17 && mat_mask_cond) : flag_no_obj_rough);
                        float w_base;
                        bool cond_b = (f_26 ? (f_17 && mat_not_1) : true);
                        if (cond_a) {
                            w_base = 1.0f;
                        } else {
                            float w0 = (((1u & (l_flags >> 22u)) == 1u) && cond_b) ? v_387 : 1.0f;
                            w_base = (((1u & (l_flags >> 23u)) == 1u) && cond_b) ? (1.0f - v_387) : w0;
                        }
                        if (((1u & (l_flags >> 20u)) == 1u) && cond_b) {
                            w_base *= v_1163;
                        }
                        if (((1u & (l_flags >> 21u)) == 1u) && cond_b) {
                            w_base *= (1.0f - v_1163);
                        }
                        if (((16777216u & l_flags) == 0u) && cond_b) {
                            clip_atten = w_base;
                        } else {
                            uint p_info = raw_load1(rv_A_360, l_base + 60u);
                            float p_atten = 1.0f;
                            if (p_info >= 16777216u) {
                                uint p_cnt = p_info >> 24u;
                                uint p_idx = 0u;
                                for (;;) {
                                    float4 pl = asfloat(raw_load4(rv_A_360, l_base + ((p_idx << 5u) | 16u) + 144u));
                                    float d_pl = saturate(mad(-delta.z, pl.z, mad(-delta.x, pl.x, -delta.y * pl.y)) + pl.w);
                                    p_atten *= (d_pl * d_pl);
                                    p_idx += 1u;
                                    if (p_idx >= p_cnt) break;
                                }
                            }
                            if (((1u & (l_flags >> 27u)) == 1u) && cond_b) {
                                p_atten = 1.0f - p_atten;
                            }
                            clip_atten = p_atten * w_base;
                        }
                    }
                    if (!(abs(clip_atten) > 0.0f)) continue;

                    // Stage C: shadow map check (offsets 80u, 96u)
                    uint4 l_80 = raw_load4(rv_A_360, l_base + 80u);
                    uint2 l_96 = raw_load2(rv_A_360, l_base + 96u);
                    uint sh_id = l_80.y & 511u;
                    uint sh_opac_u = l_96.x >> 24u;
                    float total_atten = clip_atten;
                    if (sh_id != 511u && sh_opac_u != 0u) {
                        uint2 sh_off = raw_load2(rv_B_60, sh_id << 3u);
                        uint sx = sh_off.x + pix_x;
                        uint sy = sh_off.y + pix_y;
                        uint tx = uint(int(sx + (uint(int(sx) >> 31u) >> 29u)) >> 3u);
                        uint ty = uint(int(sy + (uint(int(sy) >> 31u) >> 29u)) >> 3u);
                        uint sh_raw = asuint(tex2d_A_f20.Load(int3(int(tx), int(ty), 0)).x);
                        float sh_val;
                        if (255u < sh_raw) {
                            uint v_2803 = sh_raw - 256u;
                            uint q = uint((uint64_t(v_2803) * uint64_t(u_cb80_recip)) >> 32u);
                            uint rem = v_2803 - (q * u_cb80x);
                            if (u_cb80x <= rem) { rem -= u_cb80x; q += 1u; }
                            if (u_cb80x <= rem) { rem -= u_cb80x; q += 1u; }
                            uint page_y = (q << 3u) | (7u & pix_y);
                            uint page_x = u_pix_x_masked + (u_sh_mul * rem);
                            uint byte_val = asuint(tex2d_A_1220.Load(int3(int(page_x), int(page_y), 0)).x);
                            if (!u_sh_b1) {
                                sh_val = 0.00392156886f * float(byte_val);
                            } else {
                                uint nib = (1u == (1u & pix_x)) ? ((byte_val >> 4u) & 15u) : (15u & byte_val);
                                sh_val = 0.0666666701f * float(nib);
                            }
                        } else {
                            sh_val = float(sh_raw) * u_sh_scale;
                        }
                        total_atten = mad(0.00392156886f * (-1.0f + sh_val), float(sh_opac_u), 1.0f) * clip_atten;
                    }
                    if (!(abs(total_atten) > 0.0f)) continue;

                    // Stage D: load offset 32u (light basis/extents) and early backface cull for rect lights
                    uint4 l_32 = raw_load4(rv_A_360, l_base + 32u);
                    float3 A_raw = unpack_f16_vec3(l_16.y, l_16.z);
                    float3 A = A_raw * rsqrt(dot(A_raw, A_raw));
                    uint l_type = l_flags >> 30u;
                    float ndotl_plane = dot(A, delta);
                    if (l_type == 3u && !(-0.0f > ndotl_plane)) continue;

                    // Stage E: load remaining light fields (64u, 48u)
                    uint4 l_64 = raw_load4(rv_A_360, l_base + 64u);
                    uint4 l_48 = raw_load4(rv_A_360, l_base + 48u);
                    uint v_2959 = l_48.x & 16777215u;
                    uint v_2961 = l_64.w & 16777215u;
                    bool has_tex1 = (v_2959 != 0u);
                    bool has_tex2 = (v_2961 != 0u);

                    float r_add = 0.00392156886f * float(l_64.w >> 24u);
                    RoughTerms rt = base_rt;
                    if (0.0f < r_add) {
                        rt = calc_rough_terms(mad(r_add, 1.0f - roughness, roughness), ndotv2);
                    }

                    float l_radius = f16tof32(l_32.w & 65535u);
                    float l_radius2 = l_radius * l_radius;
                    float dist2 = dot(delta, delta);
                    float inv_dist = rsqrt(dist2);
                    float3 L_center = delta * inv_dist;

                    float l_intensity = asfloat(l_80.z);
                    float l_fade_bias = asfloat(l_48.z);
                    float l_fade_scale = f16tof32(l_48.w & 65535u);
                    float l_range_inv = f16tof32(asuint(l_0.w) & 65535u);

                    float l_5211 = dist2;
                    float3 l_5212_v = L_center;
                    float l_5215 = 0.0f, l_5216 = 0.0f, l_5217 = 0.0f, l_5221 = 0.0f;
                    float3 l_5218_v = float3(0.0f, 0.0f, 0.0f);
                    float3 l_5222 = float3(1.0f, 1.0f, 1.0f);
                    float3 l_5225 = float3(1.0f, 1.0f, 1.0f);
                    float3 l_5228 = float3(1.0f, 1.0f, 1.0f);

                    if ((l_type & 1u) != 0u) {
                        // 2D-textured lights: Type 1 (Spot/Disc) and Type 3 (Rect/Area)
                        float3 B_raw = unpack_f16_vec3(l_32.x, l_32.y);
                        float3 B = B_raw * rsqrt(dot(B_raw, B_raw));
                        float3 C = cross(A, B);

                        float2 t1_uv_xy = float2(0.0f, 0.0f);
                        float2 t2_uv_a = float2(0.0f, 0.0f);
                        float2 t2_uv_b = float2(0.0f, 0.0f);
                        float mip1 = 0.0f, mip2 = 0.0f;

                        if (l_type == 1u) {
                            float h_plane = -ndotl_plane;
                            float cone_cap = asfloat(raw_load1(rv_A_140, light_idx << 3u));
                            if (!(h_plane <= cone_cap)) continue;

                            float disc_off = 0.00392156886f * float(l_64.x >> 24u);
                            float3 d_disc = delta + (disc_off * A);
                            float disc_dist2 = dot(d_disc, d_disc);
                            float disc_r2_sum = l_radius2 + disc_dist2;
                            float r2_over_d2 = l_radius2 / disc_r2_sum;

                            float3 cone_vec = (-h_plane * A) - delta;
                            float cone_len = sqrt(dot(cone_vec, cone_vec));

                            float cone_a = f16tof32(l_64.y & 65535u);
                            float cone_b = f16tof32(l_64.y >> 16u);
                            float cone_w = f16tof32(l_16.w & 65535u);
                            float cone_k = f16tof32(l_16.w >> 16u);
                            float cone_inner = f16tof32(l_80.w >> 16u);
                            float cone_outer = f16tof32(l_80.w & 65535u);

                            float edge_t = saturate(max_zero(h_plane - cone_inner) * cone_outer);
                            float edge_s = (edge_t * edge_t) * mad(edge_t, -2.0f, 3.0f);
                            float cone_prof = saturate(mad((cone_a - cone_b) * edge_s + cone_b, cone_len, 0.0f));

                            float range_sat = saturate(mad(-(l_range_inv * dist2), l_range_inv * dist2, 1.0f));
                            float fade_sat = saturate(mad(l_fade_scale, dist2, l_fade_bias));
                            float dir_dot = saturate(mad(-A.z, L_center.z, mad(-A.x, L_center.x, -(A.y * L_center.y))));
                            float beam_t = saturate(mad(dir_dot, cone_w, cone_k));
                            float beam_t2 = beam_t * beam_t;
                            float beam_f = mad(beam_t2 * beam_t2, mad(-beam_t, beam_t, mad(-beam_t, beam_t, 3.0f)), mad(beam_t, -beam_t, beam_t));
                            float cone_atten = (range_sat * range_sat) * total_atten * fade_sat * beam_t * beam_f;
                            float disc_fade = mad(-(cone_prof * cone_prof), mad(cone_prof, -2.0f, 3.0f), 1.0f);
                            float w_main = cone_atten * disc_fade;

                            l_5221 = (l_intensity * r2_over_d2) * w_main;
                            if (!(0.0f < l_5221)) continue;

                            l_5216 = l_5221 * ltc_sample(tex2d_A_c80, dot(N, L_center), r2_over_d2);

                            float3 R_in = R;
                            float r_dot_A = saturate(dot(A, R_in)) + 0.00100000005f;
                            float3 R_proj = R_in - (r_dot_A * A);
                            float proj_t = dot(A, d_disc) / dot(A, R_proj);
                            float3 hit_p = mad(R_proj, proj_t, -d_disc);
                            float hit_t = saturate(l_radius * rsqrt(dot(hit_p, hit_p)));
                            float3 mrp = mad(hit_t, hit_p, d_disc);
                            float mrp_inv = rsqrt(9.99999997e-07f + dot(mrp, mrp));

                            l_5212_v = d_disc * rsqrt(disc_dist2);
                            l_5215 = (mrp_inv * mrp_inv) * w_main;
                            l_5217 = mrp_inv;
                            l_5218_v = mrp * mrp_inv;

                            if (has_tex1) {
                                t1_uv_xy = float2(dot(C, L_center), dot(B, L_center)) / dot(A, L_center);
                            }
                            if (has_tex2) {
                                float mip_k = float((l_16.x >> 18u) & 15u);
                                float occ_r = saturate(1.0869565f * (-0.0799999982f + rt.r_eff));
                                float occ_sqrt = sqrt(occ_r);
                                float spot_r_eff = mad(saturate(u_spot_r_bias + (l_radius * u_spot_r_scale)), occ_r - occ_sqrt, occ_sqrt);
                                mip2 = mip_k * spot_r_eff;
                                mip1 = mip_k * saturate((h_plane - disc_off) * f16tof32(l_80.x & 65535u));
                                float inv_z1 = 1.0f / (1.0f + (h_plane - disc_off));
                                t2_uv_a = float2(dot(C, -d_disc), dot(B, -d_disc)) * inv_z1;
                                t2_uv_b = float2(dot(C, hit_p), dot(B, hit_p));
                            }
                        } else {
                            // Type 3: Rect / Area light
                            float hh = f16tof32(l_32.w >> 16u);
                            float3 d_neg = -delta;
                            float proj_b = dot(B, d_neg);
                            float proj_c = dot(C, d_neg);

                            float rect_c0 = saturate(mad(l_range_inv * dist2, -l_range_inv * dist2, 1.0f));
                            float rect_c1 = saturate(mad(l_fade_scale, dist2, l_fade_bias));
                            float w_main = (rect_c0 * rect_c0) * total_atten * rect_c1;

                            float s_x = (0.0f <= proj_b) ? l_radius : -l_radius;
                            float s_y = (0.0f <= proj_c) ? hh : -hh;
                            float3 c_near = -(delta + (s_x * B) + (s_y * C));
                            float3 c_near_n = c_near * rsqrt(dot(c_near, c_near));
                            float dot_B = dot(B, c_near_n);
                            float dot_C = dot(C, c_near_n);
                            float d_b_s = (0.0f <= proj_b) ? -dot_B : dot_B;
                            float d_c_s = (0.0f <= proj_c) ? -dot_C : dot_C;
                            float f_b = saturate(mad(d_b_s, f16tof32(l_32.z & 65535u), f16tof32(l_32.z >> 16u)));
                            float f_c = saturate(mad(d_c_s, f16tof32(l_64.z & 65535u), f16tof32(l_64.z >> 16u)));
                            float edge_fade = (w_main * mad(-2.0f, f_b, 3.0f)) * mad(f_c, -2.0f, 3.0f);
                            float w_rect_full = edge_fade * ((rect_c0 * f_b * f_c) * (rect_c0 * f_b * f_c));
                            float w_lt_intensity = l_intensity * w_rect_full;
                            if (!(0.0f < w_lt_intensity)) continue;

                            float3 r_w = l_radius * B;
                            float3 r_h = hh * C;
                            float3 c0 = delta + r_w + r_h;
                            float3 c1 = delta - r_w + r_h;
                            float3 c2 = delta + r_w - r_h;
                            float3 c3 = delta - r_w - r_h;

                            float3 p0 = c0 * rsqrt(dot(c0, c0));
                            float3 p1 = c1 * rsqrt(dot(c1, c1));
                            float ndotc_sum = saturate(dot(N, p0)) + saturate(dot(N, p1));
                            float3 e01 = norm_cross(p0, p1);

                            float3 p2 = c2 * rsqrt(dot(c2, c2));
                            ndotc_sum += saturate(dot(N, p2));
                            float3 e20 = norm_cross(p2, p0);
                            float angle_sum = -6.28318548f + rect_edge_angle(dot(e01, e20));

                            float3 p3 = c3 * rsqrt(dot(c3, c3));
                            ndotc_sum += saturate(dot(N, p3));
                            float3 e13 = norm_cross(p1, p3);
                            angle_sum += rect_edge_angle(dot(e13, e01));

                            float3 e32 = norm_cross(p3, p2);
                            angle_sum += rect_edge_angle(dot(e20, e32)) + rect_edge_angle(dot(e32, e13));

                            l_5221 = w_lt_intensity * max_zero(angle_sum);
                            if (!(0.0f < l_5221)) continue;

                            l_5216 = (0.0397887342f * l_5221) * mad(4.0f, saturate(dot(N, L_center)), ndotc_sum);

                            float3 R_in = R;
                            float r_dot_A = saturate(dot(A, R_in)) + 0.00100000005f;
                            float3 R_proj = R_in - (r_dot_A * A);
                            float plane_t = ndotl_plane / dot(A, R_proj);
                            float3 hit_p = mad(R_proj, plane_t, -delta);
                            float hit_u = dot(B, hit_p);
                            float hit_v = dot(C, hit_p);
                            float hw = abs(l_radius);
                            float hh_a = abs(hh);
                            float3 mrp = delta + (clamp(hit_u, -hw, hw) * B) + (clamp(hit_v, -hh_a, hh_a) * C);
                            float mrp_inv = rsqrt(9.99999997e-07f + dot(mrp, mrp));

                            l_5215 = (mrp_inv * mrp_inv) * w_rect_full;
                            l_5217 = mrp_inv;
                            l_5218_v = mrp * mrp_inv;

                            if (has_tex1) {
                                float inv_1m = 0.5f / (1.0f - ndotl_plane);
                                t1_uv_xy = float2(proj_c * f16tof32(l_80.x >> 16u), proj_b * f16tof32(l_80.x & 65535u)) * inv_1m;
                            }
                            if (has_tex2) {
                                float mip_k = float((l_16.x >> 18u) & 15u);
                                float r1 = f16tof32(l_80.x & 65535u);
                                float r2 = f16tof32(l_80.x >> 16u);
                                mip1 = mip_k * saturate((-0.5f * ndotl_plane) * (r2 + r1));
                                mip2 = mip_k * saturate(1.0869565f * (-0.0799999982f + rt.r_eff));
                                t2_uv_a = float2(proj_c * r2, proj_b * r1) / (1.0f - ndotl_plane);
                                t2_uv_b = float2(hit_v, hit_u);
                            }
                        }

                        if (has_tex1) {
                            uint t_112x = raw_load1(rv_A_360, l_base + 112u);
                            float2 uv_sc = 0.5f * float2(f16tof32(t_112x & 65535u), f16tof32(t_112x >> 16u));
                            float2 uv1 = mad(float2(uv_sc.x, -uv_sc.y), t1_uv_xy, float2(0.5f, 0.5f));
                            Texture2D<float4> t2d_1 = heap_tex2d_nu(v_2959);
                            l_5222 = (l_type == 1u) ? t2d_1.SampleLevel(s3, uv1, 0.0f).xyz : t2d_1.SampleLevel(s0, uv1, 0.0f).xyz;
                        }
                        if (has_tex2) {
                            uint2 t_112yz = raw_load2(rv_A_360, l_base + 116u);
                            float tex_u_s = f16tof32(t_112yz.x & 65535u);
                            float tex_u_o = f16tof32(t_112yz.y & 65535u);
                            float tex_v_s = f16tof32(t_112yz.x >> 16u);
                            float tex_v_o = f16tof32(t_112yz.y >> 16u);
                            Texture2D<float4> t2d_2 = heap_tex2d_nu(v_2961);
                            l_5228 = t2d_2.SampleLevel(s1, mad(float2(tex_u_s, -tex_v_s), t2_uv_a, float2(tex_u_o, tex_v_o)), mip1).xyz;
                            l_5225 = t2d_2.SampleLevel(s1, mad(float2(tex_u_s, -tex_v_s), t2_uv_b, float2(tex_u_o, tex_v_o)), mip2).xyz;
                        }
                    } else {
                        // Cube-textured lights: Type 0 (Point/Sphere) and Type 2 (Capsule/Tube)
                        float half_len = 0.0f;
                        float3 seg_vec = float3(0.0f, 0.0f, 0.0f);
                        float3 p_start = float3(0.0f, 0.0f, 0.0f);
                        float3 d_seg = delta;
                        float d2_eff = dist2;
                        float3 L_eff = L_center;

                        if (l_type == 2u) {
                            half_len = f16tof32(l_32.w >> 16u);
                            seg_vec = half_len * A;
                            p_start = l_0.xyz - (0.5f * seg_vec);
                            float seg_t = saturate(dot(seg_vec, world_pos - p_start) / dot(seg_vec, seg_vec));
                            float3 seg_pt = mad(seg_t, seg_vec, p_start);
                            d_seg = seg_pt - world_pos;
                            d2_eff = dot(d_seg, d_seg);
                            L_eff = d_seg * rsqrt(d2_eff);
                        }

                        float range_sat = saturate(mad(-(l_range_inv * d2_eff), l_range_inv * d2_eff, 1.0f));
                        float fade_sat = saturate(mad(l_fade_scale, d2_eff, l_fade_bias));
                        float w_main = (range_sat * range_sat) * total_atten * fade_sat;
                        float r2_over_d2 = l_radius2 / d2_eff;

                        l_5221 = (l_intensity * r2_over_d2) * w_main;
                        if (!(0.0f < l_5221)) continue;

                        l_5212_v = L_eff;
                        l_5216 = l_5221 * ltc_sample(tex2d_A_c80, dot(N, L_eff), r2_over_d2);

                        float3 L_spec_dir = mad(L_eff - R, rt.r2 * rt.r2, R);
                        float3 q_ray = delta;
                        float q_ray_len2 = dist2;
                        float3 d_tex = delta;
                        float3 r_dir;

                        if (l_type == 2u) {
                            float3 d_start = p_start - world_pos;
                            float sv_dot = dot(seg_vec, L_spec_dir);
                            float t_mrp = saturate(mad(sv_dot, dot(L_spec_dir, d_start), -dot(seg_vec, d_start)) / mad(-sv_dot, sv_dot, half_len * half_len));
                            float3 q_pt = mad(seg_vec, t_mrp, d_start);
                            float q_dot_l = dot(q_pt, L_spec_dir);
                            float3 perp = mad(q_dot_l, L_spec_dir, -q_pt);
                            float p_t = saturate(l_radius * rsqrt(9.99999975e-05f + dot(perp, perp)));
                            float3 mrp = mad(p_t, perp, q_pt);
                            float mrp_inv = rsqrt(9.99999975e-05f + dot(mrp, mrp));

                            l_5215 = (mrp_inv * mrp_inv) * w_main;
                            l_5217 = mrp_inv;
                            l_5218_v = mrp * mrp_inv;

                            if (has_tex1 || has_tex2) {
                                float mix_t = 0.00392156886f * float(l_48.x >> 24u);
                                float3 seg_pt_w = d_seg + world_pos;
                                d_tex = mad(mix_t, l_0.xyz - seg_pt_w, d_seg);
                                q_ray = q_pt;
                                q_ray_len2 = dot(q_pt, q_pt);
                                r_dir = mad(-rt.r_eff, p_t * perp, mrp) * mrp_inv;
                            }
                        } else {
                            float d_dot_l = dot(delta, L_spec_dir);
                            float3 perp = mad(d_dot_l, L_spec_dir, -delta);
                            float p_t = saturate(l_radius * rsqrt(dot(perp, perp)));
                            float3 mrp = mad(p_t, perp, delta);
                            float mrp_inv = rsqrt(dot(mrp, mrp));

                            l_5215 = (mrp_inv * mrp_inv) * w_main;
                            l_5217 = mrp_inv;
                            l_5218_v = mrp * mrp_inv;
                            if (has_tex2) {
                                r_dir = mad(L_center - l_5218_v, rt.r_eff, l_5218_v);
                            }
                        }

                        if (has_tex1 || has_tex2) {
                            float3 B_raw = unpack_f16_vec3(l_32.x, l_32.y);
                            float3 B = B_raw * rsqrt(dot(B_raw, B_raw));
                            float3 C = cross(A, B);
                            float3 c_dir = float3(dot(C, d_tex), -dot(B, d_tex), dot(A, d_tex));
                            if (has_tex1) {
                                l_5222 = heap_texcube_nu(v_2959).SampleLevel(s0, c_dir, 0.0f).xyz;
                            }
                            if (has_tex2) {
                                TextureCube<float4> cube2 = heap_texcube_nu(v_2961);
                                l_5228 = cube2.SampleLevel(s2, c_dir, 40.0f * l_radius).xyz;
                                float occ_r = saturate(1.0869565f * (-0.0799999982f + rt.r_eff));
                                float mip2 = float((l_16.x >> 18u) & 15u) * occ_r;
                                float r_dot_q = dot(r_dir, q_ray);
                                float ray_t = r_dot_q - sqrt(mad(r_dot_q, r_dot_q, l_radius2 - q_ray_len2));
                                float3 hit_c = mad(ray_t, r_dir, -delta);
                                float3 c2_dir = float3(-dot(C, hit_c), dot(B, hit_c), -dot(A, hit_c));
                                l_5225 = cube2.SampleLevel(s2, c2_dir, mip2).xyz;
                            }
                        }
                    }

                    // Common BRDF evaluation (only reached when 0.0f < l_5221!)
                    float4 mat_col = asfloat(raw_load4(rv_A_3c0, (511u & l_16.x) << 4u));
                    float3 col_base = mat_col.xyz * mat_col.w;
                    float3 col_diff = col_base;
                    float col_amb = f16tof32((l_64.z << 5u) & 32736u);

                    if (has_tex1) {
                        float3 t1 = l_5222;
                        uint mask_rgb = l_64.x & 16777215u;
                        float3 t_mod;
                        if (mask_rgb == 0u) {
                            t_mod = float3(asfloat(uint(t1.x)), asfloat(uint(t1.y)), asfloat(uint(t1.z)));
                        } else {
                            float3 c_bytes = float3(float(mask_rgb & 255u), float((mask_rgb >> 8u) & 255u), float(mask_rgb >> 16u));
                            t_mod = saturate(mad(0.00392156886f, c_bytes, 1.0f - t1.y)) * t1.x;
                        }
                        float t1_blend = saturate(mad(f16tof32(l_48.y & 65535u), l_5211, asfloat(l_96.y)));
                        float3 t_fin = mad(t1_blend, 1.0f - t_mod, t_mod);
                        col_diff = col_base * t_fin;
                        col_amb = (0.333333343f * col_amb) * (t_fin.x + t_fin.y + t_fin.z);
                    }

                    float3 fog_atten = float3(1.0f, 1.0f, 1.0f);
                    if ((262144u & l_flags) != 0u) {
                        fog_atten = exp2(fog_k * sqrt(l_5211));
                    }
                    if (1u == (1u & (l_flags >> 18u))) {
                        float up_z = max_zero(-L_center.z);
                        fog_atten *= ((up_z * up_z) * up_z);
                    }

                    float3 col_d = fog_atten * col_diff;
                    float3 col_s1 = col_d;
                    float3 col_s2 = col_d;
                    if (has_tex2) {
                        float sh_opac_f = 0.00392156886f * float((l_80.y >> 9u) & 255u);
                        float3 t2_d = mad(sh_opac_f, l_5228 - 1.0f, 1.0f);
                        col_s1 = col_d * t2_d;
                        col_s2 = col_d * l_5225;
                    }

                    float s2_luma = mad(0.0720999986f, col_s2.z, mad(0.212500006f, col_s2.x, 0.715399981f * col_s2.y));
                    float3 col_spec = mad(s2_luma - col_s2, v_1136, col_s2);

                    float3 h_diff_v = l_5212_v - V;
                    float3 h_spec_v = l_5218_v - V;
                    float h_diff_inv = rsqrt(dot(h_diff_v, h_diff_v));
                    float h_spec_inv = rsqrt(dot(h_spec_v, h_spec_v));

                    float ndotl_d = saturate(dot(N, l_5212_v));
                    float ndotl_s = saturate(dot(N, l_5218_v));
                    float ldoth_d = saturate(dot(l_5212_v, h_diff_v * h_diff_inv));
                    float ndoth_s = saturate(dot(N, h_spec_v * h_spec_inv));
                    float ldoth_s = saturate(dot(l_5218_v, h_spec_v * h_spec_inv));

                    // Disney diffuse + GGX specular
                    float one_minus_ndv = 1.0f - v_984;
                    float om_ndv2 = one_minus_ndv * one_minus_ndv;
                    float om_ndv5 = (om_ndv2 * om_ndv2) * one_minus_ndv;
                    float one_minus_ndl = 1.0f - ndotl_d;
                    float om_ndl2 = one_minus_ndl * one_minus_ndl;
                    float om_ndl4 = om_ndl2 * om_ndl2;
                    float om_ndl5 = om_ndl4 * one_minus_ndl;

                    float r2 = rt.r2;
                    float r4 = r2 * r2;
                    float one_minus_r4 = 1.0f - r4;
                    float two_r2 = r2 + r2;
                    float fd90_m1 = mad(r2, 0.5f, -1.0f);
                    float f_ss = mad(om_ndl5, fd90_m1, 1.0f) * mad(om_ndv5, fd90_m1, 1.0f);
                    float ldh_r = (ldoth_d * ldoth_d) * two_r2;
                    float f_retro = mad((ldh_r - 1.0f) * om_ndv5, om_ndl5, mad(om_ndl4, one_minus_ndl, om_ndv5));
                    float diff_brdf = 0.318309873f * (mad(-0.337748349f, r2, 1.0f) * mad(f_retro, ldh_r, f_ss));

                    float ndoth_s2 = ndoth_s * ndoth_s;
                    float d_denom = mad(ndoth_s2, one_minus_r4, r4);
                    float d_ggx = ((r2 / d_denom) * (r2 / d_denom)) * (0.318309873f * ndotl_s);

                    float vis_l = sqrt(mad(ndotl_s * ndotl_s, one_minus_r4, r4));
                    float vis_denom = mad(vis_l, v_984, ndotl_s * rt.vis_v);
                    float vis_g = 0.5f / vis_denom;

                    float3 f0_inv = v_944 - f0_eff;
                    float om_ldh = 1.0f - ldoth_s;
                    float om_ldh2 = om_ldh * om_ldh;
                    float om_ldh5 = (om_ldh2 * om_ldh2) * om_ldh;
                    float3 fresnel = mad(om_ldh5, f0_inv, f0_eff);

                    float aniso_h = f16tof32(l_64.z >> 16u) * l_5217;
                    float spec_norm_t = (0.00100000005f + ldoth_s) * r4;
                    float spec_denom = mad(0.25f * aniso_h, mad(3.0f, r2, aniso_h), spec_norm_t);
                    float spec_scale = (d_ggx * vis_g) * (spec_norm_t / spec_denom);

                    float poly_a = mad(mad(mad(r2, 0.733430028f, -2.61748004f), r2, 2.77203012f), r2, -0.202759996f) * (-1.45940006f * r2);
                    float poly_b = mad(mad(mad(mad(ndotl_s, 4.51785994f, -13.7034302f), ndotl_s, 15.8884401f), ndotl_s, -9.11367989f), ndotl_s, 3.09506989f);
                    float energy_comp = (1.0f / mad(poly_a * ndotl_s, poly_b, 1.0f)) - 1.0f;
                    float3 ms_comp = mad(energy_comp, f0_eff, 1.0f);

                    float3 one_minus_f = 1.0f - fresnel;
                    float amb_w = (mat_col.w * l_5216) * col_amb;

                    diff_acc += (col_s1 * l_5216) * (diff_brdf * one_minus_f);
                    amb_acc += (probe_diff * one_minus_f) * amb_w;
                    spec_acc += (col_spec * ((fresnel * spec_scale) * ms_comp)) * l_5215;
                }
            }
        }
    }

    // Post-light-loop IBL, reflection, subsurface, fog & output
    float3 f0_inv_post = v_944 - f0_eff;
    float2 u_2a0 = asfloat(u_load2(make_raw_u(tbl_A, 0x2a0u), 0u));
    float3 brdf_lut = heap_tex2d_u(tbl_A, 0x1080u).SampleLevel(s1, float2(v_984, roughness), 0.0f).xyz;
    float3 ibl_spec = heap_tex2d_u(tbl_A, 0x720u).SampleLevel(s4, screen_uv, 0.0f).xyz;
    float3 ibl_diff = heap_tex2d_u(tbl_A, 0xfc0u).SampleLevel(s0, screen_uv, 0.0f).xyz;

    float3 ibl_diff_scaled = ibl_diff * (mad(-brdf_lut.x, f0_inv_post, mad(-brdf_lut.y, f0_eff, 1.0f)) * brdf_lut.z);
    float3 col_630 = u_2a0.x * ibl_diff_scaled;

    float3 ibl_spec_base = u_2a0.x * ibl_spec;
    float ibl_spec_luma = mad(0.0720999986f, ibl_spec_base.z, mad(0.212500006f, ibl_spec_base.x, 0.715399981f * ibl_spec_base.y));
    float3 ibl_spec_desat = mad(ibl_spec_luma - ibl_spec_base, v_1136, ibl_spec_base);
    float3 spec_f = mad((-1.0f + (1.0f / brdf_lut.y)), f0_eff, 1.0f) * mad(brdf_lut.x, f0_inv_post, brdf_lut.y * f0_eff);
    float3 ibl_spec_lit = spec_f * ibl_spec_desat;

    uint mat_low3 = 7u & v_121;
    uint sub_flag = (1u == (3u & v_121)) ? 1u : 0u;
    if (!v_1074) {
        sub_flag |= ((g_mat_word >> 1u) & 1u);
    }

    if (0u != sub_flag) {
        RawView rv_A_580 = make_raw_u(tbl_A, 0x580u);
        float4 s580_144 = asfloat(u_load4(rv_A_580, 144u));
        float3 s580_164 = asfloat(u_load3(rv_A_580, 164u));
        float s580_24 = asfloat(u_load1(rv_A_580, 24u));
        float3 s580_0 = asfloat(u_load3(rv_A_580, 0u));

        float rim_t = exp2(s580_144.w * log2(saturate(1.0f - v_984)));
        float d_t = saturate(lin_depth / s580_144.x);
        float nz_t = saturate(s580_164.z + N.z);
        float3 rim_col = s580_0 * (s580_24 * ((nz_t * mad(s580_144.z - s580_144.y, d_t, s580_144.y)) * mad(s580_164.y - s580_164.x, rim_t, s580_164.x)));
        col_630 = mad(rim_col, col_630, col_630);
        ibl_spec_lit = mad(rim_col, ibl_spec_lit, ibl_spec_lit);
    }

    float3 v_630 = mad(col_630, v_2029, col_630 + diff_acc);
    float3 total_spec = ibl_spec_lit + spec_acc;
    float3 total_amb = col_630 + amb_acc;

    float v_6340 = asfloat(u_load1(make_raw_u(tbl_A, 0x2c0u), 552u));
    float4 u_1640_64 = asfloat(u_load4(rv_A_1640, 64u));
    if (!(v_6340 <= 0.0f) && !(6u == mat_low3)) {
        float4 u_1640_528 = asfloat(u_load4(rv_A_1640, 528u));
        uint2 wet_xy = uint2(float(asuint(u_1640_528.x)) * screen_uv.x, float(asuint(u_1640_528.y)) * screen_uv.y);
        float3 wet_n_raw = heap_tex2d_u(tbl_A, 0x10c0u).Load(int3(int(wet_xy.x), int(wet_xy.y), 0)).xyz;
        float3 wet_n_s = mad(wet_n_raw, 2.0f, -1.0f);
        float wet_len2 = dot(wet_n_s, wet_n_s);
        float wet_len = saturate(sqrt(wet_len2));
        if (1.0f > wet_len) {
            float wet_inv = rsqrt(wet_len2);
            float3 wet_dir = wet_inv * wet_n_s;
            float3 wet_blend = normalize(mad(N - wet_dir, wet_len, wet_dir));
            float r_clamped = max(0.100000001f, roughness);
            float r_diff = abs(r_clamped - wet_len);
            float denom = mad(3.14159274f, r_clamped + wet_len, -(3.14159274f * r_diff));
            float k = dot(wet_blend, R) / max(9.99999975e-05f, wet_len);
            float ang = mad(mad(k * k, -0.698131025f, -0.872663975f), k, mad(r_diff, -3.14159274f, 1.57079637f));
            float occ = saturate((-ang / denom) + 1.0f);
            float inv_range = WaveReadLaneFirst(fix_inf_sign(1.0f / (u_1640_64.w - u_1640_64.z)));
            float occ_ramp = saturate(inv_range * (occ - u_1640_64.z));
            float wet_atten = mad(max_zero(mad(-u_1640_64.y, roughness, v_6340)), occ_ramp - 1.0f, 1.0f);
            total_amb *= wet_atten;
            total_spec *= wet_atten;
        }
    }

    float3 total_lit = total_amb + total_spec;
    float luma_630 = mad(0.0720999986f, v_630.z, mad(0.212500006f, v_630.x, 0.715399981f * v_630.y));

    if (!v_1074) {
        float alpha_f = (1.0f - g_cbv_480.w) * (0.00392156886f * float(g_mat_word >> 24u));
        if (0u != asuint(alpha_f)) {
            float obj_phase = asfloat(raw_load1(rv_A_e0, ((g_obj_word >> 16u) * 32u) + 20u));
            uint cb_idx = (14u + (14u & (g_mat_word >> 2u))) * 16u;
            float3 mat_c = asfloat(rv_A_1640.buf.Load3(rv_A_1640.base + cb_idx));
            float4 u_176 = asfloat(u_load4(rv_A_1640, 176u));
            float3 u_208 = asfloat(u_load3(rv_A_1640, 208u));

            float pulse_t = mad(u_208.x, lin_depth, u_208.y);
            float pulse_s = saturate((pulse_t * pulse_t) * mad(-2.0f, pulse_t, 3.0f));
            float arg_p = mad(u_176.x, u_300_1544, obj_phase + (world_pos.x - cam_pos.x));
            float cyc = mad(arg_p, 0.159154937f, -trunc(0.159154937f * arg_p));
            float cyc_r = (cyc == 0.0f) ? cyc : (cyc - round(cyc));
            float s_v = (abs(cyc_r) == 0.5f) ? 0.0f : sin(cyc_r * 6.28318548f);
            float s_abs = abs(s_v);
            float glow = (s_abs / max(0.00999999978f, mad(s_abs, 1.0f - u_208.z, u_208.z))) * pulse_s * u_176.w;
            float luma_scale = max(0.200000003f, luma_630) * glow;
            total_lit = mad(mat_c * alpha_f, luma_scale, total_lit);
        }
    }

    float3 out_lit = u_2a0.y * total_lit;
    float3 out_630 = u_2a0.y * mad(luma_630 - v_630, v_1136, v_630);
    float3 out_rgb = mad(out_630, gb_920.xyz, out_lit);
    float3 out_a_rgb = mad(u_1640_64.x, out_630, out_lit);
    float out_a = mad(0.0720999986f, out_a_rgb.z, mad(0.212500006f, out_a_rgb.x, 0.715399981f * out_a_rgb.y));

    uint r10 = (f32tof16(min(65504.0f, out_630.x)) << 17u) & 0xffc00000u;
    uint g10 = (f32tof16(min(65504.0f, out_630.y)) << 7u) & 4190208u;
    uint b10 = (f32tof16(min(65504.0f, out_630.z)) >> 3u) & 4092u;

    stage_output.target0 = float4(out_rgb, out_a);
    stage_output.target1 = (r10 | g10 | b10);
    return stage_output;
}
