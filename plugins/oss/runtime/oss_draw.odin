package oss

// Dibujo de un nivel con las mallas del juego (data-pc/<nombre>.compressed_mesh, formato de los informes 53,
// 54 y 62 de OSS-audit): posiciones (V x 12 B, o 20 con skin), color de vertice (V x 4 B tras el atributo de
// 20 B) y los indices de frente del LOD0. Cada entidad con malla del .entities es una entidad hija con su
// Transform (posicion, orientacion y escala del Undoable_Entity_Data). Sin texturas todavia: color de vertice.
//
// Ejes: el juego es Z arriba; Mirai, Y arriba. (x, y, z) del juego -> (x, z, -y).

import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:core"
import "mirai:host"
import render "mirai:engine/render"
import "core:math"
import mg "mirai:std/geom"
import "mirai:asset"
import mm "mirai:std/math"
import "core:math/linalg"
import "mirai:std/base"
import port "project:plugins/oss/runtime/port"
import fog "plugins:fog/runtime"
import volume "mirai:engine/volume"

Placed :: struct {
    pid:   u32,
    mesh:  string,
    pos:   [3]f32,
    rot:   [4]f32, // x y z w
    scale: [3]f32,
    tint:  [3]f32, // Undoable_Entity_Data.tint_color_a (+0x64): el tinte de la entidad sobre sus mapas en gris
    material: string, // Undoable_Entity_Data.materials[0]: material que sustituye a los de la malla (las nubes
                      // de 3d_intro_heroes son GamePlay_Objects_Sphere_A con "cloud~3d_intro_heroes"; informe 93)
}

to_mirai :: #force_inline proc(v:[3]f32) -> [3]f32 {return {v.x,v.z,-v.y}}

// Las entidades del nivel que llevan malla, con su sitio (sin las del editor ni las invisibles).
level_placements :: proc(cache:^OSS_Cache,name:string) -> [dynamic]Placed {
    out:=make([dynamic]Placed)
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return out}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf:=make([]u8,0x440,context.temp_allocator)
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) {continue}
            cd,has:=cache.defaults[h.classes[cls]]
            if !has {continue}
            for &b in buf {b=0}
            copy(buf[0:0xb0],cd.undo[:])
            copy(buf[0x330:],cd.own)
            clear(&refs)
            if !port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs) {continue}
            mesh:=""
            override:=""
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
                else if l.name=="mesh" && r.vend-r.vstart>8 {
                    n:=int(port.le64(d,r.vstart))
                    if n>0 && r.vstart+8+n<=len(d) {mesh=string(d[r.vstart+8:r.vstart+8+n])}
                } else if l.name=="materials" && r.vend-r.vstart>16 {
                    // [n:u64] y n veces [largo:u64][bytes]; se usa el primero
                    if port.le64(d,r.vstart)>=1 {
                        n:=int(port.le64(d,r.vstart+8))
                        if n>0 && r.vstart+16+n<=len(d) {override=string(d[r.vstart+16:r.vstart+16+n])}
                    }
                }
            }
            if mesh=="" || strings.has_prefix(mesh,"editorUI") {continue}
            flags:=port.le64(buf,0x28)
            if flags&0x1!=0 {continue} // INVISIBLE
            if flags&0x2000000!=0 && flags&0x4000000==0 {continue} // grupo de existencia sin CURRENTLY_EXISTS
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            append(&out,Placed{
                pid=port.le32(d,q),
                mesh=strings.clone(mesh),
                pos={f(buf,0),f(buf,4),f(buf,8)},
                scale={f(buf,0xc),f(buf,0x10),f(buf,0x14)},
                rot={f(buf,0x18),f(buf,0x1c),f(buf,0x20),f(buf,0x24)},
                tint={f(buf,0x64),f(buf,0x68),f(buf,0x6c)},
                material=strings.clone(override),
            })
        }
        break
    }
    return out
}

// Lee y decodifica una malla del juego como malla de Mirai (memoria temporal).
mesh_decode :: proc(folder,name:string) -> (m:mg.Mesh,groups:[]string,ok:bool) {
    m,groups,_,_,ok=mesh_decode_uv1(folder,name)
    return
}

// Igual, y ademas las UV de la iluminacion precalculada: u16 en +8/+10 del atributo, entre 8192 (OSS-audit informe 107).
// paint: el color de 4 B de la malla (el que la pintura de la instancia sustituye), como dato 0..1.
mesh_decode_uv1 :: proc(folder,name:string) -> (m:mg.Mesh,groups:[]string,uv1:[]mg.Vec2,paint:[]mg.Vec4,ok:bool) {
    raw,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-pc/%s.compressed_mesh",folder,name),context.temp_allocator)
    if err!=nil {return}
    h,hok:=port.asset_header(raw)
    if !hok {return}
    out:=make([]u8,int(h.usize),context.temp_allocator)
    b,pok:=port.asset_payload(raw,h,out)
    if !pok {return}
    info,iok:=port.mesh_info(b)
    if !iok || !info.ok {return}
    V:=int(info.vcount)
    s:=info.skinned?20:12
    pos:=make([]mg.Vec3,V,context.temp_allocator)
    col:=make([]mg.Vec4,V,context.temp_allocator)
    uvs:=make([]mg.Vec2,V,context.temp_allocator)
    // atributo de 20 B (OSS-audit formats/compressed_mesh, informe 105): UV0 = dos f32 en +0/+4; +8 son dos u16
    // (no es una coordenada: 0 o valores absurdos como f32), +12 normal 10:10:10:2, +16 tangente. Antes se leia
    // +4/+8 (lectura del informe 49 sobre una malla con huesos y desfasada): la textura salia estirada en un eje.
    at:=56+s*V
    uv1=make([]mg.Vec2,V,context.temp_allocator)
    for i in 0..<V {
        o:=at+20*i
        uvs[i]={transmute(f32)port.le32(b,o),transmute(f32)port.le32(b,o+4)}
        uv1[i]={f32(port.le16(b,o+8))/8192,f32(port.le16(b,o+10))/8192}
    }
    nrm:=make([]mg.Vec3,V,context.temp_allocator)
    ca:=56+(s+20)*V
    for i in 0..<V {
        o:=56+s*i
        p:=[3]f32{transmute(f32)port.le32(b,o),transmute(f32)port.le32(b,o+4),transmute(f32)port.le32(b,o+8)}
        pos[i]=to_mirai(p)
        c:=ca+4*i
        col[i]={f32(b[c])/255,f32(b[c+1])/255,f32(b[c+2])/255,1}
    }
    // indices de frente del LOD0 (la mitad de la region: la otra mitad es la misma con el sentido invertido)
    T:=info.index_count/2
    if T<=0 {T=info.index_count}
    idx:=make([]u32,T,context.temp_allocator)
    for k in 0..<T {
        idx[k]=info.index_width==2?u32(port.le16(b,info.index_at+2*k)):port.le32(b,info.index_at+4*k)
    }
    // El cambio de ejes (x,y,z)->(x,z,-y) es una rotacion: no invierte el sentido de los triangulos, y los del
    // juego ya tienen el sentido que Mirai dibuja de frente. Antes se intercambiaban dos vertices y las caras que
    // miran a la camara quedaban descartadas (vista de normales, informe 92). La normal se calcula con el orden
    // del juego: (c-a) x (b-a).
    for k:=0;k+2<T;k+=3 {
        a,bb,c:=pos[idx[k]],pos[idx[k+1]],pos[idx[k+2]]
        n:=linalg.cross(c-a,bb-a)
        nrm[idx[k]]+=n;nrm[idx[k+1]]+=n;nrm[idx[k+2]]+=n
    }
    for &n in nrm {l:=linalg.length(n);if l>0 {n/=l} else {n={0,1,0}}}
    // MESH_GAME_NORMALS: las normales del propio atributo del juego (+12) en vez de las de las caras. Las de las caras
    // salian al reves de las del juego en todas las mallas medidas (test normales_juego: TER_TILE_A 12 de 12,
    // ARCH_TECH_Block_1x1M_A 146 de 216, FOL_TROP_Impenetrable_A 2.382 de 4.644) y, promediadas, se tuercen en las
    // aristas vivas: el sol de Mirai daba por detras (follaje negro en dragon_garden) y el termino L1 del lightmap
    // (luz * (1 + 2 dot(L1, N))) salia 0 o el triple por triangulo (bloques ARCH_TECH de boot_cycle_warrior).
    if MESH_GAME_NORMALS {
        for i in 0..<V {
            u:=port.le32(b,at+20*i+12)
            n:=[3]f32{f32(u&1023)/1023*2-1,f32((u>>10)&1023)/1023*2-1,f32((u>>20)&1023)/1023*2-1}
            if l:=linalg.length(n);l>0.5 {nrm[i]=to_mirai(n/l)}
        }
    }
    // grupos del LOD0 (g, count, first en indices) y sus nombres de material tras las tres regiones
    G:=int(info.groups)
    mats:=make([]u32,T/3,context.temp_allocator)
    for g in 0..<G {
        cnt:=int(port.le32(b,info.region_at+12*g+4)); first:=int(port.le32(b,info.region_at+12*g+8))
        for t:=first/3;t<(first+cnt)/3 && t<len(mats);t+=1 {mats[t]=u32(g)}
    }
    groups=make([]string,G,context.temp_allocator)
    o:=56+(s+24)*V
    for _ in 0..<3 {
        next,_,rok:=port.mesh_region_at(b,o,G,info.vcount)
        if !rok {break}
        o=next
    }
    for g in 0..<G {
        if o+2>len(b) {break}
        n:=int(port.le16(b,o))
        if o+2+n>len(b) {break}
        groups[g]=strings.clone(string(b[o+2:o+2+n]),context.temp_allocator)
        o+=2+n
    }
    _=col // el color de vertice del juego no es el albedo (tinte/oclusion por canal): no se pasa
    // Personajes (mallas con huesos): traen dentro todos los objetos que pueden llevar (varita, torque, prisma:
    // grupos prom_*; y Metal_Simple_Gold), dibujados a la vez en la pose de reposo; eso los hacia ver partidos
    // (informe 97). Sin un objeto en la mano no se dibuja ninguno.
    if info.skinned && HIDE_HELD_ITEMS {
        keep:=make([dynamic]u32,0,len(idx),context.temp_allocator)
        kmat:=make([dynamic]u32,0,len(mats),context.temp_allocator)
        for t in 0..<len(mats) {
            g:=int(mats[t])
            if g<len(groups) && (strings.has_prefix(groups[g],"prom_") || groups[g]=="Metal_Simple_Gold") {continue}
            append(&keep,idx[3*t],idx[3*t+1],idx[3*t+2]); append(&kmat,mats[t])
        }
        idx=keep[:]; mats=kmat[:]
    }
    return mg.Mesh{positions=pos,normals=nrm,uvs=uvs,indices=idx,materials=mats},groups,uv1,col,true
}

