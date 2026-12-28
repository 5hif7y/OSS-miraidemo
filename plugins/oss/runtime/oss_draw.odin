package oss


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
    rot:   [4]f32,
    scale: [3]f32,
    tint:  [3]f32,
    material: string,
}

to_mirai :: #force_inline proc(v:[3]f32) -> [3]f32 {return {v.x,v.z,-v.y}}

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
                    if port.le64(d,r.vstart)>=1 {
                        n:=int(port.le64(d,r.vstart+8))
                        if n>0 && r.vstart+16+n<=len(d) {override=string(d[r.vstart+16:r.vstart+16+n])}
                    }
                }
            }
            if mesh=="" || strings.has_prefix(mesh,"editorUI") {continue}
            flags:=port.le64(buf,0x28)
            if flags&0x1!=0 {continue}
            if flags&0x2000000!=0 && flags&0x4000000==0 {continue}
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

mesh_decode :: proc(folder,name:string) -> (m:mg.Mesh,groups:[]string,ok:bool) {
    m,groups,_,_,ok=mesh_decode_uv1(folder,name)
    return
}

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
    gp:=make([][3]f32,V,context.temp_allocator)
    for i in 0..<V {o:=56+s*i;gp[i]={transmute(f32)port.le32(b,o),transmute(f32)port.le32(b,o+4),transmute(f32)port.le32(b,o+8)}}
    rawn:[][3]f32
    if info.skinned {rawn=skin_pose_mesh(folder,name,b,info,gp)}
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
        pos[i]=to_mirai(gp[i])
        c:=ca+4*i
        col[i]={f32(b[c])/255,f32(b[c+1])/255,f32(b[c+2])/255,1}
    }
    T:=info.index_count/2
    if T<=0 {T=info.index_count}
    idx:=make([]u32,T,context.temp_allocator)
    for k in 0..<T {
        idx[k]=info.index_width==2?u32(port.le16(b,info.index_at+2*k)):port.le32(b,info.index_at+4*k)
    }
    for k:=0;k+2<T;k+=3 {
        a,bb,c:=pos[idx[k]],pos[idx[k+1]],pos[idx[k+2]]
        n:=linalg.cross(c-a,bb-a)
        nrm[idx[k]]+=n;nrm[idx[k+1]]+=n;nrm[idx[k+2]]+=n
    }
    for &n in nrm {l:=linalg.length(n);if l>0 {n/=l} else {n={0,1,0}}}
    if MESH_GAME_NORMALS {
        for i in 0..<V {
            u:=port.le32(b,at+20*i+12)
            n:=[3]f32{f32(u&1023)/1023*2-1,f32((u>>10)&1023)/1023*2-1,f32((u>>20)&1023)/1023*2-1}
            if l:=linalg.length(n);l>0.5 {nrm[i]=to_mirai(n/l)}
        }
    }
    if rawn!=nil {for i in 0..<V {nrm[i]=to_mirai(rawn[i])}}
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
    _=col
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
    offset: [3]f32,
    from, to, shown: [3]f32,
    land: int,
}

ANIM_STEPS :: 10

level_sync :: proc(p:^Puzzle,commands:core.Commands,transforms:^core.Table(core.Transform)) {
    walked:=0
    for pid,v in p.visuals {
        if m,ok:=p.sim.movers[pid];ok && v.shown!={} {
            t:=to_mirai([3]f32{f32(m.pos[0]),f32(m.pos[1]),f32(m.pos[2])}+v.offset)
            if abs(t.x-v.shown.x)+abs(t.z-v.shown.z)>0.5 {walked+=1}
        }
    }
    p.anim_end=ANIM_STEPS
    for pid,&v in p.visuals {
        c:[3]i32
        if m,ok:=p.sim.movers[pid];ok {c=m.pos} else if l,ok2:=p.sim.lilies[pid];ok2 {c=l.pos} else {continue}
        target:=to_mirai([3]f32{f32(c[0]),f32(c[1]),f32(c[2])}+v.offset)
        if v.shown=={} {v.shown=v.base.position}
        v.from,v.to=v.shown,target
        v.land=0
        flat:=linalg.length([2]f32{target.x-v.shown.x,target.z-v.shown.z})
        drop:=v.shown.y-target.y
        if flat>1.5 || drop< -1.5 {v.from,v.shown=target,target;continue}
        if drop>0.5 {
            v.land=max(sound_wait_land(i32(drop+0.5),walked>1),ANIM_STEPS+1)
            p.anim_end=max(p.anim_end,v.land)
        }
    }
    p.anim=0
    level_animate(p,commands,transforms)
}

