package sloppy


lab_not :: proc(l: ^Lab_Lowering, id: int) -> int {
	slot := lab_join_slot(l, "bool")
	skip := lab_add(l, {op = "when", a = id})
	one := lab_add(l, {op = "const", kind = "i64", value = 1})
	lab_add(l, {op = "store", a = slot, b = one})
	l.fn.code[skip].target = len(l.fn.code)
	return lab_join_value(l, slot, "bool")
}

// A branch inside a call must leave earlier arguments live, including on
// the cold edges recorded by lab_add. Drop only this operand's temporaries.
lab_value_operand :: proc(l: ^Lab_Lowering, e: ^Expr, kind: string, result_type: ^Type = nil) -> (result: int, success: bool) {
	start := len(l.temps)
	if lab_number_type(result_type) || lab_float_type(result_type) || lab_char_type(result_type) {
		id: int
		if lab_number_type(result_type) {
			id = lab_number_value(l, e, result_type) or_return
		} else {
			value := lab_char_type(result_type) ? lab_char_value : lab_float_value
			id = value(l, e) or_return
		}
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		return id, true
	}
	id: int
	if result_type != nil && lab_reply_set(result_type) && !types_equal(lab_body_type(l, e), result_type) {
		id = lab_set_expr(l, e, result_type) or_return
	} else {
		id = lab_expr(l, e) or_return
	}
	// An interface arm may start with a scalar or an object of a
	// different layout. Only a complete pair can enter the join slot.
	if lab_interface(result_type) {
		id = lab_interface_coerce(l, e, id, result_type) or_return
	} else if lab_reply_set(result_type) {
		if l.fn.code[id].kind != "obj" {
			id = lab_set_coerce(l, e, id, result_type) or_return
		}
	} else if result_type != nil {
		// Widen the selected Result before cleanup or defers.
		if lab_closure_type(result_type) && lab_closure_type(lab_body_type(l, e)) {
			if !types_equal(result_type, lab_body_type(l, e)) {
				id = lab_closure_convert(l, e, id, lab_body_type(l, e), result_type) or_return
			}
		} else do id = lab_result_coerce(l, e, id, result_type) or_return
	}
	if l.fn.code[id].kind != kind do return 0, false
	// A projection can borrow from a temporary that is about to go away.
	// Transfer the selected owner (or retain a borrow) before dropping it.
	if lab_reference(kind) do lab_take(l, id)
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	return id, true
}

// v2 slots hold integers. Leave zero on either short-circuit edge and
// store one only when both operands are false (||) or both are true (&&).
lab_bool_value :: proc(l: ^Lab_Lowering, v: Binary) -> (result: int, success: bool) {
	zero := lab_add(l, {op = "const", kind = "i64"})
	slot := lab_add(l, {op = "slot", kind = "slot", a = zero})
	start := len(l.fn.code)
	for e, i in ([2]^Expr{v.left, v.right}) {
		// Only the left operand lives in the assertion's own frame.
		id: int
		if i == 0 && l.assert_values != nil do id = lab_expr(l, e) or_return
		else do id = lab_value_operand(l, e, "bool") or_return
		lab_add(l, {op = v.op == .Or ? "when" : "unless", a = id, target = -1})
	}
	one := lab_add(l, {op = "const", kind = "i64", value = 1})
	lab_add(l, {op = "store", a = slot, b = one})
	lab_patch(l, start, one)
	value := lab_add(l, {op = "load", kind = "i64", a = slot})
	return lab_add(l, {op = v.op == .Or ? "eq" : "ne", kind = "bool", a = value, b = zero}), true
}

// A reference slot starts empty. Each arm moves exactly one owner in,
// and the join moves it out into the enclosing expression's temporaries.
lab_join_slot :: proc(l: ^Lab_Lowering, kind: string) -> int {
	zero := lab_add(l, {op = "const", kind = "i64"})
	slot_kind := kind == "str" ? "str_slot" : kind == "obj" ? "obj_slot" : "slot"
	return lab_add(l, {op = "slot", kind = slot_kind, a = zero})
}