Visual :: struct {
    entity: core.Entity,
    base:   core.Transform,
    offset: [3]f32, // posicion del objeto menos su casilla, en ejes del juego
    from, to, shown: [3]f32, // animacion del paso: de donde sale, a donde va y donde se ve (ejes de Mirai)
}

// Pasos fijos que dura la animacion de una casilla a la siguiente (a 60 por segundo). El paso de un Guy dura
// 0,16 s / multiplicador (DAT_14080d1a0; OSS-audit informe 112.26) = 9,6 pasos con el multiplicador a 1 (sin leer):
// 10 (antes 9, 0,15 s a ojo). Lo que se mueve mas de una casilla y media (caidas largas, teletransportes) salta sin
// animar. Los sonidos del empujon (+17 pasos) y del aterrizaje (18/35) caen despues de los 0,16 s tambien en el
// original si el bloque empujado dura lo mismo que el paso (su Move_Info.duration, sin leer): no se adelantan.
ANIM_STEPS :: 10

// Recoloca las entidades de los moviles en la casilla que les da la simulacion.
level_sync :: proc(p:^Puzzle,commands:core.Commands,transforms:^core.Table(core.Transform)) {
    for pid,&v in p.visuals {
        c:[3]i32
        if m,ok:=p.sim.movers[pid];ok {c=m.pos} else if l,ok2:=p.sim.lilies[pid];ok2 {c=l.pos} else {continue}
        target:=to_mirai([3]f32{f32(c[0]),f32(c[1]),f32(c[2])}+v.offset)
        if v.shown=={} {v.shown=v.base.position}
        v.from,v.to=v.shown,target
        if linalg.length(target-v.shown)>1.5 {v.from,v.shown=target,target}
    }
    p.anim=0
    level_animate(p,commands,transforms)
}

// Avanza la animacion del paso un paso fijo y escribe donde se ve cada movil.
level_animate :: proc(p:^Puzzle,commands:core.Commands,transforms:^core.Table(core.Transform)) {
    if p.anim>ANIM_STEPS {return}
    t:=f32(p.anim)/ANIM_STEPS
    t=t*t*(3-2*t)
    for _,&v in p.visuals {
        if v.from==v.to && v.shown==v.to {continue}
        v.shown=v.from+(v.to-v.from)*t
        tr:=v.base
        tr.position=v.shown
        if transforms!=nil {if row:=core.edit(transforms,v.entity);row!=nil {row^=tr;continue}}
        core.commands_add(commands,v.entity,tr)
    }
    p.anim+=1
}

USE_GAME_SUN :: true
// normales de vertice del juego (atributo +12) en vez de calcularlas por caras (mesh_decode_uv1); false: por caras
MESH_GAME_NORMALS :: true

Game_Sun :: struct {
    found: bool,
    color: [3]f32,
    brightness: f32,
    units: u8,
    rot:   [4]f32,
}

// El Sun del nivel (sun_color +0x330, sun_brightness_units +0x33c, sun_brightness +0x340, orientacion).
level_sun :: proc(cache:^OSS_Cache,name:string) -> (g:Game_Sun) {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf:=make([]u8,0x440,context.temp_allocator)
        cd:=cache.defaults["Sun"]
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!="Sun" {continue}
            for &b in buf {b=0}
            copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
            }
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            g={true,{f(buf,0x330),f(buf,0x334),f(buf,0x338)},f(buf,0x340),buf[0x33c],{f(buf,0x18),f(buf,0x1c),f(buf,0x20),f(buf,0x24)}}
            return
        }
    }
    return
}

// El buffer (undo + propios, +0x330) de la primera entidad de `class` del nivel, con los valores por defecto de la
// clase debajo (informe 100: Sky.brightness).
level_entity_buf :: proc(cache:^OSS_Cache,name,class:string) -> (buf:[]u8,ok:bool) {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf=make([]u8,0x440,context.temp_allocator)
        cd:=cache.defaults[class]
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!=class {continue}
            for &b in buf {b=0}
            copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
            }
            return buf,true
        }
    }
    return
}

// La camara principal del nivel (Camera_Control con minus_one_if_not_primary +0x370 distinto de -1): mira por su
// +X local con +Z arriba (en 3d_intro_heroes, +X baja 40 grados hacia la isla). Exposicion manual en pasos
// (manual_exposure +0x385, exposure_in_stops +0x388: 13,5 EV en 3d_intro_heroes).
Game_Camera :: struct {
    found: bool,
    pos:   [3]f32,
    rot:   [4]f32,
    manual: bool,
    stops: f32,
    // Camera_Control (informe 99): campo de vision vertical, ortograficidad, ampliacion, planos, por pantalla
    fov_vertical, z_near, z_far, orthoness, fov_expansion: f32,
    margin, up_distance, south_distance, look_at_south_distance: f32,
    position_id, look_at_id: u32,
}

level_camera :: proc(cache:^OSS_Cache,name:string) -> (g:Game_Camera) {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf:=make([]u8,0x440,context.temp_allocator)
        cd:=cache.defaults["Camera_Control"]
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!="Camera_Control" {continue}
            for &b in buf {b=0}
            copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
            }
            if i64(port.le64(buf,0x370))==-1 {continue}
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            g={true,{f(buf,0),f(buf,4),f(buf,8)},{f(buf,0x18),f(buf,0x1c),f(buf,0x20),f(buf,0x24)},buf[0x385]!=0,f(buf,0x388),
               f(buf,0x340),f(buf,0x344),f(buf,0x348),f(buf,0x378),f(buf,0x37c),
               f(buf,0x35c),f(buf,0x360),f(buf,0x364),f(buf,0x368),port.le32(buf,0x34c),port.le32(buf,0x350)}
            return
        }
    }
    return
}

// La camara del juego como Transform de Mirai: su +X es el -Z de la camara de Mirai y su +Z el +Y.
camera_transform :: proc(g:Game_Camera) -> core.Transform {
    gq:=quaternion128(0)
    gq.x,gq.y,gq.z,gq.w=g.rot[0],g.rot[1],g.rot[2],g.rot[3]
    F:=linalg.normalize(to_mirai(linalg.quaternion128_mul_vector3(gq,[3]f32{1,0,0})))
    U:=linalg.normalize(to_mirai(linalg.quaternion128_mul_vector3(gq,[3]f32{0,0,1})))
    R:=linalg.normalize(linalg.cross(F,U))
    m:=matrix[3,3]f32{R.x,U.x,-F.x, R.y,U.y,-F.y, R.z,U.z,-F.z}
    rq:=linalg.quaternion_from_matrix3_f32(m)
    r:=mm.Quat{}
    r.x,r.y,r.z,r.w=rq.x,rq.y,rq.z,rq.w
    return core.Transform{position=to_mirai(g.pos),rotation=r,scale={1,1,1}}
}

// Exposicion manual de la camara del juego (exposure_in_stops) como Exposure de Mirai: EV100 = stops, con
// apertura 1 e ISO 100 el obturador es 2^-stops.
camera_exposure :: proc(g:Game_Camera) -> render.Exposure {
    e:=render.EXPOSURE_DEFAULT
    if !g.manual {return e}
    e.mode=.Manual
    e.aperture=1
    e.iso=100
    e.shutter=math.pow(2,-(g.stops+EXPOSURE_OFFSET))
    return e
}
// Paso de exposicion que separa los stops del juego del EV100 de Mirai (informe 99: con el sol de 110000 lux de
// 3d_intro_vanilla y EV 13 la imagen salia quemada frente al cuadro del original)
LEVEL_SKY :: true
LEVEL_SKY_SCALE :: f32(1)
EXPOSURE_OFFSET :: f32(0) // informe 100 §100.7: el juego usa exposure_in_stops como EV100 exacto

