// c89489afd89ee7f0, mesh (paired with pixel shader 59b1ba494f18c894).
// Exact native SM 6.6 HLSL mesh shader replacement:
// - True dynamic SetMeshOutputCounts(numVerts, numPrims) with early return on empty/invalid meshlets,
//   eliminating hardcoded (128, 128) output counts and dummy (0,0,0) primitive emissions.
// - Replaces the three 256-iteration WaveReadLaneFirst waterfall loops with a direct 10-way switch
//   on the 4-byte-aligned index, eliminating all Wave64->32 waterfalling and wave ops.
// - Hoists all group-uniform t252/t253/CBV/RawView/Texture2D lookups and uniform loads before
//   diverging on tid < numPrims / tid < numVerts.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

SamplerState      samp0        : register(s0,   space0);
ByteAddressBuffer table_lists  : register(t252, space1);
ByteAddressBuffer view_shifts  : register(t253, space1);
ByteAddressBuffer vbuf         : register(t3,   space1);
ByteAddressBuffer elem_strides : register(t255, space1);

static const uint HEAP_VIEW_SLOT = 606783u;
static const uint NULL_SLOT      = 999999u;
static const uint SHIFT_MASK     = 2097151u;
static const uint MAX_BYTE       = 2147483584u;

static const float INV_255   = asfloat(0x3b808081u);
static const float INV_65535 = asfloat(0x37800080u);
static const float INV_2P24  = asfloat(0x33800000u);
static const float INV_2P23  = asfloat(0x34000000u);
static const float INV_2PI   = asfloat(0x3e22f983u);