level_animate :: proc(p:^Puzzle,commands:core.Commands,transforms:^core.Table(core.Transform)) {
    if p.anim>max(p.anim_end,ANIM_STEPS) {return}
    t:=min(f32(p.anim)/ANIM_STEPS,1)
    t=t*t*(3-2*t)
    for _,&v in p.visuals {
        if v.from==v.to && v.shown==v.to {continue}
        if v.land>0 {
            v.shown.x=v.from.x+(v.to.x-v.from.x)*t
            v.shown.z=v.from.z+(v.to.z-v.from.z)*t
            u:=clamp(f32(p.anim-ANIM_STEPS)/f32(v.land-ANIM_STEPS),0,1)
            v.shown.y=v.from.y+(v.to.y-v.from.y)*u*u
        } else {
            v.shown=v.from+(v.to-v.from)*t
        }
        tr:=v.base
        tr.position=v.shown
        if transforms!=nil {if row:=core.edit(transforms,v.entity);row!=nil {row^=tr;continue}}
        core.commands_add(commands,v.entity,tr)
    }
    p.anim+=1
}

USE_GAME_SUN :: true
MESH_GAME_NORMALS :: true

Game_Sun :: struct {
    found: bool,
    color: [3]f32,
    brightness: f32,
    units: u8,
    rot:   [4]f32,
}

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

Game_Camera :: struct {
    found: bool,
    pos:   [3]f32,
    rot:   [4]f32,
    manual: bool,
    stops: f32,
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

camera_exposure :: proc(g:Game_Camera) -> render.Exposure {
    e:=render.EXPOSURE_DEFAULT
    if !g.manual {return e}
    e.mode=.Manual
    e.aperture=1
    e.iso=100
    e.shutter=math.pow(2,-(g.stops+EXPOSURE_OFFSET))
    return e
}
LEVEL_SKY :: true
LEVEL_SKY_SCALE :: f32(1)
EXPOSURE_OFFSET :: f32(0)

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

WATER_LEVEL :: f32(0.35)

level_water :: proc(cache:^OSS_Cache,assets:^host.Assets,commands:core.Commands,p:^Puzzle,order:i32) -> int {
    if p.model==nil || len(p.model.oceans)==0 {return 0}
    pos:=make([dynamic]mg.Vec3,context.temp_allocator)
    nrm:=make([dynamic]mg.Vec3,context.temp_allocator)
    uvs:=make([dynamic]mg.Vec2,context.temp_allocator)
    uv1:=make([dynamic]mg.Vec2,context.temp_allocator)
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
                append(&idx,b,b+2,b+1,b,b+3,b+2)
            }
        }
    }
    if len(idx)==0 {return 0}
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
    info.base_color={0.01,0.1,0.2}
    info.roughness=0.15
    info.specular_factor=0.5
    info.opacity=0.7
    info.alpha_mode=WATER_BLEND ? .Blend : .Opaque
    wparams:[dynamic]asset.Material_Parameter
    wparams.allocator=context.temp_allocator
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
    fv.color={0,0,0}
    fv.variable=false
    core.commands_add(commands,deep,fv)
    append(&p.children,deep)
    return 2
}
WATER_GAME_COLOR :: true
WATER_OCEAN_D :: false
WATER_SKY_TINT :: [3]f32{0.55,0.75,1.0}
WATER_FOAM_GLOW :: f32(0.12)
WATER_OPEN :: true
WATER_DEEP_SCALE :: f32(0.5)
WATER_SKY_SCALE :: f32(0.25)
WATER_OPEN_SIZE :: 300
SEA_FOG_DENSITY :: f32(0.6)
SEA_FOG :: false
SEA_FOG_OVER :: f32(0.02)
WATER_BLEND :: true
WATER_FOAM :: true
HIDE_HELD_ITEMS :: true
PRUEBA_SIN_PLANOS :: false

WALL_TOP_COLOR :: [3]f32{0.12,0.13,0.09}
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

WALL_SKIP_COVERED :: true
WALL_COVER_OUT :: f32(0.5)
WALL_COVER_IN :: f32(0.3)
WALL_COVER_MAX_CELLS :: 1024

Wall_Face :: struct {cell:port.Cell, dir:i32}
WALL_DIRS :: [4]port.Cell{{1,0,0},{-1,0,0},{0,1,0},{0,-1,0}}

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
                t[j]={w.x,-w.z,w.y}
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
        for bk in ([2][2]i32{{cx,cy},{i32(math.floor((a.x+b.x)*0.5+0.5)),i32(math.floor((a.y+b.y)*0.5+0.5))}}) {
            if list,has:=bins[bk];has {for ti in list {if seg_tri(a,b,tris[ti]) {return true}}}
        }
        return false
    }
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
            ax,ay:=f32(d[1])*0.5,-f32(d[0])*0.5
            quad(&pos,&nrm,&uvs,&idx,&mats,{{x+fx-ax,y+fy-ay,z-0.5},{x+fx+ax,y+fy+ay,z-0.5},{x+fx+ax,y+fy+ay,z+0.5},{x+fx-ax,y+fy-ay,z+0.5}},{f32(d[0]),f32(d[1]),0},1)
        }
    }
    if len(idx)==0 {return 0}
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

