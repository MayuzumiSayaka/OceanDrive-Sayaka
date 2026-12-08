// 2dc364df5d3278b8, compute: Spatial reservoir resampling & irradiance/reflection resolve.
// [numthreads(8, 4, 1)], 0 LDS, 0 barriers.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].z = group-base x)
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

float3 oct_decode(float2 p)
{
    float nz = 1.0f - abs(p.x) - abs(p.y);
    float t = saturate(-nz);
    float nx = p.x + ((p.x >= 0.0f) ? -t : t);
    float ny = p.y + ((p.y >= 0.0f) ? -t : t);
    return normalize(float3(nx, ny, nz));
}

float3 unpack_oct12_dir(float3 rgb)
{
    uint r = uint(rgb.r * 255.0f);
    uint g = uint(rgb.g * 255.0f);
    uint b = uint(rgb.b * 255.0f);
    uint rgb24 = (b << 16u) | (g << 8u) | r;
    float2 oct = mad(asfloat(0x3A000801u), float2(rgb24 & 4095u, (rgb24 >> 12u) & 4095u), -1.0f);
    return oct_decode(oct);
}

float3 unpack_snorm8_dir(uint packed)
{
    float3 d = mad(asfloat(0x3C008081u),
        float3(packed & 255u, (packed >> 8u) & 255u, (packed >> 16u) & 255u), -1.0f);
    return normalize(d);
}

float3 unpack_rgb655(uint v)
{
    return float3(
        saturate(float(v & 63u) * asfloat(0x3C820821u)),
        saturate(float((v >> 6u) & 31u) * asfloat(0x3D042108u)),
        saturate(float((v >> 11u) & 31u) * asfloat(0x3D042108u)));
}

