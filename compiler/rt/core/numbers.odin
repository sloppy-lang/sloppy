package core

import "base:intrinsics"
import "core:math"

import "../abi"
import "../libc"

// Numbers as text, and back.

@(private)
is_digit :: #force_inline proc "contextless" (c: u8) -> bool {return c - '0' < 10}

// A whole number's digits, at the end of `room`. By hand, as snprintf costs about 20 ns a number, and a route can show dozens.
@(private)
digits_of :: #force_inline proc "contextless" (room: ^[20]u8, value: u64) -> []u8 {
	at, left := len(room), value
	for {
		at -= 1
		room[at] = '0' + u8(left % 10)
		left /= 10
		if left == 0 do return room[at:]
	}
}

@(private)
signed_digits_of :: #force_inline proc "contextless" (room: ^[20]u8, value: i64) -> []u8 {
	if value >= 0 do return digits_of(room, u64(value))
	at := len(room) - len(digits_of(room, 0 - u64(value))) - 1
	room[at] = '-'
	return room[at:]
}

@(export)
sl_b_uint :: proc "c" (b: ^abi.Builder, value: u64) {
	room: [20]u8 = ---
	write_text(b, string(digits_of(&room, value)))
}

@(export)
sl_b_int :: proc "c" (b: ^abi.Builder, value: i64) {
	room: [20]u8 = ---
	write_text(b, string(signed_digits_of(&room, value)))
}

// The shortest digits that read back as the same value. Right next to a power of two it can be one digit more than there could be, but it always reads back
// exactly. The very large and the very small, which `float_digits` leaves, try 15, 16 and 17 digits.
@(export)
sl_b_float :: proc "c" (b: ^abi.Builder, value: f64) {
	if digits, exponent, found := float_digits(abs(value)); found {
		room: [20]u8 = ---
		write_float(b, math.sign_bit(value), digits_of(&room, digits), exponent)
		return
	}
	if write_not_a_number(b, value) do return
	text: [64]u8 = ---
	// Up to 15 digits always survive the trip, so 15 is the shortest and only needs its zeros dropped. Subnormals have fewer.
	for precision := abs(value) < math.F64_MIN ? i32(0) : 14; precision <= 16; precision += 1 {
		libc.snprintf(raw_data(&text), len(text), "%.*e", precision, value)
		if libc.strtod(cstring(raw_data(&text)), nil) == value do break
	}
	write_printed(b, text[:])
}

@(export)
sl_b_f32 :: proc "c" (b: ^abi.Builder, value: f32) {
	if write_not_a_number(b, f64(value)) do return
	text: [64]u8 = ---
	for precision := abs(value) < math.F32_MIN ? i32(0) : 5; precision <= 8; precision += 1 {
		libc.snprintf(raw_data(&text), len(text), "%.*e", precision, f64(value))
		if libc.strtof(cstring(raw_data(&text)), nil) == value do break
	}
	write_printed(b, text[:])
}

// NaN, whose sign means nothing, and the infinities.
@(private = "file")
write_not_a_number :: proc "contextless" (b: ^abi.Builder, value: f64) -> bool {
	if math.is_nan(value) do write_text(b, "nan")
	else if math.is_inf(value) do write_text(b, value < 0 ? "-inf" : "inf")
	else do return false
	return true
}

// From snprintf's `-d.ddde+xx`.
@(private = "file")
write_printed :: proc "contextless" (b: ^abi.Builder, printed: []u8) {
	digits: [20]u8 = ---
	count, at := 0, 0
	for ; printed[at] != 'e'; at += 1 do if is_digit(printed[at]) {
		digits[count] = printed[at]
		count += 1
	}
	for count > 1 && digits[count - 1] == '0' do count -= 1
	exponent := 0
	for c in printed[at + 2:] {
		if !is_digit(c) do break
		exponent = exponent * 10 + int(c - '0')
	}
	write_float(b, printed[0] == '-', digits[:count], printed[at + 1] == '-' ? -exponent : exponent)
}

// Plain from 1e-6 up to 1e21, and otherwise with an exponent. A whole number keeps its `.0`, so a float never reads as an `int`. The last of the digits isn't a
// zero unless it's the only one, and the first is worth ten to the `exponent`.
@(private = "file")
write_float :: proc "contextless" (b: ^abi.Builder, negative: bool, digits: []u8, exponent: int) {
	ZEROS := "00000000000000000000"
	digits := string(digits)
	if negative do write_text(b, "-")
	switch {
	case exponent < -6 || exponent >= 21:
		write_text(b, digits[:1])
		if len(digits) > 1 {
			write_text(b, ".")
			write_text(b, digits[1:])
		}
		write_text(b, exponent < 0 ? "e-" : "e+")
		sl_b_uint(b, u64(abs(exponent)))
	case exponent < 0:
		write_text(b, "0.")
		write_text(b, ZEROS[:-exponent - 1])
		write_text(b, digits)
	case exponent + 1 >= len(digits):
		write_text(b, digits)
		write_text(b, ZEROS[:exponent + 1 - len(digits)])
		write_text(b, ".0")
	case:
		write_text(b, digits[:exponent + 1])
		write_text(b, ".")
		write_text(b, digits[exponent + 1:])
	}
}

