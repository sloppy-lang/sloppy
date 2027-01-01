package lab

import "core:fmt"
import "core:strings"
import "core:testing"
import opt ".."

// Runs the first function of a module that's written as `opt.parse_lab` reads it.
@(private = "file")
run :: proc(t: ^testing.T, text: string, garbage: u64 = 1, most_steps: u32 = 1 << 15, loc := #caller_location) -> Outcome {
	testing.set_fail_timeout(t, MOST_OF_A_TURN)
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	functions, problem := opt.parse_lab(text, &arena)
	if problem != nil {
		testing.expectf(t, false, "%s\n%s", problem, text, loc = loc)
		return {}
	}
	module := opt.Lab_Module{version = opt.LAB_VERSION, inst_size = size_of(opt.Lab_Inst), functions = functions}
	by := interpreter(&module)
	by.most_steps = most_steps
	return interpret(by, 0, 0, garbage)
}

// A function that has two numbers as %0 and %1, and gives what the last of these lines makes. They're counted from 2, and what one of them goes to is 90, which
// gives 777.
@(private = "file")
with_two :: proc(a, b: i64, code: string) -> string {
	last := 2 + strings.count(code, "\n")
	holds := strings.has_suffix(code, "bool")
	return fmt.aprintf(
		"lab_fn_0_0_%s\n 0 const %d: i64\n 1 const %d: i64\n %s\n 80 return %%%d\n 90 const 777: i64\n 91 return %%90\n",
		holds ? "b() bool" : "i() i64",
		a,
		b,
		code,
		last,
	)
}

@(private = "file")
gives :: proc(made: i64, holds := false) -> string {
	return fmt.aprintf("lab_fn_0_0_%s\n 0 const %d: %s\n 1 return %%0\n", holds ? "b() bool" : "i() i64", made, holds ? "bool" : "i64")
}

// As in every version, so that a seed says the same module for as long as the maker isn't changed.
@(test)
a_seed_comes_to_the_same_as_ever :: proc(t: ^testing.T) {
	testing.set_fail_timeout(t, MOST_OF_A_TURN)
	context.allocator = context.temp_allocator
	for c in ([]struct {
			how:   Making,
			total: u64,
		} {
			{{functions = 32, size = 60, cas = true, beyond = true}, 0x99bb0b3b70ef3618},
			{{functions = 32, size = 60, cas = true, beyond = true, today = true}, 0xc0a435988234cde8},
			{{functions = 32, size = 60}, 0x643200f0795aa97d},
		}) {
		total: u64
		mix :: proc(total: ^u64, n: u64) {total^ = mixed(total^ ~ n) + 1}
		for seed in u64(0) ..< 8 {
			arena: opt.Arena
			module := make_module(seed, c.how, &arena)
			by := interpreter(&module)
			for i in 0 ..< len(module.functions) {
				for input in u64(0) ..< 4 {
					for garbage in u64(1) ..= 2 {
						said := strings.builder_make()
						is := interpret(by, i, seed * 1000 + input, garbage, input == 0 ? &said : nil)
						mix(&total, u64(is.end))
						mix(&total, is.seen)
						mix(&total, u64(is.steps))
						for text in ([]string{is.why, strings.to_string(said)}) do for letter in transmute([]u8)text do mix(&total, u64(letter))
					}
				}
			}
			opt.arena_clear(&arena)
			free_all(context.temp_allocator)
		}
		testing.expectf(t, total == c.total, "%v: 0x%x", c.how, total)
	}
}

@(private = "file")
f8 :: proc(n: f64) -> i64 {return transmute(i64)n}
@(private = "file")
f4 :: proc(n: f32) -> i64 {return i64(transmute(u32)n)}

