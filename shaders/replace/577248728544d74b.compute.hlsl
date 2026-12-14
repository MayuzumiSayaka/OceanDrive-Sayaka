// 577248728544d74b, compute: Volumetric fog & aerial perspective composite over scene/translucency depth.
// [numthreads(64, 1, 1)], one 8x8 tile per threadgroup (px = gid.x*8 + (tid&7), py = gid.y*8 + (tid>>3)).
//
// Native SM 6.6 replacement:
// - Eliminates Wave64->32 LDS thread-ID counter, barrier, and atomicrmw overhead via SV_GroupIndex.
// - Merges the duplicated Pass A (tile bit == 0) and Pass B (tile bit != 0) pipelines into one path.
// - Hoists table_lists (t252), view_shifts (t253), and CBV loads, coalescing consecutive reads.
// - Computes 2x2 quad gradients once per corner and once for the 9-tap fallback loop.
//
// Bindings (matching translation interface):
// - b0 space0: UserData (8 dwords: ud[1].x = table A, ud[1].y = table B)
// - s0, s1 space0: immediate samplers (point/linear clamp)
// - t252, t253 space1: descriptor table lists, view buffer byte shifts

cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

SamplerState s0 : register(s0, space0);
SamplerState s1 : register(s1, space0);

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

static const uint HEAP_VIEW_SLOT = 606783u;
static const uint NULL_SLOT      = 999999u;
static const uint SHIFT_MASK     = 2097151u;
static const uint MAX_BYTE       = 2147483584u;

static const float2 TAP_OFFSETS[9] =
{
    float2(-1.0f,  1.0f),
    float2( 1.0f,  1.0f),
    float2( 1.0f, -1.0f),
    float2(-1.0f, -1.0f),
    float2(-1.0f,  0.0f),
    float2( 0.0f,  1.0f),
    float2( 1.0f,  0.0f),
    float2( 0.0f, -1.0f),
    float2( 0.0f,  0.0f),
};

uint table_entry(uint table_base, uint off)
{
    return table_lists.Load(min(((table_base + off) >> 5u) << 2u, MAX_BYTE));
}

ByteAddressBuffer cbv_view(uint e)
{
    return ResourceDescriptorHeap[min((e >> 31u) != 0u ? HEAP_VIEW_SLOT : e, NULL_SLOT)];
}

uint cbv_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : 0u;
}

uint cbv_shifted_base(uint e)
{
    return (e >> 31u) != 0u ? (e << 4u) : view_shifts.Load(min(e, SHIFT_MASK) << 2u);
}

uint shifted_load(ByteAddressBuffer v, uint base, uint off)
{
    uint at = off + base;
    return v.Load(min(at < base ? off : at, MAX_BYTE));
}

uint2 shifted_load2(ByteAddressBuffer v, uint base, uint off)
{
    uint at = off + base;
    return v.Load2(min(at < base ? off : at, MAX_BYTE));
}

uint3 shifted_load3(ByteAddressBuffer v, uint base, uint off)
{
    uint at = off + base;
    return v.Load3(min(at < base ? off : at, MAX_BYTE));
}

uint4 shifted_load4(ByteAddressBuffer v, uint base, uint off)
{
    uint at = off + base;
    return v.Load4(min(at < base ? off : at, MAX_BYTE));
}

void quad_grad(float v, uint q0, out float dx, out float dy)
{
    float v0 = WaveReadLaneAt(v, q0);
    dx = WaveReadLaneAt(v, q0 | 1u) - v0;
    dy = WaveReadLaneAt(v, q0 | 2u) - v0;
}

float fog_depth_err(float sample_z, float target_z, float ref_z)
{
    float diff = abs(sample_z - target_z);
    if (ref_z < target_z && ref_z < sample_z)
        diff = 0.0f;
    return diff / max(sample_z, 1e-5f);
}

