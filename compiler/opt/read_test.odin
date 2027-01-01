#+build !wasi
package opt

import "core:testing"

// `read`, for what the text of a module's code can't say. The rest is in tests/opt/read.txt.

// What `read` makes of it, which `check` has to pass.
@(private = "file")
function_read :: proc(t: ^testing.T, from: ^Lab_Fn, arena: ^Arena) -> ^Function {
	f, problem := read(from, arena)
	if problem == nil do problem = check(f)
	if !testing.expect_value(t, problem, nil) do testing.fail_now(t)
	return f
}

// A field that's read directly comes with which field it is where a READ says whether there's a sign. It's never a number narrower than a word, so that means
// nothing, and the writers look at it only for one that is.
@(test)
what_a_bool_or_a_word_says_of_a_sign_is_none :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	takes := Lab_Sig{name = "takes", result = .Void, count = 3, params = {0 = .Bool, 1 = .I64, 2 = .Str}}
	code := []Lab_Inst {
		{op = .Arg, kind = .Obj},
		{op = .Read, kind = .Bool, value = 16, few = {0 = 1, 1 = 1}},
		{op = .Read, kind = .I64, value = 24, few = {0 = 8, 1 = 2}},
		{op = .Read, kind = .Str, value = 32, few = {0 = 8, 1 = 3}},
		{op = .Call, kind = .Void, callee = &takes, few = {0 = 1, 1 = 2, 2 = 3}},
		{op = .Read, kind = .I64, few = {0 = 4, 1 = 1}},
		{op = .Return, a = 5},
	}
	code[4].args = raw_data(code[4].few[:])
	from := Lab_Fn{sig = {name = "f", result = .I64, count = 1, params = {0 = .Obj}}, code = code}
	wanted, problem := parse(`
		fn f(obj) i64 {
		b0:
			v1 = load1 p0 + 16
			v2 = ne v1, 0
			v3 = load8 p0 + 24
			v4: address = load8 p0 + 32
			call takes(bool v2, i64 v3, str v4) void
			v5 = load4 signed p0
			return v5
		}
	`, &arena)
	if !testing.expect_value(t, problem, nil) do return
	testing.expect_value(t, text_of(function_read(t, &from, &arena)), text_of(wanted[0]))
}

// The longest functions there are, where a slot is asked for once at the end: the way up from there comes past all that's before it.
@(test)
ways_that_meet_thousands_of_times :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	nothing := Lab_Sig{name = "nothing", result = .Void}
	code := make([dynamic]Lab_Inst)
	append(&code, Lab_Inst{op = .Arg, kind = .Bool}, Lab_Inst{op = .Const, kind = .I64}, Lab_Inst{op = .Slot, kind = .Slot, a = 1}, Lab_Inst{op = .Slot, kind = .Slot, a = 1})
	for i in 0 ..< 5400 { // three instructions each: a module's function has up to 16,384 with its parameters
		append(&code, Lab_Inst{op = .Unless, target = u16(len(code) + 2)})
		append(&code, i % 2 == 1 ? Lab_Inst{op = .Store, a = 2, b = 1} : Lab_Inst{op = .Call, callee = &nothing})
		append(&code, Lab_Inst{op = .Loop})
	}
	first := u16(len(code))
	append(&code, Lab_Inst{op = .Load, kind = .I64, a = 2}, Lab_Inst{op = .Load, kind = .I64, a = 3})
	append(&code, Lab_Inst{op = .Offset, kind = .I64, a = first, b = first + 1, value = 1}, Lab_Inst{op = .Return, a = first + 2})
	from := Lab_Fn{sig = {name = "f", result = .I64, count = 1, params = {0 = .Bool}}, code = code[:]}
	f := function_read(t, &from, &arena)
	// All ways bring the 0 that's stored each time.
	for block in f.blocks.items do testing.expect_value(t, len(block.params.items), 0)
}
