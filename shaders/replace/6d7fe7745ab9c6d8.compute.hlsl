// 6d7fe7745ab9c6d8, compute: RaytraceVBuffer_RayBinning_ShaderBinning_Mixed_WithFar, the V-buffer of
// traced hits (instance, primitive, barycentrics, record index) that the per-material shading reads.
//
// The layer's translation of the console program (its DXIL decompiled), with its
// bindings restored as the translation makes them (README "Bindings": heap views through
// ResourceDescriptorHeap typed as the translation's handles, at the slots the translation reads
// from the table lists, t252 space1; user data b0 space0 20 dwords, [WaveSize(32)]
// [numthreads(32, 1, 1)]) and these changes, each marked where it is:
// - the seven walks of the console's ray-tracing structure (sites 1-7) are host ray queries of structure views 0-2,
//   t248-t250 space1 (6d7fe7745ab9c6d8.compute.views). Each site's non-opaque candidates run the
//   console's candidate body (alpha test, records, counter) as it stands inside the Proceed() loop
//   and commit where its decision J does; opaque candidates commit as the walk's opaque path does.
//   The root loads before them (header +48) are the constant 1; the walks' group-shared stack is
//   not declared;
// - in those bodies the console's waterfall loops over the wave's textures (the alpha test's
//   texture size reads) are one read of the lane's own texture, its heap index marked
//   NonUniformResourceIndex;
// - the structure reads in the bodies and after each site's exit are the candidate's or the
//   committed hit's fields: instance +48 InstanceID, +52 contribution, +60 base 0,
//   +0..+47 ObjectToWorld3x4, +112 InstanceIndex; triangle +48 GeometryIndex << 8, +52/+56
//   PrimitiveIndex. The pointers the code after an exit tests are 1 (a triangle in an instance)
//   on a hit, 0 on a miss;
// - the hit triangle's vertex reads, whose geometric normal the facing test takes (console
//   0x9B4C-0x9B60), are the layer's copy of the committed hit's triangle (.views "positions"): in
//   each of the four position blocks (site 1, site 3, the blocks sites 2 and 5 and sites 4 and 6
//   share) the branch is taken when the committed hit's instance has a copy that holds its
//   (geometry, primitive), and the console's three loads, at 12 x slot with the order byte 0x09
//   (slot s holds vertex s), are the copy's vertices: the load through the order byte's bits 3:2
//   vertex 2, bits 1:0 vertex 1, the third slot term vertex 0, in the order of the triangle's
//   indices. The frame stays identity; the normal, the instance transform, the front sign and the
//   facing test are the title's code. It also counts lanes (u252, from byte 34000; README "Ray
//   tracing");
// - each body's UV buffer is read through the lane's own record +16, not the first active lane's,
//   as the conversion made it (Not established, below);
// - each query's candidate loop stops where the title's walk stops: a pass count from 0, one a
//   candidate, tested before the candidate's body against the walk's cap _1013 (cb +0x1AC, the
//   console's s67 at 0x660) with the walk's own comparison. At the cap the query ends (Abort())
//   with its committed state as it stands, and the code after the exit gets what the walk leaves:
//   - sites 1, 3 and 7 (0xD44-0xD6C, 0x39D4-0x39FC, 0xA4F4-0xA51C): the walk stops when
//     _1013 <= count, and its cap flag (_13053, _1564, _26731: v33, v32, v52) is all ones at the
//     cap, else 0. The code after reads the flag (a capped lane is taken as a hit), not the count;
//   - sites 2, 4, 5 and 6 (0x2530/0x26F4, 0x50C8/0x528C, 0x62A8/0x646C, 0x79D8/0x7B9C): the walk
//     goes on while _1013 > count and sets no flag; the count (_17110, _5521, _20331, _8568: v38,
//     v36, v38, v36) is what the code after compares with the cap (0x7390, 0x89E4).
//   A pass of the console's walk is a node visit and a pass of the loop a candidate, and a ray has
//   at most as many candidates as node visits (the console's count, a scalar, even counts the
//   wave's passes). So the host's stop never ends a ray the console would not have ended; it may
//   let one go on that the console would have ended;
// - the title memory by address (t254, t255, u253), which only the walks and the reads above
//   used, is not bound.
// - each view table's slot is read once: the 30 dwords of the table lists (t252) the code reads, 99
//   reads before, are tl_<ud>_<b> (byte b of the table at user-data dword _<ud>), each read with what
//   the translation derived from it at every use (the clamped slot s_ and heap handle h_*, the slot's
//   shift sh_ (t253; shifted_by), a constant view's raw view and offset cb_, cbo_ (cbv_row)) at the
//   first point that dominates all their uses: before the statement, in the innermost scope holding
//   them all, that holds the first. The list does not change within a dispatch (draw.rs table_lists);
// - three reads of the wave's first lane are the lane's own value, each the same in every lane: the
//   group's word _197 (buffer_load_format_x at 0x50, its index the group id s12 (0x34),
//   its descriptor table s5 +0x40 (0x38); readfirstlane 0x5C), the word _702 the path picks from
//   cb +0x2C4 (s28 or s29 by s66 = (s13 == 1), 0x2D0, 0x308-0x374; readfirstlane 0x398) and the
//   mask _742 (0xC5 or 0xD5 by s12 = (s13 == 2), 0x2DC-0x304, 0x390, 0x430; readfirstlane 0x46C).
//   Of the three left, two are the title's: the loops after the paths that add each bin's count of
//   lanes once a wave (WaveReadLaneFirst of the lane's bin, WaveActiveSum, WaveActiveBallot; console
//   0xB7F0-0xB8FC and 0xB950-0xBA5C) pass data between lanes. The third, the translation's lane id
//   _165 from the first lane's thread index (the console compares its v0 at 0x6C), has a thread id
//   for its root and stays;
// - the translation's exact float forms are the host's plain form where the listing shows the two give the
//   same result (70). The select that orders -0 below +0 in min and max goes where its operands cannot be
//   zeros of opposite sign: a max with a constant of nonzero magnitude (1e-4 at 0x90AC; 1e-5, four, at
//   0x9AA8-0x9AC0; 2^-16 in the max3 at 0xB2E0), and the max3's other two maxima, whose first operand is at
//   least 2^-16 (0xB2E0); in the six alpha tests (0x19D8-0x19FC, 0x34A4-0x34D0, 0x44E8-0x4514, 0x5DA4-0x5DD0,
//   0x70F4-0x7120, 0x86AC-0x86D8) the min of the two texture sizes converted from integers, the max with 0 of
//   7 + log2(x) and of -5 + (-1 + log2(y)) (an add of a nonzero constant is never -0) and the min of those two
//   maxima; the max of two abs (0x9978); the minima of abs(x) times 1 / max(1e-5, y) (v_min3, v_min at 0x9B08,
//   0x9B10). It goes where the sign of a zero result is read nowhere: the gathered texels' minimum (0x977C,
//   0x9788), only subtracted from a load + 1.0 (0x9790), which is never -0; the running maxima of the two cell
//   searches (0x92E4, 0x937C, 0x9418, 0x9498, 0x9FA0, 0xA058, 0xA114, 0xA1B4), read only by '>' and by the
//   next of them. From the six clamps of a max of a value with itself (v_max_f32 x, x clamp at 0x380, 0x96F4,
//   0x96FC, 0x988C, 0x9A24, 0x9A2C) it goes too: one value. The median of three of the channels before their
//   shared exponent (v_med3_f32 x, 0, 65408 at 0xB2B0-0xB2C8; bounds ordered, not NaN) is clamp. The legacy
//   multiply (0 times anything +0) is * for a value times itself (0x92C0, 0x9358, 0x93F8, 0x9478, 0x9F60,
//   0xA018, 0xA0D8, 0xA178: the two agree for every input) and in the packed normal's decode (0xAC20, 0xAC30,
//   0xAC44: +-1 times float(510 & w); 0xAC40, 0xAC48, 0xAC50: those times exp2 of an integer in [-24, 7]),
//   every operand finite and the products read only through & 0x7FFFFFFF and comparisons. The values those
//   selects only fed are gone. What stays: 3 selects in min, the records' nearest t with a candidate's
//   (rq_rec1, rq_rec0, _26381): t min is 0, so a candidate's t can be a zero of the host's sign; 49 legacy
//   multiplies, an operand not shown finite: a committed hit's barycentrics (0xB0BC-0xB278, 0xB418, 0xB424),
//   the ray's direction (0x9668-0x9688), the cell searches' positions (0x90A8, 0x9224-0x924C, 0x9EC4-0x9EEC)
//   and their normalisations by an rsqrt that is infinite at 0 (0x92D4-0x948C, 0x9F74-0xA198), a value from
//   the constant buffer or title memory (0xB3F8, 0xB6BC); the NaN and infinity branches of the conversion of
//   _24994 to 16 bits (_29158); the queries' ray guards (!any(isnan(rq_o)), !any(isnan(rq_d))), every ray
//   component not shown ordered;
// - the translation's bounds on accesses are kept, made single or gone by kind. The
//   30 reads of the table lists (t252) at ((ud + K) >> 5) << 2 have none: the offset is below 2^29 by its
//   arithmetic. A handle made from a table's word keeps min(word, 999999u) (30). Each of the 39 heap indices
//   made from an address word (x >> 5: the alpha tests' textures, the buffers named by a record's words) keeps
//   one bound, min(x >> 5, 606782u); the second, 999999u, is gone. A byte offset loses its bound (2147483584u)
//   where the code bounds it below that (150): a constant offset (68); a record's field (47), at (contribution
//   & 0x3FFF (0x13D8) + triangle +48 >> 8 (0x143C), or the sum & 0x3FFF (0xAB64)) times the records' stride 116 (the descriptor's,
//   0xCD8) plus a field offset of at most 88; the UV buffer's element (24), an index's low 24 bits times the
//   stride (word >> 3) & 60 plus (word >> 7) & 0x1FFFFFC (0x17A0-0x17B4 in site 1's body, likewise in the
//   others); the index buffer's offset 12 + ((x >> 17) & 0x7FF0) (7; 0x159C); and the output's offsets from
//   masked fields (4: (x & 0x7FFF) * 64 + 48 (0xB4CC), ((x >> 10) & 8191) * 68 + 24 and its * 8). What stays:
//   58 byte offsets (2147483584u) and 16 element indices (134217727u) built from words loaded from the title's
//   buffers or the constant buffer, or from a committed hit's indices, which the code does not bound below the
//   limit (2147483644 & x among them); the indices into the root view t253 (min(slot, 2097151u)). The address
//   arithmetic of the walks' and the vertex reads' title memory that the queries left unused (126 slots of cb
//   +0x44 + a field, 150 byte offsets) is as it came; nothing reads it.
// The rest is the translation as it came: every name is a number of the decompile.
//
// Not established:
// - whether the console's lanes in an alpha test agree on the UV buffer's descriptor (above), which
//   the file takes from each lane's own record and the reads of the wave's first lane do not change: the
//   console takes the first active lane's R[r'] +16 (0x1464, << 5 at 0x174C, readfirstlane 0x1768;
//   likewise 0x3228, 0x4288, 0x5B30, 0x6E78, 0x8438 in the bodies of sites 2-6), and R[r'] is loaded
//   at each lane's own record index r' (0x144C-0x146C), from the lane's own candidate. Nothing in
//   the listing makes it the same in every lane. The stride and offset the body then reads, from the
//   dword at +12 of the buffer that descriptor names (0x1794, no per-lane address; 0x17A0-0x17B4), are
//   the same in every lane once that descriptor is.

static uint _31330;
struct BindlessCBV_1_1_1
{
    float4 _m0[4096];
};

ByteAddressBuffer _50 : register(t252, space1);
// The host top level of structure view 0 (table at root parameter 1, +0x20: sites 1, 3, 5, 6).
RaytracingAccelerationStructure scene0 : register(t248, space1);
// The host top level of structure view 1 (table at root parameter 1, +0x80: sites 2, 4).
RaytracingAccelerationStructure scene1 : register(t249, space1);
// The host top level of structure view 2 (table at root parameter 1, +0xE0: site 7).
RaytracingAccelerationStructure scene2 : register(t250, space1);
// The layer's copies of its bottom levels' triangle positions (crates/victory-gpu/src/rt.rs, Range):
// a copy is dword 0 the geometries G, dwords 1..G each geometry's first triangle, dword G + 1 the
// triangles, then from byte 4 (G + 2) 36 bytes a triangle: its vertices' float3 in index order,
// in the bottom level's space. Read only.
RWByteAddressBuffer rt_pool : register(u254, space1);
// The instance arrays of the top levels at t248 and t249: per instance index, the pool offset of
// the copy of its bottom level, or all ones. Read only.
RWByteAddressBuffer rt_instances0 : register(u248, space1);
RWByteAddressBuffer rt_instances1 : register(u249, space1);
// The counters: from byte RT_COUNTS_AT, block b (0 site 1, 1 sites 2 and 5, 2 site 3, 3 sites 4
// and 6) at dword 3b lanes at its position test, 3b + 1 lanes with positions, 3b + 2 normals of
// length 0; dword 12 lanes at the facing test, 13 lanes passing it.
#define RT_NONE 4294967295u
// The pool address of triangle `primitive` of geometry `geometry` in the copy at `copy`, or
// RT_NONE (no copy, or no such triangle in it).
uint rt_triangle(uint copy, uint geometry, uint primitive)
{
    if (copy == RT_NONE)
        return RT_NONE;
    uint geometries = rt_pool.Load(copy);
    if (geometry >= geometries)
        return RT_NONE;
    uint2 first = rt_pool.Load2(copy + 4u + 4u * geometry);
    if (primitive >= first.y - first.x)
        return RT_NONE;
    return copy + 4u * (geometries + 2u) + 36u * (first.x + primitive);
}

Buffer<float4> heap_buf(uint i) { Buffer<float4> r = ResourceDescriptorHeap[i]; return r; }
RWBuffer<float4> heap_rwbuf(uint i) { RWBuffer<float4> r = ResourceDescriptorHeap[i]; return r; }
RWTexture2D<float4> heap_rwtex2d(uint i) { RWTexture2D<float4> r = ResourceDescriptorHeap[i]; return r; }
// A table's constant view (README "Descriptors"): with the top bit of its dword set, its constants lie in the
// heap view (the raw view of the title's graphics heap as the card reads it in place, at the view heap slot
// after the null slot that ends the title's slots, 606783) at the offset in its low 28 bits times 16;
// otherwise the dword is the slot of a raw view that begins at them. comp_main takes each one's raw view and
// byte offset once (cb_, cbo_); this is row `row` of its constants (16 bytes).
float4 cbv_row(ByteAddressBuffer b, uint o, uint row)
{
    return asfloat(b.Load4(o + (row << 4u)));
}
// The bytes (0, 4, 8 or 12) by which the raw view at each host view heap slot begins before the
// console's view (victory_shader::emit::SLOT_SHIFTS, t253 space1): added to every byte offset through a
// view from the heap, except where the sum passes 2^32, as the translation does.
ByteAddressBuffer view_shifts : register(t253, space1);
// The same with the slot's shift read already (the table views' sh_ in comp_main).
uint shifted_by(uint s, uint off) { uint b = off + s; return b < s ? off : b; }
uint shifted(uint slot, uint off) { uint s = view_shifts.Load<uint>(min(slot, 2097151u) * 4); uint b = off + s; return b < s ? off : b; }
ByteAddressBuffer heap_srv_raw(uint i) { ByteAddressBuffer r = ResourceDescriptorHeap[i]; return r; }
Texture2D<float4> heap_tex2d(uint i) { Texture2D<float4> r = ResourceDescriptorHeap[i]; return r; }
RWByteAddressBuffer heap_uav_raw(uint i) { RWByteAddressBuffer r = ResourceDescriptorHeap[i]; return r; }

cbuffer _65_67 : register(b0, space0)
{
    float4 _67_m0[5] : packoffset(c0);
};

SamplerState _70 : register(s0, space0);
SamplerState _71 : register(s1, space0);

static uint3 gl_WorkGroupID;
static uint gl_LocalInvocationIndex;
struct SPIRV_Cross_Input
{
    uint3 gl_WorkGroupID : SV_GroupID;
    uint gl_LocalInvocationIndex : SV_GroupIndex;
};


uint2 spvTextureSize(Texture2D<float4> Tex, uint Level, out uint Param)
{
    uint2 ret;
    Tex.GetDimensions(Level, ret.x, ret.y, Param);
    return ret;
}

uint spvPackHalf2x16(float2 value)
{
    uint2 Packed = f32tof16(value);
    return Packed.x | (Packed.y << 16);
}

float2 spvUnpackHalf2x16(uint value)
{
    return f16tof32(uint2(value & 0xffff, value >> 16));
}


// Decodes two 16-bit signed UV components from raw buffer without division.
float2 unpack_snorm16_uv(uint packed, float uv_scale)
{
    float2 s = float2(int(packed << 16u) >> 16, int(packed) >> 16) * (1.0f / 32767.0f);
    return max(s, -1.0f) * uv_scale;
}

