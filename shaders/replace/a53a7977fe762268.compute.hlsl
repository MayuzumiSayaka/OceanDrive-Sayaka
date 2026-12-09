// a53a7977fe762268, compute: Irradiance / reflection clipmap probe lighting, direct lighting (CSM + clustered local lights + decals), volumetrics/clouds/water, and sky octahedral tile pass.
// [numthreads(64, 1, 1)], native Wave32 (zero Wave64 emulation), groupshared uint gs_tile_sum, WaveActiveSum / WaveActiveBitOr scalarization.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (12 dwords: ud[1].x = Table 0, ud[1].y = Table 1, ud[2].x = group-base x)
// - s0..s3, s5..s6 space0: immediate SamplerState
// - s4 space0: immediate SamplerComparisonState
// - t252, t253 space1: descriptor table lists & view buffer byte shifts

static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

cbuffer UserData : register(b0, space0) { uint4 ud[3]; };

SamplerState           s0 : register(s0, space0);
SamplerState           s1 : register(s1, space0);
SamplerState           s2 : register(s2, space0);
SamplerState           s3 : register(s3, space0);
SamplerComparisonState s4 : register(s4, space0);
SamplerState           s5 : register(s5, space0);
SamplerState           s6 : register(s6, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

groupshared uint gs_tile_sum;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint tbl_base, uint byte_off) {
    return table_lists.Load(min(((tbl_base + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_raw(uint tbl_base, uint byte_off) {
    uint w = table_word(tbl_base, byte_off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(min(w, SHIFT_MASK) << 2u, MAX_BYTE));
    return v;
}

RawView make_cbv(uint tbl_base, uint byte_off) {
    uint w = table_word(tbl_base, byte_off);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : 0u;
    return v;
}

uint raw_addr(uint base, uint off) {
    uint at = base + off;
    return min((at < base) ? off : at, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load (raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint  cbv_load1(RawView v, uint off) { return v.buf.Load (min(v.base + off, MAX_BYTE)); }
uint2 cbv_load2(RawView v, uint off) { return v.buf.Load2(min(v.base + off, MAX_BYTE)); }
uint3 cbv_load3(RawView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

Texture2D<float4> heap_tex2d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Texture2DArray<float4> heap_tex2d_arr(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Texture1D<float4> heap_tex1d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Texture3D<uint4> heap_tex3d_u(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

TextureCube<float4> heap_cube(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Buffer<uint4> heap_ubuf(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

Buffer<float4> heap_fbuf(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

RWTexture2D<float4> heap_rwtex2d(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

RWBuffer<float4> heap_rwbuf(uint tbl_base, uint byte_off) {
    return ResourceDescriptorHeap[min(table_word(tbl_base, byte_off), VIEW_TITLE_LIMIT)];
}

struct FrameCtx {
    RawView r_shadow_casters; // tbl0 +0    (%8745)
    RawView r_decals;         // tbl0 +128  (%11558)
    RawView r_cluster_hdr;    // tbl0 +192  (%7488)
    RawView r_decal_clusters; // tbl0 +448  (%11541)
    RawView r_exposure;       // tbl0 +544  (%551)
    RawView r_frame;          // tbl0 +640  (%37)
    RawView r_sky_cfg;        // tbl0 +736  (%1068)
    RawView r_lights;         // tbl0 +800  (%1073)
    RawView r_vol_light_cfg;  // tbl0 +832  (%1072)
    RawView r_light_colors;   // tbl0 +864  (%1074)
    RawView r_probe_sh;       // tbl0 +1024 (%2779)
    RawView r_cluster_info;   // tbl0 +1152 (%7457)

    RawView c_atmo;           // tbl0 +2944 (%1075)
    RawView c_froxel;         // tbl0 +2976 (%1077)
    RawView c_world;          // tbl0 +3008 (%752)
    RawView c_caustics;       // tbl0 +3072 (%1071)

    RawView r1_water_cfg;     // tbl1 +32   (%1069)
    RawView r1_water_lights;  // tbl1 +256  (%1076)
    RawView c1_sun;           // tbl1 +448  (%1070)
    RawView c1_cam;           // tbl1 +480  (%89)
    RawView c1_view;          // tbl1 +512  (%108)

    Buffer<uint4>  b_irrad_grid;     // tbl0 +64   (%1232)
    Buffer<float4> b_froxel_colors;  // tbl0 +384  (%1044)
    Buffer<uint4>  b_refl_grid;      // tbl0 +704  (%144)
    Buffer<uint4>  b_light_clusters; // tbl0 +992  (%1024)
    Buffer<float4> b_refl_conf;      // tbl0 +1056 (%4095)

    Texture2D<float4>      t_cloud_refl_a;  // tbl0 +1216 (%6965)
    Texture2D<float4>      t_sky_dome;      // tbl0 +1312 (%21546)
    Texture2D<float4>      t_caustic1_b;    // tbl0 +1408 (%1032)
    Texture2D<float4>      t_csm_cmp;       // tbl0 +1440 (%7889)
    Texture2D<float4>      t_vol_shadow;    // tbl0 +1472 (%1040)
    Texture2D<float4>      t_caustic0_b;    // tbl0 +1504 (%1030)
    Texture2DArray<float4> t_sky_sh1;       // tbl0 +1568 (%1045)
    Texture2D<float4>      t_cloud_shadow;  // tbl0 +1600 (%1041)
    Texture2D<float4>      t_atmo_scatter;  // tbl0 +1632 (%1039)
    Texture2DArray<float4> t_sky_sh0;       // tbl0 +1664 (%1022)
    Texture2D<float4>      t_csm_tint;      // tbl0 +1696 (%7905)
    Texture2D<float4>      t_decal_a;       // tbl0 +1728 (%11976)
    Texture2D<float4>      t_csm_depth;     // tbl0 +1824 (%7877)
    Texture2D<float4>      t_albedo_lum;    // tbl0 +1888 (%657)
    Texture2D<float4>      t_spec_lut;      // tbl0 +1920 (%8348)
    Texture2D<float4>      t_irrad_depth;   // tbl0 +1984 (%1233)
    Texture3D<uint4>       t_froxel_grid;   // tbl0 +2016 (%1043)
    Texture2D<float4>      t_refl_depth;    // tbl0 +2080 (%4096)
    Texture2D<float4>      t_caustic1_a;    // tbl0 +2112 (%1029)
    Texture2D<float4>      t_fog_shadow;    // tbl0 +2144 (%1027)
    Texture2D<float4>      t_milky_way;     // tbl0 +2176 (%21741)
    Texture2D<float4>      t_fog_noise;     // tbl0 +2240 (%12131)
    TextureCube<float4>    tc_env0;         // tbl0 +2272 (%1046)
    Texture2D<float4>      t_brdf_lut;      // tbl0 +2304 (%4720)
    Texture2D<float4>      t_decal_b;       // tbl0 +2400 (%11943)
    Texture2D<float4>      t_cloud_refl_b;  // tbl0 +2560 (%6977)
    TextureCube<float4>    tc_env1;         // tbl0 +2624 (%1047)
    Texture1D<float4>      t_atmo_lut1d;    // tbl0 +2656 (%1033)
    Texture2D<float4>      t_irrad_atlas;   // tbl0 +2688 (%1234)
    Texture2D<float4>      t_caustic0_a;    // tbl0 +2720 (%1031)
    TextureCube<float4>    tc_stars;        // tbl0 +2880 (%21742)

    Buffer<uint4>          b1_tiles;        // tbl1 +0   (%62)
    Buffer<uint4>          b1_tile_water;   // tbl1 +96  (%693)
    Buffer<uint4>          b1_gbuffer;      // tbl1 +224 (%369)
    Texture2D<float4>      t1_depth;        // tbl1 +288 (%398)
    Texture2DArray<float4> t1_decal_arr;    // tbl1 +352 (%11916)
};

FrameCtx load_frame_ctx(uint tbl0, uint tbl1) {
    FrameCtx c;
    c.r_shadow_casters = make_raw(tbl0, 0u);
    c.r_decals         = make_raw(tbl0, 128u);
    c.r_cluster_hdr    = make_raw(tbl0, 192u);
    c.r_decal_clusters = make_raw(tbl0, 448u);
    c.r_exposure       = make_raw(tbl0, 544u);
    c.r_frame          = make_raw(tbl0, 640u);
    c.r_sky_cfg        = make_raw(tbl0, 736u);
    c.r_lights         = make_raw(tbl0, 800u);
    c.r_vol_light_cfg  = make_raw(tbl0, 832u);
    c.r_light_colors   = make_raw(tbl0, 864u);
    c.r_probe_sh       = make_raw(tbl0, 1024u);
    c.r_cluster_info   = make_raw(tbl0, 1152u);

    c.c_atmo           = make_cbv(tbl0, 2944u);
    c.c_froxel         = make_cbv(tbl0, 2976u);
    c.c_world          = make_cbv(tbl0, 3008u);
    c.c_caustics       = make_cbv(tbl0, 3072u);

    c.r1_water_cfg     = make_raw(tbl1, 32u);
    c.r1_water_lights  = make_raw(tbl1, 256u);
    c.c1_sun           = make_cbv(tbl1, 448u);
    c.c1_cam           = make_cbv(tbl1, 480u);
    c.c1_view          = make_cbv(tbl1, 512u);

    c.b_irrad_grid     = heap_ubuf(tbl0, 64u);
    c.b_froxel_colors  = heap_fbuf(tbl0, 384u);
    c.b_refl_grid      = heap_ubuf(tbl0, 704u);
    c.b_light_clusters = heap_ubuf(tbl0, 992u);
    c.b_refl_conf      = heap_fbuf(tbl0, 1056u);

    c.t_cloud_refl_a   = heap_tex2d(tbl0, 1216u);
    c.t_sky_dome       = heap_tex2d(tbl0, 1312u);
    c.t_caustic1_b     = heap_tex2d(tbl0, 1408u);
    c.t_csm_cmp        = heap_tex2d(tbl0, 1440u);
    c.t_vol_shadow     = heap_tex2d(tbl0, 1472u);
    c.t_caustic0_b     = heap_tex2d(tbl0, 1504u);
    c.t_sky_sh1        = heap_tex2d_arr(tbl0, 1568u);
    c.t_cloud_shadow   = heap_tex2d(tbl0, 1600u);
    c.t_atmo_scatter   = heap_tex2d(tbl0, 1632u);
    c.t_sky_sh0        = heap_tex2d_arr(tbl0, 1664u);
    c.t_csm_tint       = heap_tex2d(tbl0, 1696u);
    c.t_decal_a        = heap_tex2d(tbl0, 1728u);
    c.t_csm_depth      = heap_tex2d(tbl0, 1824u);
    c.t_albedo_lum     = heap_tex2d(tbl0, 1888u);
    c.t_spec_lut       = heap_tex2d(tbl0, 1920u);
    c.t_irrad_depth    = heap_tex2d(tbl0, 1984u);
    c.t_froxel_grid    = heap_tex3d_u(tbl0, 2016u);
    c.t_refl_depth     = heap_tex2d(tbl0, 2080u);
    c.t_caustic1_a     = heap_tex2d(tbl0, 2112u);
    c.t_fog_shadow     = heap_tex2d(tbl0, 2144u);
    c.t_milky_way      = heap_tex2d(tbl0, 2176u);
    c.t_fog_noise      = heap_tex2d(tbl0, 2240u);
    c.tc_env0          = heap_cube(tbl0, 2272u);
    c.t_brdf_lut       = heap_tex2d(tbl0, 2304u);
    c.t_decal_b        = heap_tex2d(tbl0, 2400u);
    c.t_cloud_refl_b   = heap_tex2d(tbl0, 2560u);
    c.tc_env1          = heap_cube(tbl0, 2624u);
    c.t_atmo_lut1d     = heap_tex1d(tbl0, 2656u);
    c.t_irrad_atlas    = heap_tex2d(tbl0, 2688u);
    c.t_caustic0_a     = heap_tex2d(tbl0, 2720u);
    c.tc_stars         = heap_cube(tbl0, 2880u);

    c.b1_tiles         = heap_ubuf(tbl1, 0u);
    c.b1_tile_water    = heap_ubuf(tbl1, 96u);
    c.b1_gbuffer       = heap_ubuf(tbl1, 224u);
    c.t1_depth         = heap_tex2d(tbl1, 288u);
    c.t1_decal_arr     = heap_tex2d_arr(tbl1, 352u);
    return c;
}

float clamp_frac(float x) {
    float f = frac(x);
    return (f >= 1.0f) ? asfloat(0x3f7fffffu) : f;
}

uint pcg_advance(uint h) {
    return (h & 0x00FFFFFFu) * 12616645u + 1013904223u;
}

// Fast polynomial octahedral projection mapping unit direction `d` to [-1, 1]^2.
float2 oct_encode_dir(float3 d) {
    float ax = abs(d.x);
    float ay = abs(d.y);
    float mx = max(ax, ay);
    float mn = min(ax, ay);
    float r  = mn / (mx + 5.4210109e-20f);
    float s  = ((((-0.025139097f * r + 0.041903883f) * r + 0.08817707f) * r - 0.24733374f) * r + 0.0061572017f) * r + 0.63622653f;
    float p  = (ax < ay) ? (0.99999595f - s * r) : (s * r + 4.0675855e-06f);
    float sz = sqrt(max(0.0f, 1.0f - abs(d.z)));
    float t1 = sz * (1.0f - p);
    float t2 = sz * p;
    float u  = (d.z > 0.0f) ? (1.0f - sz * p) : t1;
    float v  = (d.z > 0.0f) ? (1.0f - t1) : t2;
    return float2(d.x < 0.0f ? -u : u, d.y < 0.0f ? -v : v);
}

// Fast exponential transmission curve with sign preservation on steep slopes (from c_world.x).
float eval_exp_falloff_factor(float inv_range, bool neg_flag) {
    float v2 = inv_range * 2.0f;
    uint bits = asuint(v2);
    uint exp_b = (bits >> 23u) & 255u;
    uint man_b = bits & 8388607u;
    uint cls = (exp_b == 255u) ? 9u : ((exp_b == 0u) ? ((man_b == 0u) ? 6u : 7u) : 8u);
    if ((bits >> 31u) != 0u) cls = 11u - cls;
    if (exp_b == 255u && man_b != 0u) cls = ((bits & 4194304u) != 0u) ? 1u : 0u;
    bool take_abs = ((516u >> cls) & 1u) != 0u;
    return (take_abs && neg_flag) ? abs(v2) : v2;
}

float eval_exp_falloff_abs(float inv_range) {
    float v2 = inv_range * 2.0f;
    uint bits = asuint(v2);
    uint exp_b = (bits >> 23u) & 255u;
    uint man_b = bits & 8388607u;
    uint cls = (exp_b == 255u) ? 9u : ((exp_b == 0u) ? ((man_b == 0u) ? 6u : 7u) : 8u);
    if ((bits >> 31u) != 0u) cls = 11u - cls;
    if (exp_b == 255u && man_b != 0u) cls = ((bits & 4194304u) != 0u) ? 1u : 0u;
    return (((516u >> cls) & 1u) != 0u) ? abs(v2) : v2;
}

// Evaluate 9-band SH7 from packed 56-byte probe buffer (`r_probe_sh`).
float3 eval_sh7_raw(RawView sh_buf, uint probe_id, float3 n) {
    uint base_off = probe_id * 56u;
    uint4 s0w = raw_load4(sh_buf, base_off);
    uint4 s1w = raw_load4(sh_buf, base_off + 16u);
    uint4 s2w = raw_load4(sh_buf, base_off + 32u);
    uint2 s3w = raw_load2(sh_buf, base_off + 48u);

    float3 c = float3(
        f16tof32(s0w.x),
        f16tof32(s0w.x >> 16u),
        f16tof32(s0w.y)
    ) * 0.88622755f;

    float3 ny = float3(f16tof32(s0w.y >> 16u), f16tof32(s0w.z),        f16tof32(s0w.z >> 16u));
    float3 nz = float3(f16tof32(s0w.w),        f16tof32(s0w.w >> 16u), f16tof32(s1w.x));
    float3 nx = float3(f16tof32(s1w.x >> 16u), f16tof32(s1w.y),        f16tof32(s1w.y >> 16u));

    c += ny * (-1.0233277f * n.y);
    c += nz * (-1.0233277f * n.z);
    c += nx * (-1.0233277f * n.x);

    float3 m20 = float3(f16tof32(s1w.z),        f16tof32(s1w.z >> 16u), f16tof32(s1w.w));
    float3 m21 = float3(f16tof32(s1w.w >> 16u), f16tof32(s2w.x),        f16tof32(s2w.x >> 16u));
    float3 m22 = float3(f16tof32(s2w.y),        f16tof32(s2w.y >> 16u), f16tof32(s2w.z));
    float3 m23 = float3(f16tof32(s2w.z >> 16u), f16tof32(s2w.w),        f16tof32(s2w.w >> 16u));
    float3 m24 = float3(f16tof32(s3w.x),        f16tof32(s3w.x >> 16u), f16tof32(s3w.y));

    c += m20 * ( 0.85808522f * n.x * n.y);
    c += m21 * (-0.85808522f * n.y * n.z);
    c += m22 * ( 0.78539819f * (0.94617599f * n.z * n.z - 0.31539199f));
    c += m23 * (-0.85808522f * n.x * n.z);
    c += m24 * ( 0.42904261f * (n.x * n.x - n.y * n.y));
    return max(0.0f, c);
}

// Evaluate 7-slice SH7 from clipmap fallback texture array (`t_sky_sh0`).
float3 eval_sh7_texarray(Texture2DArray<float4> tex, float2 uv, float3 n) {
    float4 sh0 = tex.SampleLevel(s2, float3(uv, 0.0f), 0.0f);
    float4 sh1 = tex.SampleLevel(s2, float3(uv, 1.0f), 0.0f);
    float4 sh2 = tex.SampleLevel(s2, float3(uv, 2.0f), 0.0f);
    float4 sh3 = tex.SampleLevel(s2, float3(uv, 3.0f), 0.0f);
    float4 sh4 = tex.SampleLevel(s2, float3(uv, 4.0f), 0.0f);
    float4 sh5 = tex.SampleLevel(s2, float3(uv, 5.0f), 0.0f);
    float4 sh6 = tex.SampleLevel(s2, float3(uv, 6.0f), 0.0f);

    float3 w_rgb = float3(sh0.w, sh1.w, sh2.w);
    float3 w_22  = float3(sh3.w, sh4.w, sh5.w);
    float3 c = sh0.xyz * 0.88622755f
             + sh1.xyz * (-1.0233277f * n.y)
             + sh2.xyz * (-1.0233277f * n.z)
             + w_rgb   * (-1.0233277f * n.x)
             + sh3.xyz * ( 0.85808522f * n.x * n.y)
             + sh4.xyz * (-0.85808522f * n.y * n.z)
             + sh6.xyz * ( 0.78539819f * (0.94617599f * n.z * n.z - 0.31539199f))
             + sh5.xyz * (-0.85808522f * n.x * n.z)
             + w_22    * ( 0.42904261f * (n.x * n.x - n.y * n.y));
    return max(0.0f, c);
}

// Compute clipmap probe zone visibility factor matching GBuffer zone filtering.
float compute_probe_zone_vis(float vis, uint probe_zone, bool zone_skip, uint gbuf_zone, float gi_vis, bool gi_invalid_zone) {
    if (gbuf_zone == 8191u) {
        if (probe_zone != 0u && probe_zone != 8189u) vis *= gi_vis;
        else                                         vis *= (1.0f - gi_vis);
    } else {
        vis *= (probe_zone == gbuf_zone) ? 1.0f : 0.0f;
        if (gbuf_zone == 8190u) vis = vis; // already 0 or 1 matching IR select
    }
    if (vis < 0.2f) vis = 24.999998f * vis * vis * vis;
    return zone_skip ? vis : 0.0f;
}

float apply_zone_filter_probe(float base_vis, uint probe_zone, bool zone_skip_mask, bool is_valid_cell, uint gbuf_zone, float gi_vis) {
    float v = base_vis;
    if (is_valid_cell) {
        if (gbuf_zone == 8191u) {
            if (probe_zone != 0u && probe_zone != 8189u) v *= gi_vis;
            else                                         v *= (1.0f - gi_vis);
        } else {
            float m = (probe_zone == gbuf_zone) ? 1.0f : 0.0f;
            v = (gbuf_zone == 8190u) ? base_vis : (base_vis * m);
        }
    } else {
        v = (gbuf_zone == 8190u) ? base_vis : ((probe_zone == gbuf_zone) ? base_vis : 0.0f);
    }
    if (v < 0.2f) v = 24.999998f * v * v * v;
    return zone_skip_mask ? v : 0.0f;
}

// Gather diffuse GI irradiance from `b_irrad_grid` + `t_irrad_depth` / `t_irrad_atlas`.
void gather_diffuse_gi(
    in FrameCtx fc,
    float3 hit_pos,
    float3 normal,
    float3 rand3,
    uint gbuf_zone,
    uint2 grid_dim,
    uint max_lvl,
    float hdr_scale,
    out float3 out_rad,
    out float out_hit_valid,
    out float3 out_p_col,
    out int3 out_p_cell,
    out uint out_lvl
) {
    out_rad       = 0.0f;
    out_hit_valid = 0.0f;
    out_p_col     = 0.0f;
    out_p_cell    = int3(0, 0, 0);
    out_lvl       = 0u;

    float dda_bias = asfloat(raw_load1(fc.r_frame, 1000u));
    float2 inv_atlas = asfloat(raw_load2(fc.r_frame, 1748u));

    float3 probe_origin = hit_pos + normal * dda_bias;

    uint lvl = 0u;
    float inv_x = 1.0f / float(grid_dim.x);
    float inv_z = 1.0f / float(grid_dim.y);

    int3 base_idx = int3(0, 0, 0);
    int3 off0     = int3(0, 0, 0);
    float3 rel    = 0.0f;

    [loop]
    for (uint iter = 0u; iter < 4096u; ++iter) {
        uint lvl_off = lvl << 4u;
        float4 xf = asfloat(raw_load4(fc.r_frame, 1668u + lvl_off));
        float  sc = asfloat(raw_load1(fc.r_frame, 1600u + lvl_off));
        rel = float3(sc * probe_origin.x + xf.x, sc * probe_origin.y + xf.y, xf.w * probe_origin.z + xf.z);

        if (max(abs(rel.x), max(abs(rel.y), abs(rel.z))) < 1.0f) {
            float3 gcoord = max(0.0f, float3(grid_dim.x, grid_dim.x, grid_dim.y) * (rel * 0.5f + 0.5f) - 0.5f);
            float3 gf = float3(clamp_frac(gcoord.x), clamp_frac(gcoord.y), clamp_frac(gcoord.z));
            bool3 use_p = bool3(rand3.x < gf.x, rand3.y < gf.y, rand3.z < gf.z);

            float3 d0 = float3(use_p.x ? 1.0f : 0.0f, use_p.y ? 1.0f : 0.0f, use_p.z ? 1.0f : 0.0f) - gf;
            int3 s0 = int3(use_p.x ? 1 : 0, use_p.y ? 1 : 0, use_p.z ? 1 : 0);

            // Ordered 8-corner perturbation dot tests against normal
            int cx = s0.x, cy = s0.y, cz = s0.z;
            float3 dvec = d0;
            if (dot(float3(dvec.x, dvec.y, dvec.z), normal) < 0.0f) {
                cx = 1 - s0.x;
            }
            if (dot(float3(float(cx) - gf.x, d0.y, d0.z), normal) < 0.0f) {
                cy = 1 - s0.y;
                if (dot(float3(float(s0.x) - gf.x, float(cy) - gf.y, d0.z), normal) < 0.0f) {
                    cx = s0.x;
                }
            }
            float3 test2 = float3(float(cx) - gf.x, float(cy) - gf.y, d0.z);
            if (dot(test2, normal) < 0.0f) {
                cz = 1 - s0.z;
            }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), normal) < 0.0f) {
                cx = 1 - s0.x; cy = 1 - s0.y; cz = s0.z;
            }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), normal) < 0.0f) {
                cx = s0.x; cy = 1 - s0.y; cz = 1 - s0.z;
            }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), normal) < 0.0f) {
                cx = 1 - s0.x; cy = s0.y; cz = 1 - s0.z;
            }

            if (lvl == max_lvl && max(abs(rel.x), max(abs(rel.y), abs(rel.z))) >= 1.0f) {
                return;
            }

            int3 base_f = int3(floor(gcoord));
            off0 = int3(cx, cy, cz);
            base_idx = base_f;

            int3 c0 = int3(
                clamp(base_f.x + cx, 0, int(grid_dim.x) - 1),
                clamp(base_f.y + cy, 0, int(grid_dim.x) - 1),
                clamp(base_f.z + cz, 0, int(grid_dim.y) - 1)
            );
            uint lvl_stride = lvl * grid_dim.x * grid_dim.x * grid_dim.y;
            uint cell0_id = lvl_stride + uint(c0.x) * grid_dim.x * grid_dim.y + uint(c0.y) * grid_dim.y + uint(c0.z);
            uint cell0 = fc.b_irrad_grid.Load(min(cell0_id, MAX_ELEMENT)).x;

            float3 acc_rad = 0.0f;
            float  acc_w   = 0.0f;

            if (cell0 != 0xFFFFFFFFu && ((cell0 >> 29u) & 1u) == 0u) {
                float4 p_xf = asfloat(raw_load4(fc.r_frame, 1508u + lvl_off));
                float  p_sc = asfloat(raw_load1(fc.r_frame, 1440u + lvl_off));
                float3 n_c = (float3(c0) + 0.5f) * float3(inv_x, inv_x, inv_z) * 2.0f - 1.0f;
                float3 p_pos = float3(p_sc * n_c.x + p_xf.x, p_sc * n_c.y + p_xf.y, p_xf.w * n_c.z + p_xf.z);
                float3 to_p0 = p_pos - probe_origin;
                float3 to_h0 = p_pos - hit_pos;
                float  d_p0  = length(to_p0);
                float3 d_dir = float3(-to_p0.x, -to_p0.y, to_p0.z) / max(d_p0, 1e-20f);
                float2 oct0  = oct_encode_dir(d_dir);

                uint tile_d0 = cell0 & 127u;
                uint tile_d1 = (cell0 >> 7u) & 1023u;
                uint p_zone  = (cell0 >> 17u) & 4095u;
                float2 d_base = float2(float((tile_d0 * 10u) | 1u), float((tile_d1 * 10u) | 1u)) + 4.0f;
                float2 duv0   = (oct0 * 4.0f + d_base) * inv_atlas;
                float4 gd0    = fc.t_irrad_depth.GatherRed(s1, duv0);

                float2 f_oct = float2(clamp_frac(oct0.x * 4.0f + 3.5f), clamp_frac(oct0.y * 4.0f + 3.5f));
                float b0 = lerp(abs(gd0.x) >= d_p0 ? 1.0f : 0.0f, abs(gd0.y) >= d_p0 ? 1.0f : 0.0f, f_oct.x);
                float b1 = lerp(abs(gd0.w) >= d_p0 ? 1.0f : 0.0f, abs(gd0.z) >= d_p0 ? 1.0f : 0.0f, f_oct.x);
                float occ0 = max(0.0f, lerp(b1, b0, f_oct.y));
                float ndotl0 = max(0.0f, dot(normalize(to_h0), normal));
                float raw_v0 = occ0 * ndotl0;

                float2 cuv0 = float2(normal.x * 4.0f + 4.0f + float((tile_d0 * 10u) | 1u),
                                     normal.y * 4.0f + 4.0f + float((tile_d1 * 10u) | 1u)) * inv_atlas;
                float3 irr0 = fc.t_irrad_atlas.SampleLevel(s1, cuv0, 0.0f).xyz * hdr_scale;

                bool z_ok0 = ((cell0 >> 31u) & 1u) == 0u;
                uint eff_z0 = z_ok0 ? p_zone : 8189u;
                float fv0 = raw_v0;
                if (gbuf_zone == 8191u) {
                    fv0 = (eff_z0 != 0u && eff_z0 != 8189u) ? 0.0f : raw_v0;
                } else {
                    fv0 = (gbuf_zone == 8190u) ? raw_v0 : ((eff_z0 == gbuf_zone) ? raw_v0 : 0.0f);
                }
                if (fv0 < 0.2f) fv0 = 24.999998f * fv0 * fv0 * fv0;

                acc_rad = irr0;
                acc_w   = fv0;
            }

            if (acc_w < 0.01f) {
                [loop]
                for (uint nb = 0u; nb < 8u; ++nb) {
                    int bx = int((nb >> 2u) & 1u);
                    int by = int((nb >> 1u) & 1u);
                    int bz = int(nb & 1u);
                    if (bx == cx && by == cy && bz == cz) continue;

                    int3 cn = int3(
                        clamp(base_f.x + bx, 0, int(grid_dim.x) - 1),
                        clamp(base_f.y + by, 0, int(grid_dim.x) - 1),
                        clamp(base_f.z + bz, 0, int(grid_dim.y) - 1)
                    );
                    uint nid = lvl_stride + uint(cn.x) * grid_dim.x * grid_dim.y + uint(cn.y) * grid_dim.y + uint(cn.z);
                    uint celln = fc.b_irrad_grid.Load(min(nid, MAX_ELEMENT)).x;
                    if (celln == 0xFFFFFFFFu || ((celln >> 29u) & 1u) != 0u) {
                        acc_rad = 0.0f;
                        acc_w   = 0.0f;
                    } else {
                        float4 p_xf = asfloat(raw_load4(fc.r_frame, 1508u + lvl_off));
                        float  p_sc = asfloat(raw_load1(fc.r_frame, 1440u + lvl_off));
                        float3 n_c  = (float3(cn) + 0.5f) * float3(inv_x, inv_x, inv_z) * 2.0f - 1.0f;
                        float3 p_pos = float3(p_sc * n_c.x + p_xf.x, p_sc * n_c.y + p_xf.y, p_xf.w * n_c.z + p_xf.z);
                        float3 to_p = p_pos - probe_origin;
                        float3 to_h = p_pos - hit_pos;
                        float  d_p  = length(to_p);
                        float2 octn = oct_encode_dir(float3(-to_p.x, -to_p.y, to_p.z) / max(d_p, 1e-20f));

                        uint td0 = celln & 127u;
                        uint td1 = (celln >> 7u) & 1023u;
                        uint pz  = (celln >> 17u) & 4095u;
                        float2 db = float2(float((td0 * 10u) | 1u), float((td1 * 10u) | 1u)) + 4.0f;
                        float4 gd = fc.t_irrad_depth.GatherRed(s1, (octn * 4.0f + db) * inv_atlas);

                        float2 fo = float2(clamp_frac(octn.x * 4.0f + 3.5f), clamp_frac(octn.y * 4.0f + 3.5f));
                        float bb0 = lerp(abs(gd.x) >= d_p ? 1.0f : 0.0f, abs(gd.y) >= d_p ? 1.0f : 0.0f, fo.x);
                        float bb1 = lerp(abs(gd.w) >= d_p ? 1.0f : 0.0f, abs(gd.z) >= d_p ? 1.0f : 0.0f, fo.x);
                        float occ = max(0.0f, lerp(bb1, bb0, fo.y));
                        float ndl = max(0.0f, dot(normalize(to_h), normal));
                        float rv  = occ * ndl;

                        float2 cuv = float2(normal.x * 4.0f + 4.0f + float((td0 * 10u) | 1u),
                                            normal.y * 4.0f + 4.0f + float((td1 * 10u) | 1u)) * inv_atlas;
                        float3 irrn = fc.t_irrad_atlas.SampleLevel(s1, cuv, 0.0f).xyz * hdr_scale;

                        bool zok = ((celln >> 31u) & 1u) == 0u;
                        uint ez  = zok ? pz : 8189u;
                        float fvn = rv;
                        if (gbuf_zone != 8191u) {
                            fvn = (gbuf_zone == 8190u) ? rv : ((ez == gbuf_zone) ? rv : 0.0f);
                        }
                        if (fvn < 0.2f) fvn = 24.999998f * fvn * fvn * fvn;
                        acc_rad = irrn;
                        acc_w   = fvn;
                    }
                    if (acc_w >= 0.01f) break;
                }
            }

            if (acc_w > 0.01f) {
                out_hit_valid = 1.0f;
                out_rad       = acc_rad;
            }
            out_p_col = acc_rad;
            out_lvl   = lvl;
            return;
        }

        if (lvl + 1u >= max_lvl) return;
        lvl += 1u;
    }
}

bool conf_high_fallback(bool is_sh, float w, uint gbuf_zone, bool sec_refl) {
    return is_sh && !(w > 0.01f) && !sec_refl && (gbuf_zone != 8189u);
}

// Gather reflection clipmap probe radiance (`has_sh=false`: Pass 1 refl depth+SH; `has_sh=true`: Pass 2 SH+sky fallback).
void gather_refl_probe_radiance(
    in FrameCtx fc,
    float3 sample_pos,
    float3 hit_pos,
    float3 eval_dir,
    float3 rand3,
    uint gbuf_zone,
    float gi_vis,
    bool is_secondary_refl,
    uint2 grid_dim,
    uint max_lvl,
    float hdr_scale,
    bool has_sh,
    out float3 out_rad,
    out float out_hit_valid
) {
    out_rad       = 0.0f;
    out_hit_valid = 0.0f;

    float inv_x = 1.0f / float(grid_dim.x);
    float inv_z = 1.0f / float(grid_dim.y);
    float2 inv_atlas = asfloat(raw_load2(fc.r_frame, 1748u));
    uint lvl = 0u;

    [loop]
    for (uint iter = 0u; iter < 4096u; ++iter) {
        if (lvl >= max_lvl) break;
        uint lvl_off = lvl << 4u;
        float4 xf = asfloat(raw_load4(fc.r_frame, 1588u + lvl_off));
        float  sc = asfloat(raw_load1(fc.r_frame, 1680u + lvl_off));
        float3 rel = float3(sc * sample_pos.x + xf.x, sc * sample_pos.y + xf.y, xf.w * sample_pos.z + xf.z);

        if (max(abs(rel.x), max(abs(rel.y), abs(rel.z))) < 1.0f) {
            float3 gcoord = max(0.0f, float3(grid_dim.x, grid_dim.x, grid_dim.y) * (rel * 0.5f + 0.5f) - 0.5f);
            float3 gf = float3(clamp_frac(gcoord.x), clamp_frac(gcoord.y), clamp_frac(gcoord.z));
            bool3 use_p = bool3(rand3.x < gf.x, rand3.y < gf.y, rand3.z < gf.z);
            float3 d0 = float3(use_p.x ? 1.0f : 0.0f, use_p.y ? 1.0f : 0.0f, use_p.z ? 1.0f : 0.0f) - gf;
            int3 s0 = int3(use_p.x ? 1 : 0, use_p.y ? 1 : 0, use_p.z ? 1 : 0);

            int cx = s0.x, cy = s0.y, cz = s0.z;
            if (dot(d0, eval_dir) < 0.0f) cx = 1 - s0.x;
            if (dot(float3(float(cx) - gf.x, d0.y, d0.z), eval_dir) < 0.0f) {
                cy = 1 - s0.y;
                if (dot(float3(float(s0.x) - gf.x, float(cy) - gf.y, d0.z), eval_dir) < 0.0f) cx = s0.x;
            }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, d0.z), eval_dir) < 0.0f) cz = 1 - s0.z;
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), eval_dir) < 0.0f) { cx = 1 - s0.x; cy = 1 - s0.y; cz = s0.z; }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), eval_dir) < 0.0f) { cx = s0.x; cy = 1 - s0.y; cz = 1 - s0.z; }
            if (dot(float3(float(cx) - gf.x, float(cy) - gf.y, float(cz) - gf.z), eval_dir) < 0.0f) { cx = 1 - s0.x; cy = s0.y; cz = 1 - s0.z; }

            int3 base_f = int3(floor(gcoord));
            uint lvl_stride = lvl * grid_dim.x * grid_dim.x * grid_dim.y;

            float3 acc_rad = 0.0f;
            float  acc_vis = 0.0f;
            float  acc_w   = 0.0f;

            [loop]
            for (int iter_nb = 0; iter_nb < 9; ++iter_nb) {
                int bx, by, bz;
                if (iter_nb == 0) {
                    bx = cx; by = cy; bz = cz;
                } else {
                    int nb = iter_nb - 1;
                    bx = (nb >> 2) & 1;
                    by = (nb >> 1) & 1;
                    bz = nb & 1;
                    if (bx == cx && by == cy && bz == cz) continue;
                }

                int3 cn = int3(
                    clamp(base_f.x + bx, 0, int(grid_dim.x) - 1),
                    clamp(base_f.y + by, 0, int(grid_dim.x) - 1),
                    clamp(base_f.z + bz, 0, int(grid_dim.y) - 1)
                );
                uint cell_id = lvl_stride + uint(cn.x) * grid_dim.x * grid_dim.y + uint(cn.y) * grid_dim.y + uint(cn.z);
                uint cellv   = has_sh ? fc.b_irrad_grid.Load(min(cell_id, MAX_ELEMENT)).x : fc.b_refl_grid.Load(min(cell_id, MAX_ELEMENT)).x;
                float conf   = has_sh ? 1.0f : fc.b_refl_conf.Load(min(cell_id, MAX_ELEMENT)).x;
                uint  c_flag = (cellv >> 29u) & 1u;
                bool  bad    = (cellv == 0xFFFFFFFFu) || (c_flag == 1u);

                float3 cand_rad = 0.0f;
                float  cand_vis = (c_flag == 0u && (has_sh || conf < 1.0f)) ? 1.0f : 0.0f;
                float  cand_w   = (!has_sh && conf > 0.0f) ? 1.0f : 0.0f;

                if (!bad) {
                    float4 p_xf = asfloat(raw_load4(fc.r_frame, (has_sh ? 1508u : 1428u) + lvl_off));
                    float  p_sc = asfloat(raw_load1(fc.r_frame, (has_sh ? 1440u : 1520u) + lvl_off));
                    float3 n_c  = (float3(cn) + 0.5f) * float3(inv_x, inv_x, inv_z) * 2.0f - 1.0f;
                    float3 p_pos = has_sh
                        ? float3(p_sc * n_c.x + p_xf.x, p_sc * n_c.y + p_xf.y, p_xf.w * n_c.z + p_xf.z)
                        : float3(p_xf.w * n_c.x + p_xf.x, p_xf.w * n_c.y + p_xf.y, p_sc * n_c.z + p_xf.z);
                    float3 to_p = p_pos - sample_pos;
                    float3 to_h = p_pos - hit_pos;
                    float  d_p  = length(to_p);
                    float2 octp = oct_encode_dir(float3(-to_p.x, -to_p.y, to_p.z) / max(d_p, 1e-20f));

                    uint p_zone = (cellv >> 17u) & 4095u;
                    bool zok    = ((cellv >> 31u) & 1u) == 0u;

                    if (has_sh) {
                        uint td0 = cellv & 127u;
                        uint td1 = (cellv >> 7u) & 1023u;
                        float2 db = float2(float((td0 * 10u) | 1u), float((td1 * 10u) | 1u)) + 4.0f;
                        float4 gd = fc.t_irrad_depth.GatherRed(s1, (octp * 4.0f + db) * inv_atlas);
                        float2 fo = float2(clamp_frac(octp.x * 4.0f + 3.5f), clamp_frac(octp.y * 4.0f + 3.5f));
                        float b0 = lerp(abs(gd.x) >= d_p ? 1.0f : 0.0f, abs(gd.y) >= d_p ? 1.0f : 0.0f, fo.x);
                        float b1 = lerp(abs(gd.w) >= d_p ? 1.0f : 0.0f, abs(gd.z) >= d_p ? 1.0f : 0.0f, fo.x);
                        float occ = max(0.001f, lerp(b1, b0, fo.y));
                        float ndl = max(0.0f, dot(normalize(to_h), eval_dir));
                        cand_rad = eval_sh7_raw(fc.r_probe_sh, cellv & 131071u, eval_dir) * hdr_scale;
                        cand_vis = apply_zone_filter_probe(occ * ndl, zok ? p_zone : 8189u, true, iter_nb == 0, gbuf_zone, gi_vis);
                        cand_w   = cand_vis;
                    } else {
                        float  p_diag = 3.4641016f * p_xf.w * inv_x;
                        uint td0 = cellv & 127u;
                        uint td1 = (cellv >> 7u) & 1023u;
                        float2 db = float2(float((td0 * 10u) | 1u), float((td1 * 10u) | 1u)) + 4.0f;
                        float4 gd = fc.t_refl_depth.GatherRed(s1, (octp * 4.0f + db) * inv_atlas);
                        float4 gdc = min(abs(gd), p_diag);
                        float2 fo = float2(clamp_frac(octp.x * 4.0f + 3.5f), clamp_frac(octp.y * 4.0f + 3.5f));
                        float d_interp = lerp(lerp(gdc.w, gdc.z, fo.x), lerp(gdc.y, gdc.x, fo.x), fo.y);
                        float occ = (d_interp >= d_p) ? 1.0f : 0.0f;
                        float ndl = max(0.0f, dot(normalize(to_p), eval_dir));
                        cand_vis = apply_zone_filter_probe(occ * ndl, zok ? p_zone : 8189u, true, iter_nb == 0, gbuf_zone, gi_vis);
                        cand_w   = cand_vis;
                        cand_rad = eval_sh7_raw(fc.r_probe_sh, cellv & 131071u, eval_dir) * hdr_scale;
                    }
                }

                acc_rad = cand_rad;
                acc_vis = cand_vis;
                acc_w   = cand_w;
                if (acc_vis >= 0.01f) break;
            }

            if (has_sh) {
                if (acc_w > 0.01f) {
                    out_rad       = acc_rad;
                    out_hit_valid = (acc_vis > 0.01f) ? acc_vis : 0.0f;
                } else if (conf_high_fallback(has_sh, acc_w, gbuf_zone, is_secondary_refl)) {
                    float2 sky_p = asfloat(raw_load2(fc.r_frame, 1996u));
                    float  sky_s = asfloat(raw_load1(fc.r_frame, 2004u));
                    out_rad       = eval_sh7_texarray(fc.t_sky_sh0, hit_pos.xy * sky_s + sky_p, eval_dir) * hdr_scale;
                    out_hit_valid = 1.0f;
                }
            } else if (acc_vis > 0.01f) {
                out_rad       = acc_rad;
                out_hit_valid = acc_vis;
            }
            return;
        }
        lvl += 1u;
    }
}

