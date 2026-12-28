// Superficie que pisa el personaje, para elegir la variante de Wwise de sus sonidos (switch surfacematerial:
// granite, gravel, hardwood, hollowwood, marble, metal, sand, snow, vegetation; OSS-audit informe 111).
//
// El juego la toma de tres sitios:
// * Audio_Marker.footstep_material (+0x360): una caja (posicion +- props.box_extents, +0x374) con prioridad (+0x370);
//   gana la de mas prioridad que contiene al personaje;
// * Per_Screen_Audio.footstep_material (+0x350): la de su pantalla (Settings.squares_per_screen);
// * Settings.default_footstep_material (+0x4f0): la del nivel.
package oss

import "core:fmt"
import "core:strings"
import port "project:plugins/oss/runtime/port"

Footstep_Box :: struct {
    pos, ext: [3]f32,
    priority: f32,
    material: string,
}

Footstep_Screen :: struct {
    screen:   [2]i32,
    material: string,
}

Level_Footsteps :: struct {
    default: string,
    boxes:   [dynamic]Footstep_Box,
    screens: [dynamic]Footstep_Screen,
}

footsteps_free :: proc(f:^Level_Footsteps) {
    delete(f.default)
    for b in f.boxes {delete(b.material)}
    delete(f.boxes)
    for s in f.screens {delete(s.material)}
    delete(f.screens)
}

// Lee las tres fuentes del .entities del nivel.
footsteps_load :: proc(cache:^OSS_Cache,name:string,lm:^port.Level_Model) -> (f:Level_Footsteps) {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        h,herr:=port.entities_header(d,context.temp_allocator)
        if herr!="" {return}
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
            class:=h.classes[cls]
            str_off:=0
            switch class {
            case "Settings":         str_off=0x4f0
            case "Audio_Marker":     str_off=0x360
            case "Per_Screen_Audio": str_off=0x350
            case: continue
            }
            for &b in buf {b=0}
            if cd,ok:=cache.defaults[class];ok {copy(buf[0:0xb0],cd.undo[:]);copy(buf[0x330:],cd.own)}
            clear(&refs)
            port.walk_entity_fields(&cache.tt,d,q,nq,h.classes,&fst,&refs)
            mat:=""
            for r in refs {
                l:=r.leaf
                if port.is_scalar(l.tag) && l.off>=0 && l.off+l.size<=len(buf) {copy(buf[l.off:l.off+l.size],d[r.vstart:r.vend])}
                // cadena: u64 de longitud y los caracteres
                if l.off==str_off && l.tag==port.T_STRING && r.vend-r.vstart>=8 {
                    n:=int(port.le32(d,r.vstart))
                    if r.vstart+8+n<=r.vend {mat=string(d[r.vstart+8:r.vstart+8+n])}
                }
            }
            if mat=="" {continue}
            ff:=proc(b:[]u8,o:int) -> f32 {return transmute(f32)port.le32(b,o)}
            pos:=[3]f32{ff(buf,0),ff(buf,4),ff(buf,8)}
            switch class {
            case "Settings":
                delete(f.default)
                f.default=strings.clone(mat)
            case "Audio_Marker":
                append(&f.boxes,Footstep_Box{pos,{ff(buf,0x374),ff(buf,0x378),ff(buf,0x37c)},ff(buf,0x370),strings.clone(mat)})
            case "Per_Screen_Audio":
                c:=port.Cell{i32(pos.x+0.5),i32(pos.y+0.5),i32(pos.z+0.5)}
                append(&f.screens,Footstep_Screen{port.screen_of(lm,c),strings.clone(mat)})
            }
        }
        return
    }
    return
}

// Superficie en una casilla ("" si el nivel no dice ninguna).
footstep_at :: proc(f:^Level_Footsteps,lm:^port.Level_Model,c:[3]i32) -> string {
    p:=[3]f32{f32(c.x),f32(c.y),f32(c.z)}
    best:=""
    best_pri:=f32(-1e30)
    for b in f.boxes {
        inside:=true
        for k in 0..<3 {if abs(p[k]-b.pos[k])>max(b.ext[k],0.5) {inside=false}}
        if inside && b.priority>best_pri {best=b.material;best_pri=b.priority}
    }
    if best!="" {return best}
    sc:=port.screen_of(lm,port.Cell{c.x,c.y,c.z})
    for s in f.screens {if s.screen==sc {return s.material}}
    return f.default
}

// Superficies con variante propia en Wwise (las que importa tools/sonido/importar.py).
FOOTSTEP_SURFACES :: [?]string{"granite","gravel","hardwood","hollowwood","marble","metal","sand","snow","vegetation"}

footstep_known :: proc(s:string) -> bool {
    for k in FOOTSTEP_SURFACES {if k==s {return true}}
    return false
}
