// 940c2635dc1312f4, compute: Deferred GI probe evaluation, subsurface/sky/foliage irradiance, and probe-atlas IBL reflections.
// [numthreads(8, 4, 1)], 0 LDS, 0 barriers.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].z = group.x base Other(260))
// - s0, s1 space0: immediate samplers
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint NULL_SLOT = 999999u;
static const uint HEAP_VIEW_SLOT = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint SHIFT_MASK = 2097151u;
static const uint MAX_BYTE = 2147483584u;
static const uint MAX_ELEMENT = 134217727u;

uint lookup_mat_flags(uint mat_type)
{
    switch (mat_type)
    {
    case 1u:  return 1u;
    case 2u:  return 4u;
    case 3u:  return 2u;
    case 4u:  return 64u;
    case 5u:  return 16u;
    case 6u:  return 128u;
    case 7u:  return 8u;
    case 8u:  return 4096u;
    case 9u:  return 512u;
    case 10u: return 16384u;
    case 11u: return 32768u;
    case 12u: return 98304u;
    case 13u: return 5u;
    case 14u: return 32769u;
    case 15u: return 98305u;
    case 16u: return 3u;
    case 17u: return 4097u;
    case 18u: return 12u;
    case 19u: return 44u;
    case 20u: return 10u;
    case 21u: return 1058u;
    case 22u: return 1570u;
    case 23u: return 576u;
    case 24u: return 32832u;
    case 25u: return 33280u;
    case 26u: return 135168u;
    case 27u: return 135184u;
    case 28u: return 262144u;
    case 29u: return 8224u;
    default:  return 0u;
    }
}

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
    return v.Load(base + off);
}

uint2 shifted_load2(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load2(base + off);
}

uint3 shifted_load3(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load3(base + off);
}

uint4 shifted_load4(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load4(base + off);
}

uint safe_cell_addr(uint base, int cell, uint stride)
{
    return (cell >= 0) ? (base + uint(cell) * stride) : MAX_BYTE;
}

float safe_pow2(float x, float e)
{
    return (e == 0.0f) ? 1.0f : exp2(e * log2(x));
}

int clamp_probe(int v, int hi)
{
    return max(min(v, 0), min(max(v, 0), hi));
}

float3 oct_decode(float2 p)
{
    float nz = 1.0f - abs(p.x) - abs(p.y);
    float t = saturate(-nz);
    float nx = p.x + ((p.x >= 0.0f) ? -t : t);
    float ny = p.y + ((p.y >= 0.0f) ? -t : t);
    return normalize(float3(nx, ny, nz));
}

uint pack_r9g9b9e5(float3 rgb)
{
    float3 c = float3(
        isnan(rgb.r) ? 0.0f : clamp(rgb.r, 0.0f, 65408.0f),
        isnan(rgb.g) ? 0.0f : clamp(rgb.g, 0.0f, 65408.0f),
        isnan(rgb.b) ? 0.0f : clamp(rgb.b, 0.0f, 65408.0f));
    float max_c = max(max(c.r, c.g), max(c.b, asfloat(0x37800000u)));
    uint exp_bits = (asuint(max_c) + 0x07804000u) & 0x7f800000u;
    float denom = asfloat(exp_bits);
    uint r9 = asuint(denom + c.r) & 511u;
    uint g9 = asuint(denom + c.g) & 511u;
    uint b9 = asuint(denom + c.b) & 511u;
    return ((exp_bits << 4u) + 0x10000000u) | (b9 << 18u) | (g9 << 9u) | r9;
}

float3 unpack_rgb9e5(uint w)
{
    float scale = exp2(float(int(w >> 27u) - 24));
    return float3(float(w & 511u), float((w >> 9u) & 511u), float((w >> 18u) & 511u)) * scale;
}

void clear_main_output(
    uint2 pxy,
    bool pack_out,
    RWTexture2D<float4> uav_out_unpacked,
    RWTexture2D<float4> uav_out_packed)
{
    if (pack_out)
        uav_out_packed[pxy] = 0.0f;
    else
        uav_out_unpacked[pxy] = 0.0f;
}

struct ProbeReservoir
{
    int4 r_idx;
    float4 r_w;
    int best_cell;
    int picked_cell;
    float total_w;
    float best_geom_w;
};

bool eval_probe_cell(
    uint cell_idx,
    ByteAddressBuffer cb_t0_140,
    uint cb_t0_140_base,
    float4 c12_68,
    float4 c12_8,
    float4 c12_24,
    float3 c12_40,
    float3 rel_pos,
    float lin_z,
    float inv_safe_lin_z,
    float neg_43_inv_safe_z,
    float3 normal,
    float2 grid_dim_f,
    float2 probe_coord,
    uint bn_z_bits,
    inout ProbeReservoir res)
{
    uint3 cell = shifted_load3(cb_t0_140, cb_t0_140_base, cell_idx * 12u);
    float cell_lin_z = asfloat(cell.y);
    if (cell_lin_z < 0.0f)
        return false;

    uint px_i = (cell.x >> 13u) & 8191u;
    uint py_i = cell.x & 8191u;

    float3 p_normal = normalize(mad(
        asfloat(0x3C008081u),
        float3(cell.z & 255u, (cell.z >> 8u) & 255u, (cell.z >> 16u) & 255u),
        -1.0f));

    float u_y = (float(px_i) + 0.5f) * c12_68.w;
    float u_x = (float(py_i) + 0.5f) * c12_68.z;
    float ndc_y = mad(u_y, -2.0f, 1.0f);
    float ndc_x = mad(u_x, 2.0f, -1.0f);

    float3 p_ray_dir = float3(
        mad(c12_8.z, ndc_x, mad(c12_8.w, ndc_y, c12_24.x)),
        mad(c12_24.y, ndc_x, mad(c12_24.z, ndc_y, c12_24.w)),
        mad(c12_40.x, ndc_x, mad(c12_40.y, ndc_y, c12_40.z)));
    float3 p_rel_pos = p_ray_dir * cell_lin_z;

    float2 d_xy = float2(
        abs(mad(grid_dim_f.x, u_x, -probe_coord.x)),
        abs(mad(grid_dim_f.y, u_y, -probe_coord.y)));
    float d_xy_sq = dot(d_xy, d_xy);

    float ndot = max(0.0f, dot(p_normal, normal));
    float plane_dist = abs(dot(p_rel_pos - rel_pos, normal)) * inv_safe_lin_z;
    float w_xy_plane = exp2(mad(asfloat(0xC038AA3Bu), d_xy_sq, -500000.0f * (plane_dist * plane_dist)));

    float dz_rel = abs(cell_lin_z - lin_z);
    float w_z = saturate(mad(dz_rel, neg_43_inv_safe_z, 1.0f));

    float geom_w = max(0.5f, ndot) / (dz_rel + 1.0f);
    if (geom_w > res.best_geom_w)
    {
        res.best_geom_w = geom_w;
        res.best_cell = int(cell_idx);
    }

    float probe_w = ((ndot * ndot) * w_xy_plane) * w_z;
    if (probe_w > 0.0f)
    {
        res.total_w += probe_w;

        uint seed = (cell_idx + bn_z_bits) & 0xFFFFFFu;
        seed = seed * 12616645u + 1013904223u;
        seed ^= seed >> 12u;
        seed = (seed & 0xFFFFFFu) * 12616645u + 1289706101u;
        seed ^= seed >> 12u;
        seed = (seed & 0xFFFFFFu) * 12616645u + 1640531513u;
        uint r24 = (seed & 0xFFFFFFu) ^ (seed >> 12u);
        float rand_u = float(r24) * asfloat(0x33800000u);

        if (rand_u < (probe_w / res.total_w))
            res.picked_cell = int(cell_idx);

        uint min_slot = (res.r_w.y < res.r_w.x) ? 1u : 0u;
        float min_w = (res.r_w.y < res.r_w.x) ? res.r_w.y : res.r_w.x;
        if (res.r_w.z < min_w) { min_slot = 2u; min_w = res.r_w.z; }
        if (res.r_w.w < min_w) { min_slot = 3u; min_w = res.r_w.w; }

        float key = exp2(log2(rand_u) / probe_w);
        if (key > min_w)
        {
            if (min_slot == 0u) { res.r_idx.x = int(cell_idx); res.r_w.x = probe_w; }
            else if (min_slot == 1u) { res.r_idx.y = int(cell_idx); res.r_w.y = probe_w; }
            else if (min_slot == 2u) { res.r_idx.z = int(cell_idx); res.r_w.z = probe_w; }
            else { res.r_idx.w = int(cell_idx); res.r_w.w = probe_w; }
        }
    }

    return int(cell.x) < 0;
}

