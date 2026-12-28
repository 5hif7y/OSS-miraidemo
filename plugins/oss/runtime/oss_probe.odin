package oss

// Sondas de luz del juego para lo que no tiene lightmap (data-pc/<nivel>_<...>-probe_array.texture y las entidades
// Light_Probe del nivel).
//
// Lo que hace el juego (DXIL de basic--100352, etapa de pixel, funcion ambient_and_sun; desensamblado con
// dxc -dumpbin): si el objeto no tiene lightmap (bit de Entity_Params +28), la luz ambiente sale de las sondas:
//   * por cada sonda i >= 1 de la celda: d = |P_i - x|, f = max(0, radius_i / d - 1), c = saturate(0,5 dot(N, (P_i - x)/d)
//     + 0,5), peso_i = f * (1 + (c - 1) * saturate(1 - f) * normal_weight_i) * group_fade_t_i; se quedan las tres de
//     mas peso (get_three_greatest_light_probe_weights);
//   * ambiente = sum(peso_i * cubo(texture_index_i, N, mip 5)) / (resto + sum peso_i) + resto * cubo(sonda 0, N, mip 5),
//     resto = saturate(1 - sum peso_i): la sonda 0 es la de todo el nivel;
//   * sin sondas (light_probe_count 0): ambiente = sol * dot(dir_sol, Z) / (4 pi);
//   * despues el sol directo (Lambert albedo/pi con GGX, sombra y transmitancia de la atmosfera) se suma encima.
// La luz ambiente multiplica al albedo igual que la L0 del lightmap (misma rama, %1240 = albedo * luz): esta en las
// mismas unidades, y aqui va por el mismo camino que lo horneado por vertice (OSS_Baked, OSS_Blend2, OSS_Ground con
// per_pixel 0): color de vertice = luz / k, exposicion del material = LIGHT_EXPOSURE * k.
//
// Textura de sondas (cabecera de .texture: ancho +0x0C, sondas +0x10, mips +0x12 (6), formato 0x104 = BC6H):
// un cubo por sonda, rebanada = sonda * 6 + cara (+X, -X, +Y, -Y, +Z, -Z, orden de D3D), 6 mips por cara (128 -> 4;
// +0x12 es el numero de mips, no las caras) guardados por mip (todas las caras del mip 0, despues las del 1...: ver
// probe_mip_major), filas de bloques alineadas a 256 B y cada subrecurso a 512 B (d3d12_footprint de
// OSS-audit tools/asset_tool.py): el mip de 4x4 ocupa 512 B por cara (256 de datos y 256 de relleno). Cierre: 4 sondas x 6 caras x 24.576 B =
// 589.824 B = el payload de dragon_garden; 7 x 6 x 24.576 = 1.032.192 = boot_cycle_warrior; 5 = 3d_intro_vanilla.
//
// Hipotesis (no leidas en el .exe): rebanada de una Light_Probe = su orden entre las Light_Probe del nivel (su
// array_index +0x350 vale 0 en el fichero en todas); la sonda 0 (la de todo el nivel) es la primera (en dragon_garden y
// boot_cycle_warrior, la de mas radio: 12,2 y 13,8 frente a 3,6 y 8,1); normal_weight = PROBE_NORMAL_WEIGHT,
// group_fade_t = 1. Sondas por celda del cluster: aqui todas las del nivel.

import "core:fmt"
import "core:os"
import "core:math"
import "core:math/linalg"
import "core:strings"
import mg "mirai:std/geom"
import port "project:plugins/oss/runtime/port"

// luz de las sondas para los objetos fijos sin lightmap; false: Mirai los ilumina con su sol y su cielo (lo anterior)
PROBE_LIGHT :: true
// sumar el sol directo del juego (Lambert, sin sombra) a la luz de las sondas, como ambient_and_sun; false: solo sondas.
// Apagado: sin la sombra del sol, lo sumergido y el follaje salen claros de mas (mirror_4 165 -> 181, dragon 66 -> 78)
PROBE_SUN :: false
// normal_weight de Light_Probe_Data (lo pone el .exe; sin leer): 1
PROBE_NORMAL_WEIGHT :: f32(1)
// orden de la textura de sondas: true, cada mip de todas las caras de todas las sondas seguido (el mip 0 de las 6 x
// sondas caras, despues el 1...); false, cada cara con su cadena de mips (lo anterior). Con true la luz de las sondas
// en los objetos con lightmap da la de su L0 (prueba sondas_frente_lightmap: mediana sonda / L0 1,21 dragon_garden,
// 1,40 boot_cycle_warrior, 1,19 3d_intro_vanilla; con false 4,64, 1,20 y 0,15, y el cielo salia en caras sueltas).
// Variable para las pruebas. Con el paso de 256 B en el mip de 4x4 las caras impares salian a cero (era el relleno de
// 512): con 512 las seis tienen datos y la mediana sonda / L0 es 1,28 dragon_garden, 1,84 boot_cycle_warrior, 1,36
// 3d_intro_vanilla (p10-p90 0,75-3,37, 1,23-2,36, 1,13-7,23).
probe_mip_major := true

