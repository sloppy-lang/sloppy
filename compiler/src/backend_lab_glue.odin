package sloppy

import "core:math"
import "core:strings"

// What a body calls to take an assertion apart, to wait for a task, or to look through a weak reference, as IR. Each does what the C
// that's written for it does: see lab_assert_bridge, lab_assert_format_bridge and lab_shape_body.

// A LabAssert: a header, a builder, and what's being passed on.
@(private = "file")
TEXT_AT :: 16
@(private = "file")
PENDING_AT :: TEXT_AT + LAB_BUILDER_SIZE

@(private = "file")
part_at :: proc(c: ^Lab_Con, object: int, at: i64) -> int {return lab_mem_op(&c.b, .Offset, .Obj, object, lab_mem_const(&c.b, 1), at)}

@(private = "file")
done :: proc(c: ^Lab_Con, word: int) -> ^Lab_Function {
	lab_mem_op(&c.b, .Return, a = word)
	return lab_con_end(c)
}

// Passes on what was held back, if anything was.
@(private = "file")
resume :: proc(c: ^Lab_Con, a: int) {
	if !c.g.tasks do return
	was := lab_mem_op(&c.b, .Read, .I64, a, value = PENDING_AT, width = 1)
	nothing := lab_mem_op(&c.b, .When, .Void, lab_con_is(c, was, 0))
	lab_con_words(c, "sl_defer_end", {was, lab_mem_op(&c.b, .Read, .I64, a, value = PENDING_AT + 8, width = 8)})
	lab_mem_land(&c.b, nothing)
}

lab_con_assert :: proc(g: ^Gen, call: ^Lab_Call, fn: Lab_Function, site: int) -> ^Lab_Function {
	name := call.instance
	c: Lab_Con
	if !strings.has_prefix(name, "fn_assert_") || !lab_con_adapter(&c, g, call) do return nil
	switch {
	case name == "fn_assert_begin", name == "fn_assert_begin_held":
		// One that's held is said all at once at its end, or not at all.
		held := name == "fn_assert_begin_held"
		if !held {
			lab_con_words(&c, "lab_retain", {0})
			lab_con_words(&c, "sl_stderr_write", {0, lab_mem_const(&c.b, 0)})
		}
		a := lab_con_words(&c, "sl_alloc", {lab_mem_const(&c.b, PENDING_AT + (g.tasks ? 16 : 0)), lab_entry_symbol(&c.b, "")}, .Obj)
		lab_con_words(&c, "sl_b_init", {part_at(&c, a, TEXT_AT)})
		if held do lab_con_words(&c, "sl_b_string", {part_at(&c, a, TEXT_AT), 0})
		return done(&c, a)
	case strings.has_prefix(name, "fn_assert_end"):
		text := lab_con_words(&c, "sl_b_finish", {part_at(&c, 0, TEXT_AT)}, .I64)
		lab_con_words(&c, strings.has_prefix(name, "fn_assert_end_held_") ? "sl_test_error_write" : "sl_stderr_write", {text, lab_mem_const(&c.b, 0)})
		if g.tasks {
			at := g.ir_only != nil ? lab_ir_site(fn, site) : lab_con_site(fn, site)
			lab_con_set_where(&c, at)
			resume(&c, 0)
			lab_con_panic(&c, at, "an assertion failed", quiet = g.testing)
		}
		return done(&c, lab_mem_const(&c.b, 0))
	case name == "fn_assert_step":
		lab_con_words(&c, "sl_test_step", {0})
		return done(&c, lab_mem_const(&c.b, 0))
	case name == "fn_assert_skip":
		lab_con_words(&c, "sl_test_skip", {0})
		return done(&c, lab_mem_const(&c.b, 0))
	case name == "fn_assert_any_label":
		lab_con_words(&c, "sl_test_any_called_as", {0, 1})
		return done(&c, lab_mem_const(&c.b, 0))
	case name == "fn_assert_said":
		// One directly in a test's `for`: said, and the test goes on to the next item, and fails at its end.
		text := lab_con_words(&c, "sl_b_finish", {part_at(&c, 0, TEXT_AT)}, .I64)
		lab_con_words(&c, "sl_stderr_write", {text, lab_mem_const(&c.b, 0)})
		resume(&c, 0)
		lab_mem_op(&c.b, .Write, .Void, start_static(&c, "sl_test_failed"), lab_mem_const(&c.b, 1), 0, 1)
		return done(&c, lab_mem_const(&c.b, 0))
	case strings.has_prefix(name, "fn_assert_exit_"):
		lab_con_words(&c, "exit", {lab_mem_const(&c.b, 101)})
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	return nil
}

// One line of what an assertion had.
lab_con_assert_show :: proc(g: ^Gen, call: ^Lab_Call, t: ^Type) -> ^Lab_Function {
	c: Lab_Con
	n := len(call.params) - 2
	if t == nil || n < 1 || !lab_con_adapter(&c, g, call) || c.fn.params[n] != .Obj || c.fn.params[n+1] != .Obj do return nil
	ct := lab_box_ctype(t)
	rep := lab_con_rep(g, t, ct, n == 1 && call.params[0] == .Obj && !ct.heap && !lab_ref_option(t))
	if rep == .Boxed || !lab_con_agrees({rep}, call.params[:n]) do return nil
	if rep != .Held do for i in 0 ..< n do c.fn.params[i], c.fn.code[i].kind = .I64, .I64
	resume(&c, n)
	text := part_at(&c, n, TEXT_AT)
	lab_con_words(&c, "sl_b_string", {text, n + 1})
	// What `?` in a test failed with is said as `${error}` says it.
	if strings.has_suffix(call.instance, "_plain") do lab_con_show(&c, text, t, lab_con_from_ir(&c, ct, rep, 0), inside = false, plain = true)
	else do lab_con_show(&c, text, t, lab_con_from_ir(&c, ct, rep, 0))
	// A `case:` line's items, but for its last, go on one line: see lab_test_case_show.
	if !strings.has_suffix(call.instance, "_case") {
		append(&c.texts, "\n")
		lab_con_words(&c, "sl_b_text", {text, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
	}
	if g.tasks {
		append(&c.texts, "sl_unwinding")
		unwinding := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), width = 1)
		calm := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, unwinding, 0))
		append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = .Optional})
		was := lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
		message := lab_mem_op(&c.b, .Payload, .I64, was)
		lab_mem_op(&c.b, .Write, .Void, n, was, PENDING_AT, 1)
		lab_mem_op(&c.b, .Write, .Void, n, message, PENDING_AT + 8, 8)
		lab_mem_land(&c.b, calm)
	}
	return done(&c, lab_mem_const(&c.b, 0))
}

