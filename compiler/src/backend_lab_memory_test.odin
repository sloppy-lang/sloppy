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
	makers := make([dynamic]Lab_Maker)
	for kind in Lab_Maker_Kind {
		m := Lab_Maker{symbol = "made", alias = "again", entry = "helper", drop = "drop_1", kind = kind, count = 1}
		if kind == .Variant {
			m.size = 32
			m.offsets[0] = 24
			whole := m
			whole.entry = ""
			append(&makers, whole)
		}
		if kind == .Record {
			// A nullable word after its tag, and then a bool.
			m.count, m.size, m.options = 2, 40, 1
			m.offsets[0], m.offsets[1] = 16, -32
		}
		append(&makers, m)
	}
	float := Lab_Maker{symbol = "push", entry = "fn_0_list_push_f64", kind = .ListPush}
	append(&makers, float)
	walks := [?]Lab_Walk{{name = "drop_2", mask = 0b1100, release = true}}
	updates := [?]Lab_Update{{symbol = "with", drop = "drop_1", count = 2, plan = 1 << 63}}
	counts := [?]Lab_Count_Entry{{name = "rel_1", tags = 1}, {name = "rel_2", tags = 2}, {name = "ret_3", tags = 3, retain = true}}
	stores := [?]Lab_Store_Entry{{symbol = "add", location = "a.slop:1", offset = 24}}
	out := make([dynamic]Lab_Function)
	left := lab_entries(&out, makers[:], walks[:], updates[:], counts[:], stores[:], {"index"})
	// What passes on arguments nobody counted, or that aren't words, stays as it was.
	testing.expect_value(t, len(left), 2)
	for m in left do testing.expect(t, m.kind == .WireForward || m.symbol == "push")
	callback := Lab_Callback_Entry{name = "entry", target = "body", count = 2, args = 8}
	callback.offsets[0], callback.offsets[1] = 24, -32
	append(&out, lab_callback_entry_of(callback))
	callback.unit = true
	append(&out, lab_callback_entry_of(callback))
	callback.unit, callback.option = false, true
	append(&out, lab_callback_entry_of(callback))
	for &f in out do testing.expectf(t, lab_verify_memory(&f) == "", "%s: %s", f.name, lab_verify_memory(&f))
}

@(test)
adapted_entries_forward_parameters :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	unit := lab_adapted_entry_of(Lab_Adapted_Entry{name = "entry", target = "body", params = {.Obj, .Bool, .I64}})
	testing.expect_value(t, lab_verify_memory(&unit), "")
	testing.expect_value(t, len(unit.params), 3)
	testing.expect_value(t, len(unit.calls), 1)
	testing.expect_value(t, len(unit.calls[0].args), 3)
	testing.expect_value(t, unit.calls[0].params[0], .Obj)
	testing.expect_value(t, unit.calls[0].params[1], .Bool)
	testing.expect_value(t, unit.calls[0].params[2], .I64)
	option := lab_adapted_entry_of(Lab_Adapted_Entry{name = "entry", target = "body", params = {.Obj, .Str}, option = true})
	testing.expect_value(t, lab_verify_memory(&option), "")
	testing.expect_value(t, option.result, .Optional)
	testing.expect_value(t, len(option.calls[0].args), 2)
	testing.expect_value(t, option.calls[0].result, .Obj)
	testing.expect_value(t, option.calls[0].params[1], .Str)
}
