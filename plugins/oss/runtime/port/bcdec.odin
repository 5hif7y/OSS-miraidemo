// Decodificadores de bloques BC1 y BC6H (sin signo y con signo), traducidos de C a Odin.
//
// Origen: bcdec by Sergii Kudlai (iOrange/bcdec), MIT / Unlicense.
//   https://github.com/iOrange/bcdec - bcdec.h v0.985 (BCDEC_VERSION_MINOR 985), "Copyright (c) 2022 Sergii Kudlai".
//   Copia local: externo/bcdec/bcdec.h + LICENSE (descargada el 2026-12-26; la copia no trae hash de commit).
//   Se elige la licencia MIT; el aviso de copyright y el texto de la licencia estan en externo/bcdec/LICENSE.
//
// Solo se portan bcdec_bc1 (via bcdec__color_block) y bcdec_bc6h_half / bcdec_bc6h_float con sus auxiliares.
// Traduccion fiel: misma extraccion de bits, mismas tablas, mismos coeficientes enteros; el cuerpo del switch de
// modos BC6H se tradujo mecanicamente (sed) desde el .h para no teclear a mano 246 lecturas de bits.
// Los "pitch" van en ELEMENTOS del destino (bytes en BC1, u16 en half, f32 en float), como en el original.
// La igualdad byte a byte con el C original se comprueba en `lightmap_check` (huellas FNV-1a; ver informe).
package port

// ---- auxiliares de lectura little-endian ----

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

// ---- BC1 ----

// bcdec__color_block: dst recibe 4x4 pixeles RGBA8 (0xAABBGGRR en memoria little-endian); pitch en bytes.
bcdec_color_block :: proc "contextless" (src: [^]u8, dst: [^]u8, pitch: int, only_opaque_mode: bool) {
	ref_colors: [4]u32 // 0xAABBGGRR
	c0 := bc_u16(src)
	c1 := bc_u16(src[2:])

	// desempaquetar 565
	r0 := (u32(c0) >> 11) & 0x1F
	g0 := (u32(c0) >> 5) & 0x3F
	b0 := u32(c0) & 0x1F
	r1 := (u32(c1) >> 11) & 0x1F
	g1 := (u32(c1) >> 5) & 0x3F
	b1 := u32(c1) & 0x1F

	// 565 -> 888
	r := (r0 * 527 + 23) >> 6
	g := (g0 * 259 + 33) >> 6
	b := (b0 * 527 + 23) >> 6
	ref_colors[0] = 0xFF000000 | (b << 16) | (g << 8) | r

	r = (r1 * 527 + 23) >> 6
	g = (g1 * 259 + 33) >> 6
	b = (b1 * 527 + 23) >> 6
	ref_colors[1] = 0xFF000000 | (b << 16) | (g << 8) | r

	if c0 > c1 || only_opaque_mode { // modo BC1 normal: color_2 = 2/3 c0 + 1/3 c1, color_3 = 1/3 c0 + 2/3 c1
		r = ((2 * r0 + r1) * 351 + 61) >> 7
		g = ((2 * g0 + g1) * 2763 + 1039) >> 11
		b = ((2 * b0 + b1) * 351 + 61) >> 7
		ref_colors[2] = 0xFF000000 | (b << 16) | (g << 8) | r

		r = ((r0 + r1 * 2) * 351 + 61) >> 7
		g = ((g0 + g1 * 2) * 2763 + 1039) >> 11
		b = ((b0 + b1 * 2) * 351 + 61) >> 7
		ref_colors[3] = 0xFF000000 | (b << 16) | (g << 8) | r
	} else { // modo BC1A: color_2 = 1/2 c0 + 1/2 c1, color_3 = 0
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

// ---- BC6H ----

@(private="file")
Bc_Bitstream :: struct {
	low, high: u64,
}

@(private="file")
rd :: #force_inline proc "contextless" (bs: ^Bc_Bitstream, num_bits: int) -> int {
	mask := u32((1 << uint(num_bits)) - 1)
	bits := u32(bs.low & u64(mask)) // los N bits bajos
	bs.low >>= uint(num_bits)
	bs.low |= (bs.high & u64(mask)) << uint(64 - num_bits) // los N bits bajos de "high" pasan arriba de "low"
	bs.high >>= uint(num_bits)
	return int(bits)
}

// lectura con los bits invertidos (la usa BC6H en los modos 13 y 14)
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

// extension de signo como en C sobre int de 32 bits: (val << (32-bits)) >> (32-bits)
@(private="file")
extend_sign :: #force_inline proc "contextless" (val: int, bits: int) -> int {
	s := uint(32 - bits)
	return int(transmute(i32)(u32(val) << s) >> s)
}

