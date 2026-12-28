#+build !windows
package oss

// No registry outside Windows: Steam in its usual folders; GOG is not searched (its installers are Windows only).

import "core:os"

Registry_Root :: enum {Current_User,Local_Machine}

registry_text :: proc(r:Registry_Root,key,value:string) -> string {
    if r==.Current_User && key==`Software\Valve\Steam` {
        home:=os.get_env("HOME",context.temp_allocator)
        for p in ([]string{"/.local/share/Steam","/.steam/steam","/Library/Application Support/Steam"}) {
            f:=fmt_key_plain(home,p)
            if os.exists(f) {return f}
        }
    }
    return ""
}

gog_folders :: proc() -> []string {return nil}

@(private="file")
fmt_key_plain :: proc(a,b:string) -> string {
    buf:=make([]u8,len(a)+len(b),context.temp_allocator)
    copy(buf,a);copy(buf[len(a):],b)
    return string(buf)
}
