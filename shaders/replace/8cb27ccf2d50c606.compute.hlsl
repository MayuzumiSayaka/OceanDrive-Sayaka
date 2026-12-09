// 8cb27ccf2d50c606, compute (8 x 8 x 1): Lumen Screen Probe Gather spatial/temporal filter & SH/irradiance output.
//
// Exact native SM 6.6 HLSL replacement:
// - Eliminates WaveReadLaneFirst scalarization of group-uniform probe values and synthetic 4096-iteration
//   count_iteration loop guards.
// - Hoists all table_lists (t252), view_shifts (t253), and descriptor heap lookups out of the nested
//   2x2 / neighborhood / layer / 3x3 loops; loads constant-buffer vectors once at dominating scope.
// - Eliminates legacy_mul (a == 0 || b == 0) select bloat, signed-zero FMax/FMin selects, and
//   v_cmp_class_f32 NaN/Inf bit-masking.
// - Preserves exact bindings (b0 space0 8 dwords, s0 space0, t252/t253 space1), [numthreads(8, 8, 1)],
//   and shared-memory lds[2] reduction + GroupMemoryBarrierWithGroupSync() semantics.

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT = 606783u;
static const uint NULL_SLOT      = 999999u;
static const uint SHIFT_MASK     = 2097151u;
static const uint MAX_BYTE       = 2147483584u;
static const uint MAX_ELEM       = 134217727u;

groupshared uint lds[2];

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