@(test)
what_each_operation_makes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	SMALL, LARGE :: min(i64), max(i64)
	INF :: 0x7ff0000000000000
	for c in ([]struct {
			code: string,
			a, b: i64,
			made: i64,
		} {
			// That goes elsewhere if it overflows.
			{"2 add %0, %1 -> 90: i64", 3, -5, -2},
			{"2 add %0, %1 -> 90: i64", LARGE, 1, 777},
			{"2 add %0, %1 -> 90: i64", SMALL, -1, 777},
			{"2 sub %0, %1 -> 90: i64", 3, 5, -2},
			{"2 sub %0, %1 -> 90: i64", SMALL, 1, 777},
			{"2 mul %0, %1 -> 90: i64", -3, 5, -15},
			{"2 mul %0, %1 -> 90: i64", 1 << 32, 1 << 31, 777},
			{"2 mul %0, %1 -> 90: i64", SMALL, -1, 777},
			{"2 add.4s %0, %1 -> 90: i64", 0x7ffffffe, 1, 0x7fffffff},
			{"2 add.4s %0, %1 -> 90: i64", 0x7fffffff, 1, 777},
			{"2 add.4s %0, %1 -> 90: i64", -0x80000000, -1, 777},
			{"2 sub.4s %0, %1 -> 90: i64", -0x7fffffff, 1, -0x80000000},
			{"2 sub.4s %0, %1 -> 90: i64", -0x80000000, 1, 777},
			{"2 mul.4s %0, %1 -> 90: i64", -65536, 32768, -0x80000000},
			{"2 mul.4s %0, %1 -> 90: i64", 65536, 32768, 777},
			{"2 add.4 %0, %1 -> 90: i64", 0xfffffffe, 1, 0xffffffff},
			{"2 add.4 %0, %1 -> 90: i64", 0xffffffff, 1, 777},
			{"2 sub.4 %0, %1 -> 90: i64", 5, 3, 2},
			{"2 sub.4 %0, %1 -> 90: i64", 3, 5, 777},
			{"2 mul.4 %0, %1 -> 90: i64", 65536, 65535, 0xffff0000},
			{"2 mul.4 %0, %1 -> 90: i64", 65536, 65536, 777},
			{"2 mul.4 %0, %1 -> 90: i64", 0xffffffff, 0xffffffff, 777},

			// Of all of a number, or its low bytes.
			{"2 and %0, %1: i64", 12, 10, 8},
			{"2 or %0, %1: i64", 12, 10, 14},
			{"2 xor %0, %1: i64", 12, 10, 6},
			{"2 wmul %0, %1: i64", LARGE, 2, -2},
			{"2 wmul.1 %0, %1: i64\n 3 extend.1 %2: i64", 20, 20, 144},
			{"2 xor.2 %0, %1: i64\n 3 extend.2s %2: i64", 0x7000, 0x12f000, -0x8000},
			{"2 offset %0 + %1 * 8: i64", 40, -3, 16},
			{"2 offset.2 %0 + %1 * -1: i64\n 3 extend.2 %2: i64", 3, 5, 0xfffe},
			{"2 at %0 + 24: i64", 40, 0, 64},
			{"2 at %0 - 48: i64", 40, 0, -8},
			{"2 extend.1 %0: i64", 0x1ff, 0, 0xff},
			{"2 extend.1s %0: i64", 0x1ff, 0, -1},
			{"2 extend.2s %0: i64", 0x8000, 0, -0x8000},
			{"2 extend.4 %0: i64", -1, 0, 0xffffffff},
			{"2 extend.4s %0: i64", 0x80000000, 0, -0x80000000},
			{"2 extend.8 %0: i64", -1, 0, -1},
			{"2 shl %0, %1: i64", 1, 63, SMALL},
			{"2 shr %0, %1: i64", -1, 1, LARGE},
			{"2 sar %0, %1: i64", -8, 1, -4},
			{"2 shl.2 %0, %1: i64\n 3 extend.2 %2: i64", 0xc001, 1, 0x8002},
			{"2 shr.1 %0, %1: i64", 0x80, 7, 1},
			{"2 sar.1 %0, %1: i64", -128, 7, -1},

			{"2 div %0, %1: i64", -7, 2, -3},
			{"2 rem %0, %1: i64", -7, 2, -1},
			{"2 udiv %0, %1: i64", -1, 2, LARGE},
			{"2 urem %0, %1: i64", -1, 10, 5},
			{"2 div.4s %0, %1: i64", -7, 2, -3},
			{"2 div.4 %0, %1: i64", 0xffffffff, 2, 0x7fffffff},
			{"2 rem.1s %0, %1: i64", -7, 4, -3},
			{"2 rem.1 %0, %1: i64", 249, 4, 1},
			{"2 div.1s %0, %1: i64", -128, 1, -128},

			{"2 lt %0, %1: bool", -1, 1, 1},
			{"2 lt %0, %1: bool", 1, 1, 0},
			{"2 le %0, %1: bool", 1, 1, 1},
			{"2 le %0, %1: bool", 1, -1, 0},
			{"2 gt %0, %1: bool", 1, -1, 1},
			{"2 gt %0, %1: bool", 1, 1, 0},
			{"2 ge %0, %1: bool", 1, 1, 1},
			{"2 ge %0, %1: bool", -1, 1, 0},
			{"2 eq %0, %1: bool", 5, 5, 1},
			{"2 eq %0, %1: bool", 5, 6, 0},
			{"2 ne %0, %1: bool", 5, 6, 1},
			{"2 ne %0, %1: bool", 5, 5, 0},
			{"2 ult %0, %1: bool", -1, 1, 0},
			{"2 ult %0, %1: bool", 1, 1, 0},
			{"2 ult %0, %1: bool", 1, -1, 1},
			{"2 ule %0, %1: bool", 1, 1, 1},
			{"2 ule %0, %1: bool", -1, 1, 0},

			{"2 fadd.8 %0, %1: i64", f8(1.5), f8(2.25), f8(3.75)},
			{"2 fsub.8 %0, %1: i64", f8(1.5), f8(2.25), f8(-0.75)},
			{"2 fmul.8 %0, %1: i64", f8(1.5), f8(-2), f8(-3)},
			{"2 fdiv.8 %0, %1: i64", f8(1), f8(0), INF},
			{"2 fadd.4 %0, %1: i64", f4(1.5), f4(2.25), f4(3.75)},
			{"2 fdiv.4 %0, %1: i64", f4(1), f4(3), f4(1.0 / 3.0)},
			{"2 flt.8 %0, %1: bool", f8(-1), f8(1), 1},
			{"2 flt.8 %0, %1: bool", f8(1), f8(1), 0},
			{"2 fle.8 %0, %1: bool", f8(1), f8(1), 1},
			{"2 fle.8 %0, %1: bool", i64(NAN8), f8(1), 0},
			{"2 feq.8 %0, %1: bool", 0, f8(-0.0), 1},
			{"2 feq.8 %0, %1: bool", i64(NAN8), i64(NAN8), 0},
			{"2 fne.8 %0, %1: bool", i64(NAN8), i64(NAN8), 1},
			{"2 flt.4 %0, %1: bool", f4(-1), f4(1), 1},
			{"2 from_int.8 %0: i64", -3, 0, f8(-3)},
			{"2 from_int.4 %0: i64", 16777217, 0, f4(16777216)},
			{"2 to_int.8.8 %0: i64", f8(-3.9), 0, -3},
			{"2 to_int.8.8 %0: i64", f8(-9223372036854775808), 0, SMALL},
			{"2 to_int.8.4 %0: i64\n 3 extend.4s %2: i64", f8(-2147483648.5), 0, -0x80000000},
			{"2 to_int.4.8 %0: i64", f4(1 << 40), 0, 1 << 40},
			{"2 to_float.8.4 %0: i64", f8(0.1), 0, f4(0.1)},
			{"2 to_float.4.8 %0: i64", f4(0.5), 0, f8(0.5)},

			// What's in a slot or in memory.
			{"2 slot %0: slot\n 3 store %2, %1\n 4 load %2: i64", 5, 6, 6},
			{"2 slot %0: slot\n 3 load %2: i64", 5, 6, 5},
			{"2 room 16: obj\n 3 write.8 %2 + 8, %0\n 4 read.2 %2 + 12: i64", 0x112283445566, 0, 0x1122},
			{"2 room 16: obj\n 3 write.8 %2 + 8, %0\n 4 read.2s %2 + 9: i64", 0x112283445566, 0, 0x4455},
			{"2 room 16: obj\n 3 write.8 %2 + 8, %0\n 4 read.1s %2 + 11: i64", 0x112283445566, 0, 0x83 - 0x100},
			{"2 room 16: obj\n 3 write.8 %2 + 8, %0\n 4 read.1 %2 + 11: i64", 0x112283445566, 0, 0x83},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 write.2 %2 + 2, %1\n 5 read.8 %2: i64", -1, 0x123456, 0xffffffff3456ffff - 1 << 64},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 swap.4 %2, %1: i64", -1, 9, 0xffffffff},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 swap.4 %2, %1: i64\n 5 read.8 %2: i64", -1, 9, 0xffffffff00000009 - 1 << 64},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 swap_add.4 %2, %1: i64\n 5 read.8 %2: i64", 0xffffffff, 9, 8},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 cas.8 %2, %0 to %1: i64\n 5 read.8 %2: i64", 4, 9, 9},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 cas.8 %2, %1 to %1: i64\n 5 read.8 %2: i64", 4, 9, 4},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 const 7: i64\n 5 cas.1 %2, %1 to %4: i64\n 6 read.8 %2: i64", 0x109, 0x209, 0x107},
			{"2 symbol tab_words: obj\n 3 read.8 %2 + 56: i64", 0, 0, 42},
			{"2 symbol lab_fn_0_0_i: i64\n 3 symbol lab_fn_0_0_i: i64\n 4 xor %2, %3: i64", 0, 0, 0},
			{"2 symbol weak_gone weak: i64", 0, 0, 0},

			// Where it goes.
			{"2 jump -> 90", 0, 0, 777},
			{"2 lt %0, %1: bool\n 3 when %2 -> 90", 1, 2, 777},
			{"2 lt %0, %1: bool\n 3 when %2 -> 90\n 4 loop\n 5 at %0 + 0: i64", 2, 1, 2},
			{"2 lt %0, %1: bool\n 3 unless %2 -> 90", 2, 1, 777},
			{"2 lt %0, %1: bool\n 3 unless %2 -> 90\n 4 loop\n 5 at %0 + 0: i64", 1, 2, 1},
			{"2 slot %0: slot\n 3 load %2: i64\n 4 at %3 - 1: i64\n 5 store %2, %4\n 6 lt %1, %4: bool\n 7 when %6 -> 3\n 8 load %2: i64", 9, 4, 4},
		}) {
		holds := strings.has_suffix(c.code, "bool")
		for garbage in u64(1) ..= 2 {
			is := run(t, with_two(c.a, c.b, c.code), garbage)
			testing.expectf(t, is.end == .Back && is.seen == run(t, gives(c.made, holds)).seen, "`%s` of %d and %d isn't %d. %s", c.code, c.a, c.b, c.made, is.why)
		}
	}
}

