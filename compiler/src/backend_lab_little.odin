#+feature dynamic-literals
package sloppy

import "core:strings"

// The little things a body calls, as IR: text it puts together, a captured `var`, arithmetic on floats, reading and writing JSON, and
// what's a line of C or two otherwise. Each does what the C that's written for it does. See lab_write for that.

// The runtime's own with the same words, and what to make of what it gives.
@(private = "file")
Passed :: struct {symbol: string, wide: int} // how many bytes say anything, where less than 0 has a sign, and 0 is nothing

@(private = "file")
passed := map[string]Passed {
	"fn_text_compare"         = {"sl_string_cmp", -4},
	"fn_text_index_of"        = {"sl_string_index_of", 8},
	"fn_bytes_equal"          = {"sl_string_eq", 1},
	"fn_atom_panic_held"      = {"sl_panic_held", 0},
	"fn_scope_new"            = {"sl_scope_new", 8},
	"fn_sl_bytes_base64"      = {"sl_out_base64", 8},
	"fn_sl_bytes_base32"      = {"sl_out_base32", 8},
	"fn_sl_bytes_hex"         = {"sl_out_hex", 8},
	"fn_sl_bytes_unbase"      = {"sl_out_unbase", 8},
	"fn_sl_bytes_unbase_fault" = {"sl_out_unbase_fault", 8},
}

// A cell that a cleanup and the body it's for both see: a header and a value.
@(private = "file")
Cell :: struct {op: enum {New, Get, Set}, wide: int, drop: string} // `wide` is 0 for a reference

@(private = "file")
cells := map[string]Cell {
	"fn_sql_flag"       = {.New, 1, ""},
	"fn_sql_flag_get"   = {.Get, 1, ""},
	"fn_sql_flag_set"   = {.Set, 1, ""},
	"fn_defer_i64"      = {.New, 8, ""},
	"fn_defer_i64_get"  = {.Get, 8, ""},
	"fn_defer_i64_set"  = {.Set, 8, ""},
	"fn_defer_ref"      = {.New, 8, "sl_out_drop_cell"},
	"fn_pool_watch_get" = {.Get, 0, ""},
	"fn_pool_watch_set" = {.Set, 0, ""},
	"fn_defer_ref_get"  = {.Get, 0, ""},
	"fn_defer_ref_set"  = {.Set, 0, ""},
}

