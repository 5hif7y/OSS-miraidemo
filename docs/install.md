# The game install: read in place, or copy and convert

The demo ships nothing from the game. It needs the Steam or GOG edition of *Order of the Sinking Star* and reads what
it draws and simulates from that install.

## Locating the folder

`game_folder` (`plugins/oss/runtime/oss.odin`) tries, in order:

1. the machine setting `OSS_Game.folder`, when not empty;
2. `Order of the Sinking Star/` inside the project (a junction to the install);
3. Steam: the folder in `HKCU\Software\Valve\Steam\SteamPath` and every `"path"` of `steamapps/libraryfolders.vdf`,
   with `steamapps/common/Order of the Sinking Star` (`oss_install.odin`);
4. GOG: the keys `HKLM\SOFTWARE\WOW6432Node\GOG.com\Games\<id>`, value `path`; keys whose `gameName` contains
   "Sinking Star" first (`oss_install_windows.odin`).

A folder is accepted when it holds `data/levels.package` and `sinking_star.exe`.

### A folder picker

Mirai has native dialogs (`platform/dialog.odin`, `SDL_ShowOpenFolderDialog`), but only the editor opens them: a game
has no API to request one. Until it does, the demo searches for the install itself (Steam and GOG cover standard
installs). When nothing is found it reports the `oss_game` problem with the path it tried, and the folder can be set in
`OSS_Game.folder`.

Missing engine piece for a picker: a game-side request for `platform.dialog_show(.Open_Folder)` with its result in a
later frame (what the editor already does). With it, the demo would open the picker when the search fails and store
the answer in `OSS_Game.folder`.

## Reading in place vs. copying and converting

| | Read in place (current) | Copy and convert into the demo's folder |
|---|---|---|
| Disk | nothing extra | a second, converted copy (textures as RGBA8 are several times their BC1/BC3/BC6H size; the lightmaps of all levels are 5.2 GB) |
| First run | nothing | a conversion pass of minutes, with progress to show |
| Each level load | decodes what the level uses (BC, LZ4, meshes): seconds | reads converted data: faster |
| Game update | reads the new version; a format change fails at read time | the copy goes stale: it must be detected (size and date, or a hash) and converted again |
| User's install | read only | read only to convert; writes go to the demo's own folder |
| Redistribution | none: the demo holds nothing from the game | none as long as converted data stays on the user's machine and out of any published build |
| Mirai | assets are generated in memory at load (`assets_material_generate`, meshes per level) | could be written as Mirai assets (`.tex`, `.mesh`) and cooked, but cooking puts them in the build: it could not go to the catalog |

**Recommendation:** keep reading in place and, if loads get slow, add a **per-user conversion cache** outside the
project and the build (for example `%LOCALAPPDATA%/oss-miraidemo/cache`), keyed by each source file (path, size and
date). It gets the speed of a copy without its risks: it never enters a published build, rebuilds itself after a game
update and can be deleted without losing anything.

The exception today is sound: in development the game's `.wem` files are converted into `assets/oss/sonido/`
(git-ignored, not part of this repository), so the demo plays no sound yet. Reading the audio in place, like the rest,
is pending. A publishing machine must not hold that folder, or the converted audio could end up in the build.

## Publishing to the Mirai catalog

The catalog is **Explore**, in Kai. `mirai release publish --visibility public` builds Linux x64, Windows x64 and
macOS ARM64 and uploads signed binaries. It does not publish source. It needs:

- a Mirai account (the Kai user) on the publishing machine;
- a `game_id` in `project.mirai` (32 hex digits, nonzero): `release publish` does not assign one; a new Mirai game
  generates it, and it is kept across machines and releases;
- a clean tree: this repository, without `assets/oss/sonido/` or the game junction.

The published build contains nothing from the game: it reads the player's install as each level loads.
