// 910b4be059bfb28f, mesh shader (paired with pixel shader bff8660bf8e29c26).
// Exact native SM 6.6 HLSL replacement:
// - Decodes group-uniform meshlet (numVerts, numPrims) first and calls dynamic
//   SetMeshOutputCounts(valid ? numVerts : 0u, valid ? numPrims : 0u) once, returning early if !valid.
// - Hoists all group-uniform RawView/CBV/table_entry lookups and eliminates Wave64->32
//   WaveReadLaneFirst scalarization, legacy_mul/FMax/FMin NaN/zero select bloat, frac<1 guards,
//   and count_iteration counters.
// - Preserves exact 4-bone skinning (cur), wind field (1A + 1B), branch bend (full chain on 1A,
//   last-node LOD root fallback on 1B), leaf flutter, cull bitmask, and OSG1 layout.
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
    Texture1D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

Texture2D<float4> heap_tex2d(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

Texture2D<float4> heap_tex2d_title(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(word, VIEW_TITLE_LIMIT)];
    return r;
}

Texture2D<float4> heap_tex2d_nu_title(uint word) {
    Texture2D<float4> r = ResourceDescriptorHeap[NonUniformResourceIndex(min(word, VIEW_TITLE_LIMIT))];
    return r;
}

Texture3D<float4> heap_tex3d(uint word) {
    Texture3D<float4> r = ResourceDescriptorHeap[min(word, NULL_SLOT)];
    return r;
}

uint lcg_step(uint s) {
    return (s & 0xffffffu) * 12616645u + 1013904223u;
}

float box_edge_falloff(float3 uvw, float scale) {
    float3 d = abs(uvw - 0.5f);
    return saturate((max(max(d.x, d.y), d.z) - 0.5f) * scale);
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

        if (bw.z != 0.0f) {
            uint off2 = (bone_base + bi.z) * 48u;
            r0 += asfloat(raw_load4(rv_A_a0, off2 + 0u))  * bw.z;
            r1 += asfloat(raw_load4(rv_A_a0, off2 + 16u)) * bw.z;
            r2 += asfloat(raw_load4(rv_A_a0, off2 + 32u)) * bw.z;

            if (bw.w != 0.0f) {
                uint off3 = (bone_base + bi.w) * 48u;
                r0 += asfloat(raw_load4(rv_A_a0, off3 + 0u))  * bw.w;
                r1 += asfloat(raw_load4(rv_A_a0, off3 + 16u)) * bw.w;
                r2 += asfloat(raw_load4(rv_A_a0, off3 + 32u)) * bw.w;
            }
        }
    }
    return float3x4(r0, r1, r2);
}

