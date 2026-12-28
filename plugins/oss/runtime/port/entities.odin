package port

import "core:fmt"
import "core:mem"

Entities_Header :: struct {
	ok:        bool,
	version:   u32,
	classes:   []string,
	keys:      []u64,
	entities:  u32,
	records:   int,
	first_tag: bool,
	framed:    int,
	frame_ok:  bool,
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
