package oss

// Materiales y texturas del juego para Mirai.
//
// - .material (materials.package, texto «clave valor», con «parent»): la textura de color es la primera de
//   DIFFR_tex, DIFFR_A, base_color, color_map, diffuse_texture, siguiendo la cadena de padres.
// - .texture (data-pc): cabecera de asset + LZ4; el nivel 0 empieza el payload con filas de bloques alineadas a
//   256 B (footprint D3D12, informe 36). Se decodifican BC1 (0x100) y BC3 (0x101) a RGBA8; el resto no.

import "core:fmt"
import "core:os"
import "core:strings"
import "core:strconv"
import render "mirai:engine/render"
import "mirai:asset"
import "mirai:host"
import "mirai:std/base"
import port "project:plugins/oss/runtime/port"

Material_Def :: struct {
    parent: string,
    keys:   map[string]string,
}

materials_index :: proc(cache:^OSS_Cache) {
    if cache.mat_loaded {return}
    cache.mat_loaded=true
    data,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data/materials.package",cache.folder),context.allocator)
    if err!=nil {return}
    cache.mat_data=data
    p,perr:=port.package_open(data,context.allocator)
    if perr!="" {return}
    for e in p.entries {
        if !strings.has_suffix(e.name,".material") {continue}
        base_name:=e.name[strings.last_index(e.name,"/")+1:len(e.name)-len(".material")]
        def:Material_Def
        text:=string(p.data[int(e.offset):int(e.offset+e.size)])
        for line in strings.split_lines(text,context.temp_allocator) {
            l:=strings.trim_space(line)
            if l=="" || l[0]=='#' {continue}
            sp:=strings.index_byte(l,' ')
            if sp<0 {continue}
            k,v:=l[:sp],strings.trim_space(l[sp+1:])
            // cadenas entre comillas, numeros y tuplas "(a b c)": todas (antes solo las cadenas, y key_f32 nunca
            // encontraba un numero: escalas, durezas y desplazamientos de blended2/ground_general salian por defecto)
            if len(v)>=2 && v[0]=='"' {v=strings.trim(v,"\"")}
            if k=="parent" {def.parent=v} else {def.keys[k]=v}
        }
        cache.materials[base_name]=def
    }
}

COLOR_KEYS :: [5]string{"DIFFR_tex","DIFFR_A","base_color","color_map","diffuse_texture"}



// Un valor numerico o una tupla "(a b c)" (no el nombre de una textura).
key_is_number :: proc(v:string) -> bool {
    if v=="" {return false}
    c:=v[0]
    return c=='(' || c=='-' || c=='.' || (c>='0' && c<='9') || v=="true" || v=="false"
}

// Valor de la primera de `keys` en el material o sus padres.
material_key :: proc(cache:^OSS_Cache,name:string,keys:[]string) -> string {
    cur:=name
    for _ in 0..<8 {
        def,ok:=cache.materials[cur]
        if !ok {return ""}
        for k in keys {if v,has:=def.keys[k];has && v!="" {return v}}
        if def.parent=="" {return ""}
        cur=def.parent
    }
    return ""
}

material_color_texture :: proc(cache:^OSS_Cache,name:string) -> string {
    cur:=name
    for _ in 0..<8 {
        def,ok:=cache.materials[cur]
        if !ok {return ""}
        for k in COLOR_KEYS {if v,has:=def.keys[k];has && v!="" && !key_is_number(v) {return v}}
        if def.parent=="" {return ""}
        cur=def.parent
    }
    return ""
}

@(private)
rgb565 :: proc(c:u16) -> [3]u8 {
    r:=u8((c>>11)&31); g:=u8((c>>5)&63); b:=u8(c&31)
    return {r<<3|r>>2,g<<2|g>>4,b<<3|b>>2}
}

@(private)
bc1_block :: proc(b:[]u8,out:^[16][4]u8,alpha_mode:bool) {
    c0:=u16(b[0])|u16(b[1])<<8; c1:=u16(b[2])|u16(b[3])<<8
    p:[4][4]u8
    a,bb:=rgb565(c0),rgb565(c1)
    p[0]={a[0],a[1],a[2],255}; p[1]={bb[0],bb[1],bb[2],255}
    if c0>c1 || !alpha_mode {
        for i in 0..<3 {p[2][i]=u8((2*u32(a[i])+u32(bb[i]))/3); p[3][i]=u8((u32(a[i])+2*u32(bb[i]))/3)}
        p[2][3],p[3][3]=255,255
    } else {
        for i in 0..<3 {p[2][i]=u8((u32(a[i])+u32(bb[i]))/2)}
        p[2][3]=255; p[3]={0,0,0,0}
    }
    bits:=u32(b[4])|u32(b[5])<<8|u32(b[6])<<16|u32(b[7])<<24
    for i in 0..<16 {out[i]=p[(bits>>(2*u32(i)))&3]}
}

