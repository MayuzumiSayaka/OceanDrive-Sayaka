// c7feccae4e01e454, compute: Volumetric cloud raymarcher, aerial perspective & froxel injection.
// [numthreads(8, 4, 1)], 0 LDS, 0 barriers.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].w = group-base x)
// - s0..s5 space0: immediate SamplerState
// - s6 space0: immediate SamplerComparisonState
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);
SamplerState s5 : register(s5, space0);
SamplerComparisonState s6 : register(s6, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint NULL_SLOT        = 999999u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

static const uint kRodata[78] = {
    0x00000000u, 0x00000002u, 0x00000001u, 0x00000003u,
    0x00000000u, 0x00000000u, 0x00000000u, 0x3f000000u,
    0x00000000u, 0x00000000u, 0x00000000u, 0x3f000000u,
    0x00000000u, 0x00000000u, 0x00000000u, 0x3f000000u,
    0x3f000000u, 0x3f000000u, 0x00000000u, 0x3f000000u,
    0x00000000u, 0x3f000000u, 0x00000000u, 0x3f000000u,
    0x3f000000u, 0x3f000000u, 0x3f000000u, 0x3f000000u,
    0x00000000u, 0x00000000u, 0x00000000u, 0xbf810000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u, 0xbf9f0000u,
    0xbf9f0000u, 0xbf9f0000u
};

uint table_slot(uint base, uint off)
{
    return table_lists.Load(base + off);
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

float med3(float a, float b, float c)
{
    return max(min(a, b), min(max(a, b), c));
}

float cascade_bound_dist(float3 proj, bool check_z)
{
    float d = max(abs(proj.x), abs(proj.y));
    if (check_z)
        d = max(asfloat(0x40A00001u) * max(0.0f, abs(proj.z - 0.5f) + asfloat(0xBECCCCCDu)), d);
    return d;
}

void select_cascade(
    float3 p_light,
    float3 sc0, float3 b0,
    float3 sc1, float3 b1,
    float3 sc2, float3 b2,
    float3 sc3, float3 b3,
    float limit,
    bool check_z,
    bool cascade0_enabled,
    out int out_idx,
    out float3 out_proj,
    out float out_bound)
{
    float3 p0 = mad(sc0, p_light, b0);
    float d0 = cascade_bound_dist(p0, check_z);
    uint mask = (d0 < limit && cascade0_enabled) ? 9u : 8u;

    float3 p1 = mad(sc1, p_light, b1);
    float d1 = cascade_bound_dist(p1, check_z);
    if (d1 < limit) mask |= 2u;

    float3 p2 = mad(sc2, p_light, b2);
    float d2 = cascade_bound_dist(p2, check_z);
    if (d2 < limit) mask |= 4u;

    float3 p3 = mad(sc3, p_light, b3);
    float d3 = cascade_bound_dist(p3, check_z);

    int idx = (int)firstbitlow(mask);
    out_idx = idx;
    if (idx == 1)
    {
        out_proj = p1;
        out_bound = d1;
    }
    else if (idx == 2)
    {
        out_proj = p2;
        out_bound = d2;
    }
    else if (idx == 3)
    {
        out_proj = p3;
        out_bound = d3;
    }
    else
    {
        out_proj = p0;
        out_bound = d0;
    }
}

void eval_cascade_at(
    int idx,
    float3 p_light,
    float3 sc0, float3 b0,
    float3 sc1, float3 b1,
    float3 sc2, float3 b2,
    float3 sc3, float3 b3,
    bool check_z,
    out float3 out_proj,
    out float out_bound)
{
    if (idx == 1)
        out_proj = mad(sc1, p_light, b1);
    else if (idx == 2)
        out_proj = mad(sc2, p_light, b2);
    else if (idx == 3)
        out_proj = mad(sc3, p_light, b3);
    else
        out_proj = mad(sc0, p_light, b0);
    out_bound = cascade_bound_dist(out_proj, check_z);
}

float2 cascade_uv(float3 proj, int cascade_idx)
{
    return float2(proj.x + 0.5f, 0.25f * (float(cascade_idx) + 0.5f + proj.y));
}

[numthreads(8, 4, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;
    uint g = group.x + ud[1].w;

    // Hoist primary CBVs & table entries
    uint e_t0_404 = table_slot(t0_base, 404u);
    ByteAddressBuffer cb_t0_404 = cbv_view(e_t0_404);
    uint b_t0_404 = cbv_base(e_t0_404);

    uint e_t1_8 = table_slot(t1_base, 8u);
    ByteAddressBuffer cb_t1_8 = cbv_view(e_t1_8);
    uint b_t1_8 = cbv_shifted_base(e_t1_8);

    uint e_t0_36 = table_slot(t0_base, 36u);
    ByteAddressBuffer cb_t0_36 = cbv_view(e_t0_36);
    uint b_t0_36 = cbv_shifted_base(e_t0_36);

    uint e_t1_80 = table_slot(t1_base, 80u);
    ByteAddressBuffer cb_t1_80 = cbv_view(e_t1_80);
    uint b_t1_80 = cbv_base(e_t1_80);

    uint e_t0_32 = table_slot(t0_base, 32u);
    ByteAddressBuffer cb_t0_32 = cbv_view(e_t0_32);
    uint b_t0_32 = cbv_shifted_base(e_t0_32);

    uint e_t0_396 = table_slot(t0_base, 396u);
    ByteAddressBuffer cb_t0_396 = cbv_view(e_t0_396);
    uint b_t0_396 = cbv_base(e_t0_396);

    uint e_t0_400 = table_slot(t0_base, 400u);
    ByteAddressBuffer cb_t0_400 = cbv_view(e_t0_400);
    uint b_t0_400 = cbv_base(e_t0_400);

    uint e_t0_24 = table_slot(t0_base, 24u);
    ByteAddressBuffer cb_t0_24 = cbv_view(e_t0_24);
    uint b_t0_24 = cbv_shifted_base(e_t0_24);

    Buffer<float4> buf_tiles          = ResourceDescriptorHeap[min(table_slot(t1_base, 4u), NULL_SLOT)];
    Texture2D<float4> tex_t1_20       = ResourceDescriptorHeap[min(table_slot(t1_base, 20u), NULL_SLOT)];
    Texture2D<float4> tex_t0_284      = ResourceDescriptorHeap[min(table_slot(t0_base, 284u), NULL_SLOT)];
    Texture2D<float4> tex_t1_16       = ResourceDescriptorHeap[min(table_slot(t1_base, 16u), NULL_SLOT)];
    Texture2DArray<float4> tex_t0_300 = ResourceDescriptorHeap[min(table_slot(t0_base, 300u), NULL_SLOT)];
    Texture2D<float4> tex_t1_24       = ResourceDescriptorHeap[min(table_slot(t1_base, 24u), NULL_SLOT)];
    Texture2D<float4> tex_t1_32       = ResourceDescriptorHeap[min(table_slot(t1_base, 32u), NULL_SLOT)];

    RWTexture3D<float4> uav_t1_44     = ResourceDescriptorHeap[min(table_slot(t1_base, 44u), NULL_SLOT)];
    RWTexture3D<float4> uav_t1_48     = ResourceDescriptorHeap[min(table_slot(t1_base, 48u), NULL_SLOT)];

    // Tile coordinates & checkerboard pixel
    uint tile = asuint(buf_tiles[min(g, MAX_ELEMENT)].x);
    uint2 px = uint2(((tile << 3u) & 2040u) + tid.x, (((tile >> 8u) & 255u) << 2u) + tid.y);
    uint2 froxel_xy = px / 3u;
    uint2 block_xy = froxel_xy * 3u;

    float2 sample_info = tex_t1_20.Load(int3(px, 0)).xy;
    uint cb_idx = uint(sample_info.x);
    float depth_px = sample_info.y;

    // 3x3 depth dilation for froxel volume injection leader
    float d00 = max(0.0f, tex_t1_20.Load(int3(block_xy + uint2(0u, 0u), 0)).y);
    float d10 = max(d00,  tex_t1_20.Load(int3(block_xy + uint2(1u, 0u), 0)).y);
    float d20 = max(d10,  tex_t1_20.Load(int3(block_xy + uint2(2u, 0u), 0)).y);
    float d01 = max(d20,  tex_t1_20.Load(int3(block_xy + uint2(0u, 1u), 0)).y);
    float d11 = max(d01,  tex_t1_20.Load(int3(block_xy + uint2(1u, 1u), 0)).y);
    float d21 = max(d11,  tex_t1_20.Load(int3(block_xy + uint2(2u, 1u), 0)).y);
    float d02 = max(d21,  tex_t1_20.Load(int3(block_xy + uint2(0u, 2u), 0)).y);
    float d12 = max(d02,  tex_t1_20.Load(int3(block_xy + uint2(1u, 2u), 0)).y);
    float max_block_depth = max(d12, tex_t1_20.Load(int3(block_xy + uint2(2u, 2u), 0)).y);
    bool is_froxel_leader = (depth_px == max_block_depth);

    uint full_x = ((cb_idx == 1u) || (cb_idx == 2u)) ? ((px.x << 1u) | 1u) : (px.x << 1u);
    uint full_y = ((cb_idx == 2u) || (cb_idx == 3u)) ? ((px.y << 1u) | 1u) : (px.y << 1u);

    float2 inv_res = asfloat(cb_t0_404.Load4(min(b_t0_404 + 432u, MAX_BYTE)).xy);
    float2 uv = (float2(full_x, full_y) + 0.5f) * inv_res;
    float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f));

    // Tile mask lookup
    float2 tile_scale = asfloat(shifted_load2(cb_t1_8, b_t1_8, 68u));
    uint2 tile_dims_m1 = shifted_load2(cb_t0_36, b_t0_36, 900u) - 1u;
    uint mask_tx = min(uint(uv.x * tile_scale.x), tile_dims_m1.x);
    uint mask_ty_raw = uint(uv.y * tile_scale.y);
    uint mask_ty = min(mask_ty_raw >> 4u, tile_dims_m1.y);
    uint mask_word = asuint(tex_t0_284.Load(int3(mask_tx, mask_ty, 0)).x);
    bool has_mask_bit = (mask_word & (1u << (mask_ty_raw & 15u))) != 0u;

    // Camera ray (unnormalized)
    float4 ray_c16 = asfloat(shifted_load4(cb_t1_8, b_t1_8, 16u));
    float ray_c32 = asfloat(shifted_load(cb_t1_8, b_t1_8, 32u));
    float ray_c36 = asfloat(shifted_load(cb_t1_8, b_t1_8, 36u));
    float ray_c40 = asfloat(shifted_load(cb_t1_8, b_t1_8, 40u));
    float ray_c44 = asfloat(shifted_load(cb_t1_8, b_t1_8, 44u));
    float ray_c48 = asfloat(shifted_load(cb_t1_8, b_t1_8, 48u));

    float3 ray_dir_raw = float3(
        mad(ray_c16.x, ndc.x, mad(ndc.y, ray_c16.y, ray_c16.z)),
        mad(ray_c16.w, ndc.x, mad(ndc.y, ray_c32,   ray_c36)),
        mad(ray_c40,   ndc.x, mad(ndc.y, ray_c44,   ray_c48)));

    float t_gather = 0.0f;
    if (has_mask_bit)
    {
        float4 g4 = tex_t1_16.Gather(s0, uv);
        float min_g = min(min(g4.x, g4.y), min(g4.z, g4.w));
        if (min_g > 0.0f)
        {
            float2 c8 = asfloat(shifted_load2(cb_t1_8, b_t1_8, 8u));
            t_gather = max(0.0f, c8.x / ((c8.y + 1.0f) - min_g));
        }
    }

    float ray_len2 = dot(ray_dir_raw, ray_dir_raw);
    float ray_len2_4 = 4.0f * ray_len2;
    bool zero_ray = (ray_len2 == 0.0f);
    float inv_2a = 1.0f / (ray_len2 + ray_len2);

    float3 cam_pos = asfloat(cb_t1_80.Load4(min(b_t1_80 + 192u, MAX_BYTE)).xyz);
    float4 c32_592 = asfloat(shifted_load4(cb_t0_32, b_t0_32, 592u));
    float3 c404_992 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 992u, MAX_BYTE)).xyz);
    float4 c404_2320 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2320u, MAX_BYTE)));
    float4 c396_32 = asfloat(cb_t0_396.Load4(min(b_t0_396 + 32u, MAX_BYTE)));
    float cb_t1_8_56 = asfloat(shifted_load(cb_t1_8, b_t1_8, 56u));

    // Inner sphere intersection
    float3 rel0 = float3(-cam_pos.x - c32_592.z, -cam_pos.y - c32_592.w, c404_2320.z - cam_pos.z);
    float r0 = c404_992.y + c404_2320.z;
    float b0 = 2.0f * dot(rel0, ray_dir_raw);
    float c0 = dot(rel0, rel0) - r0 * r0;
    float disc0 = mad(b0, b0, -(c0 * ray_len2_4));
    bool hit0 = !zero_ray && (disc0 >= 0.0f);
    float s0_sqrt = sqrt(disc0);
    float t0_near = hit0 ? ((-b0 - s0_sqrt) * inv_2a) : -1.0f;
    float t0_far  = hit0 ? ((s0_sqrt - b0) * inv_2a)  : -1.0f;

    // Outer atmosphere sphere intersection (km)
    float3 cam_neg_km = asfloat(0x3A83126Fu) * (-cam_pos);
    float3 rel1 = float3(cam_neg_km.x - c396_32.y, cam_neg_km.y - c396_32.z, (cam_neg_km.z - c396_32.w) + c396_32.x);
    float b1 = 2.0f * dot(rel1, ray_dir_raw);
    float c1 = dot(rel1, rel1) - c396_32.x * c396_32.x;
    float disc1 = mad(b1, b1, -(c1 * ray_len2_4));
    bool hit1 = !zero_ray && (disc1 >= 0.0f);
    float s1_sqrt = sqrt(disc1);
    float inv_2a_km = hit1 ? inv_2a : -1000.0f;
    float t1_far_km  = hit1 ? ((s1_sqrt - b1) * inv_2a_km)  : (c1 * ray_len2_4);
    float t1_near_km = hit1 ? ((-b1 - s1_sqrt) * inv_2a_km) : disc1;
    float t1_far  = hit1 ? (1000.0f * t1_far_km)  : -1000.0f;
    float t1_near = hit1 ? (1000.0f * t1_near_km) : -1000.0f;

    float t_hit;
    bool use_t0 = true;
    if (t1_far > 0.0f && t1_near <= 0.0f)
    {
        if (cb_t1_8_56 < depth_px)
        {
            t_hit = min(min(depth_px, t1_near), t1_far);
            use_t0 = false;
        }
        else
        {
            t_hit = t1_far_km;
        }
    }
    if (use_t0)
    {
        bool any_t0 = (t0_near > 0.0f) || (t0_far > 0.0f);
        t_hit = any_t0 ? min(depth_px, max(t0_near, t0_far)) : 0.0f;
    }

    // Blue noise + temporal jitter & cloud mask
    float2 c400_zw = asfloat(cb_t0_400.Load4(min(b_t0_400, MAX_BYTE)).zw);
    float frame_f = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1200u, MAX_BYTE)).x);
    float blue_noise = tex_t0_300.Load(int4(full_x & 63u, full_y & 63u, 0u, 0)).x;
    uint code_idx = min(uint(int(frame_f)) & 0x3FFFFFFFu, 77u);
    float dither_offset = float(asint(kRodata[code_idx]));
    float depth_t1_24 = tex_t1_24.Load(int3(uint(c400_zw.x * uv.x), uint(c400_zw.y * uv.y), 0)).x;

    float2 c404_2048_zw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2048u, MAX_BYTE)).zw);
    float t_end = min(c404_2048_zw.x, t_hit);
    uint flags_2400 = cb_t0_404.Load4(min(b_t0_404 + 2400u, MAX_BYTE)).w;
    uint flag_512 = (flags_2400 >> 9u) & 1u;

    float jitter = frac(mad(0.25f, dither_offset, blue_noise));
    if (jitter >= 1.0f) jitter = asfloat(0x3F7FFFFFu);

    int stencil_val = -1;
    uint stencil_flag = flag_512;
    if ((flags_2400 & 512u) != 0u)
    {
        stencil_val = asint(tex_t1_32.Load(int3(px, 0)).x);
        stencil_flag = flag_512 & ((stencil_val != -1) ? 1u : 0u);
    }

    float2 c404_1040_zw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1040u, MAX_BYTE)).zw);
    float thresh = c404_1040_zw.x;
    float c404_1040_w = c404_1040_zw.y;

    float2 c32_576_info = float2(asfloat(shifted_load(cb_t0_32, b_t0_32, 576u)), ray_c16.y);

    // March accumulators (default values when march is skipped)
    float3 inscatter = float3(0.0f, 0.0f, 0.0f);
    float froxel_max_ext = 0.0f;
    float accum_weight = 0.0f;
    float accum_weighted_t = 0.0f;
    float3 frozen_inscatter = float3(0.0f, 0.0f, 0.0f);
    float t_weighted_trans = t_gather;
    float3 transmittance = float3(1.0f, 1.0f, 1.0f);
    uint frozen_flag = 0u;
    float shadow_state = 0.0f;
    float3 frozen_trans = float3(1.0f, 1.0f, 1.0f);
    float t_last = t_gather;
    float sample_count = 0.0f;
    float t_froxel_end = 0.0f;

    // Hoist constants needed both in loop and post-loop
    float2 c404_2576_xy = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2576u, MAX_BYTE)).xy);
    float c24_8 = asfloat(shifted_load(cb_t0_24, b_t0_24, 8u));

    if (thresh < 1.0f && t_gather <= t_end)
    {
        // Hoist loop-invariant CBVs and texture handles
        uint e_t1_76 = table_slot(t1_base, 76u);
        ByteAddressBuffer cb_t1_76 = cbv_view(e_t1_76);
        uint b_t1_76 = cbv_base(e_t1_76);

        uint e_t1_0 = table_slot(t1_base, 0u);
        ByteAddressBuffer cb_t1_0 = cbv_view(e_t1_0);
        uint b_t1_0 = cbv_shifted_base(e_t1_0);

        uint e_t0_44 = table_slot(t0_base, 44u);
        ByteAddressBuffer cb_t0_44 = cbv_view(e_t0_44);
        uint b_t0_44 = cbv_shifted_base(e_t0_44);

        Texture2D<float4> tex_t0_136 = ResourceDescriptorHeap[min(table_slot(t0_base, 136u), NULL_SLOT)];
        Texture3D<float4> tex_t0_348 = ResourceDescriptorHeap[min(table_slot(t0_base, 348u), NULL_SLOT)];
        Texture3D<float4> tex_t0_160 = ResourceDescriptorHeap[min(table_slot(t0_base, 160u), NULL_SLOT)];
        Texture3D<float4> tex_t0_320 = ResourceDescriptorHeap[min(table_slot(t0_base, 320u), NULL_SLOT)];
        Texture3D<float4> tex_t0_368 = ResourceDescriptorHeap[min(table_slot(t0_base, 368u), NULL_SLOT)];
        Texture3D<float4> tex_t0_332 = ResourceDescriptorHeap[min(table_slot(t0_base, 332u), NULL_SLOT)];
        Texture3D<float4> tex_t0_96  = ResourceDescriptorHeap[min(table_slot(t0_base, 96u),  NULL_SLOT)];
        Texture2D<float4> tex_t0_100 = ResourceDescriptorHeap[min(table_slot(t0_base, 100u), NULL_SLOT)];
        Texture3D<float4> tex_t0_172 = ResourceDescriptorHeap[min(table_slot(t0_base, 172u), NULL_SLOT)];
        Texture2D<float4> tex_t0_256 = ResourceDescriptorHeap[min(table_slot(t0_base, 256u), NULL_SLOT)];
        Texture2D<float4> tex_t0_200 = ResourceDescriptorHeap[min(table_slot(t0_base, 200u), NULL_SLOT)];
        Texture2D<float4> tex_t0_168 = ResourceDescriptorHeap[min(table_slot(t0_base, 168u), NULL_SLOT)];
        Texture2D<float4> tex_t0_80  = ResourceDescriptorHeap[min(table_slot(t0_base, 80u),  NULL_SLOT)];
        Texture2D<float4> tex_t0_268 = ResourceDescriptorHeap[min(table_slot(t0_base, 268u), NULL_SLOT)];
        Texture2DArray<float4> tex_t0_124 = ResourceDescriptorHeap[min(table_slot(t0_base, 124u), NULL_SLOT)];
        Texture2DArray<float4> tex_t0_144 = ResourceDescriptorHeap[min(table_slot(t0_base, 144u), NULL_SLOT)];
        Texture1D<float4> tex_t0_356 = ResourceDescriptorHeap[min(table_slot(t0_base, 356u), NULL_SLOT)];
        Texture3D<float4> tex_t0_316 = ResourceDescriptorHeap[min(table_slot(t0_base, 316u), NULL_SLOT)];
        Texture2D<float4> tex_t0_264 = ResourceDescriptorHeap[min(table_slot(t0_base, 264u), NULL_SLOT)];
        Texture3D<float4> tex_t0_140 = ResourceDescriptorHeap[min(table_slot(t0_base, 140u), NULL_SLOT)];
        Texture3D<float4> tex_t0_212 = ResourceDescriptorHeap[min(table_slot(t0_base, 212u), NULL_SLOT)];

        // Ray direction normalized & phase functions
        float3 dir_norm = rsqrt(ray_len2) * ray_dir_raw;
        float2 c404_1136 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1136u, MAX_BYTE)).xy);
        float3 sun_dir = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1168u, MAX_BYTE)).xyz);
        float3 c404_2448 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2448u, MAX_BYTE)).xyz);
        float4 c404_2560 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2560u, MAX_BYTE)));
        float  c396_96_w = asfloat(cb_t0_396.Load4(min(b_t0_396 + 96u, MAX_BYTE)).w);

        float mu = med3(dot(sun_dir, dir_norm), -1.0f, 1.0f);
        float abs_mu = abs(mu);
        float acos_poly = mad(abs_mu, mad(abs_mu, mad(abs_mu, asfloat(0xBC996E30u), asfloat(0x3D981627u)), asfloat(0xBE593484u)), asfloat(0x3FC90DA4u));
        float acos_pos = sqrt(1.0f - abs_mu) * acos_poly;
        float acos_neg = mad(-sqrt(1.0f - abs_mu), acos_poly, asfloat(0x40490FDBu));
        float angle_neg = (mu > 0.0f) ? acos_neg : acos_pos;

        float3 sky_lut = tex_t0_136.SampleLevel(s0, (mu > 0.0f) ? 0.4375f : 0.5625f, saturate(asfloat(0x403758B4u) * acos_pos), 0.0f).xyz;
        float3 sky_col = ((mu > 0.0f) ? c404_1136.x : c404_1136.y) * sky_lut;

        float g0 = c404_2560.x;
        float g1 = c396_96_w;
        float g0_2 = g0 * g0;
        float g1_2 = g1 * g1;
        float one_plus_mu2 = mad(mu, mu, 1.0f);
        float two_mu = mu + mu;
        float phase_hg0 = (asfloat(0x3DA2F983u) * (1.0f - g0_2)) / exp2(1.5f * log2(mad(g0, -two_mu, 1.0f + g0_2)));
        float phase_ray = c404_2560.y * phase_hg0;
        float phase_hg1_base = asfloat(0x3D747645u) * one_plus_mu2;
        float phase_hg1 = (((asfloat(0x3DF47645u) * (1.0f - g1_2)) / (2.0f + g1_2)) * one_plus_mu2) / exp2(1.5f * log2(mad(-two_mu, g1, 1.0f + g1_2)));
        float mie_lut_v = saturate(asfloat(0x3FF47645u) * (asfloat(0xBF060A92u) + angle_neg));

        float r_earth_km = c396_32.x;
        float r_cloud_top_km = r_earth_km + asfloat(0x3D4CCCCDu);
        float c396_80_x = asfloat(cb_t0_396.Load4(min(b_t0_396 + 80u, MAX_BYTE)).x);
        float4 c396_176 = asfloat(cb_t0_396.Load4(min(b_t0_396 + 176u, MAX_BYTE)));
        float2 c396_192 = asfloat(cb_t0_396.Load4(min(b_t0_396 + 192u, MAX_BYTE)).xy);
        float3 c396_224 = asfloat(cb_t0_396.Load4(min(b_t0_396 + 224u, MAX_BYTE)).xyz);
        float c036_1756 = asfloat(shifted_load(cb_t0_36, b_t0_36, 1756u));
        float2 c404_1152 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1152u, MAX_BYTE)).xy);
        float4 c404_2592 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2592u, MAX_BYTE)));
        float c404_1968_w = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1968u, MAX_BYTE)).w);
        float2 c404_2624 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2624u, MAX_BYTE)).xy);
        float3 c404_2032 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2032u, MAX_BYTE)).xyz);
        float c404_2640_z = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2640u, MAX_BYTE)).z);
        float2 c404_528 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 528u, MAX_BYTE)).xy);
        float2 c404_544 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 544u, MAX_BYTE)).xy);
        float c404_2672_w = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2672u, MAX_BYTE)).w);
        float c404_2864_x = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2864u, MAX_BYTE)).x);
        float3 c404_624 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 624u, MAX_BYTE)).xyz);
        float2 c404_720 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 720u, MAX_BYTE)).xy);
        float3 c404_816 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 816u, MAX_BYTE)).xyz);
        float3 c404_912 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 912u, MAX_BYTE)).xyz);
        float4 c404_496 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 496u, MAX_BYTE)));
        float4 c404_512 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 512u, MAX_BYTE)));
        float2 c404_480_zw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 480u, MAX_BYTE)).zw);
        int code_base_idx = asint(c404_496.z) * 3;
        float4 c1_76_528 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 528u, MAX_BYTE)));
        float4 c1_76_544 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 544u, MAX_BYTE)));
        float4 c1_76_560 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 560u, MAX_BYTE)));
        float2 c404_1088_yz = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1088u, MAX_BYTE)).yz);
        float2 c404_2960_zw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2960u, MAX_BYTE)).zw);
        uint c1_76_48_w = cb_t1_76.Load4(min(b_t1_76 + 48u, MAX_BYTE)).w;

        // Shadow cascade matrices
        float3 sh_world_off = asfloat(shifted_load3(cb_t1_0, b_t1_0, 272u));
        float sh_c404_2848_y = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2848u, MAX_BYTE)).y);
        float3 sh_c0 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 0u,   MAX_BYTE)).xyz);
        float3 sh_c1 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 16u,  MAX_BYTE)).xyz);
        float  sh_368_z = asfloat(cb_t1_76.Load4(min(b_t1_76 + 368u, MAX_BYTE)).z);
        float3 sh_c2 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 32u,  MAX_BYTE)).xyz);
        bool   sh_check_z = (cb_t1_76.Load4(min(b_t1_76 + 448u, MAX_BYTE)).y != 0.0f);
        float3 sh_b0 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 208u, MAX_BYTE)).xyz);
        float3 sh_b1 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 224u, MAX_BYTE)).xyz);
        float3 sh_b2 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 240u, MAX_BYTE)).xyz);
        float3 sh_b3 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 256u, MAX_BYTE)).xyz);
        float3 sh_s0 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 144u, MAX_BYTE)).xyz);
        float3 sh_s1 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 160u, MAX_BYTE)).xyz);
        float3 sh_s2 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 176u, MAX_BYTE)).xyz);
        float3 sh_s3 = asfloat(cb_t1_76.Load4(min(b_t1_76 + 192u, MAX_BYTE)).xyz);
        bool sh_cascade0_enabled = (shifted_load(cb_t0_36, b_t0_36, 1324u) == 0x3F800000u);

        float2 c32_1024 = asfloat(shifted_load2(cb_t0_32, b_t0_32, 1024u));
        float3 c32_1996 = asfloat(shifted_load3(cb_t0_32, b_t0_32, 1996u));
        float c404_2144_w = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2144u, MAX_BYTE)).w);
        float c24_0 = asfloat(shifted_load(cb_t0_24, b_t0_24, 0u));
        float3 c44_144 = asfloat(shifted_load3(cb_t0_44, b_t0_44, 144u));
        float  c44_240 = asfloat(shifted_load(cb_t0_44, b_t0_44, 240u));
        float c32_1012 = float(shifted_load(cb_t0_32, b_t0_32, 1012u));
        float3 c404_1104 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 1104u, MAX_BYTE)).xyz);
        float2 c404_2368_zw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2368u, MAX_BYTE)).zw);
        float  c404_2576_z = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2576u, MAX_BYTE)).z);
        float3 c404_2176 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2176u, MAX_BYTE)).xyz);
        float  c404_2208_z = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2208u, MAX_BYTE)).z);
        float4 c404_2224 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2224u, MAX_BYTE)));
        float4 c404_2240 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2240u, MAX_BYTE)));
        float3 c404_2192_yzw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2192u, MAX_BYTE)).yzw);
        float4 c404_2256 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2256u, MAX_BYTE)));
        float3 c404_2880_yzw = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2880u, MAX_BYTE)).yzw);
        float c036_1224 = asfloat(shifted_load(cb_t0_36, b_t0_36, 1224u));
        float4 c404_2464 = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2464u, MAX_BYTE)));
        uint3 c404_2480_xyz = cb_t0_404.Load4(min(b_t0_404 + 2480u, MAX_BYTE)).xyz;
        float c404_2480_w = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2480u, MAX_BYTE)).w);
        float c404_2496_z = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2496u, MAX_BYTE)).z);
        float c404_2512_x = asfloat(cb_t0_404.Load4(min(b_t0_404 + 2512u, MAX_BYTE)).x);

        float3 code_off0 = float3(
            asfloat(kRodata[min(uint(code_base_idx + 4), 77u)]),
            asfloat(kRodata[min(uint(code_base_idx + 5), 77u)]),
            asfloat(kRodata[min(uint(code_base_idx + 6), 77u)]));
        float3 code_off1 = float3(
            asfloat(kRodata[min(uint(code_base_idx + 7), 77u)]),
            asfloat(kRodata[min(uint(code_base_idx + 8), 77u)]),
            asfloat(kRodata[min(uint(code_base_idx + 9), 77u)]));

        float inv_step_max = 1.0f / c32_576_info.x;
        float froxel_log_scale = 68.0f * c32_592.x;
        float inv_froxel_dist = 1.0f / c404_1040_w;
        float inv_c2208_z = 1.0f / c404_2208_z;
        float inv_c1012 = 1.0f / c32_1012;
        float inv_c2672 = 1.0f / (asfloat(0x33D6BF95u) + c404_2672_w);

        float t_cur = t_gather;
        float step_size = 0.1f;
        float step_detail_acc = c404_2320.y;
        float t_prev = 0.0f;
        int step_idx = 0;

        while (true)
        {
            float dt = min(step_size, max(0.01f, t_end - t_cur));
            float t_mid = min(mad(dt, jitter, t_cur), t_end);
            float3 pos = mad(t_mid, ray_dir_raw, cam_pos);

            float3 rel_inner = float3(pos.x - c32_592.z, pos.y - c32_592.w, pos.z + c404_2320.z);
            float dist_inner = length(rel_inner);
            float inner_weight = saturate((dist_inner - c404_2320.z - c404_992.x) * c404_992.z);

            float3 pos_km = float3(asfloat(0x3A83126Fu) * pos.x, asfloat(0x3A83126Fu) * pos.y, mad(asfloat(0x3A83126Fu), pos.z, r_earth_km));
            float r_pos_km = length(pos_km);

            float3 pos_norm_km = pos_km;
            if (r_pos_km <= r_cloud_top_km)
            {
                float r_clamped = r_earth_km + med3(r_pos_km - r_earth_km, 0.05f, c396_80_x - r_earth_km);
                pos_norm_km = (r_clamped / r_pos_km) * pos_km;
            }

            float v_lut = sqrt(c404_2048_zw.y * t_mid);
            float dot_sun_pos = dot(sun_dir, pos_norm_km);

            float3 fog_s0 = tex_t0_348.SampleLevel(s1, float3(uv, v_lut), 0.0f).xyz;
            float3 fog_s1 = tex_t0_160.SampleLevel(s1, float3(uv, v_lut), 0.0f).xyz;
            float3 fog_s2 = tex_t0_320.SampleLevel(s1, float3(uv, v_lut), 0.0f).xyz;
            float3 fog_s3 = tex_t0_368.SampleLevel(s1, float3(uv, v_lut), 0.0f).xyz;
            float3 fog_s4 = tex_t0_332.SampleLevel(s1, float3(uv, v_lut), 0.0f).xyz;

            float3 p_perp = pos_norm_km - dot_sun_pos * sun_dir;
            float r_perp = length(p_perp);
            float sun_vis = max((dot_sun_pos > 0.0f) ? 1.0f : 0.0f, saturate((1.0f - r_earth_km) + r_perp));

            float alt_frac = saturate(c396_224.x * t_mid);
            float c_diff = c396_176.z - alt_frac;
            float c_prod = c396_176.w * c_diff;
            float horiz_term;
            if (c396_176.z > alt_frac)
                horiz_term = (c396_176.z * alt_frac) / (c_prod + alt_frac);
            else
                horiz_term = mad((1.0f - c396_176.z) * (alt_frac - 1.0f), 1.0f / ((asfloat(0x3F800008u) - alt_frac) - c_prod), 1.0f);

            float cloud_ht = saturate(mad(dist_inner, c396_224.y, c396_224.z));
            float scat_scale = asfloat(0x38D1B717u) * mad(c396_176.y - 1.0f, saturate(horiz_term), 1.0f);
            float fog_mix = mad(c396_192.y - c396_192.x, cloud_ht, c396_192.x);
            float density = scat_scale * fog_mix;

            float3 ray_inscatter = mad(fog_s1 * phase_hg1 + fog_s0 * phase_hg1_base, sun_vis, fog_s4);
            float3 ext_rgb = density * fog_s2;
            float max_ext_base = max(max(ext_rgb.x, ext_rgb.y), ext_rgb.z);
            float3 rad_rgb = density * fog_s3;
            float3 scatter_dir_base = (c404_2592.xyz * ray_inscatter) * density;
            float sky_trans = c404_1152.x * max_ext_base;

            // Terrain / volumetric shadow & cloud ray query
            float2 dither_vel = float2(0.0f, 0.0f);
            float3 shadow_occ = float3(0.0f, 0.0f, 0.0f);
            float3 shadow_scat = rad_rgb;
            float  shadow_occ_max = 0.0f;
            float3 sun_atten = float3(0.0f, 0.0f, 0.0f);
            float2 sun_atten_xy = float2(0.0f, 0.0f);
            float  sun_factor = 1.0f;

            if (c036_1756 > pos.z)
            {
                float c_weight = c404_1968_w * saturate(mad(t_mid, c404_2624.x, c404_2624.y));
                if (c_weight > 0.0f)
                {
                    float3 noise_uvw = mad(c404_2640_z, pos, c404_2032);
                    float2 n2 = tex_t0_96.SampleLevel(s2, noise_uvw, 0.0f).xy;
                    dither_vel = (n2 - 0.5f) * c_weight;
                }

                float3 pos_jit = pos + float3(dither_vel.x, dither_vel.y, dither_vel.x);
                float2 map_uv = float2(mad(c404_528.x, pos_jit.x, c404_544.x), mad(pos_jit.y, -c404_528.y, 1.0f - c404_544.y));
                float3 map_s = tex_t0_100.SampleLevel(s3, map_uv, 0.0f).xyz;
                float map_factor = saturate((map_s.x - pos_jit.z) * inv_c2672);

                if (t_cur > cb_t1_8_56)
                    shadow_state = (pos_jit.z < map_s.y && 0.0f < map_s.y) ? 1.0f : 0.0f;
                sun_factor = (pos.z < map_s.y - c404_2864_x) ? 0.0f : 1.0f;

                float sh_amt = map_factor * map_s.z;
                if (sh_amt > 0.0f)
                {
                    shadow_occ = c404_816 * sh_amt;
                    shadow_scat = mad(c404_912, sh_amt, rad_rgb);
                    shadow_occ_max = max(max(shadow_occ.x, shadow_occ.y), shadow_occ.z);
                    sun_atten = c404_624 * shadow_occ_max;
                    sun_atten_xy = c404_720 * shadow_occ_max;
                }
            }

            float total_occ = shadow_occ_max + max_ext_base;
            float total_sky_trans = mad(c404_1152.y, shadow_occ_max, sky_trans);
            float inv_occ = (total_occ > 0.0f) ? (1.0f / total_occ) : asfloat(0x3D4CCCCDu);
            float total_sky_norm = (total_occ > 0.0f) ? (total_sky_trans * inv_occ) : total_sky_trans;
            float occ_scale = (total_occ > 0.0f) ? (total_occ * inv_occ) : 1.0f;
            float sky_env_weight = (total_occ > 0.0f) ? ((c404_512.w * shadow_occ_max) * inv_occ) : (c404_512.w * shadow_occ_max);
            float3 sky_env_rgb = (total_occ > 0.0f) ? (sun_atten * inv_occ) : sun_atten;
            float2 sky_env_xy  = (total_occ > 0.0f) ? (sun_atten_xy * inv_occ) : sun_atten_xy;

            // 3D cloud transmittance / phase sample
            float c_fade = saturate(mad(c404_496.x, t_cur, c404_496.y));
            if (c_fade < 1.0f && sky_env_xy.x != 0.0f && sky_env_xy.y != 0.0f)
            {
                float inv_sky_y = 1.0f / sky_env_xy.y;
                float3 pos_scaled = float3(pos.x * c404_480_zw.x, pos.y * c404_480_zw.x, pos.z * c404_480_zw.y);
                float3 c404_512_d = c404_512.xyz * sky_env_weight;
                float3 d_min1 = (c404_496.w - 1.0f) * c404_512_d;
                float3 d_cur  = c404_496.w * c404_512_d;
                float3 uvw0 = mad(code_off0, sky_env_weight, mad(pos_scaled, 4.0f, -d_cur));
                float3 uvw1 = mad(code_off1, sky_env_weight, mad(pos_scaled, 4.0f, -d_min1));
                float s_c0 = tex_t0_172.SampleLevel(s4, uvw0, 0.0f).x;
                float s_c1 = tex_t0_172.SampleLevel(s4, uvw1, 0.0f).x;
                float blend_s = saturate(mad(c404_496.w, s_c1 - s_c0, s_c0 - sky_env_xy.x) * inv_sky_y);
                float smooth_s = (blend_s * blend_s) * mad(-2.0f, blend_s, 3.0f);
                float mask_s = mad(-(blend_s * blend_s), mad(-2.0f, blend_s, 3.0f), 1.0f) * c_fade + smooth_s;
                shadow_occ *= mask_s;
                shadow_scat *= mask_s;
            }

            // World-space shadow / reflection volume
            float3 pos_cam_rel = t_mid * ray_dir_raw;
            float3 vol_uvw = float3(
                mad(c1_76_528.x, pos_cam_rel.x, mad(c1_76_528.y, pos_cam_rel.y, mad(c1_76_528.z, pos_cam_rel.z, c1_76_528.w))),
                mad(c1_76_544.x, pos_cam_rel.x, mad(c1_76_544.y, pos_cam_rel.y, mad(c1_76_544.z, pos_cam_rel.z, c1_76_544.w))),
                mad(c1_76_560.x, pos_cam_rel.x, mad(c1_76_560.y, pos_cam_rel.y, mad(c1_76_560.z, pos_cam_rel.z, c1_76_560.w))));
            float2 vol_ndc = mad(vol_uvw.xy, 2.0f, -1.0f);

            float vol_edge = 1.0f;
            float3 vol_samp = float3(0.0f, 0.0f, 0.0f);
            if (abs(vol_ndc.x) <= 1.0f && abs(vol_ndc.y) <= 1.0f)
            {
                vol_samp = tex_t0_256.SampleLevel(s0, vol_uvw.xy, 1.0f).xyz;
                vol_edge = saturate(10.0f * (max(abs(vol_ndc.x), abs(vol_ndc.y)) + asfloat(0xBF666666u)));
            }
            float vol_h = min(vol_samp.z, max(0.0f, mad(vol_samp.y, vol_uvw.z, -vol_samp.x)));
            float vol_atten = saturate(exp2(asfloat(0xBFB8AA3Bu) * vol_h) + c404_1088_yz.x);
            float cloud_density_term = mad(c404_1088_yz.y - vol_atten, vol_edge, vol_atten);
            float t_cur_atten = saturate(mad(t_cur, c404_2960_zw.x, c404_2960_zw.y)) * occ_scale;

            // Shadow cascade evaluation
            float3 dir_shadow = float3(t_cur_atten, t_cur_atten, t_cur_atten);
            if (c1_76_48_w != 0u)
            {
                if (c404_2560.z > t_mid)
                {
                    float3 p_light0 = float3(
                        dot(sh_c0, pos_cam_rel),
                        dot(sh_c1, pos_cam_rel),
                        dot(sh_c2, pos_cam_rel));

                    float dot_sun_sh = dot(sun_dir, -sh_world_off);
                    float sun_elev = saturate(mad(asfloat(0x3EA2F983u), -mad(mad(dot_sun_sh * dot_sun_sh, asfloat(0xBF32B8B7u), asfloat(0xBF5F66E8u)), dot_sun_sh, asfloat(0x3FC90FDBu)), 1.0f));
                    float step_scale = saturate(asfloat(0x3D924925u) * (t_cur - 16.0f));
                    float n_steps = max(1.0f, round(mad(mad(-sun_elev, sh_c404_2848_y - 2.0f, -1.0f), step_scale, mad(sun_elev, sh_c404_2848_y - 2.0f, 2.0f))));
                    float casc_limit = 0.5f - (sh_368_z + sh_368_z);

                    int c0_idx;
                    float3 proj0;
                    float bound0;
                    select_cascade(p_light0, sh_s0, sh_b0, sh_s1, sh_b1, sh_s2, sh_b2, sh_s3, sh_b3,
                                   casc_limit, sh_check_z, sh_cascade0_enabled, c0_idx, proj0, bound0);
                    float2 uv0 = cascade_uv(proj0, c0_idx);

                    if (n_steps > 1.0f)
                    {
                        float3 p_seg_a = t_cur * ray_dir_raw;
                        float3 p_seg_b = (t_cur + dt) * ray_dir_raw;
                        float3 p_light_a = float3(dot(sh_c0, p_seg_a), dot(sh_c1, p_seg_a), dot(sh_c2, p_seg_a));
                        float3 p_light_b = float3(dot(sh_c0, p_seg_b), dot(sh_c1, p_seg_b), dot(sh_c2, p_seg_b));
                        float3 dp = p_light_b - p_light_a;
                        float inv_n = 1.0f / n_steps;
                        float3 p_seg0 = mad(jitter * inv_n, dp, p_light_a);
                        float3 p_seg1 = mad((jitter - 1.0f + n_steps) * inv_n, dp, p_light_a);

                        int c_seg0;
                        float3 proj_seg0;
                        float bound_seg0;
                        select_cascade(p_seg0, sh_s0, sh_b0, sh_s1, sh_b1, sh_s2, sh_b2, sh_s3, sh_b3,
                                       casc_limit, sh_check_z, sh_cascade0_enabled, c_seg0, proj_seg0, bound_seg0);
                        float2 uv_seg0 = cascade_uv(proj_seg0, c_seg0);

                        int c_seg1;
                        float3 proj_seg1;
                        float bound_seg1;
                        select_cascade(p_seg1, sh_s0, sh_b0, sh_s1, sh_b1, sh_s2, sh_b2, sh_s3, sh_b3,
                                       casc_limit, sh_check_z, sh_cascade0_enabled, c_seg1, proj_seg1, bound_seg1);
                        float2 uv_seg1 = cascade_uv(proj_seg1, c_seg1);

                        if (proj_seg0.z >= 0.0f && proj_seg0.z <= 1.0f && abs(bound_seg0) <= 0.5f)
                        {
                            float d_sh_0 = tex_t0_200.SampleLevel(s5, uv0, 0.0f).x;
                            float3 c_trans = (d_sh_0 < proj0.z) ? tex_t0_168.SampleLevel(s0, uv0, 0.0f).xyz : float3(1.0f, 1.0f, 1.0f);
                            float n_m1 = n_steps - 1.0f;
                            float cmp_sum = tex_t0_80.SampleCmpLevelZero(s6, uv_seg0, proj_seg0.z);

                            if (c_seg0 == c_seg1)
                            {
                                if (n_m1 > 1.0f)
                                {
                                    float inv_nm1 = 1.0f / n_m1;
                                    float2 duv = uv_seg1 - uv_seg0;
                                    float dz = proj_seg1.z - proj_seg0.z;
                                    for (float s = 1.0f; s < n_m1; s += 1.0f)
                                    {
                                        float f_s = s * inv_nm1;
                                        cmp_sum += tex_t0_80.SampleCmpLevelZero(s6, mad(f_s, duv, uv_seg0), mad(f_s, dz, proj_seg0.z));
                                    }
                                }
                                cmp_sum += tex_t0_80.SampleCmpLevelZero(s6, uv_seg1, proj_seg1.z);
                            }
                            else
                            {
                                if (n_m1 > 1.0f)
                                {
                                    float inv_nm1 = 1.0f / n_m1;
                                    float3 dp_seg = dp * (n_m1 * inv_n);
                                    for (float s = 1.0f; s < n_m1; s += 1.0f)
                                    {
                                        float3 p_s = mad(s * inv_nm1, dp_seg, p_seg0);
                                        int c_s;
                                        float3 proj_s;
                                        float bound_s;
                                        select_cascade(p_s, sh_s0, sh_b0, sh_s1, sh_b1, sh_s2, sh_b2, sh_s3, sh_b3,
                                                       casc_limit, sh_check_z, sh_cascade0_enabled, c_s, proj_s, bound_s);
                                        cmp_sum += tex_t0_80.SampleCmpLevelZero(s6, cascade_uv(proj_s, c_s), proj_s.z);
                                    }
                                }
                                cmp_sum += tex_t0_80.SampleCmpLevelZero(s6, uv_seg1, proj_seg1.z);
                            }
                            dir_shadow = (cmp_sum * inv_n) * c_trans;
                        }
                        else
                        {
                            dir_shadow = float3(occ_scale, occ_scale, occ_scale);
                        }
                    }
                    else
                    {
                        if (proj0.z >= 0.0f && proj0.z <= 1.0f && abs(bound0) <= 0.5f)
                        {
                            float2 s_268 = tex_t0_268.SampleLevel(s5, uv0, 0.0f).xy;
                            if (proj0.z <= s_268.y)
                            {
                                float d_sh_0 = tex_t0_200.SampleLevel(s5, uv0, 0.0f).x;
                                float3 c_trans = (d_sh_0 < proj0.z) ? tex_t0_168.SampleLevel(s0, uv0, 0.0f).xyz : float3(1.0f, 1.0f, 1.0f);
                                if (proj0.z >= s_268.x)
                                    c_trans *= tex_t0_80.SampleCmpLevelZero(s6, uv0, proj0.z);
                                dir_shadow = c_trans;
                            }
                            else
                            {
                                dir_shadow = float3(0.0f, 0.0f, 0.0f);
                            }
                        }
                        else
                        {
                            dir_shadow = float3(occ_scale, occ_scale, occ_scale);
                        }
                    }
                }
            }
            else
            {
                dir_shadow = float3(t_cur_atten, t_cur_atten, t_cur_atten);
            }

            // Combined scattering & extinction
            t_prev = t_cur;
            float3 sun_shadow_term = mad(c404_2560.w, dir_shadow - t_cur_atten, t_cur_atten);

            float log_depth = c32_1024.x * log2(mad(c32_1024.y, t_mid, 1.0f));
            float2 cloud_uv = float2(mad(c32_1996.z, pos_cam_rel.x, c32_1996.x), mad(c32_1996.z, pos_cam_rel.y, c32_1996.y));
            float3 cloud_col0 = tex_t0_124.SampleLevel(s0, float3(cloud_uv, 0.0f), 0.0f).xyz;
            float3 cloud_col1 = tex_t0_144.SampleLevel(s0, float3(cloud_uv, 0.0f), 0.0f).xyz;
            float3 mie_col = tex_t0_356.SampleLevel(s0, exp2(0.25f * log2(asfloat(0x3903126Fu) * pos.z)), 0.0f).xyz;

            float cloud_h_atten = saturate(c404_2144_w * pos.z);
            float3 cloud_base = (c24_8 * asfloat(0x3F62DFCFu)) * lerp(cloud_col1, cloud_col0, cloud_h_atten);
            float3 cloud_rgb_occ = cloud_base * occ_scale;
            float cloud_luma_len = length(cloud_rgb_occ);

            if (log_depth < 1.0f)
            {
                float v_316 = max(0.0f, log_depth - inv_c1012);
                float fade_316 = saturate(asfloat(0x419FFFFEu) * (log_depth + asfloat(0xBF733333u)));
                float3 s_316 = max(0.0f, asfloat(0x3F62DFCFu) * tex_t0_316.SampleLevel(s0, float3(uv, v_316), 0.0f).xyz);
                cloud_rgb_occ = occ_scale * lerp(c24_0 * s_316, cloud_base, fade_316);
            }

            float max_sh_occ = max(max(shadow_occ.x, shadow_occ.y), shadow_occ.z);
            float g_env = saturate(-2.0f * mad(c404_2368_zw.x, max_sh_occ, -1.0f)) * total_sky_norm;
            float g_env2 = g_env * g_env;
            float phase_env = asfloat(0x3DA2F983u) * ((1.0f - g_env2) / exp2(1.5f * log2(mad(-two_mu, g_env, 1.0f + g_env2))));

            float3 direct_sun_col = (c404_2576_z * sun_factor) * cloud_rgb_occ;
            float3 direct_scatter = direct_sun_col * c404_2592.w;

            float3 fog_phase_col = float3(0.0f, 0.0f, 0.0f);
            if (sky_env_rgb.x > 0.0f)
                fog_phase_col = tex_t0_136.SampleLevel(s0, 0.3125f * sky_env_rgb.y, mie_lut_v, 0.0f).xyz * sky_env_rgb.x;
            if (sky_env_rgb.z > 0.0f)
                fog_phase_col = mad(sky_col * sky_env_rgb.z, saturate(1.25f * inner_weight), fog_phase_col);
            fog_phase_col = mad(saturate(2.0f * (cloud_density_term - 0.5f)), fog_phase_col, phase_env);

            float pos_cam_len = length(pos_cam_rel);
            float lod_264 = max(0.0f, c404_2368_zw.y + 1.0f + log2(pos.z * inv_c2208_z));
            float2 uv_264 = float2(mad(c404_2224.z, pos.x, c404_2224.x), mad(c404_2224.w, pos.y, c404_2224.y));
            float3 haze_s = tex_t0_264.SampleLevel(s3, uv_264, lod_264).xyz;
            float haze_h = saturate(mad(pos_cam_len, c404_2240.x, c404_2240.y));
            float haze_atten = exp2(c404_2192_yzw.z * log2(saturate(1.0f - mad(c404_2192_yzw.y, pos.z, c404_2192_yzw.x))));
            float3 haze_col = (haze_atten * mad(c404_2176, haze_s, c404_2880_yzw)) * lerp(c404_2240.z, c404_2240.w, haze_h);

            float mask_2256 = 1.0f;
            if (c404_2256.z != -1.0f)
            {
                float r2256 = saturate((c404_2256.z * length(pos.xy - c404_2256.xy) - c404_2256.w) / (1.0f - c404_2256.w));
                mask_2256 = mad(r2256 * r2256, mad(-2.0f, r2256, 3.0f), asfloat(0x38D1B717u));
            }

            float3 mie_term = (c44_240 * (c404_1104 * cloud_density_term * mie_col)) * fog_phase_col
                            + c44_144 * ((mad(0.5f, 1.0f - cloud_density_term, cloud_density_term) * phase_ray) * cloud_luma_len);
            float sun_mul = (c1_76_48_w == 0u) ? occ_scale : 1.0f;
            float3 haze_masked = haze_col * mask_2256;
            float3 haze_sun = (haze_masked * sun_factor) * sun_mul + direct_scatter;
            float3 haze_lit = mad(mie_term, sun_shadow_term, sun_mul * haze_masked);

            float fade_fog = saturate(asfloat(0x3FAAAAABu) * (cloud_density_term - 0.25f));
            float3 scatter_dir = float3(
                med3(scatter_dir_base.x * sun_shadow_term.x * fade_fog, 0.0f, c036_1224),
                med3(scatter_dir_base.y * sun_shadow_term.y * fade_fog, 0.0f, c036_1224),
                med3(scatter_dir_base.z * sun_shadow_term.z * fade_fog, 0.0f, c036_1224));

            float3 scatter = mad(scatter_dir * sun_factor, sun_mul,
                                 mad(mad(haze_lit, sun_factor, direct_sun_col), shadow_occ, haze_sun * shadow_scat));

            float3 ext = shadow_occ + shadow_scat;
            float max_ext_step = max(max(ext.x, ext.y), ext.z);
            float3 ext_safe = max(asfloat(0x358637BDu), ext);
            float3 inv_ext = 1.0f / ext_safe;

            float t_next = t_cur + dt;
            t_last = t_next;

            // Partial step freeze at stencil/reflection plane
            float stencil_f = float(stencil_val);
            if (t_cur < stencil_f && stencil_f < t_next)
            {
                float dt_part = stencil_f - t_cur;
                float3 tr_part = exp2((asfloat(0xBFB8AA3Bu) * dt_part) * ext);
                frozen_inscatter = mad(((1.0f - tr_part) * scatter) * inv_ext, transmittance, inscatter);
                frozen_trans = tr_part * transmittance;
                frozen_flag = 1u;
            }

            // Full step Beer-Lambert integration
            float3 tr_step = exp2((asfloat(0xBFB8AA3Bu) * dt) * ext);
            float3 contrib = ((1.0f - tr_step) * scatter) * inv_ext;
            inscatter = mad(contrib, transmittance, inscatter);
            transmittance *= tr_step;
            sample_count += 1.0f;

            float max_contrib = max(asfloat(0x2B8CBCCCu), max(max(contrib.x, contrib.y), contrib.z));
            t_weighted_trans = mad(pow(transmittance.x, 4.0f), t_cur - t_weighted_trans, t_weighted_trans);
            accum_weighted_t = mad(max_contrib, t_cur, accum_weighted_t);
            accum_weight += max_contrib;

            // Adaptive step size & froxel injection
            float froxel_z_norm = saturate(t_next * inv_froxel_dist);
            if (froxel_z_norm < 1.0f)
            {
                float v_140 = c404_2464.w * log2(mad(c404_2464.z, t_next, 1.0f));
                float s_140 = tex_t0_140.SampleLevel(s0, float3(uv, v_140), 0.0f).x;
                float3 dims_212 = float3(c404_2480_xyz);
                int3 coord_212 = int3(
                    int(min(dims_212.x - 1.0f, floor(dims_212.x * uv.x))),
                    int(min(dims_212.y - 1.0f, floor(dims_212.y * uv.y))),
                    int(min(dims_212.z - 1.0f, floor(dims_212.z * v_140))));
                float s_212 = tex_t0_212.Load(int4(coord_212, 0)).x;

                float step_atten = saturate(mad(-saturate(1.0f - step_detail_acc), froxel_z_norm, s_140));
                step_detail_acc = max(0.0f, step_detail_acc - step_atten);

                float step_z_term = max(0.0f, t_next - c404_2512_x * (exp2(c404_2480_w * (c404_2496_z * float(coord_212.z))) - 1.0f));
                float step_exp = saturate(c404_2464.y * (exp2(c404_2464.x * t_next) - 1.0f));
                float step_a = mad(step_exp, mad(mad(froxel_z_norm, c404_2448.y - 1.0f, 1.0f), c404_2448.x, asfloat(0xBDCCCCCDu)), asfloat(0x3DCCCCCDu))
                             * mad(c404_2448.z - 1.0f, step_atten, 1.0f);
                float step_b = mad(asfloat(0x3DCCCCCDu), 1.0f - max(max(transmittance.x, transmittance.y), transmittance.z), 1.0f) * (s_212 - step_z_term);
                step_size = max(asfloat(0x3DCCCCCDu), min(step_a, step_b));
            }
            else
            {
                step_size = max(asfloat(0x3DCCCCCDu), step_size);
            }

            if (is_froxel_leader)
            {
                int z0 = int(froxel_log_scale * log2(mad(saturate(t_prev * inv_step_max), c32_592.y, 1.0f)));
                int z1 = int(froxel_log_scale * log2(mad(saturate(t_next * inv_step_max), c32_592.y, 1.0f)));
                for (int z = z0; z < z1; ++z)
                {
                    uav_t1_48[int3(froxel_xy, z)] = float4(inscatter, 0.0f);
                    uav_t1_44[int3(froxel_xy, z)] = float4(transmittance, 1.0f);
                }
            }

            if (t_next <= depth_t1_24)
                froxel_max_ext = max(froxel_max_ext, max_ext_step);

            step_idx += 1;
            t_cur = t_next;
            t_froxel_end = t_next;

            bool trans_done = (transmittance.x <= thresh) && (transmittance.y <= thresh) && (transmittance.z <= thresh);
            if (trans_done || (t_next > t_end) || (shadow_state != 0.0f) || (step_idx > 9999))
                break;
        }
    }

    if (is_froxel_leader)
    {
        float inv_step_max = 1.0f / c32_576_info.x;
        float froxel_log_scale = 68.0f * c32_592.x;
        int z0 = int(froxel_log_scale * log2(mad(saturate(t_froxel_end * inv_step_max), c32_592.y, 1.0f)));
        if (z0 < 68)
        {
            int z1 = int(froxel_log_scale * log2(mad(saturate(t_end * inv_step_max), c32_592.y, 1.0f)));
            for (int z = z0; z < 68; ++z)
            {
                uav_t1_48[int3(froxel_xy, z)] = float4(inscatter, 0.0f);
                uav_t1_44[int3(froxel_xy, z)] = float4(transmittance, (z > z1) ? 0.0f : 1.0f);
            }
        }
    }

    // Post-march transmittance remap & atmospheric tail
    float inv_rem = 1.0f / (1.0f - thresh);
    if (isinf(inv_rem)) inv_rem = abs(inv_rem);

    float3 trans_remapped = saturate((transmittance - thresh) * inv_rem);
    float3 frozen_trans_remapped = saturate((frozen_trans - thresh) * inv_rem);

    float3 inscatter_tail;
    float3 trans_tail = float3(0.0f, 0.0f, 0.0f);
    float accum_w_out = accum_weight;
    float accum_wt_out = accum_weighted_t;
    float t_depth_out = t_weighted_trans;

    if (cb_t1_8_56 < t_last && shadow_state > 0.0f)
    {
        Texture2D<float4> tex_t0_76 = ResourceDescriptorHeap[min(table_slot(t0_base, 76u), NULL_SLOT)];
        float2 p_tail = mad(t_last, ray_dir_raw.xy, -cam_pos.xy);
        float4 c036_tail = float4(
            asfloat(shifted_load(cb_t0_36, b_t0_36, 1760u)),
            asfloat(shifted_load(cb_t0_36, b_t0_36, 1764u)),
            asfloat(shifted_load(cb_t0_36, b_t0_36, 1772u)),
            asfloat(shifted_load(cb_t0_36, b_t0_36, 1776u)));
        float2 tail_uv = mad(c036_tail.xy, p_tail, c036_tail.zw);
        float3 tail_col = tex_t0_76.SampleLevel(s0, tail_uv, 0.0f).xyz;
        float tail_atten = max(0.05f, saturate(mad(t_last, c404_2576_xy.x, c404_2576_xy.y)));
        float3 tail_lit = c24_8 * tail_col;
        float3 tail_scaled = tail_lit * trans_remapped;
        float tail_max = max(max(tail_lit.x, tail_lit.y), tail_lit.z);

        inscatter_tail = mad(tail_scaled, tail_atten, inscatter);
        accum_w_out = tail_max + accum_weight;
        accum_wt_out = mad(tail_max, t_last, accum_weighted_t);
        t_depth_out = t_last;
    }
    else
    {
        inscatter_tail = inscatter;
        trans_tail = trans_remapped;
    }

    bool use_frozen = (frozen_flag != 0u) || (stencil_flag == 0u);
    float3 inscatter_for_56 = use_frozen ? frozen_inscatter : inscatter_tail;
    float3 trans_for_36 = use_frozen ? frozen_trans_remapped : trans_tail;

    float3 trans_out = trans_tail;
    if ((c404_2320.w + c404_2320.w) > depth_px)
    {
        float fg_atten = max(0.05f, saturate(mad(depth_px, c404_2576_xy.x, c404_2576_xy.y)));
        trans_out = trans_tail * fg_atten;
    }

    float t_final = (t_depth_out > t_weighted_trans) ? min(t_depth_out, depth_px) : depth_px;
    float t_motion = (accum_w_out > 0.0f) ? (accum_wt_out / accum_w_out)
                   : ((accum_w_out < 0.0f) ? accum_wt_out : t_final);

    // Motion vectors & final output writes
    float3 pos_motion = t_motion * ray_dir_raw;
    float4 c1_80_416 = asfloat(cb_t1_80.Load4(min(b_t1_80 + 416u, MAX_BYTE)));
    float4 c1_80_432 = asfloat(cb_t1_80.Load4(min(b_t1_80 + 432u, MAX_BYTE)));
    float4 c1_80_448 = asfloat(cb_t1_80.Load4(min(b_t1_80 + 448u, MAX_BYTE)));
    float4 c1_80_464 = asfloat(cb_t1_80.Load4(min(b_t1_80 + 464u, MAX_BYTE)));

    float3 prev_clip = float3(
        mad(c1_80_416.x, pos_motion.x, mad(c1_80_432.x, pos_motion.y, mad(c1_80_448.x, pos_motion.z, c1_80_464.x))),
        mad(c1_80_416.y, pos_motion.x, mad(c1_80_432.y, pos_motion.y, mad(c1_80_448.y, pos_motion.z, c1_80_464.y))),
        mad(c1_80_416.w, pos_motion.x, mad(c1_80_432.w, pos_motion.y, mad(c1_80_448.w, pos_motion.z, c1_80_464.w))));
    float inv_prev_w = 1.0f / prev_clip.z;
    float2 mv = float2(
        mad(0.5f, prev_clip.x * inv_prev_w, 0.5f - uv.x),
        mad(-0.5f, prev_clip.y * inv_prev_w, 0.5f - uv.y));

    float c24_4 = asfloat(shifted_load(cb_t0_24, b_t0_24, 4u));
    float3 inscatter_final = c24_4 * inscatter_tail;
    float3 frozen_inscatter_final = c24_4 * inscatter_for_56;

    float stencil_atten = max(0.05f, saturate(mad(float(stencil_val), c404_2576_xy.x, c404_2576_xy.y)));
    float3 frozen_trans_out_36 = trans_for_36 * stencil_atten;

    float shadow_norm = accum_wt_out / max(1.0f, sample_count);

    RWTexture2D<float4> uav_t1_36 = ResourceDescriptorHeap[min(table_slot(t1_base, 36u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_40 = ResourceDescriptorHeap[min(table_slot(t1_base, 40u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_52 = ResourceDescriptorHeap[min(table_slot(t1_base, 52u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_56 = ResourceDescriptorHeap[min(table_slot(t1_base, 56u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_60 = ResourceDescriptorHeap[min(table_slot(t1_base, 60u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_64 = ResourceDescriptorHeap[min(table_slot(t1_base, 64u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_68 = ResourceDescriptorHeap[min(table_slot(t1_base, 68u), NULL_SLOT)];
    RWTexture2D<float4> uav_t1_72 = ResourceDescriptorHeap[min(table_slot(t1_base, 72u), NULL_SLOT)];

    uav_t1_64[px] = float4(inscatter_final, 0.0f);
    uav_t1_56[px] = float4(frozen_inscatter_final, 0.0f);
    uav_t1_40[px] = float4(trans_out, 0.0f);
    uav_t1_36[px] = float4(frozen_trans_out_36, 0.0f);
    uav_t1_60[px] = float4(mv.x, mv.y, t_motion, shadow_norm);

    float4 prev_72 = uav_t1_72[px];
    uav_t1_72[px] = float4(max(asfloat(0x358637BDu), froxel_max_ext), prev_72.yzw);

    float4 prev_52 = uav_t1_52[px];
    float luma_in = mad(asfloat(0x3D93A92Au), inscatter_final.z,
                    mad(asfloat(0x3E59999Au), inscatter_final.x, asfloat(0x3F372474u) * inscatter_final.y));
    float max_trans = max(max(trans_out.x, trans_out.y), trans_out.z);
    uav_t1_52[px] = float4(mad(prev_52.x, max_trans, luma_in), prev_52.yzw);

    uav_t1_68[px] = float4(0.0f, 0.0f, 0.0f, 0.0f);
}
