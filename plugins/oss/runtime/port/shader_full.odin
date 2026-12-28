// .shader completo (informe 64; espejo de tools/shader_read.py).
//
// Orden del deserializador del juego (FUN_1401a9720), nombres por la reflexion (Shader_Parse_Data).
// Cadenas = {u16 len, chars}; little-endian, sin alineacion:
//   u8, u32, u8 component_mask, u32 shader_hash, u8 stage_count, 44 B Pipeline_States
//   s16 n parameters x {48 B Data, 16 B values, 7 cadenas}
//   6 B counts; counts[0] x cadena (texturas por defecto); counts[5] x u32 (samplers)
//   s16 n x {u32, 56 B} resource_map;  s16 n x 12 B constants;  u32 n + n B valores por defecto
//   s16 n x {u32, u16} map;  6 B compute_thread_group_dims;  0x16338 B Shader_Signature_Desc
//   s16 n x {u32 id, s16 line, cadena} assert_infos
//   4 x u64 tamanos + 4 blobs de etapa (VS, PS, CS, -);  u64 + root signature;  EOF exacto
package port

SHADER_DESC :: 0x16338

Shader_Full :: struct {
	ok:            bool,
	stage_count:   int,
	params, named: int,
	textures:      int,
	samplers:      int,
	resource_map:  int,
	constants:     int,
	cb_bytes:      int,
	asserts:       int,
	prefix:        int, // bytes hasta el fin del desc
	blobs:         int,
	blobs_dxbc:    int,
	blob_bytes:    int,
	slot:          [4]int,
	kind_ok:       int, // blob de ranura 0/1/2 con tipo DXIL VS/PS/CS
	root, root_dxbc, root_bytes: int,
	// trozos para el renderer (C5): vistas dentro del fichero
	pstates:  []u8,    // Pipeline_States, 44 B
	stages:   [4][]u8, // VS, PS, CS, (vacia)
	root_sig: []u8,    // DXBC con RTS0
}

Rd :: struct {
	b:    []u8,
	o:    int,
	bad:  bool,
	strs: ^[dynamic]int, // opcional: offset de cada cadena leida (lo usa el arnes, C1)
}

rd_take :: proc(r: ^Rd, n: int) -> []u8 {
	if r.bad || n < 0 || r.o + n > len(r.b) { r.bad = true; return nil }
	s := r.b[r.o:r.o + n]
	r.o += n
	return s
}
rd_u8  :: proc(r: ^Rd) -> int { s := rd_take(r, 1); return r.bad ? 0 : int(s[0]) }
rd_u16 :: proc(r: ^Rd) -> int { s := rd_take(r, 2); return r.bad ? 0 : int(le16(s, 0)) }
rd_s16 :: proc(r: ^Rd) -> int { s := rd_take(r, 2); return r.bad ? 0 : int(i16(le16(s, 0))) }
rd_u32 :: proc(r: ^Rd) -> int { s := rd_take(r, 4); return r.bad ? 0 : int(le32(s, 0)) }
rd_u64 :: proc(r: ^Rd) -> int {
	s := rd_take(r, 8)
	if r.bad do return 0
	v := le64(s, 0)
	if v > u64(max(int)) { r.bad = true; return 0 }
	return int(v)
}
rd_str :: proc(r: ^Rd, len32 := false) -> []u8 {
	if r.strs != nil && !r.bad do append(r.strs, r.o)
	n := len32 ? rd_u32(r) : rd_u16(r)
	return rd_take(r, n)
}

dxil_kind :: proc(blob: []u8) -> int {
	if len(blob) < 32 do return -1
	n := int(le32(blob, 28))
	for k in 0 ..< n {
		if 32 + 4*k + 4 > len(blob) do return -1
		q := int(le32(blob, 32 + 4*k))
		if q + 12 > len(blob) do return -1
		if string(blob[q:q+4]) == "DXIL" do return int(le32(blob, q + 8) >> 16)
	}
	return -1
}

// control: "" | "control-str" (cadenas con u32) | "control-desc" (desc + 8 B)
shader_full :: proc(b: []u8, control := "", strs: ^[dynamic]int = nil) -> (s: Shader_Full) {
	r := Rd{b = b, strs = strs}
	l32 := control == "control-str"
	desc := SHADER_DESC + (control == "control-desc" ? 8 : 0)
	rd_u8(&r); rd_u32(&r); rd_u8(&r); rd_u32(&r)
	s.stage_count = rd_u8(&r)
	s.pstates = rd_take(&r, 44)
	n := rd_s16(&r)
	if n < 0 do return
	for _ in 0 ..< n {
		if r.bad do return
		rd_take(&r, 48); rd_take(&r, 16)
		for k in 0 ..< 7 {
			x := rd_str(&r, l32)
			if k == 1 && len(x) > 0 do s.named += 1
		}
		s.params += 1
	}
	counts := rd_take(&r, 6)
	if r.bad do return
	for _ in 0 ..< int(counts[0]) { rd_str(&r, l32); s.textures += 1 }
	for _ in 0 ..< int(counts[5]) { rd_u32(&r); s.samplers += 1 }
	n = rd_s16(&r)
	for _ in 0 ..< max(n, 0) { if r.bad do return; rd_u32(&r); rd_take(&r, 56); s.resource_map += 1 }
	n = rd_s16(&r)
	for _ in 0 ..< max(n, 0) { if r.bad do return; rd_take(&r, 12); s.constants += 1 }
	cb := rd_u32(&r); rd_take(&r, cb); s.cb_bytes = cb
	n = rd_s16(&r)
	for _ in 0 ..< max(n, 0) { if r.bad do return; rd_u32(&r); rd_u16(&r) }
	rd_take(&r, 6)
	rd_take(&r, desc)
	s.prefix = r.o
	n = rd_s16(&r)
	for _ in 0 ..< max(n, 0) { if r.bad do return; rd_u32(&r); rd_s16(&r); rd_str(&r, l32); s.asserts += 1 }
	sizes: [4]int
	for k in 0 ..< 4 do sizes[k] = rd_u64(&r)
	for k in 0 ..< 4 {
		x := rd_take(&r, sizes[k])
		if r.bad do return
		if len(x) == 0 do continue
		s.stages[k] = x
		s.blobs += 1; s.slot[k] += 1; s.blob_bytes += len(x)
		if string(x[:4]) == "DXBC" do s.blobs_dxbc += 1
		want := [3]int{1, 0, 5}
		if k < 3 && dxil_kind(x) == want[k] do s.kind_ok += 1
	}
	rs := rd_take(&r, rd_u64(&r))
	if r.bad do return
	if len(rs) > 0 {
		s.root_sig = rs
		s.root = 1; s.root_bytes = len(rs)
		if len(rs) >= 4 && string(rs[:4]) == "DXBC" do s.root_dxbc = 1
	}
	s.ok = r.o == len(b) && n >= 0
	return
}
