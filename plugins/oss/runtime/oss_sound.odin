// Sonido del puzle: cada orden se traduce a los eventos de Wwise que dispara el juego y se reproducen los .sound
// importados de ellos (assets/oss/sonido/<evento>.sound, fuera de git: los genera tools/sonido.sh desde el juego
// instalado, con wwiser y vgmstream; informe 106 de OSS-audit).
//
// Eventos (nombres del juego, resueltos con su hash FNV-1 en los .bnk):
// * el personaje activo anda: char_<heroe>_move (el heroe es el nombre de su malla), el que compone el codigo del
//   movimiento con "char_%_move" (FUN_140288170); las animaciones solo dan char_<heroe>_anim_step al parar;
// * empuja un objeto: push_block (uno por orden, en el primer bloque) y push_mirror; tira de el: pull_block o
//   pull_mirror;
// * no se mueve nada: char_anim_handslap (el golpe de la animacion bumpForward contra lo que bloquea);
// * un objeto que no es un Guy cae y toca suelo: rock_hits_ground; el nivel termina: levelSolved_generic;
// * deshacer y empezar de nuevo: key_undo_move y key_restart_level (en apply);
// * cambiar de personaje: char_<heroe>_activate en el nuevo activo (sound_switch).
// Que suena con cada accion, medido en una grabacion y comparado con el original: docs/sonido-por-accion.md.
package oss

import "core:fmt"
import "core:strings"
import audio "mirai:engine/audio"
import "mirai:core"

// Carpeta de los sonidos importados dentro de assets.
SOUND_FOLDER :: "oss/sonido"

// Un evento en cola y los pasos fijos que faltan para que suene.
Sound_Pending :: struct {
    event: string, // copia propia: oss_sound la libera al reproducirla
    wait:  int,
}

// Pone un evento en la cola, para dentro de `wait` pasos fijos (0: en este mismo paso).
@(private)
sound_queue :: proc(p:^Puzzle,e:string,wait:=0) {append(&p.sounds,Sound_Pending{strings.clone(e),wait})}

sounds_clear :: proc(p:^Puzzle) {
    for s in p.sounds {delete(s.event)}
    clear(&p.sounds)
}

// Los eventos en cola, separados por comas; con +n los que esperan n pasos fijos (para las pruebas).
sounds_text :: proc(p:^Puzzle) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for s,i in p.sounds {
        if i>0 {strings.write_byte(&b,',')}
        strings.write_string(&b,s.event)
        if s.wait>0 {fmt.sbprintf(&b,"+%d",s.wait)}
    }
    return strings.to_string(b)
}

// Cuando suena cada evento de una orden, en pasos fijos (1/60 s, como los fotogramas del original) desde la orden.
// El original los suena en el momento de cada cosa, no todos juntos: el paso al empezar la orden, el empuje cuando
// el bloque empieza a moverse y rock_hits_ground cuando lo que cae llega al suelo. Con un empuje la primera casilla
// de caida llega 35 fotogramas despues de la orden y no 18 como cuando anda uno solo (informe 104 de OSS-audit):
// el bloque arranca unos 17 fotogramas despues del activo. Despues de la primera, una casilla a los 12 fotogramas y
// luego una cada 6. Si todo sonara en el mismo paso, el empuje y el golpe, mas fuertes, taparian el paso
// (docs/sonido-por-accion.md: el motor los reproduce todos, pero la grabacion no deja distinguir el paso).
SOUND_WAIT_PUSH :: 17
SOUND_FALL_ALONE :: 18 // primera casilla de caida si solo anda un movil
SOUND_FALL_PUSHED :: 35 // primera casilla de caida si andan varios (empuje)

// Pasos fijos desde la orden hasta que lo que cae `cells` casillas toca suelo.
sound_wait_land :: proc(cells:i32,several:bool) -> int {
    w:=several ? SOUND_FALL_PUSHED : SOUND_FALL_ALONE
    if cells>1 {w+=12+6*int(cells-2)}
    return w
}