// Material del mar del nivel: el de la primera Ocean_Map (materials[0], p. ej. Ocean_Basic-child~gem_transport) y su
// tinte (tint_color_a, +0x64; el agua del juego lo toma con blend_with_entity_color).
level_ocean :: proc(cache:^OSS_Cache,name:string) -> (material:string,tint:[3]f32,found:bool) {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf:=make([]u8,0x440,context.temp_allocator)
        cd:=cache.defaults["Ocean_Map"]
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!="Ocean_Map" {continue}
            copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
                else if l.name=="materials" && r.vend-r.vstart>16 && port.le64(d,r.vstart)>=1 {
                    n:=int(port.le64(d,r.vstart+8))
                    if n>0 && r.vstart+16+n<=len(d) {material=strings.clone(string(d[r.vstart+16:r.vstart+16+n]),context.temp_allocator)}
                }
            }
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            return material,{f(buf,0x64),f(buf,0x68),f(buf,0x6c)},true
        }
    }
    return
}

// Agua (informe 95): cada Ocean_Map es una rejilla de bytes (0 tierra, 1 agua quieta, 1+4*dir rio). Se dibuja una
// lamina por casilla de agua, WATER_LEVEL por debajo del centro de la casilla, con un material azul liso
// semitransparente: el shader de agua del juego no esta portado.
WATER_LEVEL :: f32(0.35)

