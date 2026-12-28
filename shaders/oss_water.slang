//! mirai surface OSS_Water
//! use opaque blend
//! parameter color {"kind":"color","default":[0.01,0.1,0.2]}
//! parameter opacity {"default":0.7,"min":0,"max":1}
//! parameter foam_color {"kind":"color","default":[0.85,0.92,0.95]}
//! parameter foam_width {"default":0.035,"min":0,"max":0.5}
//! parameter foam_opacity {"default":0.85,"min":0,"max":1}
//! parameter foam_breaks {"default":0.45,"min":0,"max":1}
//! parameter roughness {"default":0.15,"min":0,"max":1}
//! parameter emission {"default":[0,0,0],"min":0,"max":100000}
//! parameter specular {"default":0.5,"min":0,"max":1}
//! parameter foam_glow {"default":0,"min":0,"max":100000}
//! parameter sky {"default":[0,0,0],"min":0,"max":100000}
//! parameter fresnel {"default":[0.1,1.5,0],"min":0,"max":16}
//! parameter fade {"default":[0,2,3.5],"min":0,"max":100}

namespace OSS_Water {
struct Parameters {
    float3 color; float opacity;
    float3 foam_color; float foam_width; float foam_opacity; float foam_breaks; float roughness;
    float3 emission; float specular; float foam_glow;
    float3 sky; float3 fresnel; float3 fade;
};
float hash2(float2 p) {return frac(sin(dot(p, float2(127.1, 311.7))) * 43758.5453);}
float noise2(float2 p) {
    float2 i = floor(p), f = frac(p);
    float2 u = f * f * (3.0 - 2.0 * f);
    return lerp(lerp(hash2(i), hash2(i + float2(1, 0)), u.x), lerp(hash2(i + float2(0, 1)), hash2(i + float2(1, 1)), u.x), u.y);
}
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    float2 c = ctx.uv0;
    float2 w = ctx.uv1 + c;
    float d = min(min(c.x, 1.0 - c.x), min(c.y, 1.0 - c.y));
    float wob = (noise2(w * 3.1) - 0.5) * p.foam_width;
    float line = 1.0 - smoothstep(p.foam_width * 0.4, p.foam_width, d + wob);
    float gap = smoothstep(p.foam_breaks - 0.1, p.foam_breaks + 0.1, noise2(w * 1.7 + 13.0));
    float knot = 1.0 - smoothstep(p.foam_width, p.foam_width * 3.0, length(min(c, 1.0 - c)));
    float f = saturate(max(line * gap, knot * 0.8)) * p.foam_opacity;
    if (p.fresnel.z < 0.5) {
        s.base_color = lerp(p.color, p.foam_color, f);
        s.alpha = lerp(p.opacity, 1.0, f);
        s.roughness = lerp(p.roughness, 0.8, f);
        s.specular_factor = p.specular;
        return s;
    }
    if (p.fresnel.z > 1.5) {
        float cosv2 = saturate(abs(dot(ctx.view_direction, ctx.vertex_normal)));
        float path = max(ctx.scene_depth - ctx.depth, 0.0) * ctx.eye_distance / max(ctx.depth, 1e-4);
        float fd = 1.0 - pow(1.0 - saturate(max(path - p.fade.x, 0.0) / max(p.fade.y, 1e-5)), max(p.fade.z, 1e-5));
        float F = saturate(min(1.0, pow(max(1.0 - cosv2, 0.0), p.fresnel.y) + p.fresnel.x));
        float k = 0.5653 * (1.0 - F);
        float a2 = 1.0 - k * (1.0 - fd);
        float3 lit2 = p.sky * F * (1.0 - k) + p.emission * fd * k;
        float af2 = lerp(a2, 1.0, f);
        lit2 = lerp(lit2, p.foam_glow * float3(1.0, 1.0, 1.0), f);
        s.base_color = float3(0.0, 0.0, 0.0);
        s.alpha = max(af2, 1e-3);
        s.emission = lit2 / s.alpha;
        s.specular_factor = 0.0;
        s.unlit = true;
        return s;
    }
    float cosv = saturate(abs(dot(ctx.view_direction, ctx.vertex_normal)));
    float run = max(ctx.scene_depth - ctx.depth, 0.0) * ctx.eye_distance / max(ctx.depth, 1e-4);
    float depth = run * cosv;
    float fade = 1.0 - pow(1.0 - saturate((depth - p.fade.x) / max(p.fade.y, 1e-3)), p.fade.z);
    float fres = saturate(p.fresnel.x + (1.0 - p.fresnel.x) * pow(1.0 - cosv, p.fresnel.y));
    float a = 1.0 - (1.0 - fade) * (1.0 - fres);
    float3 lit = p.emission * fade * (1.0 - fres) + p.sky * fres;
    float af = lerp(a, 1.0, f);
    lit = lerp(lit, p.foam_glow * float3(1.0, 1.0, 1.0), f);
    s.base_color = float3(0.0, 0.0, 0.0);
    s.alpha = max(af, 1e-3);
    s.emission = lit / s.alpha;
    s.specular_factor = 0.0;
    s.unlit = true;
    return s;
}
}
