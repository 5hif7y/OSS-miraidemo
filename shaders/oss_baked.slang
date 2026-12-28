//! mirai surface OSS_Baked
//! use opaque
//! parameter exposure {"default":1,"min":-1000000,"max":1000000}
//! parameter per_pixel {"default":0,"min":0,"max":2}
//! parameter lightmap {"kind":"texture","srgb":false}
//! parameter lightmap_l1 {"kind":"texture","srgb":false}
//! parameter strata {"default":[0,1,0,0],"min":-10000,"max":10000}
//! parameter strata_tint {"default":[1,1,1,0],"min":0,"max":10}
namespace OSS_Baked {
struct Parameters {float exposure;float per_pixel;uint lightmap;uint lightmap_l1;float4 strata;float4 strata_tint;};

float3 oss_strata(float3 P, float4 st, float4 tint) {
    if (st.z < 0.5) {return float3(1.0);}
    float z = P.y - st.x;
    float h = abs(st.y) < 0.01 ? 0.01 : st.y;
    float x = (z - st.y / st.z * 0.5) / h * st.z;
    float lo = 0.5 - st.w, hi = 0.5 + st.w;
    float f = saturate((frac(x) - lo) / (hi - lo));
    f = f * f * (3.0 - 2.0 * f);
    float s = saturate(1.0 - (floor(x) + f) / st.z);
    if (tint.w > 0.5) {s = 1.0 - s;}
    return lerp(float3(1.0), tint.rgb, s);
}

float3 oss_atlas_light(float2 uv, float3 n, float per_pixel, uint lightmap, uint lightmap_l1) {
    float3 l0 = mirai_sample_texture_level(lightmap, uv, 0.0).rgb;
    if (per_pixel < 1.5) {return l0;}
    float3 g = float3(n.x, -n.z, n.y);
    float2 u = float2(uv.x / 3.0, uv.y);
    float3 dr = mirai_sample_texture_level(lightmap_l1, u, 0.0).rgb * 2.0 - 1.0;
    float3 dg = mirai_sample_texture_level(lightmap_l1, u + float2(1.0 / 3.0, 0.0), 0.0).rgb * 2.0 - 1.0;
    float3 db = mirai_sample_texture_level(lightmap_l1, u + float2(2.0 / 3.0, 0.0), 0.0).rgb * 2.0 - 1.0;
    return max(float3(0.0), l0 * (1.0 + 2.0 * float3(dot(dr, g), dot(dg, g), dot(db, g))));
}


Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_standard(ctx);
    s.base_color*=oss_strata(ctx.world_position+float3(ctx.origin)*1024.0,p.strata,p.strata_tint);
    float3 vc=(p.per_pixel>0.1 && p.per_pixel<0.5) ? ctx.vertex_color.rgb*ctx.vertex_color.rgb : ctx.vertex_color.rgb;
    float3 light=p.per_pixel>0.5 ? oss_atlas_light(ctx.uv1,s.normal,p.per_pixel,p.lightmap,p.lightmap_l1) : vc;
    s.emission=p.exposure<0.0 ? light*(-p.exposure) : s.base_color*light*p.exposure;
    s.base_color=float3(0.0);
    s.specular_factor=0.0;
    return s;
}
}
