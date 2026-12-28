package oss

import "core:os"
import "core:math"
import "core:math/linalg"
import "core:fmt"
import "core:strings"
import "core:strconv"
import "core:testing"
import "core:slice"
import port "project:plugins/oss/runtime/port"
import mg "mirai:std/geom"

// Necesita el juego: la variable OSS_GAME con su carpeta. Sin ella la prueba no hace nada.
@(test)
intro_primer_movimiento :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    testing.expect(t,game_open(&cache,folder),"abre el juego")
    p:=puzzle_load(&cache,"3d_intro_heroes")
    testing.expect(t,p!=nil,"carga 3d_intro_heroes")
    if p==nil {return}
    defer puzzle_free(p)
    // el original (tabla de primer movimiento, informe 75): +x de (4,8,3) a (5,8,3); +y bloqueado
    // la lista del port (port.char_list, informe 89) elige el mismo activo que el original
    testing.expect(t,len(p.chars)==2,"dos personajes")
    testing.expect_value(t,p.active,u32(95420430))
    port.sim_command(&p.sim,p.active,port.Cell{1,0,0},true)
    c,_:=position(p,p.active)
    testing.expect_value(t,c,[3]i32{5,8,3})
    port.sim_command(&p.sim,p.active,port.Cell{0,1,0},true)
    c,_=position(p,p.active)
    testing.expect_value(t,c,[3]i32{5,8,3})
}

// Deshacer propio del port: una orden y su deshacer dejan el nivel como estaba.
@(test)
intro_deshacer :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    p:=puzzle_load(&cache,"3d_intro_heroes")
    if p==nil {testing.fail(t);return}
    defer puzzle_free(p)
    p.active=95420430
    step(p,{1,0,0})
    c,_:=position(p,p.active)
    testing.expect_value(t,c,[3]i32{5,8,3})
    testing.expect(t,undo(p),"hay algo que deshacer")
    c,_=position(p,p.active)
    testing.expect_value(t,c,[3]i32{4,8,3})
    testing.expect(t,!undo(p),"no queda nada")
}

// Texturas de color de las mallas de 3d_intro_heroes: cuantas se resuelven y se decodifican.
@(test)
intro_texturas :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    places:=level_placements(&cache,"3d_intro_heroes")
    meshes,groups,with_tex,decoded:=0,0,0,0
    seen:=make(map[string]bool,context.temp_allocator)
    for pl in places {
        if pl.mesh in seen {continue}
        seen[pl.mesh]=true
        _,gs,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        meshes+=1
        for g in gs {
            groups+=1
            tex:=material_color_texture(&cache,g)
            if tex=="" {continue}
            with_tex+=1
            px,_,_,_:=texture_decode(folder,tex)
            if px!=nil {decoded+=1}
            else if decoded<3 {fmt.printfln("   sin decodificar: material %s textura %s",g,tex)}
        }
    }
    fmt.printfln("3d_intro_heroes: mallas %d, grupos %d, con textura de color %d, decodificadas %d, materiales en el indice %d",meshes,groups,with_tex,decoded,len(cache.materials))
    testing.expect(t,decoded>0,"alguna textura decodificada")
}

// Posiciones decodificadas contra el AABB de la cabecera (+16, 6 f32): las mallas cuyas posiciones salen del
// AABB estan mal leidas.
@(test)
intro_aabb :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    places:=level_placements(&cache,"3d_intro_heroes")
    seen:=make(map[string]bool,context.temp_allocator)
    bad,total:=0,0
    for pl in places {
        if pl.mesh in seen {continue}
        seen[pl.mesh]=true
        raw,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-pc/%s.compressed_mesh",folder,pl.mesh),context.temp_allocator)
        if err!=nil {continue}
        h,_:=port.asset_header(raw)
        out:=make([]u8,int(h.usize),context.temp_allocator)
        b,ok:=port.asset_payload(raw,h,out)
        if !ok {continue}
        f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
        lo:=[3]f32{f(b,16),f(b,20),f(b,24)}; hi:=[3]f32{f(b,28),f(b,32),f(b,36)}
        V:=int(port.le32(b,4)); skin:=b[14]!=0; s:=skin?20:12
        out_n:=0
        for i in 0..<V {
            p:=[3]f32{f(b,56+s*i),f(b,56+s*i+4),f(b,56+s*i+8)}
            for k in 0..<3 {if p[k]<lo[k]-0.01 || p[k]>hi[k]+0.01 {out_n+=1;break}}
        }
        total+=1
        if out_n>0 {bad+=1; if bad<=6 {fmt.printfln("   %s: %d de %d vertices fuera del AABB %v %v; flags %x %x %x %x skin=%v",pl.mesh,out_n,V,lo,hi,b[12],b[13],b[14],b[15],skin)}}
    }
    fmt.printfln("mallas con vertices fuera del AABB: %d de %d",bad,total)
}

@(test)
intro_sol :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    g:=level_sun(&cache,"3d_intro_heroes")
    fmt.printfln("sol de 3d_intro_heroes: %v",g)
    testing.expect(t,g.found,"hay Sun")
}

// Las baldosas del suelo (TER_TILE_*) tienen que dar normales hacia arriba (+Y en Mirai).
@(test)
intro_normales :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    places:=level_placements(&cache,"3d_intro_heroes")
    seen:=make(map[string]bool,context.temp_allocator)
    up,down:=0,0
    for pl in places {
        if !strings.has_prefix(pl.mesh,"TER_TILE") || pl.mesh in seen {continue}
        seen[pl.mesh]=true
        m,_,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        s:[3]f32
        for n in m.normals {s+=n}
        if s.y>0 {up+=1} else {down+=1}
        if up+down<=3 {fmt.printfln("   %s: suma de normales %v",pl.mesh,s)}
    }
    fmt.printfln("baldosas con normal media hacia arriba %d, hacia abajo %d",up,down)
    testing.expect(t,up>down,"las baldosas miran hacia arriba")
}

// Fin del nivel: en fix_exploit, -x +y -x deja a todos los personajes sobre una Door (como el paseo del
// original, estado 3 en el tercer paso); despues no se acepta ninguna orden y el siguiente nivel es el de vuelta.
@(test)
fin_de_nivel :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    p:=puzzle_load(&cache,"fix_exploit")
    if p==nil {testing.fail(t);return}
    defer puzzle_free(p)
    p.back=strings.clone("3d_intro_heroes")
    step(p,{-1,0,0})
    testing.expect(t,!p.done,"tras el primer paso sigue")
    step(p,{0,1,0})
    testing.expect(t,!p.done,"tras el segundo paso sigue")
    step(p,{-1,0,0})
    testing.expect(t,p.done,"el tercer paso termina el nivel")
    testing.expect_value(t,p.next,"3d_intro_heroes")
    n:=len(p.history)
    step(p,{1,0,0})
    testing.expect_value(t,len(p.history),n)
}

// Cobertura: cada nivel del paquete se carga, da mallas que se decodifican y acepta una orden en alguna de las
// cuatro direcciones (algo se mueve). Escribe la lista de los que fallan en OSS_COBERTURA si esta puesta.
@(test)
cobertura :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.allocator) // no temp: se libera el temp en cada nivel
    defer delete(folder)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    names:=make([dynamic]string)
    defer delete(names)
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,".entities") {continue}
        n:=e.name[strings.last_index(e.name,"/")+1:len(e.name)-len(".entities")]
        append(&names,strings.clone(n))
    }
    mesh_ok:=make(map[string]bool)
    defer delete(mesh_ok)
    out:=strings.builder_make()
    defer strings.builder_destroy(&out)
    fails:=[5]int{}
    for name in names {
        p:=puzzle_load(&cache,name)
        if p==nil {fails[0]+=1;fmt.sbprintfln(&out,"%s\tno carga",name);continue}
        places:=level_placements(&cache,name)
        bad_mesh,nm:=0,0
        for pl in places {
            ok,seen:=mesh_ok[pl.mesh]
            if !seen {
                m,_,dok:=mesh_decode(folder,pl.mesh)
                ok=dok && len(m.indices)>0
                mesh_ok[strings.clone(pl.mesh)]=ok
            }
            nm+=1
            if !ok {bad_mesh+=1}
        }
        moved:=false
        if len(p.chars)>0 {
            for d in ([4][3]i32{{1,0,0},{-1,0,0},{0,1,0},{0,-1,0}}) {
                before:=make(map[u32][3]i32,context.temp_allocator)
                for pid,m in p.sim.movers {before[pid]=m.pos}
                step(p,d)
                for pid,m in p.sim.movers {if before[pid]!=m.pos {moved=true}}
                for undo(p) {}
                if moved {break}
            }
        }
        if nm==0 {fails[1]+=1;fmt.sbprintfln(&out,"%s\tsin mallas",name)}
        else if bad_mesh>0 {fails[2]+=1;fmt.sbprintfln(&out,"%s\t%d de %d mallas no se decodifican",name,bad_mesh,nm)}
        if len(p.chars)==0 {fails[3]+=1;fmt.sbprintfln(&out,"%s\tsin personajes",name)}
        else if !moved {fails[4]+=1;fmt.sbprintfln(&out,"%s\tninguna orden mueve nada",name)}
        delete(places)
        puzzle_free(p)
        free_all(context.temp_allocator)
    }
    rotas:=0
    for k,v in mesh_ok {if !v {rotas+=1; if rotas<=25 {fmt.sbprintfln(&out,"MALLA\t%s",k)}}}
    fmt.printfln("mallas que no se decodifican: %d",rotas)
    fmt.printfln("niveles %d: no cargan %d, sin mallas %d, con mallas rotas %d, sin personajes %d, sin movimiento %d; mallas distintas %d",
        len(names),fails[0],fails[1],fails[2],fails[3],fails[4],len(mesh_ok))
    if f:=os.get_env("OSS_COBERTURA",context.allocator);f!="" {_=os.write_entire_file(f,transmute([]u8)strings.to_string(out))}
}