@(private = "file")
num :: proc(c: ^Lab_Con, #any_int v: i64) -> int {return lab_mem_const(&c.b, v)}

@(private = "file")
give :: proc(c: ^Lab_Con, word: int) -> ^Lab_Function {
	lab_mem_op(&c.b, .Return, a = word)
	return lab_con_end(c)
}

@(private = "file")
low :: proc(c: ^Lab_Con, word: int) -> int {return lab_mem_op(&c.b, .And, .I64, word, num(c, 0xff))}

// Calls the runtime with floats among the words: a `f` in `floats` for each.
@(private = "file")
call_floats :: proc(c: ^Lab_Con, symbol: string, args: []int, floats: string, result := Lab_Kind.Void) -> int {
	kinds, ids := make([]Lab_Kind, len(args)), make([]int, len(args))
	for id, i in args do kinds[i], ids[i] = floats[i] == 'f' ? .F64 : c.fn.code[id].kind, id
	append(&c.fn.calls, Lab_Call{symbol = symbol, result = result, params = kinds, args = ids})
	return lab_mem_op(&c.b, .Call, result == .Void ? Lab_Kind.Void : .I64, len(c.fn.calls) - 1)
}

@(private = "file")
builder :: proc(c: ^Lab_Con) -> int {
	b := lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
	lab_con_words(c, "sl_b_init", {b})
	return b
}

@(private = "file")
built :: proc(c: ^Lab_Con, b: int) -> ^Lab_Function {return give(c, lab_con_words(c, "sl_b_finish", {b}, .I64))}

// One, or nothing for what stays in C.
lab_con_little :: proc(g: ^Gen, call: ^Lab_Call, fn: Lab_Function, site: int, placed: bool) -> ^Lab_Function {
	name := strings.has_prefix(call.instance, "fn_bytes_byte_") ? "fn_bytes_byte" : call.instance // one for each layout
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return nil
	if call.deferred do return lab_con_little_defer(g, call)
	c: Lab_Con
	if g.ir_only != nil && (strings.has_prefix(name, "fn_f64_") || strings.has_prefix(name, "fn_f32_")) {
		return lab_con_float_op(g, call, "")
	}
	if expr, ok := g.lab_float_ops[name]; ok do return lab_con_float_op(g, call, expr)
	if message, ok := g.lab_same_panics[name]; ok {
		if !lab_con_adapter(&c, g, call) do return nil
		lab_con_panic(&c, `"__asSame"`, message)
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	if value, ok := g.lab_globals[name]; ok do return lab_con_global(g, call, value)
	if strings.has_prefix(name, "fn_box_") do return lab_con_box(g, call)
	if strings.has_prefix(name, "fn_atom_hold_") || strings.has_prefix(name, "fn_cancel_run_") do return lab_con_held_still(g, call)
	if strings.has_prefix(name, "fn_sl_json_") do return lab_con_json(g, call)
	if !lab_con_adapter(&c, g, call) do return nil
	if g.ir_only != nil && strings.has_prefix(name, "fn_text_fixed_") {
		lab_con_set_where(&c, lab_ir_site(fn, site))
		return give(&c, call_floats(&c, "sl_float_fixed", {0, 1}, "f-", .I64))
	}
	if g.ir_only != nil && strings.has_prefix(name, "fn_expect_") {
		if len(call.records) != 3 || len(call.params) != 2 do return nil
		ct := g.ir_only.layouts[call.records[1]]
		if ct == nil || !lab_result_type(ct.type) && !lab_result_option(ct.type) do return nil
		layout, ok := lab_mem_layout(g, ct)
		if !ok do return nil
		at := 16 + layout.payload
		tag := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 1)
		bad := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, tag, 0))
		// Both inputs are borrowed. Copy the active payload into its IR
		// representation before the caller releases the box.
		lab_con_take(&c, 0, at, ct.type.args[0], call.result)
		lab_mem_land(&c.b, bad)
		if lab_result_option(ct.type) {
			lab_con_words(&c, "lab_retain", {1})
			lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {lab_con_location(&c, lab_ir_site(fn, site)), 1})
			lab_con_zero(&c)
			return lab_con_end(&c)
		}
		b := builder(&c)
		lab_con_words(&c, "sl_b_string", {b, 1})
		lab_con_say(&c, b, ": ")
		err := ct.type.args[1]
		lab_con_show(&c, b, err, lab_con_load(&c, 0, at, lab_ir_layout(g, err)), inside = false, plain = true)
		if g.tasks {
			// A user toString may itself have panicked. Preserve that
			// panic and discard the incomplete explanation.
			fine := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_con_unwinding(&c), 0))
			lab_con_words(&c, "sl_b_free", {b})
			lab_con_zero(&c)
			lab_mem_land(&c.b, fine)
		}
		lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {lab_con_location(&c, lab_ir_site(fn, site)), lab_con_words(&c, "sl_b_finish", {b}, .Obj)})
		lab_con_zero(&c)
		return lab_con_end(&c)
	}
	if p, ok := passed[name]; ok {
		args := make([]int, len(c.fn.params), context.temp_allocator)
		for &a, i in args do a = i
		r := lab_con_words(&c, p.symbol, args, p.wide == 0 ? .Void : .I64)
		if p.wide == 0 do return give(&c, num(&c, 0))
		if p.wide != 8 do r = lab_mem_op(&c.b, .Extend, .I64, r, value = p.wide < 0 ? 1 : 0, width = abs(p.wide))
		return give(&c, r)
	}
	if cell, ok := cells[lab_defer_ref_base(name)]; ok {
		switch cell.op {
		case .New:
			made := lab_con_words(&c, "sl_alloc", {num(&c, 24), lab_entry_symbol(&c.b, cell.drop)}, .Obj)
			lab_mem_op(&c.b, .Write, .Void, made, 0, 16, cell.wide)
			return give(&c, made)
		case .Get:
			if cell.wide != 0 do return give(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = cell.wide))
			v := lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)
			lab_con_words(&c, "lab_retain", {v})
			return give(&c, v)
		case .Set:
			old := cell.wide == 0 ? lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8) : -1
			lab_mem_op(&c.b, .Write, .Void, 0, 1, 16, cell.wide == 0 ? 8 : cell.wide)
			if old >= 0 do lab_con_words(&c, "lab_release", {old})
			return give(&c, num(&c, 0))
		}
	}
	switch name {
	case "fn_bytes_raw", "fn_bytes_wrap", "fn_option_recast": return give(&c, 0)
	case "fn_bytes_length": return give(&c, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8))
	case "fn_bytes_byte":
		bytes := lab_mem_op(&c.b, .Read, .Obj, 0, value = 24, width = 8)
		return give(&c, lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, bytes, 1, 1), width = 1))
	case "fn_str_none": return give(&c, num(&c, 0))
	case "fn_bool_equal":
		lab_con_yes(&c, lab_mem_op(&c.b, .Eq, .Bool, low(&c, 0), low(&c, 1)))
		return lab_con_end(&c)
	case "fn_text_ne":
		lab_con_yes(&c, lab_con_is(&c, low(&c, lab_con_words(&c, "sl_string_eq", {0, 1}, .I64)), 0))
		return lab_con_end(&c)
	case "fn_option_equal":
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, low(&c, 0), low(&c, 2)))
		none := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, low(&c, 0), 0))
		lab_con_yes(&c, lab_mem_op(&c.b, .Eq, .Bool, 1, 3))
		lab_mem_land(&c.b, none)
		give(&c, num(&c, 1))
		lab_mem_land(&c.b, other)
		return give(&c, num(&c, 0))
	case "fn_char_width":
		for most, i in ([3]int{0x80, 0x800, 0x10000}) {
			more := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, 0, num(&c, most)))
			give(&c, num(&c, i + 1))
			lab_mem_land(&c.b, more)
		}
		return give(&c, num(&c, 4))
	case "fn_grapheme_end":
		return give(&c, lab_con_words(&c, "sl_grapheme_end", {0, 1}, .I64))
	case "fn_peek_char":
		outside := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Ult, .Bool, 1, lab_mem_op(&c.b, .Read, .I64, 0, value = 16, width = 8)))
		bytes := lab_mem_op(&c.b, .Read, .Obj, 0, value = 24, width = 8)
		lead := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, bytes, 1, 1), width = 1)
		inside := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, lab_mem_op(&c.b, .And, .I64, lead, num(&c, 0xc0)), 0x80))
		long := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, lead, num(&c, 0x80)))
		give(&c, lead)
		lab_mem_land(&c.b, long)
		next := lab_mem_op(&c.b, .Room, .Obj, value = 8)
		give(&c, lab_mem_op(&c.b, .Extend, .I64, lab_con_words(&c, "sl_char_decode", {0, 1, next}, .I64), value = 0, width = 4))
		lab_mem_land(&c.b, outside)
		lab_mem_land(&c.b, inside)
		return give(&c, num(&c, -1))
	case "fn_duration_scale":
		// What came out is whole turns of 2^64 away from what it should be if it didn't fit, which floats are near enough to tell.
		made := lab_mem_op(&c.b, .Wmul, .I64, 0, 1)
		far := lab_mem_op(&c.b, .Float, .I64, lab_con_change(&c, 0, 0, 8, 8), lab_con_change(&c, 1, 0, 8, 8), 2, 8)
		off := lab_mem_op(&c.b, .Float, .I64, far, lab_con_change(&c, made, 0, 8, 8), LAB_FLOAT_SUB, 8)
		off = lab_mem_op(&c.b, .And, .I64, off, num(&c, max(i64)))
		fits := lab_mem_op(&c.b, .When, .Void, lab_mem_op(&c.b, .Float, .Bool, off, lab_con_double(&c, f64(u64(1) << 63)), LAB_FLOAT_LT, 8))
		append(&c.texts, "integer overflow in *")
		text := lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)
		lab_con_words(&c, g.tasks ? "sl_panic_soft" : "sl_panic", {lab_con_where(&c), text})
		lab_mem_land(&c.b, fits)
		return give(&c, made)
	case "fn_scope_wait":
		lab_con_words(&c, "sl_scope_end", {0, num(&c, 0)})
		return give(&c, num(&c, 0))
	case "fn_fixture_scope_end":
		if len(call.params) != 2 do return nil
		lab_con_words(&c, "sl_lab_fixture_scope_end", {0, num(&c, 0), num(&c, FIXTURE_SCOPE_END_NS), 1})
		return give(&c, num(&c, 0))
	case "fn_text_char":
		b := builder(&c)
		lab_con_words(&c, "sl_b_char", {b, 0})
		return built(&c, b)
	case "fn_text_uint":
		b := builder(&c)
		lab_con_words(&c, "sl_b_uint", {b, 0})
		return built(&c, b)
	case "fn_text_f32", "fn_text_float":
		b := builder(&c)
		call_floats(&c, name == "fn_text_f32" ? "sl_b_f32" : "sl_b_float", {b, 0}, "-f")
		return built(&c, b)
	case "fn_caller_save": return give(&c, lab_con_where(&c))
	case "fn_caller_restore":
		set_where(&c, 0)
		return give(&c, num(&c, 0))
	case "fn_caller_place": return give(&c, lab_con_words(&c, "sl_string_copy", {0, lab_con_words(&c, "strlen", {0}, .I64)}, .I64))
	case "fn_caller_panic":
		lab_con_words(&c, g.tasks ? "sl_panic_string_soft" : "sl_panic_string", {1, 0})
		return give(&c, num(&c, 0))
	case "fn_pool_watch": return give(&c, lab_con_words(&c, "sl_alloc", {num(&c, 24), lab_entry_symbol(&c.b, "sl_out_drop_cell")}, .I64))
	}
	switch {
	case strings.has_prefix(name, "fn_caller_site_"):
		lab_con_set_where(&c, g.ir_only != nil ? lab_ir_site(fn, site) : lab_con_site(fn, site))
		return give(&c, num(&c, 0))
	case strings.has_prefix(name, "fn_text_format_"):
		// An adopting one starts from the text it's given, which `sl_b_adopt` takes: see `lab_adopt_text`.
		adopt := strings.has_prefix(name, "fn_text_format_adopt_")
		b: int
		if adopt {
			b = lab_mem_op(&c.b, .Room, .Obj, value = LAB_BUILDER_SIZE)
			lab_con_words(&c, "sl_b_adopt", {b, 0})
		} else do b = builder(&c)
		for kind, i in call.params {
			if adopt && i == 0 do continue
			// Where an argument is may be an object or the number of one here, which are the same to what's called.
			if kind == .Bool do lab_con_words(&c, "sl_b_bool", {b, low(&c, i)})
			else do lab_con_words(&c, kind == .Str ? "sl_b_string" : "sl_b_int", {b, i})
		}
		return built(&c, b)
	case (placed || g.ir_only != nil) && strings.has_prefix(name, "fn_text_location_"):
		if g.ir_only != nil do lab_con_set_where(&c, lab_ir_site(fn, site))
		else do set_where(&c, lab_con_place(&c, 1))
		return give(&c, 0)
	case placed && strings.has_prefix(name, "fn_text_slice_"):
		if g.ir_only != nil {
			lab_con_set_where(&c, lab_ir_site(fn, site))
		} else {
			set_where(&c, lab_con_place(&c, 4))
		}
		to := lab_con_pick(&c, lab_con_is(&c, low(&c, 2), 0), num(&c, max(i64)), 3)
		return give(&c, lab_con_words(&c, "sl_string_slice", {0, 1, to}, .I64))
	}
	return nil
}

