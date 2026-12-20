package sloppy

import "core:slice"

// Keep the mutable layout distinct from List, even though freeze can
// hand the same allocation back under the immutable layout key.
lab_mutlist :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "MutList" || len(t.args) != 1 do return false
	return lab_collection_item(t.args[0]) != .Void
}

// Use the concrete prelude instances selected by finish_call. In
// particular, freeze consumes self and copies if another owner remains.
lab_mutlist_builtin :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.decl.body != nil || f.owner == nil do return false
	if !f.owner.is_prelude || f.owner.name != "MutList" do return false
	if !f.has_self do return f.name == "empty"
	switch f.name {
	case "push", "freeze", "get", "pop", "clear", "set", "insert", "remove": return true
	}
	return false
}

lab_mutlist_checked :: proc(f: ^Fn_Info) -> bool {
	return (f.name == "set" || f.name == "insert" || f.name == "remove") && lab_mutlist_builtin(f)
}

// A callback can produce a value that has no general IR kind. Keep the
// exact checked C type between the two calls. The guard must still run
// before push, with both the partial list and the result on its exit.
lab_push_callback :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, inst: ^Instance, indirect: Res_Value_Call) -> (result: Lab_Op, success: bool) {
	arg := res.slots[0]
	v, ok := arg.v.(Call)
	t := inst.params[1]
	if !ok || !lab_result_closed(t) || !types_equal(t, lab_body_type(l, arg)) ||
	   !types_equal(inst.params[0], lab_call_type(lab_body_type(l, res.receiver))) ||
	   !param_borrowed(inst.f, 0) || param_borrowed(inst.f, 1) {
		return {}, false
	}
	ct := lab_item_type(t)
	if ct == nil do return {}, false
	xs := lab_expr(l, res.receiver) or_return
	id := lab_indirect(l, arg, v, indirect, ct) or_return
	return lab_push_boxed(l, e, inst, xs, id)
}

// A held aggregate local is pushed through the same adapter as a callback
// result: push takes the value by copy, so the bridge unboxes and retains.
lab_push_value :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, inst: ^Instance) -> (result: Lab_Op, success: bool) {
	arg := res.slots[0]
	t := inst.params[1]
	if arg == nil || inst == nil || !lab_aggregate_arg(t) || !lab_result_closed(t) ||
	   !types_equal(t, lab_body_type(l, arg)) ||
	   !types_equal(inst.params[0], lab_call_type(lab_body_type(l, res.receiver))) ||
	   !param_borrowed(inst.f, 0) || param_borrowed(inst.f, 1) {
		return {}, false
	}
	ct := lab_item_type(t)
	if ct == nil do return {}, false
	xs := lab_expr(l, res.receiver) or_return
	id := lab_expr(l, arg) or_return
	if l.fn.code[id].kind != .Obj do return {}, false
	return lab_push_boxed(l, e, inst, xs, id)
}

lab_push_boxed :: proc(l: ^Lab_Lowering, e: ^Expr, inst: ^Instance, xs, id: int) -> (result: Lab_Op, success: bool) {
	t := inst.params[1]
	ct := lab_item_type(t)
	if ct == nil do return {}, false
	name := inst.lent_name != "" ? inst.lent_name : inst.name
	call := Lab_Call{instance = inst.name, symbol = name, result = .I64,
	                 params = make([]Lab_Kind, 2), args = make([]int, 2), takes = make([]bool, 2), records = make([]string, 3)}
	call.params[0], call.args[0], call.records[1] = .Obj, xs, lab_record_key(inst.params[0])
	call.params[1], call.args[1] = l.fn.code[id].kind, id
	if lab_float_type(t) {
		l.option_abis[name] = inst
	} else {
		call.records[2] = aprintf("T%d", ct.id)
		call.takes[1] = ct.heap
		if !ct.heap {
			if lab_held_union(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) do append(&l.held_types, t)
			bridge := aprintf("fn_push_held_%s", name)
			l.lists[bridge] = {.PushHeld, name, "", t}
			call.instance, call.symbol = bridge, bridge
		}
	}
	append(&l.fn.calls, call)
	return {op = .Call, kind = .I64, a = len(l.fn.calls)-1, line = int(e.pos.line)}, true
}