// Cubemap face+UV projection helper (matches DXIL cubemap coordinate layout).
float3 dir_to_cubemap_uvz(float3 d, out float2 out_uv, out uint out_face) {
    float ax = abs(d.x), ay = abs(d.y), az = abs(d.z);
    float ma, s_u, s_v;
    if (az >= ax && az >= ay) {
        out_face = (d.z < 0.0f) ? 5u : 4u;
        ma = abs(d.z);
        s_u = (d.z < 0.0f) ? -d.x : d.x;
        s_v = -d.y;
    } else if (ay >= ax) {
        out_face = (d.y < 0.0f) ? 3u : 2u;
        ma = abs(d.y);
        s_u = d.x;
        s_v = (d.y < 0.0f) ? d.z : -d.z;
    } else {
        out_face = (d.x < 0.0f) ? 1u : 0u;
        ma = abs(d.x);
        s_u = (d.x < 0.0f) ? d.z : -d.z;
        s_v = -d.y;
    }
    float inv_ma = 1.0f / max(ma * 2.0f, 1e-20f);
    float u = mad(s_u, inv_ma, 1.5f) * 2.0f - 3.0f;
    float v = mad(s_v, inv_ma, 1.5f) * 2.0f - 3.0f;
    out_uv = float2(s_u, s_v) * inv_ma + 0.5f;
    if (out_face == 0u) return float3( 1.0f, -v, -u);
    if (out_face == 1u) return float3(-1.0f, -v,  u);
    if (out_face == 2u) return float3( u,  1.0f,  v);
    if (out_face == 3u) return float3( u, -1.0f, -v);
    if (out_face == 4u) return float3( u, -v,  1.0f);
    return float3(-u, -v, -1.0f);
}

