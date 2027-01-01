package decimal

import "base:intrinsics"

import "../abi"
import "../core"
import "../libc"

// `Decimal`. See sloppy-dev's plans/decimal-plan.md.
//
// 16 bytes: a 113-bit coefficient, which holds every number of up to 34 digits, a 14-bit scale and a sign. The value is the coefficient over 10 to the scale. A
// zero is never negative, so equal values with the same scale are equal word for word.
//
// A scale of all ones is the heap form: `lo` points to a counted, immutable Decimal_Heap with the scale and the coefficient's digits in base 10^9, and `hi` keeps
// only the sign. A value is on the heap exactly when it has more than 34 digits or 16383 places, so each value and scale has one form, and whatever fits comes back
// inline. Up to PostgreSQL's limits: 131072 digits before the point and 16383 after.
//
// What can fail says why, or nil. decimal_ir.odin has what a program calls, which panics then.
Decimal :: struct {
	lo, hi: u64, // hi: bit 63 the sign, bits 49..62 the scale, bits 0..48 the coefficient's top
}

// `len` limbs of base 10^9 come after it, the least first, with no zero at the top. Never changed once made.
Decimal_Heap :: struct {
	using object: abi.Object,
	scale, len:   i32,
	limbs:        [0]u32,
}

@(private = "file")
SIGN, TOP, SCALE_BITS :: u64(0x8000000000000000), u64(0x0001FFFFFFFFFFFF), u64(0x7FFE000000000000)
// The scale's top bit: the heap form has it, and so does an inline value of 8192 places or more. One instruction tells the fast paths that a value is neither, and
// what has it goes the slow way, which looks again.
@(private = "file")
WIDE_BIT :: u64(0x4000000000000000)
@(private = "file")
HEAP_SCALE, MAX_SCALE :: 16383, 16382 // what the heap form has for a scale, and the most places inline
@(private = "file")
LIMIT_SCALE, LIMIT_WHOLE :: 16383, 131072 // PostgreSQL's, after the point and before it
@(private = "file")
LIMIT :: u128(10_000_000_000_000_000_000_000_000_000_000_000) // 10^34
@(private = "file")
TOO_LONG, TOO_FINE: cstring : "a `Decimal` can have at most 131072 digits before the point", "a `Decimal` can have at most 16383 digits after the point"
@(private = "file")
BY_ZERO, REM_ZERO: cstring : "division by zero", "remainder by zero"
@(private = "file")
NEGATIVE_SCALE, UNFIT: cstring : "a `Decimal`'s scale can't be negative", "the value doesn't fit in the type it was converted to"

// Which way to round, by `RoundingMode`'s tags, in the order the prelude declares them.
Rounding :: enum i64 {Half_Expand, Floor, Ceil, Trunc, Expand, Half_Ceil, Half_Floor, Half_Trunc, Half_Even}

@(private = "file")
is_heap :: #force_inline proc "contextless" (d: Decimal) -> bool {return d.hi & SCALE_BITS == SCALE_BITS}
// Whether two values aren't at one scale, or are wide: the fast paths take the rest, which are inline.
@(private = "file")
apart :: #force_inline proc "contextless" (a, b: Decimal) -> bool {return (a.hi ~ b.hi) & SCALE_BITS | a.hi & WIDE_BIT != 0}
@(private = "file")
heap_of :: #force_inline proc "contextless" (d: Decimal) -> ^Decimal_Heap {return (^Decimal_Heap)(uintptr(d.lo))}
@(private = "file")
limbs_of :: #force_inline proc "contextless" (h: ^Decimal_Heap) -> []u32 {return ([^]u32)(&h.limbs)[:h.len]}
@(private = "file")
coefficient :: #force_inline proc "contextless" (d: Decimal) -> u128 {return u128(d.hi & TOP) << 64 | u128(d.lo)}
@(private = "file")
scale_bits :: #force_inline proc "contextless" (d: Decimal) -> int {return int(d.hi >> 49 & 0x3FFF)}
@(private = "file")
is_negative :: #force_inline proc "contextless" (d: Decimal) -> bool {return d.hi >> 63 != 0}

decimal_retain :: #force_inline proc "contextless" (d: Decimal) {
	if d.hi & WIDE_BIT != 0 && is_heap(d) do core.retain(heap_of(d))
}

decimal_release :: #force_inline proc "contextless" (d: Decimal) {
	if d.hi & WIDE_BIT != 0 && is_heap(d) do core.release(heap_of(d))
}

@(private = "file")
kept :: #force_inline proc "contextless" (d: Decimal) -> Decimal {
	decimal_retain(d)
	return d
}

decimal_is_zero :: #force_inline proc "contextless" (d: Decimal) -> bool {
	if is_heap(d) do return heap_of(d).len == 0
	return d.lo | d.hi & TOP == 0
}

decimal_scale :: proc "contextless" (d: Decimal) -> int {
	return is_heap(d) ? int(heap_of(d).scale) : scale_bits(d)
}

decimal_sign :: proc "contextless" (d: Decimal) -> int {
	return decimal_is_zero(d) ? 0 : is_negative(d) ? -1 : 1
}

@(private = "file")
raw :: #force_inline proc "contextless" (negative: bool, scale: int, c: u128) -> Decimal {
	return {u64(c), u64(c >> 64) | u64(scale) << 49 | (c != 0 && negative ? SIGN : 0)}
}

