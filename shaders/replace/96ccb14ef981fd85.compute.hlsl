// 96ccb14ef981fd85 (CS_TraceShadowRays_Eighth): the program with its two walks of the light's structure replaced by
// host ray queries.
//
// Starting text: the translation of the program patched (its fixed view loaded
// from the table, not through structure memory), decompiled. Changed from it:
// - each of the two copies of the trace (the structure in the view-heap slot of light record +0x60, and the
//   pass's fixed view when that slot is 0) is shadow_rays_trace (trace_shadow_rays.hlsli): a ray query with
//   the console walk's flags and mask whose candidate body is the program's own body code; the include says
//   where the bodies of the four programs differ and which one it keeps;
// - after X, the reads of the structure through the committed instance and triangle pointers (instance +52,
//   triangle +48, triangle +52 / +56) are the committed getters; the reads of instance +60 (the bottom
//   level's address) went with the addresses they fed;
// - the heap copy traces ResourceDescriptorHeap[slot], the fixed copy t248 (structure view 0, .views);
// - the descriptor-heap arrays are ResourceDescriptorHeap (README "Descriptors"); the structure memory
//   (t254), the fault list (u253) and user data 8 to 11 (the fixed view's address and the memory's slot)
//   are not read, so the interface (.interface) is user data 4 (slot 0), 5 (slot 1) and 7 (group base);
// - after X, the walk's pass count (which X counts as a hit when > 0xFFFE) is the candidate loop's count,
//   which stops at the walk's cap (the include's stop);
// - code that only fed what is gone is removed.
// Departures from the console code: the include's (the t range, the stop counting candidates where the
//   walk counts node visits, each lane's own instance
//   fields, owner match and stride) and a heap slot past
// the title's area, which is not traced.
// The walk's scratch registers that reach code after X keep their root-skip values (at the walk).

ByteAddressBuffer _54 : register(t252, space1);
RaytracingAccelerationStructure scene0 : register(t248, space1); // structure view 0 (.views): the pass's fixed view
ByteAddressBuffer _62 : register(t255, space1);
cbuffer _69_71 : register(b0, space0)
{
    float4 _71_m0[2] : packoffset(c0); // user data 0 to 7
};

SamplerState _74 : register(s0, space0);
SamplerState _75 : register(s1, space0);

static uint3 gl_WorkGroupID;
static uint gl_LocalInvocationIndex;
struct SPIRV_Cross_Input
{
    uint3 gl_WorkGroupID : SV_GroupID;
    uint gl_LocalInvocationIndex : SV_GroupIndex;
};

groupshared uint _92[640];

#include "trace_shadow_rays.hlsli"

float2 spvUnpackHalf2x16(uint value)
{
    return f16tof32(uint2(value & 0xffff, value >> 16));
}

uint table_addr(uint base, uint off)
{
    return min(((base + off) >> 5u) << 2u, 2147483584u);
}

uint load_slot(uint byte_off)
{
    return min(_54.Load<uint>(byte_off), 999999u);
}

uint shift_of(uint slot)
{
    return view_shifts.Load<uint>(min(slot, 2097151u) * 4u);
}

uint shifted_s(uint s, uint off)
{
    uint b = off + s;
    return b < s ? off : b;
}

void load_cbv_mat4(uint e, out uint4 r0, out uint4 r1, out uint4 r2, out uint4 r3)
{
    bool placed = (e >> 31u) != 0u;
    ByteAddressBuffer b = ResourceDescriptorHeap[min(placed ? HEAP_VIEW_SLOT : e, 999999u)];
    uint base = placed ? (e << 4u) : 0u;
    r0 = b.Load4(base);
    r1 = b.Load4(base + 16u);
    r2 = b.Load4(base + 32u);
    r3 = b.Load4(base + 48u);
}

uint lut_material_flags(uint mat_id)
{
    switch (mat_id)
    {
        case 0u:  return 0u;
        case 1u:  return 1u;
        case 2u:  return 4u;
        case 3u:  return 2u;
        case 4u:  return 64u;
        case 5u:  return 16u;
        case 6u:  return 128u;
        case 7u:  return 8u;
        case 8u:  return 4096u;
        case 9u:  return 512u;
        case 10u: return 16384u;
        case 11u: return 32768u;
        case 12u: return 98304u;
        case 13u: return 5u;
        case 14u: return 32769u;
        case 15u: return 98305u;
        case 16u: return 3u;
        case 17u: return 4097u;
        case 18u: return 12u;
        case 19u: return 44u;
        case 20u: return 10u;
        case 21u: return 1058u;
        case 22u: return 1570u;
        case 23u: return 576u;
        case 24u: return 32832u;
        case 25u: return 33280u;
        case 26u: return 135168u;
        case 27u: return 135184u;
        case 28u: return 262144u;
        case 29u: return 8224u;
        default:  return 0u;
    }
}

void post_trace_hit(
    ShadowRaysHit _rh,
    uint _slot_356,
    uint _s356,
    uint _slot_2964,
    uint _s2964,
    out uint out_t,
    out uint out_val,
    out uint out_rough)
{
    uint _hit_t = asuint(_rh.t);
    uint _hit_i = asuint(_rh.i);
    uint _hit_j = asuint(_rh.j);
    uint _hit_u = _rh.hit ? 1u : 0u;
    bool _capped = 65534u < _rh.count;
    bool _has_hit = _rh.hit;

    if (!_capped && !_has_hit)
    {
        out_t = 3296329728u;
        out_val = 1065353216u;
        out_rough = 0u;
        return;
    }

    uint _14649 = _rh.contribution;
    bool _14656 = !_has_hit;
    uint _14752 = _14656 ? 0u : _rh.geometry;
    uint _14770 = (_14752 + (16383u & _14649)) * 116u;

    ByteAddressBuffer _buf356 = heap_srv_raw(_slot_356);
    ByteAddressBuffer _buf2964 = heap_srv_raw(_slot_2964);
    bool _14785 = _buf356.Load<uint>(shifted_s(_s356, 1808u)) == _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 8u, 2147483584u)));
    if (!_14785)
    {
        out_t = _hit_t;
        out_val = 0u;
        out_rough = 0u;
        return;
    }

    uint _14802 = _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 88u, 2147483584u)));
    uint _14812 = _14802 >> 9u;
    uint _14813 = _14802 >> 18u;
    bool _14824 = 1u == (1u & _14802);
    float _14828 = exp2(float(int((_14802 >> 27u) - 24u)));
    float _14832 = float(510u & _14802) * _14828;
    float _14833 = float(510u & _14812) * _14828;
    float _14835 = float(510u & _14813) * _14828;
    bool _14837 = 1u == (1u & _14812);
    float _14843 = (((_capped || _has_hit) && _14824) ? -1.0f : 1.0f) * _14832;
    float _14845 = (((_capped || _has_hit) && _14837) ? -1.0f : 1.0f) * _14833;
    bool _14846 = 1u == (1u & _14813);
    float _14851 = (((_capped || _has_hit) && _14846) ? -1.0f : 1.0f) * _14835;
    bool _14852 = 0u == (8u & _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 4u, 2147483584u))));
    if (!_14852)
    {
        out_t = _hit_t;
        out_val = 0u;
        out_rough = 1065353216u;
        return;
    }

    uint _14869 = _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 20u, 2147483584u)));
    if (_14869 == 0u)
    {
        float _14874 = _14843 * _14843 + _14845 * _14845 + _14851 * _14851;
        out_t = _hit_t;
        out_val = 0u;
        out_rough = asuint(saturate(sqrt(_14874)));
        return;
    }

    float _14882 = asfloat(_hit_i);
    float _14885 = (1.0f - _14882) - asfloat(_hit_j);
    uint _15006;
    uint _15007;
    if (_14656)
    {
        _15006 = 4294967295u;
        _15007 = asuint(_14833);
    }
    else
    {
        _15006 = _rh.primitive;
        _15007 = ((7u & _hit_u) << 2u) + 52u;
    }

    uint _15028 = _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 24u, 2147483584u)));
    uint _15029 = _buf2964.Load<uint>(shifted_s(_s2964, min(_14770 + 12u, 2147483584u))) << 5u;
    bool _15030 = int(0) > int(_15028);
    uint _15152;
    uint _15153;
    uint _15154;
    uint _15155;
    if (!_15030)
    {
        _15152 = _15029;
        _15153 = _15028;
        _15154 = _15006;
        _15155 = _15007;
    }
    else
    {
        uint _15036 = min(_15029 >> 5u, 606782u);
        uint _s15036 = shift_of(_15036);
        ByteAddressBuffer _b15036 = heap_srv_raw(NonUniformResourceIndex(_15036));
        uint2 _15046 = _b15036.Load2(shifted_s(_s15036, 0u));
        uint _15053 = ((_15046.x << 4u) & 2097136u) | 12u;
        uint _15061 = _b15036.Load<uint>(shifted_s(_s15036, min((_15006 << 2u) + _15053, 2147483584u)));
        uint _15066 = min(12u + (32752u & (_15061 >> 17u)), 2147483584u);
        uint2 _15073 = _b15036.Load2(shifted_s(_s15036, _15066));
        uint _15086 = (_15053 + (_15046.y << 2u)) + ((((_15073.x << 2u) & 65536u) | (65535u & _15073.y)) << 1u);
        uint _15088 = _15086 + (254u & (_15061 << 1u));
        uint _15095 = _b15036.Load<uint>(shifted_s(_s15036, min(2147483644u & _15088, 2147483584u)));
        uint _15102 = _15086 + (254u & (_15061 >> 6u));
        bool _15107 = 1u == (1u & (_15088 >> 1u));
        uint _15117 = _b15036.Load<uint>(shifted_s(_s15036, min(2147483644u & _15102, 2147483584u)));
        uint _15124 = _15086 + (254u & (_15061 >> 13u));
        bool _15130 = 1u == (1u & (_15102 >> 1u));
        uint _15139 = _b15036.Load<uint>(shifted_s(_s15036, min(2147483644u & _15124, 2147483584u)));
        uint _15143 = 1u & (_15124 >> 1u);
        bool _15148 = 1u == _15143;
        _15152 = _15143;
        _15153 = ((_capped || _has_hit) && _15107) ? (_15095 >> 16u) : (65535u & _15095);
        _15154 = ((_capped || _has_hit) && _15148) ? (_15139 >> 16u) : (65535u & _15139);
        _15155 = ((_capped || _has_hit) && _15130) ? (_15117 >> 16u) : (65535u & _15117);
    }

    uint _15181;
    uint _15183;
    if (_15030)
    {
        _15181 = _15153;
        _15183 = _15155;
    }
    else
    {
        uint _15161 = ((_15154 << 1u) + _15154) + (2147483647u & _15153);
        uint _15164 = min(_15152 >> 5u, 606782u);
        Buffer<float4> _hb15164 = heap_buf(NonUniformResourceIndex(_15164));
        _15181 = asuint(_hb15164.Load(min(_15161, 134217727u)).x);
        _15183 = asuint(_hb15164.Load(min(1u + _15161, 134217727u)).x);
    }

    uint2 _15200 = _buf2964.Load2(shifted_s(_s2964, min(_14770 + 28u, 2147483584u)));
    uint _15202 = _15200.x;
    uint _15204 = _15200.y;
    uint _15211 = min((_14869 << 5u) >> 5u, 606782u);
    Buffer<float4> _hb15211 = heap_buf(NonUniformResourceIndex(_15211));
    uint _15217 = asuint(_hb15211.Load(min(1u + ((_15181 + _15202) * _15204), 134217727u)).x);
    uint _15220 = _15217 >> 9u;
    uint _15221 = _15217 >> 18u;
    bool _15234 = 1u == (1u & _15217);
    float _15238 = exp2(float(int((_15217 >> 27u) - 24u)));
    bool _15244 = 1u == (1u & _15220);
    float _15250 = _15238 * float(510u & _15217);
    float _15251 = _15238 * float(510u & _15220);
    bool _15254 = 1u == (1u & _15221);
    float _15258 = _15238 * float(510u & _15221);
    float _15260 = _15250 * (((_capped || _has_hit) && _15234) ? -1.0f : 1.0f);
    float _15262 = (((_capped || _has_hit) && _15244) ? -1.0f : 1.0f) * _15251;
    float _15264 = (((_capped || _has_hit) && _15254) ? -1.0f : 1.0f) * _15258;

    uint _15275 = asuint(_hb15211.Load(min(1u + ((_15183 + _15202) * _15204), 134217727u)).x);
    uint _15278 = _15275 >> 18u;
    uint _15279 = _15275 >> 9u;
    uint _15288 = 1u & _15278;
    bool _15292 = 1u == (1u & _15275);
    float _15296 = exp2(float(int((_15275 >> 27u) - 24u)));
    bool _15303 = 1u == (1u & _15279);
    float _15308 = _15296 * float(510u & _15275);
    float _15309 = _15296 * float(510u & _15279);
    bool _15312 = 1u == _15288;
    float _15316 = _15296 * float(510u & _15278);
    float _15319 = _15308 * (((_capped || _has_hit) && _15292) ? -1.0f : 1.0f);
    float _15321 = (((_capped || _has_hit) && _15303) ? -1.0f : 1.0f) * _15309;
    float _15323 = (((_capped || _has_hit) && _15312) ? -1.0f : 1.0f) * _15316;

    float _15325 = _14882 * _15319 + _14885 * _15260;
    float _15328 = _14882 * _15321 + _14885 * _15262;
    float _15331 = _14882 * _15323 + _14885 * _15264;

    float _15376 = ((1u == (1u & _15279)) ? -1.0f : 1.0f) * _15309;
    float _15378 = _15308 * ((1u == (1u & _15275)) ? -1.0f : 1.0f);
    float _15380 = ((1u == _15288) ? -1.0f : 1.0f) * _15316;
    float _15384 = _14885 * _15376 + _15331;
    float _15387 = _14885 * _15378 + _15325;
    float _15390 = _14885 * _15380 + _15328;
    float _15395 = _15384 * _15384 + _15387 * _15387 + _15390 * _15390;

    out_t = _hit_t;
    out_val = 0u;
    out_rough = asuint(saturate(sqrt(_15395)));
}