// Compute CSM sun shadow visibility and tinted attenuation + water extinction for surface lighting.
void eval_sun_lighting(
    in FrameCtx fc,
    float3 hit_pos,
    float3 normal,
    float metallic,
    float roughness,
    float gi_vis,
    float water_depth_atten,
    bool two_sided,
    float water_dist,
    uint view_flags,
    uint gbuf_zone,
    bool refl_active,
    bool has_water,
    out float3 out_sun_lit,
    out float3 out_water_extinct
) {
    out_sun_lit       = 0.0f;
    out_water_extinct = 0.0f;

    // 1. Volumetric sun shadow map transmittance (`t_fog_shadow`)
    float4 c1_r0   = asfloat(cbv_load4(fc.c1_sun, 528u));
    float4 c1_r1   = asfloat(cbv_load4(fc.c1_sun, 544u));
    float4 c1_r2   = asfloat(cbv_load4(fc.c1_sun, 560u));
    float2 sh_fade = asfloat(raw_load2(fc.r_frame, 580u));

    float3 sp = float3(
        dot(c1_r0.xyz, hit_pos) + c1_r0.w,
        dot(c1_r1.xyz, hit_pos) + c1_r1.w,
        dot(c1_r2.xyz, hit_pos) + c1_r2.w
    );
    float2 sp_ndc = sp.xy * 2.0f - 1.0f;
    float vol_edge  = 1.0f;
    float fog_atten = 1.0f;
    if (max(abs(sp_ndc.x), abs(sp_ndc.y)) <= 1.0f) {
        float3 fg = fc.t_fog_shadow.SampleLevel(s2, sp.xy, 1.0f).xyz;
        float opt_d = min(fg.z, max(0.0f, fg.y * sp.z - fg.x));
        fog_atten = exp2(-1.442695f * opt_d);
        vol_edge  = saturate((max(abs(sp_ndc.x), abs(sp_ndc.y)) - 0.9f) * 10.0f);
    }
    float vol_vis = lerp(saturate(fog_atten + sh_fade.y), sh_fade.x, vol_edge);

    // 2. Cascaded Shadow Maps (CSM)
    uint  num_cascades = cbv_load4(fc.c1_sun, 48u).w;
    uint  sky_flags    = raw_load1(fc.r_sky_cfg, 1804u);
    bool  disable_csm  = (num_cascades == 0u) || ((sky_flags & 32u) == 0u) || (((view_flags >> 28u) & 1u) != 0u);

    float  csm_vis  = 1.0f;
    float3 csm_tint = 1.0f;
    float  hit_dist = length(hit_pos);
    float3 sun_dir  = asfloat(raw_load3(fc.r1_water_cfg, 272u));

    if (!disable_csm) {
        float3 n_bias_dir = two_sided ? -normal : normal;
        float  bias_scale = asfloat(cbv_load4(fc.c1_view, 0u).w) * saturate(hit_dist * 0.25f);
        float3 bias_pos   = hit_pos + bias_scale * (n_bias_dir - sun_dir);

        float4 m0 = asfloat(cbv_load4(fc.c1_sun, 0u));
        float4 m1 = asfloat(cbv_load4(fc.c1_sun, 16u));
        float4 m2 = asfloat(cbv_load4(fc.c1_sun, 32u));
        float3 light_space = bias_pos.x * m0.xyz + bias_pos.y * m1.xyz + bias_pos.z * m2.xyz;

        float4 sc_x = asfloat(cbv_load4(fc.c1_sun, 144u));
        float4 sc_y = asfloat(cbv_load4(fc.c1_sun, 160u));
        float4 sc_z = asfloat(cbv_load4(fc.c1_sun, 176u));
        float4 sc_w = asfloat(cbv_load4(fc.c1_sun, 192u));
        float4 of_x = asfloat(cbv_load4(fc.c1_sun, 208u));
        float4 of_y = asfloat(cbv_load4(fc.c1_sun, 224u));
        float4 of_z = asfloat(cbv_load4(fc.c1_sun, 240u));
        float4 of_w = asfloat(cbv_load4(fc.c1_sun, 256u));

        float3 c0 = sc_x.xyz * light_space + of_x.xyz;
        float3 c1 = sc_y.xyz * light_space + of_y.xyz;
        float3 c2 = sc_z.xyz * light_space + of_z.xyz;
        float3 c3 = sc_w.xyz * light_space + of_w.xyz;

        float half_lim = 0.5f - 0.5f * asfloat(cbv_load4(fc.c1_sun, 368u).z);
        uint mask = 8u;
        if (max(abs(c0.x), abs(c0.y)) < half_lim) {
            bool far_flag = (raw_load1(fc.r_sky_cfg, 1324u) == asuint(1.0f));
            mask |= far_flag ? 1u : 0u;
        }
        if (max(abs(c1.x), abs(c1.y)) < half_lim) mask |= 2u;
        if (max(abs(c2.x), abs(c2.y)) < half_lim) mask |= 4u;

        uint4 s_mask = cbv_load4(fc.c1_sun, 640u);
        if (s_mask.w != 0u) {
            float4 sm0 = asfloat(cbv_load4(fc.c1_sun, 592u));
            float4 sm1 = asfloat(cbv_load4(fc.c1_sun, 608u));
            float4 sm2 = asfloat(cbv_load4(fc.c1_sun, 624u));
            float4 sf  = asfloat(s_mask);
            float  u0  = sf.x + bias_pos.x * sm0.x + bias_pos.y * sm1.x + bias_pos.z * sm2.x;
            float  u1  = sf.y + bias_pos.x * sm0.y + bias_pos.y * sm1.y + bias_pos.z * sm2.y;
            float  u2  = sf.z + bias_pos.x * sm0.z + bias_pos.y * sm1.z + bias_pos.z * sm2.z;
            float  u3  = sf.w + bias_pos.x * sm0.w + bias_pos.y * sm1.w + bias_pos.z * sm2.w;
            if (!(abs(u0) < u3 && u1 >= 0.0f && u2 >= 0.0f && abs(u1) < u3)) mask = 8u;
        }

        uint cas = firstbitlow(mask);
        float3 c_uv    = (cas == 1u) ? c1 : ((cas == 2u) ? c2 : ((cas == 3u) ? c3 : c0));
        float  u_atlas = 0.25f * (float(cas) + 0.5f + c_uv.y);
        float  v_atlas = 0.5f + c_uv.x;

        float4 p_a = asfloat(cbv_load4(fc.c1_sun, 272u));
        float4 p_b = asfloat(cbv_load4(fc.c1_sun, 288u));
        float4 p_c = asfloat(cbv_load4(fc.c1_sun, 304u));
        float  pa  = p_a[min(cas, 3u)];
        float  pb  = p_b[min(cas, 3u)];
        float  pc  = p_c[min(cas, 3u)];

        if (refl_active || gbuf_zone == 0u || gbuf_zone == 8189u) {
            float pm = asfloat(cbv_load4(fc.c1_sun, 320u)[min(cas, 3u)]);
            pa *= pm; pb *= pm;
        }
        float z_scale = (gbuf_zone == 8189u) ? 0.25f : 1.0f;
        pa *= z_scale; pb *= z_scale;

        float ndotl_s     = dot(sun_dir, normal);
        float inv_d       = 1.0f / asfloat(cbv_load4(fc.c1_sun, 336u).x);
        float slope       = min(pb * (saturate(ndotl_s + 1.0f) * inv_d) + pa, pc);
        float ref_bias    = pa;
        float slope_scale = 0.25f;
        if (cas == 0u && ndotl_s > 0.0f) {
            float om    = 1.0f - abs(ndotl_s);
            ref_bias    = (7.0f * om + 2.0f) * pa;
            slope_scale = om * 7.0f + 2.25f;
        }
        float cmp_z = c_uv.z - ref_bias - slope * slope_scale;

        float d_cmp = fc.t_csm_depth.SampleLevel(s3, float2(v_atlas, u_atlas), 0.0f).x;
        float s_raw = fc.t_csm_cmp.SampleCmpLevelZero(s4, float2(v_atlas, u_atlas), cmp_z);
        if (d_cmp < cmp_z) csm_tint = fc.t_csm_tint.SampleLevel(s2, float2(v_atlas, u_atlas), 0.0f).xyz;

        uint ci = raw_load1(fc.r_cluster_info, 12u) >> 16u;
        uint ch = raw_load1(fc.r_cluster_hdr, (ci << 5u) + 24u);
        float s_cloud = s_raw;
        if (((ch >> 20u) & 1u) != 0u) {
            float fade_t = saturate(ndotl_s * 5.0f);
            s_cloud = s_raw * (1.0f - fade_t * fade_t * (3.0f - 2.0f * fade_t));
        }

        bool is_last = (float(cas) == float(num_cascades) - 1.0f);
        float edge_m = (cas == 1u) ? max(abs(c1.x), abs(c1.y)) :
                       (cas == 2u) ? max(abs(c2.x), abs(c2.y)) :
                       (cas == 3u) ? max(abs(c3.x), abs(c3.y)) : max(abs(c0.x), abs(c0.y));
        if (is_last && edge_m > 0.5f) {
            csm_vis = gi_vis;
        } else {
            bool sun_gi_flag = (cas + 1u == num_cascades) && ((cbv_load4(fc.c1_sun, 448u).z & 1u) == 1u);
            float blend_g = min(1.0f, (hit_dist > 16.0f && is_last ? gi_vis : 0.0f) + (sun_gi_flag ? 1.0f : 0.0f));
            float blended = lerp(s_cloud, gi_vis, blend_g);
            csm_vis = min(s_cloud, blended);
        }
    }

    float base_vis = 0.0f;
    if ((view_flags & 2048u) != 0u) {
        float bv = vol_vis * csm_vis * water_depth_atten;
        if (((view_flags >> 7u) & 1u) != 1u) bv *= (1.0f - gi_vis);
        if ((sky_flags & 64u) != 0u) base_vis = bv;
    }

    // 3. Direct sun radiance & water caustics
    uint4 sun_a      = cbv_load4(fc.c_world, 1840u);
    float4 sun_col_a = asfloat(sun_a);
    float4 sun_col_b = asfloat(cbv_load4(fc.c_world, 1856u));

    float3 sun_diff, sun_spec;
    if ((sun_a.w & 8u) != 0u) {
        float4 ca0 = asfloat(cbv_load4(fc.c_caustics, 0u));
        float4 ca1 = asfloat(cbv_load4(fc.c_caustics, 16u));
        float2 uv0 = float2((hit_pos.x - ca0.x) / ca0.z, 1.0f - (hit_pos.y - ca0.y) / ca0.w);
        float2 uv1 = float2((hit_pos.x - ca1.x) / ca1.z, 1.0f - (hit_pos.y - ca1.y) / ca1.w);
        float4 t0a = fc.t_caustic0_a.SampleLevel(s2, uv1, 0.0f);
        float4 t0b = fc.t_caustic0_b.SampleLevel(s2, uv0, 0.0f);
        float4 t1a = fc.t_caustic1_a.SampleLevel(s2, uv1, 0.0f);
        float4 t1b = fc.t_caustic1_b.SampleLevel(s2, uv0, 0.0f);
        float2 box = max(abs(hit_pos.xy - 0.5f * ca1.zw - ca1.xy) / (0.5f * ca1.zw), 0.0f);
        float  sm  = saturate((max(box.x, box.y) - 0.8f) * 5.0000005f);
        float  wt  = sm * sm * (3.0f - 2.0f * sm);
        float4 m_a = lerp(t1a, t0a, wt);
        float4 m_b = lerp(t1b, t0b, wt);
        sun_diff = m_a.xyz * m_a.w;
        sun_spec = m_b.xyz * m_b.w;
    } else {
        sun_diff = sun_col_a.xyz;
        sun_spec = sun_col_b.xyz;
    }
    if ((sun_a.w & 40u) == 40u) {
        sun_diff *= sun_col_a.xyz;
        sun_spec *= sun_col_b.xyz;
    }
    if ((sun_a.w & 16u) != 0u) {
        float4 ov_a = asfloat(cbv_load4(fc.c_world, 1792u));
        float4 ov_b = asfloat(cbv_load4(fc.c_world, 1808u));
        sun_diff = lerp(sun_diff, ov_a.xyz, ov_a.w);
        sun_spec = lerp(sun_spec, ov_b.xyz, ov_a.w);
    }
    out_water_extinct = max(sun_diff, sun_spec);

    float sun_mul = ((view_flags & 2u) != 0u) ? asfloat(raw_load1(fc.r_frame, 1808u)) : 0.0f;
    float3 sc_diff = sun_diff * csm_tint * base_vis * sun_mul;

    float3 s_dir   = asfloat(raw_load3(fc.r1_water_cfg, 288u));
    float  s_lum   = asfloat(raw_load1(fc.r_vol_light_cfg, 180u));
    float4 atmo_p  = asfloat(raw_load4(fc.r1_water_cfg, 316u));
    float2 atmo_s  = asfloat(raw_load2(fc.r1_water_cfg, 332u));
    float3 atmo_t  = fc.t_atmo_lut1d.SampleLevel(s2, pow(max(1e-20f, hit_pos.z * 0.00012500001f), 0.25f), 0.0f).xyz;

    float3 att_rgb = sc_diff * s_lum * atmo_p.xyz * atmo_t * float3(
        (atmo_p.w - 1.0f) * gi_vis + 1.0f,
        (atmo_s.x - 1.0f) * gi_vis + 1.0f,
        (atmo_s.y - 1.0f) * gi_vis + 1.0f
    );
    if (has_water && water_dist > 0.0f && any(att_rgb > 0.0f)) {
        float cos_s = clamp(-s_dir.z, 9.9999997e-05f, 1.0f);
        float path_l = max(0.0f, water_dist / max(9.9999997e-05f, -s_dir.z));
        float3 trans = exp2(-1.442695f * out_water_extinct * path_l);
        float  om = 1.0f - cos_s;
        float  fres = 0.98000002f * (1.0f - om * om * om * om * om);
        att_rgb *= trans * fres;
    }

    float ndots     = dot(-s_dir, normal);
    float sgn_ndots = sqrt(abs(ndots)) * ((ndots < 0.0f) ? -1.0f : 1.0f);
    float2 brdf_s   = fc.t_spec_lut.SampleLevel(s2, float2(sgn_ndots * 0.5f + 0.5f, 1.0f), 0.0f).xy;
    float  s_brdf   = (two_sided && metallic > 0.0f) ? (0.31830987f * gi_vis) : 0.31830987f;
    float  s_fres   = (two_sided && metallic > 0.0f) ? (0.95492953f * metallic) : 0.0f;
    out_sun_lit     = att_rgb * (s_brdf * brdf_s.x + s_fres * brdf_s.y);
}

