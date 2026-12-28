// Iluminacion precalculada del juego (data-common/<nivel>.all_lightmap_data).
//
// Formato (OSS-audit informes 107 y 108): u32 3, u32 n y n registros. Registro: pid de la entidad, u32 8, checksum de
// la malla, ancho, alto, u16 formato (BC6), u16 variante; despues los bloques de 4x4 en orden de filas: L0 en BC6H sin
// signo y, en la variante 0x100, tres rebanadas de L1 en BC1 (una por canal R, G, B), en disposicion plana; al final
// 20 B. El sombreador del juego (basic) hace luz_c = max(0, L0_c * (1 + 2*dot(2*L1_c.xyz - 1, N))) con las UV
// segundas de la malla (u16/8192), y no suma luz dinamica a lo horneado: color = albedo * luz.
//
// Por pixel (LIGHT_PER_PIXEL): las L0 de todos los objetos del nivel van a UN atlas RGBA16F (textura escribible de
// Mirai: un solo nivel, sin mips, HDR sin escala) empaquetado por estantes (light_pack), con un texel de borde
// replicado alrededor de cada rectangulo. Cada objeto con lightmap lleva su propia malla con uv1 = UV del atlas
// (su rectangulo + la UV segunda de la malla, metida medio texel hacia dentro: el filtro bilineal no lee al vecino).
// Los materiales horneados (shaders/oss_baked.slang, oss_blend2, oss_ground) muestrean el atlas en uv1 y salen sin la
// luz de Mirai: emision = albedo * L0 * LIGHT_EXPOSURE, que la exposicion de la camara del juego (camera_exposure,
// EV100 exacto) lleva a la imagen. L1 (la parte direccional, LIGHT_L1): un segundo atlas RGBA8 con las tres rebanadas
// BC1 en fila (light_atlas_l1_pixels); el material hace luz_c = max(0, L0_c*(1 + 2*dot(2*L1_c - 1, N))) con la normal
// del mundo del juego: N_juego = (x, -z, y) de la de Mirai (el sombreador basic usa la normal del mundo, Z arriba,
// tras el mapa de normales).
//
// LIGHT_PER_PIXEL = false es el control negativo: el color de cada vertice sacado de su lightmap (light_colors),
// relativo a la mediana del nivel; con vertices grandes salen triangulos negros o quemados.
package oss

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:host"
import "mirai:std/base"
import mg "mirai:std/geom"
import port "project:plugins/oss/runtime/port"

LIGHT_BAKE :: true
// cota del color horneado: lo mas iluminado no pasa de esto (la luz directa la pone Mirai)
LIGHT_MAX :: f32(1.6)
// exposicion de lo horneado, que ya no recibe la luz de Mirai (shaders/oss_baked.slang): emision (nits) = albedo *
// L0 * esto, con L0 tal cual y la exposicion de la camara del juego (EV100 = exposure_in_stops). Ajustada contra las
// referencias WARP (luma sRGB media, captura 960x540): suelo verde (OSS_Ground) de boot_cycle_warrior, caja
// (0,39-0,61 x 0,39-0,58): WARP 144,3; 1 -> 162,7; 0,35 -> 130,2; 0,45 -> 134,7. Las medianas de L0 no van con la
// exposicion de cada nivel (boot 1394 a EV 11,4; 3d_intro 677 a EV 13): normalizar por la mediana no lo arregla.
LIGHT_EXPOSURE :: f32(0.45)
// depuracion: los materiales horneados muestran solo la luz (emision = luz * LIGHT_EXPOSURE, sin albedo); lo que
// sigue con textura no esta horneado
LIGHT_DEBUG :: false
// luz por pixel desde el atlas del nivel; false: por vertice (lo anterior)
LIGHT_PER_PIXEL :: true
// termino direccional L1 (con LIGHT_PER_PIXEL): luz_c = max(0, L0_c * (1 + 2*dot(2*L1_c - 1, N))) como el sombreador
// basic del juego (N: normal del mundo del juego, Z arriba); false: solo L0 (L1 = 0,5, el termino vale 1)
LIGHT_L1 :: true
// true: el atlas va dividido por la mediana de L0 del nivel (como el color de vertice); false: L0 tal cual
LIGHT_NORMALISE :: false
// texels de borde replicado alrededor de cada lightmap en el atlas
LIGHT_PAD :: 1

Light_Record :: struct {
    w, h:    int,
    variant: int,
    texels:  []u8, // desde el primer bloque de L0
}

