// bc6ca78d5425c179, compute shader ([numthreads(32, 1, 1)], WaveSize(32)).
// Clean native SM 6.6 HLSL replacement:
// - Uses SV_GroupThreadID.x directly as wave lane index under [WaveSize(32)] / [numthreads(32, 1, 1)].
// - Hoists all t252/t253 table & raw-view lookups outside loops and eliminates redundant resolutions.
// - Eliminates synthetic 4096-iteration loop guards, IEEE rcp classification selects,
//   and signed-zero negations; extracts shared cascade projection/metric helpers.
// - Coalesces raw buffer loads into Load2/Load3/Load4, including cluster light structs.

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

cbuffer UserData : register(b0, space0) {
    uint4 ud[2];
};

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);
SamplerState s3 : register(s3, space0);
SamplerState s4 : register(s4, space0);
SamplerState s5 : register(s5, space0);
SamplerComparisonState s6 : register(s6, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const int code_lut[78] = {
    0, 2, 1, 3,
    0, 0, 0, 1056964608,
    0, 0, 0, 1056964608,
    0, 0, 0, 1056964608,
    1056964608, 1056964608, 0, 1056964608,
    0, 1056964608, 0, 1056964608,
    1056964608, 1056964608, 1056964608, 1056964608,
    0, 0, 0, -1082064896,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816, -1080098816, -1080098816,
    -1080098816, -1080098816, -1080098816, -1080098816
};

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint base, uint off) {
    return table_lists.Load(((base + off) >> 5u) << 2u);
}

