// 6539386abadf88c7, pixel (paired with mesh shader 89a622617919c92a).
// Exact native SM 6.6 HLSL replacement:
// - Eliminates WaveReadLaneFirst/IsHelperLane scalarization inside the voxel volume loop,
//   IsHelperLane quad-liveness check around discard, redundant t252/t253/CBV/RawView lookups,
//   legacy_mul NaN/zero select bloat, FMax/FMin NaN/zero select bloat, and dead code in the
//   Fresnel/voxel paths.
// - Preserves exact quad derivative/QuadReadLaneAt ordering before discard and exact
//   bit-level constants, signatures, and interpolation modes.
// - Matches 6539386abadf88c7's exact table offsets (cam_pos at tbl_B+0x180, jitter at tbl_B+0xe0),
//   f^10 Fresnel roughness curve, and unclamped tint_w / out_opacity intermediates.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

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

Texture2D<float4> heap_tex2d(uint idx) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(idx, VIEW_TITLE_LIMIT)];
    return r;
}

struct PSInput {
    noperspective   float4 pos      : SV_Position;
    linear          float4 tc0      : TEXCOORD0;
    linear          float3 tc1      : TEXCOORD1;
    linear          float  col3     : COLOR3;
    linear          float3 tc11     : TEXCOORD11;
    linear          float3 tc2      : TEXCOORD2;
    linear          float3 tc3      : TEXCOORD3;
    linear          float3 tc4      : TEXCOORD4;
    nointerpolation uint   tc5      : TEXCOORD5;
    nointerpolation uint   is_front : SV_IsFrontFace;
    linear          float4 col1     : COLOR1;
    linear          float4 tc6      : TEXCOORD6;
    linear          float3 bary     : SV_Barycentrics;
};

struct PSOutput {
    float4 target0 : SV_Target0;
    float4 target1 : SV_Target1;
    float2 target2 : SV_Target2;
};

