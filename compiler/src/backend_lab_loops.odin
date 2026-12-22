package sloppy

import "core:slice"

// Boolean slots store a zero or one, just like a boolean expression join.
// On reassignment the slot isn't fresh: clear it even on a false edge.
lab_bool_slot :: proc(l: ^Lab_Lowering, value: int) -> int {
	slot := lab_join_slot(l, .Bool)
	lab_join_store(l, slot, value, .Bool)
	return slot
}

lab_bool_store :: proc(l: ^Lab_Lowering, slot, value: int) {
	lab_add(l, {op = .Store, a = slot, b = l.fn.code[slot].a})
	lab_join_store(l, slot, value, .Bool)
}

// Reference loads move. Put a second owner back before evaluating the
// next operand, which can reassign the same local or leave the function.
lab_local_read :: proc(l: ^Lab_Lowering, slot: int, kind: Lab_Kind) -> int {
	id := lab_join_value(l, slot, kind)
	if lab_reference(kind) {
		append(&l.slot_reads, id)
		lab_add(l, {op = .Retain, a = id})
		lab_add(l, {op = .Store, a = slot, b = id})
	}
	return id
}

lab_local_ref :: proc(l: ^Lab_Lowering, b: ^Binding, e: ^Expr) -> bool {
	t := lab_binding_type(l, b)
	if l.early || b.boxed || lab_movable_owner(t) && !lab_program_handle(l, t) do return false
	actual := lab_body_type(l, e)
	if lab_closure_type(t) do return lab_closure_type(actual)
	if lab_result_type(t) do return lab_same_result(t, actual)
	if lab_ref_option(t) || lab_field_box(l, t) || lab_decimal_type(t) do return types_equal(t, actual)
	// A set, as fetch's `var sending: Body = body`, is its box: one of a member is made into it where it's set (lab_set_expr).
	if lab_reply_set(t) do return types_equal(t, actual) || lab_result_member(t, actual) >= 0
	if lab_kind(t) == .Str do return types_equal(t, actual)
	return lab_kind(t) == .Obj && lab_kind(actual) == .Obj && lab_same_object(t, actual)
}