@(private = "file")
pack :: #force_inline proc "contextless" (negative: bool, scale: int, c: u128) -> (d: Decimal, why: cstring) {
	if c >= LIMIT || scale > MAX_SCALE do return pack_wide(negative, scale, c)
	return raw(negative, scale, c), nil
}

@(private = "file", cold)
pack_wide :: #force_no_inline proc "contextless" (negative: bool, scale: int, c: u128) -> (d: Decimal, why: cstring) {
	own: [5]u32 = ---
	return of_magnitude(negative, scale, magnitude(own[:], c))
}

// 10^n, for n from 0 to 38.
@(private = "file")
ten :: #force_inline proc "contextless" (n: int) -> u128 {
	@(static, rodata)
	SMALL := [20]u64 {
		1, 10, 100, 1_000, 10_000, 100_000, 1_000_000, 10_000_000, 100_000_000, 1_000_000_000, 10_000_000_000, 100_000_000_000, 1_000_000_000_000,
		10_000_000_000_000, 100_000_000_000_000, 1_000_000_000_000_000, 10_000_000_000_000_000, 100_000_000_000_000_000, 1_000_000_000_000_000_000,
		10_000_000_000_000_000_000,
	}
	return n < 20 ? u128(SMALL[n]) : u128(SMALL[19]) * u128(SMALL[n - 19])
}

// `c` times 10^n, or false if that doesn't fit in 128 bits. Under 2^64 and by 10^19 or less, it's one multiply that can't overflow.
@(private = "file")
scaled :: #force_inline proc "contextless" (c: u128, n: int) -> (by: u128, fits: bool) {
	if c == 0 || n == 0 do return c, true
	if n > 38 do return c, false
	if c >> 64 == 0 && n < 20 do return u128(u64(c)) * u128(u64(ten(n))), true
	over: bool
	by, over = intrinsics.overflow_mul(c, ten(n))
	return by, !over
}

// A 128-bit `/` is a call, so two that fit 64 bits, as nearly all do, take one division.
@(private = "file")
divided :: #force_inline proc "contextless" (c, d: u128) -> (q, rest: u128) {
	if c >> 64 | d >> 64 == 0 {
		small := u64(c) / u64(d)
		return u128(small), u128(u64(c) - small * u64(d))
	}
	q = c / d
	return q, c - q * d
}

decimal_add :: #force_inline proc "contextless" (a, b: Decimal) -> (sum: Decimal, why: cstring) {
	if apart(a, b) do return add_apart(a, b)
	// At the same scale, and neither coefficient is past 10^34, so the sum fits 128 bits.
	return signed_sum(is_negative(a), coefficient(a), is_negative(b), coefficient(b), scale_bits(a))
}

@(private = "file")
signed_sum :: #force_inline proc "contextless" (na: bool, a: u128, nb: bool, b: u128, scale: int) -> (sum: Decimal, why: cstring) {
	if na == nb do return pack(na, scale, a + b)
	return a >= b ? raw(na, scale, a - b) : raw(nb, scale, b - a), nil
}

// Two values at different scales, or one that's wide. Two inline ones that still fit once lined up, as a price and a rate of 3 places do, are added here, and the
// rest go the slow way.
@(private = "file")
add_apart :: #force_no_inline proc "contextless" (a, b: Decimal) -> (sum: Decimal, why: cstring) {
	if is_heap(a) || is_heap(b) do return add_big(a, b)
	sa, sb := scale_bits(a), scale_bits(b)
	scale := max(sa, sb)
	ca, fits_a := scaled(coefficient(a), scale - sa)
	cb, fits_b := scaled(coefficient(b), scale - sb)
	// Lined up past 34 digits, the sum may be too: that's for the heap form.
	if !fits_a || !fits_b do return add_big(a, b)
	if is_negative(a) == is_negative(b) {
		if ca >= LIMIT || cb >= LIMIT do return add_big(a, b)
		return pack(is_negative(a), scale, ca + cb)
	}
	if ca >= cb do return pack(is_negative(a), scale, ca - cb)
	return pack(is_negative(b), scale, cb - ca)
}

// An owned value, as the heap form is shared rather than copied.
decimal_neg :: proc "contextless" (a: Decimal) -> Decimal {
	return kept({a.lo, decimal_is_zero(a) ? a.hi : a.hi ~ SIGN})
}

decimal_abs :: proc "contextless" (a: Decimal) -> Decimal {
	return kept({a.lo, a.hi &~ SIGN})
}

// A zero with its sign flipped is only ever an operand here: whatever's made from it is made by `raw` or `of_magnitude`, which never give a zero a sign.
decimal_sub :: #force_inline proc "contextless" (a, b: Decimal) -> (difference: Decimal, why: cstring) {
	return decimal_add(a, {b.lo, b.hi ~ SIGN})
}

decimal_mul :: #force_inline proc "contextless" (a, b: Decimal) -> (product: Decimal, why: cstring) {
	scale := scale_bits(a) + scale_bits(b)
	// A heap operand has the scale 16383 here, and so does a product that needs the heap form for its places. Two coefficients under 2^64, as most are, are one
	// multiply that can't overflow. Past 128 bits is past 34 digits.
	if scale >= HEAP_SCALE do return mul_big(a, b)
	c: u128
	if (a.hi | b.hi) & TOP == 0 {
		c = u128(a.lo) * u128(b.lo)
	} else {
		over: bool
		c, over = intrinsics.overflow_mul(coefficient(a), coefficient(b))
		if over do return mul_big(a, b)
	}
	return pack(is_negative(a) != is_negative(b), scale, c)
}

