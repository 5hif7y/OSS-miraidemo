// Audio: .wem (Wwise Vorbis dentro de RIFF/WAVE) y .bnk (banco Wwise).
// Ver informe 26 y tools/audio_inspect.py.
package port

Wem_Info :: struct {
	ok:        bool,
	size:      int,
	fmt_tag:   u16, // 0xFFFF = Vorbis de Wwise
	channels:  int,
	rate:      int,
	avg_bytes: int,
	data:      int,
	chunks:    int,
}

wem_info :: proc(d: []u8) -> Wem_Info {
	w := Wem_Info{}
	if len(d) < 12 do return w
	if !(d[0] == 'R' && d[1] == 'I' && d[2] == 'F' && d[3] == 'F') do return w
	if !(d[8] == 'W' && d[9] == 'A' && d[10] == 'V' && d[11] == 'E') do return w
	w.size = len(d)
	pos := 12
	for pos + 8 <= len(d) {
		tag := d[pos:pos+4]
		size := int(le32(d, pos+4))
		body := pos + 8
		if body + size > len(d) do return w
		w.chunks += 1
		if tag[0]=='f' && tag[1]=='m' && tag[2]=='t' && tag[3]==' ' && size >= 14 {
			w.fmt_tag   = le16(d, body)
			w.channels  = int(le16(d, body+2))
			w.rate      = int(le32(d, body+4))
			w.avg_bytes = int(le32(d, body+8))
		} else if tag[0]=='d' && tag[1]=='a' && tag[2]=='t' && tag[3]=='a' {
			w.data = size
		}
		pos = body + size + (size & 1)
	}
	w.ok = w.fmt_tag == 0xFFFF && w.rate > 0 && w.data > 0
	return w
}

Bnk_Info :: struct {
	ok:        bool,
	bkhd_ver:  int,
	bank_id:   int,
	didx:      int, // numero de entradas de media indexadas
	didx_bytes: int,
	hirc:      int, // objetos de jerarquia
	data_bytes: int,
	chunks:    int,
}

bnk_info :: proc(d: []u8) -> Bnk_Info {
	b := Bnk_Info{}
	pos := 0
	for pos + 8 <= len(d) {
		tag := d[pos:pos+4]
		size := int(le32(d, pos+4))
		body := pos + 8
		if body + size > len(d) do return b
		b.chunks += 1
		switch {
		case tag[0]=='B' && tag[1]=='K' && tag[2]=='H' && tag[3]=='D' && size >= 12:
			b.bkhd_ver = int(le32(d, body))
			b.bank_id  = int(le32(d, body+4))
		case tag[0]=='D' && tag[1]=='I' && tag[2]=='D' && tag[3]=='X':
			b.didx = size / 12
			h := body
			for i in 0 ..< b.didx do b.didx_bytes += int(le32(d, h + 12*i + 8))
		case tag[0]=='D' && tag[1]=='A' && tag[2]=='T' && tag[3]=='A':
			b.data_bytes = size
		case tag[0]=='H' && tag[1]=='I' && tag[2]=='R' && tag[3]=='C' && size >= 4:
			b.hirc = int(le32(d, body))
		}
		pos = body + size
	}
	b.ok = b.bkhd_ver > 0 && pos == len(d)
	return b
}
