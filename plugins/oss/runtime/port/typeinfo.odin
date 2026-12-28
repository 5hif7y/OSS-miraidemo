// Tabla de tipos Jai del .exe y recorrido de campos de .entities (informe 61).
// Espejo de tools/jai_typeinfo.py (busqueda por nombre, primer registro valido) y de
// tools/entities_reflect.py (reglas de hoja, lectura de valores). Ver informe 60 para el formato.
package port

import "core:bytes"
import "core:strings"

PE_Section :: struct { va, vsize, rawsize, rawptr: int }

Type_Table :: struct {
	buf:      []u8,
	image:    u64,
	sections: [dynamic]PE_Section,
	leaf_cache: map[string][]Leaf,
}

Leaf :: struct {
	name: string,
	tag:  int,
	size: int,
	tptr: u64,
	off:  int, // offset absoluto dentro del struct dueno (informe 67)
	elem_tag:  int, // T_ARRAY: tipo y tamano del elemento; count fijo, o -1 si va en los datos
	elem_size: int,
	count:     int,
}

// Un campo leido por walk_entity_fields (lo usa el arnes, C2): hoja y bytes de VALUE en d.
Field_Ref :: struct {
	bit:    int,
	leaf:   Leaf,
	vstart: int,
	vend:   int,
}

T_INT :: 0; T_FLOAT :: 1; T_BOOL :: 2; T_STRING :: 3; T_POINTER :: 4; T_PROC :: 5; T_VOID :: 6
T_STRUCT :: 7; T_ARRAY :: 8; T_ENUM :: 11; T_PID :: 18

is_scalar :: proc(tag: int) -> bool {
	return tag == T_INT || tag == T_FLOAT || tag == T_BOOL || tag == T_ENUM || tag == T_PID
}

type_table_open :: proc(exe: []u8) -> (t: Type_Table, ok: bool) {
	if len(exe) < 0x40 || exe[0] != 'M' || exe[1] != 'Z' do return
	lf := int(le32(exe, 0x3C))
	if string(exe[lf:lf+4]) != "PE\x00\x00" do return
	nt := lf + 4
	nsect := int(le16(exe, nt + 2))
	opt := nt + 20
	if le16(exe, opt) != 0x20B do return
	t.image = le64(exe, opt + 24)
	header := opt + 112
	nrva := int(le32(exe, header - 4))
	sec := header + nrva * 8
	t.buf = exe
	for i in 0 ..< nsect {
		o := sec + i * 40
		append(&t.sections, PE_Section{
			vsize = int(le32(exe, o + 8)), va = int(le32(exe, o + 12)),
			rawsize = int(le32(exe, o + 16)), rawptr = int(le32(exe, o + 20)),
		})
	}
	t.leaf_cache = make(map[string][]Leaf)
	ok = true
	return
}

// offset de fichero de una VA, o -1
va_off :: proc(t: ^Type_Table, va: u64) -> int {
	for s in t.sections {
		lo := t.image + u64(s.va)
		if va >= lo && va < lo + u64(max(s.vsize, s.rawsize)) {
			o := s.rawptr + int(va - lo)
			if o >= 0 && o < len(t.buf) do return o
		}
	}
	return -1
}

// n qwords en una VA; false si la VA no es valida (como el ValueError de Python)
qw :: proc(t: ^Type_Table, va: u64, n: int, out: []u64) -> bool {
	o := va_off(t, va)
	if o < 0 || o + 8 * n > len(t.buf) do return false
	for i in 0 ..< n do out[i] = le64(t.buf, o + 8 * i)
	return true
}

// cadena C imprimible; "" si no lo es
cstr :: proc(t: ^Type_Table, va: u64) -> string {
	o := va_off(t, va)
	if o < 0 do return ""
	e := bytes.index_byte(t.buf[o:], 0)
	if e <= 0 do return ""
	s := t.buf[o:o+e]
	for c in s do if c < 32 || c >= 127 do return ""
	return string(s)
}

raw_to_va :: proc(t: ^Type_Table, pos: int, aligned: bool) -> (va: u64, ok: bool) {
	for s in t.sections {
		if pos >= s.rawptr && pos < s.rawptr + max(s.vsize, s.rawsize) {
			if aligned && (pos - s.rawptr) % 8 != 0 do return 0, false
			return t.image + u64(s.va) + u64(pos - s.rawptr), true
		}
	}
	return 0, false
}

// registros de miembro del primer registro de tipo de ese nombre cuyo array es valido entero
type_recs :: proc(t: ^Type_Table, name: string) -> (recs: [dynamic][8]u64, found: bool) {
	needle := make([]u8, len(name) + 1, context.temp_allocator)
	copy(needle, name)
	pos := 0
	for {
		i := bytes.index(t.buf[pos:], needle)
		if i < 0 do break
		npos := pos + i
		pos = npos + 1
		nva, nok := raw_to_va(t, npos, false)
		if !nok do continue
		pat: [8]u8
		for k in 0 ..< 8 do pat[k] = u8(nva >> (8 * uint(k)))
		epos := 0
		for {
			j := bytes.index(t.buf[epos:], pat[:])
			if j < 0 do break
			ep := epos + j
			epos = ep + 1
			ent, eok := raw_to_va(t, ep, true)
			if !eok do continue
			f: [12]u64
			if !qw(t, ent, 12, f[:]) do continue
			cnt, arr := f[5], f[6]
			if !(cnt > 0 && cnt < 4096) || arr == 0 || va_off(t, arr) < 0 do continue
			rs := make([dynamic][8]u64)
			good := true
			for k in 0 ..< int(cnt) {
				r: [8]u64
				if !qw(t, arr + 64 * u64(k), 8, r[:]) { good = false; break }
				if cstr(t, r[1]) == "" || va_off(t, r[2]) < 0 { good = false; break }
				append(&rs, r)
			}
			if good do return rs, true
			delete(rs)
		}
	}
	return nil, false
}