void neighbor_blend(
    float abs_depth,
    float inv_n0,
    float inv_n1,
    float inv_n2,
    float inv_n3,
    float s0,
    float s1,
    float s2,
    float s3,
    float flag_val,
    out float out_shadow,
    out uint out_flag)
{
    float neg_d = -abs_depth;
    bool b0 = 0.02500000037252902984619140625f > abs(mad(neg_d, inv_n0, 1.0f));
    bool b1 = 0.02500000037252902984619140625f > abs(mad(neg_d, inv_n1, 1.0f));
    bool b2 = 0.02500000037252902984619140625f > abs(mad(neg_d, inv_n2, 1.0f));
    bool b3 = 0.02500000037252902984619140625f > abs(mad(neg_d, inv_n3, 1.0f));
    if (!b0 && !b1 && !b2 && !b3)
    {
        out_shadow = mad(0.25f, s3, mad(0.25f, s2, mad(0.25f, s1, 0.25f * s0)));
        out_flag = 0u;
    }
    else
    {
        float w0 = b0 ? 1.0f : 0.0f;
        float w1 = b1 ? 1.0f : 0.0f;
        float w2 = b2 ? 1.0f : 0.0f;
        float w3 = b3 ? 1.0f : 0.0f;
        float inv_w = 1.0f / (w0 + w1 + w2 + w3);
        out_shadow = mad(s3, inv_w * w3, mad(s2, inv_w * w2, mad(s1, inv_w * w1, s0 * (inv_w * w0))));
        out_flag = uint(flag_val);
    }
}

void eval_spatial_tap(
    uint tap_idx,
    uint _412,
    uint px,
    uint py,
    uint bx,
    uint by,
    float self_shadow,
    float proj_8,
    float k_proj,
    float proj_16,
    float proj_20,
    float proj_24,
    float proj_28,
    float proj_32,
    float proj_36,
    float proj_40,
    float proj_44,
    float proj_48,
    float _15726,
    float _15730,
    float _15734,
    float _15738,
    float _15781,
    uint _15787,
    uint _15794,
    uint _15799,
    uint _15804,
    float _15811,
    float _15814,
    float _15817,
    float _15838,
    uint4 _cbv_5824_0,
    uint4 _cbv_5824_1,
    uint4 _cbv_5824_2,
    uint4 _cbv_5824_3,
    uint _cbv_126_5_x,
    uint _slot_15655,
    uint _slot_368,
    uint _slot_15573,
    uint _slot_326,
    uint _slot_118_320,
    uint _slot_118_224,
    uint _slot_118_352,
    uint _slot_118_256,
    float abs_depth_center_neg,
    float inv_n0,
    float inv_n1,
    float inv_n2,
    float inv_n3,
    float s0,
    float s2,
    float s3,
    float flag_val,
    out uint out_flag,
    out float out_val)
{
    float4 tap_15655 = heap_tex2d(_slot_15655).Load(int3(uint2(px, py), 0u));
    uint tap_flags = asuint(heap_tex2d(_slot_368).Load(int3(uint2(px, py), 0u)).y);
    float tap_depth = _15781 - heap_tex2d(_slot_15573).Load(int3(uint2(px, py), 0u)).x;
    float tap_rcp_depth = 1.0f / tap_depth;
    float tap_z_raw = ((proj_8 == 0.0f) || (tap_rcp_depth == 0.0f)) ? 0.0f : (proj_8 * tap_rcp_depth);
    float tap_z = ((1u == (3u & tap_flags)) || ((2u == (7u & tap_flags)) || (1u == (1u & (tap_flags >> 6u))))) ? -tap_z_raw : tap_z_raw;

    float px_c = 0.5f + float(px);
    float py_c = 0.5f + float(py);
    float tap_x = tap_15655.x + px_c;
    float tap_y = tap_15655.y + py_c;
    float u_off = mad(_15726, _15734 * tap_x, -0.5f);
    float v_off = mad(_15730, _15738 * tap_y, -0.5f);
    uint u_i = uint(u_off);
    uint v_i = uint(v_off);

    if ((_15787 > u_i) || (_15794 < u_i))
    {
        out_flag = 1u;
        out_val = (6.103515625e-05f <= self_shadow) ? self_shadow : 0.0f;
        return;
    }

    float dither = frac(_15817 + heap_tex2darray(_slot_326).Load(int4(uint3(bx, by, 0u), 0u)).x);
    float dither_c = (dither >= 1.0f) ? 0.999999940395355224609375f : dither;
    float fu = frac(u_off);
    float fu_c = (fu >= 1.0f) ? 0.999999940395355224609375f : fu;
    float fv = frac(v_off);
    float fv_c = (fv >= 1.0f) ? 0.999999940395355224609375f : fv;
    float one_fu = 1.0f - fu_c;
    float one_fv = 1.0f - fv_c;
    float c2 = mad(one_fu, fv_c, one_fv);
    float c3 = mad(fv_c, fu_c, c2);
    bool c3_nz = (0.0f < c3) || (0.0f > c3);
    float w00 = c3_nz ? (one_fv * one_fu) : one_fu;
    float thr = c3_nz ? (c3 * dither_c) : dither_c;
    uint pick = c3_nz ? ((thr > w00) ? ((thr > one_fv) ? ((thr > c2) ? 3u : 2u) : 1u) : 0u) : 4294967295u;
    uint pick_x = 1u & pick;
    uint pick_y = pick >> 1u;
    uint ox = pick_x + (7u & u_i);
    uint oy = pick_y + (7u & v_i);

    uint ty_mod;
    uint ty_div;
    if (int(7) < int(oy))
    {
        uint oy_adj = oy + (uint(int(oy) >> 31) >> 29);
        ty_mod = oy - (4294967288u & oy_adj);
        ty_div = uint(int(oy_adj) >> 3);
    }
    else if (int(0) > int(oy))
    {
        uint oy_p1 = 1u + oy;
        uint oy_adj = oy_p1 + (uint(int(oy_p1) >> 31) >> 29);
        ty_mod = 7u + (oy_p1 - (4294967288u & oy_adj));
        ty_div = 4294967295u + uint(int(oy_adj) >> 3);
    }
    else
    {
        ty_mod = oy;
        ty_div = 0u;
    }

    uint gx = _15799 + u_i;
    uint gy = _15804 + v_i;
    uint tx = ((7u < ox) ? (ox >> 3u) : 0u) + uint(int(gx + (uint(int(gx) >> 31) >> 29)) >> 3);
    uint ty = ty_div + uint(int(gy + (uint(int(gy) >> 31) >> 29)) >> 3);

    uint tile_id = asuint(heap_tex2d(_slot_118_320).Load(int3(uint2(tx, ty), 0u)).x);
    uint hist_val;
    float hist_w;
    if (4294967295u != tile_id)
    {
        if (255u < tile_id)
        {
            uint tid = tile_id - 256u;
            uint q = tid / _cbv_126_5_x;
            uint r = tid - q * _cbv_126_5_x;
            uint packed = asuint(heap_tex2d(_slot_118_224).Load(int3(uint2(8u * r + (7u & ox), (q << 3u) + ty_mod), 0u)).x);
            float sv = 0.01587301678955554962158203125f * float(63u & packed);
            hist_val = asuint(sv * sv);
            hist_w = float((packed >> 6u) & 3u);
        }
        else
        {
            hist_val = asuint(float(tile_id) * (1.0f / 255.0f));
            hist_w = float(asuint(heap_tex2d(_slot_118_352).Load(int3(uint2(tx, ty), 0u)).x));
        }
    }
    else
    {
        hist_val = asuint(self_shadow);
        hist_w = 0.0f;
    }

    float hu = _15734 * (0.5f + float(int(uint(int(u_off)) + pick_x)));
    float hv = _15738 * (0.5f + float(int(uint(int(v_off)) + pick_y)));
    float hu_ndc = mad(hu, 2.0f, -1.0f);
    bool in_u = abs(hu_ndc) < 1.0f;
    float hv_2m1 = mad(hv, 2.0f, -1.0f);
    bool in_v = abs(hv_2m1) < 1.0f;

    uint res_val;
    float res_w;
    bool allow_neighbor;
    if (!(in_u && in_v))
    {
        res_val = asuint(self_shadow);
        res_w = 1.0f;
        allow_neighbor = (tap_idx != _412);
    }
    else
    {
        float hv_ndc = -hv_2m1;
        float abs_z = abs(tap_z);
        float rad = abs_z * k_proj * ((0.0f > tap_z) ? 6.0f : 38.0f);
        float ndc_x = mad(px_c + px_c, _15734, -1.0f);
        float ndc_y = mad(-(py_c + py_c), _15738, 1.0f);

        float rx = mad(asfloat(_cbv_5824_0.x), hu_ndc, mad(asfloat(_cbv_5824_0.y), hv_ndc, asfloat(_cbv_5824_0.z)));
        float ry = mad(asfloat(_cbv_5824_1.x), hu_ndc, mad(asfloat(_cbv_5824_1.y), hv_ndc, asfloat(_cbv_5824_1.z)));
        float rz = mad(asfloat(_cbv_5824_2.x), hu_ndc, mad(asfloat(_cbv_5824_2.y), hv_ndc, asfloat(_cbv_5824_2.z)));
        float d256 = abs(heap_tex2d(_slot_118_256).SampleLevel(_75, float2(hu, hv), 0.0f).x);

        float dx = asfloat(_cbv_5824_3.x) + mad(mad(proj_16, ndc_x, mad(ndc_y, proj_20, proj_24)), abs_z, -(rx * d256));
        float dy = asfloat(_cbv_5824_3.y) + mad(mad(proj_28, ndc_x, mad(ndc_y, proj_32, proj_36)), abs_z, -(ry * d256));
        float dz = asfloat(_cbv_5824_3.z) + mad(mad(proj_40, ndc_x, mad(ndc_y, proj_44, proj_48)), abs_z, -(rz * d256));
        float dot_l = mad(dz, _15838, mad(dx, _15811, dy * _15814));
        bool hit_center = sqrt(mad(-dot_l, dot_l, mad(dz, dz, mad(dx, dx, dy * dy)))) < rad;

        if (!hit_center || (0.0f == hist_w))
        {
            res_val = asuint(self_shadow);
            res_w = 1.0f;
            allow_neighbor = (tap_idx != _412);
        }
        else if (tap_idx == _412)
        {
            float w = min(3.0f, 1.0f + hist_w);
            res_val = asuint(mad(1.0f / w, self_shadow - asfloat(hist_val), asfloat(hist_val)));
            res_w = w;
            allow_neighbor = false;
        }
        else
        {
            res_val = hist_val;
            res_w = hist_w;
            allow_neighbor = false;
        }
    }

    if (allow_neighbor && (0.0199999995529651641845703125f <= abs(mad(abs_depth_center_neg, 1.0f / abs(tap_z), 1.0f))))
    {
        float n_shadow;
        uint n_flag;
        neighbor_blend(abs(tap_z), inv_n0, inv_n1, inv_n2, inv_n3, s0, self_shadow, s2, s3, flag_val, n_shadow, n_flag);
        out_flag = n_flag;
        out_val = (6.103515625e-05f <= n_shadow) ? n_shadow : 0.0f;
    }
    else
    {
        out_flag = uint(res_w);
        float v = asfloat(res_val);
        out_val = (6.103515625e-05f <= v) ? v : 0.0f;
    }
}