// With the sign of `a`, as `int`'s `%` has. Inline at one scale, the remainder is less than `b`, so it's inline too.
decimal_rem :: #force_inline proc "contextless" (a, b: Decimal) -> (rest: Decimal, why: cstring) {
	if apart(a, b) || coefficient(b) == 0 do return rem_apart(a, b)
	_, r := divided(coefficient(a), coefficient(b))
	return raw(is_negative(a), scale_bits(a), r), nil
}

@(private = "file", cold)
rem_apart :: #force_no_inline proc "contextless" (a, b: Decimal) -> (rest: Decimal, why: cstring) {
	if decimal_is_zero(b) do return {}, REM_ZERO
	if is_heap(a) || is_heap(b) do return rem_big(a, b)
	sa, sb := scale_bits(a), scale_bits(b)
	ca, cb := coefficient(a), coefficient(b)
	if sa < sb {
		// (ca * 10^(sb - sa)) mod cb, a digit at a time, as each step stays under 10^35.
		r := ca % cb
		for i := sa; i < sb && r != 0; i += 1 do r = r * 10 % cb
		return pack(is_negative(a), sb, r)
	}
	// cb * 10^(sa - sb) past 128 bits is bigger than `a`, which is then all that's left.
	by, fits := scaled(cb, sa - sb)
	return pack(is_negative(a), sa, fits ? ca % by : ca)
}

// -1, 0 or 1, by value: 2.0 and 2.00 are equal.
decimal_compare :: #force_inline proc "contextless" (a, b: Decimal) -> int {
	if is_negative(a) != is_negative(b) do return is_negative(a) ? -1 : 1
	if apart(a, b) do return compare_apart(a, b)
	m := order(coefficient(a), coefficient(b))
	return is_negative(a) ? -m : m
}

@(private = "file")
order :: #force_inline proc "contextless" (a, b: $T) -> int {
	return int(a > b) - int(a < b)
}

@(private = "file")
compare_apart :: #force_no_inline proc "contextless" (a, b: Decimal) -> int {
	if is_heap(a) || is_heap(b) do return compare_big(a, b)
	sa, sb := scale_bits(a), scale_bits(b)
	scale := max(sa, sb)
	// A coefficient that doesn't fit once lined up is the bigger, as the other is under 10^34.
	ca, fits_a := scaled(coefficient(a), scale - sa)
	cb, fits_b := scaled(coefficient(b), scale - sb)
	m := !fits_a ? 1 : !fits_b ? -1 : order(ca, cb)
	return is_negative(a) ? -m : m
}

// Without trailing zeros, so equal values are the same words: 2.50 is 2.5, and any zero is 0. Owned.
decimal_normalized :: proc "contextless" (d: Decimal) -> Decimal {
	scale := scale_bits(d)
	if scale == 0 do return d
	if scale == HEAP_SCALE do return normalized_big(d)
	c := coefficient(d)
	if c == 0 do return {}
	// c % 10, with no call: 2^64 is 6 more than a multiple of 10.
	if (u64(c >> 64) % 10 * 6 + u64(c) % 10) % 10 != 0 do return d
	for scale > 0 {
		q, r := divided(c, 10)
		if r != 0 do break
		c, scale = q, scale - 1
	}
	return raw(is_negative(d), scale, c)
}

// By the value without its trailing zeros. `leaf` is `sl_hash_int`, or a map's.
decimal_hash :: #force_inline proc "contextless" (d: Decimal, leaf: proc "c" (u64) -> u64) -> u64 {
	n := decimal_normalized(d)
	if !is_heap(n) do return core.sl_hash_combine(leaf(n.lo), leaf(n.hi))
	h := heap_of(n)
	hash := leaf(u64(h.scale) | n.hi & SIGN)
	for limb in limbs_of(h) do hash = core.sl_hash_combine(hash, leaf(u64(limb)))
	decimal_release(n)
	return hash
}

decimal_of :: proc {decimal_of_int, decimal_of_uint}

decimal_of_int :: proc "contextless" (n: i64) -> Decimal {
	return raw(n < 0, 0, n < 0 ? u128(0 - u64(n)) : u128(n))
}

decimal_of_uint :: proc "contextless" (n: u64) -> Decimal {
	return raw(false, 0, u128(n))
}

// Drops the fraction, as `int(2.7)` does.
decimal_to_int :: proc "contextless" (d: Decimal) -> (n: i64, why: cstring) {
	if is_heap(d) do return to_int_big(d)
	scale, c := scale_bits(d), coefficient(d)
	if scale > 38 do c = 0
	else if scale > 0 do c, _ = divided(c, ten(scale))
	return int_of(is_negative(d), c)
}

// The whole number from the magnitude `c`, if it fits.
@(private = "file")
int_of :: proc "contextless" (negative: bool, c: u128) -> (n: i64, why: cstring) {
	if c > (negative ? 1 << 63 : 1 << 63 - 1) do return 0, UNFIT
	return i64(negative ? 0 - u64(c) : u64(c)), nil
}

// The digits of `c`, most significant first, at the end of `room`.
@(private = "file")
digits_of :: proc "contextless" (room: []u8, c: u128) -> []u8 {
	c, at := c, len(room)
	for {
		part: u128
		c, part = divided(c, 10_000_000_000_000_000_000)
		left := u64(part)
		for i := 0; i < 19 && (left != 0 || c != 0); i += 1 {
			at -= 1
			room[at] = '0' + u8(left % 10)
			left /= 10
		}
		if c == 0 do break
	}
	if at == len(room) {
		at -= 1
		room[at] = '0'
	}
	return room[at:]
}

