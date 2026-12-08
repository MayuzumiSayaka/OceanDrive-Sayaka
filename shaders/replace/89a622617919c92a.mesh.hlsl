// 89a622617919c92a, mesh shader (paired with pixel shader 6539386abadf88c7).
// Exact native SM 6.6 HLSL replacement:
// - Decodes group-uniform meshlet (numVerts, numPrims) first and calls dynamic
//   SetMeshOutputCounts(valid ? numVerts : 0u, valid ? numPrims : 0u) once, returning early if !valid.
// - Hoists all group-uniform RawView/CBV/table_entry lookups and eliminates Wave64->32
//   WaveReadLaneFirst scalarization, legacy_mul/FMax/FMin NaN/zero select bloat, frac<1 guards,
//   and count_iteration counters.
// - Preserves exact 4-bone skinning (cur & prev), wind field, branch bend (full chain on 1A/2A,
//   root-only LOD fallback on 1B/2B), leaf flutter (no micro-flutter), cull bitmask, and OSG1 layout.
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

static const uint CODE_LUT[32] = {
    0x3e633333u, 0x3eaa4a8cu, 0x3ebfc7c5u, 0x3ebac92au, 0x3e99999au, 0x3e6147aeu, 0x3df5c28fu, 0x00000000u,
    0x3f41080bu, 0x3ecc3fc4u, 0x3e0488c6u, 0x3cc955b4u, 0x00000000u, 0xbc23d70au, 0xbca3d70au, 0x00000000u,
    0x3ee33333u, 0x3f2a4a8cu, 0x3f3fc7c5u, 0x3f3ac92au, 0x3f19999au, 0x3ee147aeu, 0x3e75c28fu, 0x00000000u,
    0x4041080bu, 0x3fcc3fc4u, 0x3f0488c6u, 0x3dc955b4u, 0x00000000u, 0xbd23d70au, 0x3da3d70au, 0x00000000u
};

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
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

RawView make_raw(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : view_shifts.Load(min(word, SHIFT_MASK) << 2u);
    return v;
}

uint  cbv_load1(RawView v, uint off) { return v.buf.Load(min(v.base + off, MAX_BYTE)); }
uint2 cbv_load2(RawView v, uint off) { return v.buf.Load2(min(v.base + off, MAX_BYTE)); }
uint3 cbv_load3(RawView v, uint off) { return v.buf.Load3(min(v.base + off, MAX_BYTE)); }
uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

uint raw_addr(uint base, uint off) {
    uint at = base + off;
    return min((at < base) ? off : at, MAX_BYTE);
}

uint  raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }
uint2 raw_load2(RawView v, uint off) { return v.buf.Load2(raw_addr(v.base, off)); }
uint3 raw_load3(RawView v, uint off) { return v.buf.Load3(raw_addr(v.base, off)); }
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

Texture1D<float4> heap_tex1d(uint word) {
    Texture1D<float4> r = ResourceDescriptorHeap[min(word, VIEW_TITLE_LIMIT)];
    return r;
}

Texture2D<float4> heap_tex2d(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(word, VIEW_TITLE_LIMIT)];
    return r;
}

Texture2D<float4> heap_tex2d_nu(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[NonUniformResourceIndex(min(word, VIEW_TITLE_LIMIT))];
    return r;
}

Texture3D<float4> heap_tex3d(uint word) {
    Texture3D<float4> r = ResourceDescriptorHeap[min(word, VIEW_TITLE_LIMIT)];
    return r;
}

uint lcg_step(uint s) {
    return (s & 0xffffffu) * 12616645u + 1013904223u;
}

float box_edge_falloff(float3 uvw) {
    float3 d = abs(uvw - 0.5f);
    return saturate((max(max(d.x, d.y), d.z) - 0.5f) * -5.0f);
}

uint attr_addr(uint desc, uint v_idx) {
    return ((desc >> 3u) & 60u) * v_idx + ((desc >> 7u) & 33554428u);
}

float3x4 load_bone_matrix(RawView rv_A_a0, uint bone_base, uint4 bi, float4 bw) {
    uint off0 = (bone_base + bi.x) * 48u;
    float4 r0 = asfloat(raw_load4(rv_A_a0, off0 + 0u))  * bw.x;
    float4 r1 = asfloat(raw_load4(rv_A_a0, off0 + 16u)) * bw.x;
    float4 r2 = asfloat(raw_load4(rv_A_a0, off0 + 32u)) * bw.x;
    if (bw.y != 0.0f) {
        uint off1 = (bone_base + bi.y) * 48u;
        r0 += asfloat(raw_load4(rv_A_a0, off1 + 0u))  * bw.y;
        r1 += asfloat(raw_load4(rv_A_a0, off1 + 16u)) * bw.y;
        r2 += asfloat(raw_load4(rv_A_a0, off1 + 32u)) * bw.y;

        uint off2 = (bone_base + bi.z) * 48u;
        r0 += asfloat(raw_load4(rv_A_a0, off2 + 0u))  * bw.z;
        r1 += asfloat(raw_load4(rv_A_a0, off2 + 16u)) * bw.z;
        r2 += asfloat(raw_load4(rv_A_a0, off2 + 32u)) * bw.z;

        uint off3 = (bone_base + bi.w) * 48u;
        r0 += asfloat(raw_load4(rv_A_a0, off3 + 0u))  * bw.w;
        r1 += asfloat(raw_load4(rv_A_a0, off3 + 16u)) * bw.w;
        r2 += asfloat(raw_load4(rv_A_a0, off3 + 32u)) * bw.w;
    }
    return float3x4(r0, r1, r2);
}

