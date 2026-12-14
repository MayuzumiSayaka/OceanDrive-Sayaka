// 731a39171b568298, compute shader ([numthreads(64, 1, 1)], WaveSize(32)).
// Clean native SM 6.6 HLSL replacement:
// - Uses SV_GroupThreadID.x directly instead of the translator's LDS atomic wave-offset
//   prolog (eliminating LDS memory, barrier, atomicrmw, and WaveReadLaneFirst).
// - Preserves exact quad WaveReadLaneAt(q0/q1/q2) SampleGrad derivatives, tile/subtile
//   swizzle, Catmull-Rom 5-tap bicubic filter, R9G9B9E5 packing, and bindings.
// - Hoists all t252/t253 table & raw-view lookups once per thread, eliminates IEEE rcp
//   classification selects and signed-zero negations, and coalesces raw loads.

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

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint byte_addr) {
    return table_lists.Load(min((byte_addr >> 5u) << 2u, MAX_BYTE));
}

RawView resolve_raw(uint byte_addr) {
    uint w = table_word(byte_addr);
    bool in_heap = (w >> 31u) != 0u;
    RawView v;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(w, NULL_SLOT)];
    v.base = in_heap ? (w << 4u) : view_shifts.Load(min(w, SHIFT_MASK) << 2u);
    return v;
}

RawView resolve_cbv(uint byte_addr) {
    uint w = table_word(byte_addr);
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

Texture2D<float4> heap_tex2d(uint slot) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
    return r;
}

RWTexture2D<float4> heap_rwtex2d(uint slot) {
    RWTexture2D<float4> r = ResourceDescriptorHeap[min(slot, VIEW_TITLE_LIMIT)];
    return r;
}

Buffer<float4> heap_buf(uint slot) {
    Buffer<float4> r = ResourceDescriptorHeap[min(slot, NULL_SLOT)];
    return r;
}

void quad_grad(float2 uv, uint q0, uint q1, uint q2, out float2 dx, out float2 dy) {
    float2 u0 = float2(WaveReadLaneAt(uv.x, q0), WaveReadLaneAt(uv.y, q0));
    float2 u1 = float2(WaveReadLaneAt(uv.x, q1), WaveReadLaneAt(uv.y, q1));
    float2 u2 = float2(WaveReadLaneAt(uv.x, q2), WaveReadLaneAt(uv.y, q2));
    dx = u1 - u0;
    dy = u2 - u0;
}

float2 equirect_uv(float3 d) {
    float ratio = d.y / d.x;
    float ar    = abs(ratio);
    bool  gt1   = ar > 1.0f;
    float u     = gt1 ? (1.0f / ar) : abs(ratio);
    float u2    = u * u;
    float poly  = mad(u2, asfloat(0x3CAAAE5Fu), asfloat(0xBDAE5A36u));
    poly        = mad(poly, u2, asfloat(0x3E3876E2u));
    poly        = mad(poly, u2, asfloat(0xBEA91D04u));
    poly        = mad(poly, u2, asfloat(0x3F7FF738u));
    float a     = gt1 ? mad(-u, poly, asfloat(0x3FC90FDBu)) : (u * poly);
    if (ratio < 0.0f) a = -a;
    if (d.x < 0.0f) {
        if (d.y >= 0.0f) a += asfloat(0x40490FDBu);
        else             a -= asfloat(0x40490FDBu);
    }
    float phi = a * asfloat(0x3E22F983u);
    if (d.x == 0.0f) {
        if (d.y >= 0.0f) phi = 0.25f;
        else             phi = -0.25f;
    }

    float az    = abs(d.z);
    float ap    = mad(az, asfloat(0xBC996E30u), asfloat(0x3D981627u));
    ap          = mad(ap, az, asfloat(0xBE593484u));
    ap          = mad(ap, az, asfloat(0x3FC90DA4u));
    float sq    = sqrt(1.0f - az);
    float theta = (d.z < 0.0f) ? mad(-sq, ap, asfloat(0x40490FDBu)) : (sq * ap);
    return float2(phi, theta * asfloat(0x3E22F983u));
}

