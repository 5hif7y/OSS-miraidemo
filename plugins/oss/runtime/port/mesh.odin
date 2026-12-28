// Payload de .compressed_mesh (informes 53 y 54; RETRACTA la cabecera de 16 B del 49 y la
// busqueda de indices por racha, que contaba 13,28 M triangulos en vez de 6,59 M).
//
//   +0  u32 3 · +4 u32 V · +8 u32 checksum · +12 u8 x 4 flags (byte +14 != 0: skin)
//   +16 AABB 6 x f32 · +40 3 x u32 · +52 u32 G (grupos)
//   +56 posicion V x s (s = 12, o 20 con skin) · atributo V x 20 · color V x 4
//   R = 56 + (s+24)V : G x {u32 g, u32 count, u32 first}, first acumulado
//   R+12G : u32 w*T, u32 2*w*T   (T = suma de count, w = anchura de indice)
//   R+12G+8 : u16 formato (0 = U16, 1 = U32) · R+12G+10 : T indices < V
package port

Mesh_Info :: struct {
	vcount:      u32,
	groups:      u32,
	skinned:     bool,
	payload:     int,
	region_at:   int,
	index_at:    int, // -1 si alguna invariante falla
	index_count: int,
	index_width: int,
	ok:          bool,
}

// Lee la malla con las invariantes del validador Python (tools/mesh_region.py): cadena de
// grupos, tamano w*T, formato coherente y todos los indices < V. Si alguna falla, index_at = -1.
mesh_info :: proc(blob: []u8) -> (m: Mesh_Info, ok: bool) {
	if len(blob) < 56 do return {}, false
	m.vcount  = le32(blob, 4)
	m.groups  = le32(blob, 52)
	m.skinned = blob[14] != 0
	m.payload = len(blob)
	m.index_at = -1
	s := m.skinned ? 20 : 12
	R := 56 + (s + 24) * int(m.vcount)
	m.region_at = R
	G := int(m.groups)
	if R + 12*G + 10 > m.payload do return m, true

	T := 0
	for g := 0; g < G; g += 1 {
		at := R + 12*g
		if int(le32(blob, at)) != g || int(le32(blob, at + 8)) != T do return m, true
		T += int(le32(blob, at + 4))
	}
	fmt_ := le16(blob, R + 12*G + 8)
	w := fmt_ == 0 ? 2 : fmt_ == 1 ? 4 : 0
	if w == 0 || int(le32(blob, R + 12*G)) != w*T || int(le32(blob, R + 12*G + 4)) != 2*w*T do return m, true
	I := R + 12*G + 10
	if I + w*T > m.payload do return m, true
	for k := 0; k < T; k += 1 {
		v := w == 2 ? u32(le16(blob, I + 2*k)) : le32(blob, I + 4*k)
		if v >= m.vcount do return m, true
	}
	m.index_at = I
	m.index_count = T
	m.index_width = w
	m.ok = true
	return m, true
}

// ------------------------------------------------------------------ hasta EOF (informe 62)
// Tras los vertices: 3 regiones (LOD0..LOD2) con la forma de arriba, cuyos 2T indices son
// T de frente + las mismas T con el sentido invertido; luego G nombres {u16 len, chars};
// con skin, u32 n + n x {u16 len, chars, 64 B (matriz 4x4)}. Consumo exacto hasta EOF.
Mesh_Full :: struct {
	ok:    bool,
	tris:  [3]int,
	names: int,
	bones: int,
}

mesh_region_at :: proc(b: []u8, o, G: int, V: u32) -> (next, T: int, ok: bool) {
	if o + 12*G + 10 > len(b) do return
	first := 0
	for g in 0 ..< G {
		if int(le32(b, o + 12*g)) != g || int(le32(b, o + 12*g + 8)) != first do return
		first += int(le32(b, o + 12*g + 4))
	}
	T = first
	p := o + 12*G
	f := le16(b, p + 8)
	w := f == 0 ? 2 : f == 1 ? 4 : 0
	if w == 0 || int(le32(b, p)) != w*T || int(le32(b, p + 4)) != 2*w*T || T % 3 != 0 do return
	I := p + 10
	if I + 2*w*T > len(b) do return
	at :: proc(b: []u8, I, w, k: int) -> u32 { return w == 2 ? u32(le16(b, I + 2*k)) : le32(b, I + 4*k) }
	for k in 0 ..< 2*T do if at(b, I, w, k) >= V do return
	for k in 0 ..< T/3 {
		f0, f1, f2 := at(b, I, w, 3*k), at(b, I, w, 3*k+1), at(b, I, w, 3*k+2)
		r0, r1, r2 := at(b, I, w, T+3*k), at(b, I, w, T+3*k+1), at(b, I, w, T+3*k+2)
		if r0 != f0 || r1 != f2 || r2 != f1 do return
	}
	return I + 2*w*T, T, true
}

mesh_name_at :: proc(b: []u8, o: int) -> (next: int, ok: bool) {
	if o + 2 > len(b) do return
	n := int(le16(b, o))
	if n == 0 || o + 2 + n > len(b) do return
	for c in b[o+2:o+2+n] do if c < 32 || c > 126 do return
	return o + 2 + n, true
}

mesh_full :: proc(b: []u8) -> (m: Mesh_Full) {
	if len(b) < 56 do return
	V := le32(b, 4)
	G := int(le32(b, 52))
	skin := b[14] != 0
	o := 56 + ((skin ? 20 : 12) + 24) * int(V)
	for k in 0 ..< 3 {
		next, T, ok := mesh_region_at(b, o, G, V)
		if !ok do return
		m.tris[k] = T / 3
		o = next
	}
	for _ in 0 ..< G {
		next, ok := mesh_name_at(b, o)
		if !ok do return
		o = next
	}
	m.names = G
	if skin {
		if o + 4 > len(b) do return
		n := int(le32(b, o))
		o += 4
		for _ in 0 ..< n {
			next, ok := mesh_name_at(b, o)
			if !ok do return
			o = next + 64
		}
		m.bones = n
	}
	m.ok = o == len(b)
	return
}
