// Contenedor .package del motor ("simp"). Ver reports/13 y 26.
//
//   +0x00  u32  magic          "simp"
//   +0x04  u32  version
//   +0x08  u64  reservado
//   +0x10  u64  payload_size   bytes de payload a continuacion
//   +0x18  u64  reservado x5   -> cabecera de 0x40
//   0x40   payload
//   0x40+payload_size:  footer de 64 B  "toc!" + u32 0 + u64 entry_count
//   despues: indice hasta EOF, {u32 name_len, name, NUL, u64 size, u64 offset_abs}
package port

import "core:fmt"
import "core:mem"

HEADER_SIZE :: 0x40
TOC_SIZE    :: 0x40
TOC_MAGIC   :: "toc!"

Entry :: struct {
	name:   string, // dentro del buffer del fichero
	size:   u64,
	offset: u64,
}

Package :: struct {
	data:    []u8,
	version: u32,
	payload: u64,
	entries: []Entry,
}

le32 :: proc(b: []u8, o: int) -> u32 {
	return u32(b[o]) | u32(b[o+1])<<8 | u32(b[o+2])<<16 | u32(b[o+3])<<24
}
le64 :: proc(b: []u8, o: int) -> u64 {
	return u64(le32(b, o)) | u64(le32(b, o+4))<<32
}

package_open :: proc(data: []u8, alloc: mem.Allocator) -> (p: Package, err: string) {
	if len(data) < HEADER_SIZE + TOC_SIZE do return {}, "fichero demasiado pequeno"
	if string(data[0:4]) != "simp" do return {}, "magic distinto de 'simp'"
	p.data    = data
	p.version = le32(data, 4)
	p.payload = le64(data, 0x10)
	if HEADER_SIZE + p.payload + TOC_SIZE > u64(len(data)) do return {}, "payload fuera del fichero"

	// el footer de 64 B cierra el payload: ocupa SUS ULTIMOS 64 bytes
	toc := int(HEADER_SIZE + p.payload - TOC_SIZE)
	if string(data[toc:toc+4]) != TOC_MAGIC do return {}, "falta el footer 'toc!'"
	count := le64(data, toc+8)
	if count == 0 || count > 1<<24 do return {}, fmt.tprintf("entry_count absurdo: %d", count)

	p.entries = make([]Entry, int(count), alloc)
	pos := int(HEADER_SIZE + p.payload)   // el indice empieza donde acaba el payload
	for i in 0 ..< int(count) {
		if pos + 4 > len(data) do return {}, fmt.tprintf("indice truncado en la entrada %d", i)
		n := int(le32(data, pos))
		pos += 4
		if n <= 0 || pos + n + 1 + 16 > len(data) do return {}, fmt.tprintf("nombre ilegal en la entrada %d", i)
		if data[pos + n] != 0 do return {}, fmt.tprintf("falta el NUL del nombre en la entrada %d", i)
		p.entries[i].name   = string(data[pos:pos+n])
		pos += n + 1
		p.entries[i].size   = le64(data, pos)
		p.entries[i].offset = le64(data, pos+8)
		pos += 16
	}
	if pos != len(data) do return {}, fmt.tprintf("el indice no acaba en EOF (%d de %d)", pos, len(data))
	return p, ""
}

package_read :: proc(p: Package, name: string) -> ([]u8, bool) {
	for e in p.entries {
		if e.name == name {
			if e.offset + e.size > u64(len(p.data)) do return nil, false
			return p.data[int(e.offset):int(e.offset + e.size)], true
		}
	}
	return nil, false
}

// Comprobacion completa: cabecera, footer y que cada entrada no se solape.
package_verify :: proc(p: Package) -> (ok: bool, checked: int) {
	ok = true
	pos := u64(HEADER_SIZE)
	for e, i in p.entries {
		if e.offset != pos {
			fmt.printfln("  entrada %d (%s): offset %d, esperado %d", i, e.name, e.offset, pos)
			ok = false
		}
		if e.offset + e.size > u64(len(p.data)) {
			fmt.printfln("  entrada %d (%s): se sale del fichero", i, e.name)
			ok = false
		}
		pos += e.size
		checked += 1
	}
	if pos != HEADER_SIZE + p.payload - TOC_SIZE {
		fmt.printfln("  las entradas suman %d, el payload util declara %d", pos, HEADER_SIZE + p.payload - TOC_SIZE)
		ok = false
	}
	return
}
