package port

// Trazado de rayos de Promesst_Light (beams.jai, beam_scan.jai; informe 94). El original guarda en
// Beam_Data.position_samples (+0x360+0x38) las casillas que recorre el rayo; aqui se reproducen y se comparan.

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

PROMESST_ENDPOINT :: 5
PROMESST_DOUBLE :: 3
PROMESST_THROUGH :: 1
PROMESST_SMASH :: 2

Beam_Rule :: struct {
	guy_passes:  bool, // el rayo atraviesa a los Guy
	rock_passes: bool,
}

BEAM_RULE := Beam_Rule{guy_passes = true} // endpoint_maze: el rayo sigue tras el Guy que alcanza

level_bounds :: proc(lm: ^Level_Model) -> (lo, hi: Cell) {
	lo, hi = Cell{max(i32), max(i32), max(i32)}, Cell{min(i32), min(i32), min(i32)}
	for c in lm.walls do for k in 0 ..< 3 { lo[k] = min(lo[k], c[k]); hi[k] = max(hi[k], c[k]) }
	for c in lm.ents do for k in 0 ..< 3 { lo[k] = min(lo[k], c[k]); hi[k] = max(hi[k], c[k]) }
	return
}

// Espejo (beams.jai): refleja entre sus dos caras abiertas. Horizontal (is_vertical +0x331 = 0): caras
// yaw+180 y yaw+270; inclinado (is_vertical): yaw y +z (o -z con is_vertical_downward +0x332). El rayo que entra
// por una cara sale por la otra; por el dorso se para. Tabla de reflejos del original, 21 de 21.
mirror_reflect :: proc(s: ^Sim, q: u32, d: Cell) -> (Cell, bool) {
	yaw := 0
	vert, down := false, false
	// por pid en todo el nivel: el espejo puede haberse movido desde su sitio del fichero
	for _, es in s.lm.ents do for e in es do if e.pid == q { yaw = e.yaw; vert = e.own[1] != 0; down = e.own[2] != 0 }
	f1, f2: Cell
	if vert {
		f1 = yaw_dir(yaw)
		f2 = down ? Cell{0, 0, -1} : Cell{0, 0, 1}
	} else {
		f1 = yaw_dir((yaw + 180) % 360)
		f2 = yaw_dir((yaw + 270) % 360)
	}
	if -d == f1 do return f2, true
	if -d == f2 do return f1, true
	return {}, false
}

yaw_dir :: proc(yaw: int) -> Cell {
	switch yaw {
	case 90: return DIR_CELLS[2]
	case 180: return DIR_CELLS[3]
	case 270: return DIR_CELLS[4]
	}
	return DIR_CELLS[1]
}

light_color :: proc(s: ^Sim, pid: u32) -> int {
	for _, es in s.lm.ents do for e in es do if e.pid == pid do return int(e.own[0])
	return -1
}

