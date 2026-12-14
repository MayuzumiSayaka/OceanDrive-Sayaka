// ba9865c71b8d1947, mesh (4-bone current/previous skinned with strand warp/twist, paired with pixel shader a6e15c9b7799fbf5).
// Exact native SM 6.6 HLSL mesh shader replacement:
// - True dynamic SetMeshOutputCounts(numVerts, numPrims) with early return on empty/invalid meshlets,
//   eliminating hardcoded (128, 128) output counts and dummy (0,0,0) primitive emissions.
// - Hoists all group-uniform t252/t253/CBV/RawView lookups, instance transforms, and bone overrides once
//   before diverging on tid < numPrims / tid < numVerts.
// - Eliminates Wave64->32 emulation, redundant WaveReadLaneFirst, legacy_mul boilerplate,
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
static const float INV_1023  = asfloat(0x3a802008u);
static const float INV_127   = asfloat(0x3c810204u);
static const float INV_3     = asfloat(0x3eaaaaabu);
static const float INV_PI    = asfloat(0x3ea2f983u);
static const float TWO_PI    = asfloat(0x40c90fdbu);
static const float INV_2PI   = asfloat(0x3e22f983u);
static const float HALF_PI   = asfloat(0x3fc90fdbu);
static const float PI_F      = asfloat(0x40490fdbu);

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

