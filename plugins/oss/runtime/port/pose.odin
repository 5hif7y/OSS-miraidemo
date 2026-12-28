package port

import "core:math/linalg"

Pose :: struct {
	names: []string,
	world: []matrix[4, 4]f32,
}

anim_pose :: proc(d: []u8, k: int, alloc := context.temp_allocator) -> (p: Pose, ok: bool) {
	if len(d) < 0x4A || string(d[0:4]) != "Anim" do return
	n := int(le32(d, 0x0A))
	frames := int(le32(d, 0x0E))
	B := int(le32(d, 0x12))
	A := int(le32(d, 0x16))
	if n <= 0 || frames < 1 do return
	k := clamp(k, 0, frames - 1)
	par := 0x4A
	bo := align4(par + 2*n)
	o := bo + 44*n
	p.names = make([]string, n, alloc)
	for i in 0 ..< n {
		if o >= len(d) do return
		ln := int(d[o])
		if o + 1 + ln >= len(d) do return
		p.names[i] = string(d[o+1:o+1+ln])
		o += ln + 2
	}
	base := align4(o)
	if base + B + A*(frames-1) != len(d) do return
	p.world = make([]matrix[4, 4]f32, n, alloc)
	for i in 0 ..< n {
		h := bo + 44*i
		flags := le32(d, h)
		of := int(le32(d, h+4))
		oa := int(le32(d, h+8))
		mx := [3]f32{lef32(d, h+12), lef32(d, h+16), lef32(d, h+20)}
		mn := [3]f32{lef32(d, h+24), lef32(d, h+28), lef32(d, h+32)}
		smx, smn := lef32(d, h+36), lef32(d, h+40)
		t, r, s := -1, -1, -1
		if of < B {
			first := base + of
			if k == 0 {
				if flags & 1 == 0 do t = first
				q := first + (flags & 1 != 0 ? 0 : 6)
				if flags & 0x12 != 0x12 do r = q
				if flags & 0x24 != 0x24 do s = q + (r >= 0 ? 8 : 0)
			} else {
				cur := base + B + A*(k-1) + oa
				if flags & 1 == 0 {t = cur; cur += 6; first += 6}
				if flags & 2 == 0 {r = cur; cur += 8} else if flags & 0x12 != 0x12 {r = first}
				if flags & 0x12 != 0x12 do first += 8
				if flags & 4 == 0 {s = cur} else if flags & 0x24 != 0x24 {s = first}
			}
		}
		lerp :: proc(u: u16, hi, lo: f32) -> f32 {f := f32(u) / 65535; return f*hi + (1-f)*lo}
		T: [3]f32
		if t >= 0 {
			for j in 0 ..< 3 do T[j] = lerp(le16(d, t+2*j), mx[j], mn[j])
		} else if flags & 9 != 9 {
			T = mn
		}
		q := [4]f32{0, 0, 0, 1}
		if r >= 0 do for j in 0 ..< 4 do q[j] = f32(i16(le16(d, r+2*j))) / 32767
		S := matrix[3, 3]f32{1, 0, 0, 0, 1, 0, 0, 0, 1}
		if s >= 0 do for j in 0 ..< 9 do S[j/3, j%3] = lerp(le16(d, s+2*j), smx, smn)
		x, y, z, w := q[0], q[1], q[2], q[3]
		R := matrix[3, 3]f32{
			1 - 2*(y*y+z*z), 2*(x*y-z*w), 2*(x*z+y*w),
			2*(x*y+z*w), 1 - 2*(x*x+z*z), 2*(y*z-x*w),
			2*(x*z-y*w), 2*(y*z+x*w), 1 - 2*(x*x+y*y),
		}
		M := S * R
		L := matrix[4, 4]f32{
			M[0, 0], M[0, 1], M[0, 2], T[0],
			M[1, 0], M[1, 1], M[1, 2], T[1],
			M[2, 0], M[2, 1], M[2, 2], T[2],
			0, 0, 0, 1,
		}
		pi := int(le16(d, par + 2*i))
		if pi == 0xFFFF || pi >= i {p.world[i] = L} else {p.world[i] = p.world[pi] * L}
	}
	return p, true
}

skin_matrices :: proc(b: []u8, o: int, pose: Pose, alloc := context.temp_allocator) -> (m: []matrix[4, 4]f32, ok: bool) {
	if o + 4 > len(b) do return
	n := int(le32(b, o))
	at := o + 4
	idx := make(map[string]int, len(pose.names), context.temp_allocator)
	for nm, i in pose.names do idx[nm] = i
	m = make([]matrix[4, 4]f32, n, alloc)
	for j in 0 ..< n {
		if at + 2 > len(b) do return
		ln := int(le16(b, at))
		if at + 2 + ln + 64 > len(b) do return
		nm := string(b[at+2:at+2+ln])
		at += 2 + ln
		IB: matrix[4, 4]f32
		for r in 0 ..< 4 do for c in 0 ..< 4 do IB[c, r] = lef32(b, at + 4*(4*r + c))
		at += 64
		wv := IB[3, 3]
		i, found := idx[nm]
		if !found || wv == 0 do return nil, false
		m[j] = pose.world[i] * IB
		for r in 0 ..< 3 do for c in 0 ..< 4 do m[j][r, c] /= 100 * wv
		m[j][3, 3] = 1
	}
	return m, at == len(b)
}

skin_apply :: proc(b: []u8, V: int, m: []matrix[4, 4]f32, pos, nrm: [][3]f32) {
	for i in 0 ..< V {
		o := 56 + 20*i
		acc: matrix[4, 4]f32
		for j in 0 ..< 4 {
			wgt := f32(b[o+12+j]) / 255
			bi := int(b[o+16+j])
			if wgt == 0 || bi >= len(m) do continue
			for r in 0 ..< 4 do for c in 0 ..< 4 do acc[r, c] += m[bi][r, c] * wgt
		}
		v := acc * [4]f32{pos[i].x, pos[i].y, pos[i].z, 1}
		pos[i] = v.xyz
		if nrm != nil {
			nn := (acc * [4]f32{nrm[i].x, nrm[i].y, nrm[i].z, 0}).xyz
			if l := linalg.length(nn); l > 0 do nrm[i] = nn / l
		}
	}
}
