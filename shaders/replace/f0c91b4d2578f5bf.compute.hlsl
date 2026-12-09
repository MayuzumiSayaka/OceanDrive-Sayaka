// f0c91b4d2578f5bf, compute: G-Buffer material decode, clearcoat/wetness/detail-normal resolve, and normal packing.
// [numthreads(64, 1, 1)], 8x8 Morton-ordered pixel tile per threadgroup.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].z = mode flag)
// - s0 space0: immediate sampler
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT = 606783u;

static const uint MAT_FLAG_LUT[32] = {
    0u, 1u, 4u, 2u, 64u, 16u, 128u, 8u,
    4096u, 512u, 16384u, 32768u, 98304u, 5u, 32769u, 98305u,
    3u, 4097u, 12u, 44u, 10u, 1058u, 1570u, 576u,
    32832u, 33280u, 135168u, 135184u, 262144u, 8224u, 0u, 0u
};

uint table_slot(uint table_base, uint off_div8)
{
    return table_lists.Load(table_base + off_div8);
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[(e >> 31u) != 0u ? HEAP_VIEW_SLOT : e];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(e << 2u);
}

float safe_pow2(float x, float e)
{
    return (e == 0.0f) ? 1.0f : exp2(e * log2(x));
}

float3 normalize_safe(float3 v)
{
    float len2 = dot(v, v);
    return (len2 > 0.0f) ? (v * rsqrt(len2)) : float3(0.0f, 0.0f, 0.0f);
}

float3 oct_decode(float2 p)
{
    float nz = 1.0f - abs(p.x) - abs(p.y);
    float t = saturate(-nz);
    float nx = p.x + ((p.x >= 0.0f) ? -t : t);
    float ny = p.y + ((p.y >= 0.0f) ? -t : t);
    return normalize(float3(nx, ny, nz));
}

float3 oct_decode_rgb24(float3 rgb)
{
    uint3 b = uint3(rgb * 255.0f);
    uint packed = (b.z << 16u) | (b.y << 8u) | b.x;
    float2 oct = mad(asfloat(0x3A000801u), float2(packed & 4095u, (packed >> 12u) & 4095u), -1.0f);
    return oct_decode(oct);
}

float3 hemi_oct_decode(float2 uv)
{
    float2 p = mad(uv, 2.0f, -1.0f);
    float2 xy = float2(p.x + p.y, p.x - p.y) * 0.5f;
    float z = 1.0f - abs(xy.x) - abs(xy.y);
    return normalize(float3(xy, z));
}

uint2 oct_encode_12(float3 n)
{
    float l1 = abs(n.x) + abs(n.y) + abs(n.z);
    if (l1 == 0.0f)
        return uint2(2047u, 2047u);
    float inv_l1 = 1.0f / l1;
    float2 p = n.xy * inv_l1;
    float fold = saturate(-n.z * inv_l1);
    float2 oct = p + float2((p.x >= 0.0f) ? fold : -fold, (p.y >= 0.0f) ? fold : -fold);
    return uint2(mad(2047.5f, oct.x, 2047.5f), mad(2047.5f, oct.y, 2047.5f));
}

float4 pack_oct12_unorm4(float3 n, float w)
{
    uint2 oct = oct_encode_12(n);
    uint p = (oct.y << 12u) | oct.x;
    return float4(
        float(p & 255u)         * asfloat(0x3B808081u),
        float((p >> 8u) & 255u) * asfloat(0x3B808081u),
        float((p >> 16u) & 255u)* asfloat(0x3B808081u),
        w);
}

void duff_basis(float3 n, out float3 e1, out float3 e2)
{
    float s = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float inv_sz = 1.0f / (s + n.z);
    float snx = s * n.x;
    float ny_inv = n.y * inv_sz;
    float w = ny_inv * n.x;
    e1 = float3(mad(snx, n.x * inv_sz, -1.0f), s * w, snx);
    e2 = float3(w, mad(ny_inv, n.y, -s), n.y);
}

float3 decode_tangent_b0(float3 e1, float3 e2, float ang, bool b0)
{
    float s_ang = ang * asfloat(0x3F3504F3u);
    float c_ang = sqrt(1.0f - s_ang * s_ang);
    return (b0 ? c_ang : s_ang) * e1 + (b0 ? s_ang : c_ang) * e2;
}

float3 decode_tangent_q(float3 e1, float3 e2, float ang, uint q)
{
    bool  b0  = (q & 1u) != 0u;
    float sb1 = ((q & 2u) != 0u) ? -1.0f : 1.0f;
    float sb2 = ((q & 4u) != 0u) ? -1.0f : 1.0f;
    float s_ang = ang * asfloat(0x3F3504F3u);
    float c_ang = sqrt(1.0f - s_ang * s_ang);
    return (sb2 * (b0 ? c_ang : s_ang)) * e1 + (sb1 * (b0 ? s_ang : c_ang)) * e2;
}