lab_con_weak :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	name := strings.has_prefix(call.instance, "fn_weak_new_") ? "sl_weak_new" : strings.has_prefix(call.instance, "fn_weak_get_") ? "sl_weak_get" : ""
	c: Lab_Con
	if name == "" || len(call.params) != 1 || !lab_con_adapter(&c, g, call) do return nil
	return done(&c, lab_con_words(&c, name, {0}, .I64))
}

// `sl_retain(xs[0])`, or the panic a task has that never answered.
lab_con_task_result :: proc(g: ^Gen, call: ^Lab_Call, list: ^Type) -> ^Lab_Function {
	option := list.args[0]
	of := lab_box_ctype(option)
	layout, known := g.lab_list_layouts[lab_layout_id(lab_box_ctype(list).id)]
	u, tagged := g.lab_mem_unions[of]
	room, fits := lab_mem_layout(g, of)
	c: Lab_Con
	if !known || !tagged || !fits || layout.item != of || u.tag == 0 || !lab_con_adapter(&c, g, call) || len(c.fn.params) != 3 do return nil
	length_at := i64(layout.room ? 24 : 16)
	none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = length_at, width = 8), 0))
	first := lab_mem_op(&c.b, .Read, .Obj, 0, value = length_at + 16, width = 8)
	empty := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, first, width = u.tag), 0))
	lab_con_take(&c, first, room.payload, option.args[0], call.result)
	lab_mem_land(&c.b, none)
	lab_mem_land(&c.b, empty)
	lab_con_words(&c, "lab_retain", {2})
	lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {1, 2})
	lab_con_zero(&c)
	return lab_con_end(&c)
}

// Adds an empty option to a list.
lab_con_push_none :: proc(g: ^Gen, call: ^Lab_Call, key: string, option: ^Type) -> ^Lab_Function {
	ct := lab_box_ctype(option)
	u, known := g.lab_mem_unions[ct]
	c: Lab_Con
	if !known || u.tag == 0 || !lab_verify_name(key, "") || !lab_con_adapter(&c, g, call) || len(c.fn.params) != 1 do return nil
	v := lab_con_zeros(&c, ct)
	if !c.ok do return nil
	lab_mem_op(&c.b, .Write, .Void, v.room, lab_mem_const(&c.b, 1), 0, u.tag)
	if _, ok := lab_con_call(&c, key, {{ct = &lab_con_pointer, count = 1, room = -1, words = {0, 0}}, lab_con_settle(&c, v)}, lab_box_ctype(t_void)); !ok do return nil
	lab_con_zero(&c)
	return lab_con_end(&c)
}