uint pack_r9g9b9e5(float3 rgb) {
    float3 c     = clamp(rgb, 0.0f, 65408.0f);
    float  max_c = max(asfloat(0x37800000u), max(c.r, max(c.g, c.b)));
    uint   exp_b = (asuint(max_c) + 0x07804000u) & 0x7f800000u;
    float  denom = asfloat(exp_b);
    uint   r9    = asuint(denom + c.r) & 511u;
    uint   g9    = asuint(denom + c.g) & 511u;
    uint   b9    = asuint(denom + c.b) & 511u;
    return ((exp_b << 4u) + 0x10000000u) | (b9 << 18u) | (g9 << 9u) | r9;
}

[WaveSize(32)]
[numthreads(64, 1, 1)]
void main(uint3 group_id : SV_GroupID, uint3 gt_id : SV_GroupThreadID) {
    uint tbl0 = ud[1].x;
    uint tbl1 = ud[1].y;
    uint gid  = group_id.x + ud[1].z;

    uint tid  = gt_id.x;
    uint tx   = tid & 7u;
    uint ty   = (tid >> 3u) & 7u;

    uint lane = WaveGetLaneIndex();
    uint q0   = lane & ~3u;
    uint q1   = q0 | 1u;
    uint q2   = q0 | 2u;

    uint sub_id = gid & 3u;
    uint quad_x = (sub_id == 1u || sub_id == 2u) ? 8u : 0u;
    uint quad_y = (gid << 2u) & 8u;
    uint tile_i = gid >> 2u;

    RawView raw_1_480 = resolve_raw(tbl1 + 480u);
    RawView cbv_0_3232 = resolve_cbv(tbl0 + 3232u);
    RawView raw_0_288  = resolve_raw(tbl0 + 288u);
    RawView raw_1_32   = resolve_raw(tbl1 + 32u);

    uint2  r_480_208 = raw_load2(raw_1_480, 208u);
    float4 c_416     = asfloat(raw_load4(cbv_0_3232, 416u));
    uint2  max_xy    = raw_load2(raw_0_288, 900u) - 1u;
    float4 r_1_32_68 = asfloat(raw_load4(raw_1_32, 68u));

    uint tile_entry_idx = r_480_208.x * r_480_208.y + tile_i;
    uint tile_packed    = asuint(heap_buf(table_word(tbl1 + 0u)).Load(min(tile_entry_idx, MAX_ELEMENT)).x);

    uint2 coord = uint2(((tile_packed & 0xffffu) << 1u) + quad_x + tx,
                        ((tile_packed >> 16u) << 1u) + quad_y + ty);
    uint2 hiz_coord = min(uint2(coord.x, coord.y >> 4u), max_xy);

    float depth_raw = heap_tex2d(table_word(tbl0 + 1920u)).Load(int3(coord, 0)).x;
    uint  hiz_mask  = asuint(heap_tex2d(table_word(tbl0 + 2272u)).Load(int3(hiz_coord, 0)).x);
    bool  mask_clear = (hiz_mask & (1u << (coord.y & 15u))) == 0u;

    RWTexture2D<float4> uav_1_384 = heap_rwtex2d(table_word(tbl1 + 384u));
    float4 cur_384 = uav_1_384.Load(int2(coord));
    float  tex_128 = heap_tex2d(table_word(tbl1 + 128u)).Load(int3(coord, 0)).x;

    float  lin_z = c_416.z / ((c_416.w + 1.0f) - depth_raw);
    float2 uv    = float2(r_1_32_68.z * (float(coord.x) + 0.5f),
                          r_1_32_68.w * (float(coord.y) + 0.5f));

    float2 out_uv = uv;
    float  out_w  = 0.0f;
    float  out_d  = tex_128;

    float2 flow_dx, flow_dy;
    quad_grad(uv, q0, q1, q2, flow_dx, flow_dy);

    if (mask_clear) {
        float4 s64 = heap_tex2d(table_word(tbl1 + 64u)).SampleGrad(s0, uv, flow_dx, flow_dy);

        float4 p0   = asfloat(raw_load4(raw_1_480, 0u));
        float4 p16  = asfloat(raw_load4(raw_1_480, 16u));
        float4 p64  = asfloat(raw_load4(raw_1_480, 64u));
        float4 p112 = asfloat(raw_load4(raw_1_480, 112u));
        float2 p160 = asfloat(raw_load2(raw_1_480, 160u));
        float4 p192 = asfloat(raw_load4(raw_1_480, 192u));

        float4 w4 = float4(
            (s64.x < lin_z) ? s64.x : 0.0f,
            (s64.y < lin_z) ? s64.y : 0.0f,
            (s64.z < lin_z) ? s64.z : 0.0f,
            (s64.w < lin_z) ? s64.w : 0.0f);

        float3 p_a = float3(
            mad(w4.x, p16.y - p16.x, p16.x),
            mad(w4.y, p64.y - p64.x, p64.x),
            mad(w4.z, p112.y - p112.x, p112.x));
        float  w_b = mad(w4.w, p160.y - p160.x, p160.x);
        float3 wpos = mad(w_b, p192.xyz - p_a, p_a);

        float3 wp_z = float3(p16.z, p64.z, p112.z) * wpos;
        float3 wp_w = float3(p16.w, p64.w, p112.w) * wpos;
        float  max_err = max(max(abs(wp_z.x), max(abs(wp_z.y), abs(wp_z.z))),
                             max(abs(wp_w.x), max(abs(wp_w.y), abs(wp_w.z))));

        float2 flow = float2(0.0f, 0.0f);
        if (max_err > asfloat(0x3727C5ACu)) {
            float2 ndc = float2(mad(uv.x, 2.0f, -1.0f), mad(uv.y, -2.0f, 1.0f)) * c_416.xy;
            RawView raw_1_448 = resolve_raw(tbl1 + 448u);
            float3 m0 = asfloat(raw_load3(raw_1_448, 128u));
            float3 m1 = asfloat(raw_load3(raw_1_448, 144u));
            float3 m2 = asfloat(raw_load3(raw_1_448, 160u));
            float3 dir = normalize(mad(m1, ndc.y, m0 * ndc.x) - m2);
            float2 eq  = equirect_uv(dir);

            float4 p32  = asfloat(raw_load4(raw_1_480, 32u));
            float4 p48  = asfloat(raw_load4(raw_1_480, 48u));
            float4 p80  = asfloat(raw_load4(raw_1_480, 80u));
            float4 p96  = asfloat(raw_load4(raw_1_480, 96u));
            float4 p128 = asfloat(raw_load4(raw_1_480, 128u));
            float4 p144 = asfloat(raw_load4(raw_1_480, 144u));

            float2 uv0 = mad(p32.xy,  eq, p32.zw);
            float2 uv1 = mad(p48.xy,  eq, p48.zw);
            float2 uv2 = mad(p80.xy,  eq, p80.zw);
            float2 uv3 = mad(p96.xy,  eq, p96.zw);
            float2 uv4 = mad(p128.xy, eq, p128.zw);
            float2 uv5 = mad(p144.xy, eq, p144.zw);

            Texture2D<float4> tex_224 = heap_tex2d(table_word(tbl1 + 224u));
            float2 dx0, dy0, dx1, dy1, dx2, dy2, dx3, dy3, dx4, dy4, dx5, dy5;
            quad_grad(uv0, q0, q1, q2, dx0, dy0);
            quad_grad(uv1, q0, q1, q2, dx1, dy1);
            float2 f01 = (tex_224.SampleGrad(s1, uv0, dx0, dy0).rg + tex_224.SampleGrad(s1, uv1, dx1, dy1).rg) - 1.0f;

            quad_grad(uv2, q0, q1, q2, dx2, dy2);
            quad_grad(uv3, q0, q1, q2, dx3, dy3);
            float2 f23 = (tex_224.SampleGrad(s1, uv2, dx2, dy2).rg + tex_224.SampleGrad(s1, uv3, dx3, dy3).rg) - 1.0f;

            quad_grad(uv4, q0, q1, q2, dx4, dy4);
            quad_grad(uv5, q0, q1, q2, dx5, dy5);
            float2 f45 = (tex_224.SampleGrad(s1, uv4, dx4, dy4).rg + tex_224.SampleGrad(s1, uv5, dx5, dy5).rg) - 1.0f;

            flow.x = mad(f45.x, wp_z.z, mad(f23.x, wp_z.y, f01.x * wp_z.x));
            flow.y = mad(f45.y, wp_w.z, mad(f23.y, wp_w.y, f01.y * wp_w.x));
        }

        float2 c_2912 = asfloat(raw_load2(cbv_0_3232, 2912u));
        out_w = saturate((max_err - c_2912.x) / (c_2912.y - c_2912.x));

        if (out_w > 0.0f) {
            float r_1556  = asfloat(raw_load1(raw_0_288, 1556u));
            float blend_w = r_1556 * (p192.w * out_w);
            out_uv = uv + flow;

            RWTexture2D<float4> uav_1_352 = heap_rwtex2d(table_word(tbl1 + 352u));
            float4 cur_352 = uav_1_352.Load(int2(coord));
            float2 df2     = mad(r_1_32_68.zw, cur_352.xy, -flow);
            float2 upd_352 = mad(blend_w, mad(r_1_32_68.xy, df2, -cur_352.xy), cur_352.xy);
            uav_1_352[coord] = float4(upd_352, cur_352.zw);

            float3 p176 = asfloat(raw_load4(raw_1_480, 176u).xyz);
            out_d = max(tex_128, saturate(dot(p176, wpos)));
        }
    }

    uint   r_1520  = raw_load1(raw_0_288, 1520u);
    uint   buf_idx = ((r_1520 & 7u) << 14u) | ((coord.y & 127u) << 7u) | (coord.x & 127u);
    float  c2496_w = asfloat(raw_load1(cbv_0_3232, 2496u + 12u));
    uint   jit_p   = asuint(heap_buf(table_word(tbl0 + 480u)).Load(buf_idx).x);
    float2 jit     = mad(0.00390625f, float2(jit_p & 255u, (jit_p >> 8u) & 255u) + 0.5f, -0.5f);
    float2 uv_jit  = mad(c2496_w, r_1_32_68.zw * jit, out_uv);

    float3 s_256 = heap_tex2d(table_word(tbl1 + 256u)).SampleLevel(s0, uv_jit, 0.0f).rgb;
    float3 s_96  = heap_tex2d(table_word(tbl1 + 96u)).SampleLevel(s0, uv_jit, 0.0f).rgb;

    if (mask_clear) {
        Texture2D<float4> tex_288 = heap_tex2d(table_word(tbl1 + 288u));
        float2 uv_g0 = out_uv - r_1_32_68.zw;
        float2 uv_g1 = float2(mad(4.0f, r_1_32_68.z, uv_g0.x), uv_g0.y);
        float2 uv_g2 = float2(uv_g0.x, mad(4.0f, r_1_32_68.w, uv_g0.y));
        float2 uv_g3 = float2(uv_g1.x, uv_g2.y);

        float4 g0 = tex_288.GatherRed(s2, uv_g0);
        float4 g1 = tex_288.GatherRed(s2, uv_g1);
        float4 g2 = tex_288.GatherRed(s2, uv_g2);
        float4 g3 = tex_288.GatherRed(s2, uv_g3);

        float max_z = max(max(max(g0.x, max(g0.y, max(g0.z, g0.w))), 0.0f),
                          max(max(g1.x, max(g1.y, max(g1.z, g1.w))),
                              max(max(g2.x, max(g2.y, max(g2.z, g2.w))),
                                  max(g3.x, max(g3.y, max(g3.z, g3.w))))));

        float  s_160  = heap_tex2d(table_word(tbl1 + 160u)).SampleLevel(s0, out_uv, 0.0f).r;
        float2 r1_32_8 = asfloat(raw_load2(raw_1_32, 8u));
        float  depth_diff = min(lin_z - s_160, mad(r1_32_8.x, 1.0f / ((r1_32_8.y + 1.0f) - max_z), -s_160));
        out_d *= saturate(depth_diff * 0.5f);
    }

    float  c2848_z = asfloat(raw_load1(cbv_0_3232, 2848u + 8u));
    float  w_hi    = saturate((out_d - c2848_z) / (1.0f - c2848_z));
    float  w_lo    = saturate(out_d / c2848_z);
    float3 col_a   = mad(w_lo, s_96 - cur_384.rgb, cur_384.rgb);
    float3 col_b   = mad(w_hi, s_256 - col_a, col_a);

    Texture2D<float4> tex_192 = heap_tex2d(table_word(tbl1 + 192u));
    float3 col_out = col_b;
    float3 bic     = float3(0.0f, 0.0f, 0.0f);
    bool   do_bic  = mask_clear && (out_w > 0.0f);

    if (do_bic) {
        float2 half_sc = r_1_32_68.xy * 0.5f;
        float2 p_tc    = floor(mad(half_sc, out_uv, -0.5f));
        float2 f_tc    = mad(half_sc, out_uv, -(p_tc + 0.5f));
        float2 f2      = f_tc * f_tc;
        float2 f3      = f2 * f_tc;

        float2 o_m    = f2 - f_tc;
        float2 t_a    = mad(-0.5f * f_tc, o_m, 1.0f);
        float2 t_b    = f2 - 0.5f * (f3 + f_tc);
        float2 w_01   = t_a - t_b;
        float2 t_c    = 1.0f + mad(1.5f, f3, -2.5f * f2);
        float2 uv_c0  = mad(w_01 - t_c, 1.0f / w_01, p_tc + 0.5f) / half_sc;
        float2 uv_c1  = (p_tc - 0.5f) / half_sc;
        float2 uv_c2  = (p_tc + 2.5f) / half_sc;

        float  w_top   = w_01.x * t_b.y;
        float  w_left  = w_01.y * t_b.x;
        float  w_mid   = w_01.x * w_01.y;
        float2 t_r     = 0.5f * f_tc * o_m;
        float  w_right = w_01.y * t_r.x;
        float  w_bot   = w_01.x * t_r.y;
        float  w_tot   = w_top + w_left + w_mid + w_right + w_bot;

        float3 b0 = tex_192.SampleLevel(s0, float2(uv_c0.x, uv_c1.y), 0.0f).rgb * w_top;
        float3 b1 = tex_192.SampleLevel(s0, float2(uv_c1.x, uv_c0.y), 0.0f).rgb * w_left;
        float3 b2 = tex_192.SampleLevel(s0, uv_c0,                     0.0f).rgb * w_mid;
        float3 b3 = tex_192.SampleLevel(s0, float2(uv_c2.x, uv_c0.y), 0.0f).rgb * w_right;
        float3 b4 = tex_192.SampleLevel(s0, float2(uv_c0.x, uv_c2.y), 0.0f).rgb * w_bot;

        bic     = max(0.0f, (b0 + b1 + b2 + b3 + b4) / w_tot);
        col_out = mad(out_w, mad(out_d, col_b - bic, bic - col_b), col_b);
    }

    uav_1_384[coord] = float4(col_out, cur_384.w);

    if (((coord.x | coord.y) & 1u) == 0u) {
        uint2  hcoord  = coord >> 1u;
        float3 h_192   = tex_192.Load(int3(hcoord, 0)).rgb;
        float3 h_a     = mad(w_lo, s_96 - h_192, h_192);
        float3 h_b     = mad(w_hi, s_256 - h_a, h_a);
        float3 h_out   = do_bic ? mad(out_w, bic - h_b, h_b) : h_b;

        uint c2400_w = raw_load1(cbv_0_3232, 2400u + 12u);
        if ((c2400_w & 32u) != 0u) {
            uint packed = pack_r9g9b9e5(h_out);
            heap_rwtex2d(table_word(tbl1 + 416u))[hcoord] = float4(asfloat(packed), 0.0f, 0.0f, 0.0f);
        } else {
            heap_rwtex2d(table_word(tbl1 + 320u))[hcoord] = float4(h_out, 0.0f);
        }
    }
}