@(private="file")
transform_inverse :: proc "contextless" (val, a0, bits: int, is_signed: bool) -> int {
	// si la precision de A0 es p bits: B0 = (B0 + A0) & ((1 << p) - 1)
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
		return u16((val * 31) >> 6) // escala la magnitud por 31/64
	}
	val = val < 0 ? -(((-val) * 31) >> 5) : (val * 31) >> 5 // escala la magnitud por 31/32
	s := 0
	if val < 0 { s = 0x8000; val = -val }
	return u16(s | val)
}

// half_to_float_fast4 modificado (https://gist.github.com/rygorous/2144712), como en bcdec
bcdec_half_to_float_quick :: proc "contextless" (half: u16) -> f32 {
	MAGIC_U :: u32(113 << 23)
	SHIFTED_EXP :: u32(0x7c00 << 13) // mascara del exponente tras el desplazamiento
	o := u32(half & 0x7fff) << 13 // bits de exponente y mantisa
	exp := SHIFTED_EXP & o
	o += (127 - 15) << 23 // ajuste de exponente
	if exp == SHIFTED_EXP { // Inf/NaN
		o += (128 - 16) << 23
	} else if exp == 0 { // cero / subnormal
		o += 1 << 23
		f := transmute(f32)o - transmute(f32)MAGIC_U // renormalizar
		o = transmute(u32)f
	}
	o |= u32(half & 0x8000) << 16 // signo
	return transmute(f32)o
}

@(private="file", rodata)
bc6_actual_bits_count := [4][14]int{
	{10, 7, 11, 11, 11, 9, 8, 8, 8, 6, 10, 11, 12, 16}, //  W
	{ 5, 6,  5,  4,  4, 5, 6, 5, 5, 6, 10,  9,  8,  4}, // dR
	{ 5, 6,  4,  5,  4, 5, 5, 6, 5, 6, 10,  9,  8,  4}, // dG
	{ 5, 6,  4,  4,  5, 5, 5, 5, 6, 6, 10,  9,  8,  4}, // dB
}