@(private)
bc4_alpha :: proc(b:[]u8,out:^[16][4]u8) {
    a0,a1:=u32(b[0]),u32(b[1])
    pal:[8]u32
    pal[0],pal[1]=a0,a1
    if a0>a1 {for i in 1..<7 {pal[i+1]=((7-u32(i))*a0+u32(i)*a1)/7}}
    else {for i in 1..<5 {pal[i+1]=((5-u32(i))*a0+u32(i)*a1)/5}; pal[6]=0; pal[7]=255}
    bits:=u64(0)
    for i in 0..<6 {bits|=u64(b[2+i])<<(8*u64(i))}
    for i in 0..<16 {out[i][3]=u8(pal[(bits>>(3*u64(i)))&7])}
}

// Nivel 0 de una textura del juego como RGBA8, o nil si el formato no se decodifica.
texture_decode :: proc(folder,name:string) -> (pixels:[]u8,w,h:int,srgb:bool) {
    raw,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-pc/%s.texture",folder,name),context.temp_allocator)
    if err!=nil {return}
    hd,hok:=port.asset_header(raw)
    if !hok {return}
    out:=make([]u8,int(hd.usize),context.temp_allocator)
    blob,pok:=port.asset_payload(raw,hd,out)
    if !pok {return}
    w=int(port.le16(raw,0x0C)); h=int(port.le16(raw,0x0E))
    format:=port.le16(raw,0x14)
    srgb=port.le16(raw,0x16)&1!=0
    bpb:int
    switch format {
    case 0x100: bpb=8
    case 0x101: bpb=16
    case 0x102: bpb=8 // BC4: un canal (mascaras de opacidad "-opacity"); se deja en rgb y alfa
    case: return nil,0,0,false
    }
    bw,bh:=(w+3)/4,(h+3)/4
    pitch:=(bw*bpb+255)/256*256
    if pitch*bh>len(blob) {return nil,0,0,false}
    pixels=make([]u8,w*h*4,context.temp_allocator)
    blk:[16][4]u8
    for by in 0..<bh {
        for bx in 0..<bw {
            o:=by*pitch+bx*bpb
            if format==0x100 {bc1_block(blob[o:o+8],&blk,true)}
            else if format==0x102 {
                bc4_alpha(blob[o:o+8],&blk)
                for i in 0..<16 {blk[i][0],blk[i][1],blk[i][2]=blk[i][3],blk[i][3],blk[i][3]}
            } else {bc1_block(blob[o+8:o+16],&blk,false); bc4_alpha(blob[o:o+8],&blk)}
            for i in 0..<16 {
                x,y:=bx*4+i%4,by*4+i/4
                if x>=w || y>=h {continue}
                q:=(y*w+x)*4
                pixels[q],pixels[q+1],pixels[q+2],pixels[q+3]=blk[i][0],blk[i][1],blk[i][2],blk[i][3]
            }
        }
    }
    return
}

