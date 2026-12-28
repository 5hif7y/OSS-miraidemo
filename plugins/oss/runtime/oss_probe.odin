package oss


import "core:fmt"
import "core:os"
import "core:math"
import "core:math/linalg"
import "core:strings"
import mg "mirai:std/geom"
import port "project:plugins/oss/runtime/port"

PROBE_LIGHT :: true
PROBE_SUN :: false
PROBE_NORMAL_WEIGHT :: f32(1)
probe_mip_major := true

Probe :: struct {
    pos:    [3]f32,
    radius: f32,
    slice:  int,
}

Level_Probes :: struct {
    cubes:  [][6][16][3]f32,
    probes: [dynamic]Probe,
    sun:    [3]f32,
    to_sun: [3]f32,
}

level_probes_free :: proc(lp:^Level_Probes) {
    delete(lp.cubes)
    delete(lp.probes)
}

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
    faces:=int(port.le16(raw,0x12))
    if port.le16(raw,0x14)!=0x104 || faces!=6 || w<4 || slices<=0 {return false}
    face_size,mip4_off:=0,-1
    for m:=0;(w>>uint(m))>=1;m+=1 {
        s:=max(1,(w>>uint(m))/4)
        if (w>>uint(m))==4 {mip4_off=face_size}
        face_size+=(s*16+255)/256*256*s
        if face_size*6*slices==len(blob) {break}
    }
    if face_size*6*slices!=len(blob) || mip4_off<0 {return false}
    lp.cubes=make([][6][16][3]f32,slices)
    mip4_size:=((16+255)/256*256+511)/512*512
    for sl in 0..<slices {
        for f in 0..<6 {
            o:=(sl*6+f)*face_size+mip4_off
            if probe_mip_major {o=mip4_off*6*slices+(sl*6+f)*mip4_size}
            blk:[16*3]f32
            port.bcdec_bc6h_float(raw_data(blob[o:]),raw_data(blk[:]),4*3,false)
            for i in 0..<16 {lp.cubes[sl][f][i]={blk[3*i],blk[3*i+1],blk[3*i+2]}}
        }
    }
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

probe_cube :: proc(lp:^Level_Probes,slice:int,ng:[3]f32) -> [3]f32 {
    if slice<0 || slice>=len(lp.cubes) {return {}}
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

probe_light :: proc(lp:^Level_Probes,x,n:[3]f32) -> [3]f32 {
    W :: struct {w:f32,slice:int}
    best:[3]W
    global:=0
    for p in lp.probes {
        if p.slice==global {continue}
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

probe_colors :: proc(lp:^Level_Probes,m:mg.Mesh,pl:Placed,k:f32) -> []mg.Vec4 {
    out:=make([]mg.Vec4,len(m.positions),context.temp_allocator)
    q:=quaternion128(0)
    q.x,q.y,q.z,q.w=pl.rot[0],pl.rot[1],pl.rot[2],pl.rot[3]
    sc:=pl.scale=={} ? [3]f32{1,1,1} : pl.scale
    game :: proc(v:[3]f32) -> [3]f32 {return {v.x,-v.z,v.y}}
    for p,i in m.positions {
        x:=pl.pos+linalg.quaternion128_mul_vector3(q,game(p)*sc)
        n:=i<len(m.normals) ? linalg.normalize0(linalg.quaternion128_mul_vector3(q,game(m.normals[i])/sc)) : [3]f32{0,0,1}
        c:=probe_light(lp,x,n)/k
        out[i]={math.sqrt(clamp(c.x,0,1)),math.sqrt(clamp(c.y,0,1)),math.sqrt(clamp(c.z,0,1)),1}
    }
    return out
}

probe_env :: proc(lp:^Level_Probes,dir:[3]f32) -> [3]f32 {
    if len(lp.cubes)==0 {return {}}
    return probe_cube(lp,0,dir)
}

probe_par :: proc(lp:^Level_Probes) -> [3]f32 {
    if len(lp.cubes)==0 {return {}}
    t:=&lp.cubes[0][0]
    c:=(t[5]+t[6]+t[9]+t[10])*0.25
    return {1/max(c.x,1e-6),1/max(c.y,1e-6),1/max(c.z,1e-6)}
}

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

probe_scale :: proc(lp:^Level_Probes) -> f32 {
    k:=f32(0)
    for &c in lp.cubes {for &f in c {for t in f {k=max(k,t.x,t.y,t.z)}}}
    k+=max(lp.sun.x,lp.sun.y,lp.sun.z)/math.PI
    return k>0 ? k : 1
}

probe_material_ok :: proc(cache:^OSS_Cache,name:string) -> bool {
    sh:=material_key(cache,name,[]string{"shader"})
    switch {
    case sh=="basic", sh=="basic_masked", sh=="rocks_general": return true
    case strings.has_prefix(sh,"blended2"), strings.has_prefix(sh,"foliage"): return true
    case sh=="ground_general" || sh=="ground_general_dissolve": return material_paint_program(cache,name)==.Ground
    }
    return false
}
