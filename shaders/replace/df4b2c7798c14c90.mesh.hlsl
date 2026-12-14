// Exact SM 6.6 native mesh shader replacement for df4b2c7798c14c90
// Paired with pixel shader d9fcb8a4425fc59b (vegetation wind, flutter, canopy, deform, mound bend)

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };
SamplerState s0 : register(s0, space0);
ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);
ByteAddressBuffer root3       : register(t3,   space1);

static const uint  HEAP_VIEW_SLOT   = 606783u;
static const uint  VIEW_TITLE_LIMIT = 606782u;
static const uint  NULL_SLOT        = 999999u;
static const uint  SHIFT_MASK       = 2097151u;
static const uint  MAX_BYTE         = 2147483584u;

static const float TWO_PI           = 6.28318530718f;
static const float INV_TWO_PI       = 0.15915494309f;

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

uint table_entry(uint tbl_base, uint off_bytes) {
    uint idx = (tbl_base + off_bytes) >> 5u;
    return table_lists.Load(min(idx << 2u, MAX_BYTE));
}

void make_raw(uint slot_raw, out ByteAddressBuffer buf, out uint base) {
    if ((slot_raw >> 31u) != 0u) {
        buf  = ResourceDescriptorHeap[HEAP_VIEW_SLOT];
        base = slot_raw << 4u;
    } else {
        uint slot = slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT;
        buf  = ResourceDescriptorHeap[slot];
        base = view_shifts.Load(min((slot_raw & SHIFT_MASK) << 2u, MAX_BYTE));
    }
}

void make_cbv(uint slot_raw, out ByteAddressBuffer buf, out uint base) {
    if ((slot_raw >> 31u) != 0u) {
        buf  = ResourceDescriptorHeap[HEAP_VIEW_SLOT];
        base = slot_raw << 4u;
    } else {
        uint slot = slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT;
        buf  = ResourceDescriptorHeap[slot];
        base = 0u;
    }
}

Texture1D<float4> table_tex1d(uint tbl_base, uint off_bytes) {
    uint slot_raw = table_entry(tbl_base, off_bytes);
    return ResourceDescriptorHeap[slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT];
}

Texture2D<float4> table_tex2d(uint tbl_base, uint off_bytes) {
    uint slot_raw = table_entry(tbl_base, off_bytes);
    return ResourceDescriptorHeap[slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT];
}

Texture3D<float4> table_tex3d(uint tbl_base, uint off_bytes) {
    uint slot_raw = table_entry(tbl_base, off_bytes);
    return ResourceDescriptorHeap[slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT];
}

Buffer<float4> table_buf4(uint tbl_base, uint off_bytes) {
    uint slot_raw = table_entry(tbl_base, off_bytes);
    return ResourceDescriptorHeap[slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT];
}

Texture2D<float4> heap_tex2d(uint slot_raw) {
    uint slot = slot_raw <= VIEW_TITLE_LIMIT ? slot_raw : NULL_SLOT;
    return ResourceDescriptorHeap[NonUniformResourceIndex(slot)];
}

uint raw_addr(uint base, uint off) {
    uint sum = base + off;
    return min(sum < base ? off : sum, MAX_BYTE);
}

uint raw_load1(ByteAddressBuffer buf, uint base, uint off) {
    return buf.Load(raw_addr(base, off));
}

uint2 raw_load2(ByteAddressBuffer buf, uint base, uint off) {
    return buf.Load2(raw_addr(base, off));
}

uint3 raw_load3(ByteAddressBuffer buf, uint base, uint off) {
    return buf.Load3(raw_addr(base, off));
}

uint4 raw_load4(ByteAddressBuffer buf, uint base, uint off) {
    return buf.Load4(raw_addr(base, off));
}

float raw_load1f(ByteAddressBuffer buf, uint base, uint off) {
    return asfloat(raw_load1(buf, base, off));
}

float2 raw_load2f(ByteAddressBuffer buf, uint base, uint off) {
    return asfloat(raw_load2(buf, base, off));
}

float3 raw_load3f(ByteAddressBuffer buf, uint base, uint off) {
    return asfloat(raw_load3(buf, base, off));
}

float4 raw_load4f(ByteAddressBuffer buf, uint base, uint off) {
    return asfloat(raw_load4(buf, base, off));
}

uint stream_addr(uint desc, uint vert_idx) {
    uint stride = (desc >> 3u) & 60u;
    uint offset = (desc >> 7u) & 33554428u;
    return min(stride * vert_idx + offset, MAX_BYTE);
}

uint pack_f16_pair(float a, float b) {
    return f32tof16(a) | (f32tof16(b) << 16u);
}

float cos_turns_exact(float t_rad) {
    float turns = t_rad * INV_TWO_PI - trunc(t_rad * INV_TWO_PI);
    float d     = turns - round(turns);
    float c     = cos(d * TWO_PI);
    return (abs(d) == 0.25f) ? 0.0f : c;
}

float sin_turns_exact(float t_rad) {
    float turns = t_rad * INV_TWO_PI - trunc(t_rad * INV_TWO_PI);
    float d     = turns - round(turns);
    float s     = sin(d * TWO_PI);
    return (abs(d) == 0.5f) ? 0.0f : s;
}

float2 hash_bend_dir(float seed) {
    float a0 = 1298.98f * seed - 7823.3f * seed;
    float a1 = 78.233f * seed - 12.9898f * seed;
    float f0 = frac(43758.546875f * sin_turns_exact(a0));
    float f1 = frac(43758.546875f * sin_turns_exact(a1));
    if (f0 >= 1.0f) f0 = asfloat(0x3f7fffffu);
    if (f1 >= 1.0f) f1 = asfloat(0x3f7fffffu);
    return float2(0.5f - f1, 0.5f - f0);
}

uint mul24(uint a, uint b) {
    return (a & 0x00ffffffu) * (b & 0x00ffffffu);
}

uint lcg24(uint v) {
    return (v & 0x00ffffffu) * 12616645u + 1013904223u;
}

float3 unpack_oct_dir(float2 uv_signed) {
    float z = 1.0f - abs(uv_signed.x) - abs(uv_signed.y);
    float t = saturate(-z);
    return normalize(float3(
        uv_signed.x + (uv_signed.x >= 0.0f ? -t : t),
        uv_signed.y + (uv_signed.y >= 0.0f ? -t : t),
        z
    ));
}

float2 pack_oct_unorm(float3 n) {
    float inv_l1 = rcp(abs(n.x) + abs(n.y) + abs(n.z));
    float2 v = n.xy * inv_l1;
    if (n.z < 0.0f) {
        float wrap = saturate(-n.z * inv_l1);
        v.x += (v.x >= 0.0f) ? wrap : -wrap;
        v.y += (v.y >= 0.0f) ? wrap : -wrap;
    }
    return v * 0.5f + 0.5f;
}

struct FrameWindRes {
    Texture3D<float4> tex_box0;
    Texture3D<float4> tex_box1;
    Texture3D<float4> tex_box2;
    Texture3D<float4> tex_box3;
    ByteAddressBuffer rv_wake;
    uint              b_wake;
    uint              off_380;  // 0 for curr, 680 for prev
    uint              time_off; // 1544 for curr, 1548 for prev
};