// Material de Mirai para un material del juego (una vez por nombre): su textura de color, o blanco.
material_for :: proc(cache:^OSS_Cache,assets:^host.Assets,name:string,baked:=false,atlas:=Light_Atlas{},probe_k:=f32(0),env:=[4]f32{},env_par:=[3]f32{}) -> base.Asset_Id {
    // baked: el objeto lleva luz horneada; se dibuja sin la luz de Mirai (shaders/oss_baked.slang). atlas: el de luz
    // del nivel (oss_light.odin), que el material muestrea por pixel en uv1; {}: luz por vertice. Una variante por
    // material y atlas (es decir, por nivel), que se guarda como las demas y vuelve a servir si se vuelve al nivel.
    mkey:=name
    if baked {mkey=atlas.l0!={} ? fmt.tprintf("%s|baked|%v|%v",name,atlas.l0[1],atlas.l1[1]) : fmt.tprintf("%s|baked",name)}
    // luz de las sondas por vertice (oss_probe.odin): el color de vertice es luz / probe_k, la exposicion lo devuelve
    if baked && probe_k>0 {mkey=fmt.tprintf("%s|probe|%v",name,probe_k)}
    if baked && env.w>0 {mkey=fmt.tprintf("%s|env|%v",mkey,env)}
    expo:=LIGHT_DEBUG ? -LIGHT_EXPOSURE : LIGHT_EXPOSURE
    if probe_k>0 {expo*=probe_k}
    if id,ok:=cache.mat_ids[mkey];ok {return id}
    materials_index(cache)
    info:=asset.MATERIAL_DEFAULTS
    info.roughness=0.8
    tex:=material_color_texture(cache,name)
    if tex!="" {
        tid,known:=cache.tex_ids[tex]
        if !known {
            px,w,h,srgb:=texture_decode(cache.folder,tex)
            if px!=nil {
                made,ok:=host.assets_texture_generate(assets,px,w,h,srgb,tex)
                if ok {tid=made}
            }
            cache.tex_ids[strings.clone(tex)]=tid
        }
        if tid!={} {info.maps.base_color.texture=tid}
    }
    // mascara de opacidad (MASKS_tex de foliage_masked y parecidos): hojas y briznas con huecos, a dos caras
    if mk:=material_key(cache,name,[]string{"MASKS_tex","opacity_tex","Opacity"});mk!="" && mk!="white" && !key_is_number(mk) {
        mid,known:=cache.tex_ids[mk]
        if !known {
            px,w,h,_:=texture_decode(cache.folder,mk)
            if px!=nil {
                made,ok:=host.assets_texture_generate(assets,px,w,h,false,mk)
                if ok {mid=made}
            }
            cache.tex_ids[strings.clone(mk)]=mid
        }
        if mid!={} {
            info.maps.mask.texture=mid
            info.alpha_mode=.Mask
            info.alpha_cutoff=0.5
            info.two_sided=true
        }
    }
    // rocks_general con estratos verticales (VerticalStrata_mode 1; DXIL de rocks_general--100352): el juego tiñe el
    // color por bandas de altura, color *= lerp(1, VerticalTintColor, s) con s de 0 a 1 segun la banda. Aqui, sin
    // la altura en el material, la media de las bandas (s = 0,5). Con el numero de la clave ya leido (key_f32).
    // Con ROCK_STRATA_HEIGHT y luz horneada, la banda por altura la calcula OSS_Baked (shaders/oss_baked.slang).
    strata:=ROCK_STRATA && material_key(cache,name,[]string{"shader"})=="rocks_general" && key_f32(cache,name,"VerticalStrata_mode",0)==1
    if strata && !(ROCK_STRATA_HEIGHT && baked) {
        tint:=key_vec3(cache,name,"VerticalTintColor",{1,1,1})
        info.base_color=([3]f32{1,1,1}+tint)*0.5
    }
    // cristal (shader crystal_general): vidrio translucido teñido por la entidad (fix_exploit)
    if sh:=material_key(cache,name,[]string{"shader"});strings.has_prefix(sh,"crystal") {
        info.alpha_mode=.Blend
        info.opacity=0.25 // fix_exploit: el cristal del juego apenas tiñe (referencia WARP, informe 100)
        info.roughness=0.1
    }
    // dos capas mezcladas por la pintura de vertices (blended2; programa shaders/oss_blend2.slang, informe 108)
    params:[dynamic]asset.Material_Parameter
    params.allocator=context.temp_allocator
    switch BLEND2 ? material_paint_program(cache,name) : .None {
    case .None:
        if baked && base.text_set(info.program[:],"OSS_Baked") {
            append(&params,render.procedural_parameter("exposure",expo))
            light_parameters(&params,atlas,probe_k>0)
            if strata && ROCK_STRATA_HEIGHT {
                tint:=key_vec3(cache,name,"VerticalTintColor",{1,1,1})
                inv:=material_key(cache,name,[]string{"VertStrata_invert"})=="true"
                append(&params,render.procedural_parameter("strata",key_f32(cache,name,"VerticalZOffset",0),key_f32(cache,name,"VertStrata_height",3),
                    key_f32(cache,name,"VertStrata_levels",3),key_f32(cache,name,"VerticalStrata_soft",0.05)))
                append(&params,render.procedural_parameter("strata_tint",tint.x,tint.y,tint.z,inv ? 1 : 0))
            }
        }
    case .Blend2:
        ta:=texture_id(cache,assets,material_key(cache,name,[]string{"DIFFR_A"}))
        tb:=texture_id(cache,assets,material_key(cache,name,[]string{"DIFFR_B"}))
        if ta!={} && tb!={} && base.text_set(info.program[:],"OSS_Blend2") {
            append(&params,render.procedural_parameter_texture("color_a",ta))
            append(&params,render.procedural_parameter_texture("color_b",tb))
            append(&params,render.procedural_parameter("scale_a",key_f32(cache,name,"diffr_a_scale_XY",1)))
            append(&params,render.procedural_parameter("scale_b",key_f32(cache,name,"diffr_b_scale_XY",1)))
            append(&params,render.procedural_parameter("hardness",key_f32(cache,name,"blend_hardness",1)))
            append(&params,render.procedural_parameter("roughness",info.roughness))
            append(&params,render.procedural_parameter("baked",baked ? 1 : 0))
            append(&params,render.procedural_parameter("exposure",expo))
            light_parameters(&params,atlas,probe_k>0)
            // altura de la capa desde MASKS_tex (BLEND2_MASK) y metal (BLEND2_METAL): shaders/oss_blend2.slang
            if tm:=texture_id(cache,assets,material_key(cache,name,[]string{"MASKS_tex"}));BLEND2_MASK && tm!={} {
                append(&params,render.procedural_parameter_texture("masks",tm))
                append(&params,render.procedural_parameter("masks_channel",key_f32(cache,name,"masks_channel",0)))
                append(&params,render.procedural_parameter("masks_scale",key_f32(cache,name,"MASKS_scale_XY",1)))
                append(&params,render.procedural_parameter("mask_mode",1))
            }
            if BLEND2_METAL {
                append(&params,render.procedural_parameter("metal",key_f32(cache,name,"metalness_A",0),key_f32(cache,name,"metalness_B",0)))
                append(&params,render.procedural_parameter("rough_a",key_f32(cache,name,"rough_A_min",0),key_f32(cache,name,"rough_A_max",1)))
                append(&params,render.procedural_parameter("rough_b",key_f32(cache,name,"rough_B_min",0),key_f32(cache,name,"rough_B_max",1)))
                append(&params,render.procedural_parameter("metal_spec",BLEND2_METAL_SPEC))
                if env.w>0 {
                    append(&params,render.procedural_parameter("env",env.x,env.y,env.z,1))
                    append(&params,render.procedural_parameter("env_par",env_par.x,env_par.y,env_par.z))
                }
            }
        }
    case .Ground:
        // ground_general (OSS-audit informe 109): valores por defecto del propio .shader
        tex:=proc(cache:^OSS_Cache,assets:^host.Assets,name,key,def:string) -> base.Asset_Id {
            t:=material_key(cache,name,[]string{key})
            if t=="" || t=="default" {t=def}
            return texture_id(cache,assets,t)
        }
        ta:=tex(cache,assets,name,"DIFFR_A","white")
        tb:=tex(cache,assets,name,"DIFFR_B","white")
        tm:=tex(cache,assets,name,"MASKS_tex","white")
        tg:=tex(cache,assets,name,"MASKS_grid_tex","white")
        tta:=tex(cache,assets,name,"tint_map_A","white")
        ttb:=tex(cache,assets,name,"tint_map_B","white")
        if ta!={} && tb!={} && tm!={} && tg!={} && tta!={} && ttb!={} && base.text_set(info.program[:],"OSS_Ground") {
            append(&params,render.procedural_parameter_texture("color_a",ta))
            append(&params,render.procedural_parameter_texture("color_b",tb))
            append(&params,render.procedural_parameter_texture("masks",tm))
            append(&params,render.procedural_parameter_texture("grid",tg))
            append(&params,render.procedural_parameter_texture("tint_a",tta))
            append(&params,render.procedural_parameter_texture("tint_b",ttb))
            F :: struct {p,k:string,d:f32}
            for f in ([]F{
                {"a_scale","diffr_a_scale_XY",1},{"b_scale","diffr_b_scale_XY",1},
                {"m_scale","MASKS_scale_XY",1},
                {"blend_channel","MASKS_blend_channel",0},{"grid_channel","MASKS_grid_channel",3},
                {"hardness","blend_hardness",10},{"grid_opac","grid_opac",0.5},
                {"tint_mode","tint_align_mode",0},{"tint_offset_x","tint_map_offset_X",0},{"tint_offset_y","tint_map_offset_Y",0},
                {"tint_size","tint_map_size_XY",18},
                {"mesh_uv_a","use_mesh_uvs_A",0},{"mesh_uv_b","use_mesh_uvs_B",0},{"mesh_uv_masks","MASKS_use_mesh_uvs",0},
            }) {append(&params,render.procedural_parameter(f.p,key_f32(cache,name,f.k,f.d)))}
            append(&params,render.procedural_parameter("roughness",info.roughness))
            // los desplazamientos (MASKS, A, B) en vectores: el programa no pasa de 32 campos
            append(&params,render.procedural_parameter("m_offset",key_f32(cache,name,"MASKS_offset_X",0),key_f32(cache,name,"MASKS_offset_Y",0)))
            append(&params,render.procedural_parameter("a_offset",key_f32(cache,name,"diffr_a_offset_X",0),key_f32(cache,name,"diffr_a_offset_Y",0)))
            append(&params,render.procedural_parameter("b_offset",key_f32(cache,name,"diffr_b_offset_X",0),key_f32(cache,name,"diffr_b_offset_Y",0)))
            append(&params,render.procedural_parameter("rotation",key_f32(cache,name,"tint_map_rotation",0)))
            append(&params,render.procedural_parameter("baked",baked ? 1 : 0))
            append(&params,render.procedural_parameter("exposure",expo))
            light_parameters(&params,atlas,probe_k>0)
        }
    }
    id,_:=host.assets_material_generate(assets,info,params[:])
    cache.mat_ids[strings.clone(mkey)]=id
    return id
}

