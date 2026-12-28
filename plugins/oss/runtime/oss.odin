// oss - los niveles de Order of the Sinking Star dentro de Mirai.
//
// La logica del puzle y los lectores de formatos vienen del port en Odin (OSS-audit/port, copiados sin
// cambios en runtime/port), verificados contra el juego original con el arnes (informes 76-85):
// terreno (Wall_Set) igual al original en 976/976 niveles, primer movimiento y paseos de 8 pasos.
//
// Una entidad con OSS_Level nombra un nivel de levels.package. El paso oss_levels lo lee y arma su modelo
// (terreno, entidades y moviles); oss.command(...) aplica una orden de movimiento con las reglas del port.
// El dibujo (mallas y texturas del juego como mallas de Mirai) va aparte (ver README del proyecto).
package oss

import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import render "mirai:engine/render"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import "mirai:std/base"
import port "project:plugins/oss/runtime/port"

// la disposicion de los campos de cada clase y sus valores por defecto (port/schema.odin): el .exe no se lee
SCHEMA_TSV :: #load("port/esquema.tsv", string)

// Un nivel del juego: su nombre dentro de levels.package, p. ej. 3d_intro_heroes.
@(component)
OSS_Level :: struct {
    name:[64]u8 `mirai:"text"`,
    back:[64]u8 `mirai:"text"`, // nivel al que se vuelve al terminar un puzle (sus salidas no tienen destino)
}

// Juego solo, para grabar (mirai record no recibe teclas): cada `every` pasos fijos da la siguiente orden de
// `moves` (I J K L como las teclas, Z deshacer, R empezar de nuevo, C cambiar de personaje, . esperar).
@(component,description="Da ordenes al puzle de Order of the Sinking Star sin teclado, para grabar: I J K L, Z, R, C (cambiar de personaje) y . (esperar).")
OSS_Demo :: struct {
    moves: [64]u8 `mirai:"text"`,
    every: i32,
}

// Una camara que se coloca como la camara principal del nivel cargado (Camera_Control del juego).
@(component,description="Coloca esta camara donde la camara principal del nivel de Order of the Sinking Star que se carga.")
OSS_Camera :: struct {
    follow: bool, // reservado
}

// Lo que se ve del puzle desde fuera (escenarios, interfaz): el personaje activo, su casilla en ejes del
// juego, las ordenes dadas y las deshechas.
@(component)
OSS_Status :: struct {
    active: u32,
    cell:   [3]i32,
    moves:  i32,
    undos:  i32,
    done:   bool, // todos los personajes sobre una Door: el nivel termino (informe 92)
    shown:  [3]f32, // donde se ve la malla del activo (ejes de Mirai), con la animacion del paso
}

// commands_add sólo AÑADE un componente que falta: no actualiza uno que ya está (por eso el estado y las
// recolocaciones no se veian despues de la primera orden; informe 91). Se escribe por la tabla.
@(private)
status_write :: proc(p:^Puzzle,commands:core.Commands,statuses:^core.Table(OSS_Status)) {
    c,_:=position(p,p.active)
    v:=OSS_Status{active=p.active,cell=c,moves=i32(len(p.history)),undos=p.undos,done=p.done}
    if vis,ok:=p.visuals[p.active];ok {v.shown=vis.shown}
    if statuses!=nil {
        if row:=core.edit(statuses,p.entity);row!=nil {row^=v;return}
    }
    core.commands_add(commands,p.entity,v)
}

// Donde esta instalado el juego (la carpeta con data/ y sinking_star.exe). Vacio: la carpeta
// "Order of the Sinking Star" dentro del proyecto (un junction a la instalacion, fuera de git).
@(storage,life="machine")
OSS_Game :: struct {
    folder:[260]u8 `mirai:"text"`,
}