void decode_spec_f0_q2(float v, out float spec_mod, out float f0_val)
{
    uint q2 = uint(mad(v, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
    float rm = mad(asfloat(0xBF008081u), float(q2), v);
    spec_mod = saturate(rm * asfloat(0x40008102u));
    f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
}

void decode_spec_ao_44(float v, out float spec_mod, out float ao_alt)
{
    uint gb = uint(v * 255.0f);
    spec_mod = float(gb & 15u) * asfloat(0x3D888889u);
    ao_alt   = float((gb >> 4u) & 15u) * asfloat(0x3D888889u);
}

float srgb5_to_linear(uint c5)
{
    float fc = float(c5);
    float norm = fc * asfloat(0x3D042108u);
    return (norm > asfloat(0x3D25AEE6u))
        ? exp2(2.4f * log2(mad(fc, asfloat(0x3CFA7B49u), asfloat(0x3D55891Au))))
        : (fc * asfloat(0x3B23A095u));
}

float3 porosity_darken_curve(float3 alb)
{
    float3 sa = sqrt(alb);
    float3 s = saturate(mad(asfloat(0x40151EB8u), sa, asfloat(0xBEA8F5C4u)) /
                        mad(asfloat(0xBEA8F5C4u), sa, asfloat(0x40151EB8u)));
    return s * s;
}

float dither_hash_ign(float2 fpx, uint seed_idx)
{
    float d = float(seed_idx);
    float hx = mad(asfloat(0x40B2D2D8u), d, fpx.x);
    float hy = mad(asfloat(0x40B2D2D8u), d, fpx.y);
    float h = frac(mad(asfloat(0x3D897143u), hx, asfloat(0x3BBF4590u) * hy));
    if (h >= 1.0f) h = asfloat(0x3F7FFFFFu);
    float n = frac(h * asfloat(0x4253EE82u));
    if (n >= 1.0f) n = asfloat(0x3F7FFFFFu);
    return n;
}

bool test_dither_plane_exact(
    ByteAddressBuffer cb_t0_768, uint cb_t0_768_base,
    ByteAddressBuffer cb_t0_5504, uint cb_t0_5504_base,
    bool check_352,
    bool bit3_flag,
    float2 fpx,
    float3 view_dir,
    float3 n_w,
    float4 c5504_304,
    float coat_s,
    float rough_out)
{
    if (check_352 && asfloat(cb_t0_768.Load(cb_t0_768_base + 352u)) == 1.0f)
        return true;

    float4 c256 = asfloat(cb_t0_5504.Load4(cb_t0_5504_base + 256u));
    uint c5504_384_x = cb_t0_5504.Load(cb_t0_5504_base + 384u);
    uint seed = (c5504_384_x & 7u) + 4u;

    float2 nx_xy = bit3_flag ? c5504_304.xy : c5504_304.zw;
    float v_dot_n = dot(view_dir, n_w) + rough_out;
    float s1 = saturate(mad(v_dot_n, nx_xy.x, nx_xy.y));
    float2 ab = bit3_flag ? c256.xy : c256.zw;
    float s2 = saturate(mad(ab.x, rough_out, ab.y));
    float prod = s1 * coat_s;
    float noise = dither_hash_ign(fpx, seed);
    return max(s2, prod) > noise;
}

bool test_clip_planes_block(
    ByteAddressBuffer cb_t1_0, uint cb_t1_0_base,
    ByteAddressBuffer cb_t0_768, uint cb_t0_768_base,
    ByteAddressBuffer cb_t0_5504, uint cb_t0_5504_base,
    uint st3,
    bool bit3_flag,
    float depth_val,
    float2 fpx_2x,
    float2 fpx_half,
    float3 view_dir,
    float3 n_w,
    float4 c5504_304,
    float coat_s,
    float rough_out)
{
    if (st3 != 6u)
    {
        return test_dither_plane_exact(
            cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
            false, bit3_flag, fpx_half, view_dir, n_w, c5504_304, coat_s, rough_out);
    }

    float4 c1_16 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 16u));
    float4 c1_32 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 32u));
    float3 c1_48 = asfloat(cb_t1_0.Load3(cb_t1_0_base + 48u));
    float2 c1_76 = asfloat(cb_t1_0.Load2(cb_t1_0_base + 76u));

    float ndc_y = mad(-fpx_2x.y, c1_76.y, 1.0f);
    float ndc_x = mad(fpx_2x.x, c1_76.x, -1.0f);
    float3 ray_p = float3(
        mad(c1_16.x, ndc_x, mad(c1_16.y, ndc_y, c1_16.z)),
        mad(c1_16.w, ndc_x, mad(c1_32.x, ndc_y, c1_32.y)),
        mad(c1_32.z, ndc_x, mad(c1_32.w, ndc_y, c1_48.x)));

    float lin_z = (c1_48.z * c1_48.y) / mad(c1_48.z - c1_48.y, depth_val, c1_48.y);
    float3 wpos = ray_p * lin_z;

    float4 p524 = asfloat(cb_t0_768.Load4(cb_t0_768_base + 524u));
    float  p540 = asfloat(cb_t0_768.Load(cb_t0_768_base + 540u));
    float  d_abs = abs(mad(p524.x, wpos.x, mad(p524.y, wpos.y, mad(p524.z, wpos.z, p540))));
    bool   within_slab = (d_abs <= asfloat(0x3DCCCCCDu));

    float4 pl756 = asfloat(cb_t0_768.Load4(cb_t0_768_base + 756u));
    bool hit = (dot(pl756.xyz, wpos) + pl756.w) > 0.0f;
    if (hit)
    {
        float4 pl772 = asfloat(cb_t0_768.Load4(cb_t0_768_base + 772u));
        hit = (dot(pl772.xyz, wpos) + pl772.w) > 0.0f;
    }
    if (hit)
    {
        float4 pl788 = asfloat(cb_t0_768.Load4(cb_t0_768_base + 788u));
        hit = (dot(pl788.xyz, wpos) + pl788.w) > 0.0f;
    }
    if (hit)
    {
        float4 pl804 = asfloat(cb_t0_768.Load4(cb_t0_768_base + 804u));
        hit = (dot(pl804.xyz, wpos) + pl804.w) > 0.0f;
    }

    return test_dither_plane_exact(
        cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
        (hit && within_slab), bit3_flag, fpx_half, view_dir, n_w, c5504_304, coat_s, rough_out);
}