@(private)
sound_events :: proc(p:^Puzzle,before:map[u32][3]i32,was_done:bool) {
    active_moved:=false
    block_pid:=u32(0) // el primer bloque empujado: el juego suena push_block en el (FUN_140249960)
    pushed_block,pushed_mirror:=false,false
    fell:=i32(0) // casillas que baja lo que mas cae
    walked:=0 // moviles que andan en la orden (sin contar la caida)
    for pid,m in p.sim.movers {
        b,ok:=before[pid]
        if !ok || b==m.pos {continue}
        flat:=b.x!=m.pos.x || b.y!=m.pos.y
        if flat {walked+=1}
        if m.class=="Guy" && flat {active_moved=true}
        // empujado: el original elige el evento por el tipo (FUN_140249960): Mirror push_mirror; Guy
        // char_<heroe>_movedByOther, Monster push_monster, Gem push_gem, Promesst_Light promesst_beam_move y los
        // dragones y Rover el suyo (ninguno importado aun: no suenan); el resto, un push_block por orden
        if flat && m.class!="Guy" {
            switch m.class {
            case "Mirror": pushed_mirror=true
            case "Monster","Gem","Promesst_Light","Rover","Baby_Dragon","Friendly_Dragon":
            case: if !pushed_block {pushed_block=true;block_pid=pid}
            }
        }
        // cualquier objeto que no es un Guy y acaba mas abajo toca suelo: rock_hits_ground (FUN_140230c60)
        if m.class!="Guy" && m.pos.z<b.z {fell=max(fell,b.z-m.pos.z)}
    }
    // variante por la superficie (oss_pisadas.odin): <evento>__<superficie>. El juego fija switch_surfacematerial
    // en el objeto que suena (FUN_1401c9220): el paso, en el activo; push_block, en el bloque empujado
    surface_of :: proc(p:^Puzzle,pid:u32) -> string {
        if m,ok:=p.sim.movers[pid];ok {
            s:=footstep_at(&p.footsteps,p.model,m.pos)
            if footstep_known(s) {return s}
        }
        return ""
    }
    with_surface:=proc(e,surf:string) -> string {return surf=="" ? e : fmt.tprintf("%s__%s",e,surf)}
    if active_moved {
        if h,ok:=p.heroes[p.active];ok {sound_queue(p,with_surface(fmt.tprintf("char_%s_move",h),surface_of(p,p.active)))}
    }
    if pushed_block {sound_queue(p,with_surface("push_block",surface_of(p,block_pid)),SOUND_WAIT_PUSH)}
    if pushed_mirror {sound_queue(p,"push_mirror",SOUND_WAIT_PUSH)}
    if !active_moved && !pushed_block && !pushed_mirror {sound_queue(p,"char_anim_handslap")}
    if fell>0 {sound_queue(p,"rock_hits_ground",sound_wait_land(fell,walked>1))}
    if p.done && !was_done {sound_queue(p,"levelSolved_generic")}
}

// Cambio de personaje (FUN_1400a6a30): elige el siguiente y lo activa (FUN_1402d0cf0), lo que llama a FUN_140342130:
// fija el estado de Wwise state_character_selected al heroe y suena char_<heroe>_activate en el. Despues suena
// key_char_toggle, que no tiene audio en los bancos (una LayerCntr sin hijos) y aqui no se pone en cola. Suena aunque
// no haya otro personaje al que pasar (el original activa entonces el mismo).
@(private)
sound_switch :: proc(p:^Puzzle) {
    if h,ok:=p.heroes[p.active];ok {sound_queue(p,fmt.tprintf("char_%s_activate",h))}
}

// Reproduce los eventos pendientes del nivel cargado (sin posicion: el juego oye el puzle desde la camara), cada uno
// cuando acaba su espera.
@(step="fixed",loops="game editor")
oss_sound :: proc(sounds:^audio.Sound_Requests,cache:^OSS_Cache) {
    if sounds==nil || cache==nil || len(cache.puzzles)==0 {return}
    p:=cache.puzzles[0]
    kept:=0
    for &s in p.sounds {
        if s.wait<=0 {
            // ruta armada sin formato: la carpeta es opcional (fuera de git, solo en la maquina que la importo) y el
            // cook no tiene que exigirla ni meterla en un build publicado; sin ella no suena nada
            audio.play(sounds,strings.concatenate({SOUND_FOLDER,"/",s.event,".sound"},context.temp_allocator))
            delete(s.event)
            continue
        }
        s.wait-=1
        p.sounds[kept]=s
        kept+=1
    }
    resize(&p.sounds,kept)
}
