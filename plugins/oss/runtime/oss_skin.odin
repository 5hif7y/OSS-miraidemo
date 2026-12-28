package oss


import "core:fmt"
import "core:os"
import "core:strings"
import port "project:plugins/oss/runtime/port"

@(private="file")
SKIN_ALIAS :: [?][2]string{
    {"soko1_goblin","goblin"},
    {"soko1_dragon","sokodragon"},
    {"CHAR_Dragon_Adult_A","promAdultDragon"},
    {"CHAR_Dragon_Baby_A","promBabyDragon"},
}

package_entry_file :: proc(path,name:string,alloc:=context.temp_allocator) -> (data:[]u8,ok:bool) {
    fh,err:=os.open(path)
    if err!=nil {return}
    defer os.close(fh)
    size,serr:=os.file_size(fh)
    if serr!=nil {return}
    head:[port.HEADER_SIZE]u8
    if n,_:=os.read_at(fh,head[:],0);n!=len(head) || string(head[0:4])!="simp" {return}
    start:=i64(port.HEADER_SIZE)+i64(port.le64(head[:],0x10))
    if start>=size {return}
    toc:=make([]u8,int(size-start),context.temp_allocator)
    if n,_:=os.read_at(fh,toc,start);n!=len(toc) {return}
    pos:=0
    for pos+4<=len(toc) {
        n:=int(port.le32(toc,pos)); pos+=4
        if n<=0 || pos+n+1+16>len(toc) {return}
        nm:=string(toc[pos:pos+n]); pos+=n+1
        sz,off:=port.le64(toc,pos),port.le64(toc,pos+8); pos+=16
        if nm!=name {continue}
        data=make([]u8,int(sz),alloc)
        if r,_:=os.read_at(fh,data,i64(off));r!=len(data) {return nil,false}
        return data,true
    }
    return
}

skin_anim :: proc(folder,mesh:string) -> (data:[]u8,ok:bool) {
    base:=mesh
    if strings.has_suffix(base,"_alt") {base=base[:len(base)-4]}
    for a in SKIN_ALIAS {if a[0]==mesh {base=a[1]}}
    pkg:=fmt.tprintf("%s/data/animation.package",folder)
    for suf in ([]string{"_active_idle_01","_inactive_idle_01","_idle_01"}) {
        if d,dok:=package_entry_file(pkg,strings.concatenate({"data-common/",base,suf,".anim"},context.temp_allocator));dok {return d,true}
    }
    return
}

skin_pose_mesh :: proc(folder,name:string,b:[]u8,info:port.Mesh_Info,raw:[][3]f32) -> [][3]f32 {
    d,ok:=skin_anim(folder,name)
    if !ok {return nil}
    pose,pok:=port.anim_pose(d,0)
    if !pok {return nil}
    V:=int(info.vcount)
    G:=int(info.groups)
    o:=56+(20+24)*V
    for _ in 0..<3 {
        next,_,rok:=port.mesh_region_at(b,o,G,info.vcount)
        if !rok {return nil}
        o=next
    }
    for _ in 0..<G {
        next,nok:=port.mesh_name_at(b,o)
        if !nok {return nil}
        o=next
    }
    m,mok:=port.skin_matrices(b,o,pose)
    if !mok {return nil}
    nrm:=make([][3]f32,V,context.temp_allocator)
    at:=56+20*V
    for i in 0..<V {
        u:=port.le32(b,at+20*i+12)
        nrm[i]={f32(u&1023)/1023*2-1,f32((u>>10)&1023)/1023*2-1,f32((u>>20)&1023)/1023*2-1}
    }
    port.skin_apply(b,V,m,raw,nrm)
    return nrm
}