// The nearest `float`: the digits as text, read by `strtod`, which rounds correctly.
decimal_to_float :: proc "contextless" (d: Decimal) -> f64 {
	if !is_heap(d) {
		digits: [40]u8 = ---
		text: [64]u8 = ---
		return read_float(text[:], is_negative(d), digits_of(digits[:], coefficient(d)), scale_bits(d))
	}
	v: View = ---
	view(&v, d)
	digits := core.space(u8, len(v.limbs) * 9 + 1)
	defer core.give_back(digits)
	text := core.space(u8, len(digits) + 32)
	defer core.give_back(text)
	return read_float(text, v.negative, text_of(digits, v.limbs), v.scale)
}

@(private = "file")
read_float :: proc "contextless" (text: []u8, negative: bool, digits: []u8, scale: int) -> f64 {
	at := 0
	if negative do text[0], at = '-', 1
	at += copy(text[at:], digits)
	rest := text[at:]
	_ = libc.snprintf(raw_data(rest), len(rest), "e-%d", i32(scale))
	return libc.strtod(cstring(raw_data(text)), nil)
}

// As `toString` writes it: the scale kept, and never an exponent.
decimal_show :: proc "contextless" (b: ^abi.Builder, d: Decimal) {
	if is_heap(d) {
		v: View = ---
		view(&v, d)
		digits := core.space(u8, len(v.limbs) * 9 + 1)
		show_digits(b, v.negative, v.scale, text_of(digits, v.limbs))
		core.give_back(digits)
		return
	}
	c, scale := coefficient(d), scale_bits(d)
	if c >> 64 != 0 || scale > 40 {
		digits: [40]u8 = ---
		show_digits(b, is_negative(d), scale, digits_of(digits[:], c))
		return
	}
	// From the last digit back, two at a time: the places, which the coefficient's zeros fill out, the point, and the rest, or 0. Then one write to the builder, as
	// each is a call.
	text: [64]u8 = ---
	at, x := len(text), u64(c)
	pair :: #force_inline proc "contextless" (text: ^[64]u8, at: ^int, n: u64) {
		@(static, rodata)
		PAIRS := "0001020304050607080910111213141516171819202122232425262728293031323334353637383940414243444546474849" +
			"5051525354555657585960616263646566676869707172737475767778798081828384858687888990919293949596979899"
		at^ -= 2
		text[at^], text[at^ + 1] = PAIRS[n * 2], PAIRS[n * 2 + 1]
	}
	places := scale
	for ; places >= 2; places -= 2 {
		pair(&text, &at, x % 100)
		x /= 100
	}
	if places > 0 {
		at -= 1
		text[at] = '0' + u8(x % 10)
		x /= 10
	}
	if scale > 0 {
		at -= 1
		text[at] = '.'
	}
	for ; x >= 100; x /= 100 do pair(&text, &at, x % 100)
	if x >= 10 {
		pair(&text, &at, x)
	} else {
		at -= 1
		text[at] = '0' + u8(x)
	}
	if is_negative(d) {
		at -= 1
		text[at] = '-'
	}
	core.sl_b_bytes(b, &text[at], i64(len(text) - at))
}

// The digits of a coefficient, most significant first, written with `scale` of them after the point.
@(private = "file")
show_digits :: proc "contextless" (b: ^abi.Builder, negative: bool, scale: int, digits: []u8) {
	write :: proc "contextless" (b: ^abi.Builder, text: string) {core.sl_b_bytes(b, raw_data(text), i64(len(text)))}
	zeros := "0000000000000000000000000000000000000000000000000000000000000000"
	if negative do write(b, "-")
	whole := len(digits) - scale
	if whole <= 0 {
		write(b, "0.")
		for left := -whole; left > 0; left -= len(zeros) do write(b, zeros[:min(left, len(zeros))])
		write(b, string(digits))
		return
	}
	write(b, string(digits[:whole]))
	if scale == 0 do return
	write(b, ".")
	write(b, string(digits[whole:]))
}

// Whether a magnitude that was cut goes up by one, given whether what's left of it is odd, how what was cut compares with half a unit (-1, 0 or 1), and whether
// that was anything at all. Each mode is Temporal's, by the value's sign.
@(private = "file")
rounds_up :: proc "contextless" (mode: Rounding, negative, odd: bool, half: int, cut: bool) -> bool {
	if !cut do return false
	#partial switch mode {
	case .Floor: return negative
	case .Ceil: return !negative
	case .Trunc: return false
	case .Expand: return true
	}
	if half != 0 do return half > 0
	#partial switch mode {
	case .Half_Ceil: return !negative
	case .Half_Floor: return negative
	case .Half_Trunc: return false
	case .Half_Even: return odd
	}
	return true
}

// How a remainder compares with half of what it was divided by.
@(private = "file")
half_of :: #force_inline proc "contextless" (rest, unit: u128) -> int {return order(rest, unit - rest)}