level_water :: proc(cache:^OSS_Cache,assets:^host.Assets,commands:core.Commands,p:^Puzzle,order:i32) -> int {
    if p.model==nil || len(p.model.oceans)==0 {return 0}
    pos:=make([dynamic]mg.Vec3,context.temp_allocator)
    nrm:=make([dynamic]mg.Vec3,context.temp_allocator)
    uvs:=make([dynamic]mg.Vec2,context.temp_allocator)
    uv1:=make([dynamic]mg.Vec2,context.temp_allocator) // casilla del mundo, para el ruido de la espuma
    idx:=make([dynamic]u32,context.temp_allocator)
    for o in p.model.oceans {
        for j in 0..<o.sy {
            for i in 0..<o.sx {
                if o.vals[i+j*o.sx]==0 {continue}
                x,y:=f32(o.ox+i),f32(o.oy+j)
                z:=f32(o.oz)-WATER_LEVEL
                b:=u32(len(pos))
                for c in ([4][2]f32{{-0.5,-0.5},{0.5,-0.5},{0.5,0.5},{-0.5,0.5}}) {
                    append(&pos,to_mirai({x+c[0],y+c[1],z}))
                    append(&nrm,mg.Vec3{0,1,0})
                    append(&uvs,mg.Vec2{c[0]+0.5,c[1]+0.5})
                    append(&uv1,mg.Vec2{x,y})
                }
                // sentido que Mirai dibuja de frente visto desde arriba (+Y)
                append(&idx,b,b+2,b+1,b,b+3,b+2)
            }
        }
    }
    if len(idx)==0 {return 0}
    // mar abierto (WATER_OPEN): el agua del juego sigue hasta el horizonte (rejillas de 200 m del ocean_D); sin esto,
    // fuera de las casillas de Ocean_Map se veia el cielo. Cuatro laminas alrededor del rectangulo de las rejillas,
    // sin vetas (uv0 en el centro de una casilla).
    if WATER_OPEN {
        lo:=[2]f32{1e9,1e9};hi:=[2]f32{-1e9,-1e9};zs:=f32(1e9)
        for o in p.model.oceans {
            lo={min(lo.x,f32(o.ox)-0.5),min(lo.y,f32(o.oy)-0.5)}
            hi={max(hi.x,f32(o.ox+o.sx)-0.5),max(hi.y,f32(o.oy+o.sy)-0.5)}
            zs=min(zs,f32(o.oz)-WATER_LEVEL)
        }
        M:=f32(WATER_OPEN_SIZE)
        rects:=[4][4]f32{{lo.x-M,lo.y-M,hi.x+M,lo.y},{lo.x-M,hi.y,hi.x+M,hi.y+M},{lo.x-M,lo.y,lo.x,hi.y},{hi.x,lo.y,hi.x+M,hi.y}}
        for r in rects {
            b:=u32(len(pos))
            for c in ([4][2]f32{{r[0],r[1]},{r[2],r[1]},{r[2],r[3]},{r[0],r[3]}}) {
                append(&pos,to_mirai({c[0],c[1],zs}))
                append(&nrm,mg.Vec3{0,1,0})
                append(&uvs,mg.Vec2{0.5,0.5})
                append(&uv1,mg.Vec2{c[0],c[1]})
            }
            append(&idx,b,b+2,b+1,b,b+3,b+2)
        }
    }
    info:=asset.MATERIAL_DEFAULTS
    // casi negra y poco especular: el sol del nivel es bajo y fuerte, y una lamina clara salia en franjas blancas
    // (zonas al sol) y negras (sombras largas de las islas) en mirror_4 y gem_transport (informe 97)
    // referencias WARP (informe 100): en gem_transport, fix_exploit y dragon_garden el mar del juego es claro,
    // refleja el cielo y deja ver el fondo; vuelve a ser translucido (Blend ve el cielo) y azul
    info.base_color={0.01,0.1,0.2}
    info.roughness=0.15
    info.specular_factor=0.5
    info.opacity=0.7
    // opaca (informe 97): con .Blend Mirai la dibuja como vidrio que ve el fondo del cielo, y salia celeste clara
    // fuera cual fuera su color; opaca y oscura queda como el mar del juego
    info.alpha_mode=WATER_BLEND ? .Blend : .Opaque
    // vetas: la espuma de la rejilla en los bordes de las casillas (shaders/oss_water.slang, informe 111)
    wparams:[dynamic]asset.Material_Parameter
    wparams.allocator=context.temp_allocator
    // El color del agua del juego (ocean_D, DXIL ocean_D--100352): lo de debajo se ve y se funde con la profundidad
    // (depth_fade_start/_distance/_exponent) hacia depth_color * depth_nits, y encima va el reflejo del cielo con
    // Fresnel (fresnel_bias + (1 - fresnel_bias) (1 - cos)^fresnel_pow). Lo hace OSS_Water (shaders/oss_water.slang)
    // como lamina translucida (Blend) sin luz de Mirai: la profundidad sale de ctx.scene_depth, lo opaco de detras.
    // Nits por LIGHT_EXPOSURE como lo horneado; cielo del nivel (Sky.brightness) teñido de azul (WATER_SKY_TINT) y
    // tinte de la Ocean_Map (blend_with_entity_color). Con WATER_GAME_COLOR false, la lamina azul translucida de antes.
    // (dfc7331 la ponia opaca con la emision en el material: en dragon_garden, con depth_nits 0, tapaba todo el
    // suelo sumergido de oscuro. El programa no recibia sus parametros porque le faltaba `//! use blend`.)
    game:=false
    deep_nits,sky_nits:[3]f32
    fresnel:=[3]f32{0.1,1.5,1}
    fade:=[3]f32{0,2,3.5}
    if WATER_GAME_COLOR {
        materials_index(cache)
        if mat,tint,found:=level_ocean(cache,p.name);found && mat!="" {
            sky:=f32(0)
            if b,ok:=level_entity_buf(cache,p.name,"Sky");ok {sky=transmute(f32)port.le32(b,0x334)}
            deep_nits=key_vec3(cache,mat,"depth_color",{0.100724,0.161277,0.233419})*key_f32(cache,mat,"depth_nits",0)*LIGHT_EXPOSURE*WATER_DEEP_SCALE
            sky_nits=WATER_SKY_TINT*sky*LIGHT_EXPOSURE*WATER_SKY_SCALE
            if WATER_OCEAN_D {
                // como ocean_D: depth_color * depth_nits sin escala; reflejo = la sonda 0 del nivel en la direccion
                // del reflejo de la vista central de la camara sobre la lamina (el juego suma el reflejo plano de la
                // escena y la sonda en el reflejo de cada pixel; aqui una direccion por nivel)
                deep_nits=key_vec3(cache,mat,"depth_color",{0.100724,0.161277,0.233419})*key_f32(cache,mat,"depth_nits",0)*LIGHT_EXPOSURE
                lp:Level_Probes
                if level_probes_load(cache,p.name,&lp) {
                    r:=[3]f32{0.7,0,0.7}
                    if gc:=level_camera(cache,p.name);gc.found {
                        q:=quaternion128(0)
                        q.x,q.y,q.z,q.w=gc.rot[0],gc.rot[1],gc.rot[2],gc.rot[3]
                        fw:=linalg.quaternion128_mul_vector3(q,[3]f32{1,0,0})
                        r={fw.x,fw.y,abs(fw.z)}
                    }
                    sky_nits=probe_cube(&lp,0,linalg.normalize0(r))*LIGHT_EXPOSURE
                    level_probes_free(&lp)
                }
            }
            if tint!={} && tint!={1,1,1} {deep_nits*=tint;sky_nits*=tint}
            fresnel={key_f32(cache,mat,"fresnel_bias",0.1),key_f32(cache,mat,"fresnel_pow",1.5),WATER_OCEAN_D ? 2 : 1}
            fade={key_f32(cache,mat,"depth_fade_start",0),key_f32(cache,mat,"depth_fade_distance",2),key_f32(cache,mat,"depth_fade_exponent",3.5)}
            game=true
            info.base_color={0,0,0}
            info.specular_factor=0
            info.opacity=1
            info.alpha_mode=.Blend
        }
    }
    if (WATER_FOAM || game) && base.text_set(info.program[:],"OSS_Water") {
        append(&wparams,render.procedural_parameter("color",info.base_color[0],info.base_color[1],info.base_color[2]))
        append(&wparams,render.procedural_parameter("opacity",info.opacity))
        append(&wparams,render.procedural_parameter("roughness",info.roughness))
        append(&wparams,render.procedural_parameter("specular",info.specular_factor))
        if !WATER_FOAM {append(&wparams,render.procedural_parameter("foam_opacity",0))}
        if game {
            append(&wparams,render.procedural_parameter("emission",deep_nits[0],deep_nits[1],deep_nits[2]))
            append(&wparams,render.procedural_parameter("sky",sky_nits[0],sky_nits[1],sky_nits[2]))
            append(&wparams,render.procedural_parameter("fresnel",fresnel[0],fresnel[1],fresnel[2]))
            append(&wparams,render.procedural_parameter("fade",fade[0],fade[1],fade[2]))
            // espuma: un poco del cielo (las vetas del juego son claras pero no blancas)
            fg:=WATER_FOAM_GLOW*LIGHT_EXPOSURE*WATER_SKY_SCALE
            if b,ok:=level_entity_buf(cache,p.name,"Sky");ok {fg*=transmute(f32)port.le32(b,0x334)}
            append(&wparams,render.procedural_parameter("foam_glow",fg))
        }
    }
    mat,_:=host.assets_material_generate(assets,info,wparams[:])
    slots:=[]base.Asset_Id{mat}
    m:=mg.Mesh{positions=pos[:],normals=nrm[:],uvs=uvs[:],indices=idx[:]}
    id,ok:=host.assets_mesh_generate(assets,m,slots,uv1[:],host.Mesh_Generate_Options{no_lods=true})
    if !ok {return 0}
    child:=core.commands_create(commands)
    core.commands_add(commands,child,core.Transient{})
    core.commands_add(commands,child,core.Parent{entity=p.entity,order=order})
    core.commands_add(commands,child,core.Transform{rotation=transmute(mm.Quat)[4]f32{0,0,0,1},scale={1,1,1}})
    core.commands_add(commands,child,render.Mesh_Renderer{mesh=id,shape=.None,shadows=false})
    append(&p.children,child)
    // Medio oscuro bajo el mar (informe 97): sin el, el agua opaca salia crema con el sol del nivel. El volumen
    // abarca todo lo que queda bajo un plano un poco por encima de la lamina, asi que el agua y lo que baja de
    // las islas quedan oscuros como el mar del juego.
    if !SEA_FOG {return 1}
    sea:=f32(1e9)
    for o in p.model.oceans {sea=min(sea,f32(o.oz)-WATER_LEVEL)}
    deep:=core.commands_create(commands)
    core.commands_add(commands,deep,core.Transient{})
    core.commands_add(commands,deep,core.Parent{entity=p.entity,order=order})
    core.commands_add(commands,deep,core.Transform{position=to_mirai({0,0,sea+SEA_FOG_OVER}),rotation=transmute(mm.Quat)[4]f32{0,0,0,1},scale={1,1,1}})
    core.commands_add(commands,deep,volume.plane())
    fv:=fog.FOG_VOLUME_DEFAULT
    fv.density=SEA_FOG_DENSITY
    fv.color={0,0,0} // todo absorbido: lo que dispersa sale claro con el sol del nivel
    fv.variable=false
    core.commands_add(commands,deep,fv)
    append(&p.children,deep)
    return 2
}
WATER_GAME_COLOR :: true // color del mar del juego (depth_color/depth_nits/fresnel_bias del material de la Ocean_Map)
// Mezcla del DXIL de ocean_D (ocean_D--2048, pixel; shaders/oss_water.slang con fresnel.z 2): F = saturate((1 - cos)^
// fresnel_pow + fresnel_bias); debajo = lerp(lo de detras, depth_color * depth_nits, 1 - (1 - t)^exponent) con t por la
// longitud del rayo dentro del agua; k = 0,5653 (1 - F); salida = reflejo (1 - k) + debajo * k. Reflejo: la sonda 0.
// false: la mezcla anterior (Fresnel con (1 - bias), profundidad vertical, WATER_DEEP_SCALE y el cielo teñido a ojo).
// Medido (luma WARP | anterior | ocean_D): dragon_garden 89 | 68 | 59, fix_exploit 134 | 143 | 147, gem_transport
// 95 | 82 | 108, mirror_4 128 | 120 | 78. El tono se acerca (fix_exploit y mirror_4 azules, gem_transport gris azulado)
// pero mirror_4 sale oscuro: falta el resto de la superficie del agua (la sonda en el reflejo de cada pixel con su BRDF,
// el sol especular) y el reflejo plano de la escena (arboles en gem_transport); dragon_garden, ademas, su niebla de
// altura rosa (apagada). Apagado hasta tener esos terminos: no se compensa con escalas.
// mirror_4 y dragon_garden tienen depth_nits 0 (hondo negro): todo su brillo en el original sale del reflejo (el plano
// de la escena por F, %2211) y de la superficie (%5883); fix_exploit 8058 y gem_transport 8383. Lo que falta para
// encender: el reflejo plano del cielo/escena (aqui la sonda 0 en una direccion) y el resto de la superficie (sonda en
// el reflejo por pixel con F0 de dielectrico y el sol especular). Medidas de 1,5 s (antes de la meseta).
WATER_OCEAN_D :: false
WATER_SKY_TINT :: [3]f32{0.55,0.75,1.0} // color del cielo que refleja el agua (el cielo del juego es azul; sin medir)
WATER_FOAM_GLOW :: f32(0.12)  // vetas: nits = esto * Sky.brightness
WATER_OPEN :: true
// escalas medidas contra WARP (luma del agua en gem_transport, mirror_4, fix_exploit, dragon_garden): con
// Sky.brightness tal cual como radiancia del cielo el reflejo salia lechoso y las vetas blancas
WATER_DEEP_SCALE :: f32(0.5)
WATER_SKY_SCALE :: f32(0.25) // reflejo del cielo y vetas
WATER_OPEN_SIZE :: 300 // m de mar alrededor de las rejillas de Ocean_Map
SEA_FOG_DENSITY :: f32(0.6)
SEA_FOG :: false // el mar negro no es el del juego (informe 100)
SEA_FOG_OVER :: f32(0.02)
WATER_BLEND :: true // sin WATER_GAME_COLOR: la lamina translucida
WATER_FOAM :: true // vetas de espuma en los bordes de las casillas (informe 111)
HIDE_HELD_ITEMS :: true
// sin las mallas Shape_Plane: en fix_exploit es la superficie del mar (100 m, material del nivel), que el juego
// pinta con su shader de agua y Mirai como una banda blanca; el mar lo pone level_water (informe 100)
PRUEBA_SIN_PLANOS :: false

// Paredes del nivel (informe 99): el juego dibuja cada casilla de Wall_Set con mallas de baldosa (wall_set.jai,
// malla procedural); en Mirai no se dibujaban y las plataformas quedaban sin suelo. Aqui, una cara superior por
// casilla de pared sin pared encima y una cara lateral por vecino libre, con dos materiales lisos (suelo y roca).
WALL_TOP_COLOR :: [3]f32{0.12,0.13,0.09} // con EV100 exacto (informe 100) el suelo liso salia quemado
WALL_SIDE_COLOR :: [3]f32{0.08,0.08,0.075}
DRAW_WALLS :: true
WALL_SUN_NORMALISE :: true
WALL_SUN_REF :: f32(13.4)

wrap_offsets :: proc(p:^Puzzle) -> [][3]f32 {
    if !DRAW_WRAP || p.model==nil || !p.model.wrap || p.model.gnx<=0 || p.model.gny<=0 {return nil}
    out:=make([dynamic][3]f32,context.temp_allocator)
    for j in -1..=1 {for i in -1..=1 {if i!=0 || j!=0 {append(&out,[3]f32{f32(i*int(p.model.gnx)),f32(j*int(p.model.gny)),0})}}}
    return out[:]
}
DRAW_WRAP :: true