Puzzle :: struct {
    entity: core.Entity,
    name:   string,
    model:  ^port.Level_Model,
    sim:    port.Sim,
    active: u32,
    chars:  [dynamic]u32,
    children: [dynamic]core.Entity, // lo que dibuja level_draw
    visuals:  map[u32]Visual,       // entidad de cada movil, para recolocarla
    history:  [dynamic]Snapshot,    // deshacer propio del port: el estado antes de cada orden
    moves_log: [dynamic]u8,         // las ordenes vigentes desde el inicio (para el juego guardado)
    drawn:  bool,
    undos:  i32,
    failed: bool,
    source: string, // el nombre que pide OSS_Level (name puede ser otro tras cruzar una Door)
    back:   string, // OSS_Level.back
    next:   string, // nivel al que pasar: target_level de la Door, o back
    done:   bool,
    anim:   int, // paso de la animacion en curso (level_animate)
    demo_tick: int, // pasos fijos contados para OSS_Demo
    heroes: map[u32]string,   // malla (= heroe) de cada Guy, para sus eventos de sonido
    sounds: [dynamic]Sound_Pending, // eventos de sonido pendientes, cada uno con su espera (oss_sound.odin)
    footsteps: Level_Footsteps, // superficie que se pisa, para la variante del sonido (oss_pisadas.odin)
}

@(storage,life="world_host")
OSS_Cache :: struct {
    folder:   string,
    data:     []u8,         // levels.package
    pkg:      port.Package,
    tt:       port.Type_Table,
    defaults: map[string]port.Class_Default,
    puzzles:  [dynamic]^Puzzle,
    meshes:   map[string]base.Asset_Id, // mallas del juego ya generadas, por nombre
    materials: map[string]Material_Def,  // .material del juego por nombre (oss_tex.odin)
    mat_ids:  map[string]base.Asset_Id,
    tex_ids:  map[string]base.Asset_Id,
    atlases:  map[string]Light_Atlas,   // atlas de luz horneada de cada nivel (oss_light.odin), por nombre
    ground:   map[string]u32,           // ranuras con OSS_Ground de cada malla propia de colocacion (bits)
    mat_data: []u8,
    mat_loaded: bool,
}

oss_cache_free :: proc(cache:^OSS_Cache) {
    for p in cache.puzzles {puzzle_free(p)}
    delete(cache.puzzles)
    delete(cache.data)
    delete(cache.folder)
}

@(private)
puzzle_free :: proc(p:^Puzzle) {
    delete(p.sim.movers)
    delete(p.chars)
    delete(p.children)
    delete(p.visuals)
    for &h in p.history {snapshot_free(&h)}
    delete(p.history)
    delete(p.moves_log)
    for _,h in p.heroes {delete(h)}
    delete(p.heroes)
    sounds_clear(p)
    delete(p.sounds)
    footsteps_free(&p.footsteps)
    free(p.model)
    delete(p.name)
    delete(p.source)
    delete(p.back)
    delete(p.next)
    free(p)
}

Move_Request :: struct {
    level: core.Entity,
    dir:   [3]i32, // (0,0,0): deshacer
}

Snapshot :: struct {
    movers: map[u32]port.Mover,
    lilies: map[u32]port.Lily_State,
    frame:  int,
    active: u32,
}

@(private)
snapshot_take :: proc(p:^Puzzle) -> (s:Snapshot) {
    for k,v in p.sim.movers {s.movers[k]=v}
    for k,v in p.sim.lilies {s.lilies[k]=v}
    s.frame=p.sim.frame
    s.active=p.active
    return
}

@(private)
snapshot_free :: proc(s:^Snapshot) {delete(s.movers);delete(s.lilies)}

// Deshace la ultima orden (vuelve al estado anterior); false si no hay nada que deshacer.
undo :: proc(p:^Puzzle) -> bool {
    if len(p.history)==0 {return false}
    s:=pop(&p.history)
    if len(p.moves_log)>0 {pop(&p.moves_log)}
    delete(p.sim.movers);delete(p.sim.lilies)
    p.sim.movers,p.sim.lilies,p.sim.frame,p.active=s.movers,s.lilies,s.frame,s.active
    return true
}