// Casillas del rayo de la luz `pid`, en orden, empezando por la siguiente a la luz.
sim_beam_trace :: proc(s: ^Sim, pid: u32, yaw: int, out_ref: ^[dynamic]Cell) -> (stop: string) {
	out := out_ref
	l, ok := s.movers[pid]
	if !ok do return "sin_luz"
	d := yaw_dir(yaw)
	// luces verticales: Promesst_Light.vertical_down (+0x345) y vertical_up (+0x346)
	for _, es in s.lm.ents do for e in es do if e.pid == pid {
		if e.own[0x15] != 0 do d = Cell{0, 0, -1}
		if e.own[0x16] != 0 do d = Cell{0, 0, 1}
	}
	t := wrapc(s.lm, l.pos + d)
	// limites: la rejilla de Settings (squares_x/_y desde corner) cuando contiene a la luz; si no (rejillas
	// de 2 x 2 como crystal_logistics), la caja de paredes y entidades
	lo := Cell{s.lm.gx0, s.lm.gy0, 0}
	hi := Cell{s.lm.gx0 + s.lm.gnx - 1, s.lm.gy0 + s.lm.gny - 1, 0}
	blo, bhi := level_bounds(s.lm)
	grid_ok := s.lm.gnx > 0 && !(l.pos[0] < lo[0] || l.pos[0] > hi[0] || l.pos[1] < lo[1] || l.pos[1] > hi[1])
	if !grid_ok do lo, hi = blo, bhi
	// en altura: corner.z + squares_z de la rejilla si vale; si no, la caja del nivel
	lo[2], hi[2] = blo[2], bhi[2]
	if grid_ok && s.lm.gnz > 0 && os.get_env("PORT_RAYO_Z", context.temp_allocator) == "" { lo[2], hi[2] = s.lm.gz0, s.lm.gz0 + s.lm.gnz - 1 }
	for _ in 0 ..< 512 {
		// fuera de los limites del nivel (Beam_Scan_Result.ended_due_to_out_of_bounds): la caja de paredes y
		// entidades de rejilla; Settings.grid son cuadros gruesos (crystal_logistics: 2 x 2), no casillas
		if (t[0] < lo[0] || t[0] > hi[0] || t[1] < lo[1] || t[1] > hi[1] || t[2] < lo[2] || t[2] > hi[2]) do return "fuera"
		// las paredes no paran el rayo (en el original ninguno termina ante una pared: 0 de 427); lo paran
		// las Gate cerradas, los arboles (Tree) y los Freezer
		if es, has := s.lm.ents[t]; has {
			for e in es {
				if e.class == "Gate" && gate_open(s, e) do continue // interruptores (gate_open, c3walk.odin)
				if e.class == "Gate" || e.class == "Tree" || e.class == "Freezer" do return fmt.tprintf("estatico:%s:o%x:n%x", e.class, e.own[8], e.own[0xb])
			}
		}
		if q, occ := sim_mover_at(s, t); occ {
			m := s.movers[q]
			if q == pid do return "la_luz"
			if m.class == "Mirror" {
				nd, ok2 := mirror_reflect(s, q, d)
				if !ok2 do return "espejo_dorso"
				append(out, t)
				d = nd
				t = wrapc(s.lm, t + d)
				continue
			}
			if m.class == "Guy" && BEAM_RULE.guy_passes && (light_color(s, pid) == PROMESST_ENDPOINT || os.get_env("PORT_GUY_PARA", context.temp_allocator) == "") {
			} else if m.class == "Rock" && (BEAM_RULE.rock_passes || m.props & 1 != 0) { // Rock.properties & 1: cristal, el rayo lo atraviesa (58 de 58)
			} else {
				if m.class == "Guy" { append(out, t); return "guy" } // el Guy alcanzado recibe el poder y para el rayo
				if m.class == "Rock" do return fmt.tprintf("movil:Rock:%x", m.props)
				return fmt.tprintf("movil:%s", m.class) // la casilla del objeto alcanzado no es una muestra
			}
		}
		append(out, t)
		t = wrapc(s.lm, t + d)
	}
	return "largo"
}