// Materiales de las mallas que rodean la isla en 3d_intro_heroes (esferas y montes): sus claves.
@(test)
intro_materiales_fondo :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    for name0 in ([]string{"cloud~3d_intro_heroes","cloud"}) {
        name:=name0
        for depth in 0..<6 {
            d,has:=cache.materials[name]
            if !has {fmt.printfln("   %s: no esta",name);break}
            fmt.printfln("   %s (padre %q):",name,d.parent)
            for k,v in d.keys {fmt.printfln("      %s = %s",k,v)}
            if d.parent=="" {break}
            name=d.parent
        }
    }
    for mesh in ([]string{"GamePlay_Objects_Sphere_A"}) {
        _,groups,ok:=mesh_decode(folder,mesh)
        fmt.printfln("%s ok=%v grupos=%v",mesh,ok,groups)
        for g in groups {
            name:=g
            for depth in 0..<6 {
                d,has:=cache.materials[name]
                if !has {fmt.printfln("   %s: no esta",name);break}
                fmt.printfln("   %s (padre %q):",name,d.parent)
                for k,v in d.keys {fmt.printfln("      %s = %s",k,v)}
                if d.parent=="" {break}
                name=d.parent
            }
        }
    }
}

// Camara principal de cada nivel en ejes de Mirai (posicion y un punto 20 m delante), para capturar una muestra
// de niveles con mirai capture --position/--target. Escribe OSS_CAMARAS si esta puesta.
@(test)
camaras :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.allocator)
    defer delete(folder)
    out_path:=os.get_env("OSS_CAMARAS",context.allocator)
    defer delete(out_path)
    if folder=="" || out_path=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    out:=strings.builder_make()
    defer strings.builder_destroy(&out)
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,".entities") {continue}
        n:=e.name[strings.last_index(e.name,"/")+1:len(e.name)-len(".entities")]
        g:=level_camera(&cache,n)
        if !g.found {free_all(context.temp_allocator);continue}
        tr:=camera_transform(g)
        q:=quaternion128(0)
        q.x,q.y,q.z,q.w=tr.rotation.x,tr.rotation.y,tr.rotation.z,tr.rotation.w
        f:=linalg.quaternion128_mul_vector3(q,[3]f32{0,0,-1})
        p:=tr.position
        tg:=p+f*20
        fmt.sbprintfln(&out,"%s\t%.3f,%.3f,%.3f\t%.3f,%.3f,%.3f",n,p.x,p.y,p.z,tg.x,tg.y,tg.z)
        free_all(context.temp_allocator)
    }
    _=os.write_entire_file(out_path,transmute([]u8)strings.to_string(out))
}

// Unidades del sol (Illuminance_Units: 0 ENGINE_UNITS, 1 LUX) en niveles con brillo muy distinto.
@(test)
sol_unidades :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    for n in ([]string{"3d_intro_heroes","one_of_each","meta_orange_purple"}) {
        g:=level_sun(&cache,n)
        fmt.printfln("%s: unidades %d brillo %v",n,g.units,g.brightness)
    }
}

// Tintes de fix_exploit: malla, material y tinte de las entidades (el suelo sale rojo liso).
@(test)
tintes_fix_exploit :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    places:=level_placements(&cache,"fix_exploit")
    seen:=make(map[string]int,context.temp_allocator)
    for pl in places {
        k:=fmt.tprintf("%s %v",pl.mesh,pl.tint)
        seen[k]+=1
    }
    _=seen
    _,groups,_:=mesh_decode(folder,"ARCH_Order_Endgame_Glass_Tile_1x1_A")
    for g in groups {
        d,has:=cache.materials[g]
        if has {for k,v in d.keys {fmt.printfln("   %s: %s = %s",g,k,v)}}
    }
}

// Mallas con huesos (thief): que espacio tienen las posiciones. Cuenta vertices dentro del AABB de la cabecera
// tal cual, con la matriz de su hueso (M*p) y con su inversa. Los 4 bytes tras la posicion son indices de hueso
// y los 4 siguientes pesos (hipotesis).
@(test)
huesos_thief :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    for name in ([]string{"thief","castaway","warrior"}) {
    raw,err:=os.read_entire_file_from_path(fmt.tprintf("%s/data-pc/%s.compressed_mesh",folder,name),context.temp_allocator)
    if err!=nil {continue}
    h,_:=port.asset_header(raw)
    out:=make([]u8,int(h.usize),context.temp_allocator)
    b,ok:=port.asset_payload(raw,h,out)
    if !ok {continue}
    f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
    V:=int(port.le32(b,4)); G:=int(port.le32(b,52))
    lo:=[3]f32{f(b,16),f(b,20),f(b,24)}; hi:=[3]f32{f(b,28),f(b,32),f(b,36)}
    // huesos al final
    o:=56+(20+24)*V
    for _ in 0..<3 {
        first:=0
        for g in 0..<G {first+=int(port.le32(b,o+12*g+4))}
        p:=o+12*G
        w:=port.le16(b,p+8)==0 ? 2 : 4
        o=p+10+2*w*first
    }
    for _ in 0..<G {n:=int(port.le16(b,o)); o+=2+n}
    nb:=int(port.le32(b,o)); o+=4
    mats:=make([][16]f32,nb,context.temp_allocator)
    for i in 0..<nb {
        n:=int(port.le16(b,o)); o+=2+n
        for k in 0..<16 {mats[i][k]=f(b,o+4*k)}
        o+=64
    }
    inside :: proc(p,lo,hi:[3]f32) -> bool {for k in 0..<3 {if p[k]<lo[k]-0.05 || p[k]>hi[k]+0.05 {return false}};return true}
    mul :: proc(m:[16]f32,p:[3]f32,cols:bool) -> [3]f32 {
        if cols {return {m[0]*p.x+m[4]*p.y+m[8]*p.z+m[12], m[1]*p.x+m[5]*p.y+m[9]*p.z+m[13], m[2]*p.x+m[6]*p.y+m[10]*p.z+m[14]}}
        return {m[0]*p.x+m[1]*p.y+m[2]*p.z+m[3], m[4]*p.x+m[5]*p.y+m[6]*p.z+m[7], m[8]*p.x+m[9]*p.y+m[10]*p.z+m[11]}
    }
    a,bm,bc:=0,0,0
    maxidx:=0
    for i in 0..<V {
        q:=56+20*i
        p:=[3]f32{f(b,q),f(b,q+4),f(b,q+8)}
        bi:=int(b[q+12]); maxidx=max(maxidx,bi)
        if inside(p,lo,hi) {a+=1}
        if bi<nb {
            if inside(mul(mats[bi],p,false),lo,hi) {bm+=1}
            if inside(mul(mats[bi],p,true),lo,hi) {bc+=1}
        }
    }
    fmt.printfln("%s: V=%d huesos=%d max_indice=%d dentro: tal cual %d, M filas %d, M columnas %d; M0=%v; bytes12..19 del v0=%v",name,V,nb,maxidx,a,bm,bc,mats[0],b[56+12:56+20])
    }
}

// Mallas grandes de un nivel (OSS_LISTA=<nivel>): nombre, grupos de material, escala y tamano del AABB. Sirvio para
// encontrar las bandas blancas de mirror_4 y fix_exploit (informe 97).
@(test)
lista_mallas :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_LISTA",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    places:=level_placements(&cache,lv)
    count:=make(map[string]int,context.temp_allocator)
    for pl in places {count[fmt.tprintf("%s|%s",pl.mesh,pl.material)]+=1}
    seen:=make(map[string]bool,context.temp_allocator)
    for pl in places {
        key:=fmt.tprintf("%s|%s",pl.mesh,pl.material)
        if key in seen {continue}
        seen[key]=true
        m,groups,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        lo,hi:=[3]f32{1e9,1e9,1e9},[3]f32{-1e9,-1e9,-1e9}
        for p in m.positions {for k in 0..<3 {lo[k]=min(lo[k],p[k]); hi[k]=max(hi[k],p[k])}}
        size:=(hi-lo)*pl.scale
        if max(size[0],size[1],size[2])<4 && os.get_env("OSS_LISTA_TODAS",context.temp_allocator)=="" {continue}
        fmt.printfln("MALLA\t%s\t%d\tmat=%s\tgrupos=%v\ttam=%v",pl.mesh,count[key],pl.material,groups,size)
        for g in groups {
            n:=pl.material!="" ? pl.material : g
            fmt.printfln("SHADER\t%s\t%s\t%s",pl.mesh,n,material_key(&cache,n,[]string{"shader"}))
            mk:=material_key(&cache,n,[]string{"MASKS_tex","opacity_tex","Opacity"})
            if mk!="" && mk!="white" {fmt.printfln("MASCARA\t%s\t%s\tshader=%s\tmascara=%s",pl.mesh,n,material_key(&cache,n,[]string{"shader"}),mk)}
        }
    }
}

// Grupos de material de una malla (OSS_MALLA=<nombre>): nombre y triangulos de cada uno (personajes partidos).
@(test)
grupos_malla :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    name:=os.get_env("OSS_MALLA",context.temp_allocator)
    if folder=="" || name=="" {return}
    m,groups,ok:=mesh_decode(folder,name)
    if !ok {testing.fail(t);return}
    tri:=make([]int,len(groups),context.temp_allocator)
    for g in m.materials {if int(g)<len(tri) {tri[g]+=1}}
    for g,i in groups {fmt.printfln("GRUPO\t%s\t%d\t%s\t%d",name,i,g,tri[i])}
}

// Colocaciones grandes (OSS_LISTA_GRANDES=<nivel>): cada instancia con su escala y su posicion, de mayor a menor
// tamano (las franjas de mirror_4).
@(test)
lista_grandes :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_LISTA_GRANDES",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    places:=level_placements(&cache,lv)
    ext:=make(map[string][3]f32,context.temp_allocator)
    for pl in places {
        if pl.mesh in ext {continue}
        m,_,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        lo,hi:=[3]f32{1e9,1e9,1e9},[3]f32{-1e9,-1e9,-1e9}
        for p in m.positions {for k in 0..<3 {lo[k]=min(lo[k],p[k]); hi[k]=max(hi[k],p[k])}}
        ext[pl.mesh]=hi-lo
    }
    for pl in places {
        e,ok:=ext[pl.mesh]
        if !ok {continue}
        sz:=e*[3]f32{abs(pl.scale[0]),abs(pl.scale[2]),abs(pl.scale[1])}
        if max(sz[0],sz[1],sz[2])>=4 {fmt.printfln("GRANDE\t%s\t%s\tescala=%v\ttam=%v\tpos=%v",pl.mesh,pl.material,pl.scale,sz,pl.pos)}
    }
}

