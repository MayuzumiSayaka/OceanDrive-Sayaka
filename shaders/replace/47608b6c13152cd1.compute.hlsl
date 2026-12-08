// Replacement for compute shader 47608b6c13152cd1
// Threadgroup: [numthreads(32, 1, 1)]
// Interfaces strictly match original DXIL: UserData (b0, space0), t252/t253 (space1), s0..s3 (space0).

cbuffer UserData : register(b0, space0)
{
    uint4 ud[2];
};

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

SamplerState           s0 : register(s0, space0);
SamplerComparisonState s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerState           s3 : register(s3, space0);

// GTA6 runtime heap & buffer clamp limits
static const uint NULL_SLOT        = 999999u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

static const float BLOCKER_RADII[8] = {
    0.03515625f, 0.09765625f, 0.19140625f, 0.31640625f,
    0.47265625f, 0.66015625f, 0.87890625f, 1.12890625f
};
static const float BLOCKER_WEIGHTS[8] = {
    0.96484375f, 0.90234375f, 0.80859375f, 0.68359375f,
    0.52734375f, 0.33984375f, 0.12109375f, -0.12890625f
};
static const float CS_STEPS[6] = {
    0.03125f, 0.0406249985f, 0.0528124943f, 0.0686562434f, 0.0892531127f, 0.116029039f
};

// Material flags LUT for 5-bit GBuffer shading model (indices 0..31)
static const uint MAT_FLAGS_LUT[32] = {
    0u, 1u, 4u, 2u, 64u, 16u, 128u, 8u,
    4096u, 512u, 16384u, 32768u, 98304u, 5u, 32769u, 98305u,
    3u, 4097u, 12u, 44u, 10u, 1058u, 1570u, 576u,
    32832u, 33280u, 135168u, 135184u, 262144u, 8224u, 0u, 0u
};

// --- Binding, Memory & Math Helpers ---

uint table_entry(uint base, uint off)
{
    return table_lists.Load(min(base + off, MAX_BYTE));
}

uint2 table_entry2(uint base, uint off)
{
    return table_lists.Load2(min(base + off, MAX_BYTE));
}

uint cbv_slot(uint entry)
{
    return ((entry >> 31u) != 0u) ? HEAP_VIEW_SLOT : min(entry, NULL_SLOT);
}

uint cbv_base_addr(uint entry)
{
    return ((entry >> 31u) != 0u) ? (entry << 4u) : 0u;
}

uint raw_slot(uint entry)
{
    return cbv_slot(entry);
}

uint raw_base_addr(uint entry)
{
    return ((entry >> 31u) != 0u) ? (entry << 4u)
                                  : view_shifts.Load(min(entry, SHIFT_MASK) << 2u);
}

uint add_safe(uint off, uint base)
{
    uint s = off + base;
    return min((s < base) ? off : s, MAX_BYTE);
}

uint sload(ByteAddressBuffer buf, uint base, uint off)   { return buf.Load(add_safe(off, base)); }
uint2 sload2(ByteAddressBuffer buf, uint base, uint off) { return buf.Load2(add_safe(off, base)); }
uint3 sload3(ByteAddressBuffer buf, uint base, uint off) { return buf.Load3(add_safe(off, base)); }
uint4 sload4(ByteAddressBuffer buf, uint base, uint off) { return buf.Load4(add_safe(off, base)); }

// Zero-wins multiplication preserving D3D9 / legacy DXIL semantics where 0 * Inf/NaN can occur
float mul_leg(float a, float b)
{
    return (a == 0.0f || b == 0.0f) ? 0.0f : (a * b);
}

float copysign1_nz(float v, bool active)
{
    if (!active || v == 0.0f)
        return 0.0f;
    return (v < 0.0f) ? 1.0f : -1.0f;
}

float2 frac_clamped2(float x, float y)
{
    float2 f = frac(float2(x, y));
    return float2((f.x >= 1.0f) ? 0.99999994f : f.x,
                  (f.y >= 1.0f) ? 0.99999994f : f.y);
}

float frac_clamped1(float x)
{
    float f = frac(x);
    return (f >= 1.0f) ? 0.99999994f : f;
}

void compute_jitter(float rnd0, float rnd1, uint frame_idx, out float sin_j, out float cos_j, out float jt_out)
{
    float2 f = frac_clamped2(0.618034005f * float(frame_idx) + rnd0,
                             0.618034005f * float(frame_idx) + rnd1);
    float p = f.x - trunc(f.x);
    float r = round(p);
    float ang = (p == 0.0f) ? p : (p - r);
    float rad = ang * 6.28318548f;
    float abs_a = abs(ang);
    sin_j = (abs_a == 0.5f)  ? 0.0f : sin(rad);
    cos_j = (abs_a == 0.25f) ? 0.0f : cos(rad);
    jt_out = f.y;
}

float3 decode_oct12(float r, float g, float b)
{
    uint packed = (uint(b * 255.0f) << 16u) | (uint(g * 255.0f) << 8u) | uint(r * 255.0f);
    float2 o = float2(float(packed & 4095u), float((packed >> 12u) & 4095u)) * 0.000488400517f - 1.0f;
    float z = (1.0f - abs(o.x)) - abs(o.y);
    float w = saturate(-z);
    float2 xy = o + float2((o.x >= 0.0f) ? -w : w, (o.y >= 0.0f) ? -w : w);
    float inv_l = rsqrt(dot(float3(xy, z), float3(xy, z)));
    return float3(mul_leg(xy.x, inv_l), mul_leg(xy.y, inv_l), mul_leg(inv_l, z));
}

float3 decode_oct_f32(float u_in, float v_in)
{
    float2 o = float2(u_in, v_in) * 2.0f - 1.0f;
    float y = (1.0f - abs(o.x)) - abs(o.y);
    float w = saturate(-y);
    float2 xz = o + float2((o.x >= 0.0f) ? -w : w, (o.y >= 0.0f) ? -w : w);
    float inv_l = rsqrt(dot(float3(xz.x, y, xz.y), float3(xz.x, y, xz.y)));
    return float3(mul_leg(xz.x, inv_l), mul_leg(inv_l, y), mul_leg(xz.y, inv_l));
}

// Cubemap face+UV projection where input d is ordered (comp_y, comp_x, comp_z)
float3 cube_face_uv(float3 d, uint slice_shift)
{
    float3 ad = abs(d);
    bool z_dom = (ad.z >= ad.x) && (ad.z >= ad.y);
    bool y_dom = !z_dom && (ad.y >= ad.x);

    float ma = z_dom ? d.z : (y_dom ? d.y : d.x);
    float face_f = z_dom ? ((d.z < 0.0f) ? 5.0f : 4.0f)
                 : (y_dom ? ((d.y < 0.0f) ? 3.0f : 2.0f)
                          : ((d.x < 0.0f) ? 1.0f : 0.0f));

    float sc = z_dom ? ((d.z < 0.0f) ? -d.x : d.x)
             : (y_dom ? d.x : ((d.x < 0.0f) ? d.z : -d.z));
    float tc = y_dom ? ((d.y < 0.0f) ? -d.z : d.z) : -d.y;

    float inv_2ma = rcp(abs(ma * 2.0f));
    uint slice = uint(face_f) >> (slice_shift & 31u);
    return float3(sc * inv_2ma + 0.5f, tc * inv_2ma + 0.5f, float(slice));
}

void build_cube_ortho_basis(float3 d, bool cond_lit, out float3 T, out float3 B)
{
    float sdx = copysign1_nz(d.x, cond_lit);
    float sdy = copysign1_nz(d.y, cond_lit);
    float sdz = copysign1_nz(d.z, cond_lit);
    float3 ad = abs(d);
    bool z_dom = (ad.z >= ad.x) && (ad.z >= ad.y);
    bool y_dom = !z_dom && (ad.y >= ad.x) && (ad.y >= ad.z);
    float b = (!z_dom && !y_dom) ? sdx : 0.0f;
    float a = z_dom ? sdz : (y_dom ? sdy : 0.0f);
    float3 raw_t = float3(b, a * d.z - b * d.x, -(d.y * a));
    float inv_t = rsqrt(dot(raw_t, raw_t));
    T = float3(mul_leg(raw_t.x, inv_t), mul_leg(raw_t.y, inv_t), mul_leg(raw_t.z, inv_t));
    B = float3(T.y * d.z - T.z * d.y, T.z * d.x - T.x * d.z, T.x * d.y - T.y * d.x);
}

float finalize_pcss(
    float avg_3, float blocker_depths[8], float blocker_scale, float base_bias,
    float radius_max, float dist_clamp_base, float min_penumbra,
    bool cond_lit, bool is_cas1, float avg_fallback_spec,
    out float out_spec, out float out_flag)
{
    float w_sum = 0.0f;
    float d_sum = 0.0f;
    uint miss_mask = 0u;

    [unroll]
    for (uint i = 0u; i < 8u; ++i)
    {
        float test_d = base_bias - BLOCKER_RADII[i] * blocker_scale;
        bool hit = (test_d > blocker_depths[i]) && cond_lit;
        float w = hit ? BLOCKER_WEIGHTS[i] : 0.0f;
        w_sum += w;
        d_sum += w * blocker_depths[i];
        if (!hit)
            miss_mask |= (1u << i);
    }

    float inv_w = rcp(max(1e-5f, w_sum));
    float avg_b = d_sum * inv_w;
    float pen_num = base_bias - avg_b;
    float inv_den = rcp(max(1e-4f, avg_b));
    float b_dist = (w_sum != 0.0f && cond_lit) ? mul_leg(dist_clamp_base, pen_num) : 0.0f;
    float penumbra = mul_leg(b_dist, inv_den);
    bool any_non1 = WaveActiveAnyTrue((miss_mask != 1u) && cond_lit);

    if (!any_non1 || (penumbra <= min_penumbra))
    {
        if (is_cas1)
        {
            bool has_b = (w_sum != 0.0f) && cond_lit;
            out_flag = 0.0f;
            float res = has_b ? avg_3 : 1.0f;
            out_spec = res;
            return res;
        }
        out_flag = 0.0f;
        out_spec = avg_3;
        return avg_3;
    }

    float inv_r = rcp(radius_max);
    float u = saturate(mul_leg(penumbra, inv_r));
    float s = max(0.03125f, u);
    float s2 = s * s;

    static const float G_THRESH[8] = {
        0.0009765625f, 0.00123596191f, 0.00953674316f, 0.0366363525f,
        0.100112915f,  0.223403931f,   0.435806274f,   0.772476196f
    };
    static const float G_CAPS[8] = {
        0.00123596191f, 0.00953674316f, 0.0366363525f, 0.100112915f,
        0.223403931f,   0.435806274f,   0.772476196f,  1.27442932f
    };

    float acc = 0.000325520843f * avg_3;
    [unroll]
    for (uint k = 0u; k < 8u; ++k)
    {
        bool active_miss = ((miss_mask & (1u << k)) != 0u) && (k < 5u || cond_lit);
        if (active_miss)
            acc += saturate(min(G_CAPS[k], s2) - G_THRESH[k]);
    }

    float inv_s2 = rcp(s2);
    float vis = 1.0f - acc * inv_s2;
    if (is_cas1 && (penumbra >= 100.0f) && cond_lit)
        vis += (0.0025f * penumbra) * mul_leg(acc, inv_s2);

    out_flag = 1.0f;
    out_spec = vis;
    return vis;
}

