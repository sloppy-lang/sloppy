package sloppy

import "core:slice"

// Keep the mutable layout distinct from List, even though freeze can
// hand the same allocation back under the immutable layout key.
lab_mutlist :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "MutList" || len(t.args) != 1 do return false
	return lab_collection_item(t.args[0]) != .Void
}

// Use the concrete prelude instances. In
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

lab_mutlist_assign :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Index_Expr) -> bool {
	if target.optional do return false
	target := target
	deferred: bool
	target.base, deferred = lab_place(l, target.base, v.value, target.index) or_return
	list := lab_body_type(l, target.base)
	floating := lab_float_list(list)
	if !floating && !lab_mutlist(list) || lab_kind(lab_body_type(l, target.index)) != .I64 do return false
	item := floating ? .I64 : lab_collection_item(list.args[0])
	// `names[0] = Dog { .. }` of a list of an interface becomes one as it's worked out.
	converts := v.op == .Set && (lab_interface(list.args[0]) || lab_result_abi(list.args[0]))
	if !converts && (floating ? !types_equal(list.args[0], lab_body_type(l, v.value)) : !lab_list_matches(list, lab_body_type(l, v.value), item)) do return false
	decimal := lab_decimal_type(list.args[0])
	if v.op != .Set && item != .I64 && !decimal do return false
	key, known := lab_list_key(list)
	if !known do return false
	if once, read_once := lab_read_once_of(l, target.base); read_once && !deferred && item == .I64 && types_equal(list, lab_binding_type(l, once.list)) {
		if _, word := lab_list_word_item(l, list, item); word do return lab_mutlist_put(l, v, target, list, key, once)
	}
	base, found := -1, true
	if !deferred do base, found = lab_expr(l, target.base)
	if !found do return false
	index, valid := lab_expr(l, target.index)
	if !valid do return false
	pos := v.target.pos
	location := lab_sum_at(pos)

	if v.op != .Set {
		value, ok := lab_update_value(l, v, list.args[0])
		if !ok do return false
		if deferred do base, found = lab_expr(l, target.base)
		if !found do return false
		// It's read and then written, so the read can't let go of the list.
		at, held := slice.linear_search(l.temps[:], base)
		if held {
			ordered_remove(&l.temps, at)
			append(&l.owned, base)
		}
		old := lab_list_index(l, key, item, list.args[0], base, index, pos)
		value, ok = lab_updated(l, v, list.args[0], old, value)
		if !ok do return false
		call := Lab_Call{
			result = item, params = slice.clone([]Lab_Kind{.Obj, .I64, .I64}),
			takes = make([]bool, 3), args = slice.clone([]int{base, index, value}),
			records = slice.clone([]string{"", key, "", ""}),
		}
		if decimal {
			call.params[2], call.records[3] = .Obj, lab_record_key(list.args[0])
			call.records[0] = call.records[3]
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
// this order: the position, then the value, then the check.
lab_mutlist_put :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Index_Expr, list: ^Type, key: string, once: Lab_Read_Once) -> bool {
	index := lab_expr(l, target.index) or_return
	pos := v.target.pos
	value := lab_update_value(l, v, list.args[0]) or_return
	known := lab_in_range(l, target.base, target.index)
	if v.op != .Set {
		old := lab_list_at(l, key, .I64, list.args[0], once, index, known, pos)
		value = lab_updated(l, v, list.args[0], old, value) or_return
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
	if len(l.owned) == 0 || len(l.defers) != 0 do return -1, 0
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