// Clustered local light evaluation for opaque surface (`secC`).
float3 eval_surface_local_lights(
    in FrameCtx fc,
    float3 hit_pos,
    float3 normal,
    float  metallic,
    float  spec_f0,
    float  gi_vis,
    float  rough_val,
    bool   two_sided,
    uint   gbuf_zone,
    uint   view_flags,
    uint   cluster_id,
    float3 sun_extinct,
    float  water_dist,
    bool   has_water
) {
    float3 acc = 0.0f;
    if (cluster_id == 0xFFFFFFFFu) return 0.0f;

    uint c_off   = cluster_id << 3u;
    uint word0   = fc.b_light_clusters.Load(min(c_off, MAX_ELEMENT)).x;
    uint has_ext = word0 & 255u;
    uint mask0   = word0 & 0xFFFFFF00u;

    float  h_d   = length(hit_pos);
    float  r_sq  = 0.25f * rough_val;
    float  p_ref = max(9.9999997e-05f, 4.9999999e-05f * rough_val);
    bool   use_fresnel = !two_sided || !(gbuf_zone == 8190u);
    float  w_trans_d   = (has_water && water_dist > 0.0f) ? water_dist : 0.0f;

    [loop]
    for (uint word_i = 0u; word_i < 8u; ++word_i) {
        uint cur_mask = mask0;
        if (word_i != 0u) {
            uint bit = 1u << ((word_i - 1u) & 31u);
            cur_mask = ((has_ext & bit) != 0u) ? fc.b_light_clusters.Load(min(c_off + word_i, MAX_ELEMENT)).x : 0u;
        }
        uint active_mask = WaveActiveBitOr(cur_mask);
        if (active_mask == 0u) continue;

        uint light_base = (word_i << 5u) - 8u;
        [loop]
        while (active_mask != 0u) {
            uint b_idx = WaveReadLaneFirst(firstbitlow(active_mask));
            active_mask &= ~(1u << b_idx);
            if (((cur_mask >> b_idx) & 1u) == 0u) continue;

            uint light_id = light_base + b_idx;
            uint l_off    = light_id << 9u;

            float3 l_pos  = asfloat(raw_load3(fc.r_lights, l_off));
            uint   l_u12  = raw_load1(fc.r_lights, l_off + 12u);
            uint   l_u16  = raw_load1(fc.r_lights, l_off + 16u);
            uint   l_u20  = raw_load1(fc.r_lights, l_off + 20u);
            uint   l_u24  = raw_load1(fc.r_lights, l_off + 24u);
            uint   l_u28  = raw_load1(fc.r_lights, l_off + 28u);
            uint   l_u32  = raw_load1(fc.r_lights, l_off + 32u);
            uint4  l_f36  = raw_load4(fc.r_lights, l_off + 36u);

            float3 ax = normalize(float3(f16tof32(l_u32), f16tof32(l_f36.x), f16tof32(l_u32 >> 16u)));
            float3 az = normalize(float3(f16tof32(l_u24), f16tof32(l_u20), f16tof32(l_u20 >> 16u)));
            float3 ay = normalize(cross(az, ax));

            float3 p_to_l = l_pos - hit_pos;
            float  dist2  = dot(p_to_l, p_to_l);
            float  dist_l = sqrt(dist2);
            float3 l_dir  = p_to_l / max(dist_l, 1e-20f);
            float  ndotl  = dot(l_dir, normal);
            uint   l_type = (l_u24 >> 17u) & 3u;

            // Shadow / clip / zone filtering
            float4 l_u48  = asfloat(raw_load4(fc.r_lights, l_off + 48u));
            uint4  l_i48  = asuint(l_u48);
            uint4  l_f80  = raw_load4(fc.r_lights, l_off + 80u);
            uint   l_u104 = raw_load1(fc.r_lights, l_off + 104u);
            uint   l_u108 = raw_load1(fc.r_lights, l_off + 108u);

            float att_clip = 1.0f;
            if (((l_u108 >> 24u) & 1u) != 0u) continue;
            if (gbuf_zone != 8190u) {
                if (l_i48.z > 16777215u) {
                    uint np = l_i48.z >> 24u;
                    float4 p0 = asfloat(raw_load4(fc.r_lights, l_off + 160u));
                    att_clip = saturate(dot(-p_to_l, p0.xyz) + p0.w);
                    att_clip *= att_clip;
                    for (uint pi = 1u; pi < np; ++pi) {
                        float4 p_i = asfloat(raw_load4(fc.r_lights, l_off + 160u + (pi << 5u)));
                        float s = saturate(dot(-p_to_l, p_i.xyz) + p_i.w);
                        att_clip *= s * s;
                    }
                }
                if (((l_u24 >> 27u) & 1u) != 0u) att_clip = 1.0f - att_clip;
            } else {
                uint z_id = l_u104 >> 16u;
                if (z_id != 0u && z_id != gbuf_zone && z_id != 8191u && z_id != 8189u) att_clip = 0.0f;
            }
            if (att_clip <= 0.0f) continue;

            // Evaluate analytic light shape + cookie/IES
            uint cookie_slot = l_i48.x & 0xFFFFFFu;
            uint ies_slot    = raw_load1(fc.r_lights, l_off + 76u) & 0xFFFFFFu;
            uint l_u64       = raw_load1(fc.r_lights, l_off + 64u);
            uint l_u68       = raw_load1(fc.r_lights, l_off + 68u);
            uint4 l_u112     = raw_load4(fc.r_lights, l_off + 112u);

            float3 lt_pos    = p_to_l;
            float  lt_ndotl  = ndotl;
            float  lt_atten  = 0.0f;
            float2 lut_val   = 0.0f;
            float3 cookie_c  = 1.0f;
            float3 ies_c     = 1.0f;
            float3 cube_dir  = float3(dot(p_to_l, ax), dot(p_to_l, ay), dot(p_to_l, az));

            if (l_type == 1u) {
                // Spot light
                float f_back = float(l_u64 >> 24u) * 0.0039215689f;
                lt_pos       = p_to_l + az * f_back;
                float3 s_vec = -p_to_l - az * (-dot(p_to_l, az));
                float  s_d   = length(s_vec);
                float  inv_r = rsqrt(max((dist2 + r_sq) / max(lt_ndotl, 1e-20f), 1e-20f));
                float  l_fall = l_u48.z * ((dist2 + r_sq) > 0.0f ? 1.0f : 0.0f);
                float  d_scl = rsqrt(dist2 + r_sq);
                float  k_rad = saturate(dist2 * f16tof32(l_f36.z & 0xFFFFu) + l_u48.z);
                float  cone  = saturate((-dot(az, s_vec) / max(s_d, 1e-20f) - f16tof32(l_f80.w >> 16u)) * f16tof32(l_f80.w));
                float2 p2    = float2(f16tof32(l_u68), f16tof32(l_u68 >> 16u));
                float  rad_a = saturate(length(s_vec - az * dot(az, s_vec)) * f16tof32(l_f36.z >> 16u));
                float  spot_a = saturate((-dot(az, lt_pos) / max(length(lt_pos), 1e-20f) - f16tof32(l_u112.z >> 16u)) * 1.0f);
                float  cone_s = saturate(-dot(az, l_dir) * f16tof32(l_f80.x) + f16tof32(l_f80.x >> 16u));
                lut_val = fc.t_spec_lut.SampleLevel(s2, float2(sqrt(abs(ndotl)) * (ndotl < 0.0f ? -1.0f : 1.0f) * 0.5f + 0.5f, sqrt(saturate((rsqrt(dot(lt_pos, lt_pos) / max(r_sq + dot(lt_pos, lt_pos), 1e-20f)) - 1.0f) * 0.01010101f))), 0.0f).xy;
                float  spot_atten = saturate(1.0f - dot(lt_pos, lt_pos) * f16tof32(l_u12 & 0xFFFFu));
                float  w_c = cone * cone * (3.0f - 2.0f * cone);
                lt_atten = (l_u48.z / max(dist2 + r_sq, 1e-20f)) * saturate(dot(p_to_l, p_to_l) * f16tof32(l_u12) + l_u48.w) * (1.0f - spot_atten) * w_c;

                if (cookie_slot != 0u) {
                    float proj_z = max(dot(lt_pos, az), 1e-4f);
                    float2 cuv = float2(
                        0.5f + 0.5f * f16tof32(l_u112.x) * (dot(lt_pos, ay) / proj_z),
                        0.5f - 0.5f * f16tof32(l_u112.x >> 16u) * (dot(lt_pos, ax) / proj_z)
                    );
                    Texture2D<float4> t_ck = ResourceDescriptorHeap[min(cookie_slot, VIEW_TITLE_LIMIT)];
                    cookie_c = t_ck.SampleLevel(s0, cuv, 0.0f).xyz;
                }
                if (ies_slot != 0u) {
                    float3 i_d = p_to_l + az * (f_back - dot(p_to_l, az));
                    float inv_d = 1.0f / (1.0f + abs(dot(p_to_l, az) - f_back));
                    float2 iuv = float2(
                        f16tof32(l_u112.z & 0xFFFFu) + f16tof32(l_u112.y >> 16u) * dot(i_d, ay) * inv_d,
                        f16tof32(l_u112.z >> 16u) - f16tof32(l_u112.y & 0xFFFFu) * dot(i_d, ax) * inv_d
                    );
                    Texture2D<float4> t_ies = ResourceDescriptorHeap[min(ies_slot, VIEW_TITLE_LIMIT)];
                    ies_c = t_ies.SampleLevel(s1, iuv, 0.0f).xyz;
                }
            } else if (l_type == 0u || l_type == 2u) {
                float3 eff_p = p_to_l;
                if (l_type == 2u) {
                    float len_c = f16tof32(l_u32 & 0xFFFFu);
                    float t_seg = saturate(dot(hit_pos - (l_pos - ax * (0.5f * len_c)), ax * len_c) / max(len_c * len_c, 1e-20f));
                    eff_p = (l_pos - ax * (0.5f * len_c) + ax * (t_seg * len_c)) - hit_pos;
                }
                float ed2 = dot(eff_p, eff_p);
                float3 edir = eff_p * rsqrt(max(ed2, 1e-20f));
                float3 mrp  = eff_p + (l_pos - (l_pos - eff_p)) * float(l_u24 >> 24u) * 0.0039215689f; // sphere MRP
                float d_eff = dot(edir, normal);
                float lum_r = saturate(1.0f - ed2 * f16tof32(l_u12 & 0xFFFFu));
                float k_rad = saturate(ed2 * f16tof32(l_u28 >> 16u) + l_u48.w);
                float inv_f = 1.0f / max(ed2 + r_sq, 1e-20f);
                lut_val = fc.t_spec_lut.SampleLevel(s2, float2(sqrt(abs(d_eff)) * (d_eff < 0.0f ? -1.0f : 1.0f) * 0.5f + 0.5f, sqrt(saturate((rsqrt(max(dist2 * inv_f, 1e-20f)) - 1.0f) * 0.01010101f))), 0.0f).xy;
                lt_atten = (l_u48.z * inv_f) * lum_r * lum_r * k_rad;
                cube_dir = float3(dot(mrp, ax), dot(mrp, ay), dot(mrp, az));
                if (cookie_slot != 0u) {
                    TextureCube<float4> t_cc = ResourceDescriptorHeap[min(cookie_slot, VIEW_TITLE_LIMIT)];
                    float2 _; uint __;
                    cookie_c = t_cc.SampleLevel(s2, dir_to_cubemap_uvz(cube_dir, _, __), 0.0f).xyz;
                }
                if (ies_slot != 0u) {
                    TextureCube<float4> t_ic = ResourceDescriptorHeap[min(ies_slot, VIEW_TITLE_LIMIT)];
                    float2 _; uint __;
                    ies_c = t_ic.SampleLevel(s5, dir_to_cubemap_uvz(cube_dir, _, __), 40.0f * (length(l_dir) * f16tof32(l_u28))).xyz;
                }
            } else {
                // Type 3: Rectangular area light (LTC horizon-clipped quad solid angle)
                float side_w = dot(p_to_l, az);
                if (side_w >= 0.0f) continue;
                float hw = 0.5f * f16tof32(l_f36.x & 0xFFFFu);
                float hh = 0.5f * f16tof32(l_f36.x >> 16u);
                float3 v0 = p_to_l - ax * hw - ay * hh;
                float3 v1 = p_to_l + ax * hw - ay * hh;
                float3 v2 = p_to_l + ax * hw + ay * hh;
                float3 v3 = p_to_l - ax * hw + ay * hh;
                float s_omega = acos(clamp(dot(normalize(cross(v0, v1)), normalize(cross(v1, v2))), -1.0f, 1.0f))
                              + acos(clamp(dot(normalize(cross(v1, v2)), normalize(cross(v2, v3))), -1.0f, 1.0f))
                              + acos(clamp(dot(normalize(cross(v2, v3)), normalize(cross(v3, v0))), -1.0f, 1.0f))
                              + acos(clamp(dot(normalize(cross(v3, v0)), normalize(cross(v0, v1))), -1.0f, 1.0f));
                lt_atten = max(0.0f, s_omega * 0.079577468f);
                lut_val  = float2(max(0.0f, ndotl), 0.0f);
            }

            if (lt_atten <= 0.0f) continue;

            // Optional shadow caster test (`l_u16 >> 9 & 511 != 511`)
            uint sc_id = (l_u16 >> 9u) & 511u;
            if (sc_id != 511u) {
                uint sc_off   = sc_id * 136u;
                uint sc_flags = raw_load1(fc.r_shadow_casters, sc_off);
                bool sc_spot  = (sc_flags & 3u) == 3u;
                float4 r0 = asfloat(raw_load4(fc.r_shadow_casters, sc_off + 16u));
                float4 r1 = asfloat(raw_load4(fc.r_shadow_casters, sc_off + 32u));
                float4 of = asfloat(raw_load4(fc.r_shadow_casters, sc_off + 48u));
                float3 sb = hit_pos + of.yzw + asfloat(raw_load3(fc.r_frame, 220u));
                float  s_res = 1.0f;
                float  b_dot = (ndotl <= 0.0f && (view_flags & 2u) != 0u) ? 0.075f : 0.0f;
                float3 p_sc  = asfloat(raw_load3(fc.r_shadow_casters, sc_off + 92u));
                uint s_slot  = min(raw_load1(fc.r_shadow_casters, sc_off + 4u) & 0x07FFFFFFu, VIEW_TITLE_LIMIT);
                if (!sc_spot) {
                    float3 lp = float3(dot(r0.xyz, sb), dot(float3(r0.w, r1.xy), sb), dot(float3(r1.zw, of.x), sb));
                    float2 suv; uint face;
                    dir_to_cubemap_uvz(-normalize(lp), suv, face);
                    Texture2DArray<float4> t_ls = ResourceDescriptorHeap[s_slot];
                    s_res = t_ls.SampleCmpLevelZero(s4, float3(suv, float(face >> ((sc_flags >> 6u) & 1u))), p_sc.x * (length(lp) - b_dot) - asfloat(raw_load1(fc.r_shadow_casters, sc_off + 100u)));
                } else {
                    float3 lp = float3(dot(r0.xyz, sb), dot(float3(r0.w, r1.xy), sb), dot(float3(r1.zw, of.x), sb));
                    float inv_w = 1.0f / max(lp.z, 1e-20f);
                    Texture2D<float4> t_ls = ResourceDescriptorHeap[s_slot];
                    s_res = t_ls.SampleCmpLevelZero(s4, float2(-lp.x * inv_w * 0.5f + 0.5f, lp.y * inv_w * 0.5f + 0.5f), p_sc.x * (length(sb) - b_dot) - p_sc.z);
                }
                att_clip *= lerp(1.0f, s_res, float(raw_load1(fc.r_lights, l_off + 96u) >> 24u) * 0.0039215689f);
            }

            if (att_clip <= 0.0f) continue;

            // Radiance color & CIE-weighted cookie/IES + underwater extinction
            uint  ck_blend = (raw_load1(fc.r_lights, l_off + 84u) >> 9u) & 255u;
            float3 ck_mod  = lerp(1.0f, cookie_c, float(ck_blend) * 0.0039215689f) * ies_c;
            float4 lc      = asfloat(raw_load4(fc.r_light_colors, (l_u16 & 511u) << 4u));
            float3 l_col   = lc.xyz * lc.w * ck_mod * att_clip;

            if (w_trans_d > 0.0f) {
                float cos_w = max(9.9999997e-05f, -l_dir.z);
                float3 trans = exp2(-1.442695f * sun_extinct * (w_trans_d / cos_w));
                float om = 1.0f - saturate(abs(l_dir.z));
                l_col *= trans * (use_fresnel ? (0.98000002f - 0.98000002f * om * om * om * om * om) : 1.0f);
            }

            float  s_b = (two_sided && metallic > 0.0f) ? (0.31830987f * gi_vis) : 0.31830987f;
            float  s_f = (two_sided && metallic > 0.0f) ? (0.95492953f * metallic) : 0.0f;
            float  brdf_w = s_b * lut_val.x + s_f * lut_val.y;
            float  ies_w  = spec_f0 * float((l_u24 >> 16u) & 255u) * 0.0039215689f + (raw_load1(fc.r_lights, l_off + 44u) != 0u ? asfloat(raw_load1(fc.r_lights, l_off + 44u)) : 0.0f);
            acc += l_col * lt_atten * brdf_w * max(ies_w, p_ref > 0.0f ? 1.0f : 0.0f);
        }
    }
    return acc;
}