tinfo :: proc(t: ^Type_Table, tptr: u64) -> (tag: int, size: int, q: [6]u64, ok: bool) {
	if !qw(t, tptr, 6, q[:]) do return -1, 0, q, false
	return int(q[0] & 0xFFFFFFFF), int(q[1]), q, true
}

leaves_of_type :: proc(t: ^Type_Table, tptr: u64, prefix: string, out: ^[dynamic]Leaf, off := 0) {
	tag, size, q, ok := tinfo(t, tptr)
	if !ok do return
	if size == 0 do return                                   // Add_Ui_Page
	if tag == T_PROC do return                               // Allocator.proc
	if tag == T_POINTER {
		etag, _, _, _ := tinfo(t, q[2])
		if etag == T_VOID do return                          // Allocator.data
	}
	if tag == T_STRUCT {
		name := (q[3] >= 0x140000000 && q[3] < 0x141000000) ? cstr(t, q[3]) : ""
		if name != "" {
			for l in type_leaves(t, name) {
				m := l
				m.name = strings.concatenate({prefix, ".", l.name})
				m.off = off + l.off
				append(out, m)
			}
			return
		}
	}
	l := Leaf{ name = prefix, tag = tag, size = size, tptr = tptr, off = off, elem_tag = -1 }
	if tag == T_ARRAY {
		l.elem_tag, l.elem_size, _, _ = tinfo(t, q[2])
		l.count = q[3] == 0 ? int(q[4]) : -1
	}
	append(out, l)
}

// hojas de un struct por nombre (vacio si no se encuentra, como el `or []` de Python)
type_leaves :: proc(t: ^Type_Table, name: string, skip_entity := false) -> []Leaf {
	key := skip_entity ? strings.concatenate({"class:", name}) : name
	if v, hit := t.leaf_cache[key]; hit do return v
	if t.buf == nil do return nil // tabla del esquema (schema_load): lo que no esta no existe
	out := make([dynamic]Leaf)
	recs, found := type_recs(t, name)
	if found {
		for r in recs {
			if r[4] & 0x21 != 0 do continue
			mname := cstr(t, r[1])
			if skip_entity && mname == "entity" do continue
			leaves_of_type(t, r[2], mname, &out, int(r[3]))
		}
	}
	t.leaf_cache[key] = out[:]
	return out[:]
}

// ------------------------------------------------------------------ recorrido de campos
read_entity_value :: proc(d: []u8, o: int, l: Leaf) -> (next: int, ok: bool) {
	if is_scalar(l.tag) do return o + l.size, true
	if l.tag == T_STRING || l.tag == T_POINTER {
		if o + 8 > len(d) do return 0, false
		n := le64(d, o)
		if n > 1 << 16 || o + 8 + int(n) > len(d) do return 0, false
		return o + 8 + int(n), true
	}
	if l.tag == T_ARRAY {
		if l.elem_tag < 0 || l.elem_tag == T_ARRAY do return 0, false
		p := o
		n := u64(l.count)
		if l.count < 0 {
			if p + 8 > len(d) do return 0, false
			n = le64(d, p)
			if n > 1 << 16 do return 0, false
			p += 8
		}
		e := Leaf{ tag = l.elem_tag, size = l.elem_size, elem_tag = -1 }
		for _ in 0 ..< int(n) {
			r, rok := read_entity_value(d, p, e)
			if !rok do return 0, false
			p = r
		}
		return p, true
	}
	if l.tag == T_STRUCT do return o + l.size, true
	return 0, false
}

Fields_Stats :: struct {
	entities_ok, bytes_ok, fields, scalars, scalars_eq, failed: int,
}

walk_entity_fields :: proc(t: ^Type_Table, d: []u8, start, end: int, classes: []string, st: ^Fields_Stats,
                           refs: ^[dynamic]Field_Ref = nil) -> bool {
	cls := int(le16(d, start + 4))
	if cls >= len(classes) { st.failed += 1; return false }
	base := type_leaves(t, "Undoable_Entity_Data")
	own := type_leaves(t, classes[cls], true)
	o := start + 10
	for o < end {
		if o + 2 > len(d) { st.failed += 1; return false }
		fid := int(le16(d, o))
		bit, idx := fid >> 12, fid & 0xFFF
		table: []Leaf
		switch bit {
		case 0: table = base
		case 1: table = own
		case:   st.failed += 1; return false
		}
		if idx >= len(table) { st.failed += 1; return false }
		l := table[idx]
		p, ok := read_entity_value(d, o + 2, l)
		if !ok { st.failed += 1; return false }
		q, ok2 := read_entity_value(d, p, l)
		if !ok2 { st.failed += 1; return false }
		if is_scalar(l.tag) {
			st.scalars += 1
			if q <= len(d) && bytes.equal(d[o+2:p], d[p:q]) do st.scalars_eq += 1
		}
		if q >= end || d[q] != 0xFD { st.failed += 1; return false }
		if refs != nil do append(refs, Field_Ref{bit, l, p, q})
		st.fields += 1
		o = q + 1
	}
	return o == end
}
