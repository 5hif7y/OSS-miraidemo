package port


@(private="file")
bc_u16 :: #force_inline proc "contextless" (s: [^]u8) -> u16 {
	return u16(s[0]) | u16(s[1]) << 8
}
@(private="file")
bc_u32 :: #force_inline proc "contextless" (s: [^]u8) -> u32 {
	return u32(bc_u16(s)) | u32(bc_u16(s[2:])) << 16
}
@(private="file")
bc_u64 :: #force_inline proc "contextless" (s: [^]u8) -> u64 {
	return u64(bc_u32(s)) | u64(bc_u32(s[4:])) << 32
}


bcdec_color_block :: proc "contextless" (src: [^]u8, dst: [^]u8, pitch: int, only_opaque_mode: bool) {
	ref_colors: [4]u32
	c0 := bc_u16(src)
	c1 := bc_u16(src[2:])

	r0 := (u32(c0) >> 11) & 0x1F
	g0 := (u32(c0) >> 5) & 0x3F
	b0 := u32(c0) & 0x1F
	r1 := (u32(c1) >> 11) & 0x1F
	g1 := (u32(c1) >> 5) & 0x3F
	b1 := u32(c1) & 0x1F

	r := (r0 * 527 + 23) >> 6
	g := (g0 * 259 + 33) >> 6
	b := (b0 * 527 + 23) >> 6
	ref_colors[0] = 0xFF000000 | (b << 16) | (g << 8) | r

	r = (r1 * 527 + 23) >> 6
	g = (g1 * 259 + 33) >> 6
	b = (b1 * 527 + 23) >> 6
	ref_colors[1] = 0xFF000000 | (b << 16) | (g << 8) | r

	if c0 > c1 || only_opaque_mode {
		r = ((2 * r0 + r1) * 351 + 61) >> 7
		g = ((2 * g0 + g1) * 2763 + 1039) >> 11
		b = ((2 * b0 + b1) * 351 + 61) >> 7
		ref_colors[2] = 0xFF000000 | (b << 16) | (g << 8) | r

		r = ((r0 + r1 * 2) * 351 + 61) >> 7
		g = ((g0 + g1 * 2) * 2763 + 1039) >> 11
		b = ((b0 + b1 * 2) * 351 + 61) >> 7
		ref_colors[3] = 0xFF000000 | (b << 16) | (g << 8) | r
	} else {
		r = ((r0 + r1) * 1053 + 125) >> 8
		g = ((g0 + g1) * 4145 + 1019) >> 11
		b = ((b0 + b1) * 1053 + 125) >> 8
		ref_colors[2] = 0xFF000000 | (b << 16) | (g << 8) | r
		ref_colors[3] = 0x00000000
	}

	color_indices := bc_u32(src[4:])
	row := dst
	for _ in 0 ..< 4 {
		for j in 0 ..< 4 {
			c := ref_colors[color_indices & 0x03]
			p := row[j * 4:]
			p[0] = u8(c); p[1] = u8(c >> 8); p[2] = u8(c >> 16); p[3] = u8(c >> 24)
			color_indices >>= 2
		}
		row = row[pitch:]
	}
}

bcdec_bc1 :: proc "contextless" (src: [^]u8, dst: [^]u8, pitch: int) {
	bcdec_color_block(src, dst, pitch, false)
}


@(private="file")
Bc_Bitstream :: struct {
	low, high: u64,
}

@(private="file")
rd :: #force_inline proc "contextless" (bs: ^Bc_Bitstream, num_bits: int) -> int {
	mask := u32((1 << uint(num_bits)) - 1)
	bits := u32(bs.low & u64(mask))
	bs.low >>= uint(num_bits)
	bs.low |= (bs.high & u64(mask)) << uint(64 - num_bits)
	bs.high >>= uint(num_bits)
	return int(bits)
}

@(private="file")
rdr :: proc "contextless" (bs: ^Bc_Bitstream, num_bits: int) -> int {
	bits := rd(bs, num_bits)
	result := 0
	for _ in 0 ..< num_bits {
		result <<= 1
		result |= bits & 1
		bits >>= 1
	}
	return result
}

@(private="file")
extend_sign :: #force_inline proc "contextless" (val: int, bits: int) -> int {
	s := uint(32 - bits)
	return int(transmute(i32)(u32(val) << s) >> s)
}

@(private="file")
transform_inverse :: proc "contextless" (val, a0, bits: int, is_signed: bool) -> int {
	v := (val + a0) & ((1 << uint(bits)) - 1)
	if is_signed do v = extend_sign(v, bits)
	return v
}

