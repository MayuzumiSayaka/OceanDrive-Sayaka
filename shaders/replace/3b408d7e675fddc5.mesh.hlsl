// 3b408d7e675fddc5, mesh (single-bone skinned + optional 2x2x2 FFD cage + texture tinting, paired with pixel shader c5d4ff74b695d1f2).
// Exact native SM 6.6 HLSL mesh shader replacement:
// - True dynamic SetMeshOutputCounts(numVerts, numPrims) with early return on empty/invalid meshlets,
//   eliminating hardcoded (128, 128) output counts and dummy (0,0,0) primitive emissions.
// - Hoists all group-uniform t252/t253/CBV/RawView lookups, tint palette metadata, FFD headers,
//   and uniform matrices once before diverging on tid < numPrims / tid < numVerts.
// - Eliminates Wave64->32 emulation, all WaveReadLaneFirst waterfall loops, legacy_mul boilerplate,
//   and stale upper-16-bit packing artifacts while preserving exact f16 rounding.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);
ByteAddressBuffer vbuf        : register(t3,   space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;
static const uint MAX_ELEMENT      = 134217727u;

static const float INV_255   = asfloat(0x3b808081u);
static const float INV_32767 = asfloat(0x38000100u);
static const float INV_65535 = asfloat(0x37800080u);
static const float INV_1023  = asfloat(0x3a802008u);
static const float INV_127   = asfloat(0x3c810204u);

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

float4 unpack_unorm8x4(uint packed) {
    return float4(
        float(packed & 255u),
        float((packed >> 8u) & 255u),
        float((packed >> 16u) & 255u),
        float(packed >> 24u)
    ) * INV_255;
}

float2 decode_uv(uint desc, uint vidx, float scale) {
    uint addr = min(attr_addr(desc, vidx), MAX_BYTE);
    if ((desc & 15u) == 2u) {
        return asfloat(vbuf.Load2(addr));
    }
    uint packed = vbuf.Load(addr);
    int sx = int(packed << 16u) >> 16;
    int sy = int(packed) >> 16;
    return max(float2(sx, sy) * INV_32767, -1.0f) * scale;
}

uint remap_bone(RawView raw_34_2688, uint v836, uint v829, uint bi) {
    uint k    = v829 + bi;
    uint bit  = 1u << (k & 15u);
    uint word = raw_load1(raw_34_2688, v836 + ((k >> 2u) & 1020u));
    uint lo   = word & 0xFFFFu;
    uint hi   = word >> 16u;
    uint rank = countbits(lo & (bit - 1u)) + hi + 1u;
    return (k & 0xFFFFF000u) | (((lo & bit) != 0u) ? rank : 0u);
}

float3x3 inv3x3(float3x3 m) {
    float3 c0 = float3(m[0][0], m[1][0], m[2][0]);
    float3 c1 = float3(m[0][1], m[1][1], m[2][1]);
    float3 c2 = float3(m[0][2], m[1][2], m[2][2]);
    float3 r0 = cross(c1, c2);
    float3 r1 = cross(c2, c0);
    float3 r2 = cross(c0, c1);
    float inv_det = rcp(dot(c0, r0));
    return float3x3(r0 * inv_det, r1 * inv_det, r2 * inv_det);
}

float  round_f16(float  x) { return f16tof32(f32tof16(x)); }
float2 round_f16(float2 x) { return f16tof32(f32tof16(x)); }
float3 round_f16(float3 x) { return f16tof32(f32tof16(x)); }
float4 round_f16(float4 x) { return f16tof32(f32tof16(x)); }

struct MeshOut {
    noperspective   float4 pos  : SV_Position;
    linear          float4 c0   : COLOR0;
    linear          float4 tc1  : TEXCOORD1;
    linear          float4 tc4  : TEXCOORD4;
    linear          float3 tc7  : TEXCOORD7;
    linear          float3 tc21 : TEXCOORD21;
    linear          float3 tc14 : TEXCOORD14;
    linear          float4 tc9  : TEXCOORD9;
    linear          float2 tc17 : TEXCOORD17;
    linear          float2 tc0  : TEXCOORD0;
    linear          float4 tc3  : TEXCOORD3;
    nointerpolation uint2  c2   : COLOR2;
    linear          float3 tc23 : TEXCOORD23;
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
    uint ud2_z = ud[2].z;
    uint ud3_y = ud[3].y;
    uint ud3_z = ud[3].z;

    RawView raw_8_160 = make_raw(table_entry(ud2_y, 160u));
    uint2 hdr01 = raw_load2(raw_8_160, 0u);
    uint  hdr0  = hdr01.x;
    uint  hdr1  = hdr01.y;

    uint meshlet_idx;
    if ((ud3_y & 0x10000000u) != 0u) {
        Buffer<float4> meshlet_buf = ResourceDescriptorHeap[min(ud3_y & 1023u, VIEW_TITLE_LIMIT)];
        uint buf_idx = min(((ud3_y >> 6u) & 0x1FFFF0u) + gid, MAX_ELEMENT);
        meshlet_idx = asuint(meshlet_buf[buf_idx].x) & 0xFFFFu;
    } else {
        uint max_meshlets = hdr0 & 0x1FFFFu;
        meshlet_idx = (gid < max_meshlets) ? gid : 0u;
    }

    uint  meshlet_base = meshlet_idx << 4u;
    uint2 m_info01     = raw_load2(raw_8_160, meshlet_base + 12u);
    uint  m_info0      = m_info01.x;
    uint  m_info1      = m_info01.y;

    uint numVerts = (m_info0 & 0x7Fu) + 1u;
    uint numPrims = ((m_info0 >> 7u) & 0x7Fu) + 1u;

    bool valid = (numVerts > 0u && numPrims > 0u && numVerts <= 128u && numPrims <= 128u);
    SetMeshOutputCounts(valid ? numVerts : 0u, valid ? numPrims : 0u);
    if (!valid) {
        return;
    }

    uint stream_base = ((hdr0 << 4u) & 0x1FFFF0u) + 12u;

    if (tid < numPrims) {
        uint prim_base_idx = ((m_info0 << 1u) & 0x10000u) | (m_info1 >> 16u);
        uint prim_byte_off = ((prim_base_idx + tid) << 2u) + stream_base;
        uint packed = raw_load1(raw_8_160, prim_byte_off);
        uint i0 = packed & 0x7Fu;
        uint i1 = (packed >> 7u) & 0x7Fu;
        uint i2 = (packed >> 14u) & 0x7Fu;
        bool oob = (i0 >= numVerts) || (i1 >= numVerts) || (i2 >= numVerts);
        tris[tid] = oob ? uint3(0u, 0u, 0u) : uint3(i0, i1, i2);
    }

    // Hoist all remaining group-uniform table views and constants before diverging on tid < numVerts.
    RawView raw_8_96    = make_raw(table_entry(ud2_y, 96u));
    RawView raw_34_2848 = make_raw(table_entry(ud2_x, 2848u));
    RawView raw_34_2688 = make_raw(table_entry(ud2_x, 2688u));
    RawView raw_8_0     = make_raw(table_entry(ud2_y, 0u));
    RawView raw_34_96   = make_raw(table_entry(ud2_x, 96u));
    RawView raw_8_224   = make_raw(table_entry(ud2_y, 224u));
    RawView raw_34_2560 = make_raw(table_entry(ud2_x, 2560u));
    RawView raw_34_2624 = make_raw(table_entry(ud2_x, 2624u));
    RawView raw_34_128  = make_raw(table_entry(ud2_x, 128u));
    RawView raw_34_1472 = make_raw(table_entry(ud2_x, 1472u));
    RawView raw_8_32    = make_raw(table_entry(ud2_y, 32u));
    RawView cbv_8_288   = make_cbv(table_entry(ud2_y, 288u));
    RawView cbv_37_0    = make_cbv(table_entry(ud2_z, 0u));

    int  v54     = asint(raw_load1(raw_8_96, 20u));
    uint r8_96_48 = raw_load1(raw_8_96, 48u);

    uint v215 = raw_load1(raw_34_2848, uint(v54) * 48u + 4u)  >> 16u;
    uint v214 = raw_load1(raw_34_2848, uint(v54) * 48u + 36u) >> 16u;
    uint v197 = raw_load1(raw_34_2848, uint(v54) * 48u + 44u) >> 16u;

    uint v113     = raw_load1(raw_34_2688, ud3_z + 24u);
    uint tex_slot = min(v113 & 0x07FFFFFFu, VIEW_TITLE_LIMIT);
    Texture2D<float4> tint_tex  = ResourceDescriptorHeap[tex_slot];
    SamplerState      tint_samp = SamplerDescriptorHeap[65];

    uint  bone_base  = raw_load1(raw_8_0, 48u);
    uint  v829       = raw_load1(raw_8_0, 84u);
    uint  inst_flags = raw_load1(raw_8_0, 96u);
    uint  v836       = raw_load1(raw_8_0, 116u);

    float tint_u_off = asfloat(raw_load1(raw_34_96, v197 * 8u));

    // World matrix (4x4 stored as 4 float4 columns at bytes 0, 16, 32, 48).
    float4 wm_c0 = asfloat(raw_load4(raw_8_224, 0u));
    float4 wm_c1 = asfloat(raw_load4(raw_8_224, 16u));
    float4 wm_c2 = asfloat(raw_load4(raw_8_224, 32u));
    float4 wm_c3 = asfloat(raw_load4(raw_8_224, 48u));
    float  wm_c0_len = length(wm_c0.xyz);

    // View-projection matrix (cbv_8_288).
    float4 vp_c0 = asfloat(cbv_load4(cbv_8_288, 352u));
    float4 vp_c1 = asfloat(cbv_load4(cbv_8_288, 368u));
    float4 vp_c2 = asfloat(cbv_load4(cbv_8_288, 384u));
    float4 vp_c3 = asfloat(cbv_load4(cbv_8_288, 400u));

    // cbv_37_0 parameters (group-uniform).
    float3 uv_xf_z = asfloat(cbv_load4(cbv_37_0, 0u).xyz);
    float4 c37_144 = asfloat(cbv_load4(cbv_37_0, 144u));

    float3 uv_a0     = float3(1.0f, 0.0f, 0.0f);
    float3 uv_a1     = float3(0.0f, 1.0f, 0.0f);
    if (!(uv_xf_z.x < 0.0f)) {
        uint uv_off = v215 * 96u + uint(uv_xf_z.x) * 12u;
        uv_a0 = asfloat(raw_load3(raw_34_1472, uv_off));
        uv_a1 = asfloat(raw_load3(raw_34_1472, uv_off + 48u));
    }

    uint  v1082 = raw_load1(raw_34_2560, v214 * 1580u + 924u);
    float v1134 = asfloat(raw_load1(raw_34_2560, v214 * 1580u + 32u));

    // FFD group-uniform metadata and local deformation matrix.
    int   v54_slot    = (v54 >= 0) ? int(v214) : -1;
    uint  ffd_slot_b  = uint(v54_slot * 1580);
    uint  ffd_desc    = raw_load1(raw_34_2560, ffd_slot_b + ((r8_96_48 == 0u) ? 1540u : 1544u));
    uint  ffd_hdr_idx = 0u;
    uint  ffd_max_c   = 0u;
    uint2 ffd_tbl     = uint2(0u, 0u);
    float3x3 ffd_M    = float3x3(1, 0, 0, 0, 1, 0, 0, 0, 1);

    Buffer<float4> buf_1600 = ResourceDescriptorHeap[min(table_entry(ud2_x, 1600u), NULL_SLOT)];
    Buffer<float4> buf_2368 = ResourceDescriptorHeap[min(table_entry(ud2_x, 2368u), NULL_SLOT)];

    if (ffd_desc != 0xFFFFFFFFu) {
        ffd_hdr_idx = raw_load1(raw_34_2560, ffd_slot_b + 1548u);
        ffd_max_c   = asuint(buf_1600[min(ffd_hdr_idx, MAX_ELEMENT)].w);
        ffd_tbl     = asuint(buf_1600[min(ffd_hdr_idx + 1u, MAX_ELEMENT)].xy);
        float  m0  = asfloat(raw_load1(raw_8_32, 4u));
        float4 m14 = asfloat(raw_load4(raw_8_32, 8u));
        float4 m58 = asfloat(raw_load4(raw_8_32, 24u));
        ffd_M = float3x3(
            m0,    m14.z, m58.y,
            m14.x, m14.w, m58.z,
            m14.y, m58.x, m58.w
        );
    }

    uint4  r3_0   = vbuf.Load4(0u);
    uint   r3_16  = vbuf.Load(16u);
    uint   r3_32  = vbuf.Load(32u);
    uint4  r3_48  = vbuf.Load4(48u);
    uint   r3_68  = vbuf.Load(68u);
    uint4  r3_96  = vbuf.Load4(96u);
    float4 r3_112 = asfloat(vbuf.Load4(112u));

    uint rigid_bone       = (hdr0 >> 17u) & 4095u;
    bool has_rigid_bone   = (rigid_bone != 0u);
    bool is_per_vert_bone = (hdr0 & 0x60000000u) == 0x60000000u;

    if (tid < numVerts) {
        uint vert_base_idx   = ((m_info0 << 2u) & 0x10000u) | (m_info1 & 0xFFFFu);
        uint vert_stream_off = stream_base + (hdr1 << 2u) + (vert_base_idx << 1u) + (tid << 1u);
        uint vidx_word       = raw_load1(raw_8_160, vert_stream_off & 0x7FFFFFFCu);
        uint vidx            = ((vert_stream_off & 2u) != 0u) ? (vidx_word >> 16u) : (vidx_word & 0xFFFFu);

        // Packed 24-24-16 position + swizzle.
        uint2 p_raw = vbuf.Load2(min(attr_addr(r3_0.x, vidx), MAX_BYTE));
        uint  px_u  = p_raw.x >> 8u;
        uint  py_u  = (p_raw.x & 255u) | ((p_raw.y & 65535u) << 8u);
        uint  pz_u  = p_raw.y >> 16u;
        float3 p_scaled = float3(float(px_u), float(py_u), float(pz_u)) * r3_112.xyz + asfloat(r3_96.xyz);
        float3 local_pos;
        if (r3_96.w == 0u)      local_pos = p_scaled.zyx;
        else if (r3_96.w == 1u) local_pos = p_scaled.yzx;
        else                    local_pos = p_scaled.xyz;

        // Vertex colors c0, c1, c2.
        uint   c0_addr = min(attr_addr(r3_0.y, vidx), MAX_BYTE);
        float4 c0      = ((r3_0.y & 15u) == 6u) ? unpack_unorm8x4(vbuf.Load(c0_addr)) : asfloat(vbuf.Load4(c0_addr));
        float4 c1      = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_48.x, vidx), MAX_BYTE)));
        float4 c2      = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_48.y, vidx), MAX_BYTE)));

        // UVs 0..3.
        float2 uv0 = decode_uv(r3_0.w,  vidx, r3_112.w);
        float2 uv1 = decode_uv(r3_16,   vidx, r3_112.w);
        float2 uv2 = decode_uv(r3_48.z, vidx, r3_112.w);
        float2 uv3 = decode_uv(r3_48.w, vidx, r3_112.w);

        // Normal + tangent frame.
        uint  nt_packed      = vbuf.Load(min(attr_addr(r3_0.z, vidx), MAX_BYTE));
        bool  flip_bitangent = (nt_packed & 0x40000000u) != 0u;
        float flip_sign      = flip_bitangent ? -1.0f : 1.0f;

        float3 local_n, local_t;
        if (int(nt_packed) < 0) {
            float ox = float(nt_packed & 1023u) * INV_1023 * 2.0f - 1.0f;
            float oy = float((nt_packed >> 10u) & 1023u) * INV_1023 * 2.0f - 1.0f;
            float oz = 1.0f - abs(ox) - abs(oy);
            float t_fold = saturate(-oz);
            ox += (ox >= 0.0f) ? -t_fold : t_fold;
            oy += (oy >= 0.0f) ? -t_fold : t_fold;
            local_n = float3(ox, oy, oz) * rsqrt(ox * ox + oy * oy + oz * oz);

            float ang = float((nt_packed >> 20u) & 1023u) * asfloat(0x3bc9422cu) + asfloat(0xc0490fdbu);
            float s, c;
            sincos(ang, s, c);

            float sgn = (local_n.z >= 0.0f) ? 1.0f : -1.0f;
            float inv = rcp(local_n.z + sgn);
            float b_ny_inv = local_n.y * inv;
            float b_nx_inv = local_n.x * inv;
            float b_sgn_nx = sgn * local_n.x;
            float b_xy_inv = b_ny_inv * local_n.x;
            local_t.x = mad(mad(b_nx_inv, b_sgn_nx, -1.0f), c, -(b_xy_inv * s));
            local_t.y = mad(sgn * b_xy_inv,                 c, -(mad(b_ny_inv, local_n.y, -sgn) * s));
            local_t.z = mad(b_sgn_nx,                       c, -(local_n.y * s));
        } else {
            float ox_n = float(nt_packed & 255u) * INV_255 * 2.0f - 1.0f;
            float oy_n = float((nt_packed >> 8u) & 255u) * INV_255 * 2.0f - 1.0f;
            float oz_n = 1.0f - abs(ox_n) - abs(oy_n);
            float fn = saturate(-oz_n);
            ox_n += (ox_n >= 0.0f) ? -fn : fn;
            oy_n += (oy_n >= 0.0f) ? -fn : fn;
            local_n = float3(ox_n, oy_n, oz_n) * rsqrt(ox_n * ox_n + oy_n * oy_n + oz_n * oz_n);

            float ox_t = float((nt_packed >> 16u) & 127u) * INV_127 * 2.0f - 1.0f;
            float oy_t = float((nt_packed >> 23u) & 127u) * INV_127 * 2.0f - 1.0f;
            float oz_t = 1.0f - abs(ox_t) - abs(oy_t);
            float ft = saturate(-oz_t);
            ox_t += (ox_t >= 0.0f) ? -ft : ft;
            oy_t += (oy_t >= 0.0f) ? -ft : ft;
            local_t = float3(ox_t, oy_t, oz_t) * rsqrt(ox_t * ox_t + oy_t * oy_t + oz_t * oz_t);
        }

        uint c2_x_u = min(uint(c2.w * 255.0f), 15u);
        uint c0_x_u = uint(c0.x * 255.0f);

        // Texture palette tinting.
        float3 s0 = float3(1.0f, 1.0f, 1.0f);
        float3 s1 = float3(1.0f, 1.0f, 1.0f);
        if (!(tint_u_off < 0.0f)) {
            float tu  = tint_u_off + c1.x;
            float tv0 = mad(c1.y, 0.25f, 0.125f);
            float tv1 = mad(c1.y, 0.25f, 0.625f);
            s0 = tint_tex.SampleLevel(tint_samp, float2(tu, tv0), 0.0f).xyz;
            s1 = tint_tex.SampleLevel(tint_samp, float2(tu, tv1), 0.0f).xyz;
        }
        uint tint_packed = raw_load1(raw_34_2624, (v1082 + c2_x_u) * 100u + 96u);
        if (tint_packed != 0u) {
            float4 tint_rgba = unpack_unorm8x4(tint_packed);
            s1 = lerp(tint_rgba.xyz, s1, v1134);
            s0 = lerp(tint_rgba.www, s0, v1134);
        }

        // Single-bone skinning.
        uint raw_bi = rigid_bone;
        if (!is_per_vert_bone) {
            uint shift_bits = rigid_bone & 31u;
            uint byte_off   = ((r3_32 >> 7u) & 33554428u) + (vidx << shift_bits);
            uint b_word     = vbuf.Load(min(byte_off & ~3u, MAX_BYTE));
            raw_bi          = (b_word >> ((byte_off & 3u) << 3u)) & (has_rigid_bone ? 65535u : 255u);
        }
        uint bone_idx = (v836 != 0xFFFFFFFFu) ? remap_bone(raw_34_2688, v836, v829, raw_bi) : raw_bi;
        uint b_off    = (bone_base + (bone_idx & 4095u)) * 48u;
        float4 bm0    = asfloat(raw_load4(raw_34_128, b_off));
        float4 bm1    = asfloat(raw_load4(raw_34_128, b_off + 16u));
        float4 bm2    = asfloat(raw_load4(raw_34_128, b_off + 32u));

        float3 sk_pos = float3(
            dot(bm0.xyz, local_pos) + bm0.w,
            dot(bm1.xyz, local_pos) + bm1.w,
            dot(bm2.xyz, local_pos) + bm2.w
        );
        float3 sk_n = float3(
            dot(bm0.xyz, local_n),
            dot(bm1.xyz, local_n),
            dot(bm2.xyz, local_n)
        );
        float3 sk_t = float3(
            dot(bm0.xyz, local_t),
            dot(bm1.xyz, local_t),
            dot(bm2.xyz, local_t)
        );

        // Optional 2x2x2 trilinear FFD cage deformation.
        if (ffd_desc != 0xFFFFFFFFu) {
            uint2 r_ffd = vbuf.Load2(min(attr_addr(r3_68, vidx), MAX_BYTE));
            uint  cage_idx = r_ffd.x & 0xFFFFu;
            if ((r_ffd.x & 0x8000u) == 0u && cage_idx < ffd_max_c) {
                uint4 c_idx_w = asuint(buf_1600[min(ffd_hdr_idx + ffd_tbl.y + cage_idx, MAX_ELEMENT)]);
                uint c0_i = c_idx_w.x & 0xFFFFu;
                float4 d0_4 = buf_2368[min(ffd_desc + c0_i, MAX_ELEMENT)];
                if (asint(d0_4.x) != -1 && !(asint(d0_4.w) < 0 && v829 == 0u)) {
                    float3 d0 = d0_4.xyz;
                    float3 d1 = buf_2368[min(ffd_desc + (c_idx_w.x >> 16u),    MAX_ELEMENT)].xyz;
                    float3 d2 = buf_2368[min(ffd_desc + (c_idx_w.y & 0xFFFFu), MAX_ELEMENT)].xyz;
                    float3 d3 = buf_2368[min(ffd_desc + (c_idx_w.y >> 16u),    MAX_ELEMENT)].xyz;
                    float3 d4 = buf_2368[min(ffd_desc + (c_idx_w.z & 0xFFFFu), MAX_ELEMENT)].xyz;
                    float3 d5 = buf_2368[min(ffd_desc + (c_idx_w.z >> 16u),    MAX_ELEMENT)].xyz;
                    float3 d6 = buf_2368[min(ffd_desc + (c_idx_w.w & 0xFFFFu), MAX_ELEMENT)].xyz;
                    float3 d7 = buf_2368[min(ffd_desc + (c_idx_w.w >> 16u),    MAX_ELEMENT)].xyz;

                    uint r_base = ffd_hdr_idx + ffd_tbl.x;
                    float3 r0 = buf_1600[min(r_base + c0_i,                 MAX_ELEMENT)].xyz;
                    float3 r1 = buf_1600[min(r_base + (c_idx_w.x >> 16u),   MAX_ELEMENT)].xyz;
                    float3 r2 = buf_1600[min(r_base + (c_idx_w.y & 0xFFFFu),MAX_ELEMENT)].xyz;
                    float3 r3 = buf_1600[min(r_base + (c_idx_w.y >> 16u),   MAX_ELEMENT)].xyz;
                    float3 r4 = buf_1600[min(r_base + (c_idx_w.z & 0xFFFFu),MAX_ELEMENT)].xyz;
                    float3 r5 = buf_1600[min(r_base + (c_idx_w.z >> 16u),   MAX_ELEMENT)].xyz;
                    float3 r6 = buf_1600[min(r_base + (c_idx_w.w & 0xFFFFu),MAX_ELEMENT)].xyz;
                    float3 r7 = buf_1600[min(r_base + (c_idx_w.w >> 16u),   MAX_ELEMENT)].xyz;

                    float u = float(r_ffd.y & 0xFFFFu) * INV_65535;
                    float v = float(r_ffd.y >> 16u)    * INV_65535;
                    float w = float(r_ffd.x >> 16u)    * INV_65535;
                    float om_u = 1.0f - u;
                    float om_v = 1.0f - v;
                    float om_w = 1.0f - w;

                    float3 disp =
                        d0 * (om_u * om_v * om_w) + d1 * (om_u * v * om_w) +
                        d2 * (u    * om_v * om_w) + d3 * (u    * v * om_w) +
                        d4 * (om_u * om_v * w)    + d5 * (om_u * v * w)    +
                        d6 * (u    * om_v * w)    + d7 * (u    * v * w);
                    sk_pos = local_pos + mul(ffd_M, disp);

                    float3 p0 = r0 + d0, p1 = r1 + d1, p2 = r2 + d2, p3 = r3 + d3;
                    float3 p4 = r4 + d4, p5 = r5 + d5, p6 = r6 + d6, p7 = r7 + d7;

                    float3 dR_dv = (r1 - r0) * (om_u * om_w) + (r3 - r2) * (u * om_w) +
                                   (r5 - r4) * (om_u * w)    + (r7 - r6) * (u * w);
                    float3 dR_du = (r2 - r0) * (om_v * om_w) + (r3 - r1) * (v * om_w) +
                                   (r6 - r4) * (om_v * w)    + (r7 - r5) * (v * w);
                    float3 dR_dw = (r4 - r0) * (om_u * om_v) + (r5 - r1) * (om_u * v) +
                                   (r6 - r2) * (u    * om_v) + (r7 - r3) * (u    * v);

                    float3 dP_dv = (p1 - p0) * (om_u * om_w) + (p3 - p2) * (u * om_w) +
                                   (p5 - p4) * (om_u * w)    + (p7 - p6) * (u * w);
                    float3 dP_du = (p2 - p0) * (om_v * om_w) + (p3 - p1) * (v * om_w) +
                                   (p6 - p4) * (om_v * w)    + (p7 - p5) * (v * w);
                    float3 dP_dw = (p4 - p0) * (om_u * om_v) + (p5 - p1) * (om_u * v) +
                                   (p6 - p2) * (u    * om_v) + (p7 - p3) * (u    * v);

                    float3x3 J_rest = transpose(float3x3(dR_dv, dR_du, dR_dw));
                    float3x3 J_cur  = transpose(float3x3(dP_dv, dP_du, dP_dw));
                    float3x3 F      = mul(J_cur, inv3x3(J_rest));
                    float3x3 invF   = inv3x3(F);
                    float3x3 B      = mul(transpose(invF), ffd_M);

                    sk_n = normalize(mul(B, local_n));
                    sk_t = normalize(mul(B, local_t));
                }
            }
        }

        // World transform.
        float4 world_pos = wm_c0 * sk_pos.x + wm_c1 * sk_pos.y + wm_c2 * sk_pos.z + wm_c3;
        float3 wn        = wm_c0.xyz * sk_n.x + wm_c1.xyz * sk_n.y + wm_c2.xyz * sk_n.z;
        float3 wt        = wm_c0.xyz * sk_t.x + wm_c1.xyz * sk_t.y + wm_c2.xyz * sk_t.z;

        float4 clip_pos = vp_c0 * world_pos.x + vp_c1 * world_pos.y + vp_c2 * world_pos.z + vp_c3 * world_pos.w;

        uint  alpha_u = uint(mad(255.0f, c1.w, 0.5f));
        uint  alpha_2 = alpha_u & 3u;
        bool  flag1   = (c37_144.w != 0.0f) && (c1.z > 0.0f);
        bool  cull    = (((inst_flags & 2u) != 0u) && (alpha_2 != 0u)) ||
                        (((inst_flags & 1u) != 0u) && (alpha_2 == 0u));

        float v1309 = (c37_144.x != 0.0f) ? c2.x : c0.x;
        float tc7_y = (c37_144.x != 0.0f) ? c2.y : 0.0f;

        MeshOut vout;
        vout.pos  = cull ? float4(0.0f, 0.0f, 0.0f, -1.0f) : clip_pos;
        vout.c0   = round_f16(c0);
        vout.tc1  = round_f16(float4(wn, wm_c0_len));
        vout.tc4  = round_f16(float4(wt, flip_sign));
        vout.tc7  = round_f16(float3(v1309, tc7_y, c2.z));
        vout.tc21 = round_f16(s1);
        vout.tc14 = round_f16(s0);
        vout.tc9  = (c37_144.x == 0.0f)
                  ? float4(round_f16(uv1), round_f16(float2(v1309, v1309)))
                  : float4(uv1, uv2);
        vout.tc17 = uv3;
        vout.tc0  = float2(dot(uv_a0, float3(uv0, uv_xf_z.y)), dot(uv_a1, float3(uv0, uv_xf_z.z)));
        vout.tc3  = float4(world_pos.xyz, 0.0f);
        vout.c2   = uint2((flag1 ? 1u : 0u) | ((alpha_2 != 0u) ? 2u : 0u), (c0_x_u << 8u) | c2_x_u);
        vout.tc23 = local_pos;
        verts[tid] = vout;
    }
}
