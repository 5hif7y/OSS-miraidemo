package port

// C3, familia «caminar/caer» (informe 76): modelo de nivel leido del .entities y predictor del primer
// movimiento del personaje activo, comparado con la tabla del original (informe 75).
//
// Estado de partida: instancia por defecto de cada clase (volcada del original por su inicializador,
// reports/artifacts/76-defectos-de-clase.tsv) con los campos del .entities encima (el fichero sólo guarda
// los que difieren del defecto).
//
// Reglas (cada una sale de un dato, no de ajustar a la tabla; ver informe 76):
//   R1  pared: celda de algún Wall_Set (posición + corner + (i,j,k), bit i + j·dx + k·dx·dy) => bloquea.
//   R2  valla (Fence) con blocking y sin is_floor: bloquea la arista de su celda hacia donde mira (yaw);
//       se choca al salir de su celda en esa dirección o al entrar en ella desde ese lado.
//   R3  Door cerrada (open=0) y Gate cerrada (open=0) en el destino => bloquea.
//   R4  Rock o Guy en el destino => empuje: se mueve sólo si la casilla siguiente está libre (provisional,
//       la familia «empujar» va aparte).
//   R5  caída: tras el paso se baja mientras debajo no haya pared ni valla-suelo (is_floor);
//       si debajo no hay nada en toda la columna, no se mueve.
//   Se ignoran las entidades fuera de la rejilla de proximidad (proximity_grid.jai, FUN_140311e80):
//   NOT_SNAPPED_TO_GRID, EXISTS_FOR_COSMETIC_TRANSITION_PURPOSES_ONLY, o de un grupo de existencia sin CURRENTLY_EXISTS.

import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

// Vuelca los campos leidos de las entidades de una clase en un nivel (para ver nombres y offsets).
dump_class_fields :: proc(tt: ^Type_Table, d: []u8, class: string, limit: int) {
	h, herr := entities_header(d, context.allocator)
	if herr != "" { fmt.println(herr); return }
	defer { delete(h.classes); delete(h.keys) }
	refs: [dynamic]Field_Ref
	defer delete(refs)
	fst: Fields_Stats
	p := h.records
	n := 0
	for p + 10 <= len(d) && n < limit {
		q := p + 10 + int(le32(d, p + 6))
		cls := int(le16(d, p + 4))
		if cls < len(h.classes) && h.classes[cls] == class {
			clear(&refs)
			walk_entity_fields(tt, d, p, q, h.classes, &fst, &refs)
			fmt.printfln("%s pid=%d", class, le32(d, p))
			for r in refs {
				v := d[r.vstart:min(r.vend, r.vstart + 48)]
				fmt.printfln("   bit=%d %-32s off=%#x tag=%d size=%d  %x", r.bit, r.leaf.name, r.leaf.off, r.leaf.tag, r.leaf.size, v)
			}
			n += 1
		}
		p = q
	}
}

Cell :: [3]i32

W_Ent :: struct {
	pid:   u32,
	class: string,
	own:   [64]u8, // +0x330..0x370 (Guy.skill_flags +0x340 = own[0x10], turn_order_id +0x360 = own[0x30])
	yaw:   int,    // grados, multiplo de 90 redondeado
	target_level, target_link: string, // Door: nivel y enlace de destino (vacios en las salidas de un puzle)
}

Ocean :: struct {
	ox, oy, oz: i32,
	sx, sy:     i32,
	vals:       []u8,
}

Level_Model :: struct {
	walls: map[Cell]bool,
	ents:  map[Cell][dynamic]W_Ent,
	zmin:  i32,
	// Settings.grid (Gridlike, +0x330): squares_x, squares_y (i64), wrapping (+0x348), corner Vector3i (+0x34c).
	wrap:  bool,
	gx0, gy0, gz0, gnx, gny: i32,
	has_ocean:  bool, // hay Ocean_Map: la columna sin suelo es agua
	walk_water: bool, // Settings.can_walk_into_water (+0x3a0)
	has_annihilator: bool, // hay Annihilator: el vacio mata, y se puede caer en el
	annihilator_z: i32,    // su altura: el fondo de las caidas
	gnz:           i32,    // Settings.squares_z (+0x358)
	oceans:      [dynamic]Ocean, // Ocean_Map: un byte por casilla (0 tierra, 1 agua quieta, 1+4·dir rio; informe 88)
	lily_period: f32,            // Settings.time_per_lily_update (+0x368), segundos
	falling_rate: f32,           // Settings.falling_rate (+0x374): escala la velocidad de caida (1 por defecto)
	skip_period: f32,            // Settings.time_per_skip (+0x36c), segundos
	rover_period: f32,           // Settings.time_per_rover_update (+0x364), segundos (informe 104 §104.5)
	spsx, spsy:  i32,            // Settings.squares_per_screen_x/y (+0x3a8/+0x3ac): pantallas del nivel
	prevent_annihilator: bool, // Settings.prevent_walking_into_annihilator (+0x3a1)
}

Class_Default :: struct {
	undo: [0xb0]u8,
	own:  []u8,
}

hexval :: proc(c: u8) -> u8 {
	switch c {
	case '0' ..= '9': return c - '0'
	case 'a' ..= 'f': return c - 'a' + 10
	case 'A' ..= 'F': return c - 'A' + 10
	}
	return 0
}

load_defaults :: proc(path: string) -> (m: map[string]Class_Default, ok: bool) {
	raw, err := os.read_entire_file_from_path(path, context.allocator)
	if err != nil do return
	return load_defaults_text(string(raw))
}

// La misma tabla desde texto (el plugin de Mirai la incrusta con #load).
load_defaults_text :: proc(raw: string) -> (m: map[string]Class_Default, ok: bool) {
	for line in strings.split_lines(raw) {
		f := strings.split(line, "\t")
		if len(f) < 4 || f[0] == "clase" do continue
		cd: Class_Default
		for i in 0 ..< min(0xb0, len(f[2]) / 2) do cd.undo[i] = hexval(f[2][2*i]) << 4 | hexval(f[2][2*i+1])
		cd.own = make([]u8, len(f[3]) / 2)
		for i in 0 ..< len(cd.own) do cd.own[i] = hexval(f[3][2*i]) << 4 | hexval(f[3][2*i+1])
		m[strings.clone(f[0])] = cd
	}
	return m, true
}

f32_at :: proc(b: []u8, o: int) -> f32 { return transmute(f32)u32(le32(b, o)) }

// Modelo de un nivel desde su .entities (sin ejecutar nada del juego).
level_model :: proc(tt: ^Type_Table, d: []u8, defs: map[string]Class_Default) -> (lm: Level_Model, ok: bool) {
	h, herr := entities_header(d, context.allocator)
	if herr != "" do return
	defer { delete(h.classes); delete(h.keys) }
	refs: [dynamic]Field_Ref
	defer delete(refs)
	fst: Fields_Stats
	lm.zmin = max(i32)
	buf := make([]u8, 0x440)
	defer delete(buf)
	p := h.records
	for p + 10 <= len(d) {
		q := p + 10 + int(le32(d, p + 6))
		defer p = q
		cls := int(le16(d, p + 4))
		if cls >= len(h.classes) do continue
		cname := h.classes[cls]
		cd, has := defs[cname]
		if !has do continue
		for &b in buf do b = 0
		copy(buf[0:0xb0], cd.undo[:])
		copy(buf[0x330:], cd.own)
		clear(&refs)
		if !walk_entity_fields(tt, d, p, q, h.classes, &fst, &refs) do continue
		slots: []u8
		bitcount := 0
		for r in refs {
			l := r.leaf
			if is_scalar(l.tag) && l.off >= 0 && l.off + l.size <= len(buf) {
				copy(buf[l.off:l.off + l.size], d[r.vstart:r.vend])
			} else if l.name == "wall_data.bits.slots" {
				n := int(le64(d, r.vstart))
				slots = d[r.vstart + 8:r.vstart + 8 + 8 * n]
			}
		}
		if cname == "Wall_Set" do bitcount = int(le64(buf, 0x358))
		pos := [3]f32{f32_at(buf, 0), f32_at(buf, 4), f32_at(buf, 8)}
		flags := le64(buf, 0x28)
		pc := Cell{i32(math.round(pos[0])), i32(math.round(pos[1])), i32(math.round(pos[2]))}
		if cname == "Wall_Set" {
			// Un Wall_Set de un grupo de existencia sin CURRENTLY_EXISTS no existe (818 de 11.5k: puentes y muros
			// que aparecen al activar algo; informe 83). Mismo filtro que la rejilla de proximidad.
			if flags & 0x2000000 != 0 && flags & 0x4000000 == 0 do continue
			// Wall_Set.kind (+0x380): 77 de 11.6k son kind 1 (pink_platforms: el original camina por sus casillas). No son pared: +9 pasos de ajuste y +4 de medicion, ningun paso empeora. PORT_PARED_KIND=dentro las vuelve a contar.
			if len(buf) > 0x380 && buf[0x380] != 0 && os.get_env("PORT_PARED_KIND", context.temp_allocator) != "dentro" do continue
			corner := Cell{i32(le32(buf, 0x330)), i32(le32(buf, 0x334)), i32(le32(buf, 0x338))}
			dims := [3]int{int(i32(le32(buf, 0x33c))), int(i32(le32(buf, 0x340))), int(i32(le32(buf, 0x344)))}
			nb := dims[0] * dims[1] * dims[2]
			wq := [2]f32{f32_at(buf, 0x20), f32_at(buf, 0x24)}
			wyaw := ((int(math.round(math.to_degrees(2 * math.atan2(f64(wq[0]), f64(wq[1]))) / 90)) * 90) % 360 + 360) % 360
			for idx in 0 ..< min(nb, bitcount, 8 * len(slots)) {
				if (slots[idx >> 3] >> uint(idx & 7)) & 1 == 0 do continue
				// local = corner + (i,j,k), girado por el yaw de la entidad (orientation; ~130 de 11.5k Wall_Set
				// estan girados 90/180/270, informe 80) y trasladado a su posicion.
				lx := corner[0] + i32(idx % dims[0])
				ly := corner[1] + i32(idx / dims[0] % dims[1])
				switch wyaw {
				case 90:  lx, ly = -ly, lx
				case 180: lx, ly = -lx, -ly
				case 270: lx, ly = ly, -lx
				}
				c := Cell{pc[0] + lx, pc[1] + ly, pc[2] + corner[2] + i32(idx / (dims[0] * dims[1]))}
				lm.walls[c] = true
				lm.zmin = min(lm.zmin, c[2])
			}
			continue
		}
		if cname == "Settings" {
			lm.gnx, lm.gny = i32(le64(buf, 0x330)), i32(le64(buf, 0x338))
			lm.wrap = buf[0x348] != 0
			lm.gx0, lm.gy0, lm.gz0 = i32(le32(buf, 0x34c)), i32(le32(buf, 0x350)), i32(le32(buf, 0x354))
			lm.gnz = i32(le32(buf, 0x358)) // squares_z
			lm.walk_water = buf[0x3a0] != 0
			lm.prevent_annihilator = buf[0x3a1] != 0
			lm.lily_period = f32_at(buf, 0x368)
			lm.falling_rate = f32_at(buf, 0x374)
			lm.skip_period = f32_at(buf, 0x36c)
			lm.rover_period = f32_at(buf, 0x364)
			lm.spsx, lm.spsy = i32(le32(buf, 0x3a8)), i32(le32(buf, 0x3ac))
			continue
		}
		if cname == "Annihilator" {
			// el fondo de una caida al vacio es la altura del Annihilator: 50 de 50 niveles del paseo terminan la
			// caida (FALLING casilla a casilla y un TELEPORT final, flags 0x189) en su z (informe 92)
			lm.annihilator_z = lm.has_annihilator ? max(lm.annihilator_z, pc[2]) : pc[2]
			lm.has_annihilator = true
		}
		if cname == "Ocean_Map" {
			lm.has_ocean = true
			oc := Ocean{ox = pc[0] + i32(le32(buf, 0x34c)), oy = pc[1] + i32(le32(buf, 0x350)), oz = pc[2],
				sx = i32(le64(buf, 0x330)), sy = i32(le64(buf, 0x338))}
			for r in refs do if r.leaf.name == "ocean_values" {
				nv := int(le64(d, r.vstart))
				oc.vals = d[r.vstart + 8:r.vstart + 8 + nv]
			}
			if int(oc.sx * oc.sy) == len(oc.vals) do append(&lm.oceans, oc)
			continue
		}
		// filtro de la rejilla de proximidad (FUN_140311e80)
		// las Promesst_Light con NOT_SNAPPED_TO_GRID (landmines_v3) si cuentan: su rayo existe en el original (informe 95)
		if (flags & 0x200 != 0 && cname != "Promesst_Light") || flags & 0x20000000 != 0 do continue
		if flags & 0x2000000 != 0 && flags & 0x4000000 == 0 do continue
		if abs(pos[0] - f32(pc[0])) > 0.01 || abs(pos[1] - f32(pc[1])) > 0.01 || abs(pos[2] - f32(pc[2])) > 0.01 do continue
		e := W_Ent{pid = le32(d, p), class = cname}
		copy(e.own[:], buf[0x330:0x370])
		if cname == "Door" {
			for r in refs {
				if r.leaf.name != "target_level" && r.leaf.name != "target_link" do continue
				n := int(le64(d, r.vstart))
				if n <= 0 || r.vstart + 8 + n > len(d) do continue
				t := string(d[r.vstart + 8:r.vstart + 8 + n])
				if r.leaf.name == "target_level" do e.target_level = t
				else do e.target_link = t
			}
		}
		qz, qw := f32_at(buf, 0x20), f32_at(buf, 0x24)
		yaw := int(math.round(math.to_degrees(2 * math.atan2(f64(qz), f64(qw)))))
		e.yaw = ((yaw % 360) + 360) % 360
		if e.pid == 0 do continue
		if pc not_in lm.ents do lm.ents[pc] = make([dynamic]W_Ent)
		append(&lm.ents[pc], e)
	}
	return lm, true
}

// Valor del oceano en una casilla (a la altura del Ocean_Map): -1 si no hay oceano ahi.
ocean_at :: proc(lm: ^Level_Model, c: Cell) -> int {
	for &o in lm.oceans {
		if c[2] != o.oz do continue
		i, j := c[0] - o.ox, c[1] - o.oy
		if i >= 0 && j >= 0 && i < o.sx && j < o.sy do return int(o.vals[i + j * o.sx])
	}
	return -1
}

DIR_CELLS := [5]Cell{{0, 0, 0}, {1, 0, 0}, {0, 1, 0}, {-1, 0, 0}, {0, -1, 0}} // Direction: NONE, EAST, NORTH, WEST, SOUTH

dir_angle :: proc(d: Cell) -> int {
	if d[0] == 1 do return 0
	if d[1] == 1 do return 90
	if d[0] == -1 do return 180
	return 270
}

// Obstaculos estaticos (informe 77, medidos en la mitad de ajuste del paseo): Gate cerrada, Monster, Tree,
// Freezer, Sign, Judge. Door NO bloquea (es la puerta a otro nivel: 17 de 21 pasos entran con open = 0).
w_blocks :: proc(e: W_Ent) -> bool {
	switch e.class {
	case "Gate": return e.own[8] == 0
	case "Monster", "Tree", "Freezer", "Sign", "Judge": return true
	}
	return false
}

// Moviles: se empujan (o se intercambian con TELEPORT); su posicion se sigue paso a paso.
is_mover_class :: proc(c: string) -> bool {
	switch c {
	case "Guy", "Rock", "Mirror", "Gem", "Promesst_Light": return true
	}
	return false
}
SKILL_TAKE_GEMS :: 0x80

w_support :: proc(lm: ^Level_Model, c: Cell) -> bool {
	if c in lm.walls do return true
	for k in 0 ..< 2 {
		cc := Cell{c[0], c[1], c[2] + i32(k)}
		if es, has := lm.ents[cc]; has {
			for e in es do if e.class == "Fence" && e.own[1] != 0 do return true
			// plataforma de ascensor: suelo como la valla-suelo (make_a_right 3, three_artifacts_v3 0; informe 112
			// §112.7). PORT_ASCENSOR=no lo quita.
			if ascensor_suelo() do for e in es do if e.class == "Elevator_Platform" do return true
		}
	}
	return false
}

ascensor_cache := -1
ascensor_suelo :: proc() -> bool {
	if ascensor_cache < 0 do ascensor_cache = os.get_env("PORT_ASCENSOR", context.temp_allocator) != "no" ? 1 : 0
	return ascensor_cache == 1
}

// Primer movimiento del personaje `pid` en la casilla `p` hacia `d`. Devuelve la casilla final.
predict_move :: proc(lm: ^Level_Model, pid: u32, p: Cell, d: Cell) -> Cell {
	t := p + d
	if t in lm.walls do return p // R1
	ang := dir_angle(d)
	for side in 0 ..< 2 { // R2
		cell := side == 0 ? p : t
		want := side == 0 ? ang : (ang + 180) % 360
		if es, has := lm.ents[cell]; has {
			for e in es do if e.class == "Fence" && e.own[0] != 0 && e.own[1] == 0 && e.yaw == want do return p
		}
	}
	push := false
	if es, has := lm.ents[t]; has {
		for e in es {
			if e.pid == pid do continue
			if w_blocks(e) do return p // R3
			if e.class == "Rock" || e.class == "Guy" do push = true
		}
	}
	if push { // R4
		r := t + d
		if r in lm.walls do return p
		if es, has := lm.ents[r]; has {
			for e in es do if e.class == "Rock" || e.class == "Guy" || w_blocks(e) do return p
		}
	}
	z := t[2] // R5
	lo := lm.zmin - 1
	for !w_support(lm, Cell{t[0], t[1], z - 1}) && z > lo do z -= 1
	if z <= lo do return p
	return Cell{t[0], t[1], z}
}