// Orden de cambiar de personaje (CharacterSwitch): no es una direccion; en step, el historial y el juego guardado.
SWITCH :: [3]i32{0,0,-1}

// El personaje al que pasa el cambio (FUN_1400a6a30, game/character_switch.jai): el siguiente de la lista de
// personajes (p.chars, la lista del original en manager+0x4230) tras el activo, dando la vuelta, saltando los que no
// pueden recibir ordenes; si no hay otro, el mismo. El original pregunta a FUN_14028bff0 si se puede elegir; aqui se
// saltan los que ya no estan, los muertos y los atascados en un teletransporte (informe 95 de OSS-audit).
// Leido en el .exe (FUN_1400a6a30 -> FUN_14028bff0 -> FUN_140316240): recorre las casillas de manager+0x4228 desde la
// activa + 1 dando la vuelta y se queda con la primera cuyo grupo (Guy.turn_order_id +0x360) tiene un Guy sin DEAD
// (status_flags +0x5c bit 1); FUN_140316240 salta ademas los TRANSMUTING (0x20) con su fundido a 0 (el teletransporte)
// y los ocultos (flags +0x28: 0x2000000 sin 0x4000000, o bit 29 sin 0x2000000). FALLING no cuenta: el que cae se puede
// elegir (como aqui). FUN_14022c8c0 da el tipo por el nombre (castaway 1, druid 2, cleric 3, thief 4, warrior 5,
// wizard 6, bard 7, moonman 8, trader 9, queen 10, warrior_alt 11, wizard_alt 12, cleric_alt 13, castaway_alt 14,
// trader_alt 15, moonman_alt 16, thief_alt 17).
char_next :: proc(p:^Puzzle) -> u32 {
    n:=len(p.chars)
    if n==0 {return p.active}
    at:=-1
    for c,i in p.chars {if c==p.active {at=i;break}}
    for k in 1..<n+1 {
        c:=p.chars[(at+k+n)%n] // at = -1 (el activo no esta en la lista): empieza por el primero
        if c==p.active {break}
        if m,ok:=p.sim.movers[c];ok && !m.dead && !m.stuck {return c}
    }
    return p.active
}

// Aplica una orden guardando antes el estado para deshacer: moverse en dir o, con SWITCH, cambiar de personaje (en
// el port el cambio se deshace como una orden: el estado guardado lleva el activo).
step :: proc(p:^Puzzle,dir:[3]i32) {
    if p.done {return} // el juego no acepta mas ordenes tras terminar el nivel
    append(&p.history,snapshot_take(p))
    append(&p.moves_log,move_code(dir))
    if dir==SWITCH {
        p.active=char_next(p)
        p.sim.cur_active=p.active
        return
    }
    p.active=port.sim_command(&p.sim,p.active,dir,true)
    // fin del nivel (FUN_140342880): con un solo personaje sobre una Door con target_level se pasa a ese nivel;
    // si no, al de vuelta (OSS_Level.back), si lo hay
    if done,target,_:=port.sim_level_exit(&p.sim);done {
        p.done=true
        delete(p.next)
        p.next=strings.clone(target!="" ? target : p.back)
    }
}

// Teclas: I J K L para moverse (las flechas son del movimiento de la plantilla), Z deshacer, R empezar de nuevo, C
// cambiar de personaje (la tecla del juego, data/Gameplay.keymap: C y Gamepad_B CharacterSwitch).
@(actions)
Oss_Action :: enum u8 {Up,Down,Left,Right,Undo,Restart,Switch}

oss_action_defaults :: proc "contextless" () -> [Oss_Action]inp.Action_Bindings {
    return {
        .Up=inp.action_default(.Button,inp.binding_key(.I),inp.binding_gamepad_button(.Dpad_Up)),
        .Down=inp.action_default(.Button,inp.binding_key(.K),inp.binding_gamepad_button(.Dpad_Down)),
        .Left=inp.action_default(.Button,inp.binding_key(.J),inp.binding_gamepad_button(.Dpad_Left)),
        .Right=inp.action_default(.Button,inp.binding_key(.L),inp.binding_gamepad_button(.Dpad_Right)),
        .Undo=inp.action_default(.Button,inp.binding_key(.Z),inp.binding_gamepad_button(.West)),
        .Restart=inp.action_default(.Button,inp.binding_key(.R),inp.binding_gamepad_button(.North)),
        .Switch=inp.action_default(.Button,inp.binding_key(.C),inp.binding_gamepad_button(.East)),
    }
}

