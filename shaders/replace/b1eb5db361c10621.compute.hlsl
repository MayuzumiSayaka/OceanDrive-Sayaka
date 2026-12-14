// Local shadow resolve for b1eb5db361c10621 (OceanDrive 0.9.41).
// Use the original table layout, one 12-byte work record per 8x8 tile.
// The input atlas stores sqrt(visibility) in the low six bits plus class.
// Lighting uses the byte as linear visibility, while history reads its two low bits.
ByteAddressBuffer table_lists : register(t252, space1);
ByteAddressBuffer view_shifts : register(t253, space1);
cbuffer UserData : register(b0, space0) { uint4 ud[2]; };

ByteAddressBuffer heap_ByteAddressBuffer(uint i) { ByteAddressBuffer r = ResourceDescriptorHeap[i]; return r; }
RWByteAddressBuffer heap_RWByteAddressBuffer(uint i) { RWByteAddressBuffer r = ResourceDescriptorHeap[i]; return r; }
Texture2D<float4> heap_Texture2D_float4(uint i) { Texture2D<float4> r = ResourceDescriptorHeap[i]; return r; }
RWTexture2D<float4> heap_RWTexture2D_float4(uint i) { RWTexture2D<float4> r = ResourceDescriptorHeap[i]; return r; }


#include "shadow_history.hlsli"
static const int radius = 2;
static const int width = 8 + 2 * radius;
groupshared float2 taps[width*width];

uint slot(uint table, uint offset) {
    return min(table_lists.Load(((table + offset) >> 5) * 4), 999999u);
}

uint fetch(uint descriptor, int2 pos) {
    return asuint(heap_Texture2D_float4(descriptor).Load(int3(pos,0)).x);
}

uint2 atlasBase(uint code, uint pitch) {
    uint id = code - 256u;
    return uint2(id % pitch, id / pitch) * 8u;
}

[WaveSize(32)]
[numthreads(64,1,1)]
void main(uint3 group : SV_GroupID, uint lane : SV_GroupIndex) {
    uint scene = ud[1].x, resources = ud[1].y;
    uint records = slot(resources,256);
    uint address = view_shifts.Load(records * 4u) + 12u * (group.x + ud[1].w);
    uint2 record = heap_RWByteAddressBuffer(records).Load2(address);
    int2 cell = int2(record.x & 16383u, (record.x >> 14) & 1023u);
    int2 screen = int2(record.y & 65535u, record.y >> 16) * 8;
    uint cells = slot(resources,192);
    uint page = fetch(cells,cell);
    if (page < 256u || page == 0xffffffffu) return;

    uint constants = table_lists.Load(((scene+5696u)>>5u)*4u);
    uint base = (constants>>31u) ? (constants<<4u) : 0u;
    uint cb = (constants>>31u) ? 606783u : min(constants,999999u);
    uint pitch = heap_ByteAddressBuffer(cb).Load(base+80u);
    if (pitch == 0u) return;
    uint depthSlot = slot(scene,3520);
    uint camera = table_lists.Load((resources>>5u)*4u);
    uint offset = (camera>>31u) ? (camera<<4u) : view_shifts.Load(min(camera,2097151u)*4u);
    float zOffset = asfloat(heap_ByteAddressBuffer((camera>>31u) ? 606783u : min(camera,999999u)).Load(offset+12u)) + 1.0;
    uint flags = slot(resources,64), previous = slot(resources,96), atlas = slot(resources,128);

    // Stage a halo via the adjacent cells, never via adjacent physical atlas pages.
    for (uint i = lane; i < width*width; i += 64u) {
        int2 d = int2(i%width,i/width) - radius;
        int2 neighbor = cell + (d >> 3);
        float visibility;
        if (neighbor.x < 0 || neighbor.y < 0) {
            visibility = -1.0;
        } else {
        uint code = fetch(cells,neighbor);
        uint old = fetch(previous,neighbor);
        bool single = old < 256u && (fetch(flags,neighbor) & 4u);
        if (single) visibility = float(old)/255.0;
        else if (code == 0xffffffffu) visibility = -1.0;
        else if (code < 256u) visibility = float(code)/255.0;
        else {
            uint packed = fetch(atlas,atlasBase(code,pitch) + (d & 7));
            float root = float(packed & 63u)/63.0;
            visibility = root*root;
        }
        }
        float z = heap_Texture2D_float4(depthSlot).Load(int3(screen+d,0)).x;
        taps[i] = float2(visibility,z);
    }
    GroupMemoryBarrierWithGroupSync();
    uint2 local = uint2(lane&7u,lane>>3);
    int center = (local.y+radius)*width+local.x+radius;
    float2 ref = taps[center];
    float scale = 1.0 / max(1e-7, 0.015 * abs(zOffset-ref.y));
    float sum = 0.0, sumW = 0.0;
    [unroll] for (int y=-radius;y<=radius;y++) {
        [unroll] for (int x=-radius;x<=radius;x++) {
            float2 tap = taps[center+y*width+x];
            float edge = saturate(1.0 - abs(tap.y-ref.y) * scale);
            float w = tap.x < 0.0 ? 0.0 : edge * exp2(-0.55 * float(x*x+y*y));
            sum += w*tap.x;
            sumW += w;
        }
    }
    uint history = fetch(atlas,atlasBase(page,pitch)+local) >> 6u;
    if (fetch(previous,cell) < 256u && (fetch(flags,cell) & 4u))
        history = fetch(slot(resources,224),cell);
    float resolved = (sumW > 0.0f) ? (sum / sumW) : max(ref.x, 0.0f);
    uint result = shadowHistory(resolved,history);
    heap_RWTexture2D_float4(slot(resources,288))[atlasBase(page,pitch)+local] = asfloat(result).xxxx;
}
