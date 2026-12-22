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
	// A strict test program has tasks, and a failed assert panics quietly, having said why, wherever it is: a test fails by panicking. Only
	// one directly in a test's `for`, which goes on to the next item, isn't that yet. One that measures may have none: see lab_ir_test_seed.
	testing := g.testing || gf.fc.in_test
	if testing && g.ir_only == nil do return false
	// Directly in a test's `for`, it says which item each `for` around it is on, and goes on to the next item: see lab_test_loop_names.
	cases := lab_test_loop_names(l)
	if l.early || gf.fc.callers_place || gf.written_at != nil || l.assert_values != nil do return false
	values := make(map[^Expr]Lab_Option, context.temp_allocator)
	l.assert_values = &values
	defer l.assert_values = nil
	header := aprintf("%s:%d: assertion failed: %s\n", path_at(gf.file, s.pos.offset), s.pos.line, gf.file.text[v.from:s.end])
	lefts := make([dynamic]^Expr, context.temp_allocator)
	if !lab_assert_check(l, s.pos, header, v.cond, v.cond, &lefts, cases) do return false
	lab_end_expr(l)
	return true
}

// && checks each operand separately. For || the left is an ordinary
// expression; its pieces are still in scope if the right check fails.
lab_assert_check :: proc(l: ^Lab_Lowering, pos: Pos, header: string, e, whole: ^Expr, lefts: ^[dynamic]^Expr, cases: ^Lab_Test_Cases = nil) -> bool {
	if v, binary := e.v.(Binary); binary {
		if v.op == .And do return lab_assert_check(l, pos, header, v.left, whole, lefts, cases) && lab_assert_check(l, pos, header, v.right, whole, lefts, cases)
		if v.op == .Or {
			left, ok := lab_expr(l, v.left)
			if !ok || l.fn.code[left].kind != .Bool do return false
			skip := lab_add(l, {op = .When, a = left})
			base := len(l.temps)
			append(lefts, v.left)
			defer pop(lefts)
			if !lab_assert_check(l, pos, header, v.right, whole, lefts, cases) do return false
			lab_release(l, l.temps[base:])
			resize(&l.temps, base)
			l.fn.code[skip].target = len(l.fn.code)
			return true
		}
	}
	lines, found := gf.fc.lab_asserts[e]
	if !found && l.gen.ir_only == nil do return false
	cond, ok := lab_expr(l, e)
	if !ok || l.fn.code[cond].kind != .Bool do return false
	if l.gen.ir_only != nil {
		ok: bool
		unshown: ^Type
		lines, ok, unshown = lab_ir_assert_lines(l, e, whole, lefts[:])
		if !ok {
			// A one-value type over `f32` anywhere in what it would show has no layout yet, which is said by name.
			seen := make(map[^Type]bool, context.temp_allocator)
			if f32 := lab_f32_wrapper_within(unshown, &seen); f32 != nil {
				return lab_assert_gap(l, e, aprintf("what it would show of its pieces: `%s` is a one-value type over `f32`, which strict lowering doesn't take yet", type_name(f32)))
			}
			return lab_assert_gap(l, e, "what it would show of its pieces")
		}
	}
	if cases != nil do lines = lab_test_case_lines(lines, cases, e)
	pass := lab_add(l, {op = .When, a = cond})
	base := len(l.temps)
	l.assert_still = l.gen.ir_only != nil && lab_changes_nothing(e)
	defer l.assert_still = false
	key := lab_assert_key()
	builder := lab_call_at(l, pos, {instance = "fn_assert_begin", result = .Obj, records = slice.clone([]string{key, ""}),
	                                params = slice.clone([]Lab_Kind{.Str}), takes = make([]bool, 1),
	                                args = slice.clone([]int{lab_literal(l, header)})})
	for line in lines do if !lab_assert_show(l, builder, line) do return lab_assert_gap(l, line.expr, aprintf("showing `%s`, a `%s`", strings.trim_space(line.label), type_name(line.type)))
	if cases != nil && !lab_test_case_show(l, builder, cases) do return false
	end := l.gen.tasks ? aprintf("fn_assert_end_%s_%d", gf.fc.name, len(l.fn.calls)) : "fn_assert_end"
	// Without tasks, one in a test's own body is said and fails the test, which then returns, as emit_assert_check has it.
	returns := !l.gen.tasks && gf.fc.in_test
	if cases != nil || returns do end = "fn_assert_said"
	lab_call_at(l, pos, {instance = end, result = .I64, records = slice.clone([]string{"", key}),
	                     params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1), args = slice.clone([]int{builder})})
	lab_release(l, l.temps[base:])
	resize(&l.temps, base)
	if cases != nil {
		// On to the next item, as `continue` does. The test fails at its end. What's released here is no longer this edge's to release
		// again if a `defer` the loop leaves panics, so it's out of the temporaries while they run.
		kept := slice.clone(l.temps[:base], context.temp_allocator)
		lab_release(l, l.temps[:])
		clear(&l.temps)
		lab_leave(l, l.loop.owned, l.loop.pending)
		lab_add(l, {op = .Jump, target = l.loop.head})
		append(&l.temps, ..kept)
	} else if returns {
		// Its defers run and what it owns is let go on this edge only, as for the exit below.
		lab_release(l, l.temps[:])
		lab_leave(l, 0, 0)
		lab_add(l, {op = .Return, a = lab_add(l, {op = .Const, kind = .I64})})
		resize(&l.temps, base)
	} else if !l.gen.tasks {
		// Without tasks this is an exit, not a panic. Run the defers and
		// discharge owners only on this edge. The typed return is unreachable.
		lab_release(l, l.temps[:])
		lab_leave(l, 0, 0)
		kind := l.fn.result == .Optional ? .I64 : l.fn.result
		call := Lab_Call{instance = aprintf("fn_assert_exit_%s", lab_kind_names[kind]), result = kind}
		if kind == .Obj {
			key := lab_record_key(gf.emitting.ret)
			call.instance = aprintf("fn_assert_exit_%s", key)
			call.records = slice.clone([]string{key})
		}
		id := lab_call_at(l, pos, call)
		if l.fn.result == .Optional do lab_add(l, {op = .None})
		else do lab_add(l, {op = .Return, a = id})
		resize(&l.temps, base)
	}
	l.fn.code[pass].target = len(l.fn.code)
	return true
}

