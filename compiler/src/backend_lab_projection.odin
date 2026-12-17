package sloppy

// A small decision tree ending in constructors can branch straight into
// the caller's projections. Keep the ordinary entry for every other use.
// Only borrow immutable locals already live in the caller; no argument
// computation, move, rule, defer or cancellation point crosses a branch.
lab_projection_call :: proc(l: ^Lab_Lowering, e: ^Expr, parent: ^Fn_Info = nil) -> ^Fn_Info {
	if l.early || l.gen.tasks || l.assert_values != nil || l.gen.testing || e == nil do return nil
	call, direct := e.v.(Call)
	if !direct || call_made(call) != nil || call.asks || call_values(call) != nil do return nil
	r, ok := e.res.(Res_Call)
	if !ok || r.f == nil || r.receiver != nil || len(r.to) != 0 do return nil
	f := r.f
	if f.decl == nil || f == l.gen.emitting.f || f == parent || f.pkg != l.gen.emitting.f.pkg || !lab_plain_fn(f) ||
	   !lab_local_site(l, f.decl.pos) || lab_callers_place(f) || len(f.bindings) != len(r.slots) ||
	   len(r.slots) > LAB_MAX_ENTRY || f.ret == nil || f.ret.kind != .Named || !types_equal(f.ret, lab_body_type(l, e)) {return nil}
	if parent == nil {
		inst := l.gen.fc.lab_calls[e]
		if inst == nil || inst.f != f || !types_equal(inst.ret, f.ret) || e in l.gen.fc.lab_dispatches do return nil
	}
	for arg, i in r.slots {
		b := f.bindings[i]
		if arg == nil || b == nil || b.boxed || b.is_var || b in l.locals do return nil
		if _, ident := arg.v.(Ident); !ident do return nil
		a, local := arg.res.(Res_Local)
		if !local || a.binding == nil || a.binding.is_var || a.binding.boxed do return nil
		t := prune(b.type)
		if !types_equal(t, lab_binding_type(l, a.binding)) || !types_equal(t, lab_body_type(l, arg)) do return nil
		if !lab_projection_type(t) do return nil
		if parent == nil {
			id, found := l.locals[a.binding]
			// Reject slots (including move-out slots) and deferred reads.
			if !found || id < 0 || l.fn.code[id].kind != lab_kind(t) || a.binding in l.list_slots ||
			   a.binding in l.defer_refs || a.binding in l.defer_bools || a.binding in l.defer_ints {return nil}
		} else if !lab_projection_param(parent, a.binding) do return nil
	}
	return f
}

lab_projection_type :: proc(t: ^Type) -> bool {
	return t == t_int || t == t_bool || t == t_string ||
	       lab_heap_record(t) && !t.info.is_prelude && len(t.args) == 0 && c_struct_of(t) == nil &&
	       lab_kind(t) == "obj" && !lab_handle_owner(t)
}

lab_projection_param :: proc(f: ^Fn_Info, b: ^Binding) -> bool {
	for p in f.bindings do if p == b do return true
	return false
}

lab_projection_args :: proc(l: ^Lab_Lowering, e: ^Expr) {
	r := e.res.(Res_Call)
	for arg, i in r.slots do l.locals[r.f.bindings[i]] = l.locals[arg.res.(Res_Local).binding]
}

lab_projection_end :: proc(l: ^Lab_Lowering, f: ^Fn_Info) {
	for b in f.bindings do delete_key(&l.locals, b)
}

