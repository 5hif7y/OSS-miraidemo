// .shader: payload = bloque de reflexion + contenedores DXBC (reports 19 y 20).
//
//   contenedor:  "DXBC" · digest 16 B · u32 · u32 total_size · u32 count
//                count x u32 offset  ->  {4 B nombre, u32 size, data}
//
// Etapa (informe 58): la da el propio DXIL. El chunk empieza con u32 ProgramVersion,
// cuyos 16 bits altos son el tipo de programa (0 = pixel, 1 = vertex, 5 = compute).
// Las firmas ISG1/OSG1 quedan como comprobacion independiente:
//   VS  <=> SV_VertexID o SV_InstanceID en ISG1
//   PS  <=> SV_Target en OSG1
//   CS  <=> ISG1 y OSG1 sin elementos
// Firma: u32 n_elementos, u32 offset_a_elementos (8), elementos de 32 B con el nombre
// semantico (offset relativo al chunk) en +4. Hasta el informe 58 el port tomaba el
// offset (8) como numero de elementos y perdia SV_VertexID en los 176 VS con skin.
package port

Shader_Stats :: struct {
	containers: int,
	dxbc_bytes: int, // suma de total_size de los contenedores
	chunks:     int,
	vs, ps, cs: int,   // por tipo de programa DXIL
	other_kind: int,   // tipo DXIL distinto de 0/1/5
	sig_agree:  int,   // contenedores DXIL cuya firma confirma el tipo
	sig_ps, sig_vs, sig_cs, sig_none: int, // rol por firma sola
	dxil:       int,
	rts0:       int,
	malformed:  int,
}

chunk_name :: proc(blob: []u8, q: int) -> string {
	return string(blob[q:q+4])
}

// Busca un nombre semantico en una firma ISG1/OSG1 (c = datos del chunk).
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
		// buscar la siguiente "DXBC"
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
			sig := 0   // 0 ninguna, 1 VS, 2 PS, 3 CS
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
		// saltar el contenedor entero para no releer sus chunks
		if total > 0 && found + total <= len(blob) do pos = found + total
	}
	return s
}
