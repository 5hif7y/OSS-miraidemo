// Tabla de formatos de .texture y footprint D3D12.
// Los valores del enum salen de la tabla de tipos del propio .exe (reports/16), no de una lista
// externa; los 36 formatos y sus bytes por bloque estan verificados en reports/13.
package port

Tex_Format :: struct {
	bpb:  int, // bytes por bloque
	edge: int, // lado del bloque en pixeles: 4 en BC*, 1 si no esta comprimido
}

// indexado por el valor de Texture_Format; 0 = desconocido
tex_formats := [0x110]Tex_Format{
	0x0000 = {0, 1}, // Unknown
	0x0001 = {1, 1}, // R8
	0x0002 = {2, 1}, // RG8
	0x0004 = {4, 1}, // RGBA8
	0x0005 = {4, 1}, // BGRA8
	0x0006 = {2, 1}, // B5G6R5
	0x0007 = {4, 1}, // RGB10A2
	0x0008 = {2, 1}, // R16
	0x0009 = {4, 1}, // RG16
	0x000A = {4, 1}, // RG16UN
	0x0010 = {2, 1}, // R16F
	0x0011 = {4, 1}, // RG16F
	0x0012 = {8, 1}, // RGBA16F
	0x0013 = {4, 1}, // R32F
	0x0014 = {8, 1}, // RG32F
	0x0015 = {12, 1}, // RGB32F
	0x0016 = {16, 1}, // RGBA32F
	0x0017 = {4, 1}, // RG11B10F
	0x0018 = {4, 1}, // RGB9E5F
	0x0021 = {4, 1}, // RGBA8UI
	0x0100 = {8, 4}, // BC1
	0x0101 = {16, 4}, // BC3
	0x0102 = {8, 4}, // BC4
	0x0103 = {16, 4}, // BC5
	0x0104 = {16, 4}, // BC6
	0x0105 = {16, 4}, // BC7
	0x0106 = {8, 4}, // ETC_RGB
	0x0107 = {16, 4}, // ETC_RGBA
	0x0108 = {8, 4}, // ETC_R
	0x0109 = {16, 4}, // ETC_RG
	0x010A = {8, 4}, // ETC_RGB_A1
	0x010B = {2, 1}, // D16
	0x010C = {4, 1}, // D24S8
	0x010D = {4, 1}, // D24F
	0x010E = {4, 1}, // D32F
	0x010F = {8, 1}, // D32FS8
}

tex_format :: proc(code: u16) -> (Tex_Format, bool) {
	if int(code) >= len(tex_formats) do return {}, false
	f := tex_formats[code]
	return f, f.bpb > 0
}

align_up :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

// Tamano de una textura copiable por D3D12: pitch de fila alineado a 256, slices a 512.
d3d12_footprint :: proc(w, h, mips, bpb, edge: int) -> int {
	total := 0
	for i in 0 ..< mips {
		shift := uint(i)
		bw := align_up(max(1, w >> shift), edge) / edge
		bh := align_up(max(1, h >> shift), edge) / edge
		total += align_up(align_up(max(1, bw) * bpb, 256) * max(1, bh), 512)
	}
	return total
}

FLAG_SRGB  :: u16(0x0001)
FLAG_CUBE  :: u16(0x0002)
FLAG_ARRAY :: u16(0x0004)

Texture_Info :: struct {
	w, h, depth, mips: int,
	format:   u16,
	bpb:      int,
	edge:     int,
	layers:   int,
	flags:    u16,
	expected: int, // 0 si el formato es desconocido
	actual:   int,
	ok:       bool,
}

// d = fichero completo; blob = payload ya descomprimido
texture_info :: proc(d: []u8, blob: []u8) -> (t: Texture_Info, known: bool) {
	t.w      = int(le16(d, 0x0C))
	t.h      = int(le16(d, 0x0E))
	t.depth  = int(le16(d, 0x10))
	t.mips   = int(le16(d, 0x12))
	t.format = le16(d, 0x14)
	t.flags  = le16(d, 0x16)
	f, k := tex_format(t.format)
	t.bpb, t.edge = f.bpb, f.edge
	t.layers = max(1, t.depth)
	if t.flags & FLAG_CUBE != 0 do t.layers *= 6
	t.actual = len(blob)
	if k {
		t.expected = d3d12_footprint(t.w, t.h, t.mips, t.bpb, t.edge) * t.layers
		t.ok = t.expected == t.actual
	}
	return t, k
}
