// f0c91b4d2578f5bf, compute: G-Buffer material decode, clearcoat/wetness/detail-normal resolve, and normal packing.
// [numthreads(64, 1, 1)], 8x8 Morton-ordered pixel tile per threadgroup.
//
// Native SM 6.6 Wave32 replacement:
// - Eliminates Wave64->32 LDS emulation (lds[3], atomicrmw, and all 6 barriers) using SV_GroupThreadID.x,
//   WaveActiveAnyTrue(active) early-out, and WaveReadLaneAt(..., lane ^ 1u / ^ 2u) quad reduction.
// - Hoists all t252 (table_lists) and t253 (view_shifts) descriptor/shift lookups into locals once per scope.
// - Replaces duplicated 32-way material switch with MAT_FLAG_LUT[32] and shares helper functions across
//   orthonormal basis construction, oct/hemi-oct decoding, angle unpacking, and dither-plane tests.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].z = mode flag)
// - s0 space0: immediate sampler
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

static const uint MAT_FLAG_LUT[32] = {
    0u, 1u, 4u, 2u, 64u, 16u, 128u, 8u,
    4096u, 512u, 16384u, 32768u, 98304u, 5u, 32769u, 98305u,
    3u, 4097u, 12u, 44u, 10u, 1058u, 1570u, 576u,
    32832u, 33280u, 135168u, 135184u, 262144u, 8224u, 0u, 0u
};

uint table_slot(uint table_base, uint off)
{
    return table_lists.Load(min(((table_base + off) >> 5u) << 2u, MAX_BYTE));
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
}

uint shifted_load(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load(min(at < base ? off : at, MAX_BYTE));
}

uint2 shifted_load2(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load2(min(at < base ? off : at, MAX_BYTE));
}

uint3 shifted_load3(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load3(min(at < base ? off : at, MAX_BYTE));
}

uint4 shifted_load4(ByteAddressBuffer v, uint base, uint off)
{
    uint at = base + off;
    return v.Load4(min(at < base ? off : at, MAX_BYTE));
}