float3 decode_ray(float2 ndc, float4 c8, float4 c24, float3 c40)
{
    return float3(
        mad(c8.z, ndc.x, mad(c8.w, ndc.y, c24.x)),
        mad(c24.y, ndc.x, mad(c24.z, ndc.y, c24.w)),
        mad(c40.x, ndc.x, mad(c40.y, ndc.y, c40.z)));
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

void clear_output(uint2 px, bool pack_out, RWTexture2D<float4> uav_packed, RWTexture2D<float4> uav_float)
{
    if (pack_out)
        uav_packed[px] = 0.0f;
    else
        uav_float[px] = 0.0f;
}

struct ReservoirState
{
    int4 best_idx;
    float4 ris_w;
    int max_cell;
    float max_target;
    int chosen_cell;
    float w_sum;
};

void sample_reservoir_cell(
    int cell_base,
    int num_layers,
    uint dim0,
    uint dim1,
    ByteAddressBuffer cb_t0_140,
    uint cb_t0_140_base,
    float4 c12_68,
    float4 c12_8,
    float4 c12_24,
    float3 c12_40,
    uint rng_seed_bias,
    float3 normal,
    float neg_ndotv,
    float lin_z_ds,
    float inv_lin_z_ds,
    float safe_lin_z_ds,
    float2 grid_pos_f,
    inout ReservoirState st)
{
    for (int layer = 0; layer < num_layers; ++layer)
    {
        int cell_idx = (int(dim0) * layer) * int(dim1) + cell_base;
        uint3 elem = shifted_load3(cb_t0_140, cb_t0_140_base, uint(cell_idx) * 12u);
        float elem_z = asfloat(elem.y);
        if (elem_z < 0.0f)
            break;

        uint ex = elem.x & 8191u;
        uint ey = (elem.x >> 13u) & 8191u;
        float3 s_norm = unpack_snorm8_dir(elem.z);

        float2 s_coord = float2(c12_68.z * (float(ex) + 0.5f), c12_68.w * (float(ey) + 0.5f));
        float2 s_ndc = float2(
            mad(2.0f * c12_68.z, float(ex) + 0.5f, -1.0f),
            mad(-2.0f * c12_68.w, float(ey) + 0.5f, 1.0f));
        float3 s_pos = decode_ray(s_ndc, c12_8, c12_24, c12_40) * elem_z;

        float2 dg = float2(
            mad(float(dim0), s_coord.x, -grid_pos_f.x),
            mad(float(dim1), s_coord.y, -grid_pos_f.y));
        float spatial_w = exp2(asfloat(0xC038AA3Bu) * dot(dg, dg));

        float plane_dist = mad(s_pos.x, normal.x, mad(s_pos.y, normal.y, mad(s_pos.z, normal.z, neg_ndotv)));
        float rel_plane = abs(plane_dist) * inv_lin_z_ds;
        float plane_w = exp2(-500000.0f * (rel_plane * rel_plane));

        float ndot_p = max(0.0f, dot(s_norm, normal));
        float ndot_w = max(0.5f, ndot_p);
        float dz = abs(elem_z - lin_z_ds);
        float z_w = saturate(mad(asfloat(0x3FAAAAABu), -(dz / safe_lin_z_ds), 1.0f));

        float target_w = ndot_w * (1.0f / (dz + 1.0f));
        float ris_sample_w = ((ndot_p * ndot_p) * spatial_w * plane_w) * z_w;

        if (target_w > st.max_target)
        {
            st.max_target = target_w;
            st.max_cell = cell_idx;
        }

        if (ris_sample_w > 0.0f)
        {
            float new_w_sum = ris_sample_w + st.w_sum;

            uint h = ((uint(cell_idx) + rng_seed_bias) & 0x00ffffffu) * 12616645u + 1013904223u;
            h ^= (h >> 12u);
            h = (h & 0x00ffffffu) * 12616645u + 1289706101u;
            h ^= (h >> 12u);
            h = (h & 0x00ffffffu) * 12616645u + 1640531513u;
            uint rng_i = (h & 0x00ffffffu) ^ (h >> 12u);
            float rng_u = float(rng_i) * asfloat(0x33800000u);

            uint min_slot = (st.ris_w.y < st.ris_w.x) ? 1u : 0u;
            float min_w = (min_slot == 1u) ? st.ris_w.y : st.ris_w.x;
            if (st.ris_w.z < min_w) { min_slot = 2u; min_w = st.ris_w.z; }
            if (st.ris_w.w < min_w) { min_slot = 3u; min_w = st.ris_w.w; }

            float key = exp2(log2(rng_u) * (1.0f / ris_sample_w));
            if (rng_u < ris_sample_w * (1.0f / new_w_sum))
                st.chosen_cell = cell_idx;
            st.w_sum = new_w_sum;

            if (key > min_w)
            {
                if (min_slot == 0u)      { st.best_idx.x = cell_idx; st.ris_w.x = key; }
                else if (min_slot == 1u) { st.best_idx.y = cell_idx; st.ris_w.y = key; }
                else if (min_slot == 2u) { st.best_idx.z = cell_idx; st.ris_w.z = key; }
                else                     { st.best_idx.w = cell_idx; st.ris_w.w = key; }
            }
        }

        if (asint(elem.x) >= 0)
            break;
    }
}

float3 eval_sh_irradiance(
    ByteAddressBuffer cb_t0_132,
    uint cb_t0_132_base,
    int cell,
    float b0, float b1, float b2, float b3, float b4, float b5, float b6, float b7, float b8)
{
    uint off = uint(cell) * 56u;
    uint4 w0_3 = shifted_load4(cb_t0_132, cb_t0_132_base, off);
    uint4 w4_7 = shifted_load4(cb_t0_132, cb_t0_132_base, off + 16u);
    uint4 w8_11 = shifted_load4(cb_t0_132, cb_t0_132_base, off + 32u);
    uint2 w12_13 = shifted_load2(cb_t0_132, cb_t0_132_base, off + 48u);

    float r = f16tof32(w0_3.x) * b0;
    float g = f16tof32(w0_3.x >> 16u) * b0;
    float b = f16tof32(w0_3.y) * b0;

    r = mad(f16tof32(w0_3.y >> 16u), b1, r);
    g = mad(f16tof32(w0_3.z >> 16u), b1, g);
    b = mad(f16tof32(w0_3.w), b1, b);

    r = mad(f16tof32(w0_3.z), b2, r);
    g = mad(f16tof32(w0_3.w >> 16u), b2, g);
    b = mad(f16tof32(w4_7.y), b2, b);

    r = mad(f16tof32(w4_7.x), b3, r);
    g = mad(f16tof32(w4_7.x >> 16u), b3, g);
    b = mad(f16tof32(w4_7.y >> 16u), b3, b);

    r = mad(f16tof32(w4_7.z), b4, r);
    g = mad(f16tof32(w4_7.z >> 16u), b4, g);
    b = mad(f16tof32(w4_7.w), b4, b);

    r = mad(f16tof32(w4_7.w >> 16u), b5, r);
    g = mad(f16tof32(w8_11.x >> 16u), b6, g);
    b = mad(f16tof32(w8_11.y), b6, b);

    r = mad(f16tof32(w8_11.x), b6, r);
    g = mad(f16tof32(w8_11.y >> 16u), b5, g);
    b = mad(f16tof32(w8_11.w), b7, b);

    r = mad(f16tof32(w8_11.z), b7, r);
    g = mad(f16tof32(w8_11.z >> 16u), b7, g);
    b = mad(f16tof32(w8_11.w >> 16u), b5, b);

    r = mad(f16tof32(w12_13.x), b8, r);
    g = mad(f16tof32(w12_13.x >> 16u), b8, g);
    b = mad(f16tof32(w12_13.y), b8, b);

    return float3(r, g, b);
}

float3 to_tangent_frame(float3 n, float3 v)
{
    float sz = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float a = 1.0f / (n.z + sz);
    float b = (n.y * a) * n.x;
    float sx = sz * n.x;
    float c0x = mad(n.y * a, n.y, -sz);
    float c1y = mad(n.x * a, sx, -1.0f);
    float c1x = sz * b;
    return float3(
        mad(n.y, v.z, mad(c0x, v.y, b * v.x)),
        mad(sx, v.z, mad(c1x, v.y, c1y * v.x)),
        mad(n.z, v.z, mad(n.y, v.y, n.x * v.x)));
}

float2 encode_hemisphere_uv(float3 v)
{
    float ay = abs(v.y);
    float ax = abs(v.x);
    float amax = max(ay, ax);
    float amin = min(ay, ax);
    float sq_z = sqrt(1.0f - abs(v.z));
    float t = amin * (1.0f / (amax + asfloat(0x1F800000u)));

    float p = mad(t, asfloat(0xBCCDF082u), asfloat(0x3D2BA368u));
    p = mad(p, t, asfloat(0x3DB4962Eu));
    p = mad(p, t, asfloat(0xBE7D450Eu));
    p = mad(p, t, asfloat(0x3BC9C25Au));
    p = mad(p, t, asfloat(0x3F22DFBEu));
    float p_hi = mad(-p, t, asfloat(0x3F7FFFBCu));
    float p_lo = mad(p, t, asfloat(0x36887C4Bu));
    float ang = (ay < ax) ? p_hi : p_lo;

    float c_a = (v.z < 0.0f) ? mad(-ang, sq_z, 1.0f) : mad(sq_z, -ang, sq_z);
    float c_b = (v.z < 0.0f) ? (1.0f - mad(sq_z, -ang, sq_z)) : (ang * sq_z);
    float vx = (v.y < 0.0f) ? -c_a : c_a;
    float vy = (v.x < 0.0f) ? -c_b : c_b;

    return float2(mad(vy + vx, 0.5f, 0.5f), mad(vx - vy, 0.5f, 0.5f));
}

float2 atlas_sample_uv(float2 uv_dir, float res, float tile_x, float tile_y, float2 uv_scale)
{
    float2 c = clamp(uv_dir * res, 0.5f, res - 0.5f);
    return uv_scale * mad(8.0f * c, 1.0f / res, float2(tile_x, tile_y));
}

[numthreads(8, 4, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint gx = group.x + ud[1].z;
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;

    uint e_t1_72 = table_slot(t1_base, 72u);
    ByteAddressBuffer cb_t1_72 = cbv_view(e_t1_72);
    uint cb_t1_72_base = cbv_base(e_t1_72);
    uint4 c72_496 = cb_t1_72.Load4(min(cb_t1_72_base + 496u, MAX_BYTE));

    int num_layers = asint(c72_496.y);
    bool flag_496_z = (c72_496.z != 0u);
    float c72_496_w = asfloat(c72_496.w);

    uint tile_idx = gx >> (flag_496_z ? 2u : 3u);
    Buffer<float4> buf_t1_4 = ResourceDescriptorHeap[min(table_slot(t1_base, 4u), NULL_SLOT)];
    uint tile_word = asuint(buf_t1_4[min(tile_idx, MAX_ELEMENT)].x);

    uint sub_x = ((gx << 3u) & 8u) + tid.x;
    uint sub_y = ((gx & (flag_496_z ? 2u : 6u)) << 1u) + tid.y;
    uint2 px;
    px.x = (tile_word & 65535u) + sub_x;
    px.y = flag_496_z
        ? ((tile_word >> 16u) + (sub_y << 1u) + ((tile_word + sub_x) & 1u))
        : ((tile_word >> 16u) + sub_y);

    float4 c72_16 = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 16u, MAX_BYTE)));
    float2 fpx = float2(px);
    if ((c72_16.x - 1.0f) < fpx.x || (c72_16.y - 1.0f) < fpx.y)
        return;

    Texture2D<float4> tex_depth = ResourceDescriptorHeap[min(table_slot(t0_base, 344u), NULL_SLOT)];
    float depth_f = tex_depth.Load(int3(px, 0)).x;

    uint2 out_slots = table_lists.Load2(t1_base + 56u);
    RWTexture2D<float4> uav_t1_56 = ResourceDescriptorHeap[min(out_slots.x, NULL_SLOT)];
    RWTexture2D<float4> uav_t1_60 = ResourceDescriptorHeap[min(out_slots.y, NULL_SLOT)];

    uint4 c72_32 = cb_t1_72.Load4(min(cb_t1_72_base + 32u, MAX_BYTE));
    bool pack_out = (c72_32.w != 0u);

    if (depth_f == 0.0f)
    {
        clear_output(px, pack_out, uav_t1_60, uav_t1_56);
        return;
    }

    float2 uv = saturate((fpx + 0.5f) * c72_16.zw);

    uint e_t0_492 = table_slot(t0_base, 492u);
    ByteAddressBuffer cb_t0_492 = cbv_view(e_t0_492);
    uint cb_t0_492_base = cbv_base(e_t0_492);
    uint4 c492_2512 = cb_t0_492.Load4(min(cb_t0_492_base + 2512u, MAX_BYTE));
    if (c492_2512.z != 0u && c492_2512.w != 0u)
    {
        Texture2D<float4> tex_t0_224 = ResourceDescriptorHeap[min(table_slot(t0_base, 224u), NULL_SLOT)];
        if (asuint(tex_t0_224.Load(int3(px >> 4u, 0)).x) != 0u)
        {
            clear_output(px, pack_out, uav_t1_60, uav_t1_56);
            return;
        }
    }

    uint4 c72_320 = cb_t1_72.Load4(min(cb_t1_72_base + 320u, MAX_BYTE));
    bool use_alt_depth = (c72_320.y & 1u) != 0u;

    uint e_t1_12 = table_slot(t1_base, 12u);
    ByteAddressBuffer cb_t1_12 = cbv_view(e_t1_12);
    uint cb_t1_12_base = cbv_shifted_base(e_t1_12);
    float4 c12_68 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 68u));
    float4 c12_8 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 8u));
    float4 c12_24 = asfloat(shifted_load4(cb_t1_12, cb_t1_12_base, 24u));
    float3 c12_40 = asfloat(shifted_load3(cb_t1_12, cb_t1_12_base, 40u));

    float2 ds_coord_f = c12_68.xy * uv;
    uint2 ds_px = uint2(uint(ds_coord_f.x), uint(ds_coord_f.y));
    float2 ds_ndc = float2(
        mad(2.0f * c12_68.z, float(ds_px.x) + 0.5f, -1.0f),
        mad(-2.0f * c12_68.w, float(ds_px.y) + 0.5f, 1.0f));
    float3 ray_ds = decode_ray(ds_ndc, c12_8, c12_24, c12_40);

    Texture2D<float4> tex_t0_376 = ResourceDescriptorHeap[min(table_slot(t0_base, 376u), NULL_SLOT)];
    float depth_ds = use_alt_depth
        ? asfloat(asuint(tex_t0_376.Load(int3(ds_px, 0)).x) & 0x7fffffffu)
        : tex_depth.Load(int3(ds_px, 0)).x;
    float lin_z_ds = c12_8.x * (1.0f / ((c12_8.y + 1.0f) - depth_ds));
    float3 view_pos_ds = ray_ds * lin_z_ds;

    float c72_96_z = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 96u, MAX_BYTE)).z);

    Texture2D<float4> tex_t1_20 = ResourceDescriptorHeap[min(table_slot(t1_base, 20u), NULL_SLOT)];
    float4 gbuf_20 = tex_t1_20.Load(int3(px, 0));

    uint e_t1_68 = table_slot(t1_base, 68u);
    ByteAddressBuffer cb_t1_68 = cbv_view(e_t1_68);
    uint cb_t1_68_base = cbv_base(e_t1_68);
    float3 cam_pos = asfloat(cb_t1_68.Load4(min(cb_t1_68_base + 192u, MAX_BYTE)).xyz);
    float3 world_pos_ds = mad(lin_z_ds, ray_ds, -cam_pos);

    uint e_t0_124 = table_slot(t0_base, 124u);
    ByteAddressBuffer cb_t0_124 = cbv_view(e_t0_124);
    uint cb_t0_124_base = cbv_shifted_base(e_t0_124);
    float2 c124_1772 = asfloat(shifted_load2(cb_t0_124, cb_t0_124_base, 1772u));
    float c124_1744 = asfloat(shifted_load(cb_t0_124, cb_t0_124_base, 1744u));
    float3 c124_1756 = asfloat(shifted_load3(cb_t0_124, cb_t0_124_base, 1756u));

    uint idx_192 = ((c72_32.z << 14u) & 114688u) | ((px.y << 7u) & 16256u) | ((tile_word + sub_x) & 127u);
    Buffer<float4> buf_t0_192 = ResourceDescriptorHeap[min(table_slot(t0_base, 192u), NULL_SLOT)];
    uint buf192_val = asuint(buf_t0_192[min(idx_192, MAX_ELEMENT)].x);

    Texture2D<float4> tex_t0_232 = ResourceDescriptorHeap[min(table_slot(t0_base, 232u), NULL_SLOT)];
    uint gbuf2_y = asuint(tex_t0_232.Load(int3(px, 0)).y);
    bool bit_t0_232 = ((gbuf2_y >> 3u) & 1u) != 0u;

    uint e_t0_112 = table_slot(t0_base, 112u);
    ByteAddressBuffer cb_t0_112 = cbv_view(e_t0_112);
    uint cb_t0_112_base = cbv_shifted_base(e_t0_112);
    float c112_1988 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1988u));
    uint3 grid_dims = shifted_load3(cb_t0_112, cb_t0_112_base, 1796u);
    float4 c112_1944 = asfloat(shifted_load4(cb_t0_112, cb_t0_112_base, 1944u));
    float4 c112_1960 = asfloat(shifted_load4(cb_t0_112, cb_t0_112_base, 1960u));
    float c112_1976 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1976u));
    float c112_1980 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1980u));

    float2 atm_uv = float2(
        mad(c124_1756.y, world_pos_ds.x, c124_1772.x),
        mad(c124_1756.z, world_pos_ds.y, c124_1772.y));
    Texture2D<float4> tex_t0_208 = ResourceDescriptorHeap[min(table_slot(t0_base, 208u), NULL_SLOT)];
    Texture2D<float4> tex_t0_428 = ResourceDescriptorHeap[min(table_slot(t0_base, 428u), NULL_SLOT)];
    float s208 = tex_t0_208.SampleLevel(s0, atm_uv, 0.0f).x;
    float s428 = tex_t0_428.SampleLevel(s0, atm_uv, 0.0f).x;

    float fog_t = saturate(mad(lin_z_ds, c112_1944.x, c112_1944.y));
    float fog_w = max(0.0f, (bit_t0_232 ? 0.0f : 1.0f) - fog_t);
    float3 fog_col = float3(
        mad(c112_1960.w - c112_1960.x, fog_w, c112_1960.x),
        mad(c112_1976 - c112_1960.y, fog_w, c112_1960.y),
        mad(c112_1980 - c112_1960.z, fog_w, c112_1960.z));
    float inv_472 = 1.0f / c112_1944.z;
    if (isinf(inv_472))
        inv_472 = abs(inv_472);
    float h_diff = mad(-c112_1944.z, s428,
        mad(-(c124_1756.x - c124_1744), s208, world_pos_ds.z - c124_1744) - c112_1988);
    float h_fade = saturate(inv_472 * h_diff);
    float s428_fade = saturate(s428 * c112_1944.w);
    float3 trans_scale = mad(float3(
        mad(1.0f - fog_col.x, h_fade, fog_col.x - 1.0f),
        mad(1.0f - fog_col.y, h_fade, fog_col.y - 1.0f),
        mad(1.0f - fog_col.z, h_fade, fog_col.z - 1.0f)), s428_fade, 1.0f);

    float r_lin = float(uint(gbuf_20.w * 255.0f) & 127u) * asfloat(0x3C010204u);
    float r_sq_clamp = max(asfloat(0x3A83126Fu), r_lin * r_lin);

    float3 normal = unpack_oct12_dir(gbuf_20.xyz);
    float3 view_dir = normalize(ray_ds);

    float2 dither_xy = float2(
        (float(buf192_val & 255u) + 0.5f) * 3.90625e-3f,
        (float((buf192_val >> 8u) & 255u) + 0.5f) * 3.90625e-3f);
    float2 dither = c72_96_z * mad(dither_xy, 2.0f, -1.0f);
    uint rng_seed_bias = asuint((float((buf192_val >> 16u) & 255u) + 0.5f) * 3.90625e-3f);

    uint2 jit_px = uint2(
        uint(mad(float(grid_dims.z), dither.x, ds_coord_f.x)),
        uint(mad(float(grid_dims.z), dither.y, ds_coord_f.y)));
    float2 jit_ndc = float2(
        mad(2.0f * c12_68.z, float(jit_px.x) + 0.5f, -1.0f),
        mad(-2.0f * c12_68.w, float(jit_px.y) + 0.5f, 1.0f));
    float3 ray_jit = decode_ray(jit_ndc, c12_8, c12_24, c12_40);

    float depth_jit = use_alt_depth
        ? asfloat(asuint(tex_t0_376.Load(int3(jit_px, 0)).x) & 0x7fffffffu)
        : tex_depth.Load(int3(jit_px, 0)).x;
    float lin_z_jit = c12_8.x * (1.0f / ((c12_8.y + 1.0f) - depth_jit));

    float neg_ndotv = -dot(view_pos_ds, normal);
    float plane_dist_jit = mad(ray_jit.x * lin_z_jit, normal.x,
        mad(ray_jit.y * lin_z_jit, normal.y, mad(ray_jit.z * lin_z_jit, normal.z, neg_ndotv)));
    float inv_lin_z_ds = 1.0f / lin_z_ds;
    float rel_dist_jit = abs(plane_dist_jit) * inv_lin_z_ds;
    float jit_scale = mad(exp2(-10000.0f * (rel_dist_jit * rel_dist_jit)), 0.75f, 0.25f);

    float inv_dim2 = 1.0f / float(grid_dims.z);
    float2 grid_pos_f = float2(
        mad(jit_scale, dither.x, ds_coord_f.x * inv_dim2),
        mad(jit_scale, dither.y, ds_coord_f.y * inv_dim2));
    int2 grid_pos_i = int2(int(grid_pos_f.x - 0.5f), int(grid_pos_f.y - 0.5f));
    float safe_lin_z_ds = max(asfloat(0x3727C5ACu), lin_z_ds);

    uint e_t0_140 = table_slot(t0_base, 140u);
    ByteAddressBuffer cb_t0_140 = cbv_view(e_t0_140);
    uint cb_t0_140_base = cbv_shifted_base(e_t0_140);

    ReservoirState st;
    st.best_idx = int4(-1, -1, -1, -1);
    st.ris_w = float4(0.0f, 0.0f, 0.0f, 0.0f);
    st.max_cell = -1;
    st.max_target = 0.0f;
    st.chosen_cell = -1;
    st.w_sum = 0.0f;

    int max_gx = int(grid_dims.x) - 1;
    int max_gy = int(grid_dims.y) - 1;

    for (int dy = 0; dy < 2; ++dy)
    {
        int cy = clamp(grid_pos_i.y + dy, 0, max_gx);
        for (int dx = 0; dx < 2; ++dx)
        {
            if (num_layers < 1)
                continue;
            int cx = clamp(grid_pos_i.x + dx, 0, max_gy);
            int cell_base = int(grid_dims.x) * cx + cy;
            sample_reservoir_cell(cell_base, num_layers, grid_dims.x, grid_dims.y,
                cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
                rng_seed_bias, normal, neg_ndotv, lin_z_ds, inv_lin_z_ds, safe_lin_z_ds,
                grid_pos_f, st);
        }
    }

    if (st.w_sum == 0.0f && num_layers > 0)
    {
        float frac_x = floor(grid_pos_f.x) + (0.5f - grid_pos_f.x);
        float frac_y = floor(grid_pos_f.y) + (0.5f - grid_pos_f.y);
        int gx_i = int(grid_pos_f.x);
        int gy_i = int(grid_pos_f.y);

        int step_y = (frac_y < 0.0f) ? -1 : ((frac_y > 0.0f) ? 1 : 0);
        int cx_a = clamp(gx_i, 0, max_gy);
        int cy_a = clamp(gy_i + step_y, 0, max_gx);
        sample_reservoir_cell(int(grid_dims.x) * cx_a + cy_a, num_layers, grid_dims.x, grid_dims.y,
            cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
            rng_seed_bias, normal, neg_ndotv, lin_z_ds, inv_lin_z_ds, safe_lin_z_ds,
            grid_pos_f, st);

        if (st.w_sum == 0.0f)
        {
            int step_x = (frac_x < 0.0f) ? -1 : ((frac_x > 0.0f) ? 1 : 0);
            int cx_b = clamp(gx_i + step_x, 0, max_gy);
            int cy_b = clamp(gy_i, 0, max_gx);
            sample_reservoir_cell(int(grid_dims.x) * cx_b + cy_b, num_layers, grid_dims.x, grid_dims.y,
                cb_t0_140, cb_t0_140_base, c12_68, c12_8, c12_24, c12_40,
                rng_seed_bias, normal, neg_ndotv, lin_z_ds, inv_lin_z_ds, safe_lin_z_ds,
                grid_pos_f, st);
        }
    }

    bool no_reservoir = (st.w_sum == 0.0f);
    int active_cell = (st.chosen_cell != -1) ? st.chosen_cell : st.max_cell;

    Texture2D<float4> tex_t0_400 = ResourceDescriptorHeap[min(table_slot(t0_base, 400u), NULL_SLOT)];
    float3 n_r = mad(tex_t0_400.Load(int3(px.x + 1u, px.y, 0)).xyz, 2.0f, -1.0f);
    float3 n_l = mad(tex_t0_400.Load(int3(px.x - 1u, px.y, 0)).xyz, 2.0f, -1.0f);
    float3 n_d = mad(tex_t0_400.Load(int3(px.x, px.y + 1u, 0)).xyz, 2.0f, -1.0f);
    float3 n_u = mad(tex_t0_400.Load(int3(px.x, px.y - 1u, 0)).xyz, 2.0f, -1.0f);
    float3 n_c = mad(tex_t0_400.Load(int3(px.x, px.y, 0)).xyz, 2.0f, -1.0f);

    float fr = (dot(n_r, normal) > 0.0f) ? 1.0f : 0.0f;
    float fl = (dot(n_l, normal) > 0.0f) ? 1.0f : 0.0f;
    float fd = (dot(n_d, normal) > 0.0f) ? 1.0f : 0.0f;
    float fu = (dot(n_u, normal) > 0.0f) ? 1.0f : 0.0f;
    float wr = 0.8f * fr;
    float wl = 0.8f * fl;
    float wd = 0.8f * fd;
    float wu = 0.8f * fu;
    float inv_wtot = 1.0f / mad(0.8f, fu, mad(0.8f, fd, mad(0.8f, fl, mad(0.8f, fr, 1.0f))));

    float3 avg_n_raw = (n_c + wr * n_r + wl * n_l + wd * n_d + wu * n_u) * inv_wtot;
    float avg_len = (length(n_c) + wr * length(n_r) + wl * length(n_l) + wd * length(n_d) + wu * length(n_u)) * inv_wtot;
    float3 bent_scaled = avg_n_raw * (avg_len * rsqrt(dot(avg_n_raw, avg_n_raw)));
    float ao_len = length(bent_scaled);

    float3 sh_norm = normal;
    float ao_exp = ao_len;
    float ao_vis = -1.0f;
    if (ao_len < 1.0f)
    {
        float c68_80_y = asfloat(cb_t1_68.Load4(min(cb_t1_68_base + 80u, MAX_BYTE)).y);
        float t_ao = saturate(((0.05f * c68_80_y) * c12_68.y) * inv_lin_z_ds);
        float2 c72_224_xy = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 224u, MAX_BYTE)).xy);
        float p_hi = bit_t0_232 ? c72_224_xy.y : c72_496_w;
        float c72_208_w = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 208u, MAX_BYTE)).w);

        ao_exp = exp2(mad(p_hi - c72_224_xy.x, t_ao, c72_224_xy.x) * log2(ao_len));
        float ao_blend = mad(c72_208_w, ao_exp - 1.0f, 1.0f);
        if (ao_blend > 0.0f)
        {
            float3 bent_dir = bent_scaled * (1.0f / ao_exp);
            sh_norm = normalize(mad(normal - bent_dir, ao_blend, bent_dir));
        }
        ao_vis = saturate(1.0f - ao_blend);
    }

    float a2 = ao_vis * ao_vis;
    float c1 = 1.0f - a2;
    float c2 = 1.0f - a2 * ao_vis;
    float c3 = 1.0f - a2 * a2;
    float z2 = 3.0f * c3 - 2.0f * c1;
    float sh_l1_k = asfloat(0x40060A92u) * (asfloat(0x3EFA2A1Cu) * c2);

    float b0 = asfloat(0x3F62DFC6u) * c1;
    float b1 = sh_norm.x * sh_l1_k;
    float b2 = sh_norm.y * sh_l1_k;
    float b3 = sh_norm.z * sh_l1_k;
    float b4 = ((asfloat(0x3F5BAB7Eu) * sh_norm.x) * sh_norm.z) * z2;
    float b5 = (asfloat(0x3EDBAB7Eu) * mad(sh_norm.x, sh_norm.x, -(sh_norm.y * sh_norm.y))) * z2;
    float b6 = ((asfloat(0x3F5BAB7Eu) * sh_norm.y) * sh_norm.z) * z2;
    float b7 = ((asfloat(0x3F5BAB7Eu) * sh_norm.x) * sh_norm.y) * z2;
    float b8 = mad(sh_norm.z * sh_norm.z, asfloat(0x3F3E3D5Eu), asfloat(0xBE7DA728u)) * z2;

    uint e_t0_132 = table_slot(t0_base, 132u);
    ByteAddressBuffer cb_t0_132 = cbv_view(e_t0_132);
    uint cb_t0_132_base = cbv_shifted_base(e_t0_132);

    int slot_ids[4] = { st.best_idx.x, st.best_idx.y, st.best_idx.z, st.best_idx.w };
    float slot_ws[4] = { st.ris_w.x, st.ris_w.y, st.ris_w.z, st.ris_w.w };
    float3 accum_rgb = 0.0f;
    float sum_ris_w = 0.0f;

    for (uint s = 0u; s < 4u; ++s)
    {
        float rw = slot_ws[s];
        int cid = slot_ids[s];
        if (rw > 0.0f && cid != -1)
        {
            sum_ris_w += rw;
            float3 rad = max(0.0f, eval_sh_irradiance(cb_t0_132, cb_t0_132_base, cid,
                b0, b1, b2, b3, b4, b5, b6, b7, b8));
            float3 comp = float3(
                rad.r > 1.0f ? sqrt(rad.r) : rad.r,
                rad.g > 1.0f ? sqrt(rad.g) : rad.g,
                rad.b > 1.0f ? sqrt(rad.b) : rad.b);
            accum_rgb = mad(comp, rw, accum_rgb);
        }
    }

    uint e_t0_92 = table_slot(t0_base, 92u);
    ByteAddressBuffer cb_t0_92 = cbv_view(e_t0_92);
    uint cb_t0_92_base = cbv_shifted_base(e_t0_92);
    float2 exp_pair = asfloat(shifted_load2(cb_t0_92, cb_t0_92_base, 0u));
    float exp_scale = exp_pair.x;
    float inv_exposure = exp_pair.y;

    float3 diff_rgb;
    if (sum_ris_w > 0.0f)
    {
        float3 norm_rgb = accum_rgb * (1.0f / sum_ris_w);
        float3 lin_rgb = float3(
            norm_rgb.r > 1.0f ? norm_rgb.r * norm_rgb.r : norm_rgb.r,
            norm_rgb.g > 1.0f ? norm_rgb.g * norm_rgb.g : norm_rgb.g,
            norm_rgb.b > 1.0f ? norm_rgb.b * norm_rgb.b : norm_rgb.b);
        diff_rgb = (lin_rgb * asfloat(0x3EA2F983u)) * exp_scale;
    }
    else
    {
        float3 rad = max(0.0f, eval_sh_irradiance(cb_t0_132, cb_t0_132_base, active_cell,
            b0, b1, b2, b3, b4, b5, b6, b7, b8));
        diff_rgb = (rad * asfloat(0x3EA2F983u)) * exp_scale;
    }

    float c112_1860 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1860u));
    float4 c72_416 = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 416u, MAX_BYTE)));
    float c72_464_z = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 464u, MAX_BYTE)).z);
    float3 c112_2016 = asfloat(shifted_load3(cb_t0_112, cb_t0_112_base, 2016u));

    float amb_lo = saturate(mad(lin_z_ds, c72_416.x, c72_416.y));
    float amb_hi = saturate(mad(lin_z_ds, c72_416.z, c72_416.w));
    float amb_w = mad(c72_464_z, amb_hi - amb_lo, amb_lo);
    float3 irrad = mad(c112_2016, amb_w * (bit_t0_232 ? 1.0f : 0.0f), diff_rgb);

    if (c112_1860 > 0.0f)
    {
        float2 c72_432 = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 432u, MAX_BYTE)).xy);
        float c112_1868 = asfloat(shifted_load(cb_t0_112, cb_t0_112_base, 1868u));
        float c492_2208_w = asfloat(cb_t0_492.Load4(min(cb_t0_492_base + 2208u, MAX_BYTE)).w);
        float4 c492_2224 = asfloat(cb_t0_492.Load4(min(cb_t0_492_base + 2224u, MAX_BYTE)));
        float3 c124_1276 = asfloat(shifted_load3(cb_t0_124, cb_t0_124_base, 1276u));

        float z_sat = saturate(mad(world_pos_ds.z, c72_432.x, c72_432.y));
        float z_pow = exp2(c112_1868 * log2(z_sat));
        float mip_sky = c492_2208_w * saturate(1.0f - z_pow);

        float2 sky_uv = float2(
            mad(c492_2224.z, world_pos_ds.x, c492_2224.x),
            mad(c492_2224.w, world_pos_ds.y, c492_2224.y));
        Texture2D<float4> tex_t0_368 = ResourceDescriptorHeap[min(table_slot(t0_base, 368u), NULL_SLOT)];
        float3 sky_sample = tex_t0_368.SampleLevel(s1, sky_uv, mip_sky).xyz;

        float4 c492_2256 = asfloat(cb_t0_492.Load4(min(cb_t0_492_base + 2256u, MAX_BYTE)));
        float3 c492_2880 = asfloat(cb_t0_492.Load4(min(cb_t0_492_base + 2880u, MAX_BYTE)).yzw);

        float sky_scale = c112_1860 * (amb_w * ao_exp);
        float sh_z_lo = saturate(0.1f - normal.z);
        float sh_z_fade = mad(saturate(1.0f - sh_z_lo), z_pow, sh_z_lo);
        float3 sky_c = (c124_1276 * mad(sky_sample, sky_scale, c492_2880)) * sh_z_fade;

        float mask_w = 1.0f;
        if (c492_2256.z != -1.0f)
        {
            float dist2d = length(world_pos_ds.xy - c492_2256.xy);
            float u_m = saturate(mad(c492_2256.z, dist2d, -c492_2256.w) * (1.0f / (1.0f - c492_2256.w)));
            mask_w = mad(u_m * u_m, mad(-2.0f, u_m, 3.0f), asfloat(0x38D1B717u));
        }
        irrad = mad(sky_c, mask_w, irrad);
    }

    float3 out_diff = (irrad * trans_scale) * inv_exposure;
    if (pack_out)
        uav_t1_60[px] = asfloat(pack_r9g9b9e5(out_diff)).xxxx;
    else
        uav_t1_56[px] = float4(out_diff, 0.0f);

    float c72_128_x = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 128u, MAX_BYTE)).x);
    Buffer<float4> buf_t0_184 = ResourceDescriptorHeap[min(table_slot(t0_base, 184u), NULL_SLOT)];
    uint b184_y = asuint(buf_t0_184[min(uint(active_cell), MAX_ELEMENT)].y);

    Texture2D<float4> tex_t1_32 = ResourceDescriptorHeap[min(table_slot(t1_base, 32u), NULL_SLOT)];
    uint gbuf_32_y = asuint(tex_t1_32.Load(int3(px, 0)).y);

    float bent_ndot = dot(sh_norm * ao_exp, normal);
    float bent_q = saturate(asfloat(0x3F969696u) * bent_ndot);
    float rough_q = exp2(c72_128_x * log2(mad(asfloat(0xBB808081u), float(b184_y), 1.0f)));
    uint packed_spec_info = (no_reservoir ? 128u : 0u) | (uint(7.0f * bent_q) << 4u) | uint(15.0f * rough_q);

    RWTexture2D<float4> uav_t1_44 = ResourceDescriptorHeap[min(table_slot(t1_base, 44u), NULL_SLOT)];
    uav_t1_44[px] = asfloat(packed_spec_info).xxxx;

    bool has_spec1 = (gbuf_32_y & 4u) != 0u;
    bool has_spec2 = ((gbuf_32_y >> 3u) & 1u) != 0u;

    RWTexture2D<float4> uav_t1_48 = ResourceDescriptorHeap[min(table_slot(t1_base, 48u), NULL_SLOT)];
    Texture2D<float4> tex_t0_316 = ResourceDescriptorHeap[min(table_slot(t0_base, 316u), NULL_SLOT)];

    if (!has_spec1)
        uav_t1_48[px] = 0.0f;

    if (has_spec1 || has_spec2)
    {
        uint elem_z_u = shifted_load(cb_t0_140, cb_t0_140_base, uint(active_cell) * 12u + 8u);
        float3 n_cell = unpack_snorm8_dir(elem_z_u);
        float c72_256_y = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 256u, MAX_BYTE)).y);
        float2 c112_1812 = asfloat(shifted_load2(cb_t0_112, cb_t0_112_base, 1812u));
        float tile_x = float((uint(active_cell) << 3u) & 2040u);
        float tile_y = float((uint(active_cell) >> 5u) & 134217720u);

        if (has_spec1)
        {
            Texture2D<float4> tex_t1_40 = ResourceDescriptorHeap[min(table_slot(t1_base, 40u), NULL_SLOT)];
            float4 g40 = tex_t1_40.Load(int3(px, 0));
            float3 n_g40 = unpack_oct12_dir(g40.xyz);
            float r_g40 = max(asfloat(0x3A83126Fu), g40.w * g40.w);

            float2 c72_224_zw = asfloat(cb_t1_72.Load4(min(cb_t1_72_base + 224u, MAX_BYTE)).zw);
            float rough_arg = min(10.0f, asfloat(0x3CA3D70Au) * lin_z_ds);
            float exp_p = exp2(asfloat(0x3FB8AA3Bu) * rough_arg);
            float exp_m = exp2(asfloat(0xBFB8AA3Bu) * rough_arg);
            float tanh_v = saturate((exp_p - exp_m) * (1.0f / (exp_p + exp_m)));
            float rough_term = log2(bent_q) * max(c72_224_zw.x, c72_224_zw.y * (tanh_v * tanh_v));

            float mip = min(2.0f, log2(mad(8.0f, max(0.0f, mad(c72_256_y, r_g40, -0.125f)), 1.0f)));
            float mip0 = min(3.0f, floor(mip));
            float mip1 = min(3.0f, mip0 + 1.0f);
            float frac_mip = min(frac(mip), asfloat(0x3F7FFFFFu));

            float neg2dot = -2.0f * dot(view_dir, n_g40);
            float3 refl = float3(
                mad(n_g40.x, neg2dot, view_dir.y),
                mad(n_g40.y, neg2dot, view_dir.x),
                mad(n_g40.z, neg2dot, view_dir.z));
            float2 uv_dir = encode_hemisphere_uv(to_tangent_frame(n_cell, refl));

            float2 uv0 = atlas_sample_uv(uv_dir, float(8u >> (uint(mip0) & 31u)), tile_x, tile_y, c112_1812);
            float2 uv1 = atlas_sample_uv(uv_dir, float(8u >> (uint(mip1) & 31u)), tile_x, tile_y, c112_1812);
            float3 s0_rgb = tex_t0_316.SampleLevel(s0, uv0, mip0).xyz;
            float3 s1_rgb = tex_t0_316.SampleLevel(s0, uv1, mip1).xyz;
            float3 spec1 = mad(s1_rgb - s0_rgb, frac_mip, s0_rgb) * exp2(rough_term);
            uav_t1_48[px] = float4(spec1, 0.0f);
        }

        if (has_spec2)
        {
            float mip = min(2.0f, log2(mad(8.0f, max(0.0f, mad(c72_256_y, r_sq_clamp, -0.125f)), 1.0f)));
            float mip0 = min(3.0f, floor(mip));
            float mip1 = min(3.0f, mip0 + 1.0f);
            float frac_mip = min(frac(mip), asfloat(0x3F7FFFFFu));

            float neg2dot = -2.0f * dot(view_dir, normal);
            float3 refl = mad(normal, neg2dot, view_dir);
            float2 uv_dir = encode_hemisphere_uv(to_tangent_frame(n_cell, refl));

            float2 uv0 = atlas_sample_uv(uv_dir, float(8u >> (uint(mip0) & 31u)), tile_x, tile_y, c112_1812);
            float2 uv1 = atlas_sample_uv(uv_dir, float(8u >> (uint(mip1) & 31u)), tile_x, tile_y, c112_1812);
            float3 s0_rgb = tex_t0_316.SampleLevel(s0, uv0, mip0).xyz;
            float3 s1_rgb = tex_t0_316.SampleLevel(s0, uv1, mip1).xyz;
            float3 spec2 = mad(s1_rgb - s0_rgb, frac_mip, s0_rgb);

            RWTexture2D<float4> uav_t1_52 = ResourceDescriptorHeap[min(table_slot(t1_base, 52u), NULL_SLOT)];
            uav_t1_52[px] = float4(spec2, 0.0f);
        }
    }

    if (((px.x | px.y) & 1u) == 0u)
    {
        uint2 cell_xy = shifted_load2(cb_t0_140, cb_t0_140_base, uint(active_cell) * 12u);
        float c492_2752_w = asfloat(cb_t0_492.Load4(min(cb_t0_492_base + 2752u, MAX_BYTE)).w);

        Buffer<float4> buf_t1_0 = ResourceDescriptorHeap[min(table_slot(t1_base, 0u), NULL_SLOT)];
        uint packed_in = asuint(buf_t1_0[min(uint(active_cell), MAX_ELEMENT)].x);
        float3 rgb655 = unpack_rgb655(packed_in);

        float2 c_ndc = float2(
            mad(2.0f * c12_68.z, float(cell_xy.x & 8191u) + 0.5f, -1.0f),
            mad(-2.0f * c12_68.w, float((cell_xy.x >> 13u) & 8191u) + 0.5f, 1.0f));
        float c_ray_z = mad(c12_40.x, c_ndc.x, mad(c12_40.y, c_ndc.y, c12_40.z));
        float val = mad(c492_2752_w, rgb655.r, mad(-c_ray_z, asfloat(cell_xy.y), view_pos_ds.z));
        float r_new = saturate(val * (1.0f / c492_2752_w));

        uint packed_out16 = (uint(31.0f * rgb655.b) << 11u) | (uint(31.0f * rgb655.g) << 6u) | uint(63.0f * r_new);
        RWTexture2D<float4> uav_t1_64 = ResourceDescriptorHeap[min(table_slot(t1_base, 64u), NULL_SLOT)];
        uav_t1_64[px >> 1u] = asfloat(packed_out16).xxxx;
    }
}