parse_vec :: proc(s: string) -> (v: [3]f32) {
	t := strings.trim(s, "[] ")
	parts := strings.split(t, ",", context.temp_allocator)
	for i in 0 ..< min(3, len(parts)) {
		f, _ := strconv.parse_f32(strings.trim_space(parts[i]))
		v[i] = f
	}
	return
}

// caminar <levels.package> <exe> <defectos.tsv> <tabla.tsv> <paredes.tsv> [nulo]
// Compara la prediccion con la tabla del original para el personaje activo. Particion fijada de antemano:
// crc32(nivel) par = ajuste, impar = medicion. «nulo» = control (siempre quieto).
c3_walk_eval :: proc(p: Package, tt: ^Type_Table, defs_path, tabla_path, par_path: string, null_model: bool) {
	defs, dok := load_defaults(defs_path)
	if !dok { fmt.println("no puedo leer los defectos"); return }
	active := make(map[string]u32)
	praw, perr := os.read_entire_file_from_path(par_path, context.allocator)
	if perr != nil { fmt.println("no puedo leer paredes"); return }
	for line in strings.split_lines(string(praw)) {
		if !strings.has_prefix(line, "@personajes\t") do continue
		f := strings.split(line, "\t")
		if len(f) < 4 || f[3] == "" do continue
		idx, _ := strconv.parse_int(f[2])
		pids := strings.split(f[3], ",")
		if idx >= 0 && idx < len(pids) {
			v, _ := strconv.parse_u64(pids[idx])
			active[strings.clone(f[1])] = u32(v)
		}
	}
	files := make(map[string][]u8)
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		files[name] = p.data[int(e.offset):int(e.offset + e.size)]
	}
	traw, terr := os.read_entire_file_from_path(tabla_path, context.allocator)
	if terr != nil { fmt.println("no puedo leer la tabla"); return }
	models := make(map[string]Level_Model)
	ok_n, tot_n: [2]int
	inactive_still, inactive_n := 0, 0
	for line in strings.split_lines(string(traw)) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 5 || f[0] == "nivel" do continue
		lv := f[0]
		act, has := active[lv]
		if !has do continue
		pid64, _ := strconv.parse_u64(f[2])
		a, b := parse_vec(f[3]), parse_vec(f[4])
		if u32(pid64) != act {
			inactive_n += 1
			if a == b do inactive_still += 1
			continue
		}
		if lv not_in models {
			d, found := files[lv]
			if !found do continue
			lm, _ := level_model(tt, d, defs)
			models[lv] = lm
		}
		lm := &models[lv]
		dv := Cell{}
		switch f[1] {
		case "+x": dv = {1, 0, 0}
		case "-x": dv = {-1, 0, 0}
		case "+y": dv = {0, 1, 0}
		case "-y": dv = {0, -1, 0}
		}
		pc := Cell{i32(math.round(a[0])), i32(math.round(a[1])), i32(math.round(a[2]))}
		// Desde el informe 77 el primer movimiento lo da el mismo simulador que el paseo (un paso).
		pr := pc
		if !null_model {
			sim := sim_make(lm)
			sim.fall_cells = 6 // la tabla simula 60 fotogramas
			sim.step_frames = 60
			_ = sim_command(&sim, act, dv, true)
			if mv, ok := sim.movers[act]; ok do pr = mv.pos
			delete(sim.movers)
		}
		good := abs(f32(pr[0]) - b[0]) < 0.01 && abs(f32(pr[1]) - b[1]) < 0.01 && abs(f32(pr[2]) - b[2]) < 0.01
		s := hash.crc32(transmute([]u8)lv) % 2
		tot_n[s] += 1
		if good do ok_n[s] += 1
	}
	fmt.printfln("caminar/caer%s: personaje activo, primer movimiento", null_model ? " (CONTROL nulo: siempre quieto)" : "")
	fmt.printfln("   ajuste:   %d de %d = %.1f%%", ok_n[0], tot_n[0], 100 * f64(ok_n[0]) / f64(max(tot_n[0], 1)))
	fmt.printfln("   medicion: %d de %d = %.1f%%", ok_n[1], tot_n[1], 100 * f64(ok_n[1]) / f64(max(tot_n[1], 1)))
	fmt.printfln("   personajes no activos quietos: %d de %d", inactive_still, inactive_n)
}

// paredes-cmp <levels.package> <exe> <defectos.tsv> <paredes.tsv>: celdas de pared del port (desde el fichero)
// contra las del original tras arrancar el nivel (volcado del arnes).
c3_walls_compare :: proc(p: Package, tt: ^Type_Table, defs_path, par_path: string) {
	defs, _ := load_defaults(defs_path)
	praw, _ := os.read_entire_file_from_path(par_path, context.allocator)
	orig := make(map[string]map[Cell]bool)
	// posiciones de los Wall_Set del original: se toman del modelo del port (mismo pid) — se comparan los bits
	// y corner/dimensiones fila a fila por pid.
	rows := make(map[string][dynamic]string)
	for line in strings.split_lines(string(praw)) {
		if line == "" || line[0] == '@' || strings.has_prefix(line, "nivel\t") do continue
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 7 do continue
		if f[0] not_in rows do rows[strings.clone(f[0])] = make([dynamic]string)
		append(&rows[f[0]], strings.clone(line))
	}
	_ = orig
	same, total := 0, 0
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		rs, has := rows[name]
		if !has do continue
		total += 1
		// del port: por pid, corner+dims+bits como cadena comparable
		d := p.data[int(e.offset):int(e.offset + e.size)]
		mine := wallset_rows(tt, d, defs)
		eq := len(mine) == len(rs)
		if eq {
			for r in rs {
				f := strings.split(r, "\t", context.temp_allocator)
				key := fmt.tprintf("%s\t%s\t%s\t%s", f[1], f[3], f[4], f[6])
				if key not_in mine { eq = false; break }
			}
		}
		if eq do same += 1
		else if total - same <= 5 do fmt.printfln("   distinto: %s (port %d Wall_Set, original %d)", name, len(mine), len(rs))
	}
	fmt.printfln("Wall_Set del port (fichero + defectos) == original tras arrancar (pid, corner, dimensions, bits): %d de %d niveles  ->  %s",
		same, total, same == total && total > 0 ? "TODO CUADRA" : "HAY DIFERENCIAS")
}

wallset_rows :: proc(tt: ^Type_Table, d: []u8, defs: map[string]Class_Default) -> map[string]bool {
	out := make(map[string]bool)
	h, herr := entities_header(d, context.allocator)
	if herr != "" do return out
	defer { delete(h.classes); delete(h.keys) }
	refs: [dynamic]Field_Ref
	defer delete(refs)
	fst: Fields_Stats
	buf := make([]u8, 0x440)
	defer delete(buf)
	cd := defs["Wall_Set"]
	p := h.records
	for p + 10 <= len(d) {
		q := p + 10 + int(le32(d, p + 6))
		defer p = q
		cls := int(le16(d, p + 4))
		if cls >= len(h.classes) || h.classes[cls] != "Wall_Set" do continue
		for &b in buf do b = 0
		copy(buf[0:0xb0], cd.undo[:])
		copy(buf[0x330:], cd.own)
		clear(&refs)
		walk_entity_fields(tt, d, p, q, h.classes, &fst, &refs)
		slots: []u8
		for r in refs {
			l := r.leaf
			if is_scalar(l.tag) && l.off >= 0 && l.off + l.size <= len(buf) do copy(buf[l.off:l.off + l.size], d[r.vstart:r.vend])
			else if l.name == "wall_data.bits.slots" { n := int(le64(d, r.vstart)); slots = d[r.vstart + 8:r.vstart + 8 + 8 * n] }
		}
		dims := [3]i32{i32(le32(buf, 0x33c)), i32(le32(buf, 0x340)), i32(le32(buf, 0x344))}
		nb := int(dims[0]) * int(dims[1]) * int(dims[2])
		sb := strings.builder_make(context.temp_allocator)
		for i in 0 ..< min((nb + 7) / 8, len(slots)) do fmt.sbprintf(&sb, "%02x", slots[i])
		key := fmt.aprintf("%d\t[%d, %d, %d]\t[%d, %d, %d]\t%s", le32(d, p), i32(le32(buf, 0x330)), i32(le32(buf, 0x334)), i32(le32(buf, 0x338)),
			dims[0], dims[1], dims[2], strings.to_string(sb))
		out[key] = true
	}
	return out
}

// ------------------------------------------------------------------ paseo (varios pasos)
// Simulacion de varios movimientos: Guy y Rock son moviles (su posicion cambia); el resto es estatico.
// Reglas: las de predict_move, mas empuje de un movil (R4) que cae (R5) y soporte sobre moviles.

Sim :: struct {
	stack_monsters: [dynamic]Cell, // Monster en medio de una pila: se mueve con ella (from_the_depths)
	stack_lilies:   [dynamic]u32,  // nenufar encima de una pila (removal_v2: sobre la cabeza del Guy): viaja con ella
	lm:         ^Level_Model,
	movers:     map[u32]Mover,
	fall_cells: i32,   // casillas que cae al vacio en el primer paso: 6 en 60 fotogramas (tabla), 11 en 90 (paseo)
	fall_more:  i32,   // y en cada paso siguiente: 15 en 90 fotogramas (velocidad final ~10 casillas/s)
	chars:      []u32, // lista de personajes controlables (+0x4230): el control pasa al siguiente si el activo se pierde
	lilies:     map[u32]Lily_State, // nenufares: flotan, se mueven solos con la corriente (informe 88)
	rovers:     map[u32]Rover_State, // Rover: avanza solo cada time_per_rover_update; bloqueado, da la vuelta (informe 104)
	rover_tick: [dynamic]bool,       // fotogramas con tic de Rover (reloj f32 desde el inicio del nivel)
	rover_acc:  f32,
	frame:      int,   // fotogramas desde el inicio del nivel (el reloj de los nenufares)
	step_frames: int,  // fotogramas por orden (90 en el paseo)
	cur_active: u32,
	next_pid:   u32, // pids nuevos (Rock de TRANSMUTE): 0xF0000000 + n, fuera de la comparacion
	frozen:     bool, // el juego dejo de aceptar ordenes tras un teletransporte ENDPOINT fallido (informe 95)
	ajeno:      u8,   // quien mueve al que llama a sim_fall: 0 su propio paso, 1 grupo hechizado, 2 empujado en fila (informe 112 §112.14)
	entra_agua: bool, // sim_fall dejo entrar al agua por §112.14: la comprobacion PORT_AGUA_CAIDA del activo no la deshace
	game_over:  bool, // sin uso: los demas personajes siguen tras una muerte (arcadia_surprise_big2)
}

Rover_State :: struct {
	pos: Cell,
	dir: Cell,
	stalled: bool,
}

Lily_State :: struct {
	pos: Cell,
	dir: u8, // Direction actual (moving_direction +0x330 al empezar)
}

Mover :: struct {
	class:  string,
	pos:    Cell,
	skills: u32, // Guy.skill_flags (+0x340): MULTIPUSH 1, SINGLE_PUSH 2, PULL 4, TELEPORT 8, ...
	follows: u32, // Guy.turn_order_id (+0x360): pid del personaje cuyo movimiento repite
	dead:    bool, // Status_Flags.DEAD: ya no se mueve
	stuck:   bool, // teletransporte ENDPOINT fallido: el Guy se queda y ya no recibe ordenes (informe 95)
	falling: bool, // cae al vacio: sigue cayendo en los pasos siguientes hasta corner.z + 6 de la rejilla
	land:    bool, // cae sobre algo que esta mas lejos de lo que da tiempo a caer en el paso: aterriza en land_z
	land_z:  i32,
	facing:  Cell, // direccion de su ultimo paso horizontal en esa misma direccion (0 si aun no anduvo): §112.15
	props:    u16,  // Rock.properties (+0x332): & 2 = piedra que flota y salta
	skipping: bool, // piedra de salto en marcha (skipping_stones.jai)
	skip_dir: Cell,
	skip_t:   int,  // fotograma absoluto del proximo salto
	skip_t0:  int,  // fotograma del primer salto
	skip_n:   int,  // saltos ya dados (PORT_SALTO_FRACCION: skip_t0 + n·time_per_skip sin redondear; no mejora, informe 104)
}
SKILL_PROTECTION :: 0x10
SKILL_TELEPORT :: 0x8

SKILL_MULTIPUSH :: 0x1
SKILL_SINGLE_PUSH :: 0x2
SKILL_PULL :: 0x4

sim_make :: proc(lm: ^Level_Model) -> (s: Sim) {
	s.lm = lm
	for c, es in lm.ents {
		for e in es do if e.class == "Lily" && e.own[0x18] == 0 do s.lilies[e.pid] = Lily_State{c, e.own[0]} // nonmoving (+0x348) se queda quieto
		if os.get_env("PORT_ROVER", context.temp_allocator) != "no" {
			// Rover: mirrorable +0x330, stalled +0x331, forward +0x333; rumbo = yaw, al reves si no forward
			for e in es do if e.class == "Rover" {
				d := yaw_dir(e.yaw)
				if e.own[3] == 0 do d = -d
				s.rovers[e.pid] = Rover_State{c, d, e.own[1] != 0}
			}
		}
		for e in es do if is_mover_class(e.class) {
			sk, fo: u32
			if e.class == "Guy" {
				sk = u32(e.own[0x10]) | u32(e.own[0x11]) << 8 | u32(e.own[0x12]) << 16 | u32(e.own[0x13]) << 24
				fo = u32(e.own[0x30]) | u32(e.own[0x31]) << 8 | u32(e.own[0x32]) << 16 | u32(e.own[0x33]) << 24
			}
			pr: u16
			if e.class == "Rock" do pr = u16(e.own[2]) | u16(e.own[3]) << 8
			s.movers[e.pid] = Mover{class = e.class, pos = c, skills = sk, follows = fo, props = pr}
			// properties & 4 (sick_270_small, la unica Rock del corpus con ese bit): ya salta al empezar el nivel,
			// en la direccion de move_theta (+0x334), desde el fotograma 0 (informe 104 §104.4)
			if e.class == "Rock" && pr & 6 == 6 && os.get_env("PORT_SALTA_AL_EMPEZAR", context.temp_allocator) != "no" {
				o := e.own
				th := (transmute(^f32)&o[4])^
				m := s.movers[e.pid]
				m.skipping = true
				m.skip_dir = Cell{i32(math.round(math.cos(th * math.PI / 180))), i32(math.round(math.sin(th * math.PI / 180))), 0} // grados
				m.skip_t = 0; m.skip_t0 = 0
				s.movers[e.pid] = m
				if os.get_env("PORT_SALTA_DIAG", context.temp_allocator) != "" do fmt.printfln("SALTA\t%v\t%v\t%v", c, th, m.skip_dir)
			}
		}
	}
	return
}

// Orden fijo (informe 112 §112.1): el orden de recorrido de un map de Odin depende de la semilla del map y
// cambia entre ejecuciones del mismo binario; las pilas de Rock (pole_vault, bard_triangle, i_beam_v2) daban
// resultados distintos de una ejecucion a otra. Con orden fijo todo recorrido que cambia el estado va por pid
// creciente. PORT_ORDEN=no vuelve al orden del map.
walk_step: int // paso en curso del paseo (para los diagnosticos)
orden_fijo_cache := -1
orden_fijo :: proc() -> bool {
	if orden_fijo_cache < 0 do orden_fijo_cache = os.get_env("PORT_ORDEN", context.temp_allocator) != "no" ? 1 : 0
	return orden_fijo_cache == 1
}

pids_ordenados :: proc(m: map[u32]$T) -> []u32 {
	keys := make([dynamic]u32, 0, len(m), context.temp_allocator)
	for pid in m do append(&keys, pid)
	if orden_fijo() do slice.sort(keys[:])
	return keys[:]
}

// Tras sim_fall, la copia local del movil recoge su estado de caida. Antes solo se copiaba `falling` y se perdian
// `land`/`land_z` de la caida larga (PORT_CAIDA_LARGA): el Guy que andaba a una caida larga seguia cayendo al vacio
// en el paso siguiente (bottom_bridge_v2 2; informe 112 §112.10). PORT_ATERRIZA=no vuelve a copiar solo `falling`.
copia_caida :: proc(dst: ^Mover, src: Mover) {
	dst.falling = src.falling
	if aterriza_cache < 0 do aterriza_cache = os.get_env("PORT_ATERRIZA", context.temp_allocator) != "no" ? 1 : 0
	if aterriza_cache == 1 { dst.land = src.land; dst.land_z = src.land_z }
}
aterriza_cache := -1

sim_rover_at :: proc(s: ^Sim, c: Cell, except: u32 = 0) -> (u32, bool) {
	best, found := u32(0), false
	for pid, r in s.rovers do if pid != except && r.pos == c {
		if !orden_fijo() do return pid, true
		if !found || pid < best { best = pid; found = true }
	}
	return best, found
}

ROVER_COMMIT := 3 // un tic en el fotograma 89 del paso no se ve hasta el paso siguiente (vertical_promesst_v2)

