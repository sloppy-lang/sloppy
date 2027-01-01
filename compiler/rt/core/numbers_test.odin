#+build !wasi
package core

import "core:math"
import "core:math/rand"
import "core:strings"
import "core:testing"

@(private = "file")
NEGATIVE_ZERO :: 0x8000_0000_0000_0000

@(test)
writes_whole_numbers :: proc(t: ^testing.T) {
	for c in ([]struct {
		value: i64,
		want:  string,
	}{{0, "0"}, {-1, "-1"}, {9, "9"}, {10, "10"}, {-100, "-100"}, {max(i64), "9223372036854775807"}, {min(i64), "-9223372036854775808"}}) {
		is_new(t, written(sl_b_int, c.value), c.want)
	}
	is_new(t, written(sl_b_uint, max(u64)), "18446744073709551615")
}

@(test)
writes_the_shortest_digits_that_read_back :: proc(t: ^testing.T) {
	for c in ([]struct {
		value: f64,
		want:  string,
	} {
		{0, "0.0"},
		{transmute(f64)u64(NEGATIVE_ZERO), "-0.0"},
		{1, "1.0"},
		{-0.1, "-0.1"},
		{0.30000000000000004, "0.30000000000000004"},
		{1.0 / 3.0, "0.3333333333333333"},
		{123.456, "123.456"},
		{9007199254740992, "9007199254740992.0"},
		{99999999999999984, "99999999999999980.0"}, // the last below 1e17, from where on it's snprintf's work
		{18014398509481988, "18014398509481988.0"}, // `...990` is half way to the next float, and reads back as that
		{18014398509481992, "18014398509481990.0"},
		{70368744177664.125, "70368744177664.12"}, // half way between two that read back as it, so the even one
		{1.0 / (1 << 24), "5.9604644775390625e-8"}, // below a power of two, the next float is half as far
		{1e17, "100000000000000000.0"},
		{1e20, "100000000000000000000.0"},
		{1e21, "1e+21"},
		{7.6e22, "7.6e+22"}, // and not `7.600000000000001e+22`, which reads back too
		{1.5e300, "1.5e+300"},
		{max(f64), "1.7976931348623157e+308"},
		{1e-6, "0.000001"},
		{1.25e-7, "1.25e-7"},
		{1e-10, "1e-10"},
		{9.999999999999999e-11, "9.999999999999999e-11"},
		{math.F64_MIN, "2.2250738585072014e-308"},
		{5e-324, "5e-324"}, // the smallest there is
		{math.inf_f64(1), "inf"},
		{math.inf_f64(-1), "-inf"},
		{math.nan_f64(), "nan"},
	}) {
		is_new(t, written(sl_b_float, c.value), c.want)
	}
	for c in ([]struct {
		value: f32,
		want:  string,
	} {
		{0.1, "0.1"},
		{-2.5, "-2.5"},
		{16777216, "16777216.0"},
		{123.80096435546875, "123.800964"},
		{max(f32), "3.4028235e+38"},
		{1e-45, "1e-45"},
		{math.inf_f32(-1), "-inf"},
		{math.nan_f32(), "nan"},
	}) {
		is_new(t, written(sl_b_f32, c.value), c.want)
	}
}

@(test)
reads_back_the_floats_it_writes :: proc(t: ^testing.T) {
	for i in 0 ..< 20_000 {
		value := transmute(f64)rand.uint64()
		if i % 2 == 0 do value = f64(rand.int63_max(1 << 53)) / math.pow10(f64(rand.int_max(23))) // as people write them
		if math.is_nan(value) || math.is_inf(value) do continue
		s := written(sl_b_float, value)
		back: f64
		ok := sl_string_to_float(s, &back)
		testing.expectf(t, ok && transmute(u64)back == transmute(u64)value, "%x is written as %s", transmute(u64)value, text_of(s))
		release(s)
	}
}

@(test)
rounds_to_so_many_digits :: proc(t: ^testing.T) {
	for c in ([]struct {
		value:  f64,
		digits: i64,
		want:   string,
	} {
		{2.5, 0, "2"}, // ties go to the even digit
		{3.5, 0, "4"},
		{0.125, 2, "0.12"},
		{-0.04, 1, "-0.0"},
		{1e21, 2, "1000000000000000000000.00"},
		{math.nan_f64(), 3, "nan"},
		{math.inf_f64(-1), 3, "-inf"},
	}) {
		is_new(t, sl_float_fixed(c.value, c.digits), c.want)
	}
	// It writes into room of its own up to a length, and then into a buffer.
	for digits in ([]i64{60, 61, 62, 63, 1000}) {
		want := strings.concatenate({"1.", strings.repeat("0", int(digits), context.temp_allocator)}, context.temp_allocator)
		is_new(t, sl_float_fixed(1, digits), want)
	}
	catch_failures()
	is_new(t, sl_float_fixed(1, -1), "")
	testing.expect_value(t, said_on_failing(t), "-1 digits is out of range")
	is_new(t, sl_float_fixed(1, 1001), "")
	testing.expect_value(t, said_on_failing(t), "1001 digits is out of range")
}

