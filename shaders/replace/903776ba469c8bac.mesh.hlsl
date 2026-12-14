// Native SM 6.6 mesh shader replacement for GTA6 console hash 903776ba469c8bac.
// Paired with pixel shader 47ec43235084505f (exact OSG1, Vertex Output signature, and math).

cbuffer UserData : register(b0, space0) {
    uint4 ud[4];
};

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

struct MeshOut {
    noperspective   float4 pos  : SV_Position;
    linear          float4 col1 : COLOR1;
    linear          float2 tc0  : TEXCOORD0;
    linear          float  tc9  : TEXCOORD9;
    linear          float3 tc1  : TEXCOORD1;
    linear          float4 tc4  : TEXCOORD4;
    linear          float3 tc3  : TEXCOORD3;
    linear          float4 col2 : COLOR2;
    linear          float4 tc10 : TEXCOORD10;
    nointerpolation float4 tc17 : TEXCOORD17;
};

struct RawView {
    uint slot;
    uint shift;
};

uint table_word(uint table_byte_off) {
    uint addr = min((table_byte_off >> 5u) << 2u, MAX_BYTE);
    return table_lists.Load(addr);
}

RawView make_raw_from_word(uint w) {
    RawView rv;
    if ((w & 0x80000000u) != 0u) {
        rv.slot  = 1u;
        rv.shift = w << 4u;
    } else {
        rv.slot  = w;
        rv.shift = view_shifts.Load(min(min(w, SHIFT_MASK) << 2u, MAX_BYTE));
    }
    return rv;
}

RawView table_raw(uint table_byte_off) {
    return make_raw_from_word(table_word(table_byte_off));
}

uint heap_slot(uint raw_word) {
    return (raw_word << 5u) >> 5u;
}

uint raw_addr(RawView rv, uint off) {
    uint a = off + rv.shift;
    if (a < rv.shift) a = off;
    return min(a, MAX_BYTE);
}

uint raw_load1(RawView rv, uint off) {
    ByteAddressBuffer buf = ResourceDescriptorHeap[rv.slot];
    return buf.Load(raw_addr(rv, off));
}

uint2 raw_load2(RawView rv, uint off) {
    ByteAddressBuffer buf = ResourceDescriptorHeap[rv.slot];
    return buf.Load2(raw_addr(rv, off));
}

uint3 raw_load3(RawView rv, uint off) {
    ByteAddressBuffer buf = ResourceDescriptorHeap[rv.slot];
    return buf.Load3(raw_addr(rv, off));
}

uint4 raw_load4(RawView rv, uint off) {
    ByteAddressBuffer buf = ResourceDescriptorHeap[rv.slot];
    return buf.Load4(raw_addr(rv, off));
}

float  raw_load1f(RawView rv, uint off) { return asfloat(raw_load1(rv, off)); }
float2 raw_load2f(RawView rv, uint off) { return asfloat(raw_load2(rv, off)); }
float3 raw_load3f(RawView rv, uint off) { return asfloat(raw_load3(rv, off)); }
float4 raw_load4f(RawView rv, uint off) { return asfloat(raw_load4(rv, off)); }

struct WorkItem {
    uint inst_id;
    uint local_meshlet;
    uint hi_count;
    uint v_m;
    uint p_m;
    uint prim_base;
    uint vert_base;
    uint prim_stream_base;
    uint vert_stream_base;
};

WorkItem resolve_work_item(
    uint work_v,
    bool single_meshlet,
    uint flags,
    uint meshlets_per_inst,
    RawView rv_A_2752,
    RawView rv_A_1600,
    RawView rv_B_160
) {
    WorkItem wi;
    wi.hi_count = 0u;
    int packed_im = -1;

    if ((flags & 0x10000000u) != 0u) {
        if ((flags & 0x08000000u) != 0u) {
            uint desc = raw_load1(rv_A_2752, (flags << 2u) & 0x1ffffffcu);
            wi.hi_count = single_meshlet ? 0u : (desc >> 15u);
            uint work_clamped = single_meshlet ? work_v : min(work_v, wi.hi_count - 1u);
            if ((desc & 0x7fffu) != 0x7fffu) {
                uint buf_word = raw_load1(rv_A_1600, 2040u);
                Buffer<float4> work_buf = ResourceDescriptorHeap[heap_slot(buf_word)];
                uint idx = min(((desc & 0x7fffu) << 4u) + work_clamped, 134217727u);
                packed_im = asint(work_buf.Load(idx).x);
            }
        } else {
            Buffer<float4> work_buf = ResourceDescriptorHeap[flags & 1023u];
            uint idx = min(((flags >> 6u) & 0x1ffff0u) + work_v, 134217727u);
            packed_im = asint(work_buf.Load(idx).x);
        }
    }

    if (packed_im > -1) {
        wi.inst_id       = uint(packed_im) >> 16u;
        wi.local_meshlet = uint(packed_im) & 0xffffu;
    } else {
        wi.inst_id       = work_v / meshlets_per_inst;
        wi.local_meshlet = work_v % meshlets_per_inst;
    }

    uint hdr0 = raw_load1(rv_B_160, 0u);
    uint hdr1 = raw_load1(rv_B_160, 4u);
    uint2 mdesc = raw_load2(rv_B_160, (wi.local_meshlet << 4u) + 12u);

    wi.prim_stream_base = ((hdr0 << 4u) & 0x1ffff0u) | 12u;
    wi.vert_stream_base = wi.prim_stream_base + (hdr1 << 2u);
    wi.v_m = (mdesc.x & 127u) + 1u;
    wi.p_m = ((mdesc.x >> 7u) & 127u) + 1u;
    wi.vert_base = (mdesc.y & 0xffffu) | ((mdesc.x << 2u) & 65536u);
    wi.prim_base = (mdesc.y >> 16u) | ((mdesc.x << 1u) & 65536u);
    return wi;
}

uint lcg24(uint s) {
    return (s & 0x00ffffffu) * 12616645u + 1013904223u;
}

uint root3_attr_addr(uint attr_desc, uint v_idx) {
    uint stride = (attr_desc >> 3u) & 60u;
    uint offset = (attr_desc >> 7u) & 33554428u;
    return min(stride * v_idx + offset, MAX_BYTE);
}

void decode_normal_tangent(
    uint p_nt,
    out float3 out_nrm,
    out float3 out_tng
) {
    if (int(p_nt) < 0) {
        float ox = float(p_nt & 1023u) * asfloat(0x3b002008u) - 1.0f;
        float oy = float((p_nt >> 10u) & 1023u) * asfloat(0x3b002008u) - 1.0f;
        float oz = 1.0f - abs(ox) - abs(oy);
        float d  = saturate(-oz);
        float adj_y = oy + ((oy >= 0.0f) ? -d : d);
        float adj_x = ox + ((ox >= 0.0f) ? -d : d);
        float inv_len = rsqrt(adj_x * adj_x + adj_y * adj_y + oz * oz);
        float ux = adj_x * inv_len;
        float uy = adj_y * inv_len;
        float uz = oz * inv_len;
        out_nrm = float3(ux, uy, uz);

        float ang_raw = float((p_nt >> 20u) & 1023u) * asfloat(0x3bc9422cu) - asfloat(0xc0490fdbu);
        float turns = ang_raw * asfloat(0x3e22f983u);
        turns = turns - trunc(turns);
        float r_turns = (turns == 0.0f) ? turns : (turns - round(turns));
        float rad = r_turns * asfloat(0x40c90fdbu);
        float cs = (abs(r_turns) == 0.25f) ? 0.0f : cos(rad);
        float sn = (abs(r_turns) == 0.50f) ? 0.0f : sin(rad);

        float sgn    = (uz >= 0.0f) ? 1.0f : -1.0f;
        float a      = 1.0f / (uz + sgn);
        float ux_sgn = sgn * ux;
        float uy_a   = uy * a;
        float ux_a   = ux * a;
        float b      = uy_a * ux;
        float t0     = uy_a * uy - sgn;
        float t1     = ux_a * ux_sgn - 1.0f;
        float sb     = sgn * b;
        out_tng = float3(
            ux_sgn * cs - uy * sn,
            sb     * cs - t0 * sn,
            t1     * cs - b  * sn
        );
    } else {
        float nx0 = float(p_nt & 255u) * asfloat(0x3c008081u) - 1.0f;
        float ny0 = float((p_nt >> 8u) & 255u) * asfloat(0x3c008081u) - 1.0f;
        float nz0 = 1.0f - abs(nx0) - abs(ny0);
        float nd  = saturate(-nz0);
        float ax  = nx0 + ((nx0 >= 0.0f) ? -nd : nd);
        float ay  = ny0 + ((ny0 >= 0.0f) ? -nd : nd);
        float n_inv = rsqrt(ax * ax + ay * ay + nz0 * nz0);
        out_nrm = float3(ax * n_inv, ay * n_inv, nz0 * n_inv);

        float tx0 = float((p_nt >> 16u) & 127u) * asfloat(0x3c810204u) - 1.0f;
        float ty0 = float((p_nt >> 23u) & 127u) * asfloat(0x3c810204u) - 1.0f;
        float tz0 = 1.0f - abs(tx0) - abs(ty0);
        float td  = saturate(-tz0);
        float btx = tx0 + ((tx0 >= 0.0f) ? -td : td);
        float bty = ty0 + ((ty0 >= 0.0f) ? -td : td);
        float t_inv = rsqrt(btx * btx + bty * bty + tz0 * tz0);
        out_tng = float3(btx * t_inv, bty * t_inv, tz0 * t_inv);
    }
}

