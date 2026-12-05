#define RS \
    "RootConstants(num32BitConstants=6, b0)," \
    "DescriptorTable(SRV(t0))," \
    "DescriptorTable(UAV(u0))," \
    "StaticSampler(s0, filter=FILTER_MIN_MAG_MIP_LINEAR, addressU=TEXTURE_ADDRESS_CLAMP, addressV=TEXTURE_ADDRESS_CLAMP, addressW=TEXTURE_ADDRESS_CLAMP)"

cbuffer Params : register(b0) {
    uint render_w;
    uint render_h;
    uint out_w;
    uint out_h;
    float sharpness;
    uint _pad;
};

Texture2D<float4> src_tex : register(t0);
RWTexture2D<float4> dst_tex : register(u0);
SamplerState linear_clamp : register(s0);

[RootSignature(RS)]
[numthreads(8, 8, 1)]
void main(uint3 dtid : SV_DispatchThreadID) {
    if (dtid.x >= out_w || dtid.y >= out_h) {
        return;
    }
    if (render_w == out_w && render_h == out_h) {
        dst_tex[dtid.xy] = src_tex.Load(int3(dtid.xy, 0));
        return;
    }

    float2 inv_render = 1.0 / float2(max(render_w, 1u), max(render_h, 1u));
    float2 uv = (float2(dtid.xy) + 0.5) / float2(out_w, out_h);

    float4 c = src_tex.SampleLevel(linear_clamp, uv, 0);
    if (sharpness > 0.001) {
        float3 n = src_tex.SampleLevel(linear_clamp, uv + float2(0.0, -inv_render.y), 0).rgb;
        float3 s = src_tex.SampleLevel(linear_clamp, uv + float2(0.0,  inv_render.y), 0).rgb;
        float3 w = src_tex.SampleLevel(linear_clamp, uv + float2(-inv_render.x, 0.0), 0).rgb;
        float3 e = src_tex.SampleLevel(linear_clamp, uv + float2( inv_render.x, 0.0), 0).rgb;

        float3 mn = min(c.rgb, min(min(n, s), min(w, e)));
        float3 mx = max(c.rgb, max(max(n, s), max(w, e)));
        float3 amp = saturate(min(mn, 2.0 - mx) / max(mx, 1e-4));
        float3 w_sharpen = amp * (-0.125 * saturate(sharpness));
        float3 sharpened = (c.rgb + (n + s + w + e) * w_sharpen) / (1.0 + 4.0 * w_sharpen);
        c.rgb = clamp(sharpened, mn, mx);
    }

    dst_tex[dtid.xy] = c;
}
