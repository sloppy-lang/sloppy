package sloppy

import "core:slice"
import "core:strings"

// The ordinary walk selects the lines, including duplicate suppression,
// moves and frame visibility. Only the expressions, types and labels cross
// over; the IR must have evaluated every displayed value on this path.
Lab_Assert_Line :: struct {
	expr: ^Expr,
	type: ^Type,
	label: string,
}

lab_assert :: proc(l: ^Lab_Lowering, s: ^Stmt, v: Assert_Stmt) -> bool {
	g := l.gen
	// Test bodies can return false or continue a table loop; helpers in
	// test builds need a quiet panic. Leave those exits to the test driver.
	if l.early || g.testing || g.fc.in_test || g.fc.callers_place || g.written_at != nil || l.assert_values != nil do return false
	values := make(map[^Expr]Lab_Option, context.temp_allocator)
	l.assert_values = &values
	defer l.assert_values = nil
	header := aprintf("%s:%d: assertion failed: %s\n", path_at(g.file, s.pos.offset), s.pos.line, g.file.text[v.from:s.end])
	lefts := make([dynamic]^Expr, context.temp_allocator)
	if !lab_assert_check(l, s.pos, header, v.cond, v.cond, &lefts) do return false
	lab_end_expr(l)
	return true
}

// && checks each operand separately. For || the left is an ordinary
// expression; its pieces are still in scope if the right check fails.
lab_assert_check :: proc(l: ^Lab_Lowering, pos: Pos, header: string, e, whole: ^Expr, lefts: ^[dynamic]^Expr) -> bool {
	if v, binary := e.v.(Binary); binary {
		if v.op == .And do return lab_assert_check(l, pos, header, v.left, whole, lefts) && lab_assert_check(l, pos, header, v.right, whole, lefts)
		if v.op == .Or {
			left, ok := lab_expr(l, v.left)
			if !ok || l.fn.code[left].kind != "bool" do return false
			skip := lab_add(l, {op = "when", a = left})
			base := len(l.temps)
			append(lefts, v.left)
			defer pop(lefts)
			if !lab_assert_check(l, pos, header, v.right, whole, lefts) do return false
			lab_release(l, l.temps[base:])
			resize(&l.temps, base)
			l.fn.code[skip].target = len(l.fn.code)
			return true
		}
	}
	lines, found := l.gen.fc.lab_asserts[e]
	if !found && l.gen.ir_only == nil do return false
	cond, ok := lab_expr(l, e)
	if !ok || l.fn.code[cond].kind != "bool" do return false
	if l.gen.ir_only != nil do lines = lab_ir_assert_lines(l, e, whole, lefts[:]) or_return
	pass := lab_add(l, {op = "when", a = cond})
	base := len(l.temps)
	key := lab_assert_key()
	builder := lab_call_at(l, pos, {instance = "fn_assert_begin", result = "obj", records = slice.clone([]string{key, ""}),
	                                params = slice.clone([]string{"str"}), takes = make([]bool, 1),
	                                args = slice.clone([]int{lab_literal(l, header)})})
	for line in lines do if !lab_assert_show(l, builder, line) do return false
	end := l.gen.tasks ? aprintf("fn_assert_end_%s_%d", l.gen.fc.name, len(l.fn.calls)) : "fn_assert_end"
	lab_call_at(l, pos, {instance = end, result = "i64", records = slice.clone([]string{"", key}),
	                     params = slice.clone([]string{"obj"}), takes = make([]bool, 1), args = slice.clone([]int{builder})})
	lab_release(l, l.temps[base:])
	resize(&l.temps, base)
	if !l.gen.tasks {
		// Without tasks this is an exit, not a panic. Run the defers and
		// discharge owners only on this edge. The typed return is unreachable.
		lab_release(l, l.temps[:])
		lab_leave(l, 0, 0)
		kind := l.fn.result == "optional" ? "i64" : l.fn.result
		call := Lab_Call{instance = aprintf("fn_assert_exit_%s", kind), result = kind}
		if kind == "obj" {
			key := lab_record_key(l.gen.emitting.ret)
			call.instance = aprintf("fn_assert_exit_%s", key)
			call.records = slice.clone([]string{key})
		}
		id := lab_call_at(l, pos, call)
		if l.fn.result == "optional" do lab_add(l, {op = "none"})
		else do lab_add(l, {op = "return", a = id})
		resize(&l.temps, base)
	}
	l.fn.code[pass].target = len(l.fn.code)
	return true
}

