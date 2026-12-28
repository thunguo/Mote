#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 texCoord;
};

struct ViewportUniforms {
    float4 visibleRect;
};

vertex VertexOut moteVideoVertex(
    uint vertexID [[vertex_id]],
    constant ViewportUniforms &uniforms [[buffer(0)]]
) {
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 uvs[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };
    VertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = uniforms.visibleRect.xy + uvs[vertexID] * uniforms.visibleRect.zw;
    return out;
}

fragment float4 moteNV12Fragment(
    VertexOut in [[stage_in]],
    constant float4 &region [[buffer(0)]],
    texture2d<float, access::sample> yTexture [[texture(0)]],
    texture2d<float, access::sample> cbcrTexture [[texture(1)]]
) {
    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
    if (in.texCoord.x < 0.0 || in.texCoord.x > 1.0 || in.texCoord.y < 0.0 || in.texCoord.y > 1.0) {
        return float4(0.0, 0.0, 0.0, 0.0);
    }
    // Clip in pane space before sampling the full window. Clamp the
    // filtering footprint at the cut, including the half-size chroma plane.
    float2 uv = region.xy + in.texCoord * region.zw;
    float2 inset = min(region.zw * 0.5, 0.5 / float2(yTexture.get_width(), yTexture.get_height()));
    float2 chroma = min(region.zw * 0.5, inset * 2.0);
    float2 edge = region.xy + region.zw;
    float y = yTexture.sample(s, clamp(uv, region.xy + inset, edge - inset)).r;
    float2 cbcr = cbcrTexture.sample(s, clamp(uv, region.xy + chroma, edge - chroma)).rg;
    float yScaled = (y - (16.0 / 255.0)) * 1.16438356;
    float cb = cbcr.x - 0.5;
    float cr = cbcr.y - 0.5;
    float r = yScaled + 1.79274107 * cr;
    float g = yScaled - 0.21324861 * cb - 0.53290933 * cr;
    float b = yScaled + 2.11240179 * cb;
    return float4(clamp(float3(r, g, b), 0.0, 1.0), 1.0);
}