// rayos-cmp: compara las casillas de cada rayo encendido del original (rayos_todos.tsv del arnes) con las del port.
c3_beams_compare :: proc(p: Package, tt: ^Type_Table, defs_path, rays_path: string, diag: bool) {
	defs, _ := load_defaults(defs_path)
	raw, _ := os.read_entire_file_from_path(rays_path, context.allocator)
	Orig :: struct { cells: [dynamic]Cell, dirs: [dynamic]Cell, flags: [dynamic]u32, powered: bool }
	orig := make(map[string]map[u32]Orig)
	for line in strings.split_lines(string(raw)) {
		if !strings.has_prefix(line, "@muestra\t") do continue
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 8 do continue
		pv0, _ := strconv.parse_int(f[2]); pid := u32(pv0)
		pv := parse_vec3(f[4])
		c := Cell{i32(round_f(pv[0])), i32(round_f(pv[1])), i32(round_f(pv[2]))}
		if f[1] not_in orig do orig[strings.clone(f[1])] = make(map[u32]Orig)
		lv := &orig[f[1]]
		if pid not_in lv^ do lv^[pid] = Orig{}
		o := &lv^[pid]
		idx, _ := strconv.parse_int(f[3])
		for len(o.cells) <= idx { append(&o.cells, Cell{}); append(&o.dirs, Cell{}); append(&o.flags, 0) }
		o.cells[idx] = c
		dv := parse_vec3(f[5])
		o.dirs[idx] = Cell{i32(round_f(dv[0])), i32(round_f(dv[1])), i32(round_f(dv[2]))}
		fv, _ := strconv.parse_uint(f[7], 16)
		o.flags[idx] = u32(fv)
	}
	same, total, lv_ok, lv_n := 0, 0, 0, 0
	first_bad := make(map[string]int)
	fin_orig := make(map[string]int)
	refl := make(map[string]int)
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		ol, has := orig[name]
		if !has do continue
		d := p.data[int(e.offset):int(e.offset + e.size)]
		lm, _ := level_model(tt, d, defs)
		sim := sim_make(&lm)
		yaws := make(map[u32]int, context.temp_allocator)
		for _, es in lm.ents do for en in es do if en.class == "Promesst_Light" do yaws[en.pid] = en.yaw
		all := true
		for pid, o in ol {
			total += 1
			mine := make([dynamic]Cell, context.temp_allocator)
			stop := sim_beam_trace(&sim, pid, yaws[pid], &mine)
			eq := len(mine) == len(o.cells)
			k := 0
			for k < min(len(mine), len(o.cells)) && mine[k] == o.cells[k] do k += 1
			if eq && k == len(mine) do same += 1
			else {
				all = false
				why := "otra"
				if k == len(mine) && len(o.cells) > len(mine) do why = "port_corto"
				else if k == len(o.cells) && len(mine) > len(o.cells) do why = "port_largo"
				first_bad[fmt.tprintf("%s/%s", why, why == "port_corto" ? stop : "")] += 1
				if diag {
					nx := k < len(o.cells) ? o.cells[k] : Cell{}
					px := k < len(mine) ? mine[k] : Cell{}
					fmt.printfln("RAYO\t%s\t%d\t%s/%s\tcomun=%d\tport=%d\toriginal=%d\tsig_port=%v\tsig_orig=%v", name, pid, why, stop, k, len(mine), len(o.cells), px, nx)
				}
			}
		}
		// que ve el port en la casilla siguiente a la ultima muestra del original (por que se para el original)
		for pid, o in ol {
			if len(o.cells) < 2 do continue
			n := len(o.cells)
			dd := o.cells[n-1] - o.cells[n-2]
			if abs(dd[0]) + abs(dd[1]) + abs(dd[2]) != 1 do continue
			nx := wrapc(&lm, o.cells[n-1] + dd)
			what := "nada"
			if lm.gnx > 0 && (nx[0] < lm.gx0 || nx[0] >= lm.gx0 + lm.gnx || nx[1] < lm.gy0 || nx[1] >= lm.gy0 + lm.gny) do what = "fuera"
			else if nx in lm.walls do what = "pared"
			else if q, occ := sim_mover_at(&sim, nx); occ do what = fmt.tprintf("movil:%s:%x", sim.movers[q].class, sim.movers[q].props)
			else if es, has := lm.ents[nx]; has {
				for en in es do if en.class != "Particle_Source" { what = fmt.tprintf("ent:%s", en.class); break }
			}
			fin_orig[what] += 1
		}
		// reflexiones: muestras con flags & 1 sobre un Mirror
		for _, o in ol {
			for i in 0 ..< len(o.cells) {
				if o.flags[i] & 1 == 0 || i + 1 >= len(o.cells) do continue
				es, has := lm.ents[o.cells[i]]
				what := "sin_espejo"
				if has do for en in es do if en.class == "Mirror" do what = fmt.tprintf("yaw=%d magic=%d vert=%d abajo=%d", en.yaw, en.own[0], en.own[1], en.own[2])
				refl[fmt.tprintf("%s entra=%v sale=%v", what, o.dirs[i], o.dirs[i+1])] += 1
			}
		}
		lv_n += 1
		if all do lv_ok += 1
	}
	fmt.printfln("rayos: %d de %d iguales (%.1f%%); niveles con todos sus rayos iguales %d de %d; diferencias %v",
		same, total, 100 * f64(same) / f64(max(total, 1)), lv_ok, lv_n, first_bad)
	for k, v in refl do fmt.printfln("   REFLEJO\t%d\t%s", v, k)
	fmt.printfln("   donde se para el original (lo que el port ve en la casilla siguiente): %v", fin_orig)
}

round_f :: proc(x: f32) -> f32 { return x < 0 ? -f32(int(-x + 0.5)) : f32(int(x + 0.5)) }

parse_vec3 :: proc(s: string) -> (v: [3]f32) {
	t := strings.trim(s, "[] ")
	parts := strings.split(t, ",", context.temp_allocator)
	for p, i in parts do if i < 3 { f, _ := strconv.parse_f32(strings.trim_space(p)); v[i] = f }
	return
}

