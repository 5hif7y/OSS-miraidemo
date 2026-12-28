// `.anim` (informe 56; espejo exacto de tools/anim_read.py).
//
//   Cabecera con nombres (informe 63):
//   +0x00 "Anim"  +0x04 u16 ver=12  +0x06 u32 frame_rate (30 o 15)  +0x0A u32 huesos (n)
//   +0x0E u32 num_samples  +0x12 u32 first_frame_size (B)  +0x16 u32 additional_frame_size (A)
//   +0x1A model_matrix: 3 filas x 4 f32 (48 B), 3x3 = rotacion con escala uniforme
//         jerarquia n x u16 (padre, 0xFFFF = raiz), relleno a 4
//         huesos    n x 44 B: u32 flags<64, u32 of, u32 oa, vec3 max_pos, vec3 min_pos,
//                   f32 max_scale, f32 min_scale  (max >= min por eje, finitos)
//         nombres   n x {u8 len, chars, NUL}, relleno a 4
//         claves    B + A*(frames-1) bytes hasta EOF exacto
package port

import "core:math"

Anim_Info :: struct {
	ok:         bool,
	n:          int,
	frames:     int,
	body:       int,
	rate:       u32,
	scale:      f32, // m[0][0]
	mat_ok:     bool, // 3x3 ortogonal y de norma uniforme (tolerancia 1e-3 relativa, f64)
	mat_scale:  f64,
	one_root:   bool,
	topo:       bool,
	constant:   int, // huesos con of >= A
	null_range: int, // huesos con max_pos == min_pos
}

lef32 :: proc(b: []u8, o: int) -> f32 {
	return transmute(f32)le32(b, o)
}

align4 :: proc(o: int) -> int {
	return o + (4 - o % 4) % 4
}

zeros :: proc(b: []u8) -> bool {
	for x in b do if x != 0 do return false
	return true
}

// Espejo de matrix_scale de anim_read.py.
matrix_scale :: proc(d: []u8, at: int) -> (s: f64, ok: bool) {
	r: [3][3]f64
	for i in 0 ..< 3 do for j in 0 ..< 3 do r[i][j] = f64(lef32(d, at + 4*(4*i + j)))
	n2: [3]f64
	for i in 0 ..< 3 do n2[i] = r[i][0]*r[i][0] + r[i][1]*r[i][1] + r[i][2]*r[i][2]
	lo := min(n2[0], n2[1], n2[2]); hi := max(n2[0], n2[1], n2[2])
	if lo <= 0 || math.is_nan(hi) || math.is_inf(hi) do return
	t := 1e-3 * hi
	if hi - lo > t do return
	pairs := [3][2]int{{0, 1}, {0, 2}, {1, 2}}
	for pr in pairs {
		a, b := r[pr[0]], r[pr[1]]
		if abs(a[0]*b[0] + a[1]*b[1] + a[2]*b[2]) > t do return
	}
	return math.sqrt(n2[0]), true
}

anim_info :: proc(d: []u8, mat_at := 0x1A) -> (a: Anim_Info) {
	if len(d) < 0x4A || string(d[:4]) != "Anim" do return
	ver := le16(d, 4); a.rate = le32(d, 6)
	nb := le32(d, 0x0A)
	if ver != 12 || (a.rate != 15 && a.rate != 30) || nb > 0xFFFF do return
	n := int(nb)
	a.mat_scale, a.mat_ok = matrix_scale(d, mat_at)
	frames := int(le32(d, 0x0E)); B := int(le32(d, 0x12)); A := int(le32(d, 0x16))
	if frames < 1 do return
	a.scale = lef32(d, mat_at)
	a.n, a.frames = n, frames

	o := 30 + 44
	if o + 2*n > len(d) do return
	roots := 0
	a.topo = true
	for i in 0 ..< n {
		p := le16(d, o + 2*i)
		if p == 0xFFFF { roots += 1 } else if int(p) >= i { a.topo = false }
	}
	a.one_root = roots == 1
	o += 2 * n
	p := align4(o)
	if p > len(d) || !zeros(d[o:p]) do return
	o = p

	if o + 44*n > len(d) do return
	for _ in 0 ..< n {
		flags := le32(d, o); of := int(le32(d, o + 4))
		f: [8]f32
		for k in 0 ..< 8 {
			f[k] = lef32(d, o + 12 + 4*k)
			if math.is_nan(f[k]) || math.is_inf(f[k]) do return
		}
		if flags >= 64 do return
		if !(f[0] >= f[3] && f[1] >= f[4] && f[2] >= f[5] && f[6] >= f[7]) do return
		if of >= A do a.constant += 1
		if f[0] == f[3] && f[1] == f[4] && f[2] == f[5] do a.null_range += 1
		o += 44
	}
	for _ in 0 ..< n {
		if o >= len(d) do return
		ln := int(d[o])
		if o + 1 + ln >= len(d) || d[o + 1 + ln] != 0 do return
		o += ln + 2
	}
	p = align4(o)
	if p > len(d) || !zeros(d[o:p]) do return
	o = p
	a.body = B + A * (frames - 1)
	a.ok = o + a.body == len(d)
	return
}
