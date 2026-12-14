// 18bbb989c875c8fb, mesh (4-bone skinned variant of fd08d25a8c755b78, paired with pixel shader 2af15279e972b948).
// Exact native SM 6.6 HLSL mesh shader replacement:
// - True dynamic SetMeshOutputCounts(numVerts, numPrims) with early return on empty/invalid meshlets,
//   eliminating hardcoded (128, 128) output counts and dummy (0,0,0) primitive emissions.
// - Hoists all group-uniform t252/t253/CBV/RawView lookups and uniform buffer loads once before diverging
//   on tid < numPrims / tid < numVerts.
// - Eliminates Wave64->32 emulation, redundant WaveReadLaneFirst, legacy_mul NaN/zero select bloat,
//   and stale upper-16-bit packing artifacts while preserving exact f16 rounding and math.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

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
static const float INV_1023  = asfloat(0x3a802008u);
static const float INV_127   = asfloat(0x3c810204u);
static const float INV_3     = asfloat(0x3eaaaaabu);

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

float3 oct_decode(float ox, float oy) {
    float oz = 1.0f - abs(ox) - abs(oy);
    float t = saturate(-oz);
    ox += (ox >= 0.0f) ? -t : t;
    oy += (oy >= 0.0f) ? -t : t;
    float3 v = float3(ox, oy, oz);
    return v * rsqrt(dot(v, v));
}

float3 mul_mat34_pos(float4 r0, float4 r1, float4 r2, float3 v) {
    return float3(dot(r0.xyz, v) + r0.w, dot(r1.xyz, v) + r1.w, dot(r2.xyz, v) + r2.w);
}

float3 mul_mat34_dir(float4 r0, float4 r1, float4 r2, float3 v) {
    return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
}

float3 mul_world_dir(float3 c0, float3 c1, float3 c2, float3 v) {
    return c0 * v.x + c1 * v.y + c2 * v.z;
}

uint remap_bone(RawView raw_34_2752, uint v890, uint v969, uint bi) {
    uint k    = v969 + bi;
    uint bit  = 1u << (k & 15u);
    uint word = raw_load1(raw_34_2752, v890 + ((k >> 2u) & 1020u));
    uint lo   = word & 0xFFFFu;
    uint hi   = word >> 16u;
    uint rank = countbits(lo & (bit - 1u)) + hi + 1u;
    return (k & 0xFFFFF000u) | (((lo & bit) != 0u) ? rank : 0u);
}

void blend_bone_mats(
    RawView raw_34_160,
    uint base_idx,
    uint4 bi,
    float4 bw,
    out float4 r0,
    out float4 r1,
    out float4 r2
) {
    uint off0 = (base_idx + (bi.x & 4095u)) * 48u;
    r0 = asfloat(raw_load4(raw_34_160, off0))       * bw.x;
    r1 = asfloat(raw_load4(raw_34_160, off0 + 16u)) * bw.x;
    r2 = asfloat(raw_load4(raw_34_160, off0 + 32u)) * bw.x;
    if (bw.y != 0.0f) {
        uint off1 = (base_idx + (bi.y & 4095u)) * 48u;
        r0 += asfloat(raw_load4(raw_34_160, off1))       * bw.y;
        r1 += asfloat(raw_load4(raw_34_160, off1 + 16u)) * bw.y;
        r2 += asfloat(raw_load4(raw_34_160, off1 + 32u)) * bw.y;
        if (bw.z != 0.0f) {
            uint off2 = (base_idx + (bi.z & 4095u)) * 48u;
            r0 += asfloat(raw_load4(raw_34_160, off2))       * bw.z;
            r1 += asfloat(raw_load4(raw_34_160, off2 + 16u)) * bw.z;
            r2 += asfloat(raw_load4(raw_34_160, off2 + 32u)) * bw.z;
            if (bw.w != 0.0f) {
                uint off3 = (base_idx + (bi.w & 4095u)) * 48u;
                r0 += asfloat(raw_load4(raw_34_160, off3))       * bw.w;
                r1 += asfloat(raw_load4(raw_34_160, off3 + 16u)) * bw.w;
                r2 += asfloat(raw_load4(raw_34_160, off3 + 32u)) * bw.w;
            }
        }
    }
}