// Tic de Rover (informe 104 §104.5): cada uno avanza una casilla en su rumbo; si la casilla esta ocupada (muro,
// entidad que bloquea, movil, otro Rover) gasta el tic en dar la vuelta. Lo que lleva encima viaja con el.
sim_rover_tick :: proc(s: ^Sim) {
	keys := make([dynamic]u32, context.temp_allocator)
	for pid in s.rovers do append(&keys, pid)
	slice.sort(keys[:])
	for pid in keys {
		r := s.rovers[pid]
		if r.stalled do continue
		// on_current_screen (+0x5a5): solo se mueve el Rover de la pantalla del personaje activo (environment_art_background,
		// best_beam_colors, zachtronics*: el Rover de otra pantalla no se mueve en el original)
		if os.get_env("PORT_ROVER_PANTALLA", context.temp_allocator) == "si" { // opt-in: empeora el ajuste (vertical_promesst_v2), informe 104
			if am, ok := s.movers[s.cur_active]; ok && screen_of(s.lm, am.pos) != screen_of(s.lm, r.pos) do continue
		}
		t := wrapc(s.lm, r.pos + r.dir)
		blocked := sim_static_blocks(s, t) || sim_fence_edge(s, r.pos, r.dir)
		// el Rover empuja una casilla al movil que tiene delante si detras esta libre (forbidden_room 2: Move_Type 7
		// causado por el Rover; skipping_promesst). Informe 112 §112.24. PORT_ROVER_EMPUJA=no lo quita.
		if q, occ := sim_mover_at(s, t); occ && !blocked && os.get_env("PORT_ROVER_EMPUJA", context.temp_allocator) != "no" {
			n := wrapc(s.lm, t + r.dir)
			_, occ2 := sim_mover_at(s, n, q)
			_, rov2 := sim_rover_at(s, n, pid)
			if !occ2 && !rov2 && n not_in s.lm.walls && !sim_static_blocks(s, n) && !sim_fence_edge(s, t, r.dir) {
				qm := s.movers[q]
				qm.pos = n
				if fr, ok := sim_fall(s, n, q); ok { qm.pos = fr; copia_caida(&qm, s.movers[q]) }
				s.movers[q] = qm
				if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" do fmt.printfln("ROVEREMPUJA\t%s\t%d\t%d\t%v\t%v", walk_level, walk_step, q, t, qm.pos)
			}
		}
		if _, occ := sim_mover_at(s, t); occ do blocked = true
		if _, occ := sim_rover_at(s, t, pid); occ do blocked = true
		if os.get_env("PORT_ROVER_SUELO", context.temp_allocator) != "" && !blocked && !w_support(s.lm, t - Cell{0, 0, 1}) do blocked = true
		if blocked {
			r.dir = -r.dir
			s.rovers[pid] = r
			continue
		}
		riders := make([dynamic]u32, context.temp_allocator)
		if q, on := sim_mover_at(s, r.pos + Cell{0, 0, 1}); on {
			append(&riders, q)
			sim_stack_above(s, q, &riders)
		}
		d := t - r.pos
		r.pos = t
		s.rovers[pid] = r
		sim_shift(s, riders[:], d)
	}
}

sim_mover_at :: proc(s: ^Sim, c: Cell, except: u32 = 0) -> (u32, bool) {
	// dos moviles en la misma casilla (pila mal resuelta): gana el de menor pid, no el primero del map
	// (el orden de un map de Odin cambia de una ejecucion a otra; informe 112 §112.1)
	best, found := u32(0), false
	for pid, m in s.movers do if pid != except && m.pos == c {
		if !orden_fijo() do return pid, true
		if !found || pid < best { best = pid; found = true }
	}
	return best, found
}

sim_static_blocks :: proc(s: ^Sim, c: Cell) -> bool {
	if c in s.lm.walls do return true
	if _, occ := sim_rover_at(s, c); occ do return true
	if es, has := s.lm.ents[c]; has {
		for e in es {
			if e.class == "Gate" { if !gate_open(s, e) do return true; continue }
			if w_blocks(e) do return true
		}
	}
	return false
}

// Interruptor y compuerta (informe 95): un Switch esta pulsado si hay un movil en su casilla; una Gate con
// interruptores de su mismo flavor (+0x330) esta abierta si alguno esta pulsado, al reves con notted (+0x33b).
// Sin interruptores de su flavor, la del fichero (open +0x338).
gate_open :: proc(s: ^Sim, e: W_Ent) -> bool {
	if os.get_env("PORT_SIN_INTERRUPTOR", context.temp_allocator) != "" do return e.own[8] != 0
	e := e
	flavor := (transmute(^u64)&e.own[0])^
	has_switch, pressed := false, false
	for c, es in s.lm.ents do for sw0 in es {
		sw := sw0
		if sw.class != "Switch" || (transmute(^u64)&sw.own[0])^ != flavor do continue
		has_switch = true
		if _, occ := sim_mover_at(s, c); occ do pressed = true
	}
	if !has_switch {
		// sin interruptores de su flavor: una compuerta notted esta abierta (fall_reset_v2: el volcado dice open=1)
		if e.own[0xb] != 0 && os.get_env("PORT_NOTTED_SOLA", context.temp_allocator) != "cerrada" do return true
		return e.own[8] != 0
	}
	return pressed != (e.own[0xb] != 0)
}

sim_fence_edge :: proc(s: ^Sim, p, d: Cell) -> bool {
	t := p + d
	ang := dir_angle(d)
	for side in 0 ..< 2 {
		cell := side == 0 ? p : t
		want := side == 0 ? ang : (ang + 180) % 360
		if es, has := s.lm.ents[cell]; has {
			for e in es do if e.class == "Fence" && e.own[0] != 0 && e.own[1] == 0 && e.yaw == want do return true
		}
	}
	return false
}

sim_lily_at :: proc(s: ^Sim, c: Cell) -> (u32, bool) {
	best, found := u32(0), false
	for pid, l in s.lilies do if l.pos == c {
		if !orden_fijo() do return pid, true
		if !found || pid < best { best = pid; found = true }
	}
	return best, found
}

sim_support :: proc(s: ^Sim, c: Cell, self: u32) -> bool {
	if w_support(s.lm, c) do return true
	// una compuerta cerrada y un Monster son solidos: lo que llega encima se queda encima (torus_bard 4-5,
	// priest_warrior_descent 5; informe 112 §112.8). PORT_GATE_SUELO=no y PORT_MONSTRUO_SUELO=no los quitan.
	if es, has := s.lm.ents[c]; has {
		for e in es {
			if e.class == "Gate" && os.get_env("PORT_GATE_SUELO", context.temp_allocator) != "no" && !gate_open(s, e) do return true
			if e.class == "Monster" && os.get_env("PORT_MONSTRUO_SUELO", context.temp_allocator) != "no" do return true
		}
	}
	if _, on := sim_rover_at(s, c); on do return true
	if _, on := sim_lily_at(s, c + Cell{0, 0, 1}); on do return true // de pie sobre un nenufar (misma altura)
	_, has := sim_mover_at(s, c, self)
	return has
}

// Guy con PROTECTION sostenido por un ataque: en stuck_up_v2 el clerigo anda a z 5 sobre el vacio dentro del fuego
// cruzado de los dragones, y en escape_bridge a z 7 sobre el agua junto a goblins. Si la casilla esta en el fuego de
// un dragon (Monster & 2, su yaw, misma altura) o es contigua a un goblin (Monster & 1, misma altura), no cae.
// PORT_SOSTEN=no lo quita; =fuego o =goblin dejan solo una de las dos mitades.
sim_protected_held :: proc(s: ^Sim, t: Cell, self: u32) -> bool {
	m, ok := s.movers[self]
	if !ok || m.class != "Guy" || m.dead || m.skills & SKILL_PROTECTION == 0 do return false
	modo := os.get_env("PORT_SOSTEN", context.temp_allocator)
	if modo == "no" do return false
	if modo != "fuego" {
		for d in ([4]Cell{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}}) {
			if es, has := s.lm.ents[t + d]; has do for e in es do if e.class == "Monster" && e.own[0] & 1 != 0 do return true
		}
	}
	if modo != "goblin" && en_fuego_dragon(s, t, self) do return true
	return false
}

// La casilla t esta en la linea de fuego de un dragon (Monster & 2, su yaw, misma altura), sin muro, obstaculo ni
// otro movil (salvo self) por medio.
en_fuego_dragon :: proc(s: ^Sim, t: Cell, self: u32) -> bool {
	for c, es in s.lm.ents {
		if c[2] != t[2] do continue
		for e in es {
			if e.class != "Monster" || e.own[0] & 2 == 0 do continue
			d := yaw_dir(e.yaw)
			if (t - c)[0] * d[1] != (t - c)[1] * d[0] do continue // fuera de la linea
			f := c + d
			for _ in 0 ..< 64 {
				if f == t do return true
				if f in s.lm.walls || sim_static_blocks(s, f) do break
				if _, occ := sim_mover_at(s, f, self); occ do break
				f += d
			}
		}
	}
	return false
}

// Guy con PROTECTION junto a otro Guy que esta en el fuego de un dragon: los dos quedan sostenidos sobre el agua
// (cleric_fly_intro3_v2: el clerigo de [8, 7] junto al Guy de [7, 7] en el fuego; stone_stopper3_v2: [22, 1] junto
// a [22, 2]). Si self no tiene PROTECTION, basta con que el propio self este en el fuego y un vecino la tenga.
sim_held_vecino :: proc(s: ^Sim, t: Cell, self: u32) -> bool {
	m, ok := s.movers[self]
	if !ok || m.class != "Guy" || m.dead do return false
	for d in ([4]Cell{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}}) {
		g, occ := sim_mover_at(s, t + d, self)
		if !occ do continue
		gm := s.movers[g]
		if gm.class != "Guy" do continue // muerto en el port o no (el original no lo mata: lo cubre el clerigo)
		if m.skills & SKILL_PROTECTION != 0 && en_fuego_dragon(s, t + d, g) do return true
		if gm.skills & SKILL_PROTECTION != 0 && en_fuego_dragon(s, t, self) do return true
	}
	return false
}

// Caida de un movil desde `t`: devuelve la z final, o ok=false si la columna esta vacia.
// Caida desde `t`. Columna sin nada debajo: con Ocean_Map es agua y no se entra (salvo can_walk_into_water);
// sin oceano es el vacio: se cae `fall_cells` casillas por paso hasta corner.z + 6 (informe 79).
sim_fall :: proc(s: ^Sim, t: Cell, self: u32) -> (Cell, bool) {
	if sim_protected_held(s, t, self) do return t, true
	z := t[2]
	lo := s.lm.zmin - 1
	// nivel sin paredes (solo vallas-suelo: musical_staircase_v2, stuck_up_v2): zmin quedaba en el maximo de i32 y
	// toda casilla parecia el vacio. El fondo es entonces la entidad mas baja.
	if s.lm.zmin == max(i32) && os.get_env("PORT_ZMIN_VIEJO", context.temp_allocator) == "" {
		lo = t[2]
		for c, _ in s.lm.ents do lo = min(lo, c[2])
		lo -= 1
	}
	for !sim_support(s, Cell{t[0], t[1], z - 1}, self) && z > lo do z -= 1
	// El Annihilator (su z, bottom_z) se traga lo que cae por debajo de el aunque mas abajo haya suelo: repel 2 y
	// quick_redirect_v5 3 llegan a z -5 y desaparecen (TELEPORT (0, 0, -1)), sin aterrizar en la pared de z -7 ni en
	// el agua (informe 112 §112.10). PORT_ANIQUILA_ANTES=no lo quita.
	if s.lm.has_annihilator && !s.lm.prevent_annihilator && z < bottom_z(s.lm) && t[2] > bottom_z(s.lm) && s.fall_cells > 0 && os.get_env("PORT_ANIQUILA_ANTES", context.temp_allocator) != "no" {
		m := s.movers[self]
		m.falling = true
		m.land = false
		s.movers[self] = m
		return Cell{t[0], t[1], max(t[2] - s.fall_cells, bottom_z(s.lm))}, true
	}
	// can_walk_into_water: el Guy que cae (o anda) al agua se queda dentro, una casilla por debajo de la superficie,
	// aunque abajo haya otro Guy ya hundido (clone_maze 0 y 3, pull_line 4: z -1 con el oceano en z 0; informe 112
	// §112.4). PORT_AGUA_GUY=no lo quita.
	// Solo si no hay suelo fijo: la columna es el vacio o lo que hay debajo es otro movil.
	_, sobre_movil := sim_mover_at(s, Cell{t[0], t[1], z - 1}, self)
	sin_suelo := z <= lo || (sobre_movil && !w_support(s.lm, Cell{t[0], t[1], z - 1}))
	if sin_suelo && s.lm.has_ocean && s.lm.walk_water && s.movers[self].class == "Guy" && os.get_env("PORT_AGUA_GUY", context.temp_allocator) != "no" {
		for zz := t[2]; zz >= max(z, lo + 1); zz -= 1 {
			if zz < t[2] && w_support(s.lm, Cell{t[0], t[1], zz}) do break
			// solo cayendo desde arriba: andar al agua a su misma altura no se puede (bitstring_small, rsmash)
			// fuera del rectangulo del Ocean_Map, a la altura del oceano, tambien es mar (clone_maze: Temporary_Splash)
			ov := ocean_at(s.lm, Cell{t[0], t[1], zz})
			mar := ov >= 1 || (ov == -1 && len(s.lm.oceans) > 0 && zz == s.lm.oceans[0].oz)
			if zz < t[2] && mar {
				fondo := zz - 1
				// caida larga: sigue en el aire al leer el paso, como en PORT_CAIDA_LARGA
				if t[2] - fondo > s.fall_cells && s.fall_cells > 0 {
					m := s.movers[self]
					m.falling = true; m.land = true; m.land_z = fondo
					s.movers[self] = m
					return Cell{t[0], t[1], t[2] - s.fall_cells}, true
				}
				return Cell{t[0], t[1], fondo}, true
			}
		}
	}
	if z <= lo && os.get_env("PORT_VACIO_DIAG", context.temp_allocator) != "" {
		cl := make([dynamic]string, context.temp_allocator)
		for k in -1 ..= 0 do if es, has := s.lm.ents[t + Cell{0, 0, i32(k)}]; has do for e in es do append(&cl, fmt.tprintf("%s@%d:%d", e.class, k, e.own[1]))
		fmt.printfln("VACIO\t%s\t%v\tzmin=%d\t%v", walk_level, t, s.lm.zmin, cl[:])
	}
	if z <= lo {
		// Se entra en el vacio solo si el nivel tiene Annihilator y no prevent_walking_into_annihilator
		// (ajuste: 24 de 24 niveles con caidas lo tienen; sin el, 0 caidas en 111 niveles).
		// un objeto empujado al agua (sin suelo debajo) se hunde una casilla y queda en el agua (mirror_5,
		// retro_hooks, sidetrack, metamirror_block_v2: z -1). PORT_HUNDE=no lo deja flotando como antes.
		// un objeto ya hundido (la casilla de encima es agua) se queda a esa altura y anda por el fondo: el grupo
		// hechizado del bardo mueve asi las Rock de z -1 en front_side_bus3 y bard_movable_island (informe 107)
		if s.lm.has_ocean && s.movers[self].class != "Guy" && ocean_at(s.lm, t + Cell{0, 0, 1}) >= 1 && os.get_env("PORT_FONDO", context.temp_allocator) != "no" {
			return t, true
		}
		if s.lm.has_ocean && s.movers[self].class != "Guy" && s.movers[self].props & 2 == 0 && ocean_at(s.lm, t) >= 1 && os.get_env("PORT_HUNDE", context.temp_allocator) != "no" {
			return Cell{t[0], t[1], t[2] - 1}, true
		}
		// fuera del Ocean_Map (en la altura del oceano) con Annihilator: es el vacio, no el mar (all_out_goblin_war,
		// bridgey3_abstract_art, height_chooser, suspend_intro: caen a z -10/-11; tandem, con mar debajo, no;
		// informe 112 §112.5). PORT_VACIO_FUERA=no lo quita.
		fuera := false
		if s.lm.has_ocean && s.lm.has_annihilator && !s.lm.prevent_annihilator && len(s.lm.oceans) > 0 && os.get_env("PORT_VACIO_FUERA", context.temp_allocator) != "no" {
			fuera = ocean_at(s.lm, t) == -1 && ocean_at(s.lm, Cell{t[0], t[1], s.lm.oceans[0].oz}) == -1
		}
		if !fuera && s.lm.has_ocean && !s.lm.walk_water && (ocean_at(s.lm, t) >= 0 || os.get_env("PORT_VACIO_OCEANO", context.temp_allocator) != "vacio") {
			if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" {
				mm := s.movers[self]
				fmt.printfln("AGUAANDAR\t%s\t%d\t%d\t%v\t%s\t%x\toc=%d\tpaso=%v\torigen=%v\tsoporte=%v\toc_origen=%d\tajeno=%d", walk_level, walk_step, self, t, mm.class, mm.skills, ocean_at(s.lm, t), self == s.cur_active, mm.pos, sim_support(s, mm.pos - Cell{0, 0, 1}, self), ocean_at(s.lm, mm.pos), s.ajeno)
			}
			// Un Guy que ya flota sobre el mar (empieza el nivel en una casilla de agua sin suelo debajo) anda al agua y
			// se hunde a z - 1 (cleric_fly_intro3_v2 0, fly_and_flip 0, monster_mover 5: 3 de 3, ninguna negativa).
			// El Guy movido por el grupo hechizado del bardo tambien entra (dragon_compass 3: 1 de 1). Informe 112
			// §112.14. PORT_AGUA_FLOTA=no y PORT_AGUA_AJENO=no los quitan.
			if mm := s.movers[self]; mm.class == "Guy" && ocean_at(s.lm, t) >= 1 {
				flota := s.ajeno == 0 && ocean_at(s.lm, mm.pos) >= 1 && !sim_support(s, mm.pos - Cell{0, 0, 1}, self) && os.get_env("PORT_AGUA_FLOTA", context.temp_allocator) != "no"
				grupo := s.ajeno == 1 && os.get_env("PORT_AGUA_AJENO", context.temp_allocator) != "no"
				if flota || grupo {
					s.entra_agua = true
					return Cell{t[0], t[1], t[2] - 1}, true
				}
			}
			return t, false
		}
		if !s.lm.has_annihilator || s.lm.prevent_annihilator do return t, false
		if s.fall_cells == 0 || t[2] <= bottom_z(s.lm) do return t, false
		m := s.movers[self]
		m.falling = true
		s.movers[self] = m
		return Cell{t[0], t[1], max(t[2] - s.fall_cells, bottom_z(s.lm))}, true
	}
	// caida larga sobre algo: el original sigue en el aire al leer el paso (repel, mega_merge_v5; informe 109)
	if t[2] - z > s.fall_cells && s.fall_cells > 0 && os.get_env("PORT_CAIDA_LARGA", context.temp_allocator) != "no" {
		if m, ok := s.movers[self]; ok {
			m.falling = true
			m.land = true
			m.land_z = z
			s.movers[self] = m
			return Cell{t[0], t[1], t[2] - s.fall_cells}, true
		}
	}
	return Cell{t[0], t[1], z}, true
}