// A writer can do as it likes with these, so nobody may rely on one of them.
@(test)
what_nobody_says_is_another_with_other_garbage :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for code in ([]string {
			"2 wmul.4 %0, %1: i64",
			"2 shl.1 %0, %1: i64",
			"2 offset.2 %0 + %1 * 1: i64",
			"2 fdiv.8 %1, %1: i64",
			"2 fdiv.4 %1, %1: i64",
			"2 const 0x7ff8000000000000: i64\n 3 to_float.8.4 %2: i64",
			"2 const 0x7fc00000: i64\n 3 to_float.4.8 %2: i64",
			"2 const 0x7ff8000000000000: i64\n 3 to_float.8.8 %2: i64",
			"2 call out_1_0_b() i64: i64",
			"2 call out_1_0_v() i64: i64",
		}) {
		open(t, with_two(5, 0, code))
	}
	// A word that's taken for a Bool has anything above its low byte, whoever gives it.
	open(t, "lab_fn_0_y_i(i64) i64\n 0 arg 0: i64\n 1 return %0\n")
	open(t, strings.concatenate({with_two(0, 0, "2 call lab_fn_1_0_b() i64: i64"), "lab_fn_1_0_b() bool\n 0 const 1: bool\n 1 return %0\n"}))
	open(t, strings.concatenate({with_two(1, 0, "2 call lab_fn_1_y_i(%0 bool) i64: i64"), "lab_fn_1_y_i(i64) i64\n 0 arg 0: i64\n 1 return %0\n"}))

	open :: proc(t: ^testing.T, text: string, loc := #caller_location) {
		one, other := run(t, text, 1), run(t, text, 2)
		testing.expectf(t, one.end == .Back && other.end == .Back && one.seen != other.seen, "%s %s", text, one.why, loc = loc)
	}
}

