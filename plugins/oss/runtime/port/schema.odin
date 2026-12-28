// Esquema normalizado de las entidades (esquema.tsv, generado por la prueba esquema_volcar desde el .exe): las hojas de
// cada tipo con su tipo, tamano y offset, y los valores por defecto de cada clase campo por campo. Con el, ni la lectura
// de los .entities ni los defectos de clase necesitan el .exe.
package port

import "core:strconv"
import "core:strings"

schema_load :: proc(text: string) -> (t: Type_Table, defs: map[string]Class_Default, ok: bool) {
	t.leaf_cache = make(map[string][]Leaf)
	lists := make(map[string][dynamic]Leaf, allocator = context.temp_allocator)
	own_len := make(map[string]int, allocator = context.temp_allocator)
	int_of :: proc(s: string) -> int { v, _ := strconv.parse_int(s); return v }
	lines := strings.split_lines(text, context.temp_allocator)
	// hojas y tamanos primero; los valores despues, que buscan sus hojas
	for line in lines {
		f := strings.split(line, "\t", context.temp_allocator)
		switch {
		case len(f) == 9 && f[0] == "L":
			key := f[1] == "Undoable_Entity_Data" ? f[1] : strings.concatenate({"class:", f[1]}, context.temp_allocator)
			list := lists[key]
			append(&list, Leaf{ name = strings.clone(f[2]), tag = int_of(f[3]), size = int_of(f[4]), off = int_of(f[5]),
				elem_tag = int_of(f[6]), elem_size = int_of(f[7]), count = int_of(f[8]) })
			lists[key] = list
		case len(f) == 3 && f[0] == "S":
			own_len[f[1]] = int_of(f[2])
		}
	}
	for k, v in lists do t.leaf_cache[strings.clone(k)] = v[:]
	for class, n in own_len {
		cd: Class_Default
		cd.own = make([]u8, n)
		defs[strings.clone(class)] = cd
	}
	for line in lines {
		f := strings.split(line, "\t", context.temp_allocator)
		if len(f) != 5 || (f[0] != "D" && f[0] != "R") do continue
		cd, has := &defs[f[1]]
		if !has do return
		buf: []u8 = f[2] == "undo" ? cd.undo[:] : cd.own
		base := f[2] == "undo" ? 0 : 0x330
		if f[0] == "R" {
			o := int_of(f[3])
			v, _ := strconv.parse_uint(f[4], 16)
			if o < 0 || o >= len(buf) do return
			buf[o] = u8(v)
			continue
		}
		key := f[2] == "undo" ? "Undoable_Entity_Data" : strings.concatenate({"class:", f[1]}, context.temp_allocator)
		leaf: Leaf
		found := false
		for l in t.leaf_cache[key] do if l.name == f[3] { leaf, found = l, true; break }
		o := leaf.off - base
		if !found || o < 0 || o + leaf.size > len(buf) do return
		bits: u64
		switch {
		case leaf.tag == T_FLOAT && leaf.size == 4:
			v, _ := strconv.parse_f32(f[4])
			bits = u64(transmute(u32)v)
		case leaf.tag == T_FLOAT && leaf.size == 8:
			v, _ := strconv.parse_f64(f[4])
			bits = transmute(u64)v
		case:
			bits, _ = strconv.parse_u64(f[4])
		}
		for k in 0 ..< leaf.size do buf[o + k] = u8(bits >> (8 * uint(k)))
	}
	return t, defs, true
}