float3 sample_wind_field(
    float3 pos_off,
    float wind_z_world,
    uint wind_off,
    float v_strength,
    bool b0_flag,
    bool b1_flag,
    bool b2_flag,
    bool b1_and_nz,
    bool b2_or_nz,
    RawView rv_A_896,
    RawView rv_A_1024,
    RawView rv_A_2656,
    Texture3D<float4> t3d_1a,
    Texture3D<float4> t3d_1b,
    Texture3D<float4> t3d_2,
    Texture3D<float4> t3d_3,
    Texture3D<float4> t3d_4,
    Texture2D<float4> t2d_0,
    Texture2D<float4> t2d_1,
    Texture2D<float4> t2d_2,
    Texture2D<float4> t2d_h,
    uint t2d_h_w,
    uint t2d_h_h,
    SamplerState s64,
    SamplerState s66
) {
    float3 r_wind = float3(0.0f, 0.0f, 0.0f);
    float edge_cur = 0.0f;
    float alpha1   = 0.0f;

    if (!b1_and_nz) {
        if (!b2_flag) {
            float3 b1_min = raw_load3f(rv_A_896, wind_off + 296u);
            float3 b1_inv = raw_load3f(rv_A_896, wind_off + 332u);
            float  b1_scl = raw_load1f(rv_A_896, wind_off + 348u);
            float3 t1 = (pos_off - b1_min) * b1_inv * b1_scl;
            float3 c1 = t1 - 0.5f;
            if (all(abs(c1) <= 0.5f)) {
                float max1 = max(max(abs(c1.x), abs(c1.y)), abs(c1.z));
                edge_cur = saturate(-5.0f * (max1 - 0.5f));
                float3 tc1 = float3(t1.y, t1.x, t1.z);
                float4 s1a = t3d_1a.SampleLevel(s64, tc1, 0.0f);
                r_wind = s1a.xyz;
                if (b1_flag && (v_strength > 0.0f)) {
                    float s1b_w = t3d_1b.SampleLevel(s64, tc1, 0.0f).x;
                    float r96  = raw_load1f(rv_A_896, wind_off + 96u);
                    float r372 = raw_load1f(rv_A_896, wind_off + 372u);
                    float exp_p = -length(s1a.xyz) / r372 + (2.0f - r96);
                    float denom = clamp(exp_p, 1.0e-3f, 1.0f);
                    alpha1 = saturate((1.0f - exp(log(1.0f - s1b_w) / denom)) * v_strength);
                }
            }
        } else {
            float3 b2_min = raw_load3f(rv_A_896, wind_off + 488u);
            float3 b2_inv = raw_load3f(rv_A_896, wind_off + 524u);
            float  b2_scl = raw_load1f(rv_A_896, wind_off + 540u);
            float3 t2 = (pos_off - b2_min) * b2_inv * b2_scl;
            float3 c2 = t2 - 0.5f;
            if (all(abs(c2) <= 0.5f)) {
                float max2 = max(max(abs(c2.x), abs(c2.y)), abs(c2.z));
                edge_cur = saturate(-10.0f * (max2 - 0.5f));
                float4 s2 = t3d_2.SampleLevel(s64, t2, 0.0f);
                r_wind = s2.xyz;
                alpha1 = saturate(s2.w * v_strength);
            }
        }
    }

    float edge3  = edge_cur;
    float alpha3 = alpha1;
    if ((alpha1 > 0.0f) || b1_and_nz) {
        float  w3     = raw_load1f(rv_A_896, wind_off + 292u);
        float3 b3_min = raw_load3f(rv_A_896, wind_off + 584u);
        float3 b3_inv = raw_load3f(rv_A_896, wind_off + 620u);
        float  b3_scl = raw_load1f(rv_A_896, wind_off + 636u);
        float3 t3 = (pos_off - b3_min) * b3_inv * b3_scl;
        if (all(abs(t3 - 0.5f) <= 0.5f)) {
            float3 s3 = t3d_3.SampleLevel(s64, float3(t3.x, t3.z, t3.y), 0.0f).xyz * w3;
            r_wind = b1_and_nz ? s3 : lerp(r_wind, s3, alpha1);
            edge3  = 1.0f;
        }
    }

    float occl = edge3;
    if ((edge3 < 1.0f) && !b1_and_nz) {
        float3 b4_min = raw_load3f(rv_A_896, wind_off + 392u);
        float  b4_inv = raw_load1f(rv_A_896, wind_off + 444u);
        float3 b4_s   = raw_load3f(rv_A_896, wind_off + 428u);
        float3 t4 = (pos_off - b4_min) * b4_s * b4_inv;
        float3 c4 = t4 - 0.5f;
        if (all(abs(c4) <= 0.5f)) {
            float  max4 = max(max(abs(c4.x), abs(c4.y)), abs(c4.z));
            float3 s4   = t3d_4.SampleLevel(s64, t4, 0.0f).xyz;
            float4 gp   = raw_load4f(rv_A_896, wind_off + 160u);
            float2 gsc  = raw_load2f(rv_A_896, wind_off + 176u);
            float  gk   = raw_load1f(rv_A_896, wind_off + 288u);
            float  gh   = lerp(gsc.x, gsc.y, saturate(gp.w * pos_off.z));
            float3 gust = gp.xyz * gh;
            r_wind = lerp(lerp(gust, s4, gk), r_wind, edge3);
            occl = saturate(-10.0f * (max4 - 0.5f));
        }
    }

    if ((alpha3 == 0.0f) && !b1_and_nz) {
        float3 tr_base = float3(0.0f, 0.0f, 0.0f);
        if ((occl < 1.0f) || !b2_flag) {
            float4 r200  = raw_load4f(rv_A_896, wind_off + 200u);
            float3 r184  = raw_load3f(rv_A_896, wind_off + 184u);
            float2 r216  = raw_load2f(rv_A_896, wind_off + 216u);
            uint   w_cnt = raw_load1(rv_A_896, wind_off + 284u);

            float2 uv_g = float2((pos_off.x - r200.x) * r200.z, (pos_off.y - r184.y) * r184.z);
            float2 uv_k = float2((pos_off.x - r184.x) * r184.z, (pos_off.y - r200.y) * r200.z);
            float3 g0   = t2d_0.SampleLevel(s66, uv_g, 0.0f).xyz;
            float3 g_vec = float3(g0.x * r200.w, g0.y * r216.x, g0.z * r216.y);

            float  r196 = raw_load1f(rv_A_896, wind_off + 196u);
            float3 g1   = t2d_1.SampleLevel(s66, uv_k, 0.0f).xyz;
            float2 k_xy = (g1.xy * 2.0f - 1.0f) * r196;
            float  k_l2 = dot(g1, g1);
            bool   has_k = (k_l2 > 1.0e-4f) && ((occl < 1.0f) ? b2_or_nz : (!b2_flag && b2_or_nz));
            float3 k_nrm = has_k ? (g1 * rsqrt(k_l2)) : float3(0.0f, 0.0f, 0.0f);

            float3 cap_max_vec = float3(0.0f, 0.0f, 0.0f);
            float3 cap_max_nrm = float3(0.0f, 0.0f, 0.0f);

            if (w_cnt != 0u) {
                uint c_iter = 0u;
                uint c_idx  = 0u;
                while (c_iter < 256u) {
                    uint   cb   = c_idx * 60u;
                    float4 c0   = raw_load4f(rv_A_1024, cb + 0u);
                    float4 c16  = raw_load4f(rv_A_1024, cb + 16u);
                    float  c32  = raw_load1f(rv_A_1024, cb + 32u);
                    float  c36  = raw_load1f(rv_A_1024, cb + 36u);
                    float  c40  = raw_load1f(rv_A_1024, cb + 40u);
                    float  c44  = raw_load1f(rv_A_1024, cb + 44u);
                    float2 c52  = raw_load2f(rv_A_1024, cb + 52u);

                    float2 dp_xy = float2((pos_off.x - c0.x) + k_xy.x, (pos_off.y - c0.y) + k_xy.y);
                    float  dp_z  = pos_off.z - c0.z;
                    float  u_c = -(c0.w * dp_xy.x + c16.x * dp_xy.y + c16.y * dp_z);
                    float  v_c =  (c36  * dp_xy.x + c40   * dp_xy.y + c44   * dp_z);
                    float3 csmp = t2d_2.SampleLevel(s66, float2(v_c, u_c) * c52.x, 0.0f).xyz;
                    float3 d_add = g_vec * csmp * c52.y;
                    float3 c_n   = d_add * k_nrm;

                    if (abs(c16.z) > abs(cap_max_nrm.x)) cap_max_nrm.x = c16.z;
                    if (abs(c16.w) > abs(cap_max_nrm.y)) cap_max_nrm.y = c16.w;
                    if (abs(c32)   > abs(cap_max_nrm.z)) cap_max_nrm.z = c32;
                    cap_max_vec = max(cap_max_vec, c_n);

                    c_idx++;
                    c_iter++;
                    if (c_idx == w_cnt) break;
                }
            }
            float k_sum = cap_max_vec.x + cap_max_vec.y + cap_max_vec.z;
            tr_base = cap_max_nrm * k_sum + r_wind;
        } else {
            tr_base = r_wind;
        }

        if (occl < 1.0f) {
            uint   wake_cnt = raw_load1(rv_A_896, wind_off + 0u);
            float4 r160     = raw_load4f(rv_A_896, wind_off + 160u);
            float2 r176     = raw_load2f(rv_A_896, wind_off + 176u);
            float3 r236     = raw_load3f(rv_A_896, wind_off + 236u);
            float4 r256     = raw_load4f(rv_A_896, wind_off + 256u);
            float2 r272     = raw_load2f(rv_A_896, wind_off + 272u);

            float2 d_h  = float2(pos_off.x - r236.x, pos_off.y - r236.y);
            float  uvx  = d_h.x * r256.y;
            float  uvy  = 1.0f - d_h.y * r256.z;
            float4 h4   = t2d_h.GatherRed(s0, float2(uvx, uvy));
            float  uf   = frac(float(t2d_h_w) * uvx - 0.5f);
            float  vf   = frac(float(t2d_h_h) * uvy - 0.5f);
            float  h_lo = lerp(h4.w, h4.z, uf);
            float  h_hi = lerp(h4.x, h4.y, uf);
            float  h_z  = lerp(h_lo, h_hi, vf);

            float  r_diff = r176.y - r176.x;
            float  terrain_z = r176.x + h_z * r_diff;
            float  h_att  = saturate(wind_z_world * r160.w);
            float  t_amp  = r176.x + h_att * r_diff;
            float3 t_base_nrm = float3(r160.x * t_amp, r160.y * t_amp, r160.z * t_amp);

            float  d21 = h4.y - h4.z;
            float  d03 = h4.x - h4.w;
            float  d23 = h4.z - h4.w;
            float  gy_w = r_diff * (d03 + uf * (d21 - d03));
            float  gx_w = r_diff * (d23 + vf * ((h4.y - h4.x) - d23));
            float  gy = (-2.0f * r256.w) * gy_w;
            float  gx = ( 2.0f * r272.x) * gx_w;
            float  gz = ( 4.0f * r272.x * r256.w);
            float3 nrm_g = float3(gx, gy, -gz) * rsqrt(gx * gx + gy * gy + gz * gz);

            float3 tr_sum = float3(0.0f, 0.0f, 0.0f);
            if (wake_cnt != 0u) {
                float3 pos_rel_z = float3(pos_off.x, pos_off.y, wind_z_world);
                uint   t_iter = 0u;
                uint   t_idx  = 0u;
                while (t_iter < 256u) {
                    uint tb = t_idx * 144u;
                    float3 p0   = raw_load3f(rv_A_2656, tb + 0u);
                    float4 inv4 = raw_load4f(rv_A_2656, tb + 24u);
                    float3 b_k  = float3(raw_load1f(rv_A_2656, tb + 40u), raw_load1f(rv_A_2656, tb + 44u), raw_load1f(rv_A_2656, tb + 48u));
                    float3 a_k  = float3(raw_load1f(rv_A_2656, tb + 52u), raw_load1f(rv_A_2656, tb + 56u), raw_load1f(rv_A_2656, tb + 60u));
                    float2 uvo  = float2(raw_load1f(rv_A_2656, tb + 64u), raw_load1f(rv_A_2656, tb + 68u));
                    float4 g72  = raw_load4f(rv_A_2656, tb + 72u);
                    float4 h88  = raw_load4f(rv_A_2656, tb + 88u);
                    float  h104 = raw_load1f(rv_A_2656, tb + 104u);
                    float3 k112 = float3(raw_load1f(rv_A_2656, tb + 112u), raw_load1f(rv_A_2656, tb + 116u), raw_load1f(rv_A_2656, tb + 120u));
                    float  w128 = raw_load1f(rv_A_2656, tb + 128u);
                    float  w132 = raw_load1f(rv_A_2656, tb + 132u);
                    uint2  m136 = raw_load2(rv_A_2656, tb + 136u);

                    float3 d_p  = pos_rel_z - p0;
                    float2 tuv  = float2(d_p.x * inv4.x, 1.0f - d_p.y * inv4.y);
                    float  lod  = w132 * d_p.z;
                    Texture2D<float4> tr_tex = ResourceDescriptorHeap[heap_slot(m136.y)];
                    float3 tsmp = tr_tex.SampleLevel(s64, tuv, lod).xyz;

                    float  s_x = saturate((tsmp.x - uvo.x) * g72.z);
                    float  s_y = saturate((tsmp.y - uvo.y) * g72.w);
                    float  s_z = saturate((tsmp.z - g72.x) * h88.x);
                    float3 td  = float3(s_x * k112.x + h88.z, s_y * k112.y + h88.w, s_z * k112.z + h104);

                    if (m136.x == 1u) {
                        float l2 = td.x * td.x + td.y * td.y;
                        if ((l2 > 1.0e-4f) && b2_or_nz) {
                            td.xy *= rsqrt(l2);
                        } else {
                            td.xy = float2(0.0f, 0.0f);
                        }
                    } else if (m136.x == 2u) {
                        float l2 = dot(td, td);
                        if ((l2 > 1.0e-4f) && b2_or_nz) {
                            td *= rsqrt(l2);
                        } else {
                            td = float3(0.0f, 0.0f, 0.0f);
                        }
                    }

                    float dz_up   = (wind_z_world - terrain_z) - a_k.y;
                    float dz_down = (terrain_z - wind_z_world) + b_k.z;
                    float f0 = saturate(dz_up * a_k.z);
                    float f1 = saturate(dz_down * a_k.x);
                    float fm = max(f0, f1);
                    float w_blend = ((f0 > 0.0f) && b2_or_nz) ? (b_k.x * f0) : (inv4.w * f1);
                    float g_step  = ((f0 < 1.0f) && b2_or_nz) ? w128 : 0.0f;
                    float k_z_eff = (b_k.y * td.z) * (1.0f - fm);
                    tr_sum += float3(w_blend * g_step * td.x, w_blend * g_step * td.y, k_z_eff * g_step);

                    t_idx++;
                    t_iter++;
                    if (t_idx == wake_cnt) break;
                }
            }
            float3 t_total = tr_sum + t_base_nrm;
            float  proj = dot(nrm_g, t_total);
            float3 perp = t_total - nrm_g * proj;
            float  p2   = dot(perp, perp);
            float3 vec  = t_total;
            if ((p2 > 1.0e-4f) && b2_or_nz) {
                vec = normalize(perp) * length(t_total);
            }
            float3 r224 = raw_load3f(rv_A_896, wind_off + 224u);
            float  h_f  = saturate(((wind_z_world - terrain_z) + r224.x) * r224.y) * r224.z;
            float3 t_fin = t_total + h_f * (vec - t_total);
            r_wind = lerp(t_fin, tr_base, occl);
        } else {
            r_wind = tr_base;
        }
    }

    (void)b0_flag;
    return r_wind;
}