struct CbvView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry(uint tbl_base, uint off)
{
    return table_lists.Load(min(((tbl_base + off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_raw(uint tbl_base, uint off)
{
    uint word = table_entry(tbl_base, off);
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(word, SHIFT_MASK) << 2u);
    return v;
}

CbvView make_cbv(uint tbl_base, uint off)
{
    uint word = table_entry(tbl_base, off);
    CbvView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

uint raw_addr(uint base, uint off)
{
    uint sum = base + off;
    return min((sum < base) ? off : sum, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint  cbv_load1(CbvView v, uint off) { return v.buf.Load(min(v.base + off, MAX_BYTE)); }
uint3 cbv_load3(CbvView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 cbv_load4(CbvView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

Texture2D<float4>   heap_tex2d(uint tbl_base, uint off)   { return ResourceDescriptorHeap[min(table_entry(tbl_base, off), NULL_SLOT)]; }
RWTexture2D<float4> heap_rwtex2d(uint tbl_base, uint off) { return ResourceDescriptorHeap[min(table_entry(tbl_base, off), NULL_SLOT)]; }
Buffer<float4>      heap_buf(uint tbl_base, uint off)     { return ResourceDescriptorHeap[min(table_entry(tbl_base, off), NULL_SLOT)]; }
RWBuffer<float4>    heap_rwbuf(uint tbl_base, uint off)   { return ResourceDescriptorHeap[min(table_entry(tbl_base, off), NULL_SLOT)]; }

float3 unpack_probe_normal(uint packed_n)
{
    float nx = mad(0.00784313772f, float(packed_n & 255u), -1.0f);
    float ny = mad(0.00784313772f, float((packed_n >> 8u) & 255u), -1.0f);
    float nz = mad(0.00784313772f, float((packed_n >> 16u) & 255u), -1.0f);
    return normalize(float3(nx, ny, nz));
}

// Orthonormal tangent basis [b1, b2, n] matching the console's exact column vectors.
void tangent_basis(float3 n, out float3 b1, out float3 b2)
{
    float s = (n.z >= 0.0f) ? 1.0f : -1.0f;
    float inv_pz = 1.0f / (n.z + s);
    float bx = n.x * inv_pz;
    float by = n.y * inv_pz;
    float nxs = n.x * s;
    float bxy = n.x * by;
    b1 = float3(mad(bx, nxs, -1.0f), bxy * s, nxs);
    b2 = float3(bxy, mad(by, n.y, -s), n.y);
}

// Concentric-octahedral hemisphere texel (u, v in [-1, 1]) -> unit local direction.
float3 oct_to_local_dir(float u, float v)
{
    float a = (u + v) * 0.5f;
    float b = (u - v) * 0.5f;
    float abs_d = 1.0f - abs(a) - abs(b);
    float r_oct = 1.0f - abs(abs_d);
    float phi = (r_oct != 0.0f) ? (0.785398185f * mad(abs(b) - abs(a), 1.0f / r_oct, 1.0f)) : 0.0f;
    float turns = phi * 0.159154937f;
    float wt = turns - trunc(turns);
    if (wt != 0.0f) wt -= round(wt);
    float rad = wt * 6.28318548f;
    float c = (abs(wt) == 0.25f) ? 0.0f : cos(rad);
    float s = (abs(wt) == 0.5f)  ? 0.0f : sin(rad);
    c = (a < 0.0f) ? -abs(c) : abs(c);
    s = (b < 0.0f) ? -abs(s) : abs(s);
    float rad_r = sqrt(mad(-r_oct, r_oct, 2.0f)) * r_oct;
    float lz_mag = abs(mad(-r_oct, r_oct, 1.0f));
    float lz = (abs_d < 0.0f) ? -lz_mag : lz_mag;
    return float3(c * rad_r, s * rad_r, lz);
}

// Local tangent-space vector -> atlas oct coords in [0, 8].
float2 dir_to_oct_coord(float3 local_dir)
{
    float ax = abs(local_dir.x);
    float ay = abs(local_dir.y);
    float d_max = max(ax, ay) + 5.42101086e-20f;
    float r = min(ax, ay) / d_max;
    float p = mad(r, -0.0251390971f, 0.0419038832f);
    p = mad(p, r, 0.08817707f);
    p = mad(p, r, -0.247333735f);
    p = mad(p, r, 0.00615720171f);
    p = mad(p, r, 0.636226535f);
    float phi = (ax < ay) ? mad(-p, r, 0.999995947f) : mad(p, r, 4.06758545e-06f);
    float sq = sqrt(1.0f - abs(local_dir.z));
    float u0 = mad(sq, -phi, sq);
    float v0 = phi * sq;
    float u1 = mad(-phi, sq, 1.0f);
    float v1 = 1.0f - u0;
    float ou = asfloat(((local_dir.z < 0.0f) ? asuint(u1) : asuint(u0)) ^ (asuint(local_dir.x) & 0x80000000u));
    float ov = asfloat(((local_dir.z < 0.0f) ? asuint(v1) : asuint(v0)) ^ (asuint(local_dir.y) & 0x80000000u));
    return float2(mad(ou + ov, 4.0f, 4.0f), mad(ou - ov, 4.0f, 4.0f));
}

float3 unpack_r9g9b9e5(uint p)
{
    float scale = exp2(float(int(p >> 27u) - 24));
    return float3(float(p & 511u), float((p >> 9u) & 511u), float((p >> 18u) & 511u)) * scale;
}

uint pack_r9g9b9e5(float3 rgb)
{
    float3 c = clamp(rgb, 0.0f, 65408.0f);
    float mx = max(max(1.52587891e-05f, c.x), max(c.y, c.z));
    uint exp_bits = (asuint(mx) + 125845504u) & 0x7f800000u;
    float exp_f = asfloat(exp_bits);
    uint r = asuint(exp_f + c.x) & 511u;
    uint g = asuint(exp_f + c.y) << 9u;
    uint b = asuint(exp_f + c.z) << 18u;
    return ((exp_bits << 4u) + 0x10000000u) | b | g | r;
}

float3 med3_f3(float3 a, float3 b, float3 c)
{
    return max(min(a, b), min(max(a, b), c));
}

float3 to_perceptual(float3 c)
{
    return float3(
        (c.x > 1.0f) ? sqrt(c.x) : c.x,
        (c.y > 1.0f) ? sqrt(c.y) : c.y,
        (c.z > 1.0f) ? sqrt(c.z) : c.z);
}

float3 from_perceptual(float3 c)
{
    return float3(
        (c.x > 1.0f) ? (c.x * c.x) : c.x,
        (c.y > 1.0f) ? (c.y * c.y) : c.y,
        (c.z > 1.0f) ? (c.z * c.z) : c.z);
}

float luminance(float3 c)
{
    return mad(0.212500006f, c.x, mad(0.715399981f, c.y, 0.0720999986f * c.z));
}

uint div_by_k(uint n, uint k, uint mul_corr)
{
    uint q = (uint)((((uint64_t)n) * ((uint64_t)mul_corr)) >> 32);
    uint rem = n - q * k;
    if (rem >= k) { q += 1u; rem -= k; }
    if (rem >= k) { q += 1u; }
    return q;
}

[numthreads(8, 8, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint g = group.x + ud[1].z;
    uint t0_base = ud[1].x;
    uint t1_base = ud[1].y;

    RawView raw0_1120 = make_raw(t0_base, 1120u);
    uint3 probe_hdr = raw_load3(raw0_1120, g * 12u);
    uint probe_packed_xy = probe_hdr.x;
    float probe_depth = asfloat(probe_hdr.y);
    if (probe_depth < 0.0f)
        return;

    uint probe_packed_n = probe_hdr.z;
    float3 n_c = unpack_probe_normal(probe_packed_n);
    float3 cb1, cb2;
    tangent_basis(n_c, cb1, cb2);

    uint lane_x = tid.x & 7u;
    uint lane_y = (tid.y * 8u + tid.x) >> 3u;
    float u_oct = mad(0.25f, float(lane_x) + 0.5f, -1.0f);
    float v_oct = mad(0.25f, float(lane_y) + 0.5f, -1.0f);
    float3 ldir = oct_to_local_dir(u_oct, v_oct);

    float3 ray_dir = ldir.x * cb1 + ldir.y * cb2 + ldir.z * n_c;

    uint sx = probe_packed_xy & 8191u;
    uint sy = (probe_packed_xy >> 13u) & 8191u;
    uint probe_flags = probe_packed_xy >> 26u;

    RawView raw1_96 = make_raw(t1_base, 96u);
    float2 inv_screen = asfloat(raw_load2(raw1_96, 76u));
    float4 m_col0     = asfloat(raw_load4(raw1_96, 16u));
    float4 m_col1     = asfloat(raw_load4(raw1_96, 32u));
    float  m_col2_z   = asfloat(raw_load1(raw1_96, 48u));

    float scr_uv_x = mad(inv_screen.x * (float(sx) + 0.5f), 2.0f, -1.0f);
    float scr_uv_y = mad(inv_screen.y * (float(sy) + 0.5f), -2.0f, 1.0f);
    float3 world_ray_c;
    world_ray_c.x = mad(m_col0.x, scr_uv_x, mad(m_col0.y, scr_uv_y, m_col0.z));
    world_ray_c.y = mad(m_col0.w, scr_uv_x, mad(m_col1.x, scr_uv_y, m_col1.y));
    world_ray_c.z = mad(m_col1.z, scr_uv_x, mad(m_col1.w, scr_uv_y, m_col2_z));
    float3 probe_pos = probe_depth * world_ray_c;

    RawView raw0_896 = make_raw(t0_base, 896u);
    uint3 grid_info = raw_load3(raw0_896, 1796u);
    uint grid_w = grid_info.x;
    uint grid_h = grid_info.y;
    uint stride_k = grid_info.z;
    float2 inv_atlas = asfloat(raw_load2(raw0_896, 1812u));

    uint recip_k = (uint)(4294966784.0f * (1.0f / float(stride_k)));
    uint mul_corr = recip_k + (uint)((((uint64_t)recip_k) * ((uint64_t)(0u - stride_k * recip_k))) >> 32);
    uint grid_px_x = div_by_k(sx, stride_k, mul_corr);
    uint grid_px_y = div_by_k(sy, stride_k, mul_corr);

    uint tile_y_base = (g >> 5u) & 0x07FFFFF8u;
    uint tile_x_base = (g << 3u) & 0x000007F8u;
    uint atlas_y = tile_y_base + lane_y;
    uint atlas_x = tile_x_base | lane_x;

    Texture2D<float4> tex0_2080 = heap_tex2d(t0_base, 2080u);
    Texture2D<float4> tex0_2560 = heap_tex2d(t0_base, 2560u);
    Texture2D<float4> tex1_192  = heap_tex2d(t1_base, 192u);
    Texture2D<float4> tex1_256  = heap_tex2d(t1_base, 256u);
    Texture2D<float4> tex1_224  = heap_tex2d(t1_base, 224u);

    float2 jitter = tex0_2080.Load(int3(sx, sy, 0)).xy;
    float self_depth_hit = tex1_192.Load(int3(atlas_x, atlas_y, 0)).x;
    float tex0_2560_val = tex0_2560.Load(int3(0, 0, 0)).x;

    CbvView cbv1_512 = make_cbv(t1_base, 512u);
    float exposure_s = asfloat(cbv_load1(cbv1_512, 84u));
    float cos_bias = asfloat(cbv_load1(cbv1_512, 112u));
    float depth_tol = asfloat(cbv_load1(cbv1_512, 268u));
    int max_layers = (int)cbv_load1(cbv1_512, 500u);
    float3 m_w0 = asfloat(cbv_load3(cbv1_512, 336u));
    float3 m_w1 = asfloat(cbv_load3(cbv1_512, 352u));
    float3 m_w2 = asfloat(cbv_load3(cbv1_512, 368u));

    float2 fgrid = float2(float(grid_w), float(grid_h));
    int base_px = int(mad(fgrid.x, inv_screen.x * (float(sx) + 0.5f + jitter.x), -0.5f));
    int base_py = int(mad(fgrid.y, inv_screen.y * (float(sy) + 0.5f + jitter.y), -0.5f));

    float plane_scale = max(9.99999975e-06f, probe_depth);
    float inv_plane_scale = 1.0f / plane_scale;
    float inv_cos_denom = 1.0f / (1.0f - cos_bias);
    float inv_cos_denom_abs = isinf(inv_cos_denom) ? abs(inv_cos_denom) : inv_cos_denom;

    // Loop 1 accumulators (12 total, matching v563..v574)
    float3 sum_lit = 0.0f;
    float  sum_lit_w = 0.0f;
    float3 sum_occ = 0.0f;
    float  sum_occ_w = 0.0f;
    float  sum_plane_w = 0.0f;
    float  sum_buf64 = 0.0f;
    float  sum_buf32 = 0.0f;
    float  sum_ndotn_plane = 0.0f;

    if (max_layers > 0) {
        RawView raw1_128 = make_raw(t1_base, 128u);
        Buffer<float4> buf1_0  = heap_buf(t1_base, 0u);
        Buffer<float4> buf1_32 = heap_buf(t1_base, 32u);
        Buffer<float4> buf1_64 = heap_buf(t1_base, 64u);

        for (int dy = 0; dy < 2; ++dy) {
            int py = base_py + dy;
            for (int dx = 0; dx < 2; ++dx) {
                int px = base_px + dx;
                if ((px | py) < 0 || uint(px) >= grid_w || uint(py) >= grid_h)
                    continue;

                uint base_probe_idx = uint(py) * grid_w + uint(px);
                for (int layer = 0; layer < max_layers; ++layer) {
                    uint nbr_idx = base_probe_idx + uint(layer) * grid_w * grid_h;
                    uint3 nbr_hdr = raw_load3(raw1_128, nbr_idx * 12u);
                    float nbr_depth = asfloat(nbr_hdr.y);
                    if (nbr_depth < 0.0f)
                        break;

                    uint nbr_packed_xy = nbr_hdr.x;
                    uint nbr_sx = nbr_packed_xy & 8191u;
                    uint nbr_sy = (nbr_packed_xy >> 13u) & 8191u;
                    uint nbr_flags = nbr_packed_xy >> 26u;

                    uint elem_idx = min(nbr_idx, MAX_ELEM);
                    float nbr_b64 = float(asuint(buf1_64[elem_idx].x));

                    float3 nbr_n = unpack_probe_normal(nbr_hdr.z);
                    float3 nb1, nb2;
                    tangent_basis(nbr_n, nb1, nb2);

                    float d0 = abs(nbr_depth - probe_depth) * inv_plane_scale;
                    float d1 = abs((depth_tol + nbr_depth) - probe_depth) * inv_plane_scale;
                    float plane_w = saturate(1.0f - min(d0, d1) * 4.0f);

                    float n_uvx = mad(inv_screen.x * (float(nbr_sx) + 0.5f), 2.0f, -1.0f);
                    float n_uvy = mad(inv_screen.y * (float(nbr_sy) + 0.5f), -2.0f, 1.0f);

                    float dx_scr = fgrid.x * 0.5f * inv_screen.x * (float(nbr_sx) - float(sx));
                    float dy_scr = fgrid.y * 0.5f * inv_screen.y * (float(nbr_sy) - float(sy));
                    float dist_w = plane_w / mad(0.25f, mad(dx_scr, dx_scr, dy_scr * dy_scr), 1.0f);

                    sum_plane_w += plane_w;
                    sum_buf64 = mad(nbr_b64, plane_w, sum_buf64);

                    float ndotn = max(0.0f, dot(n_c, nbr_n));
                    if (layer == 0 && (nbr_flags & 1u) != 0u) {
                        float lit_w = dist_w * ndotn;
                        sum_lit_w += lit_w;
                        uint packed_lit = asuint(buf1_0[elem_idx].x);
                        sum_lit += unpack_r9g9b9e5(packed_lit) * lit_w;
                    }

                    float ndotn_plane = ndotn * plane_w;
                    sum_ndotn_plane += ndotn_plane;
                    float nbr_b32 = float(asuint(buf1_32[elem_idx].x));
                    sum_buf32 = mad(nbr_b32, ndotn_plane, sum_buf32);

                    float3 local_nbr = float3(dot(nb1, ray_dir), dot(nb2, ray_dir), dot(nbr_n, ray_dir));
                    float2 oct_uv = dir_to_oct_coord(local_nbr);
                    uint ox = min(uint(oct_uv.x), 7u);
                    uint oy = min(uint(oct_uv.y), 7u);
                    uint n_tile_y = ((nbr_idx >> 5u) & 0x07FFFFF8u) | oy;
                    uint n_tile_x = ((nbr_idx << 3u) & 0x000007F8u) | ox;

                    float nbr_hit_d = tex1_192.Load(int3(n_tile_x, n_tile_y, 0)).x;
                    float3 nbr_occ = tex1_224.Load(int3(n_tile_x, n_tile_y, 0)).xyz;

                    float3 hit_off;
                    hit_off.x = mad(m_w0.x, n_uvx, mad(m_w0.y, n_uvy, m_w0.z)) * nbr_depth - probe_pos.x;
                    hit_off.y = mad(m_w1.x, n_uvx, mad(m_w1.y, n_uvy, m_w1.z)) * nbr_depth - probe_pos.y;
                    hit_off.z = mad(m_w2.x, n_uvx, mad(m_w2.y, n_uvy, m_w2.z)) * nbr_depth - probe_pos.z;
                    float min_hit = min(self_depth_hit, nbr_hit_d);
                    float3 to_hit = mad(min_hit, ray_dir, hit_off);
                    float cos_hit = dot(normalize(to_hit), ray_dir);
                    float ang_w = saturate((cos_hit - cos_bias) * inv_cos_denom_abs);
                    float front_w = (local_nbr.z > 0.0f) ? 1.0f : 0.0f;
                    float occ_w = dist_w * ang_w * front_w;
                    sum_occ_w += occ_w;
                    sum_occ += nbr_occ * occ_w;

                    if ((nbr_flags & 32u) == 0u)
                        break;
                }
            }
        }
    }

    RawView raw0_1216 = make_raw(t0_base, 1216u);
    float raw0_1216_val = (sum_occ_w > 0.0f || sum_lit_w > 0.0f) ? asfloat(raw_load1(raw0_1216, 0u)) : 1.0f;

    float3 occ_norm = (sum_occ_w > 0.0f) ? (sum_occ * (raw0_1216_val / sum_occ_w)) : sum_occ;
    uint   avg_b32  = (sum_ndotn_plane > 0.0f) ? uint(mad(sum_buf32, 1.0f / sum_ndotn_plane, 0.5f)) : 0u;
    float3 lit_norm = (sum_lit_w > 0.0f) ? (sum_lit * (raw0_1216_val / sum_lit_w)) : sum_lit;
    float  lit_valid = (sum_lit_w > 0.0f) ? 1.0f : 0.0f;
    float  avg_b64  = (sum_plane_w > 0.0f) ? (sum_buf64 / sum_plane_w) : sum_buf64;

    RawView raw0_736 = make_raw(t0_base, 736u);
    float2 raw0_736_val = asfloat(raw_load2(raw0_736, 0u));
    float3 self_rad = tex1_256.Load(int3(atlas_x, atlas_y, 0)).xyz * raw0_736_val.x;

    float tone_scale = exposure_s * tex0_2560_val;
    float self_tm_w = 1.0f / mad(luminance(self_rad), tone_scale, 1.0f);
    float3 self_tm = self_rad * self_tm_w;

    int nbr_rad = ((grid_w * grid_h) <= g) ? 1 : 2;
    float nbr_step = (avg_b32 == 0u) ? 0.0625f : 0.5f;
    float2 nbr_step_inv = float2(float(grid_w), float(grid_h)) * nbr_step;

    float  sum_lit2_w = 0.0f;
    float  sum_self_w = 1.0f;
    float3 sum_lit2 = 0.0f;
    float3 sum_lit2_sq = 0.0f;
    float3 sum_rad2 = self_rad;
    float3 sum_rad2_sq = self_rad * self_rad;
    float3 sum_tm2 = self_tm;
    float  sum_tm2_w = self_tm_w;

    // Loop 2: spatial probe neighborhood + layer gather
    {
        Buffer<float4> buf1_160 = heap_buf(t1_base, 160u);
        for (int dy = -nbr_rad; dy <= nbr_rad; ++dy) {
            int py = int(grid_px_y) + dy;
            for (int dx = -nbr_rad; dx <= nbr_rad; ++dx) {
                int px = int(grid_px_x) + dx;
                if ((px | py) < 0 || uint(px) >= grid_w || uint(py) >= grid_h || max_layers <= 0)
                    continue;

                uint base_probe_idx = uint(py) * grid_w + uint(px);
                for (int layer = 0; layer < max_layers; ++layer) {
                    if (layer > 0 && (dx | dy) != 0)
                        break;

                    uint nbr_idx = base_probe_idx + uint(layer) * grid_w * grid_h;
                    uint3 nbr_hdr = raw_load3(raw0_1120, nbr_idx * 12u);
                    float nbr_depth = asfloat(nbr_hdr.y);
                    if (nbr_depth < 0.0f)
                        break;

                    uint nbr_packed_xy = nbr_hdr.x;
                    uint nbr_sx = nbr_packed_xy & 8191u;
                    uint nbr_sy = (nbr_packed_xy >> 13u) & 8191u;
                    uint nbr_flags = nbr_packed_xy >> 26u;

                    float3 nbr_n = unpack_probe_normal(nbr_hdr.z);
                    float3 nb1, nb2;
                    tangent_basis(nbr_n, nb1, nb2);

                    float d_depth = abs(nbr_depth - probe_depth) * inv_plane_scale;
                    float plane_w = saturate(1.0f - d_depth * 4.0f);

                    float2 d_norm = float2(
                        mad(float(nbr_sx) + 0.5f, inv_screen.x, -(float(sx) + 0.5f) * inv_screen.x) * nbr_step_inv.x,
                        mad(float(nbr_sy) + 0.5f, inv_screen.y, -(float(sy) + 0.5f) * inv_screen.y) * nbr_step_inv.y);
                    float dist_w = plane_w / mad(d_norm.x, d_norm.x, mad(d_norm.y, d_norm.y, 1.0f));

                    if (layer == 0 && (probe_flags & 1u) != 0u && (nbr_flags & 1u) != 0u) {
                        uint packed_lit2 = asuint(buf1_160[min(nbr_idx, MAX_ELEM)].x);
                        float3 lit2_c = unpack_r9g9b9e5(packed_lit2) * raw0_736_val.x;
                        float ndotn_2 = saturate(dot(n_c, nbr_n));
                        float lit2_tm_w = 1.0f / mad(luminance(lit2_c), tone_scale, 1.0f);
                        float3 lit2_tm = lit2_c * lit2_tm_w;
                        float lw = dist_w * ndotn_2;
                        sum_lit2_w += lw;
                        sum_lit2 += lit2_tm * lw;
                        sum_lit2_sq += (lit2_tm * lit2_tm) * lw;
                    }

                    if (nbr_idx != g) {
                        float3 local_nbr = float3(dot(nb1, ray_dir), dot(nb2, ray_dir), dot(nbr_n, ray_dir));
                        float2 oct_uv = dir_to_oct_coord(local_nbr);
                        uint ox = min(uint(oct_uv.x), 7u);
                        uint oy = min(uint(oct_uv.y), 7u);
                        uint n_tile_y = ((nbr_idx >> 5u) & 0x07FFFFF8u);
                        uint n_tile_x = ((nbr_idx << 3u) & 0x000007F8u);

                        float2 uv_samp = (float2(clamp(oct_uv.x, 0.5f, 7.5f), clamp(oct_uv.y, 0.5f, 7.5f)) + float2(float(n_tile_x), float(n_tile_y))) * inv_atlas;
                        float3 s_rad = tex1_256.SampleLevel(s0, uv_samp, 0.0f).xyz * raw0_736_val.x;
                        float nbr_hit_d = tex1_192.Load(int3(n_tile_x + ox, n_tile_y + oy, 0)).x;

                        float n_uvx = mad(inv_screen.x * (float(nbr_sx) + 0.5f), 2.0f, -1.0f);
                        float n_uvy = mad(inv_screen.y * (float(nbr_sy) + 0.5f), -2.0f, 1.0f);
                        float3 hit_off;
                        hit_off.x = mad(m_w0.x, n_uvx, mad(m_w0.y, n_uvy, m_w0.z)) * nbr_depth - probe_pos.x;
                        hit_off.y = mad(m_w1.x, n_uvx, mad(m_w1.y, n_uvy, m_w1.z)) * nbr_depth - probe_pos.y;
                        hit_off.z = mad(m_w2.x, n_uvx, mad(m_w2.y, n_uvy, m_w2.z)) * nbr_depth - probe_pos.z;
                        float min_hit = min(self_depth_hit, nbr_hit_d);
                        float3 to_hit = mad(min_hit, ray_dir, hit_off);
                        float cos_hit = dot(normalize(to_hit), ray_dir);
                        float vis_w = saturate((cos_hit - 0.95f) * 20.0f);

                        float front_w = (local_nbr.z > 0.0f) ? 1.0f : 0.0f;
                        float sw = plane_w * front_w;
                        float vw = dist_w * vis_w * front_w;
                        float s_tm_w = 1.0f / mad(luminance(s_rad), tone_scale, 1.0f);

                        sum_self_w += sw;
                        sum_tm2_w += vw * s_tm_w;
                        sum_tm2 += (vw * s_tm_w) * s_rad;
                        sum_rad2 += sw * s_rad;
                        sum_rad2_sq += sw * (s_rad * s_rad);
                    }

                    if ((probe_flags & 32u) == 0u)
                        break;
                }
            }
        }
    }

    float3 lit2_mean = (sum_lit2_w > 0.0f) ? (sum_lit2 / sum_lit2_w) : sum_lit2;
    float3 tm2_mean  = (sum_tm2_w > 0.0f) ? (sum_tm2 / sum_tm2_w) : sum_tm2;

    bool is_t0 = (tid.x | tid.y) == 0u;
    if (is_t0) {
        lds[0] = 0u;
        lds[1] = 0u;
    }
    GroupMemoryBarrierWithGroupSync();

    // Section 4: 3x3 intra-probe spatial filter
    float  f_w = sum_self_w;
    float3 f_rad = sum_rad2;
    float3 f_rad_sq = sum_rad2_sq;
    for (int fdx = -1; fdx <= 1; ++fdx) {
        int nx = int(lane_x) + fdx;
        for (int fdy = -1; fdy <= 1; ++fdy) {
            int ny = int(lane_y) + fdy;
            if (nx >= 0 && nx <= 7 && ny >= 0 && ny <= 7 && (nx | ny) != 0) {
                float3 tc = tex1_256.Load(int3(tile_x_base + uint(nx), tile_y_base + uint(ny), 0)).xyz * raw0_736_val.x;
                f_w += 1.0f;
                f_rad += tc;
                f_rad_sq += tc * tc;
            }
        }
    }

    uint4 cb_32 = cbv_load4(cbv1_512, 32u);
    uint  firefly_en = cb_32.x;
    uint  pack_mode  = cb_32.w;

    uint   max_hist = 1u;
    float  hist_alpha = 0.0f;
    float  firefly_w = 0.0f;
    float3 out_rad = lit2_mean;

    if (firefly_en != 0u) {
        float hist_cap = asfloat(cbv_load1(cbv1_512, 56u));
        uint  hist_max = cbv_load1(cbv1_512, 456u);
        max_hist = min(hist_max, avg_b32 + 1u);
        hist_alpha = min(hist_cap, 1.0f - 1.0f / float(int(max_hist)));

        if (sum_occ_w > 0.0f) {
            float inv_fw = 1.0f / f_w;
            float3 mean_r = f_rad * inv_fw;
            float3 var_r = sqrt(abs(mad(-mean_r, mean_r, f_rad_sq * inv_fw)));
            float3 r_lo = mean_r - var_r;
            float3 r_hi = mean_r + var_r;

            float3 cl_occ = med3_f3(occ_norm, r_lo, r_hi);
            float3 occ_p = to_perceptual(occ_norm);

            float3 cb_528 = asfloat(cbv_load3(cbv1_512, 528u));
            float firefly_scale = mad(cb_528.x, tex0_2560_val, cb_528.y);
            float3 s_occ = firefly_scale * occ_norm;
            float3 s_mean = firefly_scale * mean_r;
            float3 s_var  = firefly_scale * var_r;

            float lum_occ  = luminance(s_occ);
            float lum_mean = luminance(s_mean);
            float lum_var  = max(0.00999999978f, luminance(s_var));
            float locc_p   = (lum_occ > 1.0f) ? sqrt(lum_occ) : lum_occ;
            float lmean_p  = (lum_mean > 1.0f) ? sqrt(lum_mean) : lum_mean;
            float lvar_p   = (lum_var > 1.0f) ? sqrt(lum_var) : lum_var;

            float ff_cond = mad(-cb_528.z, lvar_p, abs(locc_p - lmean_p));
            firefly_w = (ff_cond > 0.0f) ? 1.0f : 0.0f;

            float3 blended_occ = mad(firefly_w, cl_occ - occ_norm, occ_norm);
            float3 blended_occ_p = to_perceptual(blended_occ);
            float3 tm2_p = to_perceptual(tm2_mean);
            float3 lerped = mad(blended_occ_p - tm2_p, hist_alpha, tm2_p);
            out_rad = from_perceptual(lerped);
        }
    }

    if (firefly_w > 0.0f) {
        InterlockedAdd(lds[1], uint(2047.0f * firefly_w));
    }
    InterlockedAdd(lds[0], 2047u);
    GroupMemoryBarrierWithGroupSync();

    float3 out_scaled = out_rad * raw0_736_val.y;
    RWTexture2D<float4> out_tex = heap_rwtex2d(t1_base, (pack_mode != 0u) ? 448u : 416u);
    if (pack_mode != 0u) {
        uint packed = pack_r9g9b9e5(out_scaled);
        out_tex[uint2(atlas_x, atlas_y)] = asfloat(uint4(packed, packed, packed, packed));
    } else {
        out_tex[uint2(atlas_x, atlas_y)] = float4(out_scaled, 0.0f);
    }

    if (!is_t0)
        return;

    uint lds_ff = lds[1];
    float ff_ratio = 0.0f;
    if (lds_ff != 0u) {
        float ff_scale = asfloat(cbv_load1(cbv1_512, 468u));
        float f_ff = float(lds_ff) * 0.000488519785f;
        float f_tot = float(lds[0]) * 0.000488519785f;
        float norm_ff = saturate(ff_scale * (f_ff / f_tot));
        ff_ratio = exp2(0.150000006f * log2(saturate((norm_ff - 0.100000001f) * 1.11111116f)));
    }

    uint mat_bits = probe_packed_n >> 24u;
    bool skip_hist = ((mat_bits & 7u) == 2u) || ((mat_bits & 3u) == 1u) || (sum_plane_w <= 0.0f);

    RWBuffer<float4> uav_320 = heap_rwbuf(t1_base, 320u);
    uint g_elem = min(g, MAX_ELEM);

    float depth_diff_w = 0.0f;
    if (!skip_hist) {
        uint cur_b0 = asuint(uav_320[g_elem].x);
        float hist_d_scale = asfloat(cbv_load1(cbv1_512, 484u));
        depth_diff_w = saturate(hist_d_scale * (abs(float(cur_b0) - avg_b64) * 0.00392156886f));
    }
    float comb_w = max(ff_ratio, depth_diff_w);

    float3 final_rad = lit2_mean;
    if (lit_valid > 0.0f) {
        float inv_mw = 1.0f / sum_lit2_w;
        float inv_fw = 1.0f / f_w;
        float3 m_mean_fw = sum_lit2 * inv_fw;
        float3 m_var = sqrt(abs(mad(-m_mean_fw, m_mean_fw, sum_lit2_sq * inv_mw)));
        float3 m_lo = m_mean_fw - m_var;
        float3 m_hi = m_mean_fw + m_var;

        float3 lit_tm = lit_norm * (1.0f / mad(luminance(lit_norm), tone_scale, 1.0f));
        float3 cl_lit = med3_f3(lit_tm, m_lo, m_hi);

        float log_exp = asfloat(cbv_load1(cbv1_512, 128u));
        float blend_t = exp2(log_exp * log2(1.0f - ff_ratio)) * hist_alpha;
        float3 lerped_lit = mad(cl_lit - lit2_mean, blend_t, lit2_mean);
        float inv_un_tm = 1.0f / mad(-luminance(lerped_lit), tone_scale, 1.0f);
        final_rad = lerped_lit * inv_un_tm;
    }

    float3 out_probe = final_rad * raw0_736_val.y;
    uint packed_probe = pack_r9g9b9e5(out_probe);
    uint pack_w = (uint(15.0f * depth_diff_w) << 4u) | uint(15.0f * ff_ratio);
    int  hist_cnt = max(int((1.0f - comb_w) * float(int(max_hist))), 1);

    float4 cur320 = uav_320[g_elem];
    uav_320[g_elem] = float4(cur320.x, asfloat(pack_w), cur320.z, cur320.w);
    heap_rwbuf(t1_base, 352u)[g_elem] = float4(asfloat(packed_probe), 0.0f, 0.0f, 0.0f);
    heap_rwbuf(t1_base, 384u)[g_elem] = asfloat(uint4(hist_cnt, hist_cnt, hist_cnt, hist_cnt));
}