mesh_has_blend2 :: proc(cache:^OSS_Cache,pl:Placed) -> bool {
    if pl.material!="" {return material_paint_program(cache,pl.material)!=.None}
    _,groups,ok:=mesh_decode(cache.folder,pl.mesh)
    if !ok {return false}
    for g in groups {if material_paint_program(cache,g)!=.None {return true}}
    return false
}

level_draw :: proc(cache:^OSS_Cache,assets:^host.Assets,commands:core.Commands,p:^Puzzle) -> (drawn:int) {
    places:=level_placements(cache,p.name)
    defer {for pl in places {delete(pl.mesh);delete(pl.material)};delete(places)}
    light:Level_Light
    has_light:=LIGHT_BAKE && level_light_load(cache.folder,p.name,&light)
    defer if has_light {level_light_free(&light)}
    paint_data:Level_Paint
    has_paint:=BLEND2 && level_paint_load(cache.folder,p.name,&paint_data)
    defer if has_paint {level_paint_free(&paint_data)}
    atlas:Light_Atlas
    if has_light && LIGHT_PER_PIXEL && light_pack(&light) {atlas=light_atlas(cache,assets,p.name,&light)}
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
                vlit:=(lit && !per_pixel) || probe
                if blend {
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
                            if probe {lc*=lc}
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
        _,mover:=p.sim.movers[pl.pid]
        _,lily:=p.sim.lilies[pl.pid]
        if mover || lily {
            cell:=[3]f32{}
            if mover {c:=p.sim.movers[pl.pid].pos;cell={f32(c[0]),f32(c[1]),f32(c[2])}}
            else {c:=p.sim.lilies[pl.pid].pos;cell={f32(c[0]),f32(c[1]),f32(c[2])}}
            p.visuals[pl.pid]=Visual{entity=child,base=tr,offset=pl.pos-cell}
            if mover && p.sim.movers[pl.pid].class=="Guy" && !(pl.pid in p.heroes) {p.heroes[pl.pid]=strings.clone(pl.mesh)}
        }
        core.commands_add(commands,child,render.Mesh_Renderer{mesh=id,shape=.None,shadows=!strings.has_prefix(pl.material,"cloud")})
        if pl.tint!={} && pl.tint!={1,1,1} {
            values:=render.MATERIAL_VALUES_DEFAULT
            values.color={pl.tint[0],pl.tint[1],pl.tint[2],1}
            core.commands_add(commands,child,values)
        }
        append(&p.children,child)
        drawn+=1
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
    if gs:=level_sun(cache,p.name);gs.found && USE_GAME_SUN {
        sun:=core.commands_create(commands)
        core.commands_add(commands,sun,core.Transient{})
        core.commands_add(commands,sun,core.Parent{entity=p.entity,order=i32(drawn)})
        gq:=quaternion128(0)
        gq.x,gq.y,gq.z,gq.w=gs.rot[0],gs.rot[1],gs.rot[2],gs.rot[3]
        light:=to_mirai(linalg.quaternion128_mul_vector3(gq,[3]f32{0,0,-1}))
        rq:=linalg.quaternion_between_two_vector3_f32([3]f32{0,0,-1},linalg.normalize(light))
        r:=mm.Quat{}
        r.x,r.y,r.z,r.w=rq.x,rq.y,rq.z,rq.w
        core.commands_add(commands,sun,core.Transform{position={},rotation=r,scale={1,1,1}})
        sv:=render.SUN_DEFAULT
        sv.color=gs.color
        sv.illuminance=gs.brightness
        if sv.illuminance<=0 {sv.illuminance=20000}
        core.commands_add(commands,sun,sv)
        append(&p.children,sun)
    }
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
    drawn+=level_fog(cache,commands,p,i32(drawn))
    _=base.text_get
    return
}

LEVEL_FOG :: true
LEVEL_FOG_HEIGHT :: false
LEVEL_FOG_ALBEDO_SCALE :: true
LEVEL_FOG_VOLUMES :: false
LEVEL_FOG_REACH :: f32(200)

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
                cp.z=min(cp.z,f(b,0x344))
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
                if port.le64(buf,0x28)&0x1!=0 {continue}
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