// Indices fuera de rango (OSS_INDICES=<nivel>): mallas cuyo LOD0 apunta a vertices que no existen. Un indice
// asi lleva el triangulo a un punto basura: las franjas que convergen en mirror_4 (informe 97).
@(test)
indices_fuera :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_INDICES",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    places:=level_placements(&cache,lv)
    seen:=make(map[string]bool,context.temp_allocator)
    bad,total:=0,0
    for pl in places {
        if pl.mesh in seen {continue}
        seen[pl.mesh]=true
        m,_,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        total+=1
        out:=0; mx:=u32(0)
        for i in m.indices {mx=max(mx,i); if int(i)>=len(m.positions) {out+=1}}
        if out>0 {bad+=1; fmt.printfln("INDICES\t%s\tvertices=%d\tindices=%d\tfuera=%d\tmax=%d",pl.mesh,len(m.positions),len(m.indices),out,mx)}
    }
    fmt.printfln("INDICES\tmallas con indices fuera: %d de %d",bad,total)
}

// Camara del nivel (OSS_CAMARA=<nivel>): todos los campos leidos de su Camera_Control.
@(test)
camara_nivel :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_CAMARA",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    if lv!="todos" {
        fmt.printfln("CAMARA\t%s\t%v\nSOL\t%v",lv,level_camera(&cache,lv),level_sun(&cache,lv))
        if c,ok:=level_entity_buf(&cache,lv,"Camera_Control");ok {
            f:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            v3:=proc(b:[]u8,o:int) -> [3]f32 {return {transmute(f32)port.le32(b,o),transmute(f32)port.le32(b,o+4),transmute(f32)port.le32(b,o+8)}}
            fmt.printfln("TONOS\tcurva=%d\twhite=%v\tvibr=%v\tfiltro=%v\tsat=%v\tcontraste=%v\tsombra=%v\tmedio=%v\tluz=%v\tsombra_off=%v\tmedio_off=%v\tluz_off=%v",
                port.le64(c,0x3b0),f(c,0x3b8),f(c,0x3d0),v3(c,0x3d4),f(c,0x3e0),f(c,0x3e4),v3(c,0x3e8),v3(c,0x3f4),v3(c,0x400),v3(c,0x40c),v3(c,0x418),v3(c,0x424))
        }
        if b,ok:=level_entity_buf(&cache,lv,"Sky");ok {fmt.printfln("CIELO\tvisible=%d\tunidades=%d\tbrillo=%v",b[0x330],b[0x331],transmute(f32)port.le32(b,0x334))}
        return
    }
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,".entities") {continue}
        n:=e.name[strings.last_index(e.name,"/")+1:len(e.name)-len(".entities")]
        g:=level_camera(&cache,n)
        if g.found {fmt.printfln("FOV\t%s\t%v\t%v\t%v",n,g.fov_vertical,g.orthoness,g.fov_expansion)}
    }
}

// Campos de texto de los Wall_Set de un nivel (OSS_PAREDES=<nivel>): de donde sale la baldosa del suelo.
@(test)
paredes_campos :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_PAREDES",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",lv)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        fst:port.Fields_Stats
        q:=h.records; n:=0
        for q+10<=len(d) && n<6 {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!="Wall_Set" {continue}
            n+=1
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                v:=d[r.vstart:r.vend]
                txt:=strings.builder_make(context.temp_allocator)
                for c in v {if c>=32 && c<127 {strings.write_byte(&txt,c)} else {strings.write_byte(&txt,'.')}}
                s:=strings.to_string(txt)
                if strings.count(s,".")*2<len(s) && len(s)>=4 {fmt.printfln("PARED\t%d\t%s\t%s",n,r.leaf.name,s[:min(len(s),120)])}
            }
        }
    }
}

// Eventos de sonido de una orden (oss_sound.odin): andar da el paso del heroe; quedarse bloqueado, el golpe.
// 3d_intro_heroes: +x mueve al activo de (4,8,3) a (5,8,3); despues +y esta bloqueado (informe 75).
@(test)
sonido_eventos :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    testing.expect(t,game_open(&cache,folder),"abre el juego")
    p:=puzzle_load(&cache,"3d_intro_heroes")
    if p==nil {testing.fail(t);return}
    defer puzzle_free(p)
    p.heroes[p.active]=strings.clone("wizard") // level_draw lo pone desde la malla; aqui no hay GPU
    orden :: proc(p:^Puzzle,d:[3]i32) -> string {
        before:=make(map[u32][3]i32,context.temp_allocator)
        for pid,m in p.sim.movers {before[pid]=m.pos}
        sounds_clear(p)
        step(p,d)
        sound_events(p,before,false)
        return sounds_text(p)
    }
    // el paso lleva la superficie que pisa (oss_pisadas.odin): 3d_intro_heroes no tiene cajas donde anda
    paso:=orden(p,{1,0,0})
    fmt.printfln("paso: %s (superficie por defecto %q)",paso,p.footsteps.default)
    testing.expect(t,strings.has_prefix(paso,"char_wizard_move"),paso)
    am:=p.sim.movers[p.active]
    s:=footstep_at(&p.footsteps,p.model,am.pos)
    want:=footstep_known(s) ? fmt.tprintf("char_wizard_move__%s",s) : "char_wizard_move"
    testing.expect_value(t,paso,want)
    testing.expect_value(t,orden(p,{0,1,0}),"char_anim_handslap")
}

// Cambio de personaje (tecla C, FUN_1400a6a30): pasa al siguiente de p.chars dando la vuelta, suena
// char_<heroe>_activate del nuevo activo, se deshace como una orden y se repite al cargar un juego guardado (codigo 4).
// bard_must_stack4_fix tiene dos personajes (bard y moonman). Tambien: el empuje y el golpe de la roca esperan a su
// momento y no suenan con el paso.
@(test)
cambio_personaje :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    testing.expect(t,game_open(&cache,folder),"abre el juego")
    lv:="bard_must_stack4_fix"
    p:=puzzle_load(&cache,lv)
    if p==nil {testing.fail(t);return}
    defer puzzle_free(p)
    places:=level_placements(&cache,lv)
    defer delete(places)
    for pl in places {
        if m,ok:=p.sim.movers[pl.pid];ok && m.class=="Guy" && !(pl.pid in p.heroes) {p.heroes[pl.pid]=strings.clone(pl.mesh)}
    }
    if !testing.expect(t,len(p.chars)>=2,"dos personajes") {return}
    first,second:=p.chars[0],p.chars[1]
    testing.expect_value(t,p.active,first)
    orden :: proc(p:^Puzzle,d:[3]i32) -> string {
        before:=make(map[u32][3]i32,context.temp_allocator)
        for pid,m in p.sim.movers {before[pid]=m.pos}
        sounds_clear(p)
        if d==SWITCH {step(p,d);sound_switch(p)} else {step(p,d);sound_events(p,before,false)}
        return sounds_text(p)
    }
    // el empuje de la orden 1 (L L): el paso ya, el empuje a los 17 pasos fijos y la roca, que cae una casilla, a 35
    testing.expect_value(t,orden(p,{1,0,0}),"char_bard_move__granite")
    testing.expect_value(t,orden(p,{1,0,0}),"char_bard_move__granite,push_block__granite+17,rock_hits_ground+35")
    pos:=p.sim.movers[first].pos
    s1:=orden(p,SWITCH)
    testing.expect_value(t,p.active,second)
    testing.expect_value(t,s1,fmt.tprintf("char_%s_activate",p.heroes[second]))
    testing.expect_value(t,p.sim.movers[first].pos,pos) // cambiar no mueve a nadie
    _=orden(p,SWITCH)
    testing.expect_value(t,p.active,first) // da la vuelta
    _=orden(p,SWITCH)
    testing.expect_value(t,p.active,second)
    testing.expect(t,undo(p))
    testing.expect_value(t,p.active,first)
    // juego guardado: el codigo 4 repite el cambio
    _=orden(p,SWITCH)
    testing.expect_value(t,move_code(SWITCH),u8(4))
    testing.expect_value(t,move_dir(4),SWITCH)
    q:=puzzle_load(&cache,lv)
    defer puzzle_free(q)
    for c in p.moves_log {step(q,move_dir(c))}
    testing.expect_value(t,q.active,p.active)
    for pid,m in p.sim.movers {testing.expect_value(t,q.sim.movers[pid].pos,m.pos)}
}