[numthreads(64, 1, 1)]
void main(uint3 gid : SV_GroupID, uint tid : SV_GroupIndex)
{
    uint table_a = ud[1].x;
    uint table_b = ud[1].y;

    uint e_a9   = table_entry(table_a, 288u);
    uint e_view = table_entry(table_a, 3232u);
    uint e_b0   = table_entry(table_b, 0u);

    ByteAddressBuffer buf_a9  = cbv_view(e_a9);
    ByteAddressBuffer cb_view = cbv_view(e_view);
    ByteAddressBuffer buf_b0  = cbv_view(e_b0);

    uint base_a9   = cbv_shifted_base(e_a9);
    uint base_view = cbv_base(e_view);
    uint base_b0   = cbv_shifted_base(e_b0);

    uint px = (gid.x << 3u) + (tid & 7u);
    uint py = (gid.y << 3u) + ((tid >> 3u) & 7u);
    uint tile_y = py >> 4u;
    uint tile_bit = 1u << (py & 15u);

    Texture2D<float4> tex_depth0 = ResourceDescriptorHeap[min(table_entry(table_b, 32u), NULL_SLOT)];
    Texture2D<float4> tex_mask_a = ResourceDescriptorHeap[min(table_entry(table_a, 2272u), NULL_SLOT)];

    uint2 dims_a9 = shifted_load2(buf_a9, base_a9, 900u);
    uint cx = min(px, dims_a9.x - 1u);
    uint cy = min(tile_y, dims_a9.y - 1u);

    float depth0 = tex_depth0.Load(int3(px, py, 0)).x;
    uint mask_a = asuint(tex_mask_a.Load(int3(cx, cy, 0)).x);
    bool has_a = (mask_a & tile_bit) != 0u;

    float4 v424 = asfloat(shifted_load4(cb_view, base_view, 424u));
    float2 view_z = v424.xy;
    float2 inv_res = v424.zw;

    float2 uv_scale = asfloat(shifted_load2(buf_b0, base_b0, 76u));
    float2 uv = (float2(px, py) + 0.5f) * uv_scale;

    float depth_lin0 = view_z.x / ((view_z.y + 1.0f) - depth0);
    bool is_sky0 = (depth0 <= 0.0f);

    uint q0 = WaveGetLaneIndex() & ~3u;
    float dx_uv_x, dy_uv_x, dx_uv_y, dy_uv_y;
    quad_grad(uv.x, q0, dx_uv_x, dy_uv_x);
    quad_grad(uv.y, q0, dx_uv_y, dy_uv_y);
    float2 ddx_uv = float2(dx_uv_x, dx_uv_y);
    float2 ddy_uv = float2(dy_uv_x, dy_uv_y);

    bool run_fog = true;
    if (has_a)
    {
        Texture2D<float4> tex_depth1 = ResourceDescriptorHeap[min(table_entry(table_b, 160u), NULL_SLOT)];
        float2 z1_params = asfloat(shifted_load2(buf_b0, base_b0, 8u));
        float depth1 = tex_depth1.Load(int3(px, py, 0)).x;
        float depth_lin1 = z1_params.x / ((z1_params.y + 1.0f) - depth1);
        run_fog = !(depth_lin1 > depth_lin0);
    }

    float3 insc  = float3(1.0f, 1.0f, 1.0f);
    float3 trans = float3(0.0f, 0.0f, 0.0f);

    if (run_fog)
    {
        uint bn_slot = min(table_entry(table_a, 2400u), NULL_SLOT);
        Texture2DArray<float4> tex_bn = ResourceDescriptorHeap[bn_slot];
        Texture2D<float4> tex_b2 = ResourceDescriptorHeap[min(table_entry(table_b, 64u), NULL_SLOT)];
        Texture2D<float4> tex_b3 = ResourceDescriptorHeap[min(table_entry(table_b, 96u), NULL_SLOT)];
        Texture2D<float4> tex_b4 = ResourceDescriptorHeap[min(table_entry(table_b, 128u), NULL_SLOT)];

        uint frame_idx = shifted_load(buf_a9, base_a9, 1520u) & 15u;
        float2 c1264 = asfloat(shifted_load2(cb_view, base_view, 1264u));
        float3 c1280 = asfloat(shifted_load3(cb_view, base_view, 1280u));

        float4 g = tex_b2.GatherAlpha(s0, uv) * 3.0f + 1.0f;
        float g_max = max(max(g.x, g.y), max(g.z, g.w)) - 1.0f;
        float lerp_t = saturate(depth_lin0 * c1280.y + c1280.z);
        float spread = lerp(c1264.y - c1264.x, c1280.x - c1264.y, lerp_t)
                     * (1.0f - min(3.0f, g_max) / 3.0f) + c1264.x;

        uint bx = px & 63u;
        uint by = py & 63u;
        float bn0 = tex_bn.Load(int4(by, bx, 0, 0)).x;
        float bn1 = tex_bn.Load(int4(bx, by, 0, 0)).x;
        float bn_phase = float(frame_idx) * asfloat(0x3F1E377Au);
        float2 jitter = float2(
            min(frac(bn0 + bn_phase), asfloat(0x3F7FFFFFu)),
            min(frac(bn1 + bn_phase), asfloat(0x3F7FFFFFu))
        ) * spread * inv_res;

        float z_target = depth_lin0;
        if (is_sky0)
        {
            uint e_b7 = table_entry(table_b, 224u);
            ByteAddressBuffer buf_b7 = cbv_view(e_b7);
            uint base_b7 = cbv_base(e_b7);

            float planet_r = asfloat(shifted_load(cb_view, base_view, 2332u));
            float cam_h = asfloat(shifted_load(buf_b7, base_b7, 200u));
            float r_cam = (planet_r + 1.0f + max(cam_h, 0.0f)) - cam_h;
            float two_r = planet_r + planet_r;
            float c_term = r_cam * r_cam - planet_r * planet_r;

            float2 ndc = float2(2.0f * uv.x - 1.0f, -2.0f * uv.y + 1.0f);
            float4 m0 = asfloat(shifted_load4(buf_b0, base_b0, 16u));
            float2 m1 = asfloat(shifted_load2(buf_b0, base_b0, 32u));
            float3 m2 = asfloat(shifted_load3(buf_b0, base_b0, 40u));

            float3 ray = float3(
                m0.x * ndc.x + m0.y * ndc.y + m0.z,
                m0.w * ndc.x + m1.x * ndc.y + m1.y,
                m2.x * ndc.x + m2.y * ndc.y + m2.z
            );
            float a_term = dot(ray, ray);
            float b_term = 2.0f * r_cam * ray.z;
            float disc = b_term * b_term - 4.0f * a_term * c_term;

            z_target = two_r;
            if (a_term != 0.0f && disc >= 0.0f)
            {
                float sq = sqrt(disc);
                float inv_2a = 1.0f / (2.0f * a_term);
                float t0 = (-b_term - sq) * inv_2a;
                float t1 = ( sq - b_term) * inv_2a;
                if (!(t0 < 0.0f && t1 < 0.0f))
                    z_target = min(two_r, min(t0, t1));
            }
        }

        float ref_z = asfloat(shifted_load(buf_b0, base_b0, 56u));

        float u0 = uv.x - 0.5f * jitter.x;
        float v0 = uv.y + 0.5f * jitter.y;
        float u1 = uv.x + 0.5f * jitter.x;
        float v1 = uv.y - 0.5f * jitter.y;

        float dx_u0, dy_u0, dx_v0, dy_v0, dx_u1, dy_u1, dx_v1, dy_v1;
        quad_grad(u0, q0, dx_u0, dy_u0);
        quad_grad(v0, q0, dx_v0, dy_v0);
        quad_grad(u1, q0, dx_u1, dy_u1);
        quad_grad(v1, q0, dx_v1, dy_v1);

        float2 uv00 = float2(u0, v0);
        float2 uv10 = float2(u1, v0);
        float2 uv11 = float2(u1, v1);
        float2 uv01 = float2(u0, v1);

        float2 ddx00 = float2(dx_u0, dx_v0), ddy00 = float2(dy_u0, dy_v0);
        float2 ddx10 = float2(dx_u1, dx_v0), ddy10 = float2(dy_u1, dy_v0);
        float2 ddx11 = float2(dx_u1, dx_v1), ddy11 = float2(dy_u1, dy_v1);
        float2 ddx01 = float2(dx_u0, dx_v1), ddy01 = float2(dy_u0, dy_v1);

        float z00 = tex_b2.SampleGrad(s1, uv00, ddx00, ddy00).x;
        float z10 = tex_b2.SampleGrad(s1, uv10, ddx10, ddy10).x;
        float z11 = tex_b2.SampleGrad(s1, uv11, ddx11, ddy11).x;
        float z01 = tex_b2.SampleGrad(s1, uv01, ddx01, ddy01).x;

        bool ok0 = fog_depth_err(z00, z_target, ref_z) < 0.25f;
        bool ok1 = fog_depth_err(z10, z_target, ref_z) < 0.25f;
        bool ok2 = fog_depth_err(z11, z_target, ref_z) < 0.25f;
        bool ok3 = fog_depth_err(z01, z_target, ref_z) < 0.25f;

        float3 trans_sum = 0.0f;
        float3 insc_sum  = 0.0f;
        float  count     = 0.0f;

        if (ok0)
        {
            trans_sum += tex_b4.SampleGrad(s1, uv00, ddx00, ddy00).xyz;
            insc_sum  += tex_b3.SampleGrad(s1, uv00, ddx00, ddy00).xyz;
            count += 1.0f;
        }
        if (ok1)
        {
            trans_sum += tex_b4.SampleGrad(s1, uv10, ddx10, ddy10).xyz;
            insc_sum  += tex_b3.SampleGrad(s1, uv10, ddx10, ddy10).xyz;
            count += 1.0f;
        }
        if (ok2)
        {
            trans_sum += tex_b4.SampleGrad(s1, uv11, ddx11, ddy11).xyz;
            insc_sum  += tex_b3.SampleGrad(s1, uv11, ddx11, ddy11).xyz;
            count += 1.0f;
        }
        if (ok3)
        {
            trans_sum += tex_b4.SampleGrad(s1, uv01, ddx01, ddy01).xyz;
            insc_sum  += tex_b3.SampleGrad(s1, uv01, ddx01, ddy01).xyz;
            count += 1.0f;
        }

        if (count == 0.0f)
        {
            [loop]
            for (uint k = 0u; k < 9u; ++k)
            {
                float2 tap_uv = uv + inv_res * TAP_OFFSETS[k];
                float sz = tex_b2.SampleGrad(s1, tap_uv, ddx_uv, ddy_uv).x;
                if (abs(sz - z_target) / max(sz, 1e-5f) < 0.25f)
                {
                    trans_sum += tex_b4.SampleGrad(s1, tap_uv, ddx_uv, ddy_uv).xyz;
                    insc_sum  += tex_b3.SampleGrad(s1, tap_uv, ddx_uv, ddy_uv).xyz;
                    count += 1.0f;
                    if (count == 4.0f)
                        break;
                }
            }
        }

        uint e_a6 = table_entry(table_a, 192u);
        ByteAddressBuffer buf_a6 = cbv_view(e_a6);
        uint base_a6 = cbv_shifted_base(e_a6);
        float2 gain = asfloat(shifted_load2(buf_a6, base_a6, 0u));

        if (count > 0.0f)
        {
            float inv_count = 1.0f / count;
            insc  = insc_sum * inv_count;
            trans = trans_sum * inv_count;
        }
        else
        {
            uint e_a8 = table_entry(table_a, 256u);
            ByteAddressBuffer buf_a8 = cbv_view(e_a8);
            uint base_a8 = cbv_shifted_base(e_a8);
            float z_max = asfloat(shifted_load(buf_a8, base_a8, 576u));
            float2 lut_params = asfloat(shifted_load2(buf_a8, base_a8, 592u));
            float lut_z = lut_params.x * log2(saturate(z_target / z_max) * lut_params.y + 1.0f);

            Texture3D<float4> tex_lut0 = ResourceDescriptorHeap[min(table_entry(table_a, 2496u), NULL_SLOT)];
            Texture3D<float4> tex_lut1 = ResourceDescriptorHeap[min(table_entry(table_a, 1216u), NULL_SLOT)];

            trans = tex_lut0.SampleLevel(s1, float3(uv, lut_z), 0.0f).xyz * gain.y;
            insc  = tex_lut1.SampleLevel(s1, float3(uv, lut_z), 0.0f).xyz;
        }

        trans *= (gain.x * gain.y);

        if (!is_sky0)
        {
            float4 c2944 = asfloat(shifted_load4(cb_view, base_view, 2944u));
            Texture2D<float4> tex_gb = ResourceDescriptorHeap[min(table_entry(table_a, 2208u), NULL_SLOT)];
            float2 gb_zw = tex_gb.Load(int3(px, py, 0)).zw;
            uint idx = (uint(255.0f * gb_zw.y) << 8u) | uint(255.0f * gb_zw.x);

            if (c2944.x > 0.0f && idx != 0xFFFFu)
            {
                uint e_a16 = table_entry(table_a, 512u);
                uint e_a1  = table_entry(table_a, 32u);
                uint w16 = shifted_load(cbv_view(e_a16), cbv_shifted_base(e_a16), idx * 48u + 12u);
                uint w1  = shifted_load(cbv_view(e_a1),  cbv_shifted_base(e_a1),  (w16 >> 16u) * 32u + 4u);

                if ((w1 & 0x8004u) == 4u)
                {
                    Texture2D<float4> tex_mask_b = ResourceDescriptorHeap[min(table_entry(table_a, 736u), NULL_SLOT)];
                    uint mask_b = asuint(tex_mask_b.Load(int3(cx, cy, 0)).x);
                    bool has_b = (mask_b & tile_bit) != 0u;

                    if (has_b == has_a)
                    {
                        float s = saturate((depth_lin0 - c2944.z) / max(c2944.w - c2944.z, 1e-4f))
                                * (c2944.y - 1.0f) + 1.0f;
                        float a = 1.0f - s * c2944.x;
                        float b = c2944.x * s;
                        trans *= a;
                        insc = lerp(insc, 1.0f, b);
                    }
                }
            }
        }
    }

    RWTexture2D<float4> rwtex_out = ResourceDescriptorHeap[min(table_entry(table_b, 192u), NULL_SLOT)];
    float4 dst = rwtex_out.Load(int2(px, py));
    float max_insc = max(insc.x, max(insc.y, insc.z));
    float lum_trans = asfloat(0x3E59999Au) * trans.x
                    + asfloat(0x3F372474u) * trans.y
                    + asfloat(0x3D93A92Au) * trans.z;
    rwtex_out[uint2(px, py)] = float4(dst.rgb * insc + trans, dst.a * max_insc + lum_trans);
}