float3 eval_sh_probe(
    uint base_off,
    ByteAddressBuffer cb_t0_132,
    float sh0, float sh1, float sh2,
    float sh3, float sh4, float sh5,
    float sh6, float sh7, float sh8)
{
    uint4 s0 = cb_t0_132.Load4(base_off);
    uint4 s1 = cb_t0_132.Load4(base_off + 16u);
    uint4 s2 = cb_t0_132.Load4(base_off + 32u);
    uint2 s3 = cb_t0_132.Load2(base_off + 48u);

    float r = f16tof32(s0.x) * sh0
            + f16tof32(s0.z) * sh1
            + f16tof32(s0.y >> 16u) * sh2
            + f16tof32(s1.x) * sh3
            + f16tof32(s2.x) * sh4
            + f16tof32(s1.z) * sh5
            + f16tof32(s2.z) * sh6
            + f16tof32(s1.w >> 16u) * sh7
            + f16tof32(s3.x) * sh8;

    float g = f16tof32(s0.x >> 16u) * sh0
            + f16tof32(s0.z >> 16u) * sh1
            + f16tof32(s0.w >> 16u) * sh2
            + f16tof32(s1.x >> 16u) * sh3
            + f16tof32(s2.x >> 16u) * sh4
            + f16tof32(s1.z >> 16u) * sh5
            + f16tof32(s2.z >> 16u) * sh6
            + f16tof32(s2.y >> 16u) * sh7
            + f16tof32(s3.x >> 16u) * sh8;

    float b = f16tof32(s0.y) * sh0
            + f16tof32(s0.w) * sh1
            + f16tof32(s1.y >> 16u) * sh2
            + f16tof32(s1.y) * sh3
            + f16tof32(s2.y) * sh4
            + f16tof32(s1.w) * sh5
            + f16tof32(s2.w) * sh6
            + f16tof32(s2.w >> 16u) * sh7
            + f16tof32(s3.y) * sh8;

    return max(0.0f, float3(r, g, b));
}

float3 rotate_to_local_hemisphere(float3 v, float3 n)
{
    float s = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float a = 1.0f / (n.z + s);
    float nx_s = s * n.x;
    float ny_a = n.y * a;
    float nx_a = n.x * a;
    float b = ny_a * n.x;

    float3 tx = float3(b, mad(ny_a, n.y, -s), n.y);
    float3 ty = float3(mad(nx_a, nx_s, -1.0f), s * b, nx_s);
    return float3(
        mad(n.y, v.z, mad(tx.y, v.y, tx.x * v.x)),
        mad(nx_s, v.z, mad(ty.y, v.y, ty.x * v.x)),
        dot(n, v));
}

float2 hemisphere_oct_encode(float3 v)
{
    float ax = abs(v.x);
    float ay = abs(v.y);
    float hi = max(ax, ay);
    float lo = min(ax, ay);
    float t = lo / (hi + asfloat(0x1F800000u));

    float p = mad(t, asfloat(0xBCCDF082u), asfloat(0x3D2BA368u));
    p = mad(p, t, asfloat(0x3DB4962Eu));
    p = mad(p, t, asfloat(0xBE7D450Eu));
    p = mad(p, t, asfloat(0x3BC9C25Au));
    p = mad(p, t, asfloat(0x3F22DFBEu));
    float a0 = mad(p, t, asfloat(0x36887C4Bu));
    float a1 = mad(-p, t, asfloat(0x3F7FFFBCu));
    float phi = (ay < ax) ? a1 : a0;

    float r = sqrt(1.0f - abs(v.z));
    float x_abs = mad(r, -phi, r);
    float y_abs = phi * r;
    bool z_neg = (v.z < 0.0f);
    float sx = z_neg ? (1.0f - y_abs) : x_abs;
    float sy = z_neg ? (1.0f - x_abs) : y_abs;

    float vx = (v.x < 0.0f) ? -sx : sx;
    float vy = (v.y < 0.0f) ? -sy : sy;
    return float2(mad(vx + vy, 0.5f, 0.5f), mad(vy - vx, 0.5f, 0.5f));
}

float3 sample_probe_atlas(
    Texture2D<float4> tex_atlas,
    SamplerState samp,
    uint chosen_cell,
    float2 atlas_scale,
    float2 oct_uv,
    float rough_sq,
    float rough_bias)
{
    float lod_arg = max(0.0f, mad(rough_bias, rough_sq, -0.125f));
    float lod_f = min(2.0f, log2(mad(8.0f, lod_arg, 1.0f)));
    float lod0 = floor(lod_f);
    float lod_frac = min(frac(lod_f), asfloat(0x3F7FFFFFu));

    float mip0 = min(3.0f, lod0);
    float mip1 = min(3.0f, mip0 + 1.0f);
    float2 tile_off = float2(float((chosen_cell & 255u) << 3u), float((chosen_cell >> 5u) & 134217720u));

    float res0 = float(8u >> (uint(mip0) & 31u));
    float2 cl0 = clamp(oct_uv * res0, 0.5f, res0 - 0.5f);
    float2 uv0 = atlas_scale * mad(8.0f * cl0, 1.0f / res0, tile_off);
    float3 c0 = tex_atlas.SampleLevel(samp, uv0, mip0).xyz;

    float res1 = float(8u >> (uint(mip1) & 31u));
    float2 cl1 = clamp(oct_uv * res1, 0.5f, res1 - 0.5f);
    float2 uv1 = atlas_scale * mad(8.0f * cl1, 1.0f / res1, tile_off);
    float3 c1 = tex_atlas.SampleLevel(samp, uv1, mip1).xyz;

    return mad(c1 - c0, lod_frac, c0);
}