// 32 particiones de dos regiones; cada indice de "fix-up" lleva el bit alto puesto
@(private="file", rodata)
bc6_partition_sets := [32][4][4]u8{
	{{128, 0,   1, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 0, 1, 129}}, //  0
	{{128, 0,   0, 1}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 0, 129}}, //  1
	{{128, 1,   1, 1}, {0, 1, 1, 1}, {  0, 1, 1, 1}, {0, 1, 1, 129}}, //  2
	{{128, 0,   0, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 1, 1, 129}}, //  3
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 1, 129}}, //  4
	{{128, 0,   1, 1}, {0, 1, 1, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}}, //  5
	{{128, 0,   0, 1}, {0, 0, 1, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}}, //  6
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 0, 1, 1}, {0, 1, 1, 129}}, //  7
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 1}, {0, 0, 1, 129}}, //  8
	{{128, 0,   1, 1}, {0, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}}, //  9
	{{128, 0,   0, 0}, {0, 0, 0, 1}, {  0, 1, 1, 1}, {1, 1, 1, 129}}, // 10
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 1}, {0, 1, 1, 129}}, // 11
	{{128, 0,   0, 1}, {0, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}}, // 12
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  1, 1, 1, 1}, {1, 1, 1, 129}}, // 13
	{{128, 0,   0, 0}, {1, 1, 1, 1}, {  1, 1, 1, 1}, {1, 1, 1, 129}}, // 14
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {  0, 0, 0, 0}, {1, 1, 1, 129}}, // 15
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {  1, 1, 1, 0}, {1, 1, 1, 129}}, // 16
	{{128, 1, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 0}, {0, 0, 0,   0}}, // 17
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 1,   0}}, // 18
	{{128, 1, 129, 1}, {0, 0, 1, 1}, {  0, 0, 0, 1}, {0, 0, 0,   0}}, // 19
	{{128, 0, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 0}, {0, 0, 0,   0}}, // 20
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {129, 1, 0, 0}, {1, 1, 1,   0}}, // 21
	{{128, 0,   0, 0}, {0, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 0,   0}}, // 22
	{{128, 1,   1, 1}, {0, 0, 1, 1}, {  0, 0, 1, 1}, {0, 0, 0, 129}}, // 23
	{{128, 0, 129, 1}, {0, 0, 0, 1}, {  0, 0, 0, 1}, {0, 0, 0,   0}}, // 24
	{{128, 0,   0, 0}, {1, 0, 0, 0}, {129, 0, 0, 0}, {1, 1, 0,   0}}, // 25
	{{128, 1, 129, 0}, {0, 1, 1, 0}, {  0, 1, 1, 0}, {0, 1, 1,   0}}, // 26
	{{128, 0, 129, 1}, {0, 1, 1, 0}, {  0, 1, 1, 0}, {1, 1, 0,   0}}, // 27
	{{128, 0,   0, 1}, {0, 1, 1, 1}, {129, 1, 1, 0}, {1, 0, 0,   0}}, // 28
	{{128, 0,   0, 0}, {1, 1, 1, 1}, {129, 1, 1, 1}, {0, 0, 0,   0}}, // 29
	{{128, 1, 129, 1}, {0, 0, 0, 1}, {  1, 0, 0, 0}, {1, 1, 1,   0}}, // 30
	{{128, 0, 129, 1}, {1, 0, 0, 1}, {  1, 0, 0, 1}, {1, 1, 0,   0}}, // 31
}

@(private="file", rodata)
bc6_weight3 := [8]int{0, 9, 18, 27, 37, 46, 55, 64}
@(private="file", rodata)
bc6_weight4 := [16]int{0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64}