float3 sample_wind_field(
    RawView rv_A_380,
    uint wind_off,
    RawView rv_emit,
    RawView rv_A_a60,
    Texture3D<float4> tex_b1,
    Texture3D<float4> tex_b1_dens,
    Texture3D<float4> tex_b2,
    Texture3D<float4> tex_b3,
    Texture3D<float4> tex_b4,
    Texture2D<float4> tex_2da,
    Texture2D<float4> tex_2db,
    Texture2D<float4> tex_emit,
    Texture2D<float4> tex_terrain,
    float3 sample_rel,
    float gust_strength,
    bool skip_box1,
    bool skip_gust_dens,
    float lod_blend
) {
    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s66 = SamplerDescriptorHeap[66];

    float3 w_box = 0.0f;
    float box_dens = 0.0f;
    float box_fade = 0.0f;

    if (!skip_box1) {
        float3 c = asfloat(raw_load3(rv_A_380, wind_off + 296u));
        float3 s = asfloat(raw_load3(rv_A_380, wind_off + 332u));
        float inv = asfloat(raw_load1(rv_A_380, wind_off + 348u));
        float3 q = (sample_rel - c) * s;
        float3 uvw = q * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            box_fade = box_edge_falloff(uvw);
            w_box = tex_b1.SampleLevel(s64, uvw, 0.0f).xyz;
            if (!skip_gust_dens && (gust_strength > 0.0f)) {
                float dens_raw = tex_b1_dens.SampleLevel(s64, uvw, 0.0f).x;
                float p_096 = asfloat(raw_load1(rv_A_380, wind_off + 96u));
                float p_372 = asfloat(raw_load1(rv_A_380, wind_off + 372u));
                float thresh = clamp((2.0f - p_096) - length(w_box) / p_372, 0.0010000000474974513f, 1.0f);
                box_dens = saturate((1.0f - exp(log(1.0f - dens_raw) / thresh)) * gust_strength);
            }
        }
    } else {
        float3 c = asfloat(raw_load3(rv_A_380, wind_off + 488u));
        float3 s = asfloat(raw_load3(rv_A_380, wind_off + 524u));
        float inv = asfloat(raw_load1(rv_A_380, wind_off + 540u));
        float3 q = (sample_rel - c) * s;
        float3 uvw = q * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            box_fade = box_edge_falloff(uvw);
            float4 smp = tex_b2.SampleLevel(s64, uvw, 0.0f);
            w_box = smp.xyz;
            box_dens = saturate(smp.w * gust_strength);
        }
    }

    float3 w_vec = w_box;
    float edge_fade = box_fade;
    if (box_dens > 0.0f) {
        float g_scale = asfloat(raw_load1(rv_A_380, wind_off + 292u));
        float3 c = asfloat(raw_load3(rv_A_380, wind_off + 584u));
        float3 s = asfloat(raw_load3(rv_A_380, wind_off + 620u));
        float inv = asfloat(raw_load1(rv_A_380, wind_off + 636u));
        float3 uvw = (sample_rel - c) * s * inv;
        float3 s_b3 = tex_b3.SampleLevel(s64, uvw, 0.0f).xyz * g_scale;
        w_vec = lerp(w_box, s_b3, box_dens);
        edge_fade = 1.0f;
    }

    if (edge_fade < 1.0f) {
        float3 c = asfloat(raw_load3(rv_A_380, wind_off + 392u));
        float3 s = asfloat(raw_load3(rv_A_380, wind_off + 428u));
        float inv = asfloat(raw_load1(rv_A_380, wind_off + 444u));
        float3 q = (sample_rel - c) * s;
        float3 uvw = q * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            float3 ap = abs(p_m);
            float b4_m = max(max(ap.x, ap.y), ap.z) - 0.5f;
            float3 s_b4 = tex_b4.SampleLevel(s64, uvw, 0.0f).xyz;
            float4 r160 = asfloat(raw_load4(rv_A_380, wind_off + 160u));
            float2 r176 = asfloat(raw_load2(rv_A_380, wind_off + 176u));
            float b4_scale = asfloat(raw_load1(rv_A_380, wind_off + 288u));

            float h_t = saturate(sample_rel.z * r160.w);
            float h_g = lerp(r176.x, r176.y, h_t);
            float3 hg_s = h_g * r160.xyz;
            float3 base_m = w_vec - hg_s;
            float3 box4_m = s_b4 - hg_s;
            float3 alt_w = hg_s + b4_scale * box4_m;
            float3 delta_w = base_m - b4_scale * box4_m;
            w_vec = delta_w * edge_fade + alt_w;
            edge_fade = saturate(b4_m * -10.0f);
        }
    }

    if (box_dens == 0.0f) {
        if ((edge_fade < 1.0f) || !skip_box1) {
            float3 r184 = asfloat(raw_load3(rv_A_380, wind_off + 184u));
            float4 r200 = asfloat(raw_load4(rv_A_380, wind_off + 200u));
            float2 r216 = asfloat(raw_load2(rv_A_380, wind_off + 216u));
            uint num_emit = raw_load1(rv_A_380, wind_off + 284u);
            float2 uv_a = float2((sample_rel.x - r200.x) * r200.z, (sample_rel.y - r184.y) * r184.z);
            float3 s_2da = tex_2da.SampleLevel(s66, uv_a, 0.0f).xyz;
            if (num_emit != 0u) {
                float2 uv_b = float2((sample_rel.x - r184.x) * r184.z, (sample_rel.y - r200.y) * r200.z);
                float3 s_2db = tex_2db.SampleLevel(s66, uv_b, 0.0f).xyz;
                float r196 = asfloat(raw_load1(rv_A_380, wind_off + 196u));
                float2 adv = (s_2db.yx * 2.0f - 1.0f) * r196;
                float d2b = dot(s_2db, s_2db);
                float3 n_dir = (d2b > 0.0010000000474974513f) ? (s_2db * rsqrt(d2b)) : float3(0.0f, 0.0f, 0.0f);
                float3 emit_scale = float3(r200.w, r216.x, r216.y) * s_2da;

                float3 prev_max = 0.0f;
                float3 prev_abs_val = 0.0f;
                uint n_it = min(num_emit, 256u);
                for (uint i = 0u; i < n_it; ++i) {
                    uint eb = i * 60u;
                    float4 e0 = asfloat(raw_load4(rv_emit, eb + 0u));
                    float4 e16 = asfloat(raw_load4(rv_emit, eb + 16u));
                    float e32 = asfloat(raw_load1(rv_emit, eb + 32u));
                    float e36 = asfloat(raw_load1(rv_emit, eb + 36u));
                    float e40 = asfloat(raw_load1(rv_emit, eb + 40u));
                    float e44 = asfloat(raw_load1(rv_emit, eb + 44u));
                    float2 e52 = asfloat(raw_load2(rv_emit, eb + 52u));

                    float2 dp_xy = float2(sample_rel.y - e0.y, sample_rel.x - e0.x) + adv;
                    float dp_z = sample_rel.z - e0.z;
                    float u_e = ((e40 * dp_xy.x + e36 * dp_xy.y) + e44 * dp_z) * e52.x;
                    float v_e = -((e16.x * dp_xy.x + e0.w * dp_xy.y) + e16.y * dp_z) * e52.x;
                    float3 s_em = tex_emit.SampleLevel(s66, float2(u_e, v_e), 0.0f).xyz;
                    float3 contrib = (emit_scale * e52.y) * s_em * n_dir;
                    prev_max = max(prev_max, contrib);
                    if (abs(e16.z) > abs(prev_abs_val.x)) prev_abs_val.x = e16.z;
                    if (abs(e16.w) > abs(prev_abs_val.y)) prev_abs_val.y = e16.w;
                    if (abs(e32)   > abs(prev_abs_val.z)) prev_abs_val.z = e32;
                }
                float w_sum = prev_max.x + prev_max.y + prev_max.z;
                w_vec += prev_abs_val * w_sum;
            }
        }

        if (edge_fade < 1.0f) {
            uint2 tdim;
            uint tlevels;
            tex_terrain.GetDimensions(0, tdim.x, tdim.y, tlevels);
            uint t_packed_lo = ((tdim.x - 1u) << 30u);
            uint t_packed_hi = (((tdim.x - 1u) >> 2u) & 16383u) | ((tdim.y - 1u) << 14u);
            uint t_mip = (((tlevels - 1u) << 16u) | 0x9000106cu) >> 12u & 15u;
            float tw = float(int(((t_packed_hi >> 14u) & 65535u) + 1u) >> t_mip);
            float th = float(int((((t_packed_lo >> 30u) | (t_packed_hi << 2u)) & 65535u) + 1u) >> t_mip);

            uint num_col = raw_load1(rv_A_380, wind_off + 0u);
            float4 r160 = asfloat(raw_load4(rv_A_380, wind_off + 160u));
            float2 r176 = asfloat(raw_load2(rv_A_380, wind_off + 176u));
            float3 r236 = asfloat(raw_load3(rv_A_380, wind_off + 236u));
            float4 r256 = asfloat(raw_load4(rv_A_380, wind_off + 256u));
            float2 r272 = asfloat(raw_load2(rv_A_380, wind_off + 272u));

            float2 t_uv = float2(
                (sample_rel.x - r236.x) * r256.y,
                1.0f - (sample_rel.y - r236.y) * r256.z
            );
            float4 g4 = tex_terrain.Gather(s0, t_uv);
            float fx = frac(t_uv.x * th - 0.5f);
            float fy = frac(t_uv.y * tw - 0.5f);

            float h_t = saturate(sample_rel.z * r160.w);
            float h_g = lerp(r176.x, r176.y, h_t);
            float3 scaled_w = r160.xyz * h_g;

            float d23 = g4.z - g4.w;
            float d10 = g4.y - g4.x;
            float g_slope_u = lerp(d23, d10, fy) * r272.y;
            float g_slope_v = lerp(g4.x - g4.w, g4.y - g4.z, fx) * r272.y;
            float g_height_base = lerp(d23 * fx + g4.w, d10 * fx + g4.x, fy);
            float g_world_z = g_height_base * r256.x + r236.z;

            float n_x = (r256.w * -2.0f) * g_slope_u;
            float n_y = (r272.x * 2.0f) * g_slope_v;
            float n_z = -(r272.x * 2.0f) * (r256.w * 2.0f);
            float inv_nl = rsqrt(n_x * n_x + n_y * n_y + n_z * n_z);
            float3 surf_n = float3(n_y, n_x, n_z) * inv_nl;

            float3 col_acc = 0.0f;
            if (num_col != 0u) {
                float dz_c = sample_rel.z - g_world_z;
                float dz_neg = g_world_z - sample_rel.z;
                uint n_col = min(num_col, 256u);
                for (uint ci = 0u; ci < n_col; ++ci) {
                    uint cb = ci * 144u;
                    float4 c0 = asfloat(raw_load4(rv_A_a60, cb + 0u));
                    float4 c24 = asfloat(raw_load4(rv_A_a60, cb + 24u));
                    float c128 = asfloat(raw_load1(rv_A_a60, cb + 128u));
                    float c132 = asfloat(raw_load1(rv_A_a60, cb + 132u));
                    uint2 c136 = raw_load2(rv_A_a60, cb + 136u);

                    float2 uv_c = float2((sample_rel.x - c0.x) * c24.x, 1.0f - (sample_rel.y - c0.y) * c24.y);
                    float3 c_smp = heap_tex2d(c136.y).SampleLevel(s64, uv_c, c132 * (sample_rel.z - c0.z)).xyz;

                    float c40 = asfloat(raw_load1(rv_A_a60, cb + 40u));
                    float c44 = asfloat(raw_load1(rv_A_a60, cb + 44u));
                    float c48 = asfloat(raw_load1(rv_A_a60, cb + 48u));
                    float c52 = asfloat(raw_load1(rv_A_a60, cb + 52u));
                    float c56 = asfloat(raw_load1(rv_A_a60, cb + 56u));
                    float c60 = asfloat(raw_load1(rv_A_a60, cb + 60u));
                    float c64 = asfloat(raw_load1(rv_A_a60, cb + 64u));
                    float c68 = asfloat(raw_load1(rv_A_a60, cb + 68u));
                    float4 c72 = asfloat(raw_load4(rv_A_a60, cb + 72u));
                    float4 c88 = asfloat(raw_load4(rv_A_a60, cb + 88u));
                    float c104 = asfloat(raw_load1(rv_A_a60, cb + 104u));
                    float c112 = asfloat(raw_load1(rv_A_a60, cb + 112u));
                    float c116 = asfloat(raw_load1(rv_A_a60, cb + 116u));
                    float c120 = asfloat(raw_load1(rv_A_a60, cb + 120u));

                    float3 b_f = saturate(float3(c_smp.x - c64, c_smp.y - c68, c_smp.z - c72.x) * float3(c72.z, c72.w, c88.x));
                    float3 v_dir = float3(
                        b_f.x * c112 + c88.z,
                        b_f.y * c116 + c88.w,
                        b_f.z * c120 + c104
                    );
                    if (c136.x == 1u) {
                        float l2 = v_dir.x * v_dir.x + v_dir.y * v_dir.y;
                        if (l2 > 0.0001f) v_dir.xy *= rsqrt(l2);
                        else v_dir.xy = 0.0f;
                    } else if (c136.x == 2u) {
                        float l2 = dot(v_dir, v_dir);
                        if (l2 > 0.0001f) v_dir *= rsqrt(l2);
                        else v_dir = 0.0f;
                    }

                    float k0 = saturate((dz_c - c56) * c60);
                    float k1 = saturate((dz_neg + c52) * c48);
                    float km = max(k0, k1);
                    float c_fade = (k0 < 1.0f) ? c128 : 0.0f;
                    float w_z = v_dir.z * (c44 * (1.0f - km));
                    float xy_s = (k0 > 0.0f) ? (c40 * k0) : (c24.w * k1);
                    col_acc += float3(v_dir.x * xy_s, v_dir.y * xy_s, w_z) * c_fade;
                }
            }

            float3 cw = col_acc + scaled_w;
            float d_n = dot(surf_n, cw);
            float3 cw_proj = cw - surf_n * d_n;
            float cp_len2 = dot(cw_proj, cw_proj);
            float3 cw_final = (cp_len2 > 0.0010000000474974513f) ? ((cw_proj * rsqrt(cp_len2)) * sqrt(dot(cw, cw))) : float3(0.0f, 0.0f, 0.0f);

            float3 r224 = asfloat(raw_load3(rv_A_380, wind_off + 224u));
            float hm = saturate(((sample_rel.z - g_world_z) + r224.x) * r224.y) * r224.z;
            float3 blended_w = cw + (cw_final - cw) * hm;
            w_vec = lerp(blended_w, w_vec, edge_fade);
        }
    }

    return w_vec;
}