[numthreads(8, 4, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint g = group.x + ud[1].z;
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;

    uint e_t1_12 = table_slot(t1_base, 12u);
    ByteAddressBuffer cb_t1_12 = cbv_view(e_t1_12);
    uint cb_t1_12_base = cbv_shifted_base(e_t1_12);
    float4 c12_68 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 68u));

    uint e_t1_72 = table_slot(t1_base, 72u);
    ByteAddressBuffer cb_t1_72 = cbv_view(e_t1_72);
    uint cb_t1_72_base = cbv_base(e_t1_72);
    uint4 c72_496 = cb_t1_72.Load4(cb_t1_72_base + 496u);

    int probe_z_count = int(c72_496.y);
    bool tile_mode = (c72_496.z != 0u);

    uint tile_idx = (((uint(c12_68.x) + 15u) >> 4u) * ((uint(c12_68.y) + 15u) >> 4u)) + (g >> (tile_mode ? 2u : 3u));
    Buffer<float4> buf_t1_4 = ResourceDescriptorHeap[min(table_slot(t1_base, 4u), NULL_SLOT)];
    uint tile = asuint(buf_t1_4[min(tile_idx, MAX_ELEMENT)].x);

    uint local_x = ((g << 3u) & 8u) + tid.x;
    uint local_y = ((g & (tile_mode ? 2u : 6u)) << 1u) + tid.y;
    uint px = (tile & 65535u) + local_x;
    uint py = (tile >> 16u) + (tile_mode ? ((local_y << 1u) + ((tile + local_x) & 1u)) : local_y);
    uint2 pxy = uint2(px, py);

    float4 c72_16 = asfloat(cb_t1_72.Load4(cb_t1_72_base + 16u));
    if (float(px) > (c72_16.x - 1.0f) || float(py) > (c72_16.y - 1.0f))
        return;

    Texture2D<float4> tex_t0_344 = ResourceDescriptorHeap[min(table_slot(t0_base, 344u), NULL_SLOT)];
    float depth0 = tex_t0_344.Load(int3(pxy, 0)).x;

    uint2 uav_56_60 = table_lists.Load2(t1_base + 56u);
    RWTexture2D<float4> uav_t1_56 = ResourceDescriptorHeap[min(uav_56_60.x, NULL_SLOT)];
    RWTexture2D<float4> uav_t1_60 = ResourceDescriptorHeap[min(uav_56_60.y, NULL_SLOT)];
    uint4 c72_32 = cb_t1_72.Load4(cb_t1_72_base + 32u);
    bool pack_out = (c72_32.w != 0u);

    if (depth0 == 0.0f)
    {
        clear_main_output(pxy, pack_out, uav_t1_56, uav_t1_60);
        return;
    }

    float2 uv = saturate((float2(pxy) + 0.5f) * c72_16.zw);

    uint e_t0_492 = table_slot(t0_base, 492u);
    ByteAddressBuffer cb_t0_492 = cbv_view(e_t0_492);
    uint cb_t0_492_base = cbv_base(e_t0_492);
    uint2 c492_2520 = cb_t0_492.Load2(cb_t0_492_base + 2520u);
    if (c492_2520.x != 0u && c492_2520.y != 0u)
    {
        Texture2D<float4> tex_t0_224 = ResourceDescriptorHeap[min(table_slot(t0_base, 224u), NULL_SLOT)];
        uint tile_skip = asuint(tex_t0_224.Load(int3(pxy >> 4u, 0)).x);
        if (tile_skip != 0u)
        {
            clear_main_output(pxy, pack_out, uav_t1_56, uav_t1_60);
            return;
        }
    }

    float2 gpx_f = uv * c12_68.xy;
    uint2 gpx = uint2(gpx_f);
    float2 g_ndc = float2(
        mad(2.0f * c12_68.z, float(gpx.x) + 0.5f, -1.0f),
        mad(-2.0f * c12_68.w, float(gpx.y) + 0.5f, 1.0f));

    float4 c12_8 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 8u));
    float4 c12_24 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 24u));
    float3 c12_40 = asfloat(shifted_load3(cb_t1_12, cb_t1_12_base, 40u));

    float3 ray_dir = float3(
        mad(c12_8.z, g_ndc.x, mad(c12_8.w, g_ndc.y, c12_24.x)),
        mad(c12_24.y, g_ndc.x, mad(c12_24.z, g_ndc.y, c12_24.w)),
        mad(c12_40.x, g_ndc.x, mad(c12_40.y, g_ndc.y, c12_40.z)));

    uint c72_320_y = cb_t1_72.Load(cb_t1_72_base + 324u);
    bool use_alt_depth = (c72_320_y & 1u) != 0u;
    Texture2D<float4> tex_t0_376 = ResourceDescriptorHeap[min(table_slot(t0_base, 376u), NULL_SLOT)];
    float gbuf_depth = use_alt_depth
        ? asfloat(asuint(tex_t0_376.Load(int3(gpx, 0)).x) & 0x7FFFFFFFu)
        : tex_t0_344.Load(int3(gpx, 0)).x;

    Texture2D<float4> tex_t0_232 = ResourceDescriptorHeap[min(table_slot(t0_base, 232u), NULL_SLOT)];
    Texture2D<float4> tex_t0_280 = ResourceDescriptorHeap[min(table_slot(t0_base, 280u), NULL_SLOT)];
    Texture2D<float4> tex_t0_312 = ResourceDescriptorHeap[min(table_slot(t0_base, 312u), NULL_SLOT)];
    Texture2D<float4> tex_t0_380 = ResourceDescriptorHeap[min(table_slot(t0_base, 380u), NULL_SLOT)];

    uint gbuf2_y = asuint(tex_t0_232.Load(int3(gpx, 0)).y);
    float gbuf_280_w = tex_t0_280.Load(int3(gpx, 0)).w;
    float gbuf_312_w_f = tex_t0_312.Load(int3(gpx, 0)).w;
    uint gbuf_312_w_u = asuint(gbuf_312_w_f);
    float gbuf_380_y = tex_t0_380.Load(int3(gpx, 0)).y;

    bool flag_gbuf2_bit3 = ((gbuf2_y >> 3u) & 1u) != 0u;
    uint mat_type = uint(gbuf_280_w * 255.0f) & 31u;
    uint mat_flags = lookup_mat_flags(mat_type);

    float lin_z = c12_8.x * (1.0f / ((c12_8.y + 1.0f) - gbuf_depth));
    float3 rel_pos = ray_dir * lin_z;
    uint v921 = asuint(1.0f - gbuf_380_y);

    uint e_t0_124 = table_slot(t0_base, 124u);
    ByteAddressBuffer cb_t0_124 = cbv_view(e_t0_124);
    uint cb_t0_124_base = cbv_shifted_base(e_t0_124);

    uint e_t0_204 = table_slot(t0_base, 204u);
    ByteAddressBuffer cb_t0_204 = cbv_view(e_t0_204);
    uint cb_t0_204_base = cbv_shifted_base(e_t0_204);

    uint mf_out = mat_flags;
    float3 m_col = 0.0f;
    uint m_id = 0u;
    uint v925 = gbuf_312_w_u;

    if ((mat_flags & 128u) == 0u)
    {
        Texture2D<float4> tex_t0_452 = ResourceDescriptorHeap[min(table_slot(t0_base, 452u), NULL_SLOT)];
        float4 gbuf_452 = tex_t0_452.Load(int3(gpx, 0));

        if ((mat_flags & 9216u) != 0u)
        {
            uint bit_idx = uint(mad(c12_68.x, float(gpx.y), float(gpx.x)));
            Buffer<float4> buf_t0_48 = ResourceDescriptorHeap[min(table_slot(t0_base, 48u), NULL_SLOT)];
            uint word_48 = asuint(buf_t0_48[min(bit_idx >> 5u, MAX_ELEMENT)].x);
            bool bit_set = (word_48 & (1u << (bit_idx & 31u))) != 0u;

            if ((mat_flags & 8192u) != 0u)
            {
                m_id = uint(gbuf_452.x * 255.0f) & 127u;
                m_col = asfloat(shifted_load3(cb_t0_204, cb_t0_204_base, m_id * 48u + 16u)) * 0.001f;
                mf_out = mat_flags | 16u;
                v921 = asuint(1.0f - gbuf_312_w_f);
                v925 = asuint(gbuf_452.w);
            }
            else
            {
                m_id = shifted_load(cb_t0_124, cb_t0_124_base, 1500u);
                float val_828 = ((uint(gbuf_452.y * 255.0f) & 8u) == 0u) ? gbuf_452.z : 0.0f;
                float val_830 = 0.001f * (1.0f - val_828);
                m_col = asfloat(shifted_load3(cb_t0_204, cb_t0_204_base, m_id * 48u + 16u)) * val_830;
                mf_out = mat_flags | 1u;
                v921 = asuint(1.0f - gbuf_312_w_f);
                v925 = 0u;
                if (!bit_set && (mf_out & 1024u) == 0u)
                    v921 = asuint(1.0f - gbuf_380_y);
            }
        }
        else if ((mat_flags & 5u) == 5u || (mat_flags & 32769u) == 32769u || (mat_flags & 3u) == 3u || (mat_flags & 4097u) == 4097u)
        {
            v925 = 0u;
        }
        else if ((mat_flags & 12u) == 12u)
        {
            if ((mat_flags & 32u) != 0u)
            {
                uint idx539 = (uint(gbuf_452.w * 255.0f) << 8u) + uint(gbuf_452.z * 255.0f);
                m_id = shifted_load(cb_t0_124, cb_t0_124_base, (idx539 > 32767u) ? 1504u : 1508u);
                m_col = asfloat(shifted_load3(cb_t0_204, cb_t0_204_base, m_id * 48u + 16u)) * 0.001f;
            }
            if (0.0f < gbuf_312_w_f)
                mf_out = mat_flags | 16u;
        }
        else if ((mat_flags & 10u) == 10u)
        {
            if (0.0f < gbuf_312_w_f)
                mf_out = mat_flags | 16u;
        }
        else if ((mat_flags & 32832u) == 32832u)
        {
            v925 = 0u;
        }
        else if ((mat_flags & 4096u) != 0u)
        {
            v925 = 4096u;
        }
        else
        {
            v925 = 0u;
        }
    }

    uint e_t1_68 = table_slot(t1_base, 68u);
    ByteAddressBuffer cb_t1_68 = cbv_view(e_t1_68);
    uint cb_t1_68_base = cbv_base(e_t1_68);

    bool flag_1024 = ((mf_out >> 10u) & 1u) != 0u;

    float val_1030 = asfloat(v925);
    float val_1031 = 0.0f;
    if ((mf_out & 32u) == 0u && (mf_out & 128u) == 0u)
    {
        if (((mf_out >> 4u) & 1u) == 0u)
        {
            val_1030 = 0.0f;
        }
        else
        {
            val_1030 = saturate(asfloat(v921) * asfloat(v925));
            float x987 = 0.2f * val_1030;
            if (x987 > 0.0f)
            {
                float denom997 = max(0.0001f, x987);
                float x999 = saturate(val_1030 + val_1030);
                float x1004 = mad(x999 * x999, asfloat(0x3DBB208Eu), asfloat(0xBDC4F9D9u));
                float x1011 = exp2(x1004 / denom997);
                val_1031 = (0.25f * x1011) * mad(x1011, x1011, 3.0f);
            }
        }
    }

    float3 ss_rgb = float3(val_1031, val_1031, val_1031);
    if ((mf_out & 32u) == 0u)
    {
        if (m_col.x > 0.0f || m_col.y > 0.0f || m_col.z > 0.0f)
        {
            float3 k_1058 = asfloat(shifted_load3(cb_t0_204, cb_t0_204_base, m_id * 48u + 36u));
            float3 mc_safe = max(asfloat(0x38D1B717u), m_col);
            float e_1094 = safe_pow2(1.0f - val_1030, k_1058.x);
            float num_1096 = mad(k_1058.z - k_1058.y, e_1094, k_1058.y) * asfloat(0xBEF6384Fu);
            float3 exps = exp2(num_1096 / mc_safe);
            ss_rgb = (0.25f * exps) * mad(exps, exps, 3.0f);
        }
        else
        {
            ss_rgb = 0.0f;
        }
    }

    uint mf_1176 = ((asfloat(v921) < 1.0f) && flag_1024) ? (mf_out & 522239u) : mf_out;
    uint gbuf2_low3 = gbuf2_y & 7u;
    uint gbuf2_low2 = gbuf2_y & 3u;
    bool cond_1408 = (gbuf2_low2 != 1u) || (gbuf2_low3 == 4u) || ((mf_1176 & 11264u) != 0u) || ((mf_1176 & 262168u) == 0u);

    float3 ss_out = 0.0f;
    uint flag_1423 = 0u;
    if (!cond_1408)
    {
        ss_out = ss_rgb * asfloat(0x3F747643u);
        flag_1423 = (gbuf2_low3 == 3u) ? 1u : 0u;
    }

    uint e_t0_112 = table_slot(t0_base, 112u);
    ByteAddressBuffer cb_t0_112 = cbv_view(e_t0_112);
    uint cb_t0_112_base = cbv_shifted_base(e_t0_112);

    Texture2D<float4> tex_t1_20 = ResourceDescriptorHeap[min(table_slot(t1_base, 20u), NULL_SLOT)];
    float4 norm_1225 = tex_t1_20.Load(int3(pxy, 0));

    uint n_u = (uint(norm_1225.b * 255.0f) << 16u) | (uint(norm_1225.g * 255.0f) << 8u) | uint(norm_1225.r * 255.0f);
    float2 n_oct = mad(asfloat(0x3A000801u), float2(n_u & 4095u, (n_u >> 12u) & 4095u), -1.0f);
    float3 normal = oct_decode(n_oct);
    float n_w = float(uint(norm_1225.a * 255.0f) & 127u) * asfloat(0x3C010204u);
    float n_w2_clamped = max(asfloat(0x3A83126Fu), n_w * n_w);

    float c72_96_z = asfloat(cb_t1_72.Load(cb_t1_72_base + 104u));
    uint3 c112_1796 = shifted_load3(cb_t0_112, cb_t0_112_base, 1796u);
    uint grid_w = c112_1796.x;
    uint grid_h = c112_1796.y;
    float grid_step = float(c112_1796.z);

    uint bn_idx = ((c72_32.z & 7u) << 14u) | ((py & 127u) << 7u) | ((tile + local_x) & 127u);
    Buffer<float4> buf_t0_192 = ResourceDescriptorHeap[min(table_slot(t0_base, 192u), NULL_SLOT)];
    uint bn_word = asuint(buf_t0_192[min(bn_idx, MAX_ELEMENT)].x);

    float bn_x = (float((bn_word >> 8u) & 255u) + 0.5f) * 0.00390625f;
    float bn_y = (float(bn_word & 255u) + 0.5f) * 0.00390625f;
    uint bn_z_bits = asuint((float((bn_word >> 16u) & 255u) + 0.5f) * 0.00390625f);
    float2 jitter_dir = mad(float2(bn_x, bn_y), 2.0f, -1.0f) * c72_96_z;

    uint2 jpx = uint2(
        uint(mad(grid_step, jitter_dir.x, gpx_f.x)),
        uint(mad(grid_step, jitter_dir.y, gpx_f.y)));
    float2 j_ndc = float2(
        mad(2.0f * c12_68.z, float(jpx.x) + 0.5f, -1.0f),
        mad(-2.0f * c12_68.w, float(jpx.y) + 0.5f, 1.0f));
    float3 j_ray_dir = float3(
        mad(c12_8.z, j_ndc.x, mad(c12_8.w, j_ndc.y, c12_24.x)),
        mad(c12_24.y, j_ndc.x, mad(c12_24.z, j_ndc.y, c12_24.w)),
        mad(c12_40.x, j_ndc.x, mad(c12_40.y, j_ndc.y, c12_40.z)));

    float j_depth = use_alt_depth
        ? asfloat(asuint(tex_t0_376.Load(int3(jpx, 0)).x) & 0x7FFFFFFFu)
        : tex_t0_344.Load(int3(jpx, 0)).x;
    float j_lin_z = c12_8.x * (1.0f / ((c12_8.y + 1.0f) - j_depth));
    float3 j_rel_pos = j_ray_dir * j_lin_z;
    float j_plane_dist = abs(dot(j_rel_pos - rel_pos, normal)) / lin_z;
    float jit_weight = mad(exp2(-10000.0f * (j_plane_dist * j_plane_dist)), 0.75f, 0.25f);

    float inv_grid_step = 1.0f / grid_step;
    float2 probe_coord = gpx_f * inv_grid_step + float2(jitter_dir.y, jitter_dir.x) * jit_weight;

    int grid_w_max = int(grid_w) - 1;
    int grid_h_max = int(grid_h) - 1;
    int probe_x0 = int(probe_coord.x - 0.5f);
    int probe_y0 = int(probe_coord.y - 0.5f);
    float safe_lin_z = max(asfloat(0x3727C5ACu), lin_z);
    float inv_safe_lin_z = 1.0f / safe_lin_z;
    float neg_43_inv_safe_z = asfloat(0xBFAAAAABu) * inv_safe_lin_z;
    float2 grid_dim_f = float2(float(grid_w), float(grid_h));

    uint e_t0_140 = table_slot(t0_base, 140u);
    ByteAddressBuffer cb_t0_140 = cbv_view(e_t0_140);
    uint cb_t0_140_base = cbv_shifted_base(e_t0_140);

    ProbeReservoir res;
    res.r_idx = int4(-1, -1, -1, -1);
    res.r_w = float4(0.0f, 0.0f, 0.0f, 0.0f);
    res.best_cell = -1;
    res.picked_cell = -1;
    res.total_w = 0.0f;
    res.best_geom_w = 0.0f;

    if (probe_z_count > 0)
    {
        uint layer_stride = grid_h * grid_w;
        for (int dy = 0; dy < 2; ++dy)
        {
            int cx = clamp_probe(probe_x0 + dy, grid_w_max);
            for (int dx = 0; dx < 2; ++dx)
            {
                int cy = clamp_probe(probe_y0 + dx, grid_h_max);
                uint cell_idx = uint(cy) * grid_w + uint(cx);
                for (int dz = 0; dz < probe_z_count; ++dz, cell_idx += layer_stride)
                {
                    if (!eval_probe_cell(cell_idx, cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
                                         rel_pos, lin_z, inv_safe_lin_z, neg_43_inv_safe_z, normal, grid_dim_f, probe_coord, bn_z_bits, res))
                        break;
                }
            }
        }

        if (res.r_w.x == 0.0f)
        {
            float d_px = (0.5f - probe_coord.x) + floor(probe_coord.x);
            int step_x = (d_px < 0.0f) ? -1 : ((d_px > 0.0f) ? 1 : 0);
            int cx = clamp_probe(int(probe_coord.x) + step_x, grid_w_max);
            int cy = clamp_probe(int(probe_coord.y), grid_h_max);
            uint cell_idx = uint(cy) * grid_w + uint(cx);
            res.total_w = 0.0f;
            for (int dz = 0; dz < probe_z_count; ++dz, cell_idx += layer_stride)
            {
                if (!eval_probe_cell(cell_idx, cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
                                     rel_pos, lin_z, inv_safe_lin_z, neg_43_inv_safe_z, normal, grid_dim_f, probe_coord, bn_z_bits, res))
                    break;
            }

            if (res.total_w == 0.0f)
            {
                float d_py = (0.5f - probe_coord.y) + floor(probe_coord.y);
                int step_y = (d_py < 0.0f) ? -1 : ((d_py > 0.0f) ? 1 : 0);
                int cx2 = clamp_probe(int(probe_coord.x), grid_w_max);
                int cy2 = clamp_probe(int(probe_coord.y) + step_y, grid_h_max);
                uint cell_idx2 = uint(cy2) * grid_w + uint(cx2);
                res.total_w = 0.0f;
                for (int dz = 0; dz < probe_z_count; ++dz, cell_idx2 += layer_stride)
                {
                    if (!eval_probe_cell(cell_idx2, cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
                                         rel_pos, lin_z, inv_safe_lin_z, neg_43_inv_safe_z, normal, grid_dim_f, probe_coord, bn_z_bits, res))
                        break;
                }
            }
        }
    }

    int chosen_cell_i = (res.picked_cell != -1) ? res.picked_cell : res.best_cell;
    uint chosen_cell = uint(chosen_cell_i);
    bool any_probe_hit = (res.total_w != 0.0f);

    Texture2D<float4> tex_t0_400 = ResourceDescriptorHeap[min(table_slot(t0_base, 400u), NULL_SLOT)];
    float3 n_xp = mad(tex_t0_400.Load(int3(px + 1u, py, 0)).xyz, 2.0f, -1.0f);
    float3 n_xm = mad(tex_t0_400.Load(int3(px - 1u, py, 0)).xyz, 2.0f, -1.0f);
    float3 n_yp = mad(tex_t0_400.Load(int3(px, py + 1u, 0)).xyz, 2.0f, -1.0f);
    float3 n_ym = mad(tex_t0_400.Load(int3(px, py - 1u, 0)).xyz, 2.0f, -1.0f);
    float3 n_c  = mad(tex_t0_400.Load(int3(px, py, 0)).xyz, 2.0f, -1.0f);

    float w_xp = (dot(n_xp, normal) > 0.0f) ? 0.8f : 0.0f;
    float w_xm = (dot(n_xm, normal) > 0.0f) ? 0.8f : 0.0f;
    float w_yp = (dot(n_yp, normal) > 0.0f) ? 0.8f : 0.0f;
    float w_ym = (dot(n_ym, normal) > 0.0f) ? 0.8f : 0.0f;
    float inv_w_sum = 1.0f / (1.0f + w_xp + w_xm + w_yp + w_ym);

    float3 avg_dir = (n_c + w_xp * n_xp + w_xm * n_xm + w_yp * n_yp + w_ym * n_ym) * inv_w_sum;
    float avg_len = (length(n_c) + w_xp * length(n_xp) + w_xm * length(n_xm) + w_yp * length(n_yp) + w_ym * length(n_ym)) * inv_w_sum;
    float dir_len2 = dot(avg_dir, avg_dir);
    float3 avg_n = (dir_len2 > 0.0f) ? (avg_dir * (avg_len * rsqrt(dir_len2))) : 0.0f;
    float ao_len = length(avg_n);

    float4 c72_224 = asfloat(cb_t1_72.Load4(cb_t1_72_base + 224u));
    float4 c72_240 = asfloat(cb_t1_72.Load4(cb_t1_72_base + 240u));

    float3 shaded_n = normal;
    float ao_pow = ao_len;
    float sh_w = -1.0f;
    if (ao_len < 1.0f)
    {
        float c68_80_y = asfloat(cb_t1_68.Load(cb_t1_68_base + 84u));
        float s_2849 = saturate((c12_68.y * (0.05f * c68_80_y)) * inv_safe_lin_z);
        float min_ao = flag_gbuf2_bit3 ? c72_224.y : asfloat(c72_496.w);
        ao_pow = safe_pow2(ao_len, mad(min_ao - c72_224.x, s_2849, c72_224.x));

        float c72_208_w = asfloat(cb_t1_72.Load(cb_t1_72_base + 220u));
        float blend_2898 = cond_1408 ? c72_208_w : mad(c72_240.z - c72_208_w, saturate(val_1030 * 2.0f), c72_208_w);
        float b_2901 = mad(blend_2898, ao_pow - 1.0f, 1.0f);
        if (b_2901 > 0.0f)
        {
            float3 bent_dir = avg_n / ao_pow;
            shaded_n = normalize(mad(normal - bent_dir, b_2901, bent_dir));
        }
        sh_w = saturate(1.0f - b_2901);
    }

    float w2 = sh_w * sh_w;
    float w3 = w2 * sh_w;
    float w4 = w2 * w2;
    float sh0 = asfloat(0x3F62DFC6u) * (1.0f - w2);
    float zh_1 = asfloat(0x3EFA2A1Cu) * (1.0f - w3);
    float sh1 = (asfloat(0x40060A92u) * shaded_n.y) * zh_1;
    float sh2 = (asfloat(0x40060A92u) * shaded_n.x) * zh_1;
    float sh3 = (asfloat(0x40060A92u) * shaded_n.z) * zh_1;
    float zh_2 = mad(3.0f, 1.0f - w4, -(2.0f * (1.0f - w2)));
    float sh4 = ((asfloat(0x3F5BAB7Eu) * shaded_n.y) * shaded_n.z) * zh_2;
    float sh5 = ((asfloat(0x3F5BAB7Eu) * shaded_n.x) * shaded_n.z) * zh_2;
    float sh6 = ((asfloat(0x3F5BAB7Eu) * shaded_n.x) * shaded_n.y) * zh_2;
    float sh7 = (asfloat(0x3EDBAB7Eu) * (shaded_n.x * shaded_n.x - shaded_n.y * shaded_n.y)) * zh_2;
    float sh8 = mad(shaded_n.z * shaded_n.z, asfloat(0x3F3E3D5Eu), asfloat(0xBE7DA728u)) * zh_2;

    uint e_t0_132 = table_slot(t0_base, 132u);
    ByteAddressBuffer cb_t0_132 = cbv_view(e_t0_132);
    uint cb_t0_132_base = cbv_shifted_base(e_t0_132);

    float3 sh_rgb_acc = 0.0f;
    float sh_w_acc = 0.0f;
    for (int slot = 0; slot < 4; ++slot)
    {
        float rw = (slot == 0) ? res.r_w.x : (slot == 1) ? res.r_w.y : (slot == 2) ? res.r_w.z : res.r_w.w;
        int ri   = (slot == 0) ? res.r_idx.x : (slot == 1) ? res.r_idx.y : (slot == 2) ? res.r_idx.z : res.r_idx.w;
        if (rw > 0.0f && ri != -1)
        {
            sh_w_acc += rw;
            float3 c = eval_sh_probe(cb_t0_132_base + uint(ri) * 56u, cb_t0_132,
                                     sh0, sh1, sh2, sh3, sh4, sh5, sh6, sh7, sh8);
            c = float3(c.r > 1.0f ? sqrt(c.r) : c.r,
                       c.g > 1.0f ? sqrt(c.g) : c.g,
                       c.b > 1.0f ? sqrt(c.b) : c.b);
            sh_rgb_acc += c * rw;
        }
    }

    uint e_t0_92 = table_slot(t0_base, 92u);
    ByteAddressBuffer cb_t0_92 = cbv_view(e_t0_92);
    uint cb_t0_92_base = cbv_shifted_base(e_t0_92);
    float2 exposure_pair = asfloat(shifted_load2(cb_t0_92, cb_t0_92_base, 0u));
    float exposure = exposure_pair.x;
    float inv_exposure = exposure_pair.y;

    float3 irr;
    if (sh_w_acc > 0.0f)
    {
        float3 c = sh_rgb_acc / sh_w_acc;
        c = float3(c.r > 1.0f ? c.r * c.r : c.r,
                   c.g > 1.0f ? c.g * c.g : c.g,
                   c.b > 1.0f ? c.b * c.b : c.b);
        irr = (c * asfloat(0x3EA2F983u)) * exposure;
    }
    else
    {
        float3 c = eval_sh_probe(safe_cell_addr(cb_t0_132_base, chosen_cell_i, 56u), cb_t0_132,
                                 sh0, sh1, sh2, sh3, sh4, sh5, sh6, sh7, sh8);
        irr = (c * asfloat(0x3EA2F983u)) * exposure;
    }

    if (!cond_1408)
    {
        Buffer<float4> buf_t1_16 = ResourceDescriptorHeap[min(table_slot(t1_base, 16u), NULL_SLOT)];
        float3 ss_acc = 0.0f;
        float ss_w_acc = 0.0f;
        for (int slot = 0; slot < 4; ++slot)
        {
            float rw = (slot == 0) ? res.r_w.x : (slot == 1) ? res.r_w.y : (slot == 2) ? res.r_w.z : res.r_w.w;
            int ri   = (slot == 0) ? res.r_idx.x : (slot == 1) ? res.r_idx.y : (slot == 2) ? res.r_idx.z : res.r_idx.w;
            if (rw > 0.0f)
            {
                ss_w_acc += rw;
                uint w9 = asuint(buf_t1_16[min(uint(ri), MAX_ELEMENT)].x);
                ss_acc += unpack_rgb9e5(w9) * rw;
            }
        }
        float3 ss_irr = (ss_w_acc > 0.0f)
            ? (ss_acc / ss_w_acc)
            : unpack_rgb9e5(asuint(buf_t1_16[min(chosen_cell, MAX_ELEMENT)].x));
        irr += (ss_irr * ss_out) * exposure;
    }

    float c112_1860 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1860u));
    float4 c72_416 = asfloat(cb_t1_72.Load4(cb_t1_72_base + 416u));
    float c72_464_z = asfloat(cb_t1_72.Load(cb_t1_72_base + 472u));
    float3 c112_2016 = asfloat(shifted_load3(cb_t0_112, cb_t0_112_base, 2016u));

    float t_4002 = saturate(mad(lin_z, c72_416.z, c72_416.w));
    float t_4004 = saturate(mad(lin_z, c72_416.x, c72_416.y));
    float t_4014 = mad(c72_464_z, t_4002 - t_4004, t_4004);
    float3 col_out = mad(c112_2016, flag_gbuf2_bit3 ? t_4014 : 0.0f, irr);

    // Late evaluation of world_pos & fog_tint to keep VGPR live ranges short across probe loops.
    float3 cam_origin = asfloat(cb_t1_68.Load3(cb_t1_68_base + 192u));
    float3 world_pos = rel_pos - cam_origin;

    if (c112_1860 > 0.0f)
    {
        float2 c72_432 = asfloat(cb_t1_72.Load2(cb_t1_72_base + 432u));
        float3 c124_1276 = asfloat(shifted_load3(cb_t0_124, cb_t0_124_base, 1276u));
        float c112_1868 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1868u));
        float c492_2208_w = asfloat(cb_t0_492.Load(cb_t0_492_base + 2220u));
        float4 c492_2224 = asfloat(cb_t0_492.Load4(cb_t0_492_base + 2224u));
        float4 c492_2256 = asfloat(cb_t0_492.Load4(cb_t0_492_base + 2256u));
        float3 c492_2880_yzw = asfloat(cb_t0_492.Load3(cb_t0_492_base + 2884u));

        float sky_h = safe_pow2(saturate(mad(world_pos.z, c72_432.x, c72_432.y)), c112_1868);
        float lod_4085 = c492_2208_w * saturate(1.0f - sky_h);
        float2 uv_4072 = float2(mad(c492_2224.z, world_pos.x, c492_2224.x), mad(c492_2224.w, world_pos.y, c492_2224.y));

        Texture2D<float4> tex_t0_368 = ResourceDescriptorHeap[min(table_slot(t0_base, 368u), NULL_SLOT)];
        float3 sky_4101 = tex_t0_368.SampleLevel(s1, uv_4072, lod_4085).xyz;

        float scale_4121 = c112_1860 * (t_4014 * ao_pow);
        float f_4124 = mad(saturate(1.0f - (0.1f - normal.z)), sky_h, saturate(0.1f - normal.z));
        float3 sky_rgb = (mad(sky_4101, scale_4121, c492_2880_yzw) * c124_1276) * f_4124;

        float fade_4175 = 1.0f;
        if (c492_2256.z != -1.0f)
        {
            float d_4163 = length(world_pos.xy - c492_2256.xy);
            float s_4172 = saturate(mad(c492_2256.z, d_4163, -c492_2256.w) / (1.0f - c492_2256.w));
            fade_4175 = mad(s_4172 * s_4172, mad(-2.0f, s_4172, 3.0f), 0.0001f);
        }
        col_out = mad(sky_rgb, fade_4175, col_out);
    }

    float4 c112_1944 = asfloat(shifted_load4(cb_t0_112, cb_t0_112_base, 1944u));
    float4 c112_1960 = asfloat(shifted_load4(cb_t0_112, cb_t0_112_base, 1960u));
    float4 c112_1976 = asfloat(shifted_load4(cb_t0_112, cb_t0_112_base, 1976u));

    float2 c124_1772 = asfloat(shifted_load2(cb_t0_124, cb_t0_124_base, 1772u));
    float c124_1744 = asfloat(shifted_load(cb_t0_124, cb_t0_124_base, 1744u));
    float3 c124_1756 = asfloat(shifted_load3(cb_t0_124, cb_t0_124_base, 1756u));

    float2 h_uv = float2(mad(c124_1756.y, world_pos.x, c124_1772.x), mad(c124_1756.z, world_pos.y, c124_1772.y));
    Texture2D<float4> tex_t0_208 = ResourceDescriptorHeap[min(table_slot(t0_base, 208u), NULL_SLOT)];
    Texture2D<float4> tex_t0_428 = ResourceDescriptorHeap[min(table_slot(t0_base, 428u), NULL_SLOT)];
    float h208 = tex_t0_208.SampleLevel(s0, h_uv, 0.0f).x;
    float h428 = tex_t0_428.SampleLevel(s0, h_uv, 0.0f).x;

    float val_1306 = saturate(h428 * c112_1944.w);
    float inv_1267 = 1.0f / c112_1944.z;
    if (isinf(inv_1267))
        inv_1267 = abs(inv_1267);
    float val_1363 = mad(-c112_1944.z, h428, mad(-(c124_1756.x - c124_1744), h208, world_pos.z - c124_1744) - c112_1976.w);
    float val_1372 = saturate((val_1363 == 0.0f || inv_1267 == 0.0f) ? 0.0f : (inv_1267 * val_1363));

    float t_1270 = saturate(mad(lin_z, c112_1944.x, c112_1944.y));
    float t_1279 = max(0.0f, (flag_gbuf2_bit3 ? 0.0f : 1.0f) - t_1270);
    float3 c_1281 = mad(float3(c112_1960.w, c112_1976.x, c112_1976.y) - c112_1960.xyz, t_1279, c112_1960.xyz);
    float3 fog_tint = mad(mad(1.0f - c_1281, val_1372, c_1281 - 1.0f), val_1306, 1.0f);

    float3 out_col = (col_out * fog_tint) * inv_exposure;
    if (pack_out)
        uav_t1_60[pxy] = asfloat(pack_r9g9b9e5(out_col)).xxxx;
    else
        uav_t1_56[pxy] = float4(out_col, 0.0f);

    float c72_128_x = asfloat(cb_t1_72.Load(cb_t1_72_base + 128u));
    Buffer<float4> buf_t0_184 = ResourceDescriptorHeap[min(table_slot(t0_base, 184u), NULL_SLOT)];
    uint val_184_y = asuint(buf_t0_184[min(chosen_cell, MAX_ELEMENT)].y);

    Texture2D<float4> tex_t1_32 = ResourceDescriptorHeap[min(table_slot(t1_base, 32u), NULL_SLOT)];
    uint mask_32_y = asuint(tex_t1_32.Load(int3(pxy, 0)).y);
    bool flag_4365 = ((mask_32_y >> 3u) & 1u) != 0u;
    bool flag_4382 = (mask_32_y & 4u) == 0u;

    float ndot_bent = dot(shaded_n * ao_len, normal);
    float sat_4364 = saturate(ndot_bent * asfloat(0x3F969696u));
    float exp_4366 = safe_pow2(mad(asfloat(0xBB808081u), float(val_184_y), 1.0f), c72_128_x);
    uint packed_4373 = (any_probe_hit ? 128u : 0u) | (uint(sat_4364 * 7.0f) << 4u) | uint(exp_4366 * 15.0f);

    RWTexture2D<float4> uav_t1_44 = ResourceDescriptorHeap[min(table_slot(t1_base, 44u), NULL_SLOT)];
    uav_t1_44[pxy] = float4(asfloat(packed_4373), 0.0f, 0.0f, 0.0f);

    RWTexture2D<float4> uav_t1_48 = ResourceDescriptorHeap[min(table_slot(t1_base, 48u), NULL_SLOT)];
    if (flag_4382)
        uav_t1_48[pxy] = 0.0f;

    if (!flag_4382 || flag_4365)
    {
        float3 v_dir = normalize(rel_pos);
        Texture2D<float4> tex_t0_316 = ResourceDescriptorHeap[min(table_slot(t0_base, 316u), NULL_SLOT)];
        float2 atlas_scale = asfloat(shifted_load2(cb_t0_112, cb_t0_112_base, 1812u));
        float c72_256_y = asfloat(cb_t1_72.Load(cb_t1_72_base + 260u));

        uint bent_norm_u = cb_t0_140.Load(safe_cell_addr(cb_t0_140_base, chosen_cell_i, 12u) + 8u);
        float3 cell_n = normalize(mad(
            asfloat(0x3C008081u),
            float3(bent_norm_u & 255u, (bent_norm_u >> 8u) & 255u, (bent_norm_u >> 16u) & 255u),
            -1.0f));

        if (!flag_4382)
        {
            float x_4410 = min(10.0f, asfloat(0x3CA3D70Au) * lin_z);
            float e_pos = exp2(asfloat(0x3FB8AA3Bu) * x_4410);
            float e_neg = exp2(asfloat(0xBFB8AA3Bu) * x_4410);
            float th = saturate((e_pos - e_neg) / (e_pos + e_neg));
            float th2 = th * th;

            Texture2D<float4> tex_t1_40 = ResourceDescriptorHeap[min(table_slot(t1_base, 40u), NULL_SLOT)];
            float4 norm_4424 = tex_t1_40.Load(int3(pxy, 0));
            float rough_4453 = max(asfloat(0x3A83126Fu), norm_4424.w * norm_4424.w);

            uint n40_u = (uint(norm_4424.b * 255.0f) << 16u) | (uint(norm_4424.g * 255.0f) << 8u) | uint(norm_4424.r * 255.0f);
            float2 n40_oct = mad(asfloat(0x3A000801u), float2(n40_u & 4095u, (n40_u >> 12u) & 4095u), -1.0f);
            float3 oct_n = oct_decode(n40_oct);

            float s_4544 = (flag_1423 == 0u)
                ? max(c72_224.z, c72_224.w * th2)
                : max(c72_240.x, c72_240.y * th2);

            float3 refl = v_dir - (2.0f * dot(v_dir, oct_n)) * oct_n;
            float refl_scale = safe_pow2(saturate(ndot_bent), s_4544);
            float2 oct_uv = hemisphere_oct_encode(rotate_to_local_hemisphere(refl, cell_n));
            float3 ibl_48 = sample_probe_atlas(tex_t0_316, s0, chosen_cell, atlas_scale, oct_uv, rough_4453, c72_256_y);
            uav_t1_48[pxy] = float4(ibl_48 * refl_scale, 0.0f);
        }

        if (flag_4365)
        {
            float3 refl_d = v_dir - (2.0f * dot(v_dir, normal)) * normal;
            float2 oct_uv_d = hemisphere_oct_encode(rotate_to_local_hemisphere(refl_d, cell_n));
            float3 ibl_52 = sample_probe_atlas(tex_t0_316, s0, chosen_cell, atlas_scale, oct_uv_d, n_w2_clamped, c72_256_y);
            RWTexture2D<float4> uav_t1_52 = ResourceDescriptorHeap[min(table_slot(t1_base, 52u), NULL_SLOT)];
            uav_t1_52[pxy] = float4(ibl_52, 0.0f);
        }
    }

    if (((px | py) & 1u) == 0u)
    {
        uint2 c_xy = cb_t0_140.Load2(safe_cell_addr(cb_t0_140_base, chosen_cell_i, 12u));
        uint c_word = c_xy.x;
        float c_lin_z = asfloat(c_xy.y);
        float denom_5248 = asfloat(cb_t0_492.Load(cb_t0_492_base + 2764u));

        Buffer<float4> buf_t1_0 = ResourceDescriptorHeap[min(table_slot(t1_base, 0u), NULL_SLOT)];
        uint c_packed = asuint(buf_t1_0[min(chosen_cell, MAX_ELEMENT)].x);

        float2 c_ndc = float2(
            mad(2.0f * c12_68.z, float(c_word & 8191u) + 0.5f, -1.0f),
            mad(-2.0f * c12_68.w, float((c_word >> 13u) & 8191u) + 0.5f, 1.0f));
        float c_ray_z = mad(c12_40.x, c_ndc.x, mad(c12_40.y, c_ndc.y, c12_40.z));

        float q0 = saturate(float(c_packed & 63u) * asfloat(0x3C820821u));
        float q1 = saturate(float((c_packed >> 6u) & 31u) * asfloat(0x3D042108u));
        float q2 = saturate(float((c_packed >> 11u) & 31u) * asfloat(0x3D042108u));

        float c_plane = mad(denom_5248, q0, mad(-c_ray_z, c_lin_z, rel_pos.z));
        float q0_new = saturate(c_plane / denom_5248);
        uint out_rgb655 = (uint(q2 * 31.0f) << 11u) | (uint(q1 * 31.0f) << 6u) | uint(q0_new * 63.0f);

        RWTexture2D<float4> uav_t1_64 = ResourceDescriptorHeap[min(table_slot(t1_base, 64u), NULL_SLOT)];
        uav_t1_64[uint2((px + 1u) >> 1u, (py + 1u) >> 1u)] = asfloat(out_rgb655).xxxx;
    }
}
