// bff8660bf8e29c26, pixel shader (paired with mesh shader 910b4be059bfb28f).
// Exact native SM 6.6 HLSL replacement:
// - Hoists t252/t253/CBV/raw-view lookups once per pixel and runs texture sample in uniform
//   control flow (cb_416.z > 0.0f) while keeping dither/alpha rejection clean.
// - Eliminates all legacy_mul (a == 0 || b == 0) select bloat, FMax -0.0 select bloat,
//   and frac < 1.0 guards.
// - Preserves exact quad-plane depth slope bias via QuadReadLaneAt(base_depth, 0/1/2)
//   hoisted to uniform control flow before the pass select.
// - Uses runtime heap constants: HEAP_VIEW_SLOT=606783u, VIEW_TITLE_LIMIT=606782u,
//   NULL_SLOT=999999u, SHIFT_MASK=2097151u, MAX_BYTE=2147483584u.

cbuffer UserData : register(b0, space0) { uint4 ud[4]; };

ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);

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
float4 cbv_f4(RawView v, uint off)   { return asfloat(cbv_load4(v, off)); }

uint raw_addr(uint base, uint off) {
    uint at = base + off;
    return min((at < base) ? off : at, MAX_BYTE);
}

uint raw_load1(RawView v, uint off) { return v.buf.Load(raw_addr(v.base, off)); }

Texture2D<float4> heap_tex2d_title(uint idx) {
    Texture2D<float4> r = ResourceDescriptorHeap[min(idx, VIEW_TITLE_LIMIT)];
    return r;
}

struct PSInput {
    noperspective float4 pos : SV_Position;
    linear        float3 tc0 : TEXCOORD0;
    linear        float2 tc1 : TEXCOORD1;
};

struct PSOutput {
    float depth : SV_Depth;
};

PSOutput main(PSInput stage_input) {
    uint tbl_A = ud[2].x;
    uint tbl_B = ud[2].y;

    float px = stage_input.pos.x + 50.294139862060547f;
    float py = stage_input.pos.y + 50.294139862060547f;
    float dither = frac(52.982917785644531f * frac(mad(0.0058371499180793762f, py, 0.067110560834407806f * px)));

    RawView cb_B_160 = make_cbv(table_word(tbl_B, 352u));
    float4 cb_416 = cbv_f4(cb_B_160, 416u);
    float  cb_400_w = cbv_f4(cb_B_160, 400u).w;

    bool pass = saturate(2.0f * cb_416.w) >= dither;
    if (cb_416.z > 0.0f) {
        uint tex_word = raw_load1(make_raw(table_word(tbl_A, 0xac0u)), ud[3].z);
        float alpha_scale = asfloat(raw_load1(make_raw(table_word(tbl_B, 32u)), 0u));
        Texture2D<float4> tex = heap_tex2d_title(tex_word & 0x07ffffffu);
        SamplerState s82 = SamplerDescriptorHeap[82];
        float tex_a = tex.Sample(s82, stage_input.tc1).w;
        pass = pass && (mad(alpha_scale, tex_a, -cb_416.z) > 0.0f);
    }

    float base_depth = cb_400_w * (cb_416.x + length(stage_input.tc0));
    float b0 = QuadReadLaneAt(base_depth, 0);
    float b1 = QuadReadLaneAt(base_depth, 1);
    float b2 = QuadReadLaneAt(base_depth, 2);

    PSOutput stage_output;
    stage_output.depth = pass
        ? saturate(mad(max(abs(b1 - b0), abs(b2 - b0)), abs(cb_416.y), base_depth))
        : 1.0f;
    return stage_output;
}