// To exactly `places` places: zeros are added, or digits rounded off by `mode`. Here and below, how many is the program's own number, and an `int` has 32 bits on
// WebAssembly, so it's only one once it's known to fit.
decimal_round :: proc "contextless" (d: Decimal, places: i64, mode: Rounding) -> (rounded: Decimal, why: cstring) {
	if places < 0 do return {}, NEGATIVE_SCALE
	if places > LIMIT_SCALE do return {}, TOO_FINE
	scale := int(places)
	if is_heap(d) do return round_big(d, scale, mode)
	from, c := scale_bits(d), coefficient(d)
	if scale >= from {
		by, fits := scaled(c, scale - from)
		if !fits do return round_big(d, scale, mode)
		return pack(is_negative(d), scale, by)
	}
	cut := from - scale
	q, r, half := u128(0), c, -1 // a coefficient under 10^34 is less than half of 10^39
	if cut <= 38 {
		unit := ten(cut)
		q, r = divided(c, unit)
		half = half_of(r, unit)
	}
	if rounds_up(mode, is_negative(d), q & 1 != 0, half, r != 0) do q += 1
	return pack(is_negative(d), scale, q)
}

// `d` times 10^places, exactly: `movePoint(2)` of 12.50 is 1250.
decimal_move_point :: proc "contextless" (d: Decimal, places: i64) -> (moved: Decimal, why: cstring) {
	// Further than this comes to the same either way.
	n := int(clamp(places, -LIMIT_SCALE - 1, LIMIT_WHOLE + LIMIT_SCALE + 1))
	// Far either way goes to the slow path, so nothing here can overflow.
	if is_heap(d) || n < -LIMIT_SCALE || n > LIMIT_WHOLE do return move_point_big(d, n)
	scale, c := scale_bits(d) - n, coefficient(d)
	if scale < 0 {
		fits: bool
		c, fits = scaled(c, -scale)
		if !fits do return move_point_big(d, n)
		scale = 0
	}
	if scale > LIMIT_SCALE do return {}, TOO_FINE
	return pack(is_negative(d), scale, c)
}

// `a / b` to `places` places, rounded once by `mode`.
decimal_divide :: proc "contextless" (a, b: Decimal, places: i64, mode: Rounding) -> (quotient: Decimal, why: cstring) {
	if decimal_is_zero(b) do return {}, BY_ZERO
	if places < 0 do return {}, NEGATIVE_SCALE
	if places > LIMIT_SCALE do return {}, TOO_FINE
	scale := int(places)
	if is_heap(a) || is_heap(b) do return divide_big(a, b, scale, mode)
	// The quotient at `scale` places is a * 10^scale / b, with both coefficients' own scales taken out.
	k := scale + scale_bits(b) - scale_bits(a)
	if k < 0 do return divide_big(a, b, scale, mode)
	n, fits := scaled(coefficient(a), k)
	if !fits do return divide_big(a, b, scale, mode)
	negative, by := is_negative(a) != is_negative(b), coefficient(b)
	q, r := divided(n, by)
	if rounds_up(mode, negative, q & 1 != 0, half_of(r, by), r != 0) do q += 1
	return pack(negative, scale, q)
}

// Reads `-12.50`, `+3`, `.5`, `5.` and `1.5E-3`, as PostgreSQL and Java do. Anything else, or past the limits, is why it's refused. Nothing is allocated until the
// text is known to be within them, so the longest text can only make a value of PostgreSQL's size.
//
// `sent` is for text a program was sent or parses, as all but a database's and an operator's is, which an exponent mustn't make far bigger than it is: written out,
// without its exponent, such a number has at most 34 digits, as many as a value holds without the heap, or one for each character of the text, counting places as
// digits. Text with no exponent never has more, so only an exponent is refused, as `1e131071`, which is 131072 digits, and `1e-16382`, which is 16382 places. So
// what's kept and what using it costs, as writing it out or adding to it, is in proportion to the text.
decimal_read :: proc "contextless" (text: []u8, sent: bool) -> (d: Decimal, why: cstring) {
	NOT_A_NUMBER: cstring : "isn't a decimal number"
	if short, is := read_short(text); is do return short, nil
	at, negative := 0, false
	if at < len(text) && (text[at] == '-' || text[at] == '+') do at, negative = 1, text[0] == '-'
	c: u128
	digits, places, seen := 0, 0, 0 // digits kept past leading zeros, digits after the point, and all digits
	point := false
	for ; at < len(text); at += 1 {
		ch := text[at]
		if ch == '.' && !point {
			point = true
			continue
		}
		if ch < '0' || ch > '9' do break
		seen += 1
		if point do places += 1
		if digits == 0 && ch == '0' do continue
		digits += 1
		if digits <= 34 do c = c * 10 + u128(ch - '0') // the heap form reads them again
	}
	if seen == 0 do return {}, NOT_A_NUMBER
	exponent := 0
	if at < len(text) && (text[at] == 'e' || text[at] == 'E') {
		at += 1
		down := false
		if at < len(text) && (text[at] == '-' || text[at] == '+') {
			down = text[at] == '-'
			at += 1
		}
		if at == len(text) do return {}, NOT_A_NUMBER
		for ; at < len(text) && text[at] >= '0' && text[at] <= '9'; at += 1 do if exponent < 1_000_000 do exponent = exponent * 10 + int(text[at] - '0')
		if down do exponent = -exponent
	}
	if at != len(text) do return {}, NOT_A_NUMBER
	scale := places - exponent
	if scale > LIMIT_SCALE || digits > 0 && digits - scale > LIMIT_WHOLE {
		return {}, "is past the limits of a `Decimal`: 131072 digits before the point and 16383 after"
	}
	zeros := scale < 0 && digits > 0 ? -scale : 0 // a negative scale is that many after the digits
	scale = max(scale, 0)
	written := max(digits + zeros, scale)
	if sent && written > 34 && written > len(text) {
		return {}, "is longer written out, without its exponent, than its text allows: a `Decimal` can have 34 digits, or one for each character"
	}
	if digits + zeros > 34 || scale > MAX_SCALE do return read_big(text, negative, digits, zeros, scale)
	c, _ = scaled(c, zeros)
	return raw(negative, scale, c), nil
}