// Fondo de una caida al vacio: la z del Annihilator (antes corner.z + 6, que acertaba 32 de 84 caidas largas).
bottom_z :: proc(lm: ^Level_Model) -> i32 { return lm.has_annihilator ? lm.annihilator_z : lm.gz0 + 6 }

// Agua para una piedra: casilla del Ocean_Map sin suelo debajo.
sim_is_water :: proc(s: ^Sim, c: Cell) -> bool {
	return ocean_at(s.lm, c) >= 1 && !w_support(s.lm, c - Cell{0, 0, 1})
}

FALL_READ := 84 // fotograma en que el paseo lee la caida (fall_schedule)
SKIP_COMMIT := 10 // un salto empezado se ve en la posicion entre 8 y 13 fotogramas despues (after_wings)
SKIP_FIRST := 19 // fotogramas entre el empujon y el primer salto (after_wings: 19, luego cada time_per_skip)
SKIP_FIRST_ENCANTO := 24 // lo mismo tras un paso del grupo hechizado (wrap_music 6 y wrap_music_2 3: 24; come_closer 6: 19)

// Saltos de las piedras (skipping_stones.jai, Move_Type SKIP): cada time_per_skip la piedra avanza una casilla
// en la direccion del empujon mientras la siguiente sea agua libre; si no, se para (informe 88).
sim_skip_frame :: proc(s: ^Sim, f: int) {
	per := int(s.lm.skip_period * 60 + 0.5)
	if per <= 0 do return
	keys := make([dynamic]u32, context.temp_allocator)
	for pid, m in s.movers do if m.skipping do append(&keys, pid)
	if orden_fijo() do slice.sort(keys[:])
	for pid in keys {
		m := s.movers[pid]
		// el salto se ve en la posicion a la mitad de su arco (informe 112 §112.25, leido en el binario): la transaccion
		// SKIP dura time_per_skip (FUN_1402f0530 pone Move_Info.duration = Settings+0x36c) y FUN_140305880 fija
		// commit_time = ahora + 0,5·duracion (DAT_140774260) cuando ningun Single_Move trae duration_until_physical_move.
		// El desfase de fotogramas entre el reloj de saltos del port y el del original (PORT_SALTO_DESFASE, 1) es
		// calibrado: 0 y 1 dan lo mismo, 2 equivale a la regla empirica, 3 añade 4 pares.
		// PORT_SALTO_MITAD=empirico vuelve a la regla de §112.19 (0,45·P + 3); =no, al SKIP_COMMIT fijo.
		commit := SKIP_COMMIT
		mitad := os.get_env("PORT_SALTO_MITAD", context.temp_allocator)
		if mitad == "empirico" {
			commit = int(0.45 * f64(s.lm.skip_period) * 60 + 3 + 0.5)
		} else if mitad != "no" {
			des := 1
			if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_DESFASE", context.temp_allocator)); ok do des = v
			commit = int(math.ceil(0.5 * f64(s.lm.skip_period) * 60 - 1e-4)) + des
		}
		// el hundimiento al chocar no espera a la mitad del arco: se ve en el mismo fotograma del salto (ortho 7: 80)
		if f == m.skip_t && os.get_env("PORT_SALTO_FIN", context.temp_allocator) != "no" {
			t0 := wrapc(s.lm, m.pos + m.skip_dir)
			_, occ0 := sim_mover_at(s, t0, pid)
			if (occ0 || sim_static_blocks(s, t0) || t0 in s.lm.walls) && sim_is_water(s, m.pos) {
				m.skipping = false
				m.pos[2] -= 1
				s.movers[pid] = m
				continue
			}
		}
		if f != m.skip_t + commit do continue
		t := wrapc(s.lm, m.pos + m.skip_dir)
		_, occ := sim_mover_at(s, t, pid)
		// Fin del salto (informe 112 §112.20; PORT_SALTO_FIN=no lo quita): si delante hay agua poco honda (mar con
		// suelo justo debajo) la piedra entra y se para (skipping_shores_v3 2); si delante hay un muro, un obstaculo
		// o un movil y la piedra esta en agua honda, se hunde una casilla (before_wings 2, ortho 7, come_closer 6,
		// wrap_music 6: Move_Type 8 (0, 0, -1)).
		fin := os.get_env("PORT_SALTO_FIN", context.temp_allocator) != "no"
		if fin && !occ && !sim_static_blocks(s, t) && t not_in s.lm.walls && ocean_at(s.lm, t) >= 1 && w_support(s.lm, t - Cell{0, 0, 1}) {
			m.pos = t
			m.skipping = false
		} else if !sim_is_water(s, t) || occ || sim_static_blocks(s, t) {
			m.skipping = false
			if fin && (occ || sim_static_blocks(s, t) || t in s.lm.walls) && sim_is_water(s, m.pos) do m.pos[2] -= 1
		} else {
			m.pos = t
			m.skip_n += 1
			// con PORT_SALTO_MITAD el reloj es fraccionario (skip_t0 + n·time_per_skip): §112.19; PORT_SALTO_FRACCION=no
			// vuelve al periodo entero
			fr := os.get_env("PORT_SALTO_FRACCION", context.temp_allocator)
			fraccion := fr != "" && fr != "no"
			if os.get_env("PORT_SALTO_MITAD", context.temp_allocator) != "no" && fr != "no" do fraccion = true
			if !fraccion do m.skip_t += per
			else do m.skip_t = m.skip_t0 + int(f64(m.skip_n) * f64(s.lm.skip_period) * 60 + 0.5)
		}
		s.movers[pid] = m
	}
}

// Un tic de los nenufares (lilies_and_rivers.jai): cada uno avanza una casilla en la direccion del rio de su
// casilla (valor 1+4·dir) o, en agua quieta (1), en la que traia; sólo a agua libre de otros nenufares y muros.
// Lo que esta encima (misma casilla y altura) viaja con el. Medido en las transacciones LILY del original:
// rio 4.581 de 4.587 en su direccion; agua quieta 495 de 547 siguen la anterior (informe 88).
// En un nivel de varias pantallas sólo se mueven los nenufares de la pantalla del personaje activo
// (overworld: 40 fallos de nenufares de otra pantalla; Lily.on_current_screen +0x355).
screen_of :: proc(lm: ^Level_Model, c: Cell) -> [2]i32 {
	if lm.spsx <= 0 || lm.spsy <= 0 do return {}
	fx := c[0] - lm.gx0; fy := c[1] - lm.gy0
	return {(fx >= 0 ? fx : fx - lm.spsx + 1) / lm.spsx, (fy >= 0 ? fy : fy - lm.spsy + 1) / lm.spsy}
}

sim_lily_tick :: proc(s: ^Sim) {
	moved := make(map[u32]bool, context.temp_allocator)
	// probado y descartado: limitar el tic a la pantalla del activo rompe zach_lilies_v3 (todos sus nenufares se
	// mueven aunque el nivel tiene varias pantallas); queda desactivado (informe 88)
	multi := false
	scr: [2]i32
	if multi {
		if am, ok := s.movers[s.cur_active]; ok { scr = screen_of(s.lm, am.pos) } else { multi = false }
	}
	for _ in 0 ..< 16 {
		any_moved := false
		for pid in pids_ordenados(s.lilies) {
			l := s.lilies[pid]
			if moved[pid] do continue
			if multi && screen_of(s.lm, l.pos) != scr do continue
			v := ocean_at(s.lm, l.pos)
			dir := l.dir
			if v == 5 || v == 9 || v == 13 || v == 17 do dir = u8((v - 1) / 4)
			if dir == 0 || dir > 4 do continue
			// nivel que da la vuelta: el nenufar sale por un borde y entra por el opuesto (raft_corners_2_small)
			t := l.pos + DIR_CELLS[dir]
			if os.get_env("PORT_NENUFAR_VUELTA", context.temp_allocator) != "no" do t = wrapc(s.lm, t)
			if ocean_at(s.lm, t) < 1 || t in s.lm.walls do continue
			if _, occ := sim_lily_at(s, t); occ do continue
			riders := make([dynamic]u32, context.temp_allocator)
			for q in pids_ordenados(s.movers) do if s.movers[q].pos == l.pos do append(&riders, q)
			nl := l
			nl.pos = t
			nl.dir = dir
			s.lilies[pid] = nl
			for q in riders { m := s.movers[q]; m.pos = t; s.movers[q] = m }
			moved[pid] = true
			any_moved = true
		}
		if !any_moved do break
	}
}

// Movimiento ordenado: el activo y luego los Guy que lo siguen (turn_order_id == activo), en orden de pid.
LILY_COMMIT := 24

sim_command :: proc(s: ^Sim, active_in: u32, d: Cell, followers: bool) -> u32 {
	pre := make(map[u32]Mover, context.temp_allocator)
	for pid, m in s.movers do pre[pid] = m
	levanta := os.get_env("PORT_GATE_LEVANTA", context.temp_allocator) != "no"
	abiertas := make(map[u32]bool, context.temp_allocator)
	if levanta do for _, es in s.lm.ents do for e in es do if e.class == "Gate" && gate_open(s, e) do abiertas[e.pid] = true
	a := sim_command_moves(s, active_in, d, followers)
	s.cur_active = a
	// una compuerta que se cierra con un movil dentro lo levanta una casilla (PUSHED (0, 0, 1) causado por la Gate:
	// movable_button 7; informe 112 §112.9). Solo la que pasa de abierta a cerrada en esta orden (zachtronics: las
	// pilas que ya estan en una compuerta cerrada no suben). PORT_GATE_LEVANTA=no lo quita.
	if levanta {
		for c, es in s.lm.ents do for e in es {
			if e.class != "Gate" || !abiertas[e.pid] || gate_open(s, e) do continue
			q, occ := sim_mover_at(s, c)
			if !occ do continue
			pila := make([dynamic]u32, context.temp_allocator)
			append(&pila, q)
			sim_stack_above(s, q, &pila)
			clear(&s.stack_monsters); clear(&s.stack_lilies)
			for k := len(pila) - 1; k >= 0; k -= 1 {
				m := s.movers[pila[k]]
				m.pos[2] += 1
				s.movers[pila[k]] = m
			}
		}
	}
	// Primer paso de caida al vacio, por fotograma (informe 104): el original empieza a caer D fotogramas despues
	// de la orden (18 si anda un solo movil; ~35 si andan varios a la vez), la segunda casilla 12 fotogramas despues
	// y luego una cada 6; el paso se lee hacia el fotograma 86.
	if s.step_frames == 90 && os.get_env("PORT_CAIDA_FOTOGRAMA", context.temp_allocator) != "no" {
		walked := 0
		for pid, m in s.movers do if p, has := pre[pid]; has && (p.pos[0] != m.pos[0] || p.pos[1] != m.pos[1]) do walked += 1
		if walked > 1 {
			dly := 35
			cells: i32 = 0
			if os.get_env("PORT_RITMO_CAIDA", context.temp_allocator) != "no" {
				cells = fall_schedule(dly, s.lm.falling_rate, f32(FALL_READ))
			} else {
				for f := dly; f <= 86; f += (cells == 1 ? 12 : 6) do cells += 1
			}
			for pid, m in s.movers {
				p, has := pre[pid]
				if !has || p.falling || !m.falling do continue
				if p.pos[2] - m.pos[2] == s.fall_cells && cells < s.fall_cells {
					mm := m
					mm.pos[2] = p.pos[2] - cells
					s.movers[pid] = mm
				}
			}
		}
		// Un solo movil: el guerrero (skill_flags 0x1) y el bardo (0x40) que andan en la misma direccion que su paso
		// anterior empiezan a caer en el fotograma 21 (10 casillas al leer); el guerrero que gira, en el 20 (11), como
		// el resto en el 18. 0x1: 7 de 7 "igual" en 21 y 8 de 8 "giro" o sin paso previo en 20; 0x40: 2 de 2.
		// Informe 112 §112.15. PORT_CAIDA_GIRO=no lo quita.
		if walked == 1 {
			for pid in pids_ordenados(s.movers) {
				m := s.movers[pid]
				p, has := pre[pid]
				if !has || p.falling || m.class != "Guy" do continue
				// tambien la caida que aterriza antes de fall_cells pero despues de lo que da tiempo a caer con el
				// comienzo tardio (purple_heart 1: 11 -> 2 en vez de aterrizar en 1). PORT_CAIDA_TARDE_ATERRIZA=no lo quita.
				corta := !m.falling && p.pos[2] - m.pos[2] >= 2 && (p.pos[0] != m.pos[0] || p.pos[1] != m.pos[1]) && os.get_env("PORT_CAIDA_TARDE_ATERRIZA", context.temp_allocator) != "no"
				if !corta && (!m.falling || p.pos[2] - m.pos[2] != s.fall_cells) do continue
				dly := 0
				if m.skills & 0x41 != 0 && p.facing == d && os.get_env("PORT_CAIDA_GIRO", context.temp_allocator) != "no" do dly = 21
				// SINGLE_PUSH (0x2) que gira a la izquierda (facing x d > 0): fotograma 30 (7 de 7 caidas largas;
				// push_down_v2 5 tambien gira a la izquierda y cae en el 18, pero aterriza a una casilla y no se ve).
				// Informe 112 §112.17. PORT_CAIDA_IZQ=no lo quita.
				cr := p.facing[0] * d[1] - p.facing[1] * d[0]
				if m.skills & 0x41 == 0 && m.skills & 0x2 != 0 && cr > 0 && os.get_env("PORT_CAIDA_IZQ", context.temp_allocator) != "no" do dly = 30
				// el Guy con PROTECTION que sale de una casilla donde lo sostenia un ataque empieza a caer en el
				// fotograma 35 (pigeonhole_squished 0; tambien fly_and_flip 0 y monster_mover 5 al agua, y el clerigo de
				// cleric_fly_intro3_v2; los 4 de 0x10 que caen sin ataque, en el 18). §112.18. PORT_CAIDA_SOSTEN=no lo quita.
				if sim_protected_held(s, p.pos, pid) && os.get_env("PORT_CAIDA_SOSTEN", context.temp_allocator) != "no" do dly = 35
				if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" do fmt.printfln("CAEINICIO\t%s\t%d\t%d\t%x\tfacing=%v\td=%v\theld_origen=%v\theld_destino=%v", walk_level, walk_step, pid, m.skills, p.facing, d, sim_protected_held(s, p.pos, pid), sim_protected_held(s, Cell{m.pos[0], m.pos[1], p.pos[2]}, pid))
				if dly == 0 do continue
				cells := fall_schedule(dly, s.lm.falling_rate, 86)
				if corta {
					if p.pos[2] - m.pos[2] > cells {
						m.land_z = m.pos[2]; m.land = true; m.falling = true
						m.pos[2] = p.pos[2] - cells
						s.movers[pid] = m
					}
				} else if cells < s.fall_cells { m.pos[2] = p.pos[2] - cells; s.movers[pid] = m }
			}
		}
	}
	// direccion del ultimo paso: todo Guy que avanzo una casilla en la direccion de la orden
	for pid in pids_ordenados(s.movers) {
		m := s.movers[pid]
		p, has := pre[pid]
		if !has || m.class != "Guy" do continue
		n := wrapc(s.lm, p.pos + d)
		if n[0] == m.pos[0] && n[1] == m.pos[1] && d != {} { m.facing = d; s.movers[pid] = m }
	}
	// Tics de los nenufares: un reloj global cada 2·time_per_lily_update segundos desde el inicio del nivel
	// (fotogramas 0, 42, 84… con 0,35 s), independiente de las ordenes; cada movimiento se hace fisico
	// LILY_COMMIT fotogramas despues de empezar (las transacciones LILY del original; informe 88).
	for f in s.frame ..< s.frame + max(s.step_frames, 1) do sim_skip_frame(s, f)
	if len(s.lilies) > 0 {
		per := int(2 * s.lm.lily_period * 60 + 0.5)
		if per > 0 {
			for f in s.frame ..< s.frame + max(s.step_frames, 1) {
				start := f - LILY_COMMIT
				if start >= 0 && start % per == 0 do sim_lily_tick(s)
			}
		}
	}
	if len(s.rovers) > 0 && s.lm.rover_period > 0 {
		for len(s.rover_tick) < s.frame + s.step_frames + 1 {
			// reloj f32 como el del juego: 0,6 s da tics en los fotogramas 35, 71…; 0,8 s en 48, 96…
			n := len(s.rover_tick)
			if n == 0 do s.rover_acc = 0
			s.rover_acc += f32(1.0 / 60.0)
			tick := s.rover_acc >= s.lm.rover_period
			if tick do s.rover_acc -= s.lm.rover_period
			append(&s.rover_tick, tick)
		}
		for f in s.frame ..< s.frame + max(s.step_frames, 1) {
			start := f - ROVER_COMMIT
			if start >= 0 && s.rover_tick[start] do sim_rover_tick(s)
		}
	}
	s.frame += s.step_frames
	return a
}

