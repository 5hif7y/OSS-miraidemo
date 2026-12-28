//! mirai surface OSS_Blend2
//! use opaque
//! parameter color_a {"kind":"texture","srgb":true}
//! parameter color_b {"kind":"texture","srgb":true}
//! parameter scale_a {"default":1,"min":0,"max":1000}
//! parameter scale_b {"default":1,"min":0,"max":1000}
//! parameter hardness {"default":1,"min":0,"max":1000}
//! parameter roughness {"default":0.8,"min":0,"max":1}
//! parameter baked {"default":0,"min":0,"max":1}
//! parameter exposure {"default":1,"min":-1000000,"max":1000000}
//! parameter per_pixel {"default":0,"min":0,"max":2}
//! parameter lightmap {"kind":"texture","srgb":false}
//! parameter lightmap_l1 {"kind":"texture","srgb":false}
//! parameter masks {"kind":"texture","srgb":false}
//! parameter masks_channel {"default":0,"min":0,"max":3}
//! parameter masks_scale {"default":1,"min":0,"max":1000}
//! parameter mask_mode {"default":0,"min":0,"max":1}
//! parameter metal {"default":[0,0],"min":0,"max":1}
//! parameter rough_a {"default":[0.8,0.8],"min":0,"max":1}
//! parameter rough_b {"default":[0.8,0.8],"min":0,"max":1}
//! parameter metal_spec {"default":0,"min":0,"max":100}
//! parameter env {"default":[0,0,0,0],"min":0,"max":1000000}
//! parameter env_par {"default":[0,0,0],"min":0,"max":1000000}
namespace OSS_Blend2 {
struct Parameters {uint color_a;uint color_b;float scale_a;float scale_b;float hardness;float roughness;float baked;float exposure;float per_pixel;uint lightmap;uint lightmap_l1;
    uint masks;float masks_channel;float masks_scale;float mask_mode;float2 metal;float2 rough_a;float2 rough_b;float metal_spec;float4 env;float3 env_par;};

float2 oss_env_brdf(float rough) {
    float4 r = rough * float4(-1.0, -0.0275, -0.572, 0.022) + float4(1.0, 0.0425, 1.04, -0.04);
    float a004 = min(r.x * r.x, exp2(-9.28)) * r.x + r.y;
    return float2(-1.04, 1.04) * a004 + r.zw;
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
    Mirai_Surface s=mirai_surface_default(ctx);
    float4 a=mirai_sample_texture(ctx,p.color_a,ctx.uv0*p.scale_a,ctx.lod);
    float4 b=mirai_sample_texture(ctx,p.color_b,ctx.uv0*p.scale_b,ctx.lod);
    float r=ctx.vertex_color.x;
    float hm=b.a;
    if(p.mask_mode>0.5){float4 mk=mirai_sample_texture(ctx,p.masks,ctx.uv0*p.masks_scale,ctx.lod);hm=p.masks_channel<0.5?mk.x:(p.masks_channel<1.5?mk.y:(p.masks_channel<2.5?mk.z:mk.w));}
    float w=saturate(r+p.hardness*(r-1.0+hm));
    float vl=ctx.vertex_color.w; if(p.per_pixel>0.1 && p.per_pixel<0.5){vl*=vl;}
    s.base_color=lerp(a.rgb,b.rgb,w)*vl;
    s.roughness=p.roughness;
    if(p.baked>0.5){
        float3 light=p.per_pixel>0.5 ? oss_atlas_light(ctx.uv1,ctx.normal,p.per_pixel,p.lightmap,p.lightmap_l1) : float3(1.0);
        float m=saturate(lerp(p.metal.x,p.metal.y,w));
        float rough=saturate(lerp(lerp(p.rough_a.x,p.rough_a.y,a.a),lerp(p.rough_b.x,p.rough_b.y,b.a),w));
        float3 l0=p.per_pixel>0.5 ? mirai_sample_texture_level(p.lightmap,ctx.uv1,0.0).rgb : float3(1.0);
        float2 ab=oss_env_brdf(rough);
        float3 f0=lerp(float3(0.04),s.base_color,m);
        float3 spec=(f0*ab.x+ab.y)*l0*p.metal_spec;
        if(p.env.w>0.5){
            float3 occ=p.per_pixel>0.5 ? min(float3(1.0),3.14159265*light*p.env_par) : float3(1.0);
            spec=(f0*ab.x+ab.y)*p.env.rgb*occ;
        }
        s.emission=p.exposure<0.0 ? light*(-p.exposure) : (s.base_color*(1.0-m)*light+spec)*p.exposure; s.base_color=float3(0.0);s.specular_factor=0.0;
    }
    return s;
}
}