void comp_main()
{
    uint4 _103 = asuint(_71_m0[1u]);
    uint _108 = WaveReadLaneFirst(gl_LocalInvocationIndex);
    uint _113 = (_108 & 4294967264u) + WaveGetLaneIndex();
    uint _114 = _113 % 8u;
    uint _117 = (_113 / 8u) % 4u;
    uint _118 = _103.y;
    uint _119 = _103.x;

    uint _slot_126 = _54.Load<uint>(table_addr(_119, 5696u));
    uint4 _140 = asuint(table_cbv(_slot_126, 8u));
    uint _141 = _140.z;
    if ((1u & _141) == 1u)
    {
        return;
    }

    // Hoist dispatch/wave-uniform table slots and shifts.
    uint _162 = load_slot(table_addr(_118, 64u));
    uint _s162 = shift_of(_162);
    uint _175 = load_slot(table_addr(_118, 448u));
    uint _s175 = shift_of(_175);
    uint _186 = load_slot(table_addr(_119, 864u));
    uint _s186 = shift_of(_186);
    uint _slot_260 = load_slot(table_addr(_118, 672u));
    uint _slot_326 = load_slot(table_addr(_119, 4384u));
    uint _350 = load_slot(table_addr(_118, 192u));
    uint _s350 = shift_of(_350);
    uint _362 = load_slot(table_addr(_119, 768u));
    uint _s362 = shift_of(_362);
    uint _slot_368 = load_slot(table_addr(_119, 1728u));
    uint _842 = load_slot(table_addr(_119, 3968u));
    uint _slot_15573 = load_slot(table_addr(_119, 3520u));
    uint _slot_2960 = load_slot(table_addr(_119, 448u));
    uint _slot_2964 = load_slot(table_addr(_119, 640u));
    uint _s2964 = shift_of(_slot_2964);
    uint _slot_5824 = _54.Load<uint>(table_addr(_119, 5824u));
    uint4 _cbv_126_12;
    uint4 _cbv_126_5;
    {
        bool placed = (_slot_126 >> 31u) != 0u;
        ByteAddressBuffer b126 = ResourceDescriptorHeap[min(placed ? HEAP_VIEW_SLOT : _slot_126, 999999u)];
        uint base126 = placed ? (_slot_126 << 4u) : 0u;
        _cbv_126_5 = b126.Load4(base126 + (5u << 4u));
        _cbv_126_12 = b126.Load4(base126 + (12u << 4u));
    }

    uint _197 = heap_uav_raw(_175).Load<uint>(shifted_s(_s175, min((gl_WorkGroupID.x + _103.w) * 4u, 2147483584u)));
    uint _200 = WaveReadLaneFirst(_197);
    uint _201 = _114 >> 1u;
    uint _202 = _201 & 1u;
    uint _205 = (_200 >> 22u) & 511u;
    uint _209 = _205 << 9u;
    uint _211 = _200 & 2047u;
    uint _226 = (((_117 << 2u) & 4u) | (1u & _114)) + (2147483646u & _201);
    uint _231 = (_200 >> 11u) & 2047u;
    uint _237 = (_226 >> 2u) + (4294967294u & _117);
    bool _238 = 2u == _237;

    ByteAddressBuffer _buf186 = heap_srv_raw(_186);
    uint _239 = _buf186.Load<uint>(shifted_s(_s186, _209 | 84u)) & 511u;
    uint _240 = _239 << 3u;
    uint2 _246_253 = heap_srv_raw(_162).Load2(shifted_s(_s162, _240));
    uint _246 = _246_253.x;
    uint _253 = _246_253.y;

    uint _254 = _211 + 1u;
    bool _271 = 3u == _237;
    uint _274 = (_238 || _271) ? (_231 + 1u) : _231;
    uint _275 = _271 ? _254 : (_238 ? _211 : ((1u == _237) ? _254 : _211));
    uint _286 = uint(int(_253 + (uint(int(_253) >> 31) >> 29)) >> 3) + _274;
    uint _287 = uint(int(_246 + (uint(int(_246) >> 31) >> 29)) >> 3) + _275;

    float4 _300 = heap_rwtex2d_float(_slot_260)[uint2(_287, _286)].xxxx;
    uint _304 = asuint(_300.x);
    uint _309 = (0u == (2u & _304)) ? uint(asfloat(_cbv_126_12.y)) : 0u;
    heap_rwtex2d(_slot_260)[uint2(_287, _286)] = 0.0f.xxxx;

    uint _382 = (_226 & 3u) | (_202 << 2u);
    float _401 = (0.61803400516510009765625f * float(63u & _309)) + heap_tex2darray(_slot_326).Load(int4(uint3(63u & _226, (_117 & 62u) | _202, 0u), 0u)).x;
    float _403 = frac(_401);
    uint _412 = uint(8.0f * ((_403 >= 1.0f) ? 0.999999940395355224609375f : _403));
    uint _423 = (_382 & 1u) << 2u;
    uint _429 = _382 & 6u;

    ByteAddressBuffer _buf350 = heap_srv_raw(_350);
    float3 _350_4_12 = asfloat(_buf350.Load3(shifted_s(_s350, 4u)));
    float _350_4 = _350_4_12.x;
    float _447 = _350_4_12.y;
    float _861 = _350_4_12.z + 1.0f;
    float4 _350_16_28 = asfloat(_buf350.Load4(shifted_s(_s350, 16u)));
    float _458 = _350_16_28.x;
    float _464 = _350_16_28.y;
    float _470 = _350_16_28.z;
    float _476 = _350_16_28.w;
    float4 _350_32_44 = asfloat(_buf350.Load4(shifted_s(_s350, 32u)));
    float _482 = _350_32_44.x;
    float _488 = _350_32_44.y;
    float _500 = _350_32_44.z;
    float _506 = _350_32_44.w;
    float _512 = asfloat(_buf350.Load<uint>(shifted_s(_s350, 48u)));
    float4 _350_68_80 = asfloat(_buf350.Load4(shifted_s(_s350, 68u)));
    float _518 = _350_68_80.x;
    float _524 = _350_68_80.y;
    float _530 = _350_68_80.z;
    float _536 = _350_68_80.w;

    uint _543 = _274 << 3u;
    uint _544 = _275 << 3u;
    uint _545 = _423 + _544;
    uint _546 = _429 + _543;
    uint _547 = _545 + (_412 & 3u);
    uint _548 = _546 + (_412 >> 2u);
    float _549 = float(_547);
    float _551 = float(_548);
    float _553 = 0.5f + _549;
    uint _558 = asuint(heap_tex2d(_slot_368).Load(int3(uint2(_547, _548), 0u)).y);
    float _559 = 0.5f + _551;

    float _564 = _530 * _553 * 2.0f - 1.0f;
    float _568 = _536 * _559 * (-2.0f) + 1.0f;
    float _572 = _470 + _458 * _564 + _464 * _568;
    float _596 = _488 + _476 * _564 + _482 * _568;
    float _597 = _512 + _500 * _564 + _506 * _568;

    float4 _614 = heap_tex2d(load_slot(table_addr(_119, 4672u))).Load(int3(uint2(_547, _548), 0u));
    float4 _632 = heap_tex2d(load_slot(table_addr(_119, 3008u))).Load(int3(uint2(_547, _548), 0u));
    uint _635 = asuint(_632.y);
    uint _637 = asuint(_632.z);
    float _638 = _632.w;
    uint _639 = asuint(_638);
    float4 _648 = heap_tex2d(load_slot(table_addr(_119, 4000u))).Load(int3(uint2(_547, _548), 0u));
    float _650 = _648.x;
    uint _651 = asuint(_650);
    float4 _667 = heap_tex2d(load_slot(table_addr(_119, 5056u))).Load(int3(uint2(_547, _548), 0u));
    float _669 = _667.x;
    uint _670 = asuint(_669);
    float _671 = _667.y;
    uint _672 = asuint(_671);
    float _673 = _667.z;
    uint _674 = asuint(_673);
    float _675 = _667.w;
    uint _676 = asuint(_675);
    uint _681 = uint(255.0f * heap_tex2d(load_slot(table_addr(_119, 2336u))).Load(int3(uint2(_547, _548), 0u)).w);
    uint _682 = 31u & _681;

    uint _693 = (uint(255.0f * _614.z) << 8u) | uint(255.0f * _614.y);
    float _706 = (0.00024420025874860584735870361328125f * float(4095u & _693)) * 2.0f - 1.0f;
    float _711 = (0.00024420025874860584735870361328125f * float((((uint(255.0f * _614.w) << 16u) | _693) >> 12u) & 4095u)) * 2.0f - 1.0f;
    float _714 = (1.0f - abs(_706)) - abs(_711);
    float _723 = saturate(-_714);
    float _733 = _706 + ((0.0f <= _706) ? -_723 : _723);
    float _734 = _711 + ((0.0f <= _711) ? -_723 : _723);
    float _740 = rsqrt(_714 * _714 + _733 * _733 + _734 * _734);
    float _741 = _733 * _740;
    uint _742 = asuint(_741);
    float _744 = _650 * 2.0f - 1.0f;
    float _745 = _734 * _740;
    uint _746 = asuint(_745);
    float _747 = asfloat(heap_srv_raw(_362).Load<uint>(shifted_s(_s362, 308u))) * 0.5f;
    float _749 = _714 * _740;
    uint _750 = asuint(_749);
    float _757 = (_744 * abs(_744)) * (5.75904178619384765625f * _747);
    uint _758 = asuint(_757);
    uint _760 = uint(255.0f * _648.z);
    uint _762 = (uint(255.0f * _648.w) << 8u) | _760;

    uint _819 = lut_material_flags(_682);

    float _833 = float(int(_547));
    float _834 = _518 - 1.0f;
    float _835 = _524 - 1.0f;
    float _836 = float(int(_548));
    uint _859 = uint(int(_835));
    uint _860 = uint(int(_834));
    float _862 = 0.5f + _833;
    uint _863 = (_833 == _834) ? 4294967295u : 1u;
    uint _867 = (int(_548) < 0) ? _548 : 0u;
    uint _869 = (int(_548) > 0) ? _548 : 0u;
    uint _871 = (int(_869) < int(_859)) ? _869 : _859;

    Texture2D<float4> _tex842 = heap_tex2d(_842);
    float _875 = _861 - abs(_tex842.Load(int3(uint2(_547, _548), 0u)).x);
    float _876 = 0.5f + _836;
    uint _877 = _863 + _547;
    uint _878 = (_836 == _835) ? 4294967295u : 1u;
    float _880 = float(int(_863));
    uint _883 = (int(_877) < 0) ? _877 : 0u;
    uint _885 = (int(_877) > 0) ? _877 : 0u;
    uint _887 = (int(_885) < int(_860)) ? _885 : _860;
    uint _890 = _878 + _548;
    uint _892 = (int(_547) < 0) ? _547 : 0u;
    uint _894 = (int(_547) > 0) ? _547 : 0u;
    uint _896 = (int(_894) < int(_860)) ? _894 : _860;
    float _899 = float(int(_878));
    float _901 = (_536 * _876) * (-2.0f) + 1.0f;
    float _902 = 1.0f / _875;
    uint _904 = (int(_890) < 0) ? _890 : 0u;
    uint _906 = (int(_890) > 0) ? _890 : 0u;
    uint _908 = (int(_906) < int(_859)) ? _906 : _859;
    float _914 = _899 + _899;
    float _916 = (_530 * _862) * 2.0f - 1.0f;
    float _917 = _880 + _880;
    float4 _921 = heap_tex2d(load_slot(table_addr(_119, 3488u))).Load(int3(uint2(_547, _548), 0u));
    float _926 = _921.w;

    float _932 = (-_914) * _536 + _901;
    float _934 = _530 * _917 + _916;
    float _938 = _447 * _902;
    uint _939 = asuint(_938);

    float _946 = _572 * _938;
    float _949 = _500 * _934 + _506 * _901;
    float _951 = _458 * _916 + _464 * _932;
    float _952 = _597 * _938;
    float _955 = _500 * _916 + _506 * _932;
    float _957 = _458 * _934 + _464 * _901;
    float _959 = _476 * _934 + _482 * _901;
    float _962 = _476 * _916 + _482 * _932;
    float _963 = _512 + _949;
    float _964 = _596 * _938;
    float _966 = _512 + _955;
    float _967 = _488 + _959;
    float _969 = _861 - abs(_tex842.Load(int3(uint2((int(_883) > int(_887)) ? _883 : _887, (int(_867) > int(_871)) ? _867 : _871), 0u)).x);
    float _971 = _861 - abs(_tex842.Load(int3(uint2((int(_892) > int(_896)) ? _892 : _896, (int(_904) > int(_908)) ? _904 : _908), 0u)).x);
    float _976 = _470 + _951;
    float _981 = _470 + _957;
    uint _983 = (uint(255.0f * _921.y) << 8u) | uint(255.0f * _921.x);
    float _984 = _447 * (1.0f / _969);
    float _985 = _488 + _962;
    float _988 = _447 * (1.0f / _971);
    float _992 = _984 * _963 - _952;
    float _995 = _984 * _981 - _946;
    float _1000 = _988 * _976 - _946;
    float _1004 = _984 * _967 - _964;
    float _1006 = _988 * _966 - _952;
    float _1008 = _988 * _985 - _964;

    float _1016 = _995 * _1006 - _992 * _1000;
    float _1019 = (0.00024420025874860584735870361328125f * float(4095u & _983)) * 2.0f - 1.0f;
    float _1022 = _992 * _1008 - _1004 * _1006;
    float _1025 = _1004 * _1000 - _995 * _1008;
    float _1028 = (0.00024420025874860584735870361328125f * float((((uint(255.0f * _921.z) << 16u) | _983) >> 12u) & 4095u)) * 2.0f - 1.0f;
    float _1036 = (1.0f - abs(_1019)) - abs(_1028);
    uint _1031 = 128u & _819;
    float _1046 = saturate(-_1036);
    float _1047 = rsqrt(_1016 * _1016 + _1022 * _1022 + _1025 * _1025);
    float _1054 = _1047 * _1016;
    float _1055 = _1047 * _1022;
    float _1056 = _1047 * _1025;
    float _1057 = 1.0f - _926;
    uint _1058 = asuint(_1057);
    float _1060 = _1028 + ((0.0f <= _1028) ? -_1046 : _1046);
    uint _1061 = asuint(_1060);
    float _1062 = (_863 != _878) ? -1.0f : 1.0f;
    float _1063 = _1062 * _1054;
    float _1064 = _1062 * _1055;
    float _1065 = _1062 * _1056;
    float _1066 = _1019 + ((0.0f <= _1019) ? -_1046 : _1046);
    uint _1069 = 7u & _558;
    bool _1075 = 4u == _1069;
    float _1080 = rsqrt(_1036 * _1036 + _1066 * _1066 + _1060 * _1060);
    float _1082 = rsqrt(_1065 * _1065 + _1063 * _1063 + _1064 * _1064);
    float _1084 = _1066 * _1080;
    uint _1085 = asuint(_1084);
    float _1086 = _1060 * _1080;
    uint _1087 = asuint(_1086);
    float _1088 = _1036 * _1080;
    uint _1089 = asuint(_1088);
    float _1090 = _1082 * _1064;
    uint _1091 = asuint(_1090);
    float _1092 = _1082 * _1063;
    uint _1093 = asuint(_1092);
    float _1094 = _1082 * _1065;
    uint _1095 = asuint(_1094);
    bool _1096 = 0u == _1031;

    uint _1830;
    uint _1831;
    uint _1832;
    uint _1833;
    uint _1834;
    uint _1835;
    uint _1836;
    uint _1837;
    uint _1838;
    uint _1839;
    uint _1840;
    uint _1841;
    uint _1842;
    if (_1096)
    {
        uint _1097 = 9216u & _819;
        bool _1099 = 0u == _1097;
        uint _1267;
        uint _1268;
        uint _1269;
        uint _1270;
        uint _1271;
        if (_1099)
        {
            uint _1100 = 5u & _819;
            bool _1101 = 5u == _1100;
            uint _1102 = _1101 ? _819 : _1061;
            uint _1103 = _1101 ? 0u : _1097;
            uint _1104 = _1101 ? 0u : _1100;
            uint _25145;
            uint _25149;
            uint _25153;
            uint _25157;
            uint _25161;
            if (_1101)
            {
                _25145 = _1104;
                _25149 = _637;
                _25153 = _1104;
                _25157 = _1103;
                _25161 = _1102;
            }
            else
            {
                uint _1105 = 32769u & _819;
                bool _1106 = 32769u == _1105;
                uint _1107 = _1106 ? _819 : _1102;
                uint _1108 = _1106 ? 0u : _1103;
                uint _1109 = _1106 ? 0u : _1105;
                uint _25144;
                uint _25148;
                uint _25152;
                uint _25156;
                uint _25160;
                if (_1106)
                {
                    _25144 = _1109;
                    _25148 = _637;
                    _25152 = _1109;
                    _25156 = _1108;
                    _25160 = _1107;
                }
                else
                {
                    uint _1110 = 3u & _819;
                    bool _1111 = 3u == _1110;
                    uint _1112 = _1111 ? _819 : _1107;
                    uint _1113 = _1111 ? 0u : _1108;
                    uint _1114 = _1111 ? 0u : _1110;
                    uint _25143;
                    uint _25147;
                    uint _25151;
                    uint _25155;
                    uint _25159;
                    if (_1111)
                    {
                        _25143 = _1114;
                        _25147 = _637;
                        _25151 = _1114;
                        _25155 = _1113;
                        _25159 = _1112;
                    }
                    else
                    {
                        uint _1115 = 4097u & _819;
                        bool _1116 = 4097u == _1115;
                        uint _1117 = _1116 ? _819 : _1112;
                        uint _1118 = _1116 ? 0u : _1113;
                        uint _1119 = _1116 ? 0u : _1115;
                        uint _25142;
                        uint _25146;
                        uint _25150;
                        uint _25154;
                        uint _25158;
                        if (_1116)
                        {
                            _25142 = _1119;
                            _25146 = _637;
                            _25150 = _1119;
                            _25154 = _1118;
                            _25158 = _1117;
                        }
                        else
                        {
                            bool _1121 = 12u == (12u & _819);
                            uint _1167;
                            uint _1168;
                            uint _1169;
                            if (_1121)
                            {
                                bool _1123 = 0u == (32u & _819);
                                uint _1124 = _1123 ? 0u : _1118;
                                uint _1162;
                                uint _1163;
                                if (_1123)
                                {
                                    _1162 = _637;
                                    _1163 = _1124;
                                }
                                else
                                {
                                    uint _1128 = uint(255.0f * _675);
                                    bool _1131 = 32767u < ((_1128 << 8u) + uint(255.0f * _673));
                                    _1162 = _1128;
                                    _1163 = heap_srv_raw(_362).Load<uint>(shifted_s(_s362, _1131 ? 1504u : 1508u));
                                }
                                _1167 = _1162;
                                _1168 = _1163;
                                _1169 = (0.0f < _638) ? (16u | _819) : _819;
                            }
                            else
                            {
                                _1167 = _637;
                                _1168 = _1118;
                                _1169 = _1117;
                            }
                            uint _1259;
                            uint _1260;
                            uint _1262;
                            if (_1121)
                            {
                                _1259 = _1167;
                                _1260 = _639;
                                _1262 = _1169;
                            }
                            else
                            {
                                uint _1170 = 10u & _819;
                                bool _1171 = 10u == _1170;
                                uint _1172 = 16u | _819;
                                bool _1174 = 0.0f < _638;
                                if (_1171)
                                {
                                    _1259 = _1167;
                                    _1260 = _639;
                                    _1262 = _1174 ? _1172 : _819;
                                }
                                else
                                {
                                    uint _1178 = 32832u & _819;
                                    uint _1253;
                                    uint _1254;
                                    uint _1255;
                                    if (32832u != _1178)
                                    {
                                        uint _1180 = 4096u & _819;
                                        bool _1181 = 0u == _1180;
                                        uint _1227;
                                        uint _1228;
                                        uint _1229;
                                        if (_1181)
                                        {
                                            uint _1182 = 16u & _819;
                                            bool _1183 = 0u == _1182;
                                            if (_1183)
                                            {
                                                uint _1184 = 16896u & _819;
                                                if (0u == _1184)
                                                {
                                                    bool _1188 = 0u == (1u & _819);
                                                    bool _1192 = _1188 && (0u != _819) && _1174;
                                                    _1227 = (_1188 && _1192) ? _639 : 0u;
                                                    _1228 = _1188 ? _1172 : _1184;
                                                    _1229 = (_1188 && _1192) ? _1172 : _819;
                                                }
                                                else
                                                {
                                                    _1227 = 0u;
                                                    _1228 = _1184;
                                                    _1229 = _819;
                                                }
                                            }
                                            else
                                            {
                                                bool _1206 = 27u == _682;
                                                uint _1221_u = asuint(0.066666670143604278564453125f * float((uint(255.0f * _638) >> 4u) & 15u));
                                                _1227 = _1206 ? _1221_u : _639;
                                                _1228 = _1178;
                                                _1229 = _819;
                                            }
                                            _1253 = _1227;
                                            _1254 = _1228;
                                            _1255 = _1229;
                                        }
                                        else
                                        {
                                            uint _1231 = 1u & (_819 >> 17u);
                                            if (1u == _1231)
                                            {
                                                uint _1237 = uint(255.0f * _638);
                                                bool _1239 = 1u == (1u & (_819 >> 4u));
                                                _1253 = _1239 ? asuint(0.066666670143604278564453125f * float((_1237 >> 4u) & 15u)) : 0u;
                                                _1254 = _1237;
                                                _1255 = _819;
                                            }
                                            else
                                            {
                                                _1253 = 0u;
                                                _1254 = _1231;
                                                _1255 = _819;
                                            }
                                        }
                                    }
                                    else
                                    {
                                        _1253 = 0u;
                                        _1254 = _1178;
                                        _1255 = _819;
                                    }
                                    _1259 = _1254;
                                    _1260 = _1253;
                                    _1262 = _1255;
                                }
                            }
                            _25142 = _1260;
                            _25146 = _1259;
                            _25150 = _1260;
                            _25154 = 0u;
                            _25158 = _1262;
                        }
                        _25143 = _25142;
                        _25147 = _25146;
                        _25151 = _25150;
                        _25155 = _25154;
                        _25159 = _25158;
                    }
                    _25144 = _25143;
                    _25148 = _25147;
                    _25152 = _25151;
                    _25156 = _25155;
                    _25160 = _25159;
                }
                _25145 = _25144;
                _25149 = _25148;
                _25153 = _25152;
                _25157 = _25156;
                _25161 = _25160;
            }
            _1267 = _25145;
            _1268 = _25149;
            _1269 = _25153;
            _1270 = _25157;
            _1271 = _25161;
        }
        else
        {
            _1267 = _635;
            _1268 = _637;
            _1269 = _639;
            _1270 = _1097;
            _1271 = _1061;
        }

        uint _25090;
        uint _25091;
        uint _25092;
        uint _25093;
        uint _25094;
        uint _25095;
        uint _25096;
        uint _25097;
        uint _25098;
        uint _25099;
        if (_1099)
        {
            _25090 = _758;
            _25091 = _1271;
            _25092 = _750;
            _25093 = _746;
            _25094 = _742;
            _25095 = _1269;
            _25096 = _672;
            _25097 = _674;
            _25098 = _676;
            _25099 = _1270;
        }
        else
        {
            uint _1288 = uint(_518 * _551 + _549);
            uint _1297 = (1u << (_1288 & 31u)) & asuint(heap_buf(load_slot(table_addr(_119, 416u))).Load(min(_1288 >> 5u, 134217727u)).x);
            uint _1298 = 8192u & _819;
            bool _1300 = 0u != _1297;
            bool _1301 = 0u == _1298;
            uint _1703;
            uint _1704;
            uint _1705;
            uint _1708;
            uint _1709;
            uint _1710;
            uint _1711;
            uint _1712;
            uint _1713;
            uint _1714;
            uint _1715;
            uint _1716;
            uint _1717;
            uint _1718;
            uint _1719;
            if (_1301)
            {
                if (1u == (1u & (_819 >> 10u)))
                {
                    uint _1324 = uint(255.0f * _671);
                    uint _1330 = ((_1324 << 8u) & 1792u) | uint(255.0f * _669);
                    bool _1334 = 2047u != _1330;
                    uint _slot_5568 = _54.Load<uint>(table_addr(_119, 5568u));
                    uint _1512;
                    uint _1513;
                    uint _1514;
                    uint _1515;
                    uint _1516;
                    uint _1517;
                    uint _1518;
                    uint _1519;
                    uint _1520;
                    uint _1521;
                    uint _1522;
                    uint _1523;
                    if (_1334)
                    {
                        uint _1345 = load_slot(table_addr(_119, 992u));
                        uint _s1345 = shift_of(_1345);
                        ByteAddressBuffer _b1345 = heap_srv_raw(_1345);
                        uint _1346 = _1330 * 32u;
                        float3 _1360 = asfloat(_b1345.Load3(shifted_s(_s1345, min(_1346, 2147483584u))));
                        float3 _1376 = asfloat(_b1345.Load3(shifted_s(_s1345, min(_1346 + 12u, 2147483584u))));
                        float _1361 = _1360.x;
                        float _1362 = _1360.y;
                        float _1363 = _1360.z;
                        float _1377 = _1376.x;
                        float _1379 = _1376.y;
                        float _1381 = _1376.z;
                        float _1387 = _1361 * _1377 + _1362 * _1379 + _1363 * _1381;
                        float _1393 = _1361 - _1377 * _1387;
                        float _1390 = _1362 - _1379 * _1387;
                        float _1396 = _1363 - _1381 * _1387;
                        float _1402 = rsqrt(_1393 * _1393 + _1390 * _1390 + _1396 * _1396);
                        float _1403 = _1393 * _1402;
                        float _1405 = _1390 * _1402;
                        float _1407 = _1396 * _1402;

                        float _1416 = _1362 * _1381 - _1363 * _1379;
                        float _1413 = _1363 * _1377 - _1361 * _1381;
                        float _1421 = _1361 * _1379 - _1362 * _1377;
                        float _1426 = rsqrt(_1416 * _1416 + _1413 * _1413 + _1421 * _1421);
                        float _1427 = _1426 * _1416;
                        float _1429 = _1426 * _1413;
                        float _1431 = _1426 * _1421;

                        _1512 = asuint(_1377);
                        _1513 = asuint(_1379);
                        _1514 = asuint(_1381);
                        _1515 = asuint(_1407);
                        _1516 = asuint(_1403);
                        _1518 = asuint(_1405);
                        _1519 = asuint(_1431);
                        _1520 = asuint(_1427);
                        _1521 = asuint(_1429);

                        if (1.0f > _673)
                        {
                            uint4 _1448 = asuint(table_cbv(_slot_5568, 3u));
                            float _1464 = 1.0f - _673;
                            float _1465 = asfloat(_1448.w);
                            float4 _1473 = heap_tex2d(load_slot(table_addr(_119, 1472u))).SampleLevel(_74, float2(_1465 * asfloat(_1267), _1465 * asfloat(_1268)), 0.0f);
                            float _1482 = asfloat(_1448.z);
                            float _1483 = _1482 * (_1473.y * 2.0f - 1.0f);
                            float _1484 = _1482 * (_1473.x * 2.0f - 1.0f);
                            float _1495 = _1464 * (_1405 * _1484 + _1429 * _1483) + _745;
                            float _1497 = _1464 * (_1403 * _1484 + _1427 * _1483) + _741;
                            float _1499 = _1464 * (_1407 * _1484 + _1431 * _1483) + _749;
                            float _1505 = rsqrt(_1495 * _1495 + _1497 * _1497 + _1499 * _1499);
                            _1517 = asuint(_1505 * _1499);
                            _1522 = asuint(_1505 * _1495);
                            _1523 = asuint(_1505 * _1497);
                        }
                        else
                        {
                            _1517 = _750;
                            _1522 = _746;
                            _1523 = _742;
                        }
                    }
                    else
                    {
                        _1512 = 0u;
                        _1513 = 0u;
                        _1514 = 1065353216u;
                        _1515 = 0u;
                        _1516 = 1065353216u;
                        _1517 = _750;
                        _1518 = 0u;
                        _1519 = 0u;
                        _1520 = 0u;
                        _1521 = 1065353216u;
                        _1522 = _746;
                        _1523 = _742;
                    }

                    float _1524 = asfloat(_1523);
                    float _1526 = asfloat(_1522);
                    float _1528 = asfloat(_1517);
                    float _1530 = asfloat((0u == (8u & _1324)) ? _674 : 0u);
                    float _1534 = _1057 * (_1084 - _1524) + _1524;
                    float _1536 = _1057 * (_1086 - _1526) + _1526;
                    float _1538 = _1057 * (_1088 - _1528) + _1528;
                    float _1543 = _1534 * _1534 + _1536 * _1536 + _1538 * _1538;
                    float _1545 = rsqrt(_1543);
                    float _1546 = _1534 * _1545;
                    float _1548 = _1536 * _1545;
                    float _1550 = _1538 * _1545;

                    uint _1679;
                    uint _1680;
                    uint _1681;
                    uint _1682;
                    uint _1683;
                    uint _1684;
                    uint _1685;
                    uint _1686;
                    if (!_1334 || (0.01960784383118152618408203125f >= _1530))
                    {
                        _1679 = _1513;
                        _1680 = asuint(_1543);
                        _1681 = _1330;
                        _1682 = _1516;
                        _1683 = 1u | _819;
                        _1684 = _742;
                        _1685 = _746;
                        _1686 = _750;
                    }
                    else
                    {
                        float _1558 = asfloat(_1268) * 2.0f - 1.0f;
                        float _1561 = asfloat(_1267) * 2.0f - 1.0f;
                        uint4 _1575 = asuint(table_cbv(_slot_5568, 5u));
                        float _1588 = _1561 * asfloat(_1518) + _1558 * asfloat(_1521);
                        float _1590 = _1561 * _1561 + _1558 * _1558;
                        float _1593 = _1561 * asfloat(_1516) + _1558 * asfloat(_1520);
                        float _1596 = _1561 * asfloat(_1515) + _1558 * asfloat(_1519);
                        float _1602 = _1588 * _1588 + _1593 * _1593 + _1596 * _1596;
                        float _1605 = sqrt(_1590) * asfloat(_1575.x);
                        float _1609 = -rsqrt(_1602);
                        float _1610 = asfloat(_1513);
                        float _1613 = _1588 * _1609 - _1610;
                        float _1614 = asfloat(_1512);
                        float _1617 = _1593 * _1609 - _1614;
                        float _1618 = asfloat(_1514);
                        float _1621 = _1596 * _1609 - _1618;
                        float _1626 = asfloat(_1575.y);
                        float _1628 = _1626 * _1613 + _1610;
                        float _1630 = _1626 * _1617 + _1614;
                        float _1632 = _1626 * _1621 + _1618;
                        float _1633 = exp2(asfloat(_1575.z) * log2(saturate(_1605)));
                        float _1638 = (_1610 - _1628) * _1633 + _1628;
                        float _1640 = (_1614 - _1630) * _1633 + _1630;
                        float _1642 = (_1618 - _1632) * _1633 + _1632;
                        float _1648 = rsqrt(_1638 * _1638 + _1640 * _1640 + _1642 * _1642);
                        float _1659 = _1530 * (_1638 * _1648 - _745) + _745;
                        float _1661 = _1530 * (_1640 * _1648 - _741) + _741;
                        float _1664 = _1530 * (_1642 * _1648 - _749) + _749;
                        float _1669 = _1659 * _1659 + _1661 * _1661 + _1664 * _1664;
                        float _1671 = rsqrt(_1669);
                        _1679 = asuint(_1664);
                        _1680 = asuint(_1671);
                        _1681 = asuint(_1669);
                        _1682 = asuint(_1602);
                        _1683 = 2053u | _819;
                        _1684 = asuint(_1671 * _1661);
                        _1685 = asuint(_1671 * _1659);
                        _1686 = asuint(_1671 * _1664);
                    }
                    _1703 = 0u;
                    _1704 = 0u;
                    _1705 = _1679;
                    _1708 = _1681;
                    _1709 = heap_srv_raw(_362).Load<uint>(shifted_s(_s362, 1500u));
                    _1710 = _1682;
                    _1711 = asuint(_1546);
                    _1712 = asuint(_1548);
                    _1713 = asuint(_1550);
                    _1714 = (uint(255.0f * _650) >> 6u) & 1u;
                    _1715 = _1683;
                    _1716 = _1058;
                    _1717 = _1684;
                    _1718 = _1685;
                    _1719 = _1686;
                }
                else
                {
                    _1703 = _758;
                    _1704 = 0u;
                    _1705 = _670;
                    _1708 = _676;
                    _1709 = 0u;
                    _1710 = _651;
                    _1711 = _1085;
                    _1712 = _1087;
                    _1713 = _1089;
                    _1714 = 0u;
                    _1715 = _819;
                    _1716 = 0u;
                    _1717 = _742;
                    _1718 = _746;
                    _1719 = _750;
                }
            }
            else
            {
                _1703 = _758;
                _1704 = _1298;
                _1705 = _670;
                _1708 = _676;
                _1709 = _1270;
                _1710 = _651;
                _1711 = _1085;
                _1712 = _1087;
                _1713 = _1089;
                _1714 = asuint(_1036);
                _1715 = _1271;
                _1716 = asuint(_1082);
                _1717 = _1031;
                _1718 = asuint(_995);
                _1719 = asuint(_959);
            }

            uint _1769;
            uint _1770;
            uint _1771;
            uint _1772;
            uint _1773;
            uint _1774;
            uint _1775;
            uint _1776;
            uint _1777;
            uint _1778;
            uint _1779;
            uint _1780;
            if (_1301)
            {
                _1769 = _1703;
                _1770 = _1704;
                _1771 = _1709;
                _1772 = _1711;
                _1773 = _1712;
                _1774 = _1713;
                _1775 = _1714;
                _1776 = _1715;
                _1777 = _1716;
                _1778 = _1717;
                _1779 = _1718;
                _1780 = _1719;
            }
            else
            {
                uint _1723 = uint(255.0f * asfloat(_1705));
                uint _1725 = 127u & _1723;
                uint _1728 = (_1723 & 128u) | _1297;
                uint _1739 = (0u != _1728) ? ((uint(255.0f * asfloat(_1710)) >> 6u) & 1u) : 0u;
                _1769 = 0u;
                _1770 = _1708;
                _1771 = _1725;
                _1775 = _1739;
                _1776 = 16u | _819;
                _1778 = _742;
                _1779 = _746;
                _1780 = _750;
                if (_1300)
                {
                    float _1748 = (asfloat(_1712) - _745) * _1057 + _745;
                    float _1750 = (asfloat(_1711) - _741) * _1057 + _741;
                    float _1752 = (asfloat(_1713) - _749) * _1057 + _749;
                    float _1758 = rsqrt(_1748 * _1748 + _1750 * _1750 + _1752 * _1752);
                    _1772 = asuint(_1750 * _1758);
                    _1773 = asuint(_1748 * _1758);
                    _1774 = asuint(_1752 * _1758);
                    _1777 = _1058;
                }
                else
                {
                    _1772 = _1711;
                    _1773 = _1712;
                    _1774 = _1713;
                    _1777 = 0u;
                }
            }

            uint _1816;
            uint _1817;
            uint _1818;
            uint _1819;
            if ((0u == _1775) || (0u == ((_1776 & 1024u) | _1297)))
            {
                _1816 = _1708;
                _1817 = _1778;
                _1818 = _1779;
                _1819 = _1780;
            }
            else
            {
                float _1788 = asfloat(_1779);
                float _1791 = asfloat(_1778);
                float _1794 = asfloat(_1780);
                float _1796 = asfloat(_1777);
                float _1798 = (asfloat(_1773) - _1788) * _1796 + _1788;
                float _1800 = (asfloat(_1772) - _1791) * _1796 + _1791;
                float _1802 = (asfloat(_1774) - _1794) * _1796 + _1794;
                float _1807 = _1798 * _1798 + _1800 * _1800 + _1802 * _1802;
                float _1809 = rsqrt(_1807);
                _1816 = asuint(_1807);
                _1817 = asuint(_1800 * _1809);
                _1818 = asuint(_1798 * _1809);
                _1819 = asuint(_1802 * _1809);
            }
            _25090 = _1769;
            _25091 = _1776;
            _25092 = _1819;
            _25093 = _1818;
            _25094 = _1817;
            _25095 = _1770;
            _25096 = _672;
            _25097 = _674;
            _25098 = _1816;
            _25099 = _1771;
        }
        _1830 = 0u;
        _1831 = 0u;
        _1832 = _25090;
        _1833 = _25091;
        _1834 = _25092;
        _1835 = _25093;
        _1836 = _25094;
        _1837 = _25095;
        _1838 = _25096;
        _1839 = _25097;
        _1840 = _25098;
        _1841 = _25099;
        _1842 = 1065353216u;
    }
    else
    {
        _1830 = _635;
        _1831 = _639;
        _1832 = _758;
        _1833 = _819;
        _1834 = _750;
        _1835 = _746;
        _1836 = _742;
        _1837 = _639;
        _1838 = _672;
        _1839 = _674;
        _1840 = _676;
        _1841 = asuint(_926);
        _1842 = _651;
    }

    uint _1880;
    uint _1881;
    uint _1883;
    uint _1884;
    if (_1096)
    {
        _1880 = _1830;
        _1881 = _1831;
        _1883 = _1841;
        _1884 = _1842;
    }
    else
    {
        float _1845 = asfloat(_1839) * 2.0f - 1.0f;
        float _1848 = asfloat(_1840) * 2.0f - 1.0f;
        float _1853 = (1.0f - abs(_1845)) - abs(_1848);
        float _1860 = saturate(-_1853);
        float _1864 = _1848 + ((0.0f <= _1848) ? -_1860 : _1860);
        float _1866 = _1845 + ((0.0f <= _1845) ? -_1860 : _1860);
        float _1872 = rsqrt(_1853 * _1853 + _1866 * _1866 + _1864 * _1864);
        _1880 = asuint(_1864 * _1872);
        _1881 = asuint(_1866 * _1872);
        _1883 = 0u;
        _1884 = asuint(_1853 * _1872);
    }

    float3 _186_0 = asfloat(_buf186.Load3(shifted_s(_s186, _209)));
    float _1896 = _186_0.x;
    float _1902 = _186_0.y;
    float _1908 = _186_0.z;
    uint _1940 = _buf186.Load<uint>(shifted_s(_s186, _209 + 108u));
    uint2 _186_128 = _buf186.Load2(shifted_s(_s186, _209 + 128u));
    uint _15464 = _186_128.x;
    uint _15535 = WaveReadLaneFirst(_1940);

    bool _1910 = 5u == _1069;
    bool _1914 = _1910 || (0u == (128u & _1833));
    uint _1916 = _1914 ? _1835 : _1880;

    uint _15424;
    uint _15425;
    uint _15426;
    uint _15427;
    uint _15428;
    uint _15432;
    if ((_518 <= _549) || (_524 <= _551))
    {
        _15424 = asuint(_549);
        _15425 = asuint(_551);
        _15426 = _1880;
        _15427 = 3296329728u;
        _15428 = 0u;
        _15432 = 0u;
    }
    else if (((_1940 >> 21u) & 1u) == 0u)
    {
        _15424 = asuint(_1908 - _952);
        _15425 = asuint(_1896 - _946);
        _15426 = asuint(_1902 - _964);
        _15427 = 3296329728u;
        _15428 = 1065353216u;
        _15432 = 0u;
    }
    else
    {
        uint2 _186_20 = _buf186.Load2(shifted_s(_s186, _209 + 20u));
        uint _1963 = _186_20.x;
        uint _1970 = _186_20.y;
        if ((_1970 & 268435456u) == 0u)
        {
            _15424 = 0u;
            _15425 = 0u;
            _15426 = 0u;
            _15427 = 3296329728u;
            _15428 = 1065353216u;
            _15432 = 0u;
        }
        else
        {
            uint2 _186_32 = _buf186.Load2(shifted_s(_s186, _209 + 32u));
            uint _2016 = _186_32.x;
            uint _2023 = _186_32.y;
            uint _2055 = load_slot(table_addr(_119, 320u));
            uint _s2055 = shift_of(_2055);
            uint _2066 = asuint(heap_buf(load_slot(table_addr(_119, 1312u))).Load(min(((127u & uint(_553)) | (114688u & (_309 << 11u))) | (16256u & (uint(_559) << 7u)), 134217727u)).x);
            float _2072 = spvUnpackHalf2x16(_buf186.Load<uint>(shifted_s(_s186, _209 + 104u)) & 65535u).x;
            float _2075 = 0.004999999888241291046142578125f * (0.5f * _938);
            bool _2099 = 1u == (3u & _558);
            float _2111 = 0.00390625f * (0.5f + float(_2066 & 255u));
            float _2114 = 0.00390625f * (0.5f + float((_2066 >> 8u) & 255u));
            float _2115 = 0.00390625f * (0.5f + float((_2066 >> 16u) & 255u));
            uint _2116 = _2099 ? 0u : asuint(_2075);

            uint _slot_1344 = load_slot(table_addr(_119, 1344u));
            uint _slot_224 = load_slot(table_addr(_119, 224u));
            uint _s224 = shift_of(_slot_224);
            uint _2155 = 0u;
            if (65535u != _762)
            {
                uint _idx = (heap_srv_raw(_slot_1344).Load<uint>(min(_762 * 48u + 12u, 2147483584u)) >> 16u) * 32u + 24u;
                _2155 = asuint(0.0039215688593685626983642578125f * float((heap_srv_raw(_slot_224).Load<uint>(shifted_s(_s224, min(_idx, 2147483584u))) >> 24u) & 255u));
            }

            float _2160 = asfloat(_1837);
            float _2164 = spvUnpackHalf2x16(_15464 & 65535u).x;
            uint _2166 = ((_2023 << 5u) & 4292870144u) | (_1940 & 2097151u);
            float _2173 = spvUnpackHalf2x16(_2023 & 65535u).x;
            float _2183 = max(0.00999999977648258209228515625f, _2164);
            float _2187 = _1094 * asfloat(_1834) + _1090 * asfloat(_1836) + _1092 * asfloat(_1835);
            uint _2188 = ((((_1940 >> 23u) & 1u) != 0u) ? 2147483648u : 0u) | ((_buf186.Load<uint>(shifted_s(_s186, _209 + 140u)) >> 3u) & 2097151u);
            float _2189 = _2187 * _2187;
            float _2199 = 1.0f - _2189 * _2189;
            float _2201 = asfloat(((0.0f < _2160) && (0u == (3104u & _1833)) && (5u != _1069)) ? 1000593162u : 981668463u);
            float _2204 = saturate(_2199) * (_2115 * _2201 + _2201);
            float _2213 = max(_2204, asfloat(_2116));
            float _2222 = spvUnpackHalf2x16((_15464 >> 16u) & 65535u).x;
            float _2235 = spvUnpackHalf2x16((_1963 >> 16u) & 65535u).x;
            float _2238 = min(0.0500000007450580596923828125f, _2213) + (((1u == (1u & (_681 >> 7u))) ? _1075 : (_1075 && (75.0f < _938))) ? asfloat(1042200658u) : 0.0f);
            float _2242 = spvUnpackHalf2x16(_1970 & 65535u).x;
            float _2245 = spvUnpackHalf2x16((_2016 >> 16u) & 65535u).x;
            float _2252 = max(0.00999999977648258209228515625f, _2222);
            uint _2253 = _1970 >> 30u;
            float _2263 = max(_2238, asfloat(_2155));
            uint _2264 = asuint(_2263);
            float _2267 = spvUnpackHalf2x16(_1963 & 65535u).x;
            float _2269 = asfloat(_1914 ? _1836 : _1881);
            float _2271 = _2269 * _2263 + _946;
            uint _2272 = asuint(_2271);
            float _2273 = asfloat(_1916);
            float _2275 = _2273 * _2263 + _964;
            uint _2276 = asuint(_2275);
            float _2279 = asfloat(_1914 ? _1834 : _1884);
            float _2281 = _2279 * _2263 + _952;
            uint _2282 = asuint(_2281);

            float _2285 = rsqrt(_2267 * _2267 + _2235 * _2235 + _2242 * _2242);
            float _2287 = _2267 * _2285;
            float _2290 = spvUnpackHalf2x16(_2016 & 65535u).x;
            float _2291 = _2242 * _2285;
            float _2292 = _2235 * _2285;
            float _2297 = rsqrt(_2290 * _2290 + _2245 * _2245 + _2173 * _2173);
            float _2298 = _2173 * _2297;
            float _2299 = _2290 * _2297;
            float _2301 = _2245 * _2297;
            float _2307 = _2291 * _2299 - _2287 * _2298;
            float _2310 = _2287 * _2301 - _2292 * _2299;
            float _2313 = _2292 * _2298 - _2291 * _2301;

            uint _2753;
            uint _2754;
            uint _2755;
            switch (_2253)
            {
                case 0u:
                {
                    float _2314 = _1902 - _2275;
                    float _2315 = _1896 - _2271;
                    float _2316 = _1908 - _2281;
                    float _2322 = _2314 * _2314 + _2315 * _2315 + _2316 * _2316;
                    float _2324 = sqrt(_2322);
                    float _2334 = 1.0f / max(9.9999997473787516355514526367188e-05f, _2322);
                    float _2335 = 1.0f / _2324;
                    float _2336 = _2316 * _2335;
                    float _2337 = _2315 * _2335;
                    float _2338 = _2314 * _2335;
                    bool _2340 = 0.9900000095367431640625f > abs(_2336);
                    float _2344 = _2340 ? 0.0f : 1.0f;
                    float _2346 = _2340 ? 1.0f : 0.0f;
                    float _2350 = _2337 * _2346 - _2336 * _2344;
                    float _2354 = -(_2338 * _2346);
                    float _2357 = _2338 * _2344;
                    float _2362 = rsqrt(_2350 * _2350 + _2354 * _2354 + _2357 * _2357);
                    float _2364 = sqrt((_2183 * _2183) * _2334);
                    float _2366 = _2114 * 2.0f - 1.0f;
                    float _2368 = _2362 * _2354;
                    float _2369 = _2362 * _2357;
                    float _2370 = _2362 * _2350;
                    float _2372 = _2111 * 2.0f - 1.0f;
                    float _2375 = _2337 * _2369;
                    float _2380 = _2336 * _2368 - _2375;
                    float _2383 = _2338 * _2369 - _2336 * _2370;
                    float _2386 = _2337 * _2370 - _2338 * _2368;
                    bool _2390 = abs(_2372) > abs(_2366);
                    float _2398 = _2390 ? (_2366 * (1.0f / _2372)) : _2366;
                    float _2419 = (!_2390) ? (_2372 * (1.0f / _2398) * (-0.785398185253143310546875f) + 1.57079637050628662109375f) : (0.785398185253143310546875f * _2398);
                    float _2425 = _2419 * 0.15915493667125701904296875f - trunc(0.15915493667125701904296875f * _2419);
                    float _2429 = _2425 - round(_2425);
                    float _2430 = _2429 * 6.283185482025146484375f;
                    float _2433 = abs(_2429);
                    float _2440 = (!_2390) ? _2398 : _2372;
                    float _2443 = _2364 * (_2440 * ((_2433 == 0.5f) ? 0.0f : sin(_2430)));
                    float _2444 = _2364 * (_2440 * ((_2433 == 0.25f) ? 0.0f : cos(_2430)));
                    float _2449 = sqrt(1.0f - (_2443 * _2443 + _2444 * _2444));
                    float _2460 = _2380 * _2443 + _2370 * _2444 + _2338 * _2449;
                    float _2462 = _2383 * _2443 + _2368 * _2444 + _2337 * _2449;
                    float _2464 = _2386 * _2443 + _2369 * _2444 + _2336 * _2449;
                    float _2470 = _2460 * _2338 + _2462 * _2337 + _2464 * _2336;
                    float _2480 = _2324 * (1.0f / max(9.9999997473787516355514526367188e-05f, _2470));
                    _2753 = asuint(_2464 * _2480);
                    _2754 = asuint(_2462 * _2480);
                    _2755 = asuint(_2460 * _2480);
                    break;
                }
                case 1u:
                {
                    float _2518 = _2111 * 2.0f - 1.0f;
                    float _2521 = _2114 * 2.0f - 1.0f;
                    bool _2525 = abs(_2518) > abs(_2521);
                    float _2533 = _2525 ? (_2521 * (1.0f / _2518)) : _2521;
                    float _2551 = (!_2525) ? (_2518 * (1.0f / _2533) * (-0.785398185253143310546875f) + 1.57079637050628662109375f) : (0.785398185253143310546875f * _2533);
                    float _2556 = _2551 * 0.15915493667125701904296875f - trunc(0.15915493667125701904296875f * _2551);
                    float _2560 = _2556 - round(_2556);
                    float _2561 = _2560 * 6.283185482025146484375f;
                    float _2563 = abs(_2560);
                    float _2569 = (!_2525) ? _2533 : _2518;
                    float _2570 = _2569 * ((_2563 == 0.5f) ? 0.0f : sin(_2561));
                    float _2571 = _2569 * ((_2563 == 0.25f) ? 0.0f : cos(_2561));
                    float _2576 = _2299 * _2571 + _2313 * _2570;
                    float _2578 = _2301 * _2571 + _2307 * _2570;
                    float _2580 = _2298 * _2571 + _2310 * _2570;
                    _2753 = asuint((_2183 * _2580 + _1908) - _2281);
                    _2754 = asuint((_2183 * _2576 + _1896) - _2271);
                    _2755 = asuint((_2183 * _2578 + _1902) - _2275);
                    break;
                }
                case 2u:
                {
                    float _2595 = -0.5f * _2252;
                    float _2602 = (_2595 * _2292 + _1902) - _2275;
                    float _2603 = (_2595 * _2287 + _1896) - _2271;
                    float _2604 = (_2595 * _2291 + _1908) - _2281;
                    float _2613 = _2602 * _2602 + _2603 * _2603 + _2604 * _2604;
                    float _2615 = _2292 * _2602 + _2287 * _2603 + _2291 * _2604;
                    float _2619 = _2613 - _2615 * _2615;
                    float _2620 = _2252 + _2615;
                    float _2621 = rsqrt(_2619);
                    float _2624 = _2615 * rsqrt(_2613);
                    float _2627 = _2620 * rsqrt(_2620 * _2620 + _2619);
                    float _2631 = _2603 - _2287 * _2615;
                    float _2633 = _2111 * (_2627 - _2624) + _2624;
                    float _2636 = _2602 - _2292 * _2615;
                    float _2639 = _2604 - _2291 * _2615;
                    float _2648 = sqrt(1.0f - _2633 * _2633);
                    float _2651 = (_2621 * _2636) * _2648 + _2292 * _2633;
                    float _2653 = (_2621 * _2631) * _2648 + _2287 * _2633;
                    float _2656 = (_2621 * _2639) * _2648 + _2291 * _2633;
                    float _2664 = -(_2651 * _2292 + _2653 * _2287 + _2656 * _2291);
                    float _2667 = -_2292 * _2664 - _2651;
                    float _2669 = -_2287 * _2664 - _2653;
                    float _2671 = -_2291 * _2664 - _2656;
                    float _2677 = rsqrt(_2667 * _2667 + _2669 * _2669 + _2671 * _2671);
                    float _2678 = _2677 * _2667;
                    float _2679 = _2677 * _2669;
                    float _2681 = _2677 * _2671;
                    float _2686 = _2678 * _2651 + _2679 * _2653 + _2681 * _2656;
                    bool _2688 = 9.9999997473787516355514526367188e-05f < abs(_2686);
                    float _2743 = -1.0f;
                    if (_2688)
                    {
                        float _2702 = ((_2183 * _2678 + _2602) * _2678 + (_2183 * _2679 + _2603) * _2679 + (_2183 * _2681 + _2604) * _2681) * (1.0f / _2686);
                        if (0.0f <= _2702)
                        {
                            _2743 = _2702;
                        }
                    }
                    float _2713 = _2291 * _2653;
                    float _2714 = _2292 * _2656;
                    float _2715 = _2287 * _2651;
                    float _2718 = _2114 * 2.0f - 1.0f;
                    float _2721 = _2287 * _2656 - _2713;
                    float _2724 = _2291 * _2651 - _2714;
                    float _2727 = _2292 * _2653 - _2715;
                    float _2733 = rsqrt(_2721 * _2721 + _2724 * _2724 + _2727 * _2727);
                    float _2734 = _2724 * _2733;
                    float _2735 = _2721 * _2733;
                    float _2736 = _2727 * _2733;
                    _2753 = asuint(_2656 * _2743 + _2183 * (_2718 * _2736));
                    _2754 = asuint(_2653 * _2743 + _2183 * (_2718 * _2734));
                    _2755 = asuint(_2651 * _2743 + _2183 * (_2718 * _2735));
                    break;
                }
                default: // 3u
                {
                    float _2489 = _2111 * 2.0f - 1.0f;
                    float _2491 = _2114 * 2.0f - 1.0f;
                    _2753 = asuint((_2252 * (_2491 * _2310) + (_2183 * (_2489 * _2298) + _1908)) - _2281);
                    _2754 = asuint((_2252 * (_2491 * _2313) + (_2183 * (_2489 * _2299) + _1896)) - _2271);
                    _2755 = asuint((_2252 * (_2491 * _2307) + (_2183 * (_2489 * _2301) + _1902)) - _2275);
                    break;
                }
            }

            float _2760 = _1902 - _964;
            float _2761 = _1896 - _946;
            float _2762 = _1908 - _952;
            float _2763 = asfloat(_2755);
            float _2766 = abs(asfloat(_1832));
            float _2781 = max(_2164, _2222);
            float _2789 = max(_2781, 9.9999997473787516355514526367188e-05f);
            float _2792 = asfloat(_2754);
            float _2795 = 3.0f * min(_2766, _747);
            float _2801 = asfloat(_2753);
            float _2803 = _2801 * _2801 + _2792 * _2792 + _2763 * _2763;
            float _2807 = _2762 * _2762 + _2761 * _2761 + _2760 * _2760;
            float _2808 = rsqrt(_2803);
            float _2810 = sqrt(_2803);
            float _2813 = 0.001000000047497451305389404296875f * _2115 + 0.001000000047497451305389404296875f;
            float _2814 = _2792 * _2808;
            float _2816 = _2763 * _2808;
            float _2818 = _2801 * _2808;
            float _2821 = _2789 * (1.0f / sqrt(_2807));

            uint _2926;
            uint _2927;
            uint _2928;
            uint _2929;
            if (_1910 || !(0.0f < _2160))
            {
                _2926 = _2272;
                _2927 = _2276;
                _2928 = _2282;
                _2929 = _2264;
            }
            else
            {
                float _2827 = _2279 * _2818 + _2269 * _2814 + _2273 * _2816;
                if (0.0f > _2827)
                {
                    uint _2865 = 0u;
                    if (0u == _1069)
                    {
                        uint _idx2 = (heap_srv_raw(_slot_1344).Load<uint>(min(_762 * 48u + 12u, 2147483584u)) >> 16u) * 32u + 24u;
                        _2865 = (1u == (1u & (heap_srv_raw(_slot_224).Load<uint>(shifted_s(_s224, min(_idx2, 2147483584u))) >> 20u))) ? 4294967295u : 0u;
                    }
                    if (4294967295u == _2865)
                    {
                        _2926 = _2272;
                        _2927 = _2276;
                        _2928 = _2282;
                        _2929 = _2264;
                    }
                    else
                    {
                        float _2912;
                        if (0u != _1883)
                        {
                            uint _2881 = load_slot(table_addr(_119, 1440u));
                            uint _s2881 = shift_of(_2881);
                            ByteAddressBuffer _b2881 = heap_srv_raw(_2881);
                            uint _2884 = _1883 * 48u;
                            float3 _2881_36_44 = asfloat(_b2881.Load3(shifted_s(_s2881, min(_2884 + 36u, 2147483584u))));
                            float _2897 = _2881_36_44.y;
                            _2912 = exp2(_2881_36_44.x * log2(1.0f - _2160)) * (_2881_36_44.z - _2897) + _2897;
                        }
                        else
                        {
                            _2912 = asfloat(_2099 ? 1022739087u : 1036831949u);
                        }
                        _2926 = asuint(-_2269 * _2912 + _946);
                        _2927 = asuint(-_2273 * _2912 + _964);
                        _2928 = asuint(-_2279 * _2912 + _952);
                        _2929 = asuint(-_2912);
                    }
                }
                else
                {
                    _2926 = _2272;
                    _2927 = _2276;
                    _2928 = _2282;
                    _2929 = _2264;
                }
            }

            float _2935 = (_2810 - _2072) - asfloat(heap_srv_raw(_2055).Load<uint>(shifted_s(_s2055, min((_205 << 3u) | 4u, 2147483584u))));
            float _2955 = 0.0f;
            if ((_1970 & 3221225472u) == 1073741824u)
            {
                _2955 = 0.0039215688593685626983642578125f * float((_buf186.Load<uint>(shifted_s(_s186, _209 + 64u)) >> 24u) & 255u);
            }
            float _2968 = _2813 + ((6u != _682) ? _2795 : 0.0f);
            float _2975 = _2818 * _2279 + _2814 * _2269 + _2816 * _2273;
            float _2981 = abs(_2975) * (-asfloat(_2929)) + (_2935 - _2955);
            float _2990 = max(_2981, _2968);

            ShadowRaysPass _rp;
            _rp.records = _slot_2964;
            _rp.palette = _slot_2960;
            _rp.key52 = _2166;
            _rp.key53 = _2188;
            _rp.lod_scale = _2821;
            _rp.zero_term = float3(asfloat(_2926), asfloat(_2927), asfloat(_2928));

            uint _rsH = _buf186.Load<uint>(shifted_s(_s186, _209 + 96u)) & 16777215u;
            ShadowRaysHit _rh;
            if (_rsH == 0u)
            {
                _rh = shadow_rays_trace(scene0, _rp.zero_term, _2968, float3(_2814, _2816, _2818), _2990, _rp, _74);
            }
            else if (shows_structure(_rsH))
            {
                RaytracingAccelerationStructure _rsS = ResourceDescriptorHeap[_rsH];
                _rh = shadow_rays_trace(_rsS, _rp.zero_term, _2968, float3(_2814, _2816, _2818), _2990, _rp, _74);
            }
            else
            {
                _rh = shadow_rays_miss(_2990);
            }

            post_trace_hit(_rh, _362, _s362, _slot_2964, _s2964, _15427, _15428, _15432);
            _15424 = _2753;
            _15425 = _2754;
            _15426 = _2755;
        }
    }

    float _15438 = _1902 - _964;
    float _15439 = _1896 - _946;
    float _15440 = _1908 - _952;
    float _15492 = spvUnpackHalf2x16(_15464 & 65535u).x;
    float _15496 = spvUnpackHalf2x16((_15464 >> 16u) & 65535u).x;
    float _15498 = 1.0f / sqrt(_15438 * _15438 + _15439 * _15439 + _15440 * _15440);
    float _15505 = max(_15492, _15496);
    float _15515 = asfloat(_cbv_126_12.x) * _938;
    float _15516 = 8.0f * _15515;
    float _15517 = asfloat(_15427);
    float _15519 = max(_15505, 9.9999997473787516355514526367188e-05f) * (_15517 * _15498);
    float _15524 = max(0.0f, _15519);
    float _15525 = 0.0199999995529651641845703125f * _15524;
    float _15546 = asfloat(_15432) + ((((_15535 >> 22u) & 1u) != 0u) ? spvUnpackHalf2x16(_186_128.y & 65535u).x : 0.0f);

    uint _15568;
    if ((_15546 > max(0.001000000047497451305389404296875f, _15525)) && (_15546 > _15516))
    {
        _15568 = 4294967295u;
    }
    else
    {
        _15568 = (asuint(table_cbv(_slot_5824, 13u)).y != 0u) ? 4294967295u : 0u;
    }

    uint4 _15575 = WaveActiveBallot(4294967295u == _15568);
    uint _15579 = uint(countbits(_15575.x) != 0u);
    bool _15581 = _15579 != 0u;
    bool _15594 = ((_15535 >> 21u) & 1u) != 0u;

    heap_rwtex2d_float(_slot_260)[uint2(_287, _286)] = asfloat(_15581 ? 2u : 0u).x;
    uint _15614 = asuint(heap_rwtex2d_float(_slot_260)[uint2(_287, _286)].xxxx.x);
    uint _15617 = (_buf186.Load<uint>(shifted_s(_s186, _209 + 52u)) >> 16u) & 511u;
    heap_rwtex2d_float(_slot_260)[uint2(_287, _286)] = asfloat(_15614 | (16u & _304)).x;

    float _15622_f = _15581 ? 0.0f : 1.0f;
    uint _15625 = (WaveGetLaneIndex() & 3u) << 1u;
    uint _15629 = WaveGetLaneIndex() & 4294967292u;
    uint _15630 = _15629 | ((177u >> _15625) & 3u);
    uint _15636 = _15629 | ((27u >> _15625) & 3u);
    uint _15641 = _15629 | ((78u >> _15625) & 3u);
    float _15631 = asfloat(WaveReadLaneAt(_15428, _15630));
    float _15643 = asfloat(WaveReadLaneAt(_15428, _15636));
    float _15644 = asfloat(WaveReadLaneAt(_15428, _15641));
    uint _15645 = WaveReadLaneAt(_939, _15630);
    uint _15646 = WaveReadLaneAt(_939, _15636);
    uint _15647 = WaveReadLaneAt(_939, _15641);

    float inv_n0 = 1.0f / abs(asfloat(_15645));
    float inv_n1 = 1.0f / abs(_938);
    float inv_n2 = 1.0f / abs(asfloat(_15647));
    float inv_n3 = 1.0f / abs(asfloat(_15646));
    float self_shadow = asfloat(_15428);

    uint _cbv_126_5_x = _cbv_126_5.x;
    uint _22391 = _cbv_126_5.y;

    // 8 spatial-tap results: values (0..255) and flags (0..3), plus sum & sum-of-squares.
    uint val_u8_0, val_u8_1, val_u8_2, val_u8_3, val_u8_4, val_u8_5, val_u8_6, val_u8_7;
    uint flag_0, flag_1, flag_2, flag_3, flag_4, flag_5, flag_6, flag_7;
    uint _22186;
    uint _22188;

    if ((_15579 == 0u) ? (_15594 ? (!(_15617 < 511u)) : true) : true)
    {
        Texture2D<float4> _tex368 = heap_tex2d(_slot_368);
        Texture2D<float4> _tex15573 = heap_tex2d(_slot_15573);
        bool _z_zero = (_447 == 0.0f);
        float _neg_abs_z = -abs(_938);
        uint val_0_u = 0u, val_1_u = 0u, val_2_u = 0u, val_3_u = 0u, val_4_u = 0u, val_5_u = 0u, val_6_u = 0u, val_7_u = 0u;
        flag_0 = 0u; flag_1 = 0u; flag_2 = 0u; flag_3 = 0u; flag_4 = 0u; flag_5 = 0u; flag_6 = 0u; flag_7 = 0u;
        float sum_s = 0.0f;
        float sum_sq = 0.0f;

        [unroll]
        for (uint it = 0u; it < 4u; ++it)
        {
            uint idx0 = it * 2u;
            uint idx1 = idx0 + 1u;
            uint py_it = (idx0 >> 2u) + _546;

            // Sub-sample idx0
            {
                uint px0 = (idx0 & 3u) + _545;
                uint f0 = asuint(_tex368.Load(int3(uint2(px0, py_it), 0u)).y);
                float rcp0 = 1.0f / (_861 - _tex15573.Load(int3(uint2(px0, py_it), 0u)).x);
                float z0_raw = (_z_zero || (rcp0 == 0.0f)) ? 0.0f : (_447 * rcp0);
                float z0 = ((1u == (3u & f0)) || ((2u == (7u & f0)) || (1u == (1u & (f0 >> 6u))))) ? -z0_raw : z0_raw;
                bool sim0 = 0.0199999995529651641845703125f > abs(mad(_neg_abs_z, 1.0f / abs(z0), 1.0f));
                bool diff_sign0 = (((0.0f > z0) != (0.0f > _938)) || ((0.0f < z0) != (0.0f < _938)));
                float s_out0 = self_shadow;
                if (!sim0 || diff_sign0)
                {
                    uint fl0;
                    neighbor_blend(abs(z0), inv_n0, inv_n1, inv_n2, inv_n3, _15631, self_shadow, _15644, _15643, _15622_f, s_out0, fl0);
                    if (idx0 == 0u) flag_0 = fl0;
                    else if (idx0 == 2u) flag_2 = fl0;
                    else if (idx0 == 4u) flag_4 = fl0;
                    else flag_6 = fl0;
                }
                sum_s += s_out0;
                sum_sq = mad(s_out0, s_out0, sum_sq);
                uint q0 = uint(mad(s_out0, 255.0f, 0.5f));
                if (idx0 == 0u) val_0_u = q0;
                else if (idx0 == 2u) val_2_u = q0;
                else if (idx0 == 4u) val_4_u = q0;
                else val_6_u = q0;
            }

            // Sub-sample idx1
            {
                uint px1 = (idx1 & 3u) + _545;
                uint f1 = asuint(_tex368.Load(int3(uint2(px1, py_it), 0u)).y);
                float rcp1 = 1.0f / (_861 - _tex15573.Load(int3(uint2(px1, py_it), 0u)).x);
                float z1_raw = (_z_zero || (rcp1 == 0.0f)) ? 0.0f : (_447 * rcp1);
                float z1 = ((1u == (3u & f1)) || ((2u == (7u & f1)) || (1u == (1u & (f1 >> 6u))))) ? -z1_raw : z1_raw;
                bool sim1 = 0.0199999995529651641845703125f > abs(mad(_neg_abs_z, 1.0f / abs(z1), 1.0f));
                bool diff_sign1 = (((0.0f > z1) != (0.0f > _938)) || ((0.0f < z1) != (0.0f < _938)));
                float s_out1 = self_shadow;
                uint fl1 = 0u;
                if (!sim1 || diff_sign1)
                {
                    neighbor_blend(abs(z1), inv_n0, inv_n1, inv_n2, inv_n3, _15631, self_shadow, _15644, _15643, _15622_f, s_out1, fl1);
                }
                if (idx1 == 1u) flag_1 = fl1;
                else if (idx1 == 3u) flag_3 = fl1;
                else if (idx1 == 5u) flag_5 = fl1;
                else flag_7 = fl1;
                sum_s += s_out1;
                sum_sq = mad(s_out1, s_out1, sum_sq);
                uint q1 = uint(mad(s_out1, 255.0f, 0.5f));
                if (idx1 == 1u) val_1_u = q1;
                else if (idx1 == 3u) val_3_u = q1;
                else if (idx1 == 5u) val_5_u = q1;
                else val_7_u = q1;
            }
        }
        val_u8_0 = val_0_u; val_u8_1 = val_1_u; val_u8_2 = val_2_u; val_u8_3 = val_3_u;
        val_u8_4 = val_4_u; val_u8_5 = val_5_u; val_u8_6 = val_6_u; val_u8_7 = val_7_u;
        _22186 = asuint(sum_sq);
        _22188 = asuint(sum_s);
    }
    else
    {
        uint _slot_15655 = load_slot(table_addr(_118, 288u));
        uint _slot_15673 = load_slot(table_addr(_118, 128u));
        uint _s15673 = shift_of(_slot_15673);
        uint _slot_15685 = load_slot(table_addr(_118, 160u));
        uint _s15685 = shift_of(_slot_15685);
        uint _slot_118_320 = load_slot(table_addr(_118, 320u));
        uint _slot_118_224 = load_slot(table_addr(_118, 224u));
        uint _slot_118_352 = load_slot(table_addr(_118, 352u));
        uint _slot_118_256 = load_slot(table_addr(_118, 256u));

        uint4 _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3;
        load_cbv_mat4(_slot_5824, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3);

        uint _15742 = WaveReadLaneFirst(uint(asfloat(_cbv_126_12.y)));
        float _15806 = float(63u & _15742);
        float _15817 = 0.61803400516510009765625f * _15806;

        float _15697 = asfloat(_15426);
        float _15740 = asfloat(_15425);
        float _15745 = asfloat(_15424);
        float _15778 = rsqrt(_15745 * _15745 + _15740 * _15740 + _15697 * _15697);
        float _15811 = _15778 * _15740;
        float _15814 = _15778 * _15697;
        float _15838 = _15778 * _15745;

        uint _15780 = _15617 << 3u;
        uint2 _15673_v = heap_srv_raw(_slot_15673).Load2(shifted_s(_s15673, min(_15780, 2147483584u)));
        uint _15787 = _15673_v.x;
        uint _15794 = _15673_v.y;
        uint2 _15685_v = heap_srv_raw(_slot_15685).Load2(shifted_s(_s15685, min(_15780, 2147483584u)));
        uint _15799 = _15685_v.x;
        uint _15804 = _15685_v.y;

        float two_a = _350_4 + _350_4;
        float k_proj = (two_a == 0.0f) ? 0.0f : (two_a / _524);
        float neg_abs_z = -abs(_938);

        uint bx0 = 63u & _423;
        uint bx1 = 63u & (_423 + 1u);
        uint bx2 = 63u & (_423 + 2u);
        uint bx3 = 63u & (_423 + 3u);
        uint by0 = 63u & _429;
        uint by1 = 63u & (_429 + 1u);

        float v0, v1, v2, v3, v4, v5, v6, v7;
        eval_spatial_tap(0u, _412, _545,      _546,      bx0, by0, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_0, v0);
        eval_spatial_tap(1u, _412, _545 + 1u, _546,      bx1, by0, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_1, v1);
        eval_spatial_tap(2u, _412, _545 + 2u, _546,      bx2, by0, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_2, v2);
        eval_spatial_tap(3u, _412, _545 + 3u, _546,      bx3, by0, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_3, v3);
        eval_spatial_tap(4u, _412, _545,      _546 + 1u, bx0, by1, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_4, v4);
        eval_spatial_tap(5u, _412, _545 + 1u, _546 + 1u, bx1, by1, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_5, v5);
        eval_spatial_tap(6u, _412, _545 + 2u, _546 + 1u, bx2, by1, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_6, v6);
        eval_spatial_tap(7u, _412, _545 + 3u, _546 + 1u, bx3, by1, self_shadow, _447, k_proj, _458, _464, _470, _476, _482, _488, _500, _506, _512, _518, _524, _530, _536, _861, _15787, _15794, _15799, _15804, _15811, _15814, _15817, _15838, _cbv_5824_0, _cbv_5824_1, _cbv_5824_2, _cbv_5824_3, _cbv_126_5_x, _slot_15655, _slot_368, _slot_15573, _slot_326, _slot_118_320, _slot_118_224, _slot_118_352, _slot_118_256, neg_abs_z, inv_n0, inv_n1, inv_n2, inv_n3, _15631, _15644, _15643, _15622_f, flag_7, v7);

        val_u8_0 = uint(mad(v0, 255.0f, 0.5f));
        val_u8_1 = uint(mad(v1, 255.0f, 0.5f));
        val_u8_2 = uint(mad(v2, 255.0f, 0.5f));
        val_u8_3 = uint(mad(v3, 255.0f, 0.5f));
        val_u8_4 = uint(mad(v4, 255.0f, 0.5f));
        val_u8_5 = uint(mad(v5, 255.0f, 0.5f));
        val_u8_6 = uint(mad(v6, 255.0f, 0.5f));
        val_u8_7 = uint(mad(v7, 255.0f, 0.5f));

        _22186 = asuint(mad(v7, v7, mad(v6, v6, mad(v5, v5, mad(v4, v4, mad(v3, v3, mad(v2, v2, mad(v1, v1, v0 * v0))))))));
        _22188 = asuint(v0 + v1 + v2 + v3 + v4 + v5 + v6 + v7);
    }

    uint _22221 = min(min(min(val_u8_0, val_u8_1), min(val_u8_2, val_u8_3)), min(min(val_u8_4, val_u8_5), min(val_u8_6, val_u8_7)));
    uint _22229 = max(max(max(val_u8_0, val_u8_1), max(val_u8_2, val_u8_3)), max(max(val_u8_4, val_u8_5), max(val_u8_6, val_u8_7)));
    uint _22256 = min(min(min(flag_0, flag_1), min(flag_2, flag_3)), min(min(flag_4, flag_5), min(flag_6, flag_7)));
    uint _22245 = max(max(max(flag_0, flag_1), max(flag_2, flag_3)), max(max(flag_4, flag_5), max(flag_6, flag_7)));

    uint _22213 = _237 << 2u;
    uint _22238 = 2048u + _22213;
    uint _22240 = 2080u + _22213;
    float _22246 = asfloat(_22186);
    float _22257 = asfloat(_22188);
    uint _22263 = _22240 >> 2u;
    _92[_22263] = 4294967295u;
    uint _22266 = (_22240 + 16u) >> 2u;
    _92[_22266] = 0u;
    uint _22268 = _22238 >> 2u;
    _92[_22268] = 0u;
    uint _22271 = (_22238 + 16u) >> 2u;
    _92[_22271] = 0u;

    uint _22273;
    InterlockedMin(_92[_22263], _22221, _22273);
    uint _22277 = (_22213 + 2096u) >> 2u;
    uint _22279;
    InterlockedMax(_92[_22277], _22229, _22279);
    uint _22285 = _92[_22263];
    uint _22286 = _92[_22266];
    _92[_22263] = 4294967295u;
    _92[_22266] = 0u;

    uint _22287;
    InterlockedAdd(_92[_22268], uint(8388608.0f * _22246), _22287);
    uint _22292;
    InterlockedAdd(_92[(_22213 + 2064u) >> 2u], uint(8388608.0f * _22257), _22292);
    uint _22293;
    InterlockedMin(_92[_22263], _22256, _22293);
    uint _22294;
    InterlockedMax(_92[_22277], _22245, _22294);

    uint _22295 = _92[_22268];
    uint _22297 = _92[_22263];
    uint _22298 = _92[_22266];
    bool _22317 = _22285 == _22286;
    bool _22319 = _22297 == _22298;
    float _22320 = float(_92[_22271]);

    float _22322 = WaveActiveMin((((-1000.0f) < _15517) || ((-1000.0f) > _15517)) ? (_15524 * (1.0f / _15515)) : 10000.0f);
    uint4 _22328 = WaveActiveBallot(_22285 != _22286);
    bool _22333 = countbits(_22328.x) != 0u;
    float _22334_f = ((10000.0f < _22322) || (10000.0f > _22322)) ? _22322 : 0.0f;
    float _22350 = 1.0f / float(max(1u, _22297));
    float _22351 = _15581 ? max(12.0f, _22334_f) : _22334_f;
    float _22359 = _22317 ? 0.0f : (_22350 * _22351);
    uint _22369 = uint(clamp(_22359, 0.0f, 64.0f));
    heap_rwtex2d(load_slot(table_addr(_118, 512u)))[uint2(_287, _286)] = asfloat(_22369).xxxx;

    uint _22651 = (_22213 + 2112u) >> 2u;
    if (0u == _382)
    {
        uint _slot_118_384 = load_slot(table_addr(_118, 384u));
        uint _s_118_384 = shift_of(_slot_118_384);
        float _22401 = 1.86264514923095703125e-09f * _22320;
        float _22405 = -(_22401 * _22401);
        float _22420 = _22319 ? heap_rwbuf_float(_slot_118_384)[3u].xxxx.x : 0.0f;
        bool _22423 = 1u == (1u & (_304 >> 4u));
        uint _22431 = _22333 ? (_22369 << 24u) : 0u;
        uint _22432 = _22333 ? ((_274 << 16u) | _275) : 0u;
        uint _22433 = _22333 ? (16760832u & (_286 << 14u)) : 0u;
        uint _22434 = _22333 ? (16383u & _287) : 0u;

        bool _22436 = mad(1.86264514923095703125e-09f, float(_22295), _22405) > _22420;
        bool _22437 = !_22436;
        uint _22585;
        if (_22317 ? (_22319 || _22437) : _22437)
        {
            _22585 = 4294967295u;
        }
        else
        {
            bool _22448 = _22317 ? (_22319 ? false : _22436) : _22436;
            uint4 _22449 = WaveActiveBallot(_22448);
            uint _22450 = _22449.x;
            uint _lane_prefix_mask = (WaveGetLaneIndex() >= 32u) ? 4294967295u : ((1u << (WaveGetLaneIndex() & 31u)) - 1u);
            uint _lane_prefix_bits = countbits(_lane_prefix_mask);
            bool _22453 = !(firstbitlow(_22450) == _lane_prefix_bits);
            uint _22469 = 0u;
            if (!(_22317 ? (_22319 || _22453) : _22453) && !(_22317 && _22319))
            {
                heap_uav_raw(_slot_118_384).InterlockedAdd(shifted_s(_s_118_384, 0u), countbits(_22450), _22469);
            }
            uint4 _22470 = WaveActiveBallot(_22448);
            uint _22471 = _22470.x;
            uint _22473 = WaveReadLaneAt(_22469, firstbitlow(_22471));
            uint _22482 = _22473 + countbits(_22471 & _lane_prefix_mask);
            bool _22483 = _22391 > _22482;
            bool _22484 = !_22483;
            if (_22317 ? (_22319 || _22484) : _22484)
            {
                _22585 = 4294967295u;
            }
            else
            {
                bool _22487 = _22317 && _22319;
                if (!_22487)
                {
                    uint _22498;
                    heap_uav_raw(_slot_118_384).InterlockedMax(shifted_s(_s_118_384, 4u), _22482, _22498);
                }
                bool _22500 = _22333 ? (!_22423) : true;
                if (!(_15594 ? (_22317 ? (_22319 || _22500) : _22500) : true))
                {
                    bool _22513 = _22333 && _22423 && _22436 && _22483;
                    bool _22516 = _15594 && (_22317 ? (_22319 ? false : _22513) : _22513);
                    uint4 _22517 = WaveActiveBallot(_22516);
                    uint _22518 = _22517.x;
                    bool _22521 = !(firstbitlow(_22518) == _lane_prefix_bits);
                    uint _22535 = 0u;
                    if (!(_22317 ? (_22319 || _22521) : _22521) && !_22487)
                    {
                        heap_uav_raw(_slot_118_384).InterlockedAdd(shifted_s(_s_118_384, 16u), countbits(_22518), _22535);
                    }
                    uint4 _22536 = WaveActiveBallot(_22516);
                    if (!_22487)
                    {
                        uint _22547 = load_slot(table_addr(_118, 416u));
                        uint _s22547 = shift_of(_22547);
                        uint _22571 = min((WaveReadLaneFirst(_22535) + countbits(_22536.x & _lane_prefix_mask)) * 12u, 2147483584u);
                        RWByteAddressBuffer _uav22547 = heap_uav_raw(_22547);
                        _uav22547.Store<uint>(shifted_s(_s22547, _22571), (_22433 | _22434) | _22431);
                        _uav22547.Store<uint>(shifted_s(_s22547, _22571 + 4u), _22432);
                        _uav22547.Store<uint>(shifted_s(_s22547, _22571 + 8u), 0u);
                        RWTexture2D<float> _rw260 = heap_rwtex2d_float(_slot_260);
                        _rw260[uint2(_287, _286)] = asfloat(1u | asuint(_rw260[uint2(_287, _286)].xxxx.x)).x;
                    }
                }
                _22585 = _22482;
            }
        }
        bool _22611 = 4294967295u != _22585;
        uint _22612 = 256u + _22585;
        uint _22614 = _22611 ? _22612 : val_u8_0;
        heap_rwtex2d(load_slot(table_addr(_118, 640u)))[uint2(_287, _286)] = asfloat(_22614).xxxx;
        heap_rwtex2d(load_slot(table_addr(_118, 544u)))[uint2(_287, _286)] = asfloat(_22611 ? _22612 : flag_0).xxxx;
        _92[_22651] = _22614;
        heap_rwtex2d(load_slot(table_addr(_118, 480u)))[uint2(_287, _286)] = asfloat(_239).xxxx;
    }

    uint _tile = _92[_22651];
    uint _tile_adj = _tile - 256u;
    if ((255u < _tile) && (_22391 > _tile_adj))
    {
        uint _slot_22644 = load_slot(table_addr(_118, 576u));
        uint _slot_22649 = load_slot(table_addr(_118, 608u));
        RWTexture2D<float4> _tex_22644 = heap_rwtex2d(_slot_22644);
        RWTexture2D<float4> _tex_22649 = heap_rwtex2d(_slot_22649);

        uint _q = _tile_adj / _cbv_126_5_x;
        uint _r = _tile_adj - _q * _cbv_126_5_x;
        uint _base_x = 8u * _r + _423;
        uint _base_y = (_q << 3u) + _429;

        uint p0 = (min(3u, uint(0.5f + float(flag_0))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_0)), 0.5f));
        uint p1 = (min(3u, uint(0.5f + float(flag_1))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_1)), 0.5f));
        uint p2 = (min(3u, uint(0.5f + float(flag_2))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_2)), 0.5f));
        uint p3 = (min(3u, uint(0.5f + float(flag_3))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_3)), 0.5f));
        uint p4 = (min(3u, uint(0.5f + float(flag_4))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_4)), 0.5f));
        uint p5 = (min(3u, uint(0.5f + float(flag_5))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_5)), 0.5f));
        uint p6 = (min(3u, uint(0.5f + float(flag_6))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_6)), 0.5f));
        uint p7 = (min(3u, uint(0.5f + float(flag_7))) << 6u) | uint(mad(63.0f, sqrt(0.0039215688593685626983642578125f * float(val_u8_7)), 0.5f));

        _tex_22644[uint2(_base_x,      _base_y     )] = asfloat(p0).xxxx;
        _tex_22649[uint2(_base_x,      _base_y     )] = asfloat(p0).xxxx;
        _tex_22644[uint2(_base_x + 1u, _base_y     )] = asfloat(p1).xxxx;
        _tex_22649[uint2(_base_x + 1u, _base_y     )] = asfloat(p1).xxxx;
        _tex_22644[uint2(_base_x + 2u, _base_y     )] = asfloat(p2).xxxx;
        _tex_22649[uint2(_base_x + 2u, _base_y     )] = asfloat(p2).xxxx;
        _tex_22644[uint2(_base_x + 3u, _base_y     )] = asfloat(p3).xxxx;
        _tex_22649[uint2(_base_x + 3u, _base_y     )] = asfloat(p3).xxxx;
        _tex_22644[uint2(_base_x,      _base_y + 1u)] = asfloat(p4).xxxx;
        _tex_22649[uint2(_base_x,      _base_y + 1u)] = asfloat(p4).xxxx;
        _tex_22644[uint2(_base_x + 1u, _base_y + 1u)] = asfloat(p5).xxxx;
        _tex_22649[uint2(_base_x + 1u, _base_y + 1u)] = asfloat(p5).xxxx;
        _tex_22644[uint2(_base_x + 2u, _base_y + 1u)] = asfloat(p6).xxxx;
        _tex_22649[uint2(_base_x + 2u, _base_y + 1u)] = asfloat(p6).xxxx;
        _tex_22644[uint2(_base_x + 3u, _base_y + 1u)] = asfloat(p7).xxxx;
        _tex_22649[uint2(_base_x + 3u, _base_y + 1u)] = asfloat(p7).xxxx;
    }
}

[WaveSize(32)] // the translation's wave size
[numthreads(32, 1, 1)]
void main(SPIRV_Cross_Input stage_input)
{
    gl_WorkGroupID = stage_input.gl_WorkGroupID;
    gl_LocalInvocationIndex = stage_input.gl_LocalInvocationIndex;
    comp_main();
}
