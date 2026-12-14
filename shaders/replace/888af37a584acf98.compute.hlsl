// 888af37a584acf98.compute.hlsl
// Native SM 6.6 Wave32 HLSL replacement for compute shader 888af37a584acf98.
// Dispatch: [numthreads(64, 1, 1)], one 8x8 pixel tile per threadgroup.
// Replaces Wave64->32 LDS emulation (131-dword lds + 146 barriers) with native Wave32 intrinsics and
// minimal 2-half groupshared cross-wave combines.

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2]; // ud[1].x = primary descriptor table byte base, ud[1].y = pass descriptor table byte base
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

SamplerState           s0 : register(s0, space0); // Detail normal / surface sampling
SamplerComparisonState s1 : register(s1, space0); // Shadow map comparison PCF
SamplerState           s2 : register(s2, space0); // Shadow map raw depth blocker search
SamplerState           s3 : register(s3, space0); // Contact shadow HZB depth sampling

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

static const uint kMatFlagsLUT[32] = {
    0u,     1u,     4u,     2u,     64u,    16u,    128u,   8u,
    4096u,  512u,   16384u, 32768u, 98304u, 5u,     32769u, 98305u,
    3u,     4097u,  12u,    44u,    10u,    1058u,  1570u,  576u,
    32832u, 33280u, 135168u,135184u,262144u,8224u,  0u,     0u
};

static const float kVogelR2[8] = {
    0.03515625f, 0.09765625f, 0.19140625f, 0.31640625f,
    0.47265625f, 0.66015625f, 0.87890625f, 1.12890625f
};
static const float2 kVogelDir[8] = {
    float2( 1.0f,  0.0f), float2(-1.0f,  0.0f), float2( 0.0f,  1.0f), float2( 0.0f, -1.0f),
    float2( 1.0f,  1.0f), float2(-1.0f, -1.0f), float2(-1.0f,  1.0f), float2( 1.0f, -1.0f)
};

// Minimal 2-half groupshared scratch for 64-thread workgroup combines over native Wave32.
groupshared uint  gs_u0[2];
groupshared uint  gs_u1[2];
groupshared uint  gs_u2[2];
groupshared float gs_f0[2];
groupshared float gs_f1[2];
groupshared uint  gs_bcast;

uint table_entry_raw(uint base_word, uint t252_byte_off)
{
    return table_lists.Load(min(((base_word >> 5u) << 2u) + t252_byte_off, MAX_BYTE));
}

uint2 table_entry2_raw(uint base_word, uint t252_byte_off)
{
    return table_lists.Load2(min(((base_word >> 5u) << 2u) + t252_byte_off, MAX_BYTE));
}

uint heap_slot(uint raw_slot)
{
    return min(raw_slot, NULL_SLOT);
}

uint dynamic_heap_slot(uint raw_word)
{
    return min(raw_word & 0x07ffffffu, VIEW_TITLE_LIMIT);
}

ByteAddressBuffer cbv_view(uint slot_word)
{
    return ResourceDescriptorHeap[min((slot_word >> 31u) != 0u ? HEAP_VIEW_SLOT : slot_word, NULL_SLOT)];
}

uint cbv_base(uint slot_word)
{
    return (slot_word >> 31u) != 0u ? (slot_word << 4u) : 0u;
}

ByteAddressBuffer shifted_view(uint slot_word)
{
    return ResourceDescriptorHeap[min((slot_word >> 31u) != 0u ? 1u : slot_word, NULL_SLOT)];
}

RWByteAddressBuffer shifted_uav_view(uint slot_word)
{
    return ResourceDescriptorHeap[min((slot_word >> 31u) != 0u ? 1u : slot_word, NULL_SLOT)];
}

uint shifted_base(uint slot_word)
{
    if ((slot_word >> 31u) != 0u)
    {
        return slot_word << 4u;
    }
    return view_shifts.Load(min(slot_word, SHIFT_MASK) << 2u);
}