BLEND2 :: true
// blended2: la altura de la capa sale de MASKS_tex (canal masks_channel), como en el DXIL; false: la alfa de la capa
// B (que en el juego es su rugosidad)
BLEND2_MASK :: true
// blended2 con metalness_A/B (TECH_Tiles: 1 y 0,84-0,97): difuso * (1 - metal) y un reflejo aproximado (sonda = L0
// del lightmap por BLEND2_METAL_SPEC; shaders/oss_blend2.slang). false: todo difuso (lo anterior)
BLEND2_METAL :: true
BLEND2_METAL_SPEC :: f32(0.25)
// metal de blended2 con la sonda del nivel (oss_probe.odin) en vez de L0 * BLEND2_METAL_SPEC: especular = (F0*A + B) *
// la sonda 0 hacia arriba * min(1, pi * luz / ella), como el DXIL (sin la direccion del reflejo). Las
// baldosas TECH (metal 1 y 0,97) salian blancas: L0 lleva el sol, y en el juego el metal no tiene difuso. false: lo
// anterior
// boot_cycle_warrior (luma de meseta WARP 83, port 166): las baldosas TECH son metal puro (blended2: m = lerp(metalness_A,
// metalness_B, peso), sin mascara; DXIL blended2--2048 %1211) y por la formula del juego reflejan la sonda, que arriba
// ve el cielo abierto (~6500), con min(1, pi * L0 * par) ~1 (L0 1394, centro de la sonda 3806): salen claras. En la
// referencia WARP salen oscuras. Sin resolver (la seleccion de sondas por pixel, el mip por rugosidad o la propia
// captura WARP); no se ajusta a ojo.
// Leido despues en el DXIL (blended2--2048, nombres de la reflexion del propio DXIL), lo que el port aun no hace:
//   * todo el especular depende de light_probe_count (component_viewpoint_c +1128) != 0;
//   * por pixel, las sondas i >= 1 de la celda del cluster con peso max(0, radio/d - 1) * (ajuste por la normal), las
//     tres mayores (> 0,05); cada una aporta solo si el rayo reflejado corta su esfera (centro, radio en
//     light_probes +0/+12); direccion = lerp(impacto - centro, R, rugosidad), mip = (5 - bit) * f(rugosidad, distancia
//     al impacto / radio); especular_i = (F0*A + B) (brdf_ab con N.V) * cubo * min(1, pi * luz * par[textura_i])
//     (probe_average_radiance por sonda, no la de la sonda 0); suma / (resto + suma) + resto * lo mismo con la sonda 0,
//     resto = saturate(1 - suma pesos);
//   * por ultimo, oclusion especular de Lagarde: saturate((N.V + ao)^(2^(-1 - 16 r)) - 1 + ao), ao = lerp(1,
//     ao_texture (t34, en pantalla), ambient_occlusion_factor de cb_shader +152).
// En boot las 7 sondas cubren el nivel (sonda 0 en (6,4, 6,3) con radio 13,8; las demas 8,1) y todas ven el cielo
// arriba (~6500 en verde), asi que ninguno de estos terminos explica por si solo el oscuro de WARP. ao tambien
// multiplica al difuso (%1713), asi que un ao_texture en negro en el modo Very_Performance del arnes apagaria las
// baldosas del todo, y en WARP se ven gris medio: tampoco cierra. Sigue abierto.
BLEND2_METAL_PROBE :: true
ROCK_STRATA :: true // tinte medio de los estratos de rocks_general (material_for)
// rocks_general horneado: el tinte por banda de altura del DXIL en OSS_Baked en vez de la media; false: la media
ROCK_STRATA_HEIGHT :: true
// ground_general_dissolve (TER_GrassDirt_Dissolve de boot_cycle_warrior) con OSS_Ground: las mismas capas tenidas y la
// rejilla, sin el disuelto; false: OSS_Baked con DIFFR_A sin tinte (losas blancas)
GROUND_DISSOLVE :: true

