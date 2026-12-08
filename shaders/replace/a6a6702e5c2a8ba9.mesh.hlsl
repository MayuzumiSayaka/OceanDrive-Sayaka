// a6a6702e5c2a8ba9, mesh (paired with pixel shader 43fc2af1f70920f1).
// Exact native SM 6.6 HLSL replacement:
// - Decodes group-uniform meshlet (numVerts, numPrims) upfront and calls SetMeshOutputCounts(numVerts, numPrims)
//   dynamically (returning SetMeshOutputCounts(0, 0) for out-of-range/empty meshlets) instead of hardcoding (128, 128).
// - Eliminates redundant t252/t253/CBV/RawView lookups (hoisted once), legacy_mul NaN/zero select bloat,
//   FMax/FMin zero/NaN guards, and Wave64->32 WaveReadLaneFirst artifacts.
// - Factors the duplicated current/previous-frame wind field + flutter evaluation into a single shared helper.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

SamplerState s0 : register(s0, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);
ByteAddressBuffer root3       : register(t3,   space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

static const float INV_2PI = 0.1591549367f;
static const float TWO_PI  = 6.283185482f;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_entry(uint tbl_base, uint byte_off) {
    return table_lists.Load(min(((tbl_base + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_cbv(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

RawView make_raw(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(word, SHIFT_MASK) << 2u);
    return v;
}

uint raw_addr(uint base, uint off) {
    uint at = base + off;
    return min((at < base) ? off : at, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

Texture1D<float4> table_tex1d(uint word) {
    Texture1D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

Texture2D<float4> table_tex2d(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

Texture3D<float4> table_tex3d(uint word) {
    Texture3D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

Texture2D<float4> heap_tex2d(uint idx) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(idx, VIEW_TITLE_LIMIT)];
    return r;
}

uint stream_addr(uint desc, uint vidx) {
    return ((desc >> 7u) & 0x01FFFFFCu) + ((desc >> 3u) & 0x3Cu) * vidx;
}

float3 unpack_oct_normal(float2 oct) {
    float z = 1.0f - abs(oct.x) - abs(oct.y);
    float fold = saturate(-z);
    float2 xy = float2(
        oct.x + ((oct.x >= 0.0f) ? -fold : fold),
        oct.y + ((oct.y >= 0.0f) ? -fold : fold)
    );
    return normalize(float3(xy.x, xy.y, z));
}

float2 pack_oct_normal(float3 n) {
    float inv_l1 = 1.0f / (abs(n.x) + abs(n.y) + abs(n.z));
    float fold = saturate(-n.z * inv_l1);
    float2 xy = float2(
        mad(n.x, inv_l1, (n.x >= 0.0f) ? fold : -fold),
        mad(n.y, inv_l1, (n.y >= 0.0f) ? fold : -fold)
    );
    return mad(xy, 0.5f, 0.5f);
}

uint pack_f16_pair(float lo, float hi) {
    return (f32tof16(lo) & 0xFFFFu) | (f32tof16(hi) << 16u);
}

float2 sincos_turns(float turns_unwrapped) {
    float t = turns_unwrapped - trunc(turns_unwrapped);
    float r = t - round(t);
    if (t == 0.0f) {
        r = t;
    }
    float a  = r * TWO_PI;
    float ar = abs(r);
    float s  = (ar == 0.5f)  ? 0.0f : sin(a);
    float c  = (ar == 0.25f) ? 0.0f : cos(a);
    return float2(s, c);
}

uint lcg24(uint x) {
    return (x & 0xFFFFFFu) * 12616645u + 1013904223u;
}

void prng_flutter(float4 seed, out float2 rnd_uv, out float2 rnd_dir_norm) {
    uint h0 = lcg24(asuint(seed.x));
    uint h1 = lcg24(asuint(seed.y));
    uint h2 = lcg24(asuint(seed.z));
    uint h3 = lcg24(asuint(seed.w));

    uint s0 = (h2 & 0xFFFFFFu) * (h0 & 0xFFFFFFu) + h1;
    uint s1 = (s0 & 0xFFFFFFu) * (h3 & 0xFFFFFFu) + h2;
    uint s2 = (s0 & 0xFFFFFFu) * (s1 & 0xFFFFFFu) + h3;
    uint s3 = (s1 & 0xFFFFFFu) * (s2 & 0xFFFFFFu) + h0;

    uint x0 = (s0 >> 12u) ^ s0;
    uint x1 = (s1 >> 12u) ^ s1;
    uint x2 = (s2 >> 12u) ^ s2;
    uint x3 = (s3 >> 12u) ^ s3;

    uint t0 = (x1 & 0xFFFFFFu) * (x3 & 0xFFFFFFu) + x0;
    uint t1 = (t0 & 0xFFFFFFu) * (x2 & 0xFFFFFFu) + x1;
    uint t2 = (t0 & 0xFFFFFFu) * (t1 & 0xFFFFFFu) + x2;
    uint t3 = (t1 & 0xFFFFFFu) * (t2 & 0xFFFFFFu) + x3;

    uint u0 = t0 & 0xFFFFFFu;
    uint u1 = t1 & 0xFFFFFFu;

    uint k0 = lcg24(t0);
    uint k1 = lcg24(t1);
    uint k2 = lcg24(t2);
    uint k3 = lcg24(t3);

    uint p0 = (k1 & 0xFFFFFFu) * (k3 & 0xFFFFFFu) + k0;
    uint p1 = (p0 & 0xFFFFFFu) * (k2 & 0xFFFFFFu) + k1;
    uint p2 = (p0 & 0xFFFFFFu) * (p1 & 0xFFFFFFu) + k2;
    uint p3 = (p1 & 0xFFFFFFu) * (p2 & 0xFFFFFFu) + k3;

    uint q0 = (p0 >> 12u) ^ p0;
    uint q1 = (p1 >> 12u) ^ p1;
    uint q2 = (p2 >> 12u) ^ p2;
    uint q3 = (p3 >> 12u) ^ p3;

    uint r0 = (q1 & 0xFFFFFFu) * (q3 & 0xFFFFFFu) + q0;
    uint r1 = (r0 & 0xFFFFFFu) * (q2 & 0xFFFFFFu) + q1;

    rnd_uv = float2(float(u0), float(u1)) * 5.960464478e-08f;
    float2 d = mad(1.192092896e-07f, float2(float(r0 & 0xFFFFFFu), float(r1 & 0xFFFFFFu)), -1.0f);
    rnd_dir_norm = d * rsqrt(dot(d, d));
}

struct SharedWindRes {
    RawView rv_A_380;
    RawView rv_A_9e0;
    RawView rv_A_780;
    RawView rv_A_a60;
    RawView rv_A_6e0;
    Texture3D<float4> tex_gust_shared;
    Texture2D<float4> tex_ground0;
    Texture2D<float4> tex_ground1;
    Texture2D<float4> tex_ground2;
    Texture2D<float4> tex_ground_h;
    Texture1D<float4> tex_flutter1d;
    Texture2D<float4> tex_flutter2d_a;
    Texture2D<float4> tex_flutter2d_b;
    SamplerState s64;
    SamplerState s66;
    SamplerState s67;
    float3 world_pre;
    float2 base_xy;
    float  pos_z;
    float4 flutter_seed;
    float4 c128;
    float4 c144;
    float  wind_mul_base;
    float  leaf_weight;
    float  branch_weight;
    uint   mat_stride_off;
    bool   no_flutter;
    bool   no_micro_flutter;
};

struct FrameWindRes {
    uint frame_base;
    uint time_off;
    Texture3D<float4> tex_box0;
    Texture3D<float4> tex_box1;
    Texture3D<float4> tex_box2;
    Texture3D<float4> tex_box3;
    RawView rv_wake;
};

float4 eval_wind_frame(SharedWindRes sw, FrameWindRes fw, out float out_w_len) {
    uint  fb             = fw.frame_base;
    float strength_scale = asfloat(raw_load1(sw.rv_A_380, fb + 92u));
    uint  wind_flags     = raw_load1(sw.rv_A_380, fb + 140u);
    float wind_strength  = strength_scale * sw.wind_mul_base;
    bool  gust_flag      = ((wind_flags >> 1u) & 1u) != 0u;
    bool  flag_3d        = (wind_flags & 4u) != 0u;

    float3 wind_vec  = float3(0.0f, 0.0f, 0.0f);
    float  wind_alph = 0.0f;
    float  edge_fade = 0.0f;

    if (!flag_3d) {
        float3 bmin   = asfloat(raw_load3(sw.rv_A_380, fb + 296u));
        float3 binv   = asfloat(raw_load3(sw.rv_A_380, fb + 332u));
        float  bscale = asfloat(raw_load1(sw.rv_A_380, fb + 348u));
        float3 coord  = (sw.world_pre - bmin) * binv * bscale;
        float3 cabs   = abs(coord - 0.5f);
        if (all(cabs <= 0.5f)) {
            float m = max(max(cabs.x, cabs.y), cabs.z);
            edge_fade = saturate(-5.0f * (m - 0.5f));
            if (gust_flag && (wind_strength > 0.0f)) {
                wind_vec = fw.tex_box1.SampleLevel(sw.s64, coord, 0.0f).xyz;
                float g_val     = sw.tex_gust_shared.SampleLevel(sw.s64, coord, 0.0f).x;
                float gust_bias = asfloat(raw_load1(sw.rv_A_380, fb + 96u));
                float len_scale = asfloat(raw_load1(sw.rv_A_380, fb + 372u));
                float d         = (2.0f - gust_bias) - length(wind_vec) / len_scale;
                float d_clamped = clamp(d, 0.001000000047f, 1.0f);
                wind_alph = saturate((1.0f - exp(log(1.0f - g_val) / d_clamped)) * wind_strength);
            } else {
                wind_vec = fw.tex_box1.SampleLevel(sw.s64, coord, 0.0f).xyz;
            }
        }
    } else {
        float3 bmin   = asfloat(raw_load3(sw.rv_A_380, fb + 488u));
        float3 binv   = asfloat(raw_load3(sw.rv_A_380, fb + 524u));
        float  bscale = asfloat(raw_load1(sw.rv_A_380, fb + 540u));
        float3 coord  = (sw.world_pre - bmin) * binv * bscale;
        float3 cabs   = abs(coord - 0.5f);
        if (all(cabs <= 0.5f)) {
            float m = max(max(cabs.x, cabs.y), cabs.z);
            edge_fade = saturate(-10.0f * (m - 0.5f));
            float4 s  = fw.tex_box0.SampleLevel(sw.s64, coord, 0.0f);
            wind_vec  = s.xyz;
            wind_alph = saturate(s.w * wind_strength);
        }
    }

    if (wind_alph > 0.0f) {
        float  bw     = asfloat(raw_load1(sw.rv_A_380, fb + 292u));
        float3 bmin   = asfloat(raw_load3(sw.rv_A_380, fb + 584u));
        float3 binv   = asfloat(raw_load3(sw.rv_A_380, fb + 620u));
        float  bscale = asfloat(raw_load1(sw.rv_A_380, fb + 636u));
        float3 coord  = (sw.world_pre - bmin) * binv * bscale;
        float3 s2     = fw.tex_box2.SampleLevel(sw.s64, coord, 0.0f).xyz * bw;
        wind_vec      = mad(s2 - wind_vec, wind_alph, wind_vec);
        edge_fade     = 1.0f;
    }

    if (edge_fade < 1.0f) {
        float3 bmin   = asfloat(raw_load3(sw.rv_A_380, fb + 392u));
        float3 binv   = asfloat(raw_load3(sw.rv_A_380, fb + 428u));
        float  bscale = asfloat(raw_load1(sw.rv_A_380, fb + 444u));
        float3 coord  = (sw.world_pre - bmin) * bscale * binv;
        float3 cabs   = abs(coord - 0.5f);
        if (all(cabs <= 0.5f)) {
            float m = max(max(cabs.x, cabs.y), cabs.z);
            float3 s3 = fw.tex_box3.SampleLevel(sw.s64, coord, 0.0f).xyz;
            float4 v4 = asfloat(raw_load4(sw.rv_A_380, fb + 160u));
            float2 hh = asfloat(raw_load2(sw.rv_A_380, fb + 176u));
            float  k  = asfloat(raw_load1(sw.rv_A_380, fb + 288u));
            float  tz = saturate(v4.w * sw.world_pre.z);
            float  h  = mad(hh.y - hh.x, tz, hh.x);
            float3 base_v     = v4.xyz * h;
            float3 blended_s3 = mad(k, s3 - base_v, base_v);
            wind_vec  = mad(wind_vec - blended_s3, edge_fade, blended_s3);
            edge_fade = saturate(-10.0f * (m - 0.5f));
        }
    }

    if (wind_alph == 0.0f) {
        float3 g_a     = asfloat(raw_load3(sw.rv_A_380, fb + 184u));
        float4 g_b     = asfloat(raw_load4(sw.rv_A_380, fb + 200u));
        float2 g_bgb   = asfloat(raw_load2(sw.rv_A_380, fb + 216u));
        uint   n_wakes = raw_load1(sw.rv_A_380, fb + 284u);

        float2 uv_a  = (sw.world_pre.xy - g_a.xy) * g_a.z;
        float2 uv_b  = (sw.world_pre.xy - g_b.xy) * g_b.z;
        float3 sb    = sw.tex_ground0.SampleLevel(sw.s66, uv_b, 0.0f).xyz;
        float3 w_amp = float3(g_b.w * sb.x, g_bgb.x * sb.y, g_bgb.y * sb.z);

        if (n_wakes != 0u) {
            float  off_scale = asfloat(raw_load1(sw.rv_A_380, fb + 196u));
            float3 sa        = sw.tex_ground1.SampleLevel(sw.s66, uv_a, 0.0f).xyz;
            float2 off_xy    = off_scale * (sa.xy * 2.0f - 1.0f);
            float  len_sq    = dot(sa, sa);
            float3 n_dir     = (len_sq > 0.001000000047f) ? (sa * rsqrt(len_sq)) : float3(0.0f, 0.0f, 0.0f);

            float3 acc_max = float3(0.0f, 0.0f, 0.0f);
            float3 acc_abs = float3(0.0f, 0.0f, 0.0f);
            for (uint i = 0u; i < n_wakes && i < 256u; ++i) {
                uint   wb  = i * 60u;
                float4 w0  = asfloat(raw_load4(fw.rv_wake, wb + 0u));
                float4 w16 = asfloat(raw_load4(fw.rv_wake, wb + 16u));
                float  w32 = asfloat(raw_load1(fw.rv_wake, wb + 32u));
                float3 w36 = asfloat(raw_load3(fw.rv_wake, wb + 36u));
                float2 w52 = asfloat(raw_load2(fw.rv_wake, wb + 52u));

                float3 rel = sw.world_pre - w0.xyz;
                rel.xy += off_xy;

                float2 wcoord = float2(
                    w52.x * (w36.x * rel.x + w36.y * rel.y + w36.z * rel.z),
                    w52.x * (-(w0.w * rel.x + w16.x * rel.y - w16.y * rel.z))
                );
                float3 ws      = sw.tex_ground2.SampleLevel(sw.s66, wcoord, 0.0f).xyz;
                float3 contrib = ws * (w_amp * w52.y) * n_dir;
                acc_max = max(acc_max, contrib);
                if (abs(w16.z) > abs(acc_abs.x)) acc_abs.x = w16.z;
                if (abs(w16.w) > abs(acc_abs.y)) acc_abs.y = w16.w;
                if (abs(w32)   > abs(acc_abs.z)) acc_abs.z = w32;
            }
            wind_vec += (acc_max.x + acc_max.y + acc_max.z) * acc_abs;
        }

        if (edge_fade < 1.0f) {
            uint gw, gh, glevels;
            sw.tex_ground_h.GetDimensions(0u, gw, gh, glevels);
            gw = ((gw - 1u) & 0xFFFFu) + 1u;
            gh = ((gh - 1u) & 0xFFFFu) + 1u;

            float2 g_hh    = asfloat(raw_load2(sw.rv_A_380, fb + 176u));
            float3 g_orig  = asfloat(raw_load3(sw.rv_A_380, fb + 236u));
            float4 g_xf    = asfloat(raw_load4(sw.rv_A_380, fb + 256u));
            float2 g_ns    = asfloat(raw_load2(sw.rv_A_380, fb + 272u));
            uint   n_extra = raw_load1(sw.rv_A_380, fb + 0u);
            float4 g_v4    = asfloat(raw_load4(sw.rv_A_380, fb + 160u));

            float2 g_uv = float2(
                (sw.world_pre.x - g_orig.x) * g_xf.y,
                1.0f - (sw.world_pre.y - g_orig.y) * g_xf.z
            );
            float4 gathered = sw.tex_ground_h.GatherRed(s0, g_uv, int2(0, 0));
            float2 f_uv = frac(g_uv * float2(float(int(gw)), float(int(gh))) - 0.5f);
            if (f_uv.x >= 1.0f) f_uv.x = asfloat(0x3F7FFFFFu);
            if (f_uv.y >= 1.0f) f_uv.y = asfloat(0x3F7FFFFFu);

            float  t_z      = saturate(g_v4.w * sw.world_pre.z);
            float  h_z      = mad(g_hh.y - g_hh.x, t_z, g_hh.x);
            float3 base_vec = g_v4.xyz * h_z;

            float gx = gathered.x;
            float gy = gathered.y;
            float gz = gathered.z;
            float gw_val = gathered.w;

            float d_zy = gy - gz;
            float d_wx = gx - gw_val;
            float d_wz = gz - gw_val;
            float d_xy = gy - gx;

            float h_bot = mad(d_wz, f_uv.x, gw_val);
            float h_top = mad(d_xy, f_uv.x, gx);
            float h_interp = mad(h_top - h_bot, f_uv.y, h_bot);
            float ground_z = mad(g_xf.x, h_interp, g_orig.z);

            float dh_dv = g_ns.y * mad(d_zy - d_wx, f_uv.x, d_wx);
            float dh_du = g_ns.y * mad(d_xy - d_wz, f_uv.y, d_wz);

            float2 g_sc    = float2(g_ns.x * 2.0f, g_xf.w * 2.0f);
            float3 g_n_raw = float3(g_sc.x * dh_du, -(g_sc.y * dh_dv), -(g_sc.x * g_sc.y));
            float3 g_n     = g_n_raw * rsqrt(dot(g_n_raw, g_n_raw));

            float3 extra_acc = float3(0.0f, 0.0f, 0.0f);
            if (n_extra != 0u) {
                for (uint j = 0u; j < n_extra && j < 256u; ++j) {
                    uint   eb      = j * 144u;
                    float3 e_orig  = asfloat(raw_load3(sw.rv_A_a60, eb + 0u));
                    float4 e_scale = asfloat(raw_load4(sw.rv_A_a60, eb + 24u));
                    float3 e_p40   = asfloat(raw_load3(sw.rv_A_a60, eb + 40u));
                    float3 e_p52   = asfloat(raw_load3(sw.rv_A_a60, eb + 52u));
                    float2 e_p64   = asfloat(raw_load2(sw.rv_A_a60, eb + 64u));
                    float4 e_p72   = asfloat(raw_load4(sw.rv_A_a60, eb + 72u));
                    float4 e_p88   = asfloat(raw_load4(sw.rv_A_a60, eb + 88u));
                    float  e_p104  = asfloat(raw_load1(sw.rv_A_a60, eb + 104u));
                    float3 e_p112  = asfloat(raw_load3(sw.rv_A_a60, eb + 112u));
                    float  e_flag  = asfloat(raw_load1(sw.rv_A_a60, eb + 128u));
                    float  e_lod   = asfloat(raw_load1(sw.rv_A_a60, eb + 132u));
                    uint2  e_mt    = raw_load2(sw.rv_A_a60, eb + 136u);

                    float2 e_uv = float2(
                        e_scale.x * (sw.world_pre.x - e_orig.x),
                        1.0f - (sw.world_pre.y - e_orig.y) * e_scale.y
                    );
                    float  e_lod_v = e_lod * (sw.world_pre.z - e_orig.z);
                    float3 es      = heap_tex2d(e_mt.y & 0x07FFFFFFu).SampleLevel(sw.s64, e_uv, e_lod_v).xyz;

                    float3 d_val = float3(
                        saturate((es.x - e_p64.x) * e_p72.z),
                        saturate((es.y - e_p64.y) * e_p72.w),
                        saturate((es.z - e_p72.x) * e_p88.x)
                    );
                    float3 ev = float3(
                        mad(d_val.x, e_p112.x, e_p88.z),
                        mad(d_val.y, e_p112.y, e_p88.w),
                        mad(d_val.z, e_p112.z, e_p104)
                    );
                    if (e_mt.x == 1u) {
                        float l2 = dot(ev.xy, ev.xy);
                        ev.xy = (l2 > 9.999999747e-05f) ? (ev.xy * rsqrt(l2)) : float2(0.0f, 0.0f);
                    } else if (e_mt.x == 2u) {
                        float l3 = dot(ev, ev);
                        ev = (l3 > 9.999999747e-05f) ? (ev * rsqrt(l3)) : float3(0.0f, 0.0f, 0.0f);
                    }

                    float f_dn   = saturate((sw.world_pre.z - ground_z - e_p52.y) * e_p52.z);
                    float f_up   = saturate((ground_z - sw.world_pre.z + e_p40.z) * e_p52.x);
                    float fade_z = 1.0f - max(f_dn, f_up);
                    float amp_e  = e_flag * ((1.0f > f_dn) ? 1.0f : 0.0f);
                    float xy_w   = (f_dn > 0.0f) ? (e_p40.x * f_dn) : (e_scale.w * f_up);
                    extra_acc += float3(xy_w * ev.x, xy_w * ev.y, ev.z * e_p40.y * fade_z) * amp_e;
                }
            }

            float3 v_sum  = base_vec + extra_acc;
            float3 v_tan  = v_sum - g_n * dot(v_sum, g_n);
            float  l2_tan = dot(v_tan, v_tan);
            float3 v_out  = v_sum;
            if (l2_tan > 0.001000000047f) {
                v_out = (v_tan * rsqrt(l2_tan)) * length(v_sum);
            }
            float3 g_blend_p = asfloat(raw_load3(sw.rv_A_380, fb + 224u));
            float  gw_blend  = saturate((ground_z - sw.world_pre.z + g_blend_p.x) * g_blend_p.y) * g_blend_p.z;
            float3 v_ground  = mad(gw_blend, v_out - v_sum, v_sum);
            wind_vec = mad(wind_vec - v_ground, edge_fade, v_ground);
        }
    }

    float  final_scale = asfloat(raw_load1(sw.rv_A_380, fb + 280u));
    float3 w_scaled    = wind_vec * final_scale;
    float  w_len_sq    = dot(w_scaled, w_scaled);
    out_w_len          = sqrt(w_len_sq);
    float3 w_dir       = (w_len_sq > 0.001000000047f) ? (w_scaled * rsqrt(w_len_sq)) : float3(0.0f, 0.0f, 0.0f);

    if (sw.no_flutter) {
        return float4(w_dir, 0.0f);
    }

    float  w_len      = out_w_len;
    float  inv_branch = 1.0f - sw.branch_weight;
    float  time_val   = asfloat(raw_load1(sw.rv_A_6e0, fw.time_off));
    float  time_phase = time_val * INV_2PI;

    float2 rnd_uv, rnd_dir;
    prng_flutter(sw.flutter_seed, rnd_uv, rnd_dir);

    float  s0   = 0.009999999776f * sw.c128.z;
    float  s1   = 0.009999999776f * sw.c128.w;
    float  f0   = mad(sw.c144.z, s0 * inv_branch, s0 * time_phase);
    float  f1   = mad(sw.c144.z, s1 * inv_branch, s1 * time_phase);
    float2 uv0  = mad(f0, rnd_dir, rnd_uv);
    float2 uv1  = mad(f1, rnd_dir, rnd_uv);

    float samp0    = sw.tex_flutter2d_a.SampleLevel(sw.s67, uv0, 0.0f).z;
    float samp1    = sw.tex_flutter2d_a.SampleLevel(sw.s67, uv1, 0.0f).z;
    float f_curve  = sw.tex_flutter1d.SampleLevel(sw.s66, saturate((w_len - sw.c128.x) / (sw.c128.y - sw.c128.x)), 0.0f).x;
    float w_amp_a  = (sw.c144.w + 1.0f) * sw.branch_weight;
    float wave_v   = mad(f_curve, mad(samp1, sw.c144.y, -(sw.c144.x * samp0)), sw.c144.x * samp0);
    float disp_amp = (w_amp_a * wave_v) / (sw.c144.w + sw.branch_weight);

    if (sw.no_micro_flutter) {
        return float4(w_dir, disp_amp);
    }

    float2 m_sc     = sincos_turns(time_phase);
    float2 m_uv     = mad(float2(m_sc.y, m_sc.x), 0.5f, 0.5f);
    float4 a9e0_220 = asfloat(raw_load4(sw.rv_A_9e0, 220u));
    float3 a9e0_236 = asfloat(raw_load3(sw.rv_A_9e0, 236u));
    float3 a380_160 = asfloat(raw_load3(sw.rv_A_380, fb + 160u));
    float2 m_z      = asfloat(raw_load2(sw.rv_A_780, sw.mat_stride_off + 128u));

    float2 uv_micro = mad(a9e0_220.y, sw.base_xy, -(a380_160.xy * (a9e0_220.z * time_phase)));
    float3 samp_m   = sw.tex_flutter2d_b.SampleLevel(sw.s66, uv_micro, 0.0f).xyz;
    float  m_wave   = mad(mad(m_uv.y, samp_m.z - samp_m.y, samp_m.y - samp_m.x), m_uv.x, samp_m.x);

    float  w_thresh  = mad(a9e0_220.x, sw.c128.y - sw.c128.x, sw.c128.x);
    float  t_h       = saturate((sw.pos_z - m_z.x) / (m_z.y - m_z.x));
    float  t_w       = saturate((w_len - w_thresh) / (sw.c128.y - w_thresh));
    float  micro_amp = (m_wave * t_w) * exp(mad(a9e0_236.x, m_wave, 1.0f) * log(t_h));

    disp_amp = mad(a9e0_236.z, mad(-micro_amp, a9e0_220.w, disp_amp), a9e0_220.w * micro_amp);
    w_dir    = normalize(mad(a9e0_236.y, w_dir - a380_160, a380_160));
    return float4(w_dir, disp_amp);
}

struct VertexOut {
    linear          float  clip0 : SV_ClipDistance0;
    noperspective   float4 pos   : SV_Position;
    nointerpolation uint4  tc0   : TEXCOORD0;
    linear          float4 tc1   : TEXCOORD1;
    linear          float4 tc2   : TEXCOORD2;
    linear          float2 tc4   : TEXCOORD4;
    linear          float2 tc5   : TEXCOORD5;
    linear          float3 tc6   : TEXCOORD6;
    linear          float  tc7   : TEXCOORD7;
};

[OutputTopology("triangle")]
[NumThreads(128, 1, 1)]
void main(
    uint tid : SV_GroupThreadID,
    uint gid : SV_GroupID,
    out vertices VertexOut verts[128],
    out indices  uint3     tris[128]
) {
    uint tbl_A      = ud[2].x;
    uint tbl_B      = ud[2].y;
    uint tbl_C      = ud[2].z;
    uint packed_cfg = ud[3].y;
    uint pack_shift = packed_cfg >> 29u;

    RawView rv_B_60 = make_raw(table_entry(tbl_B, 0x60u));
    uint mesh_hdr0  = raw_load1(rv_B_60, 0u);
    uint mesh_hdr1  = raw_load1(rv_B_60, 4u);
    uint meshlet_count = mesh_hdr0 & 0x1FFFFu;

    uint total_limit = 0u;
    if (pack_shift != 0u && (packed_cfg & 0x08000000u) != 0u) {
        RawView rv_A_ac0 = make_raw(table_entry(tbl_A, 0xac0u));
        total_limit = raw_load1(rv_A_ac0, (packed_cfg & 0x07FFFFFFu) << 2u) >> 15u;
    }

    uint numVerts, numPrims;
    uint sub_verts0 = 0u, sub_prims0 = 0u;
    if (pack_shift == 0u) {
        uint  lm0 = gid % meshlet_count;
        uint2 m0  = raw_load2(rv_B_60, 12u + (lm0 << 4u));
        numVerts  = (m0.x & 127u) + 1u;
        numPrims  = ((m0.x >> 7u) & 127u) + 1u;
    } else {
        uint first_hdr = raw_load1(rv_B_60, 12u);
        sub_verts0 = (first_hdr & 127u) + 1u;
        sub_prims0 = ((first_hdr >> 7u) & 127u) + 1u;
        uint  base_meshlet = gid << pack_shift;
        uint  lm0          = base_meshlet % meshlet_count;
        uint2 m0           = raw_load2(rv_B_60, 12u + (lm0 << 4u));
        uint  v0           = (m0.x & 127u) + 1u;
        uint  p0           = ((m0.x >> 7u) & 127u) + 1u;
        uint  batch_size   = 1u << pack_shift;
        uint  actual_meshlets = (base_meshlet < total_limit)
            ? (min(base_meshlet + batch_size, total_limit) - base_meshlet)
            : 0u;
        numVerts = actual_meshlets * v0;
        numPrims = actual_meshlets * p0;
    }

    bool invalid_meshlet = (numVerts == 0u || numPrims == 0u || numVerts > 128u || numPrims > 128u);
    SetMeshOutputCounts(invalid_meshlet ? 0u : numVerts, invalid_meshlet ? 0u : numPrims);
    if (invalid_meshlet) {
        return;
    }

    uint mesh_data_base = ((mesh_hdr0 << 4u) & 0x1FFFF0u) | 12u;

    uint v_sub_idx = 0u, p_sub_idx = 0u;
    uint global_meshlet = gid;
    if (pack_shift != 0u) {
        v_sub_idx = tid / sub_verts0;
        p_sub_idx = tid / sub_prims0;
        global_meshlet = (gid << pack_shift) + v_sub_idx;
    }
    uint  instance_idx  = global_meshlet / meshlet_count;
    uint  local_meshlet = global_meshlet % meshlet_count;
    uint2 m_hdr         = raw_load2(rv_B_60, 12u + (local_meshlet << 4u));

    uint local_vert_tid   = tid;
    uint local_prim_tid   = tid;
    uint prim_vert_base   = 0u;
    if (pack_shift != 0u) {
        uint m_verts = (m_hdr.x & 127u) + 1u;
        uint m_prims = ((m_hdr.x >> 7u) & 127u) + 1u;
        local_vert_tid = tid - m_verts * v_sub_idx;
        local_prim_tid = tid - m_prims * p_sub_idx;
        prim_vert_base = m_verts * p_sub_idx;
    }
    uint prim_data_offset = ((m_hdr.x << 1u) & 0x10000u) | (m_hdr.y >> 16u);
    uint vert_data_offset = ((m_hdr.x << 2u) & 0x10000u) | (m_hdr.y & 0xFFFFu);

    if (tid < numPrims) {
        uint tri_addr = mesh_data_base + ((local_prim_tid + prim_data_offset) << 2u);
        uint tri_word = raw_load1(rv_B_60, tri_addr);
        uint3 idx = uint3(
            (tri_word & 127u) + prim_vert_base,
            ((tri_word >> 7u) & 127u) + prim_vert_base,
            ((tri_word >> 14u) & 127u) + prim_vert_base
        );
        if (any(idx >= numVerts) || any(idx >= 128u)) {
            idx = uint3(0u, 0u, 0u);
        }
        tris[tid] = idx;
    }

    if (tid >= numVerts) {
        return;
    }

    // Hoist group-uniform views.
    RawView rv_B_20  = make_raw(table_entry(tbl_B, 0x20u));
    RawView rv_A_b20 = make_raw(table_entry(tbl_A, 0xb20u));
    RawView rv_A_780 = make_raw(table_entry(tbl_A, 0x780u));
    RawView rv_A_9e0 = make_raw(table_entry(tbl_A, 0x9e0u));
    RawView rv_B_a0  = make_raw(table_entry(tbl_B, 0xa0u));
    RawView rv_A_3a0 = make_raw(table_entry(tbl_A, 0x3a0u));
    RawView rv_B_40  = make_raw(table_entry(tbl_B, 0x40u));
    RawView rv_A_100 = make_raw(table_entry(tbl_A, 0x100u));
    RawView rv_B_c0  = make_raw(table_entry(tbl_B, 0xc0u));
    RawView rv_B_120 = make_raw(table_entry(tbl_B, 0x120u));
    RawView rv_A_380 = make_raw(table_entry(tbl_A, 0x380u));
    RawView rv_C_0   = make_cbv(table_entry(tbl_C, 0x0u));
    RawView rv_B_80  = make_raw(table_entry(tbl_B, 0x80u));
    RawView rv_A_6e0 = make_raw(table_entry(tbl_A, 0x6e0u));
    RawView rv_A_a60 = make_raw(table_entry(tbl_A, 0xa60u));

    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];

    // Vertex index decode.
    uint vidx_byte = mesh_data_base + (mesh_hdr1 << 2u) + (vert_data_offset << 1u) + (local_vert_tid << 1u);
    uint vidx_word = raw_load1(rv_B_60, vidx_byte & 0x7FFFFFFCu);
    uint vidx      = ((vidx_byte >> 1u) & 1u) != 0u ? (vidx_word >> 16u) : (vidx_word & 0xFFFFu);

    // Root3 vertex stream descriptors & position quantization constants.
    uint4  r3_0      = root3.Load4(0u);
    uint   r3_48     = root3.Load(48u);
    float4 pos_bias4 = asfloat(root3.Load4(96u));
    uint   swiz_mode = asuint(pos_bias4.w);
    float4 pos_scal4 = asfloat(root3.Load4(112u));

    // Unpack position.
    uint2  p_raw = root3.Load2(stream_addr(r3_0.x, vidx));
    uint   qx    = p_raw.x >> 8u;
    uint   qy    = (p_raw.x & 0xFFu) | ((p_raw.y & 0xFFFFu) << 8u);
    uint   qz    = p_raw.y >> 16u;
    float  px    = mad(float(qx), pos_scal4.x, pos_bias4.x);
    float  py    = mad(float(qy), pos_scal4.y, pos_bias4.y);
    float  pz    = mad(float(qz), pos_scal4.z, pos_bias4.z);
    float3 pos_local = (swiz_mode == 1u) ? float3(py, pz, px) : float3(px, py, pz);

    // Unpack normal & tangent.
    uint   nt_raw        = root3.Load(stream_addr(r3_0.z, vidx));
    float  bitangent_sgn = ((nt_raw >> 30u) & 1u) != 0u ? -1.0f : 1.0f;
    float3 N_local, T_local;
    if (int(nt_raw) < 0) {
        float2 oct_n = mad(0.001955034211f, float2(float(nt_raw & 1023u), float((nt_raw >> 10u) & 1023u)), -1.0f);
        N_local = unpack_oct_normal(oct_n);
        float  ang  = mad(float((nt_raw >> 20u) & 1023u), 0.006141921505f, -3.141592741f);
        float2 sc   = sincos_turns(ang * INV_2PI);
        float  sgnz = (N_local.z >= 0.0f) ? 1.0f : -1.0f;
        float  inv  = 1.0f / (N_local.z + sgnz);
        float  a    = N_local.y * inv;
        float  b    = N_local.x * inv;
        float  sx   = sgnz * N_local.x;
        float  k1   = a * N_local.y - sgnz;
        float  k2   = a * N_local.x;
        float  k3   = b * sx - 1.0f;
        T_local = float3(
            mad(k3, sc.y, -(k2 * sc.x)),
            mad(sgnz * k2, sc.y, -(k1 * sc.x)),
            mad(sx, sc.y, -(N_local.y * sc.x))
        );
    } else {
        float2 oct_n = mad(0.007843137719f, float2(float(nt_raw & 255u), float((nt_raw >> 8u) & 255u)), -1.0f);
        float2 oct_t = mad(0.01574803144f,  float2(float((nt_raw >> 16u) & 127u), float((nt_raw >> 23u) & 127u)), -1.0f);
        N_local = unpack_oct_normal(oct_n);
        T_local = unpack_oct_normal(oct_t);
    }

    // Unpack vertex color.
    float3 vcol;
    uint   vcol_addr = stream_addr(r3_0.y, vidx);
    if ((r3_0.y & 15u) == 6u) {
        uint c_raw = root3.Load(vcol_addr);
        vcol = float3(float((c_raw >> 8u) & 255u), float((c_raw >> 16u) & 255u), float(c_raw >> 24u)) * 0.003921568859f;
    } else {
        vcol = asfloat(root3.Load3(vcol_addr + 4u));
    }

    // Unpack r3_48 weights.
    uint  u48_raw = root3.Load(stream_addr(r3_48, vidx));
    float u48_lo  = float(u48_raw & 255u) * 0.003921568859f;
    float u48_hi  = float((u48_raw >> 16u) & 255u) * 0.003921568859f;

    // Unpack UV0 (TEXCOORD5).
    float2 tc5_uv;
    uint   uv0_addr = stream_addr(r3_0.w, vidx);
    if ((r3_0.w & 15u) == 2u) {
        tc5_uv = asfloat(root3.Load2(uv0_addr));
    } else {
        uint uv_raw = root3.Load(uv0_addr);
        int  ux     = int(uv_raw << 16u) >> 16;
        int  uy     = int(uv_raw) >> 16;
        tc5_uv = float2(
            max(float(ux) * 3.051850945e-05f, -1.0f),
            max(float(uy) * 3.051850945e-05f, -1.0f)
        ) * pos_scal4.w;
    }

    // Instance / material / bone metadata.
    uint  base_idx       = raw_load1(rv_B_20, 20u) * 48u;
    uint  inst_id        = raw_load1(rv_A_b20, base_idx + 8u)  >> 16u;
    uint  mat_id         = raw_load1(rv_A_b20, base_idx + 24u) >> 16u;
    uint  mat_stride_off = mat_id * 912u;
    uint  inst_off       = inst_id << 6u;

    uint  scale_mode     = raw_load1(rv_A_780, mat_stride_off + 124u);
    int   num_canopy     = asint(raw_load1(rv_A_780, mat_stride_off + 136u));

    float4 a9e0_128      = asfloat(raw_load4(rv_A_9e0, 128u));
    float  a9e0_144      = asfloat(raw_load1(rv_A_9e0, 144u));
    uint   a9e0_0        = raw_load1(rv_A_9e0, 0u);

    uint   b_a0_word     = raw_load1(rv_B_a0, instance_idx * 4u);
    uint   b40_idx       = b_a0_word & 0xFFFFu;
    float  thresh_fade   = float((b_a0_word >> 16u) & 255u) * 0.003921568859f;

    float3 a3a0_0        = asfloat(raw_load3(rv_A_3a0, inst_off + 0u));
    float  a3a0_12       = asfloat(raw_load1(rv_A_3a0, inst_off + 12u));
    float2 a3a0_16       = asfloat(raw_load2(rv_A_3a0, inst_off + 16u));
    float2 a3a0_28       = asfloat(raw_load2(rv_A_3a0, inst_off + 28u));
    float  a3a0_height   = a3a0_28.y - a3a0_28.x;

    uint4  b40           = raw_load4(rv_B_40, b40_idx << 4u);
    uint   bone_idx      = ((b40.w >> 8u) & 255u) % 72u;
    uint   bone_off      = bone_idx * 48u;
    float3 bone_r0       = asfloat(raw_load3(rv_A_100, bone_off + 0u));
    float3 bone_r1       = asfloat(raw_load3(rv_A_100, bone_off + 16u));
    float3 bone_r2       = asfloat(raw_load3(rv_A_100, bone_off + 32u));

    float3 b40_tint      = float3(float(b40.z & 255u), float((b40.z >> 8u) & 255u), float((b40.z >> 16u) & 255u)) * 0.003921568859f;
    float  b40_sz        = mad(0.003921568859f * float(b40.z >> 24u), a3a0_height, a3a0_28.x);
    float  b40_sx        = mad(1.525902189e-05f * float(b40.x & 0xFFFFu), a3a0_12, a3a0_0.x);
    float  b40_sy        = mad(1.525902189e-05f * float(b40.x >> 16u),   a3a0_16.x, a3a0_0.y);
    float  b40_oz        = mad(1.525902189e-05f * float(b40.y & 0xFFFFu), a3a0_16.y, a3a0_0.z);

    float  b40_sc        = max(0.0f, b40_sz);
    float  pos_scale_xy  = (scale_mode == 0u) ? b40_sc : 1.0f;
    float3 local_scaled  = float3(pos_local.x * pos_scale_xy, pos_local.y * pos_scale_xy, pos_local.z * b40_sc);

    // Axis-angle rotation from b40.y high 16 bits, combined with bone matrix.
    float  q_x    = mad(0.007843137719f, float((b40.y >> 16u) & 255u), -1.0f);
    float  q_y    = mad(0.007843137719f, float(b40.y >> 24u), -1.0f);
    float  q_z_sq = 1.0f - q_x * q_x - q_y * q_y;
    float  q_r_sq = q_x * q_x + q_y * q_y;
    float  q_w    = sqrt(max(9.999999747e-05f, q_z_sq));
    float  q_inv  = (q_r_sq > 0.0f) ? rsqrt(q_r_sq) : 0.0f;
    float  q_len  = sqrt(q_r_sq);
    float  ax     = q_x * q_inv;
    float  ay     = -q_y * q_inv;

    float3 m_c0 = bone_r0;
    float3 m_c1 = bone_r1;
    float3 m_c2 = bone_r2;
    if (1.0f > q_w) {
        float omw = 1.0f - q_w;
        float k00 = ay * ay * omw + q_w;
        float k11 = ax * ax * omw + q_w;
        float k01 = ay * omw * ax;
        float k02 = q_len * ax;
        float k12 = q_len * ay;

        m_c0 = float3(
            mad(bone_r0.z,  k02, mad(bone_r0.y, k01, bone_r0.x * k00)),
            mad(bone_r0.z, -k12, mad(bone_r0.y, k11, bone_r0.x * k01)),
            mad(bone_r0.z, min(1.0f, q_w), mad(bone_r0.y, k12, bone_r0.x * (-k02)))
        );
        m_c1 = float3(
            mad(bone_r1.z,  k02, mad(bone_r1.y, k01, bone_r1.x * k00)),
            mad(bone_r1.z, -k12, mad(bone_r1.y, k11, bone_r1.x * k01)),
            mad(bone_r1.z, min(1.0f, q_w), mad(bone_r1.y, k12, bone_r1.x * (-k02)))
        );
        m_c2 = float3(
            mad(bone_r2.z,  k02, mad(bone_r2.y, k01, bone_r2.x * k00)),
            mad(bone_r2.z, -k12, mad(bone_r2.y, k11, bone_r2.x * k01)),
            mad(bone_r2.z, min(1.0f, q_w), mad(bone_r2.y, k12, bone_r2.x * (-k02)))
        );
    }

    float3 xy_contrib = float3(
        mad(local_scaled.y, m_c1.x, local_scaled.x * m_c0.x) + b40_sx,
        mad(local_scaled.y, m_c1.y, local_scaled.x * m_c0.y) + b40_sy,
        mad(local_scaled.y, m_c1.z, local_scaled.x * m_c0.z) + b40_oz
    );
    float3 world_pre = float3(xy_contrib.x, xy_contrib.y, mad(local_scaled.z, m_c2.z, xy_contrib.z));

    float2 fade_uv = (world_pre.xy - a9e0_128.yz) / (a9e0_128.x * 0.5f);
    float2 fade_s  = saturate(1.0f - (abs(fade_uv) + (10.0f / a9e0_128.x - 1.0f)) / (10.0f / a9e0_128.x));
    float  fade_m  = min(fade_s.x, fade_s.y);
    uint   cull_flag = 0u;
    if (fade_m > 0.0f) {
        Texture2D<float4> tex_B_e0 = table_tex2d(table_entry(tbl_B, 0xe0u));
        float2 cuv = mad(float2(0.5f, -0.5f), fade_uv, float2(a9e0_128.w + 0.5f, 0.5f - a9e0_144));
        float4 s   = tex_B_e0.SampleLevel(s66, cuv, 0.0f);
        bool keep  = !((s.w != 0.0f) || (((s.x != 0.0f) || (s.y != 0.0f)) && ((s.x != 1.0f) || (s.y != 1.0f) || (s.z != 1.0f))));
        cull_flag  = keep ? 1u : 0u;
    }

    // Object-to-world 4x3 (first frame, columns stored Z, X, Y at bytes 0, 4, 8).
    float  m_b0  = asfloat(raw_load1(rv_B_c0, 0u));
    float4 m_b4  = asfloat(raw_load4(rv_B_c0, 4u));
    float4 m_b20 = asfloat(raw_load4(rv_B_c0, 20u));
    float4 m_b36 = asfloat(raw_load4(rv_B_c0, 36u));
    float2 m_b52 = asfloat(raw_load2(rv_B_c0, 52u));

    float3 w_c0 = float3(m_b4.x, m_b20.x, m_b36.x);
    float3 w_c1 = float3(m_b4.y, m_b20.y, m_b36.y);
    float3 w_c2 = float3(m_b0,   m_b4.w,  m_b20.w);
    float3 w_t  = float3(m_b52.x, m_b52.y, m_b36.w);

    float3 world_abs = float3(
        mad(world_pre.z, w_c0.z, mad(world_pre.y, w_c0.y, mad(world_pre.x, w_c0.x, w_t.x))),
        mad(world_pre.z, w_c1.z, mad(world_pre.y, w_c1.y, mad(world_pre.x, w_c1.x, w_t.y))),
        mad(world_pre.z, w_c2.z, mad(world_pre.y, w_c2.y, mad(world_pre.x, w_c2.x, w_t.z)))
    );

    float3 cam_r0 = asfloat(raw_load3(rv_B_120, 0u));
    float3 cam_r1 = asfloat(raw_load3(rv_B_120, 16u));
    float3 cam_r2 = asfloat(raw_load3(rv_B_120, 32u));
    float3 cam_r3 = asfloat(raw_load3(rv_B_120, 48u));

    float3 cam_rel = float3(
        mad(cam_r0.x, world_abs.z, mad(cam_r1.x, world_abs.x, mad(cam_r2.x, world_abs.y, cam_r3.x))),
        mad(cam_r0.y, world_abs.z, mad(cam_r1.y, world_abs.x, mad(cam_r2.y, world_abs.y, cam_r3.y))),
        mad(cam_r0.z, world_abs.z, mad(cam_r1.z, world_abs.x, mad(cam_r2.z, world_abs.y, cam_r3.z)))
    );
    float cam_dist = length(cam_rel);

    // Canopy / surface normal blend loop.
    float3 canopy_n = float3(0.0f, 1.0f, 0.0f);
    if (num_canopy >= 1) {
        float3 n0 = float3(0.0f, 0.0f, 1.0f);
        float3 n1 = float3(0.0f, 0.0f, 1.0f);
        bool   found = false;
        uint2  last_tids = uint2(0u, 0u);
        for (int ci = 0; ci < num_canopy && ci < 256; ++ci) {
            uint  cb   = mat_stride_off + uint(ci) * 16u;
            uint2 tids = raw_load2(rv_A_780, cb + 148u);
            if ((tids.x | tids.y) == 0u) {
                continue;
            }
            int2   orig    = asint(raw_load2(rv_A_780, cb + 140u));
            float2 rel_xy  = world_pre.xy - float2(orig) * 512.0f;
            float2 uv_norm = float2(rel_xy.x * 1.953125e-03f, mad(-1.953125e-03f, rel_xy.y, 1.0f));
            float2 uv_tex  = float2(mad(0.001945495605f, rel_xy.x, 0.001953125f), mad(-0.001945495605f, rel_xy.y, 0.998046875f));

            n0 = float3(0.0f, 0.0f, 1.0f);
            if (tids.x != 0u) {
                float2 s = heap_tex2d(tids.x & 0x07FFFFFFu).SampleLevel(s65, uv_tex, 0.0f).xy * 2.0f - 1.0f;
                n0 = float3(s.x, s.y, sqrt(max(9.999999747e-05f, 1.0f - s.x * s.x - s.y * s.y)));
            }
            n1 = float3(0.0f, 0.0f, 1.0f);
            if (tids.y != 0u) {
                float2 s = heap_tex2d(tids.y & 0x07FFFFFFu).SampleLevel(s65, uv_tex, 0.0f).xy * 2.0f - 1.0f;
                n1 = float3(s.x, s.y, sqrt(max(9.999999747e-05f, 1.0f - s.x * s.x - s.y * s.y)));
            }
            if ((saturate(uv_norm.x) == uv_norm.x) && (saturate(uv_norm.y) == uv_norm.y)) {
                found = true;
                last_tids = tids;
                break;
            }
        }
        if (found) {
            if (last_tids.x != 0u && last_tids.y == 0u) {
                canopy_n = float3(n0.x, n0.z, -n0.y);
            } else if (last_tids.x == 0u && last_tids.y != 0u) {
                canopy_n = float3(n1.x, n1.z, n1.y);
            } else {
                float fade_d = asfloat(raw_load1(rv_A_9e0, 168u));
                if (fade_d <= 0.0f) {
                    canopy_n = float3(n0.x, n0.z, -n0.y);
                } else {
                    float fade_s0 = asfloat(raw_load1(rv_A_9e0, 164u));
                    float t       = saturate((cam_dist - fade_s0) / fade_d);
                    canopy_n = float3(
                        mad(t, n1.x - n0.x, n0.x),
                        mad(t, n1.z - n0.z, n0.z),
                        mad(t, n1.y + n0.y, -n0.y)
                    );
                }
            }
        }
    }

    // Pivot / branch bending basis.
    float4 c160          = asfloat(raw_load4(rv_C_0, 160u));
    bool   vcol_override = ((a9e0_0 >> 1u) & 1u) != 0u;
    float  seed_vcol     = vcol_override ? vcol.z : vcol.x;
    float  leaf_weight   = vcol_override ? u48_hi : vcol.y;
    float  branch_weight = 1.0f - leaf_weight;

    float  stem_bend = c160.y * (canopy_n.y - 0.5f);
    float3 bent_up   = float3(
        mad(c160.z, canopy_n.x, m_c2.x),
        mad(c160.z, canopy_n.z, m_c2.y),
        m_c2.z
    );
    float3 b_up   = normalize(bent_up);
    float3 b_side = cross(b_up, m_c0);
    float3 b_fwd  = cross(b_side, b_up);

    uint   c112_w = raw_load1(rv_C_0, 124u);
    float4 c128   = float4(0.0f, 0.0f, 0.0f, 0.0f);
    float4 c144   = float4(0.0f, 0.0f, 0.0f, 0.0f);
    if (c112_w != 0u) {
        c128 = asfloat(raw_load4(rv_C_0, 128u));
        c144 = asfloat(raw_load4(rv_C_0, 144u));
    }

    SharedWindRes sw;
    sw.rv_A_380         = rv_A_380;
    sw.rv_A_9e0         = rv_A_9e0;
    sw.rv_A_780         = rv_A_780;
    sw.rv_A_a60         = rv_A_a60;
    sw.rv_A_6e0         = rv_A_6e0;
    sw.tex_gust_shared  = table_tex3d(table_entry(tbl_A, 0xd80u));
    sw.tex_ground0      = table_tex2d(table_entry(tbl_A, 0x16e0u));
    sw.tex_ground1      = table_tex2d(table_entry(tbl_A, 0x1320u));
    sw.tex_ground2      = table_tex2d(table_entry(tbl_A, 0x16a0u));
    sw.tex_ground_h     = table_tex2d(table_entry(tbl_A, 0x1260u));
    sw.tex_flutter1d    = table_tex1d(table_entry(tbl_B, 0x100u));
    sw.tex_flutter2d_a  = table_tex2d(table_entry(tbl_A, 0xf00u));
    sw.tex_flutter2d_b  = table_tex2d(table_entry(tbl_A, 0xfe0u));
    sw.s64              = s64;
    sw.s66              = s66;
    sw.s67              = s67;
    sw.world_pre        = world_pre;
    sw.base_xy          = float2(b40_sx, b40_sy);
    sw.pos_z            = world_pre.z;
    sw.flutter_seed     = float4(seed_vcol, m_c2.x + b40_sx, m_c2.y + b40_sy, m_c2.z + b40_oz);
    sw.c128             = c128;
    sw.c144             = c144;
    sw.wind_mul_base    = c160.x;
    sw.leaf_weight      = leaf_weight;
    sw.branch_weight    = branch_weight;
    sw.mat_stride_off   = mat_stride_off;
    sw.no_flutter       = (c112_w == 0u);
    sw.no_micro_flutter = (a9e0_0 & 4u) != 0u;

    FrameWindRes fw_curr;
    fw_curr.frame_base = 0u;
    fw_curr.time_off   = 1544u;
    fw_curr.tex_box0   = table_tex3d(table_entry(tbl_A, 0x1700u));
    fw_curr.tex_box1   = table_tex3d(table_entry(tbl_A, 0xf60u));
    fw_curr.tex_box2   = table_tex3d(table_entry(tbl_A, 0x14c0u));
    fw_curr.tex_box3   = table_tex3d(table_entry(tbl_A, 0x1360u));
    fw_curr.rv_wake    = make_raw(table_entry(tbl_A, 0x400u));

    FrameWindRes fw_prev;
    fw_prev.frame_base = 680u;
    fw_prev.time_off   = 1548u;
    fw_prev.tex_box0   = table_tex3d(table_entry(tbl_A, 0xfa0u));
    fw_prev.tex_box1   = table_tex3d(table_entry(tbl_A, 0x10e0u));
    fw_prev.tex_box2   = table_tex3d(table_entry(tbl_A, 0x1600u));
    fw_prev.tex_box3   = table_tex3d(table_entry(tbl_A, 0xc20u));
    fw_prev.rv_wake    = make_raw(table_entry(tbl_A, 0x7c0u));

    float  curr_wind_len = 0.0f;
    float  prev_wind_len = 0.0f;
    float4 disp_curr     = eval_wind_frame(sw, fw_curr, curr_wind_len);
    float4 disp_prev     = eval_wind_frame(sw, fw_prev, prev_wind_len);

    float3 dir_curr = normalize(mad(disp_curr.w, disp_curr.xyz, m_c2));
    float3 dir_prev = normalize(mad(disp_prev.w, disp_prev.xyz, m_c2));

    float3 wpos_curr = mad(local_scaled.z, dir_curr, xy_contrib);
    float3 wpos_prev = mad(local_scaled.z, dir_prev, xy_contrib);

    bool culled = (cull_flag != 0u);
    float3 wpos_curr_clipped = float3(wpos_curr.x, wpos_curr.y, culled ? -5001.0f : wpos_curr.z);
    float3 tc6_out           = float3(wpos_curr.x, wpos_curr.y, culled ? asfloat(0xC59C4800u) : wpos_curr.z);
    float  clip0_out         = culled ? -1.0f : 0.0f;

    // Transform current & previous positions to world and clip space.
    float3 w_curr_abs = float3(
        mad(wpos_curr_clipped.z, w_c0.z, mad(wpos_curr_clipped.y, w_c0.y, mad(wpos_curr_clipped.x, w_c0.x, w_t.x))),
        mad(wpos_curr_clipped.z, w_c1.z, mad(wpos_curr_clipped.y, w_c1.y, mad(wpos_curr_clipped.x, w_c1.x, w_t.y))),
        mad(wpos_curr_clipped.z, w_c2.z, mad(wpos_curr_clipped.y, w_c2.y, mad(wpos_curr_clipped.x, w_c2.x, w_t.z)))
    );

    float3 pm0 = asfloat(raw_load3(rv_B_c0, 64u));
    float3 pm1 = asfloat(raw_load3(rv_B_c0, 80u));
    float3 pm2 = asfloat(raw_load3(rv_B_c0, 96u));
    float3 pm3 = asfloat(raw_load3(rv_B_c0, 112u));
    float3 w_prev_abs = float3(
        mad(wpos_prev.z, pm2.x, mad(wpos_prev.y, pm1.x, mad(wpos_prev.x, pm0.x, pm3.x))),
        mad(wpos_prev.z, pm2.y, mad(wpos_prev.y, pm1.y, mad(wpos_prev.x, pm0.y, pm3.y))),
        mad(wpos_prev.z, pm2.z, mad(wpos_prev.y, pm1.z, mad(wpos_prev.x, pm0.z, pm3.z)))
    );

    float4 vp0 = asfloat(raw_load4(rv_B_120, 352u));
    float4 vp1 = asfloat(raw_load4(rv_B_120, 368u));
    float4 vp2 = asfloat(raw_load4(rv_B_120, 384u));
    float4 vp3 = asfloat(raw_load4(rv_B_120, 400u));
    float4 pos_clip = vp3 + w_curr_abs.z * vp0 + w_curr_abs.x * vp1 + w_curr_abs.y * vp2;

    float4 pvp0 = asfloat(raw_load4(rv_B_120, 416u));
    float4 pvp1 = asfloat(raw_load4(rv_B_120, 432u));
    float4 pvp2 = asfloat(raw_load4(rv_B_120, 448u));
    float4 pvp3 = asfloat(raw_load4(rv_B_120, 464u));
    float2 half_res = asfloat(raw_load2(rv_B_80, 68u));

    float2 prev_xy = pvp3.xy + w_prev_abs.x * pvp0.xy + w_prev_abs.y * pvp1.xy + w_prev_abs.z * pvp2.xy;
    float  prev_w  = pvp3.w  + w_prev_abs.x * pvp0.w  + w_prev_abs.y * pvp1.w  + w_prev_abs.z * pvp2.w;
    float2 tc4_out = float2(0.5f * prev_xy.x * half_res.x, -0.5f * prev_xy.y * half_res.y);

    // Transform N_local and T_local by bent frame [b_fwd, b_side, b_up] -> N_world, T_world.
    float3 N_world = normalize(N_local.x * b_fwd + N_local.y * b_side + N_local.z * b_up);
    float3 T_world = normalize(T_local.x * b_fwd + T_local.y * b_side + T_local.z * b_up);

    // Vertex octahedral normal for tc0.z.
    float3 n_canopy_blend = normalize(float3(
        c160.z * canopy_n.x + q_x,
        c160.z * canopy_n.z + q_y,
        q_w
    ));
    float2 oct_vert = pack_oct_normal(n_canopy_blend);

    // Wind gust intensity for tc1.w.
    float4 a9e0_204   = asfloat(raw_load4(rv_A_9e0, 204u));
    float  gust_t     = saturate((curr_wind_len - a9e0_204.x) / (a9e0_204.y - a9e0_204.x));
    float  tc1_w_val  = ((a9e0_0 >> 3u) & 1u) != 0u ? 0.0f : (c160.w * a9e0_204.w * gust_t);

    // Pack TEXCOORD0.
    float3 tint_lerp = mad(b40_tint * b40_tint - 1.0f, u48_lo, 1.0f);
    uint tc0_x = pack_f16_pair(tint_lerp.x, tint_lerp.y);
    uint tc0_y = pack_f16_pair(tint_lerp.z, thresh_fade);
    uint tc0_z = pack_f16_pair(oct_vert.x, oct_vert.y);
    uint tc0_w = f32tof16(bitangent_sgn) << 16u;

    verts[tid].clip0 = clip0_out;
    verts[tid].pos   = pos_clip;
    verts[tid].tc0   = uint4(tc0_x, tc0_y, tc0_z, tc0_w);
    verts[tid].tc1   = float4(f16tof32(f32tof16(N_world)), f16tof32(f32tof16(tc1_w_val)));
    verts[tid].tc2   = float4(f16tof32(f32tof16(T_world)), f16tof32(f32tof16(stem_bend)));
    verts[tid].tc4   = tc4_out;
    verts[tid].tc5   = tc5_uv;
    verts[tid].tc6   = tc6_out;
    verts[tid].tc7   = prev_w;
}