// Caras de pared tapadas por mallas colocadas (boot_cycle_warrior: casi todas las casillas de pared tienen encima su
// baldosa TECH o su bloque de piedra). Las mallas del juego ocupan la casilla de pared (x,y,z) entre z y z+1: los
// ARCH_TECH_Block_* van de z a z+1 y el suelo (ISLE_Core_F, Glow_Line, Laser_Base, los personajes) esta en z+1
// (cajas de las mallas sobre las casillas de pared de boot_cycle_warrior, sonda de esta sesion); estas caras lisas, en cambio, van de z-0,5 a z+0,5.
// Una cara se omite si alguna malla fija corta su segmento de prueba: arriba, vertical de z+1+WALL_COVER_OUT a
// z+0,5-WALL_COVER_IN (cubre los dos convenios); de lado, horizontal a la altura z+0,25, de WALL_COVER_OUT por fuera
// a WALL_COVER_IN por dentro. false: todas las caras, como antes.
WALL_SKIP_COVERED :: true
WALL_COVER_OUT :: f32(0.5) // a ojo
WALL_COVER_IN :: f32(0.3) // a ojo
WALL_COVER_MAX_CELLS :: 1024 // triangulos mas anchos que esto en casillas no cuentan (ISLE_Core_F trae quads de ~10x10)

Wall_Face :: struct {cell:port.Cell, dir:i32} // dir 0 arriba, 1..4 los vecinos de WALL_DIRS
WALL_DIRS :: [4]port.Cell{{1,0,0},{-1,0,0},{0,1,0},{0,-1,0}}

// segmento a-b contra el triangulo (Moller-Trumbore)
seg_tri :: proc(a,b:[3]f32,t:[3][3]f32) -> bool {
    d:=b-a
    e1:=t[1]-t[0]; e2:=t[2]-t[0]
    h:=linalg.cross(d,e2); det:=linalg.dot(e1,h)
    if abs(det)<1e-9 {return false}
    f:=1/det; s:=a-t[0]
    u:=f*linalg.dot(s,h)
    if u<0 || u>1 {return false}
    q:=linalg.cross(s,e1)
    v:=f*linalg.dot(d,q)
    if v<0 || u+v>1 {return false}
    w:=f*linalg.dot(e2,q)
    return w>=0 && w<=1
}

// Caras de pared tapadas por las mallas fijas del nivel (sin moviles ni nenufares, que se mueven).
wall_covered :: proc(cache:^OSS_Cache,p:^Puzzle,places:[]Placed) -> (out:map[Wall_Face]bool) {
    out=make(map[Wall_Face]bool,context.temp_allocator)
    if !WALL_SKIP_COVERED || p.model==nil || len(p.model.walls)==0 {return}
    tris:=make([dynamic][3][3]f32,context.temp_allocator)
    bins:=make(map[[2]i32][dynamic]i32,context.temp_allocator)
    for pl in places {
        if PRUEBA_SIN_PLANOS && strings.has_prefix(pl.mesh,"Shape_Plane") {continue}
        if strings.has_prefix(pl.material,"cloud") {continue}
        if _,mv:=p.sim.movers[pl.pid];mv {continue}
        if _,ly:=p.sim.lilies[pl.pid];ly {continue}
        m,_,ok:=mesh_decode(cache.folder,pl.mesh)
        if !ok {continue}
        q:=quaternion128(0)
        q.x,q.y,q.z,q.w=pl.rot[0],pl.rot[2],-pl.rot[1],pl.rot[3]
        sc:=[3]f32{pl.scale[0],pl.scale[2],pl.scale[1]}
        if sc=={} {sc={1,1,1}}
        base_m:=to_mirai(pl.pos)
        for k:=0;k+2<len(m.indices);k+=3 {
            t:[3][3]f32
            for j in 0..<3 {
                v:=m.positions[m.indices[k+j]]
                w:=base_m+linalg.quaternion128_mul_vector3(q,sc*[3]f32{v.x,v.y,v.z})
                t[j]={w.x,-w.z,w.y} // de vuelta a ejes del juego
            }
            lo:=linalg.min(linalg.min(t[0],t[1]),t[2]); hi:=linalg.max(linalg.max(t[0],t[1]),t[2])
            x0,x1:=i32(math.floor(lo.x+0.5)),i32(math.floor(hi.x+0.5))
            y0,y1:=i32(math.floor(lo.y+0.5)),i32(math.floor(hi.y+0.5))
            if (x1-x0+1)*(y1-y0+1)>WALL_COVER_MAX_CELLS {continue}
            ti:=i32(len(tris)); append(&tris,t)
            for y in y0..=y1 {for x in x0..=x1 {
                bk:=[2]i32{x,y}
                if bk not_in bins {bins[bk]=make([dynamic]i32,context.temp_allocator)}
                append(&bins[bk],ti)
            }}
        }
    }
    hit :: proc(tris:[][3][3]f32,bins:^map[[2]i32][dynamic]i32,a,b:[3]f32,cx,cy:i32) -> bool {
        // el segmento cabe en la casilla (cx,cy) y su vecina: mira las dos
        for bk in ([2][2]i32{{cx,cy},{i32(math.floor((a.x+b.x)*0.5+0.5)),i32(math.floor((a.y+b.y)*0.5+0.5))}}) {
            if list,has:=bins[bk];has {for ti in list {if seg_tri(a,b,tris[ti]) {return true}}}
        }
        return false
    }
    // desfase minimo para no caer justo en las aristas de baldosas alineadas con la rejilla
    j:=[3]f32{0.0137,0.0071,0}
    for c in p.model.walls {
        x,y,z:=f32(c[0]),f32(c[1]),f32(c[2])
        if (c+port.Cell{0,0,1}) not_in p.model.walls {
            ctr:=[3]f32{x,y,z}+j
            if hit(tris[:],&bins,ctr+{0,0,1+WALL_COVER_OUT},ctr+{0,0,0.5-WALL_COVER_IN},c[0],c[1]) {out[{c,0}]=true}
        }
        for d,di in WALL_DIRS {
            if (c+d) in p.model.walls {continue}
            n:=[3]f32{f32(d[0]),f32(d[1]),0}
            ctr:=[3]f32{x,y,z+0.25}+n*0.5+j
            if hit(tris[:],&bins,ctr+n*WALL_COVER_OUT,ctr-n*WALL_COVER_IN,c[0],c[1]) {out[{c,i32(di+1)}]=true}
        }
    }
    return
}

level_walls :: proc(assets:^host.Assets,commands:core.Commands,p:^Puzzle,order:i32,offset:=[3]f32{},k:=f32(1),covered:map[Wall_Face]bool=nil) -> int {
    if !DRAW_WALLS || p.model==nil || len(p.model.walls)==0 {return 0}
    pos:=make([dynamic]mg.Vec3,context.temp_allocator)
    nrm:=make([dynamic]mg.Vec3,context.temp_allocator)
    uvs:=make([dynamic]mg.Vec2,context.temp_allocator)
    idx:=make([dynamic]u32,context.temp_allocator)
    mats:=make([dynamic]u32,context.temp_allocator)
    quad :: proc(pos:^[dynamic]mg.Vec3,nrm:^[dynamic]mg.Vec3,uvs:^[dynamic]mg.Vec2,idx:^[dynamic]u32,mats:^[dynamic]u32,c:[4][3]f32,n:[3]f32,mat:u32) {
        b:=u32(len(pos))
        for v,i in c {
            append(pos,to_mirai(v)); append(nrm,to_mirai(n))
            append(uvs,mg.Vec2{f32(i&1),f32(i>>1)})
        }
        // las dos caras: el sentido de cada lado no importa
        append(idx,b,b+1,b+2,b,b+2,b+3,b,b+2,b+1,b,b+3,b+2)
        for _ in 0..<4 {append(mats,mat)}
    }
    for c in p.model.walls {
        x,y,z:=f32(c[0]),f32(c[1]),f32(c[2])
        if (c+port.Cell{0,0,1}) not_in p.model.walls && !covered[{c,0}] {
            t:=z+0.5
            quad(&pos,&nrm,&uvs,&idx,&mats,{{x-0.5,y-0.5,t},{x+0.5,y-0.5,t},{x+0.5,y+0.5,t},{x-0.5,y+0.5,t}},{0,0,1},0)
        }
        for d,di in WALL_DIRS {
            if (c+d) in p.model.walls || covered[{c,i32(di+1)}] {continue}
            fx,fy:=f32(d[0])*0.5,f32(d[1])*0.5
            ax,ay:=f32(d[1])*0.5,-f32(d[0])*0.5 // eje a lo largo de la cara
            quad(&pos,&nrm,&uvs,&idx,&mats,{{x+fx-ax,y+fy-ay,z-0.5},{x+fx+ax,y+fy+ay,z-0.5},{x+fx+ax,y+fy+ay,z+0.5},{x+fx-ax,y+fy-ay,z+0.5}},{f32(d[0]),f32(d[1]),0},1)
        }
    }
    if len(idx)==0 {return 0}
    // un material por triangulo
    tm:=make([]u32,len(idx)/3,context.temp_allocator)
    for t in 0..<len(tm) {tm[t]=mats[idx[3*t]]}
    top:=asset.MATERIAL_DEFAULTS; top.base_color=WALL_TOP_COLOR*k; top.roughness=0.9; top.two_sided=true
    side:=asset.MATERIAL_DEFAULTS; side.base_color=WALL_SIDE_COLOR*k; side.roughness=0.95; side.two_sided=true
    mt,_:=host.assets_material_generate(assets,top)
    ms,_:=host.assets_material_generate(assets,side)
    slots:=[]base.Asset_Id{mt,ms}
    m:=mg.Mesh{positions=pos[:],normals=nrm[:],uvs=uvs[:],indices=idx[:],materials=tm}
    id,ok:=host.assets_mesh_generate(assets,m,slots,nil,host.Mesh_Generate_Options{no_lods=true})
    if !ok {return 0}
    child:=core.commands_create(commands)
    core.commands_add(commands,child,core.Transient{})
    core.commands_add(commands,child,core.Parent{entity=p.entity,order=order})
    core.commands_add(commands,child,core.Transform{position=to_mirai(offset),rotation=transmute(mm.Quat)[4]f32{0,0,0,1},scale={1,1,1}})
    core.commands_add(commands,child,render.Mesh_Renderer{mesh=id,shape=.None,shadows=offset=={}})
    append(&p.children,child)
    return 1
}

