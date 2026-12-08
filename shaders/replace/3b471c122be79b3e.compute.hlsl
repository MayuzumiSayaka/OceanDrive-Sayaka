// 3b471c122be79b3e, compute: GPU cluster/meshlet culling (transform, bone palette, cone, frustum, HZB) + indirect emit.
// [numthreads(64, 1, 1)], one thread per cluster in a 24-byte batch record (g = group.x + ud[2].x).
//
// Native SM 6.6 replacement:
// - Eliminates 4x CFG duplication of the HZB culling block and 2x duplication of the frustum culling block.
// - Eliminates 4x unrolled HZB 2x2 quad GetDimensions/coord/min boilerplate via sample_hzb_quad().
// - Hoists all t252 (table_lists), t253 (view_shifts), and t255 (view_strides) lookups once per scope.
// - Eliminates legacy_mul / FMin / FMax zero/NaN select bloat and dynamic-index alloca spills.
// - Clamps dynamic ResourceHeap indices (ud[1].z and slot_b) to VIEW_TITLE_LIMIT with NonUniformResourceIndex.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (12 dwords: ud[1].x = Table 0, ud[1].y = counter stride/flags, ud[1].z = batch heap slot, ud[2].x = group base)
// - s0 space0: immediate sampler (declared in translation interface; unused)
// - t252, t253, t255 space1: descriptor table lists, view buffer byte shifts, view buffer strides