// Only primitive expressions whose complete meaning is in the checked
// tree. In particular no conversion or constructor with a rule site.
// Bound the total tree copied at each use, not just the number of arms.
lab_projection_expr :: proc(f: ^Fn_Info, e: ^Expr, budget: ^int, extra: ^Binding = nil) -> bool {
	if e == nil || budget^ <= 0 do return false
	budget^ -= 1
	#partial switch v in e.v {
	case Ident:
		a, ok := e.res.(Res_Local)
		return ok && a.binding != nil && (a.binding == extra || lab_projection_param(f, a.binding))
	case Int_Lit, Bool_Lit, Float_Lit: return true
	case Field_Expr:
		t := prune(v.base.type)
		a, local := v.base.res.(Res_Local)
		if field_optional(v) || !lab_heap_record(t) || !local || !lab_projection_param(f, a.binding) do return false
		field, ok := find_field(t, v.name)
		return ok && !field.is_var && lab_projection_type(prune(field.type))
	case Binary:
		#partial switch v.op {
		case .Add, .Sub, .Mul, .Div, .Rem, .Lt, .Le, .Gt, .Ge, .Eq, .Ne:
			return lab_kind(v.left.type) == "i64" && lab_kind(v.right.type) == "i64" &&
			       lab_projection_expr(f, v.left, budget, extra) && lab_projection_expr(f, v.right, budget, extra)
		}
	case If_Expr:
		if v.let_name != "" || len(if_clauses(v)) != 0 || v.otherwise == nil || !lab_projection_expr(f, v.cond, budget, extra) do return false
		alt, ok := v.otherwise.v.(Block_Expr)
		if !ok do return false
		for block in ([2]^Block{v.then, alt.block}) {
			if len(block.stmts) != 1 do return false
			s, expr := block.stmts[0].v.(Expr_Stmt)
			if !expr || !lab_projection_expr(f, s.expr, budget, extra) do return false
		}
		return true
	}
	return false
}

lab_projection_return :: proc(block: ^Block) -> ^Expr {
	if len(block.stmts) != 1 do return nil
	r, ok := block.stmts[0].v.(Return_Stmt)
	return ok ? r.value : nil
}

lab_projection_guard :: proc(f: ^Fn_Info, s: ^Stmt, budget: ^int) -> (cond, value: ^Expr) {
	stmt, ok := s.v.(Expr_Stmt)
	if !ok do return
	v, branch := stmt.expr.v.(If_Expr)
	if !branch || v.let_name != "" || len(if_clauses(v)) != 0 || v.otherwise != nil || !lab_projection_expr(f, v.cond, budget) do return
	return v.cond, lab_projection_return(v.then)
}

// Some and None select different operands of ??, even for Some(0.0).
// Use the existing float-bit join and evaluate the fallback on None only.
lab_project_float :: proc(l: ^Lab_Lowering, v: Binary) -> (id: int, success, applied: bool) {
	f := lab_projection_call(l, v.left)
	if f == nil || len(f.decl.body.stmts) != 2 do return
	budget := 32
	cond, first := lab_projection_guard(f, f.decl.body.stmts[0], &budget)
	last, ok := f.decl.body.stmts[1].v.(Return_Stmt)
	if first == nil || !ok || last.value == nil do return
	some, none := first, last.value
	_, reversed := first.res.(Res_Unit)
	if reversed do some, none = none, some
	a, has := some.res.(Res_Variant_Call)
	b, empty := none.res.(Res_Unit)
	if !has || a.info != option_info || a.index != 0 || len(a.slots) != 1 || !empty || b.info != option_info || b.index != 1 ||
	   !lab_projection_expr(f, a.slots[0], &budget) || !lab_float_type(a.slots[0].type) {return}
	applied = true
	lab_projection_args(l, v.left)
	defer lab_projection_end(l, f)
	test, valid := lab_expr(l, cond)
	if !valid do return
	slot := lab_join_slot(l, "i64")
	miss := lab_add(l, {op = reversed ? "when" : "unless", a = test})
	if !lab_join_arm(l, slot, a.slots[0], "i64", t_float) do return
	skip := lab_add(l, {op = "jump"})
	l.fn.code[miss].target = len(l.fn.code)
	if !lab_join_arm(l, slot, v.right, "i64", t_float) do return
	l.fn.code[skip].target = len(l.fn.code)
	return lab_join_value(l, slot, "i64"), true, true
}