// Fuego de dragon (Monster con constant_flags & DRAGON 0x2): sale en la direccion a la que mira (su yaw) y
// avanza hasta un muro, un obstaculo o un movil que no sea Guy; el Guy que alcanza muere, salvo PROTECTION.
// arcadia_surprise_big2: el druida entra en la fila del dragon y muere en ese paso (informe 91).
sim_dragon_fire :: proc(s: ^Sim) {
	for c, es in s.lm.ents {
		for e in es {
			if e.class != "Monster" || e.own[0] & 2 == 0 do continue
			d := DIR_CELLS[1]
			switch e.yaw {
			case 90: d = DIR_CELLS[2]
			case 180: d = DIR_CELLS[3]
			case 270: d = DIR_CELLS[4]
			}
			t := c + d
			for _ in 0 ..< 64 {
				if t in s.lm.walls || sim_static_blocks(s, t) do break
				q, occ := sim_mover_at(s, t)
				if occ {
					m := s.movers[q]
					if m.class != "Guy" do break
					if m.skills & SKILL_PROTECTION == 0 && !m.dead {
						m.dead = true
						s.movers[q] = m
						s.game_over = true
					}
					break
				}
				t += d
			}
		}
	}
}

// Fin del nivel (FUN_140342880, informe 92): cuando todos los personajes de la lista estan sobre una Door, el
// juego da el nivel por terminado (estado 3, FUN_1402e2ec0) y no acepta mas ordenes. En el paseo: 14 de 14 pasos
// con estado 3 y ningun falso positivo en 7.914. Si hay un solo personaje y su Door tiene target_level, el juego
// pasa a ese nivel (FUN_14025afb0, con target_link como entrada); si no, vuelve al nivel de donde vino.
sim_level_exit :: proc(s: ^Sim) -> (done: bool, target_level, target_link: string) {
	if len(s.chars) == 0 do return
	for c in s.chars {
		m, ok := s.movers[c]
		if !ok do return
		door := false
		if es, ok2 := s.lm.ents[m.pos]; ok2 do for e in es do if e.class == "Door" {
			door = true
			if len(s.chars) == 1 { target_level, target_link = e.target_level, e.target_link }
		}
		if !door { target_level, target_link = "", ""; return }
	}
	done = true
	return
}

sim_command_moves :: proc(s: ^Sim, active_in: u32, d: Cell, followers: bool) -> u32 {
	if s.frozen do return active_in
	// poder ENDPOINT: teletransporte al extremo del rayo (beams.odin, informe 95)
	if os.get_env("PORT_SIN_ENDPOINT", context.temp_allocator) == "" {
		if m, ok := s.movers[active_in]; ok && m.class == "Guy" && !m.falling && !m.dead && !m.stuck {
			t, _, eok, efail := sim_endpoint_target(s, active_in, d)
			if efail && os.get_env("PORT_SIN_FALLO", context.temp_allocator) == "" {
				// el Guy queda atascado; la orden no mueve a nadie y las siguientes van al siguiente personaje
				m.stuck = true
				s.movers[active_in] = m
				return active_in
			}
			if eok {
				m.pos = t
				s.movers[active_in] = m
				sim_dragon_fire(s)
				return active_in
			}
		}
	}
	// poder THROUGH: el Guy alcanzado por un rayo THROUGH atraviesa paredes y obstaculos fijos (informe 95;
	// through_maze_v2, see_through, green_crystal_rover)
	if os.get_env("PORT_THROUGH", context.temp_allocator) != "no" {
		if m, ok := s.movers[active_in]; ok && m.class == "Guy" && !m.falling && !m.dead && !m.stuck {
			if hit, _ := sim_power_at(s, active_in, PROMESST_THROUGH); hit {
				t := wrapc(s.lm, m.pos + d)
				if t in s.lm.walls || sim_static_blocks(s, t) {
					if _, occ := sim_mover_at(s, t, active_in); !occ {
						m.pos = t
						s.movers[active_in] = m
						sim_dragon_fire(s)
						return active_in
					}
				}
			}
		}
	}
	// poder DOUBLE: el Guy alcanzado por un rayo DOUBLE avanza dos casillas de una vez (TELEPORT con delta 2;
	// informe 95). PORT_DOUBLE=eje: solo a lo largo del rayo; =todo: en cualquier direccion
	if mode := os.get_env("PORT_DOUBLE", context.temp_allocator); mode != "no" && mode != "eje" {
		if m, ok := s.movers[active_in]; ok && m.class == "Guy" && !m.falling && !m.dead && !m.stuck {
			if hit, bdir := sim_power_at(s, active_in, PROMESST_DOUBLE); hit && (mode == "" || (mode == "mismo" && d == bdir) || (mode == "nocontra" && d != -bdir)) {
				// cada rayo DOUBLE dobla la distancia: 2, 4, ... (double_up)
				nd := sim_power_count(s, active_in, PROMESST_DOUBLE)
				dist := i32(1) << uint(max(nd, 1))
				t := m.pos + d * dist
				mid := m.pos + d
				free :: proc(s: ^Sim, c: Cell, self: u32) -> bool {
					if c in s.lm.walls || sim_static_blocks(s, c) do return false
					_, occ := sim_mover_at(s, c, self)
					return !occ
				}
				vuelo := os.get_env("PORT_DOUBLE_VUELO", context.temp_allocator)
				sop := sim_support(s, t - Cell{0, 0, 1}, active_in) || (vuelo != "no" && sim_power_cell(s, t, PROMESST_DOUBLE))
				// salto doble al agua: el Guy queda en el agua una casilla por debajo (first_flight, skip_orange_wall_v3,
				// orange_water_button_vslow: z -1)
				if free(s, t, active_in) && !sop && ocean_at(s.lm, t) >= 1 && os.get_env("PORT_DOUBLE_AGUA", context.temp_allocator) != "no" {
					m = s.movers[active_in]
					m.pos = t - Cell{0, 0, 1}
					s.movers[active_in] = m
					sim_dragon_fire(s)
					return active_in
				}
				if free(s, t, active_in) && !sop && vuelo != "sincaer" {
					if ft, fok := sim_fall(s, t, active_in); fok {
						m = s.movers[active_in]
						m.pos = ft
						s.movers[active_in] = m
						sim_dragon_fire(s)
						return active_in
					}
				}
				if os.get_env("PORT_DOUBLE_DIAG", context.temp_allocator) != "" {
					_, mo := sim_mover_at(s, mid, active_in)
					fmt.printf("DOBLE_INTENTO\tdesde=%v\td=%v\tlibre=%v\tsuelo=%v\trayo_dest=%v\tmedio: pared=%v estatico=%v movil=%v suelo=%v\n", m.pos, d, free(s, t, active_in), sim_support(s, t - Cell{0, 0, 1}, active_in), sim_power_cell(s, t, PROMESST_DOUBLE), mid in s.lm.walls, sim_static_blocks(s, mid), mo, sim_support(s, mid - Cell{0, 0, 1}, active_in))
				}
				if free(s, t, active_in) && sop {
					_ = mid
					m.pos = t
					s.movers[active_in] = m
					sim_dragon_fire(s)
					return active_in
				}
				if os.get_env("PORT_DOUBLE_DIAG", context.temp_allocator) != "" {
					_, occ := sim_mover_at(s, t, active_in)
					fmt.printf("DOBLE\t%v\tdesde=%v\td=%v\tn=%d\tpared=%v\testatico=%v\tocupado=%v\tsoporte=%v\tmedio_pared=%v\n", m.pos, m.pos, d, nd, t in s.lm.walls, sim_static_blocks(s, t), occ, sim_support(s, t - Cell{0, 0, 1}, active_in), mid in s.lm.walls)
				}
				// el salto doble no cabe: no hay paso de una casilla (PORT_DOUBLE_UNO para probar lo contrario)
				if os.get_env("PORT_DOUBLE_UNO", context.temp_allocator) == "" do return active_in
			}
		}
	}
	a := sim_command_moves_inner(s, active_in, d, followers)
	// Tras la orden, el Guy que flota sobre el mar (casilla de agua sin suelo; asi empiezan algunos niveles) se hunde
	// a z - 1 salvo que lo sostenga un ataque (sim_protected_held) o un clerigo vecino en el fuego (sim_held_vecino):
	// cleric_fly_intro3_v2 0 (el clerigo de [8, 7] se hunde en el fotograma 10). Negativas que se sostienen: red_cross,
	// walk_the_plank, stone_stopper3_v2, monster_mover 3-4. Informe 112 §112.14. PORT_AGUA_FLOTA_TODOS=no lo quita.
	if os.get_env("PORT_AGUA_FLOTA_TODOS", context.temp_allocator) != "no" && s.lm.has_ocean && !s.lm.walk_water {
		for q in pids_ordenados(s.movers) {
			m := s.movers[q]
			if m.class != "Guy" || m.dead || m.falling || ocean_at(s.lm, m.pos) < 1 do continue
			if sim_support(s, m.pos - Cell{0, 0, 1}, q) || sim_protected_held(s, m.pos, q) || sim_held_vecino(s, m.pos, q) do continue
			if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" do fmt.printfln("FLOTA\t%s\t%d\t%d\t%v\t%x", walk_level, walk_step, q, m.pos, m.skills)
			m.pos[2] -= 1
			s.movers[q] = m
		}
	}
	sim_dragon_fire(s)
	return a
}

sim_command_moves_inner :: proc(s: ^Sim, active_in: u32, d: Cell, followers: bool) -> u32 {
	// el activo que cae al empezar el paso: si aun no esta en el fondo, la orden se ignora aunque en este paso
	// llegue (priest_3d_intro_dragon_v4, ice_climbers, suspend_heterogeneous: el fondo se alcanza en el fotograma
	// 35-84 del paso siguiente y el control no pasa hasta el otro; informe 112 §112.3). PORT_CAE_ESPERA=no
	// el que el original da por cayendo pero ya tiene suelo justo debajo ha aterrizado (high_endpoint_v2 1: aterriza
	// en el fotograma 81 y anda en el 1 del paso siguiente). Informe 112 §112.23. PORT_CAE_SUELO=no lo quita.
	if os.get_env("PORT_CAE_SUELO", context.temp_allocator) != "no" {
		for pid in pids_ordenados(s.movers) {
			m := s.movers[pid]
			if !m.falling || m.land || !sim_support(s, m.pos - Cell{0, 0, 1}, pid) do continue
			// lo de debajo que tambien cae no es suelo (bard_must_stack4_fix 4: la Rock cae encima del Guy)
			if q, has := sim_mover_at(s, m.pos - Cell{0, 0, 1}, pid); has && s.movers[q].falling do continue
			m.falling = false
			s.movers[pid] = m
		}
	}
	espera := false
	if am, ok := s.movers[active_in]; ok && am.falling && !am.land && am.pos[2] > bottom_z(s.lm) && os.get_env("PORT_CAE_ESPERA", context.temp_allocator) != "no" do espera = true
	// los que caen al vacio siguen cayendo
	for pid in pids_ordenados(s.movers) {
		m := s.movers[pid]
		if m.falling && m.land {
			m.pos[2] = max(m.pos[2] - s.fall_more, m.land_z)
			if m.pos[2] == m.land_z { m.falling = false; m.land = false }
			s.movers[pid] = m
			continue
		}
		if m.falling && m.pos[2] > bottom_z(s.lm) { m.pos[2] = max(m.pos[2] - s.fall_more, bottom_z(s.lm)); s.movers[pid] = m }
	}
	// el control pasa al primer personaje de la lista que no este muerto ni cayendo
	active := active_in
	// perdido = cayendo al vacio, o ya en el fondo (corner.z + 6) de un nivel con Annihilator
	lost :: proc(s: ^Sim, m: Mover) -> bool { return m.falling || m.stuck || (s.lm.has_annihilator && m.pos[2] <= bottom_z(s.lm)) }
	// mientras el activo cae, la orden se ignora (3d_intro_promesst_v5: el juego no emite ninguna transaccion
	// para el otro personaje hasta que el que cae llega al fondo; informe 84)
	if am, ok := s.movers[active]; ok && am.falling && am.pos[2] > bottom_z(s.lm) do return active
	if espera do return active
	if am, ok := s.movers[active]; !ok || lost(s, am) {
		for c in s.chars {
			if cm, ok2 := s.movers[c]; ok2 && !cm.dead && !lost(s, cm) { active = c; break }
		}
	}
	if am, ok := s.movers[active]; ok && am.stuck do return active // nadie mas a quien pasar la orden
	if !followers { sim_step(s, active, d); return active }
	// el activo y sus seguidores se mueven a la vez: de delante hacia atras en la direccion de la orden,
	// para que nadie choque con un compañero que va a dejar libre su casilla (army_v5, informe 82)
	fs := make([dynamic]u32, context.temp_allocator)
	append(&fs, active)
	for pid in pids_ordenados(s.movers) do if m := s.movers[pid]; m.follows == active && pid != active do append(&fs, pid)
	for i in 0 ..< len(fs) do for j in i + 1 ..< len(fs) {
		pi, pj := s.movers[fs[i]].pos, s.movers[fs[j]].pos
		ki, kj := pi[0] * d[0] + pi[1] * d[1], pj[0] * d[0] + pj[1] * d[1]
		if kj > ki || (kj == ki && fs[j] < fs[i]) do fs[i], fs[j] = fs[j], fs[i]
	}
	for f in fs do sim_step(s, f, d)
	return active
}

// Pila encima de un movil: los moviles contiguos en z+1, z+2, ... (viajan con el de abajo; «jenga»).
sim_stack_above :: proc(s: ^Sim, pid: u32, out: ^[dynamic]u32) {
	c := s.movers[pid].pos
	for {
		c[2] += 1
		q, occ := sim_mover_at(s, c, pid)
		if !occ {
			// un Monster encima de la pila tambien va montado, y lo que tiene encima con el (from_the_depths:
			// Guy, Rock, Monster, Rock). PORT_PILA_MONSTRUO=no vuelve a cortar la pila en el monstruo.
			has_monster := false
			if es, has := s.lm.ents[c]; has do for e in es do if e.class == "Monster" do has_monster = true
			if has_monster && os.get_env("PORT_PILA_MONSTRUO", context.temp_allocator) != "no" {
				append(&s.stack_monsters, c)
				continue
			}
			if lp, lily := sim_lily_at(s, c); lily && os.get_env("PORT_PILA_NENUFAR", context.temp_allocator) != "no" {
				append(&s.stack_lilies, lp)
				continue
			}
			return
		}
		append(out, q)
	}
}

// Mueve una pila de moviles en horizontal; cada uno se queda si su destino es pared.
sim_shift :: proc(s: ^Sim, pids: []u32, d: Cell) {
	for q in pids {
		om := s.movers[q]
		if om.pos + d in s.lm.walls do continue
		om.pos += d
		s.movers[q] = om
	}
	for c in s.stack_monsters {
		es := s.lm.ents[c]
		for i := len(es) - 1; i >= 0; i -= 1 {
			if es[i].class != "Monster" do continue
			mon := es[i]
			ordered_remove(&s.lm.ents[c], i)
			t := c + d
			if t not_in s.lm.ents do s.lm.ents[t] = make([dynamic]W_Ent)
			append(&s.lm.ents[t], mon)
		}
	}
	clear(&s.stack_monsters)
	for lp in s.stack_lilies {
		l := s.lilies[lp]
		if l.pos + d in s.lm.walls do continue
		l.pos += d
		s.lilies[lp] = l
	}
	clear(&s.stack_lilies)
}

// Rejilla con wrapping (Settings.grid.wrapping): lo que sale por un borde entra por el opuesto.
wrapc :: proc(lm: ^Level_Model, c: Cell) -> Cell {
	if !lm.wrap || lm.gnx <= 0 || lm.gny <= 0 do return c
	r := c
	r[0] = lm.gx0 + ((c[0] - lm.gx0) % lm.gnx + lm.gnx) % lm.gnx
	r[1] = lm.gy0 + ((c[1] - lm.gy0) % lm.gny + lm.gny) % lm.gny
	return r
}

// Goblin (Monster.constant_flags & GOBLIN, +0x330): mata al Guy que acaba un movimiento en una casilla
// ortogonalmente contigua a la suya, a la misma altura, salvo con PROTECTION (informe 79).
sim_goblin_kills :: proc(s: ^Sim, pid: u32) {
	m := s.movers[pid]
	if m.class != "Guy" || m.dead || m.skills & SKILL_PROTECTION != 0 do return
	for d in ([4]Cell{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}}) {
		if es, has := s.lm.ents[m.pos + d]; has {
			for e in es do if e.class == "Monster" && e.own[0] & 1 != 0 {
				m.dead = true
				s.movers[pid] = m
				return
			}
		}
	}
}