// Iluminacion horneada (oss_light.odin): cuantos objetos del nivel tienen lightmap y que color medio sale.
// OSS_LUZ=<nivel>
@(test)
luz_horneada :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_LUZ",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    light:Level_Light
    ok:=level_light_load(folder,lv,&light)
    defer level_light_free(&light)
    fmt.printfln("LUZ\t%s\tcarga=%v\tregistros=%d\tescala=%v",lv,ok,len(light.records),light.scale)
    // atlas por pixel: rectangulos sin solaparse dentro del atlas y luminancia media de L0 tal cual
    if ok && len(light.records)>0 {
        packed:=light_pack(&light)
        testing.expect(t,packed)
        for pa,ra in light.rects {
            testing.expect(t,ra[0]>=LIGHT_PAD && ra[1]>=LIGHT_PAD && ra[0]+ra[2]+LIGHT_PAD<=light.atlas_w && ra[1]+ra[3]+LIGHT_PAD<=light.atlas_h)
            for pb,rb in light.rects {
                if pa==pb {continue}
                apart:=ra[0]+ra[2]+LIGHT_PAD<=rb[0]-LIGHT_PAD || rb[0]+rb[2]+LIGHT_PAD<=ra[0]-LIGHT_PAD ||
                       ra[1]+ra[3]+LIGHT_PAD<=rb[1]-LIGHT_PAD || rb[1]+rb[3]+LIGHT_PAD<=ra[1]-LIGHT_PAD
                if !apart {testing.expectf(t,false,"rectangulos solapados %d %d",pa,pb);break}
            }
        }
        px:=light_atlas_pixels(&light)
        defer delete(px)
        hs:=([^]f16)(raw_data(px))[:light.atlas_w*light.atlas_h*4]
        // OSS_LUZ_VOLCADO=<ruta>: el atlas L0 en crudo (RGBA16F, filas desde arriba) para mirarlo fuera
        if dump:=os.get_env("OSS_LUZ_VOLCADO",context.temp_allocator);dump!="" {_=os.write_entire_file(dump,px)}
        sum:f64;n:=0
        for _,rc in light.rects {
            for y in rc[1]..<rc[1]+rc[3] {for x in rc[0]..<rc[0]+rc[2] {
                o:=(y*light.atlas_w+x)*4
                sum+=0.2126*f64(hs[o])+0.7152*f64(hs[o+1])+0.0722*f64(hs[o+2]);n+=1
            }}
        }
        fmt.printfln("ATLAS\t%s\t%dx%d\tocupado=%.2f\tmediana_L0=%v\tmedia_L0=%v",lv,light.atlas_w,light.atlas_h,
            f64(n)/f64(light.atlas_w*light.atlas_h),light.median,n>0 ? sum/f64(n) : 0)
        // L1: direccion media (2*v - 1) de cada rebanada en los texeles de los registros con L1; en ejes del juego
        // (Z arriba) la luz llega sobre todo de arriba: z media > 0
        p1:=light_atlas_l1_pixels(&light)
        defer delete(p1)
        W:=light.atlas_w
        dm:[3][3]f64;n1:=0
        for pid,rc in light.rects {
            if light.records[pid].variant!=0x100 {continue}
            for y in rc[1]..<rc[1]+rc[3] {for x in rc[0]..<rc[0]+rc[2] {
                for k in 0..<3 {
                    o:=(y*3*W+k*W+x)*4
                    for c in 0..<3 {dm[k][c]+=2*f64(p1[o+c])/255-1}
                }
                n1+=1
            }}
        }
        if n1>0 {for k in 0..<3 {dm[k]/=f64(n1)}}
        fmt.printfln("L1\t%s\ttexeles=%d\tR=%.3v\tG=%.3v\tB=%.3v",lv,n1,dm[0],dm[1],dm[2])
    }
    places:=level_placements(&cache,lv)
    lit,total,nv:=0,0,0
    sum:[3]f64
    for pl in places {
        total+=1
        rec,has:=light.records[pl.pid]
        if !has {continue}
        lit+=1
        m,_,uv1,_,mok:=mesh_decode_uv1(folder,pl.mesh)
        if !mok {continue}
        cs:=light_colors(&light,rec,uv1)
        for c in cs {sum+={f64(c.x),f64(c.y),f64(c.z)};nv+=1}
        _=m
    }
    if nv>0 {sum/=f64(nv)}
    fmt.printfln("LUZ\t%s\tcolocaciones=%d\tcon_lightmap=%d\tcolor_medio=%v",lv,total,lit,sum)
}

// Suelos de dos capas (blended2) de fix_exploit: material, texturas A/B, rango de la pintura R de la malla y si la
// colocacion tiene pintura propia en .all_paint_data (id = pid).
@(test)
capas_fix_exploit :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    pd,_:=os.read_entire_file(fmt.tprintf("%s/data-common/fix_exploit.all_paint_data",folder),context.temp_allocator)
    ids:=make(map[u32]u32,context.temp_allocator)
    if len(pd)>16 {
        A:=int(port.le32(pd,8));B:=int(port.le32(pd,12))
        o:=16
        for _ in 0..<B {o+=8+4*int(port.le32(pd,o+4))}
        for i in 0..<A {ids[port.le32(pd,o+8*i)]=port.le32(pd,o+8*i+4)}
        fmt.printfln("paint: filas %d sets %d",A,B)
    }
    places:=level_placements(&cache,"fix_exploit")
    shown:=make(map[string]bool,context.temp_allocator)
    nb,np:=0,0
    for pl in places {
        if !mesh_has_blend2(&cache,pl) {continue}
        nb+=1
        _,hp:=ids[pl.pid]
        if hp {np+=1}
        if pl.mesh in shown {continue}
        shown[pl.mesh]=true
        m,groups,uv1,paint,ok:=mesh_decode_uv1(folder,pl.mesh)
        lo,hi:=f32(9),f32(-9)
        for c in paint {lo=min(lo,c.x);hi=max(hi,c.x)}
        fmt.printfln("%s pid=%d pintura_propia=%v ok=%v v=%d uv1=%d R=[%.3f,%.3f]",pl.mesh,pl.pid,hp,ok,len(m.positions),len(uv1),lo,hi)
        for g in groups {
            a:=material_key(&cache,g,[]string{"DIFFR_A"});b:=material_key(&cache,g,[]string{"DIFFR_B"})
            pa,_,_,_:=texture_decode(folder,a);pb,_,_,_:=texture_decode(folder,b)
            fmt.printfln("   %s sh=%s A=%s(%v) B=%s(%v) esc=%s/%s h=%s",g,material_key(&cache,g,[]string{"shader"}),a,pa!=nil,b,pb!=nil,
                material_key(&cache,g,[]string{"diffr_a_scale_XY"}),material_key(&cache,g,[]string{"diffr_b_scale_XY"}),material_key(&cache,g,[]string{"blend_hardness"}))
        }
    }
    fmt.printfln("blended2: %d colocaciones, %d con pintura propia, %d colocaciones en total",nb,np,len(places))
}

// Sombreadores de los materiales de fix_exploit, por numero de colocaciones; claves de un material de cada uno.
@(test)
sombreadores_fix_exploit :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    places:=level_placements(&cache,"fix_exploit")
    count:=make(map[string]int,context.temp_allocator)
    sample:=make(map[string]string,context.temp_allocator)
    for pl in places {
        groups:[]string
        if pl.material!="" {groups=[]string{pl.material}} else {_,groups,_=mesh_decode(folder,pl.mesh)}
        for g in groups {
            sh:=material_key(&cache,g,[]string{"shader"})
            count[sh]+=1
            if sh not_in sample {sample[sh]=fmt.tprintf("%s (%s)",g,pl.mesh)}
        }
    }
    for sh,n in count {fmt.printfln("%5d %s  ej. %s",n,sh,sample[sh])}
    for sh,s in sample {
        if !(strings.has_prefix(sh,"floor") || strings.has_prefix(sh,"island") || strings.has_prefix(sh,"terrain") || strings.has_prefix(sh,"ground")) {continue}
        g:=s[:strings.index(s," (")]
        name:=g
        for depth in 0..<6 {
            d,has:=cache.materials[name]
            if !has {break}
            fmt.printfln("   %s (padre %q):",name,d.parent)
            for k,v in d.keys {fmt.printfln("      %s = %s",k,v)}
            if d.parent=="" {break}
            name=d.parent
        }
    }
}

// Suelos ground_general de fix_exploit: color de la malla (RGBA, rango) frente a la pintura propia de la colocacion
// (.all_paint_data: set por pid, rgba8 por vertice), y caja de las posiciones del nivel.
@(test)
suelo_fix_exploit :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    pd,_:=os.read_entire_file(fmt.tprintf("%s/data-common/fix_exploit.all_paint_data",folder),context.temp_allocator)
    A:=int(port.le32(pd,8));B:=int(port.le32(pd,12))
    sets:=make([]int,B,context.temp_allocator)
    o:=16
    for s in 0..<B {sets[s]=o;o+=8+4*int(port.le32(pd,o+4))}
    ids:=make(map[u32]int,context.temp_allocator)
    for i in 0..<A {ids[port.le32(pd,o+8*i)]=int(port.le32(pd,o+8*i+4))}
    places:=level_placements(&cache,"fix_exploit")
    lo,hi:=[3]f32{1e9,1e9,1e9},[3]f32{-1e9,-1e9,-1e9}
    for pl in places {lo=linalg.min(lo,pl.pos);hi=linalg.max(hi,pl.pos)}
    fmt.printfln("caja de posiciones: %v .. %v",lo,hi)
    shown:=0
    for pl in places {
        if !strings.has_prefix(pl.mesh,"ISLE_") && !strings.has_prefix(pl.mesh,"TER_") {continue}
        m,groups,_,col,ok:=mesh_decode_uv1(folder,pl.mesh)
        if !ok {continue}
        cl,ch:=[4]f32{9,9,9,9},[4]f32{-9,-9,-9,-9}
        for c in col {cc:=[4]f32{c.x,c.y,c.z,c.w};cl=linalg.min(cl,cc);ch=linalg.max(ch,cc)}
        s,hp:=ids[pl.pid]
        pinfo:=""
        if hp {
            so:=sets[s];n:=int(port.le32(pd,so+4))
            pl_,ph:=[4]f32{9,9,9,9},[4]f32{-9,-9,-9,-9}
            for i in 0..<n {
                v:=port.le32(pd,so+8+4*i)
                c:=[4]f32{f32(v&255),f32((v>>8)&255),f32((v>>16)&255),f32(v>>24)}/255
                pl_=linalg.min(pl_,c);ph=linalg.max(ph,c)
            }
            pinfo=fmt.tprintf("pintura n=%d (V=%d) clave=%x rango %v..%v",n,len(m.positions),port.le32(pd,so),pl_,ph)
        }
        sh:=len(groups)>0 ? material_key(&cache,groups[0],[]string{"shader"}) : ""
        fmt.printfln("%s pid=%d pos=%v %s malla %v..%v %s",pl.mesh,pl.pid,pl.pos,sh,cl,ch,pinfo)
        shown+=1
        if shown>=14 {break}
    }
}

// Mallas de fix_exploit por sombreador del primer grupo, con su tinte de entidad (el suelo rosa).
@(test)
tintes_por_sombreador :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    places:=level_placements(&cache,"fix_exploit")
    seen:=make(map[string]int,context.temp_allocator)
    for pl in places {
        _,groups,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        for g in groups {
            name:=pl.material!="" ? pl.material : g
            k:=fmt.tprintf("%s | %s | %s | tinte %.2f,%.2f,%.2f | DIFFR %s",material_key(&cache,name,[]string{"shader"}),pl.mesh,name,pl.tint[0],pl.tint[1],pl.tint[2],material_key(&cache,name,[]string{"DIFFR","DIFFR_A","diffuse_tex","BASE_tex"}))
            seen[k]+=1
        }
    }
    for k,n in seen {if strings.has_prefix(k,"basic") || strings.has_prefix(k,"ground") {fmt.printfln("%3d %s",n,k)}}
}