RawView resolve_cbv(uint base, uint off) {
    uint w = table_word(base, off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : 0u;
    return v;
}

RawView resolve_raw(uint base, uint off) {
    uint w = table_word(base, off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(w, SHIFT_MASK) << 2u);
    return v;
}

uint raw_addr(RawView v, uint off) {
    uint at = v.base + off;
    return min(at < v.base ? off : at, MAX_BYTE);
}

uint  raw_load(RawView v, uint off)  { return v.buf.Load(raw_addr(v, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v, off)); }

Buffer<float4>         load_srv_buf(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
Texture1D<float4>      load_srv_t1d(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
Texture2D<float4>      load_srv_t2d(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
Texture2DArray<float4> load_srv_t2d_arr(uint base, uint off) { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
Texture3D<float4>      load_srv_t3d(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
RWTexture2D<float4>    load_uav_t2d(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }
RWTexture3D<float4>    load_uav_t3d(uint base, uint off)     { return ResourceDescriptorHeap[min(table_word(base, off), VIEW_TITLE_LIMIT)]; }

struct CascadeSample {
    uint   casc;
    float3 proj;
    float  metric;
};

float cascade_metric(float3 proj, bool z_clip) {
    float m_xy = max(abs(proj.x), abs(proj.y));
    if (!z_clip)
        return m_xy;
    float m_z = asfloat(0x40A00001u) * max(0.0f, abs(proj.z - 0.5f) + asfloat(0xBECCCCCDu));
    return max(m_z, m_xy);
}

CascadeSample eval_cascade_point(
    float3 pos,
    float3 m0, float3 m1, float3 m2, float3 m3,
    float3 o0, float3 o1, float3 o2, float3 o3,
    bool z_clip,
    float casc_thresh,
    bool casc0_flag
) {
    float3 p0 = m0 * pos + o0;
    float m0v = cascade_metric(p0, z_clip);
    uint mask = 8u;
    if (m0v < casc_thresh)
        mask = casc0_flag ? 9u : 8u;

    float3 p1 = m1 * pos + o1;
    float m1v = cascade_metric(p1, z_clip);
    if (m1v < casc_thresh)
        mask |= 2u;

    float3 p2 = m2 * pos + o2;
    float m2v = cascade_metric(p2, z_clip);
    if (m2v < casc_thresh)
        mask |= 4u;

    float3 p3 = m3 * pos + o3;
    float m3v = cascade_metric(p3, z_clip);

    uint c = firstbitlow(mask);
    CascadeSample cs;
    cs.casc = c;
    if (c == 1u) {
        cs.proj = p1; cs.metric = m1v;
    } else if (c == 2u) {
        cs.proj = p2; cs.metric = m2v;
    } else if (c == 3u) {
        cs.proj = p3; cs.metric = m3v;
    } else {
        cs.proj = p0; cs.metric = m0v;
    }
    return cs;
}

float2 cascade_uv(uint casc, float3 proj) {
    return float2(proj.x + 0.5f, (float(casc) + 0.5f + proj.y) * 0.25f);
}

[WaveSize(32)]
[numthreads(32, 1, 1)]
void main(uint3 gid : SV_GroupID, uint3 gt_id : SV_GroupThreadID)
{
    uint group_x = gid.x + ud[1].w;
    uint lane = gt_id.x;
    uint lx = lane & 7u;
    uint ly = lane >> 3u;
    uint tbl0 = ud[1].x;
    uint tbl1 = ud[1].y;

    RawView rv_t0_3232 = resolve_cbv(tbl0, 3232u);
    RawView rv_t1_64   = resolve_raw(tbl1, 64u);
    RawView rv_t0_288  = resolve_raw(tbl0, 288u);
    RawView rv_t1_640  = resolve_cbv(tbl1, 640u);
    RawView rv_t0_256  = resolve_raw(tbl0, 256u);
    RawView rv_t0_3168 = resolve_cbv(tbl0, 3168u);
    RawView rv_t0_3200 = resolve_cbv(tbl0, 3200u);
    RawView rv_t0_192  = resolve_raw(tbl0, 192u);
    RawView rv_t1_608  = resolve_cbv(tbl1, 608u);
    RawView rv_t1_0    = resolve_raw(tbl1, 0u);
    RawView rv_t0_352  = resolve_raw(tbl0, 352u);

    float2 r0_432 = asfloat(raw_load2(rv_t0_3232, 432u));
    uint r0_2400_w = raw_load(rv_t0_3232, 2412u);
    uint2 r0_2416 = raw_load2(rv_t0_3232, 2416u);

    float4 r1_64_16 = asfloat(raw_load4(rv_t1_64, 16u));
    float2 r1_64_32 = asfloat(raw_load2(rv_t1_64, 32u));
    float3 r1_64_40 = asfloat(raw_load3(rv_t1_64, 40u));
    float2 r1_64_68 = asfloat(raw_load2(rv_t1_64, 68u));

    uint2 r0_288_900 = raw_load2(rv_t0_288, 900u);

    uint tile_idx = r0_2416.y * r0_2416.x + group_x;
    Buffer<float4> tile_buf = load_srv_buf(tbl1, 32u);
    uint tile_word = WaveReadLaneFirst(asuint(tile_buf[min(tile_idx, MAX_ELEMENT)].x));

    uint tx = ((tile_word << 3u) & 2040u) + lx;
    uint ty = ((tile_word >> 8u) & 255u) * 4u + ly;

    Texture2D<float4> tex_gbuf0 = load_srv_t2d(tbl1, 160u);
    float2 gbuf0 = tex_gbuf0.Load(int3(tx, ty, 0)).xy;
    float depth_orig = gbuf0.y;

    uint bx = (tx / 3u) * 3u;
    uint by = (ty / 3u) * 3u;
    float max_d9 = 0.0f;
    [unroll]
    for (uint dy = 0u; dy < 3u; ++dy) {
        [unroll]
        for (uint dx = 0u; dx < 3u; ++dx) {
            max_d9 = max(max_d9, tex_gbuf0.Load(int3(bx + dx, by + dy, 0)).y);
        }
    }
    bool same_max_depth = (depth_orig == max_d9);

    uint qid = (uint)gbuf0.x;
    uint x2 = (qid == 1u || qid == 2u) ? ((tx << 1u) | 1u) : (tx << 1u);
    uint y2 = (qid == 2u || qid == 3u) ? ((ty << 1u) | 1u) : (ty << 1u);
    float2 uv = (float2(x2, y2) + 0.5f) * r0_432;

    float uvx_ndc  = mad(uv.x,  2.0f, -1.0f);
    float uvy_flip = mad(uv.y, -2.0f,  1.0f);
    float3 view_dir = float3(
        mad(r1_64_16.x, uvx_ndc, mad(uvy_flip, r1_64_16.y, r1_64_16.z)),
        mad(r1_64_16.w, uvx_ndc, mad(uvy_flip, r1_64_32.x, r1_64_32.y)),
        mad(r1_64_40.x, uvx_ndc, mad(uvy_flip, r1_64_40.y, r1_64_40.z))
    );

    uint cx = min((uint)(uv.x * r1_64_68.x), r0_288_900.x - 1u);
    uint cy_full = (uint)(uv.y * r1_64_68.y);
    uint cy = min(cy_full >> 4u, r0_288_900.y - 1u);
    uint mask_word = asuint(load_srv_t2d(tbl0, 2272u).Load(int3(cx, cy, 0)).x);

    float t_start_water = 0.0f;
    if ((mask_word & (1u << (cy_full & 15u))) != 0u) {
        float4 gth = load_srv_t2d(tbl1, 128u).GatherRed(s0, uv);
        float gth_min = min(min(gth.x, gth.y), min(gth.z, gth.w));
        if (gth_min > 0.0f) {
            float2 r1_64_8 = asfloat(raw_load2(rv_t1_64, 8u));
            t_start_water = max(0.0f, r1_64_8.x / (r1_64_8.y + 1.0f - gth_min));
        }
    }

    float vdir_len2 = dot(view_dir, view_dir);
    float vdir_len2_x4 = 4.0f * vdir_len2;
    bool vdir_zero = (vdir_len2 == 0.0f);

    float3 cam_pos = asfloat(raw_load3(rv_t1_640, 192u));
    float2 r0_256_600 = asfloat(raw_load2(rv_t0_256, 600u));
    float3 atm_center = asfloat(raw_load3(rv_t0_3232, 992u));
    float4 r0_3232_2320 = asfloat(raw_load4(rv_t0_3232, 2320u));
    float r0_3232_2320_z = r0_3232_2320.z;
    float r0_3232_2320_w = r0_3232_2320.w;

    float3 n_cam = -cam_pos;
    float3 c1_off = float3(n_cam.x - r0_256_600.x, n_cam.y - r0_256_600.y, r0_3232_2320_z - cam_pos.z);
    float rad1 = atm_center.y + r0_3232_2320_z;
    float b1 = 2.0f * dot(c1_off, view_dir);
    float c1 = dot(c1_off, c1_off) - rad1 * rad1;
    float disc1 = mad(b1, b1, -(c1 * vdir_len2_x4));
    bool valid1 = !vdir_zero && (disc1 >= 0.0f);
    float sq1 = sqrt(disc1);
    float denom1 = valid1 ? (2.0f * vdir_len2) : -1.0f;
    float t1_far  = valid1 ? ((-b1 - sq1) / denom1) : -1.0f;
    float t1_near = valid1 ? ((sq1 - b1) / denom1)  : -1.0f;

    float4 r0_3168_32 = asfloat(raw_load4(rv_t0_3168, 32u));
    float3 n_cam_km = n_cam * asfloat(0x3A83126Fu);
    float3 c2_off = float3(n_cam_km.x - r0_3168_32.y, n_cam_km.y - r0_3168_32.z, r0_3168_32.x + (n_cam_km.z - r0_3168_32.w));
    float b2 = 2.0f * dot(c2_off, view_dir);
    float c2 = dot(c2_off, c2_off) - r0_3168_32.x * r0_3168_32.x;
    float disc2 = mad(b2, b2, -(c2 * vdir_len2_x4));
    bool valid2 = !vdir_zero && (disc2 >= 0.0f);
    float sq2 = sqrt(disc2);
    float denom2 = valid2 ? (2.0f * vdir_len2) : -1000.0f;
    float t2_near_raw = (sq2 - b2) / denom2;
    float t2_near_m   = valid2 ? t2_near_raw : c2;
    float t2_near     = valid2 ? (1000.0f * t2_near_raw) : -1000.0f;
    float t2_far      = valid2 ? (1000.0f * ((-b2 - sq2) / denom2)) : -1000.0f;

    float t_sphere = t2_near_m;
    uint sphere_flag = 1u;
    if (t2_near > 0.0f && t2_far <= 0.0f) {
        float d_cam = asfloat(raw_load(rv_t1_64, 56u));
        if (d_cam < depth_orig) {
            t_sphere = min(min(depth_orig, t2_far), t2_near);
            sphere_flag = 0u;
        }
    }
    bool use_s1 = ((t2_near <= 0.0f || t2_far > 0.0f) ? 1u : sphere_flag) != 0u;
    float t_max = use_s1
        ? ((t1_near > 0.0f || t1_far > 0.0f) ? min(depth_orig, max(t1_far, t1_near)) : 0.0f)
        : t_sphere;

    float blue_noise = load_srv_t2d_arr(tbl0, 2400u).Load(int4(x2 & 63u, y2 & 63u, 0, 0)).x;
    float2 r0_3232_2056 = asfloat(raw_load2(rv_t0_3232, 2056u));
    float r0_3232_1200_x = asfloat(raw_load(rv_t0_3232, 1200u));
    float2 r0_3200_8 = asfloat(raw_load2(rv_t0_3200, 8u));

    float t_clamped_max = min(r0_3232_2056.x, t_max);
    uint2 px_full = uint2(uv * r0_3200_8);
    float d_cloud = load_srv_t2d(tbl1, 192u).Load(int3(px_full, 0)).x;

    int code_idx_raw = (int)r0_3232_1200_x;
    uint code_idx = min((uint)code_idx_raw & 0x3FFFFFFFu, 77u);
    float jit_frac = frac(float(code_lut[code_idx]) * 0.25f + blue_noise);
    float jitter = (jit_frac >= 1.0f) ? asfloat(0x3F7FFFFFu) : jit_frac;

    bool has_stencil = (r0_2400_w & 512u) != 0u;
    uint stencil_bit = (r0_2400_w >> 9u) & 1u;
    int mat_id = -1;
    uint sky_flag = stencil_bit;
    if (has_stencil) {
        mat_id = asint(load_srv_t2d(tbl1, 256u).Load(int3(tx, ty, 0)).x);
        sky_flag = stencil_bit & ((mat_id != -1) ? 1u : 0u);
    }

    float2 r0_3232_1048 = asfloat(raw_load2(rv_t0_3232, 1048u));
    float fog_cutoff = r0_3232_1048.x;
    float fog_scale  = r0_3232_1048.y;

    RWTexture3D<float4> uav_scatter = load_uav_t3d(tbl1, 384u);
    RWTexture3D<float4> uav_trans   = load_uav_t3d(tbl1, 352u);

    float3 out_inscatter = float3(0.0f, 0.0f, 0.0f);
    float3 out_trans     = float3(1.0f, 1.0f, 1.0f);
    float3 out_scene_in  = float3(0.0f, 0.0f, 0.0f);
    float3 out_scene_tr  = float3(1.0f, 1.0f, 1.0f);
    float  out_cloud_max = 0.0f;
    float  out_depth_acc = 0.0f;
    float  out_ext_acc   = 0.0f;
    float  out_t_hit     = t_start_water;
    float  out_t_end     = t_start_water;
    float  out_t_vol     = asfloat(raw_load(rv_t0_3232, 2324u));
    float  out_steps     = 0.0f;
    float  out_scene_acc = 0.0f;
    uint   out_scene_hit = 0u;

    if (fog_cutoff < 1.0f && t_start_water <= t_clamped_max) {
        float vdir_inv_len = rsqrt(vdir_len2);
        float3 vdir_norm = view_dir * vdir_inv_len;

        float3 sun_dir   = asfloat(raw_load3(rv_t0_3232, 1168u));
        float2 sun_tint  = asfloat(raw_load2(rv_t0_3232, 1136u));
        float  depth2    = load_srv_t2d(tbl0, 1728u).Load(int3(px_full, 0)).y;
        float3 r0_3232_2448 = asfloat(raw_load3(rv_t0_3232, 2448u));
        float  r1_64_52_x = asfloat(raw_load(rv_t1_64, 52u));
        float2 r0_3200_16 = asfloat(raw_load2(rv_t0_3200, 16u));

        float cos_theta = dot(sun_dir, vdir_norm);
        float c_clamp = clamp(cos_theta, -1.0f, 1.0f);
        float c_abs = abs(c_clamp);
        float acos_poly = mad(c_abs, mad(c_abs, mad(c_abs, asfloat(0xBC996E30u), asfloat(0x3D981627u)), asfloat(0xBE593484u)), asfloat(0x3FC90DA4u));
        float sq_1mc = sqrt(1.0f - c_abs);
        float theta_pos = sq_1mc * acos_poly;
        float theta_neg = mad(-sq_1mc, acos_poly, asfloat(0x40490FDBu));
        float theta_lut = (c_abs < 0.0f) ? theta_neg : theta_pos;
        float theta_sky = (c_clamp < 0.0f) ? theta_neg : theta_pos;

        float4 r0_3232_2560 = asfloat(raw_load4(rv_t0_3232, 2560u));
        float  r0_3168_96_w = asfloat(raw_load(rv_t0_3168, 108u));

        Texture2D<float4> tex_sky = load_srv_t2d(tbl0, 1088u);
        float3 sky_sample = tex_sky.SampleLevel(s0, float2(cos_theta > 0.0f ? 0.4375f : 0.5625f, saturate(asfloat(0x403758B4u) * theta_lut)), 0.0f).xyz;

        float g0 = r0_3232_2560.x;
        float g1 = r0_3168_96_w;
        float c2_sum = -2.0f * c_clamp;
        float phase0_den = mad(c2_sum, g0, 1.0f + g0 * g0);
        float phase1_den = mad(c2_sum, g1, 1.0f + g1 * g1);
        float rayleigh_term = asfloat(0x3D747645u) * (c_clamp * c_clamp + 1.0f);
        float hg0 = (asfloat(0x3DF47645u) * (1.0f - g1 * g1)) / (2.0f + g1 * g1) * (c_clamp * c_clamp + 1.0f) / exp(1.5f * log(phase1_den));
        float mie_fwd = asfloat(0x3DA2F983u) * ((1.0f - g0 * g0) / exp(1.5f * log(phase0_den)));
        float sky_phase = saturate(asfloat(0x3FF47645u) * (theta_sky + asfloat(0xBF060A92u)));
        float phase_mix = r0_3232_2560.y * mie_fwd;
        float3 sun_scatter_col = (cos_theta > 0.0f ? sun_tint.x : sun_tint.y) * sky_sample;

        float depth_range = clamp(depth2, r1_64_52_x, r0_3200_16.y) - r0_3200_16.x;
        float inv_depth_range = 1.0f / depth_range;
        float t_scene = t_start_water + 0.05f;
        float r0_3168_80_x = asfloat(raw_load(rv_t0_3168, 80u));
        float one_minus_r0 = 1.0f - r0_3168_32.x;
        float3 slice_ext_factor = asfloat(raw_load3(rv_t0_3168, 176u));
        float2 slice_dens_range = asfloat(raw_load2(rv_t0_3168, 192u));
        float3 slice_dist_bias  = asfloat(raw_load3(rv_t0_3168, 224u));

        int   step_count = 0;
        float dt_cur = 0.1f;
        float t_scene_depth = asfloat(mat_id);

        Texture3D<float4> tex_fog0       = load_srv_t3d(tbl0, 2784u);
        Texture3D<float4> tex_fog1       = load_srv_t3d(tbl0, 1280u);
        Texture3D<float4> tex_fog2       = load_srv_t3d(tbl0, 2560u);
        Texture3D<float4> tex_fog3       = load_srv_t3d(tbl0, 2944u);
        Texture3D<float4> tex_fog4       = load_srv_t3d(tbl0, 2656u);
        Texture3D<float4> tex_fog_noise  = load_srv_t3d(tbl0, 768u);
        Texture2D<float4> tex_height     = load_srv_t2d(tbl0, 800u);
        Texture3D<float4> tex_light_vol  = load_srv_t3d(tbl0, 1376u);
        Texture3D<float4> tex_light_grid = load_srv_t3d(tbl0, 1856u);
        Texture2D<float4> tex_cloud_map  = load_srv_t2d(tbl0, 2048u);
        Texture2D<float4> tex_shad_mask  = load_srv_t2d(tbl0, 1600u);
        Texture2D<float4> tex_shad_tint  = load_srv_t2d(tbl0, 1344u);
        Texture2D<float4> tex_shad_depth = load_srv_t2d(tbl0, 640u);
        Texture2D<float4> tex_shad_aabb  = load_srv_t2d(tbl0, 2144u);

        Texture2DArray<float4> tex_sky_a0 = load_srv_t2d_arr(tbl0, 1152u);
        Texture2DArray<float4> tex_sky_a1 = load_srv_t2d_arr(tbl0, 2848u);
        Texture1D<float4>      tex_lut_1d = load_srv_t1d(tbl0, 992u);
        Texture3D<float4>      tex_gi_vol = load_srv_t3d(tbl0, 2528u);
        Texture2D<float4>      tex_ground = load_srv_t2d(tbl0, 2112u);
        Texture3D<float4>      tex_dens3d = load_srv_t3d(tbl0, 1120u);
        Texture3D<float4>      tex_ext3d  = load_srv_t3d(tbl0, 1696u);
        Buffer<float4>         light_bounds = load_srv_buf(tbl0, 160u);

        float3 cloud_n0         = asfloat(raw_load3(rv_t0_3232, 528u));
        float2 cloud_n1         = asfloat(raw_load2(rv_t0_3232, 544u));
        float  cloud_base_h     = asfloat(raw_load(rv_t0_3232, 2684u));
        float  cloud_h_bias     = asfloat(raw_load(rv_t0_3232, 2864u));
        float4 r0_3232_2592     = asfloat(raw_load4(rv_t0_3232, 2592u));
        float2 r0_3232_1152     = asfloat(raw_load2(rv_t0_3232, 1152u));
        float4 r0_3232_496      = asfloat(raw_load4(rv_t0_3232, 496u));
        float4 r0_3232_512      = asfloat(raw_load4(rv_t0_3232, 512u));
        float2 r0_3232_480_zw   = asfloat(raw_load2(rv_t0_3232, 488u));
        float2 r0_3232_1088_yz  = asfloat(raw_load2(rv_t0_3232, 1092u));
        float2 r0_3232_2960_zw  = asfloat(raw_load2(rv_t0_3232, 2968u));
        float  r0_3232_2848_y   = asfloat(raw_load(rv_t0_3232, 2852u));
        float4 r0_3232_2144     = asfloat(raw_load4(rv_t0_3232, 2144u));
        float2 r0_3232_1104_zw  = asfloat(raw_load2(rv_t0_3232, 1112u));
        float  r0_3232_2368_z   = asfloat(raw_load(rv_t0_3232, 2376u));
        float3 r0_3232_2176     = asfloat(raw_load3(rv_t0_3232, 2176u));
        float  r0_3232_2208_z   = asfloat(raw_load(rv_t0_3232, 2216u));
        float4 r0_3232_2224     = asfloat(raw_load4(rv_t0_3232, 2224u));
        float4 r0_3232_2240     = asfloat(raw_load4(rv_t0_3232, 2240u));
        float3 r0_3232_2192_yzw = asfloat(raw_load3(rv_t0_3232, 2196u));
        float4 r0_3232_2256     = asfloat(raw_load4(rv_t0_3232, 2256u));
        float3 r0_3232_2880_yzw = asfloat(raw_load3(rv_t0_3232, 2884u));
        float4 r0_3232_2464     = asfloat(raw_load4(rv_t0_3232, 2464u));
        float4 r0_3232_2480     = asfloat(raw_load4(rv_t0_3232, 2480u));
        float  r0_3232_2496_z   = asfloat(raw_load(rv_t0_3232, 2504u));
        float  r0_3232_2512_x   = asfloat(raw_load(rv_t0_3232, 2512u));

        float3 sh_m0    = asfloat(raw_load3(rv_t1_608, 0u));
        float3 sh_m1    = asfloat(raw_load3(rv_t1_608, 16u));
        float3 sh_m2    = asfloat(raw_load3(rv_t1_608, 32u));
        float  sh_bias  = asfloat(raw_load(rv_t1_608, 380u));
        bool   sh_zclip = (raw_load(rv_t1_608, 452u) != 0u);
        uint   sh_active = raw_load(rv_t1_608, 60u);
        float3 casc_m0 = asfloat(raw_load3(rv_t1_608, 144u));
        float3 casc_m1 = asfloat(raw_load3(rv_t1_608, 160u));
        float3 casc_m2 = asfloat(raw_load3(rv_t1_608, 176u));
        float3 casc_m3 = asfloat(raw_load3(rv_t1_608, 192u));
        float3 casc_o0 = asfloat(raw_load3(rv_t1_608, 208u));
        float3 casc_o1 = asfloat(raw_load3(rv_t1_608, 224u));
        float3 casc_o2 = asfloat(raw_load3(rv_t1_608, 240u));
        float3 casc_o3 = asfloat(raw_load3(rv_t1_608, 256u));

        float4 sky_m = asfloat(raw_load4(rv_t1_608, 528u));
        float4 sky_n = asfloat(raw_load4(rv_t1_608, 544u));
        float4 sky_k = asfloat(raw_load4(rv_t1_608, 560u));

        float  casc_thresh = 0.5f - 2.0f * sh_bias;
        bool   casc0_flag  = (raw_load(rv_t0_288, 1324u) == 0x3F800000u);
        float3 r1_0_272    = asfloat(raw_load3(rv_t1_0, 272u));
        float3 r1_0_328    = asfloat(raw_load3(rv_t1_0, 328u));
        float2 r0_256_1024 = asfloat(raw_load2(rv_t0_256, 1024u));
        float3 r0_256_1996 = asfloat(raw_load3(rv_t0_256, 1996u));
        float  r0_192_8    = asfloat(raw_load(rv_t0_192, 8u));
        float  r0_352_240  = asfloat(raw_load(rv_t0_352, 240u));
        float3 r0_352_144  = asfloat(raw_load3(rv_t0_352, 144u));
        float  r0_288_1224 = asfloat(raw_load(rv_t0_288, 1224u));
        uint   r0_256_1012 = raw_load(rv_t0_256, 1012u);
        float  inv_max_gi_s = 1.0f / float(r0_256_1012);

        float2 fog_cen          = asfloat(raw_load2(rv_t0_256, 600u));
        float2 r0_3232_2624_xy  = asfloat(raw_load2(rv_t0_3232, 2624u));
        float  r0_3232_1968_w   = asfloat(raw_load(rv_t0_3232, 1980u));
        float3 r0_3232_2032_xyz = asfloat(raw_load3(rv_t0_3232, 2032u));
        float  r0_3232_2648_z   = asfloat(raw_load(rv_t0_3232, 2648u));
        float3 c_in0_const      = asfloat(raw_load3(rv_t0_3232, 624u));
        float2 c_in1_const      = asfloat(raw_load2(rv_t0_3232, 720u));
        float3 c_col_const      = asfloat(raw_load3(rv_t0_3232, 816u));
        float3 c_ext_const      = asfloat(raw_load3(rv_t0_3232, 912u));
        float  h_limit          = asfloat(raw_load(rv_t0_288, 1756u));

        float2 slice_fog_depth = asfloat(raw_load2(rv_t0_256, 592u));
        float  slice_fog_invz  = 1.0f / asfloat(raw_load(rv_t0_256, 576u));
        float  d_cam_slice     = asfloat(raw_load(rv_t1_64, 56u));

        float sun_dot_sh = -dot(sh_m0, vdir_norm);
        float sh_poly    = mad(mad(sun_dot_sh * sun_dot_sh, asfloat(0xBF32B8B7u), asfloat(0xBF5F66E8u)), sun_dot_sh, asfloat(0x3FC90FDBu));
        float sh_phi     = saturate(mad(asfloat(0x3EA2F983u), -sh_poly, 1.0f));
        float sh_m2_r0   = r0_3232_2848_y - 2.0f;
        float sh_slope   = mad(-sh_phi, sh_m2_r0, -1.0f);
        float sh_base    = mad(sh_phi, sh_m2_r0, 2.0f);

        float3 sh_col_x = float3(sh_m0.x, sh_m1.x, sh_m2.x);
        float3 sh_col_y = float3(sh_m0.y, sh_m1.y, sh_m2.y);
        float3 sh_col_z = float3(sh_m0.z, sh_m1.z, sh_m2.z);

        while (true) {
            float rem_d = max(0.01f, t_clamped_max - out_t_end);
            float dt = min(dt_cur, rem_d);
            float t_mid = mad(dt, jitter, out_t_end);
            float t_sample = min(t_mid, t_clamped_max);

            float3 pos_rel = mad(t_sample, view_dir, n_cam);
            float3 pos_km = float3(asfloat(0x3A83126Fu) * pos_rel.x, asfloat(0x3A83126Fu) * pos_rel.y, mad(asfloat(0x3A83126Fu), pos_rel.z, r0_3168_32.x));
            float h_plane = pos_rel.z + r0_3232_2320_z;
            float2 dxy_cen = pos_rel.xy - fog_cen;
            float rad_cen = sqrt(mad(h_plane, h_plane, dot(dxy_cen, dxy_cen))) - r0_3232_2320_z;
            float planet_r = sqrt(dot(pos_km, pos_km));
            float height_fade = saturate((rad_cen - atm_center.x) * atm_center.z);

            float3 h_scatter_dir = pos_km;
            if (planet_r <= t_scene) {
                float alt = planet_r - r0_3168_32.x;
                float clamped_alt = clamp(alt, asfloat(0x3D4CCCCDu), r0_3168_80_x - r0_3168_32.x);
                h_scatter_dir = (r0_3168_32.x + clamped_alt) * (pos_km / planet_r);
            }

            float fog_z = sqrt(r0_3232_2056.y * t_sample);
            float3 fog_s0 = tex_fog0.SampleLevel(s1, float3(uv, fog_z), 0.0f).xyz;
            float3 fog_s1 = tex_fog1.SampleLevel(s1, float3(uv, fog_z), 0.0f).xyz;
            float3 fog_s2 = tex_fog2.SampleLevel(s1, float3(uv, fog_z), 0.0f).xyz;
            float3 fog_s3 = tex_fog3.SampleLevel(s1, float3(uv, fog_z), 0.0f).xyz;
            float3 fog_s4 = tex_fog4.SampleLevel(s1, float3(uv, fog_z), 0.0f).xyz;

            float h_dot_v = dot(sun_dir, h_scatter_dir);
            float3 p_perp = mad(-h_dot_v, sun_dir, h_scatter_dir);
            float perp_len = length(p_perp);
            float mu_mix = max((h_dot_v > 0.0f) ? 1.0f : 0.0f, saturate(one_minus_r0 + perp_len));
            float mu_sat = saturate(mad(planet_r, slice_dist_bias.y, slice_dist_bias.z));

            float h_warp_den = (slice_ext_factor.z > mu_sat)
                ? mad(slice_ext_factor.z, slice_ext_factor.z - mu_sat, mu_sat)
                : ((asfloat(0x3F800008u) - mu_sat) - slice_ext_factor.z * (slice_ext_factor.z - mu_sat));
            float h_warp = (slice_ext_factor.z > mu_sat)
                ? (slice_ext_factor.z * mu_sat / h_warp_den)
                : mad(1.0f - slice_ext_factor.z, mu_sat - 1.0f, 0.0f) / h_warp_den + 1.0f;
            float h_dens = asfloat(0x38D1B717u) * mad(slice_ext_factor.y - 1.0f, saturate(h_warp), 1.0f);
            float fog_dens = h_dens * mad(slice_dens_range.y - slice_dens_range.x, mu_sat, slice_dens_range.x);

            float3 ext0 = fog_s0 * rayleigh_term + fog_s1 * hg0;
            float3 amb0 = mad(fog_s2 + fog_s3, mu_mix, fog_s4);
            float3 fog_amb_col = fog_dens * (r0_3232_2592.xyz * amb0);
            float3 fog_sun_w   = fog_dens * ext0;
            float3 fog_ext_col = fog_dens * r0_3232_2592.xyz;

            float fog_max_d = max(max(fog_ext_col.x, fog_ext_col.y), fog_ext_col.z);
            float fog_ext_scaled = r0_3232_1152.x * fog_max_d;

            float3 vol_ext   = fog_ext_col;
            float3 vol_sun_w = fog_sun_w;
            float3 vol_sca   = float3(0.0f, 0.0f, 0.0f);
            float  vol_dens  = 0.0f;
            float  vol_hit_flag    = out_scene_acc;
            float3 vol_col0  = float3(0.0f, 0.0f, 0.0f);
            float2 vol_col1  = float2(0.0f, 0.0f);
            float  vol_max_d = 0.0f;
            float  vol_c2    = 0.0f;

            float3 w_pos = pos_rel + cam_pos;
            if (h_limit > pos_rel.z) {
                float falloff = saturate(mad(t_sample, r0_3232_2624_xy.x, r0_3232_2624_xy.y));
                float n_strength = r0_3232_1968_w * falloff;
                float2 noise_xy = float2(0.0f, 0.0f);
                if (n_strength > 0.0f) {
                    float2 n_uv = tex_fog_noise.SampleLevel(s2, mad(r0_3232_2648_z, pos_rel, r0_3232_2032_xyz), 0.0f).xy;
                    noise_xy = (n_uv - 0.5f) * n_strength;
                }
                float2 w_uv = pos_rel.xy + noise_xy;
                float  w_z  = pos_rel.z + noise_xy.x;
                float2 h_uv = float2(mad(cloud_n0.x, w_uv.x, cloud_n1.x), mad(w_uv.y, -cloud_n0.y, 1.0f - cloud_n1.y));
                float3 h_tex = tex_height.SampleLevel(s3, h_uv, 0.0f).xyz;
                float  inv_cloud_thick = 1.0f / (asfloat(0x33D6BF95u) + cloud_base_h);
                float  cloud_blend = saturate((h_tex.x - w_z) * inv_cloud_thick);
                float  cloud_dens  = cloud_blend * h_tex.z;
                bool   above_h = (w_z < h_tex.y) && (h_tex.y > 0.0f);
                vol_hit_flag = (d_cam_slice < out_t_end) ? (above_h ? 1.0f : out_scene_acc) : out_scene_acc;

                if (cloud_dens > 0.0f) {
                    float3 c_sca = c_col_const * cloud_dens;
                    float  c_sca_max = max(max(c_sca.x, c_sca.y), c_sca.z);
                    vol_dens  = c_sca_max;
                    vol_max_d = c_sca_max;
                    vol_ext   += c_ext_const * cloud_dens;
                    vol_sca    = c_sca;
                    vol_col0   = c_in0_const * c_sca_max;
                    vol_col1   = c_in1_const * c_sca_max;
                    vol_c2     = r0_3232_512.w * c_sca_max;
                }
            }

            float3 acc_ext      = vol_ext;
            float3 acc_sun_w    = vol_sun_w;
            float3 acc_sca      = vol_sca;
            float  acc_c2       = vol_c2;
            float  acc_m2       = vol_col0.x;
            float  acc_m3       = vol_col0.y;
            float  acc_m6       = vol_col0.z;
            float  acc_w_d      = 0.0f;
            float2 acc_c1       = vol_col1;
            float  acc_norm_den = vol_max_d + fog_max_d;
            float  acc_w_num    = acc_norm_den;
            float  acc_amb_s    = mad(r0_3232_1152.y, vol_dens, fog_ext_scaled);

            float slice_z_norm = saturate((t_sample - r0_3200_16.x) * inv_depth_range);

            if (slice_z_norm < asfloat(0x3F800001u)) {
                uint z_bin = (uint)(32.0f * slice_z_norm);
                uint z6 = z_bin * 6u;
                uint word_bits = asuint(tex_light_grid.Load(int4(px_full, z6 + 5u, 0)).x);
                uint w_active = WaveActiveBitOr(word_bits);
                if (w_active != 0u) {
                    uint w_min = firstbitlow(w_active);
                    uint w_max = 31u - firstbithigh(w_active);
                    for (uint w_idx = w_min; w_idx <= w_max; ++w_idx) {
                        uint l_mask = asuint(tex_light_grid.Load(int4(px_full, z6 + w_idx, 0)).x);
                        uint wave_lmask = WaveActiveBitOr(l_mask);
                        while (wave_lmask != 0u) {
                            uint l_bit = firstbitlow(wave_lmask);
                            wave_lmask &= ~(1u << l_bit);
                            uint light_idx = (w_idx << 5u) + l_bit;
                            uint l_base = light_idx * 9u;

                            float3 lb0 = light_bounds[min(light_idx * 2u, MAX_ELEMENT)].xyz;
                            float3 lb1 = light_bounds[min(light_idx * 2u + 1u, MAX_ELEMENT)].xyz;

                            uint4 l_d2_0 = raw_load4(rv_t0_3200, (l_base + 2u) * 16u);
                            uint4 l_d2_1 = raw_load4(rv_t0_3200, (l_base + 2u) * 16u + 16u);
                            float4 l_m0  = asfloat(raw_load4(rv_t0_3200, (l_base + 7u) * 16u));
                            float4 l_m1  = asfloat(raw_load4(rv_t0_3200, (l_base + 7u) * 16u + 16u));
                            float4 l_m2  = asfloat(raw_load4(rv_t0_3200, (l_base + 7u) * 16u + 32u));
                            float4 l_m3  = asfloat(raw_load4(rv_t0_3200, (l_base + 7u) * 16u + 48u));

                            float3 l_pos = asfloat(l_d2_0.xyz);
                            uint lp0 = l_d2_0.w;
                            uint lp1 = l_d2_1.x;
                            uint lp2 = l_d2_1.y;
                            uint lp3 = l_d2_1.z;
                            uint lp4 = l_d2_1.w;

                            float3 dp = w_pos - l_pos;
                            float proj_z = dot(float3(l_m0.z, l_m1.z, l_m2.z), dp);
                            float proj_y = dot(float3(l_m0.y, l_m1.y, l_m2.y), dp);
                            float proj_x = dot(float3(l_m0.x, l_m1.x, l_m2.x), dp);

                            float k = (l_m3.z != 0.0f) ? l_m3.z : asfloat(0x38D1B717u);
                            float q = mad(-l_m3.z, proj_y, mad(l_m3.y, proj_z, 1.0f));
                            float dz = (sqrt(mad(k, 4.0f * proj_y, q * q)) - q) / (2.0f * k);
                            float dx = proj_z / mad(dz, l_m3.z, 1.0f);
                            float dy = proj_x / mad(l_m3.x, dx, mad(dz, l_m3.w, 1.0f));

                            float3 box_dist = ((lp4 & 4u) == 0u)
                                ? abs(float3(dy, dz, dx))
                                : (float3)length(float3(dy, dz, dx));

                            float s_x = exp(f16tof32(lp0 >> 16u) * log(saturate(l_m0.w * (1.0f - box_dist.x))));
                            float s_y = exp(f16tof32(lp0 & 0xFFFFu) * log(saturate(l_m1.w * (1.0f - box_dist.y))));
                            float s_z = exp(f16tof32(lp4 >> 16u) * log(saturate(l_m2.w * (1.0f - box_dist.z))));

                            uint l_vol_bits = raw_load(rv_t0_3200, (l_base + 6u) * 16u + 12u);
                            float atten_base = float(l_vol_bits & 255u) * (asfloat(0x3B808081u) * s_x * s_y * s_z);

                            uint4 l_d4 = raw_load4(rv_t0_3200, (l_base + 4u) * 16u);
                            float lp1_lo = f16tof32(lp1 & 0xFFFFu);
                            float lp1_hi = f16tof32(lp1 >> 16u);
                            float atten = atten_base;
                            if (lp1_lo != 0.0f && lp1_hi < 10000.0f) {
                                float3 v_uvw = float3(
                                    mad(f16tof32(l_d4.x >> 16u), dy, f16tof32(l_d4.x & 0xFFFFu)),
                                    mad(f16tof32(l_d4.w >> 16u), dz, f16tof32(l_d4.y >> 16u)),
                                    mad(f16tof32(l_d4.w & 0xFFFFu), dx, f16tof32(l_d4.y & 0xFFFFu))
                                );
                                float vol_tap = tex_light_vol.SampleLevel(s4, v_uvw, 0.0f).x;
                                float vol_gate = saturate(mad(vol_tap, lp1_hi, lp1_lo));
                                atten = saturate((atten_base - 1.0f + vol_gate) / vol_gate);
                            }

                            float3 l_col_a = lb0 * atten;
                            float3 l_col_b = lb1 * atten;
                            float  max_lcol = max(l_col_a.x, max(l_col_a.y, l_col_a.z));

                            uint  l_d5_hi = raw_load(rv_t0_3200, (l_base + 5u) * 16u + 12u);
                            float n_amb_s = f16tof32(lp2 >> 16u) * max_lcol;
                            float n_m3    = float((lp2 >> 8u) & 255u) * asfloat(0x3B808081u) * max_lcol;
                            float n_m2    = float(lp2 & 255u) * asfloat(0x3B808081u) * max_lcol;
                            float n_w_num = lp1_lo * max_lcol;
                            float n_c2    = f16tof32(l_d4.z & 0xFFFFu) * max_lcol;
                            float n_c1y   = f16tof32(l_d5_hi & 0xFFFFu) * max_lcol;
                            float n_c1x   = f16tof32(l_d5_hi >> 16u) * max_lcol;
                            float k_blend = float((lp3 >> 8u) & 31u) * asfloat(0x3D042108u);
                            float b_val   = float((lp3 >> 3u) & 31u) * asfloat(0x3D042108u);

                            acc_w_d = mad(atten_base, (b_val - acc_w_d) * (1.0f - k_blend), acc_w_d);

                            if ((lp3 & 3u) != 0u) {
                                float one_m_ab = 1.0f - atten_base;
                                acc_sun_w *= one_m_ab;
                                acc_m6    *= one_m_ab;

                                acc_sca      = mad(l_col_a  - acc_sca,      atten_base, acc_sca);
                                acc_ext      = mad(l_col_b  - acc_ext,      atten_base, acc_ext);
                                acc_amb_s    = mad(n_amb_s  - acc_amb_s,    atten_base, acc_amb_s);
                                acc_m3       = mad(n_m3     - acc_m3,       atten_base, acc_m3);
                                acc_m2       = mad(n_m2     - acc_m2,       atten_base, acc_m2);
                                acc_c1.y     = mad(n_c1y    - acc_c1.y,     atten_base, acc_c1.y);
                                acc_c1.x     = mad(n_c1x    - acc_c1.x,     atten_base, acc_c1.x);
                                acc_c2       = mad(n_c2     - acc_c2,       atten_base, acc_c2);
                                acc_norm_den = mad(max_lcol - acc_norm_den, atten_base, acc_norm_den);
                                acc_w_num    = mad(n_w_num  - acc_w_num,    atten_base, acc_w_num);
                            }
                        }
                    }
                }
            }

            bool pos_den = (acc_norm_den > 0.0f);
            float inv_norm = 1.0f / acc_norm_den;
            float n_amb_s = pos_den ? (inv_norm * acc_amb_s) : acc_amb_s;
            float n_w_num = pos_den ? (inv_norm * acc_w_num) : 1.0f;
            float n_c2    = pos_den ? (inv_norm * acc_c2)    : acc_c2;
            float n_c1x   = pos_den ? (inv_norm * acc_c1.x)  : acc_c1.x;
            float n_c1y   = pos_den ? (inv_norm * acc_c1.y)  : acc_c1.y;
            float n_m2    = pos_den ? (inv_norm * acc_m2)    : acc_m2;
            float n_m3    = pos_den ? (inv_norm * acc_m3)    : acc_m3;
            float n_m6    = pos_den ? (inv_norm * acc_m6)    : acc_m6;

            float shad_dist = saturate(mad(r0_3232_496.x, out_t_end, r0_3232_496.y));
            if (shad_dist < 1.0f && n_c1y != 0.0f && n_c1x != 0.0f) {
                uint c_base = asuint(r0_3232_2144.z) * 3u;
                float4 c_b0 = r0_3232_512 * n_c2;
                float3 n_uvw0 = mad(4.0f, float3(r0_3232_480_zw.x * pos_rel.x, r0_3232_480_zw.x * pos_rel.y, r0_3232_480_zw.y * pos_rel.z), float3(
                    asfloat(code_lut[min(c_base + 4u, 77u)]) * n_c2 - (c_b0.w - 1.0f) * c_b0.x,
                    asfloat(code_lut[min(c_base + 5u, 77u)]) * n_c2 - (c_b0.w - 1.0f) * c_b0.y,
                    asfloat(code_lut[min(c_base + 6u, 77u)]) * n_c2 - (c_b0.w - 1.0f) * c_b0.z
                ));
                float3 n_uvw1 = mad(4.0f, float3(r0_3232_480_zw.x * pos_rel.x, r0_3232_480_zw.x * pos_rel.y, r0_3232_480_zw.y * pos_rel.z), float3(
                    asfloat(code_lut[min(c_base + 7u, 77u)]) * n_c2 - c_b0.w * c_b0.x,
                    asfloat(code_lut[min(c_base + 8u, 77u)]) * n_c2 - c_b0.w * c_b0.y,
                    asfloat(code_lut[min(c_base + 9u, 77u)]) * n_c2 - c_b0.w * c_b0.z
                ));
                float tap0 = tex_light_vol.SampleLevel(s4, n_uvw0, 0.0f).x;
                float tap1 = tex_light_vol.SampleLevel(s4, n_uvw1, 0.0f).x;
                float blend_s = saturate(mad(c_b0.w, tap1 - tap0, tap0 - n_c1x) / n_c1y);
                float smooth_s = blend_s * blend_s * mad(-2.0f, blend_s, 3.0f);
                float scale_s = mad(1.0f - smooth_s, shad_dist, smooth_s);
                acc_ext *= scale_s;
                acc_sca *= scale_s;
            }

            float3 sky_p = float3(
                dot(sky_m.xyz, pos_rel) + sky_m.w,
                dot(sky_n.xyz, pos_rel) + sky_n.w,
                dot(sky_k.xyz, pos_rel) + sky_k.w
            );
            float2 sky_ndc = mad(sky_p.xy, 2.0f, -1.0f);
            float cloud_uv_fade = 1.0f;
            float3 cm_tap = float3(0.0f, 0.0f, 0.0f);
            if (max(abs(sky_ndc.x), abs(sky_ndc.y)) <= 1.0f) {
                cloud_uv_fade = saturate(10.0f * (max(abs(sky_ndc.x), abs(sky_ndc.y)) + asfloat(0xBF666666u)));
                cm_tap = tex_cloud_map.SampleLevel(s0, sky_p.xy, 1.0f).xyz;
            }
            float cloud_shadow = exp(asfloat(0xBFB8AA3Bu) * min(cm_tap.z, max(0.0f, cm_tap.y * sky_p.z - cm_tap.x)));
            float cloud_occ = mad(r0_3232_1088_yz.y - saturate(cloud_shadow + r0_3232_1088_yz.x), cloud_uv_fade, saturate(cloud_shadow + r0_3232_1088_yz.x));
            float dist_atten = saturate(mad(out_t_end, r0_3232_2960_zw.x, r0_3232_2960_zw.y));
            float shad_off = dist_atten * n_w_num;

            float3 shad_rgb = (float3)shad_off;
            if (sh_active != 0u && t_sample > r0_3232_2560.z) {
                float3 p_sh_rel = float3(dot(sh_col_x, pos_rel), dot(sh_col_y, pos_rel), dot(sh_col_z, pos_rel));
                CascadeSample cs_mid = eval_cascade_point(p_sh_rel, casc_m0, casc_m1, casc_m2, casc_m3, casc_o0, casc_o1, casc_o2, casc_o3, sh_zclip, casc_thresh, casc0_flag);

                float sh_step_fade = saturate(asfloat(0x3D924925u) * (out_t_end - 16.0f));
                float shad_steps = max(1.0f, round(mad(sh_slope, sh_step_fade, sh_base)));

                if (shad_steps > 1.0f) {
                    float inv_steps = 1.0f / shad_steps;
                    float t_next_w = out_t_end + dt;
                    float3 pos_a = mad(out_t_end, view_dir, -cam_pos);
                    float3 pos_b = mad(t_next_w,  view_dir, -cam_pos);
                    float3 sh_a = float3(dot(sh_col_x, pos_a), dot(sh_col_y, pos_a), dot(sh_col_z, pos_a));
                    float3 sh_b = float3(dot(sh_col_x, pos_b), dot(sh_col_y, pos_b), dot(sh_col_z, pos_b));
                    float3 sh_d = sh_b - sh_a;
                    float3 p_step0 = mad(jitter * inv_steps, sh_d, sh_a);
                    float3 p_stepN = mad((shad_steps - 1.0f + jitter) * inv_steps, sh_d, sh_a);

                    CascadeSample cs_a = eval_cascade_point(p_step0, casc_m0, casc_m1, casc_m2, casc_m3, casc_o0, casc_o1, casc_o2, casc_o3, sh_zclip, casc_thresh, casc0_flag);
                    CascadeSample cs_b = eval_cascade_point(p_stepN, casc_m0, casc_m1, casc_m2, casc_m3, casc_o0, casc_o1, casc_o2, casc_o3, sh_zclip, casc_thresh, casc0_flag);

                    if (cs_a.proj.z >= 0.0f && cs_a.proj.z <= 1.0f && abs(cs_a.metric) <= 0.5f) {
                        float3 sun_tint_a = (float3)1.0f;
                        float2 c_uv = cascade_uv(cs_mid.casc, cs_mid.proj);
                        if (tex_shad_mask.SampleLevel(s5, c_uv, 0.0f).x < cs_mid.proj.z)
                            sun_tint_a = tex_shad_tint.SampleLevel(s0, c_uv, 0.0f).xyz;

                        float2 uv_a = cascade_uv(cs_a.casc, cs_a.proj);
                        float2 uv_b = cascade_uv(cs_b.casc, cs_b.proj);
                        float  shad_sum = tex_shad_depth.SampleCmpLevelZero(s6, uv_a, cs_a.proj.z);
                        float  sc_m1 = shad_steps - 1.0f;

                        if (cs_a.casc == cs_b.casc) {
                            if (sc_m1 > 1.0f) {
                                float inv_m1 = 1.0f / sc_m1;
                                for (float s_idx = 1.0f; ; s_idx += 1.0f) {
                                    float f = s_idx * inv_m1;
                                    float2 uv_s = mad(f, uv_b - uv_a, uv_a);
                                    float  rz_s = mad(f, cs_b.proj.z - cs_a.proj.z, cs_a.proj.z);
                                    shad_sum += tex_shad_depth.SampleCmpLevelZero(s6, uv_s, rz_s);
                                    if (s_idx + 1.0f >= sc_m1)
                                        break;
                                }
                            }
                            shad_sum += tex_shad_depth.SampleCmpLevelZero(s6, uv_b, cs_b.proj.z);
                        } else {
                            if (sc_m1 > 1.0f) {
                                float inv_m1 = 1.0f / sc_m1;
                                float  ref_span = (cs_a.proj.z - jitter) * inv_steps;
                                float3 sh_span = sh_d * ref_span;
                                for (float s_idx = 1.0f; ; s_idx += 1.0f) {
                                    float f = s_idx * inv_m1;
                                    float3 p_s = mad(f, sh_span, p_step0);
                                    CascadeSample cs_s = eval_cascade_point(p_s, casc_m0, casc_m1, casc_m2, casc_m3, casc_o0, casc_o1, casc_o2, casc_o3, sh_zclip, casc_thresh, casc0_flag);
                                    float2 uv_s = cascade_uv(cs_s.casc, cs_s.proj);
                                    shad_sum += tex_shad_depth.SampleCmpLevelZero(s6, uv_s, cs_s.proj.z);
                                    if (s_idx + 1.0f >= sc_m1)
                                        break;
                                }
                            }
                            shad_sum += tex_shad_depth.SampleCmpLevelZero(s6, uv_b, cs_b.proj.z);
                        }
                        shad_rgb = (shad_sum * inv_steps) * sun_tint_a;
                    }
                } else {
                    if (cs_mid.proj.z >= 0.0f && cs_mid.proj.z <= 1.0f && abs(cs_mid.metric) <= 0.5f) {
                        float2 c_uv = cascade_uv(cs_mid.casc, cs_mid.proj);
                        float2 aabb_z = tex_shad_aabb.SampleLevel(s5, c_uv, 0.0f).xy;
                        if (cs_mid.proj.z <= aabb_z.y) {
                            float3 sun_tint_a = (float3)1.0f;
                            if (tex_shad_mask.SampleLevel(s5, c_uv, 0.0f).x < cs_mid.proj.z)
                                sun_tint_a = tex_shad_tint.SampleLevel(s0, c_uv, 0.0f).xyz;
                            if (cs_mid.proj.z >= aabb_z.x)
                                shad_rgb = tex_shad_depth.SampleCmpLevelZero(s6, c_uv, cs_mid.proj.z) * sun_tint_a;
                            else
                                shad_rgb = sun_tint_a;
                        } else {
                            shad_rgb = float3(0.0f, 0.0f, 0.0f);
                        }
                    }
                }
            }

            float3 shadow_lit = mad(r0_3232_2560.w, shad_rgb - shad_off, shad_off);
            float  shad_dir_factor = (sh_active == 0u) ? n_w_num : 1.0f;

            float2 sky_s_uv = mad(r0_256_1996.z, pos_rel.xy, r0_256_1996.xy);
            float3 sky_a0 = tex_sky_a0.SampleLevel(s0, float3(sky_s_uv, 0.0f), 0.0f).xyz;
            float3 sky_a1 = tex_sky_a1.SampleLevel(s0, float3(sky_s_uv, 0.0f), 0.0f).xyz;
            float  fog_log = log(mad(r0_3232_2848_y, t_sample, 1.0f));
            float  fog_h_t = r0_256_1024.x * fog_log;
            float3 lut_1d  = tex_lut_1d.SampleLevel(s0, exp(0.25f * log(asfloat(0x3903126Fu) * pos_rel.z)), 0.0f).xyz;
            float  fog_z_bias = saturate(r0_3232_2144.w * pos_rel.z);

            float3 ao_fade = mad(r0_352_144 - 1.0f, acc_w_d, 1.0f);
            float3 sky_rgb = mad(sky_a0 - sky_a1, fog_z_bias, sky_a1) * (asfloat(0x3F62DFCFu) * r0_192_8) * n_w_num;
            if (fog_h_t < 1.0f) {
                float  gi_z = max(0.0f, fog_h_t - inv_max_gi_s);
                float  gi_blend = saturate(asfloat(0x419FFFFEu) * (fog_h_t + asfloat(0xBF733333u)));
                float3 gi_tap = max(0.0f, tex_gi_vol.SampleLevel(s0, float3(uv, gi_z), 0.0f).xyz * asfloat(0x3F62DFCFu));
                float3 gi_rgb = gi_tap * r0_192_8;
                sky_rgb = mad(sky_rgb / n_w_num - gi_rgb, gi_blend, gi_rgb) * n_w_num;
            }

            float max_sca = max(acc_sca.x, max(acc_sca.y, acc_sca.z));
            float aniso = saturate(-2.0f * mad(r0_3232_1104_zw.x, max_sca, -1.0f)) * n_amb_s;
            float hg1 = (1.0f - aniso * aniso) / exp(1.5f * log(mad(c2_sum, aniso, 1.0f + aniso * aniso)));
            float ext_w = asfloat(0x3DA2F983u) * (hg1 * r0_3232_2368_z);

            float3 ambient_col = float3(0.0f, 0.0f, 0.0f);
            if (n_m2 > 0.0f)
                ambient_col = tex_sky.SampleLevel(s0, float2(0.3125f * n_m3, sky_phase), 0.0f).xyz * n_m2;
            if (n_m6 > 0.0f)
                ambient_col = mad(sun_scatter_col, saturate(1.25f * height_fade) * n_m6, ambient_col);

            float  g_rad = length(pos_rel);
            float2 g_uv  = mad(r0_3232_2224.zw, pos_rel.xy, r0_3232_2224.xy);
            float  g_lod = max(0.0f, r0_3232_1104_zw.y + 1.0f + log(pos_rel.z / r0_3232_2208_z));
            float3 g_map = tex_ground.SampleLevel(s3, g_uv, g_lod).xyz;
            float3 g_col = mad(r0_3232_2176, g_map, r0_3232_2880_yzw);
            float  g_fade = mad(g_rad - r0_3232_2240.z, saturate(mad(g_rad, r0_3232_2240.x, r0_3232_2240.y)), r0_3232_2240.z);
            float  g_occ  = exp(r0_3232_2192_yzw.z * log(saturate(1.0f - mad(r0_3232_2192_yzw.y, pos_rel.z, r0_3232_2192_yzw.x))));
            float  g_smooth = 1.0f;
            if (r0_3232_2256.z != -1.0f) {
                float st_t = saturate((r0_3232_2256.z * length(pos_rel.xy - r0_3232_2256.xy) - r0_3232_2256.w) / (1.0f - r0_3232_2256.w));
                g_smooth = mad(st_t * st_t, mad(-2.0f, st_t, 3.0f), asfloat(0x38D1B717u));
            }
            float3 g_rgb = g_col * (g_occ * g_fade * g_smooth);

            float t_c = saturate((cloud_occ - 0.5f) * 2.0f);
            float sky_ph = mad(0.5f, 1.0f - cloud_occ, cloud_occ) * phase_mix * sky_phase;
            float3 m_rgb = lut_1d * cloud_occ * r0_3232_2144.xyz * mad(t_c, ambient_col, ext_w);
            float3 g_b   = (m_rgb + r0_352_144 * sky_ph) * shadow_lit;

            float3 g_b_ao = mad(g_b, ao_fade, shad_dir_factor * g_rgb);
            float3 s_sky  = mad(g_b_ao, n_w_num, sky_rgb);
            float3 s_emis = mad(shad_dir_factor * g_rgb, n_w_num, acc_sun_w);

            float  c_clamp_em = saturate(1.333333f * (cloud_occ - 0.25f));
            float3 cloud_em   = clamp(fog_amb_col * c_clamp_em, 0.0f, r0_288_1224) * n_w_num;
            float3 slice_rad  = mad(cloud_em, shad_dir_factor, mad(s_sky, acc_sca, s_emis * acc_sun_w));

            float t_next = out_t_end + dt;
            float3 sum_max_c = acc_sun_w + acc_sca;
            float  cloud_max_tap = max(sum_max_c.x, max(sum_max_c.y, sum_max_c.z));

            float3 ext_safe = max(asfloat(0x358637BDu), acc_ext);
            if (out_t_end < t_scene_depth && t_scene_depth < t_next) {
                float dt_part = t_scene_depth - out_t_end;
                float3 tr_part = exp(asfloat(0xBFB8AA3Bu) * dt_part * acc_ext);
                out_scene_in += ((1.0f - tr_part) * slice_rad / ext_safe) * out_trans;
                out_scene_tr *= tr_part;
                out_scene_hit = 1u;
            }

            float3 tr_step = exp(asfloat(0xBFB8AA3Bu) * dt * acc_ext);
            float3 in_step = (1.0f - tr_step) * slice_rad / ext_safe;
            float3 next_inscatter = mad(in_step, out_trans, out_inscatter);
            float3 next_trans     = out_trans * tr_step;

            float max_in_step = max(in_step.x, max(in_step.y, in_step.z));
            float w_depth = max(asfloat(0x2B8CBCCCu), max_in_step);
            float t_r2 = next_trans.r * next_trans.r;
            float next_t_hit = mad(t_r2 * t_r2, out_t_end - out_t_hit, out_t_hit);
            float next_depth_acc = mad(w_depth, out_t_end, out_depth_acc);
            float next_ext_acc   = out_ext_acc + w_depth;
            float next_steps     = out_steps + 1.0f;

            float gi_slice_t = saturate(t_next / fog_scale);
            if (gi_slice_t < 1.0f) {
                float  dens_z = max(0.0f, fog_h_t - inv_max_gi_s);
                float  dens_tap = tex_dens3d.SampleLevel(s0, float3(uv, dens_z), 0.0f).x;
                int3   ext_coord = int3(min(float2(r1_0_272.x - 1.0f, r1_0_272.y - 1.0f), floor(uv * r1_0_272.xy)), min(r1_0_272.z - 1.0f, floor(r1_0_272.z * fog_h_t)));
                float  ext_tap  = tex_ext3d.Load(int4(ext_coord, 0)).x;
                float  max_tr_c = max(next_trans.r, max(next_trans.g, next_trans.b));
                float  cand_a = saturate(dens_tap - saturate(1.0f - out_t_vol) * fog_h_t) * (r0_3232_2448.z - 1.0f) + 1.0f;
                float  cand_0 = cand_a * mad(fog_h_t, r0_3232_2448.y, 1.0f) * r0_3232_2448.x;
                float  cand_1 = mad(0.1f, 1.0f - max_tr_c, 1.0f) * max(0.0f, ext_tap - max(0.0f, t_next - mad(exp(r1_0_328.x * r1_0_328.z * float(ext_coord.z)) - 1.0f, -r1_0_328.x, t_next)));
                out_t_vol = max(0.0f, out_t_vol - dens_tap);
                dt_cur = max(0.1f, min(cand_0, cand_1));
            } else {
                dt_cur = max(0.1f, dt);
            }

            if (same_max_depth) {
                int k0 = (int)(68.0f * slice_fog_depth.x * log(mad(saturate(out_t_end * slice_fog_invz), slice_fog_depth.y, 1.0f)));
                int k1 = (int)(68.0f * slice_fog_depth.x * log(mad(saturate(t_next    * slice_fog_invz), slice_fog_depth.y, 1.0f)));
                for (int k = k0; k < k1; ++k) {
                    uav_scatter[int3(tx, ty, k)] = float4(next_inscatter, 0.0f);
                    uav_trans[int3(tx, ty, k)]   = float4(next_trans, 1.0f);
                }
            }

            if (t_next <= d_cloud)
                out_cloud_max = max(out_cloud_max, cloud_max_tap);

            out_inscatter = next_inscatter;
            out_trans     = next_trans;
            out_depth_acc = next_depth_acc;
            out_ext_acc   = next_ext_acc;
            out_t_hit     = next_t_hit;
            out_t_end     = t_next;
            out_steps     = next_steps;
            out_scene_acc = vol_hit_flag;

            ++step_count;
            if (all(next_trans <= fog_cutoff) || t_next > t_clamped_max || vol_hit_flag != 0.0f || step_count > 9999)
                break;
        }
    }

    if (same_max_depth) {
        float2 tail_fog_depth = asfloat(raw_load2(rv_t0_256, 592u));
        float  tail_invz = 1.0f / asfloat(raw_load(rv_t0_256, 576u));
        int k_tail = (int)(68.0f * tail_fog_depth.x * log(mad(saturate(out_t_end * tail_invz), tail_fog_depth.y, 1.0f)));
        if (k_tail < 68) {
            int k_max = (int)(68.0f * tail_fog_depth.x * log(mad(saturate(t_clamped_max * tail_invz), tail_fog_depth.y, 1.0f)));
            for (int k = k_tail; k < 68; ++k) {
                uav_scatter[int3(tx, ty, k)] = float4(out_inscatter, 0.0f);
                uav_trans[int3(tx, ty, k)]   = float4(out_trans, (k > k_max) ? 0.0f : 1.0f);
            }
        }
    }

    float inv_one_minus_cutoff = 1.0f / (1.0f - fog_cutoff);
    float3 sc_trans_a = saturate((out_trans    - fog_cutoff) * inv_one_minus_cutoff);
    float3 sc_trans_b = saturate((out_scene_tr - fog_cutoff) * inv_one_minus_cutoff);

    float  d_cam_post = asfloat(raw_load(rv_t1_64, 56u));
    float2 r0_3232_2576 = asfloat(raw_load2(rv_t0_3232, 2576u));

    float3 fin_in        = out_inscatter;
    float3 fin_sc_tr     = sc_trans_a;
    float  fin_depth_acc = out_depth_acc;
    float  fin_ext_acc   = out_ext_acc;
    float  fin_hit_t     = (out_t_hit > t_start_water) ? min(out_t_hit, depth_orig) : depth_orig;

    if (out_scene_acc > 0.0f && d_cam_post < out_t_end) {
        float2 env_p = mad(out_t_end, view_dir.xy, -cam_pos.xy);
        float2 env_uv_off = asfloat(raw_load2(rv_t0_288, 1760u));
        float2 env_uv_add = asfloat(raw_load2(rv_t0_288, 1772u));
        float2 env_uv = mad(env_uv_off, env_p, env_uv_add);
        float3 env_tap = load_srv_t2d(tbl0, 608u).SampleLevel(s0, env_uv, 0.0f).xyz;
        float  env_gain = asfloat(raw_load(rv_t0_192, 8u));
        float3 env_col = env_tap * env_gain;
        float  max_env = max(env_col.x, max(env_col.y, env_col.z));
        float  w_fade  = max(asfloat(0x3D4CCCCDu), saturate(mad(out_t_end, r0_3232_2576.x, r0_3232_2576.y)));
        fin_in = mad(env_col * fin_sc_tr, w_fade, fin_in);
        fin_depth_acc = mad(max_env, out_t_end, fin_depth_acc);
        fin_ext_acc += max_env;
        fin_sc_tr = float3(0.0f, 0.0f, 0.0f);
    }

    bool   use_scene_slice = (sky_flag == 0u || out_scene_hit != 0u);
    float3 fin_sc_in = use_scene_slice ? out_scene_in : fin_in;
    float3 fin_sc_ta = use_scene_slice ? sc_trans_b   : fin_sc_tr;
    float3 fin_tr    = fin_sc_tr;

    if (2.0f * r0_3232_2320_w > depth_orig) {
        float w_fade_d = max(asfloat(0x3D4CCCCDu), saturate(mad(depth_orig, r0_3232_2576.x, r0_3232_2576.y)));
        fin_tr *= w_fade_d;
    }

    float fin_depth = (fin_ext_acc != 0.0f)
        ? ((fin_ext_acc > 0.0f) ? (fin_depth_acc / fin_ext_acc) : fin_depth_acc)
        : fin_hit_t;

    float4 rp0 = asfloat(raw_load4(rv_t1_640, 416u));
    float4 rp1 = asfloat(raw_load4(rv_t1_640, 432u));
    float4 rp2 = asfloat(raw_load4(rv_t1_640, 448u));
    float4 rp3 = asfloat(raw_load4(rv_t1_640, 464u));
    float3 p_reproj = fin_depth * view_dir;
    float  rw_x = rp0.x * p_reproj.x + rp1.x * p_reproj.y + rp2.x * p_reproj.z + rp3.x;
    float  rw_y = rp0.y * p_reproj.x + rp1.y * p_reproj.y + rp2.y * p_reproj.z + rp3.y;
    float  rw_w = rp0.w * p_reproj.x + rp1.w * p_reproj.y + rp2.w * p_reproj.z + rp3.w;
    float2 ndc_prev = float2(rw_x, rw_y) / rw_w;
    float2 mot_uv = float2(mad(0.5f, ndc_prev.x, 0.5f - uv.x), mad(-0.5f, ndc_prev.y, 0.5f - uv.y));

    float  post_gain = asfloat(raw_load(rv_t0_192, 4u));
    float  fin_tr_gain = max(asfloat(0x3D4CCCCDu), saturate(mad(fin_depth, r0_3232_2576.x, r0_3232_2576.y)));

    float3 out_r_in = fin_in * post_gain;
    float3 out_r_sc = fin_sc_in * post_gain;
    float3 out_r_tr = fin_tr;
    float3 out_r_ta = fin_sc_ta * fin_tr_gain;

    load_uav_t2d(tbl1, 512u)[uint2(tx, ty)] = float4(out_r_in, 0.0f);
    load_uav_t2d(tbl1, 448u)[uint2(tx, ty)] = float4(out_r_sc, 0.0f);
    load_uav_t2d(tbl1, 320u)[uint2(tx, ty)] = float4(out_r_tr, 0.0f);
    load_uav_t2d(tbl1, 288u)[uint2(tx, ty)] = float4(out_r_ta, 0.0f);
    load_uav_t2d(tbl1, 480u)[uint2(tx, ty)] = float4(mot_uv.x, mot_uv.y, fin_depth, out_ext_acc / max(1.0f, out_steps));

    RWTexture2D<float4> uav_576 = load_uav_t2d(tbl1, 576u);
    float4 old_576 = uav_576[uint2(tx, ty)];
    uav_576[uint2(tx, ty)] = float4(max(asfloat(0x358637BDu), out_cloud_max), old_576.yzw);

    RWTexture2D<float4> uav_416 = load_uav_t2d(tbl1, 416u);
    float4 old_416 = uav_416[uint2(tx, ty)];
    float  luma_in  = dot(out_r_in, float3(asfloat(0x3E59999Au), asfloat(0x3F372474u), asfloat(0x3D93A92Au)));
    float  max_tr_f = max(out_r_tr.x, max(out_r_tr.y, out_r_tr.z));
    uav_416[uint2(tx, ty)] = float4(mad(old_416.x, max_tr_f, luma_in), old_416.yzw);

    load_uav_t2d(tbl1, 544u)[uint2(tx, ty)] = float4(0.0f, 0.0f, 0.0f, 0.0f);
}
