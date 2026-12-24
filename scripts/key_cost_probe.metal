#include <metal_stdlib>
using namespace metal;
struct V { float4 pos [[position]]; float2 uv; };
struct Xf { float sx, sy, tx, ty; };
vertex V vs(uint vid [[vertex_id]], constant Xf &x [[buffer(0)]]) { V o; float2 p[4]={{0,0},{1,0},{0,1},{1,1}}; float2 u[4]={{0,0},{1,0},{0,1},{1,1}}; float2 s=p[vid]; float2 xy; xy.x = x.tx + s.x*x.sx; xy.y = x.ty + s.y*x.sy; o.pos=float4(xy,0,1); o.uv=u[vid]; return o; }
fragment float4 fstex(V in [[stage_in]], texture2d<float> t [[texture(0)]], sampler s [[sampler(0)]]) { float4 c=t.sample(s,in.uv); if (c.a < 0.9411f) discard_fragment(); return c; }