// Texturas de OSS_Ground para Island_Rock~fix_exploit: se decodifican?
@(test)
texturas_suelo :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    name:="Island_Rock~fix_exploit"
    fmt.printfln("programa: %v",material_paint_program(&cache,name))
    for k in ([]string{"DIFFR_A","DIFFR_B","MASKS_tex","MASKS_grid_tex","tint_map_A","tint_map_B","tint_map_size_XY","tint_align_mode","blend_hardness","grid_opac","MASKS_blend_channel"}) {
        v:=material_key(&cache,name,[]string{k})
        px,w,h,srgb:=texture_decode(folder,v=="" || v=="default" ? "white" : v)
        fmt.printfln("   %s = %q  decod=%v %dx%d srgb=%v",k,v,px!=nil,w,h,srgb)
    }
}

// Vuelca texturas como PPM (OSS_PPM=carpeta) para mirarlas: los mapas de tinte de las islas de fix_exploit.
@(test)
volcar_tintes :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    dir:=os.get_env("OSS_PPM",context.temp_allocator)
    if folder=="" || dir=="" {return}
    for name in ([]string{"IslandTint_skipping_pals_A","IslandTint_skipping_pals_B","IslandTint_fix_exploit_A~fix_exploit","IslandTint_fix_exploit_B~fix_exploit","IslandMASKS_A","TER_GRND_Sand_A-DIFFR","TER_GRND_Rock_A_PBR-DIFFR"}) {
        px,w,h,_:=texture_decode(folder,name)
        if px==nil {continue}
        sb:=strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&sb,"P6\n%d %d\n255\n",w,h)
        hdr:=strings.to_string(sb)
        out:=make([]u8,len(hdr)+w*h*3,context.temp_allocator)
        copy(out,transmute([]u8)hdr)
        for i in 0..<w*h {for c in 0..<3 {out[len(hdr)+3*i+c]=px[4*i+c]}}
        _=os.write_entire_file(fmt.tprintf("%s/%s.ppm",dir,name),out)
    }
}

// Superficies de pisada (oss_pisadas.odin): 3d_intro_vanilla tiene vegetation por defecto y cajas de granite.
@(test)
pisadas :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    for lv in ([]string{"3d_intro_vanilla","3d_intro_promesst_v5","fix_exploit"}) {
        p:=puzzle_load(&cache,lv)
        if p==nil {testing.fail(t);continue}
        cuenta:=make(map[string]int,context.temp_allocator)
        for x in i32(-10)..<30 {for y in i32(-10)..<30 {cuenta[footstep_at(&p.footsteps,p.model,{x,y,1})]+=1}}
        am:=p.sim.movers[p.active]
        fmt.printfln("%s: defecto %q, %d cajas, %d pantallas; casillas %v; activo en %v pisa %q",lv,p.footsteps.default,
            len(p.footsteps.boxes),len(p.footsteps.screens),cuenta,am.pos,footstep_at(&p.footsteps,p.model,am.pos))
        if lv=="3d_intro_vanilla" {
            testing.expect(t,p.footsteps.default=="vegetation")
            testing.expect(t,len(p.footsteps.boxes)>0)
        }
        puzzle_free(p)
    }
}

// Orden de personajes con la rejilla de ejecucion (oss_rejilla.odin; OSS-audit informe 109.4): en gem_transport_2 y
// baby_steps_line el fichero declara 2x2 y el original ordena con la rejilla real; la lista sale como la del original.
@(test)
orden_rejilla_ejecucion :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    if folder=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    testing.expect(t,game_open(&cache,folder),"abre el juego")
    Caso :: struct {level:string, chars:[2]u32}
    for c in ([]Caso{{"gem_transport_2",{29360547,46137348}},{"baby_steps_line",{53477649,95420534}}}) {
        p:=puzzle_load(&cache,c.level)
        testing.expectf(t,p!=nil,"carga %s",c.level)
        if p==nil {continue}
        testing.expectf(t,len(p.chars)==2 && p.chars[0]==c.chars[0] && p.chars[1]==c.chars[1],"%s: %v",c.level,p.chars)
        testing.expect_value(t,p.active,c.chars[0])
        puzzle_free(p)
    }
}

// Guion de sonido: aplica una lista de ordenes a un nivel con la misma logica que apply (oss.odin) y escribe, por
// orden, el activo, su casilla, la superficie que pisa y los eventos de sonido que pone en cola. Es lo que la
// grabacion (sonido_grabacion) debe oir. OSS_SONIDO_GUION=<nivel>:<ordenes> (I J K L, Z deshacer, R empezar, C cambiar de personaje).
@(test)
sonido_guion :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    guion:=os.get_env("OSS_SONIDO_GUION",context.temp_allocator)
    if folder=="" || guion=="" {return}
    k:=strings.index_byte(guion,':')
    if k<0 {testing.fail(t);return}
    lv,ordenes:=guion[:k],guion[k+1:]
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    p:=puzzle_load(&cache,lv)
    if p==nil {testing.fail(t);return}
    defer puzzle_free(p)
    // heroe de cada Guy por su malla, como level_draw (sin GPU no se dibuja)
    places:=level_placements(&cache,lv)
    defer delete(places)
    for pl in places {
        if m,ok:=p.sim.movers[pl.pid];ok && m.class=="Guy" && !(pl.pid in p.heroes) {p.heroes[pl.pid]=strings.clone(pl.mesh)}
    }
    fmt.printfln("GUION\t%s\tpersonajes %v\theroes %v",lv,p.chars,p.heroes)
    for c,i in ordenes {
        dir:[3]i32
        switch c {
        case 'I': dir={0,1,0}
        case 'K': dir={0,-1,0}
        case 'J': dir={-1,0,0}
        case 'L': dir={1,0,0}
        case 'Z': dir={0,0,0}
        case 'R': dir={0,0,1}
        case 'C': dir=SWITCH
        case: continue
        }
        sounds_clear(p)
        before:=make(map[u32][3]i32,context.temp_allocator)
        for pid,m in p.sim.movers {before[pid]=m.pos}
        was_done:=p.done
        act0:=p.active
        switch dir {
        case {0,0,0}: if undo(p) {p.undos+=1;p.done=false;sound_queue(p,"key_undo_move")}
        case {0,0,1}: for undo(p) {};p.done=false;sound_queue(p,"key_restart_level")
        case SWITCH: if !p.done {step(p,dir);sound_switch(p)}
        case: step(p,dir);sound_events(p,before,was_done)
        }
        am:=p.sim.movers[p.active]
        movidos:=strings.builder_make(context.temp_allocator)
        for pid,m in p.sim.movers {if before[pid]!=m.pos {fmt.sbprintf(&movidos," %s%v->%v",m.class,before[pid],m.pos)}}
        fmt.printfln("GUION\t%d\t%c\tactivo %d%s\t%v\tpisa %q\tfin %v\teventos %s\tmovidos%s",i,c,p.active,
            act0!=p.active ? " (cambio)" : "",am.pos,footstep_at(&p.footsteps,p.model,am.pos),p.done,
            sounds_text(p),strings.to_string(movidos))
    }
}