struct MeshOut {
    noperspective   float4 pos   : SV_Position;
    linear          float4 c0    : COLOR0;
    linear          float4 c1    : COLOR1;
    nointerpolation uint   c3    : COLOR3;
    nointerpolation uint   tc20  : TEXCOORD20;
    linear          float4 tc0   : TEXCOORD0;
    linear          float2 tc1   : TEXCOORD1;
    linear          float2 tc2   : TEXCOORD2;
    linear          float3 tc3   : TEXCOORD3;
    linear          float3 tc4   : TEXCOORD4;
    linear          float3 tc13  : TEXCOORD13;
    linear          float4 tc5   : TEXCOORD5;
    linear          float4 tc6   : TEXCOORD6;
    linear          float3 tc7   : TEXCOORD7;
    linear          float3 tc8   : TEXCOORD8;
    linear          float3 tc10  : TEXCOORD10;
    linear          float  tc22  : TEXCOORD22;
    linear          float4 tc19  : TEXCOORD19;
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
    RawView raw_8_64    = make_raw(table_entry(ud2_y, 64u));
    RawView raw_34_2848 = make_raw(table_entry(ud2_x, 2848u));
    RawView raw_8_0     = make_raw(table_entry(ud2_y, 0u));
    RawView raw_8_224   = make_raw(table_entry(ud2_y, 224u));
    RawView raw_34_2752 = make_raw(table_entry(ud2_x, 2752u));
    RawView raw_34_2560 = make_raw(table_entry(ud2_x, 2560u));
    RawView raw_8_256   = make_raw(table_entry(ud2_y, 256u));
    RawView raw_34_160  = make_raw(table_entry(ud2_x, 160u));
    RawView raw_8_96    = make_raw(table_entry(ud2_y, 96u));
    RawView cbv_8_288   = make_cbv(table_entry(ud2_y, 288u));
    RawView cbv_37_0    = make_cbv(table_entry(ud2_z, 0u));
    RawView raw_34_1536 = make_raw(table_entry(ud2_x, 1536u));
    RawView raw_8_192   = make_raw(table_entry(ud2_y, 192u));
    RawView raw_34_2720 = make_raw(table_entry(ud2_x, 2720u));

    uint v54    = raw_load1(raw_8_64, 20u);
    uint v87_hi = raw_load1(raw_34_2848, v54 * 48u + 36u) >> 16u;
    uint v94_hi = raw_load1(raw_34_2848, v54 * 48u + 4u)  >> 16u;

    uint4  r3_0   = vbuf.Load4(0u);
    uint   r3_16  = vbuf.Load(16u);
    uint3  r3_24  = vbuf.Load3(24u);
    uint4  r3_44  = vbuf.Load4(44u);
    uint   r3_60  = vbuf.Load(60u);
    uint4  r3_96  = vbuf.Load4(96u);
    float4 r3_112 = asfloat(vbuf.Load4(112u));

    uint  v890       = raw_load1(raw_8_0, 116u);
    uint2 v1042_1044 = raw_load2(raw_8_0, 48u);
    uint  v969       = (v890 == 0xFFFFFFFFu) ? 0u : raw_load1(raw_8_0, 84u);

    // Current world matrix (3x4 stored as 4 float3 columns at bytes 0, 16, 32, 48).
    float  wm_c0x  = asfloat(raw_load1(raw_8_224, 0u));
    float4 wm_row0 = asfloat(raw_load4(raw_8_224, 4u));
    float4 wm_row1 = asfloat(raw_load4(raw_8_224, 20u));
    float4 wm_row2 = asfloat(raw_load4(raw_8_224, 36u));
    float2 wm_row3 = asfloat(raw_load2(raw_8_224, 52u));
    float3 wm_c0   = float3(wm_c0x,    wm_row0.x, wm_row0.y);
    float3 wm_c1   = float3(wm_row0.w, wm_row1.x, wm_row1.y);
    float3 wm_c2   = float3(wm_row1.w, wm_row2.x, wm_row2.y);
    float3 wm_c3   = float3(wm_row2.w, wm_row3.x, wm_row3.y);