[numthreads(64, 1, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    // De-interleave 8x8 Morton tile index tid.x (0..63) -> (local_x, local_y)
    uint local_x = (tid.x & 1u) | ((tid.x >> 1u) & 2u) | ((tid.x >> 2u) & 4u);
    uint local_y = ((tid.x >> 1u) & 1u) | ((tid.x >> 2u) & 2u) | ((tid.x >> 3u) & 4u);
    uint2 px = uint2((group.x << 3u) + local_x, (group.y << 3u) + local_y);

    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;
    uint mode_flag = ud[1].z;

    // -------------------------------------------------------------------------
    // Check active pixel mask & early-out
    // -------------------------------------------------------------------------
    uint e_t0_5664 = table_slot(t0_base, 5664u >> 3u);
    uint tile_mask_en = cbv_view(e_t0_5664).Load(cbv_base(e_t0_5664) + 2520u);

    Texture2D<float4> tex_depth = ResourceDescriptorHeap[table_slot(t0_base, 3520u >> 3u)];
    float depth_f = tex_depth.Load(int3(px, 0)).x;

    bool tile_masked = false;
    if (tile_mask_en != 0u)
    {
        Texture2D<float4> tex_tile_mask = ResourceDescriptorHeap[table_slot(t0_base, 1664u >> 3u)];
        tile_masked = (asuint(tex_tile_mask.Load(int3(px >> 4u, 0)).x) != 0u);
    }

    bool active = (!tile_masked) && (depth_f != 0.0f);

    uint e_t1_0 = table_slot(t1_base, 0u);
    ByteAddressBuffer cb_t1_0 = cbv_view(e_t1_0);
    uint cb_t1_0_base = cbv_shifted_base(e_t1_0);

    if (!active)
    {
        float2 screen_dim = asfloat(cb_t1_0.Load2(cb_t1_0_base + 68u));
        uint2 clamped_px = uint2(
            min(float(px.x), screen_dim.x - 1.0f),
            min(float(px.y), screen_dim.y - 1.0f));
        RWTexture2D<float4> uav_t1_64  = ResourceDescriptorHeap[table_slot(t1_base, 64u >> 3u)];
        RWTexture2D<float4> uav_t1_128 = ResourceDescriptorHeap[table_slot(t1_base, 128u >> 3u)];
        RWTexture2D<float4> uav_t1_192 = ResourceDescriptorHeap[table_slot(t1_base, 192u >> 3u)];
        RWTexture2D<float4> uav_t1_224 = ResourceDescriptorHeap[table_slot(t1_base, 224u >> 3u)];
        uav_t1_64[px] = float4(1.0f, 1.0f, 1.0f, 1.0f);
        uav_t1_224[clamped_px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        uav_t1_128[clamped_px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        uav_t1_192[px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    if (!WaveActiveAnyTrue(active))
        return;

    // -------------------------------------------------------------------------
    // Quad reduction -> uav_t1_32[px >> 1] (active lanes load only 2336/1728 first)
    // -------------------------------------------------------------------------
    uint packed_q = 0u;
    uint q_loc = ((px.x & 1u) << 1u) | ((px.y & 1u) << 2u);
    float4 gbuf_2336 = 0.0f;
    uint   gbuf_1728_y = 0u;
    uint   mat_id = 0u;
    uint   mat_flags = 0u;

    if (active)
    {
        int3 pxi = int3(px, 0);
        Texture2D<float4> tex_2336 = ResourceDescriptorHeap[table_slot(t0_base, 2336u >> 3u)];
        Texture2D<float4> tex_1728 = ResourceDescriptorHeap[table_slot(t0_base, 1728u >> 3u)];
        gbuf_2336 = tex_2336.Load(pxi);
        gbuf_1728_y = asuint(tex_1728.Load(pxi).y);

        mat_id = uint(gbuf_2336.w * 255.0f) & 31u;
        mat_flags = MAT_FLAG_LUT[mat_id];

        uint act_flag = ((gbuf_1728_y & 3u) == 1u) ? 1u : 0u;
        uint bit_val  = 1u ^ (((mat_flags >> 10u) & 1u) | ((mat_flags >> 6u) & 2u));
        packed_q = (bit_val << q_loc) | (act_flag << 8u);
    }

    uint lane = WaveGetLaneIndex();
    uint q_val = packed_q | WaveReadLaneAt(packed_q, lane ^ 1u);
    q_val |= WaveReadLaneAt(q_val, lane ^ 2u);
    if ((q_val & 256u) != 0u && q_loc == 0u)
    {
        RWTexture2D<float4> uav_t1_32 = ResourceDescriptorHeap[table_slot(t1_base, 32u >> 3u)];
        uav_t1_32[px >> 1u] = asfloat(q_val & 255u).xxxx;
    }

    if (!active)
        return;

    // -------------------------------------------------------------------------
    // Per-pixel G-buffer decode & material dispatch (active lanes only)
    // -------------------------------------------------------------------------
    uint e_t0_704 = table_slot(t0_base, 704u >> 3u);
    ByteAddressBuffer cb_t0_704 = cbv_view(e_t0_704);
    uint cb_t0_704_base = cbv_shifted_base(e_t0_704);

    uint e_t0_768 = table_slot(t0_base, 768u >> 3u);
    ByteAddressBuffer cb_t0_768 = cbv_view(e_t0_768);
    uint cb_t0_768_base = cbv_shifted_base(e_t0_768);

    uint e_t0_5504 = table_slot(t0_base, 5504u >> 3u);
    ByteAddressBuffer cb_t0_5504 = cbv_view(e_t0_5504);
    uint cb_t0_5504_base = cbv_base(e_t0_5504);

    uint e_t0_5568 = table_slot(t0_base, 5568u >> 3u);
    ByteAddressBuffer cb_t0_5568 = cbv_view(e_t0_5568);
    uint cb_t0_5568_base = cbv_base(e_t0_5568);

    int3 pxi = int3(px, 0);
    float2 fpx_half = float2(px) + 0.5f;
    float2 fpx_2x   = fpx_half * 2.0f;

    Texture2D<float4> tex_3488 = ResourceDescriptorHeap[table_slot(t0_base, 3488u >> 3u)];
    Texture2D<float4> tex_1952 = ResourceDescriptorHeap[table_slot(t0_base, 1952u >> 3u)];
    float4 gbuf_3488 = tex_3488.Load(pxi);

    uint gbuf_cfg_word = cb_t0_704.Load(cb_t0_704_base + 504u);
    float rcp_cfg = 1.0f / mad(asfloat(0x3F010101u), 1.0f, -f16tof32(gbuf_cfg_word >> 16u));
    float one_minus_3488w = 1.0f - gbuf_3488.w;
    float wetness_init = (one_minus_3488w == 0.0f) ? 0.0f : saturate(rcp_cfg * one_minus_3488w);

    uint2 tex1952_dim = cb_t0_768.Load2(cb_t0_768_base + 900u);
    uint2 px_1952 = uint2(min(tex1952_dim.x - 1u, px.x), min(tex1952_dim.y - 1u, px.y >> 4u));
    uint y_bit16 = 1u << (px.y & 15u);
    bool bitmask_1952_hit = (asuint(tex_1952.Load(int3(px_1952, 0)).x) & y_bit16) != 0u;

    uint e_t0_5696 = table_slot(t0_base, 5696u >> 3u);
    uint dbg_flags = cbv_view(e_t0_5696).Load(cbv_base(e_t0_5696) + 60u);
    uint dbg_out_id = mat_id;
    if ((dbg_flags & 2u) != 0u)
    {
        if (bitmask_1952_hit)
            dbg_out_id = mat_id + 60u;
        else if (wetness_init > 0.0f || ((mat_flags >> 10u) & 1u) != 0u)
            dbg_out_id = mat_id + 30u;
        else
        {
            float2 c768_1608 = asfloat(cb_t0_768.Load2(cb_t0_768_base + 1608u));
            if (c768_1608.x < asfloat(0x3F7FBE77u) || c768_1608.y > asfloat(0x3A83126Fu))
                dbg_out_id = mat_id + 90u;
        }
    }
    RWTexture2D<float4> uav_t1_64 = ResourceDescriptorHeap[table_slot(t1_base, 64u >> 3u)];
    uav_t1_64[px] = (float(dbg_out_id & 255u) * asfloat(0x37800080u)).xxxx;

    float4 c1_16 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 16u));
    float4 c1_32 = asfloat(cb_t1_0.Load4(cb_t1_0_base + 32u));
    float  c1_48 = asfloat(cb_t1_0.Load(cb_t1_0_base + 48u));
    float2 c1_76 = asfloat(cb_t1_0.Load2(cb_t1_0_base + 76u));

    float ndc_y = mad(-fpx_2x.y, c1_76.y, 1.0f);
    float ndc_x = mad(fpx_2x.x, c1_76.x, -1.0f);
    float3 ray = float3(
        mad(c1_16.x, ndc_x, mad(ndc_y, c1_16.y, c1_16.z)),
        mad(c1_16.w, ndc_x, mad(ndc_y, c1_32.x, c1_32.y)),
        mad(c1_32.z, ndc_x, mad(ndc_y, c1_32.w, c1_48)));
    float3 view_dir = -normalize_safe(ray);

    Texture2D<float4> tex_4672 = ResourceDescriptorHeap[table_slot(t0_base, 4672u >> 3u)];
    Texture2D<float4> tex_3008 = ResourceDescriptorHeap[table_slot(t0_base, 3008u >> 3u)];
    Texture2D<float4> tex_4000 = ResourceDescriptorHeap[table_slot(t0_base, 4000u >> 3u)];
    Texture2D<float4> tex_5056 = ResourceDescriptorHeap[table_slot(t0_base, 5056u >> 3u)];

    float4 gbuf_4672 = tex_4672.Load(pxi);
    float4 gbuf_3008 = tex_3008.Load(pxi);
    float4 gbuf_4000 = tex_4000.Load(pxi);
    float4 gbuf_5056 = tex_5056.Load(pxi);

    float3 n_4672 = oct_decode_rgb24(gbuf_4672.yzw);
    float3 c3008_sq = gbuf_3008.xyz * gbuf_3008.xyz;
    float3 c3008_mapped = c3008_sq * (2.0f - c3008_sq);
    float3 n_3488 = oct_decode_rgb24(gbuf_3488.xyz);

    float3 albedo      = c3008_mapped;
    float3 tangent     = float3(0.0f, 0.0f, 1.0f);
    float3 n_main      = n_4672;
    float3 n_layer1    = n_4672;
    float3 n_layer2    = n_3488;
    float3 n_bent      = n_4672;
    float3 n_coat_128  = float3(0.0f, 0.0f, 1.0f);
    uint   m_flags     = mat_flags;
    float  rough_base  = one_minus_3488w;
    float  coat_weight = 1.0f - gbuf_4000.y;
    float  ao_main     = 1.0f - gbuf_4672.x;
    float  ao_alt      = gbuf_5056.y;
    float  rough_mod   = 0.0f;
    float  spec_mod    = 0.0f;
    float  metal_sheen = 0.0f;
    float  f0_val      = 0.04f;
    float3 tint_rgb    = 0.0f;
    float  rough_4046  = 0.0f;
    bool   flag_4329   = false;
    bool   flag_3956   = false;

    if ((mat_flags & 128u) != 0u)
    {
        float3 e1, e2;
        duff_basis(n_4672, e1, e2);

        uint q = uint(gbuf_5056.y * 255.0f);
        tangent = decode_tangent_q(e1, e2, gbuf_5056.x, q >> 4u);

        n_coat_128 = oct_decode(mad(gbuf_5056.zw, 2.0f, -1.0f));
        rough_4046 = saturate(c3008_mapped.x * asfloat(0x41AC3006u));
        float col128 = bitmask_1952_hit ? asfloat(0x3BBF35BAu) : asfloat(0x3D3E4DD8u);
        albedo = col128.xxx;
        ao_alt = 0.0f;
    }
    else if ((mat_flags & 9216u) == 0u)
    {
        if ((mat_flags & 5u) == 5u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q = uint(mad(gbuf_5056.x, asfloat(0x407EFFFFu), asfloat(0x3B808081u)));
            flag_3956 = ((q >> 1u) & 1u) != 0u;
            float rem = mad(asfloat(0xBE808081u), float(q), gbuf_5056.x);
            float ang = saturate(rem * asfloat(0x40818618u));
            tangent = decode_tangent_b0(e1, e2, ang, (q & 1u) != 0u);

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;

            decode_spec_f0_q2(gbuf_3008.w, spec_mod, f0_val);
            rough_mod = 0.8f;
        }
        else if ((mat_flags & 32769u) == 32769u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            if ((mat_flags & 65536u) != 0u)
            {
                decode_spec_ao_44(gbuf_3008.w, spec_mod, ao_alt);
                float3 m = hemi_oct_decode(gbuf_5056.zw);
                n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;
                tangent = float3(0.0f, 0.0f, 0.0f);
                uint q2 = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
                f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
            }
            else
            {
                uint q = uint(gbuf_5056.y * 255.0f);
                tangent = decode_tangent_q(e1, e2, gbuf_5056.z, q);
                decode_spec_f0_q2(gbuf_3008.w, spec_mod, f0_val);
            }
        }
        else if ((mat_flags & 3u) == 3u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;

            uint q2 = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
            decode_spec_ao_44(gbuf_3008.w, spec_mod, ao_alt);
        }
        else if ((mat_flags & 4097u) == 4097u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;
            decode_spec_f0_q2(gbuf_3008.w, spec_mod, f0_val);
        }
        else if ((mat_flags & 12u) == 12u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            float rm = mad(asfloat(0xBF008081u), float(q), gbuf_5056.y);
            float t_ang = saturate(rm * asfloat(0x40008102u));
            rough_mod = mad(t_ang, 2.0f, -1.0f);
            tangent = decode_tangent_b0(e1, e2, gbuf_5056.x, (q & 1u) != 0u);

            uint rgb15 = (uint(gbuf_5056.w * 255.0f) << 8u) + uint(gbuf_5056.z * 255.0f);
            flag_4329 = (rgb15 > 32767u);
            tint_rgb = float3(
                srgb5_to_linear(rgb15 & 31u),
                srgb5_to_linear((rgb15 >> 5u) & 31u),
                srgb5_to_linear((rgb15 >> 10u) & 31u));

            if ((mat_flags & 32u) == 0u)
            {
                metal_sheen = asfloat(cb_t0_704.Load(cb_t0_704_base + 316u));
            }
            else
            {
                albedo.yz = c3008_mapped.xx;
                metal_sheen = gbuf_3008.y;
            }
            if (gbuf_3008.w > 0.0f) m_flags |= 16u;
            ao_alt = 0.0f;
        }
        else if ((mat_flags & 10u) == 10u)
        {
            tint_rgb = sqrt(gbuf_2336.xyz) * gbuf_5056.w;
            if (gbuf_3008.w > 0.0f) m_flags |= 16u;
            ao_alt = 0.0f;
        }
        else if ((mat_flags & 32832u) == 32832u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q = uint(mad(gbuf_3008.w, asfloat(0x40FEFFFFu), asfloat(0x3B808081u)));
            float rem = mad(asfloat(0xBE008081u), float(q), gbuf_3008.w);
            float ang = saturate(rem * asfloat(0x41039CE7u));
            tangent = decode_tangent_q(e1, e2, ang, q);
            ao_alt = 0.0f;
        }
        else
        {
            if ((mat_flags & 21008u) == 0u) // !(4096 | 16912)
            {
                if ((mat_flags & 1u) == 0u)
                {
                    if (gbuf_3008.w > 0.0f && mat_flags != 0u)
                        m_flags |= 16u;
                }
                else
                {
                    n_layer1 = oct_decode_rgb24(gbuf_5056.yzw);
                    decode_spec_f0_q2(gbuf_3008.w, spec_mod, f0_val);
                }
            }

            if ((m_flags & 4u) != 0u)
            {
                float3 e1, e2;
                duff_basis(n_4672, e1, e2);

                uint q = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
                float rm = mad(asfloat(0xBF008081u), float(q), gbuf_5056.y);
                rough_mod = mad(saturate(rm * asfloat(0x40008102u)), 2.0f, -1.0f);
                tangent = decode_tangent_b0(e1, e2, gbuf_5056.x, (q & 1u) != 0u);
            }

            if ((m_flags & 33280u) == 32768u)
            {
                if ((m_flags & 65536u) != 0u)
                {
                    tangent = float3(0.0f, 0.0f, 0.0f);
                }
                else
                {
                    float3 e1, e2;
                    duff_basis(n_4672, e1, e2);
                    uint q = uint(gbuf_5056.y * 255.0f);
                    tangent = decode_tangent_q(e1, e2, gbuf_5056.z, q);
                }
                if ((m_flags & 8u) != 0u)
                    tint_rgb = gbuf_5056.xyz;
            }
        }
    }
    else if ((mat_flags & 8192u) == 0u)
    {
        // (mat_flags & 1024u) != 0u
        float3 n_det_cur = n_4672;
        uint b5056_y = uint(gbuf_5056.y * 255.0f);
        uint b5056_x = uint(gbuf_5056.x * 255.0f);
        uint b4000_x = uint(gbuf_4000.x * 255.0f);
        uint entry_idx = ((b5056_y << 8u) & 1792u) | b5056_x;

        uint flag_3229 = (b4000_x >> 6u) & 1u;
        ao_alt = ((b5056_y & 8u) == 0u) ? gbuf_5056.w : 0.0f;
        albedo.yz = c3008_mapped.xx;

        if (entry_idx == 2047u)
        {
            tangent     = float3(0.0f, 0.0f, 0.0f);
            n_layer2    = float3(0.0f, 0.0f, 1.0f);
            coat_weight = 1.0f - gbuf_3008.w;
            rough_base  = 0.0f;
            ao_main     = 0.0f;
            ao_alt      = 0.0f;
        }
        else
        {
            uint e_t0_992 = table_slot(t0_base, 992u >> 3u);
            ByteAddressBuffer buf_992 = cbv_view(e_t0_992);
            uint buf_992_base = cbv_shifted_base(e_t0_992);
            uint e_off = entry_idx * 32u;

            float3 vec_a = asfloat(buf_992.Load3(buf_992_base + e_off));
            float3 vec_b = asfloat(buf_992.Load3(buf_992_base + e_off + 12u));
            float3 t_992 = normalize_safe(vec_a - dot(vec_a, vec_b) * vec_b);
            float3 b_992 = normalize_safe(cross(vec_a, vec_b));

            float4 c5568_48 = asfloat(cb_t0_5568.Load4(cb_t0_5568_base + 48u));
            if (gbuf_5056.z < 1.0f)
            {
                Texture2D<float4> tex_1472 = ResourceDescriptorHeap[table_slot(t0_base, 1472u >> 3u)];
                float2 det_uv = gbuf_3008.yz * c5568_48.w;
                float2 det_n  = mad(tex_1472.SampleLevel(s0, det_uv, 0.0f).xy, 2.0f, -1.0f) * c5568_48.z;
                float3 d_dir  = det_n.x * t_992 + det_n.y * b_992;
                n_det_cur = normalize_safe(mad(d_dir, 1.0f - gbuf_5056.z, n_4672));
            }

            n_layer2    = normalize_safe(lerp(n_det_cur, n_3488, one_minus_3488w));
            rough_base  = lerp(c5568_48.x, c5568_48.y, one_minus_3488w);
            coat_weight = 1.0f - gbuf_3008.w;
            n_bent      = n_det_cur;
            n_layer1    = n_det_cur;
            tangent     = b_992;

            float wet_sel = ((b5056_y & 8u) == 0u) ? gbuf_5056.z : 0.0f;
            if (wet_sel > asfloat(0x3CA0A0A1u))
            {
                float2 uv_w = mad(gbuf_3008.yz, 2.0f, -1.0f);
                float3 q_norm = normalize_safe(uv_w.x * t_992 + uv_w.y * b_992);

                float2 c64_xy  = asfloat(cb_t0_5568.Load2(cb_t0_5568_base + 64u));
                float3 c80_xyz = asfloat(cb_t0_5568.Load3(cb_t0_5568_base + 80u));

                float q_pow = safe_pow2(saturate(c80_xyz.x * length(uv_w)), c80_xyz.z);
                float3 n_w  = normalize_safe(lerp(vec_b, -q_norm, c80_xyz.y * (1.0f - q_pow)));
                float3 n_w2 = normalize_safe(lerp(n_4672, n_w, wet_sel));
                float3 t_w  = normalize_safe(-(dot(n_w, q_norm) * n_w + q_norm));

                n_det_cur  = n_w2;
                n_bent     = n_w2;
                n_layer1   = n_4672;
                tangent    = t_w;
                m_flags   |= 2053u;
                ao_main    = c64_xy.x;
                rough_mod  = c64_xy.y;
            }
            ao_alt = one_minus_3488w;
        }

        if (flag_3229 != 0u)
        {
            n_bent    = normalize_safe(lerp(n_4672, n_layer2, ao_alt));
            n_det_cur = normalize_safe(lerp(n_det_cur, n_layer2, ao_alt));
        }
        n_main = n_det_cur;

        if ((m_flags & 2048u) != 0u)
        {
            float c64_z = asfloat(cb_t0_5568.Load(cb_t0_5568_base + 72u));
            float luma = mad(asfloat(0x3D93A92Au), gbuf_2336.z,
                         mad(asfloat(0x3E59999Au), gbuf_2336.x, asfloat(0x3F372474u) * gbuf_2336.y));
            float w_tint = saturate(asfloat(0x43A6AAABu) * (luma - asfloat(0x3B03126Fu)));
            albedo = lerp(c3008_mapped.xxx, gbuf_2336.xyz, c64_z * ao_alt) * w_tint;
        }
    }
    else
    {
        // (mat_flags & 8192u) != 0u
        n_main = n_4672;
        ao_alt = 0.0f;
    }

    uint m_flags_adj = (((m_flags & 1024u) != 0u) && (coat_weight < 1.0f)) ? (m_flags & 522239u) : m_flags;

    // -------------------------------------------------------------------------
    // Material roughness, clearcoat, F0, metallic & albedo adjustments
    // -------------------------------------------------------------------------
    float c5504_416_x = asfloat(cb_t0_5504.Load(cb_t0_5504_base + 416u));
    float ao_1 = saturate(c5504_416_x + ao_main);
    float ao_2 = saturate(c5504_416_x + ao_alt);

    bool bit7_zero = (m_flags_adj & 128u) == 0u;
    uint st3       = gbuf_1728_y & 7u;
    bool st3_is_5  = (st3 == 5u);
    float3 n_bent_sel = (st3_is_5 || bit7_zero) ? n_bent : n_coat_128;

    float rough_final = (rough_base == 0.0f) ? 0.0f : saturate(rcp_cfg * rough_base);
    float aniso_raw = (flag_3956 ? -1.0f : 1.0f) * rough_mod;
    float aniso = clamp(aniso_raw, asfloat(0xBF733333u), asfloat(0x3F733333u)) * coat_weight;

    bool bit10_adj = ((m_flags_adj >> 10u) & 1u) != 0u;
    bool bit3_adj  = ((m_flags_adj >> 3u) & 1u) != 0u;
    bool bit0_adj  = (m_flags_adj & 1u) != 0u;
    bool bit2_adj  = ((m_flags_adj >> 2u) & 1u) != 0u;
    bool no_water  = !bitmask_1952_hit;

    float r_coat_mask = bit10_adj ? (rough_final * coat_weight) : rough_final;
    float3 tint_scaled = bit3_adj ? (tint_rgb * coat_weight) : float3(1.0f, 1.0f, 1.0f);
    if (no_water && bit3_adj)
        tint_scaled *= (1.0f - r_coat_mask);

    float  spec_scaled = spec_mod * coat_weight;
    float  f0_out      = bit0_adj ? f0_val : asfloat(0x3D23D70Au);
    float3 alb_out     = bit7_zero ? albedo : (albedo * max(0.5f, rough_4046));
    float3 n_bent2_out = bit7_zero ? float3(0.0f, 0.0f, 0.0f) : n_coat_128;

    float metal_out = 0.0f;
    float spec_f    = 0.0f;
    if ((m_flags_adj & 16384u) == 0u)
    {
        float ao_mapped = ao_1;
        if ((m_flags_adj & 9352u) == 0u) // !(8 | 9344)
        {
            float3 p1588 = asfloat(cb_t0_768.Load3(cb_t0_768_base + 1588u));
            ao_mapped = lerp(saturate(p1588.x + ao_1), p1588.y, p1588.z);
        }

        if (!bit3_adj)
        {
            spec_f = ao_mapped;
        }
        else
        {
            float metal_s, metal_w;
            if (((m_flags_adj >> 1u) & 1u) != 0u)
            {
                metal_s = ao_mapped;
                metal_w = asfloat(cb_t0_704.Load(cb_t0_704_base + 312u));
            }
            else
            {
                metal_s = metal_sheen;
                metal_w = ao_mapped;
            }
            if (no_water)
            {
                uint  w448 = cb_t0_704.Load(cb_t0_704_base + 448u);
                float lo   = f16tof32(w448);
                float hi   = f16tof32(w448 >> 16u);
                float sc   = asfloat(cb_t0_704.Load(cb_t0_704_base + 428u));
                float d_hl = 1.0f / (hi - lo);
                float num_hl = r_coat_mask - lo;
                float t_hl = (num_hl == 0.0f) ? 0.0f : saturate(d_hl * num_hl);
                metal_s = 1.0f - min(asfloat(0x3F666666u), mad(sc, t_hl, 1.0f - metal_s));
            }
            metal_out = metal_w;
            spec_f    = lerp(metal_w, metal_s, coat_weight);
        }
    }

    float spec_final = bit0_adj ? lerp(spec_f, max(spec_f, ao_2), spec_scaled) : spec_f;
    float ao_2_out   = bit0_adj ? ao_2 : 0.0f;

    float val_4310 = 0.0f;
    if ((!bit10_adj) && (r_coat_mask > 0.0f))
    {
        if (!bit7_zero)
        {
            val_4310 = mad(asfloat(0xBECCCCCCu), r_coat_mask, 1.0f);
        }
        else if ((m_flags_adj & 8192u) != 0u)
        {
            float2 c28_32 = asfloat(cb_t0_5568.Load2(cb_t0_5568_base + 28u));
            float t_wet = saturate(c28_32.y * r_coat_mask);
            val_4310 = lerp(spec_final, c28_32.x, t_wet * t_wet);
        }
        else
        {
            val_4310 = spec_final * (1.0f - r_coat_mask * r_coat_mask);
        }
    }

    // -------------------------------------------------------------------------
    // Dithered classification & state_4405 (computed once)
    // -------------------------------------------------------------------------
    uint  dither_seed = cb_t0_768.Load(cb_t0_768_base + 1520u);
    float noise_4352  = dither_hash_ign(fpx_half, (dither_seed + 18u) & 63u);

    bool rcoat_pos = (r_coat_mask > 0.0f);
    bool st3_is_2  = (st3 == 2u);

    bool has_state_cmp = false;
    int  state_4405    = 0;
    if (rcoat_pos && ((noise_4352 < saturate(5.0f * r_coat_mask)) || bit10_adj))
    {
        has_state_cmp = true;
        state_4405    = st3_is_2 ? 0 : 3;
    }

    float spec_scaled_pos = bit0_adj ? spec_scaled : 0.0f;
    if (((m_flags_adj & 1025u) == 1u) && (spec_scaled_pos > 0.0f) && (noise_4352 < saturate(spec_scaled_pos * 2.0f)))
    {
        if (st3_is_2 && rcoat_pos)
            state_4405 = 3;
        else if (!has_state_cmp)
            state_4405 = 2;
        has_state_cmp = true;
    }

    if (bit3_adj && (!has_state_cmp) && any(tint_scaled > 0.0f))
        state_4405 = 1;

    uint base_192 = (uint(state_4405) << 4u) | ((has_state_cmp || (state_4405 != 0)) ? 8u : 0u);

    // -------------------------------------------------------------------------
    // Tint / Fresnel / Porosity albedo darkening
    // -------------------------------------------------------------------------
    if ((m_flags_adj & 12u) == 12u)
    {
        float3 c_tint = saturate(25.0f * tint_scaled * alb_out);
        if (flag_4329)
        {
            float luma = mad(asfloat(0x3D93A92Au), c_tint.b,
                         mad(asfloat(0x3E59999Au), c_tint.r, asfloat(0x3F372474u) * c_tint.g));
            float desat = asfloat(cb_t0_704.Load(cb_t0_704_base + 320u));
            c_tint = lerp(c_tint, luma.xxx, desat);
        }
        float w_alb = coat_weight;
        if ((m_flags_adj & 9248u) == 32u)
        {
            float m_val = max(tint_scaled.r, max(tint_scaled.g, tint_scaled.b));
            float s_val = saturate(m_val * asfloat(0x42055556u));
            float sm    = (s_val * s_val) * mad(-2.0f, s_val, 3.0f);
            w_alb *= sm;
        }
        alb_out = lerp(alb_out, c_tint, w_alb);
    }

    if (bit0_adj)
    {
        float sqrt_f0 = sqrt(f0_out);
        float inv_1m  = 1.0f / (1.0f - sqrt_f0);
        float a = mad(-(1.0f + sqrt_f0), inv_1m, 1.0f);
        float b = mad( (1.0f + sqrt_f0), inv_1m, 1.0f);
        float3 sa = sqrt(alb_out);
        float3 s_alb = saturate(mad(b, sa, a) / mad(a, sa, b));
        alb_out = lerp(alb_out, s_alb * s_alb, spec_scaled);
    }

    if ((!bit7_zero) && rcoat_pos)
    {
        float3 sq_alb = porosity_darken_curve(alb_out);
        float w_wet = bit0_adj ? (r_coat_mask * (1.0f - spec_scaled)) : r_coat_mask;
        alb_out = lerp(alb_out, sq_alb, w_wet);
    }

    if ((!bit7_zero) && (!no_water))
    {
        float3 sq_alb = porosity_darken_curve(alb_out);
        alb_out = bit0_adj ? lerp(alb_out, sq_alb, 1.0f - spec_scaled) : sq_alb;
    }

    // -------------------------------------------------------------------------
    // Final normal selection, clip-plane dither test, anisotropy & UAV stores
    // -------------------------------------------------------------------------
    bool state_is_0 = (state_4405 == 0);

    float3 n_w = n_main;
    float  spec_w = (((m_flags_adj >> 13u) & 1u) != 0u) ? 0.0f : spec_final;
    if (state_4405 == 1)
    {
        spec_w = metal_out;
    }
    else if (state_4405 == 2)
    {
        n_w = n_layer1;
        spec_w = ao_2_out;
    }
    else if (state_4405 == 3)
    {
        n_w = n_layer2;
        spec_w = val_4310;
    }

    float rough_out = saturate(c5504_416_x + spec_w);
    if (state_4405 == 3 && rough_final < 0.5f)
        rough_out = saturate(asfloat(0x3F68BA2Eu) * (asfloat(0x3DCCCCCDu) + rough_out));

    uint c5504_496_w = cb_t0_5504.Load(cb_t0_5504_base + 508u);
    bool reject_6369 = true;
    bool run_clip = false;
    if (c5504_496_w != 0u)
    {
        if (bit10_adj)
        {
            reject_6369 = false;
        }
        else if (bit7_zero && (state_4405 != 1))
        {
            uint c5504_688_z = cb_t0_5504.Load(cb_t0_5504_base + 696u);
            if (c5504_688_z == 0u)
            {
                run_clip = true;
            }
            else if (!((st3 == 3u) || ((st3 == 4u) && (((m_flags_adj >> 4u) & 1u) != 0u) && (rough_out > 0.0f))))
            {
                if (bitmask_1952_hit)
                {
                    Texture2D<float4> tex_4064 = ResourceDescriptorHeap[table_slot(t0_base, 4064u >> 3u)];
                    run_clip = (asuint(tex_4064.Load(int3(px_1952, 0)).x) & y_bit16) != 0u;
                }
                else
                {
                    run_clip = true;
                }
            }
        }
    }

    if (run_clip)
    {
        float4 c5504_736 = asfloat(cb_t0_5504.Load4(cb_t0_5504_base + 736u));
        float2 cs_ab = st3_is_2 ? c5504_736.zw : c5504_736.xy;
        float  coat_s = saturate(mad(cs_ab.x, rough_out, cs_ab.y));
        float4 c5504_304 = asfloat(cb_t0_5504.Load4(cb_t0_5504_base + ((state_4405 == 3) ? 192u : 304u)));
        bool bit3_1728 = ((gbuf_1728_y >> 3u) & 1u) != 0u;
        reject_6369 = test_clip_planes_block(
            cb_t1_0, cb_t1_0_base, cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
            st3, bit3_1728, depth_f, fpx_2x, fpx_half,
            view_dir, n_w, c5504_304, coat_s, rough_out);
    }

    float3 n_out = n_w;
    if (reject_6369 && bit2_adj && state_is_0)
    {
        float3 F_vec = tangent;
        if (aniso >= 0.0f)
            F_vec = normalize_safe(cross(tangent, n_main));
        float3 C_vec = cross(F_vec, view_dir);
        float3 G_vec = cross(C_vec, F_vec);
        float  r_sq  = rough_out * rough_out;
        float  k_an  = saturate(5.0f * (r_sq * r_sq)) * abs(aniso);
        n_out = normalize_safe(lerp(n_w, G_vec, k_an));
    }

    RWTexture2D<float4> uav_t1_96 = ResourceDescriptorHeap[table_slot(t1_base, 96u >> 3u)];
    uav_t1_96[px] = pack_oct12_unorm4(n_out, rough_out);

    bool blend_bent = (!bit7_zero) && st3_is_5;
    float3 n2_final = blend_bent
        ? normalize_safe(mad(asfloat(0x3F7D70A4u), n_main, n_bent2_out))
        : n_bent_sel;

    uint spec_a = uint(spec_final * 127.0f) | (m_flags_adj & 128u);
    RWTexture2D<float4> uav_t1_160 = ResourceDescriptorHeap[table_slot(t1_base, 160u >> 3u)];
    uav_t1_160[px] = pack_oct12_unorm4(n2_final, float(spec_a) * asfloat(0x3B808081u));

    uint final_192 = base_192 | 4u;
    if (!reject_6369)
    {
        float max_alb = max(alb_out.r, max(alb_out.g, alb_out.b));
        float val_6705 = saturate(asfloat(0x402CF915u) * (max_alb - asfloat(0x3DA3D70Au)));
        uint sel_id = (state_is_0 && bit2_adj) ? ((mode_flag != 1u) ? mat_id : 30u) : 0u;
        uint low2 = (sel_id == 30u || sel_id == 2u) ? 2u : ((sel_id == 13u) ? 3u : 1u);
        final_192 = base_192 | low2;
        if ((uint(state_4405 - 1) > 1u) && (rough_out < asfloat(0x3D4CCCCDu)) && (val_6705 == 1.0f))
            final_192 |= 128u;
    }

    RWTexture2D<float4> uav_t1_192 = ResourceDescriptorHeap[table_slot(t1_base, 192u >> 3u)];
    uav_t1_192[px] = asfloat(final_192).xxxx;
}