// Que evento suena en una grabacion (mirai record con audio): busca cada .wav de assets/oss/sonido dentro del
// audio.wav por correlacion normalizada (a 8 kHz, mono) y resta el mejor ajuste hasta que no queda ninguno por
// encima del umbral (matching pursuit). Escribe una linea por sonido hallado: segundo de inicio, evento y
// correlacion. OSS_SONIDO_WAV=<audio.wav> [OSS_SONIDO_FILTRO=<prefijo,prefijo>]
// [OSS_SONIDO_UMBRAL=0.6] [OSS_SONIDO_CABEZA=0.3]. mirai record mezcla el audio por fotograma: el inicio sale
// redondeado a 1/fps.
@(test)
sonido_grabacion :: proc(t:^testing.T) {
    wav_path:=os.get_env("OSS_SONIDO_WAV",context.allocator)
    defer delete(wav_path)
    if wav_path=="" {return}
    DEC :: 6 // 48 kHz -> 8 kHz
    // canal: -1 la media de los canales, 0 el izquierdo, 1 el derecho (las fuentes estereo se buscan de las tres formas:
    // el motor puede no mezclarlas como la media)
    wav_read :: proc(path:string,canal:=-1) -> (mono:[dynamic]f32,ok:bool,chans:int) {
        d,err:=os.read_entire_file_from_path(path,context.allocator)
        if err!=nil {return}
        defer delete(d)
        le16 :: proc(d:[]u8,o:int) -> int {return int(d[o])|int(d[o+1])<<8}
        le32 :: proc(d:[]u8,o:int) -> int {return le16(d,o)|le16(d,o+2)<<16}
        if len(d)<12 || string(d[0:4])!="RIFF" {return}
        fmt_tag,ch,bits:=0,0,0
        q:=12
        for q+8<=len(d) {
            id:=string(d[q:q+4]);n:=le32(d,q+4)
            if id=="fmt " {fmt_tag,ch,bits=le16(d,q+8),le16(d,q+10),le16(d,q+22)}
            if id=="data" {
                body:=d[q+8:min(q+8+n,len(d))]
                frames:=len(body)/(ch*bits/8)
                acc:f32;k:=0
                for f in 0..<frames {
                    s:f32
                    for c in 0..<ch {
                        if canal>=0 && c!=min(canal,ch-1) {continue}
                        o:=(f*ch+c)*bits/8
                        if fmt_tag==3 && bits==32 {s+=transmute(f32)u32(le32(body,o))}
                        else if bits==16 {s+=f32(i16(u16(le16(body,o))))/32768}
                    }
                    acc+=canal>=0 ? s : s/f32(ch);k+=1
                    if k==DEC {append(&mono,acc/DEC);acc=0;k=0}
                }
                ok=true
                chans=ch
                return
            }
            q+=8+n+(n&1)
        }
        return
    }
    fft :: proc(re,im:[]f64,inverse:bool) {
        n:=len(re)
        j:=0
        for i in 1..<n {
            bit:=n>>1
            for j&bit!=0 {j~=bit;bit>>=1}
            j|=bit
            if i<j {re[i],re[j]=re[j],re[i];im[i],im[j]=im[j],im[i]}
        }
        for size:=2;size<=n;size<<=1 {
            ang:=2*math.PI/f64(size)*(inverse ? 1 : -1)
            wr,wi:=math.cos(ang),math.sin(ang)
            for s:=0;s<n;s+=size {
                cr,ci:=1.0,0.0
                for k in 0..<size/2 {
                    a,b:=s+k,s+k+size/2
                    tr:=re[b]*cr-im[b]*ci;ti:=re[b]*ci+im[b]*cr
                    re[b],im[b]=re[a]-tr,im[a]-ti
                    re[a]+=tr;im[a]+=ti
                    cr,ci=cr*wr-ci*wi,cr*wi+ci*wr
                }
            }
        }
        if inverse {for i in 0..<n {re[i]/=f64(n);im[i]/=f64(n)}}
    }
    rec,rok,_:=wav_read(wav_path)
    defer delete(rec)
    if !rok {testing.fail(t);return}
    filtro:=os.get_env("OSS_SONIDO_FILTRO",context.temp_allocator)
    // solo el principio de cada sonido (segundos): un sonido largo se solapa con el siguiente y la grabacion tiene
    // huecos de silencio sueltos; con la cabeza basta para saber cual es
    cabeza:=0.3
    if c:=os.get_env("OSS_SONIDO_CABEZA",context.temp_allocator);c!="" {cabeza=strconv.atof(c)}
    Cand :: struct {name:string,x:[dynamic]f32,norm:f64}
    cands:=make([dynamic]Cand)
    defer {for c in cands {delete(c.name);delete(c.x)};delete(cands)}
    dir:=fmt.tprintf("%s/../../../assets/oss/sonido",#directory) // la prueba no corre en la carpeta del proyecto
    fh,ferr:=os.open(dir)
    if ferr!=nil {testing.fail(t);return}
    infos,_:=os.read_dir(fh,-1,context.temp_allocator)
    os.close(fh)
    for fi in infos {
        if !strings.has_suffix(fi.name,".wav") {continue}
        name:=fi.name[:len(fi.name)-4]
        if filtro!="" {
            keep:=false
            for pre in strings.split(filtro,",",context.temp_allocator) {if strings.has_prefix(name,pre) {keep=true}}
            if !keep {continue}
        }
        for canal in -1..=1 {
            x,ok,ch:=wav_read(fmt.tprintf("%s/%s",dir,fi.name),canal)
            if !ok || len(x)==0 || (canal>=0 && ch<2) {delete(x);if !ok || ch<2 {break};continue}
            if cabeza>0 && len(x)>int(cabeza*8000) {resize(&x,int(cabeza*8000))}
            nn:f64
            for v in x {nn+=f64(v)*f64(v)}
            append(&cands,Cand{canal<0 ? strings.clone(name) : fmt.aprintf("%s[%s]",name,canal==0 ? "L" : "R"),x,math.sqrt(nn)})
        }
    }
    N:=1
    for N<len(rec)*2 {N<<=1}
    res:=make([]f64,len(rec));defer delete(res)
    for v,i in rec {res[i]=f64(v)}
    fmt.printfln("SONIDO\tgrabacion %s: %.2f s, %d candidatos",wav_path,f64(len(rec))/8000,len(cands))
    re_r:=make([]f64,N);im_r:=make([]f64,N);re_c:=make([]f64,N);im_c:=make([]f64,N)
    defer {delete(re_r);delete(im_r);delete(re_c);delete(im_c)}
    cum:=make([]f64,len(rec)+1);defer delete(cum)
    UMBRAL:=0.6
    if u:=os.get_env("OSS_SONIDO_UMBRAL",context.allocator);u!="" {UMBRAL=strconv.atof(u);delete(u)}
    for iter in 0..<60 {
        // espectro del residuo y energia acumulada para normalizar por ventana
        for i in 0..<N {re_r[i]=i<len(res) ? res[i] : 0;im_r[i]=0}
        fft(re_r,im_r,false)
        for v,i in res {cum[i+1]=cum[i]+v*v}
        best_s,best_l:=0.0,0
        best_c:=-1
        scores:=make([]f64,len(cands),context.temp_allocator)
        lags:=make([]int,len(cands),context.temp_allocator)
        for c,ci in cands {
            for i in 0..<N {re_c[i]=i<len(c.x) ? f64(c.x[i]) : 0;im_c[i]=0}
            fft(re_c,im_c,false)
            for i in 0..<N { // R * conj(C)
                a,b,cc,dd:=re_r[i],im_r[i],re_c[i],im_c[i]
                re_c[i],im_c[i]=a*cc+b*dd,b*cc-a*dd
            }
            fft(re_c,im_c,true)
            L:=len(c.x)
            for lag in 0..<len(res)-L/4 {
                e:=cum[min(lag+L,len(res))]-cum[lag]
                if e<1e-9 {continue}
                s:=re_c[lag]/(c.norm*math.sqrt(e))
                if s>scores[ci] {scores[ci]=s;lags[ci]=lag}
            }
            if scores[ci]>best_s {best_s,best_l,best_c=scores[ci],lags[ci],ci}
        }
        if best_c<0 || best_s<UMBRAL {break}
        // otros candidatos casi iguales en el mismo sitio (variantes que suenan igual)
        empates:=strings.builder_make(context.temp_allocator)
        for c,ci in cands {
            if ci!=best_c && scores[ci]>best_s-0.02 && abs(lags[ci]-best_l)<80 {fmt.sbprintf(&empates," =%s(%.3f)",c.name,scores[ci])}
        }
        c:=cands[best_c]
        // resta el ajuste por minimos cuadrados
        dot:f64
        for v,i in c.x {if best_l+i<len(res) {dot+=res[best_l+i]*f64(v)}}
        g:=dot/(c.norm*c.norm)
        for v,i in c.x {if best_l+i<len(res) {res[best_l+i]-=g*f64(v)}}
        sec:=f64(best_l)/8000
        fmt.printfln("SONIDO\t%.3f\t%s\tcorr %.3f\tganancia %.2f%s",sec,c.name,best_s,g,strings.to_string(empates))
        free_all(context.temp_allocator)
    }
}

// Campos de la primera entidad de una clase en un nivel (OSS_CAMPOS=nivel:Clase): nombre, desplazamiento y valor.
@(test)
campos_clase :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    arg:=os.get_env("OSS_CAMPOS",context.temp_allocator)
    if folder=="" || arg=="" {return}
    parts:=strings.split(arg,":",context.temp_allocator)
    if len(parts)!=2 {return}
    lv,class:=parts[0],parts[1]
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",lv)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
        refs:[dynamic]port.Field_Ref
        fst:port.Fields_Stats
        q:=h.records
        for q+10<=len(d) {
            nq:=q+10+int(port.le32(d,q+6))
            defer q=nq
            cls:=int(port.le16(d,q+4))
            if cls>=len(h.classes) || h.classes[cls]!=class {continue}
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            for r in refs {
                v:=d[r.vstart:r.vend]
                if r.leaf.tag==port.T_FLOAT && len(v)==4 {fmt.printfln("CAMPO\t%s\t0x%x\t%v",r.leaf.name,r.leaf.off,transmute(f32)port.le32(v,0))}
                else {fmt.printfln("CAMPO\t%s\t0x%x\ttag%d\t%x",r.leaf.name,r.leaf.off,r.leaf.tag,v[:min(len(v),32)])}
            }
            return
        }
    }
}

// Orden de los bloques de L0 (OSS_ORDEN=nivel): para los registros mayores, la discontinuidad media entre bloques
// vecinos (log de la luminancia en el borde) con varias lecturas del orden: filas, Morton y mosaicos de T x T bloques.
@(test)
orden_bloques :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    light:Level_Light
    if !level_light_load(folder,lv,&light) {testing.fail(t);return}
    defer level_light_free(&light)
    Rec :: struct {pid:u32,n:int}
    recs:=make([dynamic]Rec,context.temp_allocator)
    for pid,r in light.records {append(&recs,Rec{pid,r.w*r.h})}
    for i in 0..<len(recs) {for j in i+1..<len(recs) {if recs[j].n>recs[i].n {recs[i],recs[j]=recs[j],recs[i]}}}
    morton :: proc(i:int) -> (x,y:int) {
        for b in uint(0)..<16 {x|=((i>>(2*b))&1)<<b;y|=((i>>(2*b+1))&1)<<b}
        return
    }
    for k in 0..<min(6,len(recs)) {
        r:=light.records[recs[k].pid]
        bw,bh:=r.w/4,r.h/4
        nb:=bw*bh
        blk:=make([][48]f32,nb,context.temp_allocator)
        for bi in 0..<nb {port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(blk[bi][:]),4*3,false)}
        lum :: proc(b:[48]f32,x,y:int) -> f32 {o:=(y*4+x)*3;return math.ln(0.2126*b[o]+0.7152*b[o+1]+0.0722*b[o+2]+1)}
        // place[i] = bloque que va en la casilla i (fila mayor) segun cada orden
        score :: proc(blk:[][48]f32,place:[]int,bw,bh:int) -> f64 {
            s:f64;n:=0
            for y in 0..<bh {for x in 0..<bw {
                a:=place[y*bw+x]
                if a<0 {continue}
                if x+1<bw {b:=place[y*bw+x+1];if b>=0 {for t in 0..<4 {s+=f64(abs(lum(blk[a],3,t)-lum(blk[b],0,t)))};n+=4}}
                if y+1<bh {b:=place[(y+1)*bw+x];if b>=0 {for t in 0..<4 {s+=f64(abs(lum(blk[a],t,3)-lum(blk[b],t,0)))};n+=4}}
            }}
            return n>0 ? s/f64(n) : 0
        }
        // dentro de un bloque, para comparar
        inner:f64;ni:=0
        for b in blk {for t in 0..<4 {inner+=f64(abs(lum(b,1,t)-lum(b,2,t)));ni+=1}}
        place:=make([]int,nb,context.temp_allocator)
        for i in 0..<nb {place[i]=i}
        fmt.printf("ORDEN\t%s\t%d\t%dx%d\tdentro=%.4f\tfilas=%.4f",lv,recs[k].pid,r.w,r.h,inner/f64(ni),score(blk,place,bw,bh))
        for i in 0..<nb {place[i]=i%bh*bw+i/bh} // columnas: el bloque i va a (i/bh, i%bh)
        for i in 0..<nb {place[i]=-1}
        for i in 0..<nb {x,y:=i/bh,i%bh;place[y*bw+x]=i}
        fmt.printf("\tcolumnas=%.4f",score(blk,place,bw,bh))
        for i in 0..<nb {place[i]=-1}
        m:=0
        for i:=0;m<nb && i<1<<24;i+=1 {x,y:=morton(i);if x<bw && y<bh {place[y*bw+x]=m;m+=1}}
        fmt.printf("\tmorton=%.4f",score(blk,place,bw,bh))
        for T in ([]int{2,4,8,16,32}) {
            for i in 0..<nb {place[i]=-1}
            m=0
            tw:=(bw+T-1)/T
            th:=(bh+T-1)/T
            for ty in 0..<th {for tx in 0..<tw {for yy in 0..<T {for xx in 0..<T {
                x,y:=tx*T+xx,ty*T+yy
                if x<bw && y<bh && m<nb {place[y*bw+x]=m;m+=1}
            }}}}
            fmt.printf("\tmosaico%d=%.4f",T,score(blk,place,bw,bh))
        }
        fmt.println()
    }
}