@(private = "file")
set_where :: proc(c: ^Lab_Con, at: int) {
	append(&c.texts, "sl_where")
	lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), at, width = 8)
}

// What runs as a body ends, whatever it ends with.
@(private = "file")
lab_con_little_defer :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	undo := strings.has_prefix(call.instance, "fn_sql_undo_")
	if call.result != .Void || !undo && call.instance != "fn_atom_unlock" && call.instance != "fn_scope_cancel" && call.instance != "fn_fixture_scope_cancel" do return nil
	c := Lab_Con{g = g, into = -1}
	c.ok = true
	c.fn.name = call.symbol
	for p, i in call.params {
		kind := p == .Obj || p == .Str ? Lab_Kind.Obj : Lab_Kind.I64
		append(&c.fn.params, kind)
		lab_mem_op(&c.b, .Arg, kind, i)
	}
	if call.instance == "fn_scope_cancel" {
		// A scope that ends sees what's being passed on, as a `defer` doesn't.
		lab_con_words(&c, "sl_scope_end", {0, num(&c, 1)})
		return give(&c, num(&c, 0))
	}
	if call.instance == "fn_fixture_scope_cancel" {
		if len(call.params) != 2 do return nil
		lab_con_words(&c, "sl_lab_fixture_scope_end", {0, num(&c, 1), num(&c, FIXTURE_SCOPE_END_NS), 1})
		return give(&c, num(&c, 0))
	}
	was, message: int
	shield := g.tasks || !undo
	if shield {
		append(&c.fn.calls, Lab_Call{symbol = "sl_defer_begin", result = .Optional})
		was = lab_mem_op(&c.b, .Call, .I64, len(c.fn.calls) - 1)
		message = lab_mem_op(&c.b, .Payload, .I64, was)
	}
	if undo {
		if len(call.params) != 3 || c.fn.params[2] != .Obj do return nil
		done := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, lab_mem_op(&c.b, .Read, .I64, 2, value = 16, width = 1), 0))
		lab_con_words(&c, strings.trim_prefix(call.instance, "fn_sql_undo_"), {0, low(&c, 1)})
		lab_mem_land(&c.b, done)
	} else {
		if len(call.params) != 2 do return nil
		not := lab_mem_op(&c.b, .When, .Void, lab_con_is(&c, low(&c, 0), 0))
		lab_con_words(&c, "sl_atom_write_end", {1})
		lab_mem_land(&c.b, not)
	}
	if shield do lab_con_words(&c, "sl_defer_end", {was, message})
	return give(&c, num(&c, 0))
}