// Clustered surface decals + surface fog / volumetric fog ring (`secC` tail).
void eval_decals_and_fog(
    in FrameCtx fc,
    float3 hit_pos,
    float3 cam_pos,
    float3 normal,
    float  metallic,
    float  spec_f0,
    float  gi_vis,
    float  water_lum_scale,
    float  water_depth,
    bool   is_water_hit,
    bool   two_sided,
    uint   gbuf_zone,
    uint   view_flags,
    uint   decal_flags,
    inout float3 diff_acc,
    inout float3 spec_acc
) {
    // 1. Surface decals (`r_decal_clusters`, `r_decals`)
    if (decal_flags != 0u && ((raw_load1(fc.r_sky_cfg, 1804u) >> 4u) & 1u) != 1u) {
        int3 d_cell = int3(
            int(ceil((hit_pos.x - 8.0f - cam_pos.x - (-16.0f) * float(int(-0.0625f * cam_pos.x))) * 0.0625f)) + 15,
            int(ceil((hit_pos.y - 8.0f - cam_pos.y - (-16.0f) * float(int(-0.0625f * cam_pos.y))) * 0.0625f)) + 15,
            int(ceil(hit_pos.z * 0.0625f)) + 1
        );
        if (all(d_cell > int3(-1, -1, -1)) && all(d_cell < int3(30, 30, 15))) {
            uint cl_off = uint(d_cell.z * 900 + d_cell.y * 30 + d_cell.x) * 20u;
            uint d_cnt  = raw_load1(fc.r_decal_clusters, cl_off + 16u);
            if (d_cnt > 0u) {
                int   best_id  = -1;
                float best_w   = 0.0f;
                float best_raw = 0.0f;

                [loop]
                for (uint di = 0u; di < d_cnt; ++di) {
                    uint w = raw_load1(fc.r_decal_clusters, cl_off + ((di >> 1u) << 2u));
                    uint dec_id = (w >> ((di & 1u) << 4u)) & 2047u;
                    uint d_off  = dec_id * 92u;
                    float4 d0   = asfloat(raw_load4(fc.r_decals, d_off));
                    float3 d1   = asfloat(raw_load3(fc.r_decals, d_off + 16u));
                    float4 d4   = asfloat(raw_load4(fc.r_decals, d_off + 44u));
                    float4 d6   = asfloat(raw_load4(fc.r_decals, d_off + 64u));

                    float3 rel = d0.xyz - hit_pos;
                    float  d2  = dot(rel, rel);
                    float3 ldir = rel * rsqrt(max(d2, 1e-20f));
                    float  ndl = saturate(dot(-ldir, d1));
                    float  rad_t = saturate(1.0f - (d2 / max(d0.w * d0.w, 1e-20f)));
                    float  ang_t = saturate((ndl - d4.x) * d4.z);
                    float  sm_a  = ang_t * ang_t * (3.0f - 2.0f * ang_t);
                    float  pl_t  = 1.0f;
                    if (any(d6.xyz != 0.0f)) {
                        float s = saturate(dot(-d6.xyz, rel) + d6.w);
                        pl_t = s * s;
                    }
                    float raw_w = rad_t * rad_t * ang_t * sm_a * pl_t;
                    float score = raw_w * d4.w;
                    if (score > best_w) {
                        best_w   = score;
                        best_raw = raw_w;
                        best_id  = int(dec_id);
                    }
                }

                if (best_id != -1 && best_raw != 0.0f) {
                    uint d_off = uint(best_id) * 92u;
                    float2 uv_proj = asfloat(raw_load2(fc.r_decals, d_off + 84u));
                    float3 d_pos   = asfloat(raw_load3(fc.r_decals, d_off));
                    float3 d_dir   = asfloat(raw_load3(fc.r_decals, d_off + 16u));
                    float  d_scl   = asfloat(raw_load1(fc.r_decals, d_off + 28u));
                    float  d_pow   = asfloat(raw_load1(fc.r_decals, d_off + 56u));
                    uint   d_pk    = raw_load1(fc.r_decals, d_off + 80u);
                    float3 d_rel   = d_pos - hit_pos;
                    float  d_d2    = dot(d_rel, d_rel);
                    float  d_d     = rsqrt(max(d_d2, 1e-20f));
                    float3 u_d     = d_rel * d_d;

                    float  ndotl_d = dot(u_d, normal);
                    float  sgn_ndl = sqrt(abs(ndotl_d)) * ((ndotl_d < 0.0f && is_water_hit) ? -1.0f : 1.0f);
                    float  lum_r   = max(9.9999997e-06f, min(5.0f, d_scl));
                    float  inv_k   = 1.0f / (d_d2 + d_scl + lum_r * lum_r);
                    float  att_k   = lum_r * lum_r * inv_k;
                    float2 sp_lut  = fc.t_spec_lut.SampleLevel(s2, float2(sgn_ndl * 0.5f + 0.5f, sqrt(saturate(rsqrt(max(att_k, 1e-20f)) * 0.01010101f - 0.01010101f))), 0.0f).xy;

                    float3 d_tint = float3(float(d_pk & 255u), float((d_pk >> 8u) & 255u), float((d_pk >> 16u) & 255u)) * 0.0039215689f;
                    uint   arr_i  = d_pk & 255u;
                    if ((asuint(d_scl) & 0xFFu) != 255u) {
                        float3 ax = asfloat(raw_load3(fc.r_decals, d_off + 16u));
                        float4 qx = asfloat(raw_load4(fc.r_decals, d_off + 32u));
                        float  qz = asfloat(raw_load1(fc.r_decals, d_off + 48u));
                        float3 ay = cross(qx.xyz, ax);
                        float  proj_z = dot(ax, u_d) * qz;
                        float2 auv = float2(
                            dot(u_d, ay) * qx.w / max(proj_z, 1e-20f) * 0.5f + 0.5f,
                            -dot(u_d, qx.xyz) * qx.w / max(proj_z, 1e-20f) * 0.5f + 0.5f
                        );
                        float3 at = fc.t1_decal_arr.SampleLevel(s2, float3(auv, float(arr_i)), 0.0f).xyz;
                        d_tint *= at;
                    }

                    if (any(uv_proj != 0.0f)) {
                        uint qb = WaveGetLaneIndex() & ~3u;
                        float2 uv0 = float2(WaveReadLaneAt(uv_proj.x, qb),      WaveReadLaneAt(uv_proj.y, qb));
                        float2 uv1 = float2(WaveReadLaneAt(uv_proj.x, qb | 1u), WaveReadLaneAt(uv_proj.y, qb | 1u));
                        float2 uv2 = float2(WaveReadLaneAt(uv_proj.x, qb | 2u), WaveReadLaneAt(uv_proj.y, qb | 2u));
                        float2 ddx_u = uv1 - uv0;
                        float2 ddy_u = uv2 - uv0;
                        float4 da = fc.t_decal_b.SampleGrad(s6, uv_proj, ddx_u, ddy_u);
                        float  db = fc.t_decal_a.SampleGrad(s6, uv_proj, ddx_u, ddy_u).x;
                        d_tint *= da.xyz * db;
                    }

                    float  s_b  = (two_sided && metallic > 0.0f) ? (0.31830987f * gi_vis) : 0.31830987f;
                    float  s_f  = (two_sided && metallic > 0.0f) ? (0.95492953f * metallic) : 0.0f;
                    float  d_br = (best_raw / (lum_r * lum_r)) * att_k * (s_b * sp_lut.x + s_f * sp_lut.y) * d_pow * water_lum_scale;
                    diff_acc += d_tint * d_br;
                }
            }
        }
    }

    // 2. Surface distance fog & ground mist (`t_fog_noise`)
    float  h_len  = length(hit_pos);
    float4 fg_c   = asfloat(raw_load4(fc.r_frame, 1896u));
    float  fg_s   = asfloat(raw_load1(fc.r_frame, 1864u));
    float3 fg_rgb = asfloat(raw_load3(fc.r_frame, 2016u));

    float  f_lin  = saturate(h_len * fg_c.x + fg_c.y) * saturate(h_len * fg_c.z + fg_c.w);
    diff_acc += fg_rgb * (f_lin * (1.0f - gi_vis));

    if (fg_s > 0.0f && gbuf_zone == 0u) {
        float4 fg_uv_xf = asfloat(cbv_load4(fc.c_world, 2224u));
        float4 fg_ring  = asfloat(cbv_load4(fc.c_world, 2256u));
        float4 fg_col   = asfloat(cbv_load4(fc.c_world, 2880u));
        float3 fg_tint  = asfloat(raw_load3(fc.r_sky_cfg, 1276u));
        float  fg_pow   = asfloat(raw_load1(fc.r_frame, 1868u));
        float2 fg_d     = asfloat(raw_load2(fc.r_frame, 1888u));

        float2 n_uv = hit_pos.xy * fg_uv_xf.zw + fg_uv_xf.xy;
        float3 fg_n = fc.t_fog_noise.SampleLevel(s0, n_uv, 0.0f).xyz;
        float  r_w  = 1.0f;
        if (fg_ring.z != -1.0f) {
            float d_box = length(hit_pos.xy - fg_ring.xy);
            float t_r = saturate((fg_ring.z * d_box - fg_ring.w) / max(1.0f - fg_ring.w, 1e-20f));
            r_w = t_r * t_r * (3.0f - 2.0f * t_r) + 9.9999997e-05f;
        }
        float d_fac = pow(max(saturate(h_len * fg_d.x + fg_d.y), 1e-20f), fg_pow) * max(0.0f, normal.z);
        float fg_m  = fg_s * f_lin;
        float3 fg_s_col = float3(fg_col.y + fg_n.x * fg_m, fg_col.z + fg_n.y * fg_m, fg_col.w + fg_n.z * fg_m);
        diff_acc += fg_s_col * spec_acc * fg_tint * (d_fac * r_w);
    }
}