// A slot is initialized at its declaration, including on re-entry to a
// loop body. Loads snapshot its contents: `let before = i` survives i += 1.
lab_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt) -> bool {
	if index, ok := v.target.v.(Index_Expr); ok do return lab_mutlist_assign(l, v, index)
	if field, ok := v.target.v.(Field_Expr); ok do return lab_exchange(l, v, field)
	local, ok := v.target.res.(Res_Local)
	if !ok do return false
	if local.binding != nil && local.binding.boxed do return lab_box_assign(l, v, local.binding)
	if local.binding != nil {
		if flag, found := l.defer_bools[local.binding]; found {
			if v.op != .Set || !types_equal(lab_binding_type(l, local.binding), t_bool) do return false
			value, ok := lab_expr(l, v.value)
			if !ok || l.fn.code[value].kind != .Bool do return false
			lab_text_call(l, v.value, {instance = "fn_sql_flag_set", result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj, .Bool}), records = slice.clone([]string{"", lab_defer_key(), ""}),
			    takes = make([]bool, 2), args = slice.clone([]int{flag, value})})
			lab_end_expr(l)
			return true
		}
		if cell, found := l.defer_refs[local.binding]; found {
			t := lab_binding_type(l, local.binding)
			if v.op != .Set && !lab_decimal_type(t) do return false
			value := lab_result_inner(t) ? lab_update_value(l, v, t) or_return : lab_expr(l, v.value) or_return
			if v.op != .Set do value = lab_updated(l, v, t, lab_expr(l, v.target) or_return, value) or_return
			kind, key := lab_defer_ref_layout(l, local.binding)
			if l.fn.code[value].kind != kind do return false
			lab_text_call(l, v.value, {instance = lab_defer_ref_instance("fn_defer_ref_set", key), result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj, kind}), records = slice.clone([]string{"", lab_defer_key(), key}),
			    takes = slice.clone([]bool{false, true}), args = slice.clone([]int{cell, value})})
			lab_end_expr(l)
			return true
		}
		if cell, found := l.defer_ints[local.binding]; found && (lab_word_number(lab_binding_type(l, local.binding)) ||
		   l.gen.ir_only != nil && v.op != .Set && v.op != .Add && v.op != .Sub && v.op != .Mul) {
			t := lab_binding_type(l, local.binding)
			value, ok := lab_update_value(l, v, t)
			if ok && v.op != .Set {
				old := lab_deferred_word(l, v.target) or_return
				value, ok = lab_updated(l, v, t, old, value)
			}
			if !ok do return false
			lab_text_call(l, v.value, {instance = "fn_defer_i64_set", result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj, .I64}), records = slice.clone([]string{"", lab_defer_key(), ""}),
			    takes = make([]bool, 2), args = slice.clone([]int{cell, value})})
			lab_end_expr(l)
			return true
		}
		if cell, found := l.defer_ints[local.binding]; found {
			value, ok := lab_expr(l, v.value)
			if !ok || l.fn.code[value].kind != .I64 do return false
			name := "fn_defer_i64_set"
			if v.op != .Set {
				op := Binary_Op.Div
				#partial switch v.op {
				case .Add: op = .Add
				case .Sub: op = .Sub
				case .Mul: op = .Mul
				case .Div: op = .Div
				case .Rem: op = .Rem
				case .Bit_And: op = .Bit_And
				case .Bit_Or: op = .Bit_Or
				case .Bit_Xor: op = .Bit_Xor
				case .Shl: op = .Shl
				case .Shr: op = .Shr
				case: return false
				}
				// C stores the checked result even on failure. A defer
				// observes that value, so guard after the store, not before.
				name = aprintf("fn_defer_update_%s_%d", gf.fc.name, len(l.fn.calls))
				append(&l.math, Lab_Math{name = name, op = op, pos = v.target.pos, update_defer = true})
			}
			lab_text_call(l, v.value, {instance = name, result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj, .I64}), records = slice.clone([]string{"", lab_defer_key(), ""}),
			    takes = make([]bool, 2), args = slice.clone([]int{cell, value})})
			lab_end_expr(l)
			return true
		}
	}
	if l.sql_finished != nil && local.binding == l.sql_finished do return lab_sqlite_set_flag(l, v)
	if l.sql_watch != nil && local.binding == l.sql_watch do return lab_pool_watch_set(l, v)
	if slot, found := l.floats[local.binding]; found do return lab_float_assign(l, v, slot, lab_binding_type(l, local.binding))
	if slot, found := l.chars[local.binding]; found {
		if v.op != .Set || l.fn.code[slot].op != .Slot do return false
		value, valid := lab_char_value(l, v.value)
		if !valid do return false
		lab_add(l, {op = .Store, a = slot, b = value})
		lab_end_expr(l)
		return true
	}
	if slot, found := l.numbers[local.binding]; found {
		if l.fn.code[slot].op != .Slot do return false
		t := lab_binding_type(l, local.binding)
		value, valid := lab_number_operand(l, v.value, t)
		if !valid do return false
		if v.op != .Set {
			old := lab_add(l, {op = .Load, kind = .I64, a = slot})
			value, valid = lab_updated(l, v, t, old, value)
			if !valid do return false
		}
		lab_add(l, {op = .Store, a = slot, b = value})
		lab_end_expr(l)
		return true
	}
	if cells, found := l.defer_options[local.binding]; found {
		if v.op != .Set do return false
		value, valid := lab_option(l, v.value)
		if !valid do return false
		lab_text_call(l, v.value, {instance = "fn_sql_flag_set", result = .I64,
		    params = slice.clone([]Lab_Kind{.Obj, .Bool}), records = slice.clone([]string{"", lab_defer_key(), ""}),
		    takes = make([]bool, 2), args = slice.clone([]int{cells.present, value.present})})
		lab_text_call(l, v.value, {instance = "fn_defer_i64_set", result = .I64,
		    params = slice.clone([]Lab_Kind{.Obj, .I64}), records = slice.clone([]string{"", lab_defer_key(), ""}),
		    takes = make([]bool, 2), args = slice.clone([]int{cells.value, value.value})})
		lab_end_expr(l)
		return true
	}
	if opt, found := l.options[local.binding]; found {
		if v.op != .Set || l.fn.code[opt.present].op != .Slot || l.fn.code[opt.value].op != .Slot do return false
		// Evaluate both words before writing either: the RHS can read the
		// same variable, propagate an error, or leave via a panic guard.
		value, valid := lab_option(l, v.value)
		if !valid do return false
		lab_bool_store(l, opt.present, value.present)
		lab_add(l, {op = .Store, a = opt.value, b = value.value})
		lab_end_expr(l)
		return true
	}
	slot, found := l.locals[local.binding]
	if !found || l.fn.code[slot].op != .Slot do return false
	if v.op != .Set && lab_decimal_type(lab_binding_type(l, local.binding)) {
		return lab_decimal_assign(l, v, slot, lab_binding_type(l, local.binding))
	}
	if l.fn.code[slot].kind == .Obj_Slot && lab_local_ref(l, local.binding, v.value) {
		if call, field := lab_update_receiver(v); call != nil {
			return lab_update_local(l, slot, lab_binding_type(l, local.binding), call, field)
		}
	}
	// A `var` of a set is set to its box, one of a member made into it (lab_set_expr).
	if set := lab_binding_type(l, local.binding); lab_reply_set(set) && l.fn.code[slot].kind == .Obj_Slot {
		if v.op != .Set || !lab_local_ref(l, local.binding, v.value) do return false
		value := lab_set_expr(l, v.value, set) or_return
		lab_take(l, value)
		old := lab_add(l, {op = .Load, kind = .Obj, a = slot})
		lab_add(l, {op = .Store, a = slot, b = value})
		lab_add(l, {op = .Release, a = old})
		lab_end_expr(l)
		return true
	}
	value, adopted, valid := lab_adopt_text(l, v, slot)
	if !adopted do value, valid = lab_expr(l, v.value)
	if !valid do return false
	if bt := lab_binding_type(l, local.binding); v.op == .Set && lab_closure_type(bt) &&
	   !types_equal(bt, lab_body_type(l, v.value)) {
		value = lab_closure_convert(l, v.value, value, lab_body_type(l, v.value), bt) or_return
	}
	if kind := l.fn.code[value].kind; lab_reference(kind) {
		if v.op != .Set || !lab_local_ref(l, local.binding, v.value) do return false
		// Acquire first: the new value may borrow through the old one.
		lab_take(l, value)
		old := lab_add(l, {op = .Load, kind = kind, a = slot})
		lab_add(l, {op = .Store, a = slot, b = value})
		lab_add(l, {op = .Release, a = old})
		lab_end_expr(l)
		return true
	}
	if l.fn.code[value].kind == .Bool {
		if v.op != .Set || lab_kind(lab_binding_type(l, local.binding)) != .Bool do return false
		lab_bool_store(l, slot, value)
		lab_end_expr(l)
		return true
	}
	if l.fn.code[value].kind != .I64 do return false
	if v.op != .Set {
		old := lab_add(l, {op = .Load, kind = .I64, a = slot})
		op := Binary_Op.Div
		#partial switch v.op {
		case .Add: op = .Add
		case .Sub: op = .Sub
		case .Mul: op = .Mul
		case .Div: op = .Div
		case .Rem: op = .Rem
		case .Bit_And: op = .Bit_And
		case .Bit_Or: op = .Bit_Or
		case .Bit_Xor: op = .Bit_Xor
		case .Shl: op = .Shl
		case .Shr: op = .Shr
		case: return false
		}
		#partial switch v.op {
		case .Add, .Sub, .Mul:
			value = lab_checked_sum(l, op, old, value, v.target.pos)
		case:
			value = lab_math_call(l, op, old, value, v.target.pos)
		}
	}
	lab_add(l, {op = .Store, a = slot, b = value})
	lab_end_expr(l)
	return true
}