// Reads vertex UVs, computes mip level with single GetDimensions, and tests texture alpha.
bool alpha_test_candidate(
    ByteAddressBuffer mat_buf, uint sh_mat,
    uint mat0, uint mat_off, uint prim_id,
    float ct, float2 bary, float ray_spread,
    bool is_mode2, uint max_steps,
    out uint step_inc)
{
    uint mat4 = mat_buf.Load<uint>(shifted_by(sh_mat, mat_off + 4u));
    uint2 slots12_16 = mat_buf.Load2(shifted_by(sh_mat, mat_off + 12u));
    uint tex_word = mat_buf.Load<uint>(shifted_by(sh_mat, mat_off + 52u));
    float4 uv_xform = asfloat(mat_buf.Load4(shifted_by(sh_mat, mat_off + 68u)));

    uint idx_slot = min(slots12_16.x & 0x7FFFFFFu, 606782u);
    ByteAddressBuffer idx_buf = heap_srv_raw(NonUniformResourceIndex(idx_slot));
    uint sh_idx = view_shifts.Load<uint>(min(idx_slot, 2097151u) * 4u);

    uint2 idx_hdr = idx_buf.Load2(shifted_by(sh_idx, 0u));
    uint sec_tbl = ((idx_hdr.x << 4u) & 2097136u) | 12u;
    uint prim_desc = idx_buf.Load<uint>(shifted_by(sh_idx, min((prim_id << 2u) + sec_tbl, 2147483584u) & ~3u));
    uint sub_off = (12u + (32752u & (prim_desc >> 17u))) & ~3u;
    uint2 sub_hdr = idx_buf.Load2(shifted_by(sh_idx, sub_off));
    uint idx_base = (sec_tbl + (idx_hdr.y << 2u)) + ((((sub_hdr.x << 2u) & 65536u) | (65535u & sub_hdr.y)) << 1u);

    uint off0 = idx_base + (254u & (prim_desc << 1u));
    uint off1 = idx_base + (254u & (prim_desc >> 6u));
    uint off2 = idx_base + (254u & (prim_desc >> 13u));

    uint w0_raw = idx_buf.Load<uint>(shifted_by(sh_idx, min(off0 & 2147483644u, 2147483584u)));
    uint w1_raw = idx_buf.Load<uint>(shifted_by(sh_idx, min(off1 & 2147483644u, 2147483584u)));
    uint w2_raw = idx_buf.Load<uint>(shifted_by(sh_idx, min(off2 & 2147483644u, 2147483584u)));

    uint i0 = ((off0 & 2u) != 0u) ? (w0_raw >> 16u) : (w0_raw & 65535u);
    uint i1 = ((off1 & 2u) != 0u) ? (w1_raw >> 16u) : (w1_raw & 65535u);
    uint i2 = ((off2 & 2u) != 0u) ? (w2_raw >> 16u) : (w2_raw & 65535u);
    if (((mat4 >> 6u) & 1u) != 0u)
    {
        uint tmp = i0;
        i0 = i2;
        i2 = tmp;
    }

    uint uv_slot = min(slots12_16.y & 0x7FFFFFFu, 606782u);
    ByteAddressBuffer uv_buf = heap_srv_raw(NonUniformResourceIndex(uv_slot));
    uint sh_uv = view_shifts.Load<uint>(min(uv_slot, 2097151u) * 4u);

    uint uv_desc = uv_buf.Load<uint>(shifted_by(sh_uv, 12u));
    bool uv_is_f32 = (uv_desc & 15u) == 2u;
    uint uv_base = 33554428u & (uv_desc >> 7u);
    uint uv_stride = 60u & (uv_desc >> 3u);

    uint uv_off0 = (i0 * uv_stride) + uv_base;
    uint uv_off1 = (i1 * uv_stride) + uv_base;
    uint uv_off2 = (i2 * uv_stride) + uv_base;

    float2 uv0, uv1, uv2;
    if (uv_is_f32)
    {
        uv0 = asfloat(uv_buf.Load2(shifted_by(sh_uv, uv_off0 & ~3u)));
        uv1 = asfloat(uv_buf.Load2(shifted_by(sh_uv, uv_off1 & ~3u)));
        uv2 = asfloat(uv_buf.Load2(shifted_by(sh_uv, uv_off2 & ~3u)));
    }
    else
    {
        float uv_scale = asfloat(uv_buf.Load<uint>(shifted_by(sh_uv, 124u)));
        uint p0 = uv_buf.Load<uint>(shifted_by(sh_uv, min(uv_off0, 2147483584u) & ~3u));
        uint p1 = uv_buf.Load<uint>(shifted_by(sh_uv, uv_off1 & ~3u));
        uint p2 = uv_buf.Load<uint>(shifted_by(sh_uv, min(uv_off2, 2147483584u) & ~3u));
        uv0 = unpack_snorm16_uv(p0, uv_scale);
        uv1 = unpack_snorm16_uv(p1, uv_scale);
        uv2 = unpack_snorm16_uv(p2, uv_scale);
    }

    float bary_w0 = (1.0f - bary.x) - bary.y;
    float2 uv_local = uv0 * bary_w0 + uv1 * bary.x + uv2 * bary.y;
    float2 uv = float2(uv_xform.x * uv_local.x + uv_xform.z, uv_xform.y * uv_local.y + uv_xform.w);

    Texture2D<float4> alpha_tex = heap_tex2d(NonUniformResourceIndex(min(tex_word & 0x07FFFFFFu, 606782u)));
    uint tex_w, tex_h, tex_mips;
    alpha_tex.GetDimensions(0u, tex_w, tex_h, tex_mips);

    float lod_ray = max(0.0f, 7.0f + log2(2.0f * (ray_spread * ct)));
    float lod_tex = max(0.0f, log2(float(min(tex_w, tex_h))) - 6.0f);
    bool mode2_lod3 = is_mode2 && ((mat0 & 7u) == 3u);
    float lod = mode2_lod3 ? 3.0f : min(lod_ray, lod_tex);

    float alpha_ref = is_mode2 ? 0.1f : asfloat(mat_buf.Load<uint>(shifted_by(sh_mat, mat_off + 84u)));
    bool pass = alpha_tex.SampleLevel(_70, uv, lod).w >= alpha_ref;
    step_inc = pass ? 0u : (mode2_lod3 ? max_steps : 1u);
    return pass;
}

// Computes oriented world-space triangle normal immediately on committed hit so o2w never spills.
float3 compute_hit_normal(uint tri, float3x4 o2w, bool front_face)
{
    if (tri == RT_NONE)
        return float3(0.0f, 0.0f, 0.0f);
    float3 v0 = asfloat(rt_pool.Load3(tri + 0u));
    float3 v1 = asfloat(rt_pool.Load3(tri + 12u));
    float3 v2 = asfloat(rt_pool.Load3(tri + 24u));
    float3 e1 = normalize(v1 - v0);
    float3 e2 = normalize(v2 - v0);
    float3 n_obj = normalize(cross(e1, e2));
    float3 n_world = float3(
        dot(o2w[0].xyz, n_obj),
        dot(o2w[1].xyz, n_obj),
        dot(o2w[2].xyz, n_obj));
    return front_face ? n_world : -n_world;
}

// Updates candidate non-opaque/extra material trackers and runs alpha test when needed.
bool filter_rt_candidate(
    ByteAddressBuffer mat_buf, uint sh_mat,
    bool is_mode2, uint pass_kind, // 0=far_single(1/3), 1=near_scene1(2/4), 2=far_fallback(5/6)
    bool allow_alpha_mask, uint max_steps, float ray_spread,
    float ct, float2 bary, uint inst_id, uint geom_idx, uint prim_id,
    inout uint alpha_cnt,
    inout uint t_512, inout uint id_512,
    inout uint t_2048, inout uint id_2048,
    inout uint t_245760, inout uint inst_245760)
{
    uint rec_idx = geom_idx + (inst_id & (is_mode2 ? 16777215u : 16383u));
    uint mat_off = rec_idx * 116u;
    uint mat0 = mat_buf.Load<uint>(shifted_by(sh_mat, mat_off));

    if (is_mode2)
    {
        if ((mat0 & 4096u) != 0u)
            return false;
        if ((mat0 & 2048u) != 0u)
        {
            if (pass_kind != 0u && ct < asfloat(t_2048))
            {
                t_2048 = asuint(ct);
                id_2048 = 1u + (inst_id & 1023u);
            }
            return false;
        }
        if ((mat0 & 245760u) != 0u)
        {
            if (pass_kind == 1u)
            {
                uint bit17 = 131072u & mat0;
                uint base_inst = (bit17 << 14u) | inst_245760;
                if (ct < asfloat(t_245760))
                {
                    t_245760 = asuint(ct);
                    inst_245760 = (bit17 == 0u)
                        ? ((((base_inst & 2147483648u) | rec_idx) | (2147450880u & (prim_id << 15u))) | 16384u)
                        : base_inst;
                }
                else
                {
                    inst_245760 = base_inst;
                }
            }
            return false;
        }
        if ((mat0 & 512u) != 0u)
        {
            if (pass_kind != 2u && ct < asfloat(t_512))
            {
                t_512 = asuint(ct);
                id_512 = inst_id & 1023u;
            }
            return false;
        }
    }
    else
    {
        if ((mat0 & 512u) != 0u)
        {
            if (pass_kind != 2u && ct < asfloat(t_512))
            {
                t_512 = asuint(ct);
                id_512 = inst_id & 1023u;
            }
            return false;
        }
        if ((mat0 & 2048u) != 0u)
        {
            if (pass_kind != 0u && ct < asfloat(t_2048))
            {
                t_2048 = asuint(ct);
                id_2048 = 1u + (inst_id & 1023u);
            }
            return false;
        }
        if ((mat0 & 245760u) != 0u)
        {
            if (pass_kind == 1u)
            {
                uint bit17 = 131072u & mat0;
                uint base_inst = (bit17 << 14u) | inst_245760;
                if (ct < asfloat(t_245760))
                {
                    t_245760 = asuint(ct);
                    inst_245760 = (bit17 == 0u)
                        ? ((((base_inst & 2147483648u) | rec_idx) | (2147450880u & (prim_id << 15u))) | 16384u)
                        : base_inst;
                }
                else
                {
                    inst_245760 = base_inst;
                }
            }
            return false;
        }
    }

    if (!allow_alpha_mask || alpha_cnt >= max_steps || (is_mode2 && ((inst_id & (1u << 23u)) == 0u)))
        return true;

    uint alpha_off = (geom_idx + (inst_id & 16383u)) * 116u;
    uint step_inc = 0u;
    bool pass = alpha_test_candidate(mat_buf, sh_mat, mat0, alpha_off, prim_id, ct, bary, ray_spread, is_mode2, max_steps, step_inc);
    alpha_cnt += step_inc;
    return pass;
}