// How many numbers are in a range, which nothing stores.
lab_con_range_length :: proc(g: ^Gen, call: ^Lab_Call, t: ^Type, at: string) -> ^Lab_Function {
	base := canon(t)
	where_is := [3]int{-1, -1, -1}
	for f, i in base.info.fields {
		switch f.name {
		case "from":      where_is[0], _, _ = lab_con_part(g, base, i)
		case "to":        where_is[1], _, _ = lab_con_part(g, base, i)
		case "inclusive": where_is[2], _, _ = lab_con_part(g, base, i)
		}
	}
	for place in where_is do if place < 16 do return nil
	c: Lab_Con
	if !lab_con_adapter(&c, g, call) do return nil
	from := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(where_is[0]), width = 8)
	to := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(where_is[1]), width = 8)
	inclusive := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(where_is[2]), width = 1)
	zero := lab_mem_const(&c.b, 0)
	ordered := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, to, from))
	done(&c, zero)
	lab_mem_land(&c.b, ordered)
	less := lab_mem_op(&c.b, .Offset, .I64, to, from, -1)
	far := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, less, zero))
	// One more is less than nothing only if there were as many as an `int` counts.
	made := lab_mem_op(&c.b, .Offset, .I64, less, inclusive, 1)
	over := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Lt, .Bool, made, zero))
	done(&c, made)
	lab_mem_land(&c.b, far)
	lab_mem_land(&c.b, over)
	lab_con_panic(&c, at, "this range has more numbers in it than an `int` can count")
	return done(&c, zero)
}

// A field that every variant a value can be of has, as it's held.
lab_con_union_field :: proc(g: ^Gen, call: ^Lab_Call, t: ^Type, name: string, of: ^Type) -> ^Lab_Function {
	base := canon(t)
	shape, known := lab_con_shape_of(g, lab_box_ctype(base))
	if !known || shape.kind != .Union || base.kind != .Named || len(shape.arms) != len(base.info.variants) do return nil
	start, ok := lab_con_arms_at(g, shape)
	c: Lab_Con
	if !ok || !lab_con_adapter(&c, g, call) || len(c.fn.params) != 1 || c.fn.params[0] != .Obj do return nil
	last := -1
	for variant, i in base.info.variants do for f in variant.fields do if f.name == name do last = i
	tag := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(shape.header), width = 4)
	for variant, i in base.info.variants {
		for f, j in variant.fields {
			if f.name != name do continue
			offsets := make([]int, len(shape.arms[i]), context.temp_allocator)
			if _, _, fits := lab_mem_fields(g, shape.arms[i], 0, offsets); !fits || j >= len(offsets) do return nil
			if _, as := lab_con_kept_rep(g, of, true); as != shape.arms[i][j].ct do return nil
			other := i == last ? -1 : lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, tag, i))
			lab_con_take(&c, 0, start + offsets[j], of, call.result, moves = true)
			if !c.ok do return nil
			if other >= 0 do lab_mem_land(&c.b, other)
		}
	}
	return last < 0 ? nil : lab_con_end(&c)
}

// A float that C reads as a double, and then makes a `float`.
lab_con_f32_literal :: proc(g: ^Gen, call: ^Lab_Call, expr: string) -> ^Lab_Function {
	wide, _ := strings.replace_all(expr, "(float)", "(double)", context.temp_allocator)
	value, ok := lab_float_worth(wide)
	c: Lab_Con
	// A whole number is rounded once in C, and twice here.
	if !ok || len(call.params) != 0 || call.result == .Bool || math.abs(value) >= 1 << 53 && !strings.contains_any(expr, ".eE") || !lab_con_adapter(&c, g, call) do return nil
	return done(&c, lab_mem_const(&c.b, transmute(u32)f32(value)))
}