Probe :: struct {
    pos:    [3]f32, // ejes del juego
    radius: f32,
    slice:  int,
}

Level_Probes :: struct {
    cubes:  [][6][16][3]f32, // por sonda (rebanada / 6), por cara, el mip de 4x4 texels
    probes: [dynamic]Probe,
    sun:    [3]f32,          // color * brillo del sol del nivel (lux)
    to_sun: [3]f32,          // hacia el sol, ejes del juego
}

level_probes_free :: proc(lp:^Level_Probes) {
    delete(lp.cubes)
    delete(lp.probes)
}

// Nombre del fichero de sondas del nivel: <nivel>_<n>_<n>_<n>_<hex>-probe_array.texture.
@(private="file")
probe_file :: proc(folder,level:string) -> string {
    fh,err:=os.open(fmt.tprintf("%s/data-pc",folder))
    if err!=nil {return ""}
    defer os.close(fh)
    infos,_:=os.read_dir(fh,-1,context.temp_allocator)
    pre:=fmt.tprintf("%s_",level)
    for fi in infos {
        n:=fi.name
        if !strings.has_prefix(n,pre) || !strings.has_suffix(n,"-probe_array.texture") {continue}
        rest:=n[len(pre):len(n)-len("-probe_array.texture")]
        parts:=strings.split(rest,"_",context.temp_allocator)
        if len(parts)!=4 {continue}
        ok:=true
        for p in parts[:3] {for c in p {if c<'0' || c>'9' {ok=false}}}
        if ok {return fmt.tprintf("%s/data-pc/%s",folder,n)}
    }
    return ""
}

level_probes_load :: proc(cache:^OSS_Cache,level:string,lp:^Level_Probes) -> bool {
    path:=probe_file(cache.folder,level)
    if path=="" {return false}
    raw,err:=os.read_entire_file_from_path(path,context.temp_allocator)
    if err!=nil {return false}
    hd,hok:=port.asset_header(raw)
    if !hok {return false}
    out:=make([]u8,int(hd.usize),context.temp_allocator)
    blob,pok:=port.asset_payload(raw,hd,out)
    if !pok {return false}
    w:=int(port.le16(raw,0x0C))
    slices:=int(port.le16(raw,0x10))
    faces:=int(port.le16(raw,0x12)) // en realidad los mips (6 en todas): se comprueba que son los de 128 a 4
    if port.le16(raw,0x14)!=0x104 || faces!=6 || w<4 || slices<=0 {return false}
    // mips por cara: los que cierran el payload (filas de bloques alineadas a 256 B)
    face_size,mip4_off:=0,-1
    for m:=0;(w>>uint(m))>=1;m+=1 {
        s:=max(1,(w>>uint(m))/4)
        if (w>>uint(m))==4 {mip4_off=face_size}
        face_size+=(s*16+255)/256*256*s
        if face_size*6*slices==len(blob) {break}
    }
    if face_size*6*slices!=len(blob) || mip4_off<0 {return false}
    lp.cubes=make([][6][16][3]f32,slices)
    // mip4_size: lo que ocupa una cara en el mip de 4x4 (un bloque por fila, alineado a 256 B)
    mip4_size:=((16+255)/256*256+511)/512*512 // cada subrecurso alineado a 512 B (d3d12_footprint de asset_tool)
    for sl in 0..<slices {
        for f in 0..<6 {
            o:=(sl*6+f)*face_size+mip4_off
            // por mips: cada mip de todas las caras de todas las sondas seguido (mip4_off * 6 * sondas antes)
            if probe_mip_major {o=mip4_off*6*slices+(sl*6+f)*mip4_size}
            blk:[16*3]f32
            port.bcdec_bc6h_float(raw_data(blob[o:]),raw_data(blk[:]),4*3,false)
            for i in 0..<16 {lp.cubes[sl][f][i]={blk[3*i],blk[3*i+1],blk[3*i+2]}}
        }
    }
    // entidades Light_Probe: posicion (+0), radius (+0x33c), array_index (+0x350)
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",level)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {break}
        refs:[dynamic]port.Field_Ref
        defer delete(refs)
        fst:port.Fields_Stats
        buf:=make([]u8,0x440,context.temp_allocator)
        cd:=cache.defaults["Light_Probe"]
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!="Light_Probe" {continue}
            for &b in buf {b=0}
            copy(buf[0:0xb0],cd.undo[:]); copy(buf[0x330:],cd.own)
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
            }
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            // array_index (+0x350) vale 0 en todas (lo pone el juego al cargar): la rebanada es el orden de la entidad
            append(&lp.probes,Probe{{f(buf,0),f(buf,4),f(buf,8)},f(buf,0x33c),len(lp.probes)})
        }
        break
    }
    if gs:=level_sun(cache,level);gs.found && PROBE_SUN {
        b:=gs.brightness>0 ? gs.brightness : 20000
        lp.sun=gs.color*b
        gq:=quaternion128(0)
        gq.x,gq.y,gq.z,gq.w=gs.rot[0],gs.rot[1],gs.rot[2],gs.rot[3]
        lp.to_sun=-linalg.normalize(linalg.quaternion128_mul_vector3(gq,[3]f32{0,0,-1}))
    }
    return true
}