// Use the checked source spans for labels, and the existing IR operands for
// the values. Never re-run a call to explain why its result failed.
lab_ir_assert_lines :: proc(l: ^Lab_Lowering, e, whole: ^Expr, lefts: []^Expr) -> ([]Lab_Assert_Line, bool) {
	lines := make([dynamic]Lab_Assert_Line, context.temp_allocator)
	shown := make(map[string]bool, context.temp_allocator)
	label :: proc(l: ^Lab_Lowering, part: ^Expr) -> string {
		text := l.gen.file.text[part.pos.offset:part.end]
		return strings.join(strings.fields(text, context.temp_allocator), " ", context.temp_allocator)
	}
	left, right: ^Expr
	if v, binary := e.v.(Binary); binary {
		#partial switch v.op {
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			left, right = v.left, v.right
			for side, i in ([2]^Expr{left, right}) {
				prefix := i == 0 ? "  left:  " : "  right: "
				if e != whole {
					#partial switch lit in side.v {
					case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name: continue
					case String_Lit: if len(lit.parts) == 0 do continue
					}
					name := label(l, side)
					shown[name] = true
					prefix = aprintf("  %s = ", name)
				}
				append(&lines, Lab_Assert_Line{side, lab_canon(lab_body_type(l, side)), prefix})
			}
		}
	}
	for part in lab_ir_assert_parts(l, e, lefts) {
		if part == left || part == right do continue
		if v, binary := part.v.(Binary); binary && (v.op == .And || v.op == .Or || v.op == .Coalesce) do return nil, false
		t := lab_canon(lab_body_type(l, part))
		if t.kind == .Void || t.kind == .Never || t.kind == .Fn do continue
		name := label(l, part)
		if shown[name] do continue
		shown[name] = true
		append(&lines, Lab_Assert_Line{part, t, aprintf("  %s = ", name)})
	}
	seen := make(map[^Type]bool, context.temp_allocator)
	for line in lines do if !lab_ir_show(l.gen, line.type, &seen, true) do return nil, false
	return lines[:], true
}

// As in part_still_there, a counted argument taken by the callee is no
// longer a diagnostic operand. Even when IR can retain a local directly,
// the source call consumed its copy. Borrowed places remain visible.
lab_ir_assert_taken :: proc(l: ^Lab_Lowering, res: Res_Call, params: []^Type) {
	offset := res.f.has_self ? 1 : 0
	for t, i in params {
		arg := i < offset ? res.receiver : res.slots[i-offset]
		if arg not_in l.assert_values^ || arg in l.gen.fc.lab_lent || param_borrowed(res.f, i) do continue
		if lab_ir_require(l.gen, t) && lab_ir_layout(l.gen, t).rc do delete_key(l.assert_values, arg)
	}
}

// A consumed temporary no longer has an owner. An immutable field can
// still be borrowed if the object it came from remains live.
lab_assert_live :: proc(l: ^Lab_Lowering, id: int) -> bool {
	op := l.fn.code[id]
	// A mutable reference field is snapshotted in IR, whereas a borrowed
	// piece can be read again after another piece or formatter changed it.
	if op.op == "field" && l.fn.fields[op.b].mutable do return false
	if slice.contains(l.temps[:], id) || slice.contains(l.owned[:], id) do return true
	if op.op == "field" do return lab_assert_live(l, op.a)
	return op.op == "literal" || op.op == "arg" && !l.fn.takes[op.a] || lab_immortal(l, id)
}

lab_assert_show :: proc(l: ^Lab_Lowering, builder: int, line: Lab_Assert_Line) -> bool {
	e, t := line.expr, line.type
	value, found := l.assert_values[e]
	if !found {
		// A comparison against None or a known enum tag can elide the
		// constant itself. No other expression may be evaluated again.
		unit, constant := e.res.(Res_Unit)
		if !constant do return false
		if lab_option_type(t) {
			value, found = lab_option(l, e)
			if !found do return false
		} else if lab_enum(t) do value = {-1, lab_unit(l, e, unit)}
		else do return false
	}
	kind := lab_kind(t)
	if lab_ref_option(t) || lab_result_type(t) do kind = "obj"
	if lab_char_type(t) || lab_float_type(t) || lab_number_type(t) do kind = "i64"
	label := lab_literal(l, line.label)
	call := Lab_Call{result = "i64"}
	if kind == "optional" {
		if value.present < 0 do return false
		call.params = slice.clone([]string{"bool", "i64", "obj", "str"})
		call.args = slice.clone([]int{value.present, value.value, builder, label})
		call.records = slice.clone([]string{"", "", "", lab_assert_key(), ""})
	} else {
		id := value.value
		if kind == "" || value.present >= 0 || l.fn.code[id].kind != kind do return false
		if lab_reference(kind) && !lab_assert_live(l, id) do return false
		call.records = slice.clone([]string{"", kind == "obj" ? lab_record_key(t) : "", lab_assert_key(), ""})
		call.params = slice.clone([]string{kind, "obj", "str"})
		call.args = slice.clone([]int{id, builder, label})
	}
	call.takes = make([]bool, len(call.args))
	call.instance = aprintf("fn_assert_show_%d", lab_assert_formatter_id(t))
	l.assert_formats[call.instance] = t
	lab_text_call(l, e, call)
	return true
}

lab_assert_bridge :: proc(out: ^strings.Builder, fn: Lab_Function, site: int, tasks: bool) -> bool {
	name := fn.calls[site].instance
	switch {
	case name == "fn_assert_begin":
		strings.write_string(out, "fprintf(stderr, \"%.*s\", (int)sl_a0->len, sl_a0->bytes); LabAssert *a = sl_alloc(sizeof(*a), NULL); sl_b_init(&a->text); return a; }\n")
	case strings.has_prefix(name, "fn_assert_end"):
		strings.write_string(out, "LabAssert *a = sl_a0; fprintf(stderr, \"%.*s\", (int)a->text.len, a->text.bytes); sl_b_free(&a->text); ")
		if tasks {
			lab_set_location(out, fn, site)
			strings.write_string(out, "if (a->pending.unwinding) sl_defer_end(a->pending); sl_panic(sl_where, \"an assertion failed\"); ")
		}
		strings.write_string(out, "return 0; }\n")
	case strings.has_prefix(name, "fn_assert_exit_"):
		strings.write_string(out, "exit(101); }\n")
	case: return false
	}
	return true
}