// Preserve finish_call's exact lent entry and set sl_where after the last
// argument. A shared adapter would report another caller's location.
lab_checked_site :: proc(l: ^Lab_Lowering, e: ^Expr, call: ^Lab_Call, family: string) {
	name := aprintf("fn_%s_%s_%d", family, gf.fc.name, len(l.fn.calls))
	l.lists[name] = {.Checked, call.symbol, source_location(gf.file, e.pos), nil}
	call.instance, call.symbol = name, name
}

lab_mutlist_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Index_Expr) -> bool {
	if l.early || target.optional do return false
	deferred := false
	if local, ok := target.base.res.(Res_Local); ok {
		if local.binding.is_var || local.binding.boxed do return false
	} else if _, field := target.base.v.(Field_Expr); field && lab_stable_place(target.base) {
		deferred = true
	} else {
		return false
	}
	list := lab_body_type(l, target.base)
	floating := lab_float_list(list)
	if !floating && !lab_mutlist(list) || lab_kind(lab_body_type(l, target.index)) != .I64 do return false
	item := floating ? .I64 : lab_collection_item(list.args[0])
	if floating ? !types_equal(list.args[0], lab_body_type(l, v.value)) : !lab_list_matches(list, lab_body_type(l, v.value), item) do return false
	if v.op != .Set && item != .I64 do return false
	// The C bridge of a mixed build swaps the item as a pointer: an option or a Result held in a box is the strict adapter's (lab_con_list).
	if l.gen.ir_only == nil && (lab_held_option(list.args[0]) || lab_result_type(list.args[0])) do return false
	key, known := lab_list_key(list)
	if !known do return false
	if once, read_once := lab_read_once_of(l, target.base); read_once && !deferred && item == .I64 && types_equal(list, lab_binding_type(l, once.list)) {
		if _, word := lab_list_word_item(l, list, item); word do return lab_mutlist_put(l, v, target, list, key, once, floating)
	}
	base, found := -1, true
	if !deferred do base, found = lab_expr(l, target.base)
	if !found do return false
	index, valid := lab_expr(l, target.index)
	if !valid do return false
	pos := v.target.pos
	location := l.gen.ir_only != nil ? lab_sum_at(l.gen, pos) : source_location(gf.file, pos)

	if v.op != .Set {
		// An item of a ruled float type isn't asked its rule here.
		if lab_float_ruled(list.args[0]) do return false
		value: int
		ok: bool
		if floating do value, ok = lab_float_value(l, v.value)
		else do value, ok = lab_expr(l, v.value)
		if !ok || l.fn.code[value].kind != .I64 do return false
		if deferred do base, found = lab_expr(l, target.base)
		if !found do return false
		// It's read and then written, so the read can't let go of the list.
		at, held := slice.linear_search(l.temps[:], base)
		if held {
			ordered_remove(&l.temps, at)
			append(&l.owned, base)
		}
		old := lab_list_index(l, key, item, list.args[0], base, index, pos)
		op := Binary_Op.Add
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
		if floating {
			name, format := lab_float_arithmetic(op)
			if name == "" do return false
			value = lab_float_call(l, pos, name, format, .I64, {old, value})
		} else do #partial switch v.op {
		case .Add, .Sub, .Mul:
			name := op == .Add ? Lab_Opcode.Add : op == .Sub ? Lab_Opcode.Sub : Lab_Opcode.Mul
			value = lab_add(l, {op = name, kind = .I64, a = old, b = value, line = int(pos.line)})
		case:
			value = lab_math_call(l, op, old, value, pos)
		}
		call := Lab_Call{
			result = item, params = slice.clone([]Lab_Kind{.Obj, .I64, .I64}),
			takes = make([]bool, 3), args = slice.clone([]int{base, index, value}),
			records = slice.clone([]string{"", key, "", ""}),
		}
		call.instance = aprintf("fn_list_exchange_%s_%d", gf.fc.name, len(l.fn.calls))
		lab_list_call(l, {.Exchange, key, location, list.args[0]}, call, int(pos.line))
		if held {
			pop(&l.owned)
			append(&l.temps, base)
		}
		lab_end_expr(l)
		return true
	}

	n := item == .Optional ? 4 : 3
	call := Lab_Call{
		result = item, params = make([]Lab_Kind, n), takes = make([]bool, n),
		args = make([]int, n), records = make([]string, n+1),
	}
	call.params[0], call.params[1] = .Obj, .I64
	call.args[1], call.records[1] = index, key
	if deferred {
		base, found = -1, true
	}
	if !deferred do call.args[0] = base
	if _, fits := lab_taken_argument(l, &call, 2, list.args[0], v.value); !fits do return false
	if deferred {
		base, found = lab_expr(l, target.base)
		if !found do return false
		call.args[0] = base
	}
	call.records[0] = call.records[3]
	call.instance = aprintf("fn_list_exchange_%s_%d", gf.fc.name, len(l.fn.calls))
	lab_list_call(l, {.Exchange, key, location, list.args[0]}, call, int(pos.line))
	lab_end_expr(l)
	return true
}

