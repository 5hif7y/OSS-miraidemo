//! mirai surface OSS_Ground
//! use opaque
//! parameter color_a {"kind":"texture","srgb":true}
//! parameter color_b {"kind":"texture","srgb":true}
//! parameter masks {"kind":"texture","srgb":false}
//! parameter grid {"kind":"texture","srgb":false}
//! parameter tint_a {"kind":"texture","srgb":true}
//! parameter tint_b {"kind":"texture","srgb":true}
//! parameter a_offset {"default":[0,0],"min":-1000,"max":1000}
//! parameter a_scale {"default":1,"min":0,"max":1000}
//! parameter b_offset {"default":[0,0],"min":-1000,"max":1000}
//! parameter b_scale {"default":1,"min":0,"max":1000}
//! parameter m_offset {"default":[0,0],"min":-1000,"max":1000}
//! parameter m_scale {"default":1,"min":0,"max":1000}
//! parameter blend_channel {"default":0,"min":0,"max":3}
//! parameter grid_channel {"default":3,"min":0,"max":3}
//! parameter hardness {"default":10,"min":0,"max":1000}
//! parameter grid_opac {"default":0.5,"min":0,"max":1}
//! parameter tint_mode {"default":0,"min":0,"max":2}
//! parameter tint_offset_x {"default":0,"min":-1000,"max":1000}
//! parameter tint_offset_y {"default":0,"min":-1000,"max":1000}
//! parameter tint_size {"default":18,"min":0.001,"max":10000}
//! parameter mesh_uv_a {"default":0,"min":0,"max":1}
//! parameter mesh_uv_b {"default":0,"min":0,"max":1}
//! parameter mesh_uv_masks {"default":0,"min":0,"max":1}
//! parameter roughness {"default":0.8,"min":0,"max":1}
//! parameter baked {"default":0,"min":0,"max":1}
//! parameter exposure {"default":1,"min":-1000000,"max":1000000}
//! parameter per_pixel {"default":0,"min":0,"max":2}
//! parameter lightmap {"kind":"texture","srgb":false}
//! parameter lightmap_l1 {"kind":"texture","srgb":false}
//! parameter rotation {"default":0,"min":0,"max":3}
//! parameter wrap {"default":[0,0],"min":-10000,"max":10000}