void eval_wind_frame(FrameWindRes fw,
                     float3 world_pre,
                     float  local_z_scaled,
                     float3 m_c0, float3 m_c1, float3 m_c2,
                     float3 origin_inst,
                     uint b40_sx_bits, uint b40_sy_bits, uint b40_oz_bits,
                     uint seed_vcol_bits, float vcol_x, float leaf_weight,
                     float2 m_z, uint a9e0_0,
                     float gust_scale_c160,
                     ByteAddressBuffer rv_380, uint b_380,
                     ByteAddressBuffer rv_a60, uint b_a60,
                     ByteAddressBuffer rv_6e0, uint b_6e0,
                     ByteAddressBuffer rv_9e0, uint b_9e0,
                     Texture3D<float4> tex_gust_shared,
                     Texture2D<float4> tex_ground0,
                     Texture2D<float4> tex_ground1,
                     Texture2D<float4> tex_ground2,
                     Texture2D<float4> tex_ground_h,
                     Texture1D<float4> tex_flutter1d,
                     Texture2D<float4> tex_flutter2d_a,
                     Texture2D<float4> tex_flutter2d_b,
                     SamplerState s64, SamplerState s65, SamplerState s66, SamplerState s67,
                     float4 c80, float4 c96, float4 c112, float4 c128, float4 c144,
                     float4 a9e0_220, float3 a9e0_236,
                     float bend_gate,
                     out float3 out_disp_dir,
                     out float3 out_disp_leaf,
                     out float4 out_disp_final,
                     out float  out_wind_len) {
    uint f = fw.off_380;

    float  gust_gain = raw_load1f(rv_380, b_380, f + 92u);
    uint   w_flags   = raw_load1(rv_380, b_380, f + 140u);
    float  w_gust_g  = gust_gain * gust_scale_c160;
    bool   gust_en   = (w_gust_g > 0.0f) && (((w_flags >> 1u) & 1u) != 0u);
    float  box_blend = 0.0f;
    float  w_g       = 0.0f;
    float3 box_xyz   = 0.0f;

    if ((w_flags & 4u) == 0u) {
        // Box 2 (tex_box1)
        float3 o2    = raw_load3f(rv_380, b_380, f + 296u);
        float3 inv2  = raw_load3f(rv_380, b_380, f + 332u);
        float  sc2   = raw_load1f(rv_380, b_380, f + 348u);
        float3 uvw2  = (world_pre - o2) * inv2 * sc2;
        float3 dc2   = uvw2 - 0.5f;
        if (abs(dc2.x) <= 0.5f && abs(dc2.y) <= 0.5f && abs(dc2.z) <= 0.5f) {
            box_blend = saturate(-5.0f * (max(max(abs(dc2.x), abs(dc2.y)), abs(dc2.z)) - 0.5f));
            box_xyz   = fw.tex_box1.SampleLevel(s64, uvw2, 0.0f).xyz;
            if (gust_en) {
                float  ga    = tex_gust_shared.SampleLevel(s64, uvw2, 0.0f).x;
                float  p96   = raw_load1f(rv_380, b_380, f + 96u);
                float  p372  = raw_load1f(rv_380, b_380, f + 372u);
                float  t_g   = (2.0f - p96) - length(box_xyz) * rcp(p372);
                float  g_exp = 1.0f - exp(log(1.0f - ga) * rcp(clamp(t_g, 0.001f, 1.0f)));
                w_g = saturate(g_exp * w_gust_g);
            }
        }
    } else {
        // Box 3 (tex_box0)
        float3 o3    = raw_load3f(rv_380, b_380, f + 488u);
        float3 inv3  = raw_load3f(rv_380, b_380, f + 524u);
        float  sc3   = raw_load1f(rv_380, b_380, f + 540u);
        float3 uvw3  = (world_pre - o3) * inv3 * sc3;
        float3 dc3   = uvw3 - 0.5f;
        if (abs(dc3.x) <= 0.5f && abs(dc3.y) <= 0.5f && abs(dc3.z) <= 0.5f) {
            box_blend = saturate(-10.0f * (max(max(abs(dc3.x), abs(dc3.y)), abs(dc3.z)) - 0.5f));
            float4 s3 = fw.tex_box0.SampleLevel(s64, uvw3, 0.0f);
            box_xyz   = s3.xyz;
            w_g       = saturate(s3.w * w_gust_g);
        }
    }

    if (w_g > 0.0f) {
        // Box 1 gust blend (tex_box2)
        float  g1    = raw_load1f(rv_380, b_380, f + 292u);
        float3 o1    = raw_load3f(rv_380, b_380, f + 584u);
        float3 inv1  = raw_load3f(rv_380, b_380, f + 620u);
        float  sc1   = raw_load1f(rv_380, b_380, f + 636u);
        float3 uvw1  = (world_pre - o1) * inv1 * sc1;
        float3 s1    = fw.tex_box2.SampleLevel(s64, uvw1, 0.0f).xyz;
        box_xyz      = lerp(box_xyz, s1 * g1, w_g);
        box_blend    = 1.0f;
    }

    if (box_blend < 1.0f) {
        // Box 0 (tex_box3)
        float3 o0    = raw_load3f(rv_380, b_380, f + 392u);
        float3 inv0  = raw_load3f(rv_380, b_380, f + 428u);
        float  sc0   = raw_load1f(rv_380, b_380, f + 444u);
        float3 uvw0  = (world_pre - o0) * inv0 * sc0;
        float3 dc0   = uvw0 - 0.5f;
        if (abs(dc0.x) <= 0.5f && abs(dc0.y) <= 0.5f && abs(dc0.z) <= 0.5f) {
            float3 s0_v   = fw.tex_box3.SampleLevel(s64, uvw0, 0.0f).xyz;
            float4 mat0   = raw_load4f(rv_380, b_380, f + 160u);
            float2 lr0    = raw_load2f(rv_380, b_380, f + 176u);
            float  rot0   = raw_load1f(rv_380, b_380, f + 288u);
            float  h_sc   = lerp(lr0.x, lr0.y, saturate(world_pre.z * mat0.w));
            float3 m_s    = mat0.xyz * h_sc;
            float3 r_prev = box_xyz - m_s;
            float3 r_b0   = s0_v - m_s;
            float3 v_rot0 = m_s + rot0 * r_b0;
            float3 v_rot1 = r_prev - rot0 * r_b0;
            box_xyz       = lerp(v_rot0, v_rot1, box_blend);
            box_blend     = saturate(-10.0f * (max(max(abs(dc0.x), abs(dc0.y)), abs(dc0.z)) - 0.5f));
        }
    }

    // Wake volumes (tex_ground0/1/2 + fw.rv_wake)
    uint wake_cnt = raw_load1(rv_380, b_380, f + 284u);
    if (wake_cnt != 0u) {
        float3 g_o     = raw_load3f(rv_380, b_380, f + 184u);
        float4 g_m     = raw_load4f(rv_380, b_380, f + 200u);
        float2 g_sc    = raw_load2f(rv_380, b_380, f + 216u);
        float2 g_uv    = float2((world_pre.x - g_o.x) * g_m.z, (world_pre.y - g_o.y) * g_m.z);
        float3 g0_s    = tex_ground0.SampleLevel(s65, g_uv, 0.0f).xyz;
        float3 wake_b  = float3(g0_s.y * g_sc.x, g0_s.z * g_sc.y, g0_s.x * g_m.w);

        float  g_amp   = raw_load1f(rv_380, b_380, f + 196u);
        float3 g1_s    = tex_ground1.SampleLevel(s65, g_uv, 0.0f).xyz;
        float3 g1_v    = g1_s * 2.0f - 1.0f;
        float  g1_l2   = dot(g1_v, g1_v);
        float3 g1_n    = (g1_l2 > 0.001f) ? (g1_v * rsqrt(g1_l2)) : 0.0f;
        float3 wake_g  = float3(g_amp * g1_v.x, g_amp * g1_v.y, 0.0f);

        float3 max_w   = 0.0f;
        float3 best_d  = 0.0f;
        uint   wk_n    = min(wake_cnt, 256u);
        for (uint wi = 0u; wi < wk_n; ++wi) {
            uint   w_off   = wi * 60u;
            float4 w_rect  = raw_load4f(fw.rv_wake, fw.b_wake, w_off + 0u);
            float4 w_mat   = raw_load4f(fw.rv_wake, fw.b_wake, w_off + 16u);
            float  w_g0    = raw_load1f(fw.rv_wake, fw.b_wake, w_off + 32u);
            float  w_u_s   = raw_load1f(fw.rv_wake, fw.b_wake, w_off + 36u);
            float2 w_r_s   = raw_load2f(fw.rv_wake, fw.b_wake, w_off + 40u);
            float2 w_z_s   = raw_load2f(fw.rv_wake, fw.b_wake, w_off + 52u);

            float2 d_w     = float2((world_pre.x - w_rect.x) + wake_g.x, (world_pre.y - w_rect.y) + wake_g.y);
            float  dz_w    = world_pre.z - w_rect.z;
            float  t_x     = w_mat.x * d_w.y + w_rect.w * d_w.x;
            float  t_y     = w_r_s.x * d_w.y + w_u_s * d_w.x;
            float  q_x     = -w_mat.y * dz_w - t_x;
            float  q_y     = w_r_s.y * dz_w + t_y;
            float2 uv_wk   = float2(q_y * w_z_s.x, q_x * w_z_s.x);
            float3 s_wk    = tex_ground2.SampleLevel(s65, uv_wk, 0.0f).xyz;
            float3 contrib = float3(s_wk.x * wake_b.z, s_wk.y * wake_b.y, s_wk.z * wake_b.x) * w_z_s.y * g1_n;
            max_w          = max(max_w, contrib);
            if (abs(w_mat.z) > abs(best_d.x)) best_d.x = w_mat.z;
            if (abs(w_mat.w) > abs(best_d.y)) best_d.y = w_mat.w;
            if (abs(w_g0)    > abs(best_d.z)) best_d.z = w_g0;
        }
        float w_sum = max_w.x + max_w.y + max_w.z;
        box_xyz    += w_sum * float3(best_d.x, best_d.y, best_d.z);
    }

    // Ground height slope + radial wind volumes (rv_a60)
    if (box_blend < 1.0f) {
        uint gw = 0u, gh = 0u, g_levels = 0u;
        tex_ground_h.GetDimensions(0, gw, gh, g_levels);
        uint2  g_dim_m1 = uint2(gw - 1u, gh - 1u);

        uint   g_cnt  = raw_load1(rv_380, b_380, f + 0u);
        float4 g_box  = raw_load4f(rv_380, b_380, f + 160u);
        float2 g_hr   = raw_load2f(rv_380, b_380, f + 176u);
        float3 g_o    = raw_load3f(rv_380, b_380, f + 236u);
        float4 g_sc   = raw_load4f(rv_380, b_380, f + 256u);
        float2 g_g2   = raw_load2f(rv_380, b_380, f + 272u);

        float2 d_xy   = world_pre.xy - g_o.xy;
        float2 uv_gh  = float2(d_xy.x * g_sc.y, 1.0f - d_xy.y * g_sc.z);
        float4 h4     = tex_ground_h.Gather(s0, uv_gh);
        float2 f_uv   = frac(float2(float(g_dim_m1.x) * uv_gh.x - 0.5f,
                                    float(g_dim_m1.y) * uv_gh.y - 0.5f));
        if (f_uv.x >= 1.0f) f_uv.x = asfloat(0x3f7fffffu);
        if (f_uv.y >= 1.0f) f_uv.y = asfloat(0x3f7fffffu);

        float h_y0 = lerp(h4.w, h4.z, f_uv.x);
        float h_y1 = lerp(h4.x, h4.y, f_uv.x);
        float h_s  = lerp(h_y0, h_y1, f_uv.y);
        float h_w  = g_sc.w * h_s + g_o.z;

        float d_w_z   = lerp(g_hr.x, g_hr.y, saturate(g_box.w * world_pre.z));
        float3 g_base = g_box.xyz * d_w_z;

        float3 gv_acc = 0.0f;
        uint   vcnt   = min(g_cnt, 256u);
        for (uint gi = 0u; gi < vcnt; ++gi) {
            uint   go      = gi * 144u;
            float3 vo      = raw_load3f(rv_a60, b_a60, go + 0u);
            float4 v24     = raw_load4f(rv_a60, b_a60, go + 24u);
            float3 v40     = raw_load3f(rv_a60, b_a60, go + 40u);
            float3 v52     = raw_load3f(rv_a60, b_a60, go + 52u);
            float2 v64     = raw_load2f(rv_a60, b_a60, go + 64u);
            float4 v72     = raw_load4f(rv_a60, b_a60, go + 72u);
            float4 v88     = raw_load4f(rv_a60, b_a60, go + 88u);
            float  v104    = raw_load1f(rv_a60, b_a60, go + 104u);
            float3 v112    = raw_load3f(rv_a60, b_a60, go + 112u);
            float  v_gain  = raw_load1f(rv_a60, b_a60, go + 128u);
            float  v_lods  = raw_load1f(rv_a60, b_a60, go + 132u);
            uint   v_mode  = raw_load1(rv_a60, b_a60, go + 136u);
            uint   v_slot  = raw_load1(rv_a60, b_a60, go + 140u);

            float3 vd      = world_pre - vo;
            float2 v_uv    = float2(v24.x * vd.x, 1.0f - v24.y * vd.y);
            float3 vs      = heap_tex2d(v_slot).SampleLevel(s64, v_uv, v_lods * vd.z).xyz;
            float  ux      = saturate((vs.x - v64.x) * v72.z);
            float  uy      = saturate((vs.y - v64.y) * v72.w);
            float  uz      = saturate((vs.z - v72.x) * v88.x);
            float3 vv      = float3(ux * v112.x + v88.z, uy * v112.y + v88.w, uz * v112.z + v104);
            if (v_mode == 1u) {
                float l2 = dot(vv.xy, vv.xy);
                vv.xy = (l2 > 0.0001f) ? (vv.xy * rsqrt(l2)) : 0.0f;
            } else if (v_mode == 2u) {
                float l2 = dot(vv, vv);
                vv = (l2 > 0.0001f) ? (vv * rsqrt(l2)) : 0.0f;
            }
            float z_dn = saturate(((world_pre.z - h_w) - v52.y) * v52.z);
            float z_up = saturate(((h_w - world_pre.z) + v40.z) * v52.x);
            float w_at = 1.0f - max(z_dn, z_up);
            float w_ds = (z_dn > 0.0f) ? (v40.x * z_dn) : (v24.w * z_up);
            float w_in = (z_dn < 1.0f) ? v_gain : 0.0f;
            gv_acc.x += w_ds * vv.x * w_in;
            gv_acc.y += w_ds * vv.y * w_in;
            gv_acc.z += v40.y * vv.z * w_at * w_in;
        }
        float3 gw_tot = g_base + gv_acc;
        float  dh_du  = lerp(h4.z - h4.w, h4.y - h4.x, f_uv.y);
        float  dh_dv  = lerp(h4.x - h4.w, h4.y - h4.z, f_uv.x);
        float3 n_sl   = float3(-2.0f * g_g2.x * g_g2.y * dh_du, 2.0f * g_g2.x * g_g2.y * dh_dv, -4.0f * g_g2.x * g_sc.w);
        float3 gw_proj = gw_tot;
        float  ng_l2  = dot(n_sl, n_sl);
        float3 n_sln  = (ng_l2 > 0.001f) ? (n_sl * rsqrt(ng_l2)) : 0.0f;
        float3 gw_t   = gw_tot - n_sln * dot(n_sln, gw_tot);
        float  tl2    = dot(gw_t, gw_t);
        if (tl2 > 0.001f) {
            gw_proj = gw_t * rsqrt(tl2) * length(gw_tot);
        }
        float3 g_224 = raw_load3f(rv_380, b_380, f + 224u);
        float  g_t   = g_224.z * saturate((g_224.x + (h_w - world_pre.z)) * g_224.y);
        box_xyz = lerp(lerp(gw_tot, gw_proj, g_t), box_xyz, box_blend);
    }

    // Wind direction & length
    float  w_l2  = dot(box_xyz, box_xyz);
    float  w_len = sqrt(w_l2);
    float3 w_dir = (w_l2 > 0.001f) ? (box_xyz * rsqrt(w_l2)) : 0.0f;
    out_wind_len   = w_len;
    out_disp_leaf  = 0.0f;
    out_disp_dir   = w_dir;
    out_disp_final = float4(0.0f, 0.0f, 0.0f, 0.0f);
}