SKILL_CHARM :: 0x40
SKILL_TRANSMUTE :: 0x20

// CHARM (0x40): los moviles en las 8 casillas vecinas (misma altura) se mueven con el que hechiza, como un
// grupo: primero los de delante en la direccion del movimiento, luego el resto y el propio; si el que hechiza
// no puede moverse, el grupo se queda (informe 80).
sim_step :: proc(s: ^Sim, active: u32, d: Cell) {
	before := s.movers[active].pos
	am, ok0 := s.movers[active]
	if !ok0 do return
	if am.skills & SKILL_CHARM == 0 || am.dead || am.falling {
		sim_step_inner(s, active, d)
		if mm, ok := s.movers[active]; ok && mm.pos != before do sim_goblin_kills(s, active)
		return
	}
	// grupo: Rock y Guy a distancia de Chebyshev <= 2 en el plano y entre una altura por debajo y dos por encima
	// (medido con las transacciones del original, Move_Type CHARMED: 1.068 de 1.144 casos en ese area; Gem,
	// Mirror y Promesst_Light no se hechizan; informe 84)
	group := make([dynamic]u32, context.temp_allocator)
	for pid in pids_ordenados(s.movers) {
		m := s.movers[pid]
		if pid == active || m.dead || m.falling do continue
		if m.class != "Rock" && m.class != "Guy" do continue
		dz := m.pos[2] - before[2]
		if dz < -1 || dz > 2 do continue
		// en un nivel que da la vuelta la distancia tambien la da (torus_bard: rejilla de 5x5)
		dxy := wrap_delta(s.lm, m.pos, before)
		if abs(dxy[0]) <= 2 && abs(dxy[1]) <= 2 do append(&group, pid)
	}
	// pila hechizada (informe 112 §112.2): un miembro que avanza lleva encima su pila (SUPPORT) y luego cada
	// miembro de la pila da su propio paso: en el original la de abajo avanza 1, la de encima 2, la siguiente 3
	// (CHARMED con delta 1, 2, 3: i_beam_v2, bard_triangle, pole_vault, tippy_towers_1; 9 de 9 casos con la casilla
	// libre; en el decimo, pole_vault 2, la de encima tiene pared delante y se queda montada con delta 1).
	// PORT_ENCANTO_PILA=no vuelve al paso suelto de cada miembro.
	pila := os.get_env("PORT_ENCANTO_PILA", context.temp_allocator) != "no"
	saved := make(map[u32]Mover, context.temp_allocator)
	if pila { for q, m in s.movers do saved[q] = m } else { for q in group do saved[q] = s.movers[q] }
	append(&group, active)
	// de delante hacia atras: mayor proyeccion sobre d primero; el que hechiza en su turno. Con la pila: a igual
	// proyeccion, de abajo arriba (el soporte antes que lo que lleva encima)
	for i in 0 ..< len(group) do for j in i + 1 ..< len(group) {
		pi, pj := wrap_delta(s.lm, s.movers[group[i]].pos, before), wrap_delta(s.lm, s.movers[group[j]].pos, before)
		ki, kj := pi[0] * d[0] + pi[1] * d[1], pj[0] * d[0] + pj[1] * d[1]
		if kj > ki || (pila && kj == ki && s.movers[group[j]].pos[2] < s.movers[group[i]].pos[2]) do group[i], group[j] = group[j], group[i]
	}
	in_group :: proc(g: []u32, q: u32) -> bool { for x in g do if x == q do return true; return false }
	todo := os.get_env("PORT_GRUPO_TODO", context.temp_allocator)
	blocked_member := false
	// el soporte que cae al vacio (bard_must_stack4_fix; una caida corta no: i_beam_v2) se lleva lo de encima, que ya no da su propio paso
	// (SUPPORT con delta 1 y luego FALLING); PORT_ENCANTO_PILA=suelta lo quita
	carried := make([dynamic]u32, context.temp_allocator)
	own_moved := false
	for q in group {
		if q == active {
			pre := s.movers[active].pos
			sim_step_inner(s, active, d)
			own_moved = s.movers[active].pos != pre
			continue
		}
		if in_group(carried[:], q) do continue
		m := s.movers[q]
		t := wrapc(s.lm, m.pos + d)
		// una Rock hundida (agua encima) del grupo que no puede avanzar (front_side_bus3: el agua se acaba) frena
		// a todo el grupo en el original; como regla empeora (ajuste -7, informe 107): opcion PORT_GRUPO_TODO=si/todos
		sunk := s.lm.has_ocean && ocean_at(s.lm, m.pos + Cell{0, 0, 1}) >= 1
		moved := false
		if !sim_static_blocks(s, t) && !sim_fence_edge(s, m.pos, d) {
			if _, occ := sim_mover_at(s, t, q); !occ {
				s.ajeno = 1
				fr, ok2 := sim_fall(s, t, q)
				s.ajeno = 0
				// la piedra que salta movida por el hechizo entra en el agua y empieza a saltar, como empujada
				// (wrap_music_2 3, come_closer 6, wrap_music 6; informe 112 §112.21). PORT_SALTO_ENCANTO=no lo quita.
				salta := m.class == "Rock" && m.props & 2 != 0 && sim_is_water(s, t) && os.get_env("PORT_SALTO_ENCANTO", context.temp_allocator) != "no"
				if salta {
					m.pos = t
					m.skipping = true; m.skip_dir = d; m.skip_t = s.frame + SKIP_FIRST_ENCANTO; m.skip_t0 = m.skip_t; m.skip_n = 0
					s.movers[q] = m
					moved = true
				}
				if ok2 && !salta {
					riders := make([dynamic]u32, context.temp_allocator)
					if pila do sim_stack_above(s, q, &riders)
					m.pos = fr; copia_caida(&m, s.movers[q]); s.movers[q] = m; moved = true
					if pila {
						sim_shift(s, riders[:], d)
						cae := s.movers[q].falling && os.get_env("PORT_ENCANTO_PILA", context.temp_allocator) != "suelta"
						if cae do for r in riders do append(&carried, r)
						// lo de encima que no esta hechizado (o que va sobre un soporte que cae) se queda en su sitio nuevo
						// y cae si no tiene suelo
						for r in riders do if !in_group(group[:], r) || cae {
							rm := s.movers[r]
							if rf, ok3 := sim_fall(s, rm.pos, r); ok3 { rm.pos = rf; copia_caida(&rm, s.movers[r]); s.movers[r] = rm }
						}
					}
				}
			}
		}
		if !moved && (todo == "todos" || (sunk && todo == "si")) do blocked_member = true
	}
	mm, ok := s.movers[active]
	if blocked_member {
		for q, m in saved do s.movers[q] = m
		s.movers[active] = am
		return
	}
	// con la pila, el que hechiza puede haber viajado sobre un miembro aunque su propio paso no se de: tambien
	// entonces el grupo entero se queda (front_side_bus3 3, 4, 6, 7: todo STATIONARY)
	if !ok || mm.pos == before || (pila && !own_moved && os.get_env("PORT_ENCANTO_PILA", context.temp_allocator) != "montado") {
		for q, m in saved do s.movers[q] = m // el que hechiza no se movio: el grupo vuelve
		return
	}
	sim_goblin_kills(s, active)
}

por_que :: proc(s: ^Sim, c: Cell, why: string) {
	if os.get_env("PORT_POR_QUE", context.temp_allocator) == "" do return
	clases := make([dynamic]string, context.temp_allocator)
	if es, has := s.lm.ents[c]; has do for e in es do append(&clases, e.class)
	fmt.printfln("PORQUE\t%s\t%v\t%s\tpared=%v\tclases=%v", walk_level, c, why, c in s.lm.walls, clases[:])
}

// Un movil dentro de un Freezer congelado (unfrozen +0x350 = own[0x20] a 0) no se mueve: no se empuja ni se arrastra
// (environment_art_grid). PORT_CONGELADO=no lo desactiva.
frozen_at :: proc(s: ^Sim, c: Cell) -> bool {
	if os.get_env("PORT_CONGELADO", context.temp_allocator) == "no" do return false
	if es, has := s.lm.ents[c]; has do for e in es do if e.class == "Freezer" && e.own[0x20] == 0 do return true
	return false
}

sim_step_inner :: proc(s: ^Sim, active: u32, d: Cell) {
	m, has := s.movers[active]
	if !has || m.dead || m.falling do return
	p := m.pos
	t := wrapc(s.lm, p + d)
	// TRANSMUTE (0x20, druida): el Tree o el Guy de la casilla de delante se convierte en una Rock nueva, que cae
	// (al agua: z -1); el druida no se mueve (Move_Type TRANSMUTE 14 en 13 de 13 casos con skill 0x20:
	// floating_gardens, heroes3_15_v4, weaklings_bard_v2, sky_druid_kill...; informe 112 §112.11).
	// PORT_TRANSMUTA=no lo quita.
	if m.class == "Guy" && m.skills & SKILL_TRANSMUTE != 0 && os.get_env("PORT_TRANSMUTA", context.temp_allocator) != "no" {
		hit := false
		if es, has := s.lm.ents[t]; has {
			for i := len(es) - 1; i >= 0; i -= 1 do if es[i].class == "Tree" { ordered_remove(&s.lm.ents[t], i); hit = true }
		}
		if q, occ := sim_mover_at(s, t, active); occ && !hit && s.movers[q].class == "Guy" {
			delete_key(&s.movers, q)
			hit = true
		}
		if hit {
			s.next_pid += 1
			np := 0xF0000000 + s.next_pid
			s.movers[np] = Mover{class = "Rock", pos = t}
			if fr, ok := sim_fall(s, t, np); ok { rm := s.movers[np]; rm.pos = fr; s.movers[np] = rm }
			return
		}
	}
	// TELEPORT (0x8, mago): mira en linea recta en la direccion de la orden, a su altura; el primer movil o
	// Monster que encuentra antes de un muro o una arista de valla intercambia el sitio con el (Move_Type
	// TELEPORT en pareja en el original, a distancias de 1 a 8; informe 84). Si no hay nadie, camina.
	if m.skills & SKILL_TELEPORT != 0 {
		c, prevc := t, p
		dd := d
		espejo := os.get_env("PORT_TELE_ESPEJO", context.temp_allocator) != "no"
		for _ in 0 ..< 32 {
			if c in s.lm.walls || sim_fence_edge(s, prevc, dd) do break
			if q, occ := sim_mover_at(s, c, active); occ {
				// la mirada del mago se refleja en los Mirror como un rayo (regular_mirror_v4 6-7: cambia el sitio con
				// la Rock que ve por el espejo; 2: el reflejo no da con nadie y anda; informe 112 §112.12).
				// PORT_TELE_ESPEJO=no lo quita.
				if espejo && s.movers[q].class == "Mirror" {
					nd, ok2 := mirror_reflect(s, q, dd)
					if !ok2 do break
					dd = nd
					prevc = c
					c = wrapc(s.lm, c + dd)
					continue
				}
				om := s.movers[q]
				om.pos = p
				s.movers[q] = om
				m.pos = c
				s.movers[active] = m
				return
			}
			if es, has := s.lm.ents[c]; has {
				mi := -1
				for e, i in es do if e.class == "Monster" do mi = i
				if mi >= 0 {
					mon := es[mi]
					ordered_remove(&s.lm.ents[c], mi)
					if p not_in s.lm.ents do s.lm.ents[p] = make([dynamic]W_Ent)
					append(&s.lm.ents[p], mon)
					m.pos = c
					s.movers[active] = m
					return
				}
				if sim_static_blocks(s, c) do break
				// la mirada tampoco pasa por una Gate, ni abierta (heroes1_10_inv_v4_b 2: el mago anda en vez de cambiarse
				// con la Rock de detras de la compuerta; un solo caso, neutro en el resto; informe 112 §112.13).
				// PORT_TELE_PUERTA=no lo quita; =door o =ambas prueban la Door (empeora: purple_wizard_maze, regular_mirror_v4)
				tp := os.get_env("PORT_TELE_PUERTA", context.temp_allocator)
				if tp == "" do tp = "gate"
				if tp != "no" {
					para := false
					for e in es do if (e.class == "Gate" && tp != "door") || (e.class == "Door" && tp != "gate") do para = true
					if para do break
				}
			}
			prevc = c
			c = wrapc(s.lm, c + dd)
		}
	}
	// dragon (Monster con constant_flags & 2): un Guy que empuja lo mueve una casilla si delante esta libre
	// (monster_drop). Sigue en el mapa de entidades fijas para su fuego.
	if os.get_env("PORT_DRAGON_EMPUJE", context.temp_allocator) != "no" && m.skills & (SKILL_SINGLE_PUSH | SKILL_MULTIPUSH) != 0 {
		if es, has := s.lm.ents[t]; has {
			for e, i in es {
				if e.class != "Monster" || e.own[0] & 2 == 0 || e.own[0] & 1 != 0 do continue
				n := wrapc(s.lm, t + d)
				if n in s.lm.walls || sim_static_blocks(s, n) || sim_fence_edge(s, t, d) do break
				if _, occ := sim_mover_at(s, n); occ do break
				mon := e
				ordered_remove(&s.lm.ents[t], i)
				if n not_in s.lm.ents do s.lm.ents[n] = make([dynamic]W_Ent)
				append(&s.lm.ents[n], mon)
				break
			}
		}
	}
	if sim_static_blocks(s, t) || sim_fence_edge(s, p, d) { por_que(s, t, sim_static_blocks(s, t) ? "fijo" : "valla"); return }
	// R4 empuje segun Skill_Flags del que empuja: MULTIPUSH empuja la fila entera de moviles, SINGLE_PUSH uno
	// solo, sin habilidad de empuje no se entra en una casilla ocupada.
	chain := make([dynamic]u32, context.temp_allocator)
	c := t
	for {
		other, occ := sim_mover_at(s, c, active)
		if !occ do break
		append(&chain, other)
		c = wrapc(s.lm, c + d)
		if c == t do break
	}
	// TAKE_GEMS: recoge la gema de delante y entra en su casilla, aunque detras haya mas en fila (numberlink_alt)
	fila_gemas := os.get_env("PORT_GEMA_FILA", context.temp_allocator) != "no"
	if len(chain) >= 1 && (len(chain) == 1 || fila_gemas) && s.movers[chain[0]].class == "Gem" && m.skills & SKILL_TAKE_GEMS != 0 {
		delete_key(&s.movers, chain[0])
		clear(&chain)
	} else if len(chain) == 1 && s.movers[chain[0]].class == "Gem" && os.get_env("PORT_GEMA_PISABLE", context.temp_allocator) != "" {
		clear(&chain) // prueba: la gema no estorba (numberlink_alt)
	}
	if len(chain) > 0 && m.skills & SKILL_TELEPORT != 0 { // TELEPORT: intercambia el sitio con lo que ocupa el destino
		om := s.movers[chain[0]]
		om.pos = p
		s.movers[chain[0]] = om
		m.pos = t
		s.movers[active] = m
		return
	}
	if len(chain) > 0 {
		for q in chain do if frozen_at(s, s.movers[q].pos) { por_que(s, s.movers[q].pos, "congelado"); return }
		if m.skills & SKILL_MULTIPUSH == 0 && (m.skills & SKILL_SINGLE_PUSH == 0 || len(chain) > 1) { por_que(s, t, fmt.tprintf("sin_empuje:%s", s.movers[chain[0]].class)); return }
		// c = primera casilla libre de moviles tras la fila
		// lo empujado aplasta al goblin (Monster con constant_flags & 1) que ocupa la casilla siguiente (drowner)
		if os.get_env("PORT_APLASTA_GOBLIN", context.temp_allocator) != "no" && !sim_fence_edge(s, s.movers[chain[len(chain) - 1]].pos, d) {
			if es, has := s.lm.ents[c]; has {
				for i := len(es) - 1; i >= 0; i -= 1 do if es[i].class == "Monster" && es[i].own[0] & 1 != 0 do ordered_remove(&s.lm.ents[c], i)
			}
		}
		if sim_static_blocks(s, c) || sim_fence_edge(s, s.movers[chain[len(chain) - 1]].pos, d) { por_que(s, c, "empuje_tope"); return }
		riders := make([dynamic]u32, context.temp_allocator)
		for q in chain do sim_stack_above(s, q, &riders)
		for k := len(chain) - 1; k >= 0; k -= 1 {
			om := s.movers[chain[k]]
			om.pos = wrapc(s.lm, om.pos + d)
			if om.class == "Rock" && om.props & 2 != 0 && sim_is_water(s, om.pos) { // properties & 2: piedra que flota y salta (10 de 10 que saltan en el paseo)
				om.skipping = true; om.skip_dir = d; om.skip_t = s.frame + SKIP_FIRST; om.skip_t0 = om.skip_t; om.skip_n = 0
			}
			s.movers[chain[k]] = om
		}
		sim_shift(s, riders[:], d)
		for k := len(chain) - 1; k >= 0; k -= 1 {
			om := s.movers[chain[k]]
			s.ajeno = 2
			fr, ok := sim_fall(s, om.pos, chain[k])
			s.ajeno = 0
			if ok { om.pos = fr; copia_caida(&om, s.movers[chain[k]]) }
			s.movers[chain[k]] = om
		}
	}
	behind, pulled := sim_mover_at(s, wrapc(s.lm, p - d), active)
	was_falling := s.movers[active].falling
	s.entra_agua = false
	ft, ok := sim_fall(s, t, active)
	if !ok { por_que(s, t, "sin_suelo"); return }
	if !was_falling && s.movers[active].falling && os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" {
		col := make([dynamic]string, context.temp_allocator)
		for z := t[2] + 2; z >= t[2] - 14; z -= 1 {
			c := Cell{t[0], t[1], z}
			if c in s.lm.walls do append(&col, fmt.tprintf("%d:pared", z))
			if es, has := s.lm.ents[c]; has do for e in es do append(&col, fmt.tprintf("%d:%s", z, e.class))
		}
		bajo := make([dynamic]string, context.temp_allocator)
		for k in -1 ..= 0 {
			c := p + Cell{0, 0, i32(k)}
			if c in s.lm.walls do append(&bajo, fmt.tprintf("%d:pared", k))
			if es, has := s.lm.ents[c]; has do for e in es do append(&bajo, fmt.tprintf("%d:%s", k, e.class))
		}
		fmt.printfln("CAEVACIO\t%s\t%d\t%v\t%v\t%v\t%s\t%x\tland=%v\tcol=%v\tbajo=%v\tocean=%d", walk_level, walk_step, p, t, ft, m.class, m.skills, s.movers[active].land, col[:], bajo[:], ocean_at(s.lm, t))
	}
	// la caida pasa por una casilla de agua (Ocean_Map a esa altura) y no se puede entrar en el agua: no hay paso
	// (sidestone_zach_*, mini_green_maze, annoying_orange_v3: el fondo del mar tiene suelo y el port bajaba hasta el)
	if os.get_env("PORT_AGUA_CAIDA", context.temp_allocator) != "no" && s.lm.has_ocean && !s.lm.walk_water && !s.entra_agua && (!s.movers[active].falling || s.movers[active].land) {
		bottom := s.movers[active].land ? s.movers[active].land_z : ft[2]
		if bottom < t[2] do for z := (os.get_env("PORT_AGUA_NIVEL", context.temp_allocator) == "no" ? t[2] - 1 : t[2]); z >= bottom; z -= 1 {
			// bajar a una casilla de agua con suelo justo debajo (agua de una casilla de hondo) si se puede: el Guy
			// queda dentro, en el fondo (high_horse 7, the_waterfall_v4 6, hyper_jump_2c 0: 3 de 3; ninguna negativa
			// con z == fondo). Lo que se prohibe es quedar por debajo de una casilla de agua. Informe 112 §112.16.
			// PORT_AGUA_VADO=no lo quita.
			if z == bottom && !s.movers[active].falling && os.get_env("PORT_AGUA_VADO", context.temp_allocator) != "no" do continue
			if ocean_at(s.lm, Cell{t[0], t[1], z}) >= 1 {
				if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" do fmt.printfln("AGUACAIDA\t%s\t%d\t%v\t%v\tfondo=%d\tz=%d\t%x\toc_t=%d\toc_fondo=%d\tcae=%v", walk_level, walk_step, p, t, bottom, z, m.skills, ocean_at(s.lm, t), ocean_at(s.lm, Cell{t[0], t[1], bottom}), s.movers[active].falling)
				if am := s.movers[active]; am.land { am.land = false; am.falling = false; s.movers[active] = am }
				por_que(s, t, "agua")
				return
			}
		}
	}
	// Bajada de mas de una casilla sobre suelo: el original no deja (en el paseo 3414 pasos llanos, 19 de -1 y
	// solo 4 de -2 sobre suelo; side_sub_back, annoying_orange_v3, sidestone_zach_2). Con PORT_BAJADA=tope se prohibe: +2/+6 pasos pero -3 niveles enteros de ajuste; los casos permitidos y los prohibidos no se separan por caida, suelo ni gz0, asi que queda apagado.
	if !s.movers[active].falling && t[2] - ft[2] >= 2 && os.get_env("PORT_BAJADA_DIAG", context.temp_allocator) != "" {
		_, sobre_movil := sim_mover_at(s, ft - Cell{0, 0, 1}, active)
		fmt.printfln("BAJADA\t%s\t%v\t%v\tcaida=%d\tsobre_movil=%v\tpared=%v\tagua=%v\tfondo=%d\tgz0=%d\tgnz=%d\tzmin=%d", walk_level, t, ft, t[2] - ft[2], sobre_movil, (ft - Cell{0, 0, 1}) in s.lm.walls, ocean_at(s.lm, ft) >= 1, bottom_z(s.lm), s.lm.gz0, s.lm.gnz, s.lm.zmin)
	}
	if !s.movers[active].falling && t[2] - ft[2] >= 2 && os.get_env("PORT_BAJADA", context.temp_allocator) == "tope" {
		return
	}
	own_riders := make([dynamic]u32, context.temp_allocator)
	sim_stack_above(s, active, &own_riders)
	m.pos = ft
	copia_caida(&m, s.movers[active])
	s.movers[active] = m
	sim_shift(s, own_riders[:], d)
	if pulled && m.skills & SKILL_PULL != 0 && len(chain) == 0 && !frozen_at(s, wrapc(s.lm, p - d)) { // PULL: arrastra el movil de detras
		bm := s.movers[behind]
		bm.pos = p
		if fr, ok2 := sim_fall(s, p, behind); ok2 { bm.pos = fr; copia_caida(&bm, s.movers[behind]) }
		s.movers[behind] = bm
	}
}