// Atlas de luz del nivel en los programas horneados: per_pixel 0 (color de vertice), 1 (L0 del atlas) o 2 (L0 y el
// termino direccional L1, oss_light.odin), con sus texturas.
light_parameters :: proc(params:^[dynamic]asset.Material_Parameter,atlas:Light_Atlas,probe:=false) {
    mode:=atlas.l0=={} ? (probe ? 0.25 : 0) : (atlas.l1=={} ? 1 : 2) // 0,25: luz de sondas por vertice como raiz
    append(params,render.procedural_parameter("per_pixel",f32(mode)))
    if atlas.l0!={} {append(params,render.procedural_parameter_texture("lightmap",atlas.l0))}
    if atlas.l1!={} {append(params,render.procedural_parameter_texture("lightmap_l1",atlas.l1))}
}

// Programa de superficie que toma la pintura de vertices: blended2 (dos capas) o ground_general (suelo de isla).
Paint_Program :: enum {None,Blend2,Ground}

material_paint_program :: proc(cache:^OSS_Cache,name:string) -> Paint_Program {
    sh:=material_key(cache,name,[]string{"shader"})
    if strings.has_prefix(sh,"blended2") {return .Blend2}
    if sh=="ground_general" || (GROUND_DISSOLVE && sh=="ground_general_dissolve") {return .Ground}
    return .None
}