void eval_wind_and_flutter(FrameWindRes fw,
                           float3 world_pre,
                           float  local_z_scaled,
                           float3 m_c0, float3 m_c1, float3 m_c2,
                           float3 origin_inst,
                           uint b40_sx_bits, uint b40_sy_bits, uint b40_oz_bits,
                           uint seed_vcol_bits, float vcol_x, float leaf_weight,
                           float2 m_z, uint a9e0_0,
                           float gust_scale_c160,
                           ByteAddressBuffer rv_380, uint b_380,
                           ByteAddressBuffer rv_a60, uint b_a60,
                           ByteAddressBuffer rv_6e0, uint b_6e0,
                           ByteAddressBuffer rv_9e0, uint b_9e0,
                           Texture3D<float4> tex_gust_shared,
                           Texture2D<float4> tex_ground0,
                           Texture2D<float4> tex_ground1,
                           Texture2D<float4> tex_ground2,
                           Texture2D<float4> tex_ground_h,
                           Texture1D<float4> tex_flutter1d,
                           Texture2D<float4> tex_flutter2d_a,
                           Texture2D<float4> tex_flutter2d_b,
                           SamplerState s64, SamplerState s65, SamplerState s66, SamplerState s67,
                           float4 c64, float4 c80, float4 c96, float4 c112, float4 c128, float4 c144,
                           float4 a9e0_220, float3 a9e0_236,
                           float bend_gate,
                           out float3 out_disp_dir,
                           out float3 out_disp_leaf,
                           out float4 out_disp_final,
                           out float  out_wind_len) {
    float3 w_dir_raw;
    float3 dummy_leaf;
    float4 dummy_final;
    eval_wind_frame(fw, world_pre, local_z_scaled, m_c0, m_c1, m_c2, origin_inst,
                    b40_sx_bits, b40_sy_bits, b40_oz_bits, seed_vcol_bits, vcol_x, leaf_weight,
                    m_z, a9e0_0, gust_scale_c160, rv_380, b_380, rv_a60, b_a60, rv_6e0, b_6e0, rv_9e0, b_9e0,
                    tex_gust_shared, tex_ground0, tex_ground1, tex_ground2, tex_ground_h,
                    tex_flutter1d, tex_flutter2d_a, tex_flutter2d_b,
                    s64, s65, s66, s67, c80, c96, c112, c128, c144, a9e0_220, a9e0_236,
                    bend_gate, w_dir_raw, dummy_leaf, dummy_final, out_wind_len);

    float w_len = out_wind_len;
    float time_val = raw_load1f(rv_6e0, b_6e0, fw.time_off);
    float t_turns  = time_val * INV_TWO_PI;

    // 3D leaf flutter (c64.y != 0)
    float3 disp_leaf = 0.0f;
    if (asuint(c64.y) != 0u) {
        uint  h0 = lcg24(b40_sx_bits);
        uint  h1 = lcg24(b40_sy_bits);
        uint  h2 = lcg24(seed_vcol_bits);
        uint  h3 = lcg24(b40_oz_bits);
        uint  s0 = mul24(h1, h2) + h0;
        uint  s1 = mul24(s0, h3) + h1;
        uint  s2 = mul24(s0, s1) + h2;
        uint  s3 = mul24(s1, s2) + h3;
        uint  a0 = s0 ^ (s0 >> 12u);
        uint  a1 = s1 ^ (s1 >> 12u);
        uint  a2 = s2 ^ (s2 >> 12u);
        uint  a3 = s3 ^ (s3 >> 12u);
        uint  b0 = mul24(a1, a3) + a0;
        uint  b1 = mul24(b0, a2) + a1;
        uint  b2 = mul24(b0, b1) + a2;
        uint  b3 = mul24(b1, b2) + a3;
        uint  c0 = lcg24(b0);
        uint  c1 = lcg24(b1);
        uint  c2 = lcg24(b2);
        uint  c3 = lcg24(b3);
        uint  d0 = mul24(c1, c3) + c0;
        uint  d1 = mul24(c0, c2) + c1;
        uint  d2 = mul24(d0, d1) + c2;
        uint  d3 = mul24(d1, d2) + c3;
        uint  e0 = d0 ^ (d0 >> 12u);
        uint  e1 = d1 ^ (d1 >> 12u);
        uint  e2 = d2 ^ (d2 >> 12u);
        uint  e3 = d3 ^ (d3 >> 12u);
        uint  f0 = mul24(e1, e3) + e0;
        uint  f1 = mul24(f0, e2) + e1;

        float2 uv_off  = float2(float(b0 & 0x00ffffffu), float(b1 & 0x00ffffffu)) * 5.9604645e-08f;
        float2 rnd_dir = normalize(float2(float(f0 & 0x00ffffffu), float(f1 & 0x00ffffffu)) * 1.1920929e-07f - 1.0f);

        float  t_wind  = saturate((w_len - c80.x) / (c80.y - c80.x));
        float  w_f     = tex_flutter1d.SampleLevel(s65, t_wind, 0.0f).y;

        float  phase0  = 0.01f * c80.z * (c112.z * vcol_x + t_turns);
        float  phase1  = 0.01f * c80.w * (c112.z * vcol_x + t_turns);
        float2 uv0     = uv_off + phase0 * rnd_dir;
        float2 uv1     = uv_off + phase1 * rnd_dir;

        float3 n0      = tex_flutter2d_a.SampleLevel(s67, uv0, 0.0f).xyz * 2.0f - 1.0f;
        float3 n1      = tex_flutter2d_a.SampleLevel(s67, uv1, 0.0f).xyz * 2.0f - 1.0f;
        float3 nl      = lerp(n0, n1, w_f);

        float  amp_x   = (0.01f * vcol_x) * lerp(c96.z, c96.w, w_f);
        float  amp_y   = (0.01f * vcol_x) * lerp(c112.x, c112.y, w_f);
        float  amp_z   = (0.01f * vcol_x) * lerp(c96.x, c96.y, w_f);

        disp_leaf = (amp_x * nl.x) * m_c0 + (amp_y * nl.y) * m_c1 + (amp_z * nl.z) * m_c2;
    }
    out_disp_leaf = disp_leaf;

    // Micro / canopy flutter (c112.w != 0)
    float3 disp_dir = w_dir_raw;
    float  disp_mag = 0.0f;
    if (asuint(c112.w) != 0u) {
        float3 p_base = origin_inst + m_c2;
        uint   h0 = lcg24(seed_vcol_bits);
        uint   h1 = lcg24(asuint(p_base.x));
        uint   h2 = lcg24(asuint(p_base.y));
        uint   h3 = lcg24(asuint(p_base.z));
        uint   s0 = mul24(h2, h0) + h1;
        uint   s1 = mul24(s0, h3) + h2;
        uint   s2 = mul24(s0, s1) + h3;
        uint   s3 = mul24(s1, s2) + h0;
        uint   a0 = s0 ^ (s0 >> 12u);
        uint   a1 = s1 ^ (s1 >> 12u);
        uint   a2 = s2 ^ (s2 >> 12u);
        uint   a3 = s3 ^ (s3 >> 12u);
        uint   b0 = mul24(a0, a2) + a1;
        uint   b1 = mul24(b0, a3) + a2;
        uint   b2 = mul24(b0, b1) + a3;
        uint   b3 = mul24(b1, b2) + a0;
        uint   c0 = lcg24(b0);
        uint   c1 = lcg24(b1);
        uint   c2 = lcg24(b2);
        uint   c3 = lcg24(b3);
        uint   d0 = mul24(c1, c3) + c0;
        uint   d1 = mul24(c0, c2) + c1;
        uint   d2 = mul24(d0, d1) + c2;
        uint   d3 = mul24(d1, d2) + c3;
        uint   e0 = d0 ^ (d0 >> 12u);
        uint   e1 = d1 ^ (d1 >> 12u);
        uint   e2 = d2 ^ (d2 >> 12u);
        uint   e3 = d3 ^ (d3 >> 12u);
        uint   f0 = mul24(e0, e3) + e1;
        uint   f1 = mul24(f0, e2) + e0;

        float2 uv_off  = float2(float(b0 & 0x00ffffffu), float(b1 & 0x00ffffffu)) * 5.9604645e-08f;
        float2 rnd_dir = normalize(float2(float(f0 & 0x00ffffffu), float(f1 & 0x00ffffffu)) * 1.1920929e-07f - 1.0f);

        float br_w     = 1.0f - leaf_weight;
        float phase0   = 0.01f * c128.z * (c144.z * br_w + t_turns);
        float phase1   = 0.01f * c128.w * (c144.z * br_w + t_turns);

        float  t_w     = saturate((w_len - c128.x) / (c128.y - c128.x));
        float  w_1d    = tex_flutter1d.SampleLevel(s65, t_w, 0.0f).x;
        float2 uv0     = uv_off + phase0 * rnd_dir;
        float2 uv1     = uv_off + phase1 * rnd_dir;
        float  s0_z    = tex_flutter2d_a.SampleLevel(s67, uv0, 0.0f).z;
        float  s1_z    = tex_flutter2d_a.SampleLevel(s67, uv1, 0.0f).z;
        float  w_amp   = lerp(c144.x * s0_z, c144.y * s1_z, w_1d);
        disp_mag       = ((c144.w + 1.0f) * leaf_weight * w_amp) / (c144.w + leaf_weight);

        if ((a9e0_0 & 4u) == 0u) {
            float3 g_o   = raw_load3f(rv_380, b_380, fw.off_380 + 160u);
            float  s_m   = sin_turns_exact(br_w) * 0.5f + 0.5f;
            float  c_m   = cos_turns_exact(br_w) * 0.5f + 0.5f;
            float  ph_m  = 0.01f * a9e0_220.z * br_w;
            float2 uv_m  = float2(a9e0_220.y * origin_inst.x - g_o.x * ph_m,
                                  a9e0_220.y * origin_inst.y - g_o.y * ph_m);
            float3 sm    = tex_flutter2d_b.SampleLevel(s66, uv_m, 0.0f).xyz;
            float  m_v   = sm.x + ((sm.y - sm.x) + s_m * (sm.z - sm.y)) * c_m;
            float  z_le  = lerp(c128.x, c128.y, a9e0_220.x);
            float  t_lm  = saturate((w_len - z_le) / (c128.y - z_le));
            float  th_v  = saturate((local_z_scaled - m_z.x) / (m_z.y - m_z.x));
            float  p_v   = exp(log(th_v) * (a9e0_236.x * m_v + 1.0f));
            float  m_w   = m_v * t_lm * p_v;

            disp_dir = normalize(lerp(g_o, w_dir_raw, a9e0_236.y));
            disp_mag = disp_mag + m_w * (a9e0_236.z * a9e0_220.w - disp_mag * a9e0_220.w);
        }
    }

    out_disp_dir   = disp_dir;
    float  d_amp   = disp_mag * bend_gate;
    float3 bent_d  = normalize(d_amp * disp_dir + m_c2);
    out_disp_final = float4(bent_d, d_amp);
}