Lab_Loop :: struct {
	head, owned, pending: int,
	breaks: [dynamic]int,
}

// Fallthrough leaves one scope. A jump leaves everything up to the
// innermost loop. If a defer fails, only the outer defers are still due.
lab_leave :: proc(l: ^Lab_Lowering, owned, pending: int, returning := -1) {
	lab_deferred(l, l.defers[pending:])
	if l.gen.tasks && len(l.defers) > pending {
		lab_add(l, {op = .Guard}, returning, after_defers = true)
		l.exits[len(l.exits)-1].defers = lab_snapshot(&l.exit_defers, l.defers[:pending])
	}
	lab_release(l, l.owned[owned:])
}

lab_while :: proc(l: ^Lab_Lowering, s: ^Stmt, v: While_Stmt, unconditional: bool) -> bool {
	if v.cond == nil do return false
	loop := Lab_Loop{head = lab_add(l, {op = .Loop}), owned = len(l.owned), pending = len(l.defers)}
	if unconditional do return lab_loop_body(l, &loop, v.body)
	if v.pattern != nil {
		if !lab_clause(l, {v.pattern, v.cond}, loop.owned) do return false
	} else if v.let_name != "" {
		if !lab_condition_binding(l, v.cond, c.bindings[s]) do return false
	} else if !lab_branch(l, v.cond, false) do return false
	return lab_loop_body(l, &loop, v.body)
}

lab_loop_body :: proc(l: ^Lab_Lowering, loop: ^Lab_Loop, body: ^Block) -> bool {
	outer := l.loop
	l.loop = loop
	defer l.loop = outer
	end := len(l.fn.code)
	falls, ok := lab_sequence(l, body, loop, false)
	if !ok do return false
	if falls {
		// The body has left its own scope. Drop any iteration binding
		// here too, as lab_leave already does for break and continue.
		lab_release(l, l.owned[loop.owned:])
		lab_add(l, {op = .Jump, target = loop.head})
	}
	resize(&l.owned, loop.owned)
	lab_patch(l, loop.head, end)
	for at in loop.breaks do l.fn.code[at].target = len(l.fn.code)
	return true
}

// Statement arms can rejoin. Only an arm that falls through needs a
// jump over the else; never manufacture a predecessor after a return.
lab_conditional :: proc(l: ^Lab_Lowering, e: ^Expr, v: If_Expr, loop: ^Lab_Loop) -> (falls, success: bool) {
	if l.gen.ir_only != nil && v.let_name == "" && v.cond != nil {
		if taken, known := lab_ir_condition(v.cond); known do gf.fc.lab_taken[e] = taken
	}
	if taken, known := gf.fc.lab_taken[e]; known {
		if taken do return lab_sequence(l, v.then, loop, false)
		if v.otherwise == nil do return true, true
		#partial switch arm in v.otherwise.v {
		case Block_Expr: return lab_sequence(l, arm.block, loop, false)
		case If_Expr: return lab_conditional(l, v.otherwise, arm, loop)
		}
		return false, false
	}
	start := len(l.fn.code)
	owned := len(l.owned)
	if !lab_condition(l, e, v) do return false, false
	end := len(l.fn.code)
	left := lab_sequence(l, v.then, loop, false) or_return
	if left do lab_release(l, l.owned[owned:])
	resize(&l.owned, owned)
	skip := -1
	if left && v.otherwise != nil do skip = lab_add(l, {op = .Jump, target = -1})
	lab_patch(l, start, end)
	if v.otherwise == nil do return true, true
	right: bool
	#partial switch arm in v.otherwise.v {
	case Block_Expr: right = lab_sequence(l, arm.block, loop, false) or_return
	case If_Expr: right = lab_conditional(l, v.otherwise, arm, loop) or_return
	case: return false, false
	}
	if skip >= 0 do l.fn.code[skip].target = len(l.fn.code)
	return left || right, true
}