// Cubo de una sonda en la direccion n (ejes del juego, como el sombreador): cara por el eje mayor (convenio de D3D)
// y bilineal en su 4x4.
probe_cube :: proc(lp:^Level_Probes,slice:int,ng:[3]f32) -> [3]f32 {
    if slice<0 || slice>=len(lp.cubes) {return {}}
    // el sombreador muestrea el cubo con (N.x, N.z, N.y) (sampleLevel de light_probe_array con %702, %704, %703):
    // el +Y del cubo es el Z (arriba) del juego
    n:=[3]f32{ng.x,ng.z,ng.y}
    a:=[3]f32{abs(n.x),abs(n.y),abs(n.z)}
    face:int; sc,tc,ma:f32
    if a.x>=a.y && a.x>=a.z {ma=a.x; if n.x>0 {face=0;sc=-n.z;tc=-n.y} else {face=1;sc=n.z;tc=-n.y}}
    else if a.y>=a.z {ma=a.y; if n.y>0 {face=2;sc=n.x;tc=n.z} else {face=3;sc=n.x;tc=-n.z}}
    else {ma=a.z; if n.z>0 {face=4;sc=n.x;tc=-n.y} else {face=5;sc=-n.x;tc=-n.y}}
    if ma<=0 {return {}}
    u:=(sc/ma+1)*0.5*4-0.5; v:=(tc/ma+1)*0.5*4-0.5
    x0:=clamp(int(math.floor(u)),0,3); y0:=clamp(int(math.floor(v)),0,3)
    x1:=min(x0+1,3); y1:=min(y0+1,3)
    fx:=clamp(u-f32(x0),0,1); fy:=clamp(v-f32(y0),0,1)
    t:=&lp.cubes[slice][face]
    top:=linalg.lerp(t[y0*4+x0],t[y0*4+x1],fx)
    bot:=linalg.lerp(t[y1*4+x0],t[y1*4+x1],fx)
    return linalg.lerp(top,bot,fy)
}

// Luz de las sondas en x con normal n (ejes del juego), como ambient_and_sun (ver arriba), mas el sol con PROBE_SUN.
probe_light :: proc(lp:^Level_Probes,x,n:[3]f32) -> [3]f32 {
    W :: struct {w:f32,slice:int}
    best:[3]W
    global:=0
    for p in lp.probes {
        if p.slice==global {continue} // la sonda 0 (la primera) es la de todo el nivel: solo de resto
        dv:=p.pos-x
        d:=linalg.length(dv)
        if d<=1e-4 {continue}
        f:=max(0,p.radius/d-1)
        c:=clamp(0.5*linalg.dot(n,dv/d)+0.5,0,1)
        w:=f*(1+(c-1)*clamp(1-f,0,1)*PROBE_NORMAL_WEIGHT)
        if w<=0 {continue}
        cur:=W{w,p.slice}
        for k in 0..<3 {if cur.w>best[k].w {best[k],cur=cur,best[k]}}
    }
    sum:[3]f32
    ws:=f32(0)
    for b in best {if b.w>0 {sum+=b.w*probe_cube(lp,b.slice,n);ws+=b.w}}
    rest:=clamp(1-ws,0,1)
    out:=sum/(rest+ws)
    if rest>0 {out+=rest*probe_cube(lp,global,n)}
    if PROBE_SUN {out+=lp.sun*max(0,linalg.dot(n,lp.to_sun))/math.PI}
    return out
}