void find_best_deform(ByteAddressBuffer rv_def, uint b_def,
                      ByteAddressBuffer rv_780, uint b_780, uint mat_off,
                      uint count_off, uint list_off,
                      float3 ref_pos, float3 up_dir, float dot_ref_up,
                      float c240_w, float c192_y,
                      out float out_rad, out float out_amt, out float2 out_dir, out uint out_flag) {
    out_rad  = 0.15f;
    out_amt  = 0.0f;
    out_dir  = float2(1.0f, 1.0f);
    out_flag = 0u;

    int cnt = asint(raw_load1(rv_780, b_780, mat_off + count_off));
    if (cnt <= 0) return;

    float c_rad_scale = 1.0f - saturate(dot_ref_up);
    float lim_amt     = clamp(1.0f - c192_y, 0.2f, 1.0f);
    uint  n_loop      = min((uint)cnt, 256u);

    for (uint i = 0u; i < n_loop; ++i) {
        uint word = raw_load1(rv_780, b_780, mat_off + list_off + (i & ~3u));
        uint idx  = (word >> ((i & 3u) * 8u)) & 0xffu;
        uint off  = idx * 60u;

        uint   d_flags = raw_load1(rv_def, b_def, off + 56u);
        float3 v_pos   = raw_load3f(rv_def, b_def, off + 0u);
        if ((d_flags & 2u) != 0u) {
            if (c240_w == 0.0f || dot(v_pos, up_dir) - dot_ref_up < -0.2f) continue;
        }

        float4 v_dir = raw_load4f(rv_def, b_def, off + 12u);
        float2 v_r   = raw_load2f(rv_def, b_def, off + 44u);
        float  v_str = raw_load1f(rv_def, b_def, off + 28u);

        float2 d_xy  = v_pos.xy - ref_pos.xy;
        float  dz    = max(0.0f, v_pos.z - ref_pos.z);
        float  d2    = dot(d_xy, d_xy);
        float  rad   = sqrt(d2 + dz * dz);
        float2 n2    = d_xy * rsqrt(d2);

        float  off_z  = ((d_flags & 8u) == 0u) ? (0.1f * c_rad_scale) : 0.0f;
        float  t_ax   = saturate((v_dir.z - off_z) / v_dir.w - 1.0f);
        float  proj_d = dot(ref_pos - v_pos, v_dir.xyz);
        float3 delta  = float3(ref_pos.x - v_pos.x, ref_pos.y - v_pos.y, max(0.0f, ref_pos.z - v_pos.z));
        float3 diff_p = delta - v_dir.xyz * clamp(proj_d, 0.0f, 1.0f);
        float  dist   = length(diff_p);
        float  w_vol  = 1.0f;
        if (dist > 0.0f) {
            float3 dp_n = diff_p / dist;
            float  ax   = abs(dot(dp_n, v_dir.xyz));
            float  r_sc = (-0.25f - 0.5f * t_ax) * ax + 1.0f;
            float  r_d  = ((d_flags & 4u) != 0u) ? v_r.y : v_r.x;
            w_vol       = 1.0f - saturate((dist - r_sc * v_dir.w) / r_d);
        }
        float amt = v_str * w_vol;
        if ((d_flags & 4u) != 0u) {
            amt = v_str * amt * lim_amt;
        }
        if (amt > out_amt) {
            out_amt  = amt;
            out_rad  = rad;
            out_dir  = n2;
            out_flag = d_flags & 1u;
        }
    }
}

void apply_deform_pass2(ByteAddressBuffer rv_def, uint b_def,
                        ByteAddressBuffer rv_780, uint b_780, uint mat_off,
                        uint count_off, uint list_off,
                        float3 ref_pos, float3 up_dir, float dot_ref_up,
                        float b40_sc, float local_z_scaled, float c240_w, float c192_y,
                        float u48_z, float3 base_xy,
                        float2 best_dir, float best_amt, float best_rad, float fade_m, float mound_blend,
                        float a9e0_148,
                        inout float3 pos_wind, float3 inst_origin) {
    int cnt = asint(raw_load1(rv_780, b_780, mat_off + count_off));
    if (cnt > 0) {
        float rad_fac = 0.5f * dot_ref_up + 1.0f;
        float lim     = clamp(1.0f - c192_y, 0.2f, 1.0f);
        uint  n_loop  = min((uint)cnt, 256u);

        for (uint i = 0u; i < n_loop; ++i) {
            uint word = raw_load1(rv_780, b_780, mat_off + list_off + (i & ~3u));
            uint idx  = (word >> ((i & 3u) * 8u)) & 0xffu;
            uint off  = idx * 60u;

            uint d_flags = raw_load1(rv_def, b_def, off + 56u);
            if ((d_flags & 2u) != 0u && c240_w == 0.0f) continue;

            float4 d_0  = raw_load4f(rv_def, b_def, off + 0u);  // v0, v4, v8, v12
            float4 d_16 = raw_load4f(rv_def, b_def, off + 16u); // v16, v20, v24, v28
            float2 d_32 = raw_load2f(rv_def, b_def, off + 32u); // v32, v36
            float  d_52 = raw_load1f(rv_def, b_def, off + 52u); // v52

            float  rx   = ((d_flags & 8u) == 0u) ? d_16.y : (d_16.y * rad_fac);
            float  ry   = ((d_flags & 8u) == 0u) ? d_16.z : (d_16.z * rad_fac);
            float  dx   = d_0.x - ref_pos.x;
            float  dy   = d_0.y - ref_pos.y;
            float  l2   = dx * dx + dy * dy;
            float  invl = rsqrt(l2);
            float  l_xy = sqrt(l2);
            float  nx   = invl * dy;
            float  ny   = invl * dx;

            float  k_x  = (-a9e0_148) * nx + d_32.y;
            float  k_y  = (-a9e0_148) * ny + d_32.x;
            float  k_d  = d_0.w * ny + d_16.x * nx;
            float  denom = k_d * k_d * (rx - ry) + ry;
            float  w_r   = saturate(1.0f - l_xy * rcp(denom));
            float  w_z   = saturate(1.0f - (d_0.z - ref_pos.z) * rcp(d_52));
            float  amt   = w_r * u48_z * abs(d_16.w) * w_z;

            if (amt > 0.0f) {
                float  inv_k  = rsqrt(k_x * k_x + k_y * k_y);
                float2 dir_b  = float2(k_x * inv_k, k_y * inv_k);
                if (d_16.w < 0.0f) dir_b = -dir_b;

                float  u_proj = up_dir.x * dir_b.y + up_dir.y * dir_b.x;
                float3 proj   = float3(dir_b.y - u_proj * up_dir.x, dir_b.x - u_proj * up_dir.y, up_dir.z * u_proj);
                float  inv_p  = rsqrt(dot(proj, proj));
                float  w_bend = saturate(((d_flags & 4u) != 0u) ? (amt * abs(d_16.w) * lim) : amt);
                float  half_c = 1.0f - 0.5f * saturate(1.3333334f * amt);
                float3 target = float3(
                    base_xy.x + (proj.x * inv_p * local_z_scaled) * half_c,
                    base_xy.y + (proj.y * inv_p * local_z_scaled) * half_c,
                    (base_xy.z + 0.05f) - proj.z * inv_p * local_z_scaled
                );
                pos_wind = lerp(pos_wind, target, w_bend);
            }
        }
    }

    float bend_w = 0.99f * fade_m * best_amt;
    if (bend_w > 0.0f) {
        float3 rel_p  = pos_wind - inst_origin;
        float  dot_bu = dot(up_dir.xy, best_dir.yx);
        float3 proj   = float3(best_dir.y, best_dir.x, 0.0f) - dot_bu * up_dir;
        float3 p_sc   = proj * local_z_scaled;
        float  inv_lp = rsqrt(dot(proj, proj));
        float  half_c = 1.0f - 0.5f * saturate(6.6666665f * bend_w);
        float  dot_pu = dot(rel_p, up_dir);
        float  pz_c   = pos_wind.z - up_dir.z * dot_pu;
        float  pz_m   = min(inst_origin.z, pz_c);
        float3 disp_b = float3(
            p_sc.x * inv_lp * half_c - dot_pu * up_dir.x,
            p_sc.y * inv_lp * half_c - dot_pu * up_dir.y,
            (pz_c - pz_m) * mound_blend + (p_sc.z * inv_lp + (pz_m + (mound_blend * -0.01f + 0.03f) - pz_c))
        );
        pos_wind += disp_b * bend_w;
    }
}