@(private="file")
unquantize :: proc "contextless" (val_in, bits: int, is_signed: bool) -> int {
	val := val_in
	unq := 0
	if !is_signed {
		if bits >= 15 {
			unq = val
		} else if val == 0 {
			unq = 0
		} else if val == (1 << uint(bits)) - 1 {
			unq = 0xFFFF
		} else {
			unq = ((val << 16) + 0x8000) >> uint(bits)
		}
	} else {
		if bits >= 16 {
			unq = val
		} else {
			s := false
			if val < 0 { s = true; val = -val }
			if val == 0 {
				unq = 0
			} else if val >= (1 << uint(bits - 1)) - 1 {
				unq = 0x7FFF
			} else {
				unq = ((val << 15) + 0x4000) >> uint(bits - 1)
			}
			if s do unq = -unq
		}
	}
	return unq
}

@(private="file")
interpolate :: #force_inline proc "contextless" (a, b: int, weights: []int, index: int) -> int {
	return (a * (64 - weights[index]) + b * weights[index] + 32) >> 6
}

@(private="file")
finish_unquantize :: proc "contextless" (val_in: int, is_signed: bool) -> u16 {
	val := val_in
	if !is_signed {
		return u16((val * 31) >> 6)
	}
	val = val < 0 ? -(((-val) * 31) >> 5) : (val * 31) >> 5
	s := 0
	if val < 0 { s = 0x8000; val = -val }
	return u16(s | val)
}

bcdec_half_to_float_quick :: proc "contextless" (half: u16) -> f32 {
	MAGIC_U :: u32(113 << 23)
	SHIFTED_EXP :: u32(0x7c00 << 13)
	o := u32(half & 0x7fff) << 13
	exp := SHIFTED_EXP & o
	o += (127 - 15) << 23
	if exp == SHIFTED_EXP {
		o += (128 - 16) << 23
	} else if exp == 0 {
		o += 1 << 23
		f := transmute(f32)o - transmute(f32)MAGIC_U
		o = transmute(u32)f
	}
	o |= u32(half & 0x8000) << 16
	return transmute(f32)o
}

@(private="file", rodata)
bc6_actual_bits_count := [4][14]int{
	{10, 7, 11, 11, 11, 9, 8, 8, 8, 6, 10, 11, 12, 16},
	{ 5, 6,  5,  4,  4, 5, 6, 5, 5, 6, 10,  9,  8,  4},
	{ 5, 6,  4,  5,  4, 5, 5, 6, 5, 6, 10,  9,  8,  4},
	{ 5, 6,  4,  4,  5, 5, 5, 5, 6, 6, 10,  9,  8,  4},
}

@(private="file", rodata)
bc6_partition_sets := [32][4][4]u8{
	{{128, 0,   1, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 0, 1, 129}},
	{{128, 0,   0, 1}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 0, 129}},
	{{128, 1,   1, 1}, {0, 1, 1, 1}, {  0, 1, 1, 1}, {0, 1, 1, 129}},
	{{128, 0,   0, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 1, 129}},
	{{128, 0,   1, 1}, {0, 1, 1, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 1}, {0, 0, 1, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 0, 1, 1}, {0, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 1}, {0, 0, 1, 129}},
	{{128, 0,   1, 1}, {0, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 1}, {0, 1, 1, 129}},
	{{128, 0,   0, 1}, {0, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  1, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {1, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 0}, {1, 1, 1, 129}},
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {  1, 1, 1, 0}, {1, 1, 1, 129}},
	{{128, 1, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 0}, {0, 0, 0,   0}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 1,   0}},
	{{128, 1, 129, 1}, {0, 0, 1, 1}, {  0, 0, 0, 1}, {0, 0, 0,   0}},
	{{128, 0, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 0}, {0, 0, 0,   0}},
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {129, 1, 0, 0}, {1, 1, 1,   0}},
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 0,   0}},
	{{128, 1,   1, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 0, 0, 129}},
	{{128, 0, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 0,   0}},
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 0,   0}},
	{{128, 1, 129, 0}, {0, 1, 1, 0}, {  0, 1, 1, 0}, {0, 1, 1,   0}},
	{{128, 0, 129, 1}, {0, 1, 1, 0}, {  0, 1, 1, 0}, {1, 1, 0,   0}},
	{{128, 0,   0, 1}, {0, 1, 1, 1}, {129, 1, 1, 0}, {1, 0, 0,   0}},
	{{128, 0,   0, 0}, {1, 1, 1, 1}, {129, 1, 1, 1}, {0, 0, 0,   0}},
	{{128, 1, 129, 1}, {0, 0, 0, 1}, {  1, 0, 0, 0}, {1, 1, 1,   0}},
	{{128, 0, 129, 1}, {1, 0, 0, 1}, {  1, 0, 0, 1}, {1, 1, 0,   0}},
}