// `xs[i] = value` or `xs[i] += value` of a list of numbers a loop read once (lab_read_lists_once): through the address of its items, in
// stock's order, the position, then the value, then the check.
lab_mutlist_put :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Index_Expr, list: ^Type, key: string, once: Lab_Read_Once, floating: bool) -> bool {
	index := lab_expr(l, target.index) or_return
	pos := v.target.pos
	value: int
	ok: bool
	if floating do value, ok = lab_float_value(l, v.value)
	else do value, ok = lab_expr(l, v.value)
	if !ok || l.fn.code[value].kind != .I64 do return false
	known := lab_in_range(l, target.base, target.index)
	if v.op != .Set {
		old := lab_list_at(l, key, .I64, list.args[0], once, index, known, pos)
		op := Binary_Op.Add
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
		if floating {
			name, format := lab_float_arithmetic(op)
			if name == "" do return false
			value = lab_float_call(l, pos, name, format, .I64, {old, value})
		} else do #partial switch v.op {
		case .Add, .Sub, .Mul:
			name := op == .Add ? Lab_Opcode.Add : op == .Sub ? Lab_Opcode.Sub : Lab_Opcode.Mul
			value = lab_add(l, {op = name, kind = .I64, a = old, b = value, line = int(pos.line)})
		case:
			value = lab_math_call(l, op, old, value, pos)
		}
		known = true // the read checked it
	}
	lab_list_put(l, key, list.args[0], once, index, value, known, pos)
	lab_end_expr(l)
	return true
}

// In `return xs.freeze()` retaining an owned xs just to release it on
// exit forces a copy of the whole list. Move one reference into the
// call instead. Restore the lowering state for other arms of the branch.
lab_move_freeze :: proc(l: ^Lab_Lowering, e: ^Expr) -> (at, id: int) {
	if l.early || len(l.owned) == 0 || len(l.defers) != 0 do return -1, 0
	res, call := e.res.(Res_Call)
	if !call || res.f.name != "freeze" || !lab_builtin_call(res.f) do return -1, 0
	receiver := res.receiver
	if receiver == nil || !lab_moves(l, receiver) do return -1, 0
	return lab_move_local(l, receiver)
}

// Keep a moved local's position in l.owned as a dead marker. Scopes save
// an index into this list, so removing the entry would shift enclosing
// cleanup boundaries and make their `l.owned[owned:]` slice invalid.
lab_move_value :: proc(l: ^Lab_Lowering, value: int) -> (at: int, moved: bool) {
	for owned, i in l.owned {
		if owned != value do continue
		l.owned[i] = -1
		append(&l.temps, value)
		return i, true
	}
	return -1, false
}

lab_move_local :: proc(l: ^Lab_Lowering, receiver: ^Expr) -> (at, id: int) {
	local, ok := receiver.res.(Res_Local)
	if !ok || local.binding.is_var do return -1, 0
	value, found := l.locals[local.binding]
	if !found do return -1, 0
	moved_at, moved := lab_move_value(l, value)
	if !moved do return -1, 0
	return moved_at, value
}
