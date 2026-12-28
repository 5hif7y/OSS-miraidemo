//! mirai surface OSS_Baked
//! use opaque
//! parameter exposure {"default":1,"min":-1000000,"max":1000000}
//! parameter per_pixel {"default":0,"min":0,"max":2}
//! parameter lightmap {"kind":"texture","srgb":false}
//! parameter lightmap_l1 {"kind":"texture","srgb":false}
//! parameter strata {"default":[0,1,0,0],"min":-10000,"max":10000}
//! parameter strata_tint {"default":[1,1,1,0],"min":0,"max":10}
namespace OSS_Baked {
// Objeto con luz precalculada del juego (oss_light.odin). El sombreador basic del juego no suma luz dinamica a lo
// horneado: el color final es albedo * lightmap. En Mirai el color de vertice (la luz horneada) multiplicaba el color
// base y despues Mirai volvia a iluminarlo con su sol y su cielo: doble luz, quemado en mirror_4 y boot_cycle_warrior.
// Aqui el material estandar (sus mapas, su mascara) sale sin luz de Mirai (difuso negro, sin especular): emision = base * luz * exposure, con la luz
// del atlas del nivel en uv1 (per_pixel 1: L0 por pixel, RGBA16F) o, sin atlas, la del color de vertice.
// Sin s.unlit: la capa Unlit pide la etapa de capas (vis_resolve_layers), que Mirai solo compila si algun material
// asset del proyecto tiene capas; con materiales generados en tiempo de ejecucion la etapa falta y Mirai dibuja el
// material sin su programa (por eso salia plano, cian y negro). Equivalente sin capas: difuso negro, sin especular
// (specular_factor 0) y la luz horneada como emision. `//! use opaque`: ningun asset del proyecto dibuja estos
// programas (sus materiales se generan en tiempo de ejecucion), y sin esa linea la generacion de shaders no compila su
// etapa opaca (vis_resolve) y Mirai los dibuja como su material sin programa, iluminado por su sol (lo que se veia).
struct Parameters {float exposure;float per_pixel;uint lightmap;uint lightmap_l1;float4 strata;float4 strata_tint;};

// Estratos verticales de rocks_general (VerticalStrata_mode 1; DXIL de rocks_general--2048): con z la altura del
// mundo del juego menos VerticalZOffset, H = VertStrata_height, n = VertStrata_levels, soft = VerticalStrata_soft:
// x = (z - H/(2n)) / H * n; f = smoothstep(0,5 - soft, 0,5 + soft, frac(x)); s = saturate(1 - (floor(x) + f) / n),
// 1 - s con VertStrata_invert; color *= lerp(1, VerticalTintColor, s). Sin el ruido vertical (VerticalNoise_str,
// 0,015 en boot_cycle_warrior). strata = (VerticalZOffset, H, n, soft), strata_tint = (tinte, invert); n = 0: nada.
float3 oss_strata(float3 P, float4 st, float4 tint) {
    if (st.z < 0.5) {return float3(1.0);}
    float z = P.y - st.x; // altura del juego (Z arriba) = Y de Mirai
    float h = abs(st.y) < 0.01 ? 0.01 : st.y;
    float x = (z - st.y / st.z * 0.5) / h * st.z;
    float lo = 0.5 - st.w, hi = 0.5 + st.w;
    float f = saturate((frac(x) - lo) / (hi - lo));
    f = f * f * (3.0 - 2.0 * f);
    float s = saturate(1.0 - (floor(x) + f) / st.z);
    if (tint.w > 0.5) {s = 1.0 - s;}
    return lerp(float3(1.0), tint.rgb, s);
}

// Luz horneada del atlas del nivel (oss_light.odin): per_pixel 1 L0 en uv1; 2 ademas el termino direccional del
// sombreador basic del juego, luz_c = max(0, L0_c * (1 + 2*dot(2*L1_c - 1, N))), con L1 en lightmap_l1 (tres
// rebanadas R, G, B en fila: la k en (u + k)/3) y N la normal del mundo del juego (Z arriba): (x, -z, y) de Mirai.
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
    s.base_color*=oss_strata(ctx.world_position+float3(ctx.origin)*1024.0,p.strata,p.strata_tint); // ORIGIN_STEP como OSS_Ground
    // per_pixel 0,25: luz por vertice guardada como raiz (sondas, oss_probe.odin: el color de vertice es RGBA8)
    float3 vc=(p.per_pixel>0.1 && p.per_pixel<0.5) ? ctx.vertex_color.rgb*ctx.vertex_color.rgb : ctx.vertex_color.rgb;
    float3 light=p.per_pixel>0.5 ? oss_atlas_light(ctx.uv1,s.normal,p.per_pixel,p.lightmap,p.lightmap_l1) : vc;
    s.emission=p.exposure<0.0 ? light*(-p.exposure) : s.base_color*light*p.exposure; // exposure < 0: solo la luz (LIGHT_DEBUG)
    s.base_color=float3(0.0);
    s.specular_factor=0.0;
    return s;
}
}
