package oss

// Juego guardado (C6), como rf1-mirai (rf_save.odin): un slot del motor guarda entidades y componentes, no
// storages, y el puzle vive en OSS_Cache. OSS_Save_Link.save_prepare escribe, justo antes de capturar, un
// OSS_Level_Save en cada entidad OSS_Level: el nivel y la lista de ordenes dadas desde su inicio (lo que queda tras
// los deshacer). Al cargar, oss_levels encuentra el OSS_Level_Save, arma el nivel desde su .entities y repite las
// ordenes: la simulacion es determinista, asi que llega al mismo estado. Despues quita el componente.

import "mirai:core"
import "mirai:std/base"

SAVE_VERSION :: u32(1)
SAVE_MOVES :: 4096 // ordenes por nivel

@(component,description="Las ordenes dadas en un nivel de Order of the Sinking Star, en un juego guardado.")
OSS_Level_Save :: struct {
    version:u32 `mirai:"readonly"`,
    name:[64]u8 `mirai:"text,readonly"`,
    count:u32 `mirai:"readonly"`,
    moves:[SAVE_MOVES]u8 `mirai:"hidden"`, // 0 +x, 1 -x, 2 +y, 3 -y, 4 cambio de personaje
}

@(storage)
OSS_Save_Link :: struct {
    cache:^OSS_Cache `mirai:"transient"`,
}

move_code :: proc(d:[3]i32) -> u8 {
    switch d {
    case {1,0,0}: return 0
    case {-1,0,0}: return 1
    case {0,1,0}: return 2
    case SWITCH: return 4
    }
    return 3
}

move_dir :: proc(c:u8) -> [3]i32 {
    switch c {
    case 0: return {1,0,0}
    case 1: return {-1,0,0}
    case 2: return {0,1,0}
    case 4: return SWITCH
    }
    return {0,-1,0}
}

oss_save_link_save_prepare :: proc(link:^OSS_Save_Link,w:core.World_Ref) -> bool {
    if link==nil || link.cache==nil {return true}
    saves:=core.world_table_of(w,OSS_Level_Save)
    if saves==nil {return false}
    for p in link.cache.puzzles {
        s:=new(OSS_Level_Save,context.temp_allocator)
        s.version=SAVE_VERSION
        base.text_set(s.name[:],p.name)
        n:=min(len(p.moves_log),SAVE_MOVES)
        s.count=u32(n)
        for i in 0..<n {s.moves[i]=p.moves_log[i]}
        if row:=core.row_of(saves,p.entity);row>=0 {
            core.edit_at(saves,row)^=s^
        } else if !core.add(saves,p.entity,s^) {
            return false
        }
    }
    return true
}
