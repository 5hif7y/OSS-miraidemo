package oss

// Locates the game install when OSS_Game.folder is empty and the project has no junction: Steam (the libraries of
// libraryfolders.vdf, steamapps/common/Order of the Sinking Star) and GOG (the registry keys GOG.com\Games with their
// "path"). Read only: nothing in the install is copied or changed. A folder is accepted when it holds
// data/levels.package (what game_open reads) and sinking_star.exe (only checked to exist: it is never read).

import "core:fmt"
import "core:os"
import "core:strings"

GAME_FOLDER_NAME :: "Order of the Sinking Star"

install_valid :: proc(folder:string) -> bool {
    return folder!="" && os.exists(fmt.tprintf("%s/data/levels.package",folder)) && os.exists(fmt.tprintf("%s/sinking_star.exe",folder))
}

// The first install found (Steam, then GOG), or "" (temp allocator).
install_find :: proc() -> string {
    for lib in steam_libraries() {
        f:=fmt.tprintf("%s/steamapps/common/%s",lib,GAME_FOLDER_NAME)
        if install_valid(f) {return f}
    }
    for f in gog_folders() {
        if install_valid(f) {return f}
    }
    return ""
}

// The Steam libraries: the Steam folder and every "path" of steamapps/libraryfolders.vdf.
steam_libraries :: proc() -> []string {
    libs:=make([dynamic]string,context.temp_allocator)
    steam:=registry_text(.Current_User,`Software\Valve\Steam`,"SteamPath")
    if steam=="" {steam=registry_text(.Local_Machine,`SOFTWARE\WOW6432Node\Valve\Steam`,"InstallPath")}
    if steam=="" {return libs[:]}
    append(&libs,steam)
    vdf,err:=os.read_entire_file_from_path(fmt.tprintf("%s/steamapps/libraryfolders.vdf",steam),context.temp_allocator)
    if err!=nil {return libs[:]}
    // lines such as:		"path"		"D:\\SteamLibrary"
    for line in strings.split_lines(string(vdf),context.temp_allocator) {
        t:=strings.trim_space(line)
        if !strings.has_prefix(t,`"path"`) {continue}
        rest:=strings.trim_space(t[len(`"path"`):])
        if len(rest)<2 || rest[0]!='"' || rest[len(rest)-1]!='"' {continue}
        p,_:=strings.replace_all(rest[1:len(rest)-1],`\\`,`\`,context.temp_allocator)
        append(&libs,p)
    }
    return libs[:]
}

@(private)
fmt_key :: proc(parent,child:string) -> string {return fmt.tprintf(`%s\%s`,parent,child)}

@(private)
title_matches :: proc(title:string) -> bool {
    return strings.contains(strings.to_lower(title,context.temp_allocator),"sinking star")
}