// Suelo de dos capas del juego (sombreador ground_general, OSS-audit informe 109): capas A y B tenidas por sus mapas
// de tinte en coordenadas de mundo, mezcladas por la pintura R afilada con MASKS_tex, y la rejilla de casillas
// (MASKS_grid_tex) por la pintura G. vertex_color = pintura de la instancia (rgb), w = luz horneada por vertice
// (1 sin lightmap o con el atlas).
//
// Coordenadas de rejilla, de la posicion en el mundo (antes iban en uv1, que ahora lleva el atlas de luz):
//   mundo del juego (x, y) = (X, -Z) de Mirai (el juego es Z arriba: (x, y, z) -> (x, z, -y)), menos wrap, el
//     desplazamiento en casillas de la copia de un nivel que da la vuelta (0 en el original; Material_Values);
//   girado tint_map_rotation (rotation) x 90 grados: r = 0 deja (x, y); si no, a = r*pi/2 y
//     (x, y) <- (y*cos a + x*sin a, y*sin a - x*cos a);
//   g = ((x + 0,5) / 4, (0,5 - y) / 4); el origen de la isla (cbuffer de escena del juego) se toma 0.
// Tinte: modo 0 t = (x - tint_offset_x, tint_offset_y - y) / tint_size; modo 1 (x + 0,5, -0,5 - y) / 24;
// modo 2 (x + 5, -5 - y) / 85. Capas y mascaras en g * escala + desplazamiento (o en uv0 con use_mesh_uvs).
namespace OSS_Ground {
struct Parameters {
    uint color_a; uint color_b; uint masks; uint grid; uint tint_a; uint tint_b;
    float2 a_offset; float a_scale;
    float2 b_offset; float b_scale;
    float2 m_offset; float m_scale;
    float blend_channel; float grid_channel; float hardness; float grid_opac;
    float tint_mode; float tint_offset_x; float tint_offset_y; float tint_size;
    float mesh_uv_a; float mesh_uv_b; float mesh_uv_masks; float roughness; float baked; float exposure;
    float per_pixel; uint lightmap; uint lightmap_l1; float rotation; float2 wrap;
};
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

// lo horneado sale sin la luz de Mirai (difuso negro, sin especular), como OSS_Baked y OSS_Blend2; false: lo anterior
static const bool GROUND_NO_MIRAI_LIGHT = true;
float pick(float4 v, float c) {return c < 0.5 ? v.x : (c < 1.5 ? v.y : (c < 2.5 ? v.z : v.w));}
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_default(ctx);
    float3 P = ctx.world_position + float3(ctx.origin) * 1024.0; // ORIGIN_STEP (render/abi)
    float2 w = float2(P.x, -P.z) - p.wrap; // mundo del juego (x, y)
    if (p.rotation > 0.5) {
        float an = round(p.rotation) * 1.5707963;
        float sn = sin(an), cs = cos(an);
        w = float2(w.y * cs + w.x * sn, w.y * sn - w.x * cs);
    }
    float2 g = float2((w.x + 0.5) / 4.0, (0.5 - w.y) / 4.0);
    float2 t;
    if (p.tint_mode < 0.5)      {t = float2(w.x - p.tint_offset_x, p.tint_offset_y - w.y) / p.tint_size;}
    else if (p.tint_mode < 1.5) {t = float2(w.x + 0.5, -0.5 - w.y) / 24.0;}
    else                        {t = float2(w.x + 5.0, -5.0 - w.y) / 85.0;}
    float2 ca = (p.mesh_uv_a > 0.5 ? ctx.uv0 : g) * p.a_scale + p.a_offset;
    float2 cb = (p.mesh_uv_b > 0.5 ? ctx.uv0 : g) * p.b_scale + p.b_offset;
    float2 cm = (p.mesh_uv_masks > 0.5 ? ctx.uv0 : g) * p.m_scale + p.m_offset;
    float3 ta = mirai_sample_texture(ctx, p.tint_a, p.mesh_uv_a > 0.5 ? ctx.uv0 : t, ctx.lod).rgb;
    float3 tb = mirai_sample_texture(ctx, p.tint_b, p.mesh_uv_b > 0.5 ? ctx.uv0 : t, ctx.lod).rgb;
    float3 a = mirai_sample_texture(ctx, p.color_a, ca, ctx.lod).rgb * ta;
    float3 b = mirai_sample_texture(ctx, p.color_b, cb, ctx.lod).rgb * tb;
    float m = pick(mirai_sample_texture(ctx, p.masks, cm, ctx.lod), p.blend_channel);
    float gr = pick(mirai_sample_texture(ctx, p.grid, g, ctx.lod), p.grid_channel);
    float r = ctx.vertex_color.x;
    float k = saturate(r + max(0.001, p.hardness) * (r - 1.0 + m));
    float3 c = lerp(a, b, k) * (1.0 + (gr - 1.0) * ctx.vertex_color.y * p.grid_opac);
    float vl = ctx.vertex_color.w; if (p.per_pixel > 0.1 && p.per_pixel < 0.5) {vl *= vl;} // 0,25: luz de sondas como raiz
    s.base_color = c * vl;
    s.roughness = p.roughness;
    // con lightmap la luz del juego es la horneada: sin luz de Mirai encima: difuso negro, sin especular y emision (shaders/oss_baked.slang explica por que no s.unlit)
    if (p.baked > 0.5) {
        float3 light = p.per_pixel > 0.5 ? oss_atlas_light(ctx.uv1, ctx.normal, p.per_pixel, p.lightmap, p.lightmap_l1) : float3(1.0);
        s.emission = p.exposure < 0.0 ? light * (-p.exposure) : s.base_color * light * p.exposure; // exposure < 0: solo la luz (LIGHT_DEBUG)
        // el apagado de la luz de Mirai estaba dentro del comentario de la linea anterior: el suelo horneado recibia
        // ademas el sol y el cielo de Mirai (doble luz: suelo verde de boot_cycle_warrior 209 frente a 145 de WARP)
        if (GROUND_NO_MIRAI_LIGHT) {s.base_color = float3(0.0); s.specular_factor = 0.0;}
    }
    return s;
}
}