// Poder ENDPOINT (Promesst_Power 5, informe 95): el Guy que esta en un rayo ENDPOINT y se mueve a lo largo de su eje
// se teletransporta al extremo del rayo: a la ultima muestra si va en el sentido del rayo, a la primera si va en
// contra (endpoint_maze: (3,4) -y -> (3,0); (3,0) -x -> (11,0); (11,0) +x -> (9,0)).
sim_endpoint_target :: proc(s: ^Sim, g: u32, d: Cell) -> (target: Cell, light: u32, ok: bool, failed: bool) {
	gm, has := s.movers[g]
	if !has do return
	for _, es in s.lm.ents do for e in es {
		if e.class != "Promesst_Light" || e.own[0] != PROMESST_ENDPOINT || !light_on(s, e) do continue
		cells := make([dynamic]Cell, context.temp_allocator)
		stop := sim_beam_trace(s, e.pid, e.yaw, &cells)
		if len(cells) < 2 do continue
		at := -1
		for c, i in cells do if c == gm.pos { at = i; break }
		if at < 0 do continue
		// direccion del rayo en esa casilla: la de la muestra vecina si esta a una casilla (tras un espejo cambia);
		// si no (vuelta de la rejilla), la de la luz
		unit :: proc(c: Cell) -> bool { return abs(c[0]) + abs(c[1]) + abs(c[2]) == 1 }
		bdir := yaw_dir(e.yaw)
		if at > 0 && unit(cells[at] - cells[at - 1]) do bdir = cells[at] - cells[at - 1]
		else if at + 1 < len(cells) && unit(cells[at + 1] - cells[at]) do bdir = cells[at + 1] - cells[at]
		to_end := false
		if d == bdir { target = cells[len(cells) - 1]; to_end = true } else if d == -bdir { target = cells[0] } else do continue
		// ya en ese extremo (primera muestra, junto a la luz): el teletransporte es a su propia casilla y nadie se
		// mueve (one_floor_down_v2, endpoint_gates, purple_haze: el original no da el paso normal)
		if target == gm.pos {
			if os.get_env("PORT_EP_MISMA", context.temp_allocator) == "paso" do continue
			return target, e.pid, true, false
		}
		// el extremo del rayo que sale de los limites esta en el infinito (Endpoint_Beam_Info.endpoint_b_is_at_infinity):
		// el teletransporte hacia alli falla (pull_together, tricky_endpoint, endpoint_team: 3 de 3)
		if to_end && stop == "fuera" && os.get_env("PORT_EP_INF", context.temp_allocator) == "" do return target, e.pid, false, true
		// destino ocupado o sin suelo: no hay teletransporte y el paso es normal (simultaneous_x: el extremo
		// (17,15) no se puede pisar y el Guy camina una casilla)
		if os.get_env("PORT_EP_LIBRE", context.temp_allocator) == "" {
			blocked := target in s.lm.walls || sim_static_blocks(s, target)
			if _, occ := sim_mover_at(s, target, g); occ do blocked = true
			if !sim_support(s, target - Cell{0, 0, 1}, g) do blocked = true
			if blocked {
				// hacia la luz con el extremo tapado: nadie se mueve (endpoint_gates, purple_haze); con el rayo, paso
				// normal (simultaneous_x)
				if !to_end && os.get_env("PORT_EP_CONTRA", context.temp_allocator) != "paso" do return gm.pos, e.pid, true, false
				continue
			}
		}
		return target, e.pid, true, false
	}
	return
}

// Poder de un rayo sobre el Guy `g`: el color del primer rayo encendido que pasa por su casilla (o -1), y la
// direccion del rayo alli.
sim_power_at :: proc(s: ^Sim, g: u32, color: int) -> (hit: bool, bdir: Cell) {
	gm, has := s.movers[g]
	if !has do return
	for _, es in s.lm.ents do for e in es {
		if e.class != "Promesst_Light" || int(e.own[0]) != color || !light_on(s, e) do continue
		cells := make([dynamic]Cell, context.temp_allocator)
		sim_beam_trace(s, e.pid, e.yaw, &cells)
		for c, i in cells do if c == gm.pos {
			bdir = yaw_dir(e.yaw)
			if i > 0 && abs(c[0]-cells[i-1][0]) + abs(c[1]-cells[i-1][1]) + abs(c[2]-cells[i-1][2]) == 1 do bdir = c - cells[i-1]
			return true, bdir
		}
	}
	return
}