// La colocacion muestra algun material con programa propio de pintura (blended2 o ground_general).
mesh_has_blend2 :: proc(cache:^OSS_Cache,pl:Placed) -> bool {
    if pl.material!="" {return material_paint_program(cache,pl.material)!=.None}
    _,groups,ok:=mesh_decode(cache.folder,pl.mesh)
    if !ok {return false}
    for g in groups {if material_paint_program(cache,g)!=.None {return true}}
    return false
}

// Genera las mallas que el nivel usa (una vez por nombre) y una entidad hija por objeto colocado.
level_draw :: proc(cache:^OSS_Cache,assets:^host.Assets,commands:core.Commands,p:^Puzzle) -> (drawn:int) {
    places:=level_placements(cache,p.name)
    defer {for pl in places {delete(pl.mesh);delete(pl.material)};delete(places)}
    // iluminacion precalculada del nivel (oss_light.odin): cada objeto con lightmap lleva su propia malla horneada
    light:Level_Light
    has_light:=LIGHT_BAKE && level_light_load(cache.folder,p.name,&light)
    defer if has_light {level_light_free(&light)}
    // pintura por instancia (.all_paint_data): la de blended2 y ground_general
    paint_data:Level_Paint
    has_paint:=BLEND2 && level_paint_load(cache.folder,p.name,&paint_data)
    defer if has_paint {level_paint_free(&paint_data)}
    // luz por pixel: el atlas del nivel (una vez por nivel; {} si no cabe: se vuelve a la luz por vertice)
    atlas:Light_Atlas
    if has_light && LIGHT_PER_PIXEL && light_pack(&light) {atlas=light_atlas(cache,assets,p.name,&light)}
    // sondas de luz del nivel (oss_probe.odin) para lo fijo sin lightmap; probe_k: escala de su color de vertice
    probes:Level_Probes
    has_probes:=PROBE_LIGHT && level_probes_load(cache,p.name,&probes)
    defer if has_probes {level_probes_free(&probes)}
    probe_k:=has_probes ? probe_scale(&probes) : 0
    env:[4]f32
    env_par:[3]f32
    if has_probes && BLEND2_METAL_PROBE {e:=probe_env(&probes,camera_reflect(cache,p.name));env={e.x,e.y,e.z,1};env_par=probe_par(&probes)}
    blend_memo:=make(map[string]bool,context.temp_allocator)
    for pl in places {
        if PRUEBA_SIN_PLANOS && strings.has_prefix(pl.mesh,"Shape_Plane") {continue}
        key:=pl.material=="" ? pl.mesh : fmt.tprintf("%s|%s",pl.mesh,pl.material)
        id,known:=cache.meshes[key]
        rec,lit:=light.records[pl.pid]
        lit=lit && has_light
        // sin lightmap, fijo y con materiales que reciben luz horneada: la de las sondas por vertice
        probe:=false
        if has_probes && !lit && !(pl.pid in p.sim.movers) && !(pl.pid in p.sim.lilies) {
            if pl.material!="" {probe=probe_material_ok(cache,pl.material)}
            else if _,gs,gok:=mesh_decode(cache.folder,pl.mesh);gok && len(gs)>0 {
                probe=true
                for g in gs {if !probe_material_ok(cache,g) {probe=false}}
            }
        }
        blend,seen:=blend_memo[key]
        if !seen {blend=BLEND2 && mesh_has_blend2(cache,pl);blend_memo[key]=blend}
        // malla propia de la colocacion (luz o pintura suyas): una vez por nivel y pid
        own:=fmt.tprintf("%s#%d",p.name,pl.pid)
        ground:=u32(0)
        if lit || blend || probe {
            if oid,has:=cache.meshes[own];has {id=oid;known=true;ground=cache.ground[own]}
        }
        if (lit || blend || probe) && !(own in cache.meshes) {
            m,groups,uv1,meshpaint,ok:=mesh_decode_uv1(cache.folder,pl.mesh)
            if ok && len(uv1)==len(m.positions) {
                per_pixel:=lit && atlas.l0!={}
                uv1s:[]mg.Vec2
                if per_pixel {uv1s=light_atlas_uvs(&light,pl.pid,uv1)}
                else if lit {m.colors=light_colors(&light,rec,uv1)}
                else if probe {m.colors=probe_colors(&probes,m,pl,probe_k)}
                vlit:=(lit && !per_pixel) || probe // luz por vertice en m.colors
                if blend {
                    // programas de pintura: rgb = pintura de la instancia (o la de la malla); w = luz horneada por
                    // vertice (luminancia) sin atlas, 1 con el. Los vertices de grupos con material normal guardan la
                    // luz por vertice como color (sin atlas) o blanco.
                    paint:=has_paint ? paint_colors(&paint_data,pl.pid,len(m.positions)) : nil
                    if paint==nil {paint=meshpaint}
                    prog:=make([]bool,len(groups),context.temp_allocator)
                    for g,i in groups {
                        name:=pl.material!="" ? pl.material : g
                        k:=material_paint_program(cache,name)
                        prog[i]=k!=.None
                        if k==.Ground && i<32 {ground|=1<<u32(i)}
                    }
                    vprog:=make([]bool,len(m.positions),context.temp_allocator)
                    for t in 0..<len(m.indices)/3 {
                        gi:=t<len(m.materials) ? int(m.materials[t]) : 0
                        if gi<len(prog) && prog[gi] {for j in 0..<3 {vprog[m.indices[3*t+j]]=true}}
                    }
                    cs:=make([]mg.Vec4,len(paint),context.temp_allocator)
                    for c,i in paint {
                        if !vprog[i] {cs[i]=vlit ? m.colors[i] : mg.Vec4{1,1,1,1};continue}
                        l:=f32(1)
                        if vlit {
                            lc:=m.colors[i]
                            if probe {lc*=lc} // raiz de la luz de las sondas (oss_probe.odin): luminancia de la luz
                            l=0.2126*lc.x+0.7152*lc.y+0.0722*lc.z
                            if probe {l=math.sqrt(l)}
                        }
                        cs[i]={c.x,c.y,c.z,l}
                    }
                    m.colors=cs
                }
                slots:=make([]base.Asset_Id,len(groups),context.temp_allocator)
                for g,i in groups {slots[i]=material_for(cache,assets,pl.material!="" ? pl.material : g,lit || probe,per_pixel ? atlas : {},probe ? probe_k : 0,env,env_par)}
                if bid,bok:=host.assets_mesh_generate(assets,m,slots,uv1s,host.Mesh_Generate_Options{no_lods=true});bok {
                    id=bid;known=true
                    cache.meshes[strings.clone(own)]=id
                    if ground!=0 {cache.ground[strings.clone(own)]=ground}
                }
            }
        }
        if !known {
            m,groups,ok:=mesh_decode(cache.folder,pl.mesh)
            if ok {
                slots:=make([]base.Asset_Id,len(groups),context.temp_allocator)
                for g,i in groups {slots[i]=material_for(cache,assets,pl.material!="" ? pl.material : g)}
                id,ok=host.assets_mesh_generate(assets,m,slots,nil,host.Mesh_Generate_Options{no_lods=true})
                if !ok {id={}}
            }
            cache.meshes[strings.clone(key)]=id
        }
        if id=={} {continue}
        child:=core.commands_create(commands)
        core.commands_add(commands,child,core.Transient{})
        core.commands_add(commands,child,core.Parent{entity=p.entity,order=i32(drawn)})
        r:=mm.Quat{}
        r.x,r.y,r.z,r.w=pl.rot[0],pl.rot[2],-pl.rot[1],pl.rot[3]
        sc:=[3]f32{pl.scale[0],pl.scale[2],pl.scale[1]}
        if sc=={} {sc={1,1,1}}
        tr:=core.Transform{position=to_mirai(pl.pos),rotation=r,scale=sc}
        core.commands_add(commands,child,tr)
        // los moviles del puzle se recolocan despues de cada orden: se guarda su entidad y su desfase
        // (la malla puede no estar centrada en la casilla)
        _,mover:=p.sim.movers[pl.pid]
        _,lily:=p.sim.lilies[pl.pid]
        if mover || lily {
            cell:=[3]f32{}
            if mover {c:=p.sim.movers[pl.pid].pos;cell={f32(c[0]),f32(c[1]),f32(c[2])}}
            else {c:=p.sim.lilies[pl.pid].pos;cell={f32(c[0]),f32(c[1]),f32(c[2])}}
            p.visuals[pl.pid]=Visual{entity=child,base=tr,offset=pl.pos-cell}
            // heroe del personaje: su malla lleva el nombre (wizard, thief...), que es el de sus eventos de sonido
            // char_<heroe>_anim_* (oss_sound.odin)
            if mover && p.sim.movers[pl.pid].class=="Guy" && !(pl.pid in p.heroes) {p.heroes[pl.pid]=strings.clone(pl.mesh)}
        }
        // las nubes (material cloud~<nivel>) no dan sombra: en mirror_4 su sombra oscurecia media isla
        // (informe 97)
        core.commands_add(commands,child,render.Mesh_Renderer{mesh=id,shape=.None,shadows=!strings.has_prefix(pl.material,"cloud")})
        // tinte por entidad (los materiales del juego tiñen sus mapas en gris con tint_color_a)
        if pl.tint!={} && pl.tint!={1,1,1} {
            values:=render.MATERIAL_VALUES_DEFAULT
            values.color={pl.tint[0],pl.tint[1],pl.tint[2],1}
            core.commands_add(commands,child,values)
        }
        append(&p.children,child)
        drawn+=1
        // nivel que da la vuelta (Settings.grid.wrapping): el juego lo dibuja repetido alrededor, como un mosaico
        // (boot_cycle_warrior en la referencia WARP, informe 100). Copias de lo fijo en las 8 posiciones vecinas.
        if !mover && !lily {
            for off in wrap_offsets(p) {
                cp:=core.commands_create(commands)
                core.commands_add(commands,cp,core.Transient{})
                core.commands_add(commands,cp,core.Parent{entity=p.entity,order=i32(drawn)})
                ct:=tr; ct.position+=to_mirai(off)
                core.commands_add(commands,cp,ct)
                core.commands_add(commands,cp,render.Mesh_Renderer{mesh=id,shape=.None,shadows=false})
                tinted:=pl.tint!={} && pl.tint!={1,1,1}
                if tinted || ground!=0 {
                    values:=render.MATERIAL_VALUES_DEFAULT
                    if tinted {values.color={pl.tint[0],pl.tint[1],pl.tint[2],1}}
                    // OSS_Ground saca su rejilla de la posicion en el mundo: la copia resta su desplazamiento para
                    // verse igual que el original (shaders/oss_ground.slang, parametro wrap)
                    for sl in 0..<u32(32) {
                        if ground&(1<<sl)!=0 {render.material_value(&values,"wrap",[4]f32{off.x,off.y,0,0},int(sl))}
                    }
                    core.commands_add(commands,cp,values)
                }
                append(&p.children,cp)
                drawn+=1
            }
        }
    }
    drawn+=level_water(cache,assets,commands,p,i32(drawn))
    // caras lisas de pared iluminadas por el sol de Mirai: el color se ajusto en 3d_intro_vanilla (sol / 2^stops =
    // 13,4); con mas sol por paso (boot_cycle_warrior 25,4) salian quemadas. WALL_SUN_NORMALISE: color *
    // min(1, WALL_SUN_REF / (sol / 2^stops)); false: el color tal cual
    wall_k:=f32(1)
    if WALL_SUN_NORMALISE {
        if gs,gc:=level_sun(cache,p.name),level_camera(cache,p.name);gs.found && gc.found && gc.manual && gs.brightness>0 {
            wall_k=min(1,WALL_SUN_REF/(gs.brightness/math.pow(2,gc.stops)))
        }
    }
    covered:=wall_covered(cache,p,places[:])
    when ODIN_DEBUG {fmt.eprintfln("[walls] %s caras tapadas %d",p.name,len(covered))}
    drawn+=level_walls(assets,commands,p,i32(drawn),{},wall_k,covered)
    for off in wrap_offsets(p) {drawn+=level_walls(assets,commands,p,i32(drawn),off,wall_k,covered)}
    // el sol del nivel como un Sun de Mirai, hijo del nivel (la escena no lleva sol propio)
    // (la luz «desde abajo» del informe 91 eran las caras invertidas; informe 92)
    if gs:=level_sun(cache,p.name);gs.found && USE_GAME_SUN {
        sun:=core.commands_create(commands)
        core.commands_add(commands,sun,core.Transient{})
        core.commands_add(commands,sun,core.Parent{entity=p.entity,order=i32(drawn)})
        // La luz del juego va por el -Z local de su Sun (en 3d_intro_heroes baja 48 grados); la de Mirai va por el
        // -Z de su entidad. Se gira (0,0,-1) de Mirai hasta esa direccion pasada a ejes de Mirai (informe 92).
        gq:=quaternion128(0)
        gq.x,gq.y,gq.z,gq.w=gs.rot[0],gs.rot[1],gs.rot[2],gs.rot[3]
        light:=to_mirai(linalg.quaternion128_mul_vector3(gq,[3]f32{0,0,-1}))
        rq:=linalg.quaternion_between_two_vector3_f32([3]f32{0,0,-1},linalg.normalize(light))
        r:=mm.Quat{}
        r.x,r.y,r.z,r.w=rq.x,rq.y,rq.z,rq.w
        core.commands_add(commands,sun,core.Transform{position={},rotation=r,scale={1,1,1}})
        sv:=render.SUN_DEFAULT
        sv.color=gs.color
        // Sun.sun_brightness_units (+0x33c, Illuminance_Units) es LUX en todos los niveles mirados: one_of_each
        // tiene 0,047 lx y su camara compensa con exposicion manual de -1 paso (camera_exposure, informe 94)
        sv.illuminance=gs.brightness
        if sv.illuminance<=0 {sv.illuminance=20000}
        core.commands_add(commands,sun,sv)
        append(&p.children,sun)
    }
    // el cielo del nivel (Sky.brightness, en nits) como Sky de Mirai: la luz ambiente que el juego completa con su
    // iluminacion precalculada (informe 100 §100.7)
    if b,ok:=level_entity_buf(cache,p.name,"Sky");ok && LEVEL_SKY {
        nits:=transmute(f32)port.le32(b,0x334)
        if nits>0 {
            sky:=core.commands_create(commands)
            core.commands_add(commands,sky,core.Transient{})
            core.commands_add(commands,sky,core.Parent{entity=p.entity,order=i32(drawn)})
            core.commands_add(commands,sky,core.Transform{rotation=transmute(mm.Quat)[4]f32{0,0,0,1},scale={1,1,1}})
            sk:=render.SKY_DEFAULT
            sk.luminance={nits,nits,nits}*LEVEL_SKY_SCALE
            core.commands_add(commands,sky,sk)
            append(&p.children,sky)
        }
    }
    // la niebla del nivel (entidad Fog y Fog_Volume del juego): level_fog
    drawn+=level_fog(cache,commands,p,i32(drawn))
    _=base.text_get
    return
}