// A panic in a tail arm has no value. The adapter still needs a typed
// zero for its C return after a soft panic; the task guard takes the
// unwind edge before a caller could use that value.
lab_panic_string :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, kind: Lab_Kind) -> (result: int, success: bool) {
	if l.early || len(res.slots) != 2 || res.slots[0] == nil do return 0, false
	message := lab_expr(l, res.slots[0]) or_return
	call := Lab_Call{result = kind, params = slice.clone([]Lab_Kind{.Str}),
	                 takes = slice.clone([]bool{true}), args = slice.clone([]int{message})}
	if at := res.slots[1]; at != nil {
		t := lab_body_type(l, at)
		if !lab_ref_option(t) || !types_equal(t.args[0], t_string) do return 0, false
		place := lab_ref_value(l, at) or_return
		call.params, call.takes = slice.clone([]Lab_Kind{.Str, .Obj}), slice.clone([]bool{true, true})
		call.args, call.records = slice.clone([]int{message, place}), slice.clone([]string{"", "", lab_record_key(t)})
	}
	if kind == .Obj {
		if call.records == nil do call.records = make([]string, 2)
		call.records[0] = lab_record_key(gf.emitting.ret)
	}
	call.instance = aprintf("fn_panic_string_%s_%d", gf.fc.name, len(l.fn.calls))
	if l.gen.ir_only != nil && len(call.params) == 1 && lab_any_helper(gf.emitting.f) {
		call.instance = aprintf("fn_panic_any_%s_%d", gf.fc.name, len(l.fn.calls))
	}
	return lab_text_call(l, e, call), true
}

// A branch after `exit` can't be reached. Leave a well-typed terminator so
// the function still verifies; the runtime process has already ended.
lab_dead_return :: proc(l: ^Lab_Lowering) {
	zero := 0
	switch l.fn.result {
	case .I64:
		lab_finish(l)
		zero = lab_add(l, {op = .Const, kind = .I64})
		lab_add(l, {op = .Return, a = zero})
	case .Bool:
		lab_finish(l)
		zero = lab_add(l, {op = .Const, kind = .Bool})
		lab_add(l, {op = .Return, a = zero})
	case .Str:
		append(&l.fn.calls, Lab_Call{instance = "fn_str_none", symbol = "fn_str_none", result = .Str})
		zero = lab_invoke(l, {op = .Call, kind = .Str, a = len(l.fn.calls) - 1})
		lab_finish(l, zero) // takes it, and a defer that fails lets go of it
		lab_add(l, {op = .Return, a = zero})
	case .Obj:
		key := lab_record_key(gf.emitting.ret)
		name := aprintf("fn_ref_none_%s", key)
		append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = .Obj,
		                             records = slice.clone([]string{key})})
		zero = lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1})
		lab_finish(l, zero) // takes it, and a defer that fails lets go of it
		lab_add(l, {op = .Return, a = zero})
	case .Optional:
		lab_finish(l)
		lab_add(l, {op = .None})
	case .Void, .Slot, .Str_Slot, .Obj_Slot, .F64, .Stack, .Pair_F64, .Sret, .F64_I64, .F64_F64:
	}
}