uint remap_bone(RawView raw_34_2752, uint v891, uint v829, uint bi) {
    uint k    = v829 + bi;
    uint bit  = 1u << (k & 15u);
    uint word = raw_load1(raw_34_2752, v891 + ((k >> 2u) & 1020u));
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

float  round_f16(float  x) { return f16tof32(f32tof16(x)); }
float2 round_f16(float2 x) { return f16tof32(f32tof16(x)); }
float3 round_f16(float3 x) { return f16tof32(f32tof16(x)); }
float4 round_f16(float4 x) { return f16tof32(f32tof16(x)); }

struct MeshOut {
    noperspective   float4 pos  : SV_Position;
    linear          float4 c0   : COLOR0;
    linear          float4 c1   : COLOR1;
    nointerpolation uint   c3   : COLOR3;
    nointerpolation uint   tc20 : TEXCOORD20;
    linear          float4 tc0  : TEXCOORD0;
    linear          float2 tc1  : TEXCOORD1;
    linear          float2 tc2  : TEXCOORD2;
    linear          float3 tc3  : TEXCOORD3;
    linear          float3 tc4  : TEXCOORD4;
    linear          float3 tc13 : TEXCOORD13;
    linear          float4 tc5  : TEXCOORD5;
    linear          float4 tc6  : TEXCOORD6;
    linear          float3 tc7  : TEXCOORD7;
    linear          float3 tc8  : TEXCOORD8;
    linear          float3 tc10 : TEXCOORD10;
    linear          float3 tc11 : TEXCOORD11;
    linear          float3 tc12 : TEXCOORD12;
    linear          float4 tc19 : TEXCOORD19;
    nointerpolation float4 tc23 : TEXCOORD23;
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

    RawView raw_8_32 = make_raw(table_entry(ud2_y, 32u));
    uint2 hdr01 = raw_load2(raw_8_32, 0u);
    uint  hdr0  = hdr01.x;
    uint  hdr1  = hdr01.y;

    RawView raw_34_2848 = make_raw(table_entry(ud2_x, 2848u));
    RawView raw_8_192   = make_raw(table_entry(ud2_y, 192u));
    uint    v54         = raw_load1(raw_8_192, 20u);
    uint    w83         = raw_load1(raw_34_2848, v54 * 48u + 36u);
    uint    meshlets_per_inst = w83 & 0xFFFFu;
    uint    v87_hi            = w83 >> 16u;

    uint meshlet_idx;
    uint inst_idx;
    if ((ud3_y & 0x10000000u) != 0u) {
        Buffer<float4> meshlet_buf = ResourceDescriptorHeap[min(ud3_y & 1023u, VIEW_TITLE_LIMIT)];
        uint buf_idx = min(((ud3_y >> 6u) & 0x1FFFF0u) + gid, MAX_ELEMENT);
        uint m_word  = asuint(meshlet_buf[buf_idx].x);
        meshlet_idx  = m_word & 0xFFFFu;
        inst_idx     = m_word >> 16u;
    } else {
        inst_idx    = gid / meshlets_per_inst;
        meshlet_idx = gid % meshlets_per_inst;
    }

    uint  meshlet_base = meshlet_idx << 4u;
    uint2 m_info01     = raw_load2(raw_8_32, meshlet_base + 12u);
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
        uint packed = raw_load1(raw_8_32, prim_byte_off);
        uint i0 = packed & 0x7Fu;
        uint i1 = (packed >> 7u) & 0x7Fu;
        uint i2 = (packed >> 14u) & 0x7Fu;
        bool oob = (i0 >= numVerts) || (i1 >= numVerts) || (i2 >= numVerts);
        tris[tid] = oob ? uint3(0u, 0u, 0u) : uint3(i0, i1, i2);
    }

    // Hoist all remaining group-uniform table views and constants before diverging on tid < numVerts.
    RawView raw_8_0     = make_raw(table_entry(ud2_y, 0u));
    RawView raw_8_64    = make_raw(table_entry(ud2_y, 64u));
    RawView raw_8_96    = make_raw(table_entry(ud2_y, 96u));
    RawView raw_8_128   = make_raw(table_entry(ud2_y, 128u));
    RawView raw_8_224   = make_raw(table_entry(ud2_y, 224u));
    RawView raw_8_256   = make_raw(table_entry(ud2_y, 256u));
    RawView raw_8_288   = make_raw(table_entry(ud2_y, 288u));
    RawView raw_8_352   = make_raw(table_entry(ud2_y, 352u));
    RawView raw_8_384   = make_raw(table_entry(ud2_y, 384u));
    RawView cbv_8_416   = make_cbv(table_entry(ud2_y, 416u));
    RawView raw_34_160  = make_raw(table_entry(ud2_x, 160u));
    RawView raw_34_2560 = make_raw(table_entry(ud2_x, 2560u));
    RawView raw_34_2752 = make_raw(table_entry(ud2_x, 2752u));
    RawView cbv_37_0    = make_cbv(table_entry(ud2_z, 0u));

    uint  v829       = raw_load1(raw_8_0, 84u);
    uint  v891       = raw_load1(raw_8_0, 116u);
    uint2 bone_bases = raw_load2(raw_8_0, 48u);
    uint  cur_ov     = raw_load1(raw_8_288, inst_idx * 4u);
    uint  prev_ov    = raw_load1(raw_8_64,  inst_idx * 4u);
    uint  cur_bbase  = (cur_ov  == 0xFFFFFFFFu) ? bone_bases.x : cur_ov;
    uint  prev_bbase = (prev_ov == 0xFFFFFFFFu) ? bone_bases.y : prev_ov;

    // Tile-relative camera origin + view-projection matrices (cbv_8_416).
    float3 cam_rel_p = asfloat(cbv_load4(cbv_8_416, 192u).xyz);
    uint4  c208      = cbv_load4(cbv_8_416, 208u);
    float3 cam_off   = asfloat(c208.xyz);
    int    cam_tx    = int(c208.w << 16u) >> 16;
    int    cam_ty    = int(c208.w) >> 16;

    float4 vp_c0  = asfloat(cbv_load4(cbv_8_416, 352u));
    float4 vp_c1  = asfloat(cbv_load4(cbv_8_416, 368u));
    float4 vp_c2  = asfloat(cbv_load4(cbv_8_416, 384u));
    float4 vp_c3  = asfloat(cbv_load4(cbv_8_416, 400u));
    float4 pvp_c0 = asfloat(cbv_load4(cbv_8_416, 416u));
    float4 pvp_c1 = asfloat(cbv_load4(cbv_8_416, 432u));
    float4 pvp_c2 = asfloat(cbv_load4(cbv_8_416, 448u));
    float4 pvp_c3 = asfloat(cbv_load4(cbv_8_416, 464u));

    // Current & previous instance world transforms (raw_8_224 at inst_idx * 128).
    uint   w_off   = inst_idx * 128u;
    float4 w_q0    = asfloat(raw_load4(raw_8_224, w_off));
    float4 w_q1    = asfloat(raw_load4(raw_8_224, w_off + 16u));
    float4 w_q2    = asfloat(raw_load4(raw_8_224, w_off + 32u));
    float4 p_q0    = asfloat(raw_load4(raw_8_224, w_off + 48u));
    float4 pq_64   = asfloat(raw_load4(raw_8_224, w_off + 64u));
    float4 pq_80   = asfloat(raw_load4(raw_8_224, w_off + 80u));
    float  w_extra = asfloat(raw_load1(raw_8_224, w_off + 96u));

    float wm_tx = trunc(w_q0.w * 0.03125f);
    float wm_ty = trunc(w_q1.w * 0.03125f);
    float3 wm_c0 = w_q0.xyz;
    float3 wm_c1 = w_q1.xyz;
    float3 wm_c2 = w_q2.xyz;
    float3 wm_c3 = float3(
        mad(32.0f, wm_tx - float(cam_tx), mad(-32.0f, wm_tx, w_q0.w) - cam_off.x),
        mad(32.0f, wm_ty - float(cam_ty), mad(-32.0f, wm_ty, w_q1.w) - cam_off.y),
        w_q2.w - cam_off.z
    );

    float pm_tx = trunc(p_q0.w * 0.03125f);
    float pm_ty = trunc(pq_64.w * 0.03125f);
    float3 pm_c0 = p_q0.xyz;
    float3 pm_c1 = pq_64.xyz;
    float3 pm_c2 = pq_80.xyz;
    float3 pm_c3 = float3(
        mad(32.0f, pm_tx - float(cam_tx), mad(-32.0f, pm_tx, p_q0.w) - cam_off.x),
        mad(32.0f, pm_ty - float(cam_ty), mad(-32.0f, pm_ty, pq_64.w) - cam_off.y),
        pq_80.w - cam_off.z
    );

    // Instance strand / collider parameters (raw_8_128 at inst_idx * 112).
    uint   s_off  = inst_idx * 112u;
    float4 s_r0   = asfloat(raw_load4(raw_8_128, s_off));
    float4 s_r16  = asfloat(raw_load4(raw_8_128, s_off + 16u));
    float4 s_r32  = asfloat(raw_load4(raw_8_128, s_off + 32u));
    float4 s_r48  = asfloat(raw_load4(raw_8_128, s_off + 48u));
    float4 s_r64  = asfloat(raw_load4(raw_8_128, s_off + 64u));
    float4 s_r80  = asfloat(raw_load4(raw_8_128, s_off + 80u));
    float3 s_r96  = asfloat(raw_load3(raw_8_128, s_off + 96u));

    float  twist_angle  = asfloat(raw_load1(raw_8_352, inst_idx * 4u));
    float2 motion_s     = asfloat(raw_load2(raw_8_256, 68u));
    float  cbv37_160_y  = asfloat(cbv_load4(cbv_37_0, 160u).y);
    uint   w96_12       = raw_load1(raw_8_96, 12u);
    float  groom_scale  = float((w96_12 >> 8u) & 255u) * INV_255;

    uint   m_base_off   = v87_hi * 1580u;
    float3 v572         = asfloat(raw_load3(raw_34_2560, m_base_off + 572u));
    float  v656         = asfloat(raw_load1(raw_34_2560, m_base_off + 656u));
    uint   color_sel    = raw_load1(raw_34_2560, m_base_off + 944u);

    uint4  r3_0   = vbuf.Load4(0u);
    uint   r3_16  = vbuf.Load(16u);
    uint3  r3_24  = vbuf.Load3(24u);
    uint4  r3_44  = vbuf.Load4(44u);
    uint   r3_60  = vbuf.Load(60u);
    uint4  r3_96  = vbuf.Load4(96u);
    float4 r3_112 = asfloat(vbuf.Load4(112u));

    if (tid < numVerts) {
        uint vert_base_idx   = ((m_info0 << 2u) & 0x10000u) | (m_info1 & 0xFFFFu);
        uint vert_stream_off = stream_base + (hdr1 << 2u) + (vert_base_idx << 1u) + (tid << 1u);
        uint vidx_word       = raw_load1(raw_8_32, vert_stream_off & 0x7FFFFFFCu);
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
        float4 c1      = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_44.y, vidx), MAX_BYTE)));
        float4 c2      = unpack_unorm8x4(vbuf.Load(min(attr_addr(r3_44.z, vidx), MAX_BYTE)));

        // UVs 0..3.
        float2 uv0 = decode_uv(r3_0.w,  vidx, r3_112.w);
        float2 uv1 = decode_uv(r3_16,   vidx, r3_112.w);
        float2 uv2 = decode_uv(r3_44.w, vidx, r3_112.w);
        float2 uv3 = decode_uv(r3_60,   vidx, r3_112.w);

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

        // Secondary vector (w_packed).
        uint   w_packed = vbuf.Load(min(attr_addr(r3_44.x, vidx), MAX_BYTE));
        float3 local_s  = float3(
            float(w_packed & 1023u),
            float((w_packed >> 10u) & 1023u),
            float((w_packed >> 20u) & 1023u)
        ) * INV_1023 * 2.0f - 1.0f;
        float w_sign = (float(w_packed >> 30u) * INV_3) * 2.0f - 1.0f;

        // 4-bone weights and indices (remap if v891 != 0xFFFFFFFF).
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
        if (v891 != 0xFFFFFFFFu) {
            b_idx = uint4(
                remap_bone(raw_34_2752, v891, v829, raw_bi.x),
                remap_bone(raw_34_2752, v891, v829, raw_bi.y),
                remap_bone(raw_34_2752, v891, v829, raw_bi.z),
                remap_bone(raw_34_2752, v891, v829, raw_bi.w)
            );
        }

        // Current & previous bone matrices.
        float4 m0_0, m0_1, m0_2;
        blend_bone_mats(raw_34_160, cur_bbase,  b_idx, bw, m0_0, m0_1, m0_2);
        float4 m1_0, m1_1, m1_2;
        blend_bone_mats(raw_34_160, prev_bbase, b_idx, bw, m1_0, m1_1, m1_2);

        // Skinned rest position & tangent frame (current frame).
        float3 sk_pos = float3(
            dot(m0_0.xyz, local_pos) + m0_0.w,
            dot(m0_1.xyz, local_pos) + m0_1.w,
            dot(m0_2.xyz, local_pos) + m0_2.w
        );
        float3 sk_n = float3(dot(m0_0.xyz, local_n), dot(m0_1.xyz, local_n), dot(m0_2.xyz, local_n));
        float3 sk_t = float3(dot(m0_0.xyz, local_t), dot(m0_1.xyz, local_t), dot(m0_2.xyz, local_t));
        float3 sk_s = float3(dot(m0_0.xyz, local_s), dot(m0_1.xyz, local_s), dot(m0_2.xyz, local_s));
        float3 sk_b = cross(sk_t, sk_n) * flip_sign;

        // World position of unwarped vertex (for collider / strand check).
        float3 wpos_base = wm_c0 * sk_pos.x + wm_c1 * sk_pos.y + wm_c2 * sk_pos.z + wm_c3;

        uint c0_w_u = uint(c0.w * 255.0f);
        uint c1_w_u = uint(c1.w * 255.0f);
        uint tc3_raw = raw_load1(raw_8_384, c0_w_u * 4u);
        uint c3_val  = (c1_w_u << 8u) | ((tc3_raw < 256u) ? tc3_raw : 0u);

        // Strand / capsule warp.
        float3 warp_p       = float3(0.0f, 0.0f, 0.0f);
        float  strand_blend = 0.0f;
        float3 strand_dir   = float3(0.0f, 0.0f, 1.0f);

        if (!(v572.y - v572.x <= 0.0f)) {
            float3 n16_f16   = round_f16(local_n);
            float  w_thick   = saturate((c0.z + asfloat(0xbf52d0e5u)) * asfloat(0x40b5559bu));
            float  w_ramp    = saturate((v656 - v572.x) / (v572.y - v572.x));
            float  disp_amp  = w_thick * w_ramp * v572.z;
            float  scale2020 = mad(c1.y * (s_r80.z + s_r80.w), cbv37_160_y - 1.0f, 1.0f);
            float3 d_base    = mad(n16_f16 * disp_amp, groom_scale, local_pos) * scale2020;

            float len2 = d_base.y * d_base.y + d_base.z * d_base.z;
            float sqrt_est = asfloat(532487669 + (asint(len2) >> 1));
            if ((s_r80.x > sqrt_est) || (len2 == 0.0f)) {
                float inv_r16w = rcp(s_r16.w);
                float h_ratio  = s_r16.y * inv_r16w - s_r32.y * inv_r16w;
                float d_radial = h_ratio - sqrt_est;

                float3 cam_delta = wpos_base - cam_rel_p;
                float  dot48     = dot(s_r48.xyz, cam_delta);
                float  dot64     = dot(s_r64.xyz, cam_delta);

                float  t_min = s_r32.x - dot48;
                float  proj  = max(0.0f, t_min) * ((d_radial < 0.0f) ? 0.0f : 1.0f);
                float  t_end = min(0.0f, s_r64.w - dot64);
                float  sw    = s_r0.w * saturate(proj * rcp(s_r0.x));

                warp_p.x = d_base.x * (1.0f + sw);
                if (t_min >= 0.0f) {
                    float h_bot = h_ratio - s_r32.w * inv_r16w;
                    float u1    = saturate((sqrt_est - h_bot) * rcp(s_r16.y * inv_r16w - h_bot));
                    float sm1   = u1 * u1 * (3.0f - 2.0f * u1);
                    float f1    = saturate(mad(s_r48.w - dot48 - t_min, sm1, t_min));

                    float u2    = saturate(sw * rcp(s_r16.z - s_r32.y));
                    float sm2   = u2 * u2 * (3.0f - 2.0f * u2);
                    float blend = f1 * mad(asfloat(0x3f333334u), s_r32.z * sm2, 0.5f);

                    strand_blend = sw;
                    strand_dir   = s_r48.xyz;

                    float py = mad(s_r0.y, blend, d_base.y);
                    float pz = mad(s_r0.z, blend, d_base.z);
                    warp_p.y = py * (1.0f + t_end);
                    warp_p.z = pz * (1.0f + t_end);
                } else {
                    warp_p.y = d_base.y * (1.0f + t_end);
                    warp_p.z = d_base.z * (1.0f + t_end);
                }
            } else {
                warp_p = d_base;
            }
        }

        // Optional twist of previous-frame local coordinates.
        float3 prev_warp_p = warp_p;
        if (twist_angle != 0.0f) {
            float turns = twist_angle * INV_2PI;
            turns -= trunc(turns);
            float r_turns = (turns == 0.0f) ? turns : (turns - round(turns));
            float rad     = r_turns * TWO_PI;
            float sn      = (abs(r_turns) == 0.50f) ? 0.0f : sin(rad);
            float cs      = (abs(r_turns) == 0.25f) ? 0.0f : cos(rad);
            prev_warp_p.y = cs * warp_p.y + sn * warp_p.z;
            prev_warp_p.z = cs * warp_p.z - sn * warp_p.y;
        }

        // Skin warped local position with current (m0) and previous (m1) bone matrices, then world transform.
        float3 cur_sk_p = float3(
            dot(m0_0.xyz, warp_p) + m0_0.w,
            dot(m0_1.xyz, warp_p) + m0_1.w,
            dot(m0_2.xyz, warp_p) + m0_2.w
        );
        float3 prev_sk_p = float3(
            dot(m1_0.xyz, prev_warp_p) + m1_0.w,
            dot(m1_1.xyz, prev_warp_p) + m1_1.w,
            dot(m1_2.xyz, prev_warp_p) + m1_2.w
        );

        float3 cur_world  = wm_c0 * cur_sk_p.x  + wm_c1 * cur_sk_p.y  + wm_c2 * cur_sk_p.z  + wm_c3;
        float3 prev_world = pm_c0 * prev_sk_p.x + pm_c1 * prev_sk_p.y + pm_c2 * prev_sk_p.z + pm_c3;

        float4 clip_pos  = vp_c0  * cur_world.x  + vp_c1  * cur_world.y  + vp_c2  * cur_world.z  + vp_c3;
        float4 prev_clip = pvp_c0 * prev_world.x + pvp_c1 * prev_world.y + pvp_c2 * prev_world.z + pvp_c3;

        // World normal/tangent/secondary basis (unblended vs strand-blended normal).
        float3 wn_raw  = wm_c0 * sk_n.x + wm_c1 * sk_n.y + wm_c2 * sk_n.z;
        float3 wt_raw  = wm_c0 * sk_t.x + wm_c1 * sk_t.y + wm_c2 * sk_t.z;
        float3 ws_raw  = wm_c0 * sk_s.x + wm_c1 * sk_s.y + wm_c2 * sk_s.z;

        float3 wn_base = normalize(wn_raw);
        float3 wn_norm = normalize(lerp(wn_base, strand_dir, strand_blend));
        float3 wt_norm = normalize(wt_raw);
        float3 ws_norm = normalize(ws_raw);

        float3 wn_f16 = round_f16(wn_norm);
        float3 wt_f16 = round_f16(wt_norm);
        float3 ws_f16 = round_f16(ws_norm);

        float3 wb_norm   = normalize(cross(wt_f16, wn_f16) * flip_sign);
        float3 ws_b_norm = normalize(cross(ws_f16, wn_f16) * w_sign);

        // Anisotropy angle (atan2(dot(sk_s, sk_b), dot(sk_s, sk_t)) / pi).
        float sx = dot(sk_s, sk_t);
        float sy = dot(sk_s, sk_b);
        float aniso_norm = (sx == 0.0f) ? ((sy < 0.0f) ? -0.5f : 0.5f) : (atan2(sy, sx) * INV_PI);

        float4 c0_out = (color_sel == 0u) ? c0 : ((color_sel == 1u) ? c1 : float4(c2.xyz, c2.y));

        MeshOut vout;
        vout.pos  = clip_pos;
        vout.c0   = round_f16(c0_out);
        vout.c1   = round_f16(float4(c1.xyz, c2.z));
        vout.c3   = c3_val;
        vout.tc20 = 0u;
        vout.tc0  = float4(uv0, uv1);
        vout.tc1  = uv2;
        vout.tc2  = uv3;
        vout.tc3  = round_f16(cur_world);
        vout.tc4  = round_f16(wn_norm);
        vout.tc13 = round_f16(local_n);
        vout.tc5  = round_f16(float4(wt_norm, flip_sign));
        vout.tc6  = round_f16(float4(wb_norm, aniso_norm));
        vout.tc7  = round_f16(ws_norm);
        vout.tc8  = round_f16(ws_b_norm);
        vout.tc10 = local_pos;
        vout.tc11 = s_r96 * cur_world;
        vout.tc12 = normalize(sk_n);
        vout.tc19 = float4(prev_clip.x * 0.5f * motion_s.x, prev_clip.y * -0.5f * motion_s.y, prev_clip.zw);
        vout.tc23 = float4(w_extra, float(inst_idx), s_r80.w, s_r80.y);
        verts[tid] = vout;
    }
}
