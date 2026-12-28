package port

Shader_Stats :: struct {
	containers: int,
	dxbc_bytes: int,
	chunks:     int,
	vs, ps, cs: int,
	other_kind: int,
	sig_agree:  int,
	sig_ps, sig_vs, sig_cs, sig_none: int,
	dxil:       int,
	rts0:       int,
	malformed:  int,
}

chunk_name :: proc(blob: []u8, q: int) -> string {
	return string(blob[q:q+4])
}

sig_has :: proc(c: []u8, a, b: string) -> (n: int, found: bool) {
	if len(c) < 8 do return 0, false
	n = int(le32(c, 0))
	first := int(le32(c, 4))
	for k in 0 ..< n {
		e := first + 32*k
		if e + 32 > len(c) do break
		so := int(le32(c, e + 4))
		if so >= len(c) do continue
		m := so
		for m < len(c) && c[m] != 0 do m += 1
		sem := string(c[so:m])
		if sem == a || (len(b) > 0 && sem == b) do found = true
	}
	return
}

shader_scan :: proc(blob: []u8) -> (s: Shader_Stats) {
	pos := 0
	for {
		found := -1
		for i in pos ..< max(0, len(blob)-4) {
			if blob[i] == 'D' && blob[i+1] == 'X' && blob[i+2] == 'B' && blob[i+3] == 'C' {
				found = i
				break
			}
		}
		if found < 0 do break
		pos = found + 4
		if found + 32 > len(blob) do break
		total := int(le32(blob, found + 24))
		count := int(le32(blob, found + 28))
		if count <= 0 || count >= 16 || found + 32 + 4*count > len(blob) do continue

		has_dxil, has_rts0c := false, false
		kind := -1
		isg_n, osg_n := 0, 0
		is_vs, has_target := false, false
		valid := true
		for k in 0 ..< count {
			off := int(le32(blob, found + 32 + 4*k))
			q := found + off
			if q + 8 > len(blob) { valid = false; break }
			size := int(le32(blob, q + 4))
			if q + 8 + size > len(blob) { valid = false; break }
			c := blob[q+8:q+8+size]
			s.chunks += 1
			switch chunk_name(blob, q) {
			case "ISG1": isg_n, is_vs = sig_has(c, "SV_VertexID", "SV_InstanceID")
			case "OSG1": osg_n, has_target = sig_has(c, "SV_Target", "")
			case "DXIL":
				s.dxil += 1; has_dxil = true
				if size >= 4 do kind = int(le32(c, 0) >> 16)
			case "RTS0": s.rts0 += 1; has_rts0c = true
			}
		}
		if !valid { s.malformed += 1; continue }
		s.containers += 1
		s.dxbc_bytes += total
		if has_dxil {
			sig := 0
			switch {
			case is_vs:                    sig = 1; s.sig_vs += 1
			case has_target:               sig = 2; s.sig_ps += 1
			case isg_n == 0 && osg_n == 0: sig = 3; s.sig_cs += 1
			case:                          s.sig_none += 1
			}
			switch kind {
			case 0: s.ps += 1; if sig == 2 do s.sig_agree += 1
			case 1: s.vs += 1; if sig == 1 do s.sig_agree += 1
			case 5: s.cs += 1; if sig == 3 do s.sig_agree += 1
			case:   s.other_kind += 1
			}
		}
		_ = has_rts0c
		if total > 0 && found + total <= len(blob) do pos = found + total
	}
	return s
}