float3 eval_branch_bend(
    float3 local_p,
    float3 world_wind,
    float3 m_r0,
    float3 m_r1,
    float3 m_r2,
    uint   branch_root_node,
    uint   seed_hash,
    float  lod_blend,
    float  wind_fade,
    bool   b2_or_nz,
    uint   time_off,
    RawView rv_B_0,
    RawView rv_A_1760,
    Texture1D<float4> t1d_lod,
    Texture2D<float4> t2d_noise,
    SamplerState s65,
    SamplerState s67
) {
    uint root_off = branch_root_node * 80u;
    uint   r_w0    = raw_load1(rv_B_0, root_off + 0u);
    uint4  r_w3_6  = raw_load4(rv_B_0, root_off + 12u);
    float4 r_w7_10 = raw_load4f(rv_B_0, root_off + 28u);
    float3 r_w11   = raw_load3f(rv_B_0, root_off + 44u);
    float3 pivot   = raw_load3f(rv_B_0, root_off + 56u);
    float3 r_uvw   = raw_load3f(rv_B_0, root_off + 68u);

    uint depth = r_w0 & 255u;

    float wind_scale = raw_load1f(rv_A_1760, 960u);
    float3 scaled_wind = world_wind * wind_scale;
    float3 wind_loc = float3(
        dot(m_r0, scaled_wind),
        dot(m_r1, scaled_wind),
        dot(m_r2, scaled_wind)
    );
    float3 ax_l2 = float3(dot(m_r0, m_r0), dot(m_r1, m_r1), dot(m_r2, m_r2));
    float3 wd = float3(
        (ax_l2.x > 0.0f) ? (wind_loc.x * rsqrt(ax_l2.x)) : 0.0f,
        (ax_l2.y > 0.0f) ? (wind_loc.y * rsqrt(ax_l2.y)) : 0.0f,
        (ax_l2.z > 0.0f) ? (wind_loc.z * rsqrt(ax_l2.z)) : 0.0f
    );

    float3 dp_rel = float3(local_p.z - pivot.x, local_p.y - pivot.y, local_p.x - pivot.z);
    float  proj_u = saturate(
        (local_p.z - pivot.x) * r_uvw.x +
        (local_p.y - pivot.y) * r_uvw.y +
        (local_p.x - pivot.z) * r_uvw.z
    );

    uint h_s = lcg24(seed_hash);
    uint h_a = (h_s & 0xffffffu) * 12616645u + 1289706101u;
    uint h_b = lcg24(h_s);
    uint h_c = lcg24(h_a);
    uint h_d = (h_b & 0xffffffu) * (h_c & 0xffffffu) + h_s;
    uint h_e = (h_d & 0xffffffu) * (h_c & 0xffffffu) + h_b;
    uint h_f = (h_e & 0xffffffu) * (h_c & 0xffffffu) + h_c;
    uint x0 = (h_d >> 12u) ^ h_d;
    uint x1 = (h_e >> 12u) ^ h_e;
    uint x2 = (h_f >> 12u) ^ h_f;
    uint h_g = (x1 & 0xffffffu) * (x2 & 0xffffffu) + x0;
    uint h_k = (h_g & 0xffffffu) * (x2 & 0xffffffu) + x1;
    uint h_m = (h_k & 0xffffffu) * (h_g & 0xffffffu) + x2;
    float j_x = float(h_g & 0xffffffu);
    float j_y = float(h_k & 0xffffffu);
    float j_z = float(h_m & 0xffffffu);

    float  one_minus_fade = 1.0f - wind_fade;
    float3 d_accum = float3(0.0f, 0.0f, 0.0f);
    float3 qx = float3(1.0f, 0.0f, 0.0f);
    float3 qy = float3(0.0f, 1.0f, 0.0f);
    float3 qz = float3(0.0f, 0.0f, 1.0f);
    uint   node_hash = asuint(j_z * asfloat(0x33800000u));

    float  w2_wd = dot(wd, wd);
    float  u_len = sqrt(w2_wd);
    float3 u_dir = (u_len > 1.0e-4f) ? (wd * rsqrt(w2_wd)) : float3(0.0f, 0.0f, 0.0f);

    if (depth != 0u) {
        uint2 r_w1_2 = raw_load2(rv_B_0, root_off + 4u);
        float  root_w_lo = f16tof32(r_w3_6.x & 0xffffu);
        uint   cur_idx   = r_w1_2.x & 255u;
        uint   cur_chain = r_w1_2.x;
        float  time_base = raw_load1f(rv_A_1760, time_off) * asfloat(0x3e22f983u);

        for (uint iter = 0u; iter < 256u; iter++) {
            uint   no    = cur_idx * 80u;
            uint   n_w0  = raw_load1(rv_B_0, no + 0u);
            uint4  n_w3  = raw_load4(rv_B_0, no + 12u);
            float4 n_w7  = raw_load4f(rv_B_0, no + 28u);
            float3 n_w11 = raw_load3f(rv_B_0, no + 44u);

            uint seed_c = node_hash + cur_idx;
            uint next_iter = iter + 1u;
            float w_bend = root_w_lo;
            if (next_iter < depth) {
                cur_chain = (next_iter == 4u) ? r_w1_2.y : (cur_chain >> 8u);
                cur_idx = cur_chain & 255u;
                w_bend = f16tof32(raw_load1(rv_B_0, cur_idx * 80u + 12u) & 0xffffu);
            }

            float len_lo   = f16tof32(n_w3.y & 0xffffu);
            float len_hi   = f16tof32(n_w3.y >> 16u);
            float seg_u    = saturate((u_len - len_lo) / (len_hi - len_lo));
            float amp_prof = t1d_lod.SampleLevel(s65, seg_u, 0.0f).x;

            float f1 = f16tof32(n_w3.z & 0xffffu) * 0.065f;
            float f2 = f16tof32(n_w3.z >> 16u)    * 0.065f;

            uint p0 = lcg24(seed_c);
            uint p1 = lcg24(p0);
            uint p2 = (p1 & 0xffffffu) * 12616645u + p0;
            uint p3 = (p2 & 0xffffffu) * 12616645u + p1;
            uint p2x = (p2 >> 12u) ^ p2;
            uint p3x = (p3 >> 12u) ^ p3;
            uint q0 = (p3x & 0xffffffu) * 12616645u + p2x;
            uint q1 = (q0  & 0xffffffu) * 12616645u + p3x;
            uint q0x = (q0 >> 12u) ^ q0;
            uint q1x = (q1 >> 12u) ^ q1;
            uint r0 = lcg24(q0x);
            uint r1 = lcg24(r0);
            uint r2 = (r1 & 0xffffffu) * 12616645u + r0;
            uint r3 = (r2 & 0xffffffu) * 12616645u + r1;
            uint r2x = (r2 >> 12u) ^ r2;
            uint r3x = (r3 >> 12u) ^ r3;
            uint s0 = (r3x & 0xffffffu) * 12616645u + r2x;
            uint s1 = (s0  & 0xffffffu) * 12616645u + r3x;
            uint s0x = (s0 >> 12u) ^ s0;
            uint s1x = (s1 >> 12u) ^ s1;
            node_hash = s0x;

            float2 dvec = float2(
                float(s1x & 0xffffffu) * asfloat(0x34000000u) - 1.0f,
                float(s0x & 0xffffffu) * asfloat(0x34000000u) - 1.0f
            );
            float2 ndir = dvec * rsqrt(dot(dvec, dvec));

            float2 uv_off = float2(float(q0x & 0xffffffu) + j_x, float(q1x & 0xffffffu) + j_y) * asfloat(0x33800000u);
            float2 uv0_n  = ndir.yx * (f1 * time_base) + uv_off;
            float2 uv1_n  = ndir.yx * (f2 * time_base) + uv_off;

            float2 ns0 = t2d_noise.SampleLevel(s67, uv0_n, 0.0f).xy * 2.0f - 1.0f;
            float2 ns1 = t2d_noise.SampleLevel(s67, uv1_n, 0.0f).xy * 2.0f - 1.0f;

            float  sc_amp = f16tof32(n_w3.x >> 16u) * lod_blend * amp_prof;
            float  w_scl  = f16tof32(n_w3.w & 0xffffu);
            float  sc_eff = sc_amp * (f16tof32(n_w3.w >> 16u) - w_scl) + w_scl;
            float2 n_mix  = (ns0 + (ns1 - ns0) * (2.0f * sc_amp)) * sc_eff;

            float3 va = float3(dot(qx, n_w7.yzw), dot(qy, n_w7.yzw), dot(qz, n_w7.yzw));
            float3 vb = float3(dot(qx, n_w11),    dot(qy, n_w11),    dot(qz, n_w11));
            float3 vc = cross(vb, va);

            float  dir_sc = sc_amp * n_w7.x;
            float  dot0   = dot(va, u_dir) * dir_sc + n_mix.x;
            float  dot1   = dot(vb, u_dir) * dir_sc + n_mix.y;

            uint   ci    = (n_w0 >> 8u) & 7u;
            float  sc2   = w_bend * w_bend;
            float  sc4   = sc2 * sc2;
            float  g_x   = (asfloat(CODE_LUT[ci + 24u]) * sc2 + asfloat(CODE_LUT[ci + 16u])) * w_bend;
            float  g_y   =  asfloat(CODE_LUT[ci + 8u])  * sc4 + asfloat(CODE_LUT[ci + 0u]) * sc2;
            float  inv_l = 1.0f / max(1.0e-4f, f16tof32(n_w0 >> 16u));
            float  k_x   = g_x * inv_l;

            float  m_v = k_x * dot0;
            float  m_w = k_x * dot1;
            float  s_v = g_y * dot0;
            float  s_w = g_y * dot1;

            float  nrm_v2 = m_v * m_v + 1.0f;
            float  nrm_w2 = m_w * m_w + 1.0f;
            float  rs_v   = rsqrt(nrm_v2);
            float  rs_w   = rsqrt(nrm_w2);
            float  k_v    = (abs(m_v) > 1.0e-3f) ? ((s_v / m_v) * (sqrt(nrm_v2) - 1.0f)) : 0.0f;
            float  k_w    = (abs(m_w) > 1.0e-3f) ? ((s_w / m_w) * (sqrt(nrm_w2) - 1.0f)) : 0.0f;

            float3 qa = k_v * vc - s_v * va;
            float3 qb = k_w * vc - s_w * vb;
            float3 delta = -(qb * rs_w + qa * rs_v);
            float  w_step = (iter == 0u) ? one_minus_fade : 1.0f;
            d_accum += delta * w_step;

            float3 c0 = normalize(va - vc * m_v);
            float3 d_a = normalize(vb - vc * m_w);
            float3 c1 = normalize(vc + va * m_v + vb * m_w);
            qx = float3(c0.x, d_a.x, c1.x);
            qy = float3(c0.y, d_a.y, c1.y);
            qz = float3(c0.z, d_a.z, c1.z);

            if (next_iter == depth) break;
        }
    }

    // Outer root bend step (lines 11228..11684).
    uint  s_fin  = node_hash + branch_root_node;
    float r_lo   = f16tof32(r_w3_6.y & 0xffffu);
    float r_hi   = f16tof32(r_w3_6.y >> 16u);
    float r_u    = saturate((u_len - r_lo) / (r_hi - r_lo));
    float r_prof = t1d_lod.SampleLevel(s65, r_u, 0.0f).x;

    uint rp0  = lcg24(s_fin);
    uint rp1  = lcg24(rp0);
    uint rp2  = (rp1 & 0xffffffu) * 12616645u + rp0;
    uint rp3  = (rp2 & 0xffffffu) * 12616645u + rp1;
    uint rpx2 = (rp2 >> 12u) ^ rp2;
    uint rpx3 = (rp3 >> 12u) ^ rp3;
    uint rq0  = (rpx3 & 0xffffffu) * 12616645u + rpx2;
    uint rq1  = (rq0  & 0xffffffu) * 12616645u + rpx3;
    uint rqx0 = (rq0 >> 12u) ^ rq0;
    uint rqx1 = (rq1 >> 12u) ^ rq1;
    uint rr0  = lcg24(rqx0);
    uint rr1  = lcg24(rr0);
    uint rr2  = (rr1 & 0xffffffu) * 12616645u + rr0;
    uint rr3  = (rr2 & 0xffffffu) * 12616645u + rr1;
    uint rrx0 = (rr2 >> 12u) ^ rr2;
    uint rrx1 = (rr3 >> 12u) ^ rr3;

    float2 r_dv = float2(
        float(rrx1 & 0xffffffu) * asfloat(0x34000000u) - 1.0f,
        float(rrx0 & 0xffffffu) * asfloat(0x34000000u) - 1.0f
    );
    float2 r_nd = r_dv * rsqrt(dot(r_dv, r_dv));
    float2 r_uo = float2(float(rqx0 & 0xffffffu) + j_x, float(rqx1 & 0xffffffu) + j_y) * asfloat(0x33800000u);
    float  rt_s = raw_load1f(rv_A_1760, time_off) * asfloat(0x3e22f983u);
    float  rf1  = f16tof32(r_w3_6.z & 0xffffu) * 0.065f;
    float  rf2  = f16tof32(r_w3_6.z >> 16u)    * 0.065f;

    float2 rns0 = t2d_noise.SampleLevel(s67, r_nd.yx * (rf1 * rt_s) + r_uo, 0.0f).xy * 2.0f - 1.0f;
    float2 rns1 = t2d_noise.SampleLevel(s67, r_nd.yx * (rf2 * rt_s) + r_uo, 0.0f).xy * 2.0f - 1.0f;

    float  r_amp  = f16tof32(r_w3_6.x >> 16u) * lod_blend * r_prof;
    float  r_wlo  = f16tof32(r_w3_6.w & 0xffffu);
    float  r_eff  = r_amp * (f16tof32(r_w3_6.w >> 16u) - r_wlo) + r_wlo;
    float2 rn_mix = (rns0 + (rns1 - rns0) * (2.0f * r_amp)) * r_eff;

    float3 rva = float3(dot(qx, r_w7_10.yzw), dot(qy, r_w7_10.yzw), dot(qz, r_w7_10.yzw));
    float3 rvb = float3(dot(qx, r_w11),       dot(qy, r_w11),       dot(qz, r_w11));
    float3 rvc = cross(rvb, rva);

    float  r_dir_sc = r_amp * r_w7_10.x;
    float  r_dot0   = dot(rva, u_dir) * r_dir_sc + rn_mix.x;
    float  r_dot1   = dot(rvb, u_dir) * r_dir_sc + rn_mix.y;

    uint   rci   = (r_w0 >> 8u) & 7u;
    float  rsc2  = proj_u * proj_u;
    float  rsc4  = rsc2 * rsc2;
    float  rg_x  = (asfloat(CODE_LUT[rci + 24u]) * rsc2 + asfloat(CODE_LUT[rci + 16u])) * proj_u;
    float  rg_y  =  asfloat(CODE_LUT[rci + 8u])  * rsc4 + asfloat(CODE_LUT[rci + 0u]) * rsc2;
    float  rinvl = 1.0f / max(1.0e-4f, f16tof32(r_w0 >> 16u));
    float  rk_x  = rg_x * rinvl;

    float  rm_v = rk_x * r_dot0;
    float  rm_w = rk_x * r_dot1;
    float  rs_v = rg_y * r_dot0;
    float  rs_w = rg_y * r_dot1;

    float  rnrm_v2 = rm_v * rm_v + 1.0f;
    float  rnrm_w2 = rm_w * rm_w + 1.0f;
    float  rrs_v   = rsqrt(rnrm_v2);
    float  rrs_w   = rsqrt(rnrm_w2);
    float  rk_v    = (abs(rm_v) > 1.0e-3f) ? ((rs_v / rm_v) * (sqrt(rnrm_v2) - 1.0f)) : 0.0f;
    float  rk_w    = (abs(rm_w) > 1.0e-3f) ? ((rs_w / rm_w) * (sqrt(rnrm_w2) - 1.0f)) : 0.0f;

    float3 rqa     = rk_v * rvc - rs_v * rva;
    float3 rqb     = rk_w * rvc - rs_w * rvb;
    float3 r_delta = -(rqb * rrs_w + rqa * rrs_v);
    float  rf_fin  = (depth == 0u) ? one_minus_fade : 1.0f;

    (void)b2_or_nz; (void)dp_rel;
    float3 total_bend = r_delta * rf_fin + d_accum;
    return float3(total_bend.z, total_bend.y, total_bend.x);
}