material_is_blend2 :: proc(cache:^OSS_Cache,name:string) -> bool {return material_paint_program(cache,name)==.Blend2}

// Textura del juego como asset de Mirai (una vez por nombre); {} si no se decodifica.
texture_id :: proc(cache:^OSS_Cache,assets:^host.Assets,tex:string) -> base.Asset_Id {
    if tex=="" {return {}}
    tid,known:=cache.tex_ids[tex]
    if !known {
        px,w,h,srgb:=texture_decode(cache.folder,tex)
        if px!=nil {
            made,ok:=host.assets_texture_generate(assets,px,w,h,srgb,tex)
            if ok {tid=made}
        }
        cache.tex_ids[strings.clone(tex)]=tid
    }
    return tid
}

// Tupla "(a b c ...)" de una clave del material (siguiendo parent): sus tres primeros numeros, o def.
key_vec3 :: proc(cache:^OSS_Cache,name,key:string,def:[3]f32) -> [3]f32 {
    v:=material_key(cache,name,[]string{key})
    if len(v)<2 || v[0]!='(' {return def}
    parts:=strings.fields(strings.trim(v,"()"),context.temp_allocator)
    if len(parts)<3 {return def}
    out:[3]f32
    for i in 0..<3 {
        f,ok:=strconv.parse_f32(parts[i])
        if !ok {return def}
        out[i]=f
    }
    return out
}

// Valor numerico de una clave del material (siguiendo parent), o def.
key_f32 :: proc(cache:^OSS_Cache,name,key:string,def:f32) -> f32 {
    v:=material_key(cache,name,[]string{key})
    if v=="" {return def}
    f,ok:=strconv.parse_f32(v)
    return ok ? f : def
}
