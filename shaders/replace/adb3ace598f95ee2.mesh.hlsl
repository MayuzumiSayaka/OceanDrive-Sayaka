// adb3ace598f95ee2, mesh (paired with pixel shader 84fa3f0e36ec63f4).
// Exact native SM 6.6 HLSL mesh shader replacement:
// - True dynamic SetMeshOutputCounts(numVerts, numPrims) with early return on empty/invalid meshlets,
//   eliminating hardcoded (128, 128) output counts and dummy (0,0,0) primitive emissions.
// - Hoists all group-uniform t252/t253/CBV/RawView lookups and uniform buffer loads once before diverging
//   on tid < numPrims / tid < numVerts.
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

static const float INV_32767 = asfloat(0x38000100u);
static const float INV_1023  = asfloat(0x3a802008u);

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
uint4 raw_load4(RawView v, uint off) { return v.buf.Load4(raw_addr(v.base, off)); }

uint attr_addr(uint desc, uint vidx) {
    uint stride = (desc >> 3u) & 60u;
    uint base   = (desc >> 7u) & 33554428u;
    return base + stride * vidx;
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

struct MeshOut {
    noperspective float4 pos  : SV_Position;
    linear        float4 clip : SV_ClipDistance0;
    linear        float2 tc0  : TEXCOORD0;
    linear        float3 tc3  : TEXCOORD3;
    linear        float3 tc4  : TEXCOORD4;
    linear        float4 tc8  : TEXCOORD8;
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
    uint ud2_y = ud[2].y;
    uint ud3_y = ud[3].y;

    RawView raw_8_64 = make_raw(table_entry(ud2_y, 64u));
    uint2 hdr01 = raw_load2(raw_8_64, 0u);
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
    uint2 m_info01     = raw_load2(raw_8_64, meshlet_base + 12u);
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
        uint packed = raw_load1(raw_8_64, prim_byte_off);
        uint i0 = packed & 0x7Fu;
        uint i1 = (packed >> 7u) & 0x7Fu;
        uint i2 = (packed >> 14u) & 0x7Fu;
        bool oob = (i0 >= numVerts) || (i1 >= numVerts) || (i2 >= numVerts);
        tris[tid] = oob ? uint3(0u, 0u, 0u) : uint3(i0, i1, i2);
    }

    // Hoist all remaining group-uniform table views and constants before diverging on tid < numVerts.
    RawView raw_8_96  = make_raw(table_entry(ud2_y, 96u));
    RawView raw_8_128 = make_raw(table_entry(ud2_y, 128u));
    RawView cbv_8_160 = make_cbv(table_entry(ud2_y, 160u));
    RawView cbv_8_192 = make_cbv(table_entry(ud2_y, 192u));

    uint   r3_0x  = vbuf.Load(0u);
    uint2  r3_8   = vbuf.Load2(8u);
    uint4  r3_96  = vbuf.Load4(96u);
    float4 r3_112 = asfloat(vbuf.Load4(112u));

    // Current world matrix (3x4 stored as 4 float3 columns at bytes 0, 16, 32, 48).
    float  wm_c0x  = asfloat(raw_load1(raw_8_128, 0u));
    float4 wm_row0 = asfloat(raw_load4(raw_8_128, 4u));
    float4 wm_row1 = asfloat(raw_load4(raw_8_128, 20u));
    float4 wm_row2 = asfloat(raw_load4(raw_8_128, 36u));
    float2 wm_row3 = asfloat(raw_load2(raw_8_128, 52u));
    float3 wm_c0   = float3(wm_c0x,    wm_row0.x, wm_row0.y);
    float3 wm_c1   = float3(wm_row0.w, wm_row1.x, wm_row1.y);
    float3 wm_c2   = float3(wm_row1.w, wm_row2.x, wm_row2.y);
    float3 wm_c3   = float3(wm_row2.w, wm_row3.x, wm_row3.y);

    // Previous world matrix (3x4 stored as 4 float3 columns at bytes 64, 80, 96, 112).
    float  pm_c0x  = asfloat(raw_load1(raw_8_128, 64u));
    float4 pm_row0 = asfloat(raw_load4(raw_8_128, 68u));
    float4 pm_row1 = asfloat(raw_load4(raw_8_128, 84u));
    float4 pm_row2 = asfloat(raw_load4(raw_8_128, 100u));
    float2 pm_row3 = asfloat(raw_load2(raw_8_128, 116u));
    float3 pm_c0   = float3(pm_c0x,    pm_row0.x, pm_row0.y);
    float3 pm_c1   = float3(pm_row0.w, pm_row1.x, pm_row1.y);
    float3 pm_c2   = float3(pm_row1.w, pm_row2.x, pm_row2.y);
    float3 pm_c3   = float3(pm_row2.w, pm_row3.x, pm_row3.y);

    // Current & previous view-projection matrices (cbv_8_160).
    float4 vp_c0  = asfloat(cbv_load4(cbv_8_160, 352u));
    float4 vp_c1  = asfloat(cbv_load4(cbv_8_160, 368u));
    float4 vp_c2  = asfloat(cbv_load4(cbv_8_160, 384u));
    float4 vp_c3  = asfloat(cbv_load4(cbv_8_160, 400u));
    float4 pvp_c0 = asfloat(cbv_load4(cbv_8_160, 416u));
    float4 pvp_c1 = asfloat(cbv_load4(cbv_8_160, 432u));
    float4 pvp_c2 = asfloat(cbv_load4(cbv_8_160, 448u));
    float4 pvp_c3 = asfloat(cbv_load4(cbv_8_160, 464u));

    float4 clip_plane = asfloat(cbv_load4(cbv_8_192, 0u));
    float2 motion_s   = asfloat(raw_load2(raw_8_96, 68u));

    if (tid < numVerts) {
        uint vert_base_idx   = ((m_info0 << 2u) & 0x10000u) | (m_info1 & 0xFFFFu);
        uint vert_stream_off = stream_base + (hdr1 << 2u) + (vert_base_idx << 1u) + (tid << 1u);
        uint vidx_word       = raw_load1(raw_8_64, vert_stream_off & 0x7FFFFFFCu);
        uint vidx            = ((vert_stream_off & 2u) != 0u) ? (vidx_word >> 16u) : (vidx_word & 0xFFFFu);

        // Packed 24-24-16 position + swizzle.
        uint2 p_raw = vbuf.Load2(min(attr_addr(r3_0x, vidx), MAX_BYTE));
        uint  px_u  = p_raw.x >> 8u;
        uint  py_u  = (p_raw.x & 255u) | ((p_raw.y & 65535u) << 8u);
        uint  pz_u  = p_raw.y >> 16u;
        float3 p_scaled = float3(float(px_u), float(py_u), float(pz_u)) * r3_112.xyz + asfloat(r3_96.xyz);
        float3 local_pos;
        if (r3_96.w == 0u)      local_pos = p_scaled.zyx;
        else if (r3_96.w == 1u) local_pos = p_scaled.yzx;
        else                    local_pos = p_scaled.xyz;

        // Secondary vector (packed 10-10-10).
        uint w_packed = vbuf.Load(min(attr_addr(r3_8.x, vidx), MAX_BYTE));
        float3 local_s = float3(
            float(w_packed & 1023u),
            float((w_packed >> 10u) & 1023u),
            float((w_packed >> 20u) & 1023u)
        ) * INV_1023 * 2.0f - 1.0f;

        float2 uv0 = decode_uv(r3_8.y, vidx, r3_112.w);

        float3 world_pos = wm_c0 * local_pos.x + wm_c1 * local_pos.y + wm_c2 * local_pos.z + wm_c3;
        float3 world_s   = wm_c0 * local_s.x   + wm_c1 * local_s.y   + wm_c2 * local_s.z;

        float4 clip_pos     = vp_c0 * world_pos.x + vp_c1 * world_pos.y + vp_c2 * world_pos.z + vp_c3;
        float3 prev_world   = pm_c0 * local_pos.x + pm_c1 * local_pos.y + pm_c2 * local_pos.z + pm_c3;
        float4 prev_clip    = pvp_c0 * prev_world.x + pvp_c1 * prev_world.y + pvp_c2 * prev_world.z + pvp_c3;
        float2 prev_clip_xy = float2(prev_clip.x * 0.5f, prev_clip.y * -0.5f) * motion_s;

        MeshOut v;
        v.pos  = clip_pos;
        v.clip = float4(dot(clip_plane, clip_pos), 0.0f, 0.0f, 0.0f);
        v.tc0  = uv0;
        v.tc3  = world_pos;
        v.tc4  = world_s;
        v.tc8  = float4(prev_clip_xy, prev_clip.zw);
        verts[tid] = v;
    }
}