Level_Light :: struct {
    data:    []u8,
    records: map[u32]Light_Record,
    scale:   f32, // 1 / mediana de la luminancia de L0 del nivel
    median:  f32, // esa mediana (L0 tal cual)
    // atlas (light_pack): rectangulo de cada pid (x, y, ancho, alto, sin el borde) y tamano
    rects:   map[u32][4]int,
    atlas_w, atlas_h: int,
}

level_light_free :: proc(l:^Level_Light) {
    delete(l.data)
    delete(l.records)
    delete(l.rects)
}

// Lee los registros del nivel; false si no hay fichero o no cierra.
level_light_load :: proc(folder,level:string,l:^Level_Light) -> bool {
    data,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-common/%s.all_lightmap_data",folder,level),context.allocator)
    if err!=nil || len(data)<8 {return false}
    l.data=data
    n:=int(port.le32(data,4))
    o:=8
    for _ in 0..<n {
        if o+24>len(data) {return false}
        pid:=port.le32(data,o)
        w:=int(port.le32(data,o+12)); h:=int(port.le32(data,o+16))
        variant:=int(port.le16(data,o+22))
        nb:=(w/4)*(h/4)
        per:=variant==0x100 ? 40 : 16
        size:=24+per*nb+20
        if o+size>len(data) {return false}
        l.records[pid]=Light_Record{w,h,variant,data[o+24:o+24+per*nb]}
        o+=size
    }
    if o!=len(data) {return false}
    // escala: mediana de la luminancia del primer texel de una muestra de bloques de todo el nivel
    lums:=make([dynamic]f32,context.temp_allocator)
    for _,r in l.records {
        nb:=(r.w/4)*(r.h/4)
        step:=max(1,nb/16)
        for bi:=0;bi<nb;bi+=step {
            t:[16*3]f32
            port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(t[:]),4*3,false)
            append(&lums,0.2126*t[0]+0.7152*t[1]+0.0722*t[2])
        }
    }
    l.scale=1
    if len(lums)>0 {
        slice.sort(lums[:])
        med:=lums[len(lums)/2]
        if med>0 {l.scale=1/med;l.median=med}
    }
    return true
}

// Color de cada vertice: L0 en su UV segunda (texel mas cercano), relativo a la mediana del nivel.
light_colors :: proc(l:^Level_Light,r:Light_Record,uv1:[]mg.Vec2) -> []mg.Vec4 {
    out:=make([]mg.Vec4,len(uv1),context.temp_allocator)
    bw:=r.w/4
    cache:=make(map[int][16*3]f32,context.temp_allocator)
    for uv,i in uv1 {
        tx:=clamp(int(uv.x*f32(r.w)),0,r.w-1)
        ty:=clamp(int(uv.y*f32(r.h)),0,r.h-1)
        bi:=(ty/4)*bw+tx/4
        if bi*16+16>len(r.texels) {out[i]={1,1,1,1};continue}
        blk,ok:=cache[bi]
        if !ok {
            port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(blk[:]),4*3,false)
            cache[bi]=blk
        }
        k:=((ty%4)*4+tx%4)*3
        c:=[3]f32{blk[k],blk[k+1],blk[k+2]}*l.scale
        out[i]={min(c.x,LIGHT_MAX),min(c.y,LIGHT_MAX),min(c.z,LIGHT_MAX),1}
    }
    return out
}

// Pintura de vertices por instancia (.all_paint_data, OSS-audit informe 56/108): "allp", version 6, A filas
// {id = pid, set}, B sets {clave, count, rgba8[count]}. count = vertices de la malla. Es el COLOR que reciben
// blended2 y ground_general en lugar del color de la malla (R peso de la capa B, G rejilla, B costa).
Level_Paint :: struct {
    data: []u8,
    sets: map[u32]int, // pid -> offset del set
}

level_paint_free :: proc(p:^Level_Paint) {
    delete(p.data)
    delete(p.sets)
}

level_paint_load :: proc(folder,level:string,p:^Level_Paint) -> bool {
    data,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-common/%s.all_paint_data",folder,level),context.allocator)
    if err!=nil {return false}
    if len(data)<16 || string(data[:4])!="allp" || port.le32(data,4)!=6 {delete(data);return false}
    A:=int(port.le32(data,8));B:=int(port.le32(data,12))
    offs:=make([]int,B,context.temp_allocator)
    o:=16
    for s in 0..<B {
        if o+8>len(data) {delete(data);return false}
        offs[s]=o
        o+=8+4*int(port.le32(data,o+4))
    }
    if o+8*A!=len(data) {delete(data);return false}
    p.data=data
    for i in 0..<A {
        s:=int(port.le32(data,o+8*i+4))
        if s<B {p.sets[port.le32(data,o+8*i)]=offs[s]}
    }
    return true
}