lab_join_arm :: proc(l: ^Lab_Lowering, slot: int, e: ^Expr, kind: string, result_type: ^Type = nil) -> bool {
	id, ok := lab_value_operand(l, e, kind, result_type)
	if !ok do return false
	lab_join_store(l, slot, id, kind)
	return true
}

lab_join_store :: proc(l: ^Lab_Lowering, slot, id: int, kind: string) {
	if kind == "bool" {
		// Integer slots use the same word representation as lab_bool_value.
		branch := lab_add(l, {op = "unless", a = id})
		one := lab_add(l, {op = "const", kind = "i64", value = 1})
		lab_add(l, {op = "store", a = slot, b = one})
		l.fn.code[branch].target = len(l.fn.code)
	} else {
		lab_add(l, {op = "store", a = slot, b = id})
	}
}

lab_join_value :: proc(l: ^Lab_Lowering, slot: int, kind: string) -> int {
	id := lab_add(l, {op = "load", kind = kind == "bool" ? "i64" : kind, a = slot})
	if kind == "bool" do return lab_add(l, {op = "ne", kind = "bool", a = id, b = l.fn.code[slot].a})
	if lab_reference(kind) do append(&l.temps, id)
	return id
}

// Evaluate a selected arm once. A block runs its defers before publishing
// either word; an early return or failed defer never reaches the join.
lab_value_arm :: proc(l: ^Lab_Lowering, join: ^Lab_Match_Join, e: ^Expr, owned := -1, pending := -1) -> bool {
	id, present: int
	if join.present >= 0 {
		start := len(l.temps)
		opt, ok := lab_option(l, e)
		if !ok do return false
		id, present = opt.value, opt.present
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
	} else {
		ok: bool
		id, ok = lab_value_operand(l, e, join.kind, join.result_type)
		if !ok do return false
	}
	if owned >= 0 do lab_leave(l, owned, pending, lab_reference(join.kind) ? id : -1)
	if join.present >= 0 do lab_join_store(l, join.present, present, "bool")
	lab_join_store(l, join.slot, id, join.kind)
	return true
}

// A block expression is its last statement's value, with its defers run
// before publishing the selected word and cleanups on every leaving edge.
lab_block_value :: proc(l: ^Lab_Lowering, e: ^Expr, v: Block_Expr, kind: string, present := -1, result_type: ^Type = nil) -> (result: int, success: bool) {
	if l.early do return 0, false
	outer := len(l.owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	join := Lab_Match_Join{slot = lab_join_slot(l, kind), present = present, kind = kind,
	                       owned = len(l.owned), result_type = result_type, loop = l.loop}
	falls := lab_sequence(l, v.block, l.loop, false, &join) or_return
	if !falls do return 0, false
	append(&l.temps, ..l.owned[outer:])
	resize(&l.owned, outer)
	return lab_join_value(l, join.slot, join.kind), true
}

lab_if_value :: proc(l: ^Lab_Lowering, e: ^Expr, v: If_Expr, kind: string, present := -1, result_type: ^Type = nil) -> (result: int, success: bool) {
	if v.otherwise == nil do return 0, false
	outer := len(l.owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	base := len(l.owned)
	join := Lab_Match_Join{slot = lab_join_slot(l, kind), present = present, kind = kind, owned = base, result_type = result_type}
	// Omitted parameters and concrete type tests can select just one arm.
	left := false
	skip := -1
	taken, known := l.gen.fc.lab_taken[e]
	if !known || taken {
		start := len(l.fn.code)
		if !known && !lab_condition(l, e, v) do return 0, false
		end := len(l.fn.code)
		left = lab_sequence(l, v.then, l.loop, false, &join) or_return
		if left && !known {
			lab_release(l, l.owned[base:])
			skip = lab_add(l, {op = "jump"})
		}
		resize(&l.owned, base)
		lab_patch(l, start, end)
	}
	if (!known || !taken) && !lab_match_arm(l, &join, v.otherwise, true) do return 0, false
	if !left && !join.falls do return 0, false
	if skip >= 0 do l.fn.code[skip].target = len(l.fn.code)
	append(&l.temps, ..l.owned[outer:])
	resize(&l.owned, outer)
	return lab_join_value(l, join.slot, kind), true
}
