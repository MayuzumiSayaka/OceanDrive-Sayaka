// Native SM 6.6 replacement for 65de113e23fa4fdd (screen-space contact shadow raymarch)

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);
SamplerState s2 : register(s2, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT = 606783u;

uint table_slot(uint base, uint off) {
    return table_lists.Load(base + off);
}

ByteAddressBuffer cbv_view(uint e) {
    return ResourceDescriptorHeap[(e >> 31u) != 0u ? HEAP_VIEW_SLOT : e];
}

uint cbv_base(uint e) {
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e) {
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(e << 2u);
}

static const uint MAT_FLAG_LUT[32] = {
    0u, 1u, 4u, 2u, 64u, 16u, 128u, 8u,
    4096u, 512u, 16384u, 32768u, 98304u, 5u, 32769u, 98305u,
    3u, 4097u, 12u, 44u, 10u, 1058u, 1570u, 576u,
    32832u, 33280u, 135168u, 135184u, 262144u, 8224u, 0u, 0u
};

float3 decode_oct_normal(float3 yzw) {
    uint r = (uint)(255.0f * yzw.x);
    uint g = (uint)(255.0f * yzw.y);
    uint b = (uint)(255.0f * yzw.z);
    uint packed24 = r | (g << 8u) | (b << 16u);
    float ox = mad(0.000488400517f, float(packed24 & 4095u), -1.0f);
    float oy = mad(0.000488400517f, float((packed24 >> 12u) & 4095u), -1.0f);
    float oz = 1.0f - abs(ox) - abs(oy);
    float t = saturate(-oz);
    float nx = ox + (ox >= 0.0f ? -t : t);
    float ny = oy + (oy >= 0.0f ? -t : t);
    return normalize(float3(nx, ny, oz));
}

float frac_u22(float x) {
    return x - floor(x);
}

[numthreads(256, 1, 1)]
void main(uint tid : SV_GroupIndex, uint3 gid : SV_GroupID) {
    uint t0_base = (ud[1].x >> 5u) << 2u;
    uint t1_base = (ud[1].y >> 5u) << 2u;
    uint local_x = tid & 15u;
    uint local_y = (tid >> 4u) & 15u;

    uint e_192 = table_slot(t1_base, 192u >> 3u);
    uint view_idx = cbv_view(e_192).Load(cbv_base(e_192));

    uint e_32 = table_slot(t1_base, 32u >> 3u);
    uint tile_base = cbv_view(e_32).Load(cbv_shifted_base(e_32) + ((view_idx & 31u) << 3u));
    uint tile_idx = tile_base + gid.x + ud[1].w;

    Buffer<float4> buf_tile = ResourceDescriptorHeap[table_slot(t0_base, 1920u >> 3u)];
    uint tile_val = asuint(buf_tile.Load(tile_idx).x);
    uint px = ((tile_val & 255u) << 4u) + local_x;
    uint py = (((tile_val >> 8u) & 255u) << 4u) + local_y;
    uint tile_flags = tile_val >> 16u;

    uint e_128 = table_slot(t1_base, 128u >> 3u);
    ByteAddressBuffer cb_128 = cbv_view(e_128);
    uint b_128 = cbv_shifted_base(e_128);
    float4 vp = asfloat(cb_128.Load4(b_128 + 68u));

    if (float(px) >= vp.x || float(py) >= vp.y) {
        return;
    }

    int2 pxy = int2(px, py);
    int3 pxy0 = int3(pxy, 0);

    Texture2D<float4> tex_1664 = ResourceDescriptorHeap[table_slot(t0_base, 1664u >> 3u)];
    Texture2D<float4> tex_960  = ResourceDescriptorHeap[table_slot(t0_base, 960u  >> 3u)];
    Texture2D<float4> tex_1376 = ResourceDescriptorHeap[table_slot(t0_base, 1376u >> 3u)];
    Texture2D<float4> tex_1344 = ResourceDescriptorHeap[table_slot(t0_base, 1344u >> 3u)];
    Texture2D<float4> tex_800  = ResourceDescriptorHeap[table_slot(t0_base, 800u  >> 3u)];
    Texture2D<float4> tex_1088 = ResourceDescriptorHeap[table_slot(t0_base, 1088u >> 3u)];

    float4 g1664 = tex_1664.Load(pxy0);
    float4 g960  = tex_960.Load(pxy0);
    float4 g1376 = tex_1376.Load(pxy0);
    float  depth_1344 = asfloat(asuint(tex_1344.Load(pxy0).x) & 0x7FFFFFFFu);
    uint   g800_y = asuint(tex_800.Load(pxy0).y);
    float4 g1088 = tex_1088.Load(pxy0);

    uint shading_model = g800_y & 7u;
    if (shading_model == 7u) {
        RWTexture2D<float4> uav_2016 = ResourceDescriptorHeap[table_slot(t0_base, 2016u >> 3u)];
        RWTexture2D<float4> uav_1984 = ResourceDescriptorHeap[table_slot(t0_base, 1984u >> 3u)];
        uav_2016[pxy] = 0.0f.xxxx;
        uav_1984[pxy] = 0.0f.xxxx;
        return;
    }

    uint e_288 = table_slot(t1_base, 288u >> 3u);
    ByteAddressBuffer cb_288 = cbv_view(e_288);
    uint b_288 = cbv_base(e_288);

    float4 c288_0 = asfloat(cb_288.Load4(b_288 + 0u));
    float4 c288_1 = asfloat(cb_288.Load4(b_288 + 16u));
    float4 c288_2 = asfloat(cb_288.Load4(b_288 + 32u));
    float4 c288_3 = asfloat(cb_288.Load4(b_288 + 64u));

    float2 uv = float2(vp.z * (float(px) + 0.5f), vp.w * (float(py) + 0.5f));
    float ndc_x = mad(uv.x, 2.0f, -1.0f);
    float ndc_y = mad(uv.y, -2.0f, 1.0f);
    float rx_off = c288_0.w * (c288_3.x + ndc_x);
    float ry_off = c288_1.w * (c288_3.y + ndc_y);
    float3 ray_off = c288_0.xyz * rx_off + c288_1.xyz * ry_off - c288_2.xyz;

    float3 N = decode_oct_normal(g1664.yzw);
    float  one_minus_g1664x = 1.0f - g1664.x;

    uint g1376_zw = uint(255.0f * g1376.z) | (uint(255.0f * g1376.w) << 8u);
    uint mat_id = uint(255.0f * g960.w) & 31u;
    uint mat_flags_orig = MAT_FLAG_LUT[mat_id];

    // Depth-based geometric normal from neighboring pixels
    float4 m128_0 = asfloat(cb_128.Load4(b_128 + 8u));
    float4 m128_1 = asfloat(cb_128.Load4(b_128 + 24u));
    float3 m128_2 = asfloat(cb_128.Load3(b_128 + 40u));

    int max_x = int(vp.x - 1.0f);
    int max_y = int(vp.y - 1.0f);
    int dx = (float(px) == vp.x - 1.0f) ? -1 : 1;
    int dy = (float(py) == vp.y - 1.0f) ? -1 : 1;
    float ng_sign = (dx != dy) ? -1.0f : 1.0f;

    int2 px_clamp = int2(clamp(int(px), 0, max_x), clamp(int(py), 0, max_y));
    int2 pn_clamp = int2(clamp(int(px) + dx, 0, max_x), clamp(int(py) + dy, 0, max_y));

    float depth_nx = tex_1344.Load(int3(pn_clamp.x, px_clamp.y, 0)).x;
    float depth_ny = tex_1344.Load(int3(px_clamp.x, pn_clamp.y, 0)).x;

    float d_base = m128_0.y + 1.0f;
    float view_z = m128_0.x / (d_base - depth_1344);
    float3 P0 = view_z * ray_off;

    float2 n_uv_f = float2((float(px) + 0.5f) * 2.0f, (float(py) + 0.5f) * 2.0f);
    float px_c = mad(n_uv_f.x, vp.z, -1.0f);
    float py_c = mad(-n_uv_f.y, vp.w, 1.0f);
    float px_n = mad(float(dx) * 2.0f, vp.z, px_c);
    float py_n = mad(float(dy) * -2.0f, vp.w, py_c);

    float3 col_z = float3(m128_0.z, m128_1.y, m128_2.x);
    float3 col_w = float3(m128_0.w, m128_1.z, m128_2.y);
    float3 col_t = float3(m128_1.x, m128_1.w, m128_2.z);

    float inv_zx = m128_0.x / (d_base - abs(depth_nx));
    float inv_zy = m128_0.x / (d_base - abs(depth_ny));

    float3 dPx = (col_z * px_n + col_w * py_c + col_t) * inv_zx - P0;
    float3 dPy = (col_z * px_c + col_w * py_n + col_t) * inv_zy - P0;
    float3 Ng = normalize(cross(dPy, dPx)) * ng_sign;

    // Material flags & decal/rain/clearcoat normal refinement
    uint mat_flags = mat_flags_orig;
    float mw = g1088.w;
    bool m860 = (mat_flags_orig & 128u) == 0u;
    bool decal_path = m860 && ((mat_flags_orig & 9216u) != 0u);
    float depth_check_val = one_minus_g1664x;
    float rain_gate = mw;

    if (m860 && !decal_path) {
        if ((mat_flags_orig & 5u) != 5u &&
            (mat_flags_orig & 32769u) != 32769u &&
            (mat_flags_orig & 3u) != 3u &&
            (mat_flags_orig & 4097u) != 4097u) {
            if ((mat_flags_orig & 12u) == 12u || (mat_flags_orig & 10u) == 10u) {
                if (mw > 0.0f) mat_flags |= 16u;
            } else if ((mat_flags_orig & 32832u) != 32832u) {
                if ((mat_flags_orig & 4096u) == 0u) {
                    if ((mat_flags_orig & 16u) == 0u) {
                        if ((mat_flags_orig & 16897u) == 0u && mat_flags_orig != 0u) {
                            if (mw > 0.0f) {
                                mat_flags |= 16u;
                            } else {
                                mw = 0.0f;
                            }
                        }
                    } else if (mat_id == 27u) {
                        uint nib = (uint(255.0f * mw) >> 4u) & 15u;
                        mw = float(nib) * 0.0666666701f;
                    }
                } else if ((mat_flags_orig & 131088u) == 131088u) {
                    uint nib = (uint(255.0f * mw) >> 4u) & 15u;
                    mw = float(nib) * 0.0666666701f;
                }
            }
        }
        rain_gate = mw;
    } else if (decal_path) {
        uint bit_idx = uint(mad(vp.x, float(py), float(px)));
        uint bit_mask = ((mat_flags_orig & 8192u) != 0u) ? (1u << (bit_idx & 31u)) : 0u;

        Texture2D<float4> tex_1152 = ResourceDescriptorHeap[table_slot(t0_base, 1152u >> 3u)];
        Buffer<float4> buf_160 = ResourceDescriptorHeap[table_slot(t0_base, 160u >> 3u)];
        Texture2D<float4> tex_1856 = ResourceDescriptorHeap[table_slot(t0_base, 1856u >> 3u)];

        float4 g1152 = tex_1152.Load(pxy0);
        uint   b160  = asuint(buf_160.Load(bit_idx >> 5u).x);
        float4 g1856 = tex_1856.Load(pxy0);

        uint decal_hit = (bit_mask != 0u) ? (b160 & bit_mask) : 0u;
        float3 Nd = decode_oct_normal(g1152.xyz);
        float nd_blend = 1.0f - g1152.w;

        bool no_decal_bit = (mat_flags_orig & 8192u) == 0u;
        uint cc_flag = no_decal_bit ? ((mat_flags_orig >> 10u) & 1u) : asuint(g1856.w);
        bool do_coat = (cc_flag == 1u);

        uint coat_g1856_x = uint(255.0f * g1856.x);
        uint coat_g1856_y = uint(255.0f * g1856.y);
        uint coat_mat_idx = coat_g1856_x | ((coat_g1856_y << 8u) & 1792u);

        float3 N_coat = N;
        uint   coat_flags = mat_flags_orig;
        float  coat_strength = mw;
        float3 N_mid = Nd;
        uint   coat_bit6 = 0u;

        if (do_coat) {
            coat_flags = mat_flags_orig | 1u;
            uint coat_flag8 = coat_g1856_y & 8u;
            coat_strength = (coat_flag8 == 0u) ? g1856.z : 0.0f;
            coat_bit6 = (uint(255.0f * mw) >> 6u) & 1u;

            float3 N_det = N;
            if (coat_mat_idx != 2047u) {
                uint e_480 = table_slot(t0_base, 480u >> 3u);
                ByteAddressBuffer cb_480 = cbv_view(e_480);
                uint b_480 = cbv_shifted_base(e_480) + coat_mat_idx * 32u;
                float3 t_dir = asfloat(cb_480.Load3(b_480 + 0u));
                float3 b_dir = asfloat(cb_480.Load3(b_480 + 12u));
                float3 tang = normalize(t_dir - b_dir * dot(t_dir, b_dir));
                float3 bitang = normalize(cross(b_dir, t_dir));

                if (g1856.z < 1.0f) {
                    uint e_2112 = table_slot(t0_base, 2112u >> 3u);
                    float4 c2112_48 = asfloat(cbv_view(e_2112).Load4(cbv_base(e_2112) + 48u));
                    Texture2D<float4> tex_704 = ResourceDescriptorHeap[table_slot(t0_base, 704u >> 3u)];
                    float2 det_sample = tex_704.SampleLevel(s0, g1088.yz * c2112_48.w, 0.0f).xy;
                    float2 det_xy = (det_sample * 2.0f - 1.0f) * c2112_48.z;
                    N_det = normalize((tang * det_xy.x + bitang * det_xy.y) * (1.0f - g1856.z) + N);
                }

                float3 N_base = normalize(lerp(N_det, Nd, nd_blend));
                N_mid = N_base;

                if (coat_strength > 0.0196078438f) {
                    uint e_2112 = table_slot(t0_base, 2112u >> 3u);
                    ByteAddressBuffer cb_2112 = cbv_view(e_2112);
                    uint b_2112 = cbv_base(e_2112);
                    float3 c2112_80 = asfloat(cb_2112.Load3(b_2112 + 80u));
                    float  c2112_64 = asfloat(cb_2112.Load(b_2112 + 64u));

                    float2 uv_coat = float2(g1088.z, g1088.y) * 2.0f - 1.0f;
                    float3 b_shift = tang * uv_coat.y + bitang * uv_coat.x;
                    float  curv = pow(saturate(c2112_80.x * length(uv_coat)), c2112_80.z);
                    float3 nb = normalize(b_shift);
                    float3 v_1548 = -nb - b_dir;
                    float3 v_1556 = mad(c2112_80.y, v_1548, b_dir);
                    float3 v_1565 = normalize(mad(-curv, c2112_80.y * v_1548, v_1556));
                    N_coat = normalize(mad(coat_strength, v_1565 - N, N));
                    coat_flags = mat_flags_orig | 2053u;
                    depth_check_val = c2112_64;
                }
            }
            mat_flags = coat_flags;
            N = (coat_bit6 != 0u && (coat_flags & 1024u) != 0u) ? normalize(lerp(N_coat, N_mid, nd_blend)) : N_coat;
            rain_gate = N_mid.z;
        } else {
            // id == 29
            mat_flags = mat_flags_orig | 16u;
            if (decal_hit != 0u) {
                uint bit6_d = (uint(255.0f * mw) >> 6u) & 1u;
                float3 N_blend1 = normalize(lerp(N, Nd, mw));
                N_mid = N_blend1;
                if (bit6_d != 0u) {
                    N = normalize(lerp(N, N_blend1, nd_blend));
                } else {
                    N = N_blend1;
                }
                rain_gate = N_mid.z;
            } else {
                rain_gate = Nd.z;
            }
        }
    }

    uint e_0 = table_slot(t1_base, 0u);
    float3 sun_dir = asfloat(cbv_view(e_0).Load3(cbv_shifted_base(e_0) + 272u));

    bool is_path2 = (mat_flags & 1168u) != 0u;
    if (!is_path2) {
        float ndotl = -dot(N, sun_dir) + 0.01f;
        if (ndotl < 0.0f) {
            RWTexture2D<float4> uav_2016 = ResourceDescriptorHeap[table_slot(t0_base, 2016u >> 3u)];
            RWTexture2D<float4> uav_1984 = ResourceDescriptorHeap[table_slot(t0_base, 1984u >> 3u)];
            uav_2016[pxy] = 0.0f.xxxx;
            uav_1984[pxy] = 0.0f.xxxx;
            return;
        }
    }

    // View depth (optionally from tex_1184 if mat_flags & 64 && depth_check_val == 0)
    float ray_view_z = view_z;
    if ((mat_flags & 64u) != 0u && depth_check_val == 0.0f) {
        Texture2D<float4> tex_1184 = ResourceDescriptorHeap[table_slot(t0_base, 1184u >> 3u)];
        float depth_1184 = tex_1184.Load(pxy0).x;
        ray_view_z = m128_0.x / (d_base - depth_1184);
    }

    float4 c288_48 = asfloat(cb_288.Load4(b_288 + 48u));
    uint   c288_272_z = cb_288.Load(b_288 + 272u + 8u);
    bool   c288_272_b1 = ((c288_272_z >> 1u) & 1u) == 1u;
    float  dist_fade = c288_272_b1 ? saturate((ray_view_z - 75.0f) * 0.1f) : 1.0f;

    // Optional height fog / cloud shadow attenuation (tile_flags & 8)
    float sky_atten = 1.0f;
    if ((tile_flags & 8u) != 0u) {
        uint e_t0_288 = table_slot(t0_base, 288u >> 3u);
        float2 fog_p = asfloat(cbv_view(e_t0_288).Load2(cbv_shifted_base(e_t0_288) + 580u));

        uint e_t1_224 = table_slot(t1_base, 224u >> 3u);
        ByteAddressBuffer cb_224 = cbv_view(e_t1_224);
        uint b_224 = cbv_base(e_t1_224);
        float4 m224_0 = asfloat(cb_224.Load4(b_224 + 528u));
        float4 m224_1 = asfloat(cb_224.Load4(b_224 + 544u));
        float4 m224_2 = asfloat(cb_224.Load4(b_224 + 560u));

        float3 P_ws = ray_view_z * ray_off + c288_48.xyz;
        float  cs_u = dot(m224_0.xyz, P_ws) + m224_0.w;
        float  cs_v = dot(m224_1.xyz, P_ws) + m224_1.w;
        float  cs_z = dot(m224_2.xyz, P_ws) + m224_2.w;

        float2 cs_ndc = float2(cs_u, cs_v) * 2.0f - 1.0f;
        float  cs_max = max(abs(cs_ndc.x), abs(cs_ndc.y));
        float  cs_edge_fade = 1.0f;
        float  cs_s = 1.0f, cs_d = 0.0f, cs_ext = 0.0f;
        if (abs(cs_ndc.x) <= 1.0f && abs(cs_ndc.y) <= 1.0f) {
            Texture2D<float4> tex_1248 = ResourceDescriptorHeap[table_slot(t0_base, 1248u >> 3u)];
            float3 cs_val = tex_1248.SampleLevel(s1, float2(cs_u, cs_v), 0.0f).xyz;
            cs_s = cs_val.x;
            cs_d = cs_val.y;
            cs_ext = cs_val.z;
            cs_edge_fade = saturate((cs_max - 0.9f) * 10.0f);
        }
        float cloud_atten = exp2(-1.44269502f * min(cs_ext, max(0.0f, cs_d * cs_z - cs_s)));
        float base_atten = saturate(cloud_atten + fog_p.y);
        sky_atten = lerp(base_atten, fog_p.x, cs_edge_fade);
    }

    // Blue noise jitter & foliage/hair wetness attenuation
    Texture2DArray<float4> tex_1504 = ResourceDescriptorHeap[table_slot(t0_base, 1504u >> 3u)];
    float bn = tex_1504.Load(int4(px & 63u, py & 63u, 0, 0)).x;

    uint e_320 = table_slot(t0_base, 320u >> 3u);
    ByteAddressBuffer cb_320 = cbv_view(e_320);
    uint b_320 = cbv_shifted_base(e_320);
    uint frame_idx = cb_320.Load(b_320 + 1520u) & 63u;
    float jitter = frac_u22(mad(0.618034005f, float(frame_idx), bn));
    if (jitter >= 1.0f) jitter = 0.99999994f;

    float rain_weight = 1.0f;
    if (shading_model == 0u && rain_gate > 0.0f) {
        uint e_608 = table_slot(t0_base, 608u >> 3u);
        uint slot608 = cbv_view(e_608).Load(cbv_shifted_base(e_608) + g1376_zw * 48u + 12u) >> 16u;
        uint e_96 = table_slot(t0_base, 96u >> 3u);
        uint f96 = (cbv_view(e_96).Load(cbv_shifted_base(e_96) + slot608 * 32u + 24u) >> 20u) & 1u;
        if (f96 != 0u) {
            float s_r = saturate(dot(sun_dir, N) * 5.0f);
            float s2 = s_r * s_r;
            rain_weight = saturate(1.0f - s2 * mad(-2.0f, s_r, 3.0f));
        }
    }

    float shadow_fade = (rain_weight > 1e-4f) ? (rain_weight * sky_atten) : rain_weight;

    if (shadow_fade > 1e-4f && ((tile_flags & 8196u) != 0u)) {
        Texture2D<float4> tex_1760 = ResourceDescriptorHeap[table_slot(t0_base, 1760u >> 3u)];
        if ((c288_272_z & 2u) != 0u) {
            uint v1760 = asuint(tex_1760.Load(pxy0).x) & 255u;
            float fv = float(v1760) * 0.00392156886f;
            float base_w = ((mat_flags & 2u) != 0u) ? 0.0f : (1.0f - dist_fade);
            shadow_fade *= saturate(fv * fv + base_w);
        } else {
            Texture2D<float4> tex_1696 = ResourceDescriptorHeap[table_slot(t0_base, 1696u >> 3u)];
            int2 rot_off = asint(cb_320.Load2(b_320 + 1532u));
            int2 rc = int2(px, py) + rot_off;
            float rx0 = frac_u22(float(rc.x) * 0.333333343f);
            if (rx0 >= 1.0f) rx0 = 0.99999994f;
            rx0 = (float(rc.x) * 0.333333343f >= 0.0f) ? rx0 : -rx0;
            float ry0 = frac_u22(float(rc.y) * 0.333333343f);
            if (ry0 >= 1.0f) ry0 = 0.99999994f;
            ry0 = (float(rc.y) * 0.333333343f >= 0.0f) ? ry0 : -ry0;
            int h_idx = int(frame_idx) + int(mad(9.0f, ry0, 3.0f * rx0));
            uint rem9 = uint(h_idx) % 9u;
            float ang = (rem9 != 0u) ? float((0x18476352u >> ((rem9 * 4u + 28u) & 28u)) & 15u) * 0.100000001f : 0.9f;
            float frac_a = (ang * 0.5f - trunc(ang * 0.5f));
            float a_wrap = frac_a - round(frac_a);
            if (frac_a == 0.0f) a_wrap = frac_a;
            float rad = a_wrap * 6.28318548f;
            float sn = (abs(a_wrap) == 0.5f) ? 0.0f : sin(rad);
            float cs = (abs(a_wrap) == 0.25f) ? 0.0f : cos(rad);

            float2 fpx = float2(px, py);
            int2 hr0 = int2(uint(fpx.x + 1.05f * sn), uint(fpx.y + 1.05f * cs)) >> 1;
            int2 hr1 = int2(uint(fpx.x + 1.05f * cs), uint(fpx.y - 1.05f * sn)) >> 1;
            int2 hr2 = int2(uint(fpx.x - 1.05f * cs), uint(fpx.y + 1.05f * sn)) >> 1;
            int2 hr3 = int2(uint(fpx.x - 1.05f * sn), uint(fpx.y - 1.05f * cs)) >> 1;
            int2 hrC = int2(px >> 1u, py >> 1u);

            float z0 = abs(tex_1696.Load(int3(hr0, 0)).x);
            float z1 = abs(tex_1696.Load(int3(hr1, 0)).x);
            float z2 = abs(tex_1696.Load(int3(hr2, 0)).x);
            float z3 = abs(tex_1696.Load(int3(hr3, 0)).x);

            uint s0v = asuint(tex_1760.Load(int3(hr1, 0)).x);
            uint s1v = asuint(tex_1760.Load(int3(hr0, 0)).x);
            uint s2v = asuint(tex_1760.Load(int3(hr3, 0)).x);
            uint s3v = asuint(tex_1760.Load(int3(hr2, 0)).x);
            uint sCv = asuint(tex_1760.Load(int3(hrC, 0)).x);

            float az = abs(ray_view_z);
            float w0 = (abs(1.0f - az / z0) < 0.075f) ? 1.0f : 0.0f;
            float w1 = (abs(1.0f - az / z1) < 0.075f) ? 1.0f : 0.0f;
            float w2 = (abs(1.0f - az / z2) < 0.075f) ? 1.0f : 0.0f;
            float w3 = (abs(1.0f - az / z3) < 0.075f) ? 1.0f : 0.0f;

            float f0 = float(s0v & 255u) * 0.00392156886f;
            float f1 = float(s1v & 255u) * 0.00392156886f;
            float f2 = float(s2v & 255u) * 0.00392156886f;
            float f3 = float(s3v & 255u) * 0.00392156886f;
            float fC = float(sCv & 255u) * 0.00392156886f;

            float wsum = w0 + w1 + w2 + w3;
            float num = f0*f0 * w1 + f1*f1 * w0 + f2*f2 * w3 + f3*f3 * w2;
            float f_avg = (wsum == 0.0f) ? ((((sCv >> 13u) & 1u) == 1u || ((s0v >> 13u) & 1u) + ((s1v >> 13u) & 1u) + ((s2v >> 13u) & 1u) + ((s3v >> 13u) & 1u) > 0u) ? 0.0f : fC*fC) : (num / wsum);
            bool any_b13 = (((sCv >> 13u) & 1u) == 1u) || ((((s0v >> 13u) & 1u) + ((s1v >> 13u) & 1u) + ((s2v >> 13u) & 1u) + ((s3v >> 13u) & 1u)) > 0);
            float base_w = ((mat_flags & 2u) != 0u) ? 0.0f : (1.0f - dist_fade);
            float fade_b = any_b13 ? f_avg : saturate(f_avg + base_w);
            shadow_fade *= fade_b;
        }
    }

    float shadow_out = shadow_fade;

    if (shadow_fade > 1e-4f) {
        // Screen-space contact shadow raymarch setup
        float4 c288_96  = asfloat(cb_288.Load4(b_288 + 96u));
        float4 c288_112 = asfloat(cb_288.Load4(b_288 + 112u));
        float  c288_144_z = asfloat(cb_288.Load(b_288 + 144u + 8u));
        float  c288_144_w = asfloat(cb_288.Load(b_288 + 144u + 12u));
        float4 c288_176 = asfloat(cb_288.Load4(b_288 + 176u));
        float4 c288_240 = asfloat(cb_288.Load4(b_288 + 240u));
        float4 c288_256 = asfloat(cb_288.Load4(b_288 + 256u));
        float4 c288_272 = asfloat(cb_288.Load4(b_288 + 272u));
        float  c288_288_z = asfloat(cb_288.Load(b_288 + 288u + 8u));
        uint   ray_flags_raw = asuint(c288_240.w);

        float  fade_t = saturate((1.0f - dist_fade) * (-2.0f) + 1.0f);
        uint   g800_b01 = g800_y & 3u;
        uint   g800_b3  = (g800_y >> 3u) & 1u;
        bool   cond_a = ((g800_b3 == 1u || g800_b01 == 1u) && fade_t == 0.0f);
        bool   nz_fade = (fade_t != 0.0f && g800_b3 != 1u);

        float  bias_off = mad(0.005f, jitter, 0.005f);
        float  ndotg = dot(Ng, N);
        float  bias_w = saturate(1.0f - (ndotg * ndotg) * (ndotg * ndotg)) * bias_off;
        float3 P_ray_ws = N * (c288_288_z * ray_view_z) + P0;
        if (cond_a || ((g800_y & 64u) != 0u)) {
            P_ray_ws = Ng * bias_w + P_ray_ws;
        } else if (shading_model != 5u && (mat_flags & 3104u) == 0u) {
            P_ray_ws = Ng * bias_w + P_ray_ws;
        }

        float p_pos_thick;
        float p_neg_thick;
        float p_neg_fade;
        float ray_len;
        uint  ray_flags = ray_flags_raw;

        if (cond_a) {
            p_pos_thick = c288_176.z;
            p_neg_thick = c288_240.z;
            p_neg_fade  = sqrt(c288_144_z);
            ray_len     = max(ray_view_z, 0.4f) * c288_176.y;
        } else {
            float r_2913 = mad(c288_112.y, fade_t, c288_96.y);
            float r_2949 = mad(c288_112.z, fade_t, c288_96.z);
            float r_2973 = mad(c288_240.y, fade_t, c288_240.x);
            float r_3007 = mad(c288_112.x, fade_t, c288_96.x);

            float sm_t = saturate((ray_view_z - c288_256.x) / (c288_256.y - c288_256.x));
            float sm_z = sm_t * sm_t * mad(-2.0f, sm_t, 3.0f);
            float v_3066 = nz_fade ? lerp(r_2973, c288_256.z, sm_z) : r_2973;
            float v_3069 = nz_fade ? lerp(r_3007, c288_256.w, sm_z) : r_3007;
            float v_3071 = nz_fade ? lerp(r_2949, c288_272.x, sm_z) : r_2949;

            p_pos_thick = r_2913;
            p_neg_thick = v_3066;
            p_neg_fade  = sqrt(v_3071);
            float base_len = max(ray_view_z, 2.5f) * v_3069;
            if (fade_t == 0.0f) {
                ray_len = min(8.0f, base_len);
            } else {
                ray_len = mad(base_len * mad(0.65f, fade_t, 1.0f) - 8.0f, fade_t, 8.0f);
                if (fade_t > jitter) {
                    ray_flags &= ~16u;
                }
            }
        }

        // Transform P_ray_ws and P_end_ws to clip/screen space
        float4 vp0 = asfloat(cb_288.Load4(b_288 + 496u));
        float4 vp1 = asfloat(cb_288.Load4(b_288 + 512u));
        float4 vp2 = asfloat(cb_288.Load4(b_288 + 528u));
        float4 vp3 = asfloat(cb_288.Load4(b_288 + 544u));

        uint e_256 = table_slot(t1_base, 256u >> 3u);
        ByteAddressBuffer cb_256 = cbv_view(e_256);
        uint b_256 = cbv_base(e_256);
        float2 p256_0 = asfloat(cb_256.Load2(b_256 + 352u + 8u));
        float2 p256_1 = asfloat(cb_256.Load2(b_256 + 368u + 8u));
        float2 p256_2 = asfloat(cb_256.Load2(b_256 + 384u + 8u));
        float2 p256_3 = asfloat(cb_256.Load2(b_256 + 400u + 8u));

        float3 P_end_ws = P_ray_ws - sun_dir * ray_len;
        float4 clip_end = float4(
            vp0.x * P_end_ws.x + vp1.x * P_end_ws.y + vp2.x * P_end_ws.z + vp3.x,
            vp0.y * P_end_ws.x + vp1.y * P_end_ws.y + vp2.y * P_end_ws.z + vp3.y,
            vp0.z * P_end_ws.x + vp1.z * P_end_ws.y + vp2.z * P_end_ws.z + vp3.z,
            vp0.w * P_end_ws.x + vp1.w * P_end_ws.y + vp2.w * P_end_ws.z + vp3.w
        );
        float inv_we = 1.0f / clip_end.w;
        float2 end_uv = float2((clip_end.x + clip_end.w) * 0.5f, (clip_end.w - clip_end.y) * 0.5f) * inv_we;
        float  end_z  = clip_end.z * inv_we;

        float4 clip_ray = float4(
            p256_0.x * P_ray_ws.x + p256_1.x * P_ray_ws.y + p256_2.x * P_ray_ws.z + p256_3.x,
            p256_0.y * P_ray_ws.x + p256_1.y * P_ray_ws.y + p256_2.y * P_ray_ws.z + p256_3.y,
            0.0f, 0.0f
        );
        float  inv_wr = 1.0f / clip_ray.y;
        float  start_z = clip_ray.x * inv_wr;

        float n_steps = cond_a ? 6.0f : 32.0f;
        float inv_n   = 1.0f / n_steps;
        float step_m  = (asuint(c288_272.z) != 0u) ? 2.0f : 1.0f;
        float growth  = cond_a ? 1.15f : 1.25f;

        float2 d_uv_full = end_uv - uv;
        float  dz_full   = end_z - start_z;
        float2 d_px = d_uv_full * vp.xy;
        float  inv_px_len = rsqrt(dot(d_px, d_px));
        float  px_step = step_m * inv_n;

        float2 step_uv = d_uv_full * (px_step * inv_px_len);
        float  step_z  = (dz_full * inv_n) * step_m * inv_px_len;
        float2 cur_uv  = uv + d_uv_full * (inv_n * step_m * inv_px_len);
        float  cur_z   = start_z + (dz_full * inv_n) * step_m * inv_px_len;

        bool flag_bit2 = ((ray_flags >> 2u) & 1u) == 1u;
        bool flag_bit9 = ((ray_flags >> 9u) & 1u) == 1u;

        float v_3093 = (g800_b3 == 0u) ? c288_272.y : 0.9f;
        float pos_fade = flag_bit2 ? v_3093 : p_neg_fade;
        float thick_p  = flag_bit2 ? p_neg_thick : p_pos_thick;
        float step_dt  = inv_n;
        float thick_scale = 1.0f;
        if (flag_bit9) {
            float d0 = end_z - cur_z;
            float d1 = cur_z - d0;
            thick_scale = max(abs(d0), d1);
        }

        uint e_2176 = table_slot(t0_base, 2176u >> 3u);
        uint hiz_slot = (cbv_view(e_2176).Load(cbv_base(e_2176) + 528u + 8u) << 5u) >> 5u;
        Texture2D<float4> tex_hiz = ResourceDescriptorHeap[hiz_slot];

        float z_ref = c288_48.w + 1.0f;
        float ray_shadow = 1.0f;
        bool  is_loop_b = (ray_flags & 32u) != 0u;
        bool  stop_48_pos = (ray_flags & 48u) != 0u;

        [unroll]
        for (int i = 0; i < 12; ++i) {
            if (i == 4 && is_loop_b) {
                float2 probe_uv = lerp(cur_uv, end_uv, jitter);
                float  probe_d  = tex_1344.SampleLevel(s2, probe_uv, 0.0f).x;
                if (!WaveActiveAnyTrue(probe_d < 0.0f)) {
                    break;
                }
            }

            float2 tap_uv = cur_uv + step_uv * jitter;
            float  tap_z  = cur_z  + step_z  * jitter;
            float  raw_d  = tex_hiz.SampleLevel(s2, tap_uv, 0.0f).x;
            bool   is_neg = (raw_d < 0.0f);
            float  abs_d  = abs(raw_d);

            float fade_i = is_neg ? p_neg_fade : ((i < 4 || !stop_48_pos) ? pos_fade : 0.0f);
            float step_s = 1.0f;

            if (!flag_bit9) {
                float tw = is_neg ? thick_p : p_pos_thick;
                if ((z_ref - tap_z) < tw * (z_ref - abs_d)) {
                    float h = (abs_d < tap_z) ? 0.0f : -1.0f;
                    step_s = mad(fade_i, h, 1.0f);
                }
            } else {
                float max_t = thick_scale * step_dt;
                float rz = tap_z + max_t;
                if (abs(rz - abs_d) < max_t) {
                    step_s = 1.0f - fade_i;
                }
            }

            ray_shadow *= step_s;
            cur_uv += step_uv;
            cur_z  += step_z;
            step_uv *= growth;
            step_z  *= growth;
            step_dt *= growth;
        }

        float dist_atten_coeff = (uint(shading_model - 3u) > 1u && nz_fade) ? c288_144_w : 0.0125f;
        float atten_dist = saturate(dist_atten_coeff * ray_view_z);
        float dir_gate = (dot(sun_dir, N) < 0.0f) ? 1.0f : 0.0f;
        float fade_to  = mad(ray_shadow - 1.0f, dir_gate, 1.0f);
        shadow_out = saturate(lerp(fade_to, ray_shadow, atten_dist)) * shadow_fade;
    }

    float c288_80_z = asfloat(cb_288.Load(b_288 + 80u + 8u));
    float final_shadow = lerp(shadow_out, 1.0f, c288_80_z);
    float out_2016 = sqrt(final_shadow);

    RWTexture2D<float4> uav_2016 = ResourceDescriptorHeap[table_slot(t0_base, 2016u >> 3u)];
    RWTexture2D<float4> uav_1984 = ResourceDescriptorHeap[table_slot(t0_base, 1984u >> 3u)];
    uav_2016[pxy] = out_2016.xxxx;
    uav_1984[pxy] = 1.0f.xxxx;
}