@(test)
what_a_function_must_not_do :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	// A constant with the address of something, where that's at `at`.
	named: cstring
	at: u32
	find: for n in 0 ..< 200 {
		named = fmt.caprintf("con_%d", n)
		is, _ := constant(named)
		for address in is.addresses[:] do if !address.fixed {
			at = address.at
			break find
		}
	}
	part := fmt.aprintf("2 symbol %s: obj\n 3 read.4 %%2 + %d: i64", named, at)
	one, _ := constant("con_1")
	over_its_end := fmt.aprintf("2 symbol con_1: obj\n 3 read.8 %%2 + %d: i64", len(one.bytes) - 7)
	for c in ([]struct {
			code: string,
			a, b: i64,
			why:  string,
		} {
			{"2 add.4 %0, %1 -> 90: i64", -1, 1, "a number that isn't extended"},
			{"2 mul.4s %0, %1 -> 90: i64", 1, 0x80000000, "a number that isn't extended"},
			{"2 shr.1 %0, %1: i64", 0x100, 1, "a number that isn't extended"},
			{"2 sar.2 %0, %1: i64", 0xffff, 1, "a number that isn't extended"},
			{"2 div.4s %0, %1: i64", 0xffffffff, 1, "a number that isn't extended"},
			{"2 rem.2 %0, %1: i64", 1, -1, "a number that isn't extended"},
			{"2 shl %0, %1: i64", 1, 64, "a shift by too much"},
			{"2 shl.1 %0, %1: i64", 1, 8, "a shift by too much"},
			{"2 sar %0, %1: i64", 1, -1, "a shift by too much"},
			{"2 div %0, %1: i64", 1, 0, "a division by 0"},
			{"2 urem %0, %1: i64", 1, 0, "a division by 0"},
			{"2 rem.1 %0, %1: i64", 1, 0, "a division by 0"},
			{"2 div %0, %1: i64", min(i64), -1, "a division that overflows"},
			{"2 rem.1s %0, %1: i64", -128, -1, "a division that overflows"},
			{"2 fadd.4 %0, %1: i64", 1 << 32, 0, "a float with something above it"},
			{"2 to_int.4.8 %0: i64", 1 << 32, 0, "a float with something above it"},
			{"2 to_int.8.8 %0: i64", f8(9223372036854775808), 0, "a float that doesn't fit"},
			{"2 to_int.8.4 %0: i64", f8(-2147483649), 0, "a float that doesn't fit"},
			{"2 to_int.8.4 %0: i64", i64(NAN8), 0, "a float that doesn't fit"},
			{"2 literal lab_str_9: str", 0, 0, "no such literal"},
			{"2 symbol nothing: obj", 0, 0, "no such symbol"},

			{"2 read.1 %0: i64", 0, 0, "nothing's there"},
			{"2 write.8 %0, %1", SHARED_BASE + 1632 - 7, 0, "nothing's there"},
			{"2 room 8: obj\n 3 read.8 %2: i64", 0, 0, "nothing's there"}, // it isn't written yet
			{"2 room 8: obj\n 3 write.4 %2, %0\n 4 read.8 %2: i64", 0, 0, "nothing's there"},
			{"2 room 8: obj\n 3 write.8 %2 + 1, %0", 0, 0, "nothing's there"},
			{"2 room 8: obj\n 3 swap.8 %2, %0: i64", 0, 0, "nothing's there"},
			{"2 swap.4 %0, %1: i64", SHARED_BASE + 2, 0, "nothing's there"}, // not at a multiple of 4
			{"2 read.8 atomic %0: i64", SHARED_BASE + 4, 0, "nothing's there"},
			{"2 symbol tab_words: obj\n 3 write.8 %2, %0", 0, 0, "nothing's there"}, // which never changes
			{"2 symbol tab_x: obj\n 3 write.8 %2, %0", 0, 0, "nothing's there"},
			{"2 symbol tab_x: obj\n 3 read.8 %2 + 32: i64", 0, 0, "nothing's there"},
			{"2 symbol tls_data thread: obj\n 3 read.8 %2 + 25: i64", 0, 0, "nothing's there"},
			{"2 symbol sl_unwinding thread: obj\n 3 read.2 %2: i64", 0, 0, "nothing's there"},
			{"2 symbol con_1: obj\n 3 write.1 %2, %0", 0, 0, "nothing's there"},
			{"2 symbol con_1: obj\n 3 read.1 %2 - 1: i64", 0, 0, "nothing's there"},
			{over_its_end, 0, 0, "nothing's there"},
			{"2 call sl_alloc(%0, %1) obj: obj\n 3 write.4 %2, %1\n 4 call sl_free(%2) void\n 5 read.8 %2 + 8: i64", 48, 0, "nothing's there"},
			{part, 0, 0, "it's part of an address, which is another in each run"},
			{"2 room 8: obj\n 3 write.8 %2, %0\n 4 read.1 %2: bool", 2, 0, NO_BOOL},

			{"2 call out_1_b_v(%0 bool) void", 2, 0, NO_BOOL},
			{"2 call out_1_b_v(%0 i64) void", 2, 0, BOOL_GIVEN},
			{"2 call out_1_y_v(%0 i64) void", 2, 0, BOOL_GIVEN},
			{"2 call out_1_i_v() void", 0, 0, "another number of arguments than has out_1_i_v"},
			{"2 call nobody() void", 0, 0, "nobody knows nobody"},
			{"2 call out_1_0_r(%0 sret) void", SHARED_BASE + 1632 - 31, 0, "another number of arguments than has out_1_0_r"},
			{"2 call out_1_r_v(%0 i64) void", SHARED_BASE + 1632 - 31, 0, "a call is given an address with less there than a result takes"},
			{"2 call_ptr %0() void", 8, 0, "a call of what's no function"},
			{"2 symbol out_1_0_v: i64\n 3 at %2 + 8: i64\n 4 call_ptr %3() void", 0, 0, "a call of what's no function"},
			{"2 symbol con_1: obj\n 3 call_ptr %2() void", 0, 0, "a call of what's no function"},
			{"2 const 0x7e0000100000: i64\n 3 call_ptr %2() void", 0, 0, "a call of what's no function"},
			// The second name of the module, which only the compiler can call.
			{"2 call lab_ref_none() obj: obj\n 3 const 0x7e0000000010: i64\n 4 call_ptr %3() void", 0, 0, "a call of what's no function"},
		}) {
		// It's the last line that does it, and the text says so.
		last := strings.trim_space(c.code[strings.last_index_byte(c.code, '\n') + 1:])
		operation := last[2:][:strings.index_byte(last[2:], ' ')]
		want := fmt.aprintf(":%s: %s in `%s ", last[:1], c.why, operation)
		is := run(t, with_two(c.a, c.b, c.code))
		testing.expectf(t, is.end == .Undefined && strings.contains(is.why, want), "`%s` is %v: %s", c.code, is.end, is.why)
	}
	is := run(t, "lab_fn_0_i_i() i64\n 0 const 1: i64\n 1 return %0\n")
	testing.expect(t, is.end == .Undefined && is.why == "lab_fn_0_i_i doesn't say what it's to be called with")
}