void eval_shadow_2d(
    ByteAddressBuffer sh_buf, uint sh_base, uint sh_off,
    ByteAddressBuffer sh_cam_buf, uint sh_cam_base,
    float3 wpos, float dist_clamp, float bias_scale,
    float cos_j, float sin_j, float jt_rand, float spec_cos_abs,
    float min_res_uv, float sh_norm_bias_off,
    uint srv_slot, uint w4,
    bool single_shadow, bool cond_lit, bool cond_vis_gate, bool is_cas1,
    out float out_diff, out float out_spec, out float out_flag)
{
    uint tex_slot = min(srv_slot, VIEW_TITLE_LIMIT);
    Texture2D<float4> sh_tex = ResourceDescriptorHeap[NonUniformResourceIndex(tex_slot)];

    uint res_x_px = ((w4 >> 16u) & 255u) << 7u;
    uint res_y_px = ((w4 >> 8u)  & 255u) << 7u;
    float res_x_f = float(res_x_px);
    float res_y_f = float(res_y_px);
    float inv_res_x = rcp(res_x_f);
    float aspect = mul_leg(res_y_f, inv_res_x);

    float3 cam_off = asfloat(sload3(sh_cam_buf, sh_cam_base, 220u));
    float4 m_u_r   = asfloat(sload4(sh_buf, sh_base, sh_off + 16u));
    float2 m_v_yz  = asfloat(sload2(sh_buf, sh_base, sh_off + 32u));
    float3 m_w     = asfloat(sload3(sh_buf, sh_base, sh_off + 40u));
    float3 sh_off_w = asfloat(sload3(sh_buf, sh_base, sh_off + 52u));
    float3 bias_p  = asfloat(sload3(sh_buf, sh_base, sh_off + 92u));

    float3 p_w = wpos + sh_off_w + cam_off;
    float light_d = length(p_w);
    float inv_w = rcp(dot(p_w, m_w));
    float cu = mul_leg(dot(p_w, m_u_r.xyz), inv_w);
    float cv = mul_leg(dot(p_w, float3(m_u_r.w, m_v_yz)), inv_w);
    float2 uv0 = float2(cu * -0.5f + 0.5f, cv * 0.5f + 0.5f);
    float base_bias = bias_p.x * (light_d - bias_scale) - bias_p.z;

    if (single_shadow && !is_cas1)
    {
        float2 uv_a = uv0 + float2( min_res_uv * sin_j,  min_res_uv * cos_j * aspect);
        float2 uv_b = uv0 + float2(-min_res_uv * cos_j, -min_res_uv * sin_j * aspect);
        out_diff = sh_tex.SampleCmpLevelZero(s1, uv_a, base_bias);
        out_spec = sh_tex.SampleCmpLevelZero(s1, uv_b, base_bias);
        out_flag = 0.0f;
        return;
    }

    float r = min_res_uv;
    float rx = mul_leg(r, aspect);
    float len0 = length(float2(rx * cos_j,         r * sin_j));
    float len1 = length(float2(rx * 0.5f * cos_j,  r * 0.5f * sin_j));
    float len2 = length(float2(rx * 0.25f * cos_j, r * 0.25f * sin_j));

    float b0 = len0 * sh_norm_bias_off + base_bias;
    float b1 = len1 * sh_norm_bias_off + base_bias;
    float b2 = len2 * sh_norm_bias_off + base_bias;

    float d_t0 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2( r * sin_j,          rx * cos_j),         b0);
    float d_t1 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2(-0.5f * r * cos_j,   0.5f * rx * sin_j),  b1);
    float d_t2 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2( 0.25f * r * cos_j, -0.25f * rx * sin_j), b2);

    float s_t0 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2(-r * sin_j,         -rx * cos_j),         b0);
    float s_t1 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2( 0.5f * r * cos_j,  -0.5f * rx * sin_j),  b1);
    float s_t2 = sh_tex.SampleCmpLevelZero(s1, uv0 + float2(-0.25f * r * cos_j,  0.25f * rx * sin_j), b2);

    float avg_d = (d_t0 + d_t1 + d_t2) * 0.333333343f;
    float avg_s = (s_t0 + s_t1 + s_t2) * 0.333333343f;

    float max_r_buf = asfloat(sload(sh_buf, sh_base, sh_off + 76u));
    if (!cond_vis_gate || (max_r_buf <= 0.0f) || (max_r_buf < r))
    {
        out_diff = avg_d;
        out_spec = avg_s;
        out_flag = 0.0f;
        return;
    }

    float inv_res_y = rcp(res_y_f);
    float r_u = mul_leg(max_r_buf, aspect);
    float c_p_s = cos_j + sin_j;
    float c_m_s = cos_j - sin_j;
    float s_m_c = sin_j - cos_j;

    float2 b_uv[8];
    b_uv[0] = float2( 0.03515625f * r_u * cos_j,   0.03515625f * max_r_buf * sin_j);
    b_uv[1] = float2(-0.09765625f * r_u * cos_j,  -0.09765625f * max_r_buf * sin_j);
    b_uv[2] = float2(-0.19140625f * r_u * sin_j,   0.19140625f * max_r_buf * cos_j);
    b_uv[3] = float2( 0.31640625f * r_u * sin_j,  -0.31640625f * max_r_buf * cos_j);
    b_uv[4] = float2( 0.334167987f * r_u * c_m_s,  0.334167987f * max_r_buf * c_p_s);
    b_uv[5] = float2( 0.466730475f * r_u * s_m_c, -0.466730475f * max_r_buf * c_p_s);
    b_uv[6] = float2(-0.621386707f * r_u * c_p_s,  0.621386707f * max_r_buf * c_m_s);
    b_uv[7] = float2( 0.798136711f * r_u * c_p_s,  0.798136711f * max_r_buf * s_m_c);

    float blockers[8];
    [unroll]
    for (uint i = 0u; i < 8u; ++i)
        blockers[i] = sh_tex.SampleLevel(s2, uv0 + b_uv[i], 0.0f).x;

    float slope = spec_cos_abs * dist_clamp + bias_p.z;
    float blocker_scale = max_r_buf * bias_p.z + mul_leg(min(0.0199999996f, slope), jt_rand);
    out_diff = finalize_pcss(avg_d, blockers, blocker_scale, base_bias, max_r_buf,
                             max_r_buf, inv_res_y * 2.0f, cond_lit, is_cas1, avg_s, out_spec, out_flag);
}