// Color de vertice de un objeto fijo con la luz de las sondas: posicion y normal de cada vertice (malla en ejes de
// Mirai) llevadas al mundo del juego con la colocacion; luz / k (k: el maximo del nivel, para que quepa en 0..1).
probe_colors :: proc(lp:^Level_Probes,m:mg.Mesh,pl:Placed,k:f32) -> []mg.Vec4 {
    out:=make([]mg.Vec4,len(m.positions),context.temp_allocator)
    q:=quaternion128(0)
    q.x,q.y,q.z,q.w=pl.rot[0],pl.rot[1],pl.rot[2],pl.rot[3]
    sc:=pl.scale=={} ? [3]f32{1,1,1} : pl.scale
    game :: proc(v:[3]f32) -> [3]f32 {return {v.x,-v.z,v.y}}
    for p,i in m.positions {
        x:=pl.pos+linalg.quaternion128_mul_vector3(q,game(p)*sc)
        n:=i<len(m.normals) ? linalg.normalize0(linalg.quaternion128_mul_vector3(q,game(m.normals[i])/sc)) : [3]f32{0,0,1}
        // como raiz: el color de vertice es RGBA8 y la luz de las sondas va de decenas a decenas de miles; los
        // programas la elevan al cuadrado (per_pixel 0,25)
        c:=probe_light(lp,x,n)/k
        out[i]={math.sqrt(clamp(c.x,0,1)),math.sqrt(clamp(c.y,0,1)),math.sqrt(clamp(c.z,0,1)),1}
    }
    return out
}

// Lo que refleja el metal: la sonda 0 (la de todo el nivel) en la direccion dir (ejes del juego). El juego la toma por
// pixel en el reflejo de la vista, pesando las tres sondas como la luz ambiente y con el mip (5 - x) * rugosidad
// (DXIL de basic--100352, %1720); aqui una direccion por nivel (el reflejo de la vista central de la camara sobre un
// suelo) y el mip de 4x4 (aproximaciones).
probe_env :: proc(lp:^Level_Probes,dir:[3]f32) -> [3]f32 {
    if len(lp.cubes)==0 {return {}}
    return probe_cube(lp,0,dir)
}

// probe_average_radiance de la sonda 0: el compute compute_probe_average_radiance (DXIL) guarda por sonda
// 1 / max(cubo(direccion (0,0,0), mip 5), 1e-6); el especular del metal se multiplica por min(1, pi * luz * esto).
// Direccion nula: se toma el centro de la cara +X (con x = y = z = 0 la cara es la del eje x positivo, convenio de
// las GPU; sin comprobar). El mip 5 es el de 4x4: el centro, la media de sus cuatro texels centrales.
probe_par :: proc(lp:^Level_Probes) -> [3]f32 {
    if len(lp.cubes)==0 {return {}}
    t:=&lp.cubes[0][0]
    c:=(t[5]+t[6]+t[9]+t[10])*0.25
    return {1/max(c.x,1e-6),1/max(c.y,1e-6),1/max(c.z,1e-6)}
}

// Reflejo de la vista central de la camara del nivel sobre un suelo horizontal (ejes del juego); hacia arriba si no hay.
camera_reflect :: proc(cache:^OSS_Cache,level:string) -> [3]f32 {
    r:=[3]f32{0,0,1}
    if gc:=level_camera(cache,level);gc.found {
        q:=quaternion128(0)
        q.x,q.y,q.z,q.w=gc.rot[0],gc.rot[1],gc.rot[2],gc.rot[3]
        fw:=linalg.quaternion128_mul_vector3(q,[3]f32{1,0,0})
        r=linalg.normalize0([3]f32{fw.x,fw.y,abs(fw.z)})
    }
    return r
}

// Escala del color de vertice de las sondas: el maximo de todos sus texels mas el sol.
probe_scale :: proc(lp:^Level_Probes) -> f32 {
    k:=f32(0)
    for &c in lp.cubes {for &f in c {for t in f {k=max(k,t.x,t.y,t.z)}}}
    k+=max(lp.sun.x,lp.sun.y,lp.sun.z)/math.PI
    return k>0 ? k : 1
}

// Si un objeto se ilumina con las sondas: todos sus materiales son de los que reciben la luz horneada por el mismo
// camino (basic, basic_masked, blended2, rocks_general, ground_general, foliage); no cristal, agua, nubes, aditivos.
probe_material_ok :: proc(cache:^OSS_Cache,name:string) -> bool {
    sh:=material_key(cache,name,[]string{"shader"})
    switch {
    case sh=="basic", sh=="basic_masked", sh=="rocks_general": return true
    case strings.has_prefix(sh,"blended2"), strings.has_prefix(sh,"foliage"): return true
    case sh=="ground_general" || sh=="ground_general_dissolve": return material_paint_program(cache,name)==.Ground
    }
    return false
}
