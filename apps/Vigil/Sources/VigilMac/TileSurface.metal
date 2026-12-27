// vigil 2.4c — the tile blit: draw one decoded 32BGRA frame over the
// MTKView drawable, aspect-fit from the vertex positions the presenter
// computes (this shader never learns what "fit" means — it draws the
// quad it is handed).
//
// Compiled by the app target's own Metal rule into the bundle's
// default.metallib; the presenter loads it via makeDefaultLibrary().

#include <metal_stdlib>
using namespace metal;

struct TileVertexIn {
    float2 position;   // NDC, already aspect-scaled by the presenter
    float2 uv;         // texture coords, v flipped so row 0 is the top
};

struct TileVertexOut {
    float4 position [[position]];
    float2 uv;
};

vertex TileVertexOut tile_vertex_default(device const TileVertexIn *verts [[buffer(0)]],
                                         uint vid [[vertex_id]]) {
    TileVertexOut out;
    out.position = float4(verts[vid].position, 0.0, 1.0);
    out.uv = verts[vid].uv;
    return out;
}

fragment float4 tile_fragment_bgra(TileVertexOut in [[stage_in]],
                                   texture2d<float> frame [[texture(0)]]) {
    constexpr sampler s(coord::normalized, filter::linear, address::clamp_to_edge);
    return frame.sample(s, in.uv);
}
