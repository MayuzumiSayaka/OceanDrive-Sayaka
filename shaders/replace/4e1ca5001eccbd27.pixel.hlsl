// 4e1ca5001eccbd27, pixel: foliage shadow/depth pass with IGN alpha dither and slope-scaled radial depth
// (paired with mesh shader 321d411b20a35ef9).
// Exact native SM 6.6 HLSL replacement:
// - Eliminates all legacy_mul zero-select bloat, FMax zero/NaN select bloat, and frac<1 guards.
// - Hoists t252/CBV lookups once and evaluates QuadReadLaneAt depth derivatives uniformly
//   across the quad before the per-pixel dither select.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[3]; };

ByteAddressBuffer table_lists : register(t252, space1);

static const uint HEAP_VIEW_SLOT   = 606783u;
static const uint VIEW_TITLE_LIMIT = 606782u;
static const uint NULL_SLOT        = 999999u;
static const uint SHIFT_MASK       = 2097151u;
static const uint MAX_BYTE         = 2147483584u;

struct RawView {
    ByteAddressBuffer buf;
    uint base;
};

uint table_word(uint tbl_ptr, uint byte_off) {
    return table_lists.Load(min(((tbl_ptr + byte_off) >> 5u) << 2u, MAX_BYTE));
}

RawView make_cbv(uint word) {
    RawView v;
    bool in_heap = (word >> 31u) != 0u;
    v.buf  = ResourceDescriptorHeap[in_heap ? HEAP_VIEW_SLOT : min(word, NULL_SLOT)];
    v.base = in_heap ? (word << 4u) : 0u;
    return v;
}

uint4 cbv_load4(RawView v, uint off) { return v.buf.Load4(min(v.base + off, MAX_BYTE)); }

struct PSInput {
    noperspective float4 pos : SV_Position;
    linear        float3 tc0 : TEXCOORD0;
    linear        float2 tc1 : TEXCOORD1;
};

struct PSOutput {
    float depth : SV_Depth;
};

PSOutput main(PSInput stage_input) {
    uint tbl_B = ud[2].y;
    RawView cb = make_cbv(table_word(tbl_B, 352u));

    float  c400_w = asfloat(cbv_load4(cb, 400u).w);
    float4 c416   = asfloat(cbv_load4(cb, 416u));

    float ign0 = frac(mad(
        0.005837149918079376f,
        stage_input.pos.y + 50.29413986206055f,
        0.0671105608344078f * (stage_input.pos.x + 50.29413986206055f)
    ));
    float ign1 = frac(52.98291778564453f * ign0);

    float depth_val = c400_w * (c416.x + length(stage_input.tc0));

    float d0 = asfloat(QuadReadLaneAt(asuint(depth_val), 0u));
    float d1 = asfloat(QuadReadLaneAt(asuint(depth_val), 1u));
    float d2 = asfloat(QuadReadLaneAt(asuint(depth_val), 2u));
    float slope = max(abs(d1 - d0), abs(d2 - d0));

    float thresh = saturate(c416.w * 2.0f);

    PSOutput stage_output;
    stage_output.depth = (thresh >= ign1) ? saturate(mad(slope, abs(c416.y), depth_val)) : 1.0f;
    return stage_output;
}
