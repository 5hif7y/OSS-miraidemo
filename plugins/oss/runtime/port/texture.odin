package port

Tex_Format :: struct {
	bpb:  int,
	edge: int,
}

tex_formats := [0x110]Tex_Format{
	0x0000 = {0, 1},
	0x0001 = {1, 1},
	0x0002 = {2, 1},
	0x0004 = {4, 1},
	0x0005 = {4, 1},
	0x0006 = {2, 1},
	0x0007 = {4, 1},
	0x0008 = {2, 1},
	0x0009 = {4, 1},
	0x000A = {4, 1},
	0x0010 = {2, 1},
	0x0011 = {4, 1},
	0x0012 = {8, 1},
	0x0013 = {4, 1},
	0x0014 = {8, 1},
	0x0015 = {12, 1},
	0x0016 = {16, 1},
	0x0017 = {4, 1},
	0x0018 = {4, 1},
	0x0021 = {4, 1},
	0x0100 = {8, 4},
	0x0101 = {16, 4},
	0x0102 = {8, 4},
	0x0103 = {16, 4},
	0x0104 = {16, 4},
	0x0105 = {16, 4},
	0x0106 = {8, 4},
	0x0107 = {16, 4},
	0x0108 = {8, 4},
	0x0109 = {16, 4},
	0x010A = {8, 4},
	0x010B = {2, 1},
	0x010C = {4, 1},
	0x010D = {4, 1},
	0x010E = {4, 1},
	0x010F = {8, 1},
}

tex_format :: proc(code: u16) -> (Tex_Format, bool) {
	if int(code) >= len(tex_formats) do return {}, false
	f := tex_formats[code]
	return f, f.bpb > 0
}

align_up :: proc(v, a: int) -> int {
	return (v + a - 1) / a * a
}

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
	expected: int,
	actual:   int,
	ok:       bool,
}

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
