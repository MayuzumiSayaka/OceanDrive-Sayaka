// 6697dff15287e544, compute: Volumetric fog raymarch & multi-light/fog-volume injection.
// [numthreads(32, 1, 1)] (native Wave32), 0 LDS, 0 barriers.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[1].w = group.x base)
// - s0..s4 space0: immediate samplers
// - s5 space0: immediate comparison sampler
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);
SamplerComparisonState s5 : register(s5, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint NULL_SLOT = 999999u;
static const uint HEAP_VIEW_SLOT = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint SHIFT_MASK = 2097151u;
static const uint MAX_BYTE = 2147483584u;
static const uint MAX_ELEMENT = 134217727u;
static const float F_MAX = asfloat(0x7F7FFFFFu);

static const int CODE_LUT[72] = {
    0, 2, 1, 3, 0, 0, 0, 1056964608,
    0, 0, 0, 1056964608, 0, 0, 0, 1056964608,
    1056964608, 1056964608, 0, 1056964608, 0, 1056964608, 0, 1056964608,
    1056964608, 1056964608, 1056964608, 1056964608, 0, 0, 0, -1082064896,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816
};

struct RawView
{
    ByteAddressBuffer buf;
    uint base;

    uint load1(uint off)
    {
        uint at = base + off;
        return buf.Load(min(at < base ? off : at, MAX_BYTE));
    }

    uint2 load2(uint off)
    {
        uint at = base + off;
        return buf.Load2(min(at < base ? off : at, MAX_BYTE));
    }

    uint3 load3(uint off)
    {
        uint at = base + off;
        return buf.Load3(min(at < base ? off : at, MAX_BYTE));
    }

    uint4 load4(uint off)
    {
        uint at = base + off;
        return buf.Load4(min(at < base ? off : at, MAX_BYTE));
    }

    float load1f(uint off) { return asfloat(load1(off)); }
    float2 load2f(uint off) { return asfloat(load2(off)); }
    float3 load3f(uint off) { return asfloat(load3(off)); }
    float4 load4f(uint off) { return asfloat(load4(off)); }
};

uint table_slot(uint base, uint off)
{
    return table_lists.Load(min(base + off, MAX_BYTE));
}

uint2 table_slot2(uint base, uint off)
{
    return table_lists.Load2(min(base + off, MAX_BYTE));
}

uint3 table_slot3(uint base, uint off)
{
    return table_lists.Load3(min(base + off, MAX_BYTE));
}

uint4 table_slot4(uint base, uint off)
{
    return table_lists.Load4(min(base + off, MAX_BYTE));
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

RawView make_cbv(uint e)
{
    RawView r;
    r.buf = cbv_view(e);
    r.base = (e >> 31u) != 0u ? (e << 4u) : 0u;
    return r;
}

RawView make_raw(uint e)
{
    RawView r;
    r.buf = cbv_view(e);
    r.base = (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
    return r;
}

Texture2D<float4> heap_tex2d(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }
Texture3D<float4> heap_tex3d(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }
Texture2DArray<float4> heap_tex2da(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }
Buffer<float4> heap_buf_f4(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }
RWTexture2D<float4> heap_rw2d(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }
RWTexture3D<float4> heap_rw3d(uint s) { return ResourceDescriptorHeap[min(s, NULL_SLOT)]; }

Texture2D<float4> dyn_tex2d(uint s) { return ResourceDescriptorHeap[NonUniformResourceIndex(min(s, VIEW_TITLE_LIMIT))]; }
TextureCube<float4> dyn_texcube(uint s) { return ResourceDescriptorHeap[NonUniformResourceIndex(min(s, VIEW_TITLE_LIMIT))]; }
Texture2DArray<float4> dyn_tex2da(uint s) { return ResourceDescriptorHeap[NonUniformResourceIndex(min(s, VIEW_TITLE_LIMIT))]; }

float fast_acos(float x)
{
    float ax = abs(x);
    float p = mad(mad(mad(mad(mad(-0.004360132f, ax, 0.01946747f), ax, -0.04513027f), ax, 0.08797309f), ax, -0.2145329f), ax, 1.570796f);
    float t = p * sqrt(1.0f - ax);
    return (x < 0.0f) ? (3.141593f - t) : t;
}

struct MarchState
{
    uint max_slice;
    uint min_slice;
    float3 scatter_near;
    float3 scatter_far;
    float4 dir_vec;
};

struct FrameEnv
{
    float2 screen_uv;
    uint2 px;
    uint2 froxel_xy;
    uint2 cluster_xy;
    float3 ray_dir;
    float3 ray_unnorm;
    float4 sub_offsets;
    float scene_depth;
    bool has_scene_depth;
    bool write_froxel;
    int frame_idx;
    float froxel_bias;

    RawView c396;
    RawView c1_60;
    RawView c400;
    RawView c404;
    RawView shad_raw;
    RawView ies_raw;
    RawView lights_raw;

    Texture3D<float4> tex3d_t1_12;
    Texture2D<float4> lut2d_t0_132;
    Texture3D<float4> tex3d_t0_96;
    Texture2D<float4> tex2d_t0_100;
    Texture3D<float4> volmask_t0_232;
    Buffer<float4> volcol_t0_20;
    Texture3D<float4> noise3d_t0_172;
    RWTexture3D<float4> uav3d_t1_36;

    float4 c404_480;
    float4 c404_496;
    float4 c404_512;
    float4 c404_528;
    float4 c404_544;
    float4 c404_720;
    float4 c404_816;
    float4 c404_912;
    float4 c404_1152;
    float4 c404_1968;
    float4 c404_2032;
    float4 c404_2320;
    uint c404_2352_z;
    float4 c404_2624;
    float4 c404_2640;
    float4 c404_2672;

    float4 c1_60_160;
    float4 c1_60_192;
    float4 c1_60_416;
    float4 c1_60_432;
    float4 c1_60_448;
    float4 c1_60_464;

    float4 c396_176;
    float4 c396_192;
    float4 c396_224;

    float3 raw32_220;
    float raw32_576_x;
    float2 raw32_592;
    float2 raw32_600;
    float raw36_1756;

    float view_depth_lim;
    float depth_w205;
    float ext_norm_scale;
    float4 fog_range;
    float tex199_x;
    float tex192_x;
    float pix_far_depth;
    float2 uv_half;
};

struct LightInfo
{
    uint light_idx;
    uint light_off;
    uint shadow_idx;
    bool has_shadow;
    float3 pos;
    uint4 w16;
    uint4 w32;
    float2 w88;
    uint3 w124;
    float4 w432;
    float4 col_flux;

    float3 dir;
    float3 tangent;
    float half_len;
    float radius;
    float half_w;
    float half_h;
    float inv_r_sq;
    float step_gain;
    float mip_scale;
    uint type;
    bool is_disabled;
    bool cond_3918;
    bool cond_3921;
    bool has_clip_planes;
    bool inv_clip_atten;
};

void intersect_spot_cones(
    FrameEnv env,
    LightInfo li,
    out float t0_min, out float t0_max,
    out float t1_min, out float t1_max)
{
    float tan_hi_denom = f16tof32(li.w32.z & 0xFFFFu);
    float tan_hi_num = f16tof32(li.w32.z >> 16u);
    float tan_a = tan_hi_num / tan_hi_denom;
    float clip_near = f16tof32(asuint(li.w88.y) >> 16u);

    uint l68 = env.lights_raw.load1(li.light_off + 68u);
    float cap_d = 1.0f / f16tof32(l68 & 0xFFFFu);
    float max_len = min(li.radius, max(clip_near, cap_d / tan_a));

    float3 axis_v = li.dir * max_len;
    float cone_r = max_len * tan_a;
    float len2 = max_len * max_len;
    float len_rd2 = cone_r * cone_r + len2;

    float3 neg_pos = -li.pos;
    float o_dot_ax_u = dot(neg_pos, axis_v);
    float d_dot_ax_u = dot(env.ray_dir, axis_v);
    float d_dot_ray = dot(neg_pos, env.ray_dir);
    float pos_len2 = dot(li.pos, li.pos);
    float inv_dax2 = 1.0f / (o_dot_ax_u * o_dot_ax_u);
    float factor834 = len2 / len_rd2;

    float aa = factor834 * (len2 * inv_dax2) - (d_dot_ax_u * inv_dax2) * d_dot_ax_u;
    float bb = (d_dot_ray * (len2 * inv_dax2)) * factor834 - (o_dot_ax_u * inv_dax2) * d_dot_ax_u;
    float cc = (pos_len2 * (len2 * inv_dax2)) * factor834 - 1.0f;
    float disc = bb * bb - aa * cc;

    float c_min = F_MAX;
    float c_max = -F_MAX;
    float3 far_vec = -axis_v - li.pos;
    float neg_t_far = dot(far_vec, axis_v);
    float3 far_perp = d_dot_ax_u * far_vec - neg_t_far * env.ray_dir;
    float far_r = cone_r * d_dot_ax_u;
    if (dot(far_perp, far_perp) < far_r * far_r)
    {
        float tf = -neg_t_far / d_dot_ax_u;
        c_min = tf;
        c_max = tf;
    }

    float sq = sqrt(max(0.0f, disc));
    float inv_aa = 1.0f / aa;
    float r0 = (-bb - sq) * inv_aa;
    float r1 = (-bb + sq) * inv_aa;
    float z0 = r0 * d_dot_ax_u + o_dot_ax_u;
    float z1 = r1 * d_dot_ax_u + o_dot_ax_u;
    if (z0 >= -0.1f && z0 <= len2)
    {
        c_min = min(c_min, r0);
        c_max = max(c_max, r0);
    }
    if (z1 >= -0.1f && z1 <= len2)
    {
        c_min = min(c_min, r1);
        c_max = max(c_max, r1);
    }

    float sph_disc = d_dot_ray * d_dot_ray - pos_len2 + li.radius * li.radius;
    float sph_min = F_MAX;
    float sph_max = -F_MAX;
    if (sph_disc > 0.0f)
    {
        float sq_s = sqrt(sph_disc);
        sph_min = -d_dot_ray - sq_s;
        sph_max = sq_s - d_dot_ray;
    }

    float c_extra0_min = F_MAX, c_extra0_max = -F_MAX;
    float c_extra1_min = F_MAX, c_extra1_max = -F_MAX;

    float min_proj = f16tof32(li.w124.x & 0xFFFFu) * tan_a;
    if (cap_d < min_proj)
    {
        float apex_t = max(max_len, 1.0f / f16tof32(asuint(li.w88.y) & 0xFFFFu) + clip_near);
        float shift_len = apex_t - max_len;
        float3 apex_p = -apex_t * li.dir - li.pos;
        float3 seg = li.dir * shift_len;
        float o_dot_seg = dot(apex_p, seg);
        float d_dot_seg = dot(env.ray_dir, seg);
        float seg2 = dot(seg, seg);
        float inv_d_seg = 1.0f / d_dot_seg;

        float3 far_apex = -max_len * li.dir - li.pos;
        float far_dot_seg = dot(far_apex, seg);
        float3 perp_far = d_dot_seg * far_apex - far_dot_seg * env.ray_dir;
        float r_far = cone_r * d_dot_seg;
        if (dot(perp_far, perp_far) < r_far * r_far)
        {
            float t_f = -far_dot_seg * inv_d_seg;
            c_extra0_min = t_f;
            c_extra0_max = t_f;
        }
        float3 perp_near = d_dot_seg * apex_p - o_dot_seg * env.ray_dir;
        float r_near = cap_d * d_dot_seg;
        if (dot(perp_near, perp_near) < r_near * r_near)
        {
            float t_n = -o_dot_seg * inv_d_seg;
            c_extra0_min = min(c_extra0_min, t_n);
            c_extra0_max = max(c_extra0_max, t_n);
        }

        float diff_r = cone_r - cap_d;
        float diff_r2 = diff_r * diff_r + seg2;
        float far_dot_ray = dot(far_vec, env.ray_dir);
        float far_len2 = dot(far_vec, far_vec);
        float t_b1 = 2.0f * diff_r * o_dot_seg - seg2 * cone_r;
        float qa_1 = seg2 * seg2 - d_dot_seg * d_dot_seg * diff_r2;
        float qb_1 = (diff_r * cone_r * seg2) * d_dot_seg + seg2 * seg2 * far_dot_ray - o_dot_seg * d_dot_seg * diff_r2;
        float qc_1 = (far_len2 * seg2 + t_b1 * cone_r) * seg2 - o_dot_seg * o_dot_seg * diff_r2;
        float disc1 = qb_1 * qb_1 - qa_1 * qc_1;
        if (disc1 > 0.0f)
        {
            float sq1 = sqrt(disc1);
            float inv_qa1 = 1.0f / qa_1;
            float s0 = (-qb_1 - sq1) * inv_qa1;
            float s1 = (sq1 - qb_1) * inv_qa1;
            float zs0 = s0 * d_dot_seg + o_dot_seg;
            float zs1 = s1 * d_dot_seg + o_dot_seg;
            if (zs0 > 0.0f && zs0 < seg2)
            {
                c_extra0_min = min(c_extra0_min, s0);
                c_extra0_max = max(c_extra0_max, s0);
            }
            if (zs1 > 0.0f && zs1 < seg2)
            {
                c_extra0_min = min(c_extra0_min, s1);
                c_extra0_max = max(c_extra0_max, s1);
            }
        }

        float outer_len = f16tof32(li.w124.x & 0xFFFFu) - apex_t;
        float3 seg2_v = li.dir * outer_len;
        float seg2_len2 = dot(seg2_v, seg2_v);
        float o_dot_s2 = dot(apex_p, seg2_v);
        float d_dot_s2 = dot(env.ray_dir, seg2_v);
        float ap_len2 = dot(apex_p, apex_p);
        float ap_dot_r = dot(apex_p, env.ray_dir);
        float qa_2 = seg2_len2 - d_dot_s2 * d_dot_s2;
        float qb_2 = ap_dot_r * seg2_len2 - o_dot_s2 * d_dot_s2;
        float qc_2 = ap_len2 * seg2_len2 - (o_dot_s2 * o_dot_s2 + cap_d * cap_d * seg2_len2);
        float disc2 = qb_2 * qb_2 - qa_2 * qc_2;
        if (disc2 > 0.0f)
        {
            float sq2 = sqrt(disc2);
            float inv_qa2 = 1.0f / qa_2;
            float u0 = (-qb_2 - sq2) * inv_qa2;
            float u1 = (sq2 - qb_2) * inv_qa2;
            float zu0 = u0 * d_dot_s2 + o_dot_s2;
            float zu1 = u1 * d_dot_s2 + o_dot_s2;
            if (zu0 > 0.0f && zu0 < seg2_len2)
            {
                c_extra1_min = min(c_extra1_min, u0);
                c_extra1_max = max(c_extra1_max, u0);
            }
            if (zu1 > 0.0f && zu1 < seg2_len2)
            {
                c_extra1_min = min(c_extra1_min, u1);
                c_extra1_max = max(c_extra1_max, u1);
            }
            float t_cap0 = ((zu0 >= 0.0f ? seg2_len2 : 0.0f) - o_dot_s2) / d_dot_s2;
            if (abs(t_cap0 * qa_2 + qb_2) < sq2)
            {
                c_extra1_min = min(c_extra1_min, t_cap0);
                c_extra1_max = max(c_extra1_max, t_cap0);
            }
            float t_cap1 = ((zu1 >= 0.0f ? seg2_len2 : 0.0f) - o_dot_s2) / d_dot_s2;
            if (abs(t_cap1 * qa_2 + qb_2) < sq2)
            {
                c_extra1_min = min(c_extra1_min, t_cap1);
                c_extra1_max = max(c_extra1_max, t_cap1);
            }
        }
    }

    if (abs(max(c_min, c_extra0_min) - min(c_max, c_extra0_max)) < 0.001f)
    {
        t0_min = min(c_min, c_extra0_min);
        t0_max = max(c_max, c_extra0_max);
        c_extra0_min = F_MAX;
        c_extra0_max = -F_MAX;
    }
    else
    {
        t0_min = c_min;
        t0_max = c_max;
    }

    if (abs(max(t0_min, c_extra1_min) - min(t0_max, c_extra1_max)) < 0.001f)
    {
        t0_min = min(t0_min, c_extra1_min);
        t0_max = max(t0_max, c_extra1_max);
        t1_min = c_extra0_min;
        t1_max = c_extra0_max;
    }
    else
    {
        t1_min = min(c_extra0_min, c_extra1_min);
        t1_max = max(c_extra0_max, c_extra1_max);
    }

    t0_min = max(t0_min, sph_min);
    t0_max = min(t0_max, sph_max);
    t1_min = max(t1_min, sph_min);
    t1_max = min(t1_max, sph_max);
}

void intersect_light_ray(
    FrameEnv env,
    LightInfo li,
    out float t0_min, out float t0_max,
    out float t1_min, out float t1_max)
{
    t0_min = F_MAX;
    t0_max = -F_MAX;
    t1_min = F_MAX;
    t1_max = -F_MAX;

    if (li.type == 1u)
    {
        intersect_spot_cones(env, li, t0_min, t0_max, t1_min, t1_max);
    }
    else if (li.type == 0u)
    {
        float b = dot(li.pos, env.ray_dir);
        float disc = b * b - dot(li.pos, li.pos) + li.radius * li.radius;
        if (disc >= 0.0f)
        {
            float sq = sqrt(disc);
            t0_min = b - sq;
            t0_max = b + sq;
        }
    }
    else if (li.type == 2u)
    {
        float3 p0 = li.dir * (0.5f * li.half_len) - li.pos;
        float3 p1 = -li.pos - 0.5f * li.half_len * li.dir;
        float3 ax = li.dir * li.half_len;
        float hl2 = li.half_len * li.half_len;
        float cap_r = f16tof32(li.w124.x & 0xFFFFu);
        float cap_r2 = cap_r * cap_r;

        float k_ad = dot(ax, p0);
        float k_dd = dot(ax, env.ray_dir);
        float p0_dot_d = dot(p0, env.ray_dir);
        float qa_c = hl2 - k_dd * k_dd;
        float qb_c = hl2 * p0_dot_d - k_ad * k_dd;
        float qc_c = dot(p0, p0) * hl2 - (k_ad * k_ad + cap_r2 * hl2);
        float disc_c = qb_c * qb_c - qa_c * qc_c;
        if (disc_c >= 0.0f)
        {
            float sq_c = sqrt(disc_c);
            float inv_qac = 1.0f / qa_c;
            float s0 = (-qb_c - sq_c) * inv_qac;
            float s1 = (sq_c - qb_c) * inv_qac;
            float z0 = s0 * k_dd + k_ad;
            float z1 = s1 * k_dd + k_ad;

            float3 e0 = (z0 <= 0.0f) ? p0 : p1;
            float3 e1 = (z1 <= 0.0f) ? p0 : p1;
            float b_e0 = dot(e0, env.ray_dir);
            float b_e1 = dot(e1, env.ray_dir);
            float disc_e0 = b_e0 * b_e0 - (dot(e0, e0) - cap_r2);
            float disc_e1 = b_e1 * b_e1 - (dot(e1, e1) - cap_r2);

            bool ok0 = (z0 > 0.0f && z0 < hl2);
            bool ok1 = (z1 > 0.0f && z1 < hl2);
            if ((disc_e0 > 0.0f) || (disc_e1 > 0.0f) || ok0 || ok1)
            {
                float sq_e0 = sqrt(max(0.0f, disc_e0));
                float sq_e1 = sqrt(max(0.0f, disc_e1));
                float te0 = -b_e0 - sq_e0;
                float te1 = sq_e1 - b_e1;
                t0_min = min(min(ok0 ? s0 : F_MAX, ok1 ? s1 : F_MAX), min(disc_e0 > 0.0f ? te0 : F_MAX, disc_e1 > 0.0f ? te1 : F_MAX));
                t0_max = max(max(ok0 ? s0 : -F_MAX, ok1 ? s1 : -F_MAX), max(disc_e0 > 0.0f ? te0 : -F_MAX, disc_e1 > 0.0f ? te1 : -F_MAX));
            }
        }
    }
    else if (li.type == 3u)
    {
        float b = dot(li.pos, env.ray_dir);
        float disc = b * b - dot(li.pos, li.pos) + li.radius * li.radius;
        if (disc >= 0.0f)
        {
            float sq = sqrt(disc);
            float s_min = b - sq;
            float s_max = b + sq;
            float d0 = dot(li.dir, env.ray_dir * s_min - li.pos);
            float d1 = dot(li.dir, env.ray_dir * s_max - li.pos);
            if (d0 > 0.0f || d1 > 0.0f)
            {
                float d_ax = dot(li.dir, env.ray_dir);
                float t_plane = dot(li.dir, li.pos) / d_ax;
                float lo = (d0 < 0.0f) ? max(s_min, t_plane) : s_min;
                float hi = (d1 < 0.0f) ? min(s_max, t_plane) : s_max;

                uint p_word = env.lights_raw.load1(li.light_off + 68u);
                float phi_x = f16tof32(p_word & 0xFFFFu);
                float phi_y = f16tof32(p_word >> 16u);
                if (phi_x >= 3.141593f && phi_y >= 3.141593f)
                {
                    t0_min = lo;
                    t0_max = hi;
                }
                else
                {
                    float3 n_tan = li.tangent;
                    float3 bitan = cross(li.dir, n_tan);
                    float3 c_bL = cross(li.dir, bitan);
                    float b_negL = -dot(bitan, li.dir);
                    float neg_dot_nL = -dot(n_tan, li.dir);

                    float sx, cx, sy, cy;
                    sincos(phi_x, sx, cx);
                    sincos(phi_y, sy, cy);

                    float3 n0 = sx * c_bL - li.dir * cx + (b_negL * (1.0f - cx)) * bitan;
                    float3 n1 = (-sx) * c_bL - li.dir * cx + (b_negL * (1.0f - cx)) * bitan;
                    float3 n2 = sy * bitan - li.dir * cy + (neg_dot_nL * (1.0f - cy)) * n_tan;
                    float3 n3 = (-sy) * bitan - li.dir * cy + (neg_dot_nL * (1.0f - cy)) * n_tan;

                    float3 pe0 = li.pos + n_tan * li.half_w;
                    float3 pe1 = li.pos - n_tan * li.half_w;
                    float3 pe2 = li.pos - bitan * li.half_h;
                    float3 pe3 = li.pos + bitan * li.half_h;

                    float dn0 = dot(env.ray_dir, n0);
                    float dn1 = dot(env.ray_dir, n1);
                    float dn2 = dot(env.ray_dir, n2);
                    float dn3 = dot(env.ray_dir, n3);

                    float pmin = lo, pmax = hi;
                    if (dn0 != 0.0f) { float t = dot(pe0, n0) / dn0; pmin = max(pmin, dn0 >= 0.0f ? t : -10000.0f); pmax = min(pmax, dn0 >= 0.0f ? 10000.0f : t); } else { pmin = F_MAX; pmax = -F_MAX; }
                    if (dn1 != 0.0f) { float t = dot(pe1, n1) / dn1; pmin = max(pmin, dn1 >= 0.0f ? t : -10000.0f); pmax = min(pmax, dn1 >= 0.0f ? 10000.0f : t); } else { pmin = F_MAX; pmax = -F_MAX; }
                    if (dn2 != 0.0f) { float t = dot(pe2, n2) / dn2; pmin = max(pmin, dn2 >= 0.0f ? t : -10000.0f); pmax = min(pmax, dn2 >= 0.0f ? 10000.0f : t); } else { pmin = F_MAX; pmax = -F_MAX; }
                    if (dn3 != 0.0f) { float t = dot(pe3, n3) / dn3; pmin = max(pmin, dn3 >= 0.0f ? t : -10000.0f); pmax = min(pmax, dn3 >= 0.0f ? 10000.0f : t); } else { pmin = F_MAX; pmax = -F_MAX; }

                    t0_min = pmin;
                    t0_max = pmax;
                }
            }
        }
    }

    if (li.has_clip_planes)
    {
        uint cp_word = env.lights_raw.load1(li.light_off + 60u);
        uint n_planes = cp_word >> 24u;
        for (uint i = 0u; i < n_planes; ++i)
        {
            float4 pl = env.lights_raw.load4f(li.light_off + 144u + (i << 5u));
            float3 rel_p = li.pos - pl.w * pl.xyz;
            float dn = dot(pl.xyz, env.ray_dir);
            float lo_p = F_MAX;
            float hi_p = -F_MAX;
            if (dn != 0.0f)
            {
                float t_p = dot(rel_p, pl.xyz) / dn;
                lo_p = (dn >= 0.0f) ? t_p : -10000.0f;
                hi_p = (dn >= 0.0f) ? 10000.0f : t_p;
            }
            t0_min = max(t0_min, lo_p);
            t0_max = min(t0_max, hi_p);
            t1_min = max(t1_min, lo_p);
            t1_max = min(t1_max, hi_p);
        }
    }
}

float estimate_step_count(
    FrameEnv env,
    LightInfo li,
    float t_start,
    float t_end,
    float4 pre_tex3d,
    float t_end_view,
    float max_accum_scat2)
{
    uint flag_byte = env.c404_2352_z & 255u;
    if (flag_byte != 0u)
        return float(flag_byte);

    float dt = t_end - t_start;
    float lum_base = dot(float3(0.2125f, 0.7154f, 0.0721f), li.col_flux.xyz) * (li.col_flux.w * env.depth_w205) * li.step_gain;
    float t_start_view = t_start * env.view_depth_lim;
    float dt_clamped = saturate(0.2f * t_start_view);
    float max_steps = max(4.0f, min(100.0f * (dt * env.view_depth_lim), mad(dt_clamped, -20.0f, 32.0f)));
    float step_mul = 0.03174603f * max_steps * float((env.lights_raw.load1(li.light_off + 72u) >> 10u) & 63u);

    float lum_int = 0.0f;
    float3 p0 = t_start * env.ray_dir;
    float3 p1 = t_end * env.ray_dir;
    float inv_r2 = f16tof32(li.w124.x >> 16u);
    float inv_r2_f = li.inv_r_sq;

    if (li.type == 1u)
    {
        float acc_r = 0.0f;
        float acc_w = 0.0f;
        for (int i = 0; i < 10; ++i)
        {
            float3 dp = (t_start + (float(i) * (1.0f / 9.0f)) * dt) * env.ray_dir - li.pos;
            float r2 = dot(dp, dp);
            float sr = r2 * inv_r2;
            float att = saturate(1.0f - sr * sr);
            acc_w += (att * att) * saturate(10000.0f * r2);
            acc_r += inv_r2_f / (r2 + inv_r2_f);
        }
        float d0 = length(p0 - li.pos);
        float d1 = length(p1 - li.pos);
        float3 d_blend = lerp(p0 - li.pos, p1 - li.pos, d1 / (d0 + d1));
        float cone_cos = saturate(dot(normalize(d_blend), li.dir));
        float f_cone_scale = f16tof32(li.w16.w & 0xFFFFu);
        float f_cone_bias = f16tof32(li.w16.w >> 16u);
        float c_s = saturate(cone_cos * f_cone_scale + f_cone_bias);
        float c_smooth = c_s * (c_s * c_s * (3.0f - 2.0f * c_s) + c_s * (1.0f - c_s));
        float c4 = c_smooth * c_smooth;
        c4 = c4 * c4;
        lum_int = (0.01f * li.w88.x * lum_base) * acc_r * acc_w * max(0.001f, c4);
    }
    else if (li.type == 2u)
    {
        float3 ax = li.dir * li.half_len;
        float3 p_cap = li.pos - 0.5f * ax;
        float inv_ax2 = 1.0f / dot(ax, ax);
        float acc_r = 0.0f, acc_w = 0.0f;
        for (int i = 0; i < 10; ++i)
        {
            float3 ray_p = (t_start + (float(i) * (1.0f / 9.0f)) * dt) * env.ray_dir - p_cap;
            float seg_u = saturate(dot(ray_p, ax) * inv_ax2);
            float3 cp = p_cap + seg_u * ax - li.pos;
            float r2 = dot(cp, cp);
            float sr = r2 * inv_r2;
            float att = saturate(1.0f - sr * sr);
            acc_w += (att * att) * saturate(10000.0f * r2);
            acc_r += inv_r2_f / r2;
        }
        lum_int = (0.01f * li.w88.x * lum_base) * acc_r * acc_w;
    }
    else if (li.type == 0u)
    {
        float acc_r = 0.0f, acc_w = 0.0f;
        for (int i = 0; i < 10; ++i)
        {
            float3 dp = (t_start + (float(i) * (1.0f / 9.0f)) * dt) * env.ray_dir - li.pos;
            float r2 = dot(dp, dp);
            float sr = r2 * inv_r2;
            float att = saturate(1.0f - sr * sr);
            acc_w += (att * att) * saturate(10000.0f * r2);
            acc_r += inv_r2_f / r2;
        }
        lum_int = (0.01f * li.w88.x * lum_base) * acc_r * acc_w;
    }
    else
    {
        float3 seg = p1 - p0;
        float u = saturate(dot(li.pos - p0, seg) / dot(seg, seg));
        float3 closest = p0 + u * seg - li.pos;
        float r2 = dot(closest, closest);
        float sr = r2 * inv_r2;
        float att = saturate(1.0f - sr * sr);
        lum_int = (att * att) * (lum_base / r2) * saturate(10000.0f * r2);
    }

    float max_cos = max(abs(dot(normalize(li.pos - p0), env.ray_dir)),
                        abs(dot(normalize(li.pos - p1), env.ray_dir)));
    float aniso_term = mad(max_cos, -1.6f, 1.64f);
    float phase_est = 0.02864788f / exp2(1.5f * log2(aniso_term));
    float ext_scale = (1.0f - exp2(-1.442695f * env.tex192_x * max(0.0f, t_end_view - t_start_view)))
                    / max(1e-6f, env.tex192_x);
    float scat_est = lum_int * f16tof32(li.w124.z >> 16u) * phase_est * ext_scale;
    float max_chan = max(pre_tex3d.x, max(pre_tex3d.y, pre_tex3d.z));
    float denom = max_accum_scat2 + max(0.0001f, env.ext_norm_scale);
    float ratio = saturate((scat_est * max_chan) / denom);
    float smooth_r = ratio * ratio * (3.0f - 2.0f * ratio);
    return max(2.0f, round(step_mul * sqrt(sqrt(smooth_r))));
}

void eval_light_interval(
    FrameEnv env,
    LightInfo li,
    float t_start_in,
    float t_end_in,
    inout MarchState state)
{
    float t_start = max(0.0f, t_start_in);
    if (t_end_in <= t_start)
        return;

    float dt = t_end_in - t_start;
    float inv_max_d = 1.0f / env.raw32_576_x;
    float d_start_view = env.view_depth_lim * t_start;
    float d_end_view = min(env.view_depth_lim * t_end_in, env.pix_far_depth);
    float fz = env.raw32_592.x * log2(saturate(d_start_view * inv_max_d) * env.raw32_592.y + 1.0f);
    float4 pre_tex3d = env.tex3d_t1_12.SampleLevel(s0, float3(env.screen_uv, fz), 0.0f);

    float max_s2 = max(state.scatter_far.x, max(state.scatter_far.y, state.scatter_far.z));
    float steps = estimate_step_count(env, li, t_start, t_end_in, pre_tex3d, d_end_view, max_s2);
    if (steps <= 0.0f || d_start_view >= d_end_view)
        return;

    float t_cur = d_start_view;
    float3 trans = pre_tex3d.xyz;

    float3 acc_near = float3(0.0f, 0.0f, 0.0f);
    float3 acc_far = float3(0.0f, 0.0f, 0.0f);
    float3 acc_pos = float3(0.0f, 0.0f, 0.0f);
    float3 acc_prev_pos = float3(0.0f, 0.0f, 0.0f);
    float acc_w_sum = 0.0f;
    float acc_w_cnt = 0.0f;
    uint hit_scene = 0u;

    float c_norm = 0.0f;
    if (li.type == 1u)
    {
        float d_p0 = length(t_start_in * env.ray_dir - li.pos);
        float d_p1 = length(t_end_in * env.ray_dir - li.pos);
        float c = saturate(2.0f * (d_p0 / (d_p0 + d_p1)));
        c_norm = mad(c, -0.8f, 0.8f);
    }

    float abs_c = abs(c_norm);
    float c_sq = sqrt(abs_c);
    float c_rev = 1.0f - c_sq;
    float k_warp = (c_norm > 0.0f) ? (1.0f / c_rev) : c_rev;

    uint4 L48 = env.lights_raw.load4(li.light_off + 48u);
    uint4 L64 = env.lights_raw.load4(li.light_off + 64u);
    uint4 L80 = env.lights_raw.load4(li.light_off + 80u);
    uint4 L112 = env.lights_raw.load4(li.light_off + 112u);
    uint L96_x = env.lights_raw.load1(li.light_off + 96u);
    float L100_f = env.lights_raw.load1f(li.light_off + 100u);
    float shadow_op_sq = float(L96_x >> 24u) * (1.0f / 255.0f);
    shadow_op_sq *= shadow_op_sq;

    uint cookie1_slot = L48.x & 0x00FFFFFFu;
    uint cookie2_slot = L64.w & 0x00FFFFFFu;
    bool has_c1 = (cookie1_slot != 0u);
    bool has_c2 = (cookie2_slot != 0u);

    float3 col_w = li.col_flux.xyz * li.col_flux.w;
    float3 b_march = cross(li.dir, li.tangent);

    float l400_x = env.lights_raw.load1f(li.light_off + 400u);
    float4 l404 = env.lights_raw.load4f(li.light_off + 404u);
    float3 l420 = env.lights_raw.load3f(li.light_off + 420u);

    for (uint s = 0u; s < 4096u; ++s)
    {
        float sf = float(s);
        float sf1 = sf + 1.0f;
        float u0 = saturate(sf / steps);
        float u1 = saturate(sf1 / steps);
        float frac1 = (u1 < 1.0f) ? saturate(u1 / (k_warp * (1.0f - u1) + u1)) : 1.0f;
        float frac0 = (u0 < 1.0f) ? saturate(u0 / (k_warp * (1.0f - u0) + u0)) : 1.0f;

        float step_len = min((frac1 - frac0) * (dt * env.view_depth_lim), d_end_view - t_cur);
        float t_sample = t_cur + step_len * env.froxel_bias;
        float3 p_step = t_sample * env.ray_unnorm;
        float3 p_next = (t_cur + step_len) * env.ray_unnorm;

        float u_h = saturate(env.c396_176.x * t_cur);
        float h_diff = env.c396_192.z - u_h;
        float h_w = env.c396_192.w * h_diff;
        float h_val = (env.c396_192.z > u_h)
            ? ((env.c396_192.z * u_h) / (h_w + u_h))
            : (1.0f + ((u_h - 1.0f) * (1.0f - env.c396_192.z)) / ((1.000001f - u_h) - h_w));
        h_val = saturate(h_val);

        float3 world_off = p_step - env.c1_60_192.xyz - float3(env.raw32_600.x, env.raw32_600.y, -env.c404_2320.z);
        float dist_o = length(world_off);
        float lut_u = exp2(0.5f * log2(saturate(0.00025f * (dist_o - env.c404_2320.z))));
        float3 lut_lo = env.lut2d_t0_132.SampleLevel(s1, float2(lut_u, 0.375f), 0.0f).xyz;
        float3 lut_hi = env.lut2d_t0_132.SampleLevel(s1, float2(lut_u, 0.625f), 0.0f).xyz;

        float ramp = mad(env.c396_192.y - 1.0f, h_val, 1.0f);
        float fog_lerp = lerp(env.c396_224.x, env.c396_224.y, saturate(mad(dist_o, env.c396_176.y, env.c396_176.z)));
        float base_scale = fog_lerp * ramp;

        float3 base_s = lut_lo * base_scale; // %4280..%4290 -> %5271..%5273
        float3 sigma_t = lut_hi * base_scale; // %4295..%4320 -> %5268..%5270
        float max_base_s = max(base_s.x, max(base_s.y, base_s.z));
        float3 extra_s = float3(0.0f, 0.0f, 0.0f); // %4475..%4477 + vol_ext -> %5275..%5277
        float max_extra_s = 0.0f;

        if (env.raw36_1756 > p_step.z)
        {
            float dens_mask = env.c404_1968.w * saturate(mad(p_step.z, env.c404_2624.x, env.c404_2624.y));
            float2 warp = float2(0.0f, 0.0f);
            if (dens_mask > 0.0f)
            {
                float3 n3_uv = p_step * env.c404_2640.z + env.c404_2032.xyz;
                float2 n3_v = env.tex3d_t0_96.SampleLevel(s2, n3_uv, 0.0f).xy;
                warp = (n3_v - 0.5f) * dens_mask;
            }
            float2 uv2d = float2(
                mad(env.c404_528.x, p_step.x + warp.x, env.c404_544.x),
                mad(-env.c404_528.y, p_step.y + warp.y, 1.0f - env.c404_544.y));
            float3 tex2 = env.tex2d_t0_100.SampleLevel(s2, uv2d, 0.0f).xyz;
            float f2d = saturate((-p_step.z - warp.x + tex2.x) / (1e-7f + env.c404_2672.w)) * tex2.z;
            if (f2d > 0.0f)
            {
                extra_s = env.c404_816.xyz * f2d;
                sigma_t += env.c404_912.xyz * f2d;
                max_extra_s = max(extra_s.x, max(extra_s.y, extra_s.z));
            }
        }

        float total_max_ext = max_extra_s + max_base_s;
        float aniso_s = mad(env.c404_1152.y, max_extra_s, env.c404_1152.x * max_base_s);
        float2 dir_aniso = (max_extra_s > 0.0f) ? (env.c404_720.xy * max_extra_s) : float2(0.0f, 0.0f);
        float noise_g = env.c404_512.w * max_extra_s;
        float dummy_vol_g = 0.0f;

        float vol_t = saturate((p_step.z - env.fog_range.x) * env.fog_range.w);
        if (vol_t < asfloat(0x3F800001u))
        {
            uint bucket_base = uint(32.0f * vol_t) * 6u;
            uint summary_word = asuint(env.volmask_t0_232.Load(int4(env.cluster_xy, int(bucket_base + 5u), 0)).x);
            uint wave_summary = WaveActiveBitOr(summary_word);
            if (wave_summary != 0u)
            {
                uint lo = firstbitlow(wave_summary);
                uint hi = firstbithigh(wave_summary);
                for (uint w = lo; w <= hi; ++w)
                {
                    uint slice_word = asuint(env.volmask_t0_232.Load(int4(env.cluster_xy, int(bucket_base + w), 0)).x);
                    uint wave_word = WaveActiveBitOr(slice_word);
                    while (wave_word != 0u)
                    {
                        uint bit = firstbitlow(wave_word);
                        wave_word ^= (1u << bit);

                        uint vol_idx = (w << 5u) + bit;
                        uint vcol_idx = vol_idx << 1u;
                        float3 v_ext = env.volcol_t0_20.Load(min(vcol_idx, MAX_ELEMENT)).xyz;
                        float3 v_scat = env.volcol_t0_20.Load(min(vcol_idx | 1u, MAX_ELEMENT)).xyz;

                        uint v_base = vol_idx * 9u * 16u;
                        float4 v2 = env.c400.load4f(v_base + 32u);
                        uint4 v3 = env.c400.load4(v_base + 48u);
                        uint4 v4 = env.c400.load4(v_base + 64u);
                        uint4 v5 = env.c400.load4(v_base + 80u);
                        uint v6_w = env.c400.load1(v_base + 108u);
                        float4 m0 = env.c400.load4f(v_base + 112u);
                        float4 m1 = env.c400.load4f(v_base + 128u);
                        float4 m2 = env.c400.load4f(v_base + 144u);
                        float4 m3 = env.c400.load4f(v_base + 160u);

                        float3 dv = p_step - v2.xyz;
                        float3 q;
                        q.x = m0.z * dv.x + m1.z * dv.y + m2.z * dv.z;
                        q.y = m0.y * dv.x + m1.y * dv.y + m2.y * dv.z;
                        q.z = m0.x * dv.x + m1.x * dv.y + m2.x * dv.z;

                        float kv = (m3.z != 0.0f) ? m3.z : 0.0001f;
                        float rv = mad(m3.y, q.x, 1.0f) - m3.z * q.y;
                        float uv = (sqrt(4.0f * q.y * kv + rv * rv) - rv) / (2.0f * kv);
                        float sx = q.x / (uv * m3.z + 1.0f);
                        float sz = q.z / (uv * m3.w + m3.x * sx + 1.0f);

                        float3 abs_c;
                        if ((v3.w & 4u) != 0u)
                            abs_c = abs(float3(sx, uv, sz));
                        else
                        {
                            float dist = sqrt(uv * uv + sx * sx + sz * sz);
                            abs_c = float3(dist, dist, dist);
                        }

                        uint v2w = asuint(v2.w);
                        float alpha = pow(saturate(m0.w - m0.w * abs_c.x), f16tof32(v2w >> 16u)) * (1.0f / 255.0f)
                                    * pow(saturate(m1.w - m1.w * abs_c.y), f16tof32(v2w & 0xFFFFu))
                                    * pow(saturate(m2.w - m2.w * abs_c.z), f16tof32(v3.w >> 16u))
                                    * float(v6_w & 255u);

                        float n_lo = f16tof32(v3.z & 0xFFFFu);
                        float n_hi = f16tof32(v3.z >> 16u);
                        if (n_lo != 0.0f && n_hi < 10000.0f)
                        {
                            float3 nuv;
                            nuv.x = f16tof32(v4.x >> 16u) * sz + f16tof32(v4.x & 0xFFFFu);
                            nuv.y = f16tof32(v4.w >> 16u) * uv + f16tof32(v4.y >> 16u);
                            nuv.z = f16tof32(v4.w & 0xFFFFu) * sx + f16tof32(v4.y & 0xFFFFu);
                            float n3 = env.noise3d_t0_172.SampleLevel(s4, nuv, 0.0f).x;
                            float denom = saturate(n3 * n_hi + n_lo);
                            if (denom > 0.0f)
                                alpha = saturate(((alpha - 1.0f) + denom) / denom);
                            else
                                alpha = (alpha > 1.0f) ? 1.0f : 0.0f;
                        }

                        float3 add_s = alpha * v_ext;
                        float3 add_t = alpha * v_scat;
                        float m_ext = max(add_s.x, max(add_s.y, add_s.z));
                        float add_a_s = m_ext * f16tof32(v3.z >> 16u);
                        float add_d0 = m_ext * f16tof32(v5.w >> 16u);
                        float add_d1 = m_ext * f16tof32(v5.w & 0xFFFFu);
                        float add_ng = m_ext * f16tof32(v4.z & 0xFFFFu);

                        float w1 = (1.0f / 31.0f) * float((v3.w >> 3u) & 31u);
                        float w2 = (1.0f / 31.0f) * float((v3.w >> 8u) & 31u);

                        if ((v3.w & 3u) != 0u)
                        {
                            base_s *= (1.0f - alpha);
                            extra_s += (add_s - extra_s) * alpha;
                            sigma_t += (add_t - sigma_t) * alpha;
                            aniso_s += (add_a_s - aniso_s) * alpha;
                            dir_aniso.x += (add_d0 - dir_aniso.x) * alpha;
                            dir_aniso.y += (add_d1 - dir_aniso.y) * alpha;
                            noise_g += (add_ng - noise_g) * alpha;
                            total_max_ext += (m_ext - total_max_ext) * alpha;
                        }
                        else
                        {
                            extra_s += add_s;
                            sigma_t += add_t;
                            aniso_s += add_a_s;
                            dir_aniso.x += add_d0;
                            dir_aniso.y += add_d1;
                            noise_g += add_ng;
                            total_max_ext += m_ext;
                        }
                        dummy_vol_g += ((w1 - dummy_vol_g) * (1.0f - w2)) * alpha;
                    }
                }
            }
        }

        if (total_max_ext > 0.0f)
        {
            float inv_e = 1.0f / total_max_ext;
            aniso_s *= inv_e;
            noise_g *= inv_e;
            dir_aniso *= inv_e;
        }

        float n_gate = saturate(mad(t_cur, env.c404_496.x, env.c404_496.y));
        if (n_gate < 1.0f && (dir_aniso.x != 0.0f || dir_aniso.y != 0.0f))
        {
            float3 wind_v = float3(env.c404_480.z * (p_step.x - env.c1_60_192.x),
                                   env.c404_480.z * (p_step.y - env.c1_60_192.y),
                                   env.c404_480.w * (p_step.z - env.c1_60_192.z));
            float3 np0 = wind_v * 4.0f - env.c404_512.xyz * noise_g * (env.c404_496.w - 1.0f);
            float3 np1 = wind_v * 4.0f - env.c404_512.xyz * noise_g * env.c404_496.w;
            uint lut_i = min(uint(env.frame_idx * 3), 67u);
            float3 u0_jit = float3(asfloat(CODE_LUT[lut_i + 4u]), asfloat(CODE_LUT[lut_i + 5u]), asfloat(CODE_LUT[lut_i + 6u]));
            float3 u1_jit = float3(asfloat(CODE_LUT[lut_i + 7u]), asfloat(CODE_LUT[lut_i + 8u]), asfloat(CODE_LUT[lut_i + 9u]));
            float nv0 = env.noise3d_t0_172.SampleLevel(s4, u0_jit * noise_g + np0, 0.0f).x;
            float nv1 = env.noise3d_t0_172.SampleLevel(s4, u1_jit * noise_g + np1, 0.0f).x;
            float n_mix = saturate(((nv1 - nv0) * env.c404_496.w + (nv0 - dir_aniso.x)) / dir_aniso.y);
            float blend_n = n_mix * n_mix * (3.0f - 2.0f * n_mix);
            float n_factor = lerp(blend_n, 1.0f, n_gate);
            sigma_t *= n_factor;
            extra_s *= n_factor;
        }

        float3 d_l = li.pos - p_step;
        float d_l_sq = dot(d_l, d_l);
        float inv_d_l = rsqrt(d_l_sq);
        float3 d_l_norm = d_l * inv_d_l;

        float atten = 0.0f;
        if (!li.is_disabled)
        {
            float a = li.cond_3918 ? dummy_vol_g : 1.0f;
            if (li.cond_3921) a *= (1.0f - dummy_vol_g);
            if (li.has_clip_planes)
            {
                uint cp_w = env.lights_raw.load1(li.light_off + 60u);
                uint n_pl = cp_w >> 24u;
                float pl_prod = 1.0f;
                for (uint pi = 0u; pi < n_pl; ++pi)
                {
                    float4 pl = env.lights_raw.load4f(li.light_off + 160u + (pi << 5u));
                    float v = saturate(dot(-d_l, pl.xyz) + pl.w);
                    pl_prod *= (v * v);
                }
                a *= (li.inv_clip_atten ? (1.0f - pl_prod) : pl_prod);
            }
            atten = a * f16tof32((li.w16.x >> 17u) & 32736u);
        }

        if (atten != 0.0f)
        {
            float shadow = 1.0f;
            if (li.has_shadow)
            {
                uint sh_off = li.shadow_idx * 136u;
                uint sh_flags = env.shad_raw.load1(sh_off);
                float4 s_r0 = env.shad_raw.load4f(sh_off + 16u);
                float4 s_r1 = env.shad_raw.load4f(sh_off + 32u);
                float4 s_r2 = env.shad_raw.load4f(sh_off + 48u);
                uint s_slot_w = env.shad_raw.load1(sh_off + 4u) & 0x07FFFFFFu;
                float3 s_bias = env.shad_raw.load3f(sh_off + 92u);
                float3 sp = float3(p_step.x + s_r2.y, p_step.y + s_r2.z, p_step.z + s_r2.w) + env.raw32_220;
                float sh_d = length(sp);
                float cmp_z = mad(s_bias.x, sh_d, -s_bias.z);

                if ((sh_flags & 3u) == 3u)
                {
                    float px_s = s_r0.x * sp.x + s_r0.y * sp.y + s_r0.z * sp.z;
                    float py_s = s_r0.w * sp.x + s_r1.x * sp.y + s_r1.y * sp.z;
                    float pz_s = s_r1.z * sp.x + s_r1.w * sp.y + s_r2.x * sp.z;
                    float inv_pz = 1.0f / pz_s;
                    float2 suv = float2(mad(-0.5f, px_s * inv_pz, 0.5f), mad(0.5f, py_s * inv_pz, 0.5f));
                    shadow = dyn_tex2d(s_slot_w).SampleCmpLevelZero(s5, suv, cmp_z);
                }
                else
                {
                    uint sh_shift = (sh_flags >> 6u) & 1u;
                    float vz = -(s_r0.x * sp.x + s_r0.y * sp.y + s_r0.z * sp.z);
                    float vy = -(s_r0.w * sp.x + s_r1.x * sp.y + s_r1.y * sp.z);
                    float vx = -(s_r1.z * sp.x + s_r1.w * sp.y + s_r2.x * sp.z);
                    float3 vn = normalize(float3(vx, vy, vz));
                    float3 av = abs(vn);
                    float face, ma, sc, tc;
                    if (av.x >= av.z && av.x >= av.y)
                    {
                        face = (vn.x < 0.0f) ? 5.0f : 4.0f;
                        ma = vn.x;
                        sc = (vn.x < 0.0f) ? -vn.z : vn.z;
                        tc = -vn.y;
                    }
                    else if (av.y >= av.z)
                    {
                        face = (vn.y < 0.0f) ? 3.0f : 2.0f;
                        ma = vn.y;
                        sc = vn.z;
                        tc = (vn.y < 0.0f) ? -vn.x : vn.x;
                    }
                    else
                    {
                        face = (vn.z < 0.0f) ? 1.0f : 0.0f;
                        ma = vn.z;
                        sc = (vn.z < 0.0f) ? vn.x : -vn.x;
                        tc = -vn.y;
                    }
                    float inv_ma = 1.0f / abs(2.0f * ma);
                    float2 suv = float2(mad(inv_ma, sc, 0.5f), mad(inv_ma, tc, 0.5f));
                    shadow = dyn_tex2da(s_slot_w).SampleCmpLevelZero(s5, float3(suv, float(uint(face) >> sh_shift)), cmp_z);
                }
                shadow = mad(shadow - 1.0f, shadow_op_sq, 1.0f);
            }
            atten *= shadow;
        }

        float3 eff_dir = d_l_norm;
        float3 light_rgb = float3(0.0f, 0.0f, 0.0f);
        float light_intens = 0.0f;

        if (atten != 0.0f)
        {
            float d_dot_dir = dot(d_l, li.dir);
            float3 cookie_c = float3(1.0f, 1.0f, 1.0f);
            float3 c2_rgb = float3(1.0f, 1.0f, 1.0f);
            float rad_dist2 = d_l_sq;

            if (li.type == 1u)
            {
                float spot_c = -d_dot_dir;
                float u_cone = saturate(mad(spot_c, f16tof32(li.w16.w & 0xFFFFu), f16tof32(li.w16.w >> 16u)));
                float u2 = u_cone * u_cone;
                float c_s_exact = (u2 * u2) * ((3.0f - u2) - u_cone) + (u_cone - u2);
                float sr = d_l_sq * f16tof32(L112.w >> 16u);
                float rad_w = saturate(1.0f - sr * sr);
                rad_w *= rad_w;

                float t_s = saturate(sqrt(dot(d_l, d_l) - d_dot_dir * d_dot_dir) * f16tof32(L80.w & 0xFFFFu));
                float t_s2 = t_s * t_s;
                float ang_sm = 1.0f - (t_s2 * (3.0f - 2.0f * t_s));
                float ang_sc = lerp(f16tof32(L64.y >> 16u), f16tof32(L64.y & 0xFFFFu), ang_sm);
                float3 perp_v = d_l - li.dir * d_dot_dir;
                float af_g = saturate(ang_sc * length(perp_v));
                float af_mask = 1.0f - (af_g * af_g) * (3.0f - 2.0f * af_g);

                float ies_w = (env.ies_raw.load1f((li.w16.x & 511u) << 3u) >= spot_c) ? 1.0f : 0.0f;
                float c_bias = spot_c - float(L64.x >> 24u) * (1.0f / 255.0f);
                float3 d_l_sh = d_l + max(0.0f, spot_c - f16tof32(L80.w >> 16u)) * li.dir;
                float d_l_sh2 = dot(d_l_sh, d_l_sh);
                eff_dir = normalize(d_l_sh);

                float rad_sh_att = li.inv_r_sq / (d_l_sh2 + li.inv_r_sq);
                float cone_rad = saturate(mad(d_l_sq, f16tof32(L48.w & 0xFFFFu), asfloat(L48.z)));
                light_intens = asfloat(L80.z) * atten * ies_w * rad_w * cone_rad * u_cone * c_s_exact * af_mask * rad_sh_att;

                if (has_c1)
                {
                    float2 half_s = float2(0.5f * f16tof32(L112.x & 0xFFFFu), 0.5f * f16tof32(L112.x >> 16u));
                    float z_scale = f16tof32(li.w32.z >> 16u);
                    float xy_scale = f16tof32(li.w32.z & 0xFFFFu);
                    float3 p_a = li.pos - p_step;
                    float3 p_b = li.pos - p_next;
                    float3 loc_a = float3(-dot(li.tangent, p_a), dot(b_march, p_a), dot(li.dir, p_a));
                    float3 loc_b = float3(-dot(li.tangent, p_b), dot(b_march, p_b), dot(li.dir, p_b));
                    float3 c_acc = float3(0.0f, 0.0f, 0.0f);
                    for (uint ti = 0u; ti < 4u; ++ti)
                    {
                        float f_t = (float(ti) + env.froxel_bias) * 0.25f;
                        float3 lp = normalize(lerp(loc_a, loc_b, f_t));
                        float2 cuv = float2(half_s.x * (lp.y * xy_scale) / (lp.z * z_scale) + 0.5f,
                                            half_s.y * (lp.x * xy_scale) / (lp.z * z_scale) + 0.5f);
                        c_acc += dyn_tex2d(cookie1_slot).SampleLevel(s3, cuv, 0.0f).xyz;
                    }
                    c2_rgb = 0.25f * c_acc;
                }
                if (has_c2)
                {
                    float px = -dot(b_march, d_l_sh);
                    float py = -dot(li.tangent, d_l_sh);
                    float lod = li.mip_scale * saturate(c_bias * f16tof32(L80.x & 0xFFFFu));
                    float denom_c = 1.0f + c_bias;
                    float2 uv_c2 = float2(
                        mad(f16tof32(L112.y & 0xFFFFu), px / denom_c, f16tof32(L112.z & 0xFFFFu)),
                        mad(-f16tof32(L112.y >> 16u), py / denom_c, f16tof32(L112.z >> 16u)));
                    cookie_c = dyn_tex2d(cookie2_slot).SampleLevel(s0, uv_c2, lod).xyz;
                }
            }
            else if (li.type == 0u)
            {
                float sr = d_l_sq * f16tof32(L112.w >> 16u);
                float att_r = saturate(1.0f - sr * sr);
                float cone_r = saturate(mad(d_l_sq, f16tof32(L48.w & 0xFFFFu), asfloat(L48.z)));
                light_intens = (att_r * att_r) * asfloat(L80.z) * (atten * li.inv_r_sq) * cone_r / d_l_sq;

                float3 local_dir = float3(dot(b_march, d_l_norm), -dot(li.tangent, d_l_norm), dot(li.dir, d_l_norm));
                if (has_c1)
                    c2_rgb = dyn_texcube(cookie1_slot).SampleLevel(s1, local_dir, 0.0f).xyz;
                if (has_c2)
                    cookie_c = dyn_texcube(cookie2_slot).SampleLevel(s4, local_dir, 40.0f * li.half_h).xyz;
            }
            else if (li.type == 2u)
            {
                float3 ax = li.dir * li.half_len;
                float3 c_base = li.pos - 0.5f * ax;
                float u_seg = saturate(dot(p_step - c_base, ax) / dot(ax, ax));
                float3 cp = c_base + u_seg * ax;
                float3 dp = cp - p_step;
                float dp2 = dot(dp, dp);
                float sr = dp2 * f16tof32(L112.w >> 16u);
                float att_r = saturate(1.0f - sr * sr);
                float cone_r = saturate(mad(dp2, f16tof32(L48.w & 0xFFFFu), asfloat(L48.z)));
                light_intens = (att_r * att_r) * asfloat(L80.z) * atten * cone_r * (li.inv_r_sq / dp2);
                rad_dist2 = dp2;

                eff_dir = normalize(dp);
                float blend_c = float(L48.x >> 24u) * (1.0f / 255.0f);
                float3 d_blend = lerp(dp, li.pos - cp, blend_c);
                float3 local_dir = float3(dot(b_march, d_blend), -dot(li.tangent, d_blend), dot(li.dir, d_blend));
                if (has_c1)
                    c2_rgb = dyn_texcube(cookie1_slot).SampleLevel(s1, local_dir, 0.0f).xyz;
                if (has_c2)
                    cookie_c = dyn_texcube(cookie2_slot).SampleLevel(s4, local_dir, 40.0f * li.half_h).xyz;
            }
            else
            {
                if (d_dot_dir < 0.0f)
                {
                    float sr = d_l_sq * f16tof32(L112.w >> 16u);
                    float att_r = saturate(1.0f - sr * sr);
                    float cone_r = saturate(mad(d_l_sq, f16tof32(L48.w & 0xFFFFu), asfloat(L48.z)));

                    float3 vx_h = li.tangent * li.half_h;
                    float3 vy_h = b_march * li.half_len;
                    float3 v0 = normalize(cross(-d_l - vx_h - vy_h, -d_l + vx_h - vy_h));
                    float3 v1 = normalize(cross(-d_l + vx_h - vy_h, -d_l + vx_h + vy_h));
                    float3 v2 = normalize(cross(-d_l + vx_h + vy_h, -d_l - vx_h + vy_h));
                    float3 v3 = normalize(cross(-d_l - vx_h + vy_h, -d_l - vx_h - vy_h));
                    float solid_angle = max(0.0f, fast_acos(dot(v0, v1)) + fast_acos(dot(v1, v2)) + fast_acos(dot(v2, v3)) + fast_acos(dot(v3, v0)) - 6.283185f);

                    float b_dot = dot(b_march, -d_l);
                    float t_dot = dot(li.tangent, -d_l);
                    float s_b = (b_dot >= 0.0f) ? 1.0f : -1.0f;
                    float s_t = (t_dot >= 0.0f) ? 1.0f : -1.0f;
                    float c_u1 = saturate(mad(-s_b * dot(b_march, normalize(-d_l - s_b * vy_h)),
                                              f16tof32(li.w16.w & 0xFFFFu), f16tof32(li.w16.w >> 16u)));
                    float c_u2 = saturate(mad(-s_t * dot(li.tangent, normalize(-d_l - s_t * vx_h)),
                                              f16tof32(li.w32.z & 0xFFFFu), f16tof32(li.w32.z >> 16u)));
                    float w_area = (att_r * c_u1 * c_u2) * (att_r * c_u1 * c_u2);
                    light_intens = (asfloat(L80.z) * atten * cone_r) * (3.0f - 2.0f * c_u1) * (3.0f - 2.0f * c_u2) * w_area * solid_angle;

                    if (has_c1)
                    {
                        float inv2a = 0.5f / (1.0f - d_dot_dir);
                        float2 uv_a = float2(
                            mad(dot(b_march, -d_l) * f16tof32(L80.x >> 16u) * f16tof32(L112.x & 0xFFFFu), inv2a, 0.5f),
                            mad(-dot(li.tangent, -d_l) * f16tof32(L80.x & 0xFFFFu) * f16tof32(L112.x >> 16u), inv2a, 0.5f));
                        c2_rgb = dyn_tex2d(cookie1_slot).SampleLevel(s1, uv_a, 0.0f).xyz;
                    }
                    if (has_c2)
                    {
                        float denom_a = 1.0f - d_dot_dir;
                        float lod_a = li.mip_scale * saturate((-0.5f * d_dot_dir) * (f16tof32(L80.x >> 16u) + f16tof32(L80.x & 0xFFFFu)));
                        float2 uv_a2 = float2(
                            mad(dot(b_march, -d_l) * f16tof32(L112.y & 0xFFFFu), 1.0f / denom_a, f16tof32(L112.z & 0xFFFFu)),
                            mad(-dot(li.tangent, -d_l) * f16tof32(L112.y >> 16u), 1.0f / denom_a, f16tof32(L112.z >> 16u)));
                        cookie_c = dyn_tex2d(cookie2_slot).SampleLevel(s0, uv_a2, lod_a).xyz;
                    }
                }
            }

            if (has_c1)
            {
                uint c_tint = L64.x & 0x00FFFFFFu;
                float3 t_rgb = c2_rgb;
                if (c_tint != 0u)
                {
                    float3 tint = float3(float(c_tint & 255u), float((c_tint >> 8u) & 255u), float(c_tint >> 16u)) * (1.0f / 255.0f);
                    t_rgb = c2_rgb.x * saturate(tint + (1.0f - c2_rgb.y));
                }
                float mix_c = saturate(mad(f16tof32(L48.y & 0xFFFFu), rad_dist2, L100_f));
                light_rgb = col_w * lerp(t_rgb, float3(1.0f, 1.0f, 1.0f), mix_c);
            }
            else
            {
                light_rgb = col_w;
            }

            if (has_c2)
            {
                float c2_w = float((L80.y >> 9u) & 255u) * (1.0f / 255.0f);
                light_rgb *= lerp(float3(1.0f, 1.0f, 1.0f), cookie_c, c2_w);
            }
        }

        float3 emit_rgb = float3(0.0f, 0.0f, 0.0f);
        if (light_intens > 0.0f)
        {
            float light_g = float(L48.y >> 25u) * 0.007874016f;
            float eff_g = aniso_s * (1.0f - light_g);
            float cos_theta = dot(-eff_dir, env.ray_dir);
            float denom_hg = mad(-2.0f * cos_theta, eff_g, mad(eff_g, eff_g, 1.0f));
            float phase = 0.07957747f * (1.0f - eff_g * eff_g) / exp2(1.5f * log2(denom_hg));
            emit_rgb = (light_rgb * light_intens) * phase;
        }

        float3 step_ext = max(float3(1e-6f, 1e-6f, 1e-6f), sigma_t);
        float3 step_in_scat = emit_rgb * (base_s + extra_s);

        if (hit_scene == 0u && t_cur < env.scene_depth && env.scene_depth < (t_cur + step_len))
        {
            float ds_hit = env.scene_depth - t_cur;
            float3 tr_hit = exp2((-1.442695f * ds_hit) * sigma_t);
            acc_near += ((1.0f - tr_hit) * step_in_scat / step_ext) * trans;
            hit_scene = 1u;
        }

        float3 tr_step = exp2((-1.442695f * step_len) * sigma_t);
        float3 d_scat_raw = (1.0f - tr_step) * step_in_scat / step_ext;
        float3 d_scat = d_scat_raw * trans;
        acc_far += d_scat;
        trans *= tr_step;

        float w_step = max(d_scat_raw.x, max(d_scat_raw.y, d_scat_raw.z));
        acc_w_sum += w_step;
        acc_w_cnt += 1.0f;
        acc_pos += p_step * w_step;
        float3 dir_proj = float3(
            dot(float3(l400_x, l404.w, li.w432.x), p_step) + l404.z,
            dot(float3(l404.x, l420.x, li.w432.y), p_step) + l420.z,
            dot(float3(l404.y, l420.y, li.w432.z), p_step) + li.w432.w);
        acc_prev_pos += dir_proj * w_step;

        if (env.write_froxel && max(d_scat.x, max(d_scat.y, d_scat.z)) * env.tex199_x > 0.0001f)
        {
            int sl = int(68.0f * env.raw32_592.x * log2(saturate(t_cur * inv_max_d) * env.raw32_592.y + 1.0f));
            float4 cur3d = env.uav3d_t1_36.Load(int3(env.froxel_xy, sl));
            state.max_slice = max(state.max_slice, uint(sl));
            state.min_slice = min(state.min_slice, uint(sl));
            env.uav3d_t1_36[uint3(env.froxel_xy, uint(sl))] = float4(cur3d.xyz + d_scat, cur3d.w);
        }

        t_cur += step_len;
        if (t_cur >= d_end_view || sf1 >= steps)
            break;
    }

    if (acc_w_cnt > 0.0f && acc_w_sum > 0.0f)
    {
        float inv_ws = 1.0f / acc_w_sum;
        float inv_wc = 1.0f / acc_w_cnt;
        float3 p_avg = acc_pos * inv_ws;
        float3 row_avg = acc_prev_pos * inv_ws;
        float w_norm = acc_w_sum * inv_wc;
        float dir_scale = -env.c1_60_160.x * p_avg.z - env.c1_60_160.y * p_avg.y - env.c1_60_160.z * p_avg.x;
        float3 proj = float3(
            env.c1_60_416.x * row_avg.x + env.c1_60_432.x * row_avg.y + env.c1_60_448.x * row_avg.z + env.c1_60_464.x,
            env.c1_60_416.y * row_avg.x + env.c1_60_432.y * row_avg.y + env.c1_60_448.y * row_avg.z + env.c1_60_464.y,
            env.c1_60_416.w * row_avg.x + env.c1_60_432.w * row_avg.y + env.c1_60_448.w * row_avg.z + env.c1_60_464.w);
        float inv_pw = 1.0f / proj.z;
        float2 vel = float2(
            mad(0.5f, proj.x * inv_pw, env.uv_half.x),
            mad(-0.5f, proj.y * inv_pw, env.uv_half.y));
        state.dir_vec.xy += vel * w_norm;
        state.dir_vec.z += dir_scale * w_norm;
        state.dir_vec.w += w_norm;
    }

    state.scatter_far += acc_far;
    if (hit_scene == 0u && env.has_scene_depth && d_end_view <= env.scene_depth)
        state.scatter_near += acc_far;
    else
        state.scatter_near += acc_near;
}

[numthreads(32, 1, 1)]
void main(uint3 Gid : SV_GroupID, uint GTid : SV_GroupThreadID)
{
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;
    uint group_x = Gid.x + ud[1].w;

    uint lx = GTid & 7u;
    uint ly = (GTid >> 3u) & 3u;

    RawView c404 = make_cbv(table_slot(t0_base, 404u));
    int frame_idx = int(c404.load1f(1200u));
    uint2 grid_tiles = c404.load2(2416u);
    float2 froxel_res = c404.load2f(464u);
    float2 inv_res = c404.load2f(432u);

    uint3 t1_0_slots = table_slot3(t1_base, 0u);
    Buffer<float4> tiles_buf = heap_buf_f4(t1_0_slots.x);
    uint tile_packed = asuint(tiles_buf.Load(min(grid_tiles.x * grid_tiles.y * 16u + group_x, MAX_ELEMENT)).x);
    uint2 px = uint2(((tile_packed & 255u) << 3u) + lx, (((tile_packed >> 8u) & 255u) << 2u) + ly);

    RawView c400 = make_cbv(table_slot(t0_base, 400u));
    float2 clust_scale = c400.load4f(0u).zw;
    float4 fog_c16 = c400.load4f(16u);

    Texture2D<float4> t1_16_tex = heap_tex2d(table_slot(t1_base, 16u));
    float2 t1_16_val = t1_16_tex.Load(int3(px, 0)).xy;
    uint pat = uint(t1_16_val.x);
    uint px2 = px.x << 1u;
    uint py2 = px.y << 1u;
    uint pat_x = (pat == 1u || pat == 2u) ? (px2 | 1u) : px2;
    uint pat_y = (pat == 3u || pat == 2u) ? (py2 | 1u) : py2;
    if (pat == 3u) pat_x = px2;

    float2 screen_uv = float2(float(pat_x) + 0.5f, float(pat_y) + 0.5f) * inv_res;
    uint2 cluster_xy = uint2(clust_scale * screen_uv);
    uint2 froxel_xy = uint2(froxel_res * screen_uv);

    Texture2D<float4> depth_t0_216 = heap_tex2d(table_slot(t0_base, 216u));
    float tex216_y = depth_t0_216.Load(int3(cluster_xy, 0)).y;

    Texture2DArray<float4> blue_noise = heap_tex2da(table_slot(t0_base, 300u));
    float bn = blue_noise.Load(int4(pat_y & 63u, pat_x & 63u, 0, 0)).x;

    uint4 t0_16_slots = table_slot4(t0_base, 16u); // Wait: verify %103 = t1_base + 16!
    // Line 79 of clean_ir.txt: %101 = t1_base + 16! (.x = t1[16], .y = t1[20], .z = t1[24], .w = t1[28])
    uint4 t1_16_slots = table_slot4(t1_base, 16u);
    float tex192_x = heap_tex2d(t1_16_slots.y).Load(int3(px, 0)).x;
    float tex204_x = heap_tex2d(t1_16_slots.z).Load(int3(px, 0)).x;
    float tex185_raw = heap_tex2d(t1_16_slots.w).Load(int3(px, 0)).x;
    bool has_scene_depth = (asint(tex185_raw) != -1);

    float tex198_x = heap_tex2d(table_slot(t0_base, 220u)).Load(int3(0, 0, 0)).x;

    RawView t1_8_raw = make_raw(t1_0_slots.z);
    float r8_16 = t1_8_raw.load1f(16u);
    float r8_20 = t1_8_raw.load1f(20u);
    float r8_24 = t1_8_raw.load1f(24u);
    float r8_28 = t1_8_raw.load1f(28u);
    float4 r8_32 = t1_8_raw.load4f(32u);
    float2 r8_48 = t1_8_raw.load2f(48u);

    float2 ndc = float2(mad(screen_uv.x, 2.0f, -1.0f), mad(screen_uv.y, -2.0f, 1.0f));
    float3 ray_unnorm = float3(
        mad(r8_16, ndc.x, mad(ndc.y, r8_20, r8_24)),
        mad(r8_28, ndc.x, mad(ndc.y, r8_32.x, r8_32.y)),
        mad(r8_32.z, ndc.x, mad(ndc.y, r8_32.w, r8_48.x)));
    float3 ray_dir = normalize(ray_unnorm);

    RawView raw_t0_36 = make_raw(table_slot(t0_base, 36u));
    uint2 clust_dims = raw_t0_36.load2(1292u);
    uint2 clust_px = uint2(float2(clust_dims) * screen_uv);
    uint clust_base_word = (clust_px.x * clust_dims.y + clust_px.y) * 13u;

    RawView raw_t0_24 = make_raw(table_slot(t0_base, 24u));
    float2 out_scale = raw_t0_24.load2f(0u);

    float z_far_lim = min(fog_c16.y, max(tex216_y, r8_48.y));
    float froxel_bias = frac(mad(0.25f, float(CODE_LUT[min(uint(frame_idx), 71u)]), bn));
    if (froxel_bias >= 1.0f) froxel_bias = asfloat(0x3F7FFFFFu);

    FrameEnv env;
    env.screen_uv = screen_uv;
    env.px = px;
    env.froxel_xy = froxel_xy;
    env.cluster_xy = cluster_xy;
    env.ray_dir = ray_dir;
    env.ray_unnorm = ray_unnorm;
    env.scene_depth = tex185_raw;
    env.has_scene_depth = has_scene_depth;
    env.write_froxel = ((px.x % 3u) == 0u) && ((px.y % 3u) == 0u);
    env.frame_idx = frame_idx;
    env.froxel_bias = froxel_bias;

    env.c396 = make_cbv(table_slot(t0_base, 396u));
    env.c1_60 = make_cbv(table_slot(t1_base, 60u));
    env.c400 = c400;
    env.c404 = c404;

    uint2 t0_0_slots = table_slot2(t0_base, 0u);
    env.shad_raw = make_raw(t0_0_slots.x);
    env.ies_raw = make_raw(table_slot(t0_base, 8u));
    RawView raw_t0_32 = make_raw(table_slot(t0_base, 32u));
    uint2 t0_40_slots = table_slot3(t0_base, 40u).xz;
    env.lights_raw = make_raw(t0_40_slots.x);
    RawView light_cols_raw = make_raw(t0_40_slots.y);

    env.tex3d_t1_12 = heap_tex3d(table_slot(t1_base, 12u));
    env.lut2d_t0_132 = heap_tex2d(table_slot(t0_base, 132u));
    uint2 t0_96_slots = table_slot2(t0_base, 96u);
    env.tex3d_t0_96 = heap_tex3d(t0_96_slots.x);
    env.tex2d_t0_100 = heap_tex2d(t0_96_slots.y);
    env.volmask_t0_232 = heap_tex3d(table_slot(t0_base, 232u));
    env.volcol_t0_20 = heap_buf_f4(table_slot(t0_base, 20u));
    env.noise3d_t0_172 = heap_tex3d(table_slot(t0_base, 172u));
    env.uav3d_t1_36 = heap_rw3d(table_slot(t1_base, 36u));

    env.c404_480 = c404.load4f(480u);
    env.c404_496 = c404.load4f(496u);
    env.c404_512 = c404.load4f(512u);
    env.c404_528 = c404.load4f(528u);
    env.c404_544 = c404.load4f(544u);
    env.c404_720 = c404.load4f(720u);
    env.c404_816 = c404.load4f(816u);
    env.c404_912 = c404.load4f(912u);
    env.c404_1152 = c404.load4f(1152u);
    env.c404_1968 = c404.load4f(1968u);
    env.c404_2032 = c404.load4f(2032u);
    env.c404_2320 = c404.load4f(2320u);
    env.c404_2352_z = c404.load1(2352u + 8u);
    env.c404_2624 = c404.load4f(2624u);
    env.c404_2640 = c404.load4f(2640u);
    env.c404_2672 = c404.load4f(2672u);

    env.c1_60_160 = env.c1_60.load4f(160u);
    env.c1_60_192 = env.c1_60.load4f(192u);
    env.c1_60_416 = env.c1_60.load4f(416u);
    env.c1_60_432 = env.c1_60.load4f(432u);
    env.c1_60_448 = env.c1_60.load4f(448u);
    env.c1_60_464 = env.c1_60.load4f(464u);

    env.c396_176 = env.c396.load4f(176u);
    env.c396_192 = env.c396.load4f(192u);
    env.c396_224 = env.c396.load4f(224u);

    env.raw32_220 = raw_t0_32.load3f(220u);
    env.raw32_576_x = raw_t0_32.load1f(576u);
    env.raw32_592 = raw_t0_32.load2f(592u);
    env.raw32_600 = raw_t0_32.load2f(600u);
    env.raw36_1756 = raw_t0_36.load1f(1756u);

    env.view_depth_lim = -dot(env.c1_60_160.xyz, ray_dir);
    env.depth_w205 = tex204_x;
    env.ext_norm_scale = out_scale.x * tex192_x;
    float span = z_far_lim - fog_c16.x;
    env.fog_range = float4(fog_c16.x, z_far_lim, span, 1.0f / span);
    env.tex199_x = tex198_x;
    env.tex192_x = tex192_x;
    env.pix_far_depth = t1_16_val.y;
    env.uv_half = float2(0.5f - screen_uv.x, 0.5f - screen_uv.y);

    Buffer<float4> cluster_buf = heap_buf_f4(t1_0_slots.y);

    MarchState state;
    state.max_slice = 0u;
    state.min_slice = 68u;
    state.scatter_near = float3(0.0f, 0.0f, 0.0f);
    state.scatter_far = float3(0.0f, 0.0f, 0.0f);
    state.dir_vec = float4(0.0f, 0.0f, 0.0f, 1e-8f);

    for (uint word_idx = 0u; word_idx < 12u; ++word_idx)
    {
        uint c_word = asuint(cluster_buf.Load(min(clust_base_word + word_idx + 1u, MAX_ELEMENT)).x);
        uint wave_mask = WaveActiveBitOr(c_word);
        while (wave_mask != 0u)
        {
            uint bit = firstbitlow(wave_mask);
            wave_mask ^= (1u << bit);

            LightInfo li;
            li.light_idx = (word_idx << 5u) + bit;
            li.light_off = li.light_idx << 9u;

            li.pos = env.lights_raw.load3f(li.light_off);
            li.w16 = env.lights_raw.load4(li.light_off + 16u);
            li.w32 = env.lights_raw.load4(li.light_off + 32u);
            li.w88 = env.lights_raw.load2f(li.light_off + 88u);
            li.w124 = env.lights_raw.load3(li.light_off + 124u);
            li.w432 = env.lights_raw.load4f(li.light_off + 432u);
            li.col_flux = light_cols_raw.load4f((li.w16.x & 511u) << 4u);

            li.type = li.w16.z >> 30u;
            li.radius = f16tof32(li.w124.x & 0xFFFFu);
            li.half_len = f16tof32(li.w32.w >> 16u);
            li.half_w = li.half_len;
            li.half_h = f16tof32(li.w32.w & 0xFFFFu);
            li.inv_r_sq = li.half_h * li.half_h;
            li.step_gain = f16tof32(li.w124.z >> 16u);
            li.mip_scale = float((li.w16.x >> 18u) & 15u);

            li.dir = normalize(float3(f16tof32(li.w16.y & 0xFFFFu), f16tof32(li.w16.y >> 16u), f16tof32(li.w16.z & 0xFFFFu)));
            li.tangent = normalize(float3(f16tof32(li.w32.x & 0xFFFFu), f16tof32(li.w32.x >> 16u), f16tof32(li.w32.y & 0xFFFFu)));

            li.shadow_idx = (li.w16.x >> 9u) & 511u;
            li.has_shadow = (li.shadow_idx != 511u);
            li.is_disabled = (li.w16.z & 131072u) != 0u;
            li.cond_3918 = ((li.w16.z >> 20u) & 1u) == 1u;
            li.cond_3921 = ((li.w16.z >> 21u) & 1u) == 1u;
            li.has_clip_planes = (li.w16.z & 150994944u) == 16777216u;
            li.inv_clip_atten = ((li.w16.z >> 27u) & 1u) == 1u;

            float t0_min, t0_max, t1_min, t1_max;
            intersect_light_ray(env, li, t0_min, t0_max, t1_min, t1_max);

            eval_light_interval(env, li, t1_min, t1_max, state);
            eval_light_interval(env, li, t0_min, t0_max, state);
        }
    }

    if (env.write_froxel)
    {
        heap_rw2d(table_slot(t1_base, 44u))[froxel_xy] = asfloat(state.min_slice).xxxx;
        heap_rw2d(table_slot(t1_base, 32u))[froxel_xy] = asfloat(state.max_slice).xxxx;
    }

    RWTexture2D<float4> uav48 = heap_rw2d(table_slot(t1_base, 48u));
    float4 prev48 = uav48.Load(int2(px));
    uav48[px] = float4(prev48.xyz + state.scatter_far * out_scale.y, prev48.w);

    RWTexture2D<float4> uav40 = heap_rw2d(table_slot(t1_base, 40u));
    float4 prev40 = uav40.Load(int2(px));
    uav40[px] = float4(prev40.xyz + state.scatter_near * out_scale.y, prev40.w);

    heap_rw2d(table_slot(t1_base, 52u))[px] = state.dir_vec;
}