// Unified Cubemap shadow evaluation (Cascade 0 & Cascade 1)
void eval_shadow_cube(
    ByteAddressBuffer sh_buf, uint sh_base, uint sh_off,
    ByteAddressBuffer sh_cam_buf, uint sh_cam_base,
    float3 wpos, float3 l_up_w, float dist_clamp, float bias_scale,
    float cos_j, float sin_j, float jt_rand, float spec_cos_abs,
    float min_res, float sh_norm_bias_off,
    uint cas_hdr_w0, uint w4, uint sh_sub, uint srv_slot,
    bool single_shadow, bool cond_lit, bool cond_vis_gate, bool cond_ballot_base,
    bool is_cas1,
    out float out_diff, out float out_spec, out float out_flag)
{
    uint tex_slot = min(srv_slot, VIEW_TITLE_LIMIT);
    Texture2DArray<float4> sh_cube = ResourceDescriptorHeap[NonUniformResourceIndex(tex_slot)];

    float3 cam_off = asfloat(sload3(sh_cam_buf, sh_cam_base, 220u));
    float4 m_u_r   = asfloat(sload4(sh_buf, sh_base, sh_off + 16u));
    float2 m_v_yz  = asfloat(sload2(sh_buf, sh_base, sh_off + 32u));
    float3 m_w     = asfloat(sload3(sh_buf, sh_base, sh_off + 40u));
    float3 sh_off_w = asfloat(sload3(sh_buf, sh_base, sh_off + 52u));
    float3 bias_p  = asfloat(sload3(sh_buf, sh_base, sh_off + 92u));

    float3 p_w = wpos + sh_off_w + cam_off;
    float3 m_u = m_u_r.xyz;
    float3 m_v = float3(m_u_r.w, m_v_yz);
    float3 d_cube = float3(dot(p_w, m_u), dot(p_w, m_v), dot(p_w, m_w));
    float d2 = dot(d_cube, d_cube);
    float light_d = sqrt(d2);
    float inv_d = rsqrt(d2);
    float3 dir_s = float3(mul_leg(-d_cube.x, inv_d), mul_leg(-d_cube.y, inv_d), mul_leg(-d_cube.z, inv_d));
    float base_bias = bias_p.x * (light_d - bias_scale) - bias_p.z;

    bool is_hemisphere_cube = ((cas_hdr_w0 & 64u) != 0u);
    uint slice_shift = WaveReadLaneFirst((is_hemisphere_cube && cond_ballot_base) ? 1u : 0u);

    if (single_shadow && !is_cas1)
    {
        float3 T0, B0;
        build_cube_ortho_basis(dir_s, cond_lit, T0, B0);
        float scale_ss = abs(min_res) * 1.60000002f;
        float sc_cos = mul_leg(scale_ss, cos_j);
        float sc_sin = mul_leg(scale_ss, sin_j);
        float3 offs = sc_sin * B0 + sc_cos * T0;
        float b_ss = sqrt(sc_cos * sc_cos + sc_sin * sc_sin) * sh_norm_bias_off + base_bias;
        out_diff = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + offs, slice_shift), b_ss);
        out_spec = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s - offs, slice_shift), b_ss);
        out_flag = 0.0f;
        return;
    }

    bool use_ortho = ((sh_sub & 2u) == 0u) && (sh_sub != 1u) && cond_ballot_base;
    float3 T_basis;
    if (use_ortho)
    {
        float sdx = copysign1_nz(dir_s.x, cond_lit);
        float sdy = copysign1_nz(dir_s.y, cond_lit);
        float sdz = copysign1_nz(dir_s.z, cond_lit);
        float3 ad = abs(dir_s);
        bool zd = (ad.z >= ad.x) && (ad.z >= ad.y);
        bool yd = !zd && (ad.y >= ad.x) && (ad.y >= ad.z);
        T_basis = float3(zd ? sdz : (yd ? sdy : 0.0f), 0.0f, (!zd && !yd) ? sdx : 0.0f);
    }
    else
    {
        float3 up_m = asfloat(sload3(sh_buf, sh_base, sh_off + 64u));
        float d_up = dot(up_m, dir_s);
        float3 proj = up_m - d_up * dir_s;
        float inv_p = rsqrt(dot(proj, proj));
        T_basis = float3(mul_leg(proj.x, inv_p), mul_leg(proj.y, inv_p), mul_leg(proj.z, inv_p));
    }

    float3 B_raw = float3(dir_s.y * T_basis.z - dir_s.z * T_basis.y,
                          dir_s.z * T_basis.x - dir_s.x * T_basis.z,
                          dir_s.x * T_basis.y - dir_s.y * T_basis.x);
    float inv_B = rsqrt(dot(B_raw, B_raw));
    float3 B_unit = float3(mul_leg(B_raw.x, inv_B), mul_leg(B_raw.y, inv_B), mul_leg(B_raw.z, inv_B));

    float2 sh76 = asfloat(sload2(sh_buf, sh_base, sh_off + 76u));
    float r_spec_raw = sh76.x;
    float r_diff_raw = ((cas_hdr_w0 & 2u) == 0u) ? sh76.x : sh76.y;
    float r_max = max(r_spec_raw, r_diff_raw);
    float r_0 = r_spec_raw * 2.0f;

    float3 v_plus = r_0 * (cos_j * B_unit + sin_j * T_basis);
    float3 v_alt  = r_0 * (sin_j * T_basis - cos_j * B_unit);
    float3 v_malt = -v_alt;

    float bd_0 = length(v_plus) * sh_norm_bias_off + base_bias;
    float bd_1 = length(0.5f * v_alt) * sh_norm_bias_off + base_bias;
    float bd_2 = length(0.25f * v_alt) * sh_norm_bias_off + base_bias;

    float dt0 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + v_plus,        slice_shift), bd_0);
    float dt1 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + 0.5f * v_alt,  slice_shift), bd_1);
    float dt2 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + 0.25f * v_malt,slice_shift), bd_2);

    float st0 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s - v_plus,        slice_shift), bd_0);
    float st1 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + 0.5f * v_malt, slice_shift), bd_1);
    float st2 = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + 0.25f * v_alt, slice_shift), bd_2);

    float avg_d = (dt0 + dt1 + dt2) * 0.333333343f;
    float avg_s = (st0 + st1 + st2) * 0.333333343f;

    if (!cond_vis_gate || (r_max <= 0.0f) || (min_res > r_max))
    {
        out_diff = avg_d;
        out_spec = avg_s;
        out_flag = 0.0f;
        return;
    }

    float slope = spec_cos_abs * dist_clamp + bias_p.z;
    float jt_slope = mul_leg(min(0.0199999996f, slope), jt_rand);
    bool pat1_check = (!is_cas1) && (((w4 >> 4u) & 1u) != 0u);
    if (pat1_check)
    {
        float3 v_t0 = r_max * (cos_j * B_unit + sin_j * T_basis);
        float cmp_ref = length(v_t0) * sh_norm_bias_off + (base_bias - length(float2(cos_j, sin_j)) * jt_slope);
        float t_chk = sh_cube.SampleCmpLevelZero(s1, cube_face_uv(dir_s + v_t0, slice_shift), cmp_ref);
        uint ballot_lit = WaveActiveBallot(cond_lit).x;
        float first_t = WaveReadLaneAt(t_chk, firstbitlow(ballot_lit));
        if (!WaveActiveAnyTrue((t_chk != first_t) && cond_lit))
        {
            out_diff = avg_d;
            out_spec = avg_d;
            out_flag = 0.0f;
            return;
        }
    }

    float3 Bx_b = B_unit;
    float3 Tx_b = T_basis;
    if ((sh_sub == 2u) && cond_lit)
    {
        float3 lw = float3(l_up_w.x, l_up_w.y, WaveReadLaneFirst(l_up_w.z));
        float3 t_rot = float3(dot(m_u, lw), dot(m_v, lw), dot(m_w, lw));
        float3 t_orth = t_rot - dot(t_rot, T_basis) * T_basis;
        float inv_to = rsqrt(dot(t_orth, t_orth));
        Bx_b = float3(mul_leg(t_orth.x, inv_to), mul_leg(t_orth.y, inv_to), mul_leg(t_orth.z, inv_to));
    }

    uint res_px = ((w4 >> 8u) & 255u) << 7u;
    float res_f = float(res_px);
    float inv_res = rcp(res_f);
    float res_s = mul_leg(res_f, inv_res);

    float rx_b = mul_leg(r_spec_raw, res_s);
    float ry_b = mul_leg(r_diff_raw, res_s);

    float scale_k = (sh_sub == 3u) ? 0.966215074f : 1.0f;
    float diag_k  = (sh_sub == 3u && cond_lit) ? 0.835924804f : 0.707000017f;
    float c_p_s = cos_j + sin_j;
    float c_m_s = cos_j - sin_j;
    float s_m_c = sin_j - cos_j;

    float2 c_pair[8];
    c_pair[0] = float2( 0.03515625f * scale_k * rx_b * cos_j,   0.03515625f * scale_k * ry_b * sin_j);
    c_pair[1] = float2(-0.09765625f * scale_k * rx_b * cos_j,  -0.09765625f * scale_k * ry_b * sin_j);
    c_pair[2] = float2(-0.19140625f * scale_k * rx_b * sin_j,   0.19140625f * scale_k * ry_b * cos_j);
    c_pair[3] = float2( 0.31640625f * scale_k * rx_b * sin_j,  -0.31640625f * scale_k * ry_b * cos_j);
    c_pair[4] = float2( 0.47265625f * diag_k * rx_b * c_m_s,    0.47265625f * diag_k * ry_b * c_p_s);
    c_pair[5] = float2(-0.66015625f * diag_k * rx_b * c_m_s,   -0.66015625f * diag_k * ry_b * c_p_s);
    c_pair[6] = float2(-0.87890625f * diag_k * rx_b * c_p_s,    0.87890625f * diag_k * ry_b * c_m_s);
    c_pair[7] = float2( 1.12890625f * diag_k * rx_b * c_p_s,    1.12890625f * diag_k * ry_b * s_m_c);

    float blockers[8];
    [unroll]
    for (uint i = 0u; i < 8u; ++i)
    {
        float3 d_tap = dir_s + c_pair[i].x * Tx_b + c_pair[i].y * Bx_b;
        blockers[i] = sh_cube.SampleLevel(s2, cube_face_uv(d_tap, slice_shift), 0.0f).x;
    }

    float blocker_scale = r_max * bias_p.z + jt_slope;
    out_diff = finalize_pcss(avg_d, blockers, blocker_scale, base_bias, r_max,
                             r_max, inv_res * 2.0f, cond_lit, is_cas1, avg_s, out_spec, out_flag);
}

// Unified Contact Shadow screen-space ray march (BB 8700..9474 & BB 9493..10247)
void eval_contact_shadow(
    ByteAddressBuffer l_buf, uint l_base, uint l_off,
    ByteAddressBuffer view_cbv, uint view_base,
    ByteAddressBuffer proj_cbv, uint proj_base,
    Texture2DArray<float4> noise_tex,
    float3 pos_v, float3 pos_nrm_base, float3 nrm_w, float3 l_to_pt, float3 l_dir_u, float l_up_half,
    float view_z, float pix_xf, float pix_yf,
    float sin_face_n, float cs_bias_ao,
    uint frame_idx, uint w4_sh, uint cs_srv_z, uint cs_srv_w,
    bool cas_en, bool cond_lit, bool cond_ray_flag, bool cond_1753, bool cond_1796,
    bool cond_ao_ok, bool is_obj_ao, bool cond_wave_1722,
    out float out_diff_cs, out float out_spec_cs)
{
    uint l_w24 = sload(l_buf, l_base, l_off + 24u);
    if ((l_w24 & 65536u) == 0u)
    {
        out_diff_cs = 1.0f;
        out_spec_cs = 1.0f;
        return;
    }

    uint l_w96 = sload(l_buf, l_base, l_off + 96u);
    uint frame_mod = frame_idx & 63u;
    float noise_cs = noise_tex.Load(int4(uint(pix_xf) & 63u, uint(pix_yf) & 63u, 0, 0)).x;
    float jt_cs = frac_clamped1(0.618034005f * float(frame_mod) + noise_cs);
    float fade_s = -0.00392156886f * float(l_w96 >> 24u) + 1.0f;

    float2 view_inv = asfloat(sload2(view_cbv, view_base, 76u));
    float2 px_center_uv = float2(mul_leg(view_inv.x, pix_xf), mul_leg(view_inv.y, pix_yf));

    float3 ray_l = l_dir_u;
    float3 ray_raw = l_to_pt;

    if ((l_w24 & 0xC0000000u) == 0x80000000u)
    {
        float h_len = l_up_half * 0.5f;
        float proj = clamp(dot(-l_to_pt, ray_l), -h_len, h_len);
        float3 adj = ray_l * proj + l_to_pt;
        float inv_a = rsqrt(dot(adj, adj));
        ray_raw = adj;
        ray_l = float3(mul_leg(adj.x, inv_a), mul_leg(adj.y, inv_a), mul_leg(adj.z, inv_a));
    }

    float half_jt = jt_cs * 0.5f + 0.5f;
    float cs_bias_off = asfloat(sload(view_cbv, view_base, 260u));
    float3 pos_step = pos_nrm_base * mul_leg(cs_bias_off, half_jt) + pos_v;

    bool use_sb = cas_en ? cond_1753 : (cond_ray_flag ? cond_1753 : cond_1796);
    float jt_b_val = use_sb ? (jt_cs * 0.005f + 0.005f) : jt_cs;
    float jt_a_val = use_sb ? sin_face_n : half_jt;

    float3 p_start = pos_step;
    if (use_sb)
        p_start = mul_leg(jt_a_val, jt_b_val) * nrm_w + pos_step;

    p_start += cs_bias_ao * nrm_w;

    float3 ray_n = ray_raw;
    float ray_n_sq = dot(ray_n, ray_n);
    float ray_n_len = sqrt(ray_n_sq);
    uint l_w84 = sload(l_buf, l_base, l_off + 84u);
    if (!cas_en)
        l_w84 = WaveReadLaneFirst(l_w84);
    float rad_f16 = f16tof32(l_w84 >> 17u);
    float d_clip = max(0.0f, ray_n_len - rad_f16);

    float2 cs_zs = asfloat(sload2(view_cbv, view_base, 276u));
    float z_scale = is_obj_ao ? 20.0f : 1.0f;
    float thresh_z = (z_scale * -cs_zs.y + cs_zs.x) * fade_s + mul_leg(cs_zs.y, z_scale);

    float cs_step_a = asfloat(sload(view_cbv, view_base, 240u));
    float step_len;
    if ((w4_sh & 261632u) == 261632u)
    {
        float cs_step_b = asfloat(sload(view_cbv, view_base, 244u));
        step_len = max(mul_leg(cs_step_a, view_z), cs_step_b);
    }
    else
    {
        float ramp = saturate(0.05f * (view_z - 10.0f));
        step_len = (4.5f * ramp + (1.5f - cs_step_a)) * fade_s + cs_step_a;
    }

    if (d_clip <= 0.0f)
    {
        out_diff_cs = 1.0f;
        out_spec_cs = 1.0f;
        return;
    }

    float inv_rn = rsqrt(ray_n_sq);
    float clamp_step = min(step_len, d_clip);
    float3 ray_unit = float3(mul_leg(ray_n.x, inv_rn), mul_leg(ray_n.y, inv_rn), mul_leg(ray_n.z, inv_rn));
    float3 p_end = ray_unit * clamp_step + p_start;

    float4 vp0 = asfloat(sload4(proj_cbv, proj_base, 352u));
    float4 vp1 = asfloat(sload4(proj_cbv, proj_base, 368u));
    float4 vp2 = asfloat(sload4(proj_cbv, proj_base, 384u));
    float4 vp3 = asfloat(sload4(proj_cbv, proj_base, 400u));

    float clip_s_z = vp0.z * p_start.x + vp1.z * p_start.y + vp2.z * p_start.z + vp3.z;
    float clip_s_w = vp0.w * p_start.x + vp1.w * p_start.y + vp2.w * p_start.z + vp3.w;

    float clip_e_x = vp0.x * p_end.x + vp1.x * p_end.y + vp2.x * p_end.z + vp3.x;
    float clip_e_y = vp0.y * p_end.x + vp1.y * p_end.y + vp2.y * p_end.z + vp3.y;
    float clip_e_z = vp0.z * p_end.x + vp1.z * p_end.y + vp2.z * p_end.z + vp3.z;
    float clip_e_w = vp0.w * p_end.x + vp1.w * p_end.y + vp2.w * p_end.z + vp3.w;

    float inv_ws = rcp(clip_s_w);
    float inv_we = rcp(clip_e_w);

    float2 scr_dims = asfloat(sload2(view_cbv, view_base, 68u));
    float2 d_uv = float2((clip_e_x + clip_e_w) * 0.5f * inv_we - px_center_uv.x,
                         (-clip_e_y + clip_e_w) * 0.5f * inv_we - px_center_uv.y);

    float dz_start = mul_leg(clip_s_z, inv_ws);
    float dz_end   = mul_leg(clip_e_z, inv_we);
    float dz_total = dz_end - dz_start;

    float2 step_px = float2(mul_leg(scr_dims.x, d_uv.x * 0.03125f),
                            mul_leg(scr_dims.y, d_uv.y * 0.03125f));
    float inv_st_px = rsqrt(dot(step_px, step_px));
    float2 uv_base = float2(d_uv.x * 0.03125f * inv_st_px + px_center_uv.x,
                            d_uv.y * 0.03125f * inv_st_px + px_center_uv.y);

    float z_0 = (0.03125f * dz_total) * inv_st_px + dz_start;
    float dz_rem = dz_end - z_0;
    float tol_base = max(abs(dz_rem), mul_leg(z_0 - dz_rem, thresh_z));

    uint fp1 = (frame_idx + 1u) & 63u;
    float h0 = frac_clamped1((0.0671105608f * (5.58823776f * float(fp1) + pix_xf)) +
                             (0.00583714992f * (5.58823776f * float(fp1) + pix_yf)));
    float jt_spec = frac_clamped1(52.9829178f * h0);
    float jt_diff = frac_clamped1(jt_spec + 0.618034005f);

    float ja = cas_en ? jt_spec : jt_diff;
    float jb = cas_en ? jt_diff : jt_spec;

    bool any_wave_1722 = WaveActiveAnyTrue(cond_wave_1722) && cond_lit;
    uint cs_slot_raw = any_wave_1722 ? cs_srv_w : cs_srv_z;
    uint cs_slot = min((WaveReadLaneFirst(cs_slot_raw) << 5u) >> 5u, VIEW_TITLE_LIMIT);
    Texture2D<float4> cs_depth_tex = ResourceDescriptorHeap[NonUniformResourceIndex(cs_slot)];

    float2 cs_252 = asfloat(sload2(view_cbv, view_base, 252u));
    float hit_w  = cs_252.x;
    float fade_k = cs_252.y;
    float miss_w = asfloat(sload(view_cbv, view_base, 272u));

    float vis_a = 1.0f;
    float vis_b = 1.0f;
    float2 cur_uv = uv_base;
    float cur_z = z_0;

    [unroll]
    for (uint s = 0u; s < 6u; ++s)
    {
        float w = CS_STEPS[s];
        float2 uv_a = cur_uv + (w * ja) * d_uv;
        float2 uv_b = cur_uv + (w * jb) * d_uv;
        float d_a = cs_depth_tex.SampleLevel(s3, uv_a, 0.0f).x;
        float d_b = cs_depth_tex.SampleLevel(s3, uv_b, 0.0f).x;

        float tol = w * tol_base;
        float z_a = cur_z + (w * ja) * dz_total;
        float z_b = cur_z + (w * jb) * dz_total;

        bool hit_a = (abs((z_a + tol) - abs(d_a)) < tol) && cond_lit;
        bool hit_b = (abs((z_b + tol) - abs(d_b)) < tol) && cond_lit;
        float fac_a = hit_a ? (1.0f - ((d_a < 0.0f && cond_lit) ? hit_w : miss_w)) : 1.0f;
        float fac_b = hit_b ? (1.0f - ((d_b < 0.0f && cond_lit) ? hit_w : miss_w)) : 1.0f;

        vis_a = mul_leg(vis_a, fac_a);
        vis_b = mul_leg(vis_b, fac_b);

        cur_uv += w * d_uv;
        cur_z  += w * dz_total;
    }

    float slope_fade  = saturate(20.0f * max(0.0f, dot(nrm_w, ray_unit)));
    float shadow_fade = saturate(mul_leg(fade_k, view_z));
    float dist_ramp   = saturate(13.333333f * max(0.0f, d_clip));

    float ma = (vis_a - 1.0f) * slope_fade + 1.0f;
    float fa = saturate(shadow_fade * (vis_a - ma) + ma);
    float ra = (fa - 1.0f) * dist_ramp + 1.0f;

    float mb = (vis_b - 1.0f) * slope_fade + 1.0f;
    float fb = saturate(shadow_fade * (vis_b - mb) + mb);
    float rb = (fb - 1.0f) * dist_ramp + 1.0f;

    out_spec_cs = cas_en ? rb : ra;
    out_diff_cs = cas_en ? ra : rb;
}