// paseo <levels.package> <exe> <defectos.tsv> <paseo.tsv> <paredes.tsv> [nulo]
// Repite la secuencia de direcciones del original y compara, tras cada paso, la posicion de todos los Guy y Rock.
c3_walk_seq_eval :: proc(p: Package, tt: ^Type_Table, defs_path, paseo_path, par_path: string, null_model: bool, resync := false, diag := false, all_chars := false) {
	defs, _ := load_defaults(defs_path)
	active := make(map[string]u32)
	chars := make(map[string][dynamic]u32)
	praw, _ := os.read_entire_file_from_path(par_path, context.allocator)
	load_runtime_squares(praw)
	for line in strings.split_lines(string(praw)) {
		if !strings.has_prefix(line, "@personajes\t") do continue
		f := strings.split(line, "\t")
		if len(f) < 4 || f[3] == "" do continue
		idx, _ := strconv.parse_int(f[2])
		pids := strings.split(f[3], ",")
		if idx >= 0 && idx < len(pids) { v, _ := strconv.parse_u64(pids[idx]); active[strings.clone(f[1])] = u32(v) }
		lst := make([dynamic]u32)
		for x in pids { v, _ := strconv.parse_u64(x); append(&lst, u32(v)) }
		chars[strings.clone(f[1])] = lst
	}
	files := make(map[string][]u8)
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		files[name] = p.data[int(e.offset):int(e.offset + e.size)]
	}
	// original: por nivel y paso, direccion y posiciones cambiadas
	Step :: struct { dir: Cell, moved: map[u32][3]f32, exits: bool, status: u32 }
	orig := make(map[string][dynamic]Step)
	orig_active := make(map[string]u32)
	order := make([dynamic]string)
	raw, _ := os.read_entire_file_from_path(paseo_path, context.allocator)
	for line in strings.split_lines(string(raw)) {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 6 || f[0] == "nivel" do continue
		lv := f[0]
		if lv not_in orig { orig[strings.clone(lv)] = make([dynamic]Step); append(&order, strings.clone(lv)) }
		st, _ := strconv.parse_int(f[1])
		steps := &orig[lv]
		for len(steps) <= st {
			dv := Cell{}
			switch f[2] { case "+x": dv = {1,0,0}; case "-x": dv = {-1,0,0}; case "+y": dv = {0,1,0}; case "-y": dv = {0,-1,0} }
			append(steps, Step{dv, make(map[u32][3]f32), false, 4})
		}
		if f[3] == "0" { // cierre del paso: estado de juego (3 = transicion a otro nivel, informe 77)
			if f[5] == "3" do steps[st].exits = true
			if len(f) > 7 { v, _ := strconv.parse_u64(f[7], 16); steps[st].status = u32(v) } // status_flags del activo
			// pid del activo que el original usa (desde paseo_v5): manda sobre el indice 0 de @personajes, que el
			// juego puede cambiar en su primer fotograma (endpoint_team, informe 85)
			if len(f) > 12 && st == 0 { v, _ := strconv.parse_u64(f[12]); if v != 0 do orig_active[strings.clone(lv)] = u32(v) }
			continue
		}
		pid, _ := strconv.parse_u64(f[3])
		steps[st].moved[u32(pid)] = parse_vec(f[5])
	}
	ok_steps, n_steps, ok_lv, n_lv: [2]int
	exits, after_exit := 0, 0
	exit_ok, exit_miss, exit_fp := 0, 0, 0 // fin de nivel del port (sim_level_exit) frente al estado 3 del original
	for lv in order {
		d, found := files[lv]
		if !found do continue
		// el activo y la lista de personajes los decide el port (char_list, informe 89), no el oraculo
		char_list_sy = -1
		if v, ok := runtime_squares_y[lv]; ok do char_list_sy = v
		own_chars := char_list(tt, d, defs)
		if len(own_chars) == 0 do continue
		act := own_chars[0]
		_ = orig_active
		lm, _ := level_model(tt, d, defs)
		walk_level = lv
		if os.get_env("PORT_LUZ_POW", context.temp_allocator) != "" {
			for c, es in lm.ents do for e in es do fmt.printfln("CLASE\t%s\t%s\t%v\t%v", lv, e.class, c, [4]u8{e.own[0], e.own[1], e.own[2], e.own[3]})
			for _, es in lm.ents do for e in es do if e.class == "Promesst_Light" do fmt.printfln("LUZPOW\t%s\t%d\t%d\t%d", lv, e.pid, e.own[8], e.own[0])
		}
		if os.get_env("PORT_LILY_DUMP", context.temp_allocator) != "" {
			for c, es in lm.ents do for e in es do if e.class == "Lily" do fmt.printfln("LILY\t%s\t%d\t%v\t%d\t%d\t%d", lv, e.pid, c, e.own[0], e.own[0x18], e.own[0x25])
		}
		if os.get_env("PORT_GUY_DUMP", context.temp_allocator) != "" {
			for _, es in lm.ents do for e in es do if e.class == "Guy" { o := e.own; fmt.printfln("GUY\t%s\t%d\t%v", lv, e.pid, o[:min(len(o), 0x60)]) }
		}
		if os.get_env("PORT_DRAGON_DUMP", context.temp_allocator) != "" {
			for c, es in lm.ents do for e in es do if e.class == "Monster" do fmt.printfln("DRAGON\t%s\t%d\t%v\tyaw=%d\tflags=%d", lv, e.pid, c, e.yaw, e.own[0])
		}
		// PORT_COLUMNA=<nivel>,x,y: paredes y entidades de esa columna en el modelo del port (diagnostico)
		if col := os.get_env("PORT_COLUMNA", context.temp_allocator); col != "" {
			parts := strings.split(col, ",", context.temp_allocator)
			if len(parts) == 2 && parts[0] == lv { // <nivel>,z: todo lo que hay a esa altura
				zz, _ := strconv.parse_int(parts[1])
				for c, es in lm.ents do if c.z == i32(zz) do for e in es do fmt.printfln("COLUMNA\t%s\t%v\t%s\t%d", lv, c, e.class, e.pid)
				for c in lm.walls do if c.z == i32(zz) do fmt.printfln("COLUMNA\t%s\t%v\tpared", lv, c)
			}
			if len(parts) == 3 && parts[0] == lv {
				cx, _ := strconv.parse_int(parts[1]); cy, _ := strconv.parse_int(parts[2])
				for z in i32(-12) ..< 16 {
					c := Cell{i32(cx), i32(cy), z}
					if lm.walls[c] do fmt.printfln("COLUMNA\t%s\t%v\tpared", lv, c)
					if oc := ocean_at(&lm, c); oc >= 0 do fmt.printfln("COLUMNA\t%s\t%v\toceano=%d", lv, c, oc)
					if es, ok := lm.ents[c]; ok do for e in es do fmt.printfln("COLUMNA\t%s\t%v\t%s\t%d", lv, c, e.class, e.pid)
				}
			}
		}
		if os.get_env("PORT_LIMITES", context.temp_allocator) != "" {
			// caja de paredes y entidades (x0,y0,x1,y1), para comparar con la rejilla de ejecucion
			bx0, by0, bx1, by1 := i32(max(i32)), i32(max(i32)), i32(min(i32)), i32(min(i32))
			for c in lm.walls {bx0 = min(bx0, c[0]); by0 = min(by0, c[1]); bx1 = max(bx1, c[0]); by1 = max(by1, c[1])}
			for c in lm.ents {bx0 = min(bx0, c[0]); by0 = min(by0, c[1]); bx1 = max(bx1, c[0]); by1 = max(by1, c[1])}
			fmt.printfln("CAJA\t%s\t%d\t%d\t%d\t%d", lv, bx0, by0, bx1, by1)
		}
		if os.get_env("PORT_LIMITES", context.temp_allocator) != "" do fmt.printfln("LIMITES\t%s\t%d\t%d\t%v\tagua=%v\tandar_agua=%v\tprevent=%v\tgrid=%d,%d,%d,%d\tsps=%d,%d\tlily=%v\tskip=%v\trover=%v\tcaida=%v", lv, lm.gz0, lm.zmin, lm.has_annihilator, lm.has_ocean, lm.walk_water, lm.prevent_annihilator, lm.gx0, lm.gy0, lm.gnx, lm.gny, lm.spsx, lm.spsy, lm.lily_period, lm.skip_period, lm.rover_period, lm.falling_rate)
		sim := sim_make(&lm)
		sim.fall_cells = 11 // el paseo simula 90 fotogramas por paso
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_COMMIT", context.temp_allocator)); ok do SKIP_COMMIT = v
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_PRIMERO", context.temp_allocator)); ok do SKIP_FIRST = v
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_PRIMERO_ENCANTO", context.temp_allocator)); ok do SKIP_FIRST_ENCANTO = v
		if v, ok := strconv.parse_int(os.get_env("PORT_CAIDA_1", context.temp_allocator)); ok do sim.fall_cells = i32(v)
		sim.fall_more = 15
		// Settings.falling_rate (informe 109): 0,75 da 8 casillas al empezar y 11 por paso despues
		if os.get_env("PORT_RITMO_CAIDA", context.temp_allocator) != "no" && lm.falling_rate > 0 && lm.falling_rate != 1 {
			sim.fall_cells = fall_schedule(18, lm.falling_rate, f32(FALL_READ))
			sim.fall_more = i32(math.floor(15 * lm.falling_rate + 0.5))
		}
		sim.step_frames = 90
		sim.chars = own_chars[:]
		init := make(map[u32]Cell)
		for pid, m in sim.movers do init[pid] = m.pos
		for pid, l in sim.lilies do init[pid] = l.pos
		sp := hash.crc32(transmute([]u8)lv) % 2
		all := true
		step_i := 0
		exited := false
		cur_active := act
		for st in orig[lv] {
			if exited { after_exit += 1; continue }
			if st.exits do exits += 1
			prev := make(map[u32]Cell, context.temp_allocator)
			for pid, m in sim.movers do prev[pid] = m.pos
			rayos_activo := ""
			if diag {
				for col in 0 ..< 10 {
					if hit, bd := sim_power_at(&sim, cur_active, col); hit do rayos_activo = fmt.tprintf("%s%d%v", rayos_activo, col, bd)
				}
			}
			walk_step = step_i
			if !null_model {
				cur_active = sim_command(&sim, act, st.dir, all_chars)
			}
			if pdone, _, _ := sim_level_exit(&sim); pdone == st.exits {
				if pdone do exit_ok += 1
			} else if pdone {
				exit_fp += 1
				if diag do fmt.printfln("SALIDA\t%s\t%d\tel port termina el nivel y el original no", lv, step_i)
			} else {
				exit_miss += 1
				if diag do fmt.printfln("SALIDA\t%s\t%d\tel original termina el nivel y el port no", lv, step_i)
			}
			good := true
			for pid in pids_ordenados(sim.movers) {
				m := sim.movers[pid]
				if pid not_in init do continue // creado en el paseo (TRANSMUTE): el original le da otro pid
				if m.class == "Gem" do continue // la gema recogida viaja con quien la lleva: no se compara
				want := init[pid]
				exp_f, moved := st.moved[pid]
				if moved {
					if abs(f32(m.pos[0]) - exp_f[0]) > 0.01 || abs(f32(m.pos[1]) - exp_f[1]) > 0.01 || abs(f32(m.pos[2]) - exp_f[2]) > 0.01 do good = false
				} else if m.pos != want do good = false
			}
			for pid in pids_ordenados(sim.lilies) { // los nenufares tambien se comparan
				l := sim.lilies[pid]
				want := init[pid]
				w := [3]f32{f32(want[0]), f32(want[1]), f32(want[2])}
				if e, mv := st.moved[pid]; mv do w = e
				got := [3]f32{f32(l.pos[0]), f32(l.pos[1]), f32(l.pos[2])}
				if abs(got[0] - w[0]) > 0.01 || abs(got[1] - w[1]) > 0.01 || abs(got[2] - w[2]) > 0.01 {
					good = false
					if diag do fmt.printfln("FALLO\t%s\t%d\t%v\t%d\tLily\totro\tport=%v\toriginal=%v\tantes=%v\tmitad=%d", lv, step_i, st.dir, pid, got, w, want, sp)
				}
			}
			if !good && diag {
				for pid in pids_ordenados(sim.movers) {
					m := sim.movers[pid]
					if m.class == "Gem" || pid not_in init do continue
					w := [3]f32{f32(init[pid][0]), f32(init[pid][1]), f32(init[pid][2])}
					if e, mv := st.moved[pid]; mv do w = e
					got := [3]f32{f32(m.pos[0]), f32(m.pos[1]), f32(m.pos[2])}
					if got != w do fmt.printfln("FALLO\t%s\t%d\t%v\t%d\t%s\t%s\tport=%v\toriginal=%v\tantes=%v\tmitad=%d\trayos=%s", lv, step_i, st.dir, pid, m.class, pid == cur_active ? "activo" : "otro", got, w, prev[pid], sp, rayos_activo)
				}
			}
			if resync {
				keys := make([dynamic]u32, context.temp_allocator)
				for pid in sim.movers do append(&keys, pid)
				for pid in keys {
					m := sim.movers[pid]
					if e, mv := st.moved[pid]; mv do m.pos = Cell{i32(math.round(e[0])), i32(math.round(e[1])), i32(math.round(e[2]))}
					else if pid in init do m.pos = init[pid]
					if pid == cur_active { m.dead = st.status & 1 != 0; m.falling = st.status & 2 != 0 } // estado del activo del original
					else if m.falling && m.pos[2] >= prev[pid][2] do m.falling = false // en el original no bajo: no cae
					sim.movers[pid] = m
				}
				rkeys := make([dynamic]u32, context.temp_allocator)
				for pid in sim.rovers do append(&rkeys, pid)
				for pid in rkeys {
					r := sim.rovers[pid]
					if e, mv := st.moved[pid]; mv do r.pos = Cell{i32(math.round(e[0])), i32(math.round(e[1])), i32(math.round(e[2]))}
					sim.rovers[pid] = r
				}
				lkeys := make([dynamic]u32, context.temp_allocator)
				for pid in sim.lilies do append(&lkeys, pid)
				for pid in lkeys {
					l := sim.lilies[pid]
					if e, mv := st.moved[pid]; mv do l.pos = Cell{i32(math.round(e[0])), i32(math.round(e[1])), i32(math.round(e[2]))}
					else do l.pos = init[pid]
					sim.lilies[pid] = l
				}
			}
			step_i += 1
			n_steps[sp] += 1
			if good do ok_steps[sp] += 1
			else do all = false
			if st.exits do exited = true
		}
		n_lv[sp] += 1
		if all do ok_lv[sp] += 1
	}
	fmt.printfln("paseo de 8 pasos%s%s: posiciones de todos los Guy, Rock, Mirror, Promesst_Light y Lily tras cada paso", null_model ? " (CONTROL nulo: nada se mueve)" : "",
		resync ? " (resincronizado: cada paso parte del estado del original)" : "")
	fmt.printfln("   pasos que salen del nivel (estado 3): %d; pasos posteriores sin comparar (el original ya no acepta entrada): %d", exits, after_exit)
	fmt.printfln("   fin de nivel del port (todos los personajes sobre una Door): %d acertados, %d sin ver, %d de mas", exit_ok, exit_miss, exit_fp)
	for k in 0 ..< 2 {
		fmt.printfln("   %s: pasos %d de %d = %.1f%%   niveles enteros %d de %d", k == 0 ? "ajuste  " : "medicion",
			ok_steps[k], n_steps[k], 100 * f64(ok_steps[k]) / f64(max(n_steps[k], 1)), ok_lv[k], n_lv[k])
	}
}