@(test)
what_functions_give_each_other :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([]struct {
			calls, called: string,
			made:          i64, // or what's wrong
			why:           string,
		} {
			{"2 call lab_fn_1_ii_i(%0, %1) i64: i64", "ii_i(i64, i64) i64\n 0 arg 1: i64\n 1 return %0", 2, ""},
			{"2 symbol lab_fn_1_ii_i: obj\n 3 call_ptr %2(%0, %1) i64: i64", "ii_i(i64, i64) i64\n 0 arg 0: i64\n 1 return %0", 1, ""},
			{"2 call lab_fn_1_0_t() optional: i64\n 3 payload %2: i64", "0_t() optional\n 0 const 5: i64\n 1 some %0", 5, ""},
			{"2 call lab_fn_1_0_t() optional: i64", "0_t() optional\n 0 const 5: i64\n 1 some %0", 0, ""},
			{"2 call lab_fn_1_0_t() optional: i64", "0_t() optional\n 0 none", 1, ""},
			{"2 call lab_fn_1_0_h() f64_f64: i64\n 3 payload %2: i64\n 4 offset %2 + %3 * 10: i64", "0_h() f64_f64\n 0 const 5: i64\n 1 const 6: i64\n 2 pair %0, %1", 65, ""},
			{"2 call lab_fn_1_0_b() bool: bool\n 3 when %2 -> 90", "0_b() bool\n 0 const 1: bool\n 1 return %0", 777, ""},
			// One side has it as a Bool, and the other as a word.
			{"2 call lab_fn_1_0_b() i64: i64\n 3 extend.1 %2: i64", "0_b() bool\n 0 const 1: bool\n 1 return %0", 1, ""},
			{"2 call lab_fn_1_y_i(%0 bool) i64: i64\n 3 extend.1 %2: i64", "y_i(i64) i64\n 0 arg 0: i64\n 1 return %0", 1, ""},
			{"2 call lab_fn_1_b_i(%0 i64) i64: i64", "b_i(bool) i64\n 0 arg 0: bool\n 1 when %0 -> 4\n 2 const 3: i64\n 3 return %2\n 4 const 4: i64\n 5 return %4", 4, ""},
			{"2 call lab_fn_1_b_i(%1 i64) i64: i64", "b_i(bool) i64\n 0 const 3: i64\n 1 return %0", 0, BOOL_GIVEN},
			{"2 const 0x100: i64\n 3 symbol lab_fn_1_b_i: obj\n 4 call_ptr %3(%2) i64: i64", "b_i(bool) i64\n 0 const 3: i64\n 1 return %0", 0, BOOL_GIVEN},
			{"2 call lab_fn_1_0_i() bool: bool\n 3 when %2 -> 90", "0_i() i64\n 0 const 2: i64\n 1 return %0", 0, "a word that's no BOOL is taken for one"},
			{"2 call lab_fn_1_i_i() i64: i64", "i_i(i64) i64\n 0 const 2: i64\n 1 return %0", 0, "another number of arguments than has lab_fn_1_i_i"},
			// What was in a function's frame is gone when it's back.
			{"2 call lab_fn_1_0_i() i64: i64\n 3 read.8 %2: i64", "0_i() i64\n 0 room 8: obj\n 1 write.8 %0, %0\n 2 return %0", 0, "nothing's there"},
			{
				"2 room 8: obj\n 3 write.8 %2, %0\n 4 call lab_fn_1_w_v(%2) void\n 5 read.8 %2: i64",
				"w_v(obj) void\n 0 arg 0: obj\n 1 const 9: i64\n 2 room 8: obj\n 3 write.8 %2, %0\n 4 write.8 %0, %1\n 5 return",
				9,
				"",
			},
		}) {
		text := strings.concatenate({with_two(1, 2, c.calls), "lab_fn_1_", c.called, "\n"})
		for garbage in u64(1) ..= 2 {
			is := run(t, text, garbage)
			if c.why == "" do testing.expectf(t, is.end == .Back && is.seen == run(t, gives(c.made)).seen, "`%s` isn't %d. %s", c.calls, c.made, is.why)
			else do testing.expectf(t, is.end == .Undefined && strings.contains(is.why, c.why), "`%s`: %s", c.calls, is.why)
		}
	}
	// An outside function writes all 32 bytes that it's told of.
	is := run(t, with_two(0, 0, "2 room 32: obj\n 3 call out_1_r_v(%2 i64) void\n 4 read.8 %2 + 24: i64"))
	testing.expectf(t, is.end == .Back, "%s", is.why)
	// What's wrong in a function that's called is said of that one.
	is = run(t, strings.concatenate({with_two(0, 0, "2 call lab_fn_1_i_i(%0) i64: i64"), "lab_fn_1_i_i(i64) i64\n 0 arg 0: i64\n 1 div %0, %0: i64\n 2 return %1\n"}))
	testing.expectf(t, is.why == "lab_fn_1_i_i:1: a division by 0 in `div %0, %0: i64`", "%s", is.why)
}