// Evaluate froxel light cluster transmittance + in-scattering for a ray segment.
float3 eval_froxel_cluster_segment(
    in FrameCtx fc,
    float3 seg_mid_rel,
    float3 seg_start,
    float3 cam_pos,
    float  ray_len
) {
    float3 fc_off = asfloat(raw_load3(fc.r_frame, 1756u));
    float3 fc_scl = asfloat(raw_load3(fc.r_frame, 1784u));
    float3 rel = seg_mid_rel - fc_off;
    float  ax  = max(abs(rel.x), max(abs(rel.y), abs(rel.z)));
    uint   lvl = uint(log2(max(ax * fc_scl.z, 1e-20f)));
    if (lvl >= 6u) return 0.0f;

    float cell_size = 0.03125f * fc_scl.x * float(1u << (lvl & 31u));
    float3 uvw = (rel / cell_size) * 0.5f + 0.5f;
    uint dim = raw_load1(fc.r_frame, 1772u);
    uint3 idx = uint3(uvw * float(dim));
    uint cid = ((lvl * dim + idx.x) * dim + idx.y) * dim + idx.z;

    uint w0 = fc.b_light_clusters.Load(min(cid << 3u, MAX_ELEMENT)).x;
    if ((w0 & ~128u) == 0u) return 0.0f;

    uint   has_ext = w0 & 255u;
    uint   m0      = w0 & 0xFFFFFF00u;
    float  seg_d   = length(seg_mid_rel - cam_pos);
    float  r_sq    = 0.025f * seg_d;
    float3 acc     = 0.0f;

    [loop]
    for (uint wi = 0u; wi < 8u; ++wi) {
        uint cm = (wi == 0u) ? m0 : (((has_ext & (1u << ((wi - 1u) & 31u))) != 0u) ? fc.b_light_clusters.Load(min((cid << 3u) + wi, MAX_ELEMENT)).x : 0u);
        uint am = WaveActiveBitOr(cm);
        if (am == 0u) continue;
        uint base_id = (wi << 5u) - 8u;
        [loop]
        while (am != 0u) {
            uint b = WaveReadLaneFirst(firstbitlow(am));
            am &= ~(1u << b);
            if (((cm >> b) & 1u) == 0u) continue;
            uint l_off = (base_id + b) << 9u;
            float3 lpos = asfloat(raw_load3(fc.r_lights, l_off));
            uint   lu16 = raw_load1(fc.r_lights, l_off + 16u);
            float4 lu48 = asfloat(raw_load4(fc.r_lights, l_off + 48u));
            float  lu88 = asfloat(raw_load1(fc.r_lights, l_off + 88u));
            float3 dvec = lpos - seg_mid_rel;
            float  d2   = dot(dvec, dvec);
            float  attn = saturate(d2 * f16tof32(raw_load1(fc.r_lights, l_off + 56u) & 0xFFFFu) + lu48.x) * (lu88 / max(d2 + r_sq, 1e-20f));
            if (attn > 0.0f) {
                float4 lc = asfloat(raw_load4(fc.r_light_colors, (lu16 & 511u) << 4u));
                acc += lc.xyz * lc.w * attn * 0.079577468f;
            }
        }
    }
    return acc;
}

