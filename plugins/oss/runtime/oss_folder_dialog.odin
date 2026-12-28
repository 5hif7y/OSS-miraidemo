package oss


import "mirai:host"
import "mirai:platform"
import "mirai:std/base"

OSS_FOLDER_DIALOG :: u32(0x055F01D)

@(private="file")
Folder_Dialog_State :: enum u8 {Idle,Open,Cancelled}
@(private="file")
folder_dialog_state: Folder_Dialog_State

@(step="frame")
oss_folder_dialog :: proc(app:^host.App,game:^OSS_Game,cache:^OSS_Cache) {
    if app==nil || app.platform==nil || game==nil || cache==nil {return}
    r:=platform.dialog_result(app.platform)
    if folder_dialog_state==.Open && r.tag==OSS_FOLDER_DIALOG {
        switch r.state {
        case .None:
        case .Accepted:
            folder_dialog_state=.Idle
            if install_valid(r.path) {base.text_set(game.folder[:],r.path)}
        case .Cancelled,.Failed:
            folder_dialog_state=.Cancelled
        }
    }
    if cache.missing && folder_dialog_state==.Idle && !platform.dialog_pending(app.platform) {
        if platform.dialog_show(app.platform,{kind=.Open_Folder,tag=OSS_FOLDER_DIALOG}) {folder_dialog_state=.Open}
    }
}