@(test)
what_ends_a_run :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	is := run(t, "lab_fn_0_0_v() void\n 0 trap\n")
	testing.expect(t, is.end == .Trapped && is.steps == 1)
	is = run(t, "lab_fn_0_0_v() void\n 0 loop\n 1 jump -> 0\n", most_steps = 100)
	testing.expect(t, is.end == .Long && is.steps == 101 && is.why == "")
	is = run(t, "lab_fn_0_0_v() void\n 0 loop\n 1 return\n", most_steps = 2)
	testing.expect(t, is.end == .Back && is.steps == 2)
	// As many calls in each other as there can be.
	is = run(t, "lab_fn_0_0_v() void\n 0 call lab_fn_0_0_v() void\n 1 return\n")
	testing.expect(t, is.end == .Long && is.steps == 200)
	// And as much as the frames hold. This one has 32 of 8 KB.
	is = run(t, "lab_fn_0_0_v() void\n 0 room 8192: obj\n 1 call lab_fn_0_0_v() void\n 2 return\n")
	testing.expect(t, is.end == .Long && is.steps == 64)
	// The values of 131 of these fit, which makes 1,001 steps for each.
	b := strings.builder_make()
	strings.write_string(&b, "lab_fn_0_0_v() void\n")
	for i in 0 ..< 998 do fmt.sbprintf(&b, "%d loop\n", i)
	strings.write_string(&b, "998 call lab_fn_0_0_v() void\n 999 return\n")
	is = run(t, strings.to_string(b), most_steps = max(u32))
	testing.expect(t, is.end == .Long && is.steps == 131 * 999)
	is = run(t, "lab_fn_0_0_v() void\n 0 const 48: i64\n 1 const 0: obj\n 2 loop\n 3 call sl_alloc(%0, %1) obj: obj\n 4 jump -> 2\n")
	testing.expectf(t, is.end == .Stopped, "%v %s", is.end, is.why)
}