// guys <levels.package> <exe> <defectos.tsv>: por nivel, cada Guy con skill_flags y turn_order_id (desde el fichero).
c3_guys_dump :: proc(p: Package, tt: ^Type_Table, defs_path: string) {
	defs, _ := load_defaults(defs_path)
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		lm, ok := level_model(tt, p.data[int(e.offset):int(e.offset + e.size)], defs)
		if !ok do continue
		for c, es in lm.ents {
			for g in es {
				if g.class != "Guy" do continue
				sk := u32(g.own[0x10]) | u32(g.own[0x11]) << 8 | u32(g.own[0x12]) << 16 | u32(g.own[0x13]) << 24
				fo := u32(g.own[0x30]) | u32(g.own[0x31]) << 8 | u32(g.own[0x32]) << 16 | u32(g.own[0x33]) << 24
				fmt.printfln("%s\t%d\t%x\t%d\t%v", name, g.pid, sk, fo, c)
			}
		}
	}
}

// Lista de personajes controlables, como la arma FUN_1403a1a90 (sokoban.jai:4240; informe 89):
//   - Guy que existe (grupo de existencia) y cuyo PLAYABLE_IN_PRELUDE coincide con el preludio del nivel
//     (fuera del preludio: los que no lo tienen);
//   - lideres: turn_order_id 0 (se toma como el propio pid) o igual al propio pid; un seguidor entra sólo si
//     su lider no esta;
//   - orden por turn_order (+0x35c); si vale -1, el orden de lectura de su casilla:
//     round(x) + (squares_y - 1 - round(y))·100 (de arriba abajo y de izquierda a derecha).
char_list :: proc(tt: ^Type_Table, d: []u8, defs: map[string]Class_Default) -> [dynamic]u32 {
	out := make([dynamic]u32)
	h, herr := entities_header(d, context.temp_allocator)
	if herr != "" do return out
	refs: [dynamic]Field_Ref
	defer delete(refs)
	fst: Fields_Stats
	Item :: struct { pid, follows: u32, order: i64, idx: int, x, y: i32, gems: bool, raw_order: i64 }
	items := make([dynamic]Item, context.temp_allocator)
	buf := make([]u8, 0x440, context.temp_allocator)
	squares_y := i64(0)
	prelude := false
	Raw :: struct { pid, fo: u32, order: i64, x, y: i32, pl: bool, gems: bool }
	raws := make([dynamic]Raw, context.temp_allocator)
	cs := defs["Settings"]
	cd := defs["Guy"]
	p := h.records
	idx := 0
	for p + 10 <= len(d) {
		q := p + 10 + int(le32(d, p + 6))
		defer p = q
		cls := int(le16(d, p + 4))
		if cls >= len(h.classes) do continue
		cname := h.classes[cls]
		if cname != "Guy" && cname != "Settings" do continue
		for &b in buf do b = 0
		src := cname == "Guy" ? cd : cs
		copy(buf[0:0xb0], src.undo[:])
		copy(buf[0x330:], src.own)
		clear(&refs)
		walk_entity_fields(tt, d, p, q, h.classes, &fst, &refs)
		for r in refs {
			l := r.leaf
			if is_scalar(l.tag) && l.off >= 0 && l.off + l.size <= len(buf) do copy(buf[l.off:l.off + l.size], d[r.vstart:r.vend])
		}
		if cname == "Settings" {
			squares_y = i64(le64(buf, 0x338)); prelude = buf[0x400] != 0
			if char_list_sy >= 0 && os.get_env("PORT_REJILLA_FICHERO", context.temp_allocator) == "" do squares_y = char_list_sy
			continue
		}
		flags := le64(buf, 0x28)
		if flags & 0x2000000 != 0 && flags & 0x4000000 == 0 do continue // no existe
		if flags & 0x20000000 != 0 do continue
		pid := le32(d, p)
		fo := le32(buf, 0x360)
		if fo == 0 do fo = pid
		x := i32(math.floor(f32_at(buf, 0) + 0.5))
		y := i32(math.floor(f32_at(buf, 4) + 0.5))
		append(&raws, Raw{pid, fo, i64(i32(le32(buf, 0x35c))), x, y, flags & 0x1000000 != 0, le32(buf, 0x340) & 0x80 != 0})
	}
	// con preludio (Settings.has_prelude +0x400) sólo juegan los PLAYABLE_IN_PRELUDE; sin el, los demas
	for r in raws {
		if r.pl != prelude do continue
		append(&items, Item{r.pid, r.fo, r.order, idx, r.x, r.y, r.gems, r.order})
		idx += 1
	}
	sel := make([dynamic]Item, context.temp_allocator)
	for it in items do if it.follows == it.pid do append(&sel, it)
	for it in items {
		if it.follows == it.pid do continue
		found := false
		for l in sel do if it.follows == l.pid || it.follows == l.follows { found = true; break }
		if !found do append(&sel, it)
	}
	// order -1 (sin fijar): detras de los que lo tienen fijado (gem_transport_2: Settings declara una rejilla de 2x2 y
	// la formula daba -1.089, antes que el order 4 que el original elige; informe 107). PORT_ORDEN_SIN=nuevo.
	sin_tras := os.get_env("PORT_ORDEN_SIN", context.temp_allocator) == "nuevo" // neutra en el ajuste (+8 -8): opcion
	for &it in sel do if it.order == -1 do it.order = i64(it.x) + (squares_y - 1 - i64(it.y)) * 100 + (sin_tras ? i64(1) << 40 : 0)
	// TAKE_GEMS (0x80) detras de todos: descartado (ajuste 94,7 %, informe 107); PORT_ORDEN_GEMAS=si lo prueba.
	if os.get_env("PORT_ORDEN_GEMAS", context.temp_allocator) == "si" do for &it in sel do if it.gems do it.order += i64(1) << 50
	// Orden del original (FUN_1403a1a90 + FUN_1403b1de0, informe 109): turn_order -1 recibe la formula de lectura
	// escrita como f32 en el mismo campo, y el quicksort compara el campo como i32. La clave de los -1 son los bits
	// del float: negativo => delante de todos los fijados, positivo => detras. PORT_ORDEN_BITS=si activa esta variante en vez del orden
	// anterior; por defecto queda el entero de la formula con orden estable, que con la rejilla de ejecucion acierta 993/994 (la variante de bits da 981).
	if os.get_env("PORT_ORDEN_BITS", context.temp_allocator) == "si" {
		keys := make([]i32, len(sel), context.temp_allocator)
		for it, i in sel {
			keys[i] = i32(it.order)
			if it.raw_order == -1 { f := f32(it.order); keys[i] = transmute(i32)f }
		}
		ptrs := make([]int, len(sel), context.temp_allocator)
		rev := os.get_env("PORT_ORDEN_REVES", context.temp_allocator) != "no"
		for i in 0 ..< len(sel) do ptrs[i] = rev ? len(sel) - 1 - i : i
		qsort_jai(ptrs, keys)
		for i in ptrs do append(&out, sel[i].pid)
		return out
	}
	for i in 0 ..< len(sel) do for j in i + 1 ..< len(sel) {
		a, b := sel[i], sel[j]
		if b.order < a.order || (b.order == a.order && b.idx > a.idx) do sel[i], sel[j] = sel[j], sel[i]
	}
	for it in sel do append(&out, it.pid)
	return out
}

// personajes-cmp <levels.package> <exe> <defectos.tsv> <paredes.tsv>: char_list contra @personajes del original.
c3_chars_compare :: proc(p: Package, tt: ^Type_Table, defs_path, par_path: string) {
	defs, _ := load_defaults(defs_path)
	praw, _ := os.read_entire_file_from_path(par_path, context.allocator)
	load_runtime_squares(praw)
	want := make(map[string]string)
	for line in strings.split_lines(string(praw)) {
		if !strings.has_prefix(line, "@personajes\t") do continue
		f := strings.split(line, "\t")
		if len(f) >= 4 do want[strings.clone(f[1])] = strings.clone(f[3])
	}
	same, first, total := 0, 0, 0
	shown := 0
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		w, has := want[name]
		if !has do continue
		total += 1
		char_list_sy = -1
		if v, ok := runtime_squares_y[name]; ok do char_list_sy = v
		l := char_list(tt, p.data[int(e.offset):int(e.offset + e.size)], defs)
		sb := strings.builder_make(context.temp_allocator)
		for x, i in l do fmt.sbprintf(&sb, "%s%d", i > 0 ? "," : "", x)
		got := strings.to_string(sb)
		if got == w do same += 1
		else if shown < 8 { shown += 1; fmt.printfln("   %s: port %s  original %s", name, got, w) }
		wl := strings.split(w, ",", context.temp_allocator)
		if (len(l) == 0 && w == "") || (len(l) > 0 && len(wl) > 0 && fmt.tprintf("%d", l[0]) == wl[0]) do first += 1
		delete(l)
	}
	fmt.printfln("lista de personajes del port == original: %d de %d niveles; primer personaje (el activo) igual: %d de %d", same, total, first, total)
}

// oceano <levels.package> <exe> <defectos.tsv>: por nivel, cada Ocean_Map con su rejilla y ocean_values
// (un byte por casilla: «oceano\tnivel\tpid\tpos\tcorner\tsx\tsy\thex»). Para la familia del agua (informe 88).
c3_ocean_dump :: proc(p: Package, tt: ^Type_Table, defs_path: string) {
	defs, _ := load_defaults(defs_path)
	cd := defs["Ocean_Map"]
	refs: [dynamic]Field_Ref
	fst: Fields_Stats
	buf := make([]u8, 0x440)
	for e in p.entries {
		if !strings.has_suffix(e.name, ".entities") do continue
		name := e.name[strings.last_index(e.name, "/") + 1:len(e.name) - len(".entities")]
		d := p.data[int(e.offset):int(e.offset + e.size)]
		h, herr := entities_header(d, context.temp_allocator)
		if herr != "" do continue
		q := h.records
		for q + 10 <= len(d) {
			nq := q + 10 + int(le32(d, q + 6))
			defer q = nq
			cls := int(le16(d, q + 4))
			if cls >= len(h.classes) || h.classes[cls] != "Ocean_Map" do continue
			for &b in buf do b = 0
			copy(buf[0:0xb0], cd.undo[:])
			copy(buf[0x330:], cd.own)
			clear(&refs)
			walk_entity_fields(tt, d, q, nq, h.classes, &fst, &refs)
			vals: []u8
			for r in refs {
				l := r.leaf
				if is_scalar(l.tag) && l.off >= 0 && l.off + l.size <= len(buf) do copy(buf[l.off:l.off + l.size], d[r.vstart:r.vend])
				else if l.name == "ocean_values" { n := int(le64(d, r.vstart)); vals = d[r.vstart + 8:r.vstart + 8 + n] }
			}
			sb := strings.builder_make(context.temp_allocator)
			for v in vals do fmt.sbprintf(&sb, "%02x", v)
			fmt.printfln("oceano\t%s\t%d\t[%v, %v, %v]\t[%d, %d, %d]\t%d\t%d\t%s", name, le32(d, q), f32_at(buf, 0), f32_at(buf, 4), f32_at(buf, 8),
				i32(le32(buf, 0x34c)), i32(le32(buf, 0x350)), i32(le32(buf, 0x354)), le64(buf, 0x330), le64(buf, 0x338), strings.to_string(sb))
		}
	}
}

// Quicksort del original (FUN_1403b1de0): Hoare con pivote en el centro, clave i32 en +0x35c. Reproduce tambien el
// orden de los empates, que no es estable.
qsort_jai :: proc(a: []int, key: []i32) {
	n := len(a)
	base := 0
	for n > 1 {
		piv := key[a[base + n / 2]]
		i := -1
		j := n
		for {
			i += 1
			for key[a[base + i]] - piv < 0 do i += 1
			j -= 1
			for piv - key[a[base + j]] < 0 do j -= 1
			if j <= i do break
			a[base + i], a[base + j] = a[base + j], a[base + i]
		}
		qsort_jai(a[base:base + i], key)
		base += i
		n -= i
	}
}

// Rejilla de Settings tal como queda en el original tras cargar el nivel (@datos ... Settings del volcado del
// original: squares_x i64, squares_y i64). El fichero declara a veces otra (2x2 en gem_transport_2); el orden de los
// personajes con turn_order -1 usa la de tiempo de ejecucion (informe 109).
runtime_squares_y: map[string]i64
char_list_sy: i64 = -1

load_runtime_squares :: proc(praw: []u8) {
	for line in strings.split_lines(string(praw)) {
		if !strings.has_prefix(line, "@datos\t") do continue
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 5 || f[3] != "Settings" || len(f[4]) < 32 do continue
		v, ok := strconv.parse_u64(f[4][16:32], 16)
		if !ok do continue
		// hex en orden de bytes (little-endian): darle la vuelta
		le: u64 = 0
		for k in 0 ..< 8 do le |= ((v >> (u64(7 - k) * 8)) & 0xff) << (u64(k) * 8)
		runtime_squares_y[strings.clone(f[1])] = i64(le)
	}
}

// Casillas caidas al leer el paso: la primera en el fotograma `dly`, la segunda 12/rate despues y luego una cada
// 6/rate (Settings.falling_rate; informe 109). `limit`: fotograma de lectura.
fall_schedule :: proc(dly: int, rate: f32, limit: f32) -> i32 {
	r := rate > 0 ? rate : 1
	cells: i32 = 0
	f := f32(dly)
	for f <= limit {
		cells += 1
		f += (cells == 1 ? 12 : 6) / r
	}
	return cells
}

// a - b en el plano; en un nivel con vuelta (Settings.grid.wrapping) la diferencia mas corta.
wrap_delta :: proc(lm: ^Level_Model, a, b: Cell) -> [2]i32 {
	d := [2]i32{a[0] - b[0], a[1] - b[1]}
	if !lm.wrap || lm.gnx <= 0 || lm.gny <= 0 || os.get_env("PORT_GRUPO_VUELTA", context.temp_allocator) == "no" do return d
	n := [2]i32{lm.gnx, lm.gny}
	for k in 0 ..< 2 {
		d[k] = ((d[k] % n[k]) + n[k]) % n[k]
		if d[k] > n[k] / 2 do d[k] -= n[k]
	}
	return d
}