struct BranchOut {
    float3 disp;        // (d_x, d_y, d_z) -> added along local (X, Y, Z)
    float3 w_loc_raw;
    float  f_u0;
    float  f_u1;
    float  time_cyc;
};

float3 eval_branch_root(
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint r_w0,
    uint4 r_w12,
    uint4 r_w28,
    float r_40,
    float3 r_44,
    float root_h,
    float time_cyc,
    float3 w_n,
    float w_len,
    uint p_acc,
    uint root_node_idx,
    float u0_f,
    float u1_f,
    float r_amp_mul,
    float rw,
    float m00, float m01, float m02,
    float m10, float m11, float m12,
    float m20, float m21, float m22,
    float3 d_acc
) {
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s67 = SamplerDescriptorHeap[67];

    uint t_s0 = lcg_step(p_acc + root_node_idx);
    uint t_s1 = lcg_step(t_s0);
    uint tb0 = ((t_s1 & 0xffffffu) * (t_s0 & 0xffffffu)) + t_s0;
    uint tb1 = ((tb0 & 0xffffffu) * (t_s1 & 0xffffffu)) + t_s1;
    uint txb0 = tb0 ^ (tb0 >> 12u);
    uint txb1 = tb1 ^ (tb1 >> 12u);
    uint tr0 = ((txb1 & 0xffffffu) * (txb0 & 0xffffffu)) + txb0;
    uint tr1 = ((tr0 & 0xffffffu) * (txb1 & 0xffffffu)) + txb1;
    uint tr2 = ((tr0 & 0xffffffu) * (tr1 & 0xffffffu)) + tr1;
    uint x_tr2 = tr2 ^ (tr2 >> 12u);

    uint ca0 = lcg_step(x_tr2);
    uint ca1 = lcg_step(ca0);
    uint cb0 = ((ca1 & 0xffffffu) * (ca0 & 0xffffffu)) + ca0;
    uint cb1 = ((cb0 & 0xffffffu) * (ca1 & 0xffffffu)) + ca1;
    uint cxb0 = cb0 ^ (cb0 >> 12u);
    uint cxb1 = cb1 ^ (cb1 >> 12u);
    uint cr0 = ((cxb0 & 0xffffffu) * (cxb1 & 0xffffffu)) + cxb0;
    uint cr1 = ((cr0 & 0xffffffu) * (cxb1 & 0xffffffu)) + cxb1;
    uint cr0_x = (cr0 & 0xffffffu) ^ (cr0 >> 12u);
    uint cr1_x = (cr1 & 0xffffffu) ^ (cr1 >> 12u);
    float2 r_dir = float2(
        float(cr0_x) * 1.1920928955078125e-07f - 1.0f,
        float(cr1_x) * 1.1920928955078125e-07f - 1.0f
    );
    r_dir *= rsqrt(dot(r_dir, r_dir));

    float2 r_uv_base = float2(
        (float(x_tr2 & 0xffffffu) + u0_f) * 5.960464477539063e-08f,
        (float(((tr1 & 0xffffffu) ^ (tr1 >> 12u))) + u1_f) * 5.960464477539063e-08f
    );
    float tf0 = f16tof32(r_w12.z & 0xffffu) * 0.009999999776482582f * time_cyc;
    float tf1 = f16tof32(r_w12.z >> 16u) * 0.009999999776482582f * time_cyc;
    float2 rn0 = tex_f00.SampleLevel(s67, r_uv_base + tf0 * r_dir, 0.0f).xy * 2.0f - 1.0f;
    float2 rn1 = tex_f00.SampleLevel(s67, r_uv_base + tf1 * r_dir, 0.0f).xy * 2.0f - 1.0f;

    float t_min_r = f16tof32(r_w12.y & 0xffffu);
    float t_max_r = f16tof32(r_w12.y >> 16u);
    float rc_x = saturate((w_len - t_min_r) / (t_max_r - t_min_r));
    float rc_v = tex_b120.SampleLevel(s65, rc_x, 0.0f).x;
    float r_amp_base = f16tof32(r_w12.x >> 16u) * r_amp_mul * rc_v;
    float r_amp_sec = lerp(f16tof32(r_w12.w & 0xffffu), f16tof32(r_w12.w >> 16u), rc_v) * r_amp_base;

    float3 m28 = float3(asfloat(r_w28.z), asfloat(r_w28.w), r_40);
    float bz = m28.z * m00 + m28.y * m01 + m28.x * m02;
    float bx = m28.z * m11 + m28.y * m12 + m28.x * m10;
    float by = m28.z * m20 + m28.y * m21 + m28.x * m22;

    float ax = r_44.z * m00 + r_44.y * m01 + r_44.x * m02;
    float ay = r_44.z * m11 + r_44.y * m12 + r_44.x * m10;
    float az = r_44.z * m20 + r_44.y * m21 + r_44.x * m22;

    float cx = ax * by - az * bz;
    float cy = ay * bz - ax * bx;
    float cz = az * bx - ay * by;

    float f_0 = (bx * w_n.x + bz * w_n.y + by * w_n.z) * (r_amp_base * asfloat(r_w28.y))
              + lerp(rn0.x, rn1.x, r_amp_base) * r_amp_sec;
    float f_1 = (ay * w_n.x + ax * w_n.y + az * w_n.z) * (r_amp_base * asfloat(r_w28.y))
              + lerp(rn0.y, rn1.y, r_amp_base) * r_amp_sec;

    uint r_lut_i = ((r_w0 >> 6u) & 28u) >> 2u;
    float rk0 = asfloat(CODE_LUT[r_lut_i]);
    float rk1 = asfloat(CODE_LUT[r_lut_i + 8u]);
    float rk2 = asfloat(CODE_LUT[r_lut_i + 16u]);
    float rk3 = asfloat(CODE_LUT[r_lut_i + 24u]);
    float rh2 = root_h * root_h;
    float r_b_len = rk1 * (rh2 * rh2) + rk0 * rh2;
    float r_scale = max(f16tof32(r_w0 >> 16u), 9.999999747378752e-05f);
    float r_a_len = (rh2 * rk3 + rk2) * root_h / r_scale;

    float ra0 = r_a_len * f_0;
    float ra1 = r_a_len * f_1;
    float rb0 = r_b_len * f_0;
    float rb1 = r_b_len * f_1;

    float rs0 = ra0 * ra0 + 1.0f;
    float rrs0 = rsqrt(rs0);
    float rd0 = (abs(ra0) > 0.0010000000474974513f) ? ((rb0 / ra0) * (sqrt(rs0) - 1.0f)) : 0.0f;
    float rp_x = (rd0 * cx - rb0 * bx) * rrs0;
    float rp_y = (rd0 * cy - rb0 * by) * rrs0;
    float rp_z = (rd0 * cz - rb0 * bz) * rrs0;

    float rs1 = ra1 * ra1 + 1.0f;
    float rrs1 = rsqrt(rs1);
    float rd1 = (abs(ra1) > 0.0010000000474974513f) ? ((rb1 / ra1) * (sqrt(rs1) - 1.0f)) : 0.0f;
    float rt_x = rd1 * cx - rb1 * ay;
    float rt_y = rd1 * cy - rb1 * az;
    float rt_z = rd1 * cz - rb1 * ax;

    return float3(
        (-rt_x * rrs1 - rp_x) * rw + d_acc.y,
        (-rt_y * rrs1 - rp_y) * rw + d_acc.x,
        (-rt_z * rrs1 - rp_z) * rw + d_acc.z
    );
}