// Accumulates per-lane shader/material bins via a single wave ballot per unique key.
void wave_bin_add(uint tbl_base, uint tbl_offset, uint val)
{
    bool todo = (val != 65535u);
    if (!WaveActiveAnyTrue(todo))
        return;
    uint tl = _50.Load<uint>(((tbl_base + tbl_offset) >> 5u) * 4u);
    uint slot = min(tl, 999999u);
    RWByteAddressBuffer buf = heap_uav_raw(slot);
    uint sh = view_shifts.Load<uint>(min(slot, 2097151u) * 4u);
    uint iter = 0u;
    do
    {
        iter++;
        if (todo)
        {
            uint key = WaveReadLaneFirst(val);
            if (val == key)
            {
                if (WaveIsFirstLane())
                {
                    uint prev;
                    buf.InterlockedAdd(shifted_by(sh, (min(key * 4u, 2147483584u) >> 2u) * 4u), WaveActiveCountBits(true), prev);
                }
                todo = false;
            }
        }
    } while (WaveActiveAnyTrue(todo) && iter < 4096u);
}
void comp_main()
{
    uint4 _154 = asuint(_67_m0[3u]);
    uint _165 = WaveGetLaneIndex();
    uint4 _170 = asuint(_67_m0[1u]);
    uint _171 = _170.y;
    uint _191 = _170.z;
    uint tl_171_64 = _50.Load<uint>(((((_171 + 64u) >> 5u) << 2u) >> 2u) * 4 + 0);
    uint s_171_64 = min(tl_171_64, 999999u);
    Buffer<float4> h_buf_171_64 = heap_buf(s_171_64);
    uint _197 = asuint(h_buf_171_64.Load(min((gl_WorkGroupID.x + _154.x), 134217727u)).x);
    bool _203 = ((_197 >> 27u) + 4294967295u) >= _165;
    uint _204 = _170.x;
    uint _205 = _154.y;
    uint _206 = _154.z;
    uint _207 = _154.w;
    uint4 _211 = asuint(_67_m0[4u]);
    uint _212 = _211.x;
    uint _213 = _211.y;
    uint4 _216 = asuint(_67_m0[2u]);
    uint _219 = _211.z;
    uint _220 = _211.w;
    uint _244;
    uint _245;
    if (_203)
    {
        uint tl_171_96 = _50.Load<uint>(((((_171 + 96u) >> 5u) << 2u) >> 2u) * 4 + 0);
        uint s_171_96 = min(tl_171_96, 999999u);
        Buffer<float4> h_buf_171_96 = heap_buf(s_171_96);
        uint _239 = asuint(h_buf_171_96.Load(min(((_197 & 134217727u) + _165), 134217727u)).x);
        _244 = 65535u & _239;
        _245 = _239 >> 16u;
    }
    else
    {
        _244 = 0u;
        _245 = 0u;
    }
    uint _29450;
    uint _29451;
    if (_203)
    {
        bool _260 = _191 == 0u;
        bool _261 = _191 != 0u;
        uint tl_171_640 = _50.Load<uint>(((((_171 + 640u) >> 5u) << 2u) >> 2u) * 4 + 0);
        uint s_171_640 = min(tl_171_640, 999999u);
        RWTexture2D<float4> h_rwtex2d_171_640 = heap_rwtex2d(s_171_640);
        float4 _262 = h_rwtex2d_171_640[uint2(_244, _245)];
        uint _266 = asuint(_262.x);
        uint _315;
        uint tl_204_4128 = _50.Load<uint>(((((_204 + 4128u) >> 5u) << 2u) >> 2u) * 4 + 0);
        bool cbp_204_4128 = (tl_204_4128 >> 31u) != 0u;
        uint cbo_204_4128 = cbp_204_4128 ? (tl_204_4128 << 4u) : 0u;
        uint cbs_204_4128 = min((cbp_204_4128 ? 606783u : tl_204_4128), 999999u);
        ByteAddressBuffer cb_204_4128 = heap_srv_raw(cbs_204_4128);
        if (_261)
        {
            uint _33072;
            if (_191 != 1u)
            {
                _33072 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 2u)).x;
            }
            else
            {
                _33072 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 1u)).x;
            }
            _315 = _33072;
        }
        else
        {
            _315 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 0u)).x;
        }
        uint _362;
        if (_260)
        {
            _362 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 3u)).x;
        }
        else
        {
            uint _33071;
            if (_191 != 1u)
            {
                _33071 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 5u)).x;
            }
            else
            {
                _33071 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 4u)).x;
            }
            _362 = _33071;
        }
        uint _522;
        uint _523;
        if (asfloat(_315) == asfloat(_362))
        {
            _522 = _245;
            _523 = _244;
        }
        else
        {
            uint _368 = (_191 << 4u) | 8u;
            uint _370 = (_191 + 3u) << 4u;
            uint4 _385 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _368 >> 4u));
            uint _387 = (_368 >> 2u) & 3u;
            uint _398 = _368 + 4u;
            uint4 _402 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _398 >> 4u));
            uint _404 = (_398 >> 2u) & 3u;
            uint4 _418 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _370 >> 4u));
            uint _420 = (_370 >> 2u) & 3u;
            uint _431 = _370 + 4u;
            uint4 _435 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _431 >> 4u));
            uint _437 = (_431 >> 2u) & 3u;
            precise float _450 = asfloat((_404 == 3u) ? _402.w : ((_404 == 2u) ? _402.z : ((_404 == 1u) ? _402.y : _402.x))) * asfloat((_437 == 3u) ? _435.w : ((_437 == 2u) ? _435.z : ((_437 == 1u) ? _435.y : _435.x)));
            precise float _453 = asfloat((_387 == 3u) ? _385.w : ((_387 == 2u) ? _385.z : ((_387 == 1u) ? _385.y : _385.x))) * asfloat((_420 == 3u) ? _418.w : ((_420 == 2u) ? _418.z : ((_420 == 1u) ? _418.y : _418.x)));
            uint _457 = (_191 + 32u) << 4u;
            uint4 _461 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _457 >> 4u));
            uint _463 = (_457 >> 2u) & 3u;
            uint _474 = _457 + 4u;
            uint4 _478 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _474 >> 4u));
            uint _480 = (_474 >> 2u) & 3u;
            uint _493 = uint(round(_450)) * _245;
            uint _494 = uint(round(_453)) * _244;
            uint _497 = 1013904223u + (_493 * 1664525u);
            uint _501 = 1013904223u + ((_497 + _494) * 1664525u);
            uint _504 = (_501 * 1664525u) + _497;
            uint _506 = (_504 >> 16u) ^ _504;
            uint _509 = ((_501 >> 16u) ^ _501) + (_506 * 1664525u);
            uint _511 = (_509 * 1664525u) + _506;
            _522 = (1u & (((_511 >> 16u) ^ _511) + ((_480 == 3u) ? _478.w : ((_480 == 2u) ? _478.z : ((_480 == 1u) ? _478.y : _478.x))))) + _493;
            _523 = (1u & (((_509 >> 16u) ^ _509) + ((_463 == 3u) ? _461.w : ((_463 == 2u) ? _461.z : ((_463 == 1u) ? _461.y : _461.x))))) + _494;
        }
        uint _31334;
        uint _31340;
        if (4294967295u != _266)
        {
            uint _527 = _266 >> 30u;
            uint _31333;
            uint _31339;
            if ((1u == (1u & (_266 >> 29u))) || (0u == (2u & _527)))
            {
                _31333 = 65535u;
                _31339 = 65535u;
            }
            else
            {
                uint4 _580 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 44u));
                bool _585 = _191 == 2u;
                precise float _589 = 0.5f + float(_522);
                precise float _593 = 0.00024420025874860584735870361328125f * float(4095u & _266);
                precise float _595 = 0.00024420025874860584735870361328125f * float((_266 >> 12u) & 4095u);
                bool _596 = _191 == 1u;
                bool _597 = 3u == _527;
                precise float _598 = _593 * 2.0f;
                precise float _600 = _598 + (-1.0f);
                precise float _602 = _595 * 2.0f;
                precise float _603 = _602 + (-1.0f);
                uint _604 = 40u;
                uint _610 = 44u;
                uint _615 = 48u;
                uint tl_171_320 = _50.Load<uint>(((((_171 + 320u) >> 5u) << 2u) >> 2u) * 4 + 0);
                uint s_171_320 = min(tl_171_320, 999999u);
                Texture2D<float4> h_tex2d_171_320 = heap_tex2d(s_171_320);
                float4 _621 = h_tex2d_171_320.Load(int3(uint2(_244, _245), 0u));
                float _623 = _621.x;
                uint _624 = 76u;
                uint _630 = 80u;
                precise float _637 = 1.0f - abs(_600);
                precise float _673 = 0.5f + float(_523);
                precise float _675 = _637 - abs(_603);
                precise float _681 = (-0.0f) - _675;
                float _689 = clamp(max(_681, _681), 0.0f, 1.0f);
                precise float _693 = (-0.0f) - _689;
                uint _696 = 134217728u & _266;
                uint tl_171_192 = _50.Load<uint>(((((_171 + 192u) >> 5u) << 2u) >> 2u) * 4 + 0);
                uint s_171_192 = min(tl_171_192, 999999u);
                ByteAddressBuffer h_srv_raw_171_192 = heap_srv_raw(s_171_192);
                uint sh_171_192 = view_shifts.Load<uint>(min(s_171_192, 2097151u) * 4);
                precise float _698 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_630 >> 2u) * 4 + 0))) * _589;
                precise float _699 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_624 >> 2u) * 4 + 0))) * _673;
                precise float _700 = _600 + ((0.0f <= _600) ? _693 : _689);
                precise float _701 = _603 + ((0.0f <= _603) ? _693 : _689);
                uint _702 = _585 ? _580.w : (_596 ? _580.z : _580.y);
                precise float _703 = _698 * (-2.0f);
                precise float _705 = _703 + 1.0f;
                precise float _706 = _699 * 2.0f;
                precise float _707 = _706 + (-1.0f);
                precise float _710 = _701 * _701;
                uint _711 = _702 & 255u;
                precise float _713 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (32u >> 2u) * 4 + 0))) * _705;
                precise float _714 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (20u >> 2u) * 4 + 0))) * _705;
                precise float _715 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_610 >> 2u) * 4 + 0))) * _705;
                precise float _716 = _700 * _700;
                precise float _717 = _716 + _710;
                uint _719 = (_702 >> 8u) & 255u;
                precise float _720 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (28u >> 2u) * 4 + 0))) * _707;
                precise float _721 = _720 + _713;
                precise float _722 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (16u >> 2u) * 4 + 0))) * _707;
                precise float _723 = _722 + _714;
                precise float _724 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_604 >> 2u) * 4 + 0))) * _707;
                precise float _725 = _724 + _715;
                precise float _726 = _675 * _675;
                precise float _727 = _726 + _717;
                precise float _728 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (36u >> 2u) * 4 + 0))) + _721;
                precise float _729 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (24u >> 2u) * 4 + 0))) + _723;
                precise float _730 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_615 >> 2u) * 4 + 0))) + _725;
                float _734 = rsqrt(_727);
                precise float _735 = _728 * _728;
                bool _736 = 0u == (268435456u & _266);
                precise float _738 = _729 * _729;
                precise float _739 = _738 + _735;
                uint _742 = _585 ? 197u : 213u;
                precise float _743 = _701 * _734;
                precise float _744 = _730 * _730;
                precise float _745 = _744 + _739;
                precise float _746 = _675 * _734;
                precise float _747 = _700 * _734;
                precise float _749 = (-0.0f) - rsqrt(_745);
                precise float _750 = _728 * _749;
                precise float _752 = _729 * _749;
                precise float _754 = _730 * _749;
                precise float _756 = _750 * _743;
                precise float _757 = (-0.0f) - _752;
                precise float _758 = (-0.0f) - _756;
                precise float _759 = _757 * _747;
                precise float _760 = _759 + _758;
                precise float _761 = (-0.0f) - _754;
                precise float _762 = _761 * _746;
                precise float _763 = _762 + _760;
                precise float _764 = _763 + _763;
                precise float _765 = (-0.0f) - _747;
                precise float _766 = _765 * _764;
                precise float _767 = _766 + _757;
                uint _768 = asuint(_767);
                precise float _769 = (-0.0f) - _743;
                precise float _770 = (-0.0f) - _750;
                precise float _771 = _769 * _764;
                precise float _772 = _771 + _770;
                uint _773 = asuint(_772);
                precise float _774 = (-0.0f) - _746;
                precise float _775 = _774 * _764;
                precise float _776 = _775 + _761;
                uint _777 = asuint(_776);
                precise float _778 = 0.0f * _767;
                uint _779 = asuint(_778);
                precise float _780 = 0.0f * _776;
                uint _781 = asuint(_780);
                precise float _782 = _730 * _623;
                uint _783 = asuint(_782);
                precise float _784 = _729 * _623;
                uint _785 = asuint(_784);
                precise float _786 = _728 * _623;
                uint _787 = asuint(_786);
                precise float _788 = 0.0f * _772;
                uint _789 = asuint(_788);
                precise float _790 = _780 + _782;
                uint _791 = asuint(_790);
                precise float _792 = _778 + _784;
                precise float _793 = _788 + _786;
                uint _794 = asuint(_793);
                precise float _795 = (-0.0f) - _782;
                precise float _796 = 0.0005000000237487256526947021484375f * _795;
                precise float _798 = _796 + _790;
                uint _799 = asuint(_798);
                precise float _800 = (-0.0f) - _784;
                precise float _801 = 0.0005000000237487256526947021484375f * _800;
                precise float _802 = _801 + _792;
                uint _803 = asuint(_802);
                precise float _804 = (-0.0f) - _786;
                precise float _805 = 0.0005000000237487256526947021484375f * _804;
                precise float _806 = _805 + _793;
                uint _807 = asuint(_806);
                bool _815 = _597 ? false : (_261 ? false : (!(0u == _696)));
                float _824 = float(_815 ? ((_719 < 1u) ? _719 : 1u) : _719);
                precise float _825 = 1.0f / spvUnpackHalf2x16((_702 >> 16u) & 65535u).x;
                precise float _826 = float(_815 ? ((_711 < 1u) ? _711 : 1u) : _711) - _824;
                precise float _827 = _623 * _825;
                precise float _829 = _826 * clamp(_827, 0.0f, 1.0f);
                precise float _830 = _829 + _824;
                uint _832 = uint(ceil(_830));
                uint _857;
                if ((1u == (1u & (_266 >> 27u))) ? (!(0u != _832)) : true)
                {
                    _857 = 0u;
                }
                else
                {
                    _857 = ((((1u << ((_191 & 31u) & 31u)) & asuint(cbv_row(cb_204_4128, cbo_204_4128, 38u)).z) & 2147483647u) != 0u) ? 4294967295u : 0u;
                }
                uint _894;
                if (_260)
                {
                    _894 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 10u)).w;
                }
                else
                {
                    uint _33070;
                    if (_596)
                    {
                        _33070 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 23u)).x;
                    }
                    else
                    {
                        _33070 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 39u)).z;
                    }
                    _894 = _33070;
                }
                precise float _907 = _806 * _806;
                precise float _908 = 0.0f + _806;
                uint _909 = asuint(_908);
                precise float _910 = 0.0f + _802;
                uint _911 = asuint(_910);
                precise float _912 = _802 * _802;
                precise float _913 = _912 + _907;
                precise float _914 = 0.0f + _798;
                uint _915 = asuint(_914);
                uint _917 = (_909 >> 23u) & 255u;
                bool _922 = _917 == 255u;
                bool _923 = (_909 & 8388607u) == 0u;
                uint _931 = _922 ? 9u : ((_917 == 0u) ? (_923 ? 6u : 7u) : 8u);
                uint _940 = ((!_923) && _922) ? uint((_909 & 4194304u) != 0u) : (((_909 >> 31u) != 0u) ? (11u - _931) : _931);
                bool _943 = ((3u >> _940) & 1u) != 0u;
                uint _945 = (_911 >> 23u) & 255u;
                bool _949 = _945 == 255u;
                bool _950 = (_911 & 8388607u) == 0u;
                uint _955 = _949 ? 9u : ((_945 == 0u) ? (_950 ? 6u : 7u) : 8u);
                uint _962 = ((!_950) && _949) ? uint((_911 & 4194304u) != 0u) : (((_911 >> 31u) != 0u) ? (11u - _955) : _955);
                bool _965 = ((3u >> _962) & 1u) != 0u;
                precise float _966 = _798 * _798;
                precise float _967 = _966 + _913;
                uint _969 = (_915 >> 23u) & 255u;
                bool _973 = _969 == 255u;
                bool _974 = (_915 & 8388607u) == 0u;
                uint _979 = _973 ? 9u : ((_969 == 0u) ? (_974 ? 6u : 7u) : 8u);
                uint _986 = ((!_974) && _973) ? uint((_915 & 4194304u) != 0u) : (((_915 >> 31u) != 0u) ? (11u - _979) : _979);
                bool _989 = ((3u >> _986) & 1u) != 0u;
                float _990 = sqrt(_967);
                uint _991 = asuint(_990);
                uint tl_204_800 = _50.Load<uint>(((((_204 + 800u) >> 5u) << 2u) >> 2u) * 4 + 0);
                uint s_204_800 = min(tl_204_800, 999999u);
                ByteAddressBuffer h_srv_raw_204_800 = heap_srv_raw(s_204_800);
                uint sh_204_800 = view_shifts.Load<uint>(min(s_204_800, 2097151u) * 4);
                float _997 = asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1992u >> 2u) * 4 + 0)));
                uint4 _1012 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 26u));
                uint _1013 = _1012.w;
                bool _1015 = _990 > abs(_997);
                uint _24470;
                uint _24471;
                uint _24472;
                uint _24473;
                uint _24474;
                uint _24475;
                uint _24476;
                uint _24477;
                uint _24478;
                uint _24479;
                uint _24480;
                uint _24481;
                uint _24482;
                uint _24483;
                uint _24484;
                uint _24485;
                uint _24486;
                uint _24487;
                uint _24488;
                bool _31295;
                bool _33107;
                uint tl_204_576 = _50.Load<uint>(((((_204 + 576u) >> 5u) << 2u) >> 2u) * 4 + 0);
                uint s_204_576 = min(tl_204_576, 999999u);
                ByteAddressBuffer h_srv_raw_204_576 = heap_srv_raw(s_204_576);
                uint sh_204_576 = view_shifts.Load<uint>(min(s_204_576, 2097151u) * 4);
                {
                    bool is_mode2 = _585;
                    bool allow_alpha_mask = (_857 == 4294967295u);
                    float ray_spread = asfloat(_894);
                    float3 ray_pos = float3(_802, _806, _798);
                    float3 ray_dir = float3(_767, _772, _776);

                    // Initialize merged hit state (same defaults for NaN/Inf/miss)
                    _24471 = 31u;
                    _24472 = 0u;
                    _24473 = 4294967295u;
                    _24474 = 4294967295u;
                    _24475 = 4294967295u;
                    _24476 = 0u;
                    _24477 = 0u;
                    _24478 = 0u;
                    _24479 = 4294967295u;
                    _24480 = 3212836864u;
                    _24481 = 0u;
                    _24482 = 0u;
                    _24483 = 0u;
                    _24484 = 0u;
                    _24485 = 0u;
                    _24486 = 0u;
                    _24487 = 0u;
                    _33107 = false;
                    _31295 = true;

                    if (all(isfinite(ray_pos)) && all(isfinite(ray_dir)))
                    {
                        float3 rq_o = float3(0.0f * _767 + _910, 0.0f * _772 + _908, 0.0f * _776 + _914);
                        float3 rq_d = ray_dir;

                        uint alpha_cnt = 0u;
                        uint t_512 = 1176256512u;
                        uint id_512 = 31u;
                        uint t_2048 = 1176256512u;
                        uint id_2048 = 0u;
                        uint t_245760 = 1176256512u;
                        uint inst_245760 = 0u;

                        bool hit = false;
                        bool aborted = false;
                        bool from_scene0 = false;
                        float local_t = 10000.0f;
                        float world_t = -1.0f;
                        float2 bary = float2(0.0f, 0.0f);
                        bool front_face = false;
                        uint hit_contrib = 0u;
                        uint hit_index = 0u;
                        uint hit_geom = 0u;
                        uint hit_prim = 0u;
                        float3 hit_n = float3(0.0f, 0.0f, 0.0f);

                        if (_1015)
                        {
                            // Unified Site 1 (_585) / Site 3 (!_585) on scene0
                            from_scene0 = true;
                            RayDesc rq_ray = { rq_o, 0.0f, rq_d, 10000.0f };
                            RayQuery<RAY_FLAG_CULL_BACK_FACING_TRIANGLES> rq;
                            rq.TraceRayInline(scene0, RAY_FLAG_CULL_BACK_FACING_TRIANGLES, _742, rq_ray);
                            uint pass_cnt = 0u;
                            while (rq.Proceed())
                            {
                                pass_cnt += 1u;
                                if (_1013 <= pass_cnt)
                                {
                                    aborted = true;
                                    rq.Abort();
                                    break;
                                }
                                if (filter_rt_candidate(
                                        h_srv_raw_204_576, sh_204_576,
                                        is_mode2, 0u,
                                        allow_alpha_mask, _832, ray_spread,
                                        rq.CandidateTriangleRayT(), rq.CandidateTriangleBarycentrics(),
                                        rq.CandidateInstanceID(), rq.CandidateGeometryIndex(), rq.CandidatePrimitiveIndex(),
                                        alpha_cnt, t_512, id_512, t_2048, id_2048, t_245760, inst_245760))
                                {
                                    rq.CommitNonOpaqueTriangleHit();
                                }
                            }
                            if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                            {
                                hit = true;
                                local_t = rq.CommittedRayT();
                                world_t = local_t;
                                bary = rq.CommittedTriangleBarycentrics();
                                front_face = rq.CommittedTriangleFrontFace();
                                hit_contrib = rq.CommittedInstanceContributionToHitGroupIndex();
                                hit_index = rq.CommittedInstanceIndex();
                                hit_geom = rq.CommittedGeometryIndex();
                                hit_prim = rq.CommittedPrimitiveIndex();
                                if (!aborted)
                                {
                                    uint tri = rt_triangle(rt_instances0.Load(4u * hit_index), hit_geom, hit_prim);
                                    hit_n = compute_hit_normal(tri, rq.CommittedObjectToWorld3x4(), front_face);
                                }
                            }
                            _24471 = (asfloat(t_512) <= local_t) ? id_512 : 31u;
                            _24472 = 0u;
                            _24484 = 0u;
                        }
                        else
                        {
                            // Unified Site 2 (_585) / Site 4 (!_585) on scene1
                            RayDesc rq_ray = { rq_o, 0.0f, rq_d, 10000.0f };
                            RayQuery<RAY_FLAG_CULL_BACK_FACING_TRIANGLES> rq;
                            rq.TraceRayInline(scene1, RAY_FLAG_CULL_BACK_FACING_TRIANGLES, _742, rq_ray);
                            uint pass_cnt = 0u;
                            while (rq.Proceed())
                            {
                                pass_cnt += 1u;
                                if (_1013 <= pass_cnt)
                                {
                                    aborted = true;
                                    rq.Abort();
                                    break;
                                }
                                if (filter_rt_candidate(
                                        h_srv_raw_204_576, sh_204_576,
                                        is_mode2, 1u,
                                        allow_alpha_mask, _832, ray_spread,
                                        rq.CandidateTriangleRayT(), rq.CandidateTriangleBarycentrics(),
                                        rq.CandidateInstanceID(), rq.CandidateGeometryIndex(), rq.CandidatePrimitiveIndex(),
                                        alpha_cnt, t_512, id_512, t_2048, id_2048, t_245760, inst_245760))
                                {
                                    rq.CommitNonOpaqueTriangleHit();
                                }
                            }
                            if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                            {
                                hit = true;
                                local_t = rq.CommittedRayT();
                                world_t = local_t;
                                bary = rq.CommittedTriangleBarycentrics();
                                front_face = rq.CommittedTriangleFrontFace();
                                hit_contrib = rq.CommittedInstanceContributionToHitGroupIndex();
                                hit_index = rq.CommittedInstanceIndex();
                                hit_geom = rq.CommittedGeometryIndex();
                                hit_prim = rq.CommittedPrimitiveIndex();
                                if (!aborted)
                                {
                                    uint tri = rt_triangle(rt_instances1.Load(4u * hit_index), hit_geom, hit_prim);
                                    hit_n = compute_hit_normal(tri, rq.CommittedObjectToWorld3x4(), front_face);
                                }
                            }

                            _24471 = (asfloat(t_512) <= local_t) ? id_512 : 31u;
                            _24472 = (asfloat(t_245760) < local_t) ? inst_245760 : 0u;

                            if (!hit)
                            {
                                float t_exit = 0.0f;
                                if (_997 > 0.0f)
                                {
                                    float b = dot(rq_o, rq_d);
                                    float c = dot(rq_o, rq_o) - _997 * _997;
                                    t_exit = sqrt(b * b - c) - b;
                                }
                                float rem_t = 10000.0f - t_exit;
                                if (0.0f < rem_t)
                                {
                                    // Unified Site 5 (_585) / Site 6 (!_585) on scene0
                                    from_scene0 = true;
                                    local_t = rem_t;
                                    float3 rq5_o = rq_d * t_exit + rq_o;
                                    RayDesc rq5_ray = { rq5_o, 0.0f, rq_d, rem_t };
                                    RayQuery<RAY_FLAG_CULL_BACK_FACING_TRIANGLES> rq5;
                                    rq5.TraceRayInline(scene0, RAY_FLAG_CULL_BACK_FACING_TRIANGLES, _742, rq5_ray);
                                    uint pass5_cnt = 0u;
                                    aborted = false;
                                    while (rq5.Proceed())
                                    {
                                        pass5_cnt += 1u;
                                        if (_1013 <= pass5_cnt)
                                        {
                                            aborted = true;
                                            rq5.Abort();
                                            break;
                                        }
                                        if (filter_rt_candidate(
                                                h_srv_raw_204_576, sh_204_576,
                                                is_mode2, 2u,
                                                allow_alpha_mask, _832, ray_spread,
                                                rq5.CandidateTriangleRayT(), rq5.CandidateTriangleBarycentrics(),
                                                rq5.CandidateInstanceID(), rq5.CandidateGeometryIndex(), rq5.CandidatePrimitiveIndex(),
                                                alpha_cnt, t_512, id_512, t_2048, id_2048, t_245760, inst_245760))
                                        {
                                            rq5.CommitNonOpaqueTriangleHit();
                                        }
                                    }
                                    if (rq5.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                                    {
                                        hit = true;
                                        local_t = rq5.CommittedRayT();
                                        world_t = t_exit + local_t;
                                        bary = rq5.CommittedTriangleBarycentrics();
                                        front_face = rq5.CommittedTriangleFrontFace();
                                        hit_contrib = rq5.CommittedInstanceContributionToHitGroupIndex();
                                        hit_index = rq5.CommittedInstanceIndex();
                                        hit_geom = rq5.CommittedGeometryIndex();
                                        hit_prim = rq5.CommittedPrimitiveIndex();
                                        if (!aborted)
                                        {
                                            uint tri = rt_triangle(rt_instances0.Load(4u * hit_index), hit_geom, hit_prim);
                                            hit_n = compute_hit_normal(tri, rq5.CommittedObjectToWorld3x4(), front_face);
                                        }
                                    }
                                }
                            }
                            _24484 = uint(10000.0f <= local_t);
                        }

                        // Unified PosBlock output packing across Sites 1..6
                        if (aborted || hit)
                        {
                            _24476 = asuint(bary.y);
                            _24482 = asuint(bary.x);
                            _24477 = uint(from_scene0);
                            _24481 = 1u;
                            if (aborted)
                            {
                                _24473 = 1023u;
                                _24474 = hit_contrib & 16777215u;
                            }
                            else
                            {
                                _24473 = (hit_geom << 8u) >> 8u;
                                _24474 = _24473 + (hit_contrib & 16777215u);
                                _24475 = hit_index & 65535u;
                                _24478 = uint(front_face);
                                _24479 = hit_prim;
                                _24480 = asuint(world_t);
                                _24483 = (!_1015 && (asfloat(t_2048) <= local_t)) ? id_2048 : 0u;
                                _24485 = asuint(hit_n.z);
                                _24486 = asuint(hit_n.y);
                                _24487 = asuint(hit_n.x);
                            }
                        }
                    }
                }
                bool _31293;
                uint _31332;
                uint _31338;
                if (_31295)
                {
                    bool _24498 = 31u != _24471;
                    bool _24499 = _191 != 2u;
                    uint _24972;
                    bool _31317;
                    bool _33109;
                    uint tl_171_384 = _50.Load<uint>(((((_171 + 384u) >> 5u) << 2u) >> 2u) * 4 + 0);
                    uint s_171_384 = min(tl_171_384, 999999u);
                    RWBuffer<float4> h_rwbuf_171_384 = heap_rwbuf(s_171_384);
                    uint tl_171_672 = _50.Load<uint>(((((_171 + 672u) >> 5u) << 2u) >> 2u) * 4 + 0);
                    bool cbp_171_672 = (tl_171_672 >> 31u) != 0u;
                    uint cbo_171_672 = cbp_171_672 ? (tl_171_672 << 4u) : 0u;
                    uint cbs_171_672 = min((cbp_171_672 ? 606783u : tl_171_672), 999999u);
                    ByteAddressBuffer cb_171_672 = heap_srv_raw(cbs_171_672);
                    uint tl_204_640 = _50.Load<uint>(((((_204 + 640u) >> 5u) << 2u) >> 2u) * 4 + 0);
                    uint s_204_640 = min(tl_204_640, 999999u);
                    ByteAddressBuffer h_srv_raw_204_640 = heap_srv_raw(s_204_640);
                    uint sh_204_640 = view_shifts.Load<uint>(min(s_204_640, 2097151u) * 4);
                    if (_24498 ? (!_24499) : true)
                    {
                        _24972 = 0u;
                        _33109 = _33107;
                        _31317 = true;
                    }
                    else
                    {
                        precise float _24532 = 1.0f / _776;
                        float _24567 = asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1600u >> 2u) * 4 + 0)));
                        precise float _24579 = (-0.0f) - _798;
                        precise float _24582 = asfloat(asuint(cbv_row(cb_171_672, cbo_171_672, 12u)).z) + mad(spvUnpackHalf2x16(asuint(asfloat(h_srv_raw_204_640.Load<uint>(shifted_by(sh_204_640, (min((_24471 * 4u), 2147483584u) >> 2u) * 4 + 0))))).x, 1.0f, _24579);
                        float _24583 = asfloat((_24498 && (_24499 && ((0.0f < _776) || (0.0f > _776)))) ? asuint(_24532) : 0u);
                        precise float _24584 = _24582 * _24583;
                        float _24588 = ((_24582 == 0.0f) || (_24583 == 0.0f)) ? 0.0f : _24584;
                        float _24598 = max(9.9999997473787516355514526367188e-05f, _24588);
                        float _24599 = mad(_24598, _767, _802);
                        float _24600 = mad(_24598, _772, _806);
                        float _24601 = mad(_24598, _776, _798);
                        uint _24603 = asuint(mad(_24567, _24599, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1588u >> 2u) * 4 + 0)))));
                        uint _24605 = asuint(mad(_24567, _24600, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1592u >> 2u) * 4 + 0)))));
                        uint _24607 = asuint(mad(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1680u >> 2u) * 4 + 0))), _24601, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1596u >> 2u) * 4 + 0)))));
                        uint _24610;
                        _24610 = 0u;
                        bool _31319;
                        bool _33108;
                        uint _24608 = 0u;
                        uint _24612 = _24607;
                        uint _24614 = _24605;
                        uint _24616 = _24603;
                        float _24618;
                        float _24621;
                        float _24624;
                        uint _24627;
                        uint _24628;
                        uint _24629;
                        bool _24632;
                        for (;;)
                        {
                            _24618 = asfloat(_24616);
                            _24621 = asfloat(_24614);
                            _24624 = asfloat(_24612);
                            _24627 = 2147483647u & _24616;
                            _24628 = 2147483647u & _24614;
                            _24629 = 2147483647u & _24612;
                            _24632 = (abs(_24618) >= 1.0f) ? false : ((abs(_24621) >= 1.0f) ? false : (!(abs(_24624) >= 1.0f)));
                            uint _24650;
                            if (_24632)
                            {
                                _24650 = 0u;
                            }
                            else
                            {
                                _24650 = ((asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1840u >> 2u) * 4 + 0)))) + 4294967295u) > _24610) ? 4294967295u : 0u;
                            }
                            if (4294967295u == _24650)
                            {
                                uint _24611 = _24610 + 1u;
                                uint _24930 = _24611 << 4u;
                                uint _24931 = _24930 + 1588u;
                                float _24962 = asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_24931 + 12u), 2147483584u) >> 2u) * 4 + 0)));
                                uint _24609 = _24608 + 1u;
                                if (_24609 < 4096u)
                                {
                                    _24608 = _24609;
                                    _24610 = _24611;
                                    _24612 = asuint(mad(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_24930 + 1680u), 2147483584u) >> 2u) * 4 + 0))), _24601, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_24931 + 8u), 2147483584u) >> 2u) * 4 + 0)))));
                                    _24614 = asuint(mad(_24962, _24600, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_24931 + 4u), 2147483584u) >> 2u) * 4 + 0)))));
                                    _24616 = asuint(mad(_24962, _24599, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min(_24931, 2147483584u) >> 2u) * 4 + 0)))));
                                    continue;
                                }
                                else
                                {
                                    _33108 = true;
                                    _31319 = false;
                                    break;
                                }
                            }
                            else
                            {
                                _33108 = false;
                                _31319 = true;
                                break;
                            }
                        }
                        uint _31496;
                        bool _33154;
                        if (_31319)
                        {
                            uint _31495;
                            if ((1.0f < asfloat(_24627)) || ((1.0f < asfloat(_24628)) || (1.0f < asfloat(_24629))))
                            {
                                _31495 = _24610;
                            }
                            else
                            {
                                uint _24673 = asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1420u >> 2u) * 4 + 0))));
                                uint _24680 = asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1424u >> 2u) * 4 + 0))));
                                float _24681 = mad(_24624, 0.5f, 0.5f);
                                float _24682 = mad(_24618, 0.5f, 0.5f);
                                float _24683 = float(_24680);
                                float _24684 = float(_24673);
                                precise float _24687 = _24683 * _24681;
                                float _24691 = _24687;
                                float _24692 = mad(_24621, 0.5f, 0.5f);
                                uint _24694 = uint(int(mad(_24683, _24681, -0.5f)));
                                precise float _24696 = _24684 * _24692;
                                bool _24697 = _24684 == 0.0f;
                                float _24700 = _24696;
                                uint _24701 = uint(int(mad(_24684, _24682, -0.5f)));
                                precise float _24702 = _24684 * _24682;
                                float _24705 = _24702;
                                uint _24706 = uint(int(mad(_24684, _24692, -0.5f)));
                                uint _24861;
                                uint _24712;
                                uint _24714;
                                uint _24716;
                                uint _24718;
                                uint _24707 = 0u;
                                uint _24709 = 0u;
                                uint _24711 = 4294967295u;
                                uint _24713 = 4294967295u;
                                uint _24715 = 4294967295u;
                                uint _24717 = 0u;
                                bool _24720;
                                uint _24721;
                                bool _24722;
                                bool _24723;
                                bool _24725;
                                for (;;)
                                {
                                    _24720 = _24673 <= _24706;
                                    _24721 = (_24709 >> 2u) + _24701;
                                    _24722 = _24680 <= _24694;
                                    _24723 = _24673 <= _24721;
                                    _24725 = _24720 || (_24722 || _24723);
                                    uint _24764;
                                    uint _24765;
                                    uint _24766;
                                    uint _24767;
                                    if (_24725)
                                    {
                                        _24764 = _24711;
                                        _24765 = _24713;
                                        _24766 = _24715;
                                        _24767 = _24717;
                                    }
                                    else
                                    {
                                        uint _31509;
                                        uint _31510;
                                        uint _31511;
                                        uint _31512;
                                        if (int(4294967295u) < int((_24694 | _24721) | _24706))
                                        {
                                            precise float _24730 = 0.5f - _24700;
                                            precise float _24732 = 0.5f - _24705;
                                            precise float _24733 = 0.5f - _24691;
                                            precise float _24734 = _24730 + float(int(_24706));
                                            precise float _24736 = _24732 + float(int(_24721));
                                            precise float _24737 = _24734 * _24734;
                                            precise float _24740 = _24733 + float(int(_24694));
                                            float _len2__24743 = mad(_24740, _24740, mad(_24736, _24736, _24737));
                                            float _24743 = (_len2__24743 > 0.0f) ? rsqrt(_len2__24743) : 0.0f;
                                            float _24749 = clamp(_24743 * _24740, 0.0f, 1.0f);
                                            float _24751 = asfloat(_24717);
                                            bool _24752 = _24749 > _24751;
                                            _31509 = _24752 ? _24694 : _24711;
                                            _31510 = _24752 ? _24706 : _24713;
                                            _31511 = _24752 ? _24721 : _24715;
                                            _31512 = asuint(max(_24749, _24751));
                                        }
                                        else
                                        {
                                            _31509 = _24711;
                                            _31510 = _24713;
                                            _31511 = _24715;
                                            _31512 = _24717;
                                        }
                                        _24764 = _31509;
                                        _24765 = _31510;
                                        _24766 = _31511;
                                        _24767 = _31512;
                                    }
                                    uint _24768 = 1u + _24694;
                                    bool _24769 = _24680 <= _24768;
                                    uint _24810;
                                    uint _24811;
                                    uint _24812;
                                    uint _24813;
                                    if (_24720 || (_24723 || _24769))
                                    {
                                        _24810 = _24764;
                                        _24811 = _24765;
                                        _24812 = _24766;
                                        _24813 = _24767;
                                    }
                                    else
                                    {
                                        uint _31505;
                                        uint _31506;
                                        uint _31507;
                                        uint _31508;
                                        if (int(4294967295u) < int((_24768 | _24721) | _24706))
                                        {
                                            precise float _24776 = 0.5f - _24700;
                                            precise float _24778 = 0.5f - _24705;
                                            precise float _24779 = 0.5f - _24691;
                                            precise float _24780 = _24776 + float(int(_24706));
                                            precise float _24782 = _24778 + float(int(_24721));
                                            precise float _24783 = _24780 * _24780;
                                            precise float _24786 = _24779 + float(int(_24768));
                                            float _len2__24789 = mad(_24786, _24786, mad(_24782, _24782, _24783));
                                            float _24789 = (_len2__24789 > 0.0f) ? rsqrt(_len2__24789) : 0.0f;
                                            float _24795 = clamp(_24789 * _24786, 0.0f, 1.0f);
                                            float _24797 = asfloat(_24767);
                                            bool _24798 = _24795 > _24797;
                                            _31505 = _24798 ? _24768 : _24764;
                                            _31506 = _24798 ? _24706 : _24765;
                                            _31507 = _24798 ? _24721 : _24766;
                                            _31508 = asuint(max(_24795, _24797));
                                        }
                                        else
                                        {
                                            _31505 = _24764;
                                            _31506 = _24765;
                                            _31507 = _24766;
                                            _31508 = _24767;
                                        }
                                        _24810 = _31505;
                                        _24811 = _31506;
                                        _24812 = _31507;
                                        _24813 = _31508;
                                    }
                                    uint _24814 = 1u + _24706;
                                    bool _24816 = _24673 <= _24814;
                                    uint _24857;
                                    uint _24858;
                                    uint _24859;
                                    uint _24860;
                                    if (_24722 || (_24723 || _24816))
                                    {
                                        _24857 = _24810;
                                        _24858 = _24811;
                                        _24859 = _24812;
                                        _24860 = _24813;
                                    }
                                    else
                                    {
                                        uint _31501;
                                        uint _31502;
                                        uint _31503;
                                        uint _31504;
                                        if (int(4294967295u) < int((_24694 | _24721) | _24814))
                                        {
                                            precise float _24823 = 0.5f - _24700;
                                            precise float _24825 = 0.5f - _24705;
                                            precise float _24826 = 0.5f - _24691;
                                            precise float _24827 = _24823 + float(int(_24814));
                                            precise float _24829 = _24825 + float(int(_24721));
                                            precise float _24830 = _24827 * _24827;
                                            precise float _24833 = _24826 + float(int(_24694));
                                            float _len2__24836 = mad(_24833, _24833, mad(_24829, _24829, _24830));
                                            float _24836 = (_len2__24836 > 0.0f) ? rsqrt(_len2__24836) : 0.0f;
                                            float _24842 = clamp(_24836 * _24833, 0.0f, 1.0f);
                                            float _24844 = asfloat(_24813);
                                            bool _24845 = _24842 > _24844;
                                            _31501 = _24845 ? _24694 : _24810;
                                            _31502 = _24845 ? _24814 : _24811;
                                            _31503 = _24845 ? _24721 : _24812;
                                            _31504 = asuint(max(_24842, _24844));
                                        }
                                        else
                                        {
                                            _31501 = _24810;
                                            _31502 = _24811;
                                            _31503 = _24812;
                                            _31504 = _24813;
                                        }
                                        _24857 = _31501;
                                        _24858 = _31502;
                                        _24859 = _31503;
                                        _24860 = _31504;
                                    }
                                    _24861 = (_24709 + 1u) + 1u;
                                    if (_24723 || (_24769 || _24816))
                                    {
                                        _24712 = _24857;
                                        _24714 = _24858;
                                        _24716 = _24859;
                                        _24718 = _24860;
                                    }
                                    else
                                    {
                                        uint _31497;
                                        uint _31498;
                                        uint _31499;
                                        uint _31500;
                                        if (int(4294967295u) < int((_24768 | _24721) | _24814))
                                        {
                                            precise float _24868 = 0.5f - _24700;
                                            precise float _24870 = 0.5f - _24705;
                                            precise float _24871 = 0.5f - _24691;
                                            precise float _24872 = _24868 + float(int(_24814));
                                            precise float _24874 = _24870 + float(int(_24721));
                                            precise float _24875 = _24872 * _24872;
                                            precise float _24878 = _24871 + float(int(_24768));
                                            float _len2__24881 = mad(_24878, _24878, mad(_24874, _24874, _24875));
                                            float _24881 = (_len2__24881 > 0.0f) ? rsqrt(_len2__24881) : 0.0f;
                                            float _24887 = clamp(_24881 * _24878, 0.0f, 1.0f);
                                            float _24889 = asfloat(_24860);
                                            bool _24890 = _24887 > _24889;
                                            _31497 = _24890 ? _24768 : _24857;
                                            _31498 = _24890 ? _24814 : _24858;
                                            _31499 = _24890 ? _24721 : _24859;
                                            _31500 = asuint(max(_24887, _24889));
                                        }
                                        else
                                        {
                                            _31497 = _24857;
                                            _31498 = _24858;
                                            _31499 = _24859;
                                            _31500 = _24860;
                                        }
                                        _24712 = _31497;
                                        _24714 = _31498;
                                        _24716 = _31499;
                                        _24718 = _31500;
                                    }
                                    uint _24710 = (_24861 + 1u) + 1u;
                                    uint _24708 = _24707 + 1u;
                                    if ((_24710 == 8u) || (_24708 >= 4096u))
                                    {
                                        break;
                                    }
                                    else
                                    {
                                        _24707 = _24708;
                                        _24709 = _24710;
                                        _24711 = _24712;
                                        _24713 = _24714;
                                        _24715 = _24716;
                                        _24717 = _24718;
                                        continue;
                                    }
                                }
                                uint _31494;
                                if (4294967295u != _24716)
                                {
                                    uint _24917 = ((_24712 + (((_24673 * uint(float(_24610))) * _24673) * _24680)) + (_24680 * _24714)) + ((_24680 * _24716) * _24673);
                                    h_rwbuf_171_384[min(_24917, 134217727u)] = 8.9683101716788292539118693330555e-44f.xxxx;
                                    _31494 = _24917;
                                }
                                else
                                {
                                    _31494 = _24610;
                                }
                                _31495 = _31494;
                            }
                            _31496 = _31495;
                            _33154 = true;
                        }
                        else
                        {
                            _31496 = _31330;
                            _33154 = false;
                        }
                        _24972 = _31496;
                        _33109 = _33108;
                        _31317 = _33154;
                    }
                    uint _31331;
                    uint _31337;
                    bool _33117;
                    if (_31317)
                    {
                        bool _24973 = 0u == _24481;
                        bool _24974 = 1023u == _24473;
                        uint _24988;
                        uint _24989;
                        uint _24990;
                        uint _24991;
                        uint _24992;
                        uint _24993;
                        uint _24994;
                        // (_24973 ? false : !_24974) is identically false inside if (_24973 || _24974)
                        {
                            _24988 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 39u)).x;
                            _24989 = 65535u;
                            _24990 = 0u;
                            _24991 = 3212836864u;
                            _24992 = 3212836864u;
                            _24993 = 0u;
                            _24994 = 3212836864u;
                        }
                        uint _28975;
                        uint _28976;
                        uint _28977;
                        uint _28978;
                        uint _28979;
                        uint _28980;
                        uint _28981;
                        bool _31321;
                        bool _33116;
                        if (_24973 || _24974)
                        {
                            _28975 = _24988;
                            _28976 = _24989;
                            _28977 = _24990;
                            _28978 = _24991;
                            _28979 = _24992;
                            _28980 = _24993;
                            _28981 = _24484;
                            _33116 = _33109;
                            _31321 = true;
                        }
                        else
                        {
                            uint4 _25005 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 24u));
                            uint _25006 = _25005.x;
                            uint4 _25021 = asuint(cbv_row(cb_171_672, cbo_171_672, 22u));
                            uint4 _25028 = asuint(cbv_row(cb_171_672, cbo_171_672, 23u));
                            uint4 _25035 = asuint(cbv_row(cb_171_672, cbo_171_672, 24u));
                            uint4 _25043 = asuint(cbv_row(cb_171_672, cbo_171_672, 25u));
                            float _25048 = asfloat(_24994);
                            precise float _25049 = _767 * _25048;
                            precise float _25050 = _25049 + _802;
                            precise float _25051 = _772 * _25048;
                            precise float _25052 = _25051 + _806;
                            uint _25057 = (12616645u * ((_24992 << 8u) >> 8u)) + 1013904223u;
                            uint _25061 = (12616645u * ((_24991 << 8u) >> 8u)) + 1013904223u;
                            precise float _25062 = _776 * _25048;
                            precise float _25063 = _25062 + _798;
                            precise float _25066 = asfloat(_25021.w) * _25050;
                            precise float _25069 = asfloat(_25021.x) * _25050;
                            precise float _25072 = asfloat(_25021.y) * _25050;
                            uint _25073 = 1013904223u + (((_25006 & 8u) & 16777215u) * 12616645u);
                            precise float _25075 = asfloat(_25028.w) * _25052;
                            precise float _25076 = _25075 + _25066;
                            uint _25078 = (_25061 << 8u) >> 8u;
                            uint _25080 = (_25073 << 8u) >> 8u;
                            uint _25082 = (_25078 * _25080) + _25057;
                            precise float _25084 = asfloat(_25028.x) * _25052;
                            precise float _25085 = _25084 + _25069;
                            precise float _25087 = asfloat(_25028.y) * _25052;
                            precise float _25088 = _25087 + _25072;
                            precise float _25090 = asfloat(_25021.z) * _25050;
                            precise float _25092 = asfloat(_25035.w) * _25063;
                            precise float _25093 = _25092 + _25076;
                            uint _25095 = (_25082 << 8u) >> 8u;
                            uint _25097 = (_25095 * _25080) + _25061;
                            precise float _25100 = asfloat(_25035.x) * _25063;
                            precise float _25101 = _25100 + _25085;
                            precise float _25103 = asfloat(_25028.z) * _25052;
                            precise float _25104 = _25103 + _25090;
                            precise float _25106 = asfloat(_25035.y) * _25063;
                            precise float _25107 = _25106 + _25088;
                            uint _25111 = (_25095 * ((_25097 << 8u) >> 8u)) + _25073;
                            precise float _25115 = asfloat(_25043.w) + _25093;
                            precise float _25117 = asfloat(_25035.z) * _25063;
                            precise float _25118 = _25117 + _25104;
                            precise float _25122 = asfloat(_25043.z) + _25118;
                            precise float _25124 = 1.0f / _25115;
                            precise float _25125 = 0.25f * _776;
                            float _25128 = _25125;
                            precise float _25137 = asfloat(_25043.y) + _25107;
                            precise float _25139 = asfloat(_25043.x) + _25101;
                            precise float _25140 = 0.25f * _772;
                            precise float _25143 = 0.25f * _767;
                            precise float _25147 = _25137 * _25124;
                            precise float _25148 = _25139 * _25124;
                            precise float _25149 = _25122 * _25124;
                            precise float _25151 = (-0.0f) - _25147;
                            precise float _25152 = _25151 * 0.5f;
                            precise float _25153 = _25152 + 0.5f;
                            uint _25154 = asuint(_25153);
                            precise float _25155 = _25148 * 0.5f;
                            precise float _25156 = _25155 + 0.5f;
                            uint _25157 = asuint(_25156);
                            precise float _25158 = 5.9604644775390625e-08f * float(16777215u & ((((((_25097 >> 12u) ^ _25097) << 8u) >> 8u) * ((((_25111 >> 12u) ^ _25111) << 8u) >> 8u)) + ((_25082 >> 12u) ^ _25082)));
                            uint _25176;
                            if (_260)
                            {
                                _25176 = (asfloat(asuint(cbv_row(cb_204_4128, cbo_204_4128, 47u)).w) > _25158) ? 4294967295u : 0u;
                            }
                            else
                            {
                                _25176 = 4294967295u;
                            }
                            bool _25177 = 4294967295u == _25176;
                            uint _25197;
                            if (_216.y == 0u)
                            {
                                _25197 = 0u;
                            }
                            else
                            {
                                _25197 = (_25177 && ((0.0f < _25149) && ((clamp(max(_25156, _25156), 0.0f, 1.0f) == _25156) && (clamp(max(_25153, _25153), 0.0f, 1.0f) == _25153)))) ? 4294967295u : 0u;
                            }
                            uint _25697;
                            uint _25698;
                            uint _25699;
                            if (4294967295u == _25197)
                            {
                                float _25223 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (8u >> 2u) * 4 + 0)));
                                uint tl_204_3008 = _50.Load<uint>(((((_204 + 3008u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                uint s_204_3008 = min(tl_204_3008, 999999u);
                                Texture2D<float4> h_tex2d_204_3008 = heap_tex2d(s_204_3008);
                                float4 _25232 = h_tex2d_204_3008.GatherRed(_71, float2(_25156, _25153));
                                float _25233 = _25232.x;
                                float _25235 = _25232.y;
                                float _25237 = _25232.z;
                                float _25239 = _25232.w;
                                precise float _25241 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (12u >> 2u) * 4 + 0))) + 1.0f;
                                float _25247 = min(_25233, _25235);
                                float _25254 = min(_25247, _25237);
                                float _25256 = asfloat(_24989);
                                precise float _25257 = _772 * _25256;
                                float _25264 = asfloat(_24988);
                                precise float _25265 = _767 * _25264;
                                precise float _25266 = _25265 + _25257;
                                precise float _25267 = _25241 - (min(_25254, _25239));
                                float _25268 = asfloat(_24990);
                                precise float _25269 = _776 * _25268;
                                precise float _25270 = _25269 + _25266;
                                precise float _25271 = 1.0f / _25267;
                                precise float _25272 = _25223 * _25271;
                                precise float _25273 = (-0.0f) - _25223;
                                precise float _25274 = _25273 * _25271;
                                precise float _25275 = _25274 + _25115;
                                precise float _25276 = 0.100000001490116119384765625f * _25272;
                                precise float _25279 = 0.00999999977648258209228515625f * _25158;
                                precise float _25284 = asfloat(_25177 ? 1065353216u : 0u) * asfloat((abs(_25275) < _25276) ? 1065353216u : 0u);
                                uint _25389;
                                if (_25270 > _25279)
                                {
                                    precise float _25318 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (68u >> 2u) * 4 + 0))) * _25156;
                                    precise float _25319 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (72u >> 2u) * 4 + 0))) * _25153;
                                    uint tl_171_288 = _50.Load<uint>(((((_171 + 288u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                    uint s_171_288 = min(tl_171_288, 999999u);
                                    Texture2D<float4> h_tex2d_171_288 = heap_tex2d(s_171_288);
                                    float4 _25322 = h_tex2d_171_288.Load(int3(uint2(uint(int(_25318)), uint(int(_25319))), 0u));
                                    precise float _25327 = 255.0f * _25322.x;
                                    precise float _25329 = 255.0f * _25322.y;
                                    precise float _25330 = 255.0f * _25322.z;
                                    uint _25335 = (uint(_25329) << 8u) | uint(_25327);
                                    precise float _25343 = 0.00024420025874860584735870361328125f * float(4095u & _25335);
                                    precise float _25344 = 0.00024420025874860584735870361328125f * float((((uint(_25330) << 16u) | _25335) >> 12u) & 4095u);
                                    precise float _25345 = _25343 * 2.0f;
                                    precise float _25346 = _25345 + (-1.0f);
                                    precise float _25347 = _25344 * 2.0f;
                                    precise float _25348 = _25347 + (-1.0f);
                                    precise float _25350 = 1.0f - abs(_25346);
                                    precise float _25353 = _25350 - abs(_25348);
                                    precise float _25354 = (-0.0f) - _25353;
                                    float _25360 = clamp(max(_25354, _25354), 0.0f, 1.0f);
                                    precise float _25361 = (-0.0f) - _25360;
                                    precise float _25364 = _25348 + ((0.0f <= _25348) ? _25361 : _25360);
                                    precise float _25366 = _25346 + ((0.0f <= _25346) ? _25361 : _25360);
                                    precise float _25367 = _25364 * _25364;
                                    precise float _25368 = _25366 * _25366;
                                    precise float _25369 = _25368 + _25367;
                                    precise float _25370 = _25353 * _25353;
                                    precise float _25371 = _25370 + _25369;
                                    float _25372 = rsqrt(_25371);
                                    precise float _25373 = _25364 * _25372;
                                    precise float _25374 = _25366 * _25372;
                                    precise float _25375 = _25353 * _25372;
                                    precise float _25376 = _25373 * _772;
                                    precise float _25377 = (-0.0f) - _767;
                                    precise float _25378 = (-0.0f) - _25376;
                                    precise float _25379 = _25374 * _25377;
                                    precise float _25380 = _25379 + _25378;
                                    precise float _25381 = (-0.0f) - _25375;
                                    precise float _25382 = _776 * _25381;
                                    precise float _25383 = _25382 + _25380;
                                    precise float _25387 = _25284 * asfloat((0.0f < _25383) ? 1065353216u : 0u);
                                    _25389 = asuint(_25387);
                                }
                                else
                                {
                                    _25389 = asuint(_25284);
                                }
                                uint _25393 = 1013904223u + (((_25006 & 7u) & 16777215u) * 12616645u);
                                uint _25395 = (_25393 << 8u) >> 8u;
                                uint _25397 = (_25078 * _25395) + _25057;
                                uint _25399 = (_25397 << 8u) >> 8u;
                                uint _25401 = (_25399 * _25395) + _25061;
                                uint _25406 = (_25399 * ((_25401 << 8u) >> 8u)) + _25393;
                                uint _25412 = ((_191 + 3u) << 4u) | 8u;
                                uint4 _25424 = asuint(cbv_row(cb_204_4128, cbo_204_4128, _25412 >> 4u));
                                uint _25426 = (_25412 >> 2u) & 3u;
                                precise float _25444 = _25156 * 2.0f;
                                precise float _25445 = _25444 + (-1.0f);
                                precise float _25446 = _25153 * 2.0f;
                                precise float _25447 = _25446 + (-1.0f);
                                float _25449 = abs(_25445);
                                float _25450 = abs(_25447);
                                float _25459 = max(_25449, _25450);
                                uint _25460 = asuint(_25459);
                                precise float _25463 = asfloat((_25426 == 3u) ? _25424.w : ((_25426 == 2u) ? _25424.z : ((_25426 == 1u) ? _25424.y : _25424.x))) * (-2.0f);
                                precise float _25464 = _25463 + 1.0f;
                                precise float _25465 = (-5.9604644775390625e-08f) * float(16777215u & ((((((_25401 >> 12u) ^ _25401) << 8u) >> 8u) * ((((_25406 >> 12u) ^ _25406) << 8u) >> 8u)) + ((_25397 >> 12u) ^ _25397)));
                                precise float _25467 = 0.100000001490116119384765625f * _25465;
                                precise float _25468 = _25467 + _25464;
                                uint _25469 = asuint(_25468);
                                precise float _25474 = asfloat(_25389) * asfloat((_25459 < _25468) ? 1065353216u : 0u);
                                uint _31488;
                                uint _31489;
                                uint _31490;
                                if (0.0f < _25474)
                                {
                                    uint _25670;
                                    uint _25671;
                                    uint _25672;
                                    if (_260)
                                    {
                                        uint _31491;
                                        uint _31492;
                                        uint _31493;
                                        if (asuint(cbv_row(cb_204_4128, cbo_204_4128, 42u)).z != 0u)
                                        {
                                            _31491 = 1u;
                                            _31492 = _25460;
                                            _31493 = _25469;
                                        }
                                        else
                                        {
                                            uint tl_204_2112 = _50.Load<uint>(((((_204 + 2112u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                            uint s_204_2112 = min(tl_204_2112, 999999u);
                                            Texture2D<float4> h_tex2d_204_2112 = heap_tex2d(s_204_2112);
                                            float4 _25518 = h_tex2d_204_2112.SampleLevel(_71, float2(_25156, _25153), 0.0f);
                                            precise float _25522 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_624 >> 2u) * 4 + 0))) * _25518.x;
                                            precise float _25523 = _25522 + _25156;
                                            precise float _25525 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_630 >> 2u) * 4 + 0))) * _25518.y;
                                            precise float _25526 = _25525 + _25153;
                                            bool _25538 = clamp(max(_25523, _25523), 0.0f, 1.0f) == _25523;
                                            bool _25539 = clamp(max(_25526, _25526), 0.0f, 1.0f) == _25526;
                                            uint _25666;
                                            uint _25667;
                                            if (_25538 ? (!_25539) : true)
                                            {
                                                _25666 = 0u;
                                                _25667 = _25469;
                                            }
                                            else
                                            {
                                                uint tl_171_256 = _50.Load<uint>(((((_171 + 256u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                                uint s_171_256 = min(tl_171_256, 999999u);
                                                Texture2D<float4> h_tex2d_171_256 = heap_tex2d(s_171_256);
                                                float4 _25568 = h_tex2d_171_256.GatherRed(_71, float2(_25523, _25526));
                                                float _25574 = asfloat(asuint(cbv_row(cb_204_4128, cbo_204_4128, 48u)).y);
                                                precise float _25575 = abs(_25568.x) + _25574;
                                                precise float _25578 = abs(_25568.y) + _25574;
                                                precise float _25581 = abs(_25568.z) + _25574;
                                                precise float _25584 = abs(_25568.w) + _25574;
                                                precise float _25616 = _25575 - _25272;
                                                precise float _25617 = 1.0f / (max(9.9999997473787516355514526367188e-06f, _25575));
                                                precise float _25618 = _25578 - _25272;
                                                precise float _25619 = _25581 - _25272;
                                                precise float _25620 = _25584 - _25272;
                                                precise float _25621 = 1.0f / (max(9.9999997473787516355514526367188e-06f, _25581));
                                                precise float _25622 = 1.0f / (max(9.9999997473787516355514526367188e-06f, _25578));
                                                precise float _25624 = abs(_25616) * _25617;
                                                precise float _25626 = 1.0f / (max(9.9999997473787516355514526367188e-06f, _25584));
                                                precise float _25628 = abs(_25619) * _25621;
                                                precise float _25631 = abs(_25618) * _25622;
                                                uint _25632 = asuint(_25631);
                                                precise float _25634 = abs(_25620) * _25626;
                                                float _25641 = min(_25624, _25631);
                                                float _25648 = min(_25641, _25628);
                                                _25666 = (_25538 && (_25539 && (0.5f > asfloat((_25538 && (_25539 && (0.125f < (min(_25648, _25634))))) ? 1065353216u : 0u)))) ? 4294967295u : 0u;
                                                _25667 = _25632;
                                            }
                                            _31491 = uint(4294967295u == _25666);
                                            _31492 = _25666;
                                            _31493 = _25667;
                                        }
                                        _25670 = _31491;
                                        _25671 = _31492;
                                        _25672 = _31493;
                                    }
                                    else
                                    {
                                        _25670 = 1u;
                                        _25671 = _25460;
                                        _25672 = _25469;
                                    }
                                    bool _25673 = 0u != _25670;
                                    precise float _25675 = asfloat(_24486) * _25256;
                                    precise float _25680 = asfloat(_24487) * _25264;
                                    precise float _25681 = _25680 + asfloat(_25673 ? asuint(_25675) : _24989);
                                    precise float _25686 = asfloat(_24485) * _25268;
                                    precise float _25687 = _25686 + asfloat(_25673 ? asuint(_25681) : _24989);
                                    _31488 = uint(_25673 && (0.100000001490116119384765625f <= _25687));
                                    _31489 = _25671;
                                    _31490 = _25672;
                                }
                                else
                                {
                                    _31488 = 0u;
                                    _31489 = _25460;
                                    _31490 = _25469;
                                }
                                _25697 = _31488;
                                _25698 = _31489;
                                _25699 = _31490;
                            }
                            else
                            {
                                _25697 = 0u;
                                _25698 = _25057;
                                _25699 = asuint(_25158);
                            }
                            uint _28342;
                            uint _28343;
                            uint _28344;
                            uint _28345;
                            uint _28346;
                            bool _31323;
                            bool _33115;
                            if (0u == _25697)
                            {
                                uint _25701 = 16383u & _24474;
                                uint _25702 = _25701 * 116u;
                                uint _25715 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, (_25702 >> 2u) * 4 + 0))));
                                uint _25864;
                                uint _25865;
                                if (4290772992u > _25715)
                                {
                                    uint _25731 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_25702 + 4u) >> 2u) * 4 + 0))));
                                    uint _25753;
                                    uint _25754;
                                    if (_216.x == 0u)
                                    {
                                        _25753 = 65535u;
                                        _25754 = _25701;
                                    }
                                    else
                                    {
                                        uint _25749;
                                        uint _25750;
                                        if (_597)
                                        {
                                            uint _31486;
                                            uint _31487;
                                            if ((asuint(cbv_row(cb_204_4128, cbo_204_4128, 44u)).x & (1u << ((_191 & 31u) & 31u))) != 0u)
                                            {
                                                _31486 = 65535u;
                                                _31487 = _25701;
                                            }
                                            else
                                            {
                                                _31486 = _25701;
                                                _31487 = 65535u;
                                            }
                                            _25749 = _31486;
                                            _25750 = _31487;
                                        }
                                        else
                                        {
                                            _25749 = _25701;
                                            _25750 = _25698;
                                        }
                                        _25753 = _25749;
                                        _25754 = (!_597) ? 65535u : _25750;
                                    }
                                    if (!((0u != ((_25731 & 512u) | _696)) ? (!(0u == (272u & _25731))) : true))
                                    {
                                        uint _25763 = 32767u & _24475;
                                        bool _25765 = 0u == _24477;
                                        uint _25786;
                                        if (_25765)
                                        {
                                            uint tl_171_160 = _50.Load<uint>(((((_171 + 160u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                            uint s_171_160 = min(tl_171_160, 999999u);
                                            ByteAddressBuffer h_srv_raw_171_160 = heap_srv_raw(s_171_160);
                                            uint sh_171_160 = view_shifts.Load<uint>(min(s_171_160, 2097151u) * 4);
                                            _25786 = asuint(asfloat(h_srv_raw_171_160.Load<uint>(shifted_by(sh_171_160, (((_25763 * 64u) + 48u) >> 2u) * 4 + 0))));
                                        }
                                        else
                                        {
                                            _25786 = _25763;
                                        }
                                        uint _25805;
                                        if (_25765)
                                        {
                                            _25805 = _25786;
                                        }
                                        else
                                        {
                                            uint tl_171_0 = _50.Load<uint>((((_171 >> 5u) << 2u) >> 2u) * 4 + 0);
                                            uint s_171_0 = min(tl_171_0, 999999u);
                                            ByteAddressBuffer h_srv_raw_171_0 = heap_srv_raw(s_171_0);
                                            uint sh_171_0 = view_shifts.Load<uint>(min(s_171_0, 2097151u) * 4);
                                            _25805 = asuint(asfloat(h_srv_raw_171_0.Load<uint>(shifted_by(sh_171_0, (min(((_25786 * 64u) + 48u), 2147483584u) >> 2u) * 4 + 0))));
                                        }
                                        if (0u != ((_25805 & 1073741824u) | (1u & _25715)))
                                        {
                                            uint _25822 = (_25805 >> 10u) & 8191u;
                                            uint _25855 = _25822 * 8u;
                                            uint tl_171_416 = _50.Load<uint>(((((_171 + 416u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                            uint s_171_416 = min(tl_171_416, 999999u);
                                            RWByteAddressBuffer h_uav_raw_171_416 = heap_uav_raw(s_171_416);
                                            uint sh_171_416 = view_shifts.Load<uint>(min(s_171_416, 2097151u) * 4);
                                            uint tl_204_32 = _50.Load<uint>(((((_204 + 32u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                            uint s_204_32 = min(tl_204_32, 999999u);
                                            ByteAddressBuffer h_srv_raw_204_32 = heap_srv_raw(s_204_32);
                                            h_uav_raw_171_416.Store<uint>(shifted_by(sh_171_416, (_25855 >> 2u) * 4 + 0), asuint(asfloat(h_srv_raw_204_32.Load<uint>((((_25822 * 68u) + 24u) >> 2u) * 4 + 0))));
                                            h_uav_raw_171_416.Store<uint>(shifted_by(sh_171_416, ((_25855 + 4u) >> 2u) * 4 + 0), asuint(cbv_row(cb_204_4128, cbo_204_4128, 48u)).z);
                                        }
                                    }
                                    _25864 = _25754;
                                    _25865 = _25753;
                                }
                                else
                                {
                                    _25864 = 65535u;
                                    _25865 = 65535u;
                                }
                                float _25892 = asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1600u >> 2u) * 4 + 0)));
                                precise float _25898 = _25050 - _25143;
                                precise float _25899 = _25063 - _25128;
                                precise float _25900 = _25052 - _25140;
                                uint _25902 = asuint(mad(_25892, _25898, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1588u >> 2u) * 4 + 0)))));
                                uint _25906 = asuint(mad(_25892, _25900, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1592u >> 2u) * 4 + 0)))));
                                uint _25909;
                                uint _25911;
                                _25909 = 0u;
                                _25911 = asuint(mad(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1680u >> 2u) * 4 + 0))), _25899, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1596u >> 2u) * 4 + 0)))));
                                bool _31325;
                                bool _33110;
                                uint _25907 = 0u;
                                uint _25913 = _25906;
                                uint _25915 = _25902;
                                float _25917;
                                float _25920;
                                float _25923;
                                uint _25926;
                                uint _25927;
                                uint _25928;
                                bool _25931;
                                for (;;)
                                {
                                    _25917 = asfloat(_25915);
                                    _25920 = asfloat(_25913);
                                    _25923 = asfloat(_25911);
                                    _25926 = 2147483647u & _25915;
                                    _25927 = 2147483647u & _25913;
                                    _25928 = 2147483647u & _25911;
                                    _25931 = (abs(_25917) >= 1.0f) ? false : ((abs(_25920) >= 1.0f) ? false : (!(abs(_25923) >= 1.0f)));
                                    uint _25948;
                                    if (_25931)
                                    {
                                        _25948 = 0u;
                                    }
                                    else
                                    {
                                        _25948 = ((asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1840u >> 2u) * 4 + 0)))) + 4294967295u) > _25909) ? 4294967295u : 0u;
                                    }
                                    if (4294967295u == _25948)
                                    {
                                        uint _25910 = _25909 + 1u;
                                        uint _28933 = _25910 << 4u;
                                        uint _28934 = _28933 + 1588u;
                                        float _28965 = asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_28934 + 12u), 2147483584u) >> 2u) * 4 + 0)));
                                        uint _25908 = _25907 + 1u;
                                        if (_25908 < 4096u)
                                        {
                                            _25907 = _25908;
                                            _25909 = _25910;
                                            _25911 = asuint(mad(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_28933 + 1680u), 2147483584u) >> 2u) * 4 + 0))), _25899, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_28934 + 8u), 2147483584u) >> 2u) * 4 + 0)))));
                                            _25913 = asuint(mad(_28965, _25900, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min((_28934 + 4u), 2147483584u) >> 2u) * 4 + 0)))));
                                            _25915 = asuint(mad(_28965, _25898, asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (min(_28934, 2147483584u) >> 2u) * 4 + 0)))));
                                            continue;
                                        }
                                        else
                                        {
                                            _33110 = true;
                                            _31325 = false;
                                            break;
                                        }
                                    }
                                    else
                                    {
                                        _33110 = false;
                                        _31325 = true;
                                        break;
                                    }
                                }
                                uint _31369;
                                uint _31373;
                                uint _31377;
                                uint _31381;
                                uint _31385;
                                bool _33114;
                                bool _33160;
                                if (_31325)
                                {
                                    uint _26307;
                                    uint _26308;
                                    uint _26309;
                                    uint _26310;
                                    uint _26311;
                                    if ((1.0f < asfloat(_25926)) || ((1.0f < asfloat(_25927)) || (1.0f < asfloat(_25928))))
                                    {
                                        _26307 = _25911;
                                        _26308 = _24484;
                                        _26309 = _25699;
                                        _26310 = _24485;
                                        _26311 = _24486;
                                    }
                                    else
                                    {
                                        uint _25970 = asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1420u >> 2u) * 4 + 0))));
                                        uint _25976 = asuint(asfloat(h_srv_raw_204_800.Load<uint>(shifted_by(sh_204_800, (1424u >> 2u) * 4 + 0))));
                                        float _25977 = mad(_25923, 0.5f, 0.5f);
                                        float _25978 = mad(_25917, 0.5f, 0.5f);
                                        float _25979 = float(_25976);
                                        float _25980 = float(_25970);
                                        precise float _25982 = _25979 * _25977;
                                        float _25986 = _25982;
                                        float _25987 = mad(_25920, 0.5f, 0.5f);
                                        uint _25989 = uint(int(mad(_25979, _25977, -0.5f)));
                                        precise float _25991 = _25980 * _25987;
                                        bool _25992 = _25980 == 0.0f;
                                        float _25995 = _25991;
                                        uint _25996 = uint(int(mad(_25980, _25978, -0.5f)));
                                        precise float _25997 = _25980 * _25978;
                                        float _26000 = _25997;
                                        uint _26001 = uint(int(mad(_25980, _25987, -0.5f)));
                                        uint _26088;
                                        uint _26155;
                                        uint _26222;
                                        uint _26007;
                                        uint _26009;
                                        uint _26011;
                                        uint _26013;
                                        uint _26015;
                                        uint _26017;
                                        uint _26002 = 0u;
                                        uint _26004 = 0u;
                                        uint _26006 = 4294967295u;
                                        uint _26008 = 4294967295u;
                                        uint _26010 = 4294967295u;
                                        uint _26012 = 0u;
                                        uint _26014 = _24485;
                                        uint _26016 = _24486;
                                        bool _26019;
                                        uint _26020;
                                        bool _26021;
                                        bool _26022;
                                        bool _26024;
                                        for (;;)
                                        {
                                            _26019 = _25970 <= _26001;
                                            _26020 = (_26004 >> 2u) + _25996;
                                            _26021 = _25976 <= _25989;
                                            _26022 = _25970 <= _26020;
                                            _26024 = _26019 || (_26021 || _26022);
                                            uint _26082;
                                            uint _26083;
                                            uint _26084;
                                            uint _26085;
                                            uint _26086;
                                            uint _26087;
                                            if (_26024)
                                            {
                                                _26082 = _26006;
                                                _26083 = _26008;
                                                _26084 = _26010;
                                                _26085 = _26012;
                                                _26086 = _26014;
                                                _26087 = _26016;
                                            }
                                            else
                                            {
                                                uint _31480;
                                                uint _31481;
                                                uint _31482;
                                                uint _31483;
                                                uint _31484;
                                                uint _31485;
                                                if (int(4294967295u) < int((_25989 | _26020) | _26001))
                                                {
                                                    precise float _26029 = 0.5f - _25995;
                                                    precise float _26031 = 0.5f - _26000;
                                                    precise float _26032 = 0.5f - _25986;
                                                    precise float _26033 = _26029 + float(int(_26001));
                                                    precise float _26035 = _26031 + float(int(_26020));
                                                    precise float _26036 = _26033 * _26033;
                                                    precise float _26039 = _26032 + float(int(_25989));
                                                    float _len2__26042 = mad(_26039, _26039, mad(_26035, _26035, _26036));
                                                    float _26042 = (_len2__26042 > 0.0f) ? rsqrt(_len2__26042) : 0.0f;
                                                    float _26051 = _26042 * _26035;
                                                    float _26067 = clamp(mad(_26042 * _26039, -_776, mad(-_767, _26051, -_772 * (_26042 * _26033))), 0.0f, 1.0f);
                                                    float _26069 = asfloat(_26012);
                                                    bool _26070 = _26067 > _26069;
                                                    _31480 = _26070 ? _25989 : _26006;
                                                    _31481 = _26070 ? _26001 : _26008;
                                                    _31482 = _26070 ? _26020 : _26010;
                                                    _31483 = asuint(max(_26067, _26069));
                                                    _31484 = asuint(_26051);
                                                    _31485 = asuint(_26042);
                                                }
                                                else
                                                {
                                                    _31480 = _26006;
                                                    _31481 = _26008;
                                                    _31482 = _26010;
                                                    _31483 = _26012;
                                                    _31484 = _26014;
                                                    _31485 = _26016;
                                                }
                                                _26082 = _31480;
                                                _26083 = _31481;
                                                _26084 = _31482;
                                                _26085 = _31483;
                                                _26086 = _31484;
                                                _26087 = _31485;
                                            }
                                            _26088 = 1u + _25989;
                                            bool _26089 = _25976 <= _26088;
                                            uint _26149;
                                            uint _26150;
                                            uint _26151;
                                            uint _26152;
                                            uint _26153;
                                            uint _26154;
                                            if (_26019 || (_26022 || _26089))
                                            {
                                                _26149 = _26082;
                                                _26150 = _26083;
                                                _26151 = _26084;
                                                _26152 = _26085;
                                                _26153 = _26086;
                                                _26154 = _26087;
                                            }
                                            else
                                            {
                                                uint _31474;
                                                uint _31475;
                                                uint _31476;
                                                uint _31477;
                                                uint _31478;
                                                uint _31479;
                                                if (int(4294967295u) < int((_26088 | _26020) | _26001))
                                                {
                                                    precise float _26096 = 0.5f - _25995;
                                                    precise float _26098 = 0.5f - _26000;
                                                    precise float _26099 = 0.5f - _25986;
                                                    precise float _26100 = _26096 + float(int(_26001));
                                                    precise float _26102 = _26098 + float(int(_26020));
                                                    precise float _26103 = _26100 * _26100;
                                                    precise float _26106 = _26099 + float(int(_26088));
                                                    float _len2__26110 = mad(_26106, _26106, mad(_26102, _26102, _26103));
                                                    float _26110 = (_len2__26110 > 0.0f) ? rsqrt(_len2__26110) : 0.0f;
                                                    float _26118 = _26110 * _26102;
                                                    float _26134 = clamp(mad(_26110 * _26106, -_776, mad(-_767, _26118, -_772 * (_26110 * _26100))), 0.0f, 1.0f);
                                                    float _26136 = asfloat(_26085);
                                                    bool _26137 = _26134 > _26136;
                                                    _31474 = _26137 ? _26088 : _26082;
                                                    _31475 = _26137 ? _26001 : _26083;
                                                    _31476 = _26137 ? _26020 : _26084;
                                                    _31477 = asuint(max(_26134, _26136));
                                                    _31478 = asuint(_26106);
                                                    _31479 = asuint(_26118);
                                                }
                                                else
                                                {
                                                    _31474 = _26082;
                                                    _31475 = _26083;
                                                    _31476 = _26084;
                                                    _31477 = _26085;
                                                    _31478 = _26086;
                                                    _31479 = _26087;
                                                }
                                                _26149 = _31474;
                                                _26150 = _31475;
                                                _26151 = _31476;
                                                _26152 = _31477;
                                                _26153 = _31478;
                                                _26154 = _31479;
                                            }
                                            _26155 = 1u + _26001;
                                            bool _26157 = _25970 <= _26155;
                                            uint _26216;
                                            uint _26217;
                                            uint _26218;
                                            uint _26219;
                                            uint _26220;
                                            uint _26221;
                                            if (_26021 || (_26022 || _26157))
                                            {
                                                _26216 = _26149;
                                                _26217 = _26150;
                                                _26218 = _26151;
                                                _26219 = _26152;
                                                _26220 = _26153;
                                                _26221 = _26154;
                                            }
                                            else
                                            {
                                                uint _26161 = (_25989 | _26020) | _26155;
                                                uint _31468;
                                                uint _31469;
                                                uint _31470;
                                                uint _31471;
                                                uint _31472;
                                                uint _31473;
                                                if (int(4294967295u) < int(_26161))
                                                {
                                                    precise float _26164 = 0.5f - _25995;
                                                    precise float _26166 = 0.5f - _26000;
                                                    precise float _26167 = 0.5f - _25986;
                                                    precise float _26168 = _26164 + float(int(_26155));
                                                    precise float _26170 = _26166 + float(int(_26020));
                                                    precise float _26171 = _26168 * _26168;
                                                    precise float _26174 = _26167 + float(int(_25989));
                                                    float _len2__26177 = mad(_26174, _26174, mad(_26170, _26170, _26171));
                                                    float _26177 = (_len2__26177 > 0.0f) ? rsqrt(_len2__26177) : 0.0f;
                                                    float _26189 = _26177 * _26174;
                                                    float _26201 = clamp(mad(_26189, -_776, mad(-_767, _26177 * _26170, -_772 * (_26177 * _26168))), 0.0f, 1.0f);
                                                    uint _26202 = asuint(_26201);
                                                    float _26203 = asfloat(_26152);
                                                    bool _26204 = _26201 > _26203;
                                                    _31468 = _26204 ? _25989 : _26149;
                                                    _31469 = _26204 ? _26155 : _26150;
                                                    _31470 = _26204 ? _26020 : _26151;
                                                    _31471 = asuint(max(_26201, _26203));
                                                    _31472 = _26202;
                                                    _31473 = asuint(_26189);
                                                }
                                                else
                                                {
                                                    _31468 = _26149;
                                                    _31469 = _26150;
                                                    _31470 = _26151;
                                                    _31471 = _26152;
                                                    _31472 = _26161;
                                                    _31473 = _26154;
                                                }
                                                _26216 = _31468;
                                                _26217 = _31469;
                                                _26218 = _31470;
                                                _26219 = _31471;
                                                _26220 = _31472;
                                                _26221 = _31473;
                                            }
                                            _26222 = (_26004 + 1u) + 1u;
                                            if (_26022 || (_26089 || _26157))
                                            {
                                                _26007 = _26216;
                                                _26009 = _26217;
                                                _26011 = _26218;
                                                _26013 = _26219;
                                                _26015 = _26220;
                                                _26017 = _26221;
                                            }
                                            else
                                            {
                                                uint _26226 = (_26088 | _26020) | _26155;
                                                uint _31462;
                                                uint _31463;
                                                uint _31464;
                                                uint _31465;
                                                uint _31466;
                                                uint _31467;
                                                if (int(4294967295u) < int(_26226))
                                                {
                                                    precise float _26229 = 0.5f - _25995;
                                                    precise float _26231 = 0.5f - _26000;
                                                    precise float _26232 = 0.5f - _25986;
                                                    precise float _26233 = _26229 + float(int(_26155));
                                                    precise float _26235 = _26231 + float(int(_26020));
                                                    precise float _26236 = _26233 * _26233;
                                                    precise float _26239 = _26232 + float(int(_26088));
                                                    float _len2__26242 = mad(_26239, _26239, mad(_26235, _26235, _26236));
                                                    float _26242 = (_len2__26242 > 0.0f) ? rsqrt(_len2__26242) : 0.0f;
                                                    float _26254 = _26242 * _26239;
                                                    float _26266 = clamp(mad(_26254, -_776, mad(-_767, _26242 * _26235, -_772 * (_26242 * _26233))), 0.0f, 1.0f);
                                                    uint _26267 = asuint(_26266);
                                                    float _26268 = asfloat(_26219);
                                                    bool _26269 = _26266 > _26268;
                                                    _31462 = _26269 ? _26088 : _26216;
                                                    _31463 = _26269 ? _26155 : _26217;
                                                    _31464 = _26269 ? _26020 : _26218;
                                                    _31465 = asuint(max(_26266, _26268));
                                                    _31466 = _26267;
                                                    _31467 = asuint(_26254);
                                                }
                                                else
                                                {
                                                    _31462 = _26216;
                                                    _31463 = _26217;
                                                    _31464 = _26218;
                                                    _31465 = _26219;
                                                    _31466 = _26226;
                                                    _31467 = _26221;
                                                }
                                                _26007 = _31462;
                                                _26009 = _31463;
                                                _26011 = _31464;
                                                _26013 = _31465;
                                                _26015 = _31466;
                                                _26017 = _31467;
                                            }
                                            uint _26005 = (_26222 + 1u) + 1u;
                                            uint _26003 = _26002 + 1u;
                                            if ((_26005 == 8u) || (_26003 >= 4096u))
                                            {
                                                break;
                                            }
                                            else
                                            {
                                                _26002 = _26003;
                                                _26004 = _26005;
                                                _26006 = _26007;
                                                _26008 = _26009;
                                                _26010 = _26011;
                                                _26012 = _26013;
                                                _26014 = _26015;
                                                _26016 = _26017;
                                                continue;
                                            }
                                        }
                                        uint _31457;
                                        uint _31458;
                                        uint _31459;
                                        uint _31460;
                                        uint _31461;
                                        if (4294967295u != _26011)
                                        {
                                            h_rwbuf_171_384[min((((_26007 + (((_25970 * uint(float(_25909))) * _25970) * _25976)) + (_25976 * _26009)) + ((_25976 * _26011) * _25970)), 134217727u)] = 8.9683101716788292539118693330555e-44f.xxxx;
                                            _31457 = 64u;
                                            _31458 = _26088;
                                            _31459 = _26155;
                                            _31460 = _26015;
                                            _31461 = _26017;
                                        }
                                        else
                                        {
                                            _31457 = _25989;
                                            _31458 = _26088;
                                            _31459 = _26155;
                                            _31460 = _26015;
                                            _31461 = _26017;
                                        }
                                        _26307 = _31457;
                                        _26308 = _31458;
                                        _26309 = _31459;
                                        _26310 = _31460;
                                        _26311 = _31461;
                                    }
                                    uint _31368;
                                    uint _31372;
                                    uint _31376;
                                    uint _31380;
                                    uint _31384;
                                    bool _33113;
                                    bool _33159;
                                    if (0u == _24477)
                                    {
                                        bool _26313 = 500.0f > _623;
                                        uint _31367;
                                        uint _31371;
                                        uint _31375;
                                        uint _31379;
                                        uint _31383;
                                        bool _33112;
                                        bool _33158;
                                        if (_736 ? (_24499 ? false : (!_26313)) : true)
                                        {
                                            _31367 = _25864;
                                            _31371 = _25865;
                                            _31375 = 0u;
                                            _31379 = _26307;
                                            _31383 = 0u;
                                            _33112 = _33110;
                                            _33158 = true;
                                        }
                                        else
                                        {
                                            // (dead walk address arithmetic stripped)
                                            uint _26378;
                                            uint _26731;
                                            uint _26380;
                                            uint _26382;
                                            uint _26384;
                                            uint _26386;
                                            uint _26388;
                                            uint _26390;
                                            uint _26392;
                                            uint _26394;
                                            uint _26396;
                                            uint _26398;
                                            uint _26400;
                                            uint _26402;
                                            uint _26404;
                                            uint _26406;
                                            uint _26408;
                                            uint _26410;
                                            uint _26412;
                                            uint _26414;
                                            uint _26416;
                                            uint _26418;
                                            uint _26420;
                                            uint _26422;
                                            uint _26424;
                                            uint _26426;
                                            uint _26428;
                                            bool _31327;
                                            bool _33111;
                                            // Site 7 (console E 0xA338, X 0xAAB8): the walk as a host ray query of structure view 2 (t250).
                                            // Ray: origin (_803, _807, _799), direction (_768, _773, _777), t max _26379, t min 0, mask
                                            // 0xFF, no culling, every triangle non-opaque (state bits 4-5 = 2). Its inline body: a
                                            // front face (kind 0xFE) is not taken and keeps the nearest front t in _26381; a back face
                                            // commits.
                                            bool _26429;
                                            uint _26379 = 1176256512u;
                                            uint _26381 = 1176256512u;
                                            uint _26385 = 0u;
                                            bool rq7_hit = false;
                                            float rq7_t = 0.0f;
                                            // The pass count and the cap flag the stop in the loop below leaves (0 when the query runs no candidate).
                                            _26378 = 0u;
                                            _26731 = 0u;
                                            {
                                                float3 rq_o = float3(asfloat(_803), asfloat(_807), asfloat(_799));
                                                float3 rq_d = float3(asfloat(_768), asfloat(_773), asfloat(_777));
                                                float rq_tmax = asfloat(_26379);
                                                if ((0.0f < rq_tmax) && !any(isnan(rq_o)) && !any(isnan(rq_d)))
                                                {
                                                    RayDesc rq_ray = { rq_o, 0.0f, rq_d, rq_tmax };
                                                    RayQuery<RAY_FLAG_FORCE_NON_OPAQUE> rq;
                                                    rq.TraceRayInline(scene2, RAY_FLAG_FORCE_NON_OPAQUE, 255u, rq_ray);
                                                    while (rq.Proceed())
                                                    {
                                                        // The title's stop (console 0xA4F4-0xA51C): a pass a candidate; at the cap (cb +0x1AC, _1013 <= the
                                                        // count) the cap flag is all ones and the query ends.
                                                        _26378 += 1u;
                                                        if (_1013 <= _26378)
                                                        {
                                                            _26731 = 4294967295u;
                                                            rq.Abort();
                                                            break;
                                                        }
                                                        float rq_ct = rq.CandidateTriangleRayT();
                                                        if (rq.CandidateTriangleFrontFace())
                                                        {
                                                            // The walk's min, as the translation computes v_min_f32 (0xA918-0xA978).
                                                            uint rq_or = _26381 | asuint(rq_ct);
                                                            _26381 = asuint(((rq_or & 2147483647u) == 0u) ? asfloat(rq_or) : min(asfloat(_26381), rq_ct));
                                                        }
                                                        else
                                                        {
                                                            rq.CommitNonOpaqueTriangleHit();
                                                        }
                                                    }
                                                    if (rq.CommittedStatus() == COMMITTED_TRIANGLE_HIT)
                                                    {
                                                        rq7_hit = true;
                                                        rq7_t = rq.CommittedRayT();
                                                    }
                                                }
                                            }
                                            _26392 = _768;  // walk state, not read (dead in the compiled program)
                                            _26386 = rq7_hit ? 1u : _26385;
                                            _26382 = _26381;
                                            _26380 = rq7_hit ? asuint(rq7_t) : _26379;
                                            _31327 = true;
                                            _33111 = false;
                                            uint _31366;
                                            uint _31370;
                                            uint _31374;
                                            uint _31378;
                                            uint _31382;
                                            bool _33157;
                                            if (_31327)
                                            {
                                                bool _28274 = 4294967295u == _26731;
                                                bool _28275 = 4u > (4u & _26386);
                                                bool _28280 = 0u != _26386;
                                                bool _28285 = 0u != ((_736 && (_24499 ? _28280 : (_26313 && _28280))) ? ((_736 && (_24499 ? _28275 : (_26313 && _28275))) ? 1u : 2u) : 0u);
                                                bool _28287 = _28274 ? false : (!_28285);
                                                uint _28334;
                                                if (_24499 ? _28287 : (_26313 ? _28287 : true))
                                                {
                                                    _28334 = 0u;
                                                }
                                                else
                                                {
                                                    uint4 _28300 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 45u));
                                                    float _28303 = asfloat(_28300.x);
                                                    precise float _28304 = _28303 + _25048;
                                                    precise float _28305 = _25048 - _28303;
                                                    float _28307 = asfloat(_26382);
                                                    bool _28308 = _28304 > _28307;
                                                    float _28309 = asfloat(_26380);
                                                    bool _28310 = _28305 < _28309;
                                                    bool _28312 = _28308 ? (!_28310) : true;
                                                    bool _28314 = _28274 ? _28312 : (_28285 && _28312);
                                                    bool _28316 = _24499 ? _28314 : (_26313 && _28314);
                                                    precise float _28318 = _25048 - asfloat(_28300.y);
                                                    bool _28324 = (_28309 < _28307) && (_28309 >= asfloat(_28316 ? asuint(_28318) : asuint(_28305)));
                                                    bool _28326 = _28308 ? (_28310 ? false : _28324) : _28324;
                                                    bool _28328 = _28274 ? _28326 : (_28285 && _28326);
                                                    _28334 = _28316 ? ((_736 && (_24499 ? _28328 : (_26313 && _28328))) ? 4294967295u : 0u) : 4294967295u;
                                                }
                                                bool _28335 = 4294967295u == _28334;
                                                _31366 = _25864;
                                                _31370 = _25865;
                                                _31374 = uint(_736 && (_24499 ? _28335 : (_26313 && _28335)));
                                                _31378 = _26392;
                                                _31382 = 0u;
                                                _33157 = true;
                                            }
                                            else
                                            {
                                                _31366 = _31330;
                                                _31370 = _31330;
                                                _31374 = _31330;
                                                _31378 = _31330;
                                                _31382 = _31330;
                                                _33157 = false;
                                            }
                                            _31367 = _31366;
                                            _31371 = _31370;
                                            _31375 = _31374;
                                            _31379 = _31378;
                                            _31383 = _31382;
                                            _33112 = _33111;
                                            _33158 = _33157;
                                        }
                                        _31368 = _31367;
                                        _31372 = _31371;
                                        _31376 = _31375;
                                        _31380 = _31379;
                                        _31384 = _31383;
                                        _33113 = _33112;
                                        _33159 = _33158;
                                    }
                                    else
                                    {
                                        _31368 = _25864;
                                        _31372 = _25865;
                                        _31376 = 0u;
                                        _31380 = _26307;
                                        _31384 = 0u;
                                        _33113 = _33110;
                                        _33159 = true;
                                    }
                                    _31369 = _31368;
                                    _31373 = _31372;
                                    _31377 = _31376;
                                    _31381 = _31380;
                                    _31385 = _31384;
                                    _33114 = _33113;
                                    _33160 = _33159;
                                }
                                else
                                {
                                    _31369 = _31330;
                                    _31373 = _31330;
                                    _31377 = _31330;
                                    _31381 = _31330;
                                    _31385 = _31330;
                                    _33114 = _33110;
                                    _33160 = false;
                                }
                                _28342 = _31369;
                                _28343 = _31373;
                                _28344 = _31377;
                                _28345 = _31381;
                                _28346 = _31385;
                                _33115 = _33114;
                                _31323 = _33160;
                            }
                            else
                            {
                                _28342 = 65535u;
                                _28343 = 65535u;
                                _28344 = 0u;
                                _28345 = asuint(_25128);
                                _28346 = _24484;
                                _33115 = _33109;
                                _31323 = true;
                            }
                            uint _31350;
                            uint _31352;
                            uint _31354;
                            uint _31356;
                            uint _31358;
                            uint _31360;
                            uint _31362;
                            bool _33156;
                            if (_31323)
                            {
                                uint _31349;
                                uint _31351;
                                uint _31353;
                                uint _31355;
                                uint _31357;
                                uint _31359;
                                uint _31361;
                                if (_260)
                                {
                                    uint _28348 = (16383u & _24474) * 116u;
                                    uint _28362 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_28348 + 4u) >> 2u) * 4 + 0))));
                                    uint _28821;
                                    uint _28822;
                                    uint _28823;
                                    if (0u == (304u & _28362))
                                    {
                                        uint _28379 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_28348 + 20u) >> 2u) * 4 + 0))));
                                        uint _28386 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_28348 + 88u) >> 2u) * 4 + 0))));
                                        bool _28388 = 0u != _28379;
                                        uint _28392 = _28386 >> 9u;
                                        uint _28393 = _28386 >> 18u;
                                        float _28396 = float(510u & _28386);
                                        float _28404 = float(510u & _28392);
                                        float _28407 = float(510u & _28393);
                                        float _28408 = exp2(float(int((_28386 >> 27u) - 24u)));
                                        float _28410 = asfloat((1u == (1u & _28386)) ? 3212836864u : 1065353216u);
                                        precise float _28411 = _28410 * _28396;
                                        float _28415 = _28411;
                                        float _28418 = asfloat((1u == (1u & _28392)) ? 3212836864u : 1065353216u);
                                        precise float _28419 = _28418 * _28404;
                                        float _28423 = _28419;
                                        bool _28425 = 0u == (8u & _28362);
                                        precise float _28426 = _28423 * _28408;
                                        float _28432 = asfloat((1u == (1u & _28393)) ? 3212836864u : 1065353216u);
                                        precise float _28433 = _28432 * _28407;
                                        float _28437 = _28433;
                                        precise float _28439 = _28415 * _28408;
                                        precise float _28444 = _28437 * _28408;
                                        uint _31363;
                                        uint _31364;
                                        uint _31365;
                                        if (_28388 ? (!_28425) : true)
                                        {
                                            _31363 = asuint(_28444);
                                            _31364 = asuint(_28426);
                                            _31365 = asuint(_28439);
                                        }
                                        else
                                        {
                                            uint _28471 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_28348 + 24u) >> 2u) * 4 + 0))));
                                            uint _28474 = (_28348 + 28u) >> 2u;
                                            float2 _28481 = asfloat(uint2(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, _28474 * 4 + 0)), h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, (_28474 + 1u) * 4 + 0))));
                                            uint _28483 = asuint(_28481.x);
                                            uint _28485 = asuint(_28481.y);
                                            float _28486 = asfloat(_24482);
                                            precise float _28487 = 1.0f - _28486;
                                            float _28488 = asfloat(_24476);
                                            precise float _28489 = _28487 - _28488;
                                            uint _28490 = asuint(asfloat(h_srv_raw_204_576.Load<uint>(shifted_by(sh_204_576, ((_28348 + 12u) >> 2u) * 4 + 0)))) << 5u;
                                            bool _28491 = int(0u) > int(_28471);
                                            uint _28597;
                                            uint _28598;
                                            uint _28599;
                                            uint _28600;
                                            uint _28601;
                                            if (_28491)
                                            {
                                                uint _28493 = (min((_28490 >> 5u), 606782u));
                                                uint _28496 = 0u >> 2u;
                                                uint sh_28493 = view_shifts.Load<uint>(min(_28493, 2097151u) * 4u);
                                                uint2 _28503_u = heap_srv_raw(NonUniformResourceIndex(_28493)).Load2(shifted_by(sh_28493, 0u));
                                                float2 _28503 = asfloat(_28503_u);
                                                uint _28510 = ((asuint(_28503.x) << 4u) & 2097136u) | 12u;
                                                uint _28518 = heap_srv_raw(NonUniformResourceIndex(_28493)).Load<uint>(shifted_by(sh_28493, min(((_24479 << 2u) + _28510), 2147483584u) & ~3u));
                                                uint _28523 = (12u + (32752u & (_28518 >> 17u))) >> 2u;
                                                float2 _28530 = asfloat(heap_srv_raw(NonUniformResourceIndex(_28493)).Load2(shifted_by(sh_28493, _28523 * 4u)));
                                                uint _28544 = (_28510 + (asuint(_28503.y) << 2u)) + ((((asuint(_28530.x) << 2u) & 65536u) | (65535u & asuint(_28530.y))) << 1u);
                                                uint _28545 = _28544 + (254u & (_28518 << 1u));
                                                uint _28552 = heap_srv_raw(NonUniformResourceIndex(_28493)).Load<uint>(shifted_by(sh_28493, min((2147483644u & _28545), 2147483584u) & ~3u));
                                                uint _28558 = 1u & (_28545 >> 1u);
                                                uint _28559 = _28544 + (254u & (_28518 >> 6u));
                                                uint _28570 = heap_srv_raw(NonUniformResourceIndex(_28493)).Load<uint>(shifted_by(sh_28493, min((2147483644u & _28559), 2147483584u) & ~3u));
                                                uint _28577 = _28544 + (254u & (_28518 >> 13u));
                                                uint _28588 = heap_srv_raw(NonUniformResourceIndex(_28493)).Load<uint>(shifted_by(sh_28493, min((2147483644u & _28577), 2147483584u) & ~3u));
                                                uint _28592 = 1u & (_28577 >> 1u);
                                                _28597 = _28592;
                                                _28598 = _28558;
                                                _28599 = (_28388 && (_28425 && (1u == _28592))) ? (_28588 >> 16u) : (65535u & _28588);
                                                _28600 = (_28388 && (_28425 && (1u == (1u & (_28559 >> 1u))))) ? (_28570 >> 16u) : (65535u & _28570);
                                                _28601 = (_28388 && (_28425 && (1u == _28558))) ? (_28552 >> 16u) : (65535u & _28552);
                                            }
                                            else
                                            {
                                                _28597 = _28490;
                                                _28598 = _28471;
                                                _28599 = asuint(_28437);
                                                _28600 = asuint(_28408);
                                                _28601 = _28345;
                                            }
                                            uint _28624;
                                            uint _28625;
                                            uint _28626;
                                            if (_28491)
                                            {
                                                _28624 = _28599;
                                                _28625 = _28600;
                                                _28626 = _28601;
                                            }
                                            else
                                            {
                                                uint _28605 = (2147483647u & _28598) + ((_24479 << 1u) + _24479);
                                                uint _28607 = (min((_28597 >> 5u), 606782u));
                                                _28624 = asuint(heap_buf(NonUniformResourceIndex(_28607)).Load(min((2u + _28605), 134217727u)).x);
                                                _28625 = asuint(heap_buf(NonUniformResourceIndex(_28607)).Load(min((1u + _28605), 134217727u)).x);
                                                _28626 = asuint(heap_buf(NonUniformResourceIndex(_28607)).Load(min(_28605, 134217727u)).x);
                                            }
                                            uint _28632 = (min(((_28379 << 5u) >> 5u), 606782u));
                                            uint _28638 = asuint(heap_buf(NonUniformResourceIndex(_28632)).Load(min((1u + ((_28626 + _28483) * _28485)), 134217727u)).x);
                                            uint _28641 = _28638 >> 9u;
                                            uint _28642 = _28638 >> 18u;
                                            float _28652 = float(510u & _28638);
                                            float _28656 = exp2(float(int((_28638 >> 27u) - 24u)));
                                            float _28658 = float(510u & _28641);
                                            float _28659 = float(510u & _28642);
                                            float _28665 = _28656 * _28489;
                                            float _28675 = _28665 * _28652;
                                            float _28679 = _28665 * _28658;
                                            float _28686 = _28665 * _28659;
                                            float _28687 = asfloat((_28388 && (_28425 && (1u == (1u & _28638)))) ? 3212836864u : 1065353216u);
                                            float _28688 = _28675 * _28687;
                                            float _28693 = asfloat((_28388 && (_28425 && (1u == (1u & _28641)))) ? 3212836864u : 1065353216u);
                                            float _28694 = _28679 * _28693;
                                            float _28699 = asfloat((_28388 && (_28425 && (1u == (1u & _28642)))) ? 3212836864u : 1065353216u);
                                            float _28700 = _28686 * _28699;
                                            uint _28708 = asuint(heap_buf(NonUniformResourceIndex(_28632)).Load(min((1u + ((_28625 + _28483) * _28485)), 134217727u)).x);
                                            uint _28711 = _28708 >> 18u;
                                            uint _28712 = _28708 >> 9u;
                                            float _28726 = exp2(float(int((_28708 >> 27u) - 24u)));
                                            float _28728 = float(510u & _28712);
                                            float _28729 = float(510u & _28708);
                                            float _28730 = float(510u & _28711);
                                            float _28740 = _28726 * _28486;
                                            float _28744 = _28740 * _28729;
                                            float _28749 = _28740 * _28728;
                                            float _28753 = _28740 * _28730;
                                            uint _28766 = asuint(heap_buf(NonUniformResourceIndex(_28632)).Load(min((1u + ((_28624 + _28483) * _28485)), 134217727u)).x);
                                            uint _28769 = _28766 >> 9u;
                                            uint _28770 = _28766 >> 18u;
                                            float _28773 = float(510u & _28766);
                                            float _28780 = float(510u & _28769);
                                            float _28784 = exp2(float(int((_28766 >> 27u) - 24u)));
                                            float _28786 = float(510u & _28770);
                                            float _28795 = _28784 * _28488;
                                            float _28799 = _28795 * _28773;
                                            float _28804 = _28795 * _28780;
                                            float _28808 = _28795 * _28786;
                                            _31363 = asuint(mad(_28808, asfloat((_28388 && (_28425 && (1u == (1u & _28770)))) ? 3212836864u : 1065353216u), mad(_28753, asfloat((_28388 && (_28425 && (1u == (1u & _28711)))) ? 3212836864u : 1065353216u), _28700)));
                                            _31364 = asuint(mad(_28804, asfloat((_28388 && (_28425 && (1u == (1u & _28769)))) ? 3212836864u : 1065353216u), mad(_28749, asfloat((_28388 && (_28425 && (1u == (1u & _28712)))) ? 3212836864u : 1065353216u), _28694)));
                                            _31365 = asuint(mad(_28799, asfloat((_28388 && (_28425 && (1u == (1u & _28766)))) ? 3212836864u : 1065353216u), mad(_28744, asfloat((_28388 && (_28425 && (1u == (1u & _28708)))) ? 3212836864u : 1065353216u), _28688)));
                                        }
                                        _28821 = _31363;
                                        _28822 = _31364;
                                        _28823 = _31365;
                                    }
                                    else
                                    {
                                        _28821 = 0u;
                                        _28822 = 0u;
                                        _28823 = 0u;
                                    }
                                    uint _28824 = 2147483647u & _28823;
                                    uint _28825 = 2147483647u & _28822;
                                    uint _28826 = 2147483647u & _28821;
                                    float _28843 = asfloat(_28824);
                                    float _28852 = clamp(_28843, 0.0f, 65408.0f);
                                    float _28854 = asfloat(_28825);
                                    float _28862 = clamp(_28854, 0.0f, 65408.0f);
                                    float _28864 = asfloat(_28826);
                                    float _28872 = clamp(_28864, 0.0f, 65408.0f);
                                    float _28885 = max(1.52587890625e-05f, _28852);
                                    float _28893 = max(_28885, _28862);
                                    uint _28911 = 2139095040u & (125845504u + asuint(max(_28893, _28872)));
                                    float _28912 = asfloat(_28911);
                                    precise float _28913 = _28912 + _28862;
                                    precise float _28915 = _28912 + _28872;
                                    precise float _28919 = _28912 + _28852;
                                    uint tl_171_544 = _50.Load<uint>(((((_171 + 544u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                    uint s_171_544 = min(tl_171_544, 999999u);
                                    RWTexture2D<float4> h_rwtex2d_171_544 = heap_rwtex2d(s_171_544);
                                    h_rwtex2d_171_544[uint2(_244, _245)] = asfloat((((((0.0f <= asfloat(_28822)) ? 0u : 512u) | uint(!(0.0f <= asfloat(_28823)))) | ((0.0f <= asfloat(_28821)) ? 0u : 262144u)) | (510u & asuint(_28919))) | (4294704128u & (((asuint(_28915) << 18u) | ((_28911 << 4u) + 268435456u)) | (asuint(_28913) << 9u)))).xxxx;
                                    _31349 = _28342;
                                    _31351 = _28343;
                                    _31353 = _28344;
                                    _31355 = _25157;
                                    _31357 = _25154;
                                    _31359 = _25697;
                                    _31361 = _28346;
                                }
                                else
                                {
                                    _31349 = _28342;
                                    _31351 = _28343;
                                    _31353 = _28344;
                                    _31355 = _25157;
                                    _31357 = _25154;
                                    _31359 = _25697;
                                    _31361 = _28346;
                                }
                                _31350 = _31349;
                                _31352 = _31351;
                                _31354 = _31353;
                                _31356 = _31355;
                                _31358 = _31357;
                                _31360 = _31359;
                                _31362 = _31361;
                                _33156 = true;
                            }
                            else
                            {
                                _31350 = _31330;
                                _31352 = _31330;
                                _31354 = _31330;
                                _31356 = _31330;
                                _31358 = _31330;
                                _31360 = _31330;
                                _31362 = _31330;
                                _33156 = false;
                            }
                            _28975 = _31350;
                            _28976 = _31352;
                            _28977 = _31354;
                            _28978 = _31356;
                            _28979 = _31358;
                            _28980 = _31360;
                            _28981 = _31362;
                            _33116 = _33115;
                            _31321 = _33156;
                        }
                        uint _31329;
                        uint _31336;
                        if (_31321)
                        {
                            uint tl_171_576 = _50.Load<uint>(((((_171 + 576u) >> 5u) << 2u) >> 2u) * 4 + 0);
                            uint s_171_576 = min(tl_171_576, 999999u);
                            RWTexture2D<float4> h_rwtex2d_171_576 = heap_rwtex2d(s_171_576);
                            h_rwtex2d_171_576[uint2(_244, _245)] = float4(asfloat(_24994), h_rwtex2d_171_576[uint2(_244, _245)].yzw);
                            uint _29035;
                            if (_260)
                            {
                                _29035 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 0u)).x;
                            }
                            else
                            {
                                uint _31348;
                                if (_596)
                                {
                                    _31348 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 1u)).x;
                                }
                                else
                                {
                                    _31348 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 2u)).x;
                                }
                                _29035 = _31348;
                            }
                            float _29043 = mad(asfloat(_29035), float(_245), float(_244));
                            precise float _29044 = 3.0f * _29043;
                            uint _29048 = uint(_29044);
                            bool _29049 = 0u == _28980;
                            uint _29182;
                            uint _29183;
                            uint _29184;
                            uint tl_171_512 = _50.Load<uint>(((((_171 + 512u) >> 5u) << 2u) >> 2u) * 4 + 0);
                            uint s_171_512 = min(tl_171_512, 999999u);
                            RWBuffer<float4> h_rwbuf_171_512 = heap_rwbuf(s_171_512);
                            if (_29049)
                            {
                                float _29052 = asfloat(_24482);
                                float _29053 = 2047.0f * _29052;
                                float _29058 = asfloat(_24476);
                                float _29059 = 2047.0f * _29058;
                                uint _29143 = 1023u & _24473;
                                uint t_f16 = f32tof16(asfloat(_24994));
                                uint _29158 = (((uint(_29059) << 16u) | (_24471 << 27u)) | ((0u != _28981) ? 32768u : 0u)) | (32767u & t_f16);
                                h_rwbuf_171_512[min(_29048, 134217727u)] = asfloat(_29158).xxxx;
                                h_rwbuf_171_512[min((1u + _29048), 134217727u)] = asfloat(((130048u & (_24483 << 10u)) | (_24475 << 17u)) | _29143).xxxx;
                                h_rwbuf_171_512[min((2u + _29048), 134217727u)] = asfloat(((((((0u != _24481) ? 2147483648u : 0u) | ((0u != _24478) ? 1073741824u : 0u)) | uint(_29053)) | (268433408u & (_24479 << 11u))) | ((0u != _24477) ? 536870912u : 0u)) | ((0u != _28977) ? 268435456u : 0u)).xxxx;
                                uint tl_171_448 = _50.Load<uint>(((((_171 + 448u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                uint s_171_448 = min(tl_171_448, 999999u);
                                RWBuffer<float4> h_rwbuf_171_448 = heap_rwbuf(s_171_448);
                                h_rwbuf_171_448[min(uint(_29043), 134217727u)] = asfloat(_24472).xxxx;
                                _29182 = _29158;
                                _29183 = _29158;
                                _29184 = _29143;
                            }
                            else
                            {
                                _29182 = _28978;
                                _29183 = _28979;
                                _29184 = _24471;
                            }
                            uint _29415;
                            uint _29416;
                            if (_29049)
                            {
                                _29415 = _28975;
                                _29416 = _28976;
                            }
                            else
                            {
                                uint _29389;
                                if (int(4294967295u) < int(_24472))
                                {
                                    bool _29186 = 31u == _29184;
                                    uint _29370;
                                    if (_29186)
                                    {
                                        uint _31347;
                                        if (1u == (1u & (_266 >> 26u)))
                                        {
                                            float _29187 = asfloat(_29182);
                                            float _29189 = asfloat(_29183);
                                            uint _31346;
                                            if (((-1.0f) != _29187) ? (!((-1.0f) != _29189)) : true)
                                            {
                                                _31346 = 3296329728u;
                                            }
                                            else
                                            {
                                                precise float _29227 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (68u >> 2u) * 4 + 0))) * _29187;
                                                precise float _29228 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (72u >> 2u) * 4 + 0))) * _29189;
                                                uint _29229 = uint(_29227);
                                                uint _29230 = uint(_29228);
                                                uint _29245;
                                                uint tl_204_4224 = _50.Load<uint>(((((_204 + 4224u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                                bool cbp_204_4224 = (tl_204_4224 >> 31u) != 0u;
                                                uint cbo_204_4224 = cbp_204_4224 ? (tl_204_4224 << 4u) : 0u;
                                                uint cbs_204_4224 = min((cbp_204_4224 ? 606783u : tl_204_4224), 999999u);
                                                ByteAddressBuffer cb_204_4224 = heap_srv_raw(cbs_204_4224);
                                                if (asfloat(asuint(cbv_row(cb_204_4224, cbo_204_4224, 177u)).y) == (-1.0f))
                                                {
                                                    _29245 = 3296329728u;
                                                }
                                                else
                                                {
                                                    _29245 = asuint(cbv_row(cb_204_4224, cbo_204_4224, 147u)).x;
                                                }
                                                uint tl_204_4000 = _50.Load<uint>(((((_204 + 4000u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                                uint s_204_4000 = min(tl_204_4000, 999999u);
                                                Texture2D<float4> h_tex2d_204_4000 = heap_tex2d(s_204_4000);
                                                float4 _29273 = h_tex2d_204_4000.Load(int3(uint2(_29229, _29230), 0u));
                                                float _29275 = _29273.x;
                                                uint tl_204_2432 = _50.Load<uint>(((((_204 + 2432u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                                uint s_204_2432 = min(tl_204_2432, 999999u);
                                                Texture2D<float4> h_tex2d_204_2432 = heap_tex2d(s_204_2432);
                                                float4 _29276 = h_tex2d_204_2432.Load(int3(uint2(_29229, _29230), 0u));
                                                float _29278 = _29276.x;
                                                bool _29279 = 0.0f < _29275;
                                                bool _29280 = 0.0f < _29278;
                                                uint _31345;
                                                if (_29279 ? false : (!_29280))
                                                {
                                                    _31345 = _29245;
                                                }
                                                else
                                                {
                                                    bool _29283 = _29278 > _29275;
                                                    bool _29284 = !_29283;
                                                    uint _29306;
                                                    if (_29279 ? _29284 : (_29280 ? _29284 : true))
                                                    {
                                                        _29306 = _29245;
                                                    }
                                                    else
                                                    {
                                                        uint tl_204_896 = _50.Load<uint>(((((_204 + 896u) >> 5u) << 2u) >> 2u) * 4 + 0);
                                                        uint s_204_896 = min(tl_204_896, 999999u);
                                                        ByteAddressBuffer h_srv_raw_204_896 = heap_srv_raw(s_204_896);
                                                        uint sh_204_896 = view_shifts.Load<uint>(min(s_204_896, 2097151u) * 4);
                                                        _29306 = asuint(asfloat(h_srv_raw_204_896.Load<uint>(shifted_by(sh_204_896, (880u >> 2u) * 4 + 0))));
                                                    }
                                                    uint _31344;
                                                    if (_29279 ? _29283 : (_29280 ? _29283 : true))
                                                    {
                                                        _31344 = _29306;
                                                    }
                                                    else
                                                    {
                                                        float _29320 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (8u >> 2u) * 4 + 0)));
                                                        precise float _29354 = asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (12u >> 2u) * 4 + 0))) + 1.0f;
                                                        precise float _29355 = _29354 - _29275;
                                                        precise float _29357 = 1.0f / _29355;
                                                        precise float _29360 = _29320 * _29357;
                                                        precise float _29366 = (-0.0f) - asfloat(asuint(cbv_row(cb_171_672, cbo_171_672, 12u)).z);
                                                        _31344 = asuint(mad(((_29320 == 0.0f) || (_29357 == 0.0f)) ? 0.0f : _29360, mad(asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_604 >> 2u) * 4 + 0))), mad(_29187, 2.0f, -1.0f), mad(mad(_29189, -2.0f, 1.0f), asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_610 >> 2u) * 4 + 0))), asfloat(h_srv_raw_171_192.Load<uint>(shifted_by(sh_171_192, (_615 >> 2u) * 4 + 0))))), _29366));
                                                    }
                                                    _31345 = _31344;
                                                }
                                                _31346 = _31345;
                                            }
                                            _31347 = _31346;
                                        }
                                        else
                                        {
                                            _31347 = 3296329728u;
                                        }
                                        _29370 = _31347;
                                    }
                                    else
                                    {
                                        _29370 = 3296329728u;
                                    }
                                    uint _31343;
                                    if (_29186)
                                    {
                                        _31343 = _29370;
                                    }
                                    else
                                    {
                                        _31343 = asuint(spvUnpackHalf2x16(asuint(asfloat(h_srv_raw_204_640.Load<uint>(shifted_by(sh_204_640, (min((_29184 * 4u), 2147483584u) >> 2u) * 4 + 0)))) & 65535u).x);
                                    }
                                    _29389 = _31343;
                                }
                                else
                                {
                                    _29389 = 3296329728u;
                                }
                                h_rwbuf_171_512[min(_29048, 134217727u)] = asfloat(_29389).xxxx;
                                h_rwbuf_171_512[min((1u + _29048), 134217727u)] = 0.0f.xxxx;
                                _29415 = asuint(cbv_row(cb_204_4128, cbo_204_4128, 47u)).x;
                                _29416 = 65535u;
                            }
                            bool _29422 = 65535u == _29416;
                            uint _29436;
                            uint _29437;
                            uint tl_171_608 = _50.Load<uint>(((((_171 + 608u) >> 5u) << 2u) >> 2u) * 4 + 0);
                            uint s_171_608 = min(tl_171_608, 999999u);
                            RWTexture2D<float4> h_rwtex2d_171_608 = heap_rwtex2d(s_171_608);
                            if (_29422)
                            {
                                uint _31341;
                                if (65535u != _29415)
                                {
                                    h_rwtex2d_171_608[uint2(_244, _245)] = asfloat(_29415).xxxx;
                                    _31341 = _29415;
                                }
                                else
                                {
                                    _31341 = 65535u;
                                }
                                _29436 = _31341;
                                _29437 = 65535u;
                            }
                            else
                            {
                                _29436 = _29415;
                                _29437 = _29416;
                            }
                            uint _31328;
                            uint _31335;
                            if (_29422)
                            {
                                _31328 = _29436;
                                _31335 = _29437;
                            }
                            else
                            {
                                h_rwtex2d_171_608[uint2(_244, _245)] = asfloat(32768u | _29437).xxxx;
                                _31328 = _29436;
                                _31335 = _29437;
                            }
                            _31329 = _31328;
                            _31336 = _31335;
                        }
                        else
                        {
                            _31329 = _31330;
                            _31336 = _31330;
                        }
                        _31331 = _31329;
                        _31337 = _31336;
                        _33117 = _33116;
                    }
                    else
                    {
                        _31331 = _31330;
                        _31337 = _31330;
                        _33117 = _33109;
                    }
                    _31332 = _31331;
                    _31338 = _31337;
                    _31293 = _33117;
                }
                else
                {
                    _31332 = _31330;
                    _31338 = _31330;
                    _31293 = _33107;
                }
                if (_31293)
                {
                    return;
                }
                _31333 = _31332;
                _31339 = _31338;
            }
            _31334 = _31333;
            _31340 = _31339;
        }
        else
        {
            _31334 = 65535u;
            _31340 = 65535u;
        }
        _29450 = _31334;
        _29451 = _31340;
    }
    else
    {
        _29450 = 65535u;
        _29451 = 65535u;
    }
    wave_bin_add(_171, 352u, _29451);
    wave_bin_add(_171, 480u, _29450);
}

[WaveSize(32)]
[numthreads(32, 1, 1)]
void main(SPIRV_Cross_Input stage_input)
{
    gl_WorkGroupID = stage_input.gl_WorkGroupID;
    gl_LocalInvocationIndex = stage_input.gl_LocalInvocationIndex;
    comp_main();
}
