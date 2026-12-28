// `.all_paint_data` (informe 56; espejo exacto de tools/paint_read.py).
//
//   +0x00 "allp"  +0x04 u32 version=6  +0x08 u32 A (filas)  +0x0C u32 B (sets)
//         B x { u32 clave; u32 count; u32 rgba8[count] }
//         A x { u32 id; u32 set }   hasta EOF exacto
//
// Invariantes: set < B, todo set referenciado, id unico, sets en orden de primer uso.
package port

Paint_Info :: struct {
	ok:      bool,
	a, b:    int,
	values:  int,
	stable:  bool, // misma clave => mismo count (medido, no exigido)
}

paint_info :: proc(d: []u8, alloc := context.temp_allocator) -> (p: Paint_Info) {
	if len(d) < 16 || string(d[:4]) != "allp" || le32(d, 4) != 6 do return
	A := int(le32(d, 8)); B := int(le32(d, 12))
	p.a, p.b = A, B
	keys := make(map[u32]u32, alloc)
	defer delete(keys)
	p.stable = B > 0
	o := 16
	for _ in 0 ..< B {
		if o + 8 > len(d) do return
		k := le32(d, o); n := le32(d, o + 4)
		if prev, seen := keys[k]; seen && prev != n do p.stable = false
		keys[k] = n
		p.values += int(n)
		o += 8 + 4 * int(n)
	}
	if o + 8 * A != len(d) do return

	seen_set := make([]bool, B, alloc)
	defer delete(seen_set, alloc)
	ids := make(map[u32]bool, alloc)
	defer delete(ids)
	next := 0
	for i in 0 ..< A {
		id := le32(d, o + 8*i); s := int(le32(d, o + 8*i + 4))
		if s >= B do return
		if id in ids do return
		ids[id] = true
		if !seen_set[s] {
			if s != next do return // orden de primer uso
			seen_set[s] = true
			next += 1
		}
	}
	if next != B do return // set sin referenciar
	p.ok = true
	return
}