// Pintura de la colocacion como colores 0..1 (rgba), o nil si no tiene o no cuadra con los vertices.
paint_colors :: proc(p:^Level_Paint,pid:u32,V:int) -> []mg.Vec4 {
    so,ok:=p.sets[pid]
    if !ok || int(port.le32(p.data,so+4))!=V {return nil}
    cs:=make([]mg.Vec4,V,context.temp_allocator)
    for i in 0..<V {
        v:=port.le32(p.data,so+8+4*i)
        cs[i]={f32(v&255)/255,f32((v>>8)&255)/255,f32((v>>16)&255)/255,f32(v>>24)/255}
    }
    return cs
}

// Empaqueta los lightmaps del nivel en estantes (por alto, de mayor a menor, y pid: siempre el mismo atlas). Ancho:
// la potencia de dos que da un atlas mas o menos cuadrado; false si no cabe en una textura de Mirai.
light_pack :: proc(l:^Level_Light) -> bool {
    clear(&l.rects)
    Item :: struct {h:int,pid:u32}
    items:=make([dynamic]Item,context.temp_allocator)
    area,side:=0,0
    for pid,r in l.records {
        append(&items,Item{r.h,pid})
        area+=(r.w+2*LIGHT_PAD)*(r.h+2*LIGHT_PAD)
        side=max(side,r.w+2*LIGHT_PAD)
    }
    if len(items)==0 {return false}
    slice.sort_by(items[:],proc(a,b:Item) -> bool {return a.h!=b.h ? a.h>b.h : a.pid<b.pid})
    W:=64
    for W*W<area*5/4 || W<side {W*=2}
    x,y,shelf:=0,0,0
    for it in items {
        pid:=it.pid
        r:=l.records[pid]
        pw,ph:=r.w+2*LIGHT_PAD,r.h+2*LIGHT_PAD
        if x+pw>W {x=0;y+=shelf;shelf=0}
        l.rects[pid]={x+LIGHT_PAD,y+LIGHT_PAD,r.w,r.h}
        x+=pw
        shelf=max(shelf,ph)
    }
    H:=y+shelf
    H=(H+3)&~3
    if W>16384 || H>16384 {clear(&l.rects);return false}
    l.atlas_w,l.atlas_h=W,H
    return true
}

// Texels del atlas (tras light_pack): RGBA16F, filas desde arriba, L0 (x 1/mediana con LIGHT_NORMALISE) y alfa 1;
// el borde de cada rectangulo repite su texel mas cercano. En context.allocator.
light_atlas_pixels :: proc(l:^Level_Light) -> []u8 {
    W,H:=l.atlas_w,l.atlas_h
    if W<=0 || H<=0 {return nil}
    px:=make([]u8,W*H*8)
    out:=([^]f16)(raw_data(px))[:W*H*4]
    k:=LIGHT_NORMALISE ? l.scale : f32(1)
    put :: proc(out:[]f16,W,x,y:int,c:[3]f32) {
        o:=(y*W+x)*4
        out[o]=f16(clamp(c.x,0,60000));out[o+1]=f16(clamp(c.y,0,60000));out[o+2]=f16(clamp(c.z,0,60000));out[o+3]=1
    }
    for pid,rc in l.rects {
        r:=l.records[pid]
        bw:=r.w/4
        blk:[16*3]f32
        for by in 0..<r.h/4 {
            for bx in 0..<bw {
                bi:=by*bw+bx
                if bi*16+16>len(r.texels) {continue}
                port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(blk[:]),4*3,false)
                for ty in 0..<4 {
                    for tx in 0..<4 {
                        t:=(ty*4+tx)*3
                        put(out,W,rc[0]+bx*4+tx,rc[1]+by*4+ty,[3]f32{blk[t],blk[t+1],blk[t+2]}*k)
                    }
                }
            }
        }
        // borde: el texel de dentro mas cercano
        for y in rc[1]-LIGHT_PAD..<rc[1]+rc[3]+LIGHT_PAD {
            for x in rc[0]-LIGHT_PAD..<rc[0]+rc[2]+LIGHT_PAD {
                if x>=rc[0] && x<rc[0]+rc[2] && y>=rc[1] && y<rc[1]+rc[3] {continue}
                sx:=clamp(x,rc[0],rc[0]+rc[2]-1)
                sy:=clamp(y,rc[1],rc[1]+rc[3]-1)
                copy(out[(y*W+x)*4:][:4],out[(sy*W+sx)*4:][:4])
            }
        }
    }
    return px
}