    // Previous world matrix (4x4 columns at bytes 64, 80, 96, 112).
    float4 pm_c0 = asfloat(raw_load4(raw_8_224, 64u));
    float4 pm_c1 = asfloat(raw_load4(raw_8_224, 80u));
    float4 pm_c2 = asfloat(raw_load4(raw_8_224, 96u));
    float4 pm_c3 = asfloat(raw_load4(raw_8_224, 112u));

    // Current & previous view-projection matrices (cbv_8_288).
    float4 vp_c0  = asfloat(cbv_load4(cbv_8_288, 352u));
    float4 vp_c1  = asfloat(cbv_load4(cbv_8_288, 368u));
    float4 vp_c2  = asfloat(cbv_load4(cbv_8_288, 384u));
    float4 vp_c3  = asfloat(cbv_load4(cbv_8_288, 400u));
    float4 pvp_c0 = asfloat(cbv_load4(cbv_8_288, 416u));
    float4 pvp_c1 = asfloat(cbv_load4(cbv_8_288, 432u));
    float4 pvp_c2 = asfloat(cbv_load4(cbv_8_288, 448u));
    float4 pvp_c3 = asfloat(cbv_load4(cbv_8_288, 464u));

    // UV transform vectors from cbv_37_0 + raw_34_1536 (group-uniform, hoisted once).
    uint4  c37_176 = cbv_load4(cbv_37_0, 176u);
    float3 uv_xf_z = asfloat(c37_176.yzw);
    float3 uv_a0 = float3(1.0f, 0.0f, 0.0f);
    float3 uv_a1 = float3(0.0f, 1.0f, 0.0f);
    if (!(uv_xf_z.x < 0.0f)) {
        uint uv_off = v94_hi * 96u + uint(uv_xf_z.x) * 12u;
        uv_a0 = asfloat(raw_load3(raw_34_1536, uv_off));
        uv_a1 = asfloat(raw_load3(raw_34_1536, uv_off + 48u));
    }