// Use the checked source spans for labels, and the existing IR operands for
// the values. Never re-run a call to explain why its result failed.
// Why an assertion can't be lowered, for the message that says so.
@(private = "file")
lab_assert_gap :: proc(l: ^Lab_Lowering, e: ^Expr, why: string) -> bool {
	if l.gap != nil && l.gap.reason == "" do l.gap.pos, l.gap.reason, l.gap.detail = e.pos, "assertion", why
	return false
}

lab_ir_assert_lines :: proc(l: ^Lab_Lowering, e, whole: ^Expr, lefts: []^Expr) -> ([]Lab_Assert_Line, bool, ^Type) {
	lines := make([dynamic]Lab_Assert_Line, context.temp_allocator)
	shown := make(map[string]bool, context.temp_allocator)
	label :: proc(l: ^Lab_Lowering, part: ^Expr) -> string {
		text := gf.file.text[part.pos.offset:part.end]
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
	// The right of a `&&`, `||` or `??` is only sometimes worked out, so as in stock (a deeper frame there) nothing in it is shown, though
	// what the whole of it came to is.
	parts := lab_ir_assert_parts(l, e, whole, lefts)
	later := make([dynamic]^Expr, context.temp_allocator)
	// What's put into a list, a record or a variant, or what `try` opens, is taken by it, so a counted one isn't there to show, as
	// part_still_there has it in stock.
	taken := make(map[^Expr]bool, context.temp_allocator)
	for part in gf.fc.written {
		#partial switch v in part.v {
		case Binary:
			if v.op == .And || v.op == .Or || v.op == .Coalesce do append(&later, v.right)
		case List_Lit:
			for item in v.items do taken[item] = true
		case Record_Lit:
			for f in v.fields do if f.value != nil do taken[f.value] = true
		case With_Expr:
			// And what it's a copy of, which stock never shows, whether it's a local, a field or a call's.
			taken[v.base] = true
			for f in v.fields do if f.value != nil do taken[f.value] = true
		case Try_Expr:
			taken[v.value] = true
		case Call:
			if res, variant := part.res.(Res_Variant_Call); variant do for slot in res.slots do if slot != nil do taken[slot] = true
		}
	}
	for part in parts {
		if part == left || part == right do continue
		if lab_assert_within(part, later[:]) do continue
		t := lab_canon(lab_body_type(l, part))
		if t.kind == .Void || t.kind == .Never || t.kind == .Fn do continue
		if taken[part] && lab_assert_counted(t) do continue
		name := label(l, part)
		if shown[name] do continue
		shown[name] = true
		append(&lines, Lab_Assert_Line{part, t, aprintf("  %s = ", name)})
	}
	seen := make(map[^Type]bool, context.temp_allocator)
	for line in lines do if !lab_ir_show(l.gen, line.type, &seen, true) do return nil, false, line.type
	return lines[:], true, nil
}

// A one-value type over `f32` that `t` is or holds, through records, variants and type arguments.
lab_f32_wrapper_within :: proc(t: ^Type, seen: ^map[^Type]bool) -> ^Type {
	t := prune(t)
	if t == nil || t.kind != .Named || seen[t] do return nil
	seen[t] = true
	if lab_f32_wrapper(t) do return t
	for a in t.args do if found := lab_f32_wrapper_within(a, seen); found != nil do return found
	if len(t.args) != len(t.info.params) do return nil
	for field in t.info.fields do if found := lab_f32_wrapper_within(subst(field.type, t.info.params, t.args), seen); found != nil do return found
	for arm in t.info.variants {
		for field in arm.fields do if found := lab_f32_wrapper_within(subst(field.type, t.info.params, t.args), seen); found != nil do return found
		for item in arm.payload do if found := lab_f32_wrapper_within(subst(item, t.info.params, t.args), seen); found != nil do return found
	}
	return nil
}