// bcdec_bc6h_half: dst recibe 4x4 pixeles RGB de 3 x u16 (half); pitch en u16 por fila.
bcdec_bc6h_half :: proc "contextless" (src: [^]u8, dst: [^]u16, pitch: int, is_signed: bool) {
	bs := Bc_Bitstream{low = bc_u64(src), high = bc_u64(src[8:])}
	r, g, b: [4]int // wxyz
	decompressed := dst

	mode := rd(&bs, 2)
	if mode > 1 {
		mode |= rd(&bs, 3) << 2
	}

	// los modos >= 11 (10 en este codigo) usan la particion 0; los demas la leen del flujo
	partition := 0

	switch mode {
	/* mode 1 */
	case 0b00:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 75 bits (10.555, 10.555, 10.555) */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 5)  /* rx[4:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 5)  /* gx[4:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 5)  /* bx[4:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 5)  /* ry[4:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 5)  /* rz[4:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 0

	/* mode 2 */
	case 0b01:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 75 bits (7666, 7666, 7666) */
		g[2] |= rd(&bs, 1) << 5  /* gy[5]   */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[3] |= rd(&bs, 1) << 5  /* gz[5]   */
		r[0] |= rd(&bs, 7)  /* rw[6:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 7)  /* gw[6:0] */
		b[2] |= rd(&bs, 1) << 5  /* by[5]   */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 7)  /* bw[6:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		b[3] |= rd(&bs, 1) << 5  /* bz[5]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 6)  /* rx[5:0] */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 6)  /* gx[5:0] */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 6)  /* bx[5:0] */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 6)  /* ry[5:0] */
		r[3] |= rd(&bs, 6)  /* rz[5:0] */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 1

	/* mode 3 */
	case 0b00010:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (11.555, 11.444, 11.444) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 5)  /* rx[4:0] */
		r[0] |= rd(&bs, 1) << 10  /* rw[10]  */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 4)  /* gx[3:0] */
		g[0] |= rd(&bs, 1) << 10  /* gw[10]  */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 4)  /* bx[3:0] */
		b[0] |= rd(&bs, 1) << 10  /* bw[10]  */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 5)  /* ry[4:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 5)  /* rz[4:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 2

	/* mode 4 */
	case 0b00110:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (11.444, 11.555, 11.444) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 4)  /* rx[3:0] */
		r[0] |= rd(&bs, 1) << 10  /* rw[10]  */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 5)  /* gx[4:0] */
		g[0] |= rd(&bs, 1) << 10  /* gw[10]  */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 4)  /* bx[3:0] */
		b[0] |= rd(&bs, 1) << 10  /* bw[10]  */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 4)  /* ry[3:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 4)  /* rz[3:0] */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 3

	/* mode 5 */
	case 0b01010:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (11.444, 11.444, 11.555) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 4)  /* rx[3:0] */
		r[0] |= rd(&bs, 1) << 10  /* rw[10]  */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 4)  /* gx[3:0] */
		g[0] |= rd(&bs, 1) << 10  /* gw[10]  */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 5)  /* bx[4:0] */
		b[0] |= rd(&bs, 1) << 10  /* bw[10]  */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 4)  /* ry[3:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 4)  /* rz[3:0] */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 4

	/* mode 6 */
	case 0b01110:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (9555, 9555, 9555) */
		r[0] |= rd(&bs, 9)  /* rw[8:0] */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 9)  /* gw[8:0] */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 9)  /* bw[8:0] */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 5)  /* rx[4:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 5)  /* gx[4:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gx[3:0] */
		b[1] |= rd(&bs, 5)  /* bx[4:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 5)  /* ry[4:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 5)  /* rz[4:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 5

	/* mode 7 */
	case 0b10010:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (8666, 8555, 8555) */
		r[0] |= rd(&bs, 8)  /* rw[7:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 8)  /* gw[7:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 8)  /* bw[7:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 6)  /* rx[5:0] */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 5)  /* gx[4:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 5)  /* bx[4:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 6)  /* ry[5:0] */
		r[3] |= rd(&bs, 6)  /* rz[5:0] */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 6

	/* mode 8 */
	case 0b10110:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (8555, 8666, 8555) */
		r[0] |= rd(&bs, 8)  /* rw[7:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 8)  /* gw[7:0] */
		g[2] |= rd(&bs, 1) << 5  /* gy[5]   */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 8)  /* bw[7:0] */
		g[3] |= rd(&bs, 1) << 5  /* gz[5]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 5)  /* rx[4:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 6)  /* gx[5:0] */
		g[3] |= rd(&bs, 4)  /* zx[3:0] */
		b[1] |= rd(&bs, 5)  /* bx[4:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 5)  /* ry[4:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 5)  /* rz[4:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 7

	/* mode 9 */
	case 0b11010:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (8555, 8555, 8666) */
		r[0] |= rd(&bs, 8)  /* rw[7:0] */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 8)  /* gw[7:0] */
		b[2] |= rd(&bs, 1) << 5  /* by[5]   */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 8)  /* bw[7:0] */
		b[3] |= rd(&bs, 1) << 5  /* bz[5]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 5)  /* bw[4:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 5)  /* gx[4:0] */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 6)  /* bx[5:0] */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 5)  /* ry[4:0] */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		r[3] |= rd(&bs, 5)  /* rz[4:0] */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 8

	/* mode 10 */
	case 0b11110:
		/* Partitition indices: 46 bits
		   Partition: 5 bits
		   Color Endpoints: 72 bits (6666, 6666, 6666) */
		r[0] |= rd(&bs, 6)  /* rw[5:0] */
		g[3] |= rd(&bs, 1) << 4  /* gz[4]   */
		b[3] |= rd(&bs, 1)  /* bz[0]   */
		b[3] |= rd(&bs, 1) << 1  /* bz[1]   */
		b[2] |= rd(&bs, 1) << 4  /* by[4]   */
		g[0] |= rd(&bs, 6)  /* gw[5:0] */
		g[2] |= rd(&bs, 1) << 5  /* gy[5]   */
		b[2] |= rd(&bs, 1) << 5  /* by[5]   */
		b[3] |= rd(&bs, 1) << 2  /* bz[2]   */
		g[2] |= rd(&bs, 1) << 4  /* gy[4]   */
		b[0] |= rd(&bs, 6)  /* bw[5:0] */
		g[3] |= rd(&bs, 1) << 5  /* gz[5]   */
		b[3] |= rd(&bs, 1) << 3  /* bz[3]   */
		b[3] |= rd(&bs, 1) << 5  /* bz[5]   */
		b[3] |= rd(&bs, 1) << 4  /* bz[4]   */
		r[1] |= rd(&bs, 6)  /* rx[5:0] */
		g[2] |= rd(&bs, 4)  /* gy[3:0] */
		g[1] |= rd(&bs, 6)  /* gx[5:0] */
		g[3] |= rd(&bs, 4)  /* gz[3:0] */
		b[1] |= rd(&bs, 6)  /* bx[5:0] */
		b[2] |= rd(&bs, 4)  /* by[3:0] */
		r[2] |= rd(&bs, 6)  /* ry[5:0] */
		r[3] |= rd(&bs, 6)  /* rz[5:0] */
		partition = rd(&bs, 5)  /* d[4:0]  */
		mode = 9

	/* mode 11 */
	case 0b00011:
		/* Partitition indices: 63 bits
		   Partition: 0 bits
		   Color Endpoints: 60 bits (10.10, 10.10, 10.10) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 10)  /* rx[9:0] */
		g[1] |= rd(&bs, 10)  /* gx[9:0] */
		b[1] |= rd(&bs, 10)  /* bx[9:0] */
		mode = 10

	/* mode 12 */
	case 0b00111:
		/* Partitition indices: 63 bits
		   Partition: 0 bits
		   Color Endpoints: 60 bits (11.9, 11.9, 11.9) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 9)  /* rx[8:0] */
		r[0] |= rd(&bs, 1) << 10  /* rw[10]  */
		g[1] |= rd(&bs, 9)  /* gx[8:0] */
		g[0] |= rd(&bs, 1) << 10  /* gw[10]  */
		b[1] |= rd(&bs, 9)  /* bx[8:0] */
		b[0] |= rd(&bs, 1) << 10  /* bw[10]  */
		mode = 11

	/* mode 13 */
	case 0b01011:
		/* Partitition indices: 63 bits
		   Partition: 0 bits
		   Color Endpoints: 60 bits (12.8, 12.8, 12.8) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 8)  /* rx[7:0] */
		r[0] |= rdr(&bs, 2) << 10  /* rx[10:11] */
		g[1] |= rd(&bs, 8)  /* gx[7:0] */
		g[0] |= rdr(&bs, 2) << 10  /* gx[10:11] */
		b[1] |= rd(&bs, 8)  /* bx[7:0] */
		b[0] |= rdr(&bs, 2) << 10  /* bx[10:11] */
		mode = 12

	/* mode 14 */
	case 0b01111:
		/* Partitition indices: 63 bits
		   Partition: 0 bits
		   Color Endpoints: 60 bits (16.4, 16.4, 16.4) */
		r[0] |= rd(&bs, 10)  /* rw[9:0] */
		g[0] |= rd(&bs, 10)  /* gw[9:0] */
		b[0] |= rd(&bs, 10)  /* bw[9:0] */
		r[1] |= rd(&bs, 4)  /* rx[3:0] */
		r[0] |= rdr(&bs, 6) << 10  /* rw[10:15] */
		g[1] |= rd(&bs, 4)  /* gx[3:0] */
		g[0] |= rdr(&bs, 6) << 10  /* gw[10:15] */
		b[1] |= rd(&bs, 4)  /* bx[3:0] */
		b[0] |= rdr(&bs, 6) << 10  /* bw[10:15] */
		mode = 13

	case:
		// Modos 10011, 10111, 11011 y 11111: reservados. El bloque sale todo a cero.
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

	// El modo 11 (como el 10) no usa deltas: guarda los dos extremos explicitos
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
			// el indice de fix-up va con un bit menos; el de la region 0 es siempre el indice 0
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

// bcdec_bc6h_float: dst recibe 4x4 pixeles RGB de 3 x f32; pitch en f32 por fila.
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