void apply_mound_bend(float bend_w, float mound_blend, float local_z_scaled,
                      float2 bend_dir, bool bend_flag,
                      float3 up_dir, float3 inst_origin,
                      inout float3 pos_curr, inout float3 pos_prev) {
    float  half_c = 1.0f - 0.5f * saturate(1.3333334f * bend_w);
    float  dot_bu = up_dir.x * bend_dir.y + up_dir.y * bend_dir.x;
    float3 proj   = float3(bend_dir.x - dot_bu * up_dir.x, bend_dir.y - dot_bu * up_dir.y, -(up_dir.z * dot_bu));
    float  inv_lp = rsqrt(dot(proj, proj));
    float3 p_sc   = proj * local_z_scaled;
    float  z_cap  = bend_flag ? 0.0f : (mound_blend * -0.01f + 0.03f);

    float3 d_c    = pos_curr - inst_origin;
    float  dot_c  = dot(d_c, up_dir);
    float  pzc    = pos_curr.z - up_dir.z * dot_c;
    float  pzc_m  = min(inst_origin.z, pzc);
    float3 disp_c = float3(
        p_sc.x * inv_lp * half_c - dot_c * up_dir.x,
        p_sc.y * inv_lp * half_c - dot_c * up_dir.y,
        (pzc - pzc_m) * mound_blend + (p_sc.z * inv_lp + (pzc_m + z_cap - pzc))
    );
    pos_curr += disp_c * bend_w;

    float3 d_p    = pos_prev - inst_origin;
    float  dot_p  = dot(d_p, up_dir);
    float  pzp    = pos_prev.z - up_dir.z * dot_p;
    float  pzp_m  = min(inst_origin.z, pzp);
    float3 disp_p = float3(
        p_sc.x * inv_lp * half_c - dot_p * up_dir.x,
        p_sc.y * inv_lp * half_c - dot_p * up_dir.y,
        (pzp - pzp_m) * mound_blend + (p_sc.z * inv_lp + (pzp_m + z_cap - pzp))
    );
    pos_prev += disp_p * bend_w;
}

