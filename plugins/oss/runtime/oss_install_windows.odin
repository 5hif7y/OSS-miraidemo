#+build windows
package oss

import win "core:sys/windows"
import "core:unicode/utf16"

Registry_Root :: enum {Current_User,Local_Machine}

@(private="file")
root_key :: proc(r:Registry_Root) -> win.HKEY {
    return r==.Current_User ? win.HKEY_CURRENT_USER : win.HKEY_LOCAL_MACHINE
}

@(private="file")
wide_to_text :: proc(w:[]u16) -> string {
    n:=0
    for n<len(w) && w[n]!=0 {n+=1}
    buf:=make([]u8,n*4,context.temp_allocator)
    m:=utf16.decode_to_utf8(buf,w[:n])
    return string(buf[:m])
}

// A string value from the registry, or "".
registry_text :: proc(r:Registry_Root,key,value:string) -> string {
    buf:[1024]u16
    size:=win.DWORD(size_of(buf))
    if win.RegGetValueW(root_key(r),win.utf8_to_wstring(key,context.temp_allocator),win.utf8_to_wstring(value,context.temp_allocator),
        win.RRF_RT_REG_SZ,nil,&buf,&size)!=0 {return ""}
    return wide_to_text(buf[:])
}

// The folders of games installed by GOG Galaxy or the GOG installers (HKLM\SOFTWARE\WOW6432Node\GOG.com\Games\<id>,
// value "path"); those named like the game first.
gog_folders :: proc() -> []string {
    out:=make([dynamic]string,context.temp_allocator)
    games:=`SOFTWARE\WOW6432Node\GOG.com\Games`
    h:win.HKEY
    if win.RegOpenKeyExW(win.HKEY_LOCAL_MACHINE,win.utf8_to_wstring(games,context.temp_allocator),0,win.KEY_READ,&h)!=0 {return out[:]}
    defer win.RegCloseKey(h)
    for i:=win.DWORD(0);;i+=1 {
        name:[256]u16
        n:=win.DWORD(len(name))
        if win.RegEnumKeyExW(h,i,&name[0],&n,nil,nil,nil,nil)!=0 {break}
        sub:=fmt_key(games,wide_to_text(name[:]))
        path:=registry_text(.Local_Machine,sub,"path")
        if path=="" {continue}
        title:=registry_text(.Local_Machine,sub,"gameName")
        if title_matches(title) {inject_at(&out,0,path)} else {append(&out,path)}
    }
    return out[:]
}