// A single try relay may change the primitive success value but must
// preserve the exact error set. Match each Err to a distinct typed arm;
// neither layout equality nor source order identifies the active member.
lab_project_result :: proc(l: ^Lab_Lowering, s: ^Stmt, v: Let_Stmt) -> (success, applied: bool) {
	if let_err_name(v) == "" || len(l.temps) != 0 do return
	body := lab_projection_return(v.otherwise)
	if body == nil do return
	m, match := body.v.(Match_Expr)
	if !match || len(m.arms) > 8 do return
	subject, local := m.subject.res.(Res_Local)
	if !local || subject.binding == nil || subject.binding != c.bindings[rawptr(uintptr(s)+1)] do return
	outer := lab_projection_call(l, v.value)
	if outer == nil || !lab_result_type(outer.ret) do return
	set := prune(outer.ret.args[1])
	if set.kind != .Set || len(type_members(set)) != len(m.arms) || !lab_reply_set(set) do return
	for arm in m.arms {
		_, typed := arm.pattern.v.(Pat_Typed)
		if !typed || arm.guard != nil || c.pattern_types[arm.pattern] == nil ||
		   arm.pattern in l.gen.fc.lab_matches || l.gen.fc.lab_misses[arm.pattern] {return}
	}
	f := outer
	stmts := outer.decl.body.stmts
	inner: ^Expr
	binding: ^Binding
	if len(stmts) == 2 {
		if let, bound := stmts[0].v.(Let_Stmt); bound {
			tr, trying := let.value.v.(Try_Expr)
			if !trying || let.is_var || let.otherwise != nil || let_pattern(let) != nil do return
			inner, binding = tr.value, c.bindings[stmts[0]]
			f = lab_projection_call(l, inner, outer)
			if f == nil || !lab_result_type(f.ret) || !types_equal(f.ret.args[1], set) ||
			   binding == nil || binding.boxed || !types_equal(binding.type, f.ret.args[0]) {return}
			stmts = f.decl.body.stmts
		}
	}
	if len(stmts) != len(m.arms)+1 do return
	Edge :: struct {cond, payload: ^Expr, arm: ^Match_Arm}
	edges: [8]Edge
	budget := 32
	for stmt, i in stmts[:len(m.arms)] {
		cond, value := lab_projection_guard(f, stmt, &budget)
		if value == nil do return
		err, ctor := value.res.(Res_Variant_Call)
		if !ctor || err.info != result_info || err.index != 1 || len(err.slots) != 1 || !lab_projection_expr(f, err.slots[0], &budget) do return
		t := prune(err.slots[0].type)
		if !lab_projection_type(t) do return
		member := lab_result_member(set, t)
		if member < 0 || !types_equal(t, lab_result_members(set)[member]) do return
		for &arm in m.arms {
			if !types_equal(t, c.pattern_types[arm.pattern]) do continue
			for prev in edges[:i] do if prev.arm == &arm do return
			edges[i] = {cond, err.slots[0], &arm}
			break
		}
		if edges[i].arm == nil do return
	}
	ok_payload :: proc(f: ^Fn_Info, extra: ^Binding, budget: ^int) -> ^Expr {
		t := prune(f.ret.args[0])
		if t != t_int && t != t_bool do return nil
		stmts := f.decl.body.stmts
		last, ok := stmts[len(stmts)-1].v.(Return_Stmt)
		if !ok || last.value == nil do return nil
		a, ctor := last.value.res.(Res_Variant_Call)
		if !ctor || a.info != result_info || a.index != 0 || len(a.slots) != 1 || !lab_projection_expr(f, a.slots[0], budget, extra) do return nil
		return a.slots[0]
	}
	value := ok_payload(f, nil, &budget)
	if value == nil do return
	final: ^Expr
	if inner != nil {
		final = ok_payload(outer, binding, &budget)
		if final == nil do return
	}
	// From here a failed lowering abandons this entire caller, as for
	// lab_result_let. In particular an arm trying to reuse the whole error
	// has no binding for it and cannot publish the speculative IR.
	applied = true
	lab_projection_args(l, v.value)
	defer lab_projection_end(l, outer)
	if inner != nil do lab_projection_args(l, inner)
	defer if inner != nil do lab_projection_end(l, f)
	for edge in edges[:len(m.arms)] {
		test, valid := lab_expr(l, edge.cond)
		if !valid do return
		pass := lab_add(l, {op = "unless", a = test})
		base := len(l.owned)
		id, read := lab_expr(l, edge.payload)
		if !read do return
		p := edge.arm.pattern
		// A field can borrow through the producer's argument. Give the
		// typed binding its own owner through the caller's ordinary exit.
		if p.v.(Pat_Typed).name != "_" && !lab_pattern_bind(l, c.bindings[p], prune(edge.payload.type), id) do return
		if !lab_return(l, edge.arm.body) do return
		resize(&l.owned, base)
		l.fn.code[pass].target = len(l.fn.code)
	}
	id, valid := lab_expr(l, value)
	if !valid do return
	if inner != nil {
		l.locals[binding] = id
		defer delete_key(&l.locals, binding)
		id, valid = lab_expr(l, final)
		if !valid do return
	}
	return lab_pattern_bind(l, c.bindings[s], outer.ret.args[0], id), true
}