// Shared atmospheric scattering + volumetric cloud shadow + froxel integration along a ray segment.
void eval_volumetric_segment(
    in FrameCtx fc,
    float3 seg_origin,
    float3 ray_dir,
    float  t_start,
    float  t_end,
    float  total_dist,
    bool   is_water,
    bool   use_sky_fade,
    inout float3 inout_trans,
    inout float3 inout_scatter
) {
    float span = max(0.0f, t_end - t_start);
    if (span <= 0.0f) return;

    float4 world_f  = asfloat(cbv_load4(fc.c_world, 2048u));
    float  step_max = min(world_f.z, t_end);
    float  d_span   = step_max - t_start;
    if (d_span <= 0.0f) return;

    float steps = max(1.0f, round(d_span * 0.0049999999f));
    float dt    = min(max(1e-06f, d_span / steps), max(0.0099999998f, d_span));
    float t_mid = min(t_start + 0.5f * dt, step_max);
    float3 p_mid = seg_origin + t_mid * ray_dir;

    float4 fog_0 = asfloat(cbv_load4(fc.c_world, 1168u));
    float4 c_a0  = asfloat(cbv_load4(fc.c_atmo, 176u));
    float4 c_a1  = asfloat(cbv_load4(fc.c_atmo, 192u));
    float4 c_a2  = asfloat(cbv_load4(fc.c_atmo, 224u));
    float  r_sky = length(p_mid.xy + float2(0.0f, 0.0f)) + 0.0f;

    float3 a_uv_t = fc.t_atmo_lut1d.SampleLevel(s2, pow(max(1e-20f, p_mid.z * 0.00012500001f), 0.25f), 0.0f).xyz;
    float  cloud_vis = 1.0f;
    float  h_mid = p_mid.z;
    if (h_mid < asfloat(raw_load1(fc.r_sky_cfg, 1756u))) {
        float4 sh_r0 = asfloat(cbv_load4(fc.c_world, 528u));
        float4 sh_r1 = asfloat(cbv_load4(fc.c_world, 544u));
        float2 suv   = float2(sh_r0.x * p_mid.x + sh_r1.x, -sh_r0.y * p_mid.y + (1.0f - sh_r1.y));
        float3 fg    = fc.t_vol_shadow.SampleLevel(s0, suv, 0.0f).xyz;
        float4 ca    = asfloat(cbv_load4(fc.c_world, 2672u));
        float  fade  = saturate((fg.x - h_mid) / (ca.w + 1e-07f)) * fg.z;
        cloud_vis    = saturate(1.0f - fade);
    }

    float4 c_ext = asfloat(cbv_load4(fc.c_world, 1088u));
    float4 c_sct = asfloat(cbv_load4(fc.c_world, 1104u));
    float3 seg_ext = c_ext.xyz * max(0.05f, cloud_vis);
    float3 seg_tr  = exp2(-1.442695f * span * seg_ext);
    float3 seg_sc  = (1.0f - seg_tr) * c_sct.xyz * a_uv_t * cloud_vis;

    // Froxel 3D grid integration (`t_froxel_grid`, `b_froxel_colors`, `c_froxel`)
    float4 fx_dim = asfloat(cbv_load4(fc.c_froxel, 23072u));
    float3 fx_uv  = (p_mid - asfloat(cbv_load4(fc.c_world, 2064u).xyz)) * (0.5f / (fx_dim.y * 0.5f)) * 0.5f + 0.5f;
    if (all(fx_uv > 0.0f) && all(fx_uv < 1.0f)) {
        uint dim_u = uint(fx_dim.x);
        uint3 fu   = min(uint3(fx_uv * fx_dim.x), uint3(dim_u - 1u, dim_u - 1u, (dim_u >> 1u) - 1u));
        [loop]
        for (uint sl = 0u; sl < 2u; ++sl) {
            uint bits = fc.t_froxel_grid.Load(int4(fu.xy, fu.z * 2u + sl, 0)).x;
            uint am   = WaveActiveBitOr(bits);
            while (am != 0u) {
                uint bi = firstbitlow(am);
                am &= ~(1u << bi);
                uint fid = (sl << 5u) + bi;
                float4 fc_col = fc.b_froxel_colors.Load(min((fid << 1u) | 1u, MAX_ELEMENT));
                seg_sc += fc_col.xyz * span * 0.01f;
            }
        }
    }

    if (total_dist < 10000.0f) {
        float4 d_fog = asfloat(cbv_load4(fc.c_world, 2576u));
        float  w_cl  = max(0.050000001f, saturate(total_dist * d_fog.x + d_fog.y));
        seg_tr *= w_cl;
    }

    inout_scatter += seg_sc * inout_trans;
    inout_trans   *= seg_tr;
}

// Milky Way + starfield cubemap evaluation with manual wrapped bilinear filtering on `t_milky_way`.
float3 eval_milkyway_and_stars(
    in FrameCtx fc,
    float3 ray_dir,
    float3 ray_off,
    float3 moon_pos,
    float  moon_r,
    float2 moon_fade,
    float  ray_dist,
    bool   is_water
) {
    float  mw_d = length(float3(ray_off.x - moon_pos.x, ray_off.y - moon_pos.y, ray_off.z + ray_dist));
    float  mw_mask = saturate((mw_d - moon_r - moon_fade.x) * moon_fade.y);
    float  fade_h = is_water ? 1.0f : saturate((ray_dist - 100.0f) * 0.02f);
    if (mw_mask > 0.0f) return 0.0f;

    float3 lum = 0.0f;
    uint4  mw_a = cbv_load4(fc.c_world, 2768u);
    float  mw_s = asfloat(cbv_load4(fc.c_world, 2784u).x);
    float  lim  = mw_s * (1.0f + 0.5f / float(mw_a.w));
    if (!is_water && fade_h > 0.0f && abs(ray_off.x) <= lim && abs(ray_off.y) <= lim) {
        float n = float(mw_a.w);
        float2 p = float2((ray_off.x / mw_s + 1.0f) * n - 0.5f, (ray_off.y / mw_s + 1.0f) * n - 0.5f);
        int2   ip = int2(floor(p));
        float2 fr = float2(clamp_frac(p.x), clamp_frac(p.y));
        uint   rep = cbv_load4(fc.c_world, 2832u).x;
        float  tot = float(rep * mw_a.w);
        int2   i0 = ((ip % int(mw_a.w)) + int(mw_a.w)) % int(mw_a.w);
        int2   i1 = ((ip + 1) % int(mw_a.w) + int(mw_a.w)) % int(mw_a.w);
        float2 u0 = (float2(i0) + 0.5f) / tot;
        float2 u1 = (float2(i1) + 0.5f) / tot;
        float3 m00 = fc.t_milky_way.SampleLevel(s2, float2(u0.x, u0.y), 0.0f).xyz;
        float3 m10 = fc.t_milky_way.SampleLevel(s2, float2(u1.x, u0.y), 0.0f).xyz;
        float3 m01 = fc.t_milky_way.SampleLevel(s2, float2(u0.x, u1.y), 0.0f).xyz;
        float3 m11 = fc.t_milky_way.SampleLevel(s2, float2(u1.x, u1.y), 0.0f).xyz;
        float3 mw = lerp(lerp(m00, m10, fr.x), lerp(m01, m11, fr.x), fr.y);
        float exp_s = asfloat(raw_load1(fc.r_exposure, 8u));
        lum = mw * exp_s * fade_h;
    }

    if (mw_mask < 1.0f) {
        float2 _; uint __;
        float3 st_c = fc.tc_stars.SampleLevel(s2, dir_to_cubemap_uvz(ray_dir, _, __), 0.0f).xyz;
        float exp_s = asfloat(raw_load1(fc.r_exposure, 8u));
        lum += st_c * (1.0f - mw_mask) * exp_s;
    }
    return lum;
}

// Store 8x8 octahedral tile pixel and 1-pixel wrap/mirror borders into UAV atlas (`rwtex`), plus tile metric.
void write_octahedral_tile(
    RWTexture2D<float4> rwtex,
    RWBuffer<float4> rwbuf,
    uint tile_idx,
    uint tx,
    uint ty,
    uint dst_x,
    uint dst_y,
    uint base_x,
    uint base_y,
    float3 rgb,
    uint tile_sum_val,
    bool is_lane0
) {
    rwtex[int2(dst_x, dst_y)] = float4(rgb, 0.0f);

    if (tx == 0u) {
        rwtex[int2(base_x, base_y + (7u - ty))] = float4(rgb, 0.0f);
        if (ty == 0u) rwtex[int2(base_x + 9u, base_y + 9u)] = float4(rgb, 0.0f);
        if (ty == 7u) rwtex[int2(base_x + 9u, dst_y)]      = float4(rgb, 0.0f);
    }
    if (ty == 0u) {
        rwtex[int2(base_x + (7u - tx) + 1u, base_y)] = float4(rgb, 0.0f);
    }
    if (tx == 7u) {
        rwtex[int2(base_x + 9u, base_y + (7u - ty) + 1u)] = float4(rgb, 0.0f);
        if (ty == 7u) rwtex[int2(base_x, base_y)]        = float4(rgb, 0.0f);
        if (ty == 0u) rwtex[int2(base_x, base_y + 9u)]   = float4(rgb, 0.0f);
    }
    if (ty == 7u) {
        rwtex[int2(base_x + (7u - tx) + 1u, base_y + 9u)] = float4(rgb, 0.0f);
    }

    if (is_lane0) {
        float metric_f = float(uint(255.0f * saturate(float(tile_sum_val) * 0.0625f)));
        rwbuf[min(tile_idx, MAX_ELEMENT)] = metric_f.xxxx;
    }
}

