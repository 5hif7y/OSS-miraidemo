// Contenedor .entities ("enty" v7). Ver informes 22 y 23.
//
//   +0x00 "enty"   +0x04 u32 version (7)   +0x08 u32 0   +0x0C u16 0
//   +0x0E u64 numero de clases (88)
//   despues: por clase, {u64 len, chars, u64 key}
//   despues: u32 numero de entidades
//   despues: entidades (informe 60), contiguas hasta EOF:
//            cabecera 10 B {u32 pid, u16 clase, u32 len} + len B de campos
//            campo = u16 id + default + valor + 0xFD   (id = (bit << 12) | ordinal de hoja)
//
// Este lector hace el framing y lo comprueba (n = declarado, fin exacto en EOF). El tamano de
// cada campo sale de la reflexion del .exe (tools/entities_reflect.py); el port aun no tiene la
// tabla de tipos (PENDIENTES B5), asi que no recorre los campos.
package port

import "core:fmt"
import "core:mem"

Entities_Header :: struct {
	ok:        bool,
	version:   u32,
	classes:   []string, // vistas sobre el buffer
	keys:      []u64,
	entities:  u32,
	records:   int, // offset donde empiezan los registros
	first_tag: bool,  // historico (informe 23): 0xFD en ro+20 = fin del primer campo
	framed:    int,   // entidades halladas encadenando 10 + len
	frame_ok:  bool,  // el encadenado termina exacto en EOF
	classes_seen: [88]int,
}

entities_header :: proc(d: []u8, alloc: mem.Allocator) -> (h: Entities_Header, err: string)
{
	if len(d) < 0x16 do return {}, "demasiado pequeno"
	if !(d[0]=='e' && d[1]=='n' && d[2]=='t' && d[3]=='y') do return {}, "magic distinto de 'enty'"
	h.version = le32(d, 4)
	n := le64(d, 0x0E)
	if n == 0 || n > 4096 do return {}, fmt.tprintf("numero de clases absurdo: %d", n)
	h.classes = make([]string, int(n), alloc)
	h.keys    = make([]u64, int(n), alloc)
	o := 0x16
	for i in 0 ..< int(n) {
		if o + 16 > len(d) do return {}, fmt.tprintf("tabla de clases truncada en %d", i)
		L := int(le64(d, o))
		o += 8
		if L <= 0 || o + L + 8 > len(d) do return {}, fmt.tprintf("nombre ilegal en la clase %d", i)
		h.classes[i] = string(d[o:o+L])
		o += L
		h.keys[i] = le64(d, o)
		o += 8
	}
	if o + 4 > len(d) do return {}, "falta el contador de entidades"
	h.entities = le32(d, o)
	h.records  = o + 4
	h.first_tag = h.records + 20 < len(d) && d[h.records + 20] == 0xFD
	p := h.records
	for p + 10 <= len(d) {
		c := int(le16(d, p + 4))
		if c < len(h.classes_seen) do h.classes_seen[c] += 1
		p += 10 + int(le32(d, p + 6))
		h.framed += 1
	}
	h.frame_ok = p == len(d)
	h.ok = true
	return h, ""
}