PSOutput main(PSInput stage_input) {
    PSOutput stage_output = (PSOutput)0;

    uint tbl_A = ud[2].x;
    uint tbl_B = ud[2].y;
    uint tbl_C = ud[2].z;
    uint mat_off = ud[3].z;

    RawView rv_A_ac0 = make_raw(table_entry(tbl_A, 0xac0u));
    RawView rv_B_60  = make_raw(table_entry(tbl_B, 0x60u));
    RawView rv_C_0   = make_cbv(table_entry(tbl_C, 0u));
    RawView rv_A_b20 = make_raw(table_entry(tbl_A, 0xb20u));
    RawView rv_A_120 = make_raw(table_entry(tbl_A, 0x120u));
    RawView rv_A_320 = make_raw(table_entry(tbl_A, 0x320u));
    RawView rv_A_6e0 = make_raw(table_entry(tbl_A, 0x6e0u));

    uint3 tex_raws = raw_load3(rv_A_ac0, mat_off);
    uint tex0_slot = tex_raws.x & 0x07ffffffu;
    uint tex1_slot = tex_raws.y & 0x07ffffffu;
    uint tex2_slot = tex_raws.z & 0x07ffffffu;

    // Sample all textures unconditionally before any discard so quad derivatives remain valid.
    SamplerState s82 = SamplerDescriptorHeap[82];
    SamplerState s75 = SamplerDescriptorHeap[75];
    SamplerState s67 = SamplerDescriptorHeap[67];
    float4 tex0 = heap_tex2d(tex0_slot).Sample(s82, stage_input.tc0.xy);
    float2 tex2 = heap_tex2d(tex2_slot).Sample(s75, stage_input.tc0.xy).xy;
    float4 tex1 = heap_tex2d(tex1_slot).Sample(s67, stage_input.tc0.xy);

    uint mat_id = raw_load1(rv_B_60, 20u);
    uint cluster_raw = raw_load1(rv_A_b20, mat_id * 48u + 36u);
    uint cluster_off = (cluster_raw & 0xffffu) * 76u;

    float2 c_a0 = asfloat(cbv_load2(rv_C_0, 160u));
    float4 c_90 = asfloat(cbv_load4(rv_C_0, 144u));

    bool alpha_pass = true;
    if (c_a0.x != 0.0f) {
        float3 p = stage_input.tc11;
        float3 p0 = asfloat(QuadReadLaneAt(asuint(p), 0u));
        float3 p1 = asfloat(QuadReadLaneAt(asuint(p), 1u));
        float3 p2 = asfloat(QuadReadLaneAt(asuint(p), 2u));
        float3 dpdx = p1 - p0;
        float3 dpdy = p2 - p0;
        float3 n1 = cross(dpdx, dpdy);
        n1 *= rsqrt(dot(n1, n1));
        float3 n2 = n1 * rsqrt(dot(n1, n1));
        float3 v_dir = p * rsqrt(dot(p, p));
        float ndotv = -dot(v_dir, n2);
        float fresnel_alpha = 1.0f - exp2(c_a0.x * log2(abs(ndotv)));
        float alpha_thresh = min(c_a0.y, c_90.w + fresnel_alpha);
        alpha_pass = !(alpha_thresh > saturate(tex0.w));
    } else if (c_90.w != 0.0f) {
        float alpha_thresh = min(c_a0.y, c_90.w);
        alpha_pass = !(alpha_thresh > saturate(tex0.w));
    }

    uint a_120_flags = raw_load1(rv_A_120, 40u);
    uint cluster_flags = raw_load1(rv_A_320, cluster_off + 72u);

    float cutout_alpha = 1.0f;
    if (((a_120_flags & 1u) != 0u) && ((cluster_flags & 16u) == 0u)) {
        uint vol_count = raw_load1(rv_A_320, cluster_off);
        if (vol_count > 0u) {
            RawView rv_B_180 = make_cbv(table_entry(tbl_B, 0x180u));
            RawView rv_A_8e0 = make_raw(table_entry(tbl_A, 0x8e0u));
            float3 cam_pos = asfloat(cbv_load3(rv_B_180, 192u));
            float3 rel_pos = stage_input.tc4 - cam_pos;
            float dist_thresh = max(0.0f, asfloat(raw_load1(rv_A_120, 32u)));

            for (uint idx = 0u; idx < vol_count && idx < 128u; ++idx) {
                uint vol_idx = raw_load1(rv_A_320, cluster_off + 4u + idx * 4u);
                uint vol_off = vol_idx * 84u;

                uint  bitmask_off = raw_load1(rv_A_8e0, vol_off);
                float3 m_col0     = asfloat(raw_load3(rv_A_8e0, vol_off + 4u));
                float4 r16        = asfloat(raw_load4(rv_A_8e0, vol_off + 16u));
                float4 r32        = asfloat(raw_load4(rv_A_8e0, vol_off + 32u));
                uint4  r48_u      = raw_load4(rv_A_8e0, vol_off + 48u);
                float4 r48        = asfloat(r48_u);
                float4 r64        = asfloat(raw_load4(rv_A_8e0, vol_off + 64u));

                uint3 dim = uint3(
                    r48_u.y & 1023u,
                    (r48_u.y >> 10u) & 1023u,
                    (r48_u.y >> 20u) & 1023u
                );
                float3 box_min = float3(r48.z, r48.w, r64.x);
                float3 box_max = float3(r64.y, r64.z, r64.w);
                float3 cell_size = (box_max - box_min) / float3(dim);

                float3 d = rel_pos - float3(r16.x, r32.x, r48.x);
                float3 local_pos = float3(
                    dot(float3(m_col0.x, r16.y, r32.y), d),
                    dot(float3(m_col0.y, r16.z, r32.z), d),
                    dot(float3(m_col0.z, r16.w, r32.w), d)
                );
                float3 grid_pos = (local_pos - box_min) / cell_size;

                float dist;
                if (all(grid_pos >= 0.0f) && all(grid_pos < float3(dim))) {
                    float3 edge_dist = min(float3(dim) - grid_pos, grid_pos) * cell_size;
                    dist = -min(edge_dist.x, min(edge_dist.y, edge_dist.z));
                } else {
                    float3 clamped = clamp(grid_pos, 0.0f, float3(dim));
                    dist = length((grid_pos - clamped) * cell_size);
                }

                if ((bitmask_off != 0xffffffffu) && (dist <= dist_thresh)) {
                    if (dist <= 0.0f) {
                        int3 cell = int3(floor(grid_pos));
                        float softness = asfloat(raw_load1(rv_A_120, 12u));
                        float occ_sum = 0.0f;
                        float tot_sum = 0.0f;
                        for (int dx = -1; dx <= 1; ++dx) {
                            for (int dy = -1; dy <= 1; ++dy) {
                                for (int dz = -1; dz <= 1; ++dz) {
                                    int3 vc = cell + int3(dx, dy, dz);
                                    float3 delta = (float3(vc) + 0.5f) - grid_pos;
                                    float arg = saturate(-0.6666666865348816f * (length(delta) - 1.5f));
                                    float lg = log2(arg);
                                    float w = exp2((softness == 0.0f || lg == 0.0f) ? 0.0f : softness * lg);
                                    if (all(uint3(vc) < dim)) {
                                        uint bit_idx = (uint(vc.z) * dim.y + uint(vc.y)) * dim.x + uint(vc.x);
                                        uint word = raw_load1(rv_A_ac0, bitmask_off + ((bit_idx >> 3u) & 536870908u));
                                        if ((word & (1u << (bit_idx & 31u))) != 0u) {
                                            occ_sum += w;
                                        }
                                    }
                                    tot_sum += w;
                                }
                            }
                        }
                        cutout_alpha = 1.0f - occ_sum / tot_sum;
                    }
                    break;
                }
            }
        }
    }

    float front_sign = (stage_input.is_front != 0u) ? 1.0f : -1.0f;

    float2 c_20 = asfloat(cbv_load2(rv_C_0, 32u));
    float4 c_80 = asfloat(cbv_load4(rv_C_0, 128u));

    float2 n_xy = tex2 * 2.0f - 1.0f;
    float n_z = sqrt(max(9.999999747378752e-05f, 1.0f - n_xy.y * n_xy.y - n_xy.x * n_xy.x));
    float2 n_xy_scaled = (c_80.y != 1.0f) ? (c_80.y * n_xy) : n_xy;
    float3 N_raw = n_xy_scaled.x * stage_input.tc2 + n_xy_scaled.y * stage_input.tc3 + (front_sign * stage_input.tc1) * n_z;
    float3 N = N_raw * rsqrt(dot(N_raw, N_raw));

    // Quad normal derivatives before discard so helper lanes remain valid.
    float3 N0 = asfloat(QuadReadLaneAt(asuint(N), 0u));
    float3 N1 = asfloat(QuadReadLaneAt(asuint(N), 1u));
    float3 N2 = asfloat(QuadReadLaneAt(asuint(N), 2u));
    float3 dNdx = N1 - N0;
    float3 dNdy = N2 - N0;
    float dN_sq = dot(dNdx, dNdx) + dot(dNdy, dNdy);

    float3 V_norm = stage_input.tc4 * rsqrt(dot(stage_input.tc4, stage_input.tc4));
    float NdotV = -dot(N, V_norm);
    float fresnel = saturate(1.0f - NdotV);
    float f2 = fresnel * fresnel;
    float f4 = f2 * f2;
    float f10 = f4 * f4 * f2;

    float a_6e0_1568 = asfloat(raw_load1(rv_A_6e0, 1568u));
    float spec_aa = sqrt(min(0.18000000715255737f, (0.15915493667125702f * dN_sq) * (a_6e0_1568 + 1.0f)));
    float rough_base = mad(f10, (c_80.z + 1.0f) * tex1.y - tex1.y, tex1.y);
    float roughness = saturate(rough_base + spec_aa);

    float lum = mad(0.07209999859333038f, tex0.z, mad(0.21250000596046448f, tex0.x, 0.715399980545044f * tex0.y));
    float tint_w = c_20.x * (tex1.w * stage_input.col1.w);
    float3 out_rgb = mad(mad(c_20.y * lum, stage_input.col1.xyz, -tex0.xyz), tint_w, tex0.xyz);
    float out_opacity = c_80.w * tex0.w;
    float final_alpha = cutout_alpha * stage_input.col3;

    RawView rv_B_e0 = make_raw(table_entry(tbl_B, 0xe0u));
    float2 jitter = asfloat(raw_load2(rv_B_e0, 68u));
    float2 vel = (stage_input.tc6.xy / stage_input.tc6.w - stage_input.pos.xy) + jitter * 0.5f;
    int ao_or_mask = int(10.0f * stage_input.tc0.y);

    if (((cluster_flags & 2u) == 0u) && (c_90.z != 0.0f)) {
        float2 fade_params = asfloat(raw_load2(rv_A_6e0, 1512u));
        float fade = saturate(fade_params.y * (stage_input.pos.w - fade_params.x));
        float fade3 = fade * fade * fade;
        final_alpha = fade * final_alpha;
        vel = fade3 * vel;
        ao_or_mask = int(fade3 * float(ao_or_mask));
    }

    uint dither_seed = raw_load1(rv_A_6e0, 1520u);
    RawView rv_A_640 = make_raw(table_entry(tbl_A, 0x640u));
    RawView rv_B_20  = make_raw(table_entry(tbl_B, 0x20u));
    float a_640_608 = asfloat(raw_load1(rv_A_640, 608u));
    float a_640_620 = asfloat(raw_load1(rv_A_640, 620u));
    uint b_20_32    = raw_load1(rv_B_20, 32u);

    uint frame_idx = (dither_seed + ((uint(ao_or_mask) << 4u) | 9u)) & 63u;
    float2 p_ign = float(frame_idx) * 5.588237762451172f + stage_input.pos.xy;
    float ign0 = frac(mad(0.0671105608344078f, p_ign.x, 0.005837149918079376f * p_ign.y));
    if (ign0 >= 1.0f) {
        ign0 = asfloat(0x3f7fffffu);
    }
    float ign1 = frac(52.98291778564453f * ign0);
    if (ign1 >= 1.0f) {
        ign1 = asfloat(0x3f7fffffu);
    }
    float one_minus_alpha = 1.0f - final_alpha;
    float dither_mul = (b_20_32 != 0u) ? (a_640_608 * one_minus_alpha) : mad(-a_640_608, one_minus_alpha, 1.0f);
    float dither_thresh = saturate(out_opacity * a_640_620) * dither_mul;

    if (!alpha_pass || (ign1 > dither_thresh)) {
        discard;
        return stage_output;
    }

    float l1 = abs(N.x) + abs(N.y) + abs(N.z);
    float inv_l1 = 1.0f / l1;
    float oct_fold = saturate(-N.z * inv_l1);
    float2 oct_xy = float2(
        mad(N.x, inv_l1, (N.x * inv_l1 >= 0.0f) ? oct_fold : -oct_fold),
        mad(N.y, inv_l1, (N.y * inv_l1 >= 0.0f) ? oct_fold : -oct_fold)
    ) * 0.5f + 0.5f;

    stage_output.target0 = float4(out_rgb, 1.0f - roughness);
    stage_output.target1 = float4(oct_xy.x, oct_xy.y, 1.0f - tex1.x, 0.0f);
    stage_output.target2 = vel;
    return stage_output;
}