BranchOut eval_branch_bend(
    float3 w_world,
    RawView rv_B_0,
    RawView rv_A_380,
    uint wind_off,
    RawView rv_A_6e0,
    uint time_off,
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint root_node_idx,
    uint inst_seed,
    float3 local_pos,
    float3 inst_r0,
    float3 inst_r1,
    float3 inst_r2,
    float lod_blend,
    float dens_fallback
) {
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s67 = SamplerDescriptorHeap[67];

    float3 w_loc_raw = float3(
        dot(w_world, inst_r0),
        dot(w_world, inst_r1),
        dot(w_world, inst_r2)
    );

    uint ps0 = lcg_step(inst_seed + asuint(local_pos.x));
    uint ps1 = lcg_step(ps0);
    uint ps2 = ((ps1 & 0xffffffu) * (ps0 & 0xffffffu)) + ps0;
    uint ps3 = ((ps2 & 0xffffffu) * (ps1 & 0xffffffu)) + ps1;
    uint px2 = ps2 ^ (ps2 >> 12u);
    uint px3 = ps3 ^ (ps3 >> 12u);
    uint pa0 = ((px2 & 0xffffffu) * (px3 & 0xffffffu)) + px2;
    uint pa1 = ((pa0 & 0xffffffu) * (px3 & 0xffffffu)) + px3;
    float f_u0 = asfloat(pa1 ^ (pa1 >> 12u));
    float f_u1 = asfloat((pa0 & 0xffffffu) ^ (pa0 >> 12u));
    uint pb0 = lcg_step(pa1 ^ (pa1 >> 12u));
    uint pb1 = lcg_step(pb0);
    uint pc0 = ((pb1 & 0xffffffu) * (pb0 & 0xffffffu)) + pb0;
    uint pc1 = ((pc0 & 0xffffffu) * (pb1 & 0xffffffu)) + pb1;
    float f_u2 = asfloat((pc0 ^ (pc0 >> 12u)) & 0xffffffu);
    float u0_f = float(asuint(f_u2)) + asfloat(asuint(float((pc1 ^ (pc1 >> 12u)) & 0xffffffu)) * 5.960464477539063e-08f);
    uint pd0 = lcg_step(asuint(f_u0) + asuint(f_u1));
    uint pd1 = lcg_step(pd0);
    uint pe0 = ((pd1 & 0xffffffu) * (pd0 & 0xffffffu)) + pd0;
    uint pe1 = ((pe0 & 0xffffffu) * (pd1 & 0xffffffu)) + pd1;
    float u1_f = float(((pe0 ^ (pe0 >> 12u)) & 0xffffffu)) + float((pe1 ^ (pe1 >> 12u)) & 0xffffffu) * 5.960464477539063e-08f;

    uint r_off = root_node_idx * 80u;
    uint r_w0 = raw_load1(rv_B_0, r_off + 0u);
    uint4 r_w12 = raw_load4(rv_B_0, r_off + 12u);
    uint4 r_w28 = raw_load4(rv_B_0, r_off + 24u);
    float r_40 = asfloat(raw_load1(rv_B_0, r_off + 40u));
    float3 r_44 = asfloat(raw_load3(rv_B_0, r_off + 44u));
    float3 r_56 = asfloat(raw_load3(rv_B_0, r_off + 56u));
    float3 r_68 = asfloat(raw_load3(rv_B_0, r_off + 68u));

    float root_h = saturate(dot(local_pos - r_56, r_68));
    uint depth = r_w0 & 0xffu;

    float time_val = asfloat(raw_load1(rv_A_6e0, time_off));
    float time_cyc = time_val * 0.15915493667125702f;

    float wlen2 = dot(w_loc_raw, w_loc_raw);
    float w_len = sqrt(wlen2);
    float w_rlen = rsqrt(wlen2);
    float3 w_n = (w_len > 9.999999747378752e-05f) ? (w_loc_raw * w_rlen) : float3(0.0f, 0.0f, 0.0f);

    float3 d_acc = 0.0f;
    float m00 = 1.0f, m01 = 0.0f, m02 = 0.0f;
    float m10 = 0.0f, m11 = 1.0f, m12 = 0.0f;
    float m20 = 0.0f, m21 = 0.0f, m22 = 1.0f;
    uint p_acc = asuint(f_u2);

    if (depth > 0u) {
        uint2 chains = raw_load2(rv_B_0, r_off + 4u);
        uint chain = chains.x;
        float seg_s = f16tof32(r_w12.x & 0xffffu);

        for (uint step = 0u; step < depth; ++step) {
            uint n_idx = chain & 0xffu;
            uint n_off = n_idx * 80u;
            uint n_w0 = raw_load1(rv_B_0, n_off + 0u);
            uint4 n_w12 = raw_load4(rv_B_0, n_off + 12u);
            uint4 n_w28 = raw_load4(rv_B_0, n_off + 24u);
            float n_40 = asfloat(raw_load1(rv_B_0, n_off + 40u));
            float3 n_44 = asfloat(raw_load3(rv_B_0, n_off + 44u));

            uint next_chain = ((step + 1u) == 4u) ? chains.y : (chain >> 8u);
            float next_seg_s = seg_s;
            if (step + 1u < depth) {
                uint nxt_w12 = raw_load1(rv_B_0, (next_chain & 0xffu) * 80u + 12u);
                next_seg_s = f16tof32(nxt_w12 & 0xffffu);
            }

            float n_scale = max(f16tof32(n_w0 >> 16u), 9.999999747378752e-05f);
            float n_gain = f16tof32(n_w12.x >> 16u) * lod_blend;
            uint lut_i = ((n_w0 >> 6u) & 28u) >> 2u;
            float k0 = asfloat(CODE_LUT[lut_i]);
            float k1 = asfloat(CODE_LUT[lut_i + 8u]);
            float k2 = asfloat(CODE_LUT[lut_i + 16u]);
            float k3 = asfloat(CODE_LUT[lut_i + 24u]);

            float seg_len_f = ((seg_s * seg_s) * k3 + k2) * seg_s / n_scale;
            float t_min = f16tof32(n_w12.y & 0xffffu);
            float t_max = f16tof32(n_w12.y >> 16u);
            float curve_x = saturate((w_len - t_min) / (t_max - t_min));
            float curve_v = tex_b120.SampleLevel(s65, curve_x, 0.0f).x;

            float g_amp = (step == 0u) ? (n_gain * curve_v * dens_fallback) : (n_gain * curve_v);
            float sec_amp = lerp(f16tof32(n_w12.w & 0xffffu), f16tof32(n_w12.w >> 16u), curve_v) * g_amp;

            uint s0 = lcg_step(p_acc + n_idx);
            uint s1 = lcg_step(s0);
            uint ns0 = ((s1 & 0xffffffu) * (s0 & 0xffffffu)) + s0;
            uint ns1 = ((ns0 & 0xffffffu) * (s1 & 0xffffffu)) + s1;
            uint nxs0 = ns0 ^ (ns0 >> 12u);
            uint nxs1 = ns1 ^ (ns1 >> 12u);
            uint np0 = ((nxs1 & 0xffffffu) * (nxs0 & 0xffffffu)) + nxs0;
            uint np1 = ((np0 & 0xffffffu) * (nxs1 & 0xffffffu)) + nxs1;
            uint np2 = ((np0 & 0xffffffu) * (np1 & 0xffffffu)) + np1;
            uint np0_x = (np0 & 0xffffffu) ^ (np0 >> 12u);
            uint np1_x = (np1 & 0xffffffu) ^ (np1 >> 12u);
            uint np2_x = np2 ^ (np2 >> 12u);

            uint a0 = lcg_step(np2_x);
            uint a1 = lcg_step(a0);
            uint b0 = ((a1 & 0xffffffu) * (a0 & 0xffffffu)) + a0;
            uint b1 = ((b0 & 0xffffffu) * (a1 & 0xffffffu)) + a1;
            uint xb0 = b0 ^ (b0 >> 12u);
            uint xb1 = b1 ^ (b1 >> 12u);
            uint r0 = ((xb0 & 0xffffffu) * (xb1 & 0xffffffu)) + xb0;
            uint r1 = ((r0 & 0xffffffu) * (xb1 & 0xffffffu)) + xb1;
            uint r0_x = (r0 & 0xffffffu) ^ (r0 >> 12u);
            uint r1_x = (r1 & 0xffffffu) ^ (r1 >> 12u);
            float2 rnd_dir = float2(
                float(r0_x) * 1.1920928955078125e-07f - 1.0f,
                float(r1_x) * 1.1920928955078125e-07f - 1.0f
            );
            rnd_dir *= rsqrt(dot(rnd_dir, rnd_dir));

            float2 uv_base = float2(
                (float(np2_x & 0xffffffu) + u0_f) * 5.960464477539063e-08f,
                (float(np1_x) + u1_f) * 5.960464477539063e-08f
            );
            float f0 = f16tof32(n_w12.z & 0xffffu) * 0.009999999776482582f * time_cyc;
            float f1 = f16tof32(n_w12.z >> 16u) * 0.009999999776482582f * time_cyc;
            float2 n0 = tex_f00.SampleLevel(s67, uv_base + f0 * rnd_dir, 0.0f).xy * 2.0f - 1.0f;
            float2 n1 = tex_f00.SampleLevel(s67, uv_base + f1 * rnd_dir, 0.0f).xy * 2.0f - 1.0f;

            float3 ax28 = float3(asfloat(n_w28.z), asfloat(n_w28.w), n_40);
            float m_b0 = ax28.z * m00 + ax28.y * m01 + ax28.x * m02;
            float m_b1 = ax28.z * m11 + ax28.y * m12 + ax28.x * m10;
            float m_b2 = ax28.z * m20 + ax28.y * m21 + ax28.x * m22;

            float m_a0 = n_44.z * m00 + n_44.y * m01 + n_44.x * m02;
            float m_a1 = n_44.z * m11 + n_44.y * m12 + n_44.x * m10;
            float m_a2 = n_44.z * m20 + n_44.y * m21 + n_44.x * m22;

            float c0 = m_a0 * m_b2 - m_a2 * m_b0;
            float c1 = m_a1 * m_b0 - m_a0 * m_b1;
            float c2 = m_a2 * m_b1 - m_a1 * m_b2;

            float dw0 = (m_b1 * w_n.x + m_b0 * w_n.y + m_b2 * w_n.z) * (g_amp * asfloat(n_w28.y))
                      + lerp(n0.x, n1.x, g_amp) * sec_amp;
            float dw1 = (m_a1 * w_n.x + m_a0 * w_n.y + m_a2 * w_n.z) * (g_amp * asfloat(n_w28.y))
                      + lerp(n0.y, n1.y, g_amp) * sec_amp;

            float s2 = seg_s * seg_s;
            float b_len = k1 * (s2 * s2) + k0 * s2;
            float amp0 = seg_len_f * dw0;
            float amp1 = seg_len_f * dw1;
            float b0_len = b_len * dw0;
            float b1_len = b_len * dw1;

            float sq0 = amp0 * amp0 + 1.0f;
            float rsq0 = rsqrt(sq0);
            float disp0 = (abs(amp0) > 0.0010000000474974513f) ? ((b0_len / amp0) * (sqrt(sq0) - 1.0f)) : 0.0f;
            float p_x = (disp0 * c0 - b0_len * m_b1) * rsq0;
            float p_y = (disp0 * c2 - b0_len * m_b2) * rsq0;
            float p_z = (disp0 * c1 - b0_len * m_b0) * rsq0;

            float sq1 = amp1 * amp1 + 1.0f;
            float rsq1 = rsqrt(sq1);
            float disp1 = (abs(amp1) > 0.0010000000474974513f) ? ((b1_len / amp1) * (sqrt(sq1) - 1.0f)) : 0.0f;
            float t_x = disp1 * c0 - b1_len * m_a1;
            float t_y = disp1 * c2 - b1_len * m_a2;
            float t_z = disp1 * c1 - b1_len * m_a0;

            d_acc.x += -t_y * rsq1 - p_y;
            d_acc.y += -t_x * rsq1 - p_x;
            d_acc.z += -t_z * rsq1 - p_z;

            float3 v_x = float3(
                m_a0 + (-amp1 * c0 * rsq1) + (amp0 * c0 * rsq0 + ax28.x),
                m_a1 + (-amp1 * c1 * rsq1) + (amp0 * c1 * rsq0 + ax28.y),
                m_a2 + (-amp1 * c2 * rsq1) + (amp0 * c2 * rsq0 + ax28.z)
            );
            float3 v_y = float3(c0, c1, c2);
            if (step + 1u < depth) {
                float3 vx_n = normalize(float3(
                    (c0 * rsq0 * amp0 + m_b0) + (-m_a0 * rsq1 * amp1),
                    (c1 * rsq0 * amp0 + m_b1) + (-m_a1 * rsq1 * amp1),
                    (c2 * rsq0 * amp0 + m_b2) + (-m_a2 * rsq1 * amp1)
                ));
                float3 vz_p = float3(
                    c0 - amp0 * m_b0 + amp1 * m_a0,
                    c1 - amp0 * m_b1 + amp1 * m_a1,
                    c2 - amp0 * m_b2 + amp1 * m_a2
                );
                float3 vy_n = normalize(cross(vz_p, vx_n));
                float3 vz_n = normalize(cross(vx_n, vy_n));
                m00 = vx_n.z; m01 = vy_n.z; m02 = vz_n.z;
                m10 = vz_n.x; m11 = vx_n.x; m12 = vy_n.x;
                m20 = vz_n.y; m21 = vy_n.y; m22 = vx_n.y;
                p_acc = np0_x;
            }
            chain = next_chain;
            seg_s = next_seg_s;
        }
    }

    float rw = (depth == 0u) ? dens_fallback : 1.0f;
    BranchOut bo;
    bo.disp = eval_branch_root(
        tex_b120, tex_f00, r_w0, r_w12, r_w28, r_40, r_44, root_h, time_cyc,
        w_n, w_len, p_acc, root_node_idx, u0_f, u1_f, lod_blend, rw,
        m00, m01, m02, m10, m11, m12, m20, m21, m22, d_acc
    );
    bo.w_loc_raw = w_loc_raw;
    bo.f_u0 = f_u0;
    bo.f_u1 = f_u1;
    bo.time_cyc = time_cyc;
    return bo;
}