// La entrada del jugador: cada tecla es una orden al nivel cargado (en ejes del juego: arriba es +y).
// Lee las teclas de cualquier asiento (seat_pressed sobre cada Seat), en el paso fijo, como rf1-mirai lee las
// suyas (inp.Input_Of con el cuerpo que maneja el asiento). Un asiento existe aunque no maneje un cuerpo.
@(step="fixed",loops="game editor")
oss_input :: proc(actions:inp.Input_Of(Oss_Action),cache:^OSS_Cache,commands:core.Commands,statuses:^core.Table(OSS_Status),transforms:^core.Table(core.Transform),demos:^core.Table(OSS_Demo,.Read)) {
    if cache==nil || len(cache.puzzles)==0 {return}
    p:=cache.puzzles[0]
    if p.anim<=ANIM_STEPS {level_animate(p,commands,transforms);status_write(p,commands,statuses)}
    if demos!=nil && core.count(demos)>0 {
        dm:=core.at(demos,0)
        every:=max(int(dm.every),1)
        moves:=base.text_get(dm.moves[:])
        p.demo_tick+=1
        if p.demo_tick%every==0 {
            k:=p.demo_tick/every-1
            if k<len(moves) {
                dir:[3]i32
                ok:=true
                switch moves[k] {
                case 'I': dir={0,1,0}
                case 'K': dir={0,-1,0}
                case 'J': dir={-1,0,0}
                case 'L': dir={1,0,0}
                case 'Z': dir={0,0,0}
                case 'R': dir={0,0,1}
                case 'C': dir=SWITCH
                case: ok=false
                }
                if ok {apply(p,dir,commands,statuses,transforms)}
            }
        }
    }
    if actions.seats==nil {return}
    for row in 0..<core.count(actions.seats) {
        seat:=core.entity_at(actions.seats,row)
        dir:[3]i32
        switch {
        case inp.seat_pressed(actions,seat,.Up): dir={0,1,0}
        case inp.seat_pressed(actions,seat,.Down): dir={0,-1,0}
        case inp.seat_pressed(actions,seat,.Left): dir={-1,0,0}
        case inp.seat_pressed(actions,seat,.Right): dir={1,0,0}
        case inp.seat_pressed(actions,seat,.Undo): dir={0,0,0}
        case inp.seat_pressed(actions,seat,.Restart): dir={0,0,1}
        case inp.seat_pressed(actions,seat,.Switch): dir=SWITCH
        case: continue
        }
        apply(p,dir,commands,statuses,transforms)
        return
    }
}

// Una orden del jugador al puzle: moverse, deshacer ({0,0,0}), empezar de nuevo ({0,0,1}) o cambiar de personaje
// (SWITCH).
apply :: proc(p:^Puzzle,dir:[3]i32,commands:core.Commands,statuses:^core.Table(OSS_Status),transforms:^core.Table(core.Transform)) {
    before:=make(map[u32][3]i32,context.temp_allocator)
    for pid,m in p.sim.movers {before[pid]=m.pos}
    was_done:=p.done
    switch dir {
    case {0,0,0}: if undo(p) {p.undos+=1;p.done=false;sound_queue(p,"key_undo_move")}
    case {0,0,1}: for undo(p) {};p.done=false;sound_queue(p,"key_restart_level")
    case SWITCH: if !p.done {step(p,dir);sound_switch(p)}
    case: step(p,dir);sound_events(p,before,was_done)
    }
    level_sync(p,commands,transforms)
    status_write(p,commands,statuses)
}

@(storage,queue)
OSS_Move_Requests :: struct {queue:core.Queue(Move_Request)}