// The operation is in the import name. Only legacy single literals need
// the expression carried by the mixed path.
@(private = "file")
lab_con_float_op :: proc(g: ^Gen, call: ^Lab_Call, expr: string) -> ^Lab_Function {
	Op :: struct {name: string, op: i64, swap: bool}
	OPS :: [?]Op {
		{"add", 0, false}, {"sub", 1, false}, {"mul", 2, false}, {"div", 3, false},
		{"lt", 4, false}, {"le", 5, false}, {"eq", 6, false}, {"ne", 7, false},
		{"gt", 4, true}, {"ge", 5, true},
	}
	single := strings.has_prefix(call.instance, "fn_f32_")
	if !single && !strings.has_prefix(call.instance, "fn_f64_") do return nil
	name := call.instance[len("fn_f64_"):]
	size := single ? 4 : 8
	c: Lab_Con
	if single && len(call.params) == 0 && g.ir_only == nil do return lab_con_f32_literal(g, call, expr)
	if !lab_con_adapter(&c, g, call) do return nil
	done :: proc(c: ^Lab_Con, word: int, single: bool) -> ^Lab_Function {
		return give(c, single ? lab_mem_op(&c.b, .Extend, .I64, word, value = 0, width = 4) : word)
	}
	if name == "neg" && len(call.params) == 1 {
		return done(&c, lab_mem_op(&c.b, .Xor, .I64, 0, num(&c, single ? 1 << 31 : min(i64))), single)
	}
	if len(call.params) != 2 do return nil
	if name == "rem" {
		a, b := 0, 1
		if single do a, b = lab_con_change(&c, 0, 2, 4, 8), lab_con_change(&c, 1, 2, 4, 8)
		r := call_floats(&c, "fmod", {a, b}, "ff", .F64)
		return done(&c, single ? lab_con_change(&c, r, 2, 8, 4) : r, single)
	}
	for op in OPS {
		if op.name != name do continue
		a, b := 0, 1
		if op.swap do a, b = 1, 0
		if (op.op >= 4) != (call.result == .Bool) do return nil
		r := lab_mem_op(&c.b, .Float, op.op >= 4 ? .Bool : .I64, a, b, op.op, size)
		if op.op < 4 do return done(&c, r, single)
		lab_con_yes(&c, r)
		return lab_con_end(&c)
	}
	return nil
}