lab_sequence :: proc(l: ^Lab_Lowering, block: ^Block, loop: ^Lab_Loop, implicit: bool, value: ^Lab_Match_Join = nil) -> (falls, success: bool) {
	owned, pending := len(l.owned), len(l.defers)
	defer resize(&l.owned, owned)
	defer resize(&l.defers, pending)
	current: ^Stmt
	defer if !success && l.gap != nil && current != nil do lab_gap_stmt(l.gap, current)
	// What follows the block, as a loop's jump back, is the enclosing statement's.
	enclosing := l.at_line
	defer l.at_line = enclosing
	for s, i in block.stmts {
		current = s
		l.at_line = int(s.pos.line)
		last := i == len(block.stmts) - 1
		if lab_testing && !lab_test_step(l, block, s) do return false, false
		// A statement that passes on a local of type `never`, as grpc's `stopped.set(Some(why))` where `E` is `never`, can't be reached.
		if expr, ok := s.v.(Expr_Stmt); ok && !l.early && lab_reads_never(l, expr.expr) {
			#partial switch l.fn.result {
			case .I64, .Bool, .Str, .Obj, .Optional:
				lab_dead_return(l)
				return false, true
			}
		}
		#partial switch v in s.v {
		case Return_Stmt:
			// A fixture that skips still says `provide` after it, as the checker asks, which can't be reached.
			if v.is_skip && gf.fc.in_fixture do return false, lab_fixture_skip(l, v.value)
			if v.is_skip do return false, last && lab_test_skip(l, v.value)
			// The last of a `scope` that ends the fixture: held until the test is over, then the scope's body goes on to its end.
			// It goes on as the block's end would, running the defers made in it.
			if v.is_provide && gf.fc.in_fixture && lab_fixture_in_scope(l) {
				if !last || !(gf.fc.run_host ? lab_fixture_host_hold(l, v.value) : lab_fixture_hold(l, v.value)) do return false, false
				if value != nil do return false, false
				lab_leave(l, owned, pending)
				return true, true
			}
			if v.is_provide && gf.fc.in_fixture && !gf.fc.run_host do return false, last && lab_fixture_provide(l, v.value)
			// A fixture for the whole run's `skip`, which the parser makes `return $fixtureHostSkip(why)`, with the `provide` after it.
			return false, (last || gf.fc.run_host) && lab_return(l, v.value)
		case Assert_Stmt:
			if !lab_assert(l, s, v) do return false, false
		case Defer_Stmt:
			if _, block_defer := v.expr.v.(Block_Expr); block_defer && (lab_atom(l.private_owner) || lab_shared_map(l.private_owner)) {
				// Strict IR builds the held callback as an ordinary typed closure.
				if l.gen.ir_only != nil {
					if !lab_atom_unlock(l, v.expr) do return false, false
					continue
				}
				return false, lab_atom_held(l, v.expr, block.stmts[i+1:])
			}
			op, ok := lab_defer_call(l, v.expr)
			if !ok do return false, false
			lab_add(l, {op = .Defer_Push, a = op.a, line = op.line})
			append(&l.defers, op)
		case Let_Stmt:
			if s == l.sql_run do return false, lab_sql_run(l, block.stmts[i:])
			if let_pattern(v) != nil {
				if !lab_pattern_let(l, s, v, loop) do return false, false
				continue
			}
			l.any_named = {v.value, v.name}
			binding := c.bindings[s]
			if binding != nil && binding.boxed {
				if !lab_let_boxed(l, v, binding) {
					if l.gen.ir_only != nil && l.gap != nil && l.gap.reason == "" {
						l.gap.pos, l.gap.reason, l.gap.detail = s.pos, "mutable capture", binding.name
					}
					return false, false
				}
				continue
			}
			if v.otherwise != nil && let_err_name(v) == "" {
				if local, ok := v.value.res.(Res_Local); ok && local.binding in gf.fc.dropped {
					// Like emit_let, the else exits; later statements weren't discovered.
					falls, valid := lab_sequence(l, v.otherwise, loop, false)
					return false, valid && !falls
				}
			}
			t := lab_body_type(l, v.value)
			if match, ok := v.value.v.(Match_Expr); ok && l.gen.ir_only != nil && t.kind == .Never {
				// A defaulted type parameter can still supply unit on the
				// success edge. Other specializations leave only exits.
				if v.is_var || v.otherwise != nil do return false, false
				join := Lab_Match_Join{slot = lab_join_slot(l, .I64), present = -1, kind = .I64, owned = len(l.owned), loop = loop}
				if !lab_match(l, match, &join) do return false, false
				if !join.falls do return false, true
				if binding != nil do l.locals[binding] = lab_join_value(l, join.slot, join.kind)
				lab_end_expr(l)
				continue
			}
			if v.is_var && v.otherwise == nil && lab_pool_option(t) {
				if !lab_pool_watch(l, binding, v.value) do return false, false
				continue
			}
			if v.otherwise != nil && lab_result_type(t) {
				if !lab_result_let(l, s, v, loop) do return false, false
				continue
			}
			// An option of a word bound as a set it's a member of, as `let x: int? | int = Some(4)`, is made into the set below.
			if v.otherwise != nil || lab_option_type(t) && !(binding != nil && lab_reply_set(lab_binding_type(l, binding))) {
				if !lab_option_let(l, binding, v, loop) do return false, false
				continue
			}
			target := binding != nil ? lab_binding_type(l, binding) : nil
			if lab_float_word(t) && binding != nil && lab_float_word(target) {
				id := lab_float_value(l, v.value) or_return
				if v.is_var && l.defer_vars[binding] {
					if !lab_defer_cell(l, binding, v.value, id) do return false, false
					lab_end_expr(l)
					continue
				}
				if v.is_var do id = lab_add(l, {op = .Slot, kind = .Slot, a = id})
				l.floats[binding] = id
				lab_end_expr(l)
				continue
			}
			if !l.early && lab_number_type(t) && binding != nil && types_equal(target, t) {
				id := lab_number_value(l, v.value, t) or_return
				if v.is_var && l.defer_vars[binding] {
					if !lab_defer_cell(l, binding, v.value, id) do return false, false
					lab_end_expr(l)
					continue
				}
				if v.is_var do id = lab_add(l, {op = .Slot, kind = .Slot, a = id})
				l.numbers[binding] = id
				lab_end_expr(l)
				continue
			}
			if lab_char_type(t) && binding != nil && lab_char_type(target) {
				id := lab_char_value(l, v.value) or_return
				if v.is_var && l.defer_vars[binding] {
					if !lab_defer_cell(l, binding, v.value, id) do return false, false
					lab_end_expr(l)
					continue
				}
				if v.is_var do id = lab_add(l, {op = .Slot, kind = .Slot, a = id})
				l.chars[binding] = id
				lab_end_expr(l)
				continue
			}
			if !l.early && lab_nominal_int(t) && !lab_duration(t) &&
			   !v.is_var && binding != nil && types_equal(target, t) {
				l.numbers[binding] = lab_number_value(l, v.value, t) or_return
				lab_end_expr(l)
				continue
			}
			// A concrete value may need a vtable; a closure adapter is applied below.
			if binding != nil && lab_interface_option(target) && !types_equal(target, t) {
				return false, false
			}
			// Only move the innermost reader before the first initializer.
			if record, ok := v.value.v.(Record_Lit); ok && len(record.fields) > 0 &&
			   len(l.owned) > owned && lab_http_reader(l, t) {
				arg := record.fields[0].value
				if arg != nil && lab_moves(l, arg) && lab_extern_handle(lab_body_type(l, arg)) {
					if local, bound := arg.res.(Res_Local); bound && l.locals[local.binding] == l.owned[len(l.owned)-1] {
						lab_move_local(l, arg)
					}
				}
			}
			id: int
			if binding != nil && lab_interface(target) {
				id = lab_maybe_interface(l, v.value, target) or_return
			} else if attempt, ok := v.value.v.(Try_Expr); ok && pending == 0 && len(l.defers) > 0 &&
			   !v.is_var && binding != nil && !binding.boxed && lab_process_start(attempt.value) {
				// Only this frame has defers. A successful start becomes a
				// local here, released after those defers on either exit.
				id = lab_result_try(l, attempt.value, same_frame_start = true) or_return
			} else if !l.early && lab_tag_box(t) && !lab_field_box(l, t) {
				if binding == nil || binding.boxed || v.is_var || !types_equal(t, target) do return false, false
				id = lab_tag_call(l, v.value) or_return
			} else if binding != nil && !l.early && lab_reply_set(target) {
				id = lab_set_expr(l, v.value, target) or_return
			} else do id = lab_expr(l, v.value) or_return
			if binding != nil && lab_closure_type(target) && !types_equal(target, t) {
				id = lab_closure_convert(l, v.value, id, t, target) or_return
			}
			if binding != nil && lab_reply_set(target) && l.fn.code[id].kind != .Obj {
				id = lab_set_expr(l, v.value, target) or_return
			}
			if binding != nil && lab_result_abi(target) {
				id = lab_result_coerce(l, v.value, id, target) or_return
			}
			if v.is_var && binding != nil && l.defer_vars[binding] && (l.gen.ir_only != nil || l.fn.code[id].kind == .I64) {
				if !lab_defer_cell(l, binding, v.value, id) do return false, false
				lab_end_expr(l)
				continue
			}
			if v.is_var && lab_reference(l.fn.code[id].kind) {
				if binding == nil || !lab_local_ref(l, binding, v.value) do return false, false
				slot := lab_join_slot(l, l.fn.code[id].kind)
				lab_take(l, id)
				lab_add(l, {op = .Store, a = slot, b = id})
				append(&l.owned, slot)
				id = slot
			} else if v.is_var {
				if binding == nil || binding.boxed || lab_kind(target) != l.fn.code[id].kind do return false, false
				#partial switch l.fn.code[id].kind {
				case .I64: id = lab_add(l, {op = .Slot, kind = .Slot, a = id})
				case .Bool: id = lab_bool_slot(l, id)
				case: return false, false
				}
			} else if lab_reference(l.fn.code[id].kind) {
				kind := l.fn.code[id].kind
				bt := prune(target)
				db := bt != nil && lab_movable_owner(bt) &&
				      !(bt.kind == .Named && bt.info != nil && bt.info.name == "$DbStreamReader") &&
				      !binding.no_move && !binding.boxed && !binding.is_var
				moved := !l.early && binding != nil && binding in l.move_bindings &&
				         (lab_move_slot_type(target) || l.gen.ir_only != nil && lab_interface_option(target))
				if moved || db {
					lab_take(l, id)
					slot := lab_join_slot(l, kind)
					lab_add(l, {op = .Store, a = slot, b = id})
					id = slot
					append(&l.owned, id)
				} else do lab_hold_local(l, id)
			}
			lab_end_expr(l)
			l.locals[binding] = id
		case Assign_Stmt:
			if !lab_assign(l, v) do return false, false
		case While_Stmt:
			if v.cond == nil do return false, false
			lab_test_loop_push(l, s)
			defer lab_test_loop_pop(l)
			lit, literal := v.cond.v.(Bool_Lit)
			forever := literal && lit.value && v.let_name == "" && v.pattern == nil
			if !lab_while(l, s, v, forever) do return false, false
			// A nested break belongs to the inner loop. Use the same
			// exit information as the checker's stmt_diverges.
			if forever && !v.has_break do return false, true
		case For_Stmt:
			lab_test_loop_push(l, s)
			defer lab_test_loop_pop(l)
			if !lab_for(l, s, v) do return false, false
		case Scope_Stmt:
			joins := lab_scope(l, c.bindings[s], v, loop) or_return
			// The checker doesn't count a scope whose body returns as the end of the
			// function, so a `return` may follow it that is never reached.
			if !joins do return false, true
		case Jump_Stmt:
			if !last || loop == nil do return false, false
			lab_leave(l, loop.owned, loop.pending)
			at := lab_add(l, {op = .Jump, target = v.is_continue ? loop.head : -1})
			if !v.is_continue do append(&loop.breaks, at)
			return false, true
		case Expr_Stmt:
			if value != nil && last {
				return true, lab_value_arm(l, value, v.expr, owned, pending)
			}
			if implicit && last do return false, lab_return(l, v.expr)
			if nested, ok := v.expr.v.(Block_Expr); ok {
				// The checker expands inline loops into a block of passes.
				// Each pass has its own locals, owners and pending defers.
				// The last expression in a void callback may also be a
				// removal. Check it as a statement inside the nested scope.
				if l.early || l.gen.ir_only == nil && prune(v.expr.type).kind != .Void && prune(v.expr.type).kind != .Never do return false, false
				falls := lab_sequence(l, nested.block, loop, false) or_return
				if !falls do return false, true
				if prune(v.expr.type).kind == .Never {
					// One that ends in a call made for `void` where it's `never`, as `doomed.wait()` of a `Task<never>` is (lab_never_as_void):
					// what's after it can't be reached.
					if l.gen.ir_only == nil || l.early do return false, false
					#partial switch l.fn.result {
					case .Void: return false, lab_return(l, nil)
					case .I64, .Bool, .Str, .Obj, .Optional:
						lab_dead_return(l)
						return false, true
					}
					return false, false
				}
				continue
			}
			if match, ok := v.expr.v.(Match_Expr); ok {
				join := Lab_Match_Join{slot = -1, owned = len(l.owned), loop = loop}
				if l.early || !lab_match(l, match, &join) do return false, false
				if !join.falls do return false, last
				continue
			}
			if attempt, ok := v.expr.v.(Try_Expr); ok {
				// A SQL write can discard its affected-row count. Propagate
				// the error exactly as for a statement returning void.
				if kind := prune(v.expr.type).kind; kind != .Void && kind != .Never {
					inner := attempt.value
					// Also through `.context(...)`, which keeps the count as it is.
					if outer, method := inner.res.(Res_Call); method && outer.f.owner == result_info && outer.f.library == "prelude" &&
					   outer.f.name == "context" {
						inner = outer.receiver != nil ? outer.receiver : len(outer.slots) > 0 ? outer.slots[0] : nil
					}
					if inner == nil do return false, false
					query, call := inner.res.(Res_Call)
					if !call || query.f.pkg == nil || query.f.name not_in query.f.pkg.row_count_queries do return false, false
				}
				if _, valid := lab_result_try(l, attempt.value); !valid do return false, false
				lab_end_expr(l)
				continue
			}
			branch, ok := v.expr.v.(If_Expr)
			if !ok {
				if _, indirect := v.expr.res.(Res_Value_Call); indirect || !l.early && v.expr in gf.fc.lab_dispatches {
					if lab_body_type(l, v.expr).kind != .Void do return false, false
					if _, valid := lab_expr(l, v.expr); !valid do return false, false
					lab_end_expr(l)
					continue
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "exit" && len(res.slots) == 1 {
					if l.gen.ir_only != nil do lab_ir_callee(l, v.expr, res)
					inst := gf.fc.lab_calls[v.expr]
					if inst == nil do return false, false
					arg := lab_expr(l, res.slots[0]) or_return
					if l.fn.code[arg].kind != .I64 do return false, false
					append(&l.fn.calls, Lab_Call{instance = inst.name, symbol = inst.lent_name != "" ? inst.lent_name : inst.name,
					                            result = .I64, params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
					                            args = slice.clone([]int{arg})})
					lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(v.expr.pos.line)})
					lab_dead_return(l)
					return false, true
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil &&
				   (res.f.name == "panicAtCaller" || res.f.name == "panic" && about_caller(gf.emitting.f)) {
					if l.early || !about_caller(gf.emitting.f) || len(res.slots) > 1 && res.slots[1] != nil do return false, false
					message := lab_expr(l, res.slots[0]) or_return
					lab_text_call(l, v.expr, {instance = "fn_caller_panic", result = .I64, params = slice.clone([]Lab_Kind{.Str, .I64}),
					                          takes = slice.clone([]bool{true, false}), args = slice.clone([]int{message, l.caller})})
					lab_end_expr(l)
					continue
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "exit" {
					if l.early || len(res.slots) != 1 || res.slots[0] == nil do return false, false
					code := lab_expr(l, res.slots[0]) or_return
					if l.fn.code[code].kind != .I64 do return false, false
					name := aprintf("fn_exit_%s_%d", gf.fc.name, len(l.fn.calls))
					append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = .I64,
					                            params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
					                            args = slice.clone([]int{code})})
					lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(v.expr.pos.line)})
					zero := -1
					if l.fn.result == .Obj {
						key := lab_record_key(gf.emitting.ret)
						zero = lab_text_call(l, v.expr, {instance = aprintf("fn_ref_none_%s", key), result = .Obj,
						                                 records = slice.clone([]string{key})})
						lab_take(l, zero)
					}
					lab_finish(l)
					#partial switch l.fn.result {
					case .Obj: lab_add(l, {op = .Return, a = zero})
					case .Bool:
						zero = lab_add(l, {op = .Const, kind = .Bool})
						lab_add(l, {op = .Return, a = zero})
					case .Optional: lab_add(l, {op = .None})
					case:
						if l.fn.result != .I64 do return false, false
						zero = lab_add(l, {op = .Const, kind = .I64})
						lab_add(l, {op = .Return, a = zero})
					}
					return false, true
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "$panicHeld" {
					f := gf.emitting.f
					if len(res.slots) != 1 || f.library != "prelude" || f.name != "$changed" && f.name != "$undoInside" do return false, false
					message := lab_expr(l, res.slots[0]) or_return
					lab_text_call(l, v.expr, {instance = "fn_atom_panic_held", result = .I64, params = slice.clone([]Lab_Kind{.Str}),
					                          takes = slice.clone([]bool{true}), args = slice.clone([]int{message})})
					lab_end_expr(l)
					continue
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.library == "prelude" && res.f.owner == nil && res.f.name == "panic" {
					// A terminal panic also ends a let-else block. Use the
					// enclosing function's typed exit and unwind cleanup.
					if last do return false, lab_return(l, v.expr)
					if _, valid := lab_panic_string(l, v.expr, res, .I64); !valid do return false, false
					lab_end_expr(l)
					continue
				}
				if res, call := v.expr.res.(Res_Call); call && res.f.decl != nil && res.f.decl.is_extern {
					if res.f.ret.kind != .Void do return false, false
					if _, valid := lab_extern_call(l, v.expr, res); !valid do return false, false
					lab_end_expr(l)
					continue
				}
				if l.early do return false, false
				if res, call := v.expr.res.(Res_Call); call && res.f.owner != nil && res.f.owner.is_prelude && res.f.owner.name == "MutBytes" && res.f.name == "set" {
					if _, valid := lab_bytes_set(l, v.expr, res); !valid do return false, false
					lab_end_expr(l)
					continue
				}
				if l.gen.ir_only != nil && lab_body_type(l, v.expr).kind == .Void {
					if _, valid := lab_expr(l, v.expr); !valid do return false, false
					lab_end_expr(l)
					continue
				}
				if l.gen.ir_only != nil {
					if res, ok := v.expr.res.(Res_Call); ok do lab_ir_callee(l, v.expr, res)
				}
				inst := gf.fc.lab_calls[v.expr]
				if l.gen.ir_only != nil && inst != nil && inst.ret.kind == .Never && lab_task_entry(inst) {
					op := lab_call(l, v.expr, false) or_return
					lab_invoke(l, op)
					lab_dead_return(l)
					return false, true
				}
				// A Task<void> can be left to its scope. Drop only the handle.
				if inst == nil || inst.ret.kind != .Void && !is_droppable(v.expr) && !(lab_task(inst.ret) && inst.ret.args[0].kind == .Void) {
					return false, false
				}
				if (lab_task(l.private_owner) || lab_parallel_map(gf.emitting)) && inst.f.name == "push" && lab_mutlist_builtin(inst.f) {
					if !lab_task_push(l, v.expr, inst) do return false, false
					continue
				}
				// A removal can be a statement. Keep the concrete result ABI:
				// the guard and end_expr release even an ignored reference.
				if inst.ret.kind == .Void {
					if _, valid := lab_expr(l, v.expr); !valid do return false, false
				} else {
					op := lab_call(l, v.expr, false) or_return
					lab_invoke(l, op)
				}
				lab_end_expr(l)
				continue
			}
			joins := lab_conditional(l, v.expr, branch, loop) or_return
			// A folded condition can make a return unconditional even
			// though its checked generic body has following statements.
			if !joins do return false, last || v.expr in gf.fc.lab_taken
		case: return false, false
		}
	}
	if value != nil do return false, false
	lab_leave(l, owned, pending)
	return true, true
}

// Whether a call passes on a local of type `never`, directly or wrapped in a call, as `Some(why)` is: one that can't be made.
lab_reads_never :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Ident:
		t := prune(lab_body_type(l, e))
		return t != nil && t.kind == .Never
	case Call:
		for arg in v.args do if lab_reads_never(l, arg.value) do return true
	}
	return false
}