// The digits of a `value` that isn't negative, without zeros at the end, and what power of ten the first is worth: 15 of them, or 16 or 17 where fewer don't
// read back as it. This is exact, so they're the ones that snprintf and strtod would find, for a small part of the work. From 1e-10 up to 1e17, a float times
// the power of ten that leaves 17 digits before the point is a whole number over a power of two, and both fit in 128 bits. Outside that, it isn't `found`.
@(private = "file")
float_digits :: proc "contextless" (value: f64) -> (digits: u64, exponent: int, found: bool) {
	@(static, rodata)
	FIVES := [28]u64 {
		1, 5, 25, 125, 625, 3125, 15625, 78125, 390625, 1953125, 9765625, 48828125, 244140625, 1220703125, 6103515625, 30517578125, 152587890625, 762939453125,
		3814697265625, 19073486328125, 95367431640625, 476837158203125, 2384185791015625, 11920928955078125, 59604644775390625, 298023223876953125,
		1490116119384765625, 7450580596923828125,
	}
	TOP :: u64(1) << 52
	LIMIT :: u64(100_000_000_000_000_000)
	if !(value >= 1e-10 && value < 1e17) do return 0, 0, value == 0
	bits := transmute(u64)value
	whole := bits & (TOP - 1) | TOP
	power := int(bits >> 52) - 1075 // `value` is `whole` times two to this
	scaled: u128
	before: u64 // the point: `scaled` is over two to the `shift`
	shift: uint
	first := (power + 52) * 78913 >> 18 // 78913 / 2^18 is the logarithm of 2, so this is the first digit's power of ten, or one less
	for ;; first += 1 {
		scaled = u128(whole) * u128(FIVES[16 - first]) << 8
		shift = uint(8 - power - (16 - first))
		before = u64(scaled >> shift)
		if before < LIMIT do break
	}
	// What's nearer to this than to the next float reads back as it, and so does what's half way if its last bit is 0. The one below a power of two is only
	// half as far off as the one above.
	above := u128(FIVES[16 - first]) << 7
	below := whole == TOP ? above / 2 : above
	for unit := u64(100);; unit /= 10 {
		count := before / unit
		step := u128(unit) << shift
		rest := scaled - u128(count) * step
		up := rest > step / 2 || rest == step / 2 && count % 2 == 1
		off, reach := up ? step - rest : rest, up ? above : below
		if unit > 1 && (off > reach || off == reach && whole % 2 == 1) do continue
		count += u64(up)
		if count == LIMIT / unit do first += 1
		if count % 1_0000_0000 == 0 do count /= 1_0000_0000
		if count % 1_0000 == 0 do count /= 1_0000
		if count % 100 == 0 do count /= 100
		if count % 10 == 0 do count /= 10
		return count, first, true
	}
}

// Rounds the exact binary value, with exact ties going to the even digit, so 2.5 with no digits is `2`.
@(export)
sl_float_fixed :: proc "c" (value: f64, digits: i64) -> ^abi.String {
	if digits < 0 || digits > 1000 {
		why: [64]u8 = ---
		libc.snprintf(raw_data(&why), len(why), "%lld digits is out of range", digits)
		fail(sl_where, cstring(raw_data(&why)))
		return sl_string_copy(nil, 0)
	}
	value := math.is_nan(value) ? abs(value) : value // its sign means nothing, and dividing on x86 gives one
	short: [64]u8 = ---
	length := int(libc.snprintf(raw_data(&short), len(short), "%.*f", i32(digits), value))
	if length < len(short) do return sl_string_copy(raw_data(&short), i64(length))
	text := ([^]u8)(sl_buf_alloc(uint(length + 1)))
	if text == nil do libc.abort()
	libc.snprintf(text, uint(length + 1), "%.*f", i32(digits), value)
	return sl_string_take(text, i64(length))
}

// In lower case, with a `-` if it's negative.
@(export)
sl_int_radix :: proc "c" (value, radix: i64) -> ^abi.String {
	if !radix_fits(radix) do return sl_string_copy(nil, 0)
	DIGITS := "0123456789abcdefghijklmnopqrstuvwxyz"
	text: [65]u8 = --- // 64 binary digits and a sign
	at, left := len(text), value < 0 ? 0 - u64(value) : u64(value)
	for {
		at -= 1
		text[at] = DIGITS[left % u64(radix)]
		left /= u64(radix)
		if left == 0 do break
	}
	if value < 0 {
		at -= 1
		text[at] = '-'
	}
	return sl_string_copy(&text[at], i64(len(text) - at))
}