// Text of a sign, at most 19 digits and a point, as most is: one test a character and 64 bits, where the general loop counts five things. False for anything else,
// which that loop reads instead, so the two agree. 19 digits are under 2^64, and at most 19 places are inline.
@(private = "file")
read_short :: #force_inline proc "contextless" (text: []u8) -> (d: Decimal, is: bool) {
	start, negative := 0, false
	if len(text) > 0 && (text[0] == '-' || text[0] == '+') do start, negative = 1, text[0] == '-'
	n, point := u64(0), -1
	for ch, at in text[start:] {
		switch {
		case ch >= '0' && ch <= '9': n = n * 10 + u64(ch - '0')
		case ch == '.' && point < 0: point = start + at
		case: return
		}
	}
	seen := len(text) - start - int(point >= 0)
	if seen == 0 || seen > 19 do return
	return raw(negative, point < 0 ? 0 : len(text) - point - 1, u128(n)), true
}

// The shortest text that reads back as `x`, as a `Decimal`: 0.1 is 0.1. NaN and the infinities aren't numbers, and are for the caller.
decimal_of_float :: proc "contextless" (x: f64) -> (d: Decimal, why: cstring) {
	text: [64]u8 = ---
	length := 0
	for precision := x != 0 && abs(x) < 2.2250738585072014e-308 ? i32(0) : 14; precision <= 16; precision += 1 {
		length = int(libc.snprintf(&text[0], len(text), "%.*e", precision, x))
		if libc.strtod(cstring(&text[0]), nil) == x do break
	}
	// d.ddde±x, with the zeros at the end of the digits dropped, so 100.0 is 100 and not 100.0000000000000.
	e := 0
	for text[e] != 'e' do e += 1
	end := e
	for end > 0 && text[end - 1] == '0' do end -= 1
	if end > 0 && text[end - 1] == '.' do end -= 1
	end += copy(text[end:], text[e:length])
	return decimal_read(text[:end], false)
}

// What's past 34 digits, or is next to something that is. Working space comes from malloc and is given back before returning, so a panic, which the caller makes of
// what's returned, leaves nothing behind.

// A value's sign, scale and magnitude, whichever form it's in. `own` holds an inline value's limbs, and the heap form's are where they are.
@(private = "file")
View :: struct {
	limbs:    []u32,
	scale:    int,
	negative: bool,
	own:      [5]u32,
}

@(private = "file")
view :: proc "contextless" (v: ^View, x: Decimal) {
	v.negative = is_negative(x)
	if is_heap(x) do v.limbs, v.scale = limbs_of(heap_of(x)), int(heap_of(x).scale)
	else do v.limbs, v.scale = magnitude(v.own[:], coefficient(x)), scale_bits(x)
}

// The one place a value is made from a magnitude: inline if it fits, on the heap if not, or why it can't be.
@(private = "file")
of_magnitude :: proc "contextless" (negative: bool, scale: int, untrimmed: []u32) -> (d: Decimal, why: cstring) {
	limbs := trimmed(untrimmed)
	if scale > LIMIT_SCALE do return {}, TOO_FINE
	digits := digit_count(limbs)
	if digits - scale > LIMIT_WHOLE do return {}, TOO_LONG
	if digits <= 34 && scale <= MAX_SCALE do return raw(negative, scale, small_number(limbs)), nil
	h := heap_room(len(limbs))
	copy(([^]u32)(&h.limbs)[:len(limbs)], limbs)
	return on_heap(h, negative, scale, len(limbs)), nil
}

@(private = "file")
on_heap :: proc "contextless" (h: ^Decimal_Heap, negative: bool, scale, n: int) -> Decimal {
	h.scale, h.len = i32(scale), i32(n)
	return {u64(uintptr(h)), SCALE_BITS | (negative && n > 0 ? SIGN : 0)}
}

// A heap form with room for `n` limbs, which nothing has cleared. An operation can work its magnitude out in it, and then `finish` makes it the value.
@(private = "file")
heap_room :: proc "contextless" (n: int) -> ^Decimal_Heap {
	return (^Decimal_Heap)(core.sl_alloc_more(size_of(Decimal_Heap), uint(max(n, 1) * size_of(u32)), nil))
}

// As `of_magnitude` of what was worked out in `h`, which is the value if that's on the heap, and is let go of if it isn't.
@(private = "file")
finish :: proc "contextless" (h: ^Decimal_Heap, negative: bool, scale: int, limbs: []u32) -> (d: Decimal, why: cstring) {
	n := len(trimmed(limbs))
	// Five limbs are 37 digits or more, so the digits need counting only near the limits.
	if scale <= LIMIT_SCALE {
		if n >= 5 && n * 9 - scale <= LIMIT_WHOLE do return on_heap(h, negative, scale, n), nil
		digits := digit_count(limbs[:n])
		if digits - scale <= LIMIT_WHOLE && (digits > 34 || scale > MAX_SCALE) do return on_heap(h, negative, scale, n), nil
	}
	d, why = of_magnitude(negative, scale, limbs[:n])
	core.release(h)
	return
}