// Niebla del nivel. El juego tiene niebla volumetrica (shaders volumetric_fog_*): una entidad Fog por nivel y
// volumenes Fog_Volume. Miembros: OSS-audit reports/artifacts/entity_classes_members.txt (Fog, clase 21;
// Fog_Volume, clase 25; Marker_Properties en jai_types.txt). Formula del shader volumetric_fog_lighting_update
// (DXIL de shaders.package, cbuffer vox_params): en cada punto, con d la distancia a lo largo de la vista desde
// la camara (su z como mucho depth_fog_max_camera_z) y z la altura del juego,
//   extincion = depth_fog_density * saturate((depth_fma.x + d) * depth_fma.y)
//             + height_fog_density * (1 - saturate((height_fma.x + z) * height_fma.y))
//   dispersion = extincion * height_fog_albedo (rgb), fase isotropa 1/(4 pi).
// Las fma las arma el .exe; leerlas como depth_fma = (-start_distance, 1/(max_at_distance - start_distance)) y
// height_fma = (-start_height, 1/(end_height - start_height)) es hipotesis (no se ha leido en el .exe).
// En Mirai: un Fog_Volume (plugin fog) de caja que abarca el nivel y la camara, con start_distance del juego y la
// densidad uniforme que da la misma extincion acumulada hasta el centro del nivel (la rampa lineal media:
// depth_fog_density * (D - start) / (2 (max_at - start)), D = distancia camara-centro del nivel); la parte de altura,
// otra caja con height_fog_density hasta la mitad de su rampa. Color (lo que dispersa) = height_fog_albedo *
// height_fog_albedo_scale. Los Fog_Volume del juego van como cajas que se suman (Zone .Add): extincion, albedo *
// albedo_scale, emissive * emissive_lux / (4 pi) como glow (nits; la conversion es hipotesis) y box_extents de sus
// Marker_Properties como semiejes (hipotesis).
LEVEL_FOG :: true          // la entidad Fog del nivel (profundidad y altura); false: sin niebla del nivel (lo anterior)
LEVEL_FOG_HEIGHT :: false  // la parte de altura de la Fog (caja hasta la mitad de su rampa); false: solo la de profundidad
// Velo de mirror_4 con LEVEL_FOG_HEIGHT (luma WARP 128, sin altura 120): con la escala del albedo 137,5, sin ella 136,0:
// no es la escala (vale 5 en mirror_4). Su niebla de altura es fina (densidad 0,0064 de z 0 a 3,33: espesor optico
// ~0,01 hasta las islas), asi que el velo es luz dispersada de mas: el juego escala el sol dentro de la niebla
// (vox_params.main_directional_source_scattering_intensity, +220; singlescatter_amount y multiscatter_amount, +336/+340)
// y aqui no. Sin leer en el .exe: sigue apagada. Repeticion (dragon_garden, luma por cuadro): sin niebla de altura dos
// grabaciones suben igual y se quedan en 64,1 hacia el cuadro 40 (la niebla de profundidad converge despacio pero
// igual); con ella, a 64 cuadros una se queda en 85,7 y la otra sube a 92,9 y baja hacia 88: la caja de niebla de
// altura (zone .Add) no se repite entre corridas en Mirai. Medir siempre en la meseta (48 cuadros, 6 s a 8 por
// segundo); las grabaciones de 1,5 s quedaban a medio converger.
// height_fog_albedo_scale (+0x368) multiplica el albedo de la niebla (el shader solo recibe height_fog_albedo: el producto
// lo haria el .exe; sin leer). false: albedo sin escala
LEVEL_FOG_ALBEDO_SCALE :: true
// Medido (luma sRGB media del cuadro, 960x540; WARP | sin niebla | profundidad | profundidad y altura): dragon_garden
// 82,3 | 47,8 | 52,5 | 67,0 (la neblina rosa del original es sobre todo la de altura: densidad 0,159, albedo
// (1, 0,56, 0,68)); mirror_4 128,8 | 147,3 | 148,4 | 162,3 (con la de altura, 0,0064, sale un velo lechoso que el
// original no tiene: la extincion acumulada es ~0,02 y no deberia verse; sin explicar). Por eso queda en false.
// LEVEL_FOG_VOLUMES en true: 3d_intro_vanilla 216 y gem_transport 146 (frente a 104 y 96): demasiado.
LEVEL_FOG_VOLUMES :: false // los Fog_Volume del nivel; false: sin ellos (lo anterior)
LEVEL_FOG_REACH :: f32(200) // semieje de la caja de la niebla del nivel (m; a ojo: cubre camara y fondo)