// Pide un movimiento del personaje activo del nivel: dir es (1,0,0), (-1,0,0), (0,1,0) o (0,-1,0).
command :: proc(requests:^OSS_Move_Requests,level:core.Entity,dir:[3]i32) {
    core.push(&requests.queue,Move_Request{level,dir})
}

// Abre el juego (paquete de niveles y tabla de tipos del .exe). Sin GPU: lo usan las pruebas.
game_open :: proc(cache:^OSS_Cache,folder:string) -> bool {
    if cache.folder==folder && cache.data!=nil {return true}
    data,derr:=os.read_entire_file_from_path(fmt.tprintf("%s/data/levels.package",folder),context.allocator)
    if derr!=nil {return false}
    p,perr:=port.package_open(data,context.allocator)
    if perr!="" {delete(data);return false}
    tt,defs,sok:=port.schema_load(SCHEMA_TSV)
    if !sok {delete(data);return false}
    cache.data,cache.pkg,cache.tt,cache.defaults=data,p,tt,defs
    cache.folder=strings.clone(folder)
    return true
}

// Arma el modelo de un nivel por su nombre. El activo es el primero de la lista de personajes que arma el
// port (port.char_list: con la rejilla de ejecucion, la lista igual a la del original en 993 de 994 niveles y el activo en 994; informes 89 y 109).
puzzle_load :: proc(cache:^OSS_Cache,name:string) -> ^Puzzle {
    for e in cache.pkg.entries {
        if !strings.has_suffix(e.name,fmt.tprintf("/%s.entities",name)) {continue}
        d:=cache.pkg.data[int(e.offset):int(e.offset+e.size)]
        p:=new(Puzzle)
        p.name=strings.clone(name)
        p.model=new(port.Level_Model)
        m,ok:=port.level_model(&cache.tt,d,cache.defaults)
        if !ok {puzzle_free(p);return nil}
        p.model^=m
        p.sim=port.sim_make(p.model)
        p.sim.fall_cells=11
        p.sim.fall_more=15
        // Settings.falling_rate (OSS-audit informe 109): caidas mas lentas en algunos niveles (0,3-0,8)
        if m.falling_rate>0 && m.falling_rate!=1 {
            p.sim.fall_cells=port.fall_schedule(18,m.falling_rate,f32(port.FALL_READ))
            p.sim.fall_more=i32(math.floor(15*m.falling_rate+0.5))
        }
        p.sim.step_frames=90
        // rejilla de ejecucion del original para el orden de personajes (oss_rejilla.odin; informe 109.4)
        port.char_list_sy=runtime_squares_y(name)
        chars:=port.char_list(&cache.tt,d,cache.defaults)
        port.char_list_sy=-1
        p.chars=chars
        p.sim.chars=p.chars[:]
        if len(chars)>0 {p.active=chars[0]}
        p.footsteps=footsteps_load(cache,name,p.model)
        return p
    }
    return nil
}

// Posicion de una entidad movil del puzle (Guy, Rock, Mirror, Gem, Promesst_Light).
position :: proc(p:^Puzzle,pid:u32) -> (c:[3]i32,ok:bool) {
    m,has:=p.sim.movers[pid]
    if !has {return}
    return m.pos,true
}

@(private)
game_folder :: proc(game:core.Ref(OSS_Game),app:^host.App) -> string {
    if game.ptr!=nil {
        if f:=base.text_get(game.folder[:]);f!="" {return strings.clone(f,context.temp_allocator)}
    }
    root:=app!=nil?app.root:"."
    local:=fmt.tprintf("%s/%s",root,GAME_FOLDER_NAME)
    if install_valid(local) {return local}
    if found:=install_find();found!="" {return found} // Steam or GOG (oss_install.odin)
    return local
}

