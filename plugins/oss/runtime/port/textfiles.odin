// Formatos de texto (informe 57): espejo de tools/text_formats.py y tools/package_text.py.
//
// Sueltos:   .localization .subtitles .variables .keymap .mesh_outlines
// En paquete: .level_set .animation_graph .animation_names .sound_events .asset_manifest
//
// Las expresiones regulares de Python se reescriben a mano, una por una. `strip()` y `\s` usan
// el espacio ASCII de Python (incluye 0x1C-0x1F); los caracteres no ASCII cuentan como `\w`.
package port

import "core:fmt"
import "core:slice"
import "core:strings"

is_space :: proc(c: u8) -> bool {
	return c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == 0x0B || c == 0x0C || (c >= 0x1C && c <= 0x1F)
}

strip :: proc(s: string) -> string {
	a, b := 0, len(s)
	for a < b && is_space(s[a]) do a += 1
	for b > a && is_space(s[b-1]) do b -= 1
	return s[a:b]
}

is_alnum :: proc(c: u8) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}
is_letter :: proc(c: u8) -> bool { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') }
is_digit :: proc(c: u8) -> bool { return c >= '0' && c <= '9' }
is_word :: proc(c: u8) -> bool { return is_alnum(c) || c == '_' || c >= 0x80 }

// primer token separado por espacio (str.split()[0]) y el resto de tokens
first_token :: proc(s: string) -> (tok: string, rest: string) {
	i := 0
	for i < len(s) && is_space(s[i]) do i += 1
	j := i
	for j < len(s) && !is_space(s[j]) do j += 1
	return s[i:j], s[j:]
}

// line.split("#")[0].strip()
code_part :: proc(line: string) -> string {
	l := line
	if i := strings.index_byte(l, '#'); i >= 0 do l = l[:i]
	return strip(l)
}

clone_key :: proc(m: ^map[string]int, k: string) {
	if k in m^ { m^[k] += 1 } else { m^[strings.clone(k)] = 1 }
}

// texto decodificado como read_text de Python: sin BOM, y CRLF -> LF solo si hay algun CRLF
Text :: struct { lines: []string, crlf: bool }

text_lines :: proc(raw: []u8) -> Text {
	d := raw
	if len(d) >= 3 && d[0] == 0xEF && d[1] == 0xBB && d[2] == 0xBF do d = d[3:]
	s := string(d)
	crlf := strings.contains(s, "\r\n")
	if crlf do s, _ = strings.replace_all(s, "\r\n", "\n")
	return Text{ lines = strings.split(s, "\n"), crlf = crlf }
}

base_lang :: proc(path: string) -> string {
	b := path
	for i := len(b) - 1; i >= 0; i -= 1 {
		if b[i] == '/' || b[i] == '\\' { b = b[i+1:]; break }
	}
	if i := strings.index_byte(b, '.'); i >= 0 do b = b[:i]
	return b
}

has_suffix :: proc(s, suf: string) -> bool { return strings.has_suffix(s, suf) }

// ---------------------------------------------------------------------- sueltos
Loc_File :: struct { lang: string, keys: map[string]int, empty: int }
Sub_File :: struct { lang: string, version, notes, nlines: int, colons: [4]int, ids: map[string]bool }

loc_parse :: proc(path: string, raw: []u8) -> (f: Loc_File) {
	f.lang = base_lang(path)
	f.keys = make(map[string]int)
	t := text_lines(raw)
	have := false
	all_empty := true
	for line in t.lines {
		if len(line) > 0 && line[0] == '`' {
			if have && all_empty do f.empty += 1
			f.keys[strip(line[1:])] += 1
			have = true
			all_empty = true
		} else if have {
			if len(line) > 0 do all_empty = false
		}
	}
	if have && all_empty do f.empty += 1
	return
}

sub_parse :: proc(path: string, raw: []u8) -> (f: Sub_File) {
	f.lang = base_lang(path)
	f.ids = make(map[string]bool)
	t := text_lines(raw)
	for line in t.lines {
		if len(line) == 0 do continue
		switch line[0] {
		case '[': f.version += 1
		case ':':
			n := 0
			for n < len(line) && line[n] == ':' do n += 1
			f.colons[min(n, 3)] += 1
			f.nlines += 1
			f.ids[strip(line[n:])] = true
		case '=': f.notes += 1
		}
	}
	return
}

print_localization :: proc(files: []Loc_File) {
	fmt.printfln("== .localization : %d archivos", len(files))
	union_keys := make(map[string]bool)
	en := -1
	for f, i in files {
		dup := 0
		for _, c in f.keys do if c > 1 do dup += 1
		nkeys := 0
		for _, c in f.keys do nkeys += c
		for k in f.keys do union_keys[k] = true
		if f.lang == "en" do en = i
		fmt.printfln("   %-8s claves=%-5d duplicadas=%-3d vacias=%-3d", f.lang, nkeys, dup, f.empty)
	}
	fmt.printfln("   union de claves distintas: %d", len(union_keys))
	if en < 0 do return
	for f in files {
		miss, extra := 0, 0
		for k in files[en].keys do if k not_in f.keys do miss += 1
		for k in f.keys do if k not_in files[en].keys do extra += 1
		if miss > 0 || extra > 0 do fmt.printfln("   %-8s faltan %d respecto a en, sobran %d", f.lang, miss, extra)
	}
}

print_subtitles :: proc(files: []Sub_File) {
	fmt.printfln("== .subtitles : %d archivos", len(files))
	en := -1
	for f, i in files {
		if f.lang == "en" do en = i
		fmt.printfln("   %-8s version=%-2d lineas=%-4d notas=%-4d marcadores 1/2/3=%d/%d/%d",
			f.lang, f.version, f.nlines, f.notes, f.colons[1], f.colons[2], f.colons[3])
	}
	if en < 0 do return
	for f in files {
		miss := 0
		for k in files[en].ids do if k not_in f.ids do miss += 1
		if miss > 0 do fmt.printfln("   %-8s faltan %d lineas respecto a en", f.lang, miss)
	}
}

print_variables :: proc(raw: []u8) {
	t := text_lines(raw)
	sections, vars, comments := 0, 0, 0
	for line in t.lines {
		s := strip(line)
		if len(s) == 0 do continue
		if s[0] == '#' { comments += 1 } else if strings.has_prefix(s, ":/") { sections += 1 } else { vars += 1 }
	}
	fmt.printfln("== .variables : secciones=%d variables=%d comentarios=%d crlf=%v", sections, vars, comments, t.crlf)
}

print_keymap :: proc(raw: []u8) {
	t := text_lines(raw)
	version := -1
	sections := make(map[string]int)
	defer delete(sections)
	cur := "(sin seccion)"
	bindings := 0
	for line in t.lines {
		s := line
		if i := strings.index_byte(s, '#'); i >= 0 do s = s[:i]
		s = strip(s)
		if len(s) == 0 do continue
		if s[0] == '[' && s[len(s)-1] == ']' {
			name := s[1:len(s)-1]
			ns := strip(name)
			digits := len(ns) > 0
			for c in transmute([]u8)ns do if !is_digit(c) do digits = false
			if version < 0 && digits {
				version = 0
				for c in transmute([]u8)ns do version = version*10 + int(c - '0')
			} else {
				cur = name
				if cur not_in sections do sections[cur] = 0
			}
			continue
		}
		sections[cur] += 1
		bindings += 1
	}
	fmt.printfln("== .keymap : version=%d secciones=%d bindings=%d crlf=%v", version, len(sections), bindings, t.crlf)
}

print_outlines :: proc(raw: []u8) {
	t := text_lines(raw)
	tags := make(map[string]int)
	defer delete(tags)
	n, bad := 0, 0
	for line in t.lines {
		s := strip(line)
		if len(s) == 0 do continue
		n += 1
		a, r := first_token(s)
		b, r2 := first_token(r)
		c, _ := first_token(r2)
		if len(a) == 0 || len(b) == 0 || len(c) != 0 { bad += 1; continue }
		tags[b] += 1
	}
	fmt.printfln("== .mesh_outlines : lineas=%d formato invalido=%d etiquetas distintas=%d", n, bad, len(tags))
}

// -------------------------------------------------------------------- paquetes
Pkg_Text_Stats :: struct {
	ls_files, ls_levels, ls_bad: int, ls_vers, ls_mods, ls_tags: map[string]int,
	ag_files, ag_states, ag_bad: int, ag_vers, ag_based, ag_cmds: map[string]int,
	an_files, an_names, an_blends, an_bad: int, an_vers, an_markers: map[string]int,
	se_files, se_audio, se_events, se_pct, se_bad: int, se_anim: map[string]int,
	am_files, am_mesh, am_tex, am_size: int,
}

pkg_text_init :: proc(st: ^Pkg_Text_Stats) {
	st.ls_vers = make(map[string]int); st.ls_mods = make(map[string]int); st.ls_tags = make(map[string]int)
	st.ag_vers = make(map[string]int); st.ag_based = make(map[string]int); st.ag_cmds = make(map[string]int)
	st.an_vers = make(map[string]int); st.an_markers = make(map[string]int)
	st.se_anim = make(map[string]int)
}

version_tag :: proc(l: string) -> string {
	// line.split("]")[0][1:]
	e := strings.index_byte(l, ']')
	head := e >= 0 ? l[:e] : l
	return len(head) > 0 ? head[1:] : head
}

// el texto de paquete se decodifica sin quitar CRLF: str.split("\n") y luego strip() lo absorbe
raw_lines :: proc(d: []u8) -> []string { return strings.split(string(d), "\n") }

scan_level_set :: proc(st: ^Pkg_Text_Stats, d: []u8) {
	st.ls_files += 1
	ls := raw_lines(d); defer delete(ls)
	for raw in ls {
		l := code_part(raw)
		if len(l) == 0 do continue
		switch {
		case l[0] == '[': clone_key(&st.ls_vers, version_tag(l))
		case l[0] == '*':
			w, rest := first_token(l[1:])
			if len(w) == 0 { continue }
			clone_key(&st.ls_mods, w)
			for {
				t, r := first_token(rest)
				if len(t) == 0 do break
				clone_key(&st.ls_tags, t)
				rest = r
			}
		case:
			ok := true
			for c in transmute([]u8)l do if !(is_alnum(c) || c == '_' || c == '-' || c == '.') do ok = false
			if ok { st.ls_levels += 1 } else { st.ls_bad += 1 }
		}
	}
}

scan_animation_graph :: proc(st: ^Pkg_Text_Stats, d: []u8) {
	st.ag_files += 1
	ls := raw_lines(d); defer delete(ls)
	for raw in ls {
		l := code_part(raw)
		if len(l) == 0 do continue
		if l[0] == '[' { clone_key(&st.ag_vers, version_tag(l)); continue }
		if strings.has_prefix(l, "based_on") {
			_, rest := first_token(l)
			t, _ := first_token(rest)
			clone_key(&st.ag_based, len(t) > 0 ? t : "?")
			continue
		}
		if l[0] == ':' { st.ag_states += 1; continue }
		// [a-z_0-9]+(\s+.*)?
		i := 0
		for i < len(l) && ((l[i] >= 'a' && l[i] <= 'z') || l[i] == '_' || is_digit(l[i])) do i += 1
		if i > 0 && (i == len(l) || is_space(l[i])) {
			clone_key(&st.ag_cmds, l[:i])
		} else {
			st.ag_bad += 1
		}
	}
}

scan_animation_names :: proc(st: ^Pkg_Text_Stats, d: []u8) {
	st.an_files += 1
	ls := raw_lines(d); defer delete(ls)
	for raw in ls {
		l := code_part(raw)
		if len(l) == 0 do continue
		if l[0] == '[' { clone_key(&st.an_vers, version_tag(l)); continue }
		if l[0] == '*' { clone_key(&st.an_markers, l); continue }
		// [A-Za-z0-9_\-]+\s+[\w\-.=\s,\[\]]+
		i := 0
		for i < len(l) && (is_alnum(l[i]) || l[i] == '_' || l[i] == '-') do i += 1
		ok := i > 0 && i < len(l) && is_space(l[i])
		if ok {
			for c in transmute([]u8)l[i:] {
				if !(is_word(c) || is_space(c) || c == '-' || c == '.' || c == '=' || c == ',' || c == '[' || c == ']') {
					ok = false; break
				}
			}
		}
		if ok {
			st.an_names += 1
			if strings.index_byte(l, '[') >= 0 do st.an_blends += 1
		} else {
			st.an_bad += 1
		}
	}
}

// re.match(r"[A-Za-z]*evised\s+\d", s)
revised_comment :: proc(s: string) -> bool {
	j := 0
	for j < len(s) && is_letter(s[j]) do j += 1
	for k in 0 ..= j {
		if k + 6 > j || s[k:k+6] != "evised" do continue
		p := k + 6
		if p >= len(s) || !is_space(s[p]) do continue
		for p < len(s) && is_space(s[p]) do p += 1
		if p < len(s) && is_digit(s[p]) do return true
	}
	return false
}

scan_sound_events :: proc(st: ^Pkg_Text_Stats, d: []u8) {
	st.se_files += 1
	text := string(d)
	if strings.contains(text, "#audio revised") do st.se_audio += 1
	// re.search(r"#animation version (\d+)")
	from := 0
	for {
		i := strings.index(text[from:], "#animation version ")
		if i < 0 do break
		p := from + i + len("#animation version ")
		q := p
		for q < len(text) && is_digit(text[q]) do q += 1
		if q > p { clone_key(&st.se_anim, text[p:q]); break }
		from = from + i + 1
	}
	norm, alloc := strings.replace_all(text, "\r\n", "\n")
	defer if alloc do delete(norm)
	ls := strings.split(norm, "\n"); defer delete(ls)
	for raw in ls {
		s := strip(raw)
		if len(s) == 0 || s[0] == '#' || revised_comment(s) do continue
		// ([A-Za-z0-9_\-]+)\s+(\d+)%?$
		i := 0
		for i < len(s) && (is_alnum(s[i]) || s[i] == '_' || s[i] == '-') do i += 1
		ok := i > 0 && i < len(s) && is_space(s[i])
		p := i
		for ok && p < len(s) && is_space(s[p]) do p += 1
		q := p
		for q < len(s) && is_digit(s[q]) do q += 1
		ok = ok && q > p
		if ok && q < len(s) && s[q] == '%' do q += 1
		ok = ok && q == len(s)
		if ok {
			st.se_events += 1
			if s[len(s)-1] == '%' do st.se_pct += 1
		} else {
			st.se_bad += 1
		}
	}
}

count_nonoverlap :: proc(d: []u8, pat: []u8) -> int {
	n, i := 0, 0
	for i + len(pat) <= len(d) {
		if slice.equal(d[i:i+len(pat)], pat) { n += 1; i += len(pat) } else { i += 1 }
	}
	return n
}

scan_asset_manifest :: proc(st: ^Pkg_Text_Stats, d: []u8) {
	st.am_files += 1
	st.am_size += len(d)
	mesh := [8]u8{0x01, 0x00, 0x10, 0x00, 0x03, 0x00, 0x0c, 0x00}
	tex  := [8]u8{0x00, 0x00, 0x08, 0x00, 0x03, 0x00, 0x28, 0x00}
	st.am_mesh += count_nonoverlap(d, mesh[:])
	st.am_tex  += count_nonoverlap(d, tex[:])
}

sum_map :: proc(m: map[string]int) -> int {
	s := 0
	for _, v in m do s += v
	return s
}

print_pkg_texts :: proc(st: ^Pkg_Text_Stats) {
	fmt.printfln("== .level_set: %d archivos  versiones=%v  niveles=%d", st.ls_files, st.ls_vers, st.ls_levels)
	fmt.printfln("   modificadores totales=%d distintos=%d  tags totales=%d distintos=%d  lineas no reconocidas=%d",
		sum_map(st.ls_mods), len(st.ls_mods), sum_map(st.ls_tags), len(st.ls_tags), st.ls_bad)
	fmt.printfln("== .animation_graph: %d archivos  versiones=%v  estados=%d  based_on=%d grafos base",
		st.ag_files, st.ag_vers, st.ag_states, len(st.ag_based))
	fmt.printfln("   comandos totales=%d distintos=%d  lineas no reconocidas=%d", sum_map(st.ag_cmds), len(st.ag_cmds), st.ag_bad)
	fmt.printfln("== .animation_names: %d archivos  versiones=%v  pares=%d (con mezcla: %d)  marcadores=%v  lineas no reconocidas=%d",
		st.an_files, st.an_vers, st.an_names, st.an_blends, st.an_markers, st.an_bad)
	fmt.printfln("== .sound_events: %d archivos  con '#audio revised'=%d  con '#animation version'=%d (%d versiones distintas)",
		st.se_files, st.se_audio, sum_map(st.se_anim), len(st.se_anim))
	fmt.printfln("   eventos=%d (con %%: %d)  lineas no reconocidas=%d", st.se_events, st.se_pct, st.se_bad)
	fmt.printfln("== .asset_manifest: %d archivo(s), %d B  preambulos de malla=%d  de textura=%d",
		st.am_files, st.am_size, st.am_mesh, st.am_tex)
}

// ------------------------------------------------------------- .level_manifest
// [1] / vacia / ;;;;; textures / nombres / vacia / ;;;;; meshes / nombres / vacia(final).
// Cada nombre debe existir como asset real (espejo de tools/level_manifest_read.py).
Manifest_Stats :: struct {
	files, ok, tex, mesh, tex_ctl, mesh_ctl, sorted, unique: int,
	used_t, used_m: map[string]bool,
}

is_sorted_unique :: proc(xs: []string) -> (sorted: bool, unique: bool) {
	sorted, unique = true, true
	seen := make(map[string]bool, context.temp_allocator)
	for x, i in xs {
		if i > 0 && xs[i-1] > x do sorted = false
		if x in seen do unique = false
		seen[x] = true
	}
	return
}

scan_level_manifest :: proc(st: ^Manifest_Stats, d: []u8, have_t, have_m: map[string]bool) -> bool {
	st.files += 1
	if strings.index_byte(string(d), '\r') >= 0 do return false
	L := strings.split(string(d), "\n")
	defer delete(L)
	t, m := -1, -1
	for l, i in L {
		if t < 0 && l == ";;;;; textures" do t = i
		if m < 0 && l == ";;;;; meshes" do m = i
	}
	if t < 0 || m < 0 || len(L) < 3 || m < t + 2 do return false
	if L[0] != "[1]" || L[1] != "" || L[2] != ";;;;; textures" || L[m-1] != "" || L[len(L)-1] != "" do return false
	tex := L[t+1:m-1]
	mesh := L[m+1:len(L)-1]
	for x in tex do if len(x) == 0 || x[0] == ';' || x not_in have_t do return false
	for x in mesh do if len(x) == 0 || x[0] == ';' || x not_in have_m do return false
	st.ok += 1
	st.tex += len(tex); st.mesh += len(mesh)
	for x in tex { if x in have_m do st.tex_ctl += 1; st.used_t[x] = true }
	for x in mesh { if x in have_t do st.mesh_ctl += 1; st.used_m[x] = true }
	s1, u1 := is_sorted_unique(tex)
	s2, u2 := is_sorted_unique(mesh)
	if s1 && s2 do st.sorted += 1
	if u1 && u2 do st.unique += 1
	free_all(context.temp_allocator)
	return true
}