// A task's `TaskLocal` frames without those that `crosses` says no to. See frames_for_core.
lab_con_frames :: proc(g: ^Gen, t: ^Type, name: string) -> ^Lab_Function {
	ct := lab_box_ctype(t)
	shape, known := lab_con_shape_of(g, ct)
	c: Lab_Con
	if !lab_con_wanted(g) || !known || !lab_con_begin(&c, g, name, {&lab_con_pointer, &lab_con_pointer}, &lab_con_pointer) do return nil
	ats: [3]int
	cts: [3]^C_Type
	for i in 0 ..< 3 {
		ok: bool
		if ats[i], cts[i], ok = lab_con_part(g, t, i); !ok do return nil
	}
	layout, ok := lab_mem_layout(g, cts[2])
	if !ok || !cts[1].heap || g.lab_mem_unions[cts[2]].tag != 1 do return nil
	for i in 0 ..< 2 do c.fn.params[i], c.fn.code[i].kind = .Obj, .Obj
	some := lab_mem_op(&c.b, .Unless, .Void, lab_con_null(&c, 0))
	done(&c, lab_mem_const(&c.b, 0))
	lab_mem_land(&c.b, some)
	none := lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = i64(ats[2]), width = 1), 0)
	under := lab_con_pick(&c, none, lab_mem_op(&c.b, .Read, .I64, 0, value = i64(ats[2] + layout.payload), width = 8), lab_mem_const(&c.b, 0))
	rest := lab_con_words(&c, name, {under, 1}, .I64)
	held := lab_mem_op(&c.b, .Read, .I64, 0, value = i64(ats[1]), width = 8)
	crosses, fine := lab_con_call(&c, "", {{ct = &lab_con_pointer, count = 1, room = -1, words = {held, 0}}}, lab_box_ctype(t_bool), 1)
	if !fine do return nil
	keeps := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .And, .I64, crosses.words[0], lab_mem_const(&c.b, 0xff)), 0))
	done(&c, rest)
	lab_mem_land(&c.b, keeps)
	n := lab_con_object(&c, ct, shape)
	for i in 0 ..< 2 {
		if !c.ok do return nil
		v := lab_con_load(&c, 0, ats[i], cts[i])
		lab_con_count(&c, v, true)
		lab_con_store(&c, n, ats[i], v)
	}
	lab_mem_op(&c.b, .Write, .Void, n, lab_con_pick(&c, lab_con_is(&c, rest, 0), lab_mem_const(&c.b, 1), lab_mem_const(&c.b, 0)), i64(ats[2]), 1)
	lab_mem_op(&c.b, .Write, .Void, n, rest, i64(ats[2] + layout.payload), 8)
	return done(&c, n)
}

lab_con_byte_set :: proc(g: ^Gen, call: ^Lab_Call, at: string) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 3 || !lab_con_adapter(&c, g, call) || c.fn.params[0] != .Obj do return nil
	length := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
	inside := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ult, .Bool, 1, length))
	lab_con_words(&c, "sl_bytes_index_unfit", {lab_con_location(&c, at), 1, length})
	lab_con_never_back(&c)
	lab_con_zero(&c)
	lab_mem_land(&c.b, inside)
	fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Ult, .Bool, 2, lab_mem_const(&c.b, 256)))
	lab_con_words(&c, "sl_byte_unfit", {lab_con_location(&c, at), 2})
	lab_con_never_back(&c)
	lab_con_zero(&c)
	lab_mem_land(&c.b, fits)
	bytes := lab_mem_op(&c.b, .Read, .Obj, 0, value = 24, width = 8)
	lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Offset, .Obj, bytes, 1, 1), 2, width = 1)
	lab_con_zero(&c)
	return lab_con_end(&c)
}

// What a helper of a type's is made from, kept for when the layouts it needs are known.
Lab_Con_Again :: struct {
	what: enum {List, Table, Show, Cut, Cut_At},
	cut: int, // where in `g.cuts` its C is
	ct, key, value: ^C_Type, // a list's item is the key
	type: ^Type,
	name, prim: string,
	id: int,
	helper: Lab_Helper_Kind,
	fn: Lab_Table_Fn,
	counted: bool,
	odd: bool, // a key that can be equal to nothing, or what's shown is at the top
}

lab_con_made_again :: proc(g: ^Gen, it: Lab_Con_Again) -> bool {
	made: ^Lab_Function
	switch it.what {
	case .List:   made = lab_con_list_helper(g, it.ct, it.key, it.helper)
	case .Table:  made = lab_con_table_fn(g, it.ct, it.key, it.value, it.counted, it.odd, it.fn)
	case .Show:   made = lab_con_show_fn(g, it.ct, it.type, it.id, it.prim)
	case .Cut:    made = lab_con_cut_fn(g, it.type, it.name, it.prim)
	case .Cut_At: made = lab_con_cut_at(g, it.type, it.name, it.odd)
	}
	if made == nil do return false
	cut := &g.cuts[it.cut]
	cut.name, cut.only_function, cut.memory = made.name, made.name, made
	return true
}

lab_con_word := C_Type{name = "int64_t"}

// A cut of its own for what a body's bridges have written since `start`, so that the rest of them stay C.
lab_bridge_cut :: proc(g: ^Gen, body: string, start, before: int, reached: ^int, memory: ^Lab_Function) {
	end := strings.builder_len(g.funcs)
	if memory == nil || end <= start do return
	if len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start do append(&g.cuts, Cut{name = body, end = start, reached = {reached^, before}})
	append(&g.cuts, Cut{name = memory.name, end = end, reached = {before, len(g.reached)}, only_function = memory.name, memory = memory, kept = true})
	reached^ = len(g.reached)
}