// Como orden_bloques, separando: i -> i+1 (borde derecho de i con el izquierdo de i+1) y, para cada ancho de fila
// candidato k (en bloques), i -> i+k (borde inferior con el superior); da los mejores k.
@(test)
ancho_bloques :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    light:Level_Light
    if !level_light_load(folder,lv,&light) {testing.fail(t);return}
    defer level_light_free(&light)
    shown:=0
    for pid,r in light.records {
        if r.w*r.h<24*24 || shown>=40 || r.variant!=0 {continue}
        shown+=1
        bw,bh:=r.w/4,r.h/4
        nb:=bw*bh
        blk:=make([][48]f32,nb,context.temp_allocator)
        signed:=os.get_env("OSS_FIRMADO",context.temp_allocator)!=""
        neg:=0
        for bi in 0..<nb {
            port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(blk[bi][:]),4*3,signed)
            for v in blk[bi] {if v<0 {neg+=1}}
            if signed {for &v in blk[bi] {v=abs(v)}}
        }
        lum :: proc(b:[48]f32,x,y:int) -> f32 {o:=(y*4+x)*3;return math.ln(0.2126*b[o]+0.7152*b[o+1]+0.0722*b[o+2]+1)}
        fmt.printf("NEG\t%d\t%d\t",neg,nb*48)
        h:f64
        for i in 0..<nb-1 {for t in 0..<4 {h+=f64(abs(lum(blk[i],3,t)-lum(blk[i+1],0,t)))}}
        h/=f64(4*(nb-1))
        hr:f64 // al azar: i con i+nb/2
        for i in 0..<nb/2 {for t in 0..<4 {hr+=f64(abs(lum(blk[i],3,t)-lum(blk[i+nb/2],0,t)))}}
        hr/=f64(4*(nb/2))
        best:[3]int;bs:[3]f64={1e9,1e9,1e9}
        for k in 1..<min(nb/2,4*bw) {
            v:f64
            for i in 0..<nb-k {for t in 0..<4 {v+=f64(abs(lum(blk[i],t,3)-lum(blk[i+k],t,0)))}}
            v/=f64(4*(nb-k))
            for j in 0..<3 {if v<bs[j] {for q:=2;q>j;q-=1 {bs[q]=bs[q-1];best[q]=best[q-1]};bs[j]=v;best[j]=k;break}}
        }
        fmt.printfln("ANCHO\t%d\t%dx%d\tvar=%x\tbw=%d\tderecha=%.4f\tazar=%.4f\tcociente=%.2f\tvertical_mejores=%v %.4v",pid,r.w,r.h,r.variant,bw,h,hr,h/hr,best,bs)
    }
}

// UV de luz frente a la geometria (OSS_ORDEN=nivel): por triangulo, texeles del lightmap por m2 (log); dispersion
// (desviacion tipica, ponderada por area) con uv1 tal cual y con uv1 desplazada un vertice (control). Tambien la
// fraccion de triangulos con UV degeneradas (area < 0,01 texel) y con UV fuera de [0,1].
@(test)
densidad_uv1 :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    light:Level_Light
    if !level_light_load(folder,lv,&light) {testing.fail(t);return}
    defer level_light_free(&light)
    places:=level_placements(&cache,lv)
    shown:=0
    for pl in places {
        r,has:=light.records[pl.pid]
        if !has {continue}
        if os.get_env("OSS_VAR0",context.temp_allocator)!="" {
            if r.w>=100 {fmt.printfln("VAR0\t%s\t%dx%d\tpos=%v\tmat=%s",pl.mesh,r.w,r.h,pl.pos,pl.material)}
            continue
        }
        m,_,uv1,_,ok:=mesh_decode_uv1(folder,pl.mesh)
        if !ok || len(m.indices)<30 {continue}
        stats :: proc(m:mg.Mesh,uv1:[]mg.Vec2,shift:int,w,h:int) -> (sd,degen,out:f64) {
            V:=len(uv1)
            sw,s1,s2:f64
            nt:=0
            for k:=0;k+2<len(m.indices);k+=3 {
                ia,ib,ic:=int(m.indices[k]),int(m.indices[k+1]),int(m.indices[k+2])
                pa,pb,pc:=m.positions[ia],m.positions[ib],m.positions[ic]
                wa:=f64(linalg.length(linalg.cross(pb-pa,pc-pa)))/2
                ua,ub,uc:=uv1[(ia+shift)%V],uv1[(ib+shift)%V],uv1[(ic+shift)%V]
                d1:=(ub-ua)*[2]f32{f32(w),f32(h)};d2:=(uc-ua)*[2]f32{f32(w),f32(h)}
                ta:=f64(abs(d1.x*d2.y-d1.y*d2.x))/2
                nt+=1
                for u in ([3]mg.Vec2{ua,ub,uc}) {if u.x<0 || u.x>1 || u.y<0 || u.y>1 {out+=1;break}}
                if ta<0.01 {degen+=1;continue}
                if wa<1e-6 {continue}
                l:=math.ln(f64(ta/wa))
                sw+=wa;s1+=wa*l;s2+=wa*l*l
            }
            if sw>0 {mu:=s1/sw;sd=math.sqrt(max(0,s2/sw-mu*mu))}
            return sd,degen/f64(max(nt,1)),out/f64(max(nt,1))
        }
        a,da,oa:=stats(m,uv1,0,r.w,r.h)
        b,db,_:=stats(m,uv1,1,r.w,r.h)
        fmt.printfln("UV1\t%s\t%dx%d\ttri=%d\tsd=%.3f\tdegen=%.3f\tfuera=%.3f\tcontrol_sd=%.3f\tcontrol_degen=%.3f",pl.mesh,r.w,r.h,len(m.indices)/3,a,da,oa,b,db)
        shown+=1
        if shown>=25 {break}
    }
}

// Materiales de un nivel (OSS_ORDEN=nivel): por material distinto, su shader, la textura de color que se le encuentra
// y cuantas colocaciones lo usan (las que tienen lightmap aparte).
@(test)
materiales_nivel :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    light:Level_Light
    level_light_load(folder,lv,&light)
    defer level_light_free(&light)
    places:=level_placements(&cache,lv)
    count:=make(map[string][2]int,context.temp_allocator)
    for pl in places {
        _,groups,ok:=mesh_decode(folder,pl.mesh)
        if !ok {continue}
        _,lit:=light.records[pl.pid]
        for g in groups {
            name:=pl.material!="" ? pl.material : g
            c:=count[name]; c[0]+=1; if lit {c[1]+=1}; count[name]=c
        }
    }
    for name,c in count {
        fmt.printfln("MAT\t%s\t%d\t%d\tshader=%s\tcolor=%s",name,c[0],c[1],material_key(&cache,name,[]string{"shader"}),material_color_texture(&cache,name))
    }
    // OSS_MAT_CLAVES=a,b: todas las claves de esos materiales y de sus padres
    if names:=os.get_env("OSS_MAT_CLAVES",context.temp_allocator);names!="" {
        for name in strings.split(names,",",context.temp_allocator) {
            n:=name
            for depth:=0;n!="" && depth<8;depth+=1 {
                def,ok:=cache.materials[n]
                if !ok {fmt.printfln("CLAVE\t%s\tno existe",n);break}
                for k,v in def.keys {fmt.printfln("CLAVE\t%s\t%s\t%s",n,k,v)}
                n=def.parent
            }
        }
    }
}

// Color del mar de un nivel (OSS_ORDEN=nivel): material de la Ocean_Map, tinte, cielo y lo que da level_water.
@(test)
agua_color :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    materials_index(&cache)
    mat,tint,found:=level_ocean(&cache,lv)
    sky:=f32(0)
    if b,ok:=level_entity_buf(&cache,lv,"Sky");ok {sky=transmute(f32)port.le32(b,0x334)}
    fmt.printfln("AGUA\t%s\t%v\t%s\ttinte=%v\tcielo=%v\tdepth_color=%v\tdepth_nits=%v\tfresnel_bias=%v",lv,found,mat,tint,sky,
        key_vec3(&cache,mat,"depth_color",{-1,-1,-1}),key_f32(&cache,mat,"depth_nits",-1),key_f32(&cache,mat,"fresnel_bias",-1))
}

// Caras lisas de pared que tapan las mallas fijas del nivel (wall_covered, WALL_SKIP_COVERED): por nivel, caras de
// arriba y de lado tapadas sobre el total. En boot_cycle_warrior casi todas tienen su malla encima.
@(test)
paredes_tapadas :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.allocator) // no temp: se libera el temp en cada nivel
    defer delete(folder)
    if folder=="" || !WALL_SKIP_COVERED {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    for lv in ([]string{"3d_intro_vanilla","boot_cycle_warrior","dragon_garden","fix_exploit","gem_transport","mirror_4"}) {
        p:=puzzle_load(&cache,lv)
        if p==nil {testing.fail(t);continue}
        places:=level_placements(&cache,lv)
        cov:=wall_covered(&cache,p,places[:])
        tops,sides,ctop,cside:=0,0,0,0
        for c in p.model.walls {
            if (c+port.Cell{0,0,1}) not_in p.model.walls {tops+=1; if cov[{c,0}] {ctop+=1}}
            for d,di in WALL_DIRS {if (c+d) not_in p.model.walls {sides+=1; if cov[{c,i32(di+1)}] {cside+=1}}}
        }
        fmt.printfln("PAREDES %s: arriba %d/%d tapadas, lados %d/%d",lv,ctop,tops,cside,sides)
        if lv=="boot_cycle_warrior" {testing.expect(t,ctop>0,"boot_cycle_warrior tiene caras tapadas")}
        for pl in places {delete(pl.mesh);delete(pl.material)}
        delete(places)
        puzzle_free(p)
        free_all(context.temp_allocator)
    }
}