// Cuantos rayos encendidos de `color` pasan por la casilla del Guy (double_up: dos rayos DOUBLE -> 4 casillas).
sim_power_count :: proc(s: ^Sim, g: u32, color: int) -> (n: int) {
	gm, has := s.movers[g]
	if !has do return
	for _, es in s.lm.ents do for e in es {
		if e.class != "Promesst_Light" || int(e.own[0]) != color || !light_on(s, e) do continue
		cells := make([dynamic]Cell, context.temp_allocator)
		sim_beam_trace(s, e.pid, e.yaw, &cells)
		for c in cells do if c == gm.pos { n += 1; break }
	}
	return
}

// Hay un rayo de `color` en la casilla `c` (sin Guy): first_flight, el Guy que salta dentro de un rayo DOUBLE
// no cae aunque no haya suelo.
sim_power_cell :: proc(s: ^Sim, c: Cell, color: int) -> bool {
	for _, es in s.lm.ents do for e in es {
		if e.class != "Promesst_Light" || int(e.own[0]) != color || !light_on(s, e) do continue
		cells := make([dynamic]Cell, context.temp_allocator)
		sim_beam_trace(s, e.pid, e.yaw, &cells)
		for x in cells do if x == c do return true
	}
	return false
}

// Luz encendida (Promesst_Light.powered +0x338, own[8]): las 414 luces con powered=0 del volcado del juego
// no emiten rayo (crystal_rover_intro, invisible_hand, double_team). PORT_LUZ_APAGADA=1 las vuelve a contar.
// powered no esta en el archivo (own[8] es 0 en las 1062 luces): lo calcula el juego en marcha. Hasta tener la
// regla, PORT_LUCES_ORIG=<rayos.tsv> toma el estado del volcado del juego (techo de la mejora, no regla del port).
walk_level: string
luces_orig: map[string]bool
luces_orig_cargadas: bool
light_on :: proc(s: ^Sim, e: W_Ent) -> bool {
	path := os.get_env("PORT_LUCES_ORIG", context.temp_allocator)
	if path == "" {
		if os.get_env("PORT_LUZ_SIEMPRE", context.temp_allocator) != "" do return true
		if os.get_env("PORT_LUZ_PANTALLA", context.temp_allocator) != "" do return gem_slots_full_screen(s, e)
		return gem_slots_full(s)
	}
	if !luces_orig_cargadas {
		luces_orig_cargadas = true
		raw, _ := os.read_entire_file_from_path(path, context.allocator)
		for line in strings.split_lines(string(raw)) {
			f := strings.split(line, "\t")
			if len(f) < 5 || !strings.contains(f[3], "/") do continue
			luces_orig[strings.concatenate({f[0], "|", f[1]})] = strings.has_suffix(f[3], "/1")
		}
	}
	on, found := luces_orig[fmt.tprintf("%s|%d", walk_level, e.pid)]
	return !found || on
}

// Las luces se encienden cuando cada Gem_Slot tiene su Gem encima (volcado del juego: 216 niveles con todas las
// luces encendidas tienen todos los huecos llenos; 81 con todas apagadas tienen alguno vacio).
gem_slots_full :: proc(s: ^Sim) -> bool {
	for c, es in s.lm.ents do for e in es {
		if e.class != "Gem_Slot" do continue
		g, occ := sim_mover_at(s, c)
		if !occ || s.movers[g].class != "Gem" do return false
	}
	return true
}

// Variante por pantalla (squares_per_screen): solo cuentan los huecos de la pantalla de la luz.
gem_slots_full_screen :: proc(s: ^Sim, l: W_Ent) -> bool {
	lc: Cell
	found := false
	for c, es in s.lm.ents do for e in es do if e.pid == l.pid { lc = c; found = true }
	if !found || s.lm.spsx <= 0 || s.lm.spsy <= 0 do return gem_slots_full(s)
	scr :: proc(s: ^Sim, c: Cell) -> [2]i32 {
		return {i32(math.floor(f32(c[0] - s.lm.gx0) / f32(s.lm.spsx))), i32(math.floor(f32(c[1] - s.lm.gy0) / f32(s.lm.spsy)))}
	}
	ls := scr(s, lc)
	for c, es in s.lm.ents do for e in es {
		if e.class != "Gem_Slot" || scr(s, c) != ls do continue
		g, occ := sim_mover_at(s, c)
		if !occ || s.movers[g].class != "Gem" do return false
	}
	return true
}
