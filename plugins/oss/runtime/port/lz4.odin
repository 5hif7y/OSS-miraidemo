// Descompresor de bloque LZ4 (formato de bloque, sin cabecera de frame).
// Es lo que usan todos los assets binarios: asset_flags & 1. Ver reports/13 y 20.
package port

LZ4_OK :: 0
LZ4_ERR_INPUT  :: 1
LZ4_ERR_OUTPUT :: 2

// Devuelve los bytes escritos, o 0 si el bloque es invalido.
lz4_decompress_block :: proc(src: []u8, dst: []u8) -> (written: int, code: int) {
	s := 0
	d := 0
	for {
		if s >= len(src) do return 0, LZ4_ERR_INPUT
		token := int(src[s]); s += 1
		lit := token >> 4
		if lit == 15 {
			for {
				if s >= len(src) do return 0, LZ4_ERR_INPUT
				b := int(src[s]); s += 1
				lit += b
				if b != 255 do break
			}
		}
		if lit > 0 {
			if s + lit > len(src) || d + lit > len(dst) do return 0, LZ4_ERR_OUTPUT
			copy(dst[d:d+lit], src[s:s+lit])
			s += lit
			d += lit
		}
		if s >= len(src) do break // el bloque termina tras los literales finales
		if s + 2 > len(src) do return 0, LZ4_ERR_INPUT
		offset := int(src[s]) | int(src[s+1])<<8
		s += 2
		if offset == 0 || offset > d do return 0, LZ4_ERR_INPUT
		match := token & 0x0F
		if match == 15 {
			for {
				if s >= len(src) do return 0, LZ4_ERR_INPUT
				b := int(src[s]); s += 1
				match += b
				if b != 255 do break
			}
		}
		match += 4
		if d + match > len(dst) do return 0, LZ4_ERR_OUTPUT
		// copia byte a byte: los solapamientos son parte del formato
		for i in 0 ..< match {
			dst[d+i] = dst[d+i-offset]
		}
		d += match
	}
	return d, LZ4_OK
}