float3 sample_wind_field(
    RawView rv_A_380,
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
    bool skip_gust_dens
) {
    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s66 = SamplerDescriptorHeap[66];

    float3 w_box = 0.0f;
    float box_dens = 0.0f;
    float box_fade = 0.0f;

    if (!skip_box1) {
        float3 c = asfloat(raw_load3(rv_A_380, 296u));
        float3 s = asfloat(raw_load3(rv_A_380, 332u));
        float inv = asfloat(raw_load1(rv_A_380, 348u));
        float3 uvw = (sample_rel - c) * s * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            box_fade = box_edge_falloff(uvw, -5.0f);
            w_box = tex_b1.SampleLevel(s64, uvw, 0.0f).xyz;
            if (!skip_gust_dens && (gust_strength > 0.0f)) {
                float dens_raw = tex_b1_dens.SampleLevel(s64, uvw, 0.0f).x;
                float p_096 = asfloat(raw_load1(rv_A_380, 96u));
                float p_372 = asfloat(raw_load1(rv_A_380, 372u));
                float thresh = clamp((2.0f - p_096) - length(w_box) / p_372, 0.0010000000474974513f, 1.0f);
                box_dens = saturate((1.0f - exp(log(1.0f - dens_raw) / thresh)) * gust_strength);
            }
        }
    } else {
        float3 c = asfloat(raw_load3(rv_A_380, 488u));
        float3 s = asfloat(raw_load3(rv_A_380, 524u));
        float inv = asfloat(raw_load1(rv_A_380, 540u));
        float3 uvw = (sample_rel - c) * s * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            box_fade = box_edge_falloff(uvw, -10.0f);
            float4 smp = tex_b2.SampleLevel(s64, uvw, 0.0f);
            w_box = smp.xyz;
            box_dens = saturate(smp.w * gust_strength);
        }
    }

    float3 w_vec = w_box;
    float edge_fade = box_fade;
    if (box_dens > 0.0f) {
        float g_scale = asfloat(raw_load1(rv_A_380, 292u));
        float3 c = asfloat(raw_load3(rv_A_380, 584u));
        float3 s = asfloat(raw_load3(rv_A_380, 620u));
        float inv = asfloat(raw_load1(rv_A_380, 636u));
        float3 uvw = (sample_rel - c) * s * inv;
        float3 s_b3 = tex_b3.SampleLevel(s64, uvw, 0.0f).xyz * g_scale;
        w_vec = lerp(w_box, s_b3, box_dens);
        edge_fade = 1.0f;
    }

    if (edge_fade < 1.0f) {
        float3 c = asfloat(raw_load3(rv_A_380, 392u));
        float3 s = asfloat(raw_load3(rv_A_380, 428u));
        float inv = asfloat(raw_load1(rv_A_380, 444u));
        float3 uvw = (sample_rel - c) * s * inv;
        float3 p_m = uvw - 0.5f;
        if (abs(p_m.x) <= 0.5f && abs(p_m.y) <= 0.5f && abs(p_m.z) <= 0.5f) {
            float3 s_b4 = tex_b4.SampleLevel(s64, uvw, 0.0f).xyz;
            float4 r160 = asfloat(raw_load4(rv_A_380, 160u));
            float2 r176 = asfloat(raw_load2(rv_A_380, 176u));
            float b4_scale = asfloat(raw_load1(rv_A_380, 288u));

            float h_t = saturate(sample_rel.z * r160.w);
            float h_g = lerp(r176.x, r176.y, h_t);
            float3 hg_s = h_g * r160.xyz;
            float3 alt_w = hg_s + b4_scale * (s_b4 - hg_s);
            w_vec = (w_vec - alt_w) * edge_fade + alt_w;
            edge_fade = box_edge_falloff(uvw, -10.0f);
        }
    }

    if (box_dens == 0.0f) {
        if ((edge_fade < 1.0f) || !skip_box1) {
            float3 r184 = asfloat(raw_load3(rv_A_380, 184u));
            float4 r200 = asfloat(raw_load4(rv_A_380, 200u));
            float2 r216 = asfloat(raw_load2(rv_A_380, 216u));
            uint num_emit = raw_load1(rv_A_380, 284u);
            float2 uv_a = (sample_rel.xy - r200.xy) * r200.z;
            float3 s_2da = tex_2da.SampleLevel(s66, uv_a, 0.0f).xyz;
            if (num_emit != 0u) {
                float2 uv_b = (sample_rel.xy - r184.xy) * r184.z;
                float3 s_2db = tex_2db.SampleLevel(s66, uv_b, 0.0f).xyz;
                float r196 = asfloat(raw_load1(rv_A_380, 196u));
                float2 adv = (s_2db.yx * 2.0f - 1.0f) * r196;
                float d2b = dot(s_2db, s_2db);
                float3 n_dir = (d2b > 0.0010000000474974513f) ? (s_2db * rsqrt(d2b)) : float3(0.0f, 0.0f, 0.0f);
                float3 emit_scale = float3(r200.w, r216.x, r216.y) * s_2da;

                float3 prev_max = 0.0f;
                float3 prev_abs_val = 0.0f;
                for (uint i = 0u; i < num_emit; ++i) {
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
                w_vec += prev_abs_val * (prev_max.x + prev_max.y + prev_max.z);
            }
        }

        if (edge_fade < 1.0f) {
            uint2 tdim;
            uint tlevels;
            tex_terrain.GetDimensions(0, tdim.x, tdim.y, tlevels);

            uint num_col = raw_load1(rv_A_380, 0u);
            float4 r160 = asfloat(raw_load4(rv_A_380, 160u));
            float2 r176 = asfloat(raw_load2(rv_A_380, 176u));
            float3 r236 = asfloat(raw_load3(rv_A_380, 236u));
            float4 r256 = asfloat(raw_load4(rv_A_380, 256u));
            float2 r272 = asfloat(raw_load2(rv_A_380, 272u));

            float2 t_uv = float2(
                (sample_rel.x - r236.x) * r256.y,
                1.0f - (sample_rel.y - r236.y) * r256.z
            );
            float4 g4 = tex_terrain.Gather(s0, t_uv);
            float fx = frac(t_uv.x * float(tdim.x) - 0.5f);
            float fy = frac(t_uv.y * float(tdim.y) - 0.5f);

            float h_t = saturate(sample_rel.z * r160.w);
            float h_g = lerp(r176.x, r176.y, h_t);
            float3 scaled_w = r160.xyz * h_g;

            float d23 = g4.z - g4.w;
            float d10 = g4.y - g4.x;
            float g_slope_u = lerp(d23, d10, fy) * r272.y;
            float g_slope_v = lerp(g4.x - g4.w, g4.y - g4.z, fx) * r272.y;
            float g_height_base = lerp(d23 * fx + g4.w, d10 * fx + g4.x, fy);
            float g_world_z = g_height_base * r256.x + r236.z;

            float n_x = (r272.x * 2.0f) * g_slope_u;
            float n_y = (r256.w * -2.0f) * g_slope_v;
            float n_z = -(r272.x * 2.0f) * (r256.w * 2.0f);
            float3 surf_n = normalize(float3(n_x, n_y, n_z));

            float3 col_acc = 0.0f;
            if (num_col != 0u) {
                float dz_c = sample_rel.z - g_world_z;
                float dz_neg = g_world_z - sample_rel.z;
                for (uint ci = 0u; ci < num_col; ++ci) {
                    uint cb = ci * 144u;
                    float3 c0 = asfloat(raw_load3(rv_A_a60, cb + 0u));
                    float4 c24 = asfloat(raw_load4(rv_A_a60, cb + 24u));
                    float c128 = asfloat(raw_load1(rv_A_a60, cb + 128u));
                    float c132 = asfloat(raw_load1(rv_A_a60, cb + 132u));
                    uint2 c136 = raw_load2(rv_A_a60, cb + 136u);

                    float2 uv_c = float2((sample_rel.x - c0.x) * c24.x, 1.0f - (sample_rel.y - c0.y) * c24.y);
                    float3 c_smp = heap_tex2d_title(c136.y).SampleLevel(s64, uv_c, c132 * (sample_rel.z - c0.z)).xyz;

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
                        float l2 = dot(v_dir.xy, v_dir.xy);
                        v_dir.xy = (l2 > 0.0001f) ? (v_dir.xy * rsqrt(l2)) : float2(0.0f, 0.0f);
                    } else if (c136.x == 2u) {
                        float l2 = dot(v_dir, v_dir);
                        v_dir = (l2 > 0.0001f) ? (v_dir * rsqrt(l2)) : float3(0.0f, 0.0f, 0.0f);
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
            float3 cw_proj = cw - surf_n * dot(surf_n, cw);
            float cp_len2 = dot(cw_proj, cw_proj);
            float3 cw_final = (cp_len2 > 0.0010000000474974513f) ? ((cw_proj * rsqrt(cp_len2)) * length(cw)) : float3(0.0f, 0.0f, 0.0f);

            float3 r224 = asfloat(raw_load3(rv_A_380, 224u));
            float hm = saturate(((sample_rel.z - g_world_z) + r224.x) * r224.y) * r224.z;
            float3 blended_w = cw + (cw_final - cw) * hm;
            w_vec = lerp(blended_w, w_vec, edge_fade);
        }
    }

    return w_vec;
}

float3 eval_branch_root(
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint r_w0,
    uint4 r_w12,
    float4 r_w28,
    float3 r_44,
    float root_h,
    float time_cyc,
    float3 w_n,
    float w_len,
    uint p_acc,
    uint root_node_idx,
    float pa0_f,
    float pa1_f,
    float r_amp_mul,
    float rw,
    float3 col0,
    float3 col1,
    float3 col2,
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
    uint x_tr0 = tr0 ^ (tr0 >> 12u);
    uint x_tr1 = (tr1 & 0xffffffu) ^ (tr1 >> 12u);

    uint ca0 = lcg_step(x_tr0);
    uint ca1 = lcg_step(ca0);
    uint cb0 = ((ca1 & 0xffffffu) * (ca0 & 0xffffffu)) + ca0;
    uint cb1 = ((cb0 & 0xffffffu) * (ca1 & 0xffffffu)) + ca1;
    uint cxb0 = cb0 ^ (cb0 >> 12u);
    uint cxb1 = cb1 ^ (cb1 >> 12u);
    uint cr0 = ((cxb1 & 0xffffffu) * (cxb0 & 0xffffffu)) + cxb0;
    uint cr1 = ((cr0 & 0xffffffu) * (cxb1 & 0xffffffu)) + cxb1;
    uint cr0_x = (cr0 & 0xffffffu) ^ (cr0 >> 12u);
    uint cr1_x = (cr1 & 0xffffffu) ^ (cr1 >> 12u);
    float2 r_dir = normalize(float2(
        float(cr1_x) * 1.1920928955078125e-07f - 1.0f,
        float(cr0_x) * 1.1920928955078125e-07f - 1.0f
    ));

    float2 r_uv_base = float2(
        (float(x_tr0 & 0xffffffu) + pa0_f) * 5.9604644775390625e-08f,
        (float(x_tr1) + pa1_f) * 5.9604644775390625e-08f
    );
    float tf0 = f16tof32(r_w12.z & 0xffffu) * 0.0099999997764825821f * time_cyc;
    float tf1 = f16tof32(r_w12.z >> 16u) * 0.0099999997764825821f * time_cyc;
    float2 rn0 = tex_f00.SampleLevel(s67, r_uv_base + tf0 * r_dir, 0.0f).xy * 2.0f - 1.0f;
    float2 rn1 = tex_f00.SampleLevel(s67, r_uv_base + tf1 * r_dir, 0.0f).xy * 2.0f - 1.0f;

    float t_min_r = f16tof32(r_w12.y & 0xffffu);
    float t_max_r = f16tof32(r_w12.y >> 16u);
    float rc_x = saturate((w_len - t_min_r) / (t_max_r - t_min_r));
    float rc_v = tex_b120.SampleLevel(s65, rc_x, 0.0f).x;
    float r_amp_base = f16tof32(r_w12.x >> 16u) * r_amp_mul * rc_v;
    float r_amp_sec = lerp(f16tof32(r_w12.w & 0xffffu), f16tof32(r_w12.w >> 16u), rc_v) * r_amp_base;

    float3 m28 = r_w28.yzw;
    float bx = dot(m28, col0);
    float by = dot(m28, col1);
    float bz = dot(m28, col2);

    float ax = dot(r_44, col0);
    float ay = dot(r_44, col1);
    float az = dot(r_44, col2);

    float cx = ax * by - az * bz;
    float cy = ay * bz - ax * bx;
    float cz = az * bx - ay * by;

    float f_0 = (bx * w_n.x + by * w_n.y + bz * w_n.z) * (r_amp_base * r_w28.x)
              + lerp(rn0.x, rn1.x, r_amp_base) * r_amp_sec;
    float f_1 = (ax * w_n.x + ay * w_n.y + az * w_n.z) * (r_amp_base * r_w28.x)
              + lerp(rn0.y, rn1.y, r_amp_base) * r_amp_sec;

    uint r_lut_i = ((r_w0 >> 6u) & 28u) >> 2u;
    float rk0 = asfloat(CODE_LUT[r_lut_i]);
    float rk1 = asfloat(CODE_LUT[r_lut_i + 8u]);
    float rk2 = asfloat(CODE_LUT[r_lut_i + 16u]);
    float rk3 = asfloat(CODE_LUT[r_lut_i + 24u]);
    float rh2 = root_h * root_h;
    float r_b_len = rk1 * (rh2 * rh2) + rk0 * rh2;
    float r_scale = max(f16tof32(r_w0 >> 16u), 9.9999997473787516e-05f);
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
    float rt_x = rd1 * cx - rb1 * ax;
    float rt_y = rd1 * cy - rb1 * ay;
    float rt_z = rd1 * cz - rb1 * az;

    return float3(
        (-rt_x * rrs1 - rp_x) * rw + d_acc.x,
        (-rt_y * rrs1 - rp_y) * rw + d_acc.y,
        (-rt_z * rrs1 - rp_z) * rw + d_acc.z
    );
}

struct BranchOut {
    float3 disp;
    float3 w_loc_raw;
    float  u0_f;
    float  u1_f;
    float  u2_f;
};

BranchOut eval_branch_bend(
    float3 w_world,
    RawView rv_B_0,
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint root_node_idx,
    uint inst_seed,
    float3 local_pos,
    float3 inst_r0,
    float3 inst_r1,
    float3 inst_r2,
    float lod_blend,
    float dens_fallback,
    float time_cyc
) {
    float3 w_loc_raw = float3(
        dot(w_world, inst_r0),
        dot(w_world, inst_r1),
        dot(w_world, inst_r2)
    );

    uint ps0 = lcg_step(inst_seed);
    uint ps1 = ((ps0 & 0xffffffu) * 12616645u) + 1289706101u;
    uint ps2 = lcg_step(ps0);
    uint ps3 = lcg_step(ps1);
    uint m0 = ((ps2 & 0xffffffu) * (ps3 & 0xffffffu)) + ps0;
    uint m1 = ((m0 & 0xffffffu) * (ps3 & 0xffffffu)) + ps2;
    uint m2 = ((m0 & 0xffffffu) * (m1 & 0xffffffu)) + ps3;
    uint x0 = m0 ^ (m0 >> 12u);
    uint x1 = m1 ^ (m1 >> 12u);
    uint x2 = m2 ^ (m2 >> 12u);
    uint q0 = ((x1 & 0xffffffu) * (x2 & 0xffffffu)) + x0;
    uint q1 = ((q0 & 0xffffffu) * (x2 & 0xffffffu)) + x1;
    uint q2 = ((q0 & 0xffffffu) * (q1 & 0xffffffu)) + x2;
    uint pa0 = q0 & 0xffffffu;
    uint pa1 = q1 & 0xffffffu;
    uint pa2 = q2 & 0xffffffu;
    float pa0_f = float(pa0);
    float pa1_f = float(pa1);
    float u0_f = pa0_f * 5.9604644775390625e-08f;
    float u1_f = pa1_f * 5.9604644775390625e-08f;
    float u2_f = float(pa2) * 5.9604644775390625e-08f;

    uint r_off = root_node_idx * 80u;
    uint  r_w0  = raw_load1(rv_B_0, r_off + 0u);
    uint4 r_w12 = raw_load4(rv_B_0, r_off + 12u);
    float4 r_w28 = asfloat(raw_load4(rv_B_0, r_off + 28u));
    float3 r_44 = asfloat(raw_load3(rv_B_0, r_off + 44u));
    float3 r_56 = asfloat(raw_load3(rv_B_0, r_off + 56u));
    float3 r_68 = asfloat(raw_load3(rv_B_0, r_off + 68u));

    float root_h = saturate(dot(local_pos - r_56, r_68));
    uint depth = r_w0 & 0xffu;

    float wlen2 = dot(w_loc_raw, w_loc_raw);
    float w_len = sqrt(wlen2);
    float w_rlen = rsqrt(wlen2);
    float3 w_n = (w_len > 9.9999997473787516e-05f) ? (w_loc_raw * w_rlen) : float3(0.0f, 0.0f, 0.0f);

    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s67 = SamplerDescriptorHeap[67];

    float3 d_acc = 0.0f;
    float m00 = 1.0f, m01 = 0.0f, m02 = 0.0f;
    float m10 = 0.0f, m11 = 1.0f, m12 = 0.0f;
    float m20 = 0.0f, m21 = 0.0f, m22 = 1.0f;
    uint p_acc = (depth > 0u) ? asuint(u2_f) : 0u;

    if (depth > 0u) {
        uint2 chains = raw_load2(rv_B_0, r_off + 4u);
        uint chain = chains.x;
        float r_seg_s = f16tof32(r_w12.x & 0xffffu);

        for (uint step = 0u; step < depth; ++step) {
            uint n_idx = chain & 0xffu;
            uint n_off = n_idx * 80u;
            uint   n_w0  = raw_load1(rv_B_0, n_off + 0u);
            uint4  n_w12 = raw_load4(rv_B_0, n_off + 12u);
            float4 n_w28 = asfloat(raw_load4(rv_B_0, n_off + 28u));
            float3 n_44  = asfloat(raw_load3(rv_B_0, n_off + 44u));

            uint next_chain = ((step + 1u) == 4u) ? chains.y : (chain >> 8u);
            float seg_s = r_seg_s;
            if (step + 1u < depth) {
                uint nxt_w12 = raw_load1(rv_B_0, (next_chain & 0xffu) * 80u + 12u);
                seg_s = f16tof32(nxt_w12 & 0xffffu);
            }

            float n_scale = max(f16tof32(n_w0 >> 16u), 9.9999997473787516e-05f);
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
            uint np0_x = np0 ^ (np0 >> 12u);
            uint np1_x = (np1 & 0xffffffu) ^ (np1 >> 12u);

            uint a0 = lcg_step(np0_x);
            uint a1 = lcg_step(a0);
            uint b0 = ((a1 & 0xffffffu) * (a0 & 0xffffffu)) + a0;
            uint b1 = ((b0 & 0xffffffu) * (a1 & 0xffffffu)) + a1;
            uint xb0 = b0 ^ (b0 >> 12u);
            uint xb1 = b1 ^ (b1 >> 12u);
            uint r0 = ((xb0 & 0xffffffu) * (xb1 & 0xffffffu)) + xb0;
            uint r1 = ((r0 & 0xffffffu) * (xb1 & 0xffffffu)) + xb1;
            uint r0_x = r0 ^ (r0 >> 12u);
            uint r1_x = (r1 & 0xffffffu) ^ (r1 >> 12u);
            float2 rnd_dir = normalize(float2(
                float(r0_x & 0xffffffu) * 1.1920928955078125e-07f - 1.0f,
                float(r1_x) * 1.1920928955078125e-07f - 1.0f
            ));

            float2 uv_base = float2(
                (float(np0_x & 0xffffffu) + pa0_f) * 5.9604644775390625e-08f,
                (float(np1_x) + pa1_f) * 5.9604644775390625e-08f
            );
            float f0 = f16tof32(n_w12.z & 0xffffu) * 0.0099999997764825821f * time_cyc;
            float f1 = f16tof32(n_w12.z >> 16u) * 0.0099999997764825821f * time_cyc;
            float2 n0 = tex_f00.SampleLevel(s67, uv_base + f0 * rnd_dir, 0.0f).xy * 2.0f - 1.0f;
            float2 n1 = tex_f00.SampleLevel(s67, uv_base + f1 * rnd_dir, 0.0f).xy * 2.0f - 1.0f;

            float3 ax28 = n_w28.yzw;
            float3 m_b = float3(
                ax28.x * m00 + ax28.y * m10 + ax28.z * m20,
                ax28.x * m01 + ax28.y * m11 + ax28.z * m21,
                ax28.x * m02 + ax28.y * m12 + ax28.z * m22
            );
            float3 m_a = float3(
                n_44.x * m00 + n_44.y * m10 + n_44.z * m22,
                n_44.x * m01 + n_44.y * m11 + n_44.z * m21,
                n_44.x * m02 + n_44.y * m12 + n_44.z * m20
            );
            float3 c = cross(m_a, m_b);

            float dw0 = dot(m_b, w_n) * (g_amp * n_w28.x) + lerp(n0.x, n1.x, g_amp) * sec_amp;
            float dw1 = dot(m_a, w_n) * (g_amp * n_w28.x) + lerp(n0.y, n1.y, g_amp) * sec_amp;

            float s2 = seg_s * seg_s;
            float b_len = k1 * (s2 * s2) + k0 * s2;
            float amp0 = seg_len_f * dw0;
            float amp1 = seg_len_f * dw1;
            float b0_len = b_len * dw0;
            float b1_len = b_len * dw1;

            float sq0 = amp0 * amp0 + 1.0f;
            float rsq0 = rsqrt(sq0);
            float disp0 = (abs(amp0) > 0.0010000000474974513f) ? ((b0_len / amp0) * (sqrt(sq0) - 1.0f)) : 0.0f;
            float3 p_v = (disp0 * c - b0_len * m_b) * rsq0;

            float sq1 = amp1 * amp1 + 1.0f;
            float rsq1 = rsqrt(sq1);
            float disp1 = (abs(amp1) > 0.0010000000474974513f) ? ((b1_len / amp1) * (sqrt(sq1) - 1.0f)) : 0.0f;
            float3 t_v = disp1 * c - b1_len * m_a;

            d_acc += -t_v * rsq1 - p_v;

            if (step + 1u < depth) {
                float3 vx_n = normalize(m_b - amp0 * c);
                float3 vy_n = normalize(m_a - amp1 * c);
                float3 vz_n = normalize(c + amp0 * m_b + amp1 * m_a);
                m00 = vx_n.z; m01 = vx_n.y; m02 = vx_n.x;
                m10 = vy_n.z; m11 = vy_n.y; m12 = vy_n.x;
                m20 = vz_n.z; m21 = vz_n.y; m22 = vz_n.x;
                p_acc = r0_x;
            }
            chain = next_chain;
        }
    }

    float rw = (depth == 0u) ? dens_fallback : 1.0f;
    BranchOut bo;
    bo.disp = eval_branch_root(
        tex_b120, tex_f00, r_w0, r_w12, r_w28, r_44, root_h, time_cyc,
        w_n, w_len, p_acc, root_node_idx, pa0_f, pa1_f, lod_blend, rw,
        float3(m00, m10, m20), float3(m01, m11, m21), float3(m02, m12, m22), d_acc
    );
    bo.w_loc_raw = w_loc_raw;
    bo.u0_f = u0_f;
    bo.u1_f = u1_f;
    bo.u2_f = u2_f;
    return bo;
}

float3 eval_branch_lod_root(
    float3 w_world,
    RawView rv_B_0,
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint last_node_idx,
    float3 local_pos,
    float3 inst_r0,
    float3 inst_r1,
    float3 inst_r2,
    float u2_f,
    float time_cyc
) {
    float3 w_loc_raw = float3(
        dot(w_world, inst_r0),
        dot(w_world, inst_r1),
        dot(w_world, inst_r2)
    );
    float wlen2 = dot(w_loc_raw, w_loc_raw);
    float w_len = sqrt(wlen2);
    float w_rlen = rsqrt(wlen2);
    float3 w_n = (w_len > 9.9999997473787516e-05f) ? (w_loc_raw * w_rlen) : float3(0.0f, 0.0f, 0.0f);

    uint r_off = last_node_idx * 80u;
    uint   r_w0  = raw_load1(rv_B_0, r_off + 0u);
    uint4  r_w12 = raw_load4(rv_B_0, r_off + 12u);
    float4 r_w28 = asfloat(raw_load4(rv_B_0, r_off + 28u));
    float3 r_44  = asfloat(raw_load3(rv_B_0, r_off + 44u));
    float3 r_56  = asfloat(raw_load3(rv_B_0, r_off + 56u));
    float3 r_68  = asfloat(raw_load3(rv_B_0, r_off + 68u));

    float root_h = saturate(dot(local_pos - r_56, r_68));

    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s67 = SamplerDescriptorHeap[67];

    uint t_s0 = lcg_step(asuint(u2_f) + last_node_idx);
    uint t_s1 = lcg_step(t_s0);
    uint tb0 = ((t_s1 & 0xffffffu) * (t_s0 & 0xffffffu)) + t_s0;
    uint tb1 = ((tb0 & 0xffffffu) * (t_s1 & 0xffffffu)) + t_s1;
    uint txb0 = tb0 ^ (tb0 >> 12u);
    uint txb1 = tb1 ^ (tb1 >> 12u);
    uint tr0 = ((txb1 & 0xffffffu) * (txb0 & 0xffffffu)) + txb0;
    uint tr1 = ((tr0 & 0xffffffu) * (txb1 & 0xffffffu)) + txb1;
    uint x_tr0 = tr0 ^ (tr0 >> 12u);
    uint x_tr1 = (tr1 & 0xffffffu) ^ (tr1 >> 12u);

    uint ca0 = lcg_step(x_tr0);
    uint ca1 = lcg_step(ca0);
    uint cb0 = ((ca1 & 0xffffffu) * (ca0 & 0xffffffu)) + ca0;
    uint cb1 = ((cb0 & 0xffffffu) * (ca1 & 0xffffffu)) + ca1;
    uint cxb0 = cb0 ^ (cb0 >> 12u);
    uint cxb1 = cb1 ^ (cb1 >> 12u);
    uint cr0 = ((cxb1 & 0xffffffu) * (cxb0 & 0xffffffu)) + cxb0;
    uint cr1 = ((cr0 & 0xffffffu) * (cxb1 & 0xffffffu)) + cxb1;
    uint cr0_x = (cr0 & 0xffffffu) ^ (cr0 >> 12u);
    uint cr1_x = (cr1 & 0xffffffu) ^ (cr1 >> 12u);
    float2 r_dir = normalize(float2(
        float(cr1_x) * 1.1920928955078125e-07f - 1.0f,
        float(cr0_x) * 1.1920928955078125e-07f - 1.0f
    ));

    float2 r_uv_base = float2(
        float(x_tr0 & 0xffffffu) * 5.9604644775390625e-08f,
        float(x_tr1) * 5.9604644775390625e-08f
    );
    float tf0 = f16tof32(r_w12.z & 0xffffu) * 0.0099999997764825821f * time_cyc;
    float tf1 = f16tof32(r_w12.z >> 16u) * 0.0099999997764825821f * time_cyc;
    float2 rn0 = tex_f00.SampleLevel(s67, r_uv_base + tf0 * r_dir, 0.0f).xy * 2.0f - 1.0f;
    float2 rn1 = tex_f00.SampleLevel(s67, r_uv_base + tf1 * r_dir, 0.0f).xy * 2.0f - 1.0f;

    float t_min_r = f16tof32(r_w12.y & 0xffffu);
    float t_max_r = f16tof32(r_w12.y >> 16u);
    float rc_x = saturate((w_len - t_min_r) / (t_max_r - t_min_r));
    float rc_v = tex_b120.SampleLevel(s65, rc_x, 0.0f).x;
    float r_amp_base = f16tof32(r_w12.x >> 16u) * rc_v;
    float r_amp_sec = lerp(f16tof32(r_w12.w & 0xffffu), f16tof32(r_w12.w >> 16u), rc_v) * r_amp_base;

    float3 b = r_w28.yzw;
    float3 a = r_44;
    float3 c = cross(b, a);

    float f_0 = dot(b, w_n) * (r_amp_base * r_w28.x) + lerp(rn0.x, rn1.x, r_amp_base) * r_amp_sec;
    float f_1 = dot(a, w_n) * (r_amp_base * r_w28.x) + lerp(rn0.y, rn1.y, r_amp_base) * r_amp_sec;

    uint r_lut_i = ((r_w0 >> 6u) & 28u) >> 2u;
    float rk0 = asfloat(CODE_LUT[r_lut_i]);
    float rk1 = asfloat(CODE_LUT[r_lut_i + 8u]);
    float rk2 = asfloat(CODE_LUT[r_lut_i + 16u]);
    float rk3 = asfloat(CODE_LUT[r_lut_i + 24u]);
    float rh2 = root_h * root_h;
    float r_b_len = rk1 * (rh2 * rh2) + rk0 * rh2;
    float r_scale = max(f16tof32(r_w0 >> 16u), 9.9999997473787516e-05f);
    float r_a_len = (rh2 * rk3 + rk2) * root_h / r_scale;

    float ra0 = r_a_len * f_0;
    float ra1 = r_a_len * f_1;
    float rb0 = r_b_len * f_0;
    float rb1 = r_b_len * f_1;

    float rs0 = ra0 * ra0 + 1.0f;
    float rrs0 = rsqrt(rs0);
    float rd0 = (abs(ra0) > 0.0010000000474974513f) ? ((rb0 / ra0) * (sqrt(rs0) - 1.0f)) : 0.0f;
    float3 rp = (rd0 * c - rb0 * b) * rrs0;

    float rs1 = ra1 * ra1 + 1.0f;
    float rrs1 = rsqrt(rs1);
    float rd1 = (abs(ra1) > 0.0010000000474974513f) ? ((rb1 / ra1) * (sqrt(rs1) - 1.0f)) : 0.0f;
    float3 rt = rd1 * c - rb1 * a;

    return -rt * rrs1 - rp;
}

float3 eval_flutter(
    Texture1D<float4> tex_b120,
    Texture2D<float4> tex_f00,
    uint u0_bits,
    uint u1_bits,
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
    uint s0 = lcg_step(u0_bits);
    uint s1 = lcg_step(u1_bits);
    uint s2 = lcg_step(col_y_bits);
    uint m0 = ((s1 & 0xffffffu) * (s2 & 0xffffffu)) + s0;
    uint m1 = ((m0 & 0xffffffu) * (s2 & 0xffffffu)) + s1;
    uint m2 = ((m0 & 0xffffffu) * (m1 & 0xffffffu)) + s2;
    uint x0 = m0 ^ (m0 >> 12u);
    uint x1 = m1 ^ (m1 >> 12u);
    uint x2 = m2 ^ (m2 >> 12u);
    uint q0 = ((x1 & 0xffffffu) * (x2 & 0xffffffu)) + x0;
    uint q1 = ((q0 & 0xffffffu) * (x2 & 0xffffffu)) + x1;
    uint q2 = ((q0 & 0xffffffu) * (q1 & 0xffffffu)) + x2;
    uint o0 = lcg_step(q0);
    uint o1 = lcg_step(q1);
    uint o2 = lcg_step(q2);
    uint n0 = ((o1 & 0xffffffu) * (o2 & 0xffffffu)) + o0;
    uint n1 = ((n0 & 0xffffffu) * (o2 & 0xffffffu)) + o1;
    uint n2 = ((n0 & 0xffffffu) * (n1 & 0xffffffu)) + o2;
    uint nx0 = n0 ^ (n0 >> 12u);
    uint nx1 = n1 ^ (n1 >> 12u);
    uint nx2 = n2 ^ (n2 >> 12u);
    uint k0 = ((nx1 & 0xffffffu) * (nx2 & 0xffffffu)) + nx0;
    uint k1 = ((k0 & 0xffffffu) * (nx2 & 0xffffffu)) + nx1;
    uint kx0 = k0 & 0xffffffu;
    uint kx1 = k1 & 0xffffffu;

    float2 f_dir = normalize(float2(
        float(kx0) * 1.1920928955078125e-07f - 1.0f,
        float(kx1) * 1.1920928955078125e-07f - 1.0f
    ));

    float2 uv0_b = float2(
        float(m0 & 0xffffffu) * 5.9604644775390625e-08f,
        float(m1 & 0xffffffu) * 5.9604644775390625e-08f
    );
    float f_t0 = (c_r80.z * 0.0099999997764825821f) * f_cyc;
    float f_t1 = (c_r80.w * 0.0099999997764825821f) * f_cyc;

    float3 s_a = tex_f00.SampleLevel(s67, uv0_b + f_dir * f_t0, 0.0f).xyz;
    float3 s_b = tex_f00.SampleLevel(s67, uv0_b + f_dir * f_t1, 0.0f).xyz;
    float3 sa_n = s_a * 2.0f - 1.0f;

    float f_wlen = length(w_loc_raw);
    float fc_x = saturate((f_wlen - c_r80.x) / (c_r80.y - c_r80.x));
    float fc_v = tex_b120.SampleLevel(s65, fc_x, 0.0f).y;
    float f_mix = saturate(fc_v * lod_blend);
    float3 s_lerp = sa_n + ((s_b - s_a) * 2.0f) * f_mix;

    float3 f_amp = s_lerp * (col_z * 0.0099999997764825821f);
    float3 d = float3(
        f_amp.y * lerp(c_r96.z,  c_r96.w,  f_mix),
        f_amp.x * lerp(c_r96.x,  c_r96.y,  f_mix),
        f_amp.z * lerp(c_r112.x, c_r112.y, f_mix)
    );

    return d.x * bt_col + d.y * t_col + d.z * n_col + base_disp;
}

struct VertOut {
    noperspective float4 pos : SV_Position;
    linear        float3 tc0 : TEXCOORD0;
    linear        float2 tc1 : TEXCOORD1;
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

    RawView rv_B_80 = make_raw(table_entry(tbl_B, 0x80u));
    uint2 hdr = raw_load2(rv_B_80, 0u);
    uint mh0 = hdr.x;
    uint mh1 = hdr.y;
    uint meshlets_per_inst = mh0 & 131071u;
    uint pack_shift = flags >> 29u;

    uint numVerts, numPrims;
    uint m_verts = 0u, m_prims = 0u;
    uint base_work = gid;
    if (pack_shift == 0u) {
        uint local_meshlet_u = gid % meshlets_per_inst;
        uint m0_u = raw_load1(rv_B_80, (local_meshlet_u << 4u) + 12u);
        numVerts = (m0_u & 127u) + 1u;
        numPrims = ((m0_u >> 7u) & 127u) + 1u;
    } else {
        uint m0_first = raw_load1(rv_B_80, 12u);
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

    uint2 m_hdr = raw_load2(rv_B_80, (local_meshlet << 4u) + 12u);
    uint m0 = m_hdr.x;
    uint m1 = m_hdr.y;
    uint prim_word_base = ((m0 << 1u) & 65536u) | (m1 >> 16u);
    uint vert_word_base = ((m0 << 2u) & 65536u) | (m1 & 65535u);

    if (tid < numPrims) {
        uint local_p = (pack_shift == 0u) ? tid : (tid - sub_p * m_prims);
        uint base_v  = (pack_shift == 0u) ? 0u  : (sub_p * m_verts);
        uint pword = raw_load1(rv_B_80, meshlet_byte_base + ((prim_word_base + local_p) << 2u));
        uint i0 = (pword & 127u) + base_v;
        uint i1 = ((pword >> 7u) & 127u) + base_v;
        uint i2 = ((pword >> 14u) & 127u) + base_v;
        bool tri_ok = (i0 < numVerts) && (i1 < numVerts) && (i2 < numVerts);
        tris[tid] = tri_ok ? uint3(i0, i1, i2) : uint3(0u, 0u, 0u);
    }

    if (tid >= numVerts) return;

    uint local_v = (pack_shift == 0u) ? tid : (tid - sub_v * m_verts);

    // Group-uniform resource views and constants
    RawView rv_B_40  = make_raw(table_entry(tbl_B, 0x40u));
    RawView rv_A_b20 = make_raw(table_entry(tbl_A, 0xb20u));
    RawView rv_B_160 = make_cbv(table_entry(tbl_B, 0x160u));
    RawView rv_B_180 = make_cbv(table_entry(tbl_B, 0x180u));
    RawView rv_B_60  = make_raw(table_entry(tbl_B, 0x60u));
    RawView rv_B_e0  = make_raw(table_entry(tbl_B, 0xe0u));
    RawView rv_B_c0  = make_raw(table_entry(tbl_B, 0xc0u));
    RawView rv_B_20  = make_raw(table_entry(tbl_B, 0x20u));
    RawView rv_A_a0  = make_raw(table_entry(tbl_A, 0xa0u));
    RawView rv_A_320 = make_raw(table_entry(tbl_A, 0x320u));
    RawView rv_A_640 = make_raw(table_entry(tbl_A, 0x640u));
    RawView rv_B_100 = make_raw(table_entry(tbl_B, 0x100u));

    uint model_idx = raw_load1(rv_B_40, 20u);
    uint inst_attr_idx = raw_load1(rv_A_b20, model_idx * 48u + 36u) & 65535u;
    uint inst_flag_b0 = raw_load1(rv_B_40, 36u);
    uint fallback_bone = raw_load1(rv_B_20, 48u);

    uint4  r3_0   = root3.Load4(0u);
    uint3  r3_24  = root3.Load3(24u);
    float4 r3_96  = asfloat(root3.Load4(96u));
    float4 r3_112 = asfloat(root3.Load4(112u));
    uint   swz    = asuint(r3_96.w);

    uint4  cam_data   = cbv_load4(rv_B_180, 208u);
    float3 cam_pos    = asfloat(cam_data.xyz);
    float  cam_cx     = float(int(cam_data.w << 16u) >> 16);
    float  cam_cy     = float(int(cam_data.w) >> 16);
    float3 shadow_cam = asfloat(cbv_load4(rv_B_160, 400u).xyz);
    float  cb_416_y   = asfloat(cbv_load4(rv_B_160, 416u).y);
    float4 vp0        = asfloat(cbv_load4(rv_B_160, 464u));
    float4 vp1        = asfloat(cbv_load4(rv_B_160, 480u));
    float4 vp2        = asfloat(cbv_load4(rv_B_160, 496u));
    float4 vp3        = asfloat(cbv_load4(rv_B_160, 512u));

    float  tblB40_0   = asfloat(raw_load1(rv_B_40, 0u));
    float  attr_2032  = asfloat(raw_load1(rv_A_640, 2032u));
    uint   attr_off   = inst_attr_idx * 76u;
    uint3  a320_52    = raw_load3(rv_A_320, attr_off + 52u);
    bool   attr_wind_ok = (raw_load1(rv_A_320, attr_off + 72u) & 1u) == 0u;

    // Vertex index and attribute decode
    uint v_idx_byte = meshlet_byte_base + (mh1 << 2u) + (vert_word_base << 1u) + (local_v << 1u);
    uint vi_word = raw_load1(rv_B_80, v_idx_byte & 0xfffffffcu);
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
    ) * 0.0039215688593685627f;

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
        float nx = float(nt_raw & 255u) * 0.0078431377187371254f - 1.0f;
        float ny = float((nt_raw >> 8u) & 255u) * 0.0078431377187371254f - 1.0f;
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
        float ux = float(nt_raw & 1023u) * 0.0019550342112779617f - 1.0f;
        float uy = float((nt_raw >> 10u) & 1023u) * 0.0019550342112779617f - 1.0f;
        float uz = (1.0f - abs(ux)) - abs(uy);
        float3 n_un = float3(ux, uy, uz);
        float n_l2 = dot(n_un, n_un);
        float n_inv = rsqrt(n_l2);
        n_local = n_un * n_inv;

        float ang = frac(float((nt_raw >> 20u) & 1023u) * 0.00097751710563898085f + n_local.z * 0.15915493667125702f) * 6.2831854820251465f;
        float s_a, c_a;
        sincos(ang, s_a, c_a);
        float t_c = 1.0f / (n_local.z * n_l2 + n_inv);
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

    // Vertex color (r = branch root node idx, g = flutter seed, b = flutter weight)
    uint col_addr = attr_addr(r3_0.y, v_idx);
    float3 vert_col;
    if ((r3_0.y & 15u) != 6u) {
        uint c_raw = root3.Load(col_addr);
        vert_col = float3(c_raw & 255u, (c_raw >> 8u) & 255u, (c_raw >> 16u) & 255u) * 0.0039215688593685627f;
    } else {
        vert_col = asfloat(root3.Load3(col_addr));
    }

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

    // Instance info & skinning matrix
    uint mat_inst = raw_load1(rv_B_e0, inst_id * 4u) & 65535u;
    uint cur_bone_raw = raw_load1(rv_B_c0, inst_id * 4u);
    uint cur_bone_base = ((cur_bone_raw == 0xffffffffu) ? fallback_bone : cur_bone_raw) + (model_idx & 4095u);

    float3x4 cur_bm = load_bone_matrix(rv_A_a0, cur_bone_base, b_idx, b_w);
    float3 cur_p = float3(
        dot(cur_bm[0].xyz, local_pos) + cur_bm[0].w,
        dot(cur_bm[1].xyz, local_pos) + cur_bm[1].w,
        dot(cur_bm[2].xyz, local_pos) + cur_bm[2].w
    );
    float3 n_bone = float3(
        dot(cur_bm[0].xyz, n_local),
        dot(cur_bm[1].xyz, n_local),
        dot(cur_bm[2].xyz, n_local)
    );
    float3 bt_local = cross(t_local, n_bone) * bt_sign;

    // Instance transform & camera-relative base
    uint m_off = mat_inst * 64u;
    float4 cur_r0  = asfloat(raw_load4(rv_B_60, m_off + 0u));
    float4 cur_r1  = asfloat(raw_load4(rv_B_60, m_off + 16u));
    float4 cur_r2  = asfloat(raw_load4(rv_B_60, m_off + 32u));
    uint   cur_w60 = raw_load1(rv_B_60, m_off + 60u);

    float tr_c0 = trunc(cur_r0.w * 0.03125f);
    float tr_c1 = trunc(cur_r1.w * 0.03125f);
    float3 cur_w_base = float3(
        (tr_c0 - cam_cx) * 32.0f + ((cur_r0.w - cam_pos.x) - tr_c0 * 32.0f),
        (tr_c1 - cam_cy) * 32.0f + ((cur_r1.w - cam_pos.y) - tr_c1 * 32.0f),
        cur_r2.w - cam_pos.z
    );

    float cur_w60_z = float((cur_w60 >> 16u) & 255u) * 0.0039215688593685627f;
    float cur_w60_w = float(cur_w60 >> 24u) * 0.0039215688593685627f;

    uint inst_seed = asuint(cur_w60_w);
    if (inst_flag_b0 == 0u) {
        uint2 r40 = raw_load2(rv_B_40, 40u);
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

    bool skip_wind_flag = (cb_416_y < 0.0f) || (tblB40_0 != 0.0f) || ((inst_flag_b0 != 0u) && (cur_w60_z != 0.0f));
    bool run_wind = !skip_wind_flag && attr_wind_ok;

    float3 cur_disp = 0.0f;
    if (run_wind) {
        float a_scale = asfloat(a320_52.x);
        float a_lod_scale = asfloat(a320_52.z);
        float cur_max_dist = attr_2032 * a_scale;

        RawView rv_C_0   = make_cbv(table_entry(tbl_C, 0u));
        float  c64_z = asfloat(cbv_load4(rv_C_0, 64u).z);
        float4 c80   = asfloat(cbv_load4(rv_C_0, 80u));
        float4 c96   = asfloat(cbv_load4(rv_C_0, 96u));
        float3 c112  = asfloat(cbv_load4(rv_C_0, 112u).xyz);

        RawView rv_B_0   = make_raw(table_entry(tbl_B, 0u));
        RawView rv_B_a0  = make_raw(table_entry(tbl_B, 0xa0u));
        RawView rv_A_940 = make_raw(table_entry(tbl_A, 0x940u));
        RawView rv_A_380 = make_raw(table_entry(tbl_A, 0x380u));
        RawView rv_A_400 = make_raw(table_entry(tbl_A, 0x400u));
        RawView rv_A_a60 = make_raw(table_entry(tbl_A, 0xa60u));
        RawView rv_A_6e0 = make_raw(table_entry(tbl_A, 0x6e0u));

        Texture1D<float4> tex_b120    = heap_tex1d(table_entry(tbl_B, 0x140u));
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

        float3 r192  = asfloat(cbv_load4(rv_B_180, 192u).xyz);
        float2 g_org = asfloat(raw_load2(rv_A_940, 0u));
        float3 r84   = asfloat(raw_load3(rv_B_a0, 84u));
        float  time_cyc = asfloat(raw_load1(rv_A_6e0, 1544u)) * 0.15915493667125702f;

        uint b0_dim;
        rv_B_0.buf.GetDimensions(b0_dim);
        uint last_node_idx = ((max(b0_dim, rv_B_0.base) - rv_B_0.base) / 80u) - 1u;
        uint b0_w0 = raw_load1(rv_B_0, last_node_idx * 80u);
        float b0_scale = f16tof32(b0_w0 >> 16u);
        SamplerState s65 = SamplerDescriptorHeap[65];

        float2 gc_uv = ((cur_w_base.xy - r192.xy) - g_org) * 0.001953125f;
        float grid_c_f = 0.0f;
        if (gc_uv.x >= 0.0f && gc_uv.y >= 0.0f && gc_uv.x < 2.0f && gc_uv.y < 2.0f) {
            uint g_idx = (uint(gc_uv.y) << 1u) + uint(gc_uv.x);
            uint g_tex = raw_load1(rv_A_940, (g_idx << 2u) + 8u);
            grid_c_f = heap_tex2d_nu_title(g_tex).SampleLevel(s65, float2(frac(gc_uv.x), 1.0f - frac(gc_uv.y)), 0.0f).y;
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

        float3 c_pos_a = (cur_w_base + cur_r2.xyz * (b0_scale * 0.80000001192092896f)) - r192;
        float3 c_w_a = sample_wind_field(
            rv_A_380, rv_A_400, rv_A_a60,
            tex_c_b1, tex_dens, tex_c_b2, tex_c_b3, tex_c_b4,
            tex_2da, tex_2db, tex_emit, tex_terrain,
            c_pos_a, c_gust, c_skip_box1, c_skip_gdens
        );
        BranchOut bo_1a = eval_branch_bend(
            c_w_a, rv_B_0, tex_b120, tex_f00, branch_root_node, inst_seed, local_pos,
            cur_r0.xyz, cur_r1.xyz, cur_r2.xyz, lod_blend_c, 1.0f - grid_c_f, time_cyc
        );
        float3 cur_branch_disp = bo_1a.disp;

        if (lod_blend_c < 1.0f) {
            float3 c_pos_b = (cur_w_base + cur_r2.xyz * b0_scale) - r192;
            float3 c_w_b = sample_wind_field(
                rv_A_380, rv_A_400, rv_A_a60,
                tex_c_b1, tex_dens, tex_c_b2, tex_c_b3, tex_c_b4,
                tex_2da, tex_2db, tex_emit, tex_terrain,
                c_pos_b, c_gust, c_skip_box1, c_skip_gdens
            );
            float3 d_1b = eval_branch_lod_root(
                c_w_b, rv_B_0, tex_b120, tex_f00,
                last_node_idx, local_pos, cur_r0.xyz, cur_r1.xyz, cur_r2.xyz,
                bo_1a.u2_f, time_cyc
            );
            cur_branch_disp = lerp(d_1b, bo_1a.disp, lod_blend_c);
        }

        cur_disp = eval_flutter(
            tex_b120, tex_f00, asuint(bo_1a.u0_f), asuint(bo_1a.u1_f), asuint(vert_col.y), time_cyc,
            bo_1a.w_loc_raw, n_bone, t_local, bt_local, vert_col.z,
            c80, c96, c112, lod_blend_c, cur_branch_disp
        );
    }

    float3 cur_loc = cur_p + cur_disp;
    float3 cur_world = cur_loc.x * cur_r0.xyz + cur_loc.y * cur_r1.xyz + cur_loc.z * cur_r2.xyz + cur_w_base;

    float tr_s0 = trunc(shadow_cam.x * 0.03125f);
    float tr_s1 = trunc(shadow_cam.y * 0.03125f);
    float3 shadow_world = float3(
        (cam_cx - tr_s0) * 32.0f + (tr_s0 * 32.0f + ((cam_pos.x + cur_world.x) - shadow_cam.x)),
        (cam_cy - tr_s1) * 32.0f + (tr_s1 * 32.0f + ((cam_pos.y + cur_world.y) - shadow_cam.y)),
        (cam_pos.z + cur_world.z) - shadow_cam.z
    );

    uint cull_word = raw_load1(rv_B_100, (mat_inst >> 5u) * 4u);
    bool culled = (cull_word & (1u << (mat_inst & 31u))) != 0u;

    float4 cur_clip = culled
        ? float4(0.0f, 0.0f, 0.0f, 1.0f)
        : (shadow_world.x * vp0 + shadow_world.y * vp1 + shadow_world.z * vp2 + vp3);

    VertOut vo;
    vo.pos = cur_clip;
    vo.tc0 = shadow_world;
    vo.tc1 = uv0;
    verts[tid] = vo;
}