float3 eval_branch_lod_root(
    float3 w_world,
    RawView rv_B_0,
    RawView rv_A_6e0,
    uint time_off,
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint root_node_idx,
    float3 local_pos,
    float3 inst_r0,
    float3 inst_r1,
    float3 inst_r2,
    float f_u0,
    float f_u1,
    float u0_f,
    float u1_f,
    float p_acc_f
) {
    float3 w_loc_raw = float3(
        dot(w_world, inst_r0),
        dot(w_world, inst_r1),
        dot(w_world, inst_r2)
    );
    float wlen2 = dot(w_loc_raw, w_loc_raw);
    float w_len = sqrt(wlen2);
    float w_rlen = rsqrt(wlen2);
    float3 w_n = (w_len > 9.999999747378752e-05f) ? (w_loc_raw * w_rlen) : float3(0.0f, 0.0f, 0.0f);

    uint r_off = root_node_idx * 80u;
    uint r_w0 = raw_load1(rv_B_0, r_off + 0u);
    uint4 r_w12 = raw_load4(rv_B_0, r_off + 12u);
    uint4 r_w28 = raw_load4(rv_B_0, r_off + 24u);
    float r_40 = asfloat(raw_load1(rv_B_0, r_off + 40u));
    float3 r_44 = asfloat(raw_load3(rv_B_0, r_off + 44u));
    float3 r_56 = asfloat(raw_load3(rv_B_0, r_off + 56u));
    float3 r_68 = asfloat(raw_load3(rv_B_0, r_off + 68u));

    float root_h = saturate(dot(local_pos - r_56, r_68));
    float time_cyc = asfloat(raw_load1(rv_A_6e0, time_off)) * 0.15915493667125702f;

    return eval_branch_root(
        tex_b120, tex_f00, r_w0, r_w12, r_w28, r_40, r_44, root_h, time_cyc,
        w_n, w_len, asuint(p_acc_f), root_node_idx, u0_f, u1_f, 1.0f, 1.0f,
        1.0f, 0.0f, 0.0f, 0.0f, 1.0f, 0.0f, 0.0f, 0.0f, 1.0f, float3(0.0f, 0.0f, 0.0f)
    );
}

float3 eval_flutter(
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint prng_a,
    uint prng_b,
    uint col_y_bits,
    float time_cyc,
    float3 w_loc_raw,
    float3 n_col,
    float3 t_col,
    float3 bt_col,
    float col_z,
    float4 c_r80,
    float4 c_r96,
    float3 c_r112,
    float lod_blend,
    float3 base_disp
) {
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s67 = SamplerDescriptorHeap[67];

    float f_cyc = c_r112.z * col_z + time_cyc;
    uint s0 = lcg_step(prng_a);
    uint s1 = lcg_step(prng_b);
    uint s2 = lcg_step(col_y_bits);
    uint m0 = ((s1 & 0xffffffu) * (s2 & 0xffffffu)) + s0;
    uint m1 = ((m0 & 0xffffffu) * (s2 & 0xffffffu)) + s1;
    uint m2 = ((m0 & 0xffffffu) * (m1 & 0xffffffu)) + s2;
    uint x0 = m0 ^ (m0 >> 12u);
    uint x1 = m1 ^ (m1 >> 12u);
    uint x2 = m2 ^ (m2 >> 12u);
    uint q0 = ((x0 & 0xffffffu) * (x1 & 0xffffffu)) + x0;
    uint q1 = ((q0 & 0xffffffu) * (x1 & 0xffffffu)) + x1;
    uint q2 = ((q0 & 0xffffffu) * (q1 & 0xffffffu)) + x2;
    uint o0 = lcg_step(q0);
    uint o1 = lcg_step(q1);
    uint o2 = lcg_step(q2);
    uint n0 = ((o1 & 0xffffffu) * (o2 & 0xffffffu)) + o0;
    uint n1 = ((n0 & 0xffffffu) * (o2 & 0xffffffu)) + o1;
    uint n2 = ((n0 & 0xffffffu) * (n1 & 0xffffffu)) + o2;
    uint nx0 = (n0 ^ (n0 >> 12u)) & 0xffffffu;
    uint nx1 = (n1 ^ (n1 >> 12u)) & 0xffffffu;
    uint nx2 = (n2 ^ (n2 >> 12u)) & 0xffffffu;

    uint k0 = ((nx0 & 0xffffffu) * (nx1 & 0xffffffu)) + (n0 ^ (n0 >> 12u));
    uint k1 = ((k0 & 0xffffffu) * (nx1 & 0xffffffu)) + (n1 ^ (n1 >> 12u));
    uint k2 = ((k0 & 0xffffffu) * (k1 & 0xffffffu)) + (n2 ^ (n2 >> 12u));
    uint kx0 = (k0 ^ (k0 >> 12u)) & 0xffffffu;
    uint kx1 = (k1 ^ (k1 >> 12u)) & 0xffffffu;
    uint kx2 = (k2 ^ (k2 >> 12u)) & 0xffffffu;

    float2 f_dir = float2(
        float(kx0) * 1.1920928955078125e-07f - 1.0f,
        float(kx1) * 1.1920928955078125e-07f - 1.0f
    );
    f_dir *= rsqrt(dot(f_dir, f_dir));

    float2 uv0_b = float2(
        float(m0 & 0xffffffu) * 5.960464477539063e-08f,
        float(m1 & 0xffffffu) * 5.960464477539063e-08f
    );
    float f_t0 = (c_r80.z * 0.009999999776482582f) * f_cyc;
    float f_t1 = (c_r80.w * 0.009999999776482582f) * f_cyc;

    float3 s_a = tex_f00.SampleLevel(s67, uv0_b + f_dir * f_t0, 0.0f).xyz;
    float3 s_b = tex_f00.SampleLevel(s67, uv0_b + f_dir * f_t1, 0.0f).xyz;
    float3 sa_n = s_a * 2.0f - 1.0f;

    float f_wlen = length(w_loc_raw);
    float fc_x = saturate((f_wlen - c_r80.x) / (c_r80.y - c_r80.x));
    float fc_v = tex_b120.SampleLevel(s65, fc_x, 0.0f).y;
    float f_mix = saturate(fc_v * lod_blend);
    float3 s_lerp = sa_n + ((s_b - s_a) * 2.0f) * f_mix;

    float3 f_amp = s_lerp * (col_z * 0.009999999776482582f);
    float3 f_axis = float3(
        lerp(c_r96.z,  c_r96.w,  f_mix),
        lerp(c_r96.x,  c_r96.y,  f_mix),
        lerp(c_r112.x, c_r112.y, f_mix)
    );
    float3 d = f_amp * f_axis;

    return float3(
        d.z * n_col.x + d.y * t_col.x + d.x * bt_col.x + base_disp.x,
        d.z * n_col.y + d.y * t_col.y + d.x * bt_col.y + base_disp.y,
        d.z * n_col.z + d.y * t_col.z + d.x * bt_col.z + base_disp.z
    );
}

struct VertOut {
    noperspective   float4 pos  : SV_Position;
    linear          float4 tc0  : TEXCOORD0;
    linear          float3 tc1  : TEXCOORD1;
    linear          float  col3 : COLOR3;
    linear          float3 tc11 : TEXCOORD11;
    linear          float3 tc2  : TEXCOORD2;
    linear          float3 tc3  : TEXCOORD3;
    linear          float3 tc4  : TEXCOORD4;
    nointerpolation uint   tc5  : TEXCOORD5;
    linear          float4 col1 : COLOR1;
    linear          float4 tc6  : TEXCOORD6;
};