[numthreads(64, 1, 1)]
void main(uint3 gtid : SV_GroupThreadID, uint3 gid : SV_GroupID) {
    uint tid      = gtid.x;
    uint tile_idx = gid.x + ud[2].x;
    bool is_lane0 = (tid == 0u);
    if (is_lane0) gs_tile_sum = 0u;
    GroupMemoryBarrierWithGroupSync();

    uint tbl0 = ud[1].x;
    uint tbl1 = ud[1].y;
    FrameCtx fc = load_frame_ctx(tbl0, tbl1);
    RWTexture2D<float4> rwtex = heap_rwtex2d(tbl1, 416u);
    RWBuffer<float4>    rwbuf = heap_rwbuf(tbl1, 384u);

    // 1. Tile header + reflection grid unpack + octahedral tile pixel coordinates
    uint2 t_hdr  = fc.b1_tiles.Load(min(tile_idx, MAX_ELEMENT)).xy;
    uint  t_z    = t_hdr.x >> 29u;
    uint  t_cell = t_hdr.x & 0x0FFFFFFFu;
    float3 cam_p = asfloat(raw_load3(fc.c1_cam, 192u));
    float4 c1_v0 = asfloat(cbv_load4(fc.c1_view, 0u));
    uint4  c1_v1 = cbv_load4(fc.c1_view, 16u);

    uint2  grid_dim = raw_load2(fc.r_frame, 1420u);
    uint   grid_n   = grid_dim.x * grid_dim.y;
    uint   cell_id  = t_z * c1_v1.y + t_cell;
    uint   first_r  = WaveReadLaneFirst(fc.b_refl_grid.Load(min(cell_id, MAX_ELEMENT)).x);
    bool   is_env_m = ((first_r >> 17u) & 4095u) != 0u;

    uint   t_lidx  = (t_hdr.y & 127u) * 10u;
    uint   t_lidy  = (t_hdr.y >> 7u) * 10u;
    uint   ty      = tid >> 3u;
    uint   tx      = tid & 7u;
    uint   base_x  = t_lidx | 1u;
    uint   base_y  = t_lidy | 1u;
    uint   dst_x   = base_x + tx;
    uint   dst_y   = base_y + ty;

    // Decoded octahedral ray direction & world probe origin
    float4 tile_xf4 = asfloat(raw_load4(fc.r_frame, 1428u + (t_z << 4u)));
    float  tile_sc  = asfloat(raw_load1(fc.r_frame, 1520u + (t_z << 4u)));
    uint   cell_xy  = t_cell % grid_n;
    uint   cx_i     = t_cell / grid_n;
    uint   cy_i     = cell_xy / grid_dim.y;
    uint   cz_i     = cell_xy % grid_dim.y;
    float3 n_cell   = (float3(float(cx_i), float(cy_i), float(cz_i)) + 0.5f) / float3(grid_dim.x, grid_dim.x, grid_dim.y) * 2.0f - 1.0f;
    float3 p_origin = float3(tile_xf4.w * n_cell.x + tile_xf4.x, tile_xf4.w * n_cell.y + tile_xf4.y, tile_sc * n_cell.z + tile_xf4.z);

    // 3D PCG hash jitter for probe ray direction & stochastic sampling
    int3   icp = int3(floor(p_origin - 0.25f - cam_p));
    uint   h   = pcg_advance(tid);
    uint   hx  = pcg_advance(uint(icp.x) & 0x00FFFFFFu);
    uint   hy  = pcg_advance(uint(icp.y) & 0x00FFFFFFu);
    uint   hz  = pcg_advance(uint(icp.z) & 0x00FFFFFFu);
    uint   s1v = ((hy & 0x00FFFFFFu) * (h & 0x00FFFFFFu)) + hx;
    uint   s2v = ((s1v & 0x00FFFFFFu) * (hz & 0x00FFFFFFu)) + hy;
    uint   s3v = ((s1v & 0x00FFFFFFu) * (s2v & 0x00FFFFFFu)) + hz;
    uint   s4v = ((s2v & 0x00FFFFFFu) * (s3v & 0x00FFFFFFu)) + h;
    uint   r_a = ((s2v ^ (s2v >> 12u)) & 0x00FFFFFFu) * ((s4v ^ (s4v >> 12u)) & 0x00FFFFFFu) + (s1v ^ (s1v >> 12u));
    uint   r_b = ((r_a & 0x00FFFFFFu) * ((s3v ^ (s3v >> 12u)) & 0x00FFFFFFu)) + (s2v ^ (s2v >> 12u));
    float2 oct_u = float2(
        (float(tx) + 0.5f + (float(r_a & 0x00FFFFFFu) * 5.9604645e-08f - 0.5f) * c1_v0.z) * 0.25f - 1.0f,
        (float(ty) + 0.5f + (float(r_b & 0x00FFFFFFu) * 5.9604645e-08f - 0.5f) * c1_v0.z) * 0.25f - 1.0f
    );
    float  ox = abs(oct_u.x), oy = abs(oct_u.y);
    float  oz = 1.0f - ox - oy;
    float  sin_phi = sin(1.5707964f * 0.5f * ((abs(oz) < 1.0f) ? ((abs(oct_u.y) - abs(oct_u.x)) / (1.0f - abs(oz)) + 1.0f) : 0.0f));
    float  cos_phi = cos(1.5707964f * 0.5f * ((abs(oz) < 1.0f) ? ((abs(oct_u.y) - abs(oct_u.x)) / (1.0f - abs(oz)) + 1.0f) : 0.0f));
    float  r_xy = sqrt(max(0.0f, (2.0f - abs(oz)) * abs(oz)));
    float3 ray_dir = normalize(float3(
        ((oct_u.x < 0.0f) ? -1.0f : 1.0f) * r_xy * cos_phi,
        ((oct_u.y < 0.0f) ? -1.0f : 1.0f) * r_xy * sin_phi,
        oz
    ));

    // 2. Unpack primary GBuffer hit (`b1_gbuffer`)
    uint gb_base = ((t_hdr.y << 6u) + tid) * 6u;
    uint g0 = fc.b1_gbuffer.Load(min(gb_base,      MAX_ELEMENT)).x;
    uint g1 = fc.b1_gbuffer.Load(min(gb_base + 1u, MAX_ELEMENT)).x;
    uint g2 = fc.b1_gbuffer.Load(min(gb_base + 2u, MAX_ELEMENT)).x;
    uint g3 = fc.b1_gbuffer.Load(min(gb_base + 3u, MAX_ELEMENT)).x;
    uint g4 = fc.b1_gbuffer.Load(min(gb_base + 4u, MAX_ELEMENT)).x;
    uint g5 = fc.b1_gbuffer.Load(min(gb_base + 5u, MAX_ELEMENT)).x;

    uint  gbuf_mode = g5 & 15u;
    float depth     = asfloat(g0);
    bool  valid     = (depth > 0.0f) && ((gbuf_mode == 0u) || (gbuf_mode == 1u));
    float3 albedo   = 0.0f;
    float3 normal   = float3(0.0f, 0.0f, 1.0f);
    float3 emissive = 0.0f;
    float  metallic = 0.0f;
    float  rough    = 1.0f;
    float  spec_f0  = 0.0f;
    uint   gbuf_zone = 0u;
    bool   two_sided = false;

    if (valid && gbuf_mode == 0u) {
        albedo   = float3(float(g1 & 255u), float((g1 >> 8u) & 255u), float((g1 >> 16u) & 255u)) * 0.0039215689f;
        metallic = float((g1 >> 24u) & 255u) * 0.0039215689f;
        float2 np = float2(asfloat(g2), asfloat(g3));
        normal   = normalize(float3(np, sqrt(max(0.0f, 1.0f - dot(np, np)))));
        if ((g4 & 1u) != 0u) normal.z = -normal.z;
        rough    = max(0.04f, float((g4 >> 8u) & 255u) * 0.0039215689f);
        spec_f0  = float((g4 >> 16u) & 255u) * 0.0039215689f;
        gbuf_zone = (g5 >> 4u) & 4095u;
        two_sided = ((g5 >> 16u) & 1u) != 0u;
    } else if (valid) {
        emissive = float3(asfloat(g1), asfloat(g2), asfloat(g3));
    }

    float t1_depth_f = fc.t1_depth.Load(int3(dst_x, dst_y, 0)).x;
    uint  coher_diff = (abs(depth - t1_depth_f) > 0.05f * max(depth, 1.0f)) ? 1u : 0u;
    uint  w_sum      = WaveActiveSum(valid ? coher_diff : 0u);
    if (WaveIsFirstLane() && w_sum != 0u) InterlockedAdd(gs_tile_sum, w_sum);
    GroupMemoryBarrierWithGroupSync();
    uint tile_metric = gs_tile_sum;

    if (!valid) {
        write_octahedral_tile(rwtex, rwbuf, tile_idx, tx, ty, dst_x, dst_y, base_x, base_y, 0.0f, tile_metric, is_lane0);
        return;
    }

    float  hdr_scale  = asfloat(raw_load1(fc.r_exposure, 8u));
    float  exp_scale  = asfloat(raw_load1(fc.r_exposure, 12u));
    uint   view_flags = raw_load1(fc.r_frame, 1804u);
    uint   max_lvl    = raw_load1(fc.r_frame, 1840u);
    float3 hit_pos    = p_origin + depth * ray_dir;
    float3 cam_rel    = hit_pos - cam_p;
    float3 rand3      = float3(float(r_a & 0x00FFFFFFu), float(r_b & 0x00FFFFFFu), float(h & 0x00FFFFFFu)) * 5.9604645e-08f;

    uint   water_tile = fc.b1_tile_water.Load(min(tile_idx, MAX_ELEMENT)).x;
    float  tile_wz    = asfloat(water_tile);
    bool   has_water  = (water_tile != 0u);
    float  water_dist = has_water ? max(0.0f, tile_wz - hit_pos.z) : 0.0f;
    float  water_fade = has_water ? saturate(asfloat(cbv_load4(fc.c_world, 2864u).x) + (hit_pos.z - fc.t1_depth.SampleLevel(s0, 0.5f, 0.0f).x) * eval_exp_falloff_abs(asfloat(cbv_load4(fc.c_world, 2864u).x))) : 1.0f;

    float3 final_rgb = 0.0f;

    if (depth < 10000.0f) {
        if (gbuf_mode == 0u && metallic != 0.0f && (gbuf_zone == 0u || gbuf_zone == 8189u)) {
            // Fast Sec A diffuse probe path
            float3 rad, p_col; float hit_v; int3 _; uint __;
            gather_diffuse_gi(fc, hit_pos, normal, rand3, gbuf_zone, grid_dim, max_lvl, hdr_scale, rad, hit_v, p_col, _, __);
            float3 direct_lit = rad * albedo * 0.31830987f;
            float3 out_tr = 1.0f, out_sc = 0.0f;
            eval_volumetric_segment(fc, cam_p, ray_dir, 0.0f, depth, depth, has_water, true, out_tr, out_sc);
            final_rgb = direct_lit * out_tr + out_sc;
        } else {
            // Full Sec B + Sec C + Sec E surface path
            float3 refl_dir = reflect(ray_dir, normal);
            float4 brdf     = fc.t_brdf_lut.SampleLevel(s1, float2(rough, 0.5f), 0.0f);
            float3 gi_diff = 0.0f, gi_spec = 0.0f;
            float  gi_vis  = 0.0f, spec_vis = 0.0f;

            if ((view_flags & 4u) != 0u) {
                gather_refl_probe_radiance(fc, hit_pos + 0.25f * (ray_dir - normal), hit_pos, refl_dir, rand3, gbuf_zone, 1.0f, false, grid_dim, max_lvl, hdr_scale, false, gi_diff, gi_vis);
                if (metallic > 0.0f && rough < asfloat(raw_load1(fc.r_frame, 2012u))) {
                    gather_refl_probe_radiance(fc, hit_pos, hit_pos, refl_dir, rand3, gbuf_zone, gi_vis, false, grid_dim, max_lvl, hdr_scale, true, gi_spec, spec_vis);
                }
            }

            float3 sun_lit, sun_extinct;
            eval_sun_lighting(fc, hit_pos, normal, metallic, rough, gi_vis, water_fade, two_sided, water_dist, view_flags, gbuf_zone, false, has_water, sun_lit, sun_extinct);

            uint cluster_id = 0xFFFFFFFFu;
            if ((view_flags & 1u) != 0u) {
                float3 fc_off = asfloat(raw_load3(fc.r_frame, 1756u));
                float3 fc_scl = asfloat(raw_load3(fc.r_frame, 1784u));
                float3 r_cl   = hit_pos - fc_off;
                uint   lvl_c  = uint(log2(max(max(abs(r_cl.x), max(abs(r_cl.y), abs(r_cl.z))) * fc_scl.z, 1e-20f)));
                if (lvl_c < 6u) {
                    uint d_c = raw_load1(fc.r_frame, 1772u);
                    uint3 ic = uint3(((r_cl / (0.03125f * fc_scl.x * float(1u << (lvl_c & 31u)))) * 0.5f + 0.5f) * float(d_c));
                    cluster_id = ((lvl_c * d_c + ic.x) * d_c + ic.y) * d_c + ic.z;
                }
            }
            float3 local_lit = eval_surface_local_lights(fc, hit_pos, normal, metallic, spec_f0, gi_vis, rough, two_sided, gbuf_zone, view_flags, cluster_id, sun_extinct, water_dist, has_water);

            float3 diff_acc = (gi_diff * 0.31830987f * brdf.z + sun_lit + local_lit);
            float3 spec_acc = gi_spec * (0.039999999f * (brdf.y - brdf.x));
            eval_decals_and_fog(fc, hit_pos, cam_p, normal, metallic, spec_f0, gi_vis, fc.t_spec_lut.SampleLevel(s2, float2(0.5f, 1.0f), 0.0f).x, water_dist, has_water, two_sided, gbuf_zone, view_flags, view_flags & 16u, diff_acc, spec_acc);

            float3 surf_rad = albedo * diff_acc + spec_acc;
            float3 out_tr = 1.0f, out_sc = 0.0f;
            eval_volumetric_segment(fc, cam_p, ray_dir, 0.0f, depth, depth, has_water, true, out_tr, out_sc);
            final_rgb = surf_rad * out_tr + out_sc;
        }

        if ((c1_v1.y & 64u) != 0u && any(emissive != 0.0f)) {
            final_rgb = emissive;
        }
    } else {
        // Sec F: Far sky dome + clouds + Milky Way + stars + water/Fresnel composite
        float4 d_pos = asfloat(cbv_load4(fc.c_world, 2320u));
        float4 m_fad = asfloat(cbv_load4(fc.c_world, 992u));
        float3 sky_c = emissive;
        if (ray_dir.z >= 0.0f) {
            float3 sd_off = asfloat(raw_load2(fc.r_sky_cfg, 1772u)).xyx;
            float2 sd_scl = float2(asfloat(raw_load1(fc.r_sky_cfg, 1760u)), asfloat(raw_load1(fc.r_sky_cfg, 1764u)));
            float  inv_z  = 1.0f / max(ray_dir.z, 1e-20f);
            float2 suv    = float2((p_origin.x - cam_p.x + max(0.0f, p_origin.z) * ray_dir.x * inv_z) * sd_scl.x + sd_off.x,
                                   (p_origin.y - cam_p.y + max(0.0f, p_origin.z) * ray_dir.y * inv_z) * sd_scl.y + asfloat(raw_load1(fc.r_sky_cfg, 1776u)));
            sky_c = fc.t_sky_dome.SampleLevel(s2, suv, 0.0f).xyz * hdr_scale;
        }
        sky_c += eval_milkyway_and_stars(fc, ray_dir, hit_pos - cam_p, float3(asfloat(raw_load2(fc.r_frame, 600u)), 0.0f), d_pos.z, m_fad.xz, depth, has_water);
        float3 out_tr = 1.0f, out_sc = 0.0f;
        eval_volumetric_segment(fc, cam_p, ray_dir, 0.0f, 10000.0f, depth, has_water, false, out_tr, out_sc);
        final_rgb = sky_c * out_tr + out_sc;
        if (is_env_m) final_rgb *= asfloat(raw_load3(fc.r1_water_cfg, 328u));
    }

    final_rgb *= exp_scale;
    write_octahedral_tile(rwtex, rwbuf, tile_idx, tx, ty, dst_x, dst_y, base_x, base_y, final_rgb, tile_metric, is_lane0);
}