// Working space for a magnitude, which is on the stack for up to this many limbs, or 432 digits.
@(private = "file")
ROOM :: 48

@(private = "file")
room_for :: #force_inline proc "contextless" (small: ^[ROOM]u32, n: int) -> []u32 {
	return n <= ROOM ? small[:n] : core.space(u32, n)
}

@(private = "file")
leave :: #force_inline proc "contextless" (small: ^[ROOM]u32, room: []u32) {
	if raw_data(room) != raw_data(small) do core.give_back(room)
}

@(private = "file", cold)
add_big :: #force_no_inline proc "contextless" (a, b: Decimal) -> (sum: Decimal, why: cstring) {
	// The sum of two signed ones, and whether that's below zero.
	signed :: proc "contextless" (r: []u32, na: bool, a: []u32, nb: bool, b: []u32) -> (bool, []u32) {
		if na == nb do return na, sum_of(r, a, b)
		if compared(a, b) >= 0 do return na, difference_of(r, a, b)
		return nb, difference_of(r, b, a)
	}
	va, vb: View = ---, ---
	view(&va, a)
	view(&vb, b)
	if va.scale == vb.scale {
		// Lined up already, as values of one column are: into the new value's own limbs.
		room := max(len(va.limbs), len(vb.limbs)) + 1
		h := heap_room(room)
		negative, limbs := signed(([^]u32)(&h.limbs)[:room], va.negative, va.limbs, vb.negative, vb.limbs)
		return finish(h, negative, va.scale, limbs)
	}
	scale := max(va.scale, vb.scale)
	small_a, small_b, small: [ROOM]u32 = ---, ---, ---
	room_a, room_b := room_for(&small_a, scaled_room(va.limbs, scale - va.scale)), room_for(&small_b, scaled_room(vb.limbs, scale - vb.scale))
	defer leave(&small_a, room_a)
	defer leave(&small_b, room_b)
	x, y := scaled_up(room_a, va.limbs, scale - va.scale), scaled_up(room_b, vb.limbs, scale - vb.scale)
	room := room_for(&small, max(len(x), len(y)) + 1)
	defer leave(&small, room)
	negative, limbs := signed(room, va.negative, x, vb.negative, y)
	return of_magnitude(negative, scale, limbs)
}

@(private = "file", cold)
compare_big :: #force_no_inline proc "contextless" (a, b: Decimal) -> int {
	va, vb: View = ---, ---
	view(&va, a)
	view(&vb, b)
	if len(va.limbs) == 0 && len(vb.limbs) == 0 do return 0
	if va.negative != vb.negative do return va.negative ? -1 : 1 // a zero is never negative
	m: int
	if len(va.limbs) == 0 || len(vb.limbs) == 0 {
		m = len(va.limbs) == 0 ? -1 : 1
	} else if m = order(digit_count(va.limbs) - va.scale, digit_count(vb.limbs) - vb.scale); m == 0 {
		scale := max(va.scale, vb.scale)
		small_a, small_b: [ROOM]u32 = ---, ---
		room_a, room_b := room_for(&small_a, scaled_room(va.limbs, scale - va.scale)), room_for(&small_b, scaled_room(vb.limbs, scale - vb.scale))
		m = compared(scaled_up(room_a, va.limbs, scale - va.scale), scaled_up(room_b, vb.limbs, scale - vb.scale))
		leave(&small_a, room_a)
		leave(&small_b, room_b)
	}
	return va.negative ? -m : m
}

// `a` at `k` more places, in working space.
@(private = "file")
lined_up :: proc "contextless" (a: []u32, k: int) -> (room, limbs: []u32) {
	room = core.space(u32, scaled_room(a, k))
	return room, scaled_up(room, a, k)
}

@(private = "file", cold)
rem_big :: #force_no_inline proc "contextless" (a, b: Decimal) -> (rest: Decimal, why: cstring) {
	va, vb: View = ---, ---
	view(&va, a)
	view(&vb, b)
	scale := max(va.scale, vb.scale)
	room_a, x := lined_up(va.limbs, scale - va.scale)
	defer core.give_back(room_a)
	room_b, y := lined_up(vb.limbs, scale - vb.scale)
	defer core.give_back(room_b)
	q, r := core.space(u32, max(len(x) - len(y), 0) + 1), core.space(u32, max(len(x), len(y)))
	defer core.give_back(q)
	defer core.give_back(r)
	_, left := divided_by(q, r, x, y)
	return of_magnitude(va.negative, scale, left)
}

@(private = "file", cold)
mul_big :: #force_no_inline proc "contextless" (a, b: Decimal) -> (product: Decimal, why: cstring) {
	va, vb: View = ---, ---
	view(&va, a)
	view(&vb, b)
	scale := va.scale + vb.scale
	if scale > LIMIT_SCALE do return {}, TOO_FINE
	if len(va.limbs) == 0 || len(vb.limbs) == 0 do return of_magnitude(false, scale, nil)
	// The product has at least this many digits, so one that's too long is refused before it's worked out. They're counted only when the limbs could be that many.
	n := len(va.limbs) + len(vb.limbs)
	if n * 9 - scale > LIMIT_WHOLE && digit_count(va.limbs) + digit_count(vb.limbs) - 1 - scale > LIMIT_WHOLE do return {}, TOO_LONG
	h := heap_room(n)
	limbs := ([^]u32)(&h.limbs)[:n]
	product_of(limbs, va.limbs, vb.limbs)
	return finish(h, va.negative != vb.negative, scale, limbs)
}

