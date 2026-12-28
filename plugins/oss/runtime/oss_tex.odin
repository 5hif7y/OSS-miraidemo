package oss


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
            if len(v)>=2 && v[0]=='"' {v=strings.trim(v,"\"")}
            if k=="parent" {def.parent=v} else {def.keys[k]=v}
        }
        cache.materials[base_name]=def
    }
}

COLOR_KEYS :: [5]string{"DIFFR_tex","DIFFR_A","base_color","color_map","diffuse_texture"}



key_is_number :: proc(v:string) -> bool {
    if v=="" {return false}
    c:=v[0]
    return c=='(' || c=='-' || c=='.' || (c>='0' && c<='9') || v=="true" || v=="false"
}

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
    case 0x102: bpb=8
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

material_for :: proc(cache:^OSS_Cache,assets:^host.Assets,name:string,baked:=false,atlas:=Light_Atlas{},probe_k:=f32(0),env:=[4]f32{},env_par:=[3]f32{}) -> base.Asset_Id {
    mkey:=name
    if baked {mkey=atlas.l0!={} ? fmt.tprintf("%s|baked|%v|%v",name,atlas.l0[1],atlas.l1[1]) : fmt.tprintf("%s|baked",name)}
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
    strata:=ROCK_STRATA && material_key(cache,name,[]string{"shader"})=="rocks_general" && key_f32(cache,name,"VerticalStrata_mode",0)==1
    if strata && !(ROCK_STRATA_HEIGHT && baked) {
        tint:=key_vec3(cache,name,"VerticalTintColor",{1,1,1})
        info.base_color=([3]f32{1,1,1}+tint)*0.5
    }
    if sh:=material_key(cache,name,[]string{"shader"});strings.has_prefix(sh,"crystal") {
        info.alpha_mode=.Blend
        info.opacity=0.25
        info.roughness=0.1
    }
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
BLEND2_MASK :: true
BLEND2_METAL :: true
BLEND2_METAL_SPEC :: f32(0.25)
BLEND2_METAL_PROBE :: true
ROCK_STRATA :: true
ROCK_STRATA_HEIGHT :: true
GROUND_DISSOLVE :: true

light_parameters :: proc(params:^[dynamic]asset.Material_Parameter,atlas:Light_Atlas,probe:=false) {
    mode:=atlas.l0=={} ? (probe ? 0.25 : 0) : (atlas.l1=={} ? 1 : 2)
    append(params,render.procedural_parameter("per_pixel",f32(mode)))
    if atlas.l0!={} {append(params,render.procedural_parameter_texture("lightmap",atlas.l0))}
    if atlas.l1!={} {append(params,render.procedural_parameter_texture("lightmap_l1",atlas.l1))}
}

Paint_Program :: enum {None,Blend2,Ground}

material_paint_program :: proc(cache:^OSS_Cache,name:string) -> Paint_Program {
    sh:=material_key(cache,name,[]string{"shader"})
    if strings.has_prefix(sh,"blended2") {return .Blend2}
    if sh=="ground_general" || (GROUND_DISSOLVE && sh=="ground_general_dissolve") {return .Ground}
    return .None
}

material_is_blend2 :: proc(cache:^OSS_Cache,name:string) -> bool {return material_paint_program(cache,name)==.Blend2}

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

key_f32 :: proc(cache:^OSS_Cache,name,key:string,def:f32) -> f32 {
    v:=material_key(cache,name,[]string{key})
    if v=="" {return def}
    f,ok:=strconv.parse_f32(v)
    return ok ? f : def
}
