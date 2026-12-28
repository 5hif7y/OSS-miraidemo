package game

import "core:math/linalg"
import "mirai:core"
import abilities "plugins:abilities/runtime"
import destruct "plugins:destruct/runtime"
import inp "mirai:engine/input"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"
import save "mirai:engine/save"
import scene "mirai:engine/scene"
import "mirai:std/base"


HIT_RADIUS :: f32(0.6)
HIT_DAMAGE :: f32(6)
HIT_IMPULSE :: f32(40)
SHATTER_RADIUS :: f32(3)
SAVE_SLOT :: "quick"

@(component)
Player :: struct {}

ATTRIBUTE_ENERGY :: abilities.Ability_Attribute(1)
ATTRIBUTE_SPEED :: abilities.Ability_Attribute(2)
ATTRIBUTE_JUMP :: abilities.Ability_Attribute(3)
ATTRIBUTE_ACCELERATION :: abilities.Ability_Attribute(4)
ATTRIBUTE_ROUNDS :: abilities.Ability_Attribute(5)
ATTRIBUTE_HEALTH :: abilities.Ability_Attribute(6)

TAG_HEAD :: scene.Tag(0)

@(component)
Loadout :: struct {
    weapon:core.Entity,
}

@(component)
Ledge_Jump :: struct {
    ability:core.Record(abilities.Ability),
    reach:f32 `mirai:"min=0,unit=m"`,
    drop:f32 `mirai:"min=0,unit=m"`,
}
LEDGE_JUMP_DEFAULT :: Ledge_Jump{reach=1.5,drop=1.9}

@(component,shared)
Status :: struct {
    message:[48]u8 `mirai:"text"`,
    hits:i32,
}

@(actions)
Action :: enum u8 {Fire,Reload,Use,Save,Load}

action_defaults :: proc "contextless" () -> [Action]inp.Action_Bindings {
    return {
        .Fire=inp.button(.Mouse_Left,.Right_Trigger),
        .Reload=inp.action_default(.Button,inp.binding_key(.T)),
        .Use=inp.action_default(.Button,inp.binding_key(.E)),
        .Save=inp.action_default(.Button,inp.binding_key(.F5)),
        .Load=inp.action_default(.Button,inp.binding_key(.F9)),
    }
}

@(private="file")
status_show :: proc(statuses:^core.Table(Status),message:string,hit:=false) {
    for &status in core.writable(statuses) {
        base.text_set(status.message[:],message)
        if hit {status.hits+=1}
    }
}

@(step="fixed")
game_equip :: proc(loadouts:^core.Table(Loadout,.Read),wielded:^core.Table(abilities.Ability_Wielded,.Read),requests:^abilities.Ability_Requests) {
    it:=core.rows(loadouts)
    for e,loadout in core.each(&it) {
        weapon:=loadout.weapon
        if held,_:=core.get(wielded,weapon);weapon!=core.NONE && held.wielder!=e {abilities.ability_wield(requests,weapon,e)}
    }
}

@(step="fixed",server)
game_shots :: proc(shots:core.Ref(abilities.Ability_Events),damage:^destruct.Destruct_Requests) {
    for event in shots.items {
        if event.kind!=.Hit || event.distance<=0 {continue}
        along:=linalg.normalize0(event.point-event.origin)
        destruct.damage(damage,event.target,event.point,HIT_RADIUS,HIT_DAMAGE,along*HIT_IMPULSE)
    }
}

@(step="fixed",server)
game_shatter :: proc(used:core.Ref(scene.Interaction_Events),aims:inp.Aims,damage:^destruct.Destruct_Requests) {
    for event in used.items {
        if event.kind!=.Completed {continue}
        wall,placed:=core.get(aims.worlds,event.target)
        if !placed {continue}
        _,ahead,_,_:=inp.aim(aims,event.actor)
        destruct.damage(damage,event.target,wall.position,SHATTER_RADIUS,HIT_DAMAGE*8,ahead*HIT_IMPULSE*4)
    }
}

@(step="fixed")
game_ledge_jump :: proc(
    jumpers:^core.Table(Ledge_Jump,.Read),grounds:^core.Table(phys.Character_State,.Read),motions:^core.Table(core.Motion,.Read),
    walk_actions:inp.Input_Of(locomotion.Walk_Action),physics:core.Ref(phys.Physics_State),requests:^abilities.Ability_Requests,
) {
    it:=core.rows(jumpers)
    for e,ledge in core.each(&it) {
        ground,_:=core.get(grounds,e)
        if !ground.standing || !inp.pressed(walk_actions,e,.Jump) {continue}
        capsule,made:=phys.character_capsule(physics,e)
        motion,_:=core.get(motions,e)
        if made && locomotion.ledge_ahead(physics,capsule,motion.linear-ground.ground_velocity,ledge.reach,ledge.drop) {
            abilities.ability_use(requests,e,ledge.ability)
        }
    }
}

@(step="fixed")
game_prompt :: proc(statuses:^core.Table(Status),used:core.Ref(scene.Interaction_Events)) {
    for event in used.items {
        #partial switch event.kind {
        case .Focused:   status_show(statuses,"Hold <prompt=use> to shatter")
        case .Cancelled: status_show(statuses,"Let go too soon")
        case .Completed: status_show(statuses,"Shattered!")
        }
    }
}

@(step="fixed")
game_play :: proc(statuses:^core.Table(Status),broken:core.Ref(destruct.Destruct_Events)) {
    for _ in broken.applied.items {status_show(statuses,"Hit!",true)}
}

@(step="frame")
game_saves :: proc(
    statuses:^core.Table(Status),network:core.Ref(core.Network),actions:inp.Frame_Input_Of(Action),
    saves:^save.Save_Requests,results:core.Ref(save.Save_Results),
) {
    if network.role!=.Standalone {return}
    if inp.pressed(actions,.Save) {save.request_save(saves,SAVE_SLOT)}
    if inp.pressed(actions,.Load) {save.request_load(saves,SAVE_SLOT)}
    for result in results.items {
        if result.error!=.None {
            status_show(statuses,"The slot could not be used")
            continue
        }
        status_show(statuses,result.op==.Save?"Saved":"Loaded")
    }
}

@(storage,life="transient")
Hud_Readings :: struct {
    energy,capacity,rounds:f32,
    armed:bool,
}

@(step="frame")
game_hud :: proc(
    hud:^Hud_Readings,state:core.Ref(inp.Seats),seats:^core.Table(inp.Seat,.Read),
    loadouts:^core.Table(Loadout,.Read),users:^core.Table(abilities.Ability_User,.Read),
    locals:^core.Table(abilities.Ability_Local,.Read),
) {
    hud^={}
    player:=inp.body_of(seats,inp.focused(state,seats))
    user,found:=core.view(users,player)
    if !found {return}
    local,_:=core.view(locals,player)
    hud.energy,_=abilities.ability_value(user.ptr,local.ptr,ATTRIBUTE_ENERGY)
    for entry in user.attributes {
        if entry.attribute==ATTRIBUTE_ENERGY {hud.capacity=entry.max;break}
    }
    gear,carrying:=core.view(loadouts,player)
    if !carrying {return}
    rifle,_:=core.view(users,gear.weapon)
    ammo,_:=core.view(locals,gear.weapon)
    hud.rounds,hud.armed=abilities.ability_value(rifle.ptr,ammo.ptr,ATTRIBUTE_ROUNDS)
}
