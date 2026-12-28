package oss

import "core:fmt"
import "core:strings"
import audio "mirai:engine/audio"
import "mirai:core"

SOUND_FOLDER :: "oss/sonido"

Sound_Pending :: struct {
    event: string,
    wait:  int,
}

@(private)
sound_queue :: proc(p:^Puzzle,e:string,wait:=0) {append(&p.sounds,Sound_Pending{strings.clone(e),wait})}

sounds_clear :: proc(p:^Puzzle) {
    for s in p.sounds {delete(s.event)}
    clear(&p.sounds)
}

sounds_text :: proc(p:^Puzzle) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for s,i in p.sounds {
        if i>0 {strings.write_byte(&b,',')}
        strings.write_string(&b,s.event)
        if s.wait>0 {fmt.sbprintf(&b,"+%d",s.wait)}
    }
    return strings.to_string(b)
}

SOUND_WAIT_PUSH :: 17
SOUND_FALL_ALONE :: 18
SOUND_FALL_PUSHED :: 35

sound_wait_land :: proc(cells:i32,several:bool) -> int {
    w:=several ? SOUND_FALL_PUSHED : SOUND_FALL_ALONE
    if cells>1 {w+=12+6*int(cells-2)}
    return w
}

@(private)
sound_events :: proc(p:^Puzzle,before:map[u32][3]i32,was_done:bool,dead_before:map[u32]bool=nil) {
    active_moved:=false
    block_pid:=u32(0)
    pushed_block,pushed_mirror:=false,false
    pushed_other:=make(map[string]bool,context.temp_allocator)
    fell:=i32(0)
    walked:=0
    for pid,m in p.sim.movers {
        b,ok:=before[pid]
        if !ok || b==m.pos {continue}
        flat:=b.x!=m.pos.x || b.y!=m.pos.y
        if flat {walked+=1}
        if m.class=="Guy" && flat {active_moved=true}
        if flat && m.class!="Guy" {
            switch m.class {
            case "Mirror": pushed_mirror=true
            case "Monster": pushed_other["push_monster"]=true
            case "Gem": pushed_other["push_gem"]=true
            case "Promesst_Light": pushed_other["promesst_beam_move"]=true
            case "Baby_Dragon","Friendly_Dragon": pushed_other["gargoyle_movedByOther"]=true
            case "Rover":
            case: if !pushed_block {pushed_block=true;block_pid=pid}
            }
        }
        if flat && m.class=="Guy" && pid!=p.active {
            if h,hok:=p.heroes[pid];hok {pushed_other[fmt.tprintf("char_%s_movedByOther",h)]=true}
        }
        if m.class=="Guy" && m.dead && dead_before!=nil && !dead_before[pid] {
            if h,hok:=p.heroes[pid];hok {pushed_other[fmt.tprintf("char_%s_dead",h)]=true}
        }
        if m.class!="Guy" && m.pos.z<b.z {fell=max(fell,b.z-m.pos.z)}
    }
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
    for e in pushed_other {sound_queue(p,e,strings.has_suffix(e,"_dead") ? 0 : SOUND_WAIT_PUSH)}
    if !active_moved && !pushed_block && !pushed_mirror && len(pushed_other)==0 {sound_queue(p,"char_anim_handslap")}
    if fell>0 {sound_queue(p,"rock_hits_ground",sound_wait_land(fell,walked>1))}
    if p.done && !was_done {sound_queue(p,"levelSolved_generic")}
}

@(private)
sound_switch :: proc(p:^Puzzle) {
    if h,ok:=p.heroes[p.active];ok {sound_queue(p,fmt.tprintf("char_%s_activate",h))}
}

@(step="fixed",loops="game editor")
oss_sound :: proc(sounds:^audio.Sound_Requests,cache:^OSS_Cache) {
    if sounds==nil || cache==nil || len(cache.puzzles)==0 {return}
    p:=cache.puzzles[0]
    kept:=0
    for &s in p.sounds {
        if s.wait<=0 {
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