@(private="file", rodata)
bc6_weight3 := [8]int{0, 9, 18, 27, 37, 46, 55, 64}
@(private="file", rodata)
bc6_weight4 := [16]int{0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64}

bcdec_bc6h_half :: proc "contextless" (src: [^]u8, dst: [^]u16, pitch: int, is_signed: bool) {
	bs := Bc_Bitstream{low = bc_u64(src), high = bc_u64(src[8:])}
	r, g, b: [4]int
	decompressed := dst

	mode := rd(&bs, 2)
	if mode > 1 {
		mode |= rd(&bs, 3) << 2
	}

	partition := 0

	switch mode {
	case 0b00:
		g[2] |= rd(&bs, 1) << 4
		b[2] |= rd(&bs, 1) << 4
		b[3] |= rd(&bs, 1) << 4
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 5)
		g[3] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 0

	case 0b01:
		g[2] |= rd(&bs, 1) << 5
		g[3] |= rd(&bs, 1) << 4
		g[3] |= rd(&bs, 1) << 5
		r[0] |= rd(&bs, 7)
		b[3] |= rd(&bs, 1)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 7)
		b[2] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 2
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 7)
		b[3] |= rd(&bs, 1) << 3
		b[3] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 6)
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 6)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 6)
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 6)
		r[3] |= rd(&bs, 6)
		partition = rd(&bs, 5)
		mode = 1

	case 0b00010:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 5)
		r[0] |= rd(&bs, 1) << 10
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 4)
		g[0] |= rd(&bs, 1) << 10
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 4)
		b[0] |= rd(&bs, 1) << 10
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 2

	case 0b00110:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 4)
		r[0] |= rd(&bs, 1) << 10
		g[3] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 5)
		g[0] |= rd(&bs, 1) << 10
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 4)
		b[0] |= rd(&bs, 1) << 10
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 4)
		b[3] |= rd(&bs, 1)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 4)
		g[2] |= rd(&bs, 1) << 4
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 3

	case 0b01010:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 4)
		r[0] |= rd(&bs, 1) << 10
		b[2] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 4)
		g[0] |= rd(&bs, 1) << 10
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 5)
		b[0] |= rd(&bs, 1) << 10
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 4)
		b[3] |= rd(&bs, 1) << 1
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 4)
		b[3] |= rd(&bs, 1) << 4
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 4

	case 0b01110:
		r[0] |= rd(&bs, 9)
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 9)
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 9)
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 5)
		g[3] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 5

	case 0b10010:
		r[0] |= rd(&bs, 8)
		g[3] |= rd(&bs, 1) << 4
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 8)
		b[3] |= rd(&bs, 1) << 2
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 8)
		b[3] |= rd(&bs, 1) << 3
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 6)
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 6)
		r[3] |= rd(&bs, 6)
		partition = rd(&bs, 5)
		mode = 6

	case 0b10110:
		r[0] |= rd(&bs, 8)
		b[3] |= rd(&bs, 1)
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 8)
		g[2] |= rd(&bs, 1) << 5
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 8)
		g[3] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 5)
		g[3] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 6)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 7

	case 0b11010:
		r[0] |= rd(&bs, 8)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 8)
		b[2] |= rd(&bs, 1) << 5
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 8)
		b[3] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 5)
		g[3] |= rd(&bs, 1) << 4
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 6)
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 2
		r[3] |= rd(&bs, 5)
		b[3] |= rd(&bs, 1) << 3
		partition = rd(&bs, 5)
		mode = 8

	case 0b11110:
		r[0] |= rd(&bs, 6)
		g[3] |= rd(&bs, 1) << 4
		b[3] |= rd(&bs, 1)
		b[3] |= rd(&bs, 1) << 1
		b[2] |= rd(&bs, 1) << 4
		g[0] |= rd(&bs, 6)
		g[2] |= rd(&bs, 1) << 5
		b[2] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 2
		g[2] |= rd(&bs, 1) << 4
		b[0] |= rd(&bs, 6)
		g[3] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 3
		b[3] |= rd(&bs, 1) << 5
		b[3] |= rd(&bs, 1) << 4
		r[1] |= rd(&bs, 6)
		g[2] |= rd(&bs, 4)
		g[1] |= rd(&bs, 6)
		g[3] |= rd(&bs, 4)
		b[1] |= rd(&bs, 6)
		b[2] |= rd(&bs, 4)
		r[2] |= rd(&bs, 6)
		r[3] |= rd(&bs, 6)
		partition = rd(&bs, 5)
		mode = 9

	case 0b00011:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 10)
		g[1] |= rd(&bs, 10)
		b[1] |= rd(&bs, 10)
		mode = 10

	case 0b00111:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 9)
		r[0] |= rd(&bs, 1) << 10
		g[1] |= rd(&bs, 9)
		g[0] |= rd(&bs, 1) << 10
		b[1] |= rd(&bs, 9)
		b[0] |= rd(&bs, 1) << 10
		mode = 11

	case 0b01011:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 8)
		r[0] |= rdr(&bs, 2) << 10
		g[1] |= rd(&bs, 8)
		g[0] |= rdr(&bs, 2) << 10
		b[1] |= rd(&bs, 8)
		b[0] |= rdr(&bs, 2) << 10
		mode = 12

	case 0b01111:
		r[0] |= rd(&bs, 10)
		g[0] |= rd(&bs, 10)
		b[0] |= rd(&bs, 10)
		r[1] |= rd(&bs, 4)
		r[0] |= rdr(&bs, 6) << 10
		g[1] |= rd(&bs, 4)
		g[0] |= rdr(&bs, 6) << 10
		b[1] |= rd(&bs, 4)
		b[0] |= rdr(&bs, 6) << 10
		mode = 13

	case:
		for _ in 0 ..< 4 {
			for j in 0 ..< 4 {
				decompressed[j * 3 + 0] = 0
				decompressed[j * 3 + 1] = 0
				decompressed[j * 3 + 2] = 0
			}
			decompressed = decompressed[pitch:]
		}
		return
	}

	num_partitions := mode >= 10 ? 0 : 1

	actual_bits0_mode := bc6_actual_bits_count[0][mode]
	if is_signed {
		r[0] = extend_sign(r[0], actual_bits0_mode)
		g[0] = extend_sign(g[0], actual_bits0_mode)
		b[0] = extend_sign(b[0], actual_bits0_mode)
	}

	if (mode != 9 && mode != 10) || is_signed {
		for i in 1 ..< (num_partitions + 1) * 2 {
			r[i] = extend_sign(r[i], bc6_actual_bits_count[1][mode])
			g[i] = extend_sign(g[i], bc6_actual_bits_count[2][mode])
			b[i] = extend_sign(b[i], bc6_actual_bits_count[3][mode])
		}
	}

	if mode != 9 && mode != 10 {
		for i in 1 ..< (num_partitions + 1) * 2 {
			r[i] = transform_inverse(r[i], r[0], actual_bits0_mode, is_signed)
			g[i] = transform_inverse(g[i], g[0], actual_bits0_mode, is_signed)
			b[i] = transform_inverse(b[i], b[0], actual_bits0_mode, is_signed)
		}
	}

	for i in 0 ..< (num_partitions + 1) * 2 {
		r[i] = unquantize(r[i], actual_bits0_mode, is_signed)
		g[i] = unquantize(g[i], actual_bits0_mode, is_signed)
		b[i] = unquantize(b[i], actual_bits0_mode, is_signed)
	}

	weights := mode >= 10 ? bc6_weight4[:] : bc6_weight3[:]
	for i in 0 ..< 4 {
		for j in 0 ..< 4 {
			partition_set := mode >= 10 ? ((i | j) != 0 ? 0 : 128) : int(bc6_partition_sets[partition][i][j])

			index_bits := mode >= 10 ? 4 : 3
			if partition_set & 0x80 != 0 do index_bits -= 1
			partition_set &= 0x01

			index := rd(&bs, index_bits)

			ep_i := partition_set * 2
			decompressed[j * 3 + 0] = finish_unquantize(interpolate(r[ep_i], r[ep_i + 1], weights, index), is_signed)
			decompressed[j * 3 + 1] = finish_unquantize(interpolate(g[ep_i], g[ep_i + 1], weights, index), is_signed)
			decompressed[j * 3 + 2] = finish_unquantize(interpolate(b[ep_i], b[ep_i + 1], weights, index), is_signed)
		}
		decompressed = decompressed[pitch:]
	}
}

bcdec_bc6h_float :: proc "contextless" (src: [^]u8, dst: [^]f32, pitch: int, is_signed: bool) {
	block: [16 * 3]u16
	bcdec_bc6h_half(src, raw_data(block[:]), 4 * 3, is_signed)
	k := 0
	decompressed := dst
	for _ in 0 ..< 4 {
		for j in 0 ..< 4 {
			decompressed[j * 3 + 0] = bcdec_half_to_float_quick(block[k]); k += 1
			decompressed[j * 3 + 1] = bcdec_half_to_float_quick(block[k]); k += 1
			decompressed[j * 3 + 2] = bcdec_half_to_float_quick(block[k]); k += 1
		}
		decompressed = decompressed[pitch:]
	}
}
