#+build !wasi
package sloppy

import "core:testing"

@(test)
memory_functions_are_verified :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	make_fn :: proc(code: ..Lab_Op) -> Lab_Function {
		f := Lab_Function{name = "walk"}
		append(&f.params, .Obj)
		append(&f.code, ..code)
		return f
	}
	arg := Lab_Op{op = .Arg, kind = .Obj}
	read := Lab_Op{op = .Read, kind = .I64, a = 0, value = 16, line = 8}
	done := Lab_Op{op = .Return}
	good := make_fn(arg, read, {op = .Eq, kind = .Bool, a = 1, b = 1}, {op = .When, a = 2, target = 4}, done)
	testing.expect_value(t, lab_verify_memory(&good), "")
	bad := [?]Lab_Function {
		make_fn(arg, read), // falls off the end
		make_fn(arg, {op = .Read, kind = .I64, a = 0, value = -8, line = 8}, done), // before the object
		make_fn(arg, {op = .Read, kind = .I64, a = 0, line = 3}, done), // not a width
		make_fn(arg, {op = .Read, kind = .Obj, a = 0, line = 4}, done), // half a pointer
		make_fn(arg, read, {op = .Read, kind = .I64, a = 1, line = 8}, done), // through a number
		make_fn(arg, {op = .When, a = 0, target = 2}, done), // not a bool
		make_fn(arg, read, {op = .Eq, kind = .Bool, a = 1, b = 1}, {op = .When, a = 2, target = 9}, done), // out of the function
		make_fn(arg, {op = .Call, a = 0}, done), // no such call
		make_fn(arg, read, {op = .Write, a = 1, b = 1, line = 8}, done), // through a number
		make_fn(arg, read, {op = .Write, a = 0, b = 1, line = 3}, done), // not a width
		make_fn(arg, {op = .Const, kind = .Obj, value = 8}, done), // an address from nowhere
		make_fn(arg, read, {op = .Write, a = 0, b = 1, value = -8, line = 8}, done), // before the object
		make_fn(arg, {op = .Symbol, kind = .I64, a = 0}, done), // no such name
		make_fn(arg, read, {op = .Some, a = 1}), // from a function that returns nothing
		// Made on only one of the ways to where it's used.
		make_fn(arg, read, {op = .Eq, kind = .Bool, a = 1, b = 1}, {op = .When, a = 2, target = 5}, read, {op = .Eq, kind = .Bool, a = 4, b = 4}, done),
	}
	for &f, i in bad do testing.expectf(t, lab_verify_memory(&f) != "", "case %d was accepted", i)
}

@(test)
small_functions_are_valid :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for subtract in ([]bool{false, true}) {
		f := lab_store_entry({symbol = "add", location = "a.slop:1", offset = 24, subtract = subtract})
		testing.expectf(t, lab_verify_memory(&f) == "", "%s: %s", f.name, lab_verify_memory(&f))
	}
}