@(private = "file", cold)
normalized_big :: #force_no_inline proc "contextless" (d: Decimal) -> Decimal {
	v: View = ---
	view(&v, d)
	if len(v.limbs) == 0 do return {}
	zeros := min(zeros_at_end(v.limbs), v.scale)
	if zeros == 0 do return kept(d)
	q := core.space(u32, len(v.limbs))
	defer core.give_back(q)
	left, _, _ := cut_down(q, v.limbs, zeros)
	normal, _ := of_magnitude(v.negative, v.scale - zeros, left) // fewer digits than it had: it can't fail
	return normal
}

@(private = "file", cold)
to_int_big :: #force_no_inline proc "contextless" (d: Decimal) -> (n: i64, why: cstring) {
	v: View = ---
	view(&v, d)
	whole := digit_count(v.limbs) - v.scale
	if whole <= 0 do return 0, nil
	if whole > 19 do return 0, UNFIT
	q := core.space(u32, len(v.limbs))
	defer core.give_back(q)
	left, _, _ := cut_down(q, v.limbs, v.scale)
	return int_of(v.negative, small_number(left))
}

@(private = "file", cold)
round_big :: #force_no_inline proc "contextless" (d: Decimal, scale: int, mode: Rounding) -> (rounded: Decimal, why: cstring) {
	v: View = ---
	view(&v, d)
	if scale >= v.scale {
		room, limbs := lined_up(v.limbs, scale - v.scale)
		defer core.give_back(room)
		return of_magnitude(v.negative, scale, limbs)
	}
	q := core.space(u32, len(v.limbs) + 1)
	defer core.give_back(q)
	return rounded_up(q, v.negative, scale, mode, cut_down(q, v.limbs, v.scale - scale))
}

// What was cut to `limbs`, at the start of `q`, rounded.
@(private = "file")
rounded_up :: proc "contextless" (q: []u32, negative: bool, scale: int, mode: Rounding, limbs: []u32, half: int, cut: bool) -> (d: Decimal, why: cstring) {
	up := rounds_up(mode, negative, len(limbs) > 0 && limbs[0] & 1 != 0, half, cut)
	return of_magnitude(negative, scale, up ? one_more(q, len(limbs)) : limbs)
}

@(private = "file", cold)
move_point_big :: #force_no_inline proc "contextless" (d: Decimal, n: int) -> (moved: Decimal, why: cstring) {
	if n < -LIMIT_SCALE do return {}, TOO_FINE
	v: View = ---
	view(&v, d)
	scale := v.scale - n // n is at least -16383, so this can't overflow
	if scale > LIMIT_SCALE do return {}, TOO_FINE
	if len(v.limbs) == 0 do return of_magnitude(false, max(scale, 0), nil)
	if scale >= 0 do return of_magnitude(v.negative, scale, v.limbs)
	// Zeros after the digits, which can only be so many.
	if -scale > LIMIT_WHOLE || digit_count(v.limbs) - scale > LIMIT_WHOLE do return {}, TOO_LONG
	room, limbs := lined_up(v.limbs, -scale)
	defer core.give_back(room)
	return of_magnitude(v.negative, 0, limbs)
}

@(private = "file", cold)
divide_big :: #force_no_inline proc "contextless" (a, b: Decimal, scale: int, mode: Rounding) -> (quotient: Decimal, why: cstring) {
	va, vb: View = ---, ---
	view(&va, a)
	view(&vb, b)
	if len(va.limbs) == 0 do return of_magnitude(false, scale, nil)
	// The quotient has at least this many digits before the point, so one that's too long is refused before it's worked out.
	if digit_count(va.limbs) - va.scale - (digit_count(vb.limbs) - vb.scale) > LIMIT_WHOLE do return {}, TOO_LONG
	k := scale + vb.scale - va.scale
	room_a, x := lined_up(va.limbs, max(k, 0))
	defer core.give_back(room_a)
	room_b, y := lined_up(vb.limbs, max(-k, 0))
	defer core.give_back(room_b)
	q, r, room := core.space(u32, max(len(x) - len(y), 0) + 2), core.space(u32, max(len(x), len(y))), core.space(u32, len(y) + 1)
	defer core.give_back(q)
	defer core.give_back(r)
	defer core.give_back(room)
	whole, rest := divided_by(q, r, x, y)
	return rounded_up(q, va.negative != vb.negative, scale, mode, whole, compared(sum_of(room, rest, rest), y), len(rest) != 0)
}

// From text that `decimal_read` has gone over once already: `digits` significant digits, then `zeros` more, at `scale`.
@(private = "file", cold)
read_big :: #force_no_inline proc "contextless" (text: []u8, negative: bool, digits, zeros, scale: int) -> (d: Decimal, why: cstring) {
	limbs := core.space(u32, (digits + zeros + 8) / 9)
	defer core.give_back(limbs)
	for &limb in limbs do limb = 0
	// Each digit goes in at its place from the bottom: the last significant one is `zeros` up.
	place, started := digits + zeros - 1, false
	for ch in text {
		if place < zeros || ch == 'e' || ch == 'E' do break
		if ch < '0' || ch > '9' || !started && ch == '0' do continue
		started = true
		limbs[place / 9] += u32(ch - '0') * u32(ten(place % 9))
		place -= 1
	}
	return of_magnitude(negative, scale, limbs)
}
