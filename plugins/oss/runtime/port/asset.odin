// Cabecera comun de los assets binarios (texture / compressed_mesh / shader).
// Ver reports/13, 19 y 20.
//
//   +0x00 u16 asset_type    0=texture 1=mesh 2=shader
//   +0x02 u16 asset_version (por tipo: mallas 16, shaders 66)
//   +0x04 u16 asset_flags   1=LZ4  2=SIN_CABECERA_INTERNA
//   +0x06 u16 header_size
//   +0x08 u32 uncompressed_size   == header_size + len(payload)
package port

Asset_Type :: enum u16 { Texture = 0, Mesh = 1, Shader = 2 }

Flags_LZ4 :: u16(1)
Flags_No_Inner_Header :: u16(2)

Asset_Header :: struct {
	kind:     Asset_Type,
	flags:    u16,
	version:  u16,
	hdr_size: u16,
	usize:    u32,
}

asset_header :: proc(d: []u8) -> (h: Asset_Header, ok: bool) {
	if len(d) < 12 do return {}, false
	h.kind     = Asset_Type(le16(d, 0))
	h.version  = le16(d, 2)   // +0x02 version, +0x04 flags (reports 13/20)
	h.flags    = le16(d, 4)
	h.hdr_size = le16(d, 6)
	h.usize    = le32(d, 8)
	return h, true
}

le16 :: proc(b: []u8, o: int) -> u16 {
	return u16(b[o]) | u16(b[o+1])<<8
}

// Payload ya descomprimido. Para assets sin LZ4 devuelve una vista del propio buffer.
asset_payload :: proc(d: []u8, h: Asset_Header, out: []u8) -> (blob: []u8, ok: bool) {
	if int(h.hdr_size) > len(d) do return nil, false
	raw := d[h.hdr_size:]
	if h.flags & Flags_LZ4 == 0 do return raw, true
	if out == nil do return nil, false
	n, code := lz4_decompress_block(raw, out)
	if code != LZ4_OK do return nil, false
	return out[:n], true
}

// Invariante medido en todo el corpus: uncompressed_size == header_size + len(payload descomprimido)
asset_size_ok :: proc(h: Asset_Header, blob_len: int) -> bool {
	return u64(h.usize) == u64(h.hdr_size) + u64(blob_len)
}