uint4 load_cbv4(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load4(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint3 load_cbv3(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load3(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint2 load_cbv2(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load2(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint load_cbv1(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint load_shifted1(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint2 load_shifted2(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load2(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint3 load_shifted3(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load3(min(at < base_off ? byte_off : at, MAX_BYTE));
}

uint4 load_shifted4(ByteAddressBuffer buf, uint base_off, uint byte_off)
{
    uint at = byte_off + base_off;
    return buf.Load4(min(at < base_off ? byte_off : at, MAX_BYTE));
}

// Uniformly ORs a predicate across both Wave32 halves in the 64-thread workgroup.
bool group_any(bool cond, uint half_id)
{
    uint w = WaveActiveAnyTrue(cond) ? 1u : 0u;
    if (WaveIsFirstLane())
    {
        gs_u0[half_id] = w;
    }
    GroupMemoryBarrierWithGroupSync();
    return (gs_u0[0] | gs_u0[1]) != 0u;
}

// Uniformly broadcasts `val` from the lowest-indexed active lane across all 64 lanes.
uint group_first_active_uint(bool active, uint val, uint half_id)
{
    uint mask = WaveActiveBallot(active).x;
    uint first_lane = mask != 0u ? firstbitlow(mask) : WaveGetLaneIndex();
    uint first_val = mask != 0u ? WaveReadLaneAt(val, first_lane) : WaveReadLaneFirst(val);
    if (WaveIsFirstLane())
    {
        gs_u0[half_id] = mask != 0u ? 1u : 0u;
        gs_u1[half_id] = first_val;
    }
    GroupMemoryBarrierWithGroupSync();
    return gs_u0[0] != 0u ? gs_u1[0] : gs_u1[1];
}

// Decodes 12-bit octahedral normal packed in three 8-bit unorm GBuffer channels (y, z, w -> x, y, z).
float3 decode_oct12(float ch_y, float ch_z, float ch_w)
{
    uint b0 = uint(ch_y * 255.0f);
    uint b1 = uint(ch_z * 255.0f);
    uint b2 = uint(ch_w * 255.0f);
    uint packed = (b2 << 16u) | (b1 << 8u) | b0;
    float2 f = float2(float(packed & 4095u), float((packed >> 12u) & 4095u)) * 0.000488400517f - 1.0f;
    float z = 1.0f - abs(f.x) - abs(f.y);
    float t = saturate(-z);
    float2 xy = f + float2(f.x >= 0.0f ? -t : t, f.y >= 0.0f ? -t : t);
    return normalize(float3(xy.x, xy.y, z));
}

// Decodes 8-bit octahedral normal from normalized [0, 1]^2 channels.
float3 decode_oct8(float u_norm, float v_norm)
{
    float2 f = float2(u_norm, v_norm) * 2.0f - 1.0f;
    float z = 1.0f - abs(f.x) - abs(f.y);
    float t = saturate(-z);
    float2 xy = f + float2(f.x >= 0.0f ? -t : t, f.y >= 0.0f ? -t : t);
    return normalize(float3(xy.x, xy.y, z));
}

// Projects direction vector onto cubemap face + (u, v) + slice index.
void project_cube_face(float3 dir, uint slice_shift, out float2 uv, out float slice_idx)
{
    float ax = abs(dir.x);
    float ay = abs(dir.y);
    float az = abs(dir.z);
    uint face;
    float ma, sc, tc;
    if (az >= ax && az >= ay)
    {
        bool neg = dir.z < 0.0f;
        face = neg ? 5u : 4u;
        ma = 2.0f * dir.z;
        sc = neg ? -dir.x : dir.x;
        tc = -dir.y;
    }
    else if (ay >= ax)
    {
        bool neg = dir.y < 0.0f;
        face = neg ? 3u : 2u;
        ma = 2.0f * dir.y;
        sc = dir.x;
        tc = neg ? dir.z : -dir.z;
    }
    else
    {
        bool neg = dir.x < 0.0f;
        face = neg ? 1u : 0u;
        ma = 2.0f * dir.x;
        sc = neg ? dir.z : -dir.z;
        tc = -dir.y;
    }
    uv = float2(sc, tc) / abs(ma) + 0.5f;
    slice_idx = float(face >> slice_shift);
}

// Runs cube PCSS (1-tap early out + 8-tap raw blocker search + 8-tap PCF filter) for primary or secondary cascades.
void eval_cube_pcss(
    Texture2DArray<float4> smap,
    float3 rel_pos,
    float2 sb_depth,
    float  bias_slope,
    float  rad_cap,
    float  res_inv,
    uint   flags,
    uint   sub_type,
    float  rot_sin,
    float  rot_cos,
    bool   allow_min_penumbra,
    float  dist_for_min,
    bool   lane_active,
    uint   half_id,
    out float out_vis,
    out uint  out_umbra)
{
    float dist_c = length(rel_pos);
    float3 dir_c = rel_pos / max(dist_c, 1e-6f);
    float2 uv0;
    float  slc0;
    uint   slc_shift = (flags >> 30u) & 1u;
    project_cube_face(dir_c, slc_shift, uv0, slc0);

    float cmp_z0 = sb_depth.x * dist_c - sb_depth.y;
    float t0 = smap.SampleCmpLevelZero(s1, float3(uv0, slc0), cmp_z0).x;

    // 1-tap early out if all active lanes agree fully lit (1) or fully shadowed (0) when bit 4 is set
    if (((flags & 16u) != 0u) && !group_any(lane_active && (t0 > 0.0f && t0 < 1.0f), half_id))
    {
        out_vis = t0;
        out_umbra = 0u;
        return;
    }

    // 8-tap raw depth blocker search using s2
    float search_r = clamp(rad_cap / max(dist_c, 1e-4f), 0.0025f, 0.155f);
    float axial_c  = (sub_type == 3u) ? 0.966215074f : 1.0f;
    float diag_c   = (sub_type == 3u) ? 0.835924804f : 0.707000017f;

    float3 ref_t, ref_b;
    // Construct tangent frame around dir_c on unit sphere
    if (abs(dir_c.z) >= abs(dir_c.x) && abs(dir_c.z) >= abs(dir_c.y))
        ref_t = normalize(cross(float3(0.0f, 1.0f, 0.0f), dir_c));
    else
        ref_t = normalize(cross(float3(0.0f, 0.0f, 1.0f), dir_c));
    ref_b = cross(dir_c, ref_t);

    float blocker_z_sum = 0.0f;
    float blocker_w_sum = 0.0f;
    uint  lit_mask      = 0u;

    [unroll]
    for (uint ti = 0u; ti < 8u; ++ti)
    {
        float ks = (ti < 4u) ? (axial_c * kVogelR2[ti]) : (diag_c * kVogelR2[ti]);
        float2 off = kVogelDir[ti] * ks;
        float2 r_off = float2(off.x * rot_cos - off.y * rot_sin, off.x * rot_sin + off.y * rot_cos) * search_r;
        float3 d_tap = normalize(dir_c + ref_t * r_off.x + ref_b * r_off.y);
        float2 uv_t;
        float  slc_t;
        project_cube_face(d_tap, slc_shift, uv_t, slc_t);
        float z_tap = smap.SampleLevel(s2, float3(uv_t, slc_t), 0.0f).x;
        float z_ref = cmp_z0 - kVogelR2[ti] * bias_slope;
        if (z_ref > z_tap)
        {
            float w = 1.0f - kVogelR2[ti];
            blocker_w_sum += w;
            blocker_z_sum += w * z_tap;
        }
        else
        {
            lit_mask |= (1u << ti);
        }
    }

    if (!group_any(lane_active && (blocker_w_sum > 0.0f), half_id))
    {
        out_vis = 1.0f;
        out_umbra = 0u;
        return;
    }

    if (blocker_w_sum <= 0.0f)
    {
        out_vis = 1.0f;
        out_umbra = 0u;
        return;
    }
    if (lit_mask == 0u)
    {
        out_vis = 0.0f;
        out_umbra = 0u;
        return;
    }

    float avg_z = blocker_z_sum / max(blocker_w_sum, 1e-5f);
    float penumbra_r = ((cmp_z0 - avg_z) / max(avg_z, 1e-4f)) * search_r;
    if (allow_min_penumbra && (dist_for_min >= 100.0f))
    {
        penumbra_r = max(penumbra_r, 0.0025f * dist_for_min);
    }
    float filter_r = max(penumbra_r, res_inv);

    // 8-tap rotated Vogel PCF filter using comparison sampler s1
    float vis_sum = 0.0f;
    float w_sum   = 0.0f;
    [unroll]
    for (uint fi = 0u; fi < 8u; ++fi)
    {
        float ks = (fi < 4u) ? (axial_c * kVogelR2[fi]) : (diag_c * kVogelR2[fi]);
        float2 off = kVogelDir[fi] * ks;
        float2 r_off = float2(off.x * rot_cos - off.y * rot_sin, off.x * rot_sin + off.y * rot_cos) * filter_r;
        float3 d_tap = normalize(dir_c + ref_t * r_off.x + ref_b * r_off.y);
        float2 uv_t;
        float  slc_t;
        project_cube_face(d_tap, slc_shift, uv_t, slc_t);
        float tap = smap.SampleCmpLevelZero(s1, float3(uv_t, slc_t), cmp_z0).x;
        float w = 1.0f - kVogelR2[fi];
        vis_sum += tap * w;
        w_sum   += w;
    }
    out_vis = saturate(vis_sum / max(w_sum, 1e-5f));
    out_umbra = 1u;
}

// Runs 2D shadow map cascade (3-tap precheck + 8-tap raw blocker search + 8-tap PCF filter).
void eval_2d_pcss(
    Texture2DArray<float4> smap,
    float2 uv0,
    float  slc0,
    float  cmp_z0,
    float  rad_cap,
    float  sw,
    float  texel_inv,
    float  bias_slope,
    float  rot_sin,
    float  rot_cos,
    bool   allow_min_penumbra,
    float  dist_for_min,
    bool   lane_active,
    uint   half_id,
    out float out_vis,
    out uint  out_umbra)
{
    // 3-tap comparison precheck (L7320..7361)
    float2 d0 = float2(0.5f * rot_cos, -0.5f * rot_sin) * texel_inv;
    float2 d1 = float2(0.5f * rot_sin,  0.5f * rot_cos) * texel_inv;
    float2 d2 = float2(0.25f * rot_cos, -0.25f * rot_sin) * texel_inv;
    float t0 = smap.SampleCmpLevelZero(s1, float3(uv0 - d0, slc0), cmp_z0).x;
    float t1 = smap.SampleCmpLevelZero(s1, float3(uv0 + d1, slc0), cmp_z0).x;
    float t2 = smap.SampleCmpLevelZero(s1, float3(uv0 - d2, slc0), cmp_z0).x;
    float pre_avg = (t0 + t1 + t2) * 0.333333343f;

    bool pcss_need = lane_active && (rad_cap > 0.0f) && (rad_cap >= sw);
    if (!group_any(pcss_need, half_id))
    {
        out_vis = pre_avg;
        out_umbra = 0u;
        return;
    }

    float search_r = clamp(rad_cap / max(sw, 1e-4f), 0.0025f, 0.155f);
    float blocker_z_sum = 0.0f;
    float blocker_w_sum = 0.0f;
    uint  lit_mask      = 0u;

    [unroll]
    for (uint ti = 0u; ti < 8u; ++ti)
    {
        float ks = (ti < 4u) ? kVogelR2[ti] : (0.707000017f * kVogelR2[ti]);
        float2 off = kVogelDir[ti] * ks;
        float2 r_uv = float2(off.x * rot_cos - off.y * rot_sin, off.x * rot_sin + off.y * rot_cos) * search_r;
        float z_tap = smap.SampleLevel(s2, float3(uv0 + r_uv, slc0), 0.0f).x;
        float z_ref = cmp_z0 - kVogelR2[ti] * bias_slope;
        if (z_ref > z_tap)
        {
            float w = 1.0f - kVogelR2[ti];
            blocker_w_sum += w;
            blocker_z_sum += w * z_tap;
        }
        else
        {
            lit_mask |= (1u << ti);
        }
    }

    if (blocker_w_sum <= 0.0f)
    {
        out_vis = 1.0f;
        out_umbra = 0u;
        return;
    }
    if (lit_mask == 0u)
    {
        out_vis = 0.0f;
        out_umbra = 0u;
        return;
    }

    float avg_z = blocker_z_sum / max(blocker_w_sum, 1e-5f);
    float penumbra_r = ((cmp_z0 - avg_z) / max(avg_z, 1e-4f)) * search_r;
    if (allow_min_penumbra && (dist_for_min >= 100.0f))
    {
        penumbra_r = max(penumbra_r, 0.0025f * dist_for_min);
    }
    float filter_r = max(penumbra_r, texel_inv);

    float vis_sum = 0.0f;
    float w_sum   = 0.0f;
    [unroll]
    for (uint fi = 0u; fi < 8u; ++fi)
    {
        float ks = (fi < 4u) ? kVogelR2[fi] : (0.707000017f * kVogelR2[fi]);
        float2 off = kVogelDir[fi] * ks;
        float2 r_uv = float2(off.x * rot_cos - off.y * rot_sin, off.x * rot_sin + off.y * rot_cos) * filter_r;
        float tap = smap.SampleCmpLevelZero(s1, float3(uv0 + r_uv, slc0), cmp_z0).x;
        float w = 1.0f - kVogelR2[fi];
        vis_sum += tap * w;
        w_sum   += w;
    }
    out_vis = saturate(vis_sum / max(w_sum, 1e-5f));
    out_umbra = 1u;
}

[numthreads(64, 1, 1)]
void main(uint3 group_id : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint half_id = tid >> 5u;
    uint lx = tid & 7u;
    uint ly = (tid >> 3u) & 7u;
    uint px = (group_id.x << 3u) + lx;
    uint py = (group_id.y << 3u) + ly;

    uint tb_x = ud[1].x;
    uint tb_y = ud[1].y;

    // 1. Tile active flag & light grid range (t252 ud[1].y + 20, +24)
    Texture2D<float4> tile_flags_tex = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_y, 20u))];
    uint tile_flag_word = asuint(tile_flags_tex.Load(int3(px >> 4u, py >> 4u, 0)).x);
    bool tile_flag_bit = ((tile_flag_word >> 6u) & 1u) != 0u;

    uint grid_tx = group_first_active_uint(tile_flag_bit, tile_flag_bit ? (px >> 3u) : 0u, half_id);
    uint grid_ty = group_first_active_uint(tile_flag_bit, tile_flag_bit ? (py >> 3u) : 0u, half_id);

    Texture3D<float4> light_grid_tex = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_y, 24u))];
    uint packed_range = asuint(light_grid_tex.Load(int4(grid_tx, grid_ty, 0, 0)).x);
    uint light_range = group_first_active_uint(tile_flag_bit, tile_flag_bit ? packed_range : 0u, half_id);
    if (light_range == 0xffffffffu)
    {
        return;
    }

    uint light_start = light_range & 65535u;
    uint light_end   = light_range >> 16u;
    if (light_start > light_end)
    {
        return;
    }

    // 2. Screen, projection & GBuffer setup (hoisted outside loops)
    uint cb135_slot = table_entry_raw(tb_y, 16u);
    ByteAddressBuffer cb135 = cbv_view(cb135_slot);
    uint cb135_base = cbv_base(cb135_slot);

    uint4 screen_info = load_cbv4(cb135, cb135_base, 68u);
    float2 screen_wh  = asfloat(screen_info.xy);
    float2 rcp_wh     = asfloat(screen_info.zw);
    float2 fpx        = float2(float(px), float(py));
    bool   in_bounds  = (fpx.x < screen_wh.x) && (fpx.y < screen_wh.y);
    bool   pixel_active = tile_flag_bit && in_bounds;

    uint cb185_slot = table_entry_raw(tb_x, 712u);
    ByteAddressBuffer cb185 = cbv_view(cb185_slot);
    uint cb185_base = cbv_base(cb185_slot);

    uint  global_flags    = load_cbv1(cb185, cb185_base, 136u);
    bool  is_4bit         = (global_flags & 1u) != 0u;
    float4 p0 = asfloat(load_cbv4(cb135, cb135_base, 8u));
    float4 p1 = asfloat(load_cbv4(cb135, cb135_base, 24u));
    float3 p2 = asfloat(load_cbv3(cb135, cb135_base, 40u));

    uint2 gb496 = table_entry2_raw(tb_x, 496u);
    Texture2D<float4> depth_tex     = ResourceDescriptorHeap[heap_slot(gb496.x)];
    Texture2D<float4> tex_496y      = ResourceDescriptorHeap[heap_slot(gb496.y)];
    Texture2D<float4> tex_216       = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 216u))];
    Texture2D<float4> tex_292       = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 292u))];
    Texture2D<float4> gbuf_norm_tex = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 584u))];
    Texture2D<float4> tex_376       = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 376u))];
    Texture2D<float4> tex_632       = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 632u))];
    Texture2D<float4> tex_436       = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 436u))];

    float  depth_raw   = asfloat(asuint(depth_tex.Load(int3(px, py, 0)).x) & 0x7fffffffu);
    uint   mat216_bits = asuint(tex_216.Load(int3(px, py, 0)).y);
    float4 g292        = tex_292.Load(int3(px, py, 0));
    float4 g584        = gbuf_norm_tex.Load(int3(px, py, 0));
    float4 g376        = tex_376.Load(int3(px, py, 0));
    float4 g496y       = tex_496y.Load(int3(px, py, 0));
    float4 g632        = tex_632.Load(int3(px, py, 0));

    uint mat_type_raw = uint(g292.w * 255.0f) & 31u;
    uint mat_sub_bit  = (uint(g292.w * 255.0f) >> 7u) & 1u;
    uint mat_lut      = kMatFlagsLUT[mat_type_raw];
    uint shade_mode   = pixel_active ? (mat216_bits & 7u) : uint(g632.x);
    bool is_hair_27   = (mat_type_raw == 27u);
    bool is_foliage   = (shade_mode == 4u);

    // 3. Reconstruct linear depth, world position, and geometric normal
    float2 ndc_xy = float2((fpx.x + 0.5f) * 2.0f * rcp_wh.x - 1.0f,
                           1.0f - (fpx.y + 0.5f) * 2.0f * rcp_wh.y);
    float3 ray_dir = float3(
        p0.z * ndc_xy.x + p0.w * ndc_xy.y + p1.x,
        p1.z * ndc_xy.x + p1.w * ndc_xy.y + p1.y,
        p2.x * ndc_xy.x + p2.y * ndc_xy.y + p2.z);

    float  depth_cam = p0.x / ((p0.y + 1.0f) - depth_raw);
    float3 world_pos = ray_dir * depth_cam;

    int sx = (fpx.x == (screen_wh.x - 1.0f)) ? -1 : 1;
    int sy = (fpx.y == (screen_wh.y - 1.0f)) ? -1 : 1;
    int max_x = int(screen_wh.x - 1.0f);
    int max_y = int(screen_wh.y - 1.0f);
    float d_x_raw  = abs(depth_tex.Load(int3(clamp(int(px) + sx, 0, max_x), clamp(int(py), 0, max_y), 0)).x);
    float d_y_raw  = abs(depth_tex.Load(int3(clamp(int(px), 0, max_x), clamp(int(py) + sy, 0, max_y), 0)).x);
    float depth_dx = p0.x / ((p0.y + 1.0f) - d_x_raw);
    float depth_dy = p0.x / ((p0.y + 1.0f) - d_y_raw);

    float2 ndc_dx = float2(ndc_xy.x + 2.0f * float(sx) * rcp_wh.x, ndc_xy.y);
    float2 ndc_dy = float2(ndc_xy.x, ndc_xy.y - 2.0f * float(sy) * rcp_wh.y);
    float3 p_dx = float3(
        p0.z * ndc_dx.x + p0.w * ndc_dx.y + p1.x,
        p1.z * ndc_dx.x + p1.w * ndc_dx.y + p1.y,
        p2.x * ndc_dx.x + p2.y * ndc_dx.y + p2.z) * depth_dx - world_pos;
    float3 p_dy = float3(
        p0.z * ndc_dy.x + p0.w * ndc_dy.y + p1.x,
        p1.z * ndc_dy.x + p1.w * ndc_dy.y + p1.y,
        p2.x * ndc_dy.x + p2.y * ndc_dy.y + p2.z) * depth_dy - world_pos;

    float3 geom_norm = normalize(cross(p_dy, p_dx)) * ((sx != sy) ? -1.0f : 1.0f);

    // 4. Decode surface normal & roughness / coat / detail / microdetail / hair chain
    float3 base_norm = decode_oct12(g584.y, g584.z, g584.w);

    uint cb96_slot = table_entry_raw(tb_x, 96u);
    ByteAddressBuffer cb96 = cbv_view(cb96_slot);
    float global_hair_scale = asfloat(load_cbv1(cb96, cbv_base(cb96_slot), 308u));

    uint m_slot = table_entry_raw(tb_x, 124u);
    ByteAddressBuffer mat_table = shifted_view(m_slot);
    uint mat_tbl_base = shifted_base(m_slot);

    float3 N_surf        = base_norm;
    float  roughness_eff = g496y.z;
    float  fuzz_or_sss   = 0.0f;
    uint   active_mat    = mat_lut;

    if ((mat_lut & 128u) == 0u)
    {
        // Standard / detail / microdetail / coat / hair chain (BB 795..1672)
        if ((mat_lut & 9216u) != 0u)
        {
            float4 g436 = tex_436.Load(int3(px, py, 0));
            uint t_lut_idx = uint(g436.z * 255.0f);
            float3 n_det = decode_oct8(g436.x, g436.y);
            Buffer<float4> buf52 = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 52u))];
            uint mask_entry = asuint(buf52.Load(min(t_lut_idx >> 5u, MAX_ELEMENT)).x);
            uint detail_bit = (1u << (t_lut_idx & 31u)) & mask_entry;
            bool no_micro_override = (mat_lut & 8192u) == 0u;

            if (no_micro_override)
            {
                bool use_coat = ((mat_lut >> 10u) & 1u) != 0u;
                if (use_coat)
                {
                    uint b_coat_r = uint(g632.y * 255.0f);
                    uint b_coat_a = uint(g496y.x * 255.0f);
                    uint mat_tbl_id = ((b_coat_r << 8u) & 1792u) | uint(g632.x * 255.0f);
                    fuzz_or_sss = 1.0f - g496y.w;
                    float coat_w = (((b_coat_a >> 6u) & 1u) != 0u) ? 0.0f : asfloat(asuint(g632.z));
                    if (mat_tbl_id != 2047u)
                    {
                        float3 t_vec = asfloat(load_shifted3(mat_table, mat_tbl_base, mat_tbl_id * 32u));
                        float3 b_vec = asfloat(load_shifted3(mat_table, mat_tbl_base, mat_tbl_id * 32u + 12u));
                        float3 ortho_t = normalize(t_vec - b_vec * dot(t_vec, b_vec));
                        float3 ortho_b = normalize(cross(b_vec, ortho_t));

                        uint cb696_slot = table_entry_raw(tb_x, 696u);
                        ByteAddressBuffer cb696 = cbv_view(cb696_slot);
                        uint cb696_base = cbv_base(cb696_slot);
                        float4 det_scale   = asfloat(load_cbv4(cb696, cb696_base, 48u));
                        float3 micro_scale = asfloat(load_cbv4(cb696, cb696_base, 80u).xyz);

                        if (g632.z < 1.0f)
                        {
                            Texture2D<float4> tex184 = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 184u))];
                            float2 uv184 = float2(g376.z, g376.y) * det_scale.w;
                            float2 s184  = tex184.SampleLevel(s0, uv184, 0.0f).xy * 2.0f - 1.0f;
                            float3 det_w = normalize((ortho_b * s184.y + ortho_t * s184.x * det_scale.z) * (1.0f - g632.z) + base_norm);
                            n_det = normalize(lerp(n_det, det_w, 1.0f - g632.z));
                        }
                        if (asfloat(asuint(coat_w)) > 0.0196078438f)
                        {
                            float2 m_xy = g376.xy * 2.0f - 1.0f;
                            float  m_att = exp2(micro_scale.z * log2(saturate(micro_scale.x * length(m_xy))));
                            float3 m_dir = normalize(ortho_b * m_xy.y + ortho_t * m_xy.x);
                            n_det = normalize(lerp(n_det, m_dir * micro_scale.y, m_att));
                            active_mat = mat_lut | 2053u;
                        }
                    }
                    N_surf = (coat_w > 0.0f) ? normalize(lerp(n_det, base_norm, coat_w)) : n_det;
                    active_mat |= 1u;
                }
                else
                {
                    N_surf = n_det;
                    active_mat = mat_lut | 16u;
                }
            }
            else if (detail_bit != 0u)
            {
                active_mat = mat_lut | 16u;
                fuzz_or_sss = g376.w;
            }
        }
        else if ((mat_lut & 5u) != 5u && (mat_lut & 32769u) != 32769u &&
                 (mat_lut & 3u) != 3u && (mat_lut & 4097u) != 4097u)
        {
            if ((mat_lut & 12u) == 12u || (mat_lut & 10u) == 10u)
            {
                if (g376.w > 0.0f)
                {
                    active_mat = mat_lut | 16u;
                    fuzz_or_sss = g376.w;
                }
            }
            else if ((mat_lut & 32832u) != 32832u && (mat_lut & 4096u) == 0u && (mat_lut & 16u) == 0u)
            {
                if ((mat_lut & 16896u) == 0u)
                {
                    if ((mat_lut & 1u) == 0u && mat_lut != 0u && g376.w > 0.0f)
                    {
                        active_mat = mat_lut | 16u;
                        fuzz_or_sss = g376.w;
                    }
                }
                else if (is_hair_27)
                {
                    uint lvl = (uint(g376.w * 255.0f) >> 4u) & 15u;
                    roughness_eff = float(lvl) * 0.0666666701f;
                    fuzz_or_sss = roughness_eff;
                }
                else
                {
                    fuzz_or_sss = g376.w;
                }
            }
        }
    }
    else
    {
        // Dual/coat normal decode path (BB 1673): oct8 from g632.zw when shade_mode != 5
        if (shade_mode != 5u)
        {
            N_surf = decode_oct8(g632.z, g632.w);
        }
    }

    uint  mat_final  = pixel_active ? active_mat : 0u;
    bool  has_fuzz   = (pixel_active && (mat_final & 128u) == 0u);
    bool  is_subsurf = (mat_sub_bit == 1u) && pixel_active && is_foliage;

    // 5. Hoist pass CBVs, shadow records, variance/compaction buffers, and atlas UAVs
    uint4 cb528  = load_cbv4(cb185, cb185_base, 528u);
    uint4 cb80   = load_cbv4(cb185, cb185_base, 80u);
    float2 cb112 = asfloat(load_cbv4(cb185, cb185_base, 112u).zw);
    uint4 cb144  = load_cbv4(cb185, cb185_base, 144u);
    uint4 cb160  = load_cbv4(cb185, cb185_base, 160u);

    uint lights_slot = table_entry_raw(tb_x, 108u);
    ByteAddressBuffer lights_buf = shifted_view(lights_slot);
    uint lights_base = shifted_base(lights_slot);

    uint srec_slot = table_entry_raw(tb_x, 0u);
    ByteAddressBuffer shadow_rec = shifted_view(srec_slot);
    uint srec_base = shifted_base(srec_slot);

    uint cb88_slot = table_entry_raw(tb_x, 88u);
    ByteAddressBuffer cb88 = shifted_view(cb88_slot);
    uint cb88_base = shifted_base(cb88_slot);

    uint cb68_slot = table_entry_raw(tb_y, 68u);
    ByteAddressBuffer cb68 = cbv_view(cb68_slot);
    uint cb68_base = cbv_base(cb68_slot);

    Texture2DArray<float4> blue_noise  = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_x, 548u))];
    RWBuffer<float4>       var_buf_r   = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_y, 28u))];
    RWByteAddressBuffer    var_buf_rw  = shifted_uav_view(table_entry_raw(tb_y, 28u));
    uint                   var_shift   = shifted_base(table_entry_raw(tb_y, 28u));
    RWByteAddressBuffer    comp_buf    = shifted_uav_view(table_entry_raw(tb_y, 32u));
    uint                   comp_shift  = shifted_base(table_entry_raw(tb_y, 32u));
    uint2                  atlas_slots = table_entry2_raw(tb_y, 48u);
    RWTexture2D<float4>    atlas0      = ResourceDescriptorHeap[heap_slot(atlas_slots.x)];
    RWTexture2D<float4>    atlas1      = ResourceDescriptorHeap[heap_slot(atlas_slots.y)];
    RWTexture2D<float4>    tile_map    = ResourceDescriptorHeap[heap_slot(table_entry_raw(tb_y, 56u))];
    uint                   tile_xy_slot  = table_entry_raw(tb_y, 12u);
    ByteAddressBuffer      tile_xy_buf   = shifted_view(tile_xy_slot);
    uint                   tile_xy_shift = shifted_base(tile_xy_slot);

    float4x4 contact_vp = float4x4(
        asfloat(load_cbv4(cb68, cb68_base, 352u)),
        asfloat(load_cbv4(cb68, cb68_base, 368u)),
        asfloat(load_cbv4(cb68, cb68_base, 384u)),
        asfloat(load_cbv4(cb68, cb68_base, 400u)));

    float  contact_ray_scale  = asfloat(load_cbv1(cb135, cb135_base, 240u));
    float  contact_ray_max    = asfloat(load_cbv1(cb135, cb135_base, 244u));
    float2 contact_depth_fade = asfloat(load_cbv2(cb135, cb135_base, 252u));
    float  contact_jitter_amp = asfloat(load_cbv1(cb135, cb135_base, 260u));
    float2 contact_occ_val    = asfloat(load_cbv2(cb135, cb135_base, 276u));
    float3 dir_bias_vec       = asfloat(load_shifted3(cb88, cb88_base, 220u));
    float  dir_rot_seed       = asfloat(load_shifted1(cb96, cbv_base(cb96_slot), 1520u));

    bool is_lane0_active = (tid == 0u) && pixel_active;
    bool is_even_active  = ((tid & 1u) == 0u) && pixel_active;
    float quant_scale_f  = is_4bit ? 15.0f : 255.0f;

    float g_ndots = dot(geom_norm, N_surf);
    float g_nd2   = g_ndots * g_ndots;
    float geom_ndotsurf = saturate(1.0f - g_nd2 * g_nd2);

    // 6. Outer loop over light-grid 32-bit bitmask words [light_start .. light_end]
    for (uint word_idx = light_start; ; ++word_idx)
    {
        uint raw_mask = pixel_active ? asuint(light_grid_tex.Load(int4(grid_tx, grid_ty, word_idx + 1u, 0)).x) : 0u;
        uint light_mask = group_first_active_uint(pixel_active, raw_mask, half_id);

        while (light_mask != 0u)
        {
            uint bit = firstbitlow(light_mask);
            uint light_idx = (word_idx << 5u) | bit;
            light_mask ^= (1u << bit);

            uint l_off = light_idx << 9u;
            uint l84_word = load_shifted1(lights_buf, lights_base, l_off + 84u);
            uint tile_light_slot = group_first_active_uint(pixel_active, pixel_active ? l84_word : 0u, half_id) & 511u;
            if (tile_light_slot == 511u)
            {
                continue;
            }

            float4 l_pos_rad = asfloat(load_shifted4(lights_buf, lights_base, l_off + 0u));
            uint   l16_flags = load_shifted1(lights_buf, lights_base, l_off + 16u);
            uint2  l20_24    = load_shifted2(lights_buf, lights_base, l_off + 20u);
            uint   l28_word  = load_shifted1(lights_buf, lights_base, l_off + 28u);
            uint   l44_word  = load_shifted1(lights_buf, lights_base, l_off + 44u);
            float2 l56_cone  = asfloat(load_shifted2(lights_buf, lights_base, l_off + 56u));
            uint   l60_word  = asuint(l56_cone.y);
            uint   l140_word = load_shifted1(lights_buf, lights_base, l_off + 140u);

            float3 l_dir = normalize(float3(
                f16tof32(l20_24.x),
                f16tof32(l20_24.x >> 16u),
                f16tof32(l20_24.y)));

            float3 to_light = l_pos_rad.xyz - world_pos;
            float  dist2    = dot(to_light, to_light);
            float  inv_dist = rsqrt(dist2);
            float  dist     = sqrt(dist2);
            float3 L        = to_light * inv_dist;

            uint l24_flags  = l20_24.y;
            bool skip_clip1 = (l24_flags >> 30u) != 0u;
            uint clip_count = l60_word >> 24u;

            float clip_atten = 1.0f;
            if (!skip_clip1)
            {
                for (uint c = 0u; c < clip_count; ++c)
                {
                    float4 pl = asfloat(load_shifted4(lights_buf, lights_base, l_off + 144u + ((c << 5u) | 16u)));
                    float d = saturate(dot(pl.xyz, -to_light) + pl.w);
                    clip_atten *= (d * d);
                }
            }
            if (((l24_flags >> 27u) & 1u) != 0u)
            {
                clip_atten = 1.0f - clip_atten;
            }

            float clip2_atten = clip_atten;
            if (((l140_word >> 2u) & 1u) != 0u && !skip_clip1 && clip_atten < 1.0f)
            {
                float inv_fade = 1.0f / (cb112.y - cb112.x);
                for (uint c = 0u; c < clip_count; ++c)
                {
                    float4 pl = asfloat(load_shifted4(lights_buf, lights_base, l_off + 144u + (c << 5u)));
                    if (dot(-l_pos_rad.xyz, pl.xyz) + pl.w >= 0.0f)
                    {
                        break;
                    }
                    float3 np = normalize(pl.xyz);
                    float s = saturate((-dot(np, N_surf) - cb112.x) * inv_fade);
                    clip2_atten *= (s * s) * (3.0f - 2.0f * s);
                }
            }

            uint  shape        = l24_flags >> 30u;
            float inv_r2_scale = f16tof32(asuint(l_pos_rad.w));
            float light_r_out  = f16tof32(l44_word & 65535u);
            float final_atten  = 0.0f;

            if (shape == 1u)
            {
                // Spot / cone light (L2852..3003)
                float3 proj_v = (-l_dir) * (-dot(to_light, l_dir)) + to_light;
                float  proj_d = length(proj_v);
                uint   l92_w  = load_shifted1(lights_buf, lights_base, l_off + 92u);
                uint   l68_w  = load_shifted1(lights_buf, lights_base, l_off + 68u);
                float  fall1  = saturate(dist2 * l56_cone.x + f16tof32(l60_word & 65535u));
                float  d_k    = saturate(1.0f - (inv_r2_scale * dist2) * (inv_r2_scale * dist2));
                float  d_rad  = max(0.0f, -dot(to_light, l_dir) - f16tof32(l92_w >> 16u));
                float  s_rad  = saturate(d_rad * f16tof32(l92_w));
                float  s_rad2 = s_rad * s_rad;
                float  s_rad3 = 3.0f - 2.0f * s_rad;
                float  ang_t  = saturate(-dot(l_dir, L));
                float  cone_t = saturate(ang_t * f16tof32(l68_w) - f16tof32(l68_w >> 16u));
                float  cone_s = (cone_t * cone_t) * (3.0f - 2.0f * cone_t);
                float  w2669  = (s_rad2 * (f16tof32(l68_w) - f16tof32(l68_w >> 16u))) * s_rad3 + f16tof32(l68_w >> 16u);
                float  w2682  = saturate(w2669 * proj_d);
                float  w2695  = 1.0f - (w2682 * w2682) * (3.0f - 2.0f * w2682);
                final_atten = (d_k * d_k) * clip2_atten * fall1 * cone_s * (s_rad2 * s_rad3) * w2695;
            }
            else if (shape == 0u)
            {
                float fall0 = saturate(dist2 * l56_cone.x + f16tof32(l60_word & 65535u));
                float d0    = saturate(1.0f - (inv_r2_scale * dist2) * (inv_r2_scale * dist2));
                final_atten = clip2_atten * (d0 * d0) * fall0;
            }
            else if (shape == 2u)
            {
                float  cap_half   = f16tof32(l28_word >> 16u);
                float3 cap_dir    = l_dir * cap_half;
                float3 cap_center = l_pos_rad.xyz - l_dir * (0.5f * cap_half);
                float  t_proj     = saturate(dot(world_pos - cap_center, cap_dir) / dot(cap_dir, cap_dir));
                float3 closest    = cap_center + cap_dir * t_proj - world_pos;
                float  cd2        = dot(closest, closest);
                float  d2_s       = saturate(1.0f - (inv_r2_scale * cd2) * (inv_r2_scale * cd2));
                float  fall2      = saturate(cd2 * l56_cone.x + f16tof32(l60_word & 65535u));
                final_atten = clip2_atten * (d2_s * d2_s) * fall2;
                light_r_out += 0.5f * cap_half;
            }
            else // shape == 3u
            {
                float sphere_r = f16tof32(l28_word >> 16u);
                float d3_s     = saturate(1.0f - (inv_r2_scale * dist2) * (inv_r2_scale * dist2));
                float fall3    = saturate(dist2 * l56_cone.x + f16tof32(l60_word & 65535u));
                final_atten = (clip2_atten * (d3_s * d3_s)) * fall3;
                light_r_out = sqrt(dist2 + sphere_r * sphere_r);
            }

            float final_vis_w = final_atten * clip_atten;
            float ndotl_l     = dot(N_surf, L);
            bool  lit_ok      = pixel_active && (final_vis_w > 0.0f) && (has_fuzz || ndotl_l > -light_r_out);

            uint shadow_idx = (l16_flags >> 9u) & 511u;
            uint srec_flags = load_shifted1(shadow_rec, srec_base, shadow_idx * 136u);
            bool has_shadow = ((srec_flags >> 3u) & 1u) != 0u;

            float out_shadow_or_vis = 1.0f;
            float contact_in_umbra  = 0.0f;
            bool  skip_contact      = false;

            if (!has_shadow)
            {
                out_shadow_or_vis = 1.0f;
                skip_contact = false;
            }
            else if (shadow_idx != 511u)
            {
                uint ov_active  = 0u;
                uint ov_idx     = 0u;
                uint ov_blend_u = 0u;
                if (cb144.x == shadow_idx)
                {
                    ov_active  = 1u;
                    ov_idx     = cb144.y;
                    ov_blend_u = cb144.z;
                }
                else if (cb160.x == shadow_idx)
                {
                    ov_active  = 1u;
                    ov_idx     = cb160.y;
                    ov_blend_u = cb160.z;
                }

                float ov_blend_w = asfloat(ov_blend_u);
                float frustum_t  = 1.0f;
                bool  need_ov    = false;
                bool  need_base  = true;

                if (ov_active != 0u)
                {
                    uint   ov_off = ov_idx * 136u;
                    float3 o_row0 = asfloat(load_shifted3(shadow_rec, srec_base, ov_off + 40u));
                    float3 o_row1 = asfloat(load_shifted3(shadow_rec, srec_base, ov_off + 52u));
                    float4 o_x    = asfloat(load_shifted4(shadow_rec, srec_base, ov_off + 16u));
                    float2 o_z    = asfloat(load_shifted2(shadow_rec, srec_base, ov_off + 32u));
                    float3 o_fade = asfloat(load_shifted3(shadow_rec, srec_base, ov_off + 116u));

                    float3 rel_w = world_pos + float3(o_row1.x, o_row1.y, o_row1.z) + dir_bias_vec;
                    float  oz     = dot(rel_w, float3(o_row0.y, o_row0.x, o_row0.z));
                    float  inv_oz = (oz < 0.0f) ? (1.0f / -oz) : oz;
                    float  ox     = o_x.y * rel_w.y + o_x.x * rel_w.x + o_x.z * rel_w.z;
                    float  oy     = o_z.x * rel_w.y + o_x.w * rel_w.x + o_z.y * rel_w.z;
                    float  mxy    = max(abs(ox * inv_oz), abs(oy * inv_oz));
                    float  f_dist = saturate(o_fade.y * depth_cam + o_fade.z);
                    float  f_lin  = saturate((mxy + (-f_dist * (o_fade.x - 0.925f) - 0.925f)) / (0.075f - f_dist * (o_fade.x - 0.925f)));
                    frustum_t = 1.0f + (f_lin - 1.0f) * ov_blend_w;
                    need_ov   = group_any(lit_ok && (frustum_t < 1.0f), half_id);
                    need_base = group_any(lit_ok && (frustum_t >= 0.01f), half_id);
                }

                uint  sh_count    = 0u;
                float vis_accum   = 1.0f;

                float bn0 = blue_noise.Load(int4(px & 63u, py & 63u, 0, 0)).x;
                float rot_t = frac(bn0 + 0.618034005f * float(cb80.w & 63u));
                float rot_f = rot_t - round(rot_t);
                float rot_a = (rot_t == 0.0f ? 0.0f : rot_f) * 6.28318548f;
                float rot_s = (abs(rot_f) == 0.5f) ? 0.0f : sin(rot_a);
                float rot_c = (abs(rot_f) == 0.25f) ? 0.0f : cos(rot_a);

                for (uint pass_i = 0u; pass_i < 2u; ++pass_i)
                {
                    bool run_pass = (pass_i == 0u) ? need_ov : need_base;
                    if (!run_pass)
                    {
                        continue;
                    }
                    bool   is_ov_pass = (pass_i == 0u);
                    uint   cur_idx    = is_ov_pass ? ov_idx : shadow_idx;
                    uint   rec_off    = cur_idx * 136u;
                    bool   pass_lit   = is_ov_pass ? (lit_ok && (frustum_t < 1.0f)) : (lit_ok && (frustum_t >= 0.01f));

                    uint cur_flags = load_shifted1(shadow_rec, srec_base, rec_off);
                    uint cur_tex   = load_shifted1(shadow_rec, srec_base, rec_off + 4u);
                    Texture2DArray<float4> smap = ResourceDescriptorHeap[dynamic_heap_slot(cur_tex)];

                    float3 sb_all   = asfloat(load_shifted3(shadow_rec, srec_base, rec_off + 92u)); // +92, +96, +100
                    float  rad_cap  = asfloat(load_shifted1(shadow_rec, srec_base, rec_off + 76u));
                    float  tex_res  = float(((cur_flags >> 16u) & 255u) << 7u);
                    float  tex_inv  = tex_res > 0.0f ? (1.0f / tex_res) : (1.0f / 1024.0f);
                    float3 p_s      = world_pos + N_surf * (0.075f * (1.0f - saturate(dot(geom_norm, L))));

                    float cur_vis   = 1.0f;
                    uint  cur_umbra = 0u;
                    uint  sub_type  = cur_flags & 3u;
                    bool  is_2d     = (sub_type == 3u) || (((cur_flags >> 5u) & 1u) != 0u);

                    if (is_2d)
                    {
                        float4 m0 = asfloat(load_shifted4(shadow_rec, srec_base, rec_off + 16u));
                        float2 m1 = asfloat(load_shifted2(shadow_rec, srec_base, rec_off + 32u));
                        float3 m2 = asfloat(load_shifted3(shadow_rec, srec_base, rec_off + 40u));
                        float3 m3 = asfloat(load_shifted3(shadow_rec, srec_base, rec_off + 52u));

                        float3 rel_s = p_s + float3(m3.x, m3.y, m3.z) + dir_bias_vec;
                        float  sw    = dot(rel_s, float3(m2.y, m2.x, m2.z));
                        float  su    = (m0.y * rel_s.y + m0.x * rel_s.x + m0.z * rel_s.z) / sw;
                        float  sv    = (m1.x * rel_s.y + m0.w * rel_s.x + m1.y * rel_s.z) / sw;
                        float2 uv0   = float2(su * 0.5f + 0.5f, -sv * 0.5f + 0.5f);
                        float  sd    = length(rel_s) - saturate(dot(geom_norm, L)) * 0.02f;
                        float  cmp_z = sb_all.x * sd - sb_all.z;
                        float  slc0  = float((cur_tex >> 20u) & 15u);
                        float  bslp  = max(sb_all.y, 0.0f);

                        eval_2d_pcss(smap, uv0, slc0, cmp_z, rad_cap, sw, tex_inv, bslp,
                                     rot_s, rot_c, !is_ov_pass, depth_cam, pass_lit, half_id, cur_vis, cur_umbra);
                    }
                    else
                    {
                        float3 c_off = asfloat(load_shifted3(shadow_rec, srec_base, rec_off + 52u));
                        float3 rel_s = p_s + c_off + dir_bias_vec;
                        float  bslp  = max(sb_all.y, 0.0f);
                        eval_cube_pcss(smap, rel_s, float2(sb_all.x, sb_all.z), bslp, rad_cap, tex_inv,
                                       cur_flags, sub_type, rot_s, rot_c, !is_ov_pass, depth_cam, pass_lit, half_id, cur_vis, cur_umbra);
                    }

                    if (is_ov_pass)
                    {
                        vis_accum = cur_vis;
                        contact_in_umbra = float(cur_umbra);
                        sh_count = 1u;
                    }
                    else if (sh_count != 0u)
                    {
                        vis_accum = lerp(cur_vis, vis_accum, 1.0f - frustum_t);
                        contact_in_umbra = (cur_umbra != 0u || contact_in_umbra != 0.0f) ? 1.0f : 0.0f;
                    }
                    else
                    {
                        vis_accum = cur_vis;
                        contact_in_umbra = float(cur_umbra);
                    }
                }

                out_shadow_or_vis = vis_accum;
                skip_contact = lit_ok && (out_shadow_or_vis < 0.03125f);
            }

            // 7. Screen-space contact shadow raymarch (L10776..12575)
            float contact_vis = 1.0f;
            if (!skip_contact && ((l24_flags & 65536u) != 0u))
            {
                bool is_far_hzb = (mat_final & 262144u) != 0u && is_foliage && (depth_cam > 75.0f);
                bool any_far_hzb = group_any(lit_ok && is_far_hzb, half_id);
                uint hzb_slot = any_far_hzb ? cb528.w : cb528.z;
                Texture2D<float4> hzb_tex = ResourceDescriptorHeap[dynamic_heap_slot(hzb_slot)];

                if (group_any(lit_ok, half_id))
                {
                    float bn = blue_noise.Load(int4(px & 63u, py & 63u, 0, 0)).x;
                    float jit = frac(bn + 0.618034005f * float(cb528.z & 63u));
                    float ray_len;
                    if (shadow_idx == 511u)
                    {
                        ray_len = clamp(depth_cam * contact_ray_scale, 0.0f, contact_ray_max);
                    }
                    else
                    {
                        float step_f = 1.5f + 4.5f * saturate(0.05f * max(depth_cam - 10.0f, 0.0f));
                        ray_len = contact_ray_scale + step_f * (1.0f - float((l16_flags >> 24u) & 255u) * 0.00392156886f);
                    }
                    ray_len = min(ray_len, dist);
                    float3 ray_orig = world_pos + N_surf * (contact_jitter_amp * (jit * 0.5f + 0.5f));
                    float3 ray_end  = ray_orig + L * ray_len;

                    float4 c0 = mul(float4(ray_orig, 1.0f), contact_vp);
                    float4 c1 = mul(float4(ray_end,  1.0f), contact_vp);
                    float2 uv0 = (c0.xy / c0.w) * float2(0.5f, -0.5f) + 0.5f;
                    float2 uv1 = (c1.xy / c1.w) * float2(0.5f, -0.5f) + 0.5f;
                    float2 d_uv = uv1 - uv0;
                    float  z0 = c0.z / c0.w;
                    float  z1 = c1.z / c1.w;
                    float  dz = z1 - z0;

                    float step_t[6] = { 0.03125f, 0.040625f, 0.0528125f, 0.06865625f, 0.089253125f, 0.11602904f };
                    float cur_t = 0.03125f * jit;
                    float occ_prod = 1.0f;

                    [unroll]
                    for (uint s = 0u; s < 6u; ++s)
                    {
                        cur_t += step_t[s];
                        float2 suv = uv0 + d_uv * cur_t;
                        float  rz  = z0 + dz * cur_t;
                        float  sz  = hzb_tex.SampleLevel(s3, suv, 0.0f).x;
                        float  diff = rz - abs(sz);
                        if (abs(diff) < step_t[s] * ray_len)
                        {
                            occ_prod *= (diff > 0.0f) ? (1.0f - contact_occ_val.y) : (1.0f - contact_occ_val.x);
                        }
                    }

                    float ndotl_c = max(0.0f, dot(N_surf, L));
                    float c_fade  = saturate(20.0f * ndotl_c);
                    float c_base  = lerp(1.0f, occ_prod, c_fade);
                    float c_depth = saturate(contact_depth_fade.y * depth_cam);
                    float c_blend = saturate(lerp(c_base, occ_prod, c_depth));
                    contact_vis = lerp(1.0f, c_blend, saturate(13.333333f * ray_len));
                }
            }

            float final_light = lit_ok ? saturate((has_shadow ? (out_shadow_or_vis * contact_vis) : contact_vis) * final_vis_w) : 0.0f;

            // 8. 8x8 tile stats, compaction & quantized atlas output (L12605..13471)
            uint   qval    = pixel_active ? uint(final_light * quant_scale_f + 0.5f) : 0u;
            uint   first_q = group_first_active_uint(pixel_active, qval, half_id);

            bool   diff_lane  = pixel_active && (qval != first_q);
            bool   umbra_lane = pixel_active && (contact_in_umbra != 0.0f);
            float  f_val      = pixel_active ? final_light : 0.0f;
            uint   w_diff     = WaveActiveAnyTrue(diff_lane) ? 1u : 0u;
            uint   w_umbra    = countbits(WaveActiveBallot(umbra_lane).x);
            float  w_sum      = WaveActiveSum(f_val);
            float  w_sum2     = WaveActiveSum(f_val * f_val);
            uint   w_act      = countbits(WaveActiveBallot(pixel_active).x);

            if (WaveIsFirstLane())
            {
                gs_u0[half_id] = w_diff;
                gs_u1[half_id] = w_umbra;
                gs_u2[half_id] = w_act;
                gs_f0[half_id] = w_sum;
                gs_f1[half_id] = w_sum2;
            }
            GroupMemoryBarrierWithGroupSync();

            bool   any_diff     = (gs_u0[0] | gs_u0[1]) != 0u;
            uint   umbra_count  = gs_u1[0] + gs_u1[1];
            uint   active_count = gs_u2[0] + gs_u2[1];
            float  inv_cnt      = active_count > 0u ? (1.0f / float(active_count)) : 0.0f;
            float  mean_val     = (gs_f0[0] + gs_f0[1]) * inv_cnt;
            float  variance     = (gs_f1[0] + gs_f1[1]) * inv_cnt - mean_val * mean_val;

            if (is_lane0_active)
            {
                float var_thresh = asfloat(var_buf_r.Load(3u).x);
                int2  tile_off   = asint(load_shifted2(tile_xy_buf, tile_xy_shift, tile_light_slot << 3u));
                int   tx = int(group_id.x) + (tile_off.x / 8);
                int   ty = int(group_id.y) + (tile_off.y / 8);

                uint tile_map_val;
                if (!any_diff || variance <= var_thresh)
                {
                    tile_map_val = uint(mean_val * quant_scale_f + 0.5f);
                }
                else
                {
                    uint slot = 0u;
                    var_buf_rw.InterlockedAdd(var_shift, 1u, slot);
                    if (slot < cb80.y)
                    {
                        uint prev_max = 0u;
                        var_buf_rw.InterlockedMax(min(var_shift + 4u, MAX_BYTE), slot, prev_max);
                        if (umbra_count >= cb80.z)
                        {
                            uint cslot = 0u;
                            var_buf_rw.InterlockedAdd(min(var_shift + 16u, MAX_BYTE), 1u, cslot);
                            uint coord_word = ((uint(ty) << 14u) & 0x00ffc000u) | (uint(tx) & 16383u) | 33554432u;
                            uint light_word = (group_id.y << 16u) | group_id.x;
                            uint rec_at = cslot * 12u + comp_shift;
                            comp_buf.Store3(min(rec_at < comp_shift ? (cslot * 12u) : rec_at, MAX_BYTE),
                                            uint3(coord_word, light_word, 0u));
                        }
                        tile_map_val = 256u + slot;
                    }
                    else
                    {
                        tile_map_val = uint(mean_val * quant_scale_f + 0.5f);
                    }
                }

                tile_map[int2(tx, ty)] = asfloat(uint4(tile_map_val, tile_map_val, tile_map_val, tile_map_val));
                gs_bcast = tile_map_val;
            }
            GroupMemoryBarrierWithGroupSync();

            uint tile_val = gs_bcast;
            if (tile_val >= 256u && cb80.x > 0u)
            {
                uint atlas_idx = tile_val - 256u;
                uint row = atlas_idx / cb80.x;
                uint col = atlas_idx % cb80.x;
                uint ax  = col * (is_4bit ? 4u : 8u);
                uint ay  = row * 8u;

                if (!is_4bit)
                {
                    if (pixel_active)
                    {
                        float4 q4 = asfloat(uint4(qval, qval, qval, qval));
                        atlas0[int2(ax + lx, ay + ly)] = q4;
                        atlas1[int2(ax + lx, ay + ly)] = q4;
                    }
                }
                else
                {
                    uint odd_q = WaveReadLaneAt(qval, WaveGetLaneIndex() ^ 1u);
                    if (is_even_active)
                    {
                        uint packed4 = (odd_q << 4u) | qval;
                        float4 p4 = asfloat(uint4(packed4, packed4, packed4, packed4));
                        atlas0[int2(ax + (lx >> 1u), ay + ly)] = p4;
                        atlas1[int2(ax + (lx >> 1u), ay + ly)] = p4;
                    }
                }
            }
        }

        if (word_idx == light_end)
        {
            break;
        }
    }
}