[numthreads(128, 1, 1)]
[OutputTopology("triangle")]
void main(
    uint tid : SV_GroupThreadID,
    uint gid : SV_GroupID,
    out vertices   MeshOut verts[128],
    out indices    uint3   tris[128]
) {
    uint tbl_A      = ud[2].x;
    uint tbl_B      = ud[2].y;
    uint tbl_C      = ud[2].z;
    uint flags      = ud[3].y;
    uint mat_off    = ud[3].z;
    uint pack_shift = flags >> 29u;
    bool single_m   = (pack_shift == 0u);

    RawView rv_A_2752 = table_raw(tbl_A + 2752u);
    RawView rv_B_96   = table_raw(tbl_B + 96u);
    RawView rv_A_2848 = table_raw(tbl_A + 2848u);
    RawView rv_B_160  = table_raw(tbl_B + 160u);
    RawView rv_A_1600 = table_raw(tbl_A + 1600u);

    uint tex1d_word        = raw_load1(rv_A_2752, mat_off + 8u);
    uint model_idx         = raw_load1(rv_B_96, 20u);
    uint inst_attr_idx     = raw_load1(rv_A_2848, model_idx * 48u + 36u) & 0xffffu;
    uint meshlets_per_inst = raw_load1(rv_B_160, 0u) & 0x1ffffu;

    uint v0 = 1u;
    uint p0 = 1u;
    if (!single_m) {
        uint m0_w0 = raw_load1(rv_B_160, 12u);
        v0 = (m0_w0 & 127u) + 1u;
        p0 = ((m0_w0 >> 7u) & 127u) + 1u;
    }

    uint base_work = single_m ? gid : (gid << pack_shift);
    WorkItem wi0 = resolve_work_item(base_work, single_m, flags, meshlets_per_inst, rv_A_2752, rv_A_1600, rv_B_160);

    uint group_numVerts = wi0.v_m;
    uint group_numPrims = wi0.p_m;
    if (!single_m) {
        uint end_w  = min(base_work + (1u << pack_shift), wi0.hi_count);
        uint active = end_w - base_work;
        group_numVerts = active * wi0.v_m;
        group_numPrims = active * wi0.p_m;
    }

    bool valid = (group_numVerts != 0u) && (group_numPrims != 0u) && (group_numVerts <= 128u) && (group_numPrims <= 128u);
    SetMeshOutputCounts(valid ? group_numVerts : 0u, valid ? group_numPrims : 0u);
    if (!valid) return;

    uint sub_p = single_m ? 0u : (tid / p0);
    if (tid < group_numPrims) {
        WorkItem wi_p = wi0;
        if (!single_m && (sub_p != 0u)) {
            wi_p = resolve_work_item(base_work + sub_p, single_m, flags, meshlets_per_inst, rv_A_2752, rv_A_1600, rv_B_160);
        }
        uint prim_in_m    = single_m ? tid : (tid - sub_p * wi_p.p_m);
        uint vert_out_off = single_m ? 0u  : (sub_p * wi_p.v_m);
        uint p_raw = raw_load1(rv_B_160, ((prim_in_m + wi_p.prim_base) << 2u) + wi_p.prim_stream_base);
        uint3 tri  = uint3(p_raw & 127u, (p_raw >> 7u) & 127u, (p_raw >> 14u) & 127u) + vert_out_off;
        if (any(tri >= group_numVerts) || any(tri >= 128u)) {
            tri = uint3(0u, 0u, 0u);
        }
        tris[tid] = tri;
    }

    if (tid >= group_numVerts) return;

    uint sub_v = single_m ? 0u : (tid / v0);
    WorkItem wi = wi0;
    if (!single_m && (sub_v != 0u)) {
        wi = resolve_work_item(base_work + sub_v, single_m, flags, meshlets_per_inst, rv_A_2752, rv_A_1600, rv_B_160);
    }
    uint vert_in_m = single_m ? tid : (tid - sub_v * wi.v_m);

    // Hoist per-draw resources and uniforms once per thread executing vertex work.
    RawView rv_B_224 = table_raw(tbl_B + 224u);
    RawView rv_B_128 = table_raw(tbl_B + 128u);
    RawView rv_B_64  = table_raw(tbl_B + 64u);
    RawView rv_B_352 = table_raw(tbl_B + 352u);
    RawView rv_A_800 = table_raw(tbl_A + 800u);
    RawView rv_C_0   = table_raw(tbl_C + 0u);
    RawView rv_B_256 = table_raw(tbl_B + 256u);
    RawView rv_B_320 = table_raw(tbl_B + 320u);

    uint4  vtx_descs  = root3.Load4(0u);
    uint4  pos_bias   = root3.Load4(96u);
    float4 pos_scale  = asfloat(root3.Load4(112u));

    uint v_pair = raw_load1(rv_B_160, (((vert_in_m + wi.vert_base) << 1u) + wi.vert_stream_base) & 2147483644u);
    uint v_idx  = (((wi.vert_base + vert_in_m) & 1u) != 0u) ? (v_pair >> 16u) : (v_pair & 0xffffu);

    // Position decode + swizzle (lines 716..759).
    uint2 p_raw2 = root3.Load2(root3_attr_addr(vtx_descs.x, v_idx));
    uint  px_u   = p_raw2.x >> 8u;
    uint  py_u   = (p_raw2.x & 255u) | ((p_raw2.y & 255u) << 8u) | (((p_raw2.y >> 8u) & 255u) << 16u);
    uint  pz_u   = p_raw2.y >> 16u;
    float p_a    = float(px_u) * pos_scale.x + asfloat(pos_bias.x);
    float p_b    = float(py_u) * pos_scale.y + asfloat(pos_bias.y);
    float p_c    = float(pz_u) * pos_scale.z + asfloat(pos_bias.z);
    float3 local_p = (pos_bias.w == 0u) ? float3(p_a, p_b, p_c)
                   : (pos_bias.w == 1u) ? float3(p_c, p_b, p_a)
                                        : float3(p_b, p_c, p_a);

    // Vertex color (r -> branch root node, b -> palette texcoord).
    uint c_addr = root3_attr_addr(vtx_descs.y, v_idx);
    float col_r, col_b;
    if ((vtx_descs.y & 15u) == 6u) {
        uint cw = root3.Load(c_addr);
        col_r = float(cw & 255u) * asfloat(0x3b808081u);
        col_b = float((cw >> 16u) & 255u) * asfloat(0x3b808081u);
    } else {
        uint3 cw3 = root3.Load3(c_addr);
        col_r = asfloat(cw3.x);
        col_b = asfloat(cw3.z);
    }
    uint branch_root_node = uint(255.0f * col_r + 0.5f);
    uint color_b_u8       = uint(255.0f * col_b + 0.5f);

    // UV0 (lines 798..849).
    uint uv_addr = root3_attr_addr(vtx_descs.w, v_idx);
    float2 tc0;
    if ((vtx_descs.w & 15u) == 2u) {
        tc0 = asfloat(root3.Load2(uv_addr));
    } else {
        uint uv_p = root3.Load(uv_addr);
        float u0 = max(float(int(uv_p & 0xffffu) << 16 >> 16) * asfloat(0x38000100u), -1.0f);
        float v0_tc = max(float(int(uv_p >> 16u) << 16 >> 16) * asfloat(0x38000100u), -1.0f);
        tc0 = float2(u0, v0_tc) * pos_scale.w;
    }

    // Normal & Tangent (lines 850..1095).
    uint p_nt = root3.Load(root3_attr_addr(vtx_descs.z, v_idx));
    bool tang_sign_flip = ((p_nt >> 30u) & 1u) != 0u;
    float3 local_nrm, local_tng;
    decode_normal_tangent(p_nt, local_nrm, local_tng);

    // Instance entry + world matrices (cur & prev, lines 1099..1443).
    uint inst_entry = raw_load1(rv_B_224, wi.inst_id * 4u);
    uint mat_inst   = inst_entry & 0xffffu;
    float inst_fade = float((inst_entry >> 16u) & 255u) * asfloat(0x3b808081u);
    uint m_off      = mat_inst * 64u;

    float4 cur_w0 = raw_load4f(rv_B_128, m_off + 0u);
    float4 cur_w1 = raw_load4f(rv_B_128, m_off + 16u);
    float4 cur_w2 = raw_load4f(rv_B_128, m_off + 32u);
    uint3  inst_w3 = raw_load3(rv_B_128, m_off + 52u);

    float4 prv_w1 = raw_load4f(rv_B_64, m_off + 16u);
    float4 prv_w0 = raw_load4f(rv_B_64, m_off + 0u);
    float4 prv_w2 = raw_load4f(rv_B_64, m_off + 32u);

    float4 cam_off = raw_load4f(rv_B_352, 208u);
    int2   tile_off = int2(int(asuint(cam_off.w) & 0xffffu) << 16 >> 16, int(asuint(cam_off.w)) >> 16);

    float2 cur_b0 = float2(cur_w0.w, cur_w1.w);
    float2 cur_t  = float2(trunc(cur_b0.x * 0.03125f), trunc(cur_b0.y * 0.03125f));
    float2 cur_base_xy = (cur_t - float2(tile_off)) * 32.0f + (cur_b0 - 32.0f * cur_t);
    float3 cur_w_base = float3(cur_base_xy.x, cur_base_xy.y, cur_w2.w - cam_off.z);

    float2 prv_b0 = float2(prv_w1.w, prv_w0.w);
    float2 prv_t  = float2(trunc(prv_b0.x * 0.03125f), trunc(prv_b0.y * 0.03125f));
    float2 prv_base_xy = float2(
        (prv_t.y - float(tile_off.y)) * 32.0f + (prv_w0.w - cam_off.x - 32.0f * prv_t.y), // Wait lines 1426..1441!
        0.0f
    );
    // Exact lines 1412..1441:
    float prv_fx = trunc(prv_w0.w * 0.03125f);
    float prv_fy = trunc(prv_w1.w * 0.03125f);
    float prv_bx = 32.0f * (prv_fy - float(tile_off.y)) + (prv_w1.w - cam_off.x - 32.0f * prv_fy); // wait %1135 = prv_w1.w - cam_off.y!
    float prv_ux = 32.0f * (prv_fx - float(tile_off.x)) + (prv_w0.w - cam_off.x - 32.0f * prv_fx);
    float prv_uy = 32.0f * (prv_fy - float(tile_off.y)) + (prv_w1.w - cam_off.y - 32.0f * prv_fy);
    // Notice line 1428 (`%1145 = prv_w0.w_t - tile_off.x`), 1441 (`%1158 = x` = uses `%1145` + `%1144` where `%1144 = prv_w0.w - cam_off.x - 32 * prv_w0_t`)!
    // Wait: let's match `%1128/%1137/%1158/%1157` identically:
    float cur_tx = trunc(cur_w0.w * 0.03125f);
    float cur_ty = trunc(cur_w1.w * 0.03125f);
    cur_w_base = float3(
        32.0f * (cur_tx - float(tile_off.x)) + (cur_w0.w - cam_off.x - 32.0f * cur_tx),
        32.0f * (cur_ty - float(tile_off.y)) + (cur_w1.w - cam_off.y - 32.0f * cur_ty),
        cur_w2.w - cam_off.z
    );
    float3 prv_w_base = float3(prv_ux, prv_uy, prv_w2.w - cam_off.z);
    (void)cur_base_xy; (void)prv_bx; (void)prv_t;

    float cur_r0_len = length(cur_w0.xyz);

    uint inst_hdr0 = inst_w3.x;
    bool flag_hide = ((inst_hdr0 >> 24u) & 128u) == 0u;
    uint pal_row   = flag_hide ? (inst_hdr0 >> 24u) : 0u;
    float col2_a   = flag_hide ? 1.0f : (float((inst_hdr0 >> 24u) & 127u) * asfloat(0x3c010204u));
    float4 col2 = float4(
        float(inst_hdr0 & 255u) * asfloat(0x3b808081u),
        float((inst_hdr0 >> 8u) & 255u) * asfloat(0x3b808081u),
        float((inst_hdr0 >> 16u) & 255u) * asfloat(0x3b808081u),
        col2_a
    );
    float4 tc17 = float4(
        inst_fade,
        float(mat_inst),
        float((inst_w3.z >> 16u) & 255u) * asfloat(0x3b808081u),
        float(inst_w3.z >> 24u) * asfloat(0x3b808081u)
    );

    // Wind / branch bend setup (lines 1443..1851).
    uint   a1600_w36  = raw_load1(rv_A_1600, 36u);
    uint   a1600_w40  = raw_load1(rv_A_1600, 40u);
    uint   a1600_w44  = raw_load1(rv_A_1600, 44u);
    uint   a1600_w72  = raw_load1(rv_A_1600, 72u);
    float  a1600_2032 = raw_load1f(rv_A_1600, 2032u);
    float3 a800_r52   = raw_load3f(rv_A_800, inst_attr_idx * 76u + 52u);
    float  c64_z      = raw_load1f(rv_C_0, 64u);
    float  tblB60_0   = raw_load1f(table_raw(tbl_B + 60u), 0u);

    uint seed_hash;
    if (a1600_w36 != 0u) {
        seed_hash = asuint(tc17.w);
    } else if ((a1600_w40 & 1u) != 0u) {
        seed_hash = a1600_w44;
    } else {
        uint hx = uint(int(10.0f * cur_w1.w)) * 0x915f77f5u + 1013904223u;
        uint hy = uint(int(10.0f * cur_w2.w)) * 0x915f77f5u;
        uint hz = uint(int(10.0f * cur_w0.w)) * 0x915f77f5u + 1013904223u;
        uint ha = hx * hz + hy + 1013904223u;
        uint hb = ha * hz + hx;
        uint hc = ha * hb + hz;
        seed_hash = ((hb >> 16u) ^ hb) * ((hc >> 16u) ^ hc) + ((ha >> 16u) ^ ha);
    }

    bool nz          = (tblB60_0 != 0.0f);
    bool b0_only     = (a1600_w36 != 0u) ? (nz || (tc17.z != 0.0f)) : nz;
    bool skip_cur    = b0_only || ((a1600_w72 & 1u) == 1u);
    float lod_rad    = a800_r52.x * a1600_2032;
    float lod_inv    = a800_r52.z;

    RawView rv_B_0    = table_raw(tbl_B + 0u);
    RawView rv_B_192  = table_raw(tbl_B + 192u);
    RawView rv_A_896  = table_raw(tbl_A + 896u);
    RawView rv_A_1024 = table_raw(tbl_A + 1024u);
    RawView rv_A_2656 = table_raw(tbl_A + 2656u);
    RawView rv_A_1760 = table_raw(tbl_A + 1760u);

    Texture1D<float4> t1d_lod   = ResourceDescriptorHeap[table_word(tbl_A + 2368u)];
    Texture3D<float4> t3d_1a    = ResourceDescriptorHeap[table_word(tbl_A + 3936u)];
    Texture3D<float4> t3d_1b    = ResourceDescriptorHeap[table_word(tbl_A + 3456u)];
    Texture3D<float4> t3d_2     = ResourceDescriptorHeap[table_word(tbl_A + 5888u)];
    Texture3D<float4> t3d_3     = ResourceDescriptorHeap[table_word(tbl_A + 5312u)];
    Texture3D<float4> t3d_4     = ResourceDescriptorHeap[table_word(tbl_A + 4960u)];
    Texture2D<float4> t2d_0     = ResourceDescriptorHeap[table_word(tbl_A + 5856u)];
    Texture2D<float4> t2d_1     = ResourceDescriptorHeap[table_word(tbl_A + 4896u)];
    Texture2D<float4> t2d_2     = ResourceDescriptorHeap[table_word(tbl_A + 5792u)];
    Texture2D<float4> t2d_h     = ResourceDescriptorHeap[table_word(tbl_A + 4704u)];
    Texture2D<float4> t2d_noise = ResourceDescriptorHeap[table_word(tbl_A + 3840u)];

    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];

    uint t2d_h_w, t2d_h_h, t2d_h_mips;
    t2d_h.GetDimensions(0, t2d_h_w, t2d_h_h, t2d_h_mips);

    float3 lod_center = raw_load3f(rv_B_320, 84u);
    float3 h_org      = raw_load3f(rv_B_192, 0u);
    uint   node_count_max = 0u;

    // Evaluate Current-Frame Wind + Branch Bend (1A + 1B).
    float3 cur_wind_d = float3(0.0f, 0.0f, 0.0f);
    if (!skip_cur) {
        uint nb_bytes;
        ByteAddressBuffer node_buf = ResourceDescriptorHeap[rv_B_0.slot];
        node_buf.GetDimensions(nb_bytes);
        node_count_max = max(nb_bytes, rv_B_0.shift) - rv_B_0.shift;
        uint root_idx_chk = (node_count_max / 80u) - 1u;

        uint  c_w40 = a1600_w40;
        bool  c_s1  = (c_w40 & 1u) == 0u;
        bool  c_s2  = (c_w40 & 1u) == 1u;
        uint  r_w4  = raw_load1(rv_B_0, branch_root_node * 80u + 16u);
        float r_len = f16tof32(r_w4 >> 16u);
        float s_len = 0.8f * r_len;

        float3 c_pos_a = cur_w2.xyz * s_len + cur_w_base;
        float2 c_tile  = (c_pos_a.xy - raw_load2f(rv_B_192, 0u)) * 0.001953125f; // (1/512)
        float  c_tfade = 0.0f;
        if (all(c_tile >= 0.0f) && all(c_tile < 2.0f)) {
            uint tid_slot = raw_load1(rv_B_192, (((uint(c_tile.y) << 1u) + uint(c_tile.x)) << 2u) + 8u);
            Texture2D<float4> c_tile_tex = ResourceDescriptorHeap[heap_slot(tid_slot)];
            c_tfade = c_tile_tex.SampleLevel(s65, float2(frac(c_tile.x), 1.0f - frac(c_tile.y)), 0.0f).y;
        }
        float c_lod = (lod_rad > 0.0f) ? (1.0f - t1d_lod.SampleLevel(s65, saturate(1.0f - (length(cur_w_base - lod_center) - lod_rad) * lod_inv), 0.0f).z) : 1.0f;

        uint2 w_hdr = raw_load2(rv_A_896, 92u);
        uint  w_140 = raw_load1(rv_A_896, 140u);
        float v_str = raw_load1f(rv_A_896, 92u) * c64_z;
        bool  cb0   = ((w_140 >> 1u) & 1u) == 1u;
        bool  cb1   = ((w_140 >> 1u) & 1u) == 1u;
        bool  cb2   = ((w_140 >> 2u) & 1u) == 1u;
        bool  c_b1z = c_s2 && nz;
        bool  c_b2z = c_s1 || !nz;

        float3 w_c_a = sample_wind_field(
            c_pos_a - float3(h_org.xy, raw_load1f(rv_B_192, 8u)), c_pos_a.z - raw_load1f(rv_B_192, 8u),
            0u, v_str, cb0, cb1, cb2, c_b1z, c_b2z,
            rv_A_896, rv_A_1024, rv_A_2656, t3d_1a, t3d_1b, t3d_2, t3d_3, t3d_4,
            t2d_0, t2d_1, t2d_2, t2d_h, t2d_h_w, t2d_h_h, s64, s66
        );
        cur_wind_d = eval_branch_bend(
            local_p, w_c_a, cur_w0.xyz, cur_w1.xyz, cur_w2.xyz,
            branch_root_node, seed_hash, c_lod, c_tfade, c_b2z, 1544u,
            rv_B_0, rv_A_1760, t1d_lod, t2d_noise, s65, s67
        );
        if (c_lod < 1.0f) {
            float3 c_pos_b = cur_w2.xyz * r_len + cur_w_base;
            float3 w_c_b = sample_wind_field(
                c_pos_b - float3(h_org.xy, raw_load1f(rv_B_192, 8u)), c_pos_b.z - raw_load1f(rv_B_192, 8u),
                0u, v_str, cb0, cb1, cb2, c_b1z, c_b2z,
                rv_A_896, rv_A_1024, rv_A_2656, t3d_1a, t3d_1b, t3d_2, t3d_3, t3d_4,
                t2d_0, t2d_1, t2d_2, t2d_h, t2d_h_w, t2d_h_h, s64, s66
            );
            float3 cur_b = eval_branch_bend(
                local_p, w_c_b, cur_w0.xyz, cur_w1.xyz, cur_w2.xyz,
                branch_root_node, seed_hash, c_lod, c_tfade, c_b2z, 1544u,
                rv_B_0, rv_A_1760, t1d_lod, t2d_noise, s65, s67
            );
            cur_wind_d = lerp(cur_b, cur_wind_d, c_lod);
        }
        (void)w_hdr; (void)root_idx_chk;
    }

    // Evaluate Previous-Frame Wind + Branch Bend (2A + 2B).
    float3 prv_wind_d = float3(0.0f, 0.0f, 0.0f);
    if (!b0_only && ((a1600_w72 & 1u) == 0u)) {
        float3 p_pos_a_tmp = prv_w2.xyz * (0.8f * f16tof32(raw_load1(rv_B_0, branch_root_node * 80u + 16u) >> 16u)) + prv_w_base;
        float2 p_tile  = (p_pos_a_tmp.xy - raw_load2f(rv_B_192, 0u)) * 0.001953125f;
        float  p_tfade = 0.0f;
        if (all(p_tile >= 0.0f) && all(p_tile < 2.0f)) {
            uint ptid_slot = raw_load1(rv_B_192, (((uint(p_tile.y) << 1u) + uint(p_tile.x)) << 2u) + 8u);
            Texture2D<float4> p_tile_tex = ResourceDescriptorHeap[heap_slot(ptid_slot)];
            p_tfade = p_tile_tex.SampleLevel(s65, float2(frac(p_tile.x), 1.0f - frac(p_tile.y)), 0.0f).y;
        }
        float p_lod = (lod_rad > 0.0f) ? (1.0f - t1d_lod.SampleLevel(s65, saturate(1.0f - (length(prv_w_base - lod_center) - lod_rad) * lod_inv), 0.0f).z) : 1.0f;

        uint  p_w40  = raw_load1(rv_A_1600, 40u);
        bool  p_s1   = (p_w40 & 1u) == 0u;
        bool  p_s2   = (p_w40 & 1u) == 1u;
        float p_vstr = raw_load1f(rv_A_896, 680u + 92u) * c64_z;
        uint  pw_140 = raw_load1(rv_A_896, 680u + 140u);
        bool  pb1    = ((pw_140 >> 1u) & 1u) == 1u;
        bool  pb2    = ((pw_140 >> 2u) & 1u) == 1u;
        bool  p_b1z  = p_s2 && nz;
        bool  p_b2z  = p_s1 || !nz;

        float3 w_p_a = sample_wind_field(
            p_pos_a_tmp - h_org, p_pos_a_tmp.z - h_org.z,
            680u, p_vstr, pb1, pb1, pb2, p_b1z, p_b2z,
            rv_A_896, rv_A_1024, rv_A_2656, t3d_1a, t3d_1b, t3d_2, t3d_3, t3d_4,
            t2d_0, t2d_1, t2d_2, t2d_h, t2d_h_w, t2d_h_h, s64, s66
        );
        prv_wind_d = eval_branch_bend(
            local_p, w_p_a, prv_w0.xyz, prv_w1.xyz, prv_w2.xyz,
            branch_root_node, seed_hash, p_lod, p_tfade, p_b2z, 1548u,
            rv_B_0, rv_A_1760, t1d_lod, t2d_noise, s65, s67
        );
        if (p_lod < 1.0f) {
            float  r_len_p = f16tof32(raw_load1(rv_B_0, branch_root_node * 80u + 16u) >> 16u);
            float3 p_pos_b = prv_w2.xyz * r_len_p + prv_w_base;
            float  b_vstr  = raw_load1f(rv_A_896, 92u) * c64_z;
            uint   bw_140  = raw_load1(rv_A_896, 140u);
            bool   bb1     = ((bw_140 >> 1u) & 1u) == 1u;
            bool   bb2     = ((bw_140 >> 2u) & 1u) == 1u;
            float3 w_p_b = sample_wind_field(
                p_pos_b - h_org, p_pos_b.z - h_org.z,
                0u, b_vstr, bb1, bb1, bb2, p_b1z, p_b2z,
                rv_A_896, rv_A_1024, rv_A_2656, t3d_1a, t3d_1b, t3d_2, t3d_3, t3d_4,
                t2d_0, t2d_1, t2d_2, t2d_h, t2d_h_w, t2d_h_h, s64, s66
            );
            float3 prv_b = eval_branch_bend(
                local_p, w_p_b, prv_w0.xyz, prv_w1.xyz, prv_w2.xyz,
                branch_root_node, seed_hash, p_lod, p_tfade, p_b2z, 1544u,
                rv_B_0, rv_A_1760, t1d_lod, t2d_noise, s65, s67
            );
            prv_wind_d = lerp(prv_b, prv_wind_d, p_lod);
        }
    }

    float3 cur_p = local_p + cur_wind_d;
    float3 prv_p = local_p + prv_wind_d;

    float3 cur_world = float3(
        cur_p.x * cur_w2.x + cur_p.y * cur_w1.x + cur_p.z * cur_w0.x + cur_w_base.x,
        cur_p.x * cur_w2.y + cur_p.y * cur_w1.y + cur_p.z * cur_w0.y + cur_w_base.y,
        cur_p.x * cur_w2.z + cur_p.y * cur_w1.z + cur_p.z * cur_w0.z + cur_w_base.z
    );
    float3 prv_world = float3(
        prv_p.x * prv_w2.x + prv_p.y * prv_w1.x + prv_p.z * prv_w0.x + prv_w_base.x,
        prv_p.x * prv_w2.y + prv_p.y * prv_w1.y + prv_p.z * prv_w0.y + prv_w_base.y,
        prv_p.x * prv_w2.z + prv_p.y * prv_w1.z + prv_p.z * prv_w0.z + prv_w_base.z
    );

    float4 vp_c0 = raw_load4f(rv_B_352, 352u);
    float4 vp_c1 = raw_load4f(rv_B_352, 368u);
    float4 vp_c2 = raw_load4f(rv_B_352, 384u);
    float4 vp_c3 = raw_load4f(rv_B_352, 400u);

    float4 pv_c0 = raw_load4f(rv_B_352, 416u);
    float4 pv_c1 = raw_load4f(rv_B_352, 432u);
    float4 pv_c2 = raw_load4f(rv_B_352, 448u);
    float4 pv_c3 = raw_load4f(rv_B_352, 464u);

    float4 cur_clip = cur_world.x * vp_c0 + cur_world.y * vp_c1 + cur_world.z * vp_c2 + vp_c3;
    float4 prv_clip = prv_world.x * pv_c0 + prv_world.y * pv_c1 + prv_world.z * pv_c2 + pv_c3;

    // Hidden instance bitmask cull (lines 14234..14590).
    uint vis_word = raw_load1(rv_B_256, (mat_inst >> 5u) << 2u);
    bool hidden   = (vis_word & (1u << (inst_entry & 31u))) != 0u;
    if (hidden) cur_clip = float4(0.0f, 0.0f, 0.0f, 1.0f);

    // Texture1D palette lookup (lines 14184..14327).
    Texture1D<float4> t1d_col = ResourceDescriptorHeap[heap_slot(tex1d_word)];
    uint t1d_w, t1d_m;
    t1d_col.GetDimensions(0, t1d_w, t1d_m);
    uint w16      = ((t1d_w - 1u) & 0xffffu) + 1u;
    uint sh       = (8u - (w16 & 7u)) & 31u;
    uint num_rows = w16 >> sh;
    uint p_row    = (pal_row >= num_rows) ? (num_rows - 1u) : pal_row;
    float4 col1   = t1d_col.Load(int2(int(p_row * (256u >> sh) + color_b_u8), 0));

    // Normal / Tangent world transform (lines 14200..14575).
    float3 n_use = (dot(local_nrm, local_nrm) < 0.1f) ? float3(0.0f, 0.0f, 1.0f) : local_nrm;
    float3 w_nrm = normalize(n_use.x * cur_w2.xyz + n_use.y * cur_w1.xyz + n_use.z * cur_w0.xyz);
    float3 w_tng = local_tng.x * cur_w2.xyz + local_tng.y * cur_w1.xyz + local_tng.z * cur_w0.xyz;

    float2 taa_sc = raw_load2f(rv_B_320, 68u);
    float4 tc10   = float4(
        (prv_clip.x + prv_clip.w) *  0.5f * taa_sc.x,
        (prv_clip.y + prv_clip.w) * -0.5f * taa_sc.y,
        prv_clip.z,
        prv_clip.w
    );

    MeshOut vout;
    vout.pos  = cur_clip;
    vout.col1 = col1;
    vout.tc0  = tc0;
    vout.tc9  = cur_r0_len;
    vout.tc1  = float3(half(w_nrm.x), half(w_nrm.y), half(w_nrm.z));
    vout.tc4  = float4(half(w_tng.x), half(w_tng.y), half(w_tng.z), half(tang_sign_flip ? -1.0f : 1.0f));
    vout.tc3  = cur_world;
    vout.col2 = col2;
    vout.tc10 = tc10;
    vout.tc17 = tc17;
    verts[tid] = vout;
}