// A constant that's held somewhere, or the bytes a literal has.
@(private = "file")
lab_con_global :: proc(g: ^Gen, call: ^Lab_Call, value: string) -> ^Lab_Function {
	c: Lab_Con
	if len(call.params) != 0 || call.result != .Obj && call.result != .Str do return nil
	if strings.has_prefix(value, "let_") && lab_verify_name(value, "") {
		if !lab_con_adapter(&c, g, call) do return nil
		append(&c.texts, value)
		return give(&c, lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1), width = 8))
	}
	WHERE :: "(sl_where = "
	COPY :: ", sl_string_copy("
	middle := strings.index(value, COPY)
	if !strings.has_prefix(value, WHERE) || middle < 0 || !strings.has_suffix(value, "))") do return nil
	rest := value[middle+len(COPY):len(value)-2]
	comma := strings.last_index(rest, ", ")
	if comma < 0 do return nil
	data, plain := c_string_read(rest[:comma])
	if !plain || len(data) > 256 || !lab_con_adapter(&c, g, call) do return nil
	lab_con_set_where(&c, value[len(WHERE):middle])
	// A text can't have a zero in it, so these are written out.
	room := lab_mem_op(&c.b, .Room, .Obj, value = i64(lab_mem_round(max(len(data), 1), 8)))
	for at := 0; at < len(data); at += 8 {
		word: u64
		for b, i in transmute([]u8)data[at:min(at+8, len(data))] do word |= u64(b) << uint(8*i)
		lab_mem_op(&c.b, .Write, .Void, room, num(&c, transmute(i64)word), i64(at), 8)
	}
	return give(&c, lab_con_words(&c, "sl_string_copy", {room, num(&c, len(data))}, .I64))
}

// What `c_string` wrote.
c_string_read :: proc(text: string) -> (data: string, ok: bool) {
	if len(text) < 2 || text[0] != '"' || text[len(text)-1] != '"' do return
	b := strings.builder_make(context.temp_allocator)
	inside := text[1:len(text)-1]
	for i := 0; i < len(inside); i += 1 {
		if inside[i] == '"' do return
		if inside[i] != '\\' {
			strings.write_byte(&b, inside[i])
			continue
		}
		i += 1
		if i >= len(inside) do return
		switch inside[i] {
		case '"', '\\', '?': strings.write_byte(&b, inside[i])
		case 'n': strings.write_byte(&b, '\n')
		case '0' ..= '3':
			if i + 2 >= len(inside) do return
			value := 0
			for d in inside[i:i+3] {
				if d < '0' || d > '7' do return
				value = value*8 + int(d - '0')
			}
			strings.write_byte(&b, u8(value))
			i += 2
		case: return
		}
	}
	return strings.to_string(b), true
}