// Whether a value shown in an assertion is counted, as a C type that's `rc`: the kinds lab_assert_show passes as references.
@(private = "file")
lab_assert_counted :: proc(t: ^Type) -> bool {
	t := t
	if t.kind == .Variant do t = parent_of(t)
	if lab_ref_option(t) || lab_result_inner(t) do return true
	if lab_char_type(t) || lab_float_type(t) || lab_number_type(t) do return false
	return lab_reference(lab_kind(t))
}

@(private = "file")
lab_assert_within :: proc(part: ^Expr, sides: []^Expr) -> bool {
	for side in sides do if part.pos.offset >= side.pos.offset && part.end <= side.end do return true
	return false
}

// As in part_still_there, a counted argument taken by the callee is no
// longer a diagnostic operand. Even when IR can retain a local directly,
// the source call consumed its copy. Borrowed places remain visible.
lab_ir_assert_taken :: proc(l: ^Lab_Lowering, res: Res_Call, params: []^Type) {
	offset := res.f.has_self ? 1 : 0
	for t, i in params {
		arg := i < offset ? res.receiver : res.slots[i-offset]
		if arg not_in l.assert_values^ || arg in gf.fc.lab_lent || param_borrowed(res.f, i) do continue
		if lab_ir_require(l.gen, t) && lab_ir_layout(l.gen, t).rc do delete_key(l.assert_values, arg)
	}
}

// A consumed temporary no longer has an owner. An immutable field can
// still be borrowed if the object it came from remains live.
lab_assert_live :: proc(l: ^Lab_Lowering, id: int, first := false) -> bool {
	op := l.fn.code[id]
	// A mutable reference field is snapshotted in IR, whereas a borrowed
	// piece can be read again after another piece or formatter changed it.
	// Not the left of a comparison, which is shown first: lab_assert_late_read
	// has made sure the right didn't change it, and nothing else has run since.
	// Nor one of a condition that changed nothing, so the read is as it was.
	if op.op == .Field && l.fn.fields[op.b].mutable && !(first && l.gen.ir_only != nil) && !l.assert_still do return false
	if slice.contains(l.temps[:], id) || slice.contains(l.owned[:], id) do return true
	if op.op == .Field do return lab_assert_live(l, op.a, first)
	// A loop's item lent from the `List` it holds, which can't change (lab_list_walk_item).
	if op.op == .Call && l.fn.calls[op.a].lent && strings.has_prefix(l.fn.calls[op.a].instance, "fn_list_lend_") do return true
	return op.op == .Literal || op.op == .Arg && !l.fn.takes[op.a] || lab_immortal(l, id)
}

lab_assert_show :: proc(l: ^Lab_Lowering, builder: int, line: Lab_Assert_Line, joined := false) -> bool {
	e, t := line.expr, line.type
	// A variant, as `.Forbidden` is, is shown as what it's one of, with that type's own show if it has one, as lab_ir_show has it.
	if t.kind == .Variant do t = lab_ir_layout(l.gen, t).type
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
	if lab_ref_option(t) || lab_result_inner(t) do kind = .Obj
	if lab_char_type(t) || lab_float_word(t) || lab_number_type(t) do kind = .I64
	label := lab_literal(l, line.label)
	call := Lab_Call{result = .I64}
	if kind == .Optional {
		if value.present < 0 do return false
		call.params = slice.clone([]Lab_Kind{.Bool, .I64, .Obj, .Str})
		call.args = slice.clone([]int{value.present, value.value, builder, label})
		call.records = slice.clone([]string{"", "", "", lab_assert_key(), ""})
	} else {
		id := value.value
		if kind == .Void || value.present >= 0 || l.fn.code[id].kind != kind do return false
		// A local kept in a slot the frame still owns, as a `let` of a `try` is, is read from it again: what the condition read is let go
		// of when the condition ends, and nothing in it stores to the slot.
		if read := l.fn.code[id]; lab_reference(kind) && read.op == .Load && l.fn.code[read.a].op == .Slot && slice.contains(l.owned[:], read.a) &&
		   !slice.contains(l.temps[:], id) {
			id = lab_local_read(l, read.a, kind) // a temporary, let go of with the others
		}
		// What a call took is no longer there to show. Stock leaves it out (part_still_there), and so does a test program here.
		if lab_reference(kind) && !lab_assert_live(l, id, line.label == "  left:  ") do return l.gen.testing && line.label != "  left:  " && line.label != "  right: "
		call.records = slice.clone([]string{"", kind == .Obj ? lab_record_key(t) : "", lab_assert_key(), ""})
		call.params = slice.clone([]Lab_Kind{kind, .Obj, .Str})
		call.args = slice.clone([]int{id, builder, label})
	}
	call.takes = make([]bool, len(call.args))
	call.instance = aprintf("fn_assert_show_%d%s", lab_assert_formatter_id(t), joined ? "_case" : "")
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