@(private = "file")
radix_fits :: proc "contextless" (radix: i64) -> bool {
	if radix >= 2 && radix <= 36 do return true
	why: [96]u8 = ---
	libc.snprintf(raw_data(&why), len(why), "a radix of %lld is out of range: it goes from 2 to 36", radix)
	fail(sl_where, cstring(raw_data(&why)))
	return false
}

// What a digit of some radix is worth, up to 35 for a `z`, in either case. Anything else is past them all.
@(private = "file")
digit_of :: #force_inline proc "contextless" (c: u8) -> u8 {
	if c - '0' < 10 do return c - '0'
	letter := (c | 0x20) - 'a'
	return letter < 26 ? letter + 10 : 36
}

// The whole text has to be a number: a sign, which needn't be there, and digits of the radix, in either case. So no spaces, no `0x`, nothing after it and no
// overflow.
@(export)
sl_string_to_int :: proc "c" (s: ^abi.String, radix: i64, out: ^i64) -> bool {
	if !radix_fits(radix) do return false
	text := bytes_of(s)
	negative := len(text) > 0 && text[0] == '-'
	if negative || len(text) > 0 && text[0] == '+' do text = text[1:]
	if len(text) == 0 do return false
	value: i64
	for c in text {
		digit := i64(digit_of(c))
		if digit >= radix do return false
		// Built downwards, as the most negative number has no positive counterpart.
		over: bool
		value, over = intrinsics.overflow_mul(value, radix)
		if over do return false
		value, over = intrinsics.overflow_sub(value, digit)
		if over do return false
	}
	if !negative {
		if value == min(i64) do return false
		value = -value
	}
	out^ = value
	return true
}

// Decimal only, and the `nan`, `inf` and `-inf` that a float's text is. strtod takes hex and other spellings of those too, so the shape is checked first. Too
// big is refused, and too small becomes 0.
@(export)
sl_string_to_float :: proc "c" (s: ^abi.String, out: ^f64) -> bool {
	switch text_of(s) {
	case "nan": out^ = 0h7ff80000_00000000 // as strtod has it. `math.nan_f64` has its last bit set too, and `float.bits` would say so
	case "inf": out^ = math.inf_f64(1)
	case "-inf": out^ = math.inf_f64(-1)
	case:
		if !is_decimal(bytes_of(s)) do return false
		out^ = float_of(bytes_of(s))
		return !math.is_inf(out^)
	}
	return true
}

@(private = "file")
is_decimal :: proc "contextless" (text: []u8) -> bool {
	past_sign :: proc "contextless" (text: []u8) -> []u8 {
		return len(text) > 0 && (text[0] == '-' || text[0] == '+') ? text[1:] : text
	}
	past_digits :: proc "contextless" (text: []u8) -> (rest: []u8, any: bool) {
		at := 0
		for at < len(text) && is_digit(text[at]) do at += 1
		return text[at:], at > 0
	}
	rest, whole := past_digits(past_sign(text))
	places, power := false, true
	if len(rest) > 0 && rest[0] == '.' do rest, places = past_digits(rest[1:])
	if len(rest) > 0 && (rest[0] == 'e' || rest[0] == 'E') do rest, power = past_digits(past_sign(rest[1:]))
	return (whole || places) && power && len(rest) == 0
}

// The nearest float to a number whose shape has been checked, with something after it that isn't part of one. Infinite if it's too big.
@(private)
float_of :: #force_inline proc "contextless" (text: []u8) -> f64 {
	if value, short := short_float_of(text); short do return value
	return libc.strtod(cstring(raw_data(text)), nil)
}

// The nearest float, if that takes one rounding: whole numbers up to 2^53 and powers of ten up to 10^22 are floats exactly, so one times or divided by the
// other rounds as strtod does, at a tenth of the work. A number that's too long for that isn't read to find out, as one with all the digits a float can have
// never fits.
@(private = "file")
short_float_of :: proc "contextless" (text: []u8) -> (value: f64, short: bool) {
	@(static, rodata)
	TENS := [23]f64{1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11, 1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22}
	at, point := 0, -1
	negative := text[0] == '-'
	if negative || text[0] == '+' do at = 1
	for ; at < len(text) && (text[at] == '0' || text[at] == '.'); at += 1 do if text[at] == '.' do point = at
	if len(text) - at > (point >= 0 ? 16 : 17) do return
	digits: u64
	for ; at < len(text) && text[at] | 0x20 != 'e'; at += 1 {
		if text[at] == '.' do point = at
		else do digits = digits * 10 + u64(text[at] - '0')
	}
	power := i64(point >= 0 ? point + 1 - at : 0)
	if at < len(text) {
		at += 1
		below := text[at] == '-'
		if below || text[at] == '+' do at += 1
		n: i64 // of up to 15 digits, which is more than an `int` has on WebAssembly
		for c in text[at:] do n = n * 10 + i64(c - '0')
		power += below ? -n : n
	}
	if digits > 1 << 53 || power < -22 || power > 22 do return
	value = power < 0 ? f64(digits) / TENS[-power] : f64(digits) * TENS[power]
	return negative ? -value : value, true
}