[OutputTopology("triangle")]
[NumThreads(128, 1, 1)]
void main(
    uint tid : SV_GroupThreadID,
    uint gid : SV_GroupID,
    out vertices VertexOut verts[128],
    out indices  uint3     tris[128]
) {
    uint tbl_A = ud[2].x;
    uint tbl_B = ud[2].y;
    uint tbl_C = ud[2].z;
    uint ud3y  = ud[3].y;

    ByteAddressBuffer rv_B_20; uint b_B_20;
    make_raw(table_entry(tbl_B, 0x20u), rv_B_20, b_B_20);
    ByteAddressBuffer rv_B_60; uint b_B_60;
    make_raw(table_entry(tbl_B, 0x60u), rv_B_60, b_B_60);

    uint meshlets_per_inst = raw_load1(rv_B_60, b_B_60, 0u) & 131071u;
    uint inst_shift        = ud3y >> 29u;

    uint num_verts   = 0u;
    uint num_prims   = 0u;
    uint vert_in_sub = tid;
    uint prim_in_sub = tid;
    uint sub_i_v     = 0u;
    uint sub_i_p     = 0u;
    uint inst_base   = gid;

    if (inst_shift == 0u) {
        uint meshlet_id = gid % meshlets_per_inst;
        uint2 m0 = raw_load2(rv_B_20, b_B_20, 12u + (meshlet_id << 4u));
        num_verts = (m0.x & 127u) + 1u;
        num_prims = ((m0.x >> 7u) & 127u) + 1u;
    } else {
        uint total_limit = 0u;
        if ((ud3y & 0x08000000u) != 0u) {
            ByteAddressBuffer rv_A_ac0; uint b_A_ac0;
            make_raw(table_entry(tbl_A, 0xac0u), rv_A_ac0, b_A_ac0);
            total_limit = raw_load1(rv_A_ac0, b_A_ac0, (ud3y & 0x07ffffffu) << 2u) >> 15u;
        }
        uint pack_hdr = raw_load1(rv_B_20, b_B_20, 12u);
        uint sub_v    = (pack_hdr & 127u) + 1u;
        uint sub_p    = ((pack_hdr >> 7u) & 127u) + 1u;
        inst_base     = gid << inst_shift;
        uint sub_cnt  = min(inst_base + (1u << inst_shift), total_limit) - inst_base;

        sub_i_v       = tid / sub_v;
        sub_i_p       = tid / sub_p;
        vert_in_sub   = tid - sub_i_v * sub_v;
        prim_in_sub   = tid - sub_i_p * sub_p;

        uint m0_id    = inst_base % meshlets_per_inst;
        uint2 m0      = raw_load2(rv_B_20, b_B_20, 12u + (m0_id << 4u));
        uint m0_v     = (m0.x & 127u) + 1u;
        uint m0_p     = ((m0.x >> 7u) & 127u) + 1u;
        num_verts     = sub_cnt * m0_v;
        num_prims     = sub_cnt * m0_p;
    }

    bool valid = (num_verts != 0u) && (num_prims != 0u) && (num_verts <= 128u) && (num_prims <= 128u);
    SetMeshOutputCounts(valid ? num_verts : 0u, valid ? num_prims : 0u);
    if (!valid) return;

    // Group-uniform resource handles hoisted once
    uint4 r3_0       = root3.Load4(0u);
    uint  r3_48_desc = root3.Load(48u);
    uint4 r3_96      = root3.Load4(96u);
    uint4 r3_112     = root3.Load4(112u);

    uint meshlet_hdr_v_idx = raw_load1(rv_B_20, b_B_20, 0u);
    uint meshlet_hdr_p_idx = raw_load1(rv_B_20, b_B_20, 4u);

    uint g_inst_v   = inst_base + sub_i_v;
    uint inst_id    = g_inst_v / meshlets_per_inst;
    uint meshlet_id = g_inst_v % meshlets_per_inst;

    uint2 m_info    = raw_load2(rv_B_20, b_B_20, 12u + (meshlet_id << 4u));
    uint  m_v_cnt   = (m_info.x & 127u) + 1u;
    uint  m_v_off   = ((m_info.x << 2u) & 65536u) | (m_info.y & 65535u);
    uint  m_p_off   = ((m_info.x << 1u) & 65536u) | (m_info.y >> 16u);
    uint  vert_base = ((meshlet_hdr_v_idx << 4u) & 2097136u) | 12u;
    vert_base      += (meshlet_hdr_p_idx << 2u) + (m_v_off << 1u);

    ByteAddressBuffer rv_A_b20; uint b_A_b20;
    make_raw(table_entry(tbl_A, 0xb20u), rv_A_b20, b_A_b20);
    ByteAddressBuffer rv_B_40;  uint b_B_40;
    make_raw(table_entry(tbl_B, 0x40u), rv_B_40, b_B_40);
    ByteAddressBuffer rv_B_80;  uint b_B_80;
    make_raw(table_entry(tbl_B, 0x80u), rv_B_80, b_B_80);
    ByteAddressBuffer rv_B_c0;  uint b_B_c0;
    make_raw(table_entry(tbl_B, 0xc0u), rv_B_c0, b_B_c0);
    ByteAddressBuffer rv_B_e0;  uint b_B_e0;
    make_raw(table_entry(tbl_B, 0xe0u), rv_B_e0, b_B_e0);
    ByteAddressBuffer rv_B_140; uint b_B_140;
    make_raw(table_entry(tbl_B, 0x140u), rv_B_140, b_B_140);

    ByteAddressBuffer rv_A_100; uint b_A_100;
    make_raw(table_entry(tbl_A, 0x100u), rv_A_100, b_A_100);
    ByteAddressBuffer rv_A_380; uint b_A_380;
    make_raw(table_entry(tbl_A, 0x380u), rv_A_380, b_A_380);
    ByteAddressBuffer rv_A_3a0; uint b_A_3a0;
    make_raw(table_entry(tbl_A, 0x3a0u), rv_A_3a0, b_A_3a0);
    ByteAddressBuffer rv_A_500; uint b_A_500;
    make_raw(table_entry(tbl_A, 0x500u), rv_A_500, b_A_500);
    ByteAddressBuffer rv_A_560; uint b_A_560;
    make_raw(table_entry(tbl_A, 0x560u), rv_A_560, b_A_560);
    ByteAddressBuffer rv_A_6e0; uint b_A_6e0;
    make_raw(table_entry(tbl_A, 0x6e0u), rv_A_6e0, b_A_6e0);
    ByteAddressBuffer rv_A_780; uint b_A_780;
    make_raw(table_entry(tbl_A, 0x780u), rv_A_780, b_A_780);
    ByteAddressBuffer rv_A_9e0; uint b_A_9e0;
    make_raw(table_entry(tbl_A, 0x9e0u), rv_A_9e0, b_A_9e0);
    ByteAddressBuffer rv_A_a60; uint b_A_a60;
    make_raw(table_entry(tbl_A, 0xa60u), rv_A_a60, b_A_a60);

    ByteAddressBuffer rv_C_0;   uint b_C_0;
    make_cbv(table_entry(tbl_C, 0x0u), rv_C_0, b_C_0);

    Buffer<float4>    buf_B_a0        = table_buf4(tbl_B, 0xa0u);
    Texture2D<float4> tex_B_100       = table_tex2d(tbl_B, 0x100u);
    Texture1D<float4> tex_flutter1d   = table_tex1d(tbl_B, 0x120u);
    Texture3D<float4> tex_gust_shared = table_tex3d(tbl_A, 0xd80u);
    Texture2D<float4> tex_flutter2d_a = table_tex2d(tbl_A, 0xf00u);
    Texture2D<float4> tex_flutter2d_b = table_tex2d(tbl_A, 0xfe0u);
    Texture2D<float4> tex_ground0     = table_tex2d(tbl_A, 0x16e0u);
    Texture2D<float4> tex_ground1     = table_tex2d(tbl_A, 0x1320u);
    Texture2D<float4> tex_ground2     = table_tex2d(tbl_A, 0x16a0u);
    Texture2D<float4> tex_ground_h    = table_tex2d(tbl_A, 0x1260u);

    SamplerState s64 = SamplerDescriptorHeap[64];
    SamplerState s65 = SamplerDescriptorHeap[65];
    SamplerState s66 = SamplerDescriptorHeap[66];
    SamplerState s67 = SamplerDescriptorHeap[67];

    FrameWindRes fw_curr;
    fw_curr.tex_box0 = table_tex3d(tbl_A, 0x1700u);
    fw_curr.tex_box1 = table_tex3d(tbl_A, 0xf60u);
    fw_curr.tex_box2 = table_tex3d(tbl_A, 0x14c0u);
    fw_curr.tex_box3 = table_tex3d(tbl_A, 0x1360u);
    make_raw(table_entry(tbl_A, 0x400u), fw_curr.rv_wake, fw_curr.b_wake);
    fw_curr.off_380  = 0u;
    fw_curr.time_off = 1544u;

    FrameWindRes fw_prev;
    fw_prev.tex_box0 = table_tex3d(tbl_A, 0xfa0u);
    fw_prev.tex_box1 = table_tex3d(tbl_A, 0x10e0u);
    fw_prev.tex_box2 = table_tex3d(tbl_A, 0x1600u);
    fw_prev.tex_box3 = table_tex3d(tbl_A, 0xc20u);
    make_raw(table_entry(tbl_A, 0x7c0u), fw_prev.rv_wake, fw_prev.b_wake);
    fw_prev.off_380  = 680u;
    fw_prev.time_off = 1548u;

    float4 c64    = raw_load4f(rv_C_0, b_C_0, 64u);
    float4 c80    = raw_load4f(rv_C_0, b_C_0, 80u);
    float4 c96    = raw_load4f(rv_C_0, b_C_0, 96u);
    float4 c112   = raw_load4f(rv_C_0, b_C_0, 112u);
    float4 c128   = raw_load4f(rv_C_0, b_C_0, 128u);
    float4 c144   = raw_load4f(rv_C_0, b_C_0, 144u);
    float4 c160   = raw_load4f(rv_C_0, b_C_0, 160u);
    uint4  c192_u = raw_load4(rv_C_0, b_C_0, 192u);
    float  c192_y = asfloat(c192_u.y);
    float  c240_w = raw_load4f(rv_C_0, b_C_0, 240u).w;

    uint   a9e0_0   = raw_load1(rv_A_9e0, b_A_9e0, 0u);
    float4 a9e0_128 = raw_load4f(rv_A_9e0, b_A_9e0, 128u);
    float  a9e0_144 = raw_load1f(rv_A_9e0, b_A_9e0, 144u);
    float  a9e0_148 = raw_load1f(rv_A_9e0, b_A_9e0, 148u);
    float  a9e0_164 = raw_load1f(rv_A_9e0, b_A_9e0, 164u);
    float  a9e0_168 = raw_load1f(rv_A_9e0, b_A_9e0, 168u);
    float4 a9e0_204 = raw_load4f(rv_A_9e0, b_A_9e0, 204u);
    float  a9e0_212 = raw_load1f(rv_A_9e0, b_A_9e0, 212u);
    float4 a9e0_220 = raw_load4f(rv_A_9e0, b_A_9e0, 220u);
    float3 a9e0_236 = raw_load3f(rv_A_9e0, b_A_9e0, 236u);

    float3 m_e0_c0 = raw_load3f(rv_B_e0, b_B_e0, 0u);
    float3 m_e0_c1 = raw_load3f(rv_B_e0, b_B_e0, 16u);
    float3 m_e0_c2 = raw_load3f(rv_B_e0, b_B_e0, 32u);
    float3 m_e0_c3 = raw_load3f(rv_B_e0, b_B_e0, 48u);
    float3 m_e0_p0 = raw_load3f(rv_B_e0, b_B_e0, 64u);
    float3 m_e0_p1 = raw_load3f(rv_B_e0, b_B_e0, 80u);
    float3 m_e0_p2 = raw_load3f(rv_B_e0, b_B_e0, 96u);
    float3 m_e0_p3 = raw_load3f(rv_B_e0, b_B_e0, 112u);

    float3 m_140_p0 = raw_load3f(rv_B_140, b_B_140, 0u);
    float3 m_140_p1 = raw_load3f(rv_B_140, b_B_140, 16u);
    float3 m_140_p2 = raw_load3f(rv_B_140, b_B_140, 32u);
    float3 m_140_p3 = raw_load3f(rv_B_140, b_B_140, 48u);

    float4 vp_curr0 = raw_load4f(rv_B_140, b_B_140, 352u);
    float4 vp_curr1 = raw_load4f(rv_B_140, b_B_140, 368u);
    float4 vp_curr2 = raw_load4f(rv_B_140, b_B_140, 384u);
    float4 vp_curr3 = raw_load4f(rv_B_140, b_B_140, 400u);

    float4 vp_prev0 = raw_load4f(rv_B_140, b_B_140, 416u);
    float4 vp_prev1 = raw_load4f(rv_B_140, b_B_140, 432u);
    float4 vp_prev2 = raw_load4f(rv_B_140, b_B_140, 448u);
    float4 vp_prev3 = raw_load4f(rv_B_140, b_B_140, 464u);

    float2 prev_vel_sc = raw_load2f(rv_B_80, b_B_80, 68u);

    // Emit triangles
    if (tid < num_prims) {
        uint p_pack  = raw_load1(rv_B_20, b_B_20, vert_base + (m_p_off << 2u) + (prim_in_sub << 2u));
        uint v_sub_b = sub_i_p * m_v_cnt;
        uint v0 = (p_pack & 127u) + v_sub_b;
        uint v1 = ((p_pack >> 7u) & 127u) + v_sub_b;
        uint v2 = ((p_pack >> 14u) & 127u) + v_sub_b;
        bool p_ok = (v0 < num_verts) && (v1 < num_verts) && (v2 < num_verts);
        tris[tid] = p_ok ? uint3(v0, v1, v2) : uint3(0u, 0u, 0u);
    }

    // Emit vertices
    if (tid < num_verts) {
        uint v_word = raw_load1(rv_B_20, b_B_20, vert_base + ((vert_in_sub & ~1u) << 1u));
        uint v_idx  = ((vert_in_sub & 1u) != 0u) ? (v_word >> 16u) : (v_word & 65535u);

        // Position unpack
        uint2  pos_raw = root3.Load2(stream_addr(r3_0.x, v_idx));
        uint   px_u    = pos_raw.x >> 8u;
        uint   py_u    = (pos_raw.x & 255u) | ((pos_raw.y & 255u) << 8u) | (((pos_raw.y >> 8u) & 255u) << 16u);
        uint   pz_u    = pos_raw.y >> 16u;
        float3 p_raw   = float3(float(px_u), float(py_u), float(pz_u)) * asfloat(r3_112.xyz) + asfloat(r3_96.xyz);
        uint   ax_mode = r3_96.w;
        float3 local_pos = (ax_mode == 0u) ? float3(p_raw.z, p_raw.y, p_raw.x)
                         : (ax_mode == 1u) ? float3(p_raw.y, p_raw.z, p_raw.x)
                                           : p_raw;

        // Normal + Tangent unpack
        uint   nt_pack = root3.Load(stream_addr(r3_0.z, v_idx));
        uint   bf_flag = (nt_pack >> 30u) & 1u;
        float  bf_sign = (bf_flag == 1u) ? -1.0f : 1.0f;
        float3 N_local;
        float3 T_local;
        if (asint(nt_pack) < 0) {
            float2 oct_n = float2(float(nt_pack & 1023u), float((nt_pack >> 10u) & 1023u)) * (2.0f / 1023.0f) - 1.0f;
            N_local = unpack_oct_dir(oct_n);
            float  ang = float((nt_pack >> 20u) & 1023u) * (TWO_PI / 1023.0f) - 3.141592741f;
            float  s_a = sin_turns_exact(ang);
            float  c_a = cos_turns_exact(ang);
            float3 a_ref = (abs(N_local.z) > 0.9999f) ? float3(1.0f, 0.0f, 0.0f) : float3(0.0f, 0.0f, 1.0f);
            float3 t0    = normalize(cross(a_ref, N_local));
            float3 b0    = cross(N_local, t0);
            T_local = c_a * t0 + s_a * b0;
        } else {
            float2 oct_n = float2(float(nt_pack & 255u), float((nt_pack >> 8u) & 255u)) * (2.0f / 255.0f) - 1.0f;
            float2 oct_t = float2(float((nt_pack >> 16u) & 127u), float((nt_pack >> 23u) & 127u)) * (2.0f / 127.0f) - 1.0f;
            N_local = unpack_oct_dir(oct_n);
            T_local = unpack_oct_dir(oct_t);
        }

        // Vertex color
        float4 vcol;
        uint vc_addr = stream_addr(r3_0.y, v_idx);
        if ((r3_0.y & 15u) != 6u) {
            uint vc = root3.Load(vc_addr);
            vcol = float4(float(vc & 255u), float((vc >> 8u) & 255u), float((vc >> 16u) & 255u), float(vc >> 24u)) * (1.0f / 255.0f);
        } else {
            vcol = asfloat(root3.Load4(vc_addr));
        }

        // Extra stream at root3[48]
        uint   u48_pack = root3.Load(stream_addr(r3_48_desc, v_idx));
        float3 u48 = float3(float(u48_pack & 255u), float((u48_pack >> 8u) & 255u), float((u48_pack >> 16u) & 255u)) * (1.0f / 255.0f);

        // UV0
        uint   uv_addr = stream_addr(r3_0.w, v_idx);
        float2 uv0;
        if ((r3_0.w & 15u) == 2u) {
            uv0 = asfloat(root3.Load2(uv_addr));
        } else {
            uint uvh = root3.Load(uv_addr);
            uv0 = float2(f16tof32(uvh & 65535u), f16tof32(uvh >> 16u));
        }

        // Mesh-instance metadata
        uint mesh_hdr_b60 = raw_load1(rv_B_60, b_B_60, 20u);
        uint ab20_off     = mesh_hdr_b60 * 48u;
        uint ab20_cell    = raw_load1(rv_A_b20, b_A_b20, ab20_off + 8u);
        uint ab20_mat     = raw_load1(rv_A_b20, b_A_b20, ab20_off + 24u);
        uint cell_id      = ab20_cell >> 16u;
        uint mat_id       = ab20_mat >> 16u;
        uint cell_off     = cell_id << 6u;
        uint mat_off      = mat_id * 912u;

        float4 mat_z_hdr  = raw_load4f(rv_A_780, b_A_780, mat_off + 124u);
        uint   m_z_flags  = asuint(mat_z_hdr.x);
        float2 m_z        = mat_z_hdr.yz;
        int    canopy_cnt = asint(mat_z_hdr.w);

        uint  b_c0_w  = raw_load1(rv_B_c0, b_B_c0, inst_id << 2u);
        uint  b40_idx = b_c0_w & 65535u;
        float fade_s  = float((b_c0_w >> 16u) & 255u) * (1.0f / 255.0f);
        uint4 b40_w   = raw_load4(rv_B_40, b_B_40, b40_idx << 4u);

        float  b40_sx = float(b40_w.x & 65535u) * (1.0f / 65535.0f);
        float  b40_sy = float(b40_w.x >> 16u)   * (1.0f / 65535.0f);
        float  b40_oz = float(b40_w.y & 65535u) * (1.0f / 65535.0f);
        float  up_x   = float((b40_w.y >> 16u) & 255u) * (2.0f / 255.0f) - 1.0f;
        float  up_y   = float(b40_w.y >> 24u)          * (2.0f / 255.0f) - 1.0f;
        float  up_z   = sqrt(max(1e-4f, 1.0f - up_x * up_x - up_y * up_y));
        float3 up_dir = float3(up_x, up_y, up_z);

        float3 inst_tint = float3(float(b40_w.z & 255u), float((b40_w.z >> 8u) & 255u), float((b40_w.z >> 16u) & 255u)) * (1.0f / 255.0f);
        float  rot_norm  = float(b40_w.z >> 24u) * (1.0f / 255.0f);
        uint   inst_fld  = (b40_w.w >> 8u) & 255u;
        uint   bone_idx  = inst_fld % 72u;

        // Cell origin & instance scale
        float3 cell_min = raw_load3f(rv_A_3a0, b_A_3a0, cell_off + 0u);
        float3 cell_ext = raw_load3f(rv_A_3a0, b_A_3a0, cell_off + 12u);
        float2 cell_sc  = raw_load2f(rv_A_3a0, b_A_3a0, cell_off + 28u);

        float3 origin_inst = float3(b40_sx, b40_sy, b40_oz) * cell_ext + cell_min;
        float  b40_sc      = max(0.0f, lerp(cell_sc.x, cell_sc.y, rot_norm));
        float  sc_xy       = (m_z_flags == 0u) ? b40_sc : 1.0f;
        float  sc_z        = b40_sc;
        float  local_z_sc  = sc_z * local_pos.z;
        float  mz_sc       = m_z.y * b40_sc;
        float  deform_w    = saturate(5.0f * (mz_sc - 0.1f));
        float  mound_blend = saturate(1.0f - 5.0f * (mz_sc - 0.1f));
        float  canopy_sc   = saturate(2.8571429f * (mz_sc - 0.25f));

        // Bone matrix * Rodrigues up-dir alignment
        uint   bone_off = bone_idx * 48u;
        float3 b_c0 = raw_load3f(rv_A_100, b_A_100, bone_off + 0u);
        float3 b_c1 = raw_load3f(rv_A_100, b_A_100, bone_off + 16u);
        float3 b_c2 = raw_load3f(rv_A_100, b_A_100, bone_off + 32u);

        float3 m_c0, m_c1, m_c2;
        float  r_up_0z = 0.0f;
        if (up_z < 1.0f) {
            float  l_xy2  = up_x * up_x + up_y * up_y;
            float  inv_xy = rsqrt(l_xy2);
            float  ax_x   = -up_y * inv_xy;
            float  ax_y   = up_x * inv_xy;
            float  s_up   = sqrt(l_xy2);
            float  one_mz = 1.0f - up_z;
            float3 r0     = float3(ax_x * ax_x * one_mz + up_z, ax_x * ax_y * one_mz, -ax_y * s_up);
            float3 r1     = float3(ax_x * ax_y * one_mz, ax_y * ax_y * one_mz + up_z,  ax_x * s_up);
            float3 r2     = float3(ax_y * s_up, -ax_x * s_up, min(1.0f, up_z));
            r_up_0z = ax_y * s_up;
            m_c0 = b_c0 * r0.x + b_c1 * r0.y + b_c2 * r0.z;
            m_c1 = b_c0 * r1.x + b_c1 * r1.y + b_c2 * r1.z;
            m_c2 = b_c0 * r2.x + b_c1 * r2.y + b_c2 * r2.z;
        } else {
            m_c0 = b_c0;
            m_c1 = b_c1;
            m_c2 = b_c2;
        }

        float3 local_xy_sc   = float3(sc_xy * local_pos.x, sc_xy * local_pos.y, local_z_sc);
        float3 world_pre     = local_xy_sc.x * m_c0 + local_xy_sc.y * m_c1 + local_xy_sc.z * m_c2 + origin_inst;
        float3 world_pre_lut = world_pre;
        if (c192_u.x != 0u) {
            int    lut_idx = min(int(255.0f * vcol.w + 0.5f), 134217727);
            float2 lu      = buf_B_a0.Load(lut_idx).xy * sc_xy;
            world_pre_lut  = lu.x * m_c0 + lu.y * m_c1 + local_z_sc * m_c2 + origin_inst;
        }

        bool   vcol_ovr    = (c192_u.x != 0u);
        uint   seed_vc_b   = vcol_ovr ? asuint(vcol.y) : asuint(vcol.w);
        float  leaf_w      = vcol_ovr ? u48.z : vcol.z;

        // Cull & bend mask (tex_B_100)
        float  t_w_cull = (world_pre_lut.x - a9e0_128.y) / (0.5f * a9e0_128.x);
        float  h_lim    = 10.0f / a9e0_128.x;
        float  fade_m   = min(
            saturate(1.0f - (h_lim - 1.0f + abs((world_pre_lut.x - a9e0_128.y) / (0.5f * a9e0_128.x))) / h_lim),
            saturate(1.0f - (h_lim - 1.0f + abs((world_pre_lut.y - a9e0_128.z) / (0.5f * a9e0_128.x))) / h_lim)
        );
        bool   culled    = false;
        float  bend_amt  = 0.0f;
        float2 bend_dir  = float2(1.0f, 1.0f);
        bool   bend_flag = false;

        if (fade_m > 0.0f) {
            float2 cull_uv = float2(
                0.5f * ((world_pre_lut.x - a9e0_128.y) / (0.5f * a9e0_128.x)) + (a9e0_128.w + 0.5f),
                -0.5f * ((world_pre_lut.y - a9e0_128.z) / (0.5f * a9e0_128.x)) + (0.5f - a9e0_144)
            );
            float4 s_cm = tex_B_100.SampleLevel(s66, cull_uv, 0.0f);
            culled = (s_cm.x == 1.0f && s_cm.y == 1.0f && s_cm.z == 1.0f && s_cm.w == 0.0f);

            float2 raw_bd = s_cm.xy;
            if (s_cm.x == 0.0f && s_cm.y == 0.0f && s_cm.w == 0.0f) {
                uint h0 = lcg24(asuint(origin_inst.x));
                uint h1 = lcg24(asuint(origin_inst.y));
                uint h2 = lcg24(asuint(origin_inst.z));
                uint r0 = mul24(h1, h2) + h0;
                uint r1 = mul24(r0, h2) + h1;
                uint x0 = r0 ^ (r0 >> 12u);
                uint x1 = r1 ^ (r1 >> 12u);
                uint q0 = mul24(x0, x1) + x0;
                uint q1 = mul24(q0, x1) + x0;
                raw_bd    = normalize(float2(float(q0 & 0x00ffffffu), float(q1 & 0x00ffffffu)) * 1.1920929e-07f - 1.0f);
                bend_flag = (s_cm.z == 1.0f);
            }
            float b_raw = (mz_sc >= s_cm.w) ? (8.0f * s_cm.z) : 0.0f;
            bend_amt = saturate(b_raw) * fade_m;
            if (bend_amt != 0.0f) {
                bend_dir = raw_bd * 2.0f - 1.0f;
            }
        }

        // Canopy occlusion/bend loop (rv_A_780 mat_off + 140)
        float3 canopy_d = float3(0.0f, 1.0f, 0.0f);
        if (canopy_cnt > 0) {
            float3 w_e0 = world_pre.x * m_e0_c0 + world_pre.y * m_e0_c1 + world_pre.z * m_e0_c2 + m_e0_c3;
            float3 w_c  = w_e0.x * m_140_p0 + w_e0.y * m_140_p1 + w_e0.z * m_140_p2 + m_140_p3;
            float  dist_cam = length(w_c);

            float3 d_0 = float3(0.0f, 1.0f, 0.0f);
            float3 d_1 = float3(0.0f, 1.0f, 0.0f);
            int    hit = 0;
            uint   cn  = min((uint)canopy_cnt, 256u);
            for (uint ci = 0u; ci < cn; ++ci) {
                uint2 slots = raw_load2(rv_A_780, b_A_780, mat_off + 148u + (ci << 4u));
                if ((slots.x | slots.y) == 0u) continue;
                int2  c_off = asint(raw_load2(rv_A_780, b_A_780, mat_off + 140u + (ci << 4u)));
                float2 cuv  = float2(
                    0.001953125f * (world_pre.x - 512.0f * float(c_off.x)),
                    1.0f - 0.001953125f * (world_pre.y - 512.0f * float(c_off.y))
                );
                float3 cur0 = float3(0.0f, 1.0f, 0.0f);
                if (slots.x != 0u) {
                    float2 cd0 = heap_tex2d(slots.x).SampleLevel(s65, cuv, 0.0f).xy * 2.0f - 1.0f;
                    cur0 = float3(cd0.x, sqrt(max(1e-4f, 1.0f - cd0.x * cd0.x - cd0.y * cd0.y)), cd0.y);
                }
                float3 cur1 = float3(0.0f, 1.0f, 0.0f);
                if (slots.y != 0u) {
                    float2 cd1 = heap_tex2d(slots.y).SampleLevel(s65, cuv, 0.0f).xy * 2.0f - 1.0f;
                    cur1 = float3(cd1.x, sqrt(max(1e-4f, 1.0f - cd1.x * cd1.x - cd1.y * cd1.y)), cd1.y);
                }
                d_0 = cur0;
                d_1 = cur1;
                if (saturate(cuv.x) == cuv.x && saturate(cuv.y) == cuv.y) {
                    hit = -1;
                    break;
                }
            }
            if (hit == -1) {
                if (a9e0_168 > 0.0f) {
                    float t_c = saturate((dist_cam - a9e0_164) / a9e0_168);
                    canopy_d = lerp(d_0, d_1, t_c);
                } else {
                    canopy_d = d_0;
                }
            }
        }

        // Stem basis from canopy_d + m_c2
        float3 bz_vec = normalize(float3(m_c2.x + c160.x * canopy_d.z, m_c2.y + c160.x * canopy_d.x, m_c2.z));
        float3 by_vec = float3(
            bz_vec.y * m_c0.z - bz_vec.z * m_c0.y,
            bz_vec.z * m_c0.x - bz_vec.x * m_c0.z,
            bz_vec.x * m_c0.y - bz_vec.y * m_c0.x
        );
        float3 bx_vec = float3(
            by_vec.y * bz_vec.z - by_vec.z * bz_vec.y,
            by_vec.z * bz_vec.x - by_vec.x * bz_vec.z,
            by_vec.x * bz_vec.y - by_vec.y * bz_vec.x
        );

        float bend_gate = (bend_amt <= 0.95f) ? 1.0f : 0.0f;

        float3 disp_dir_c, disp_leaf_c;
        float4 disp_curr;
        float  wind_len_c;
        eval_wind_and_flutter(fw_curr, world_pre, local_z_sc, m_c0, m_c1, m_c2, origin_inst,
                              asuint(b40_sx), asuint(b40_sy), asuint(b40_oz), seed_vc_b, vcol.x, leaf_w,
                              m_z, a9e0_0, c160.w, rv_A_380, b_A_380, rv_A_a60, b_A_a60, rv_A_6e0, b_A_6e0, rv_A_9e0, b_A_9e0,
                              tex_gust_shared, tex_ground0, tex_ground1, tex_ground2, tex_ground_h,
                              tex_flutter1d, tex_flutter2d_a, tex_flutter2d_b,
                              s64, s65, s66, s67, c64, c80, c96, c112, c128, c144, a9e0_220, a9e0_236,
                              bend_gate, disp_dir_c, disp_leaf_c, disp_curr, wind_len_c);

        float3 disp_dir_p, disp_leaf_p;
        float4 disp_prev;
        float  wind_len_p;
        eval_wind_and_flutter(fw_prev, world_pre, local_z_sc, m_c0, m_c1, m_c2, origin_inst,
                              asuint(b40_sx), asuint(b40_sy), asuint(b40_oz), seed_vc_b, vcol.x, leaf_w,
                              m_z, a9e0_0, c160.w, rv_A_380, b_A_380, rv_A_a60, b_A_a60, rv_A_6e0, b_A_6e0, rv_A_9e0, b_A_9e0,
                              tex_gust_shared, tex_ground0, tex_ground1, tex_ground2, tex_ground_h,
                              tex_flutter1d, tex_flutter2d_a, tex_flutter2d_b,
                              s64, s65, s66, s67, c64, c80, c96, c112, c128, c144, a9e0_220, a9e0_236,
                              bend_gate, disp_dir_p, disp_leaf_p, disp_prev, wind_len_p);

        float3 xy_base       = local_xy_sc.x * m_c0 + local_xy_sc.y * m_c1 + origin_inst;
        float3 pos_curr_wind = xy_base + disp_leaf_c + local_z_sc * disp_curr.xyz;
        float3 pos_prev_wind = xy_base + disp_leaf_p + local_z_sc * disp_prev.xyz;

        // World normal & tangent
        float3 N_stem = float3(
            N_local.x * bx_vec.y + N_local.y * by_vec.x + N_local.z * bz_vec.y,
            N_local.x * bx_vec.x + N_local.y * by_vec.y + N_local.z * bz_vec.x,
            N_local.x * bx_vec.z + N_local.y * by_vec.z + N_local.z * bz_vec.z
        );
        float3 T_stem = float3(
            T_local.x * bx_vec.x + T_local.y * by_vec.y + T_local.z * bz_vec.x,
            T_local.x * bx_vec.y + T_local.y * by_vec.x + T_local.z * bz_vec.y,
            T_local.x * bx_vec.z + T_local.y * by_vec.z + T_local.z * bz_vec.z
        );
        float3 N_world = normalize(N_stem);
        float3 T_world = normalize(T_stem);

        // Post-wind deform volumes
        if (mound_blend < 1.0f) {
            float  dot_ref_up = dot(world_pre_lut, up_dir);
            float3 base_xy    = world_pre - dot(world_pre - origin_inst, up_dir) * up_dir;

            float best_rad_c, best_amt_c; float2 best_dir_c; uint best_flg_c;
            find_best_deform(rv_A_560, b_A_560, rv_A_780, b_A_780, mat_off, 20u, 24u,
                             world_pre_lut, up_dir, dot_ref_up, c240_w, c192_y,
                             best_rad_c, best_amt_c, best_dir_c, best_flg_c);
            float2 dir_c = (c192_u.x != 0u) ? hash_bend_dir(u48.y)
                         : ((best_flg_c != 0u) ? -best_dir_c : float2(N_local.x, N_local.y));
            apply_deform_pass2(rv_A_560, b_A_560, rv_A_780, b_A_780, mat_off, 0u, 4u,
                               world_pre_lut, up_dir, dot_ref_up, sc_z, local_z_sc, c240_w, c192_y,
                               u48.z, base_xy, dir_c, best_amt_c, best_rad_c, fade_m, mound_blend, a9e0_148,
                               pos_curr_wind, origin_inst);

            float best_rad_p, best_amt_p; float2 best_dir_p; uint best_flg_p;
            find_best_deform(rv_A_500, b_A_500, rv_A_780, b_A_780, mat_off, 60u, 64u,
                             world_pre_lut, up_dir, dot_ref_up, c240_w, c192_y,
                             best_rad_p, best_amt_p, best_dir_p, best_flg_p);
            float2 dir_p = (c192_u.x != 0u) ? hash_bend_dir(u48.y)
                         : ((best_flg_p != 0u) ? -best_dir_p : float2(N_local.x, N_local.y));
            apply_deform_pass2(rv_A_500, b_A_500, rv_A_780, b_A_780, mat_off, 40u, 44u,
                               world_pre_lut, up_dir, dot_ref_up, sc_z, local_z_sc, c240_w, c192_y,
                               u48.z, base_xy, dir_p, best_amt_p, best_rad_p, fade_m, mound_blend, a9e0_148,
                               pos_prev_wind, origin_inst);
        }

        // Mound/flattening bend
        float bend_w = c64.x * bend_amt * saturate(2.1f * u48.z);
        if (!culled && bend_w != 0.0f) {
            apply_mound_bend(bend_w, mound_blend, local_z_sc, bend_dir, bend_flag,
                             up_dir, origin_inst, pos_curr_wind, pos_prev_wind);
        }
        if (culled) {
            pos_curr_wind.z = -5001.0f;
        }

        // Tint & alpha
        float3 tint = lerp(float3(1.0f, 1.0f, 1.0f), inst_tint * inst_tint, u48.x);

        // Gust/backlight wind scalar for tc1.w
        float gust_base = a9e0_204.w * saturate((wind_len_c - a9e0_204.x) / (a9e0_204.y - a9e0_204.x));
        float gust_mul  = 1.0f;
        if ((a9e0_0 & 8u) != 0u) {
            float3 stem_n  = normalize(disp_dir_c);
            float  c_ang   = cos_turns_exact((90.0f - a9e0_212) * (TWO_PI / 360.0f));
            float  denom_c = max(0.001f, abs(c_ang));
            float  d_s_b   = abs(dot(stem_n, disp_curr.xyz));
            gust_mul       = saturate(d_s_b / denom_c);
        }
        float tc1_w = gust_base * gust_mul;

        // Vertex canopy oct normal (tc0.z)
        float3 ov = normalize(float3(
            c160.z * canopy_d.z + up_dir.y,
            c160.z * canopy_d.x + up_dir.x,
            up_dir.z
        ));
        float2 oct_v = pack_oct_unorm(ov);

        // Clip positions
        float3 pos_curr_rel = pos_curr_wind.x * m_e0_c0 + pos_curr_wind.y * m_e0_c1 + pos_curr_wind.z * m_e0_c2 + m_e0_c3;
        float3 pos_prev_rel = pos_prev_wind.x * m_e0_p0 + pos_prev_wind.y * m_e0_p1 + pos_prev_wind.z * m_e0_p2 + m_e0_p3;

        float4 pos_clip     = pos_curr_rel.x * vp_curr0 + pos_curr_rel.y * vp_curr1 + pos_curr_rel.z * vp_curr2 + vp_curr3;
        float3 prev_xyw     = pos_prev_rel.x * vp_prev0.xyw + pos_prev_rel.y * vp_prev1.xyw + pos_prev_rel.z * vp_prev2.xyw + vp_prev3.xyw;

        uint p0 = pack_f16_pair(N_world.x, N_world.y);
        uint p1 = pack_f16_pair(N_world.z, tc1_w);
        uint p2 = pack_f16_pair(T_world.x, T_world.y);
        uint p3 = pack_f16_pair(T_world.z, c160.y * (canopy_d.y - 0.5f));

        verts[tid].clip0 = (pos_curr_wind.z < -5000.0f) ? -1.0f : 0.0f;
        verts[tid].pos   = pos_clip;
        verts[tid].tc0   = uint4(
            pack_f16_pair(tint.x, tint.y),
            pack_f16_pair(tint.z, fade_s),
            pack_f16_pair(oct_v.x, oct_v.y),
            f32tof16(bf_sign) << 16u
        );
        verts[tid].tc1   = float4(f16tof32(p0), f16tof32(p0 >> 16u), f16tof32(p1), f16tof32(p1 >> 16u));
        verts[tid].tc2   = float4(f16tof32(p2), f16tof32(p2 >> 16u), f16tof32(p3), f16tof32(p3 >> 16u));
        verts[tid].tc4   = float2(prev_vel_sc.x * (0.5f * prev_xyw.x), prev_vel_sc.y * (-0.5f * prev_xyw.y));
        verts[tid].tc5   = uv0;
        verts[tid].tc6   = pos_curr_wind;
        verts[tid].tc7   = prev_xyw.z;
    }
}