// What's left over from a run that ended in the middle of things is nothing to the next.
@(test)
a_run_begins_anew :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	arena: opt.Arena
	defer opt.arena_clear(&arena)
	functions, _ := opt.parse_lab(
		`lab_fn_0_i_i(i64) i64
		 0 arg 0: i64
		 1 room 16: obj
		 2 write.8 %1, %0
		 3 symbol tls_data thread: obj
		 4 write.8 %3, %0
		 5 call lab_fn_0_i_i(%0) i64: i64
		 6 return %5
		lab_fn_1_0_i() i64
		 0 symbol tls_data thread: obj
		 1 read.8 %0: i64
		 2 return %1
		lab_fn_2_0_v() void
		 0 const 0: i64
		 1 div %0, %0: i64
		 2 return
		`,
		&arena,
	)
	module := opt.Lab_Module{functions = functions}
	by := interpreter(&module)
	first: [3]Outcome
	for i in 0 ..< 3 do first[i] = interpret(by, i, 5, 1)
	testing.expect(t, first[0].end == .Long && first[1].end == .Back && first[2].end == .Undefined)
	for i in ([]int{2, 1, 0, 1, 2, 0}) do testing.expect_value(t, interpret(by, i, 5, 1), first[i])
	testing.expect(t, interpret(by, 1, 6, 1).seen != first[1].seen, "another seed is other input")
}