// uv1 de un objeto en el atlas: su rectangulo + su UV segunda, a medio texel como poco del borde del rectangulo.
light_atlas_uvs :: proc(l:^Level_Light,pid:u32,uv1:[]mg.Vec2) -> []mg.Vec2 {
    rc,ok:=l.rects[pid]
    if !ok || l.atlas_w<=0 {return nil}
    out:=make([]mg.Vec2,len(uv1),context.temp_allocator)
    for uv,i in uv1 {
        tx:=clamp(uv.x*f32(rc[2]),0.5,f32(rc[2])-0.5)
        ty:=clamp(uv.y*f32(rc[3]),0.5,f32(rc[3])-0.5)
        out[i]={(f32(rc[0])+tx)/f32(l.atlas_w),(f32(rc[1])+ty)/f32(l.atlas_h)}
    }
    return out
}

// L1 del atlas (tras light_pack): RGBA8 de 3*ancho x alto, las tres rebanadas (R, G, B) una al lado de otra (la k en
// x + k*ancho), cada una con la direccion BC1 tal cual (xyz sin signo) y el mismo borde replicado que L0. Lo que no
// tiene L1 (variante 0) y lo que queda fuera de los rectangulos va a 128: direccion 0, termino 1. En context.allocator.
light_atlas_l1_pixels :: proc(l:^Level_Light) -> []u8 {
    W,H:=l.atlas_w,l.atlas_h
    if W<=0 || H<=0 {return nil}
    px:=make([]u8,3*W*H*4)
    for &b in px {b=128}
    for pid,rc in l.rects {
        r:=l.records[pid]
        if r.variant!=0x100 {continue}
        bw:=r.w/4
        nb:=bw*(r.h/4)
        if len(r.texels)<nb*40 {continue}
        blk:[16*4]u8
        for k in 0..<3 {
            x0:=k*W
            for bi in 0..<nb {
                port.bcdec_bc1(raw_data(r.texels[nb*16+k*nb*8+bi*8:]),raw_data(blk[:]),16)
                bx,by:=bi%bw,bi/bw
                for ty in 0..<4 {
                    o:=((rc[1]+by*4+ty)*3*W+x0+rc[0]+bx*4)*4
                    copy(px[o:o+16],blk[ty*16:ty*16+16])
                }
            }
            for y in rc[1]-LIGHT_PAD..<rc[1]+rc[3]+LIGHT_PAD {
                for x in rc[0]-LIGHT_PAD..<rc[0]+rc[2]+LIGHT_PAD {
                    if x>=rc[0] && x<rc[0]+rc[2] && y>=rc[1] && y<rc[1]+rc[3] {continue}
                    sx:=clamp(x,rc[0],rc[0]+rc[2]-1)
                    sy:=clamp(y,rc[1],rc[1]+rc[3]-1)
                    copy(px[(y*3*W+x0+x)*4:][:4],px[(sy*3*W+x0+sx)*4:][:4])
                }
            }
        }
    }
    return px
}

// Texturas de luz de un nivel: L0 (RGBA16F) y, con LIGHT_L1, L1 (RGBA8, tres rebanadas en fila).
Light_Atlas :: struct {
    l0, l1: base.Asset_Id,
}

// Texturas del atlas del nivel (tras light_pack), una vez por nivel: escribibles (las no escribibles de Mirai son
// solo RGBA8 y pueden llevar mips), sin sRGB. {} si Mirai no las acepta.
light_atlas :: proc(cache:^OSS_Cache,assets:^host.Assets,level:string,l:^Level_Light) -> Light_Atlas {
    if a,ok:=cache.atlases[level];ok {return a}
    a:Light_Atlas
    px:=light_atlas_pixels(l)
    if px!=nil {
        made,ok:=host.assets_texture_generate(assets,px,l.atlas_w,l.atlas_h,false,fmt.tprintf("lightmap %s",level),false,.RGBA16F,true)
        if ok {a.l0=made}
    }
    delete(px)
    if LIGHT_L1 && a.l0!={} {
        p1:=light_atlas_l1_pixels(l)
        if p1!=nil {
            made,ok:=host.assets_texture_generate(assets,p1,3*l.atlas_w,l.atlas_h,false,fmt.tprintf("lightmap l1 %s",level),false,.RGBA8,true)
            if ok {a.l1=made}
        }
        delete(p1)
    }
    cache.atlases[strings.clone(level)]=a
    return a
}
