# OSS-miraidemo

An unofficial demo that renders and plays *Order of the Sinking Star* levels on the
[Mirai](https://github.com/mirai-engine/mirai) engine.

**This repository contains no game content**: no data files, no executable, no images, sounds or text from the game.
At level load the demo reads them from **your own purchased copy** (Steam or GOG edition). It never writes to the
install folder. Only the data files are read: `plugins/oss/runtime/port/esquema.tsv` describes the layout of the entity
fields and their default values, so the executable is never read.

## Requirements

- *Order of the Sinking Star* installed (Steam or GOG).
- The Mirai engine: a checkout of [`mirai-engine/mirai`](https://github.com/mirai-engine/mirai) with the toolchain its
  README asks for (`./mirai doctor` reports what is missing). Tested with Mirai `e572047e7` and Odin `dev-2026-12a`.

## Usage

```sh
git clone https://github.com/5hif7y/OSS-miraidemo
cd OSS-miraidemo
<path to mirai>/mirai play .
```

The demo locates the game on its own: in every Steam library (`steamapps/common/Order of the Sinking Star`) and in
the GOG installs listed in the Windows registry. If it is not found, set the machine setting `OSS_Game.folder` to the
game folder, or create a junction inside the project folder:

```powershell
New-Item -ItemType Junction -Path "Order of the Sinking Star" -Target "<game folder>"
```

In a level: `I`, `J`, `K`, `L` (or the gamepad d-pad) move the active character, `C` switches character, `Z` undoes
and `R` restarts.

## Layout

- `plugins/oss/runtime/port/`: readers for the game formats (`.package` container with LZ4, `.entities`, meshes, BC
  textures, animations, audio, texts) and the puzzle rules.
- `plugins/oss/runtime/`: the Mirai integration (levels, drawing, materials, baked lighting, light probes, water,
  sound, saves) and its tests (`mirai test plugins/oss/runtime --no-gpu` with `OSS_GAME` set to the game folder).
- `shaders/`: the game's materials ported to Slang.
- `assets/oss/`: scenes that load a level.
- `docs/install.md`: how the game is located and why it is read in place.

Most code comments are in Spanish.

## Status

Work in progress: the puzzle rules and most materials are ported; the lighting does not match the original yet. There
is no sound yet: the game audio is not read in place.

## Disclaimer

Fan project, not affiliated with the developers or publishers of the game. *Order of the Sinking Star* and its content
belong to their owners. You need your own copy of the game to use this demo.

## License

The code is dual-licensed under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. The licenses cover
this repository's code only, not the game or its content.
