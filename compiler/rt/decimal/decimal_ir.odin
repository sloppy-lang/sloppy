package decimal

import "core:math"

import "../abi"
import "../core"

// What a program calls for its `Decimal`s, by the names and words that src/backend_lab_decimal.odin has. The caller lends the operands and supplies room for the
// result, also when that's inside a union. `place` is where in the program it is.

@(private = "file")
checked :: #force_inline proc "contextless" (out: ^$T, place: cstring, result: T, why: cstring) {
	if why != nil do core.fail(place, why)
	else do out^ = result
}

// Why it isn't one, or nil.
@(export)
sl_ir_dec_read :: proc "c" (out: ^Decimal, text: ^abi.String, sent: i64) -> ^abi.String {
	d, why := decimal_read(text.bytes[:text.len], sent != 0)
	if why != nil do return core.sl_string_copy(([^]u8)(why), i64(len(why)))
	out^ = d
	return nil
}

// `Decimal.fromFloat`, given the double's bits, as a word is all the IR passes: 0 for NaN and the infinities, which are None.
@(export)
sl_ir_dec_from_float :: proc "c" (out: ^Decimal, bits: i64, place: cstring) -> i64 {
	x := transmute(f64)bits
	if math.is_nan(x) || math.is_inf(x) do return 0
	checked(out, place, decimal_of_float(x))
	return 1
}

// `int(d)` and `float(d)`: the int panics where it doesn't fit, and the float is its bits.
@(export)
sl_ir_dec_to_int :: proc "c" (x: ^Decimal, place: cstring) -> (n: i64) {
	checked(&n, place, decimal_to_int(x^))
	return
}
@(export)
sl_ir_dec_to_float :: proc "c" (x: ^Decimal) -> i64 {return transmute(i64)decimal_to_float(x^)}

@(export)
sl_ir_dec_literal :: proc "c" (out: ^Decimal, text, place: cstring) {
	checked(out, place, decimal_read(([^]u8)(text)[:len(text)], false))
}

@(export)
sl_ir_dec_show :: proc "c" (b: ^abi.Builder, x: ^Decimal) {decimal_show(b, x^)}
@(export)
sl_ir_dec_cmp :: proc "c" (a, b: ^Decimal) -> i64 {return i64(decimal_compare(a^, b^))}
@(export)
sl_ir_dec_hash :: proc "c" (x: ^Decimal) -> u64 {return decimal_hash(x^, core.sl_hash_int)}
@(export)
sl_ir_dec_map_hash :: proc "c" (x: ^Decimal) -> u64 {return decimal_hash(x^, core.sl_map_hash_int)}
@(export)
sl_ir_dec_scale :: proc "c" (x: ^Decimal) -> i64 {return i64(decimal_scale(x^))}
@(export)
sl_ir_dec_sign :: proc "c" (x: ^Decimal) -> i64 {return i64(decimal_sign(x^))}
@(export)
sl_ir_dec_int :: proc "c" (out: ^Decimal, x: i64) {out^ = decimal_of(x)}
@(export)
sl_ir_dec_uint :: proc "c" (out: ^Decimal, x: u64) {out^ = decimal_of(x)}
@(export)
sl_ir_dec_neg :: proc "c" (out, x: ^Decimal) {out^ = decimal_neg(x^)}
@(export)
sl_ir_dec_abs :: proc "c" (out, x: ^Decimal) {out^ = decimal_abs(x^)}
@(export)
sl_ir_dec_normalized :: proc "c" (out, x: ^Decimal) {out^ = decimal_normalized(x^)}
@(export)
sl_ir_dec_move_point :: proc "c" (out, x: ^Decimal, places: i64, place: cstring) {checked(out, place, decimal_move_point(x^, places))}
@(export)
sl_ir_dec_round :: proc "c" (out, x: ^Decimal, places, mode: i64, place: cstring) {checked(out, place, decimal_round(x^, places, Rounding(mode)))}
@(export)
sl_ir_dec_add :: proc "c" (out, a, b: ^Decimal, place: cstring) {checked(out, place, decimal_add(a^, b^))}
@(export)
sl_ir_dec_sub :: proc "c" (out, a, b: ^Decimal, place: cstring) {checked(out, place, decimal_sub(a^, b^))}
@(export)
sl_ir_dec_mul :: proc "c" (out, a, b: ^Decimal, place: cstring) {checked(out, place, decimal_mul(a^, b^))}
@(export)
sl_ir_dec_rem :: proc "c" (out, a, b: ^Decimal, place: cstring) {checked(out, place, decimal_rem(a^, b^))}
@(export)
sl_ir_dec_divide :: proc "c" (out, a, b: ^Decimal, places, mode: i64, place: cstring) {
	checked(out, place, decimal_divide(a^, b^, places, Rounding(mode)))
}