cbuffer UserData : register(b0, space0) { uint4 ud[3]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists  : register(t252, space1);
ByteAddressBuffer view_shifts  : register(t253, space1);
ByteAddressBuffer view_strides : register(t255, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

struct BindlessCBV
{
    uint4 data[4096];
};

uint table_entry(uint table_base, uint off)
{
    return table_lists.Load(min(((table_base + off) >> 5u) << 2u, MAX_BYTE));
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
}

uint shifted_addr(uint base, uint off)
{
    uint at = off + base;
    return min(at < base ? off : at, MAX_BYTE);
}

uint shifted_load(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load(shifted_addr(base, off));
}

uint2 shifted_load2(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load2(shifted_addr(base, off));
}

uint3 shifted_load3(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load3(shifted_addr(base, off));
}

uint4 shifted_load4(ByteAddressBuffer v, uint base, uint off)
{
    return v.Load4(shifted_addr(base, off));
}

uint cbv_comp(uint4 v, uint c)
{
    return (c == 0u) ? v.x : (c == 1u) ? v.y : (c == 2u) ? v.z : v.w;
}

uint load_dyn_u1(uint slot, bool is_cbv, uint shift, uint off)
{
    if (is_cbv)
    {
        ConstantBuffer<BindlessCBV> cb = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
        return cbv_comp(cb.data[off >> 4u], (off >> 2u) & 3u);
    }
    ByteAddressBuffer buf = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
    return shifted_load(buf, shift, off);
}

uint2 load_dyn_u2(uint slot, bool is_cbv, uint shift, uint off)
{
    if (is_cbv)
    {
        ConstantBuffer<BindlessCBV> cb = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
        uint r0 = off >> 4u;
        uint4 v0 = cb.data[r0];
        uint c = (off >> 2u) & 3u;
        if (c == 0u) return v0.xy;
        if (c == 1u) return v0.yz;
        if (c == 2u) return v0.zw;
        return uint2(v0.w, cb.data[r0 + 1u].x);
    }
    ByteAddressBuffer buf = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
    return shifted_load2(buf, shift, off);
}

void load_dyn_mat3x4(
    uint slot,
    bool is_cbv,
    uint shift,
    uint off,
    out float4 m0,
    out float4 m1,
    out float4 m2)
{
    if (is_cbv)
    {
        ConstantBuffer<BindlessCBV> cb = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
        uint r0 = off >> 4u;
        uint4 v0 = cb.data[r0];
        uint4 v1 = cb.data[r0 + 1u];
        uint4 v2 = cb.data[r0 + 2u];
        uint c = (off >> 2u) & 3u;
        if (c == 0u)
        {
            m0 = asfloat(v0);
            m1 = asfloat(v1);
            m2 = asfloat(v2);
        }
        else
        {
            uint4 v3 = cb.data[r0 + 3u];
            if (c == 1u)
            {
                m0 = asfloat(uint4(v0.y, v0.z, v0.w, v1.x));
                m1 = asfloat(uint4(v1.y, v1.z, v1.w, v2.x));
                m2 = asfloat(uint4(v2.y, v2.z, v2.w, v3.x));
            }
            else if (c == 2u)
            {
                m0 = asfloat(uint4(v0.z, v0.w, v1.x, v1.y));
                m1 = asfloat(uint4(v1.z, v1.w, v2.x, v2.y));
                m2 = asfloat(uint4(v2.z, v2.w, v3.x, v3.y));
            }
            else
            {
                m0 = asfloat(uint4(v0.w, v1.x, v1.y, v1.z));
                m1 = asfloat(uint4(v1.w, v2.x, v2.y, v2.z));
                m2 = asfloat(uint4(v2.w, v3.x, v3.y, v3.z));
            }
        }
        return;
    }
    ByteAddressBuffer buf = ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
    m0 = asfloat(shifted_load4(buf, shift, off));
    m1 = asfloat(shifted_load4(buf, shift, off + 16u));
    m2 = asfloat(shifted_load4(buf, shift, off + 32u));
}

float4 mul_affine_col(float3 c, float4 l0, float4 l1, float4 l2, float w)
{
    return float4(
        mad(l2.x, c.z, mad(l1.x, c.y, l0.x * c.x)),
        mad(l2.y, c.z, mad(l1.y, c.y, l0.y * c.x)),
        mad(l2.z, c.z, mad(l1.z, c.y, l0.z * c.x)),
        w + mad(l2.w, c.z, mad(l1.w, c.y, l0.w * c.x)));
}

bool frustum_plane_ok(float4 plane, float3 c, float neg_radius)
{
    float inv_len = rsqrt(dot(plane, plane));
    float4 np = plane * inv_len;
    float d = mad(c.z, np.z, mad(c.x, np.x, mad(c.y, np.y, np.w)));
    return d >= neg_radius;
}

float sample_hzb_quad(
    Texture2D<float4> tex_hzb,
    uint mip,
    float base_x,
    float base_y,
    float max_x,
    float max_y,
    float ox,
    float oy,
    bool cond_x1,
    bool cond_y1,
    float cur_min)
{
    float px0 = base_x + ox;
    float px1 = px0 + 1.0f;
    float py0 = base_y + oy;
    float py1 = py0 + 1.0f;

    int ix0 = int(min(max(px0, 0.0f), max_x));
    int ix1 = int(min(max(px1, 0.0f), max_x));
    int iy0 = int(min(max(py0, 0.0f), max_y));
    int iy1 = int(min(max(py1, 0.0f), max_y));

    float d01 = tex_hzb.Load(int3(ix0, iy1, mip)).x;
    float d11 = tex_hzb.Load(int3(ix1, iy1, mip)).x;
    float d10 = tex_hzb.Load(int3(ix1, iy0, mip)).x;
    float d00 = tex_hzb.Load(int3(ix0, iy0, mip)).x;

    float v01 = cond_y1 ? d01 : cur_min;
    float v11 = (cond_x1 && cond_y1) ? d11 : cur_min;
    float v10 = cond_x1 ? d10 : cur_min;

    return min(min(cur_min, min(v01, v11)), min(v10, d00));
}

bool cluster_visible(
    uint t0_base,
    ByteAddressBuffer cb_32,
    uint cb_32_base,
    ByteAddressBuffer buf_b,
    uint shift_b,
    uint cluster_off,
    uint c_w0,
    uint cull_flags,
    float4 m0,
    float4 m1,
    float4 m2)
{
    uint2 c_w12 = shifted_load2(buf_b, shift_b, cluster_off + 8u);
    uint w_box = c_w12.x;
    uint w_cone = c_w12.y;

    float3 cone_local = float3(0.0f, 0.0f, 0.0f);
    float cone_cutoff = 0.0f;
    bool has_cone = false;
    uint cone_bits = w_cone >> 14u;
    if (cone_bits != 0u)
    {
        float ox = float(cone_bits & 63u);
        float oy = float((cone_bits >> 6u) & 63u);
        float oa = float(w_cone >> 26u);
        float px = mad(asfloat(0x3D020821u), ox, -1.0f);
        float py = mad(asfloat(0x3D020821u), oy, -1.0f);
        float nz = 1.0f - abs(px) - abs(py);
        float t = saturate(-nz);
        float ny = py + ((py >= 0.0f) ? -t : t);
        float nx = px + ((px >= 0.0f) ? -t : t);
        float inv_len = rsqrt(mad(nz, nz, mad(nx, nx, ny * ny)));
        cone_local = float3(nx, ny, nz) * inv_len;
        cone_cutoff = mad(asfloat(0x3D020821u), oa, -1.0f);
        has_cone = true;
    }

    uint exp_bits = w_box >> 28u;
    float scale_half = float(1u << (7u + exp_bits));
    float step = scale_half * asfloat(0x3A000801u);
    float cx = mad(step, float(w_box & 4095u), -scale_half);
    float cy = mad(step, float((w_box >> 12u) & 4095u), -scale_half);
    float cz = mad(step, float(w_cone & 4095u), -scale_half);

    float3 center = float3(m0.w, m1.w, m2.w) + cx * m0.xyz + cy * m1.xyz + cz * m2.xyz;
    float max_axis = max(max(sqrt(dot(m2.xyz, m2.xyz)), sqrt(dot(m1.xyz, m1.xyz))), sqrt(dot(m0.xyz, m0.xyz)));
    float radius = max_axis * f16tof32(c_w0 >> 16u);

    // 1. Cone / backface culling
    if ((cull_flags & 1u) != 0u && has_cone)
    {
        float3 nw_unnorm = cone_local.x * m0.xyz + cone_local.y * m1.xyz + cone_local.z * m2.xyz;
        float3 nw = nw_unnorm * rsqrt(dot(nw_unnorm, nw_unnorm));
        bool cone_ok;
        if ((cull_flags & 8u) != 0u)
        {
            float3 dir = asfloat(shifted_load3(cb_32, cb_32_base, 220u));
            cone_ok = dot(dir, nw) > cone_cutoff;
        }
        else
        {
            float3 cam_pos = asfloat(shifted_load3(cb_32, cb_32_base, 232u));
            float3 d = center - cam_pos;
            float dist = sqrt(dot(d, d));
            cone_ok = dot(d, nw) < mad(cone_cutoff, -dist, radius);
        }
        if (!cone_ok)
            return false;
    }

    if ((cull_flags & 6u) == 0u)
        return true;

    uint e_cb0 = table_entry(t0_base, 0u);
    ByteAddressBuffer cb_0 = cbv_view(e_cb0);
    uint cb_0_base = cbv_shifted_base(e_cb0);

    // 2. Frustum culling
    if ((cull_flags & 2u) != 0u)
    {
        if (radius <= 0.0f)
            return false;

        float3 fr0 = asfloat(shifted_load3(cb_0, cb_0_base, 12u));
        float3 fr1 = asfloat(shifted_load3(cb_0, cb_0_base, 28u));
        float3 fr2 = asfloat(shifted_load3(cb_0, cb_0_base, 44u));
        float3 fr3 = asfloat(shifted_load3(cb_0, cb_0_base, 60u));
        float3 c_vs = fr3 + center.x * fr0 + center.y * fr1 + center.z * fr2;

        float4 p76  = asfloat(shifted_load4(cb_0, cb_0_base, 76u));
        float4 p92  = asfloat(shifted_load4(cb_0, cb_0_base, 92u));
        float4 p108 = asfloat(shifted_load4(cb_0, cb_0_base, 108u));
        float  p124 = asfloat(shifted_load(cb_0, cb_0_base, 124u));
        float  p128 = asfloat(shifted_load(cb_0, cb_0_base, 128u));
        float  p136 = asfloat(shifted_load(cb_0, cb_0_base, 136u));

        float neg_r = -radius;
        float4 pl0 = float4(p76.w  + p76.x,  p92.w  + p92.x,  p108.w + p108.x, p136 + p124);
        float4 pl1 = float4(p76.w  - p76.x,  p92.w  - p92.x,  p108.w - p108.x, p136 - p124);
        float4 pl2 = float4(p76.w  - p76.y,  p92.w  - p92.y,  p108.w - p108.y, p136 - p128);
        float4 pl3 = float4(p76.w  + p76.y,  p92.w  + p92.y,  p108.w + p108.y, p136 + p128);

        if (!frustum_plane_ok(pl0, c_vs, neg_r) ||
            !frustum_plane_ok(pl1, c_vs, neg_r) ||
            !frustum_plane_ok(pl2, c_vs, neg_r) ||
            !frustum_plane_ok(pl3, c_vs, neg_r))
            return false;
    }

    // 3. HZB occlusion culling
    if ((cull_flags & 4u) != 0u)
    {
        float4 hz0 = asfloat(shifted_load4(cb_0, cb_0_base, 140u));
        float4 hz1 = asfloat(shifted_load4(cb_0, cb_0_base, 156u));
        float4 hz2 = asfloat(shifted_load4(cb_0, cb_0_base, 172u));
        float4 hz3 = asfloat(shifted_load4(cb_0, cb_0_base, 188u));

        float3 bmin = center - radius;
        float3 bmax = center + radius;

        float4 cx0 = hz0 * bmin.x + hz3;
        float4 cx1 = hz0 * bmax.x + hz3;

        float min_x = 1.0f;
        float max_x = -1.0f;
        float min_y = 1.0f;
        float max_y = -1.0f;
        float max_z = -1.0f;

        [unroll]
        for (uint iz = 0u; iz < 2u; ++iz)
        {
            float zc = (iz == 0u) ? bmin.z : bmax.z;
            float4 cz = hz2 * zc;
            [unroll]
            for (uint iy = 0u; iy < 2u; ++iy)
            {
                float yc = (iy == 0u) ? bmin.y : bmax.y;
                float4 cyz = hz1 * yc + cz;
                [unroll]
                for (uint ix = 0u; ix < 2u; ++ix)
                {
                    float4 clip = ((ix == 0u) ? cx0 : cx1) + cyz;
                    float inv_w = 1.0f / clip.w;
                    float ndc_z = (clip.z <= clip.w) ? (clip.z * inv_w) : 1.0f;
                    float ndc_x = clip.x * inv_w;
                    float ndc_y = clip.y * inv_w;

                    max_z = max(max_z, ndc_z);
                    min_x = min(min_x, ndc_x);
                    max_x = max(max_x, ndc_x);
                    min_y = min(min_y, ndc_y);
                    max_y = max(max_y, ndc_y);
                }
            }
        }

        if (max_z < 1.0f)
        {
            float2 hzb_dim = asfloat(shifted_load2(cb_0, cb_0_base, 68u));
            float pow_w = exp2(floor(log2(hzb_dim.x * 0.5f)));
            float pow_h = exp2(floor(log2(hzb_dim.y * 0.5f)));

            float uv_y0 = mad(max_y, -0.5f, 0.5f);
            float uv_y1 = mad(min_y, -0.5f, 0.5f);
            float uv_x0 = mad(min_x,  0.5f, 0.5f);
            float uv_x1 = mad(max_x,  0.5f, 0.5f);

            float px_x0 = floor(pow_w * uv_x0);
            float px_y0 = floor(pow_h * uv_y0);
            float px_x1 = ceil(pow_w * uv_x1);
            float px_y1 = ceil(pow_h * uv_y1);

            float max_span = max(px_x1 - px_x0, px_y1 - px_y0);
            float mip_hi = max(0.0f, ceil(log2(max_span)) - 1.0f);
            float mip_lo = max(0.0f, mip_hi - 1.0f);

            float scale_lo = exp2(-mip_lo);
            int tx0 = int(floor(scale_lo * px_x0));
            int ty0 = int(floor(scale_lo * px_y0));
            int tx1 = int(ceil(scale_lo * px_x1));
            int ty1 = int(ceil(scale_lo * px_y1));
            int sx = tx1 - tx0;
            int sy = ty1 - ty0;
            float scale_used = scale_lo;
            float mip_used = mip_lo;

            if (sx > 4 || sy > 4)
            {
                float scale_hi = exp2(-mip_hi);
                tx0 = int(floor(scale_hi * px_x0));
                ty0 = int(floor(scale_hi * px_y0));
                tx1 = int(ceil(scale_hi * px_x1));
                ty1 = int(ceil(scale_hi * px_y1));
                sx = tx1 - tx0;
                sy = ty1 - ty0;
                scale_used = scale_hi;
                mip_used = mip_hi;
            }

            if (sx > 0 && sy > 0)
            {
                float uv_x = (float(tx0) + 0.5f) / floor(scale_used * pow_w);
                float uv_y = (float(ty0) + 0.5f) / floor(scale_used * pow_h);
                uint mip_level = uint(round(max(mip_used, 0.0f)));

                Texture2D<float4> tex_hzb = ResourceDescriptorHeap[min(table_entry(t0_base, 64u), NULL_SLOT)];
                uint mw, mh, levels;
                tex_hzb.GetDimensions(mip_level, mw, mh, levels);
                float fmw = float(mw);
                float fmh = float(mh);
                float max_mx = fmw - 1.0f;
                float max_my = fmh - 1.0f;
                float base_x = floor(uv_x * fmw - 0.5f);
                float base_y = floor(uv_y * fmh - 0.5f);

                float hzb_min = 1.0f;
                hzb_min = sample_hzb_quad(tex_hzb, mip_level, base_x, base_y, max_mx, max_my, 0.0f, 0.0f, sx > 1, sy > 1, hzb_min);
                if (sx > 2)
                {
                    hzb_min = sample_hzb_quad(tex_hzb, mip_level, base_x, base_y, max_mx, max_my, 2.0f, 0.0f, sx > 3, sy > 1, hzb_min);
                }
                if (sy > 2)
                {
                    hzb_min = sample_hzb_quad(tex_hzb, mip_level, base_x, base_y, max_mx, max_my, 0.0f, 2.0f, sx > 1, sy > 3, hzb_min);
                }
                if (sx > 2 && sy > 2)
                {
                    hzb_min = sample_hzb_quad(tex_hzb, mip_level, base_x, base_y, max_mx, max_my, 2.0f, 2.0f, sx > 3, sy > 3, hzb_min);
                }

                if (max_z < hzb_min)
                    return false;
            }
        }
    }

    return true;
}

[numthreads(64, 1, 1)]
void main(uint3 group : SV_GroupID, uint3 tid : SV_GroupThreadID)
{
    uint t0_base = ud[1].x;
    uint g = group.x + ud[2].x;

    uint e_cb32 = table_entry(t0_base, 32u);
    ByteAddressBuffer cb_32 = cbv_view(e_cb32);
    uint cb_32_base = cbv_shifted_base(e_cb32);

    uint slot_a = min(ud[1].z & 0x07FFFFFFu, VIEW_TITLE_LIMIT);
    uint stride_a = view_strides.Load(min(slot_a, SHIFT_MASK) << 2u);
    bool is_cbv_a = (stride_a == 0u);
    uint shift_a = is_cbv_a ? 0u : view_shifts.Load(min(slot_a, SHIFT_MASK) << 2u);

    uint base_0 = shifted_load(cb_32, cb_32_base, 0u);
    uint rec_off = base_0 + g * 24u;

    uint2 w01 = load_dyn_u2(slot_a, is_cbv_a, shift_a, rec_off);
    uint2 w34 = load_dyn_u2(slot_a, is_cbv_a, shift_a, rec_off + 12u);
    uint w2 = load_dyn_u1(slot_a, is_cbv_a, shift_a, rec_off + 8u);

    uint w0 = w01.x;
    uint w1 = w01.y;
    uint w3 = w34.x;
    uint w4 = w34.y;

    uint slot_b_raw = w0 & 0x00FFFFFFu;
    uint cull_flags = w0 >> 24u;

    uint w1_lo = w1 & 0x00FFFFFFu;
    uint w1_stride = (w1 >> 22u) & 252u;
    bool use_mode1 = ((w1 >> 30u) & 1u) != 0u;
    bool use_int_tile = ((w1 >> 30u) & 2u) != 0u;

    uint base_xf_off = (w2 << 4u) & 268435440u;
    uint inst_idx = w3 >> 16u;
    uint base_cluster = w3 & 65535u;
    uint out_base = w4 & 1048575u;
    uint counter_idx = (w4 >> 20u) & 1023u;
    bool no_bone = (int(w4) >= 0);

    uint xf_mask;
    uint xf_stride;
    uint remap_off;
    uint remap_base;
    if (no_bone)
    {
        xf_mask = 0xFFFFFFFFu >> (24u & ~(w2 >> 27u));
        xf_stride = (w2 >> 22u) & 252u;
        remap_off = 0u;
        remap_base = 0u;
    }
    else
    {
        uint w5 = load_dyn_u1(slot_a, is_cbv_a, shift_a, rec_off + 20u);
        xf_mask = w2 >> 24u;
        xf_stride = 0u;
        remap_off = (w5 << 4u) & 268435440u;
        remap_base = ((w5 >> 24u) << 8u) | (w2 >> 24u);
    }

    float4 m0, m1, m2;
    if (use_mode1)
    {
        uint xf_idx = inst_idx;
        if (xf_stride != 0u)
        {
            xf_idx = load_dyn_u1(slot_a, is_cbv_a, shift_a, inst_idx * xf_stride + base_xf_off) & xf_mask;
        }
        uint mat_off = xf_idx * w1_stride + (w1_lo << 4u);

        float4 cam_off = asfloat(shifted_load4(cb_32, cb_32_base, 204u));
        load_dyn_mat3x4(slot_a, is_cbv_a, shift_a, mat_off, m0, m1, m2);

        uint cam_packed = asuint(cam_off.w);
        int cam_ix = int(cam_packed << 16u) >> 16;
        int cam_iy = int(cam_packed) >> 16;
        float tx = m0.w - cam_off.x;
        float ty = m1.w - cam_off.y;
        float tz = m2.w - cam_off.z;

        if (use_int_tile)
        {
            uint tile_w = load_dyn_u1(slot_a, is_cbv_a, shift_a, mat_off + 100u);
            int tile_ix = int(tile_w << 16u) >> 16;
            int tile_iy = int(tile_w) >> 16;
            m0.w = tx + float((tile_ix - cam_ix) << 5);
            m1.w = ty + float((tile_iy - cam_iy) << 5);
        }
        else
        {
            float qx = trunc(tx * 0.03125f);
            float qy = trunc(ty * 0.03125f);
            m0.w = mad(32.0f, qx - float(cam_ix), mad(-32.0f, qx, tx));
            m1.w = mad(32.0f, qy - float(cam_iy), mad(-32.0f, qy, ty));
        }
        m2.w = tz;
    }
    else
    {
        uint mat_base = shifted_load(cb_32, cb_32_base, 4u);
        uint mat_off = mat_base + w1_lo * 48u;
        load_dyn_mat3x4(slot_a, is_cbv_a, shift_a, mat_off, m0, m1, m2);
    }

    uint cluster_id = base_cluster + tid.x;
    uint slot_b = min(slot_b_raw, VIEW_TITLE_LIMIT);
    uint stride_b = view_strides.Load(min(slot_b, SHIFT_MASK) << 2u);
    bool is_cbv_b = (stride_b == 0u);
    uint shift_b = is_cbv_b ? 0u : view_shifts.Load(min(slot_b, SHIFT_MASK) << 2u);

    uint header0 = load_dyn_u1(slot_b, is_cbv_b, shift_b, 0u);
    if ((header0 & 131071u) <= cluster_id)
        return;

    ByteAddressBuffer buf_b = ResourceDescriptorHeap[NonUniformResourceIndex(slot_b)];
    uint cluster_off = 12u + (cluster_id << 4u);
    uint c_w0 = shifted_load(buf_b, shift_b, cluster_off);

    bool emit_immediate = false;
    if (!no_bone)
    {
        uint b_w0 = header0;
        uint2 b_w12 = load_dyn_u2(slot_b, is_cbv_b, shift_b, 4u);
        uint b_w1 = b_w12.x;
        uint b_w2 = b_w12.y;

        int bone_idx;
        if ((b_w0 & 536870912u) != 0u)
        {
            bone_idx = int((b_w0 >> 17u) & 4095u);
        }
        else
        {
            uint b_byte = (((b_w0 << 4u) & 2097136u) | 12u) + (b_w2 << 1u) + (b_w1 << 2u) + (cluster_id << 1u);
            uint b_word = shifted_load(buf_b, shift_b, b_byte & ~3u);
            bone_idx = (((b_byte >> 1u) & 1u) == 1u) ? (int(b_word) >> 16) : (int(b_word << 16u) >> 16);
        }

        if (bone_idx < 0)
        {
            emit_immediate = true;
        }
        else
        {
            uint u_idx = uint(bone_idx);
            ByteAddressBuffer buf_a = ResourceDescriptorHeap[NonUniformResourceIndex(slot_a)];
            if (remap_off != 0u && remap_off != 0xFFFFFFFFu)
            {
                uint r_idx = remap_base + u_idx;
                uint r_word = shifted_load(buf_a, shift_a, remap_off + ((r_idx >> 2u) & 1020u));
                uint r_low16 = r_word & 65535u;
                uint r_bit = 1u << (r_idx & 15u);
                uint r_hi = r_idx & ~4095u;
                u_idx = ((r_low16 & r_bit) != 0u)
                    ? (r_hi | ((r_word >> 16u) + countbits(r_low16 & (r_bit - 1u)) + 1u))
                    : r_hi;
            }

            uint l_off = base_xf_off + u_idx * 48u;
            float4 l0 = asfloat(shifted_load4(buf_a, shift_a, l_off));
            float4 l1 = asfloat(shifted_load4(buf_a, shift_a, l_off + 16u));
            float4 l2 = asfloat(shifted_load4(buf_a, shift_a, l_off + 32u));

            float4 nm0 = mul_affine_col(float3(m0.x, m1.x, m2.x), l0, l1, l2, m0.w);
            float4 nm1 = mul_affine_col(float3(m0.y, m1.y, m2.y), l0, l1, l2, m1.w);
            float4 nm2 = mul_affine_col(float3(m0.z, m1.z, m2.z), l0, l1, l2, m2.w);
            m0 = float4(nm0.x, nm1.x, nm2.x, nm0.w);
            m1 = float4(nm0.y, nm1.y, nm2.y, nm1.w);
            m2 = float4(nm0.z, nm1.z, nm2.z, nm2.w);
        }
    }

    bool passed = emit_immediate || (cull_flags & 7u) == 0u;
    if (!passed)
    {
        passed = cluster_visible(t0_base, cb_32, cb_32_base, buf_b, shift_b, cluster_off, c_w0, cull_flags, m0, m1, m2);
    }

    if (passed)
    {
        uint e_out96 = table_entry(t0_base, 96u);
        uint e_cnt128 = table_entry(t0_base, 128u);
        RWBuffer<float4> uav_out = ResourceDescriptorHeap[min(e_out96, NULL_SLOT)];
        RWByteAddressBuffer uav_cnt = ResourceDescriptorHeap[min(e_cnt128, NULL_SLOT)];
        uint shift_cnt = cbv_shifted_base(e_cnt128);

        uint atomic_off = counter_idx * (ud[1].y & 67108863u);
        uint orig;
        uav_cnt.InterlockedAdd(shifted_addr(shift_cnt, atomic_off), 1u, orig);
        uint packed = (inst_idx << 16u) | cluster_id;
        uav_out[min(out_base + orig, MAX_ELEMENT)] = asfloat(packed).xxxx;
    }
}