[NumThreads(128, 1, 1)]
[OutputTopology("triangle")]
void main(
    uint tid : SV_GroupThreadID,
    uint gid : SV_GroupID,
    out indices  uint3   tris[128],
    out vertices VertOut verts[128]
) {
    uint tbl_A = ud[2].x;
    uint tbl_B = ud[2].y;
    uint tbl_C = ud[2].z;
    uint flags = ud[3].y;

    RawView rv_B_c0 = make_raw(table_entry(tbl_B, 0xc0u));
    uint2 hdr = raw_load2(rv_B_c0, 0u);
    uint mh0 = hdr.x;
    uint mh1 = hdr.y;
    uint meshlets_per_inst = mh0 & 131071u;
    uint pack_shift = flags >> 29u;

    uint numVerts, numPrims;
    uint m_verts = 0u, m_prims = 0u;
    uint base_work = gid;
    if (pack_shift == 0u) {
        uint local_meshlet_u = gid % meshlets_per_inst;
        uint m0_u = raw_load1(rv_B_c0, (local_meshlet_u << 4u) + 12u);
        numVerts = (m0_u & 127u) + 1u;
        numPrims = ((m0_u >> 7u) & 127u) + 1u;
    } else {
        uint m0_first = raw_load1(rv_B_c0, 12u);
        m_verts = (m0_first & 127u) + 1u;
        m_prims = ((m0_first >> 7u) & 127u) + 1u;
        base_work = gid << pack_shift;
        uint total_limit = 0u;
        if ((flags & 0x08000000u) != 0u) {
            RawView rv_A_ac0 = make_raw(table_entry(tbl_A, 0xac0u));
            total_limit = raw_load1(rv_A_ac0, (flags << 2u) & 0x1ffffffcu) >> 15u;
        }
        uint active_work = (total_limit > base_work) ? (min(base_work + (1u << pack_shift), total_limit) - base_work) : 0u;
        numVerts = active_work * m_verts;
        numPrims = active_work * m_prims;
    }

    bool valid = (numVerts > 0u) && (numVerts <= 128u) && (numPrims > 0u) && (numPrims <= 128u);
    SetMeshOutputCounts(valid ? numVerts : 0u, valid ? numPrims : 0u);
    if (!valid) return;

    uint meshlet_byte_base = ((mh0 << 4u) & 2097136u) | 12u;

    uint sub_v = (pack_shift == 0u) ? 0u : (tid / m_verts);
    uint sub_p = (pack_shift == 0u) ? 0u : (tid / m_prims);
    uint work_v = (pack_shift == 0u) ? gid : (base_work + sub_v);
    uint inst_id = work_v / meshlets_per_inst;
    uint local_meshlet = work_v % meshlets_per_inst;

    uint2 m_hdr = raw_load2(rv_B_c0, (local_meshlet << 4u) + 12u);
    uint m0 = m_hdr.x;
    uint m1 = m_hdr.y;
    uint prim_word_base = ((m0 << 1u) & 65536u) | (m1 >> 16u);
    uint vert_word_base = ((m0 << 2u) & 65536u) | (m1 & 65535u);

    if (tid < numPrims) {
        uint local_p = (pack_shift == 0u) ? tid : (tid - sub_p * m_prims);
        uint base_v  = (pack_shift == 0u) ? 0u  : (sub_p * m_verts);
        uint pword = raw_load1(rv_B_c0, meshlet_byte_base + ((prim_word_base + local_p) << 2u));
        uint i0 = (pword & 127u) + base_v;
        uint i1 = ((pword >> 7u) & 127u) + base_v;
        uint i2 = ((pword >> 14u) & 127u) + base_v;
        bool tri_ok = (i0 < numVerts) && (i1 < numVerts) && (i2 < numVerts);
        tris[tid] = tri_ok ? uint3(i0, i1, i2) : uint3(0u, 0u, 0u);
    }

    if (tid >= numVerts) return;

    uint local_v = (pack_shift == 0u) ? tid : (tid - sub_v * m_verts);

    // Per-draw uniform resource views and constants
    RawView rv_B_60  = make_raw(table_entry(tbl_B, 0x60u));
    RawView rv_A_b20 = make_raw(table_entry(tbl_A, 0xb20u));
    RawView rv_B_180 = make_cbv(table_entry(tbl_B, 0x180u));
    RawView rv_B_120 = make_raw(table_entry(tbl_B, 0x120u));
    RawView rv_B_20  = make_raw(table_entry(tbl_B, 0x20u));
    RawView rv_B_100 = make_raw(table_entry(tbl_B, 0x100u));
    RawView rv_B_80  = make_raw(table_entry(tbl_B, 0x80u));
    RawView rv_A_a0  = make_raw(table_entry(tbl_A, 0xa0u));
    RawView rv_B_a0  = make_raw(table_entry(tbl_B, 0xa0u));
    RawView rv_B_40  = make_raw(table_entry(tbl_B, 0x40u));
    RawView rv_A_320 = make_raw(table_entry(tbl_A, 0x320u));
    RawView rv_A_640 = make_raw(table_entry(tbl_A, 0x640u));
    RawView rv_C_0   = make_cbv(table_entry(tbl_C, 0u));
    RawView rv_B_140 = make_raw(table_entry(tbl_B, 0x140u));
    RawView rv_B_e0  = make_raw(table_entry(tbl_B, 0xe0u));

    uint model_idx = raw_load1(rv_B_60, 20u);
    uint attr_raw  = raw_load1(rv_A_b20, model_idx * 48u + 36u);
    uint inst_attr_idx = attr_raw & 65535u;
    uint inst_flag_b0 = raw_load1(rv_B_60, 36u);

    uint4 r3_0   = root3.Load4(0u);
    uint  r3_48  = root3.Load(48u);
    float4 r3_96  = asfloat(root3.Load4(96u));
    float4 r3_112 = asfloat(root3.Load4(112u));
    uint  swz = asuint(r3_96.w);
    uint3 r3_24  = root3.Load3(24u);

    // Vertex index and attribute decode
    uint v_idx_byte = meshlet_byte_base + (mh1 << 2u) + (vert_word_base << 1u) + (local_v << 1u);
    uint vi_word = raw_load1(rv_B_c0, v_idx_byte & 0xfffffffcu);
    uint v_idx = ((v_idx_byte & 2u) != 0u) ? (vi_word >> 16u) : (vi_word & 65535u);

    uint2 pos_w = root3.Load2(attr_addr(r3_0.x, v_idx));
    uint x_24 = pos_w.x >> 8u;
    uint y_24 = (pos_w.x & 255u) | ((pos_w.y & 255u) << 8u) | (((pos_w.y >> 8u) & 255u) << 16u);
    uint z_16 = pos_w.y >> 16u;
    float3 p_scaled = float3(
        float(x_24) * r3_112.x + r3_96.x,
        float(y_24) * r3_112.y + r3_96.y,
        float(z_16) * r3_112.z + r3_96.z
    );
    float3 local_pos = (swz == 0u) ? p_scaled.zyx : (swz == 1u) ? p_scaled.yzx : p_scaled.xyz;

    // Bone weights and indices
    uint bw_raw = root3.Load(attr_addr(r3_24.x, v_idx));
    float4 b_w = float4(
        bw_raw & 255u,
        (bw_raw >> 8u) & 255u,
        (bw_raw >> 16u) & 255u,
        bw_raw >> 24u
    ) * 0.003921568859368563f;

    uint bi_addr = attr_addr(r3_24.z, v_idx);
    uint4 b_idx;
    if ((r3_24.z & 15u) != 5u) {
        b_idx = root3.Load4(bi_addr);
    } else {
        uint bi_raw = root3.Load(bi_addr);
        b_idx = uint4(
            bi_raw & 255u,
            (bi_raw >> 8u) & 255u,
            (bi_raw >> 16u) & 255u,
            bi_raw >> 24u
        );
    }

    // Normal and Tangent decode
    uint nt_raw = root3.Load(attr_addr(r3_0.z, v_idx));
    float3 n_local, t_local;
    if (int(nt_raw) < 0) {
        float nx = float(nt_raw & 255u) * 0.007843137718737125f - 1.0f;
        float ny = float((nt_raw >> 8u) & 255u) * 0.007843137718737125f - 1.0f;
        float nz = (1.0f - abs(nx)) - abs(ny);
        float tx = float((nt_raw >> 16u) & 127u) * 0.015748031437397003f - 1.0f;
        float ty = float((nt_raw >> 23u) & 127u) * 0.015748031437397003f - 1.0f;
        float tz = (1.0f - abs(tx)) - abs(ty);
        if (nz < 0.0f) {
            float sx = (nx >= 0.0f) ? 1.0f : -1.0f;
            float sy = (ny >= 0.0f) ? 1.0f : -1.0f;
            nx += sx * nz;
            ny += sy * nz;
        }
        if (tz < 0.0f) {
            float sx = (tx >= 0.0f) ? 1.0f : -1.0f;
            float sy = (ty >= 0.0f) ? 1.0f : -1.0f;
            tx += sx * tz;
            ty += sy * tz;
        }
        n_local = normalize(float3(nx, ny, nz));
        t_local = normalize(float3(tx, ty, tz));
    } else {
        float ux = float(nt_raw & 1023u) * 0.001955034210048616f - 1.0f;
        float uy = float((nt_raw >> 10u) & 1023u) * 0.001955034210048616f - 1.0f;
        float uz = (1.0f - abs(ux)) - abs(uy);
        float3 n_un = float3(ux, uy, uz);
        float n_l2 = dot(n_un, n_un);
        float n_inv = rsqrt(n_l2);
        n_local = n_un * n_inv;

        float ang = (frac(float((nt_raw >> 20u) & 1023u) * 0.000977517105024308f + n_local.z * 0.15915493667125702f)) * 6.2831854820251465f;
        float s_a, c_a;
        sincos(ang, s_a, c_a);
        float denom = n_local.z * n_l2 + n_inv;
        float t_c = 1.0f / denom;
        float u_x = (t_c * n_local.x) * n_local.x - 1.0f;
        float u_y = (t_c * n_local.x) * n_local.y;
        float v_y = (t_c * n_local.y) * n_local.y - 1.0f;
        t_local = float3(
            s_a * u_y - c_a * u_x,
            s_a * v_y - c_a * u_y,
            c_a * n_local.x + s_a * n_local.y
        );
    }
    float bt_sign = (((nt_raw >> 30u) & 1u) == 1u) ? -1.0f : 1.0f;

    // Vertex color (r = branch root node idx, g = flutter seed, b = flutter weight) & AO
    uint col_addr = attr_addr(r3_0.y, v_idx);
    float3 vert_col;
    if ((r3_0.y & 15u) != 6u) {
        uint c_raw = root3.Load(col_addr);
        vert_col = float3(c_raw & 255u, (c_raw >> 8u) & 255u, (c_raw >> 16u) & 255u) * 0.003921568859368563f;
    } else {
        vert_col = asfloat(root3.Load3(col_addr));
    }
    uint ao_raw = root3.Load(attr_addr(r3_48, v_idx));
    float v_ao = float(ao_raw >> 24u) * 0.003921568859368563f;

    // UV0
    uint uv_addr = attr_addr(r3_0.w, v_idx);
    float2 uv0;
    if ((r3_0.w & 15u) != 2u) {
        uint uv_raw = root3.Load(uv_addr);
        float su = max(float(int(uv_raw << 16u) >> 16) * 3.0518509447574615e-05f, -1.0f);
        float sv = max(float(int(uv_raw) >> 16) * 3.0518509447574615e-05f, -1.0f);
        uv0 = float2(su, sv) * r3_112.w;
    } else {
        uv0 = asfloat(root3.Load2(uv_addr));
    }

    uint branch_root_node = uint(vert_col.x * 255.0f + 0.5f);

    // Instance info & skinning matrices
    uint inst_entry = raw_load1(rv_B_120, inst_id * 4u);
    uint mat_inst = inst_entry & 65535u;
    float col3_val = float((inst_entry >> 16u) & 255u) * 0.003921568859368563f;

    uint2 fallback_bones = raw_load2(rv_B_20, 48u);
    uint cur_bone_raw = raw_load1(rv_B_100, inst_id * 4u);
    uint prv_bone_raw = raw_load1(rv_B_80,  inst_id * 4u);
    uint cur_bone_base = ((cur_bone_raw == 0xffffffffu) ? fallback_bones.x : cur_bone_raw) + (model_idx & 4095u);
    uint prv_bone_base = ((prv_bone_raw == 0xffffffffu) ? fallback_bones.y : prv_bone_raw) + (model_idx & 4095u);

    float3x4 cur_bm = load_bone_matrix(rv_A_a0, cur_bone_base, b_idx, b_w);
    float3x4 prv_bm = load_bone_matrix(rv_A_a0, prv_bone_base, b_idx, b_w);

    float3 cur_p = float3(
        dot(cur_bm[0].xyz, local_pos) + cur_bm[0].w,
        dot(cur_bm[1].xyz, local_pos) + cur_bm[1].w,
        dot(cur_bm[2].xyz, local_pos) + cur_bm[2].w
    );
    float3 prv_p = float3(
        dot(prv_bm[0].xyz, local_pos) + prv_bm[0].w,
        dot(prv_bm[1].xyz, local_pos) + prv_bm[1].w,
        dot(prv_bm[2].xyz, local_pos) + prv_bm[2].w
    );

    float3 t_bone = normalize(float3(
        dot(cur_bm[0].xyz, t_local),
        dot(cur_bm[1].xyz, t_local),
        dot(cur_bm[2].xyz, t_local)
    ));
    float3 n_bone = normalize(float3(
        dot(cur_bm[0].xyz, n_local),
        dot(cur_bm[1].xyz, n_local),
        dot(cur_bm[2].xyz, n_local)
    ));
    float3 bt_local = cross(t_bone, n_bone) * bt_sign;

    // Instance transform & camera-relative base
    uint4 cam_data = cbv_load4(rv_B_180, 208u);
    float3 cam_pos = asfloat(cam_data.xyz);
    float cam_cx = float(int(cam_data.w << 16u) >> 16);
    float cam_cy = float(int(cam_data.w) >> 16);

    uint m_off = mat_inst * 64u;
    float4 cur_r0 = asfloat(raw_load4(rv_B_a0, m_off + 0u));
    float4 cur_r1 = asfloat(raw_load4(rv_B_a0, m_off + 16u));
    float4 cur_r2 = asfloat(raw_load4(rv_B_a0, m_off + 32u));
    uint   cur_w52 = raw_load1(rv_B_a0, m_off + 52u);
    uint   cur_w60 = raw_load1(rv_B_a0, m_off + 60u);

    float4 prv_r0 = asfloat(raw_load4(rv_B_40, m_off + 0u));
    float4 prv_r1 = asfloat(raw_load4(rv_B_40, m_off + 16u));
    float4 prv_r2 = asfloat(raw_load4(rv_B_40, m_off + 32u));

    float tr_c0 = trunc(cur_r0.w * 0.03125f);
    float tr_c1 = trunc(cur_r1.w * 0.03125f);
    float tr_p0 = trunc(prv_r0.w * 0.03125f);
    float tr_p1 = trunc(prv_r1.w * 0.03125f);
    float3 cur_w_base = float3(
        (tr_c0 - cam_cx) * 32.0f + ((cur_r0.w - cam_pos.x) - tr_c0 * 32.0f),
        (tr_c1 - cam_cy) * 32.0f + ((cur_r1.w - cam_pos.y) - tr_c1 * 32.0f),
        cur_r2.w - cam_pos.z
    );
    float3 prv_w_base = float3(
        (tr_p0 - cam_cx) * 32.0f + ((prv_r0.w - cam_pos.x) - tr_p0 * 32.0f),
        (tr_p1 - cam_cy) * 32.0f + ((prv_r1.w - cam_pos.y) - tr_p1 * 32.0f),
        prv_r2.w - cam_pos.z
    );

    float3 v_col1_rgb = float3(cur_w52 & 255u, (cur_w52 >> 8u) & 255u, (cur_w52 >> 16u) & 255u) * 0.003921568859368563f;
    float v_col1_a = ((cur_w52 >> 31u) == 1u) ? (float((cur_w52 >> 24u) & 127u) * 0.007874015718698502f) : 1.0f;
    float col1_w = v_col1_a * v_ao;

    uint inst_seed = 0u;
    if (inst_flag_b0 == 0u) {
        uint2 r40 = raw_load2(rv_B_60, 40u);
        if ((r40.x & 1u) == 1u) {
            inst_seed = r40.y;
        } else {
            int hx = int(cur_r0.w * 10.0f) * -1856014347 + 1013904223;
            int hy = int(cur_r1.w * 10.0f) * -1856014347 + 1013904223;
            int hz = int(cur_r2.w * 10.0f) * -1856014347;
            uint hm = uint(hx * hy + hz + 1013904223);
            uint h_a = hm * uint(hy) + uint(hx);
            uint h_b = h_a ^ (h_a >> 16u);
            uint h_c = hm * h_a + uint(hy);
            uint h_d = h_c ^ (h_c >> 16u);
            inst_seed = (hm ^ (hm >> 16u)) + h_b * h_d;
        }
    }

    uint attr_off = inst_attr_idx * 76u;
    float cur_w60_z = float((cur_w60 >> 16u) & 255u) * 0.003921568859368563f;
    float tblB60_0 = asfloat(raw_load1(rv_B_60, 0u));
    bool skip_wind_flag = (tblB60_0 != 0.0f) || ((inst_flag_b0 != 0u) && (cur_w60_z != 0.0f));
    bool run_wind = !skip_wind_flag && ((raw_load1(rv_A_320, attr_off + 72u) & 1u) == 0u);

    float3 cur_disp = 0.0f;
    float3 prv_disp = 0.0f;
    if (run_wind) {
        uint3 a320_52 = raw_load3(rv_A_320, attr_off + 52u);
        float attr_2032 = asfloat(raw_load1(rv_A_640, 2032u));
        float a_scale = asfloat(a320_52.x);
        float a_lod_scale = asfloat(a320_52.z);
        float cur_max_dist = attr_2032 * a_scale;

        float c64_z = asfloat(cbv_load4(rv_C_0, 64u).z);
        float4 c80 = asfloat(cbv_load4(rv_C_0, 80u));
        float4 c96 = asfloat(cbv_load4(rv_C_0, 96u));
        float3 c112 = asfloat(cbv_load4(rv_C_0, 112u).xyz);

        RawView rv_B_0   = make_raw(table_entry(tbl_B, 0u));
        RawView rv_A_940 = make_raw(table_entry(tbl_A, 0x940u));
        RawView rv_A_380 = make_raw(table_entry(tbl_A, 0x380u));
        RawView rv_A_400 = make_raw(table_entry(tbl_A, 0x400u));
        RawView rv_A_7c0 = make_raw(table_entry(tbl_A, 0x7c0u));
        RawView rv_A_a60 = make_raw(table_entry(tbl_A, 0xa60u));
        RawView rv_A_6e0 = make_raw(table_entry(tbl_A, 0x6e0u));

        Texture1D<float4> tex_b120    = heap_tex1d(table_entry(tbl_B, 0x160u));
        Texture2D<float4> tex_2da     = heap_tex2d(table_entry(tbl_A, 0x16e0u));
        Texture2D<float4> tex_2db     = heap_tex2d(table_entry(tbl_A, 0x1320u));
        Texture2D<float4> tex_emit    = heap_tex2d(table_entry(tbl_A, 0x16a0u));
        Texture2D<float4> tex_terrain = heap_tex2d(table_entry(tbl_A, 0x1260u));
        Texture2D<float4> tex_f00     = heap_tex2d(table_entry(tbl_A, 0xf00u));

        Texture3D<float4> tex_c_b1 = heap_tex3d(table_entry(tbl_A, 0xf60u));
        Texture3D<float4> tex_dens = heap_tex3d(table_entry(tbl_A, 0xd80u));
        Texture3D<float4> tex_c_b2 = heap_tex3d(table_entry(tbl_A, 0x1700u));
        Texture3D<float4> tex_c_b3 = heap_tex3d(table_entry(tbl_A, 0x14c0u));
        Texture3D<float4> tex_c_b4 = heap_tex3d(table_entry(tbl_A, 0x1360u));

        Texture3D<float4> tex_p_b1 = heap_tex3d(table_entry(tbl_A, 0x10e0u));
        Texture3D<float4> tex_p_b2 = heap_tex3d(table_entry(tbl_A, 0xfa0u));
        Texture3D<float4> tex_p_b3 = heap_tex3d(table_entry(tbl_A, 0x1600u));
        Texture3D<float4> tex_p_b4 = heap_tex3d(table_entry(tbl_A, 0xc20u));

        float3 r192 = asfloat(cbv_load4(rv_B_180, 192u).xyz);
        float2 g_org = asfloat(raw_load2(rv_A_940, 0u));
        float3 r84 = asfloat(raw_load3(rv_B_e0, 84u));

        uint b0_w0 = raw_load1(rv_B_0, branch_root_node * 80u);
        float b0_scale = f16tof32(b0_w0 >> 16u);
        SamplerState s65 = SamplerDescriptorHeap[65];

        // Current frame wind (1A + 1B + 1F)
        float2 gc_uv = ((cur_w_base.xy - r192.xy) - g_org) * 0.001953125f;
        float grid_c_f = 0.0f;
        if (gc_uv.x >= 0.0f && gc_uv.y >= 0.0f && gc_uv.x < 2.0f && gc_uv.y < 2.0f) {
            uint g_idx = (uint(gc_uv.y) << 1u) + uint(gc_uv.x);
            uint g_tex = raw_load1(rv_A_940, (g_idx << 2u) + 8u);
            grid_c_f = heap_tex2d_nu(g_tex).SampleLevel(s65, float2(frac(gc_uv.x), 1.0f - frac(gc_uv.y)), 0.0f).y;
        }

        float lod_blend_c = 1.0f;
        if (cur_max_dist > 0.0f) {
            float d_cam = length(cur_w_base - r84);
            lod_blend_c = 1.0f - tex_b120.SampleLevel(s65, saturate(1.0f - (d_cam - cur_max_dist) * a_lod_scale), 0.0f).z;
        }

        float c_gust = asfloat(raw_load1(rv_A_380, 92u)) * c64_z;
        uint c_w140 = raw_load1(rv_A_380, 140u);
        bool c_skip_box1 = ((c_w140 >> 2u) & 1u) == 1u;
        bool c_skip_gdens = ((c_w140 >> 1u) & 1u) == 1u;
        float3 c_pos_a = (cur_w_base + cur_r2.xyz * (b0_scale * 0.800000011920929f)) - r192;
        float3 c_w_a = sample_wind_field(
            rv_A_380, 0u, rv_A_400, rv_A_a60,
            tex_c_b1, tex_dens, tex_c_b2, tex_c_b3, tex_c_b4,
            tex_2da, tex_2db, tex_emit, tex_terrain,
            c_pos_a, c_gust, c_skip_box1, c_skip_gdens, lod_blend_c
        );
        BranchOut bo_1a = eval_branch_bend(
            c_w_a, rv_B_0, rv_A_380, 0u, rv_A_6e0, 1544u,
            tex_b120, tex_f00, branch_root_node, inst_seed, local_pos,
            cur_r0.xyz, cur_r1.xyz, cur_r2.xyz, lod_blend_c, 1.0f - grid_c_f
        );
        float3 cur_branch_disp = bo_1a.disp;

        if (lod_blend_c < 1.0f) {
            float3 c_pos_b = (cur_w_base + cur_r2.xyz * b0_scale) - r192;
            float3 c_w_b = sample_wind_field(
                rv_A_380, 0u, rv_A_400, rv_A_a60,
                tex_c_b1, tex_dens, tex_c_b2, tex_c_b3, tex_c_b4,
                tex_2da, tex_2db, tex_emit, tex_terrain,
                c_pos_b, c_gust, c_skip_box1, c_skip_gdens, lod_blend_c
            );
            float3 d_1b = eval_branch_lod_root(
                c_w_b, rv_B_0, rv_A_6e0, 1544u, tex_b120, tex_f00,
                branch_root_node, local_pos, cur_r0.xyz, cur_r1.xyz, cur_r2.xyz,
                bo_1a.f_u0, bo_1a.f_u1, 0.0f, 0.0f, 0.0f
            );
            cur_branch_disp = lerp(d_1b, bo_1a.disp, lod_blend_c);
        }

        cur_disp = eval_flutter(
            tex_b120, tex_f00, asuint(bo_1a.f_u0), asuint(bo_1a.f_u1), asuint(vert_col.y), bo_1a.time_cyc,
            bo_1a.w_loc_raw, n_bone, t_bone, bt_local, vert_col.z,
            c80, c96, c112, lod_blend_c, cur_branch_disp
        );

        // Previous frame wind (2A + 2B + 2F)
        float2 gp_uv = ((prv_w_base.xy - r192.xy) - g_org) * 0.001953125f;
        float grid_p_f = 0.0f;
        if (gp_uv.x >= 0.0f && gp_uv.y >= 0.0f && gp_uv.x < 2.0f && gp_uv.y < 2.0f) {
            uint g_idx = (uint(gp_uv.y) << 1u) + uint(gp_uv.x);
            uint g_tex = raw_load1(rv_A_940, (g_idx << 2u) + 8u);
            grid_p_f = heap_tex2d_nu(g_tex).SampleLevel(s65, float2(frac(gp_uv.x), 1.0f - frac(gp_uv.y)), 0.0f).y;
        }

        float lod_blend_p = 1.0f;
        if (cur_max_dist > 0.0f) {
            float d_cam = length(prv_w_base - r84);
            lod_blend_p = 1.0f - tex_b120.SampleLevel(s65, saturate(1.0f - (d_cam - cur_max_dist) * a_lod_scale), 0.0f).z;
        }

        float p_gust = asfloat(raw_load1(rv_A_380, 680u + 92u)) * c64_z;
        uint p_w140 = raw_load1(rv_A_380, 680u + 140u);
        bool p_skip_box1 = ((p_w140 >> 2u) & 1u) == 1u;
        bool p_skip_gdens = ((p_w140 >> 1u) & 1u) == 1u;
        float3 p_pos_a = (prv_w_base + prv_r2.xyz * (b0_scale * 0.800000011920929f)) - r192;
        float3 p_w_a = sample_wind_field(
            rv_A_380, 680u, rv_A_7c0, rv_A_a60,
            tex_p_b1, tex_dens, tex_p_b2, tex_p_b3, tex_p_b4,
            tex_2da, tex_2db, tex_emit, tex_terrain,
            p_pos_a, p_gust, p_skip_box1, p_skip_gdens, lod_blend_p
        );
        BranchOut bo_2a = eval_branch_bend(
            p_w_a, rv_B_0, rv_A_380, 680u, rv_A_6e0, 1548u,
            tex_b120, tex_f00, branch_root_node, inst_seed, local_pos,
            prv_r0.xyz, prv_r1.xyz, prv_r2.xyz, lod_blend_p, 1.0f - grid_p_f
        );
        float3 prv_branch_disp = bo_2a.disp;

        if (lod_blend_p < 1.0f) {
            float3 p_pos_b = (prv_w_base + prv_r2.xyz * b0_scale) - r192;
            float3 p_w_b = sample_wind_field(
                rv_A_380, 0u, rv_A_400, rv_A_a60,
                tex_c_b1, tex_dens, tex_c_b2, tex_c_b3, tex_c_b4,
                tex_2da, tex_2db, tex_emit, tex_terrain,
                p_pos_b, c_gust, c_skip_box1, c_skip_gdens, lod_blend_p
            );
            float3 d_2b = eval_branch_lod_root(
                p_w_b, rv_B_0, rv_A_6e0, 1544u, tex_b120, tex_f00,
                branch_root_node, local_pos, prv_r0.xyz, prv_r1.xyz, prv_r2.xyz,
                bo_2a.f_u0, bo_2a.f_u1, 0.0f, 0.0f, 0.0f
            );
            prv_branch_disp = lerp(d_2b, bo_2a.disp, lod_blend_p);
        }

        prv_disp = eval_flutter(
            tex_b120, tex_f00, asuint(bo_2a.f_u0), asuint(bo_2a.f_u1), asuint(vert_col.y), bo_2a.time_cyc,
            bo_2a.w_loc_raw, n_bone, t_bone, bt_local, vert_col.z,
            c80, c96, c112, lod_blend_p, prv_branch_disp
        );
    }

    float3 cur_loc = cur_p + cur_disp;
    float3 prv_loc = prv_p + prv_disp;

    float3 cur_world = cur_loc.x * cur_r0.xyz + cur_loc.y * cur_r1.xyz + cur_loc.z * cur_r2.xyz + cur_w_base;
    float3 prv_world = prv_loc.x * prv_r0.xyz + prv_loc.y * prv_r1.xyz + prv_loc.z * prv_r2.xyz + prv_w_base;

    uint cull_word = raw_load1(rv_B_140, (mat_inst >> 5u) * 4u);
    bool culled = (cull_word & (1u << (mat_inst & 31u))) != 0u;

    float4 vp0 = asfloat(cbv_load4(rv_B_180, 352u));
    float4 vp1 = asfloat(cbv_load4(rv_B_180, 368u));
    float4 vp2 = asfloat(cbv_load4(rv_B_180, 384u));
    float4 vp3 = asfloat(cbv_load4(rv_B_180, 400u));

    float4 pvp0 = asfloat(cbv_load4(rv_B_180, 416u));
    float4 pvp1 = asfloat(cbv_load4(rv_B_180, 432u));
    float4 pvp2 = asfloat(cbv_load4(rv_B_180, 448u));
    float4 pvp3 = asfloat(cbv_load4(rv_B_180, 464u));

    float3 m_v0 = asfloat(cbv_load4(rv_B_180, 0u).xyz);
    float3 m_v1 = asfloat(cbv_load4(rv_B_180, 16u).xyz);
    float3 m_v2 = asfloat(cbv_load4(rv_B_180, 32u).xyz);
    float3 m_v3 = asfloat(cbv_load4(rv_B_180, 48u).xyz);

    float4 cur_clip = culled ? float4(0.0f, 0.0f, 0.0f, 1.0f)
                             : (cur_world.x * vp0 + cur_world.y * vp1 + cur_world.z * vp2 + vp3);
    float4 prv_clip = prv_world.x * pvp0 + prv_world.y * pvp1 + prv_world.z * pvp2 + pvp3;

    float2 jitter = asfloat(raw_load2(rv_B_e0, 68u));
    float4 p_motion = float4(
        jitter.x * (0.5f * prv_clip.x),
        jitter.y * (-0.5f * prv_clip.y),
        prv_clip.z,
        prv_clip.w
    );

    float3 w_norm = n_bone.x * cur_r0.xyz + n_bone.y * cur_r1.xyz + n_bone.z * cur_r2.xyz;
    float3 w_tang = t_bone.x * cur_r0.xyz + t_bone.y * cur_r1.xyz + t_bone.z * cur_r2.xyz;
    float3 w_bitang = cross(w_tang, w_norm) * bt_sign;

    VertOut vo;
    vo.pos  = cur_clip;
    vo.tc0  = float4(uv0, 1.0f, 1.0f);
    vo.tc1  = w_norm;
    vo.col3 = col3_val;
    vo.tc11 = cur_world.x * m_v0 + cur_world.y * m_v1 + cur_world.z * m_v2 + m_v3;
    vo.tc2  = w_tang;
    vo.tc3  = w_bitang;
    vo.tc4  = cur_world;
    vo.tc5  = ((uint(vert_col.x * 255.0f + 0.5f) & 255u) << 16u) | mat_inst;
    vo.col1 = float4(v_col1_rgb, col1_w);
    vo.tc6  = p_motion;
    verts[tid] = vo;
}
