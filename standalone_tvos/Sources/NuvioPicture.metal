#include <metal_stdlib>
using namespace metal;
struct Params { uint mode, ten, full, reserved; };
constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear);
float pack(float v, constant Params &p) {
    return p.ten ? round(clamp(v, 0.0f, 65472.0f/65535.0f)*65535.0f/64.0f)*64.0f/65535.0f : clamp(v,0.0f,1.0f);
}
// Edge-aware low-amplitude grain cleanup, followed by contrast-adaptive
// unsharp detail. Clamp overshoot to avoid ringing and respect black bars.
float enhance(float c, float4 n, constant Params &p) {
    float black = p.full ? 0.0f : 16.0f/255.0f;
    float white = p.full ? 1.0f : 235.0f/255.0f;
    if (c <= black + 0.004f || c >= white - 0.004f) return c;
    float4 d = abs(n-c);
    float4 w = max(0.0f, 1.0f-d/(p.mode == 1 ? 0.085f : 0.045f));
    float local = (c*1.5f + dot(n,w))/(1.5f + dot(w,float4(1.0f)));
    float clean = mix(c,local,p.mode == 1 ? 0.95f : 0.55f);
    float lo = min(c,min(min(n.x,n.y),min(n.z,n.w)));
    float hi = max(c,max(max(n.x,n.y),max(n.z,n.w)));
    float mean = dot(n,float4(0.25f));
    float gain = p.mode == 2 ? 1.25f : (p.mode == 3 ? 1.85f : 0.0f);
    float delta = gain*(clean-mean)*smoothstep(0.022f,0.115f,hi-lo);
    float headroom = min(c-black,white-c);
    float limit = min(0.040f,headroom*0.45f);
    return clamp(clamp(clean+clamp(delta,-limit,limit), lo-0.018f,hi+0.018f),black,white);
}
kernel void nuvio_luma(texture2d<float,access::sample> src [[texture(0)]],
                       texture2d<float,access::write> dst [[texture(1)]],
                       constant Params &p [[buffer(0)]], uint2 pos [[thread_position_in_grid]]) {
    if (pos.x>=dst.get_width() || pos.y>=dst.get_height()) return;
    float2 uv=(float2(pos)+0.5f)/float2(dst.get_width(),dst.get_height());
    float2 step=1.0f/float2(src.get_width(),src.get_height());
    float c=src.sample(linearClamp,uv).r;
    float4 n=float4(src.sample(linearClamp,uv-float2(step.x,0)).r,
                    src.sample(linearClamp,uv+float2(step.x,0)).r,
                    src.sample(linearClamp,uv-float2(0,step.y)).r,
                    src.sample(linearClamp,uv+float2(0,step.y)).r);
    dst.write(float4(pack(enhance(c,n,p),p),0,0,1),pos);
}
kernel void nuvio_chroma(texture2d<float,access::sample> src [[texture(0)]],
                         texture2d<float,access::write> dst [[texture(1)]],
                         constant Params &p [[buffer(0)]], uint2 pos [[thread_position_in_grid]]) {
    if (pos.x>=dst.get_width() || pos.y>=dst.get_height()) return;
    float2 uv=(float2(pos)+0.5f)/float2(dst.get_width(),dst.get_height());
    float2 c=src.sample(linearClamp,uv).rg;
    dst.write(float4(pack(c.x,p),pack(c.y,p),0,1),pos);
}
float luminance(float3 c) { return dot(c,float3(0.2126f,0.7152f,0.0722f)); }
kernel void nuvio_rgb(texture2d<float,access::sample> src [[texture(0)]],
                      texture2d<float,access::write> dst [[texture(1)]],
                      constant Params &p [[buffer(0)]], uint2 pos [[thread_position_in_grid]]) {
    if (pos.x>=dst.get_width() || pos.y>=dst.get_height()) return;
    float2 uv=(float2(pos)+0.5f)/float2(dst.get_width(),dst.get_height());
    float2 step=1.0f/float2(src.get_width(),src.get_height());
    float4 c=src.sample(linearClamp,uv);
    float y=luminance(c.rgb);
    float4 n=float4(luminance(src.sample(linearClamp,uv-float2(step.x,0)).rgb),
                    luminance(src.sample(linearClamp,uv+float2(step.x,0)).rgb),
                    luminance(src.sample(linearClamp,uv-float2(0,step.y)).rgb),
                    luminance(src.sample(linearClamp,uv+float2(0,step.y)).rgb));
    float delta=enhance(y,n,p)-y;
    dst.write(float4(clamp(c.rgb+delta,0.0f,1.0f),c.a),pos);
}
