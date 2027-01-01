#+build !wasi
package opt

import "core:strings"
import "core:testing"

// `write`, for what a case in tests/opt/write.txt can't say.

// What's written has 16 bits for each instruction, and the native writer numbers parameters with them.
@(test)
a_function_that_is_too_long_is_given_back_without_code :: proc(t: ^testing.T) {
	for count in ([]int{32765, 32766}) { // and there's a parameter, and a RETURN
		memory, arena: Arena
		defer arena_clear(&memory)
		defer arena_clear(&arena)
		context.allocator = arena_allocator(&memory)
		f := new_function(&arena, {name = "f", result = .I64, count = 1, params = {0 = .I64}})
		by := floating(f, {op = .Param, kind = .Word})
		last := by
		for _ in 0 ..< count do last = add_inst(f, 0, {op = .Xor, kind = .Word, a = last, b = by})
		add_inst(f, 0, {op = .Return, a = last})
		testing.expect_value(t, check(f), nil)
		written, problem := write(f, &arena)
		testing.expect_value(t, problem, nil)
		testing.expect_value(t, written.sig, f.sig)
		if !testing.expect_value(t, len(written.code), count == 32765 ? count + 2 : 0) || written.code == nil do continue
		testing.expect_value(t, written.code[count + 1].a, u16(count))
	}
}

// Where it came from is what says where in the source it is, for a debugger.
@(test)
a_function_keeps_its_name_and_file :: proc(t: ^testing.T) {
	memory, arena: Arena
	defer arena_clear(&memory)
	defer arena_clear(&arena)
	context.allocator = arena_allocator(&memory)
	from := Lab_Fn{sig = {name = "f"}, code = {{op = .Return}}, file = "a.slop", name = "total"}
	f, problem := read(&from, &arena)
	if !testing.expect_value(t, problem, nil) do return
	written, wrong := write(f, &arena)
	testing.expect_value(t, wrong, nil)
	testing.expect(t, written.file == "a.slop" && written.name == "total", "they aren't what they were")
	testing.expect(t, written.lines == nil && written.names == nil, "it has lines or names that are another function's")
}

@(test)
what_a_pass_left_wrong_is_not_written :: proc(t: ^testing.T) {
	Case :: struct {
		says:   string,
		change: proc(f: ^Function),
	}
	cases := []Case {
		// A value that's used before it's made, and one that was replaced and is still used.
		{"is used where it isn't made", proc(f: ^Function) {
			code := f.blocks.items[0].code.items
			code[0], code[1] = code[1], code[0]
		}},
		{"is an operation that can't be there", proc(f: ^Function) {replace(f, f.blocks.items[0].code.items[0], constant(f, 3))}},
	}
	for c in cases {
		memory, arena: Arena
		defer arena_clear(&memory)
		defer arena_clear(&arena)
		context.allocator = arena_allocator(&memory)
		functions, problem := parse("fn f(i64) i64 {\nb0:\n v1 = xor p0, 5\n v2 = and v1, 6\n return v2\n}\n", &arena)
		if !testing.expect_value(t, problem, nil) do return
		c.change(functions[0])
		_, problem = write(functions[0], &arena)
		why, wrong := problem.?
		testing.expectf(t, wrong && strings.contains(why, c.says), "where it %s, this is what's said: %s", c.says, why)
	}
}