// Normales de la malla (OSS_MALLA=a,b,...): las calculadas por caras (mesh_decode) frente a las del atributo del juego
// (10:10:10:2 unorm en +12, pasadas a ejes de Mirai): cuantas coinciden (dot > 0,5), cuantas al reves y la media.
@(test)
normales_juego :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    names:=os.get_env("OSS_MALLA",context.temp_allocator)
    if folder=="" || names=="" {return}
    for name in strings.split(names,",",context.temp_allocator) {
        m,_,ok:=mesh_decode(folder,name)
        if !ok {continue}
        g:=mesh_game_normals(folder,name)
        if len(g)!=len(m.normals) {fmt.printfln("NORM\t%s\tsin normales del juego",name);continue}
        same,opp:=0,0
        sum:=f32(0)
        for n,i in m.normals {
            d:=linalg.dot(n,g[i]); sum+=d
            if d>0.5 {same+=1} else if d< -0.5 {opp+=1}
        }
        fmt.printfln("NORM\t%s\tV %d\tiguales %d\tal reves %d\tmedia %.2f",name,len(g),same,opp,sum/f32(max(1,len(g))))
    }
}

// Sondas de luz de un nivel (OSS_ORDEN=nivel): cubos leidos, entidades Light_Probe, escala y la luz hacia arriba y de
// lado en cada sonda (oss_probe.odin).
@(test)
sondas_nivel :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_ORDEN",context.temp_allocator)
    if folder=="" || lv=="" {return}
    probe_mip_major=os.get_env("OSS_SONDA_CARAS",context.temp_allocator)=="" // OSS_SONDA_CARAS: el orden anterior
    defer probe_mip_major=true
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    lp:Level_Probes
    if !level_probes_load(&cache,lv,&lp) {fmt.printfln("SONDA\t%s\tsin sondas",lv);return}
    defer level_probes_free(&lp)
    fmt.printfln("SONDA\t%s\tcubos %d\tentidades %d\tk %.1f\tsol %v hacia %v",lv,len(lp.cubes),len(lp.probes),probe_scale(&lp),lp.sun,lp.to_sun)
    for p in lp.probes {fmt.printfln("SONDA\t%v\tradio %.1f\trebanada %d",p.pos,p.radius,p.slice)}
    for s in 0..<len(lp.cubes) {
        fmt.printfln("CUBO\t%d\tarriba %v\tabajo %v\t+x %v",s,probe_cube(&lp,s,{0,0,1}),probe_cube(&lp,s,{0,0,-1}),probe_cube(&lp,s,{1,0,0}))
        // media de cada cara (indice D3D 0..5) en el mip de 4x4
        for f in 0..<6 {
            m:[3]f32
            for t in lp.cubes[s][f] {m+=t}
            fmt.printfln("CARA\t%d\t%d\t%v",s,f,m/16)
        }
    }
}

// Sondas frente a lightmap (OSS_SONDA_LUZ=nivel): por cada colocacion con lightmap, la luminancia media de su L0 y la
// de probe_light en su posicion con la normal hacia arriba (mismas unidades segun el DXIL: las dos ramas dan %1207).
// Imprime la mediana del cociente sonda / L0; ~1 si el cubo se lee bien.
@(test)
sondas_frente_lightmap :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    lv:=os.get_env("OSS_SONDA_LUZ",context.temp_allocator)
    if folder=="" || lv=="" {return}
    probe_mip_major=os.get_env("OSS_SONDA_CARAS",context.temp_allocator)=="" // OSS_SONDA_CARAS: el orden anterior
    defer probe_mip_major=true
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    lp:Level_Probes
    if !level_probes_load(&cache,lv,&lp) {fmt.printfln("SL\t%s\tsin sondas",lv);return}
    defer level_probes_free(&lp)
    light:Level_Light
    if !level_light_load(folder,lv,&light) {fmt.printfln("SL\t%s\tsin lightmap",lv);return}
    defer level_light_free(&light)
    places:=level_placements(&cache,lv)
    defer {for pl in places {delete(pl.mesh);delete(pl.material)};delete(places)}
    ratios:[dynamic]f32
    defer delete(ratios)
    lum :: proc(c:[3]f32) -> f32 {return 0.2126*c.x+0.7152*c.y+0.0722*c.z}
    // muestras (posicion, L0) y, con OSS_SONDA_PERM, el error medio |ln(sonda / L0)| con cada asignacion de rebanadas
    Muestra :: struct {pos:[3]f32,l0:f32}
    ms:[dynamic]Muestra
    defer delete(ms)
    for pl in places {
        r,ok:=light.records[pl.pid]
        if !ok || r.variant!=0 {continue}
        nb:=(r.w/4)*(r.h/4)
        sum:f64;n:=0
        blk:[48]f32
        for bi in 0..<nb {
            if bi*16+16>len(r.texels) {break}
            port.bcdec_bc6h_float(raw_data(r.texels[bi*16:]),raw_data(blk[:]),4*3,false)
            for i in 0..<16 {sum+=f64(lum({blk[3*i],blk[3*i+1],blk[3*i+2]}));n+=1}
        }
        if n==0 || sum<=0 {continue}
        l0:=f32(sum/f64(n))
        pr:=lum(probe_light(&lp,pl.pos,{0,0,1}))
        append(&ratios,pr/l0)
        append(&ms,Muestra{pl.pos,l0})
    }
    if os.get_env("OSS_SONDA_PERM",context.temp_allocator)!="" && len(lp.probes)<=7 {
        N:=len(lp.probes)
        perm:=make([]int,N,context.temp_allocator)
        for i in 0..<N {perm[i]=i}
        err :: proc(lp:^Level_Probes,ms:[]Muestra) -> (e:f32,med:f32) {
            rs:=make([]f32,len(ms),context.temp_allocator)
            for m,i in ms {
                pr:=0.2126*probe_light(lp,m.pos,{0,0,1}).x+0.7152*probe_light(lp,m.pos,{0,0,1}).y+0.0722*probe_light(lp,m.pos,{0,0,1}).z
                rs[i]=pr/m.l0
                e+=abs(math.ln(max(rs[i],1e-6)))
            }
            slice.sort(rs)
            return e/f32(len(ms)),rs[len(rs)/2]
        }
        Res :: struct {e,med:f32,p:[7]int}
        all:[dynamic]Res
        defer delete(all)
        c:=make([]int,N,context.temp_allocator)
        try :: proc(lp:^Level_Probes,ms:[]Muestra,perm:[]int,all:^[dynamic]Res) {
            for i in 0..<len(perm) {lp.probes[i].slice=perm[i]}
            e,med:=err(lp,ms)
            r:=Res{e=e,med=med}
            for i in 0..<len(perm) {r.p[i]=perm[i]}
            append(all,r)
        }
        try(&lp,ms[:],perm,&all)
        i:=0
        for i<N {
            if c[i]<i {
                if i%2==0 {perm[0],perm[i]=perm[i],perm[0]} else {perm[c[i]],perm[i]=perm[i],perm[c[i]]}
                try(&lp,ms[:],perm,&all)
                c[i]+=1;i=0
            } else {c[i]=0;i+=1}
        }
        fmt.printfln("SL\tidentidad\terror %.2f\tmediana %.2f",all[0].e,all[0].med)
        slice.sort_by(all[:],proc(a,b:Res) -> bool {return a.e<b.e})
        for &r in all[:min(5,len(all))] {fmt.printfln("SL\tperm %v\terror %.2f\tmediana %.2f",r.p[:N],r.e,r.med)}
    }
    slice.sort(ratios[:])
    if len(ratios)==0 {fmt.printfln("SL\t%s\tninguna",lv);return}
    fmt.printfln("SL\t%s\tobjetos %d\tcociente p10 %.2f\tmediana %.2f\tp90 %.2f",lv,len(ratios),ratios[len(ratios)/10],ratios[len(ratios)/2],ratios[len(ratios)*9/10])
}

// Niebla del nivel (OSS_NIEBLA=a,b): los campos de la entidad Fog que usa level_fog, la camara y el agua.
@(test)
niebla_nivel :: proc(t:^testing.T) {
    folder:=os.get_env("OSS_GAME",context.temp_allocator)
    names:=os.get_env("OSS_NIEBLA",context.temp_allocator)
    if folder=="" || names=="" {return}
    cache:OSS_Cache
    defer oss_cache_free(&cache)
    if !game_open(&cache,folder) {testing.fail(t);return}
    f :: proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
    for lv in strings.split(names,",",context.temp_allocator) {
        b,ok:=level_entity_buf(&cache,lv,"Fog")
        if !ok {fmt.printfln("NIEBLA\t%s\tsin Fog",lv);continue}
        gc:=level_camera(&cache,lv)
        fmt.printfln("NIEBLA\t%s\tprof dens %.4f inicio %.1f max %.1f camz %.1f\taltura dens %.4f de %.2f a %.2f\talbedo %v x %.3f\tcamara %v",
            lv,f(b,0x330),f(b,0x33c),f(b,0x340),f(b,0x344),f(b,0x348),f(b,0x354),f(b,0x358),[3]f32{f(b,0x35c),f(b,0x360),f(b,0x364)},f(b,0x368),gc.pos)
    }
}

// Busqueda de la instalacion (oss_install.odin): las bibliotecas de Steam, las carpetas de GOG y lo que encuentra.
// Sin el juego instalado en Steam o GOG, install_find da "" y la prueba solo lo muestra.
@(test)
instalacion_buscar :: proc(t:^testing.T) {
    for lib in steam_libraries() {fmt.printfln("STEAM\t%s",lib)}
    for f in gog_folders() {fmt.printfln("GOG\t%s",f)}
    fmt.printfln("ENCONTRADA\t%q",install_find())
    testing.expect(t,!install_valid(""))
    if folder:=os.get_env("OSS_GAME",context.temp_allocator);folder!="" {testing.expect(t,install_valid(folder))}
}