// The box of a captured `var`. See lab_box_bridge.
@(private = "file")
lab_con_box :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	name := strings.trim_prefix(call.instance, "fn_box_")
	if len(name) < 5 || name[3] != '_' do return nil
	meta, known := g.lab_boxes[name[4:]]
	if !known do return nil
	layout, ok := lab_mem_layout(g, meta.ct)
	c: Lab_Con
	if !ok || layout.align > 8 || !lab_con_adapter(&c, g, call) do return nil
	at := meta.root ? 24 : 16
	pair := meta.rep == .Option
	switch name[:3] {
	case "new":
		made := lab_con_words(&c, "sl_alloc", {num(&c, lab_mem_round(at + layout.size, 8)), lab_entry_symbol(&c.b, meta.drop == "NULL" ? "" : meta.drop)}, .Obj)
		if meta.root do lab_con_words(&c, "sl_cycle_root", {made}, .Obj)
		if pair do lab_con_put(&c, made, at, meta.type, 1, 0)
		else do lab_con_put(&c, made, at, meta.type, 0)
		if !c.ok do return nil
		if meta.rep == .Held do lab_con_words(&c, "lab_release", {0})
		return give(&c, made)
	case "get":
		lab_con_take(&c, 0, at, meta.type, call.result)
		return lab_con_end(&c)
	case "set":
		old := lab_con_load(&c, 0, at, meta.ct)
		if c.ok && old.count > 2 {
			// It's still in its place, which the new one goes in.
			now := old
			old = lab_con_zeros(&c, meta.ct)
			lab_con_store(&c, old.room, 0, now)
		}
		if !c.ok do return nil
		if pair do lab_con_put(&c, 0, at, meta.type, 2, 1)
		else do lab_con_put(&c, 0, at, meta.type, 1)
		if !c.ok do return nil
		lab_con_count(&c, old, false)
		if meta.rep == .Held do lab_con_words(&c, "lab_release", {1})
		return give(&c, num(&c, 0))
	case "off":
		if meta.rep != .Word || meta.kind != .Obj || !meta.ct.heap || len(c.fn.params) != 2 do return nil
		v := lab_mem_op(&c.b, .Read, .Obj, 0, value = i64(at), width = 8)
		other := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Eq, .Bool, v, 1))
		lab_mem_op(&c.b, .Write, .Void, 0, num(&c, 0), i64(at), 8)
		lab_con_words(&c, "lab_release", {1})
		lab_mem_land(&c.b, other)
		return give(&c, num(&c, 0))
	}
	return nil
}