    uint   v2054    = raw_load1(raw_34_2560, v87_hi * 1580u + 944u);
    uint   v1829    = raw_load1(raw_8_256, 1024u);
    float2 motion_s = asfloat(raw_load2(raw_8_192, 68u));
    uint   v87_base = v87_hi * 1580u + 876u;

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
        uint c0_addr = min(attr_addr(r3_0.y, vidx), MAX_BYTE);
        float4 c0 = ((r3_0.y & 15u) == 6u) ? unpack_unorm8x4(vbuf.Load(c0_addr)) : asfloat(vbuf.Load4(c0_addr));
        float4 c1 = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_44.y, vidx), MAX_BYTE)));
        float3 c2 = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_44.z, vidx), MAX_BYTE))).xyz;

        // UVs 0..3.
        float2 uv0 = decode_uv(r3_0.w,  vidx, r3_112.w);
        float2 uv1 = decode_uv(r3_16,   vidx, r3_112.w);
        float2 uv2 = decode_uv(r3_44.w, vidx, r3_112.w);
        float2 uv3 = decode_uv(r3_60,   vidx, r3_112.w);

        // Normal + tangent frame.
        uint nt_packed = vbuf.Load(min(attr_addr(r3_0.z, vidx), MAX_BYTE));
        bool flip_bitangent = (nt_packed & 0x40000000u) != 0u;
        float flip_sign = flip_bitangent ? -1.0f : 1.0f;

        float3 local_n, local_t;
        if (int(nt_packed) < 0) {
            local_n = oct_decode(
                float(nt_packed & 1023u) * INV_1023 * 2.0f - 1.0f,
                float((nt_packed >> 10u) & 1023u) * INV_1023 * 2.0f - 1.0f
            );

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
            local_n = oct_decode(
                float(nt_packed & 255u) * INV_255 * 2.0f - 1.0f,
                float((nt_packed >> 8u) & 255u) * INV_255 * 2.0f - 1.0f
            );
            local_t = oct_decode(
                float((nt_packed >> 16u) & 127u) * INV_127 * 2.0f - 1.0f,
                float((nt_packed >> 23u) & 127u) * INV_127 * 2.0f - 1.0f
            );
        }

        // Secondary vector (groom / anisotropy) + 2-bit bitangent sign.
        uint w_packed = vbuf.Load(min(attr_addr(r3_44.x, vidx), MAX_BYTE));
        float3 local_s = float3(
            float(w_packed & 1023u),
            float((w_packed >> 10u) & 1023u),
            float((w_packed >> 20u) & 1023u)
        ) * INV_1023 * 2.0f - 1.0f;
        float w_sign = (float(w_packed >> 30u) * INV_3) * 2.0f - 1.0f;

        // 4-bone weights and indices.
        float4 bw = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_24.x, vidx), MAX_BYTE)));
        uint bi_addr = min(attr_addr(r3_24.z, vidx), MAX_BYTE);
        uint4 raw_bi;
        if ((r3_24.z & 15u) == 5u) {
            uint bp = vbuf.Load(bi_addr);
            raw_bi = uint4(bp & 255u, (bp >> 8u) & 255u, (bp >> 16u) & 255u, bp >> 24u);
        } else {
            uint2 bp = vbuf.Load2(bi_addr);
            raw_bi = uint4(bp.x & 0xFFFFu, bp.x >> 16u, bp.y & 0xFFFFu, bp.y >> 16u);
        }

        uint4 b_idx = raw_bi;
        if (v890 != 0xFFFFFFFFu) {
            b_idx = uint4(
                remap_bone(raw_34_2752, v890, v969, raw_bi.x),
                remap_bone(raw_34_2752, v890, v969, raw_bi.y),
                remap_bone(raw_34_2752, v890, v969, raw_bi.z),
                remap_bone(raw_34_2752, v890, v969, raw_bi.w)
            );
        }

        uint v1045 = uint(c0.w * 255.0f);
        uint v1081 = raw_load1(raw_34_2560, v87_base + ((v1045 >> 3u) & 536870908u));
        uint v1112 = raw_load1(raw_8_256, v1045 * 4u);

        uint v1217 = v1081 & (1u << (v1045 & 31u));
        uint v1225 = (v1112 < 256u) ? v1112 : 0u;
        uint v1216 = uint(c1.w * 255.0f);

        uint hi16_mask;
        if (v1217 == 0u) {
            uint m = (raw_load1(raw_8_96, v1216 * 16u + 12u) - 1u) & 0xFFu;
            hi16_mask = (m << 24u) | (m << 16u);
        } else {
            hi16_mask = 0xFFFF0000u;
        }
        uint color3_x = hi16_mask | (v1216 << 8u) | v1225;

        // Blended current & previous 4-bone transforms.
        float4 m0_r0, m0_r1, m0_r2;
        blend_bone_mats(raw_34_160, v1042_1044.x, b_idx, bw, m0_r0, m0_r1, m0_r2);

        float4 m1_r0, m1_r1, m1_r2;
        blend_bone_mats(raw_34_160, v1042_1044.y, b_idx, bw, m1_r0, m1_r1, m1_r2);

        float3 p0  = mul_mat34_pos(m0_r0, m0_r1, m0_r2, local_pos);
        float3 p1  = mul_mat34_pos(m1_r0, m1_r1, m1_r2, local_pos);
        float3 n_t = mul_mat34_dir(m0_r0, m0_r1, m0_r2, local_n);
        float3 t_t = mul_mat34_dir(m0_r0, m0_r1, m0_r2, local_t);
        float3 s_t = mul_mat34_dir(m0_r0, m0_r1, m0_r2, local_s);

        float3 b_t = cross(t_t, n_t) * flip_sign;
        float s_dot_t = dot(s_t, t_t);
        float s_dot_b = dot(s_t, b_t);

        half groom_angle;
        if (s_dot_t == 0.0f) {
            groom_angle = (s_dot_b < 0.0f) ? half(-0.5h) : half(0.5h);
        } else {
            float t = s_dot_b * rcp(s_dot_t);
            float a = abs(t);
            bool gt1 = a > 1.0f;
            float x  = gt1 ? rcp(a) : a;
            float x2 = x * x;
            float p  = mad(mad(mad(mad(asfloat(0x3caaae5fu), x2, asfloat(0xbdae5a36u)), x2, asfloat(0x3e3876e2u)), x2, asfloat(0xbea91d04u)), x2, asfloat(0x3f7ff738u));
            float ang = gt1 ? mad(-x, p, asfloat(0x3fc90fdbu)) : (x * p);
            if (!(t >= 0.0f)) ang = -ang;
            if (s_dot_t < 0.0f) {
                ang += (s_dot_b < 0.0f) ? asfloat(0xc0490fdbu) : asfloat(0x40490fdbu);
            }
            groom_angle = half(ang * asfloat(0x3ea2f983u));
        }

        // World-space position, normal, tangent, secondary vector, and their bitangents.
        float3 world_pos = mul_world_dir(wm_c0, wm_c1, wm_c2, p0) + wm_c3;
        float3 wn        = mul_world_dir(wm_c0, wm_c1, wm_c2, n_t);
        float3 wt        = mul_world_dir(wm_c0, wm_c1, wm_c2, t_t);
        float3 ws        = mul_world_dir(wm_c0, wm_c1, wm_c2, s_t);
        float3 wn_norm   = wn * rsqrt(dot(wn, wn));
        float3 wt_norm   = wt * rsqrt(dot(wt, wt));
        float3 ws_norm   = ws * rsqrt(dot(ws, ws));

        float3 wn_h = float3(half3(wn_norm));
        float3 wt_h = float3(half3(wt_norm));
        float3 ws_h = float3(half3(ws_norm));

        float3 wb      = cross(wt_h, wn_h) * flip_sign;
        float3 wb_norm = wb * rsqrt(dot(wb, wb));

        float3 ws_b      = cross(ws_h, wn_h) * w_sign;
        float3 ws_b_norm = ws_b * rsqrt(dot(ws_b, ws_b));

        // Current & previous clip-space positions.
        float4 clip_pos      = vp_c0 * world_pos.x + vp_c1 * world_pos.y + vp_c2 * world_pos.z + vp_c3;
        float4 prev_world    = pm_c0 * p1.x + pm_c1 * p1.y + pm_c2 * p1.z + pm_c3;
        float4 prev_clip     = pvp_c0 * prev_world.x + pvp_c1 * prev_world.y + pvp_c2 * prev_world.z + pvp_c3;
        float2 prev_clip_xy  = float2(prev_clip.x * 0.5f, prev_clip.y * -0.5f) * motion_s;

        // Color0 output selection.
        uint  v1892 = raw_load1(raw_34_2720, (v1829 + (v1225 & 0xFFu)) * 100u + 52u);
        float c0_w_mod = saturate(f16tof32(v1892 >> 16u) + saturate(local_n.z));
        float4 out_c0;
        if (v2054 == 1u)      out_c0 = c1;
        else if (v2054 == 2u) out_c0 = float4(c2, c0_w_mod);
        else if (v2054 == 0u) out_c0 = c0;
        else                  out_c0 = float4(c0.xyz, c0_w_mod);

        MeshOut v;
        v.pos  = clip_pos;
        v.c0   = float4(half4(out_c0));
        v.c1   = float4(float3(half3(c1.xyz)), 0.0f);
        v.c3   = color3_x;
        v.tc20 = 0u;
        v.tc0  = float4(
            uv_a0.x * uv0.x + uv_a0.y * uv0.y + uv_a0.z * uv_xf_z.y,
            uv_a1.x * uv0.x + uv_a1.y * uv0.y + uv_a1.z * uv_xf_z.z,
            uv_a0.x * uv1.x + uv_a0.y * uv1.y + uv_a0.z * uv_xf_z.y,
            uv_a1.x * uv1.x + uv_a1.y * uv1.y + uv_a1.z * uv_xf_z.z
        );
        v.tc1  = float2(
            uv_a0.x * uv2.x + uv_a0.y * uv2.y + uv_a0.z * uv_xf_z.y,
            uv_a1.x * uv2.x + uv_a1.y * uv2.y + uv_a1.z * uv_xf_z.z
        );
        v.tc2  = uv3;
        v.tc3  = float3(half3(world_pos));
        v.tc4  = float3(half3(wn_norm));
        v.tc13 = float3(half3(local_n));
        v.tc5  = float4(wt_h, float(half(flip_sign)));
        v.tc6  = float4(float3(half3(wb_norm)), float(groom_angle));
        v.tc7  = ws_h;
        v.tc8  = float3(half3(ws_b_norm));
        v.tc10 = local_pos;
        v.tc22 = 0.0f;
        v.tc19 = float4(prev_clip_xy, prev_clip.zw);
        verts[tid] = v;
    }
}