@(test)
writes_and_reads_any_radix :: proc(t: ^testing.T) {
	for c in ([]struct {
		value, radix: i64,
		text:         string,
	} {
		{255, 16, "ff"},
		{-255, 16, "-ff"},
		{35, 36, "z"},
		{0, 2, "0"},
		{max(i64), 10, "9223372036854775807"},
		{min(i64), 10, "-9223372036854775808"},
		{min(i64), 2, "-1000000000000000000000000000000000000000000000000000000000000000"},
	}) {
		s := sl_int_radix(c.value, c.radix)
		back: i64
		testing.expect(t, sl_string_to_int(s, c.radix, &back) && back == c.value)
		is_new(t, s, c.text)
	}
	catch_failures()
	is_new(t, sl_int_radix(1, 1), "")
	testing.expect_value(t, said_on_failing(t), "a radix of 1 is out of range: it goes from 2 to 36")
	is_new(t, sl_int_radix(1, 37), "")
	testing.expect_value(t, said_on_failing(t), "a radix of 37 is out of range: it goes from 2 to 36")
}

@(private = "file")
to_int :: proc(text: string, radix: i64) -> (value: i64, ok: bool) {
	s := made_of(text)
	defer release(s)
	ok = sl_string_to_int(s, radix, &value)
	return
}

@(private = "file")
to_float :: proc(text: string) -> (value: f64, ok: bool) {
	s := made_of(text)
	defer release(s)
	ok = sl_string_to_float(s, &value)
	return
}

@(test)
reads_only_whole_numbers_that_fit :: proc(t: ^testing.T) {
	wrong := []string {
		"", "-", "+", " 1", "1 ", "--1", "1.0", "0x10", "1_000", "12a", "1`", "1@", "9223372036854775808", "-9223372036854775809", "99999999999999999999",
	}
	for text in wrong {
		_, ok := to_int(text, 10)
		testing.expectf(t, !ok, "%q", text)
	}
	for c in ([]struct {
		text:         string,
		radix, value: i64,
	}{{"+5", 10, 5}, {"-0", 10, 0}, {"007", 10, 7}, {"Ff", 16, 255}, {"zZ", 36, 35 * 36 + 35}, {"-101", 2, -5}}) {
		value, ok := to_int(c.text, c.radix)
		testing.expectf(t, ok && value == c.value, "%q is %d", c.text, value)
	}
	_, ok := to_int("12", 2)
	testing.expect(t, !ok)
}

@(test)
reads_only_floats_written_out :: proc(t: ^testing.T) {
	wrong := []string {
		"", "-", ".", "+.", "e5", "1e", "1e+", "1.2.3", " 1", "1 ", "1f", "0x10", "1_000", "NaN", "Infinity", "+nan", "+inf", "1e400", "1e4294967297",
	}
	for text in wrong {
		value, ok := to_float(text)
		testing.expectf(t, !ok, "%q is %f", text, value)
	}
	for c in ([]struct {
		text:  string,
		value: f64,
	} {
		{"1", 1},
		{"+.5", 0.5},
		{"5.", 5},
		{"1.5E+3", 1500},
		{"25e-1", 2.5},
		{"1e-400", 0},
		{"inf", math.inf_f64(1)},
		{"-inf", math.inf_f64(-1)},
		{"9007199254740993", 9007199254740992}, // half way, so it's the even one
		{"0.1000000000000000055511151231257827021181583404541015625", 0.1}, // all there is of it
		{"1e23", 1e23}, // past the powers of ten that are exact
		{"123456789012345678", 123456789012345680},
	}) {
		value, ok := to_float(c.text)
		testing.expectf(t, ok && value == c.value, "%q is %f", c.text, value)
	}
	nan, _ := to_float("nan")
	zero, _ := to_float("-0")
	testing.expect_value(t, transmute(u64)nan, 0x7ff8000000000000) // no more bits than it needs, as `float.bits` gives them
	testing.expect_value(t, transmute(u64)zero, NEGATIVE_ZERO)
}