// A closure that only lasts as long as the call it's for, so it's on the stack. See lab_atom_hold_bridge and lab_cancel_bridge.
@(private = "file")
lab_con_held_still :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	env, known := g.lab_closures[call.instance]
	cancel := strings.has_prefix(call.instance, "fn_cancel_run_")
	c: Lab_Con
	if !known || env.entry == "" || !lab_con_adapter(&c, g, call) do return nil
	held := cancel ? env.options[0] : env.atom_option
	if !cancel && (held == nil) != (call.result == .I64) do return nil
	ct: ^C_Type
	layout: Lab_Mem_Layout
	box := -1
	if held != nil {
		ok: bool
		ct = lab_box_ctype(held)
		layout, ok = lab_mem_layout(g, ct)
		if !ok || ct.heap || layout.align > 8 do return nil
		// The box of what it assigns to, which nothing else can see. Its value is past where a collector would have its place.
		_, _, root, _ := lab_box_details(held)
		at := root ? 24 : 16
		whole := lab_con_stack(&c, lab_mem_round(at + layout.size, 8))
		box = lab_mem_op(&c.b, .Offset, .Obj, whole, num(&c, 1), i64(at))
		if cancel {
			if len(call.params) != 3 || c.fn.params[2] != .Obj || ct.held == "" do return nil
			v := lab_con_load(&c, 2, 16, ct)
			if !c.ok do return nil
			lab_con_store(&c, box, 0, v)
		} else do lab_mem_op(&c.b, .Write, .Void, box, num(&c, 1), 0, g.lab_mem_unions[ct].tag)
		if !c.ok do return nil
		closure := lab_con_stack(&c, 24 + 8*(cancel ? 2 : len(call.params) + 1) + 8)
		lab_mem_op(&c.b, .Write, .Void, closure, num(&c, 1), 0, 4)
		lab_mem_op(&c.b, .Write, .Void, closure, num(&c, 2), 4, 2) // SL_IMMORTAL
		lab_mem_op(&c.b, .Write, .Void, closure, lab_entry_symbol(&c.b, env.entry), 16, 8)
		if cancel {
			lab_mem_op(&c.b, .Write, .Void, closure, whole, 24, 8)
			lab_mem_op(&c.b, .Write, .Void, closure, 1, 32, 8)
			why := low(&c, lab_con_words(&c, "sl_cancel_run", {0, closure}, .I64))
			v := lab_con_load(&c, box, 0, ct)
			if !c.ok do return nil
			lab_con_store(&c, 2, 16, v)
			return c.ok ? give(&c, why) : nil
		}
		at, ok = lab_con_captures(&c, closure, env, len(call.params))
		if !ok do return nil
		lab_mem_op(&c.b, .Write, .Void, closure, whole, i64(lab_mem_round(at, 8)), 8)
		lab_con_words(&c, "sl_hold_still", {closure})
		lab_con_take(&c, box, 0, held, call.result, moves = true)
		return lab_con_end(&c)
	}
	closure := lab_con_stack(&c, 24 + 8*len(call.params))
	lab_mem_op(&c.b, .Write, .Void, closure, num(&c, 1), 0, 4)
	lab_mem_op(&c.b, .Write, .Void, closure, num(&c, 2), 4, 2)
	lab_mem_op(&c.b, .Write, .Void, closure, lab_entry_symbol(&c.b, env.entry), 16, 8)
	if _, ok := lab_con_captures(&c, closure, env, len(call.params)); !ok do return nil
	lab_con_words(&c, "sl_hold_still", {closure})
	return give(&c, num(&c, 0))
}

// Room here for an object, all zeros.
@(private = "file")
lab_con_stack :: proc(c: ^Lab_Con, size: int) -> int {
	room := lab_mem_op(&c.b, .Room, .Obj, value = i64(size))
	zero := num(c, 0)
	for at := 0; at < size; at += 8 do lab_mem_op(&c.b, .Write, .Void, room, zero, i64(at), 8)
	return room
}

@(private = "file")
lab_con_captures :: proc(c: ^Lab_Con, closure: int, env: Lab_Closure, count: int) -> (at: int, ok: bool) {
	at = 24
	if count > len(env.slots) do return
	for i in 0 ..< count {
		size := int(env.slots[i])
		if size != 8 && size != 1 do return
		at = lab_mem_round(at, size)
		lab_mem_op(&c.b, .Write, .Void, closure, i, i64(at), size)
		at += size
	}
	return at, true
}

// What reads or writes JSON, for the handle it's kept in. See lab_json_bridge.
@(private = "file")
lab_con_json :: proc(g: ^Gen, call: ^Lab_Call) -> ^Lab_Function {
	name := strings.trim_prefix(call.instance, "fn_")
	c: Lab_Con
	if len(call.params) == 0 || call.params[0] != .Obj || !lab_con_adapter(&c, g, call) do return nil
	args := make([]int, len(call.params), context.temp_allocator)
	for &a, i in args do a = i
	args[0] = lab_mem_op(&c.b, .Read, .Obj, 0, value = 16, width = 8)
	if name == "sl_json_in_float" do return give(&c, call_floats(&c, name, args, "-", .F64))
	if call.result == .I64 && name != "sl_json_in_u64" && !lab_json_int_op(name) {
		lab_con_words(&c, name, args)
		return give(&c, num(&c, 0))
	}
	r := lab_con_words(&c, name, args, .I64)
	return give(&c, call.result == .Bool ? low(&c, r) : r)
}

