package port


import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"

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
	own:   [64]u8,
	yaw:   int,
	target_level, target_link: string,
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
	wrap:  bool,
	gx0, gy0, gz0, gnx, gny: i32,
	has_ocean:  bool,
	walk_water: bool,
	has_annihilator: bool,
	annihilator_z: i32,
	gnz:           i32,
	oceans:      [dynamic]Ocean,
	lily_period: f32,
	falling_rate: f32,
	skip_period: f32,
	rover_period: f32,
	spsx, spsy:  i32,
	prevent_annihilator: bool,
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
			if flags & 0x2000000 != 0 && flags & 0x4000000 == 0 do continue
			if len(buf) > 0x380 && buf[0x380] != 0 && os.get_env("PORT_PARED_KIND", context.temp_allocator) != "dentro" do continue
			corner := Cell{i32(le32(buf, 0x330)), i32(le32(buf, 0x334)), i32(le32(buf, 0x338))}
			dims := [3]int{int(i32(le32(buf, 0x33c))), int(i32(le32(buf, 0x340))), int(i32(le32(buf, 0x344)))}
			nb := dims[0] * dims[1] * dims[2]
			wq := [2]f32{f32_at(buf, 0x20), f32_at(buf, 0x24)}
			wyaw := ((int(math.round(math.to_degrees(2 * math.atan2(f64(wq[0]), f64(wq[1]))) / 90)) * 90) % 360 + 360) % 360
			for idx in 0 ..< min(nb, bitcount, 8 * len(slots)) {
				if (slots[idx >> 3] >> uint(idx & 7)) & 1 == 0 do continue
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
			lm.gnz = i32(le32(buf, 0x358))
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

ocean_at :: proc(lm: ^Level_Model, c: Cell) -> int {
	for &o in lm.oceans {
		if c[2] != o.oz do continue
		i, j := c[0] - o.ox, c[1] - o.oy
		if i >= 0 && j >= 0 && i < o.sx && j < o.sy do return int(o.vals[i + j * o.sx])
	}
	return -1
}

DIR_CELLS := [5]Cell{{0, 0, 0}, {1, 0, 0}, {0, 1, 0}, {-1, 0, 0}, {0, -1, 0}}

dir_angle :: proc(d: Cell) -> int {
	if d[0] == 1 do return 0
	if d[1] == 1 do return 90
	if d[0] == -1 do return 180
	return 270
}

w_blocks :: proc(e: W_Ent) -> bool {
	switch e.class {
	case "Gate": return e.own[8] == 0
	case "Monster", "Tree", "Freezer", "Sign", "Judge": return true
	}
	return false
}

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

predict_move :: proc(lm: ^Level_Model, pid: u32, p: Cell, d: Cell) -> Cell {
	t := p + d
	if t in lm.walls do return p
	ang := dir_angle(d)
	for side in 0 ..< 2 {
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
			if w_blocks(e) do return p
			if e.class == "Rock" || e.class == "Guy" do push = true
		}
	}
	if push {
		r := t + d
		if r in lm.walls do return p
		if es, has := lm.ents[r]; has {
			for e in es do if e.class == "Rock" || e.class == "Guy" || w_blocks(e) do return p
		}
	}
	z := t[2]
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
		pr := pc
		if !null_model {
			sim := sim_make(lm)
			sim.fall_cells = 6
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

c3_walls_compare :: proc(p: Package, tt: ^Type_Table, defs_path, par_path: string) {
	defs, _ := load_defaults(defs_path)
	praw, _ := os.read_entire_file_from_path(par_path, context.allocator)
	orig := make(map[string]map[Cell]bool)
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


Sim :: struct {
	stack_monsters: [dynamic]Cell,
	stack_lilies:   [dynamic]u32,
	lm:         ^Level_Model,
	movers:     map[u32]Mover,
	fall_cells: i32,
	fall_more:  i32,
	chars:      []u32,
	lilies:     map[u32]Lily_State,
	rovers:     map[u32]Rover_State,
	rover_tick: [dynamic]bool,
	rover_acc:  f32,
	frame:      int,
	step_frames: int,
	cur_active: u32,
	next_pid:   u32,
	frozen:     bool,
	ajeno:      u8,
	entra_agua: bool,
	game_over:  bool,
}

Rover_State :: struct {
	pos: Cell,
	dir: Cell,
	stalled: bool,
}

Lily_State :: struct {
	pos: Cell,
	dir: u8,
}

Mover :: struct {
	class:  string,
	pos:    Cell,
	skills: u32,
	follows: u32,
	dead:    bool,
	stuck:   bool,
	falling: bool,
	land:    bool,
	land_z:  i32,
	facing:  Cell,
	props:    u16,
	skipping: bool,
	skip_dir: Cell,
	skip_t:   int,
	skip_t0:  int,
	skip_n:   int,
}
SKILL_PROTECTION :: 0x10
SKILL_TELEPORT :: 0x8

SKILL_MULTIPUSH :: 0x1
SKILL_SINGLE_PUSH :: 0x2
SKILL_PULL :: 0x4

sim_make :: proc(lm: ^Level_Model) -> (s: Sim) {
	s.lm = lm
	for c, es in lm.ents {
		for e in es do if e.class == "Lily" && e.own[0x18] == 0 do s.lilies[e.pid] = Lily_State{c, e.own[0]}
		if os.get_env("PORT_ROVER", context.temp_allocator) != "no" {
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
			if e.class == "Rock" && pr & 6 == 6 && os.get_env("PORT_SALTA_AL_EMPEZAR", context.temp_allocator) != "no" {
				o := e.own
				th := (transmute(^f32)&o[4])^
				m := s.movers[e.pid]
				m.skipping = true
				m.skip_dir = Cell{i32(math.round(math.cos(th * math.PI / 180))), i32(math.round(math.sin(th * math.PI / 180))), 0}
				m.skip_t = 0; m.skip_t0 = 0
				s.movers[e.pid] = m
				if os.get_env("PORT_SALTA_DIAG", context.temp_allocator) != "" do fmt.printfln("SALTA\t%v\t%v\t%v", c, th, m.skip_dir)
			}
		}
	}
	return
}

walk_step: int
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

ROVER_COMMIT := 3

sim_rover_tick :: proc(s: ^Sim) {
	keys := make([dynamic]u32, context.temp_allocator)
	for pid in s.rovers do append(&keys, pid)
	slice.sort(keys[:])
	for pid in keys {
		r := s.rovers[pid]
		if r.stalled do continue
		if os.get_env("PORT_ROVER_PANTALLA", context.temp_allocator) == "si" {
			if am, ok := s.movers[s.cur_active]; ok && screen_of(s.lm, am.pos) != screen_of(s.lm, r.pos) do continue
		}
		t := wrapc(s.lm, r.pos + r.dir)
		blocked := sim_static_blocks(s, t) || sim_fence_edge(s, r.pos, r.dir)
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
	if es, has := s.lm.ents[c]; has {
		for e in es {
			if e.class == "Gate" && os.get_env("PORT_GATE_SUELO", context.temp_allocator) != "no" && !gate_open(s, e) do return true
			if e.class == "Monster" && os.get_env("PORT_MONSTRUO_SUELO", context.temp_allocator) != "no" do return true
		}
	}
	if _, on := sim_rover_at(s, c); on do return true
	if _, on := sim_lily_at(s, c + Cell{0, 0, 1}); on do return true
	_, has := sim_mover_at(s, c, self)
	return has
}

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

en_fuego_dragon :: proc(s: ^Sim, t: Cell, self: u32) -> bool {
	for c, es in s.lm.ents {
		if c[2] != t[2] do continue
		for e in es {
			if e.class != "Monster" || e.own[0] & 2 == 0 do continue
			d := yaw_dir(e.yaw)
			if (t - c)[0] * d[1] != (t - c)[1] * d[0] do continue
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

sim_held_vecino :: proc(s: ^Sim, t: Cell, self: u32) -> bool {
	m, ok := s.movers[self]
	if !ok || m.class != "Guy" || m.dead do return false
	for d in ([4]Cell{{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}}) {
		g, occ := sim_mover_at(s, t + d, self)
		if !occ do continue
		gm := s.movers[g]
		if gm.class != "Guy" do continue
		if m.skills & SKILL_PROTECTION != 0 && en_fuego_dragon(s, t + d, g) do return true
		if gm.skills & SKILL_PROTECTION != 0 && en_fuego_dragon(s, t, self) do return true
	}
	return false
}

sim_fall :: proc(s: ^Sim, t: Cell, self: u32) -> (Cell, bool) {
	if sim_protected_held(s, t, self) do return t, true
	z := t[2]
	lo := s.lm.zmin - 1
	if s.lm.zmin == max(i32) && os.get_env("PORT_ZMIN_VIEJO", context.temp_allocator) == "" {
		lo = t[2]
		for c, _ in s.lm.ents do lo = min(lo, c[2])
		lo -= 1
	}
	for !sim_support(s, Cell{t[0], t[1], z - 1}, self) && z > lo do z -= 1
	if s.lm.has_annihilator && !s.lm.prevent_annihilator && z < bottom_z(s.lm) && t[2] > bottom_z(s.lm) && s.fall_cells > 0 && os.get_env("PORT_ANIQUILA_ANTES", context.temp_allocator) != "no" {
		m := s.movers[self]
		m.falling = true
		m.land = false
		s.movers[self] = m
		return Cell{t[0], t[1], max(t[2] - s.fall_cells, bottom_z(s.lm))}, true
	}
	_, sobre_movil := sim_mover_at(s, Cell{t[0], t[1], z - 1}, self)
	sin_suelo := z <= lo || (sobre_movil && !w_support(s.lm, Cell{t[0], t[1], z - 1}))
	if sin_suelo && s.lm.has_ocean && s.lm.walk_water && s.movers[self].class == "Guy" && os.get_env("PORT_AGUA_GUY", context.temp_allocator) != "no" {
		for zz := t[2]; zz >= max(z, lo + 1); zz -= 1 {
			if zz < t[2] && w_support(s.lm, Cell{t[0], t[1], zz}) do break
			ov := ocean_at(s.lm, Cell{t[0], t[1], zz})
			mar := ov >= 1 || (ov == -1 && len(s.lm.oceans) > 0 && zz == s.lm.oceans[0].oz)
			if zz < t[2] && mar {
				fondo := zz - 1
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
		if s.lm.has_ocean && s.movers[self].class != "Guy" && ocean_at(s.lm, t + Cell{0, 0, 1}) >= 1 && os.get_env("PORT_FONDO", context.temp_allocator) != "no" {
			return t, true
		}
		if s.lm.has_ocean && s.movers[self].class != "Guy" && s.movers[self].props & 2 == 0 && ocean_at(s.lm, t) >= 1 && os.get_env("PORT_HUNDE", context.temp_allocator) != "no" {
			return Cell{t[0], t[1], t[2] - 1}, true
		}
		fuera := false
		if s.lm.has_ocean && s.lm.has_annihilator && !s.lm.prevent_annihilator && len(s.lm.oceans) > 0 && os.get_env("PORT_VACIO_FUERA", context.temp_allocator) != "no" {
			fuera = ocean_at(s.lm, t) == -1 && ocean_at(s.lm, Cell{t[0], t[1], s.lm.oceans[0].oz}) == -1
		}
		if !fuera && s.lm.has_ocean && !s.lm.walk_water && (ocean_at(s.lm, t) >= 0 || os.get_env("PORT_VACIO_OCEANO", context.temp_allocator) != "vacio") {
			if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" {
				mm := s.movers[self]
				fmt.printfln("AGUAANDAR\t%s\t%d\t%d\t%v\t%s\t%x\toc=%d\tpaso=%v\torigen=%v\tsoporte=%v\toc_origen=%d\tajeno=%d", walk_level, walk_step, self, t, mm.class, mm.skills, ocean_at(s.lm, t), self == s.cur_active, mm.pos, sim_support(s, mm.pos - Cell{0, 0, 1}, self), ocean_at(s.lm, mm.pos), s.ajeno)
			}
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

bottom_z :: proc(lm: ^Level_Model) -> i32 { return lm.has_annihilator ? lm.annihilator_z : lm.gz0 + 6 }

sim_is_water :: proc(s: ^Sim, c: Cell) -> bool {
	return ocean_at(s.lm, c) >= 1 && !w_support(s.lm, c - Cell{0, 0, 1})
}

FALL_READ := 84
SKIP_COMMIT := 10
SKIP_FIRST := 19
SKIP_FIRST_ENCANTO := 24

sim_skip_frame :: proc(s: ^Sim, f: int) {
	per := int(s.lm.skip_period * 60 + 0.5)
	if per <= 0 do return
	keys := make([dynamic]u32, context.temp_allocator)
	for pid, m in s.movers do if m.skipping do append(&keys, pid)
	if orden_fijo() do slice.sort(keys[:])
	for pid in keys {
		m := s.movers[pid]
		commit := SKIP_COMMIT
		mitad := os.get_env("PORT_SALTO_MITAD", context.temp_allocator)
		if mitad == "empirico" {
			commit = int(0.45 * f64(s.lm.skip_period) * 60 + 3 + 0.5)
		} else if mitad != "no" {
			des := 1
			if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_DESFASE", context.temp_allocator)); ok do des = v
			commit = int(math.ceil(0.5 * f64(s.lm.skip_period) * 60 - 1e-4)) + des
		}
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
			fr := os.get_env("PORT_SALTO_FRACCION", context.temp_allocator)
			fraccion := fr != "" && fr != "no"
			if os.get_env("PORT_SALTO_MITAD", context.temp_allocator) != "no" && fr != "no" do fraccion = true
			if !fraccion do m.skip_t += per
			else do m.skip_t = m.skip_t0 + int(f64(m.skip_n) * f64(s.lm.skip_period) * 60 + 0.5)
		}
		s.movers[pid] = m
	}
}

screen_of :: proc(lm: ^Level_Model, c: Cell) -> [2]i32 {
	if lm.spsx <= 0 || lm.spsy <= 0 do return {}
	fx := c[0] - lm.gx0; fy := c[1] - lm.gy0
	return {(fx >= 0 ? fx : fx - lm.spsx + 1) / lm.spsx, (fy >= 0 ? fy : fy - lm.spsy + 1) / lm.spsy}
}

sim_lily_tick :: proc(s: ^Sim) {
	moved := make(map[u32]bool, context.temp_allocator)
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

LILY_COMMIT := 24

sim_command :: proc(s: ^Sim, active_in: u32, d: Cell, followers: bool) -> u32 {
	pre := make(map[u32]Mover, context.temp_allocator)
	for pid, m in s.movers do pre[pid] = m
	levanta := os.get_env("PORT_GATE_LEVANTA", context.temp_allocator) != "no"
	abiertas := make(map[u32]bool, context.temp_allocator)
	if levanta do for _, es in s.lm.ents do for e in es do if e.class == "Gate" && gate_open(s, e) do abiertas[e.pid] = true
	a := sim_command_moves(s, active_in, d, followers)
	s.cur_active = a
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
		if walked == 1 {
			for pid in pids_ordenados(s.movers) {
				m := s.movers[pid]
				p, has := pre[pid]
				if !has || p.falling || m.class != "Guy" do continue
				corta := !m.falling && p.pos[2] - m.pos[2] >= 2 && (p.pos[0] != m.pos[0] || p.pos[1] != m.pos[1]) && os.get_env("PORT_CAIDA_TARDE_ATERRIZA", context.temp_allocator) != "no"
				if !corta && (!m.falling || p.pos[2] - m.pos[2] != s.fall_cells) do continue
				dly := 0
				if m.skills & 0x41 != 0 && p.facing == d && os.get_env("PORT_CAIDA_GIRO", context.temp_allocator) != "no" do dly = 21
				cr := p.facing[0] * d[1] - p.facing[1] * d[0]
				if m.skills & 0x41 == 0 && m.skills & 0x2 != 0 && cr > 0 && os.get_env("PORT_CAIDA_IZQ", context.temp_allocator) != "no" do dly = 30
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
	for pid in pids_ordenados(s.movers) {
		m := s.movers[pid]
		p, has := pre[pid]
		if !has || m.class != "Guy" do continue
		n := wrapc(s.lm, p.pos + d)
		if n[0] == m.pos[0] && n[1] == m.pos[1] && d != {} { m.facing = d; s.movers[pid] = m }
	}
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
	if os.get_env("PORT_SIN_ENDPOINT", context.temp_allocator) == "" {
		if m, ok := s.movers[active_in]; ok && m.class == "Guy" && !m.falling && !m.dead && !m.stuck {
			t, _, eok, efail := sim_endpoint_target(s, active_in, d)
			if efail && os.get_env("PORT_SIN_FALLO", context.temp_allocator) == "" {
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
	if mode := os.get_env("PORT_DOUBLE", context.temp_allocator); mode != "no" && mode != "eje" {
		if m, ok := s.movers[active_in]; ok && m.class == "Guy" && !m.falling && !m.dead && !m.stuck {
			if hit, bdir := sim_power_at(s, active_in, PROMESST_DOUBLE); hit && (mode == "" || (mode == "mismo" && d == bdir) || (mode == "nocontra" && d != -bdir)) {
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
				if os.get_env("PORT_DOUBLE_UNO", context.temp_allocator) == "" do return active_in
			}
		}
	}
	a := sim_command_moves_inner(s, active_in, d, followers)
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
	if os.get_env("PORT_CAE_SUELO", context.temp_allocator) != "no" {
		for pid in pids_ordenados(s.movers) {
			m := s.movers[pid]
			if !m.falling || m.land || !sim_support(s, m.pos - Cell{0, 0, 1}, pid) do continue
			if q, has := sim_mover_at(s, m.pos - Cell{0, 0, 1}, pid); has && s.movers[q].falling do continue
			m.falling = false
			s.movers[pid] = m
		}
	}
	espera := false
	if am, ok := s.movers[active_in]; ok && am.falling && !am.land && am.pos[2] > bottom_z(s.lm) && os.get_env("PORT_CAE_ESPERA", context.temp_allocator) != "no" do espera = true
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
	active := active_in
	lost :: proc(s: ^Sim, m: Mover) -> bool { return m.falling || m.stuck || (s.lm.has_annihilator && m.pos[2] <= bottom_z(s.lm)) }
	if am, ok := s.movers[active]; ok && am.falling && am.pos[2] > bottom_z(s.lm) do return active
	if espera do return active
	if am, ok := s.movers[active]; !ok || lost(s, am) {
		for c in s.chars {
			if cm, ok2 := s.movers[c]; ok2 && !cm.dead && !lost(s, cm) { active = c; break }
		}
	}
	if am, ok := s.movers[active]; ok && am.stuck do return active
	if !followers { sim_step(s, active, d); return active }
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

sim_stack_above :: proc(s: ^Sim, pid: u32, out: ^[dynamic]u32) {
	c := s.movers[pid].pos
	for {
		c[2] += 1
		q, occ := sim_mover_at(s, c, pid)
		if !occ {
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

wrapc :: proc(lm: ^Level_Model, c: Cell) -> Cell {
	if !lm.wrap || lm.gnx <= 0 || lm.gny <= 0 do return c
	r := c
	r[0] = lm.gx0 + ((c[0] - lm.gx0) % lm.gnx + lm.gnx) % lm.gnx
	r[1] = lm.gy0 + ((c[1] - lm.gy0) % lm.gny + lm.gny) % lm.gny
	return r
}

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

sim_step :: proc(s: ^Sim, active: u32, d: Cell) {
	before := s.movers[active].pos
	am, ok0 := s.movers[active]
	if !ok0 do return
	if am.skills & SKILL_CHARM == 0 || am.dead || am.falling {
		sim_step_inner(s, active, d)
		if mm, ok := s.movers[active]; ok && mm.pos != before do sim_goblin_kills(s, active)
		return
	}
	group := make([dynamic]u32, context.temp_allocator)
	for pid in pids_ordenados(s.movers) {
		m := s.movers[pid]
		if pid == active || m.dead || m.falling do continue
		if m.class != "Rock" && m.class != "Guy" do continue
		dz := m.pos[2] - before[2]
		if dz < -1 || dz > 2 do continue
		dxy := wrap_delta(s.lm, m.pos, before)
		if abs(dxy[0]) <= 2 && abs(dxy[1]) <= 2 do append(&group, pid)
	}
	pila := os.get_env("PORT_ENCANTO_PILA", context.temp_allocator) != "no"
	saved := make(map[u32]Mover, context.temp_allocator)
	if pila { for q, m in s.movers do saved[q] = m } else { for q in group do saved[q] = s.movers[q] }
	append(&group, active)
	for i in 0 ..< len(group) do for j in i + 1 ..< len(group) {
		pi, pj := wrap_delta(s.lm, s.movers[group[i]].pos, before), wrap_delta(s.lm, s.movers[group[j]].pos, before)
		ki, kj := pi[0] * d[0] + pi[1] * d[1], pj[0] * d[0] + pj[1] * d[1]
		if kj > ki || (pila && kj == ki && s.movers[group[j]].pos[2] < s.movers[group[i]].pos[2]) do group[i], group[j] = group[j], group[i]
	}
	in_group :: proc(g: []u32, q: u32) -> bool { for x in g do if x == q do return true; return false }
	todo := os.get_env("PORT_GRUPO_TODO", context.temp_allocator)
	blocked_member := false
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
		sunk := s.lm.has_ocean && ocean_at(s.lm, m.pos + Cell{0, 0, 1}) >= 1
		moved := false
		if !sim_static_blocks(s, t) && !sim_fence_edge(s, m.pos, d) {
			if _, occ := sim_mover_at(s, t, q); !occ {
				s.ajeno = 1
				fr, ok2 := sim_fall(s, t, q)
				s.ajeno = 0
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
	if !ok || mm.pos == before || (pila && !own_moved && os.get_env("PORT_ENCANTO_PILA", context.temp_allocator) != "montado") {
		for q, m in saved do s.movers[q] = m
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
	if m.skills & SKILL_TELEPORT != 0 {
		c, prevc := t, p
		dd := d
		espejo := os.get_env("PORT_TELE_ESPEJO", context.temp_allocator) != "no"
		for _ in 0 ..< 32 {
			if c in s.lm.walls || sim_fence_edge(s, prevc, dd) do break
			if q, occ := sim_mover_at(s, c, active); occ {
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
	chain := make([dynamic]u32, context.temp_allocator)
	c := t
	for {
		other, occ := sim_mover_at(s, c, active)
		if !occ do break
		append(&chain, other)
		c = wrapc(s.lm, c + d)
		if c == t do break
	}
	fila_gemas := os.get_env("PORT_GEMA_FILA", context.temp_allocator) != "no"
	if len(chain) >= 1 && (len(chain) == 1 || fila_gemas) && s.movers[chain[0]].class == "Gem" && m.skills & SKILL_TAKE_GEMS != 0 {
		delete_key(&s.movers, chain[0])
		clear(&chain)
	} else if len(chain) == 1 && s.movers[chain[0]].class == "Gem" && os.get_env("PORT_GEMA_PISABLE", context.temp_allocator) != "" {
		clear(&chain)
	}
	if len(chain) > 0 && m.skills & SKILL_TELEPORT != 0 {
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
			if om.class == "Rock" && om.props & 2 != 0 && sim_is_water(s, om.pos) {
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
	if os.get_env("PORT_AGUA_CAIDA", context.temp_allocator) != "no" && s.lm.has_ocean && !s.lm.walk_water && !s.entra_agua && (!s.movers[active].falling || s.movers[active].land) {
		bottom := s.movers[active].land ? s.movers[active].land_z : ft[2]
		if bottom < t[2] do for z := (os.get_env("PORT_AGUA_NIVEL", context.temp_allocator) == "no" ? t[2] - 1 : t[2]); z >= bottom; z -= 1 {
			if z == bottom && !s.movers[active].falling && os.get_env("PORT_AGUA_VADO", context.temp_allocator) != "no" do continue
			if ocean_at(s.lm, Cell{t[0], t[1], z}) >= 1 {
				if os.get_env("PORT_CAE_DIAG", context.temp_allocator) != "" do fmt.printfln("AGUACAIDA\t%s\t%d\t%v\t%v\tfondo=%d\tz=%d\t%x\toc_t=%d\toc_fondo=%d\tcae=%v", walk_level, walk_step, p, t, bottom, z, m.skills, ocean_at(s.lm, t), ocean_at(s.lm, Cell{t[0], t[1], bottom}), s.movers[active].falling)
				if am := s.movers[active]; am.land { am.land = false; am.falling = false; s.movers[active] = am }
				por_que(s, t, "agua")
				return
			}
		}
	}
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
	if pulled && m.skills & SKILL_PULL != 0 && len(chain) == 0 && !frozen_at(s, wrapc(s.lm, p - d)) {
		bm := s.movers[behind]
		bm.pos = p
		if fr, ok2 := sim_fall(s, p, behind); ok2 { bm.pos = fr; copia_caida(&bm, s.movers[behind]) }
		s.movers[behind] = bm
	}
}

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
		if f[3] == "0" {
			if f[5] == "3" do steps[st].exits = true
			if len(f) > 7 { v, _ := strconv.parse_u64(f[7], 16); steps[st].status = u32(v) }
			if len(f) > 12 && st == 0 { v, _ := strconv.parse_u64(f[12]); if v != 0 do orig_active[strings.clone(lv)] = u32(v) }
			continue
		}
		pid, _ := strconv.parse_u64(f[3])
		steps[st].moved[u32(pid)] = parse_vec(f[5])
	}
	ok_steps, n_steps, ok_lv, n_lv: [2]int
	exits, after_exit := 0, 0
	exit_ok, exit_miss, exit_fp := 0, 0, 0
	for lv in order {
		d, found := files[lv]
		if !found do continue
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
		if col := os.get_env("PORT_COLUMNA", context.temp_allocator); col != "" {
			parts := strings.split(col, ",", context.temp_allocator)
			if len(parts) == 2 && parts[0] == lv {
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
			bx0, by0, bx1, by1 := i32(max(i32)), i32(max(i32)), i32(min(i32)), i32(min(i32))
			for c in lm.walls {bx0 = min(bx0, c[0]); by0 = min(by0, c[1]); bx1 = max(bx1, c[0]); by1 = max(by1, c[1])}
			for c in lm.ents {bx0 = min(bx0, c[0]); by0 = min(by0, c[1]); bx1 = max(bx1, c[0]); by1 = max(by1, c[1])}
			fmt.printfln("CAJA\t%s\t%d\t%d\t%d\t%d", lv, bx0, by0, bx1, by1)
		}
		if os.get_env("PORT_LIMITES", context.temp_allocator) != "" do fmt.printfln("LIMITES\t%s\t%d\t%d\t%v\tagua=%v\tandar_agua=%v\tprevent=%v\tgrid=%d,%d,%d,%d\tsps=%d,%d\tlily=%v\tskip=%v\trover=%v\tcaida=%v", lv, lm.gz0, lm.zmin, lm.has_annihilator, lm.has_ocean, lm.walk_water, lm.prevent_annihilator, lm.gx0, lm.gy0, lm.gnx, lm.gny, lm.spsx, lm.spsy, lm.lily_period, lm.skip_period, lm.rover_period, lm.falling_rate)
		sim := sim_make(&lm)
		sim.fall_cells = 11
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_COMMIT", context.temp_allocator)); ok do SKIP_COMMIT = v
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_PRIMERO", context.temp_allocator)); ok do SKIP_FIRST = v
		if v, ok := strconv.parse_int(os.get_env("PORT_SALTO_PRIMERO_ENCANTO", context.temp_allocator)); ok do SKIP_FIRST_ENCANTO = v
		if v, ok := strconv.parse_int(os.get_env("PORT_CAIDA_1", context.temp_allocator)); ok do sim.fall_cells = i32(v)
		sim.fall_more = 15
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
				if pid not_in init do continue
				if m.class == "Gem" do continue
				want := init[pid]
				exp_f, moved := st.moved[pid]
				if moved {
					if abs(f32(m.pos[0]) - exp_f[0]) > 0.01 || abs(f32(m.pos[1]) - exp_f[1]) > 0.01 || abs(f32(m.pos[2]) - exp_f[2]) > 0.01 do good = false
				} else if m.pos != want do good = false
			}
			for pid in pids_ordenados(sim.lilies) {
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
					if pid == cur_active { m.dead = st.status & 1 != 0; m.falling = st.status & 2 != 0 }
					else if m.falling && m.pos[2] >= prev[pid][2] do m.falling = false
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
		if flags & 0x2000000 != 0 && flags & 0x4000000 == 0 do continue
		if flags & 0x20000000 != 0 do continue
		pid := le32(d, p)
		fo := le32(buf, 0x360)
		if fo == 0 do fo = pid
		x := i32(math.floor(f32_at(buf, 0) + 0.5))
		y := i32(math.floor(f32_at(buf, 4) + 0.5))
		append(&raws, Raw{pid, fo, i64(i32(le32(buf, 0x35c))), x, y, flags & 0x1000000 != 0, le32(buf, 0x340) & 0x80 != 0})
	}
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
	sin_tras := os.get_env("PORT_ORDEN_SIN", context.temp_allocator) == "nuevo"
	for &it in sel do if it.order == -1 do it.order = i64(it.x) + (squares_y - 1 - i64(it.y)) * 100 + (sin_tras ? i64(1) << 40 : 0)
	if os.get_env("PORT_ORDEN_GEMAS", context.temp_allocator) == "si" do for &it in sel do if it.gems do it.order += i64(1) << 50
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

runtime_squares_y: map[string]i64
char_list_sy: i64 = -1

load_runtime_squares :: proc(praw: []u8) {
	for line in strings.split_lines(string(praw)) {
		if !strings.has_prefix(line, "@datos\t") do continue
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) < 5 || f[3] != "Settings" || len(f[4]) < 32 do continue
		v, ok := strconv.parse_u64(f[4][16:32], 16)
		if !ok do continue
		le: u64 = 0
		for k in 0 ..< 8 do le |= ((v >> (u64(7 - k) * 8)) & 0xff) << (u64(k) * 8)
		runtime_squares_y[strings.clone(f[1])] = i64(le)
	}
}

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