static const uint CODE_LUT[32] = {
    1046688563u, 1051347596u, 1052755909u, 1052428586u, 1050253722u, 1046562734u, 1039516303u, 0u,
    1061226507u, 1053573060u, 1040484550u, 1019827636u, 0u, 3156465418u, 3164854026u, 0u,
    1055077171u, 1059736204u, 1061144517u, 1060817194u, 1058642330u, 1054951342u, 1047904911u, 0u,
    1078003723u, 1070350276u, 1057261766u, 1036604852u, 0u, 3173242634u, 1034147594u, 0u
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

uint attr_addr(uint desc, uint vidx) {
    uint stride = (desc >> 3u) & 60u;
    uint base   = (desc >> 7u) & 33554428u;
    return base + stride * vidx;
}

float3 oct_decode_unorm(float ox, float oy) {
    float oz = 1.0f - abs(ox) - abs(oy);
    float t  = saturate(-oz);
    ox += (ox >= 0.0f) ? -t : t;
    oy += (oy >= 0.0f) ? -t : t;
    float3 v = float3(ox, oy, oz);
    return v * rsqrt(dot(v, v));
}

uint lcg_step(uint s) {
    return (s & 0xFFFFFFu) * 12616645u + 1013904223u;
}

uint lcg_mix(uint a, uint b, uint c) {
    return (a & 0xFFFFFFu) * (b & 0xFFFFFFu) + c;
}

float3 hemi_grid_dir(float u, float v, float3 row_b, float3 row_t, float3 row_n) {
    float ox = (v - u) * asfloat(0x3e124925u);
    float oy = mad(asfloat(0x3e124925u), u + v, -1.0f);
    float oz = 1.0f - abs(ox) - abs(oy);
    float nz = mad(asfloat(0x3f924925u), oz, asfloat(0xbe124925u));
    float3 n_in = float3(ox, oy, nz) * rsqrt(ox * ox + oy * oy + nz * nz);
    return float3(
        row_b.x * n_in.x + row_t.x * n_in.y + row_n.x * n_in.z,
        row_b.y * n_in.x + row_t.y * n_in.y + row_n.y * n_in.z,
        row_b.z * n_in.x + row_t.z * n_in.y + row_n.z * n_in.z
    );
}

float atan2_approx(float y, float x) {
    if (x == 0.0f) {
        return (y < 0.0f) ? asfloat(0xbfc90fdbu) : asfloat(0x3fc90fdbu);
    }
    float t  = y / x;
    float a  = abs(t);
    bool gt1 = a > 1.0f;
    float s  = gt1 ? (1.0f / a) : a;
    float s2 = s * s;
    float p  = mad(mad(mad(mad(asfloat(0x3caaae5fu), s2, asfloat(0xbdae5a36u)), s2, asfloat(0x3e3876e2u)), s2, asfloat(0xbea91d04u)), s2, asfloat(0x3f7ff738u));
    float ang = gt1 ? mad(-s, p, asfloat(0x3fc90fdbu)) : (s * p);
    if (t < 0.0f) ang = -ang;
    if (x < 0.0f) {
        ang += (y < 0.0f) ? asfloat(0xc0490fdbu) : asfloat(0x40490fdbu);
    }
    return ang;
}

float range_reduce(float val, float origin, float grid_i) {
    float q = trunc(val * 0.03125f);
    return mad(32.0f, q - grid_i, mad(-32.0f, q, val - origin));
}

void proj_card(
    float3 d,
    float3 v_pick,
    float3 ray_dir,
    float3 unit_ray,
    float  ray_len,
    float  R2,
    float3 pos_w,
    float  inv_sx,
    float  inv_sy,
    out float4 tc_out,
    out float  depth_out
) {
    float3 tk = cross(v_pick, d);
    tk *= rsqrt(dot(tk, tk));
    float3 bk = cross(tk, d);
    float  ud = dot(unit_ray, d);
    float  dist   = dot(ray_dir, d) / ud;
    float  dist_s = dist - R2;
    float3 hit   = dist   * unit_ray - pos_w;
    float3 hit_s = dist_s * unit_ray - pos_w;
    tc_out = float4(
        mad(dot(hit,   tk), inv_sx, 0.5f),
        mad(dot(hit,   bk), inv_sy, 0.5f),
        mad(dot(hit_s, tk), inv_sx, 0.5f),
        mad(dot(hit_s, bk), inv_sy, 0.5f)
    );
    depth_out = (ray_len - dist) * ud / (2.0f * R2);
}

struct MeshOut {
    noperspective   float4 pos : SV_Position;
    linear          float4 tc1 : TEXCOORD1;
    linear          float4 c1  : COLOR1;
    linear          float4 tc2 : TEXCOORD2;
    linear          float4 tc3 : TEXCOORD3;
    linear          float4 tc4 : TEXCOORD4;
    linear          float4 tc5 : TEXCOORD5;
    linear          float3 tc6 : TEXCOORD6;
    nointerpolation float4 tc7 : TEXCOORD7;
    nointerpolation uint3  tc8 : TEXCOORD8;
    nointerpolation float4 tc9 : TEXCOORD9;
};

[numthreads(128, 1, 1)]
[OutputTopology("triangle")]
void main(
    uint tid : SV_GroupThreadID,
    uint3 gid3 : SV_GroupID,
    out vertices MeshOut verts[128],
    out indices uint3 tris[128]
)
{
    uint gid   = gid3.x;
    uint ud2_x = ud[2].x;
    uint ud2_y = ud[2].y;
    uint ud3_y = ud[3].y;

    RawView raw_8_96    = make_raw(table_entry(ud2_y, 96u));
    RawView raw_8_32    = make_raw(table_entry(ud2_y, 32u));
    RawView raw_34_2848 = make_raw(table_entry(ud2_x, 2848u));

    uint v54  = raw_load1(raw_8_32, 20u);
    uint v193 = raw_load1(raw_34_2848, v54 * 48u + 8u) >> 16u;

    uint2 hdr01       = raw_load2(raw_8_96, 0u);
    uint  hdr0        = hdr01.x;
    uint  hdr1        = hdr01.y;
    uint  meshlet_cnt = hdr0 & 0x1FFFFu;

    uint mode        = ud3_y >> 29u;
    bool single_mode = (mode == 0u);

    uint inst_v, m_idx_v, local_v_base, local_p_base, prim_vert_stride;
    uint numVerts, numPrims;
    uint m_info0_v, m_info1_v;
    uint m_info0_p, m_info1_p;

    if (single_mode) {
        inst_v  = gid / meshlet_cnt;
        m_idx_v = gid % meshlet_cnt;
        uint2 m01 = raw_load2(raw_8_96, (m_idx_v << 4u) + 12u);
        m_info0_v = m01.x;
        m_info1_v = m01.y;
        m_info0_p = m01.x;
        m_info1_p = m01.y;
        numVerts = (m01.x & 0x7Fu) + 1u;
        numPrims = ((m01.x >> 7u) & 0x7Fu) + 1u;
        local_v_base     = 0u;
        local_p_base     = 0u;
        prim_vert_stride = 0u;
    } else {
        uint tmpl     = raw_load1(raw_8_96, 12u);
        uint stride_v = (tmpl & 0x7Fu) + 1u;
        uint stride_p = ((tmpl >> 7u) & 0x7Fu) + 1u;
        uint div_v    = tid / stride_v;
        uint div_p    = tid / stride_p;

        uint batch_start   = gid << mode;
        uint lane_global_v = batch_start + div_v;
        inst_v  = lane_global_v / meshlet_cnt;
        m_idx_v = lane_global_v % meshlet_cnt;

        uint limit = 0u;
        if ((ud3_y & 0x08000000u) != 0u) {
            RawView raw_34_2752 = make_raw(table_entry(ud2_x, 2752u));
            limit = raw_load1(raw_34_2752, (ud3_y << 2u) & 536870908u) >> 15u;
        }
        uint batch_end   = min(batch_start + (1u << mode), limit);
        uint batch_count = (batch_end > batch_start) ? (batch_end - batch_start) : 0u;

        uint2 m01_grp = raw_load2(raw_8_96, ((batch_start % meshlet_cnt) << 4u) + 12u);
        uint grp_v = (m01_grp.x & 0x7Fu) + 1u;
        uint grp_p = ((m01_grp.x >> 7u) & 0x7Fu) + 1u;
        numVerts = (batch_count > 0u) ? (batch_count * grp_v) : 0u;
        numPrims = (batch_count > 0u) ? (batch_count * grp_p) : 0u;

        uint2 m01_v = raw_load2(raw_8_96, (m_idx_v << 4u) + 12u);
        m_info0_v = m01_v.x;
        m_info1_v = m01_v.y;

        uint m_idx_p = (batch_start + div_p) % meshlet_cnt;
        uint2 m01_p  = raw_load2(raw_8_96, (m_idx_p << 4u) + 12u);
        m_info0_p = m01_p.x;
        m_info1_p = m01_p.y;

        local_v_base     = ((m_info0_v & 0x7Fu) + 1u) * div_v;
        local_p_base     = (((m_info0_p >> 7u) & 0x7Fu) + 1u) * div_p;
        prim_vert_stride = ((m_info0_p & 0x7Fu) + 1u) * div_p;
    }

    bool valid = (numVerts > 0u && numPrims > 0u && numVerts <= 128u && numPrims <= 128u);
    SetMeshOutputCounts(valid ? numVerts : 0u, valid ? numPrims : 0u);
    if (!valid) {
        return;
    }

    uint stream_base = ((hdr0 << 4u) & 0x1FFFF0u) + 12u;

    if (tid < numPrims) {
        uint local_prim_idx = tid - local_p_base;
        uint prim_base_idx  = ((m_info0_p << 1u) & 0x10000u) | (m_info1_p >> 16u);
        uint prim_byte_off  = ((prim_base_idx + local_prim_idx) << 2u) + stream_base;
        uint packed = raw_load1(raw_8_96, prim_byte_off);
        uint i0 = (packed & 0x7Fu) + prim_vert_stride;
        uint i1 = ((packed >> 7u) & 0x7Fu) + prim_vert_stride;
        uint i2 = ((packed >> 14u) & 0x7Fu) + prim_vert_stride;
        bool oob = (i0 >= numVerts) || (i1 >= numVerts) || (i2 >= numVerts);
        tris[tid] = oob ? uint3(0u, 0u, 0u) : uint3(i0, i1, i2);
    }

    // Hoist all remaining group-uniform views, tables, and constant loads before tid < numVerts.
    RawView raw_8_160   = make_raw(table_entry(ud2_y, 160u));
    RawView cbv_8_224   = make_cbv(table_entry(ud2_y, 224u));
    RawView raw_34_928  = make_raw(table_entry(ud2_x, 928u));
    RawView raw_8_64    = make_raw(table_entry(ud2_y, 64u));
    RawView raw_34_256  = make_raw(table_entry(ud2_x, 256u));
    RawView raw_34_0    = make_raw(table_entry(ud2_x, 0u));
    RawView raw_34_480  = make_raw(table_entry(ud2_x, 480u));
    RawView raw_34_896  = make_raw(table_entry(ud2_x, 896u));
    RawView raw_34_1760 = make_raw(table_entry(ud2_x, 1760u));
    RawView cbv_34_6080 = make_cbv(table_entry(ud2_x, 6080u));
    RawView raw_8_128   = make_raw(table_entry(ud2_y, 128u));
    Texture2D<float4> tex_wind = ResourceDescriptorHeap[table_entry(ud2_x, 3840u)];

    uint dim_bytes;
    raw_8_160.buf.GetDimensions(dim_bytes);
    uint max_dwords = (max(dim_bytes, raw_8_160.base) - raw_8_160.base) >> 2u;

    uint  r3_0x    = vbuf.Load(0u);
    uint2 raw32_40 = raw_load2(raw_8_32, 40u);
    bool  use_const_seed = (raw32_40.x & 1u) != 0u;

    uint   r928_off = v193 << 6u;
    float3 aabb_min = float3(
        asfloat(raw_load1(raw_34_928, r928_off + 0u)),
        asfloat(raw_load1(raw_34_928, r928_off + 4u)),
        asfloat(raw_load1(raw_34_928, r928_off + 8u))
    );
    float3 aabb_ext = float3(
        asfloat(raw_load1(raw_34_928, r928_off + 12u)),
        asfloat(raw_load1(raw_34_928, r928_off + 16u)),
        asfloat(raw_load1(raw_34_928, r928_off + 20u))
    );
    float2 len_minmax = asfloat(raw_load2(raw_34_928, r928_off + 28u));
    float  len_min    = len_minmax.x;
    float  len_ext    = len_minmax.y - len_minmax.x;

    float4 c224_0     = asfloat(cbv_load4(cbv_8_224, 0u));
    float4 c224_16    = asfloat(cbv_load4(cbv_8_224, 16u));
    float4 c224_48    = asfloat(cbv_load4(cbv_8_224, 48u));
    float4 c224_80    = asfloat(cbv_load4(cbv_8_224, 80u));
    float3 c224_160   = asfloat(cbv_load4(cbv_8_224, 160u).xyz);
    float3 c224_192   = asfloat(cbv_load4(cbv_8_224, 192u).xyz);
    uint4  c224_208_u = cbv_load4(cbv_8_224, 208u);
    float3 c224_208   = asfloat(c224_208_u.xyz);
    float  grid_ix    = float(int(c224_208_u.w << 16u) >> 16);
    float  grid_iy    = float(int(c224_208_u.w) >> 16);

    float4 vp_c0  = asfloat(cbv_load4(cbv_8_224, 352u));
    float4 vp_c1  = asfloat(cbv_load4(cbv_8_224, 368u));
    float4 vp_c2  = asfloat(cbv_load4(cbv_8_224, 384u));
    float4 vp_c3  = asfloat(cbv_load4(cbv_8_224, 400u));
    float4 pvp_c0 = asfloat(cbv_load4(cbv_8_224, 416u));
    float4 pvp_c1 = asfloat(cbv_load4(cbv_8_224, 432u));
    float4 pvp_c2 = asfloat(cbv_load4(cbv_8_224, 448u));
    float4 pvp_c3 = asfloat(cbv_load4(cbv_8_224, 464u));

    float4 r896_160    = asfloat(raw_load4(raw_34_896, 160u));
    float2 r896_176    = asfloat(raw_load2(raw_34_896, 176u));
    float  wind_time_s = asfloat(raw_load1(raw_34_1760, 1544u)) * INV_2PI;

    float  c6080_0w   = asfloat(cbv_load4(cbv_34_6080, 0u).w);
    float4 c6080_16   = asfloat(cbv_load4(cbv_34_6080, 16u));
    float2 c6080_48zw = asfloat(cbv_load4(cbv_34_6080, 48u).zw);
    float2 motion_s   = asfloat(raw_load2(raw_8_128, 68u));

    if (tid < numVerts) {
        uint local_vert_idx  = tid - local_v_base;
        uint vert_base_idx   = ((m_info0_v << 2u) & 0x10000u) | (m_info1_v & 0xFFFFu);
        uint vert_stream_off = stream_base + (hdr1 << 2u) + (vert_base_idx << 1u) + (local_vert_idx << 1u);
        uint vidx_word       = raw_load1(raw_8_96, vert_stream_off & 0x7FFFFFFCu);
        uint vidx            = ((vert_stream_off & 2u) != 0u) ? (vidx_word >> 16u) : (vidx_word & 0xFFFFu);

        float2 quad_uv = asfloat(vbuf.Load2(min(attr_addr(r3_0x, vidx) + 4u, MAX_BYTE)));

        uint slot_cand = (vidx >> 2u) + (inst_v << 4u);
        uint slot_idx  = inst_v << 4u;
        bool has_blade = false;
        if (max_dwords > slot_cand) {
            uint probe = raw_load1(raw_8_160, slot_cand * 4u);
            if (probe != 13500415u) {
                has_blade = true;
                slot_idx  = slot_cand;
            }
        }
        uint blade_packed = raw_load1(raw_8_160, slot_idx * 4u);

        uint4 b = raw_load4(raw_8_64, (blade_packed & 0xFFFFu) * 16u);
        float4 out_c1 = float4(
            float(b.z & 0xFFu),
            float((b.z >> 8u) & 0xFFu),
            float((b.z >> 16u) & 0xFFu),
            float((blade_packed >> 16u) & 0xFFu)
        ) * INV_255;

        float4 out_tc1  = 0.0f;
        float4 out_tc2  = 0.0f;
        float4 out_tc3  = 0.0f;
        float4 out_tc4  = 0.0f;
        float4 out_tc5  = 0.0f;
        float3 out_tc6  = 0.0f;
        float4 out_tc7  = 0.0f;
        uint3  out_tc8  = 0u;
        float4 out_tc9  = 0.0f;
        float4 clip_pos = 0.0f;

        if (has_blade) {
            uint w2 = b.w >> 16u;
            float3 base_pos = float3(
                float(b.x & 0xFFFFu),
                float(b.x >> 16u),
                float(b.y & 0xFFFFu)
            ) * INV_65535 * aabb_ext + aabb_min;

            float3 local_n = oct_decode_unorm(
                float((b.y >> 16u) & 0xFFu) * (2.0f * INV_255) - 1.0f,
                float(b.y >> 24u) * (2.0f * INV_255) - 1.0f
            );

            uint w1 = (b.w >> 8u) & 0xFFu;
            uint w1_div72 = uint((uint64_t(w1) * 954437177ull) >> 36u);
            uint w1_mod72 = w1 - (w1_div72 * 72u);
            float3 ref_dir = asfloat(raw_load3(raw_34_256, w1_mod72 * 48u));

            float3 local_t = cross(local_n, ref_dir);
            local_t *= rsqrt(dot(local_t, local_t));
            float3 local_b = cross(local_t, local_n);

            float blade_len    = mad(float(b.z >> 24u) * INV_255, len_ext, len_min);
            float blade_scale2 = mad(float(b.w & 0xFFu) * INV_255, len_ext, len_min);

            float4 r0_vec = asfloat(raw_load4(raw_34_0, w2 * 64u));

            float3 pos0 = float3(
                mad(dot(r0_vec.xyz, local_b), blade_len,    base_pos.x),
                mad(dot(r0_vec.xyz, local_t), blade_len,    base_pos.y),
                mad(dot(r0_vec.xyz, local_n), blade_scale2, base_pos.z)
            );
            float3 rel0 = float3(
                range_reduce(pos0.x, c224_208.x, grid_ix),
                range_reduce(pos0.y, c224_208.y, grid_iy),
                pos0.z - c224_208.z
            );

            uint seed;
            if (use_const_seed) {
                seed = raw32_40.y;
            } else {
                int ix = int(10.0f * base_pos.y);
                int iy = int(10.0f * base_pos.z);
                int iz = int(10.0f * base_pos.x);
                uint h0 = uint(ix * -1856014347 + 1013904223);
                uint h1 = uint(iy * -1856014347 + 1013904223);
                uint h2 = uint(iz * -1856014347) + h0 * h1 + 1013904223u;
                uint h3 = h2 * h1 + h0;
                uint h4 = h2 * h3 + h1;
                uint ha = (h3 >> 16u) ^ h3;
                uint hb = (h4 >> 16u) ^ h4;
                uint hc = (h2 >> 16u) ^ h2;
                seed = hc + ha * hb;
            }

            uint s1 = lcg_step(seed);
            uint s2 = lcg_step(s1);
            uint s3 = ((s2 & 0xFFFFFFu) * 12616645u) + 1289706101u;
            uint s4 = lcg_step(s3);
            uint m0 = lcg_mix(s1, s4, s1);
            uint m1 = lcg_mix(m0, s4, s2);
            uint m2 = lcg_mix(m0, m1, s4);
            uint x0 = (m0 >> 12u) ^ m0;
            uint x1 = (m1 >> 12u) ^ m1;
            uint x2 = (m2 >> 12u) ^ m2;
            uint k0 = lcg_mix(x1, x2, x0);
            uint k1 = lcg_mix(k0, x2, x1);
            uint k2 = lcg_mix(k0, k1, x2);

            float fk0    = float(k0 & 0xFFFFFFu);
            float fk1    = float(k1 & 0xFFFFFFu);
            uint  z_bits = asuint(float(k2 & 0xFFFFFFu) * INV_2P24);

            uint desc_word = raw_load1(raw_34_480, (w2 * 5u + 3u) * 4u);
            uint heap_slot = desc_word & 1048575u;
            uint sub_idx   = (desc_word >> 20u) - 1u;
            uint elem_base = sub_idx * elem_strides.Load(heap_slot << 2u);
            uint elem_sh   = view_shifts.Load(heap_slot << 2u);
            ByteAddressBuffer elem_buf = ResourceDescriptorHeap[NonUniformResourceIndex(heap_slot)];

            uint   e0  = elem_buf.Load(raw_addr(elem_sh, elem_base + 0u));
            uint   e12 = elem_buf.Load(raw_addr(elem_sh, elem_base + 12u));
            uint   e16 = elem_buf.Load(raw_addr(elem_sh, elem_base + 16u));
            uint   e20 = elem_buf.Load(raw_addr(elem_sh, elem_base + 20u));
            uint   e24 = elem_buf.Load(raw_addr(elem_sh, elem_base + 24u));
            float  e28 = asfloat(elem_buf.Load(raw_addr(elem_sh, elem_base + 28u)));
            float3 e32 = asfloat(elem_buf.Load3(raw_addr(elem_sh, elem_base + 32u)));
            float3 e44 = asfloat(elem_buf.Load3(raw_addr(elem_sh, elem_base + 44u)));
            float3 e56 = asfloat(elem_buf.Load3(raw_addr(elem_sh, elem_base + 56u)));
            float3 e68 = asfloat(elem_buf.Load3(raw_addr(elem_sh, elem_base + 68u)));

            uint lcg_p0 = lcg_step(z_bits + sub_idx);
            uint lcg_p1 = lcg_step(lcg_p0);
            uint lcg_p2 = lcg_mix(lcg_p1, 12616645u, lcg_p0);
            uint lcg_p3 = lcg_mix(lcg_p2, 12616645u, lcg_p1);
            uint xp2    = (lcg_p2 >> 12u) ^ lcg_p2;
            uint xp3    = (lcg_p3 >> 12u) ^ lcg_p3;
            uint q0     = lcg_mix(xp3, xp2, lcg_p3);
            uint q0_s   = lcg_mix(xp3, xp2, xp3);
            uint q1     = lcg_step(q0);
            uint q2     = lcg_step(q1);
            uint q3     = lcg_mix(q2, 12616645u, q1);
            uint q4     = lcg_mix(q3, 12616645u, q2);
            uint xq3    = (q3 >> 12u) ^ q3;
            uint xq4    = (q4 >> 12u) ^ q4;
            uint r_a    = lcg_mix(xq4, xq3, xq3);
            uint r_b    = lcg_mix(r_a, xq4, xq4);

            float2 rnd_uv = float2(
                (float(q0 & 0xFFFFFFu) + fk0) * INV_2P24,
                (float((q0_s & 0xFFFFFFu) ^ (q0_s >> 12u)) + fk1) * INV_2P24
            );
            float2 rnd_d = float2(
                float((r_a & 0xFFFFFFu) ^ (r_a >> 12u)),
                float((r_b & 0xFFFFFFu) ^ (r_b >> 12u))
            ) * INV_2P23 - 1.0f;
            rnd_d *= rsqrt(dot(rnd_d, rnd_d));

            float2 wind_r = float2(
                f16tof32(e20) * 0.01f * wind_time_s,
                f16tof32(e20 >> 16u) * 0.01f * wind_time_s
            );
            float2 smp_a = tex_wind.SampleLevel(samp0, mad(wind_r.y, rnd_d, rnd_uv), 0.0f).xy;
            float2 smp_b = tex_wind.SampleLevel(samp0, mad(wind_r.x, rnd_d, rnd_uv), 0.0f).xy;

            float  cam_d0 = sqrt(dot(rel0, rel0));
            float  h_fac  = saturate((rel0.z - c224_192.z) * r896_160.w);
            float3 wind_v = r896_160.xyz * lerp(r896_176.x, r896_176.y, h_fac);

            float3 col0_tbn = float3(local_b.x, local_t.x, local_n.x);
            float3 col1_tbn = float3(local_b.y, local_t.y, local_n.y);
            float3 col2_tbn = float3(local_b.z, local_t.z, local_n.z);
            float3 wind_0 = float3(
                (dot(col0_tbn, col0_tbn) > 0.0f) ? (dot(wind_v, col0_tbn) * rsqrt(dot(col0_tbn, col0_tbn))) : 0.0f,
                (dot(col1_tbn, col1_tbn) > 0.0f) ? (dot(wind_v, col1_tbn) * rsqrt(dot(col1_tbn, col1_tbn))) : 0.0f,
                (dot(col2_tbn, col2_tbn) > 0.0f) ? (dot(wind_v, col2_tbn) * rsqrt(dot(col2_tbn, col2_tbn))) : 0.0f
            );
            float wind_0_len2 = dot(wind_0, wind_0);
            float wind_0_len  = sqrt(wind_0_len2);

            float v_bend  = saturate(mad(2.0f * r0_vec.w, e68.z, -(e56.z * e68.z)) - e56.x * e68.x - e56.y * e68.y);
            float v_bend2 = v_bend * v_bend;
            float v_bend4 = v_bend2 * v_bend2;

            float e16_lo      = f16tof32(e16);
            float e16_hi      = f16tof32(e16 >> 16u);
            float t_wind_d    = saturate((wind_0_len - e16_lo) / (e16_hi - e16_lo));
            float g_amp       = f16tof32(e12 >> 16u) * t_wind_d;
            float e24_lo      = f16tof32(e24);
            float e24_hi      = f16tof32(e24 >> 16u);
            float g_smp_scale = mad(g_amp, e24_hi - e24_lo, e24_lo);

            float3 w_dir   = (wind_0_len > 0.0001f) ? (wind_0 * rsqrt(wind_0_len2)) : float3(0.0f, 0.0f, 0.0f);
            float  d_dot_0 = dot(e32, w_dir);
            float  d_dot_1 = dot(e44, w_dir);

            float2 smp_blend = float2(
                mad((smp_a.x - smp_b.x) * 2.0f, g_amp, mad(smp_b.x, 2.0f, -1.0f)),
                mad((smp_a.y - smp_b.y) * 2.0f, g_amp, mad(smp_b.y, 2.0f, -1.0f))
            );
            float2 b_xy = float2(
                mad(d_dot_0, g_amp * e28, smp_blend.x * g_smp_scale),
                mad(d_dot_1, g_amp * e28, smp_blend.y * g_smp_scale)
            );

            uint  code_idx = (e0 >> 8u) & 7u;
            float lut0 = asfloat(CODE_LUT[code_idx]);
            float lut1 = asfloat(CODE_LUT[8u + code_idx]);
            float lut2 = asfloat(CODE_LUT[16u + code_idx]);
            float lut3 = asfloat(CODE_LUT[24u + code_idx]);

            float bend_k = mad(v_bend2, lut3, lut2) * v_bend / max(0.0001f, f16tof32(e0 >> 16u));
            float bend_s = mad(lut1, v_bend4, v_bend2 * lut0);

            float2 k_xy = b_xy * bend_k;
            float2 s_xy = b_xy * bend_s;
            float3 c_ax = cross(e44, e32);

            float  kx_len2 = mad(k_xy.x, k_xy.x, 1.0f);
            float  ky_len2 = mad(k_xy.y, k_xy.y, 1.0f);
            float  kx_f    = (abs(k_xy.x) > 0.001f) ? (s_xy.x / k_xy.x * (sqrt(kx_len2) - 1.0f)) : 0.0f;
            float  ky_f    = (abs(k_xy.y) > 0.001f) ? (s_xy.y / k_xy.y * (sqrt(ky_len2) - 1.0f)) : 0.0f;

            float3 rot_a = -(s_xy.x * e32) + kx_f * c_ax;
            float3 rot_b = -(s_xy.y * e44) + ky_f * c_ax;
            float3 p_rot = -(rot_a * rsqrt(kx_len2)) - (rot_b * rsqrt(ky_len2));

            float  d_fade = saturate((cam_d0 - c6080_48zw.x) * c6080_48zw.y);
            float  w_fade = mad(-c6080_0w, d_fade, c6080_0w);
            float3 V_bend = float3(
                w_fade * p_rot.x,
                w_fade * p_rot.y,
                mad(w_fade, p_rot.z, 2.0f * r0_vec.w)
            );

            float3 new_n_raw = float3(dot(V_bend, local_b), dot(V_bend, local_t), dot(V_bend, local_n));
            float3 new_n     = new_n_raw * rsqrt(dot(new_n_raw, new_n_raw));

            float3 new_t_raw = cross(new_n, col0_tbn);
            float3 new_t     = new_t_raw * rsqrt(dot(new_t_raw, new_t_raw));
            float3 new_b     = cross(new_t, new_n);

            float3 pos_bent = float3(
                base_pos.x + (r0_vec.x * new_b.x + r0_vec.y * new_t.x + r0_vec.z * new_n.x) * blade_len,
                base_pos.y + (r0_vec.x * new_b.y + r0_vec.y * new_t.y + r0_vec.z * new_n.y) * blade_len,
                base_pos.z + (r0_vec.x * new_b.z + r0_vec.y * new_t.z + r0_vec.z * new_n.z) * blade_scale2
            );
            float rel_bent_x = range_reduce(pos_bent.x, c224_208.x, grid_ix);
            float rel_bent_y = range_reduce(pos_bent.y, c224_208.y, grid_iy);
            float rel_bent_z = pos_bent.z - c224_208.z;
            float roll_rad   = atan2_approx(new_b.y, new_b.x);

            uint3 r0_24_32 = raw_load3(raw_34_0, w2 * 64u + 24u);
            uint  w2_24    = r0_24_32.x;
            float w2_28    = asfloat(r0_24_32.y);
            float w2_32    = asfloat(r0_24_32.z);
            float w2_56    = asfloat(raw_load1(raw_34_0, w2 * 64u + 56u));

            float3 vec_to_cam = -c224_192 - pos_bent;
            float  cam_dist   = sqrt(dot(vec_to_cam, vec_to_cam));
            float3 dir_cam    = vec_to_cam * rsqrt(dot(vec_to_cam, vec_to_cam));
            float3 dir_loc    = float3(dot(dir_cam, new_b), dot(dir_cam, new_t), dot(dir_cam, new_n));

            float  hz    = saturate((dir_loc.z + asfloat(0x3d924925u)) * asfloat(0x3f6eeeefu));
            float  h_inv = rsqrt(dir_loc.x * dir_loc.x + dir_loc.y * dir_loc.y + hz * hz);
            float2 h_xy  = dir_loc.xy * h_inv;
            float  h_div = mad(h_inv, hz, mad(h_xy.x, (h_xy.x < 0.0f) ? -1.0f : 1.0f, abs(h_xy.y)));
            float  hu    = saturate((h_xy.y / h_div + h_xy.x / h_div + 1.0f) * 0.5f);
            float  hv    = saturate((h_xy.y / h_div - h_xy.x / h_div + 1.0f) * 0.5f);

            float g7u     = floor(7.0f * hu);
            float g7v     = floor(7.0f * hv);
            float g7u1    = g7u + 1.0f;
            float g7v1    = g7v + 1.0f;
            float mid_u   = 0.5f * (g7u1 + g7u);
            float mid_v   = 0.5f * (g7v1 + g7v);
            float du_hi   = g7u1 - mid_u;
            float dv_lo   = g7v  - mid_v;
            float rem_u   = mad(7.0f, hu, -mid_u);
            float rem_v   = mad(7.0f, hv, -mid_v);
            float det     = dv_lo * rem_v - du_hi * rem_u;
            bool  det_neg = det < 0.0f;
            float sgn_det = det_neg ? -1.0f : 1.0f;
            float flp_u   = mad(0.5f, g7u1 + g7u, -(sgn_det * du_hi));
            float flp_v   = mad(dv_lo, sgn_det, mid_v);
            float fu0     = 7.0f * hu - g7u;
            float fv0     = 7.0f * hv - g7v;
            float sel_ge  = det_neg ? 0.0f : 1.0f;
            float sel_lt  = det_neg ? 1.0f : 0.0f;
            float b_a     = mad(sel_ge, fu0 - fv0, fv0);
            float b_b     = mad(sel_ge, fv0 - fu0, fu0);
            float w_a     = mad(mad(b_a, -2.0f, 1.0f), sel_lt, b_a);
            float w_b     = mad(mad(b_b, -2.0f, 1.0f), sel_lt, b_b);
            float w_c     = 1.0f - w_b - w_a;
            float w_max_ab = max(w_a, w_b);
            bool  lt_ab   = w_a < w_b;
            float u0 = lt_ab ? g7u : g7u1;
            float v0 = lt_ab ? g7v1 : g7v;
            float u1 = lt_ab ? g7u1 : g7u;
            float v1 = lt_ab ? g7v : g7v1;

            bool  lt_ac    = w_max_ab < w_c;
            float w_min_ab = min(w_a, w_b);
            float w_min_c  = min(w_max_ab, w_c);
            float w_mid    = max(w_min_ab, w_min_c);
            bool  lt_min   = w_min_ab < w_min_c;

            float g0_u    = lt_ac ? flp_u : u0;
            float g0_v    = lt_ac ? flp_v : v0;
            float g_tmp_u = lt_ac ? u0 : flp_u;
            float g_tmp_v = lt_ac ? v0 : flp_v;
            float g1_u    = lt_min ? g_tmp_u : u1;
            float g1_v    = lt_min ? g_tmp_v : v1;
            float g2_u    = lt_min ? u1 : g_tmp_u;
            float g2_v    = lt_min ? v1 : g_tmp_v;

            float3 d0 = hemi_grid_dir(g0_u, g0_v, new_b, new_t, new_n);
            float3 d1 = hemi_grid_dir(g1_u, g1_v, new_b, new_t, new_n);
            float3 d2 = hemi_grid_dir(g2_u, g2_v, new_b, new_t, new_n);

            float w_dom  = max(w_max_ab, w_c);
            float t_rng  = saturate(mad(cam_dist, c6080_16.x, c6080_16.y));
            float k_rng  = lerp(c6080_16.z, c6080_16.w, t_rng);
            float k_w    = asfloat(0x3e924925u) * k_rng * (w_dom + asfloat(0xbeaaaaabu));
            float edge_m = max(abs(mad(7.0f, hu, -3.5f)), abs(mad(7.0f, hv, -3.5f)));
            float bw0    = saturate(mad(k_w, edge_m, w_dom));
            float bw1    = saturate(mad(k_w * edge_m, -0.5f, w_mid));
            float bw2    = saturate(saturate(1.0f - mad(k_w, edge_m, w_dom)) - bw1);

            float inv_sx = 1.0f / (w2_28 * blade_len * (2.0f * r0_vec.w));
            float inv_sy = 1.0f / (w2_32 * blade_scale2 * (2.0f * r0_vec.w));

            uint   k_idx = (w2_24 >> 16u) & 0xFFu;
            float3 v_pick;
            switch (k_idx) {
                case 0u:  v_pick = new_b; break;
                case 1u:  v_pick = new_t; break;
                case 2u:  v_pick = new_n; break;
                case 3u:  v_pick = float3(rel_bent_x, rel_bent_y, rel_bent_z); break;
                case 4u:  v_pick = float3(g0_u, g0_v, d0.z); break;
                case 5u:  v_pick = float3(vec_to_cam.z, d1.x, d1.z); break;
                case 6u:  v_pick = float3(g1_u, g1_v, w2_56); break;
                case 7u:  v_pick = float3(d2.z, d2.y, d2.z); break;
                case 8u:  v_pick = float3(g2_v, 0.0f, 0.0f); break;
                case 9u:  v_pick = float3(w2_32, asfloat(k_idx << 2u), 0.0f); break;
                default:  v_pick = 0.0f; break;
            }

            float q_ny      = trunc(-0.03125f * c224_192.y);
            float rel_neg_y = mad(32.0f, q_ny - grid_iy, mad(-32.0f, q_ny, (-c224_192.y - rel_bent_y) - c224_208.y));
            float q_nx      = trunc(-0.03125f * c224_192.x);
            float rel_neg_x = mad(32.0f, q_nx - grid_ix, mad(-32.0f, q_nx, (-rel_bent_x - c224_192.x) - c224_208.x));
            float3 dir_rel  = float3(rel_neg_x, rel_neg_y, vec_to_cam.z);
            dir_rel *= rsqrt(dot(dir_rel, dir_rel));

            float3 ortho_t = cross(dir_rel, v_pick);
            ortho_t *= rsqrt(dot(ortho_t, ortho_t));
            float3 ortho_b = cross(ortho_t, dir_rel);

            float qx_off = quad_uv.y * (2.0f * w2_28) * (r0_vec.w * blade_len);
            float qy_off = (-2.0f * quad_uv.x * w2_32) * (r0_vec.w * blade_scale2);

            float3 ray_dir  = float3(rel_bent_x, rel_bent_y, rel_bent_z) + ortho_t * qx_off + ortho_b * qy_off;
            float  ray_len  = sqrt(dot(ray_dir, ray_dir));
            float3 unit_ray = ray_dir / ray_len;

            float R2 = (c224_160.x * c224_160.x + c224_160.y * c224_160.y) * (r0_vec.w * blade_len)
                     + (c224_160.z * c224_160.z) * (r0_vec.w * blade_scale2);

            float3 c160_n    = c224_160 * rsqrt(dot(c224_160, c224_160));
            float  push_t    = R2 / dot(-unit_ray, c160_n);
            float3 final_pos = (abs(push_t) < ray_len) ? (ray_dir + push_t * (-unit_ray)) : ray_dir;

            clip_pos = vp_c0 * final_pos.x + vp_c1 * final_pos.y + vp_c2 * final_pos.z + vp_c3;
            float4 prev_clip = pvp_c0 * final_pos.x + pvp_c1 * final_pos.y + pvp_c2 * final_pos.z + pvp_c3;
            out_tc1 = float4(prev_clip.x * 0.5f * motion_s.x, prev_clip.y * -0.5f * motion_s.y, prev_clip.zw);

            float3 pos_w = c224_192 + pos_bent;
            float  depth0, depth1, depth2;
            proj_card(d0, v_pick, ray_dir, unit_ray, ray_len, R2, pos_w, inv_sx, inv_sy, out_tc3, depth0);
            proj_card(d1, v_pick, ray_dir, unit_ray, ray_len, R2, pos_w, inv_sx, inv_sy, out_tc4, depth1);
            proj_card(d2, v_pick, ray_dir, unit_ray, ray_len, R2, pos_w, inv_sx, inv_sy, out_tc5, depth2);

            float2 avg_uv = out_tc3.xy * bw0 + out_tc4.xy * bw1 + out_tc5.xy * bw2 - 0.5f;
            uint   mip_px = max(1u, uint((1.0f / c224_80.y) * (2.0f * clip_pos.w) / R2));
            uint   mip_m1 = mip_px - 1u;
            uint   fhi    = (mip_m1 != 0u) ? firstbithigh(mip_m1) : 32u;
            float  mip_sc = float(2u << ((31u - fhi) & 31u));
            float2 tc2_zw = avg_uv * (15.0f * w2_56) / mip_sc;

            out_tc2 = float4(clip_pos.w, roll_rad, tc2_zw);
            out_tc6 = float3(depth0, depth1, depth2);
            out_tc7 = float4(bw0, bw1, bw2, 2.0f * R2);
            out_tc8 = uint3(
                uint(int(mad(8.0f, g0_v, g0_u))),
                uint(int(mad(8.0f, g1_v, g1_u))),
                uint(int(mad(8.0f, g2_v, g2_u)))
            );
            out_tc9 = float4(float(w2), 0.0f, 0.0f, 0.0f);
        }

        MeshOut v;
        v.pos = clip_pos;
        v.tc1 = out_tc1;
        v.c1  = out_c1;
        v.tc2 = out_tc2;
        v.tc3 = out_tc3;
        v.tc4 = out_tc4;
        v.tc5 = out_tc5;
        v.tc6 = out_tc6;
        v.tc7 = out_tc7;
        v.tc8 = out_tc8;
        v.tc9 = out_tc9;
        verts[tid] = v;
    }
}