// What the code a writer makes calls for itself. See LAB_CHECKS and LAB_CHECKED_STORES, which are the same in C.
lab_con_helper :: proc(g: ^Gen, name: string) -> ^Lab_Function {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return nil
	c := Lab_Con{g = g, into = -1}
	c.ok = true
	c.fn.name, c.fn.result = name, .I64
	kinds: []Lab_Kind
	switch name {
	case "lab_div", "lab_rem": kinds = {.I64, .I64, .I64}
	case "lab_byte_at": kinds = {.I64, .Obj, .I64}
	case "lab_panic": kinds = {.I64, .I64}
	case "lab_store_add", "lab_store_sub": kinds = {.Obj, .I64, .I64, .I64, .I64}
	case "lab_unwound":
	case: return nil
	}
	for kind, i in kinds {
		append(&c.fn.params, kind)
		lab_mem_op(&c.b, .Arg, kind, i)
	}
	stop :: proc(c: ^Lab_Con, at: int, why: string) {
		append(&c.texts, why)
		lab_con_words(c, c.g.tasks ? "sl_panic_soft" : "sl_panic", {at, lab_mem_op(&c.b, .Text, .I64, len(c.texts) - 1)})
	}
	switch name {
	case "lab_unwound":
		append(&c.texts, "sl_unwinding")
		// It says which kind of unwinding too, so it can be 2, and a bool is only 0 or 1.
		kind := lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Symbol, .Obj, len(c.texts) - 1, value = 2), width = 1)
		return give(&c, lab_con_pick(&c, lab_con_is(&c, kind, 0), num(&c, 0), num(&c, 1)))
	case "lab_panic":
		lab_con_words(&c, g.tasks ? "sl_panic_soft" : "sl_panic", {0, 1})
		return give(&c, num(&c, 0))
	case "lab_byte_at":
		outside := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Ult, .Bool, 2, lab_mem_op(&c.b, .Read, .I64, 1, value = 16, width = 8)))
		give(&c, lab_mem_op(&c.b, .Read, .I64, lab_mem_op(&c.b, .Offset, .Obj, lab_mem_op(&c.b, .Read, .Obj, 1, value = 24, width = 8), 2, 1), width = 1))
		lab_mem_land(&c.b, outside)
		set_where(&c, 0)
		lab_con_words(&c, "sl_string_byte_at", {1, 2}, .I64)
		return give(&c, num(&c, -1))
	case "lab_store_add", "lab_store_sub":
		sub := name == "lab_store_sub"
		made := lab_mem_op(&c.b, .Offset, .I64, 1, 2, sub ? -1 : 1)
		lab_mem_op(&c.b, .Write, .Void, lab_mem_op(&c.b, .Offset, .Obj, 0, 3, 1), made, 0, 8)
		// Too big is where the sign isn't one that could come of the two.
		turned := lab_mem_op(&c.b, .And, .I64, lab_mem_op(&c.b, .Xor, .I64, 1, made), lab_mem_op(&c.b, .Xor, .I64, sub ? 1 : 2, sub ? 2 : made))
		fits := lab_mem_op(&c.b, .Unless, .Void, lab_mem_op(&c.b, .Lt, .Bool, turned, num(&c, 0)))
		stop(&c, 4, sub ? "integer overflow in -" : "integer overflow in +")
		lab_mem_land(&c.b, fits)
		return give(&c, made)
	}
	rem := name == "lab_rem"
	some := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, 2, 0))
	stop(&c, 0, rem ? "remainder by zero" : "division by zero")
	give(&c, num(&c, 0))
	lab_mem_land(&c.b, some)
	usual := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, 2, -1))
	if rem do give(&c, num(&c, 0))
	else {
		fits := lab_mem_op(&c.b, .Unless, .Void, lab_con_is(&c, 1, min(i64)))
		stop(&c, 0, "integer overflow in /")
		lab_mem_land(&c.b, fits)
		give(&c, lab_mem_op(&c.b, .Offset, .I64, num(&c, 0), 1, -1))
	}
	lab_mem_land(&c.b, usual)
	return give(&c, lab_con_words(&c, rem ? "sl_out_rem" : "sl_out_div", {1, 2}, .I64))
}

// Writes some of those in C, each as a cut of its own with its IR where it has one.
lab_write_helpers :: proc(g: ^Gen, text: string) {
	rest := text
	for len(rest) > 0 {
		// Each ends at the start of a line, or on the one it's on.
		line := strings.index_byte(rest, '\n')
		if line < 0 do break
		if line > 0 && rest[0] != '}' && rest[line-1] != '}' {
			end := strings.index(rest, "\n}\n")
			if end < 0 do break
			line = end + 2
		}
		one := rest[:line+1]
		rest = rest[line+1:]
		start := strings.builder_len(g.funcs)
		strings.write_string(&g.funcs, one)
		open := strings.index_byte(one, '(')
		if open < 0 do continue
		name := one[strings.last_index_byte(one[:open], ' ')+1:open]
		made := lab_con_helper(g, name)
		if made == nil do continue
		// What's before it is another's.
		if start > 0 && (len(g.cuts) == 0 || g.cuts[len(g.cuts)-1].end < start) do append(&g.cuts, Cut{name = "lab_helpers", end = start, reached = {len(g.reached), len(g.reached)}})
		append(&g.cuts, Cut{name = name, end = strings.builder_len(g.funcs), reached = {len(g.reached), len(g.reached)}, only_function = name, memory = made, kept = true})
	}
}