// Carga cada OSS_Level nuevo y aplica las ordenes de movimiento pendientes.
@(step="fixed",loops="game editor")
oss_levels :: proc(
    cache:^OSS_Cache,game:core.Ref(OSS_Game),app:^host.App,assets:^host.Assets,commands:core.Commands,
    levels:^core.Table(OSS_Level,.Read),requests:^OSS_Move_Requests,problems:^core.Problems,
    statuses:^core.Table(OSS_Status),transforms:^core.Table(core.Transform),
    saves:^core.Table(OSS_Level_Save),link:^OSS_Save_Link,
    cameras:^core.Table(OSS_Camera,.Read),exposures:^core.Table(render.View_Volume),
) {
    if cache==nil {return}
    if link!=nil {link.cache=cache}
    for i:=len(cache.puzzles)-1;i>=0;i-=1 {
        if !core.has(levels,cache.puzzles[i].entity) {
            for c in cache.puzzles[i].children {core.commands_destroy(commands,c)}
            puzzle_free(cache.puzzles[i]);ordered_remove(&cache.puzzles,i)
        }
    }
    for row in 0..<core.count(levels) {
        e:=core.entity_at(levels,row)
        v:=core.at(levels,row)
        name:=base.text_get(v.name[:])
        held:^Puzzle
        for p in cache.puzzles {if p.entity==e {held=p;break}}
        load:=name
        if held!=nil && held.source==name {
            if held.next=="" {continue}
            load=strings.clone(held.next,context.temp_allocator) // se cruzo una salida: el mismo OSS_Level pasa al nivel siguiente
        }
        if held!=nil { // cambio de nivel: se borra lo dibujado del anterior
            for c in held.children {core.commands_destroy(commands,c)}
            for p,i in cache.puzzles {if p==held {ordered_remove(&cache.puzzles,i);break}}
            puzzle_free(held)
        }
        if name=="" {continue}
        folder:=game_folder(game,app)
        if !game_open(cache,folder) {
            core.report(problems,e,"oss_game","no se encontro data/levels.package en %q: pone la carpeta del juego en OSS_Game.folder o un junction en el proyecto",folder)
            continue
        }
        p:=puzzle_load(cache,load)
        if p==nil {
            core.report(problems,e,"oss_level","no hay un nivel %q en levels.package",load)
            continue
        }
        p.entity=e
        p.source=strings.clone(name)
        p.back=strings.clone(base.text_get(v.back[:]))
            append(&cache.puzzles,p)
        if assets!=nil {
            n:=level_draw(cache,assets,commands,p)
            p.drawn=true
            status_write(p,commands,statuses)
            if gc:=level_camera(cache,p.name);gc.found && cameras!=nil && transforms!=nil {
                for crow in 0..<core.count(cameras) {
                    ce:=core.entity_at(cameras,crow)
                    if t:=core.edit(transforms,ce);t!=nil {t^=camera_transform(gc)}
                    if exposures!=nil {
                        if x:=core.edit(exposures,ce);x!=nil {x.exposure=camera_exposure(gc)}
                        else {v:=render.VIEW_VOLUME_DEFAULT;v.exposure=camera_exposure(gc);core.commands_add(commands,ce,v)}
                    }
                }
            }
            if n==0 {core.report(problems,e,"oss_draw","el nivel %q no dio ninguna malla",name)}
        }
    }
    // un juego guardado recien cargado: se rehace el nivel y se repiten sus ordenes
    if saves!=nil {
        for row:=core.count(saves)-1;row>=0;row-=1 {
            e:=core.entity_at(saves,row)
            sv:=core.at(saves,row)
            for p in cache.puzzles {
                if p.entity!=e || p.name!=base.text_get(sv.name[:]) {continue}
                for undo(p) {}
                for i in 0..<int(min(sv.count,SAVE_MOVES)) {step(p,move_dir(sv.moves[i]))}
                level_sync(p,commands,transforms)
                status_write(p,commands,statuses)
            }
            core.remove(saves,e)
        }
    }
    if requests!=nil {
        for r in core.take(&requests.queue) {
            for p in cache.puzzles {
                if p.entity==r.level {apply(p,r.dir,commands,statuses,transforms)}
            }
        }
    }
}