float safe_rcp_abs_inf(float x)
{
    float r = 1.0f / x;
    return isinf(r) ? abs(r) : r;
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
    if (check_352 && asfloat(shifted_load(cb_t0_768, cb_t0_768_base, 352u)) == 1.0f)
        return true;

    float4 c256 = asfloat(cb_t0_5504.Load4(min(cb_t0_5504_base + 256u, MAX_BYTE)));
    uint c5504_384_x = cb_t0_5504.Load4(min(cb_t0_5504_base + 384u, MAX_BYTE)).x;
    uint seed = (c5504_384_x & 7u) + 4u;

    float t_mix = bit3_flag ? 1.0f : 0.0f;
    float2 nx_xy = float2(
        lerp(c5504_304.z, c5504_304.x, t_mix),
        lerp(c5504_304.w, c5504_304.y, t_mix));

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

    float3 c1_16 = asfloat(shifted_load3(cb_t1_0, cb_t1_0_base, 16u));
    float4 c1_28 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 28u));
    float4 c1_44 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 44u));
    float2 c1_76 = asfloat(shifted_load2(cb_t1_0, cb_t1_0_base, 76u));

    float ndc_y = mad(-fpx_2x.y, c1_76.y, 1.0f);
    float ndc_x = mad(fpx_2x.x, c1_76.x, -1.0f);
    float3 ray_p = float3(
        mad(c1_16.x, ndc_x, mad(c1_16.y, ndc_y, c1_16.z)),
        mad(c1_28.x, ndc_x, mad(c1_28.y, ndc_y, c1_28.z)),
        mad(c1_28.w, ndc_x, mad(c1_44.x, ndc_y, c1_44.y)));

    float lin_z = (c1_44.w * c1_44.z) / mad(c1_44.w - c1_44.z, depth_val, c1_44.z);
    float3 wpos = ray_p * lin_z;

    float4 p524 = asfloat(shifted_load4(cb_t0_768, cb_t0_768_base, 524u));
    float  p540 = asfloat(shifted_load(cb_t0_768, cb_t0_768_base, 540u));
    float  d_abs = abs(mad(p524.x, wpos.x, mad(p524.y, wpos.y, mad(p524.z, wpos.z, p540))));
    bool   within_slab = (d_abs <= asfloat(0x3DCCCCCDu));

    float4 pl756 = asfloat(shifted_load4(cb_t0_768, cb_t0_768_base, 756u));
    bool hit = (dot(pl756.xyz, wpos) + pl756.w) > 0.0f;
    if (hit)
    {
        float4 pl772 = asfloat(shifted_load4(cb_t0_768, cb_t0_768_base, 772u));
        hit = (dot(pl772.xyz, wpos) + pl772.w) > 0.0f;
    }
    if (hit)
    {
        float4 pl788 = asfloat(shifted_load4(cb_t0_768, cb_t0_768_base, 788u));
        hit = (dot(pl788.xyz, wpos) + pl788.w) > 0.0f;
    }
    if (hit)
    {
        float4 pl804 = asfloat(shifted_load4(cb_t0_768, cb_t0_768_base, 804u));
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

    uint t0_base = ud[1].x;
    uint t1_base = ud[1].y;
    uint mode_flag = ud[1].z;

    // -------------------------------------------------------------------------
    // Hoist primary descriptors & check active pixel mask
    // -------------------------------------------------------------------------
    uint e_t0_5664 = table_slot(t0_base, 5664u);
    ByteAddressBuffer cb_t0_5664 = cbv_view(e_t0_5664);
    uint cb_t0_5664_base = cbv_base(e_t0_5664);
    uint tile_mask_en = cb_t0_5664.Load4(min(cb_t0_5664_base + 2512u, MAX_BYTE)).z;

    Texture2D<float4> tex_depth = ResourceDescriptorHeap[min(table_slot(t0_base, 3520u), NULL_SLOT)];
    float depth_f = tex_depth.Load(int3(px, 0)).x;

    bool tile_masked = false;
    if (tile_mask_en != 0u)
    {
        Texture2D<float4> tex_tile_mask = ResourceDescriptorHeap[min(table_slot(t0_base, 1664u), NULL_SLOT)];
        tile_masked = (asuint(tex_tile_mask.Load(int3(px >> 4u, 0)).x) != 0u);
    }

    bool active = (!tile_masked) && (depth_f != 0.0f);

    uint e_t1_0 = table_slot(t1_base, 0u);
    ByteAddressBuffer cb_t1_0 = cbv_view(e_t1_0);
    uint cb_t1_0_base = cbv_shifted_base(e_t1_0);

    RWTexture2D<float4> uav_t1_64  = ResourceDescriptorHeap[min(table_slot(t1_base, 64u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_192 = ResourceDescriptorHeap[min(table_slot(t1_base, 192u), NULL_SLOT)];

    if (!active)
    {
        float2 screen_dim = asfloat(shifted_load2(cb_t1_0, cb_t1_0_base, 68u));
        uint2 clamped_px = uint2(
            min(float(px.x), screen_dim.x - 1.0f),
            min(float(px.y), screen_dim.y - 1.0f));
        RWTexture2D<float4> uav_t1_224 = ResourceDescriptorHeap[min(table_slot(t1_base, 224u), NULL_SLOT)];
        RWTexture2D<float4> uav_t1_128 = ResourceDescriptorHeap[min(table_slot(t1_base, 128u), NULL_SLOT)];
        uav_t1_64[px] = float4(1.0f, 1.0f, 1.0f, 1.0f);
        uav_t1_224[clamped_px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        uav_t1_128[clamped_px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
        uav_t1_192[px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    // Native Wave32 early-out: if all 32 lanes of this half-tile are inactive, skip everything.
    if (!WaveActiveAnyTrue(active))
        return;

    // -------------------------------------------------------------------------
    // Hoist remaining G-buffer textures & common CBVs
    // -------------------------------------------------------------------------
    uint e_t0_704 = table_slot(t0_base, 704u);
    ByteAddressBuffer cb_t0_704 = cbv_view(e_t0_704);
    uint cb_t0_704_base = cbv_shifted_base(e_t0_704);

    uint e_t0_768 = table_slot(t0_base, 768u);
    ByteAddressBuffer cb_t0_768 = cbv_view(e_t0_768);
    uint cb_t0_768_base = cbv_shifted_base(e_t0_768);

    uint e_t0_5504 = table_slot(t0_base, 5504u);
    ByteAddressBuffer cb_t0_5504 = cbv_view(e_t0_5504);
    uint cb_t0_5504_base = cbv_base(e_t0_5504);

    uint e_t0_5568 = table_slot(t0_base, 5568u);
    ByteAddressBuffer cb_t0_5568 = cbv_view(e_t0_5568);
    uint cb_t0_5568_base = cbv_base(e_t0_5568);

    uint e_t0_5696 = table_slot(t0_base, 5696u);
    ByteAddressBuffer cb_t0_5696 = cbv_view(e_t0_5696);
    uint cb_t0_5696_base = cbv_base(e_t0_5696);

    Texture2D<float4> tex_2336 = ResourceDescriptorHeap[min(table_slot(t0_base, 2336u), NULL_SLOT)];
    Texture2D<float4> tex_3488 = ResourceDescriptorHeap[min(table_slot(t0_base, 3488u), NULL_SLOT)];
    Texture2D<float4> tex_1952 = ResourceDescriptorHeap[min(table_slot(t0_base, 1952u), NULL_SLOT)];
    Texture2D<float4> tex_4672 = ResourceDescriptorHeap[min(table_slot(t0_base, 4672u), NULL_SLOT)];
    Texture2D<float4> tex_3008 = ResourceDescriptorHeap[min(table_slot(t0_base, 3008u), NULL_SLOT)];
    Texture2D<float4> tex_1728 = ResourceDescriptorHeap[min(table_slot(t0_base, 1728u), NULL_SLOT)];
    Texture2D<float4> tex_4000 = ResourceDescriptorHeap[min(table_slot(t0_base, 4000u), NULL_SLOT)];
    Texture2D<float4> tex_5056 = ResourceDescriptorHeap[min(table_slot(t0_base, 5056u), NULL_SLOT)];

    int3 pxi = int3(px, 0);
    float4 gbuf_2336 = tex_2336.Load(pxi);
    float4 gbuf_3488 = tex_3488.Load(pxi);

    uint gbuf_cfg_word = shifted_load(cb_t0_704, cb_t0_704_base, 504u);
    float rcp_cfg = safe_rcp_abs_inf(mad(asfloat(0x3F010101u), 1.0f, -f16tof32(gbuf_cfg_word >> 16u)));
    float one_minus_3488w = 1.0f - gbuf_3488.w;
    float wetness_init = (one_minus_3488w == 0.0f) ? 0.0f : saturate(rcp_cfg * one_minus_3488w);

    uint mat_id = uint(gbuf_2336.w * 255.0f) & 31u;
    uint mat_flags = MAT_FLAG_LUT[mat_id];

    // -------------------------------------------------------------------------
    // Bitmask 1952 & debug output to uav_t1_64
    // -------------------------------------------------------------------------
    uint2 tex1952_dim = shifted_load2(cb_t0_768, cb_t0_768_base, 900u);
    float c768_1608 = asfloat(shifted_load(cb_t0_768, cb_t0_768_base, 1608u));
    uint2 px_1952 = uint2(min(tex1952_dim.x - 1u, px.x), min(tex1952_dim.y - 1u, px.y >> 4u));
    uint y_bit16 = 1u << (px.y & 15u);
    bool bitmask_1952_hit = (asuint(tex_1952.Load(int3(px_1952, 0)).x) & y_bit16) != 0u;

    bool bit10_init = ((mat_flags >> 10u) & 1u) != 0u;
    bool cond_489 = (c768_1608 < asfloat(0x3F7FBE77u)) ||
                    (asfloat(shifted_load(cb_t0_768, cb_t0_768_base, 1612u)) > asfloat(0x3A83126Fu));

    uint dbg_flags = cb_t0_5696.Load4(min(cb_t0_5696_base + 48u, MAX_BYTE)).w;
    uint dbg_out_id = mat_id;
    if ((dbg_flags & 2u) != 0u)
    {
        if (bitmask_1952_hit)
            dbg_out_id = mat_id + 60u;
        else if (wetness_init > 0.0f || bit10_init)
            dbg_out_id = mat_id + 30u;
        else if (cond_489)
            dbg_out_id = mat_id + 90u;
    }
    if (active)
    {
        uav_t1_64[px] = (float(dbg_out_id & 255u) * asfloat(0x37800080u)).xxxx;
    }

    // -------------------------------------------------------------------------
    // View ray & G-Buffer decode
    // -------------------------------------------------------------------------
    float4 c1_16 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 16u));
    float4 c1_32 = asfloat(shifted_load4(cb_t1_0, cb_t1_0_base, 32u));
    float  c1_48 = asfloat(shifted_load(cb_t1_0, cb_t1_0_base, 48u));
    float2 c1_76 = asfloat(shifted_load2(cb_t1_0, cb_t1_0_base, 76u));

    float2 fpx_half = float2(px) + 0.5f;
    float2 fpx_2x = fpx_half * 2.0f;

    uint4 c5504_384 = cb_t0_5504.Load4(min(cb_t0_5504_base + 384u, MAX_BYTE));
    float ndc_y = mad(-fpx_2x.y, c1_76.y, 1.0f);
    float ndc_x = mad(fpx_2x.x, c1_76.x, -1.0f);
    float3 ray = float3(
        mad(c1_16.x, ndc_x, mad(ndc_y, c1_16.y, c1_16.z)),
        mad(c1_16.w, ndc_x, mad(ndc_y, c1_32.x, c1_32.y)),
        mad(c1_32.z, ndc_x, mad(ndc_y, c1_32.w, c1_48)));

    float depth_for_z = depth_f;
    if (c5504_384.z != 0u)
    {
        Texture2D<float4> tex_3968 = ResourceDescriptorHeap[min(table_slot(t0_base, 3968u), NULL_SLOT)];
        depth_for_z = asfloat(asuint(tex_3968.Load(pxi).x) & 0x7fffffffu);
    }

    float4 gbuf_4672 = tex_4672.Load(pxi);
    float4 gbuf_3008 = tex_3008.Load(pxi);
    uint   gbuf_1728_y = asuint(tex_1728.Load(pxi).y);
    float4 gbuf_4000 = tex_4000.Load(pxi);
    float4 gbuf_5056 = tex_5056.Load(pxi);

    bool bit3_1728 = ((gbuf_1728_y >> 3u) & 1u) != 0u;
    float3 n_4672 = oct_decode_rgb24(gbuf_4672.yzw);
    float3 c3008_sq = gbuf_3008.xyz * gbuf_3008.xyz;
    float3 c3008_mapped = c3008_sq * (2.0f - c3008_sq);

    uint pack_4000_zw = (uint(gbuf_4000.w * 255.0f) << 8u) | uint(gbuf_4000.z * 255.0f);
    float3 n_3488 = oct_decode_rgb24(gbuf_3488.xyz);

    float water_thickness = 0.0f;
    float water_depth_5248 = gbuf_4000.y;
    float water_depth_2656 = gbuf_4000.w;
    if (bitmask_1952_hit)
    {
        float2 p52 = asfloat(shifted_load2(cb_t1_0, cb_t1_0_base, 52u));
        uint e_t1_256 = table_slot(t1_base, 256u);
        ByteAddressBuffer cb_t1_256 = cbv_view(e_t1_256);
        float c1_256_z = asfloat(cb_t1_256.Load4(min(cbv_base(e_t1_256) + 192u, MAX_BYTE)).z);

        float plane_z = asfloat(cb_t0_5664.Load4(min(cb_t0_5664_base + 2352u, MAX_BYTE)).x);
        if (plane_z == -1.0f)
        {
            plane_z = asfloat(cb_t0_5664.Load4(min(cb_t0_5664_base + 1856u, MAX_BYTE)).w);
        }

        float lin_z = (p52.x * p52.y) / mad(p52.y - p52.x, depth_for_z, p52.x);
        float view_z = lin_z * ray.z;

        Texture2D<float4> tex_5248 = ResourceDescriptorHeap[min(table_slot(t0_base, 5248u), NULL_SLOT)];
        Texture2D<float4> tex_2656 = ResourceDescriptorHeap[min(table_slot(t0_base, 2656u), NULL_SLOT)];
        float d_5248 = tex_5248.Load(pxi).x;
        float d_2656 = tex_2656.Load(pxi).x;

        float v2 = -1000.0f;
        if (d_5248 > 0.0f || d_2656 > 0.0f)
        {
            if (d_2656 <= d_5248)
            {
                // Keep exact load order even though unused directly in v2
                float z_bias = asfloat(shifted_load(cb_t0_768, cb_t0_768_base, 880u));
                float d2 = (p52.x * p52.y) / mad(p52.y - p52.x, d_5248, p52.x);
                v2 = mad(d2, ray.z, -c1_256_z);
            }
        }
        float z_ref = (v2 != -1000.0f) ? v2 : plane_z;
        water_thickness = max((c1_256_z - view_z) + z_ref, asfloat(0x38D1B717u));
        water_depth_5248 = d_5248;
        water_depth_2656 = d_2656;
    }

    // -------------------------------------------------------------------------
    // Material decode state machine
    // -------------------------------------------------------------------------
    float3 albedo       = c3008_mapped;
    float3 tangent      = float3(0.0f, 0.0f, 1.0f);
    float3 n_main       = n_4672;
    float3 n_layer1     = n_4672;
    float3 n_layer2     = n_3488;
    float3 n_bent       = n_4672;
    float3 n_coat_128   = float3(0.0f, 0.0f, 1.0f); // (.xy = 0, .z = 1) when not bit128
    uint   m_flags      = mat_flags;
    float  rough_base   = one_minus_3488w;
    float  coat_weight  = 1.0f - gbuf_4000.y;
    float  ao_main      = 1.0f - gbuf_4672.x;
    float  ao_alt       = gbuf_5056.y;
    float  rough_mod    = 0.0f;
    float  spec_mod     = 0.0f;
    float  metal_sheen  = 0.0f;
    float  f0_val       = 0.04f;
    float  coat_or_val  = 0.0f;
    float3 tint_rgb     = float3(0.0f, 0.0f, 0.0f);
    float  rough_4046   = 0.0f;
    bool   flag_4329    = false;
    bool   flag_3956    = false;

    if ((mat_flags & 128u) != 0u)
    {
        // Bit-128 path (block 3634)
        float3 e1, e2;
        duff_basis(n_4672, e1, e2);

        uint q = uint(gbuf_5056.y * 255.0f);
        bool  b0  = ((q >> 4u) & 1u) != 0u;
        float sb1 = (((q >> 5u) & 1u) != 0u) ? -1.0f : 1.0f;
        float sb2 = (((q >> 6u) & 1u) != 0u) ? -1.0f : 1.0f;
        float s_ang = gbuf_5056.x * asfloat(0x3F3504F3u);
        float c_ang = sqrt(saturate(1.0f - s_ang * s_ang));
        float v0 = sb1 * (b0 ? c_ang : s_ang);
        float v1 = sb2 * (b0 ? s_ang : c_ang);
        tangent = v0 * e1 + v1 * e2;

        n_coat_128 = oct_decode(mad(gbuf_5056.zw, 2.0f, -1.0f));
        rough_4046 = saturate(c3008_mapped.x * asfloat(0x41AC3006u));
        float col128 = bitmask_1952_hit ? asfloat(0x3BBF35BAu) : asfloat(0x3D3E4DD8u);
        albedo = col128.xxx;
        ao_alt = 0.0f;
    }
    else if ((mat_flags & 9216u) == 0u)
    {
        // Standard material decode (M1..M5d)
        ao_alt = gbuf_5056.y;

        if ((mat_flags & 5u) == 5u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q = uint(mad(gbuf_5056.x, asfloat(0x407EFFFFu), asfloat(0x3B808081u)));
            bool b0 = (q & 1u) != 0u;
            flag_3956 = ((q >> 1u) & 1u) != 0u;
            float rem = mad(asfloat(0xBE808081u), float(q), gbuf_5056.x);
            float ang = saturate(rem * asfloat(0x40818618u));
            float s_ang = ang * asfloat(0x3F3504F3u);
            float c_ang = sqrt(1.0f - s_ang * s_ang);
            tangent = (b0 ? c_ang : s_ang) * e1 + (b0 ? s_ang : c_ang) * e2;

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;

            uint q2 = uint(mad(gbuf_3008.w, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            float rm = mad(asfloat(0xBF008081u), float(q2), gbuf_3008.w);
            spec_mod = saturate(rm * asfloat(0x40008102u));
            f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
            rough_mod = 0.8f;
        }
        else if ((mat_flags & 32769u) == 32769u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q2 = 0u;
            if ((mat_flags & 65536u) != 0u)
            {
                uint gb = uint(gbuf_3008.w * 255.0f);
                spec_mod = float(gb & 15u) * asfloat(0x3D888889u);
                ao_alt   = float((gb >> 4u) & 15u) * asfloat(0x3D888889u);
                float3 m = hemi_oct_decode(gbuf_5056.zw);
                n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;
                tangent = float3(0.0f, 0.0f, 0.0f);
                q2 = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            }
            else
            {
                uint q = uint(gbuf_5056.y * 255.0f);
                bool  b0  = (q & 1u) != 0u;
                float sb1 = ((q & 2u) != 0u) ? -1.0f : 1.0f;
                float sb2 = ((q & 4u) != 0u) ? -1.0f : 1.0f;
                float s_ang = gbuf_5056.z * asfloat(0x3F3504F3u);
                float c_ang = sqrt(1.0f - s_ang * s_ang);
                tangent = (sb2 * (b0 ? c_ang : s_ang)) * e1 + (sb1 * (b0 ? s_ang : c_ang)) * e2;

                q2 = uint(mad(gbuf_3008.w, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
                float rm = mad(asfloat(0xBF008081u), float(q2), gbuf_3008.w);
                spec_mod = saturate(rm * asfloat(0x40008102u));
            }
            f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
        }
        else if ((mat_flags & 3u) == 3u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;

            uint q2 = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);

            uint gb = uint(gbuf_3008.w * 255.0f);
            spec_mod = float(gb & 15u) * asfloat(0x3D888889u);
            ao_alt   = float((gb >> 4u) & 15u) * asfloat(0x3D888889u);
        }
        else if ((mat_flags & 4097u) == 4097u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            float3 m = hemi_oct_decode(gbuf_5056.zw);
            n_layer1 = m.x * e1 + m.y * e2 + m.z * n_4672;

            uint q2 = uint(mad(gbuf_3008.w, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            float rm = mad(asfloat(0xBF008081u), float(q2), gbuf_3008.w);
            spec_mod = saturate(rm * asfloat(0x40008102u));
            f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
        }
        else if ((mat_flags & 12u) == 12u)
        {
            float3 e1, e2;
            duff_basis(n_4672, e1, e2);

            uint q = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
            bool b0 = (q & 1u) != 0u;
            float rm = mad(asfloat(0xBF008081u), float(q), gbuf_5056.y);
            float t_ang = saturate(rm * asfloat(0x40008102u));
            rough_mod = mad(t_ang, 2.0f, -1.0f);

            float s_ang = gbuf_5056.x * asfloat(0x3F3504F3u);
            float c_ang = sqrt(1.0f - s_ang * s_ang);
            tangent = (b0 ? c_ang : s_ang) * e1 + (b0 ? s_ang : c_ang) * e2;

            uint rgb15 = (uint(gbuf_5056.w * 255.0f) << 8u) + uint(gbuf_5056.z * 255.0f);
            flag_4329 = (rgb15 > 32767u);
            tint_rgb = float3(
                srgb5_to_linear(rgb15 & 31u),
                srgb5_to_linear((rgb15 >> 5u) & 31u),
                srgb5_to_linear((rgb15 >> 10u) & 31u));

            if ((mat_flags & 32u) == 0u)
            {
                metal_sheen = asfloat(shifted_load(cb_t0_704, cb_t0_704_base, 316u));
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
            bool  b0  = (q & 1u) != 0u;
            float sb1 = ((q & 2u) != 0u) ? -1.0f : 1.0f;
            float sb2 = ((q & 4u) != 0u) ? -1.0f : 1.0f;
            float rem = mad(asfloat(0xBE008081u), float(q), gbuf_3008.w);
            float ang = saturate(rem * asfloat(0x41039CE7u));
            float s_ang = ang * asfloat(0x3F3504F3u);
            float c_ang = sqrt(1.0f - s_ang * s_ang);
            tangent = (sb2 * (b0 ? c_ang : s_ang)) * e1 + (sb1 * (b0 ? s_ang : c_ang)) * e2;
            ao_alt = 0.0f;
        }
        else
        {
            // M5d fallback sub-blocks
            ao_alt = gbuf_5056.y;
            if ((mat_flags & 4096u) == 0u && (mat_flags & 16912u) == 0u)
            {
                if ((mat_flags & 1u) == 0u)
                {
                    if (gbuf_3008.w > 0.0f && mat_flags != 0u)
                        m_flags |= 16u;
                }
                else
                {
                    n_layer1 = oct_decode_rgb24(gbuf_5056.yzw);
                    uint q2 = uint(mad(gbuf_3008.w, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
                    float rm = mad(asfloat(0xBF008081u), float(q2), gbuf_3008.w);
                    spec_mod = saturate(rm * asfloat(0x40008102u));
                    f0_val = (q2 != 0u) ? asfloat(0x3DA3D70Au) : asfloat(0x3D23D70Au);
                }
            }

            if ((m_flags & 4u) != 0u)
            {
                float3 e1, e2;
                duff_basis(n_4672, e1, e2);

                uint q = uint(mad(gbuf_5056.y, asfloat(0x3FFEFFFFu), asfloat(0x3B808081u)));
                bool b0 = (q & 1u) != 0u;
                float rm = mad(asfloat(0xBF008081u), float(q), gbuf_5056.y);
                rough_mod = mad(saturate(rm * asfloat(0x40008102u)), 2.0f, -1.0f);

                float s_ang = gbuf_5056.x * asfloat(0x3F3504F3u);
                float c_ang = sqrt(1.0f - s_ang * s_ang);
                tangent = (b0 ? c_ang : s_ang) * e1 + (b0 ? s_ang : c_ang) * e2;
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
                    bool  b0  = (q & 1u) != 0u;
                    float sb1 = ((q & 2u) != 0u) ? -1.0f : 1.0f;
                    float sb2 = ((q & 4u) != 0u) ? -1.0f : 1.0f;
                    float s_ang = gbuf_5056.z * asfloat(0x3F3504F3u);
                    float c_ang = sqrt(1.0f - s_ang * s_ang);
                    tangent = (sb2 * (b0 ? c_ang : s_ang)) * e1 + (sb1 * (b0 ? s_ang : c_ang)) * e2;
                }
                if ((m_flags & 8u) != 0u)
                {
                    tint_rgb = gbuf_5056.xyz;
                }
            }
        }
    }
    else
    {
        // (mat_flags & 9216u) != 0u (lines 2579..3556)
        float screen_w = asfloat(shifted_load(cb_t1_0, cb_t1_0_base, 68u));
        uint lin_px = uint(mad(screen_w, fpx_half.y, fpx_half.x));
        Buffer<float4> buf_416 = ResourceDescriptorHeap[min(table_slot(t0_base, 416u), NULL_SLOT)];
        uint mask_word = asuint(buf_416[min(lin_px >> 5u, MAX_ELEMENT)].x);
        uint bit_416 = mask_word & (1u << (lin_px & 31u));

        float3 n_det_cur = n_4672;
        uint   flag_3229 = 0u;
        float  spec_src  = gbuf_4000.x;
        float  ao_blend  = 0.0f;

        if ((mat_flags & 8192u) == 0u)
        {
            if ((mat_flags & 1024u) != 0u)
            {
                uint b5056_y = uint(gbuf_5056.y * 255.0f);
                uint b5056_x = uint(gbuf_5056.x * 255.0f);
                uint b4000_x = uint(gbuf_4000.x * 255.0f);
                uint entry_idx = ((b5056_y << 8u) & 1792u) | b5056_x;

                flag_3229 = (b4000_x >> 6u) & 1u;
                ao_blend  = ((b5056_y & 8u) == 0u) ? gbuf_5056.w : 0.0f;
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
                    uint e_t0_992 = table_slot(t0_base, 992u);
                    ByteAddressBuffer buf_992 = cbv_view(e_t0_992);
                    uint buf_992_base = cbv_shifted_base(e_t0_992);
                    uint e_off = entry_idx * 32u;

                    float3 vec_a = asfloat(shifted_load3(buf_992, buf_992_base, e_off));
                    float3 vec_b = asfloat(shifted_load3(buf_992, buf_992_base, e_off + 12u));
                    float3 t_992 = normalize_safe(vec_a - dot(vec_a, vec_b) * vec_b);
                    float3 b_992 = normalize_safe(cross(vec_a, vec_b));

                    if (gbuf_5056.z < 1.0f)
                    {
                        float2 uv_scale = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 48u, MAX_BYTE))).zw;
                        Texture2D<float4> tex_1472 = ResourceDescriptorHeap[min(table_slot(t0_base, 1472u), NULL_SLOT)];
                        float2 det_uv = gbuf_3008.yz * uv_scale.y;
                        float2 det_n  = mad(tex_1472.SampleLevel(s0, det_uv, 0.0f).xy, 2.0f, -1.0f) * uv_scale.x;
                        float3 d_dir  = det_n.x * t_992 + det_n.y * b_992;
                        n_det_cur = normalize_safe(mad(d_dir, 1.0f - gbuf_5056.z, n_4672));
                    }

                    float2 c48_xy = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 48u, MAX_BYTE))).xy;
                    n_layer2   = normalize_safe(lerp(n_det_cur, n_3488, one_minus_3488w));
                    rough_base = lerp(c48_xy.x, c48_xy.y, one_minus_3488w);
                    coat_weight = 1.0f - gbuf_3008.w;
                    n_bent     = n_det_cur;
                    n_layer1   = n_det_cur;
                    tangent    = b_992;

                    float wet_sel = ((b5056_y & 8u) == 0u) ? gbuf_5056.z : 0.0f;
                    if (wet_sel > asfloat(0x3CA0A0A1u))
                    {
                        float2 uv_w = mad(gbuf_3008.yz, 2.0f, -1.0f);
                        float3 q_vec = uv_w.x * t_992 + uv_w.y * b_992;
                        float3 q_norm = normalize_safe(q_vec);

                        float2 c64_xy = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 64u, MAX_BYTE))).xy;
                        float3 c80_xyz = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 80u, MAX_BYTE))).xyz;

                        float q_pow = safe_pow2(saturate(c80_xyz.x * length(uv_w)), c80_xyz.z);
                        float3 n_w = normalize_safe(lerp(vec_b, -q_norm, c80_xyz.y * (1.0f - q_pow)));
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
            }
            else
            {
                // (mat_flags & 1024u) == 0u (lines 3212..3389)
                uint b5056_x = uint(gbuf_5056.x * 255.0f);
                uint b4000_x = uint(gbuf_4000.x * 255.0f);
                flag_3229 = (((b5056_x & 128u) | bit_416) != 0u) ? ((b4000_x >> 6u) & 1u) : 0u;

                float r_override = 0.0f;
                if (((gbuf_1728_y & 3u) == 1u) && (pack_4000_zw != 65535u))
                {
                    uint e_1344 = table_slot(t0_base, 1344u);
                    uint idx1 = shifted_load(cbv_view(e_1344), cbv_shifted_base(e_1344), pack_4000_zw * 48u + 28u) >> 16u;
                    uint e_64   = table_slot(t0_base, 64u);
                    uint idx2 = shifted_load(cbv_view(e_64), cbv_shifted_base(e_64), idx1 * 416u + 356u);
                    uint e_480  = table_slot(t0_base, 480u);
                    r_override = asfloat(shifted_load(cbv_view(e_480), cbv_shifted_base(e_480), idx2 * 60u + 52u));
                }
                coat_or_val = mad(r_override, gbuf_5056.y - (1.0f - gbuf_4672.x), 1.0f - gbuf_4672.x);

                if (bit_416 != 0u)
                {
                    n_layer2   = normalize_safe(lerp(n_4672, n_3488, one_minus_3488w));
                    rough_base = one_minus_3488w * asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 48u, MAX_BYTE)).y);
                    ao_alt     = one_minus_3488w;
                }
                else
                {
                    ao_alt = 0.0f;
                }
                m_flags    |= 16u;
                coat_weight = 1.0f - gbuf_3008.w;
            }

            if (((m_flags & 1024u) | bit_416) != 0u)
            {
                if ((m_flags & 1024u) != 0u)
                    coat_weight = 1.0f - gbuf_3008.w;

                if (flag_3229 != 0u)
                {
                    n_bent    = normalize_safe(lerp(n_4672, n_layer2, ao_alt));
                    n_det_cur = normalize_safe(lerp(n_det_cur, n_layer2, ao_alt));
                }
            }
            n_main = n_det_cur;

            if ((m_flags & 2048u) != 0u)
            {
                float c64_z = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 64u, MAX_BYTE)).z);
                float luma = mad(asfloat(0x3D93A92Au), gbuf_2336.z,
                             mad(asfloat(0x3E59999Au), gbuf_2336.x, asfloat(0x3F372474u) * gbuf_2336.y));
                float w_tint = saturate(asfloat(0x43A6AAABu) * (luma - asfloat(0x3B03126Fu)));
                albedo = lerp(c3008_mapped.xxx, gbuf_2336.xyz, c64_z * ao_alt) * w_tint;
            }
        }
        else
        {
            // (mat_flags & 8192u) != 0u (block 3555/3181)
            n_main   = n_4672;
            n_layer1 = float3(water_thickness, 0.0f, 0.0f); // unused when bit128 == 0
            ao_alt   = 0.0f;
            if (((m_flags & 1024u) | bit_416) != 0u)
            {
                if ((m_flags & 1024u) != 0u)
                    coat_weight = 1.0f - gbuf_3008.w;
            }
        }

        // Common overrides on 9216 path when reaching 3556
        spec_mod  = 0.0f;
        tint_rgb  = float3(0.0f, 0.0f, 0.0f);
        f0_val    = 0.04f;
        flag_4329 = false;
        flag_3956 = false;
    }

    // -------------------------------------------------------------------------
    // Orthonormal tangent/bitangent frame for anisotropy (lines 4460..4638)
    // -------------------------------------------------------------------------
    float3 view_dir = -normalize_safe(ray);
    float4 c5504_416 = asfloat(cb_t0_5504.Load4(min(cb_t0_5504_base + 416u, MAX_BYTE)));
    float ao_1 = saturate(c5504_416.x + ao_main);
    float ao_2 = saturate(c5504_416.x + ao_alt);

    bool bit7_zero = (m_flags & 128u) == 0u;
    uint st3       = gbuf_1728_y & 7u;
    bool st3_is_5  = (st3 == 5u);
    bool use_bent1 = st3_is_5 || bit7_zero;

    float3 n_bent_sel = use_bent1 ? n_bent : n_coat_128;

    float3 T_vec = tangent;
    float3 B_vec;
    if ((m_flags & 33280u) == 33280u)
    {
        bool z_lt = abs(n_main.z) < asfloat(0x3F7D70A4u);
        float c_x = z_lt ? 1.0f : 0.0f;
        float c_z = z_lt ? 0.0f : 1.0f;
        T_vec = normalize_safe(float3(-c_x * n_main.y, mad(c_x, n_main.x, -c_z * n_main.z), c_z * n_main.y));
        B_vec = cross(n_main, T_vec);
    }
    else
    {
        B_vec = normalize_safe(cross(T_vec, n_main));
    }

    // -------------------------------------------------------------------------
    // Material roughness, clearcoat, F0, metallic & albedo adjustments
    // -------------------------------------------------------------------------
    float rough_final = (rough_base == 0.0f) ? 0.0f : saturate(rcp_cfg * rough_base);
    float aniso_raw = (flag_3956 ? -1.0f : 1.0f) * rough_mod;
    float aniso_clamped = isnan(aniso_raw) ? asfloat(0xBF733333u) : clamp(aniso_raw, asfloat(0xBF733333u), asfloat(0x3F733333u));
    float aniso = aniso_clamped * coat_weight;

    bool  bit10_mat  = ((m_flags >> 10u) & 1u) != 0u;
    bool  bit3_mat   = ((m_flags >> 3u) & 1u) != 0u;
    bool  bit0_mat   = (m_flags & 1u) != 0u;
    bool  no_water   = (water_thickness <= 0.0f);

    float r_coat_mask = bit10_mat ? (rough_final * coat_weight) : rough_final;
    float3 tint_scaled = bit3_mat ? (tint_rgb * coat_weight) : float3(1.0f, 1.0f, 1.0f);
    if (no_water && bit3_mat)
    {
        tint_scaled *= (1.0f - r_coat_mask);
    }

    float  spec_scaled = spec_mod * coat_weight;
    float  f0_out      = bit0_mat ? f0_val : asfloat(0x3D23D70Au);
    float3 alb_out     = bit7_zero ? albedo : (albedo * max(0.5f, rough_4046));
    float3 n_bent2_out = bit7_zero ? float3(0.0f, 0.0f, 0.0f) : n_coat_128;

    uint   m_flags_adj = (bit10_mat && (coat_weight < 1.0f)) ? (m_flags & 522239u) : m_flags;
    float  coat_val    = (((m_flags_adj >> 13u) & 1u) != 0u) ? coat_or_val : 0.0f;

    float metal_out = 0.0f;
    float spec_f    = 0.0f;
    if ((m_flags_adj & 16384u) == 0u)
    {
        float ao_mapped = ao_1;
        if ((m_flags_adj & 8u) == 0u && (m_flags_adj & 9344u) == 0u)
        {
            float3 p1588 = asfloat(shifted_load3(cb_t0_768, cb_t0_768_base, 1588u));
            ao_mapped = lerp(saturate(p1588.x + ao_1), p1588.y, p1588.z);
        }

        if ((m_flags_adj & 8u) == 0u)
        {
            spec_f = ao_mapped;
        }
        else
        {
            float metal_s, metal_w;
            if (((m_flags_adj >> 1u) & 1u) != 0u)
            {
                metal_s = ao_mapped;
                metal_w = asfloat(shifted_load(cb_t0_704, cb_t0_704_base, 312u));
            }
            else
            {
                metal_s = metal_sheen;
                metal_w = ao_mapped;
            }
            if (no_water)
            {
                uint  w448 = shifted_load(cb_t0_704, cb_t0_704_base, 448u);
                float lo   = f16tof32(w448);
                float hi   = f16tof32(w448 >> 16u);
                float sc   = asfloat(shifted_load(cb_t0_704, cb_t0_704_base, 428u));
                float d_hl = safe_rcp_abs_inf(hi - lo);
                float num_hl = r_coat_mask - lo;
                float t_hl = (num_hl == 0.0f) ? 0.0f : saturate(d_hl * num_hl);
                metal_s = 1.0f - min(asfloat(0x3F666666u), mad(sc, t_hl, 1.0f - metal_s));
            }
            metal_out = metal_w;
            spec_f    = lerp(metal_w, metal_s, coat_weight);
        }
    }

    bool  bit0_adj   = (m_flags_adj & 1u) != 0u;
    float spec_final = bit0_adj ? lerp(spec_f, max(spec_f, ao_2), bit0_mat ? spec_scaled : 0.0f) : spec_f;
    float ao_2_out   = bit0_adj ? ao_2 : 0.0f;

    float val_4310 = 0.0f;
    if (((m_flags_adj & 1024u) == 0u) && (r_coat_mask > 0.0f))
    {
        if ((m_flags_adj & 128u) != 0u)
        {
            val_4310 = mad(asfloat(0xBECCCCCCu), r_coat_mask, 1.0f);
        }
        else if ((m_flags_adj & 8192u) != 0u)
        {
            float c16_w = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 16u, MAX_BYTE)).w);
            float c32_x = asfloat(cb_t0_5568.Load4(min(cb_t0_5568_base + 32u, MAX_BYTE)).x);
            float t_wet = saturate(c32_x * r_coat_mask);
            val_4310 = lerp(spec_final, c16_w, t_wet * t_wet);
        }
        else
        {
            val_4310 = spec_final * (1.0f - r_coat_mask * r_coat_mask);
        }
    }

    // -------------------------------------------------------------------------
    // Dithered classification & state_4405
    // -------------------------------------------------------------------------
    uint  dither_seed = shifted_load(cb_t0_768, cb_t0_768_base, 1520u);
    float noise_4352  = dither_hash_ign(fpx_half, (dither_seed + 18u) & 63u);

    bool bit10_adj  = ((m_flags_adj >> 10u) & 1u) != 0u;
    bool bit3_adj   = ((m_flags_adj >> 3u) & 1u) != 0u;
    bool rcoat_pos  = (r_coat_mask > 0.0f);
    bool st3_is_2   = (st3 == 2u);

    int state_cmp = -1;
    int state_4405 = 0;
    if (rcoat_pos)
    {
        float thresh = saturate(5.0f * r_coat_mask);
        if ((noise_4352 < thresh) || bit10_adj)
        {
            bool c_2 = st3_is_2 && rcoat_pos;
            state_cmp  = c_2 ? 3 : 0;
            state_4405 = c_2 ? 0 : 3;
        }
    }

    float spec_scaled_pos = (bit0_mat && bit0_adj) ? spec_scaled : 0.0f;
    if (((m_flags_adj & 1025u) == 1u) && (spec_scaled_pos > 0.0f))
    {
        float t_spec = saturate(spec_scaled_pos * 2.0f);
        if (noise_4352 < t_spec)
        {
            if (st3_is_2 && rcoat_pos)
            {
                state_cmp  = 2;
                state_4405 = 3;
            }
            else if (state_cmp == -1)
            {
                state_cmp  = 0;
                state_4405 = 2;
            }
            else
            {
                state_cmp  = 2;
            }
        }
    }

    if (bit3_adj && (state_cmp == -1) && (tint_scaled.r > 0.0f || tint_scaled.g > 0.0f || tint_scaled.b > 0.0f))
    {
        state_4405 = 1;
    }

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
            float desat = asfloat(shifted_load(cb_t0_704, cb_t0_704_base, 320u));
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

    if (((m_flags_adj & 128u) != 0u) && rcoat_pos)
    {
        float3 sq_alb = porosity_darken_curve(alb_out);
        float w_wet = bit0_adj ? (r_coat_mask * (1.0f - spec_scaled)) : r_coat_mask;
        alb_out = lerp(alb_out, sq_alb, w_wet);
    }

    if (((m_flags_adj & 128u) != 0u) && (!no_water))
    {
        float3 sq_alb = porosity_darken_curve(alb_out);
        alb_out = bit0_adj ? lerp(alb_out, sq_alb, 1.0f - spec_scaled) : sq_alb;
    }

    // -------------------------------------------------------------------------
    // Quad reduction -> uav_t1_32[px >> 1]
    // -------------------------------------------------------------------------
    uint q_loc = ((px.x & 1u) << 1u) | ((px.y & 1u) << 2u);
    uint act_flag = (active && ((gbuf_1728_y & 3u) == 1u)) ? 1u : 0u;
    uint bit_val  = 1u ^ (((m_flags_adj >> 10u) & 1u) | ((m_flags_adj >> 6u) & 2u));
    uint mask_bits = active ? (bit_val << q_loc) : 0u;

    uint lane = WaveGetLaneIndex();
    uint act_q = act_flag | WaveReadLaneAt(act_flag, lane ^ 1u);
    act_q |= WaveReadLaneAt(act_q, lane ^ 2u);
    uint mask_q = mask_bits | WaveReadLaneAt(mask_bits, lane ^ 1u);
    mask_q |= WaveReadLaneAt(mask_q, lane ^ 2u);

    if (act_q != 0u && q_loc == 0u)
    {
        RWTexture2D<float4> uav_t1_32 = ResourceDescriptorHeap[min(table_slot(t1_base, 32u), NULL_SLOT)];
        uav_t1_32[px >> 1u] = asfloat(mask_q).xxxx;
    }

    if (!active)
        return;

    // -------------------------------------------------------------------------
    // Final normal selection, clip-plane dither test, anisotropy & UAV stores
    // -------------------------------------------------------------------------
    bool bit2_adj = ((m_flags_adj >> 2u) & 1u) != 0u;
    bool state_is_0 = (state_4405 == 0);

    float3 n_w = n_main;
    float  spec_w = (((m_flags_adj >> 13u) & 1u) != 0u) ? coat_val : spec_final;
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

    float rough_out = saturate(c5504_416.x + spec_w);
    if (state_4405 == 3 && rough_final < 0.5f)
    {
        rough_out = saturate(asfloat(0x3F68BA2Eu) * (asfloat(0x3DCCCCCDu) + rough_out));
    }

    float4 c5504_736 = asfloat(cb_t0_5504.Load4(min(cb_t0_5504_base + 736u, MAX_BYTE)));
    float2 cs_ab = st3_is_2 ? c5504_736.zw : c5504_736.xy;
    float  coat_s = saturate(mad(cs_ab.x, rough_out, cs_ab.y));

    float4 c5504_304;
    if (state_4405 == 3)
        c5504_304 = asfloat(cb_t0_5504.Load4(min(cb_t0_5504_base + 192u, MAX_BYTE)));
    else
        c5504_304 = asfloat(cb_t0_5504.Load4(min(cb_t0_5504_base + 304u, MAX_BYTE)));

    uint c5504_496_w = cb_t0_5504.Load4(min(cb_t0_5504_base + 496u, MAX_BYTE)).w;
    bool reject_6369 = true;
    if (c5504_496_w != 0u)
    {
        if ((m_flags_adj & 1024u) != 0u)
        {
            reject_6369 = false;
        }
        else if (((m_flags_adj & 128u) == 0u) && (state_4405 != 1))
        {
            uint c5504_688_z = cb_t0_5504.Load4(min(cb_t0_5504_base + 688u, MAX_BYTE)).z;
            if (c5504_688_z != 0u)
            {
                bool cond_4907 = (st3 == 3u) || ((st3 == 4u) && (((m_flags_adj >> 4u) & 1u) != 0u) && (rough_out > 0.0f));
                if (!cond_4907)
                {
                    if (bitmask_1952_hit)
                    {
                        Texture2D<float4> tex_4064 = ResourceDescriptorHeap[min(table_slot(t0_base, 4064u), NULL_SLOT)];
                        uint2 tex4064_dim = shifted_load2(cb_t0_768, cb_t0_768_base, 900u);
                        uint2 px_4064 = uint2(min(tex4064_dim.x - 1u, px.x), min(tex4064_dim.y - 1u, px.y >> 4u));
                        bool bitmask_4064_hit = (asuint(tex_4064.Load(int3(px_4064, 0)).x) & y_bit16) != 0u;
                        if (bitmask_4064_hit)
                        {
                            reject_6369 = test_clip_planes_block(
                                cb_t1_0, cb_t1_0_base, cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
                                st3, bit3_1728, depth_f, fpx_2x, fpx_half,
                                view_dir, n_w, c5504_304, coat_s, rough_out);
                        }
                    }
                    else
                    {
                        reject_6369 = test_clip_planes_block(
                            cb_t1_0, cb_t1_0_base, cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
                            st3, bit3_1728, depth_f, fpx_2x, fpx_half,
                            view_dir, n_w, c5504_304, coat_s, rough_out);
                    }
                }
            }
            else
            {
                reject_6369 = test_clip_planes_block(
                    cb_t1_0, cb_t1_0_base, cb_t0_768, cb_t0_768_base, cb_t0_5504, cb_t0_5504_base,
                    st3, bit3_1728, depth_f, fpx_2x, fpx_half,
                    view_dir, n_w, c5504_304, coat_s, rough_out);
            }
        }
    }

    float3 n_out = n_w;
    if (reject_6369 && bit2_adj && state_is_0)
    {
        float3 F_vec = (aniso < 0.0f) ? T_vec : B_vec;
        float3 C_vec = cross(F_vec, view_dir);
        float3 G_vec = cross(C_vec, F_vec);
        float  r_sq  = rough_out * rough_out;
        float  k_an  = saturate(5.0f * (r_sq * r_sq)) * abs(aniso);
        n_out = normalize_safe(lerp(n_w, G_vec, k_an));
    }

    uint2 oct_n1 = oct_encode_12(n_out);
    uint  p_n1   = (oct_n1.y << 12u) | oct_n1.x;
    RWTexture2D<float4> uav_t1_96 = ResourceDescriptorHeap[min(table_slot(t1_base, 96u), NULL_SLOT)];
    uav_t1_96[px] = float4(
        float(p_n1 & 255u)         * asfloat(0x3B808081u),
        float((p_n1 >> 8u) & 255u) * asfloat(0x3B808081u),
        float((p_n1 >> 16u) & 255u)* asfloat(0x3B808081u),
        rough_out);

    bool blend_bent = (!bit7_zero) && st3_is_5;
    float3 n2_final = blend_bent
        ? normalize_safe(mad(asfloat(0x3F7D70A4u), n_main, n_bent2_out))
        : n_bent_sel;

    uint2 oct_n2 = oct_encode_12(n2_final);
    uint  p_n2   = (oct_n2.y << 12u) | oct_n2.x;
    uint  spec_a = uint(spec_final * 127.0f) | (m_flags_adj & 128u);
    RWTexture2D<float4> uav_t1_160 = ResourceDescriptorHeap[min(table_slot(t1_base, 160u), NULL_SLOT)];
    uav_t1_160[px] = float4(
        float(p_n2 & 255u)          * asfloat(0x3B808081u),
        float((p_n2 >> 8u) & 255u)  * asfloat(0x3B808081u),
        float((p_n2 >> 16u) & 255u) * asfloat(0x3B808081u),
        float(spec_a)               * asfloat(0x3B808081u));

    // -------------------------------------------------------------------------
    // Final classification flags dword -> uav_t1_192[px]
    // -------------------------------------------------------------------------
    int s6672 = -1;
    if (rcoat_pos)
    {
        float t1 = saturate(5.0f * r_coat_mask);
        if ((noise_4352 < t1) || bit10_adj)
        {
            s6672 = (st3_is_2 && rcoat_pos) ? 3 : 0;
        }
    }

    if (((m_flags_adj & 1025u) == 1u) && (spec_scaled_pos > 0.0f))
    {
        float t2 = saturate(spec_scaled_pos * 2.0f);
        if (noise_4352 < t2)
        {
            if (st3_is_2 && rcoat_pos)
                s6672 = 2;
            else if (s6672 == -1)
                s6672 = 0;
            else
                s6672 = 2;
        }
    }

    bool any_6674 = (s6672 != -1) ||
        (bit3_adj && (tint_scaled.r > 0.0f || tint_scaled.g > 0.0f || tint_scaled.b > 0.0f));

    uint base_192 = (uint(state_4405) << 4u) | (any_6674 ? 8u : 0u);
    uint final_192 = base_192 | 4u;
    if (!reject_6369)
    {
        float max_alb = max(alb_out.r, max(alb_out.g, alb_out.b));
        float val_6705 = saturate(asfloat(0x402CF915u) * (max_alb - asfloat(0x3DA3D70Au)));
        uint sel_id = (state_is_0 && bit2_adj) ? ((mode_flag != 1u) ? mat_id : 30u) : 0u;
        uint low2 = (sel_id == 30u || sel_id == 2u) ? 2u : ((sel_id == 13u) ? 3u : 1u);
        final_192 = base_192 | low2;
        if ((uint(state_4405 - 1) > 1u) && (rough_out < asfloat(0x3D4CCCCDu)) && (val_6705 == 1.0f))
        {
            final_192 |= 128u;
        }
    }

    uav_t1_192[px] = asfloat(final_192).xxxx;
}