level_fog :: proc(cache:^OSS_Cache,commands:core.Commands,p:^Puzzle,order:i32) -> int {
    n:=0
    f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
    add :: proc(commands:core.Commands,p:^Puzzle,order:i32,pos:[3]f32,rot:mm.Quat,half:[3]f32,fv:fog.Fog_Volume) {
        e:=core.commands_create(commands)
        core.commands_add(commands,e,core.Transient{})
        core.commands_add(commands,e,core.Parent{entity=p.entity,order=order})
        core.commands_add(commands,e,core.Transform{position=pos,rotation=rot,scale={1,1,1}})
        core.commands_add(commands,e,volume.box(half))
        core.commands_add(commands,e,fv)
        append(&p.children,e)
    }
    ident:=transmute(mm.Quat)[4]f32{0,0,0,1}
    if LEVEL_FOG && p.model!=nil {
        if b,ok:=level_entity_buf(cache,p.name,"Fog");ok {
            dd,ds,dm:=f(b,0x330),f(b,0x33c),f(b,0x340)
            hd,hs,he:=f(b,0x348),f(b,0x354),f(b,0x358)
            albedo:=[3]f32{f(b,0x35c),f(b,0x360),f(b,0x364)}*(LEVEL_FOG_ALBEDO_SCALE ? f(b,0x368) : 1)
            m:=p.model
            centre:=[3]f32{f32(m.gx0)+f32(m.gnx)*0.5,f32(m.gy0)+f32(m.gny)*0.5,f32(m.gz0)}
            D:=f32(30)
            if gc:=level_camera(cache,p.name);gc.found {
                cp:=gc.pos
                cp.z=min(cp.z,f(b,0x344)) // depth_fog_max_camera_z
                D=linalg.length(centre-cp)
            }
            if dd>0 && dm>ds {
                fv:=fog.FOG_VOLUME_DEFAULT
                fv.density=dd*max(D-ds,0)/(2*(dm-ds))
                fv.color=albedo
                fv.anisotropy=0
                fv.variable=false
                fv.start_distance=ds
                fv.zone.blend=0
                if fv.density>0 {add(commands,p,order,to_mirai(centre),ident,{LEVEL_FOG_REACH,LEVEL_FOG_REACH,LEVEL_FOG_REACH},fv);n+=1}
            }
            if LEVEL_FOG_HEIGHT && hd>0 && he>hs {
                top:=(hs+he)*0.5
                fv:=fog.FOG_VOLUME_DEFAULT
                fv.density=hd
                fv.color=albedo
                fv.anisotropy=0
                fv.variable=false
                fv.zone.blend=0
                fv.zone.mode=.Add
                c:=centre
                c.z=top-LEVEL_FOG_REACH*0.5
                add(commands,p,order,to_mirai(c),ident,{LEVEL_FOG_REACH,LEVEL_FOG_REACH*0.5,LEVEL_FOG_REACH},fv)
                n+=1
            }
        }
    }
    if LEVEL_FOG_VOLUMES {
        for e in cache.pkg.entries {
            if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",p.name)) {continue}
            d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
            h,herr:=port.entities_header(d,context.temp_allocator)
            if herr!="" {break}
            refs:[dynamic]port.Field_Ref
            defer delete(refs)
            fst:port.Fields_Stats
            buf:=make([]u8,0x440,context.temp_allocator)
            cd:=cache.defaults["Fog_Volume"]
            q:=h.records
            for q+10<=len(d) {
                nq:=q+10+int(port.le32(d,q+6))
                defer q=nq
                cls:=int(port.le16(d,q+4))
                if cls>=len(h.classes) || h.classes[cls]!="Fog_Volume" {continue}
                for &x in buf {x=0}
                copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
                clear(&refs)
                port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
                for r in refs {
                    l:=r.leaf
                    if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
                }
                if port.le64(buf,0x28)&0x1!=0 {continue} // INVISIBLE
                ext:=f(buf,0x348)
                if ext<=0 {continue}
                sc:=[3]f32{f(buf,0xc),f(buf,0x10),f(buf,0x14)}
                be:=[3]f32{f(buf,0x364),f(buf,0x368),f(buf,0x36c)}*sc
                fv:=fog.FOG_VOLUME_DEFAULT
                fv.density=ext
                fv.color=[3]f32{f(buf,0x338),f(buf,0x33c),f(buf,0x340)}*f(buf,0x344)
                fv.glow=[3]f32{f(buf,0x34c),f(buf,0x350),f(buf,0x354)}*f(buf,0x358)/(4*math.PI)
                fv.anisotropy=clamp(f(buf,0x35c),-0.95,0.95)
                fv.variable=false
                fv.zone.blend=0
                fv.zone.mode=.Add
                fv.zone.priority=1
                r:=mm.Quat{}
                r.x,r.y,r.z,r.w=f(buf,0x18),f(buf,0x20),-f(buf,0x1c),f(buf,0x24)
                add(commands,p,order,to_mirai({f(buf,0),f(buf,4),f(buf,8)}),r,{be.x,be.z,be.y},fv)
                n+=1
            }
            break
        }
    }
    return n
}

// Normales de vertice del juego (atributo de 20 B, +12: 10:10:10:2 unorm, n = v/1023*2-1; OSS-audit informe 105,
// tools/formatos/attr_nt.py), en ejes de Mirai; nil si la malla no se lee.
mesh_game_normals :: proc(folder,name:string) -> []mg.Vec3 {
    raw,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-pc/%s.compressed_mesh",folder,name),context.temp_allocator)
    if err!=nil {return nil}
    h,hok:=port.asset_header(raw)
    if !hok {return nil}
    out:=make([]u8,int(h.usize),context.temp_allocator)
    b,pok:=port.asset_payload(raw,h,out)
    if !pok {return nil}
    info,iok:=port.mesh_info(b)
    if !iok || !info.ok {return nil}
    V:=int(info.vcount)
    s:=info.skinned?20:12
    at:=56+s*V
    nrm:=make([]mg.Vec3,V,context.temp_allocator)
    for i in 0..<V {
        u:=port.le32(b,at+20*i+12)
        n:=[3]f32{f32(u&1023)/1023*2-1,f32((u>>10)&1023)/1023*2-1,f32((u>>20)&1023)/1023*2-1}
        l:=linalg.length(n)
        nrm[i]=l>0 ? to_mirai(n/l) : mg.Vec3{0,1,0}
    }
    return nrm
}