[WaveSize(32)]
[numthreads(32, 1, 1)]
void main(uint3 gid : SV_GroupID)
{
    uint lane = WaveGetLaneIndex();
    uint lx = lane & 3u;
    uint ly = (lane >> 2u) & 7u;

    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;

    uint half_x = (gid.x << 2u) + lx;
    uint y = (gid.y << 3u) + ly;

    // Early tile-mask cull
    uint tile_mask_slot = min(table_entry(t1_base, 20u), VIEW_TITLE_LIMIT);
    Texture2D<float4> tile_mask_tex = ResourceDescriptorHeap[NonUniformResourceIndex(tile_mask_slot)];
    if ((asuint(tile_mask_tex.Load(int3(half_x >> 3u, y >> 4u, 0)).x) & 64u) != 0u)
        return;

    // Frame parity & checkerboard x coordinate
    uint t0_96_e = table_entry(t0_base, 96u);
    ByteAddressBuffer t0_96_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t0_96_e))];
    uint t0_96_base = raw_base_addr(t0_96_e);
    uint frame_idx = sload(t0_96_buf, t0_96_base, 1520u);
    uint checker = (frame_idx + y) & 1u;
    uint x = (half_x << 1u) | checker;

    // Light tile bitmask range
    uint light_tile_slot = min(table_entry(t1_base, 24u), VIEW_TITLE_LIMIT);
    Texture2DArray<float4> light_tile_tex = ResourceDescriptorHeap[NonUniformResourceIndex(light_tile_slot)];
    uint light_range = WaveReadLaneFirst(asuint(light_tile_tex.Load(int4(gid.x, gid.y, 0, 0)).x));
    if (light_range == 0xFFFFFFFFu)
        return;

    uint start_word = light_range & 0xFFFFu;
    uint end_word   = light_range >> 16u;

    // View CBV screen dimensions & early bounds cull
    uint view_e = table_entry(t1_base, 16u);
    ByteAddressBuffer view_cbv = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(view_e))];
    uint view_base = raw_base_addr(view_e);
    float4 view_dims4 = asfloat(sload4(view_cbv, view_base, 68u));
    if (float(x) >= view_dims4.x || float(y) >= view_dims4.y)
        return;

    float pix_xf = float(x) + 0.5f;
    float pix_yf = float(y) + 0.5f;

    // Hoisted CBV 712 globals
    uint cbv712_e = table_entry(t0_base, 712u);
    ByteAddressBuffer cbv712 = ResourceDescriptorHeap[NonUniformResourceIndex(cbv_slot(cbv712_e))];
    uint cbv712_base = cbv_base_addr(cbv712_e);
    uint g_flags = sload4(cbv712, cbv712_base, 128u).z;
    bool g_flag2_off = (g_flags & 1u) == 0u;

    uint4  cbv712_80  = sload4(cbv712, cbv712_base, 80u);
    float4 cbv712_112 = asfloat(sload4(cbv712, cbv712_base, 112u));
    uint4  cbv712_144 = sload4(cbv712, cbv712_base, 144u);
    uint4  cbv712_160 = sload4(cbv712, cbv712_base, 160u);
    uint4  cbv712_528 = sload4(cbv712, cbv712_base, 528u);

    uint atlas_stride = cbv712_80.x;
    uint max_tiles    = cbv712_80.y;
    uint cas_thresh   = cbv712_80.z;
    float min_res_f   = cbv712_112.z;
    float inv_res_span = rcp(cbv712_112.w - min_res_f);

    // Compute primary view-space ray & depth
    float4 proj_c0 = asfloat(sload4(view_cbv, view_base, 8u));
    float4 proj_c1 = asfloat(sload4(view_cbv, view_base, 24u));
    float3 proj_c2 = asfloat(sload3(view_cbv, view_base, 40u));

    float2 ndc_xy = float2(pix_xf * 2.0f * view_dims4.z - 1.0f,
                           -pix_yf * 2.0f * view_dims4.w + 1.0f);
    float3 ray_dir = float3(
        ndc_xy.x * proj_c0.z + ndc_xy.y * proj_c0.w + proj_c1.x,
        ndc_xy.x * proj_c1.y + ndc_xy.y * proj_c1.z + proj_c1.w,
        ndc_xy.x * proj_c2.x + ndc_xy.y * proj_c2.y + proj_c2.z
    );

    uint2 depth_pair = table_entry2(t0_base, 496u);
    Texture2D<float4> depth_tex   = ResourceDescriptorHeap[NonUniformResourceIndex(min(depth_pair.x, VIEW_TITLE_LIMIT))];
    Texture2D<float4> gbuf_a_tex  = ResourceDescriptorHeap[NonUniformResourceIndex(min(depth_pair.y, VIEW_TITLE_LIMIT))];

    float depth_raw = asfloat(asuint(depth_tex.Load(int3(x, y, 0)).x) & 0x7FFFFFFFu);
    float depth_den = (proj_c0.y + 1.0f) - depth_raw;
    float view_z = proj_c0.x / depth_den;
    float3 pos_v = view_z * ray_dir;

    // Neighbor screen-space depth for geometric face normal
    int max_x = int(view_dims4.x - 1.0f);
    int max_y = int(view_dims4.y - 1.0f);
    int step_x = (float(x) == view_dims4.x - 1.0f) ? -1 : 1;
    int step_y = (float(y) == view_dims4.y - 1.0f) ? -1 : 1;
    int nx = clamp(int(x) + step_x, 0, max_x);
    int ny = clamp(int(y) + step_y, 0, max_y);

    float d_nx = abs(depth_tex.Load(int3(nx, int(y), 0)).x);
    float d_ny = abs(depth_tex.Load(int3(int(x), ny, 0)).x);
    float vz_nx = proj_c0.x / ((proj_c0.y + 1.0f) - d_nx);
    float vz_ny = proj_c0.x / ((proj_c0.y + 1.0f) - d_ny);

    float2 ndc_dx = float2(float(step_x) * 2.0f * view_dims4.z + ndc_xy.x, ndc_xy.y);
    float2 ndc_dy = float2(ndc_xy.x, -float(step_y) * 2.0f * view_dims4.w + ndc_xy.y);
    float3 p_nx = vz_nx * float3(ndc_dx.x * proj_c0.z + ndc_dx.y * proj_c0.w + proj_c1.x,
                                 ndc_dx.x * proj_c1.y + ndc_dx.y * proj_c1.z + proj_c1.w,
                                 ndc_dx.x * proj_c2.x + ndc_dx.y * proj_c2.y + proj_c2.z);
    float3 p_ny = vz_ny * float3(ndc_dy.x * proj_c0.z + ndc_dy.y * proj_c0.w + proj_c1.x,
                                 ndc_dy.x * proj_c1.y + ndc_dy.y * proj_c1.z + proj_c1.w,
                                 ndc_dy.x * proj_c2.x + ndc_dy.y * proj_c2.y + proj_c2.z);
    float3 dp_x = p_nx - pos_v;
    float3 dp_y = p_ny - pos_v;
    float3 face_n_raw = cross(dp_y, dp_x);
    if (step_x != step_y)
        face_n_raw = -face_n_raw;
    float3 face_n = normalize(face_n_raw);

    // G-Buffer fetches
    Texture2D<float4> gbuf_216 = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 216u), VIEW_TITLE_LIMIT))];
    Texture2D<float4> gbuf_292 = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 292u), VIEW_TITLE_LIMIT))];
    Texture2D<float4> gbuf_584 = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 584u), VIEW_TITLE_LIMIT))];
    Texture2D<float4> gbuf_376 = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 376u), VIEW_TITLE_LIMIT))];
    Texture2D<float4> gbuf_632 = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 632u), VIEW_TITLE_LIMIT))];

    float  g216_y   = gbuf_216.Load(int3(x, y, 0)).y;
    float  g292_w   = gbuf_292.Load(int3(x, y, 0)).w;
    float3 g584_yzw = gbuf_584.Load(int3(x, y, 0)).yzw;
    float3 g376_yzw = gbuf_376.Load(int3(x, y, 0)).yzw;
    float4 g496b    = gbuf_a_tex.Load(int3(x, y, 0));
    float4 g632     = gbuf_632.Load(int3(x, y, 0));

    uint  g216_u = asuint(g216_y);
    uint  g292_u = uint(255.0f * g292_w);
    uint  mat_id = g292_u & 31u;
    bool  g292_bit7 = ((g292_u >> 7u) & 1u) == 1u;
    uint  mat_ao_idx = (uint(255.0f * g496b.w) << 8u) | uint(255.0f * g496b.z);

    uint mat_flags = 0u;
    if (mat_id < 24u)      mat_flags = MAT_FLAGS_LUT[mat_id];
    else if (mat_id == 24u) mat_flags = 32832u;
    else if (mat_id == 25u) mat_flags = 33280u;
    else if (mat_id == 26u) mat_flags = 135168u;
    else if (mat_id == 27u) mat_flags = 135184u;

    float3 g_norm = decode_oct12(g584_yzw.x, g584_yzw.y, g584_yzw.z);
    float  bias_scale = asfloat(sload(t0_96_buf, t0_96_base, 308u));
    float  g_norm_bias = mul_leg(bias_scale, (g496b.x * 5.75904179f - 2.87952089f) * abs(g496b.x * 2.0f - 1.0f));
    float  sss_w = 1.0f - g496b.y;

    float  ao_param = g376_yzw.z;
    float  out_ao_bias = g_norm_bias;
    float3 out_norm = g_norm;
    float  out_sss = sss_w;
    float  out_coat_w = 0.0f;
    float3 coat_norm_out = float3(0.0f, 1.0f, 0.0f);
    uint   eff_mat_flags = mat_flags;
    float  eff_ao_mask = ao_param;

    if ((mat_flags & 128u) == 0u)
    {
        if ((mat_flags & 9216u) == 0u)
        {
            uint mf = mat_flags;
            float cm = 0.0f;
            if ((mf & 5u) == 5u || (mf & 32769u) == 32769u || (mf & 3u) == 3u || (mf & 4097u) == 4097u)
            {
                cm = 0.0f;
            }
            else if ((mf & 12u) == 12u)
            {
                cm = ao_param;
                if (ao_param > 0.0f) eff_mat_flags = mf | 16u;
            }
            else if ((mf & 10u) == 10u)
            {
                cm = ao_param;
                if (ao_param > 0.0f) eff_mat_flags = mf | 16u;
            }
            else if ((mf & 32832u) == 32832u)
            {
                cm = 0.0f;
            }
            else if ((mf & 4096u) != 0u)
            {
                if ((mf & 16u) != 0u && (mf & 131072u) != 0u)
                    cm = 0.0666666701f * float((uint(255.0f * ao_param) >> 4u) & 15u);
                else
                    cm = float(mf & 16u);
            }
            else if ((mf & 16u) != 0u)
            {
                cm = (mat_id == 27u || (mf & 131072u) != 0u)
                    ? (0.0666666701f * float((uint(255.0f * ao_param) >> 4u) & 15u))
                    : ao_param;
            }
            else if ((mf & 16896u) == 0u && (mf & 1u) == 0u && mf != 0u && ao_param > 0.0f)
            {
                cm = ao_param;
                eff_mat_flags = mf | 16u;
            }
            eff_ao_mask = cm;
        }
        else
        {
            uint bit_idx = uint(view_dims4.x * float(y) + float(x));
            uint mask_slot = min(table_entry(t0_base, 52u), VIEW_TITLE_LIMIT);
            Buffer<uint> mask_buf = ResourceDescriptorHeap[NonUniformResourceIndex(mask_slot)];
            uint bit_val = mask_buf[min(bit_idx >> 5u, MAX_ELEMENT)] & (1u << (bit_idx & 31u));

            Texture2D<float4> coat_tex = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 436u), VIEW_TITLE_LIMIT))];
            float4 coat_s = coat_tex.Load(int3(x, y, 0));
            float3 n_coat = decode_oct12(coat_s.x, coat_s.y, coat_s.z);
            float  coat_rough = 1.0f - coat_s.w;

            float  detail_bias = 0.0f;
            float  detail_sss = sss_w;
            float3 detail_norm = g_norm;
            float3 base_n = g_norm;
            uint   detail_mf = mat_flags;
            float  detail_ao = ao_param;
            uint   coat_flag_u = 0u;

            if ((mat_flags & 8192u) == 0u)
            {
                detail_bias = 0.0f;
                detail_sss = 1.0f - ao_param;
                detail_norm = g_norm;
                base_n = g_norm;
                detail_mf = mat_flags;
                detail_ao = 0.0f;

                if (((mat_flags >> 10u) & 1u) == 1u)
                {
                    uint c0_u = uint(255.0f * g496b.x);
                    uint c1_u = uint(255.0f * g632.y);
                    uint c2_u = uint(255.0f * g632.x);
                    uint lut_idx = (((c1_u << 8u) & 1792u) | c2_u);
                    coat_flag_u = (c0_u >> 6u) & 1u;
                    if (lut_idx != 2047u)
                    {
                        uint t696_e = table_entry(t0_base, 696u);
                        ByteAddressBuffer t696_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t696_e))];
                        uint t696_base = raw_base_addr(t696_e);
                        uint t124_e = table_entry(t0_base, 124u);
                        ByteAddressBuffer t124_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t124_e))];
                        uint t124_base = raw_base_addr(t124_e);

                        float3 va = asfloat(sload3(t124_buf, t124_base, lut_idx * 32u));
                        float3 vb = asfloat(sload3(t124_buf, t124_base, lut_idx * 32u + 12u));
                        float3 vo = normalize(vb - dot(va, vb) * va);
                        float3 vt = normalize(cross(vo, va));
                        float3 nb = g_norm;

                        if (g632.z < 1.0f)
                        {
                            float2 uv_p = asfloat(sload2(t696_buf, t696_base, 56u));
                            Texture2D<float4> lut_tex = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 184u), VIEW_TITLE_LIMIT))];
                            float2 ls = lut_tex.SampleLevel(s0, uv_p.y * g376_yzw.xy, 0.0f).xy * 2.0f - 1.0f;
                            nb = normalize((ls.x * va + ls.y * vt) * uv_p.x + (1.0f - g632.z) * g_norm);
                        }

                        float3 n_mid = normalize(n_coat - nb);
                        detail_norm = normalize((n_coat - nb) * coat_rough + nb);
                        detail_mf = mat_flags | 1u;
                        base_n = g_norm;

                        if ((c1_u & 8u) == 0u && g632.z > 0.0196078438f)
                        {
                            float2 dxy = g376_yzw.xy * 2.0f - 1.0f;
                            float3 cp = asfloat(sload3(t696_buf, t696_base, 80u));
                            float pw = exp2(cp.z * log2(saturate(cp.x * length(dxy))));
                            float3 d_dir = normalize(dxy.x * vt + dxy.y * vo);
                            float3 n_rot = normalize(va + (1.0f - pw) * cp.y * (-d_dir - va));
                            base_n = normalize((n_rot - g_norm) * g632.z + g_norm);
                            detail_mf = mat_flags | 2053u;
                            detail_ao = ao_param;
                        }
                    }
                }
                else
                {
                    detail_bias = g_norm_bias;
                    detail_sss = sss_w;
                    detail_norm = n_coat;
                    base_n = g_norm;
                    detail_mf = mat_flags;
                    detail_ao = 0.0f;
                }
            }
            else
            {
                detail_bias = g_norm_bias;
                detail_sss = sss_w;
                detail_norm = n_coat;
                base_n = float3(0.0f, 0.0f, 0.0f);
                coat_flag_u = uint(g_norm.x); // only when %1358 triggers below
                detail_mf = 0u; // overwritten below
                detail_ao = 0.0f;
            }

            if ((mat_flags & 8192u) == 0u)
            {
                bool bit_or_1024 = ((detail_mf & 1024u) != 0u) || (bit_val != 0u);
                if (bit_or_1024)
                {
                    out_sss = ((detail_mf & 1024u) != 0u) ? (1.0f - ao_param) : detail_sss;
                    if (coat_flag_u != 0u)
                        base_n = normalize((detail_norm - base_n) * detail_ao + base_n);
                }
                out_ao_bias = detail_bias;
                out_norm = base_n;
                eff_ao_mask = bit_val != 0u ? g632.w : g_norm.z;
                eff_mat_flags = detail_mf;
            }
            else
            {
                bool is_coat_flag = (asuint(n_coat.x) != 0u) && (((uint(255.0f * g632.x) & 128u) != 0u) || (bit_val != 0u));
                out_ao_bias = g_norm_bias;
                out_norm = is_coat_flag ? normalize((n_coat - g_norm) * ao_param + g_norm) : g_norm;
                out_sss = sss_w;
                eff_ao_mask = (bit_val != 0u) ? g632.w : n_coat.z;
                eff_mat_flags = mat_flags;
            }
        }
        coat_norm_out = float3(0.0f, 1.0f, 0.0f);
        out_coat_w = 0.0f;
    }
    else
    {
        coat_norm_out = decode_oct_f32(g632.z, g632.w);
        out_coat_w = ao_param;
    }

    if (start_word > end_word)
        return;

    // BB 1482: checkerboard disocclusion, neighbor wave masks, and light/shadow prep
    float nbr_vz_r = WaveReadLaneAt(view_z, (lane & ~3u) | (lx ^ 1u));
    float nbr_vz_2 = WaveReadLaneAt(view_z, (lane & ~3u) | (lx ^ 2u));
    float nbr_vz_3 = WaveReadLaneAt(view_z, (lane & ~3u) | (lx ^ 3u));

    int nbr_x = (int(x) + 1) - int(checker << 1u);
    Texture2D<float4> nbr_depth_tex = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t0_base, 440u), VIEW_TITLE_LIMIT))];
    float nbr_d_sample = nbr_depth_tex.Load(int3(nbr_x, int(y), 0)).x;
    float inv_nbr_z = rcp((proj_c0.y + 1.0f) - nbr_d_sample);

    float inv_vz = rcp(view_z);
    float d0 = abs(1.0f - mul_leg(view_z, inv_nbr_z));
    float d1 = abs(1.0f - mul_leg(view_z, rcp(nbr_vz_r)));
    float d2 = abs(1.0f - mul_leg(view_z, rcp(nbr_vz_2)));
    float d3 = abs(1.0f - mul_leg(view_z, rcp(nbr_vz_3)));
    float min_d123 = min(min(d1, d2), d3);

    bool use_sss_blend = ((eff_mat_flags & 160u) != 0u) && ((eff_mat_flags & 1024u) == 0u || out_sss < 1.0f);
    uint eff_mf_clean = ((eff_mat_flags & 1024u) != 0u && out_sss < 1.0f) ? (eff_mat_flags & 522239u) : eff_mat_flags;
    if ((eff_mat_flags & 160u) == 0u)
    {
        eff_ao_mask = (((eff_mat_flags >> 4u) & 1u) == 1u) ? saturate(mul_leg(out_sss, eff_ao_mask)) : 0.0f;
    }

    uint g_coat_type = g216_u & 3u;
    bool is_cloth_or_skin = (g_coat_type == 0u) || ((g216_u & 7u) == 2u);
    float pos_nrm_scale = is_cloth_or_skin ? 1.0f : 0.25f;
    float3 pos_nrm_base = (view_z * pos_nrm_scale) * out_norm;

    bool cond_wave_1722 = ((g216_u & 7u) == 4u) && (view_z > 75.0f || g292_bit7);
    bool cond_1753 = (g_coat_type == 1u);
    if ((eff_mf_clean & 3104u) != 0u && eff_ao_mask > 0.0f && (g216_u & 7u) != 5u)
        cond_1753 = true;

    bool has_sub_sh = ((eff_mf_clean & 512u) != 0u || ((eff_mf_clean >> 7u) & 1u) != 0u ||
                       ((eff_mf_clean >> 4u) & 1u) != 0u || ((eff_mf_clean >> 10u) & 1u) != 0u);
    bool cond_1668 = has_sub_sh;
    bool cond_1739 = (((eff_mf_clean >> 4u) & 1u) == 1u) && ((g216_u & 6u) != 2u) && (g_coat_type != 1u);
    bool cond_1740 = has_sub_sh && cond_1739;
    bool cond_1796 = has_sub_sh && cond_1753;
    bool cond_1661 = ((eff_mf_clean >> 7u) & 1u) == 1u;
    float cs_slope_extra = cond_wave_1722 ? 0.155f : 0.0f;

    bool use_4bit = has_sub_sh && (min_d123 < d0);
    bool use_4bit_check2 = has_sub_sh && (d0 > 0.025f && min_d123 < d0) && (abs(1.0f - mul_leg(view_z, rcp(nbr_vz_3))) != min_d123);
    bool disoccl_flag = (has_sub_sh && d0 > 0.025f && min_d123 < d0 && min_d123 == d2 && min_d123 != d3);

    float sin_face_n = saturate(sqrt(1.0f - dot(face_n, out_norm) * dot(face_n, out_norm)));
    bool  is_obj_ao  = (((eff_mf_clean >> 10u) & 1u) == 1u);

    // Preload AO bias per material if applicable (BB 2440 / BB 8849 / BB 9630)
    float cs_bias_ao = 0.0f;
    if (mat_ao_idx != 65535u)
    {
        uint t168_e = table_entry(t0_base, 168u);
        ByteAddressBuffer t168_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t168_e))];
        uint t168_word = sload(t168_buf, raw_base_addr(t168_e), mat_ao_idx * 48u + 12u);
        uint t28_e = table_entry(t0_base, 28u);
        ByteAddressBuffer t28_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t28_e))];
        uint t28_word = sload(t28_buf, raw_base_addr(t28_e), (t168_word >> 16u) * 32u + 24u);
        cs_bias_ao = 0.00392156886f * float(t28_word >> 24u);
    }

    // 3x3 Wave32 neighbor lanes and masks for packed 4-bit output
    uint lx_p1 = min(lx + 1u, 3u), lx_m1 = (lx > 0u) ? (lx - 1u) : 0u;
    uint ly_p1 = min(ly + 1u, 7u), ly_m1 = (ly > 0u) ? (ly - 1u) : 0u;
    uint nbr_lanes[8] = {
        (ly << 2u) | lx_p1, (ly << 2u) | lx_m1, (ly_p1 << 2u) | lx, (ly_p1 << 2u) | lx_p1,
        (ly_p1 << 2u) | lx_m1, (ly_m1 << 2u) | lx, (ly_m1 << 2u) | lx_p1, (ly_m1 << 2u) | lx_m1
    };
    uint lane_low_mask = (1u << lane) - 1u;

    // Hoist denoiser/output descriptors
    uint t0_0_e   = table_entry(t0_base, 0u);
    ByteAddressBuffer l_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(t0_0_e))];
    uint l_base = raw_base_addr(t0_0_e);

    uint sh_e = table_entry(t0_base, 108u);
    ByteAddressBuffer sh_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(sh_e))];
    uint sh_base = raw_base_addr(sh_e);

    uint sh_cam_e = table_entry(t0_base, 88u);
    ByteAddressBuffer sh_cam_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(sh_cam_e))];
    uint sh_cam_base = raw_base_addr(sh_cam_e);

    uint noise_slot = min(table_entry(t0_base, 548u), VIEW_TITLE_LIMIT);
    Texture2DArray<float4> noise_tex = ResourceDescriptorHeap[NonUniformResourceIndex(noise_slot)];

    uint cls_lut_e = table_entry(t1_base, 12u);
    ByteAddressBuffer cls_lut_buf = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(cls_lut_e))];
    uint cls_lut_base = raw_base_addr(cls_lut_e);

    uint cnt_e = table_entry(t1_base, 28u);
    RWByteAddressBuffer cnt_uav = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(cnt_e))];
    uint cnt_base = raw_base_addr(cnt_e);
    Buffer<float> cnt_buf_f = ResourceDescriptorHeap[NonUniformResourceIndex(min(cnt_e, VIEW_TITLE_LIMIT))];

    uint tl_e = table_entry(t1_base, 32u);
    RWByteAddressBuffer tile_list_uav = ResourceDescriptorHeap[NonUniformResourceIndex(raw_slot(tl_e))];
    uint tl_base = raw_base_addr(tl_e);

    RWTexture2D<float4> tile_mask_uav = ResourceDescriptorHeap[NonUniformResourceIndex(min(table_entry(t1_base, 56u), VIEW_TITLE_LIMIT))];
    uint2 out_slots = table_entry2(t1_base, 48u);
    RWTexture2D<float4> out_tex_a = ResourceDescriptorHeap[NonUniformResourceIndex(min(out_slots.x, VIEW_TITLE_LIMIT))];
    RWTexture2D<float4> out_tex_b = ResourceDescriptorHeap[NonUniformResourceIndex(min(out_slots.y, VIEW_TITLE_LIMIT))];

    uint cs_srv_z = cbv712_528.z;
    uint cs_srv_w = cbv712_528.w;
    uint inv_atlas_mul = uint(4294966784.0f / float(atlas_stride));
    uint stride_out = g_flag2_off ? 4u : 8u;
    float denoiser_scale = g292_bit7 ? 15.0f : 255.0f;
    uint tile_xy_packed = (gid.y << 16u) | gid.x;

    // Light word & active bit loop (BB 1900..10790)
    for (uint word_idx = start_word; word_idx <= end_word; ++word_idx)
    {
        uint mask = WaveReadLaneFirst(asuint(light_tile_tex.Load(int4(gid.x, gid.y, word_idx + 1u, 0)).x));
        while (mask != 0u)
        {
            uint bit = firstbitlow(mask);
            mask ^= (1u << bit);
            uint light_slot = (word_idx << 5u) + bit;
            uint l_off = light_slot * 512u;

            uint l_w84_u = WaveReadLaneFirst(sload(l_buf, l_base, l_off + 84u));
            if ((l_w84_u & 511u) == 511u)
                continue;

            // Load light parameters & compute attenuation (BB 1947..2502)
            float3 l_pos = asfloat(sload3(l_buf, l_base, l_off + 0u));
            uint   l_w12 = sload(l_buf, l_base, l_off + 12u);
            uint   l_w16 = sload(l_buf, l_base, l_off + 16u);
            uint2  l_w20_24 = sload2(l_buf, l_base, l_off + 20u);
            uint   l_w20 = l_w20_24.x;
            uint   l_w24 = l_w20_24.y;
            uint   l_w28 = sload(l_buf, l_base, l_off + 28u);
            uint   l_w44 = sload(l_buf, l_base, l_off + 44u);
            float  l_w56 = asfloat(sload(l_buf, l_base, l_off + 56u));
            uint   l_w60 = sload(l_buf, l_base, l_off + 60u);

            float3 l_dir_raw = float3(
                f16tof32(l_w20 & 65535u),
                f16tof32(l_w20 >> 16u),
                f16tof32(l_w24 & 65535u)
            );
            float3 l_dir_u = normalize(l_dir_raw);

            float3 l_to_pt = l_pos - pos_v;
            float  dist_sq = dot(l_to_pt, l_to_pt);
            float  inv_dist = rsqrt(dist_sq);

            float  l_up_half = asfloat(WaveReadLaneFirst(asuint(f16tof32(l_w44 >> 16u))));
            float  spec_rad  = f16tof32(l_w44 & 65535u);
            float  rad_v_sq  = spec_rad * spec_rad;

            // Clip planes pass 1 (BB 2074)
            float  dist_atten = 1.0f;
            uint   l_clip_cnt = l_w60 >> 24u;
            for (uint cp1 = 0u; cp1 < l_clip_cnt; ++cp1)
            {
                float4 pl = asfloat(sload4(l_buf, l_base, l_off + (cp1 * 32u + 160u)));
                float  s = saturate(dot(pl.xyz, -pos_v) + pl.w);
                dist_atten = mul_leg(dist_atten, s * s);
            }

            uint l_type = l_w24 >> 30u;
            if (((l_w24 >> 27u) & 1u) == 1u)
                dist_atten = 1.0f - dist_atten;

            uint l_w140 = sload(l_buf, l_base, l_off + 140u);
            if (l_w60 >= 16777216u && dist_atten < 1.0f && ((l_w140 >> 2u) & 1u) != 0u)
            {
                for (uint cp2 = 0u; cp2 < l_clip_cnt; ++cp2)
                {
                    float4 pl = asfloat(sload4(l_buf, l_base, l_off + (cp2 * 32u + 144u)));
                    if (dot(pl.xyz, l_to_pt) + pl.w >= 0.0f && !cond_1668)
                        continue;
                    float nd = saturate(mul_leg(dot(normalize(pl.xyz), out_norm) - min_res_f, inv_res_span));
                    dist_atten = mul_leg(dist_atten, nd * nd * (-2.0f * nd + 3.0f));
                }
            }

            float atten = 0.0f;
            float bias_off_l = spec_rad;

            if (l_type == 1u)
            {
                // Spot / capsule light (BB 2238)
                float spot_cos = -dot(l_dir_u, l_to_pt);
                float3 perp = -l_to_pt - spot_cos * l_dir_u;
                float  perp_len = sqrt(dot(perp, perp));
                float  s_fall = saturate(dist_sq * f16tof32(l_w60 & 65535u) + l_w56);
                float  pt_cos = saturate(-inv_dist * dot(l_dir_u, l_to_pt));

                uint   l_w68 = sload(l_buf, l_base, l_off + 68u);
                uint   l_w92 = sload(l_buf, l_base, l_off + 92u);
                float  d_atten = saturate(1.0f - f16tof32(l_w12 & 65535u) * dist_sq);

                float  cone_t = saturate((pt_cos * f16tof32(l_w28 & 65535u)) + f16tof32(l_w28 >> 16u));
                float  cone_s = (cone_t * cone_t * cone_t * cone_t) * (-2.0f * cone_t * cone_t + 3.0f) + (cone_t - cone_t * cone_t);

                float  plane_cos = saturate(max(0.0f, spot_cos - f16tof32(l_w92 >> 16u)) * f16tof32(l_w92 & 65535u));
                float  plane_s = (plane_cos * plane_cos) * (-2.0f * plane_cos + 3.0f) *
                                 (f16tof32(l_w68 & 65535u) - f16tof32(l_w68 >> 16u)) + f16tof32(l_w68 >> 16u);
                float  cap_t = saturate(plane_s * perp_len);
                float  cap_s = 1.0f - (cap_t * cap_t) * (-2.0f * cap_t + 3.0f);

                atten = (((d_atten * d_atten * dist_atten) * s_fall) * cone_t) * cone_s * cap_s;
            }
            else if (l_type == 0u)
            {
                // Point light (BB 2362)
                float s_fall = saturate(dist_sq * f16tof32(l_w60 & 65535u) + l_w56);
                float d_atten = saturate(1.0f - f16tof32(l_w12 & 65535u) * dist_sq);
                atten = ((d_atten * d_atten) * dist_atten) * s_fall;
            }
            else if (l_type == 2u)
            {
                // Tube / line light (BB 2383)
                float  half_u = 0.5f * l_up_half;
                float3 d_tube = f16tof32(l_w44 >> 16u) * l_dir_u;
                bias_off_l = half_u + spec_rad;
                float3 tube_pt = l_pos - half_u * d_tube;
                float  t_proj = saturate(dot(pos_v - tube_pt, d_tube) / dot(d_tube, d_tube));
                float3 p_seg = t_proj * d_tube + (tube_pt - pos_v);
                float  d_seg_sq = dot(p_seg, p_seg);
                float  s_fall = saturate(f16tof32(l_w60 & 65535u) * d_seg_sq + l_w56);
                float  d_atten = saturate(1.0f - f16tof32(l_w24 >> 16u) * d_seg_sq);
                atten = ((d_atten * d_atten) * dist_atten) * s_fall;
            }
            else
            {
                // Area / disc light (BB 2440)
                bias_off_l = sqrt(l_up_half * l_up_half + rad_v_sq);
                float s_fall = saturate(dist_sq * f16tof32(l_w60 & 65535u) + l_w56);
                float d_atten = saturate(1.0f - f16tof32(l_w12 & 65535u) * dist_sq);
                atten = ((d_atten * d_atten) * dist_atten) * s_fall;
            }

            float final_atten = mul_leg(atten, 1.0f);
            float n_dot_l = dot(out_norm, l_to_pt);
            bool cond_pos = final_atten > 0.0f;
            bool cond_n_dot = n_dot_l > -bias_off_l;
            bool cond_lit = cond_pos && (cond_n_dot || cond_1668);
            bool cond_ray_flag = cond_n_dot;

            float vis_diff = 0.0f;
            float vis_spec = 0.0f;
            uint  shadow_skip_u = 0u;

            if (cond_lit)
            {
                uint sh_idx = (l_w16 >> 9u) & 511u;
                uint sh_off = sh_idx * 136u;
                uint cas0_hdr = sload(sh_buf, sh_base, sh_off + 0u);

                // Compute jitter vectors for shadow cascades & noise once per light
                float jitter_cos = 1.0f;
                float jitter_sin = 0.0f;
                float jt_rand = 0.0f;
                {
                    uint frame_m = frame_idx & 63u;
                    float rnd0 = noise_tex.Load(int4(uint(pix_xf) & 63u, uint(pix_yf) & 63u, 0, 0)).x;
                    float rnd1 = noise_tex.Load(int4(uint(pix_xf) & 63u, uint(pix_yf) & 63u, 1, 0)).x;
                    compute_jitter(rnd0, rnd1, frame_m, jitter_sin, jitter_cos, jt_rand);
                }

                float cas0_diff = 0.0f;
                float cas0_spec = 0.0f;
                float cas0_flag = 0.0f;
                uint  cas1_idx = sh_idx;
                float cas1_blend_w = 0.0f;

                if ((cas0_hdr & 8u) == 0u)
                {
                    // Contact shadow only (BB 9493..10250)
                    eval_contact_shadow(
                        l_buf, l_base, l_off,
                        view_cbv, view_base, cbv712, cbv712_base, noise_tex,
                        pos_v, pos_nrm_base, out_norm, l_to_pt, l_dir_u, l_up_half,
                        view_z, pix_xf, pix_yf, sin_face_n, cs_bias_ao,
                        frame_idx, eff_mf_clean, cs_srv_z, cs_srv_w,
                        false, cond_lit, cond_ray_flag, cond_1753, cond_1796,
                        !use_sss_blend, is_obj_ao, cond_wave_1722,
                        vis_diff, vis_spec);
                    shadow_skip_u = 0u;
                }
                else
                {
                    float cas_blend_val = 0.0f;
                    uint  cas0_sub = 0u;
                    uint  cas1_use_idx = sh_idx;

                    if (sh_idx != 511u)
                    {
                        if (cbv712_144.x == sh_idx)
                        {
                            cas1_use_idx = cbv712_144.y;
                            cas_blend_val = asfloat(cbv712_144.z);
                            cas0_sub = 1u;
                        }
                        else if (cbv712_160.x == sh_idx)
                        {
                            cas1_use_idx = cbv712_160.y;
                            cas_blend_val = asfloat(cbv712_160.z);
                            cas0_sub = 1u;
                        }
                    }

                    if (sh_idx != 511u && cas0_sub != 0u)
                    {
                        // Evaluate cascade blend factor for Cascade 0 vs Cascade 1 (BB 2602..2758)
                        uint sh_c_off = cas1_use_idx * 136u;
                        float3 s_axis = asfloat(sload3(sh_buf, sh_base, sh_c_off + 40u));
                        float3 s_org  = asfloat(sload3(sh_buf, sh_base, sh_c_off + 52u));
                        float3 cam_off = asfloat(sload3(sh_cam_buf, sh_cam_base, 220u));
                        float3 p_cam = (s_org + pos_v) + cam_off;
                        float s_z = dot(p_cam, s_axis);

                        float blend_f = 1.0f;
                        if (s_z < 0.0f || (!cond_n_dot && !cond_1668))
                        {
                            float inv_sz = rcp(-s_z);
                            float4 c_x = asfloat(sload4(sh_buf, sh_base, sh_c_off + 16u));
                            float2 c_y = asfloat(sload2(sh_buf, sh_base, sh_c_off + 32u));
                            float3 c_d = asfloat(sload3(sh_buf, sh_base, sh_c_off + 116u));
                            float u_c = abs(dot(p_cam, float3(c_x.y, c_x.x, c_x.z)) * inv_sz);
                            float v_c = abs(dot(p_cam, float3(c_y.x, c_x.w, c_y.y)) * inv_sz);
                            float r_c = saturate(c_d.y * view_z + c_d.z);
                            blend_f = saturate((max(u_c, v_c) + (c_d.x - 0.925f) - r_c * (c_d.x - 0.925f) - (1.0f - (c_d.x - 0.925f))) /
                                               ((1.0f - r_c) * (c_d.x - 0.925f) + 1.0f));
                        }

                        float cas_fade = (blend_f - 1.0f) * cas_blend_val + 1.0f;
                        bool any_c0 = WaveActiveAnyTrue((cond_n_dot ? cond_pos : (cond_pos && cond_1668)) && (cas_fade < 1.0f));
                        if (!any_c0)
                        {
                            // Entire wave uses Cascade 0 == 0 fallback -> straight to Cascade 1 (BB 2751 -> BB 6192)
                            cas0_diff = 0.0f;
                            cas0_spec = 0.0f;
                            cas1_blend_w = 1.0f;
                        }
                        else
                        {
                            bool any_c1 = WaveActiveAnyTrue((cond_n_dot ? cond_pos : (cond_pos && cond_1668)) && (cas_fade >= 0.01f));
                            if (!any_c1)
                            {
                                cas0_diff = 0.0f;
                                cas0_spec = 0.0f;
                                cas1_blend_w = 1.0f;
                                cas1_idx = cas1_use_idx;
                            }
                            else
                            {
                                // Cascade 0 shadow sample (BB 2759..6186)
                                float3 wpos_c0 = (cs_bias_ao + cs_slope_extra) * out_norm + pos_v;
                                uint   w4_0 = sload(sh_buf, sh_base, sh_c_off + 4u);
                                uint   cas0_type = (sload(sh_buf, sh_base, sh_c_off + 0u) >> 5u) & 1u;
                                uint   cas0_srv_u = sload(sh_buf, sh_base, sh_c_off + 112u);
                                float  nd_c0 = dot(out_norm, l_to_pt);
                                float  slope_off_c0 = abs(mul_leg(dot(face_n, wpos_c0) * out_ao_bias, rcp(max(0.03125f, abs(nd_c0)))));
                                bool   add_c0_75 = (!cond_1661) && (nd_c0 <= 0.0f) && (cond_n_dot ? (cond_pos && cond_1739) : (cond_pos && cond_1740));
                                float  sh0_norm_off = cond_1661 ? 0.0f : (add_c0_75 ? (slope_off_c0 + 0.075f) : slope_off_c0);
                                uint   cas0_sub_t = w4_0 & 3u;

                                if (cas0_sub_t == 3u)
                                {
                                    eval_shadow_cube(
                                        sh_buf, sh_base, sh_c_off, sh_cam_buf, sh_cam_base,
                                        wpos_c0, l_dir_u, rad_v_sq, bias_scale,
                                        jitter_cos, jitter_sin, jt_rand,
                                        abs(nd_c0), asfloat(sload(sh_buf, sh_base, sh_c_off + 96u)), sh0_norm_off,
                                        cas0_type, w4_0, cas0_sub_t, cas0_srv_u,
                                        g_flag2_off, cond_lit, !cond_1668, cond_wave_1722, false,
                                        cas0_diff, cas0_spec, cas0_flag);
                                }
                                else
                                {
                                    eval_shadow_2d(
                                        sh_buf, sh_base, sh_c_off, sh_cam_buf, sh_cam_base,
                                        wpos_c0, rad_v_sq, bias_scale,
                                        jitter_cos, jitter_sin, jt_rand,
                                        abs(nd_c0), asfloat(sload(sh_buf, sh_base, sh_c_off + 96u)), sh0_norm_off,
                                        cas0_srv_u, w4_0,
                                        g_flag2_off, cond_lit, !cond_1668, false,
                                        cas0_diff, cas0_spec, cas0_flag);
                                }
                                cas1_blend_w = -(cas_blend_val * (blend_f - 1.0f));
                            }
                        }
                    }

                    // Cascade 1 shadow evaluation (BB 6197..8671)
                    float cas1_diff = 1.0f;
                    float cas1_spec = 1.0f;
                    float cas1_flag = 0.0f;
                    if (cas1_idx != 511u)
                    {
                        float3 wpos_c1 = (cs_bias_ao + cs_slope_extra) * out_norm + pos_v;
                        uint   sh1_off = cas1_idx * 136u;
                        uint   cas1_hdr = sload(sh_buf, sh_base, sh1_off + 0u);
                        uint   cas1_w4  = sload(sh_buf, sh_base, sh1_off + 4u);
                        uint   cas1_sub_t = cas1_w4 & 3u;
                        uint   cas1_srv_u = sload(sh_buf, sh_base, sh1_off + 112u);
                        float  nd_c1 = dot(out_norm, l_to_pt);
                        float  slope_off_c1 = abs(mul_leg(dot(face_n, wpos_c1) * out_ao_bias, rcp(max(0.03125f, abs(nd_c1)))));
                        bool   add_c1_75 = (!cond_1661) && (nd_c1 <= 0.0f) && (cond_n_dot ? (cond_pos && cond_1739) : (cond_pos && cond_1740));
                        float  sh1_norm_off = cond_1661 ? 0.0f : (add_c1_75 ? (slope_off_c1 + 0.075f) : slope_off_c1);
                        if (cas1_sub_t == 3u)
                        {
                            eval_shadow_cube(
                                sh_buf, sh_base, sh1_off, sh_cam_buf, sh_cam_base,
                                wpos_c1, l_dir_u, rad_v_sq, bias_scale,
                                jitter_cos, jitter_sin, jt_rand,
                                abs(nd_c1), asfloat(sload(sh_buf, sh_base, sh1_off + 96u)), sh1_norm_off,
                                (cas1_hdr >> 5u) & 1u, cas1_w4, cas1_sub_t, cas1_srv_u,
                                g_flag2_off, cond_lit, !cond_1668, cond_wave_1722, true,
                                cas1_diff, cas1_spec, cas1_flag);
                        }
                        else
                        {
                            eval_shadow_2d(
                                sh_buf, sh_base, sh1_off, sh_cam_buf, sh_cam_base,
                                wpos_c1, rad_v_sq, bias_scale,
                                jitter_cos, jitter_sin, jt_rand,
                                abs(nd_c1), asfloat(sload(sh_buf, sh_base, sh1_off + 96u)), sh1_norm_off,
                                cas1_srv_u, cas1_w4,
                                g_flag2_off, cond_lit, !cond_1668, true,
                                cas1_diff, cas1_spec, cas1_flag);
                        }
                    }

                    // Cascade blend & contact shadow gating (BB 8671..8700)
                    float blended_diff = (cas0_diff - cas1_diff) * cas1_blend_w + cas1_diff;
                    float blended_spec = (cas0_spec - cas1_spec) * cas1_blend_w + cas1_spec;
                    bool  need_cs = ((cond_n_dot ? cond_pos : (cond_pos && cond_1668)) && (blended_diff < 0.03125f));
                    shadow_skip_u = (cas1_flag == 0.0f && !need_cs) ? 0u : 1u;

                    if (need_cs || !cond_1668 || cond_n_dot)
                    {
                        float cs_diff = 1.0f;
                        float cs_spec = 1.0f;
                        eval_contact_shadow(
                            l_buf, l_base, l_off,
                            view_cbv, view_base, cbv712, cbv712_base, noise_tex,
                            pos_v, pos_nrm_base, out_norm, l_to_pt, l_dir_u, l_up_half,
                            view_z, pix_xf, pix_yf, sin_face_n, cs_bias_ao,
                            frame_idx, eff_mf_clean, cs_srv_z, cs_srv_w,
                            true, cond_lit, cond_ray_flag, cond_1753, cond_1796,
                            !use_sss_blend, is_obj_ao, cond_wave_1722,
                            cs_diff, cs_spec);
                        vis_diff = mul_leg(cs_diff, blended_diff);
                        vis_spec = mul_leg(cs_spec, blended_spec);
                    }
                    else
                    {
                        vis_diff = blended_diff;
                        vis_spec = blended_spec;
                    }
                }
            }

            // Denoiser classification, Wave32 stats, tile allocation & dual output (BB 10251..10778)
            float  vis_sat     = saturate(mul_leg(vis_diff, final_atten));
            uint   vis_u8      = uint(vis_sat * denoiser_scale + 0.5f);
            float  spec_sat    = saturate(vis_spec);
            uint   cls_idx     = sload(l_buf, l_base, l_off + 84u) & 511u;

            uint   last_lane   = firstbithigh(WaveActiveBallot(true).x);
            uint   vis_u8_last = WaveReadLaneAt(vis_u8, last_lane);
            float  spec_last   = WaveReadLaneAt(spec_sat, last_lane);
            bool   uni_u8      = !WaveActiveAnyTrue(vis_u8 != vis_u8_last);
            bool   uni_spec    = uni_u8 && !WaveActiveAnyTrue(spec_sat != spec_last);
            uint   spec_u_last = uint(spec_last * denoiser_scale + 0.5f);
            bool   uni_both    = uni_spec && (vis_u8_last == spec_u_last);

            float  wave_sum    = WaveActiveSum(vis_sat);
            float  wave_sq_sum = WaveActiveSum(vis_sat * vis_sat);
            uint   active_mask = WaveActiveBallot(true).x;
            uint   skip_mask   = WaveActiveBallot(shadow_skip_u != 0u).x;

            uint   lane0_tile_class = 0u;
            if (lane == 0u)
            {
                uint2 cls_xy  = sload2(cls_lut_buf, cls_lut_base, cls_idx * 8u);
                int2  tile_off = int2(int(cls_xy.x), int(cls_xy.y)) >> 3;
                int2  tile_pos = int2(gid.xy) + tile_off;

                float inv_active = rcp(float(countbits(active_mask) & 255u));
                float mean_v = mul_leg(wave_sum, inv_active);
                float var_v  = mul_leg(wave_sq_sum, inv_active) - mean_v * mean_v;
                float budget = cnt_buf_f[3];

                bool has_skip = (countbits(skip_mask) >= cas_thresh);

                int alloc_idx = -1;
                if (var_v > budget && !uni_both)
                {
                    uint my_i = 0u;
                    cnt_uav.InterlockedAdd(cnt_base + 0u, 1u, my_i);
                    if (my_i < max_tiles)
                    {
                        cnt_uav.InterlockedMax(cnt_base + 4u, my_i);
                        if (has_skip)
                        {
                            uint extra_i = 0u;
                            cnt_uav.InterlockedAdd(cnt_base + 16u, 1u, extra_i);
                        }
                        uint meta = ((uint(tile_pos.y) & 1023u) << 14u) | (uint(tile_pos.x) & 16383u) |
                                    (has_skip ? 33554432u : 0u);
                        tile_list_uav.Store3(tl_base + my_i * 12u, uint3(meta, has_skip ? tile_xy_packed : 0u, 0u));
                        alloc_idx = int(my_i);
                    }
                }

                uint fallback_tc = uint(mean_v * denoiser_scale + 0.5f);
                lane0_tile_class = (alloc_idx == -1) ? fallback_tc : uint(256 + alloc_idx);
                tile_mask_uav[int2(tile_pos)] = asfloat(lane0_tile_class).xxxx;
            }

            uint shared_tc = WaveReadLaneFirst(lane0_tile_class);
            if (shared_tc < 256u)
                continue;

            uint tile_idx = shared_tc - 256u;
            uint row_init = uint((uint64_t(tile_idx) * uint64_t(inv_atlas_mul)) >> 32u);
            if (tile_idx - row_init * atlas_stride >= atlas_stride)
                row_init += 1u;
            uint row = WaveReadLaneFirst(row_init);
            uint col_rem = tile_idx - row * atlas_stride;
            uint atlas_x = col_rem * stride_out;
            uint atlas_y = row << 3u;

            if (g_flag2_off)
            {
                // 4-bit packed output with Wave32 8-neighbor depth-guided min selection (BB 10546..10746)
                uint  c_self4 = uint(15.0f * spec_sat + 0.5f);
                float best_err = abs(1.0f - mul_leg(inv_vz, view_z));
                uint  c_nbr4  = c_self4;

                [unroll]
                for (uint n = 0u; n < 8u; ++n)
                {
                    uint nl = nbr_lanes[n];
                    if ((active_mask & (1u << nl)) != 0u)
                    {
                        float nz = WaveReadLaneAt(view_z, nl);
                        uint  nc = WaveReadLaneAt(vis_u8, nl);
                        float err = abs(1.0f - nz * inv_vz);
                        if (err < best_err)
                        {
                            best_err = err;
                            c_nbr4 = nc;
                        }
                    }
                }

                uint packed_4 = (checker == 0u) ? ((c_nbr4 << 4u) | vis_u8) : ((vis_u8 << 4u) | c_nbr4);
                float pf = asfloat(packed_4);
                uint2 p_xy = uint2(atlas_x + lx, atlas_y + ly);
                out_tex_a[p_xy] = pf.xxxx;
                out_tex_b[p_xy] = pf.xxxx;
            }
            else
            {
                // Full 8-bit dual-pixel checkerboard output (BB 10759..10765)
                uint  spec_u8 = uint(255.0f * spec_sat + 0.5f);
                uint  diff_r  = WaveReadLaneAt(vis_u8, (lane & ~3u) | (lx ^ 1u));
                uint  diff_2  = WaveReadLaneAt(vis_u8, (lane & ~3u) | (lx ^ 2u));
                uint  diff_3  = WaveReadLaneAt(vis_u8, (lane & ~3u) | (lx ^ 3u));
                uint  diff_min = disoccl_flag ? diff_3 : diff_2;
                bool  gate_min = !(has_sub_sh && d0 > 0.025f && min_d123 < d0 && min_d123 != d3);
                bool  gate_self = !(has_sub_sh && d0 > 0.025f && min_d123 < d0);
                uint  c_nbr = gate_min ? diff_min : diff_r;
                if (gate_self) c_nbr = spec_u8;

                uint  val_even = (checker == 0u) ? c_nbr : vis_u8;
                uint  val_odd  = (checker == 0u) ? vis_u8 : c_nbr;
                uint  ax = (atlas_x + (lx << 1u)) | checker;
                uint  ay = atlas_y + ly;
                out_tex_a[uint2(ax, ay)]       = asfloat(val_odd).xxxx;
                out_tex_b[uint2(ax, ay)]       = asfloat(val_odd).xxxx;
                out_tex_a[uint2(ax ^ 1u, ay)]  = asfloat(val_even).xxxx;
                out_tex_b[uint2(ax ^ 1u, ay)]  = asfloat(val_even).xxxx;
            }
        }
    }
}


