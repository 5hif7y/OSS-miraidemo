// Formatos de texto del juego. Aqui, `.material` (informe 26 §26.2):
//
//   # material version 1
//   type Standard
//   flag Casts_Shadow
//   color_map "white"
//   color_modulate (0.934000 0.606707 0.219490)
//
// Regla: primera linea = comentario de version; despues, o linea vacia, o `clave valor...`.
package port

Text_Stats :: struct {
	files:      int,
	lines:      int,
	comments:   int,
	keys:       map[string]int, // clave -> apariciones
	bad_header: int,
	bad_lines:  int,
}

// Valida estructura, no semantica: cuantas claves hay y si alguna linea no encaja.
text_scan_material :: proc(d: []u8, st: ^Text_Stats) {
	st.files += 1
	first := true
	start := 0
	for i in 0 ..= len(d) {
		if i < len(d) && d[i] != '\n' do continue
		line := d[start:i]
		start = i + 1
		if len(line) > 0 && line[len(line)-1] == '\r' do line = line[:len(line)-1]
		if len(line) == 0 do continue
		st.lines += 1
		if line[0] == '#' {
			st.comments += 1
			if first {
				if len(line) < 18 || string(line[:18]) != "# material version" do st.bad_header += 1
			}
			first = false
			continue
		}
		first = false
		sp := -1
		for k in 0 ..< len(line) {
			if line[k] == ' ' || line[k] == '\t' { sp = k; break }
		}
		if sp <= 0 || sp + 1 >= len(line) {
			st.bad_lines += 1
			continue
		}
		st.keys[string(line[:sp])] += 1
	}
}
