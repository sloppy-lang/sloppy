package sloppy

import "core:slice"

// A callback receives the actual C values. Some IR objects are boxes
// around inline C values, and some IR integers are really pointer bits.
// Neither has this calling convention.
lab_lambda_kind :: proc(t: ^Type) -> Lab_Kind {
	if lab_simple_type(t) do return lab_kind(t)
	if !lab_result_closed(t) || !lab_move_slot_type(t) || lab_movable_owner(t) do return .Void
	ct := lab_box_ctype(t)
	if !ct.heap || !ct.rc do return .Void
	kind := lab_kind(t)
	if kind == .Obj && !lab_verify_layout(kind, lab_record_key(t)) do return .Void
	return kind
}

// Results a typed entry turns back into C, beyond lab_lambda_kind's.
lab_callback_result :: proc(t: ^Type) -> bool {
	if !lab_result_closed(t) || lab_raw_pointer(t) do return false
	if lab_movable_owner(t) do return lab_kind(t) == .Obj && lab_box_ctype(t).heap
	if lab_option_type(t) && !lab_ref_option(t) do return !lab_raw_pointer(prune(t.args[0]))
	return lab_float_word(t) || lab_char_type(t) || lab_number_type(t) || lab_nullable(t) ||
	       lab_result_inner(t) || lab_enum(t)
}

// Whether a lowered closure body takes one of these in a box, which what C enters makes.
lab_callback_boxed :: proc(t: ^Type) -> bool {
	if lab_float_word(t) || lab_ref_option(t) || lab_option_type(t) || lab_number_type(t) || lab_char_type(t) do return false
	return lab_result_inner(t)
}

// Bind a capture or parameter that isn't one plain word.
lab_callback_word :: proc(l: ^Lab_Lowering, b: ^Binding, t: ^Type, takes: bool, keys: ^[dynamic]string) -> bool {
	if !lab_result_closed(t) || lab_f32_type(t) do return false
	switch {
	case lab_unit_param(t):
		l.locals[b] = lab_argument(l, .I64, false)
		append(keys, "")
	case lab_ref_option(t), lab_interface_option(t):
		l.locals[b] = lab_argument(l, .Obj, takes)
		append(keys, lab_record_key(t))
	case lab_option_type(t):
		if lab_raw_pointer(prune(t.args[0])) do return false
		present := lab_argument(l, .Bool, false)
		l.options[b] = {present, lab_argument(l, .I64, false)}
		append(keys, "", "")
	case lab_number_type(t):
		l.numbers[b] = lab_argument(l, .I64, false)
		append(keys, "")
	case lab_char_type(t):
		l.chars[b] = lab_argument(l, .I64, false)
		append(keys, "")
	case lab_callback_boxed(t):
		// IR borrows a box, which the entry makes and lets go of.
		l.locals[b] = lab_argument(l, .Obj, false)
		append(keys, lab_record_key(t))
	case:
		// An enum is an immortal object. A handle that only moves, as a
		// Db, is the environment's, and is lent for the call. One that's
		// an argument is the body's, which closes it.
		kind, ct := lab_kind(t, l.private_owner), lab_box_ctype(t)
		if kind != .Obj || !ct.heap || takes && !lab_enum(t) && !lab_movable_owner(t) do return false
		key := lab_record_key(t)
		if !lab_verify_layout(kind, key) do return false
		l.locals[b] = lab_argument(l, kind, takes)
		append(keys, key)
	}
	return true
}

// Run with this closure's selected calls, moves
// and nested constructors still in scope. The outer method's special entry
// conventions (self, caller place, SQL, etc.) don't apply to the callback.
lab_lower_lambda :: proc(g: ^Gen, e: ^Expr, v: Lambda, res: Res_Lambda, t: ^Type, gap: ^Lab_Gap) -> (symbol: string, success: bool) {
	ctx := gf.fc
	n := len(res.captures)
	gap.reason = "lambda entry"
	if g.grew_said || ctx.callers_place || len(t.params) != len(res.params) ||
	   n + len(t.params) >= LAB_MAX_PARAMS {
		return "", false
	}
	// One that never returns has nothing to say either.
	discard := t.ret.kind == .Void || t.ret.kind == .Never
	ret := discard ? t_void : t.ret
	result := discard ? .I64 : lab_lambda_kind(t.ret)
	if result == .Void && lab_callback_result(t.ret) do result = lab_float_word(t.ret) ? .I64 : lab_result_value_kind(t.ret)
	if result == .Void {
		gap.reason, gap.detail = "result", type_name(t.ret)
		return "", false
	}
	gap.reason = ""

	params: [LAB_MAX_PARAMS]^Type
	decl := Fn_Decl{pos = e.pos}
	f := Fn_Info{decl = &decl, ret = ret, state = .Done, borrow_state = .Done}
	inst := Instance{f = &f, ret = ret, from = ctx.from, to = ctx.to, params = params[:n+len(t.params)]}
	outer := gf.emitting
	// A pass can enqueue bodies whose diagnostics outlive this
	// stack frame. Let them point to the enclosing persistent instance.
	// A nested literal still belongs to the package that checked it,
	// including when constructing its own mutable opaque records.
	if outer != nil do f.pkg = outer.f.pkg
	inst.asked_by = outer
	if outer != nil && outer.name == "" do inst.asked_by = outer.asked_by
	gf.emitting = &inst
	defer gf.emitting = outer
	l := lab_lowering_take()
	lab_begin_body(l, g, e.pos)
	defer lab_lowering_done(l)
	lab_ir_weak_slots(l, nil, v.body)
	// Weak.new can see an outer local here. The entry only borrows
	// that capture; its owner must survive repeated invocations.
	for b in res.captures do delete_key(&l.move_bindings, b)
	l.fn.result = result
	l.gap = gap
	l.captures = res.captures
	// A function in an atom's own method sees the same cell that does.
	if outer != nil do l.private_owner = lab_private_owner(outer)
	keys := make([dynamic]string, context.temp_allocator)
	append(&keys, result == .Obj ? lab_record_key(t.ret) : "")
	for b, i in res.captures {
		if b != nil do gap.reason, gap.detail = b.boxed || b.is_var ? "mutable capture" : "capture", type_name(b.type)
		if b == nil || b in l.move_bindings do return "", false
		params[i] = lab_call_type(lab_binding_type(l, b)) // `let n = if b { 1 } else { 2 }` is still a literal
		if b.boxed {
			// The environment holds the same box the enclosing function does.
			meta, ok := lab_box_meta(g, params[i])
			if !ok do return "", false
			l.box_locals[b] = Lab_Box_Local{lab_argument(l, .Obj, false), meta}
			append(&keys, meta.key)
			continue
		}
		if b.is_var do return "", false
		// As for ordinary functions, double bits and nominal ints are in
		// binding maps of their own.
		if lab_float_word(params[i]) || lab_f32_type(params[i]) {
			if lab_f32_type(params[i]) do l.numbers[b] = lab_argument(l, .I64, false)
			else do l.floats[b] = lab_argument(l, .I64, false)
			append(&keys, "")
			continue
		}
		if lab_nominal_int(params[i]) && lab_nominal_int_base(params[i]) == t_int {
			l.numbers[b] = lab_argument(l, .I64, false)
			append(&keys, "")
			continue
		}
		kind := lab_lambda_kind(params[i])
		if kind == .Void {
			if !lab_callback_word(l, b, params[i], false, &keys) do return "", false
			continue
		}
		l.locals[b] = lab_argument(l, kind, false)
		append(&keys, kind == .Obj ? lab_record_key(params[i]) : "")
	}
	for b, i in res.params {
		p := t.params[i]
		gap.reason, gap.detail = "parameter", type_name(p)
		if b == nil || b.boxed || b.is_var do return "", false
		actual := lab_call_type(lab_binding_type(l, b))
		// Pool.use's signature has the engine Db; the checked binding still names the schema. A named schema's
		// handle is its engine's, on PostgreSQL as on SQLite.
		if !types_equal(actual, lab_call_type(p)) &&
		   !(lab_schema_handle(p, actual) &&
		     (p.info.pkg == c.sql_engines["sqlite"] || p.info.pkg == c.sql_engines["postgres"])) {
			return "", false
		}
		params[n+i] = p
		kind := lab_lambda_kind(p)
		if lab_float_word(p) || lab_f32_type(p) {
			if lab_f32_type(p) do l.numbers[b] = lab_argument(l, .I64, false)
			else do l.floats[b] = lab_argument(l, .I64, false)
			append(&keys, "")
			continue
		}
		if kind == .Void {
			if !lab_callback_word(l, b, p, true, &keys) do return "", false
			continue
		}
		l.locals[b] = lab_argument(l, kind, lab_reference(kind))
		append(&keys, kind == .Obj ? lab_record_key(p) : "")
	}
	if len(l.fn.params) > LAB_MAX_PARAMS do return "", false
	gap.reason, gap.detail = "", ""
	for param, i in res.params {
		if !lab_movable_owner(t.params[i]) do continue
		id := l.locals[param]
		if at, ok := slice.linear_search(l.owned[:], id); ok {
			slot := lab_db_slot(l, param, id)
			l.locals[param], l.owned[at] = slot, slot
		}
	}
	// Bind every owner before the first non-argument instruction. A
	// moved argument must stop keeping its referent alive at that read.
	for &id in l.owned {
		b: ^Binding
		for param in res.params do if at, ok := l.locals[param]; ok && at == id do b = param
		if b == nil || b not_in l.move_bindings || l.fn.code[id].op == .Slot do continue
		slot := lab_join_slot(l, l.fn.code[id].kind)
		lab_add(l, {op = .Store, a = slot, b = id})
		id, l.locals[b] = slot, slot
	}
	if lambda_appends(v) {
		if len(res.params) != 1 || res.params[0] not_in l.locals do return "", false
		l.onto, l.onto_list = v.body, l.locals[res.params[0]]
	} else do lab_cover_lambda(l, e, &inst)
	lab_scan_defer_expr(l, v.body)
	// An identity default such as `fn(E): E = e => e` can specialize to
	// never. Its parameter is a unit word, not a statement to discard.
	_, local := v.body.res.(Res_Local)
	if discard && !(t.ret.kind == .Never && local) {
		stmt := Stmt{pos = v.body.pos, v = Expr_Stmt{expr = v.body}}
		block := Block{stmts = {&stmt}}
		falls, ok := lab_sequence(l, &block, nil, false)
		if !ok || falls && !lab_return(l, nil) do return "", false
	} else if !lab_return(l, v.body) do return "", false
	gap.reason = "incomplete"
	if !lab_complete(l) do return "", false
	for key in keys do if key != "" {
		l.fn.records = slice.clone(keys[:])
		break
	}
	l.fn.name = aprintf("lab_fn_lambda_%s", ctx.name)
	// What it's in, past the closures around it, which have no name: `closure in main`.
	for in_fn := inst.asked_by; in_fn != nil; in_fn = in_fn.asked_by {
		if outer := lab_display_name(in_fn.f); outer != "" do l.fn.display = lambda_appends(v) ? outer : aprintf("closure in %s", outer)
		if in_fn.name != "" do break
	}
	if !lambda_appends(v) do lab_cover_lambda_named(l)
	return l.fn.name, lab_ir_lowered(l)
}

// A callback can take or return a closure without invoking that closure.
lab_callback_value :: proc(t: ^Type) -> bool {
	t := prune(t)
	return lab_instance_value(t) || lab_closure_type(t) || lab_number_type(t) || lab_union(t) ||
	       lab_float_type(t) || lab_f32_type(t) || lab_interface(t) || lab_held_wrapper(t) || lab_word_number(t) || lab_result_inner(t) || lab_nullable(t)
}

// Self occupies the first argument slot.
lab_callback :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Fn || lab_arity(t.params) + 1 > LAB_MAX_ENTRY do return false
	for p in t.params do if !lab_callback_value(p) do return false
	ret := prune(t.ret)
	return ret.kind == .Void || lab_callback_value(ret) || len(t.params) == 0 && lab_result_abi(ret)
}

lab_closure_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	// Passing a closure doesn't invoke it. Its environment and entry stay
	// paired even when the return type needs an aggregate ABI in C.
	return t != nil && t.kind == .Fn && lab_result_closed(t)
}

// Recorded per expression.
// The IR only needs a typed constructor; it never sees the environment.
Lab_Closure :: struct {
	entry, env, drop: string,
	slots: [LAB_MAX_PARAMS]u8, // the bytes each capture takes in the environment: 8, 1, 16 for a nullable word, or 0 if it's none of these
	captures: int,
	signature: ^Type,
	options: []^Type, // captures restored to the environment's by-value C layout
	list: string, // borrowed immutable list supplying the single argument
	boxed: ^C_Type, // by-value result held across the guard before a push
}

lab_closure_convert :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, from, to: ^Type) -> (result: int, success: bool) {
	if types_equal(from, to) do return id, true
	if !lab_closure_type(from) || !lab_closure_type(to) do return 0, false
	// Inferred literal parameters (e.g. [1].map) have already defaulted
	// in the entry and its layout key, but not always in the checked tree.
	if types_equal(lab_canon(from), lab_canon(to)) do return id, true
	key_from, key_to := lab_record_key(from), lab_record_key(to)
	call := Lab_Call{instance = aprintf("fn_closure_conv_%s_%d", gf.fc.name, len(l.fn.calls)),
	                 result = .Obj, params = slice.clone([]Lab_Kind{.Obj}), takes = slice.clone([]bool{true}),
	                 records = slice.clone([]string{key_to, key_from}), args = slice.clone([]int{id})}
	return lab_shape_call(l, {.ClosureConvert, to, 0, 0, "", from}, call, int(e.pos.line)), true
}

lab_closure_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if v, ok := e.v.(Index_Expr); ok && !v.optional do return lab_list_read(l, e, v.base, v.index)
	if v, ok := e.v.(If_Expr); ok do return lab_if_value(l, e, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Match_Expr); ok do return lab_match_value(l, v, .Obj, result_type = lab_body_type(l, e))
	if v, ok := e.v.(Block_Expr); ok {
		outer := len(l.owned)
		append(&l.owned, ..l.temps[:])
		clear(&l.temps)
		join := Lab_Match_Join{slot = lab_join_slot(l, .Obj), present = -1, kind = .Obj, result_type = lab_body_type(l, e)}
		falls := lab_sequence(l, v.block, nil, false, &join) or_return
		if !falls do return 0, false
		append(&l.temps, ..l.owned[outer:])
		resize(&l.owned, outer)
		return lab_join_value(l, join.slot, join.kind), true
	}
	// A factory returns the whole closure, not the result of calling its
	// entry. lab_call checks the exact return type, even for opaque entries.
	if _, ok := e.res.(Res_Call); ok && lab_result_closed(lab_body_type(l, e)) {
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	}
	if res, ok := e.res.(Res_Value_Call); ok {
		if v, call := e.v.(Call); call do return lab_indirect(l, e, v, res)
	}
	if attempt, ok := e.v.(Try_Expr); ok do return lab_result_try(l, attempt.value)
	if local, ok := e.res.(Res_Local); ok {
		b := local.binding
		if b != nil && b.boxed && b in l.box_locals do return lab_box_get(l, e, b)
		id, found := l.locals[b]
		if !found || b == nil || !types_equal(lab_binding_type(l, b), lab_body_type(l, e)) do return 0, false
		if l.fn.code[id].op == .Slot {
			if e in gf.fc.lab_moves do return lab_move_slot_local(l, e, id, .Obj), true
			id = lab_local_read(l, id, .Obj)
		}
		return id, l.fn.code[id].kind == .Obj
	}
	captures: []^Binding
	if res, lambda := e.res.(Res_Lambda); lambda {
		captures = res.captures
	} else if _, named := e.res.(Res_Fn); !named do return 0, false
	closure := lab_ir_lambda(l, e) or_return
	if len(captures) > LAB_MAX_PARAMS do return 0, false
	n := len(captures)
	name := aprintf("fn_make_%s", closure.entry)
	// A lazy renderer can capture several inline options. Their presence
	// bits follow all the values, as for record construction.
	arity := n
	for b in captures do if !b.boxed && lab_option_type(lab_binding_type(l, b)) do arity += 1
	// More than LAB_MAX_ENTRY of them aren't for a writer's own short constructors.
	if arity > LAB_MAX_PARAMS do return 0, false
	call := Lab_Call{instance = name, symbol = name, result = .Obj, no_unwind = true, records = make([]string, arity + 1),
	                 params = make([]Lab_Kind, arity), takes = make([]bool, arity), args = make([]int, arity)}
	call.records[0] = lab_record_key(lab_body_type(l, e))
	bit := n
	for b, i in captures {
		if b.boxed {
			local, ok := l.box_locals[b]
			if !ok do return 0, false
			call.params[i], call.args[i], call.takes[i] = .Obj, local.id, true
			call.records[i + 1] = local.meta.key
			continue
		}
		if b.is_var do return 0, false
		t := lab_binding_type(l, b)
		if lab_char_type(t) || lab_number_prim(t) && !lab_f32_type(t) {
			call.params[i], call.args[i] = .I64, lab_captured_word(l, e, b, t) or_return
			continue
		}
		if lab_nominal_int(t) {
			call.params[i], call.args[i] = .I64, lab_captured_word(l, e, b, t) or_return
			continue
		}
		if lab_option_type(t) || lab_float_word(t) || lab_f32_type(t) {
			if closure.options == nil do closure.options = make([]^Type, n)
			closure.options[i] = t
			call.params[i] = .I64
			if lab_option_type(t) {
				opt, ok := l.options[b]
				if !ok && (b in l.list_slots || b in l.locals) {
					// A loop's item, read as any option is.
					read := new(Expr)
					read^ = {pos = e.pos, type = b.type, v = Ident{name = b.name}, res = Res_Local{binding = b}}
					opt, ok = lab_option(l, read)
				}
				if !ok do return 0, false
				call.args[i], call.params[bit], call.args[bit] = opt.value, .Bool, opt.present
				bit += 1
			} else {
				call.args[i] = lab_captured_word(l, e, b, t) or_return
			}
			continue
		}
		id, ok := l.locals[b]
		if !ok do return 0, false
		if (l.fn.code[id].kind == .Obj_Slot || l.fn.code[id].kind == .Str_Slot) && l.fn.code[id].op == .Slot {
			id = lab_local_read(l, id, l.fn.code[id].kind == .Str_Slot ? .Str : .Obj)
		}
		if lab_nullable(t) || lab_aggregate_arg(t) {
			if l.fn.code[id].kind != .Obj do return 0, false
			if closure.options == nil do closure.options = make([]^Type, n)
			closure.options[i] = t
			call.params[i], call.args[i], call.takes[i] = .Obj, id, lab_nullable(t)
			call.records[i + 1] = lab_record_key(t)
			continue
		}
		kind := lab_kind(t, l.private_owner)
		if t.kind == .Void do kind = .I64 // e.g. the item captured by Channel<void>.send
		if kind != l.fn.code[id].kind do return 0, false
		#partial switch kind {
		case .I64, .Bool, .Str:
		case .Obj:
			if !lab_instance_type(t) && !lab_closure_type(t) && !lab_erased(t) && !lab_union(t) && !lab_enum(t) &&
			   !lab_atom_cell(t, l.private_owner) {return 0, false}
			call.records[i + 1] = lab_record_key(t)
		case: return 0, false
		}
		// Take a copy of each reference for the existing environment drop.
		call.params[i], call.args[i], call.takes[i] = kind, id, lab_reference(kind)
	}
	l.closures[name] = closure
	// A lambda that captures nothing is one immortal object, as the ordinary C's static closure is: see lab_ir_closure_entry.
	if _, lambda := e.res.(Res_Lambda); lambda && arity == 0 do call.immortal = true
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

// The word a closure made at `e` captures of `b`, a char, a float or another number. A loop's item may be read from its list each time, or
// kept as a local.
@(private = "file")
lab_captured_word :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, t: ^Type) -> (id: int, ok: bool) {
	if lab_char_type(t) do id, ok = l.chars[b]
	else if lab_float_word(t) do id, ok = l.floats[b]
	else do id, ok = l.numbers[b]
	if ok || b not_in l.list_slots && b not_in l.locals do return
	read := new(Expr)
	read^ = {pos = e.pos, type = b.type, v = Ident{name = b.name}, res = Res_Local{binding = b}}
	if lab_char_type(t) do return lab_char_value(l, read)
	if lab_float_word(t) do return lab_float_value(l, read)
	return lab_number_value(l, read, t)
}

// Borrow self across argument evaluation and the call.
// lab_invoke guards the result and keeps a fresh closure on the cleanup path.
lab_indirect :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call, pushed: ^C_Type = nil) -> (result: int, success: bool) {
	t := lab_body_type(l, v.callee)
	if call_made(v) != nil || !lab_closure_type(t) || !types_equal(t.ret, lab_body_type(l, e)) ||
	   len(res.slots) != len(t.params) {
		return 0, false
	}
	self := lab_expr(l, v.callee) or_return
	return lab_indirect_call(l, e, v, res, self, pushed)
}

// The caller already evaluated the closure's self value. It is borrowed
// for the call; a fresh copy from a mutable field is owned by its caller.
lab_indirect_call :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call, self: int, pushed: ^C_Type = nil) -> (result: int, success: bool) {
	t := lab_body_type(l, v.callee)
	if !lab_closure_type(t) || len(res.slots) != len(t.params) do return 0, false
	if !lab_ir_signature(l.gen, lab_canon(t)) do return 0, false
	n := 1 + lab_arity(t.params)
	if n > LAB_MAX_ENTRY do return 0, false
	// For a unary entry only, the list and index can replace the argument.
	// Match the binding itself as well as the expression: a conversion
	// would need to run before the entry takes its copy.
	slot: Lab_List_Slot
	if len(res.slots) == 1 && res.slots[0] != nil {
		if local, ok := res.slots[0].res.(Res_Local); ok {
			slot = l.list_slots[local.binding]
			if slot.key != "" && !types_equal(lab_binding_type(l, local.binding), t.params[0]) do return 0, false
		}
	}
	if slot.key != "" do n = 3
	held := pushed == nil && slot.key == "" && lab_aggregate_arg(t.ret)
	slot_held := pushed == nil && slot.key != "" && lab_aggregate_arg(t.ret)
	float_ret := lab_float_type(t.ret) || lab_float_word(t.ret)
	if pushed == nil && !held && !slot_held && !lab_callback_value(t.ret) && !float_ret && !lab_number_type(t.ret) &&
	   !lab_char_type(t.ret) && !lab_json_wrapper(t.ret) && t.ret.kind != .Void {
		return 0, false
	}
	call := Lab_Call{result = lab_kind(t.ret),
	                 params = make([]Lab_Kind, n), takes = make([]bool, n),
	                 records = make([]string, n + 1), args = make([]int, n)}
	call.params[0], call.args[0], call.records[1] = .Obj, self, lab_record_key(t)
	// The typed bridge widens SlUnit and Char and splits option results
	// just like a direct call. lab_invoke still guards a callback panic.
	if prune(t.ret).kind == .Void || lab_char_type(t.ret) || float_ret || lab_number_type(t.ret) do call.result = .I64
	if held || lab_nullable(t.ret) do call.result = .Obj
	boxed: ^C_Type
	if pushed != nil {
		if lab_float_type(t.ret) {
			call.result = .I64
		} else {
			call.result, call.records[0] = .Obj, aprintf("T%d", pushed.id)
			if !pushed.heap do boxed = pushed
		}
	} else if slot_held {
		call.result, call.records[0] = .Obj, lab_record_key(t.ret)
		boxed = lab_item_type(t.ret)
		if boxed == nil do return 0, false
	} else if call.result == .Obj do call.records[0] = lab_record_key(t.ret)
	if slot.key != "" {
		if !types_equal(t.params[0], lab_body_type(l, res.slots[0])) do return 0, false
		call.params[1], call.args[1], call.records[2] = .Obj, slot.holder, slot.key
		call.params[2], call.args[2] = .I64, slot.index
	} else {
		at := 1
		for arg, i in res.slots {
			if arg == nil do return 0, false
			lab_ir_move_argument(l, arg)
			p, actual := t.params[i], lab_body_type(l, arg)
			if lab_float_type(p) || lab_float_word(p) {
				call.params[at] = .I64
				call.args[at] = lab_float_value(l, arg) or_return
				at += 1
				continue
			}
			if (lab_reply_set(p) || lab_interface(p) || lab_result_abi(p)) && !types_equal(p, actual) {
				// One of a set's members, a set of fewer, or a type that conforms to the interface.
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_held_value(l, arg, p) or_return
				at += 1
				continue
			}
			if !types_equal(p, actual) && !(p.kind == .Named && actual.kind == .Variant && (lab_enum(p) || lab_union(p)) && lab_same_object(p, actual)) {
				return 0, false
			}
			if lab_reply_set(p) {
				// Redirects.run takes a Body by value; an error handler can
				// likewise take a Set. Lend its box; the entry receives the
				// inline tagged value.
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_set_value(l, arg) or_return
				at += 1
				continue
			}
			if lab_interface(p) {
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_maybe_interface(l, arg, p) or_return
				at += 1
				continue
			}
			if lab_interface_option(p) {
				call.params[at], call.records[at+1], call.takes[at] = .Obj, lab_record_key(p), true
				call.args[at] = lab_ref_value(l, arg) or_return
				at += 1
				continue
			}
			if lab_held_wrapper(p) {
				if !types_equal(p, actual) do return 0, false
				call.params[at], call.records[at+1] = .Obj, lab_record_key(p)
				call.args[at] = lab_expr(l, arg) or_return
				at += 1
				continue
			}
			if lab_unit_param(p) {
				call.params[at] = .I64
				call.args[at] = lab_expr(l, arg) or_return
				at += 1
				continue
			}
			if !lab_callback_value(p) && !lab_boxed_number(p) && !lab_number_type(p) && !lab_char_type(p) &&
			   !lab_json_wrapper(p) && !lab_aggregate_arg(p) && (held || !lab_float_word(p)) {
				return 0, false
			}
			at = lab_taken_argument(l, &call, at, t.params[i], arg) or_return
		}
	}
	// An argument can itself call a closure with a different prototype.
	// Allocate the bridge name only once those calls have their indices.
	name := aprintf("fn_indirect_%s_%d", gf.fc.name, len(l.fn.calls))
	call.instance, call.symbol = name, name
	if held {
		l.results[name] = {op = .Indirect, type = t.ret, signature = t}
	} else do l.closures[name] = {signature = t, list = slot.key, boxed = boxed}
	append(&l.fn.calls, call)
	kind := call.result == .Optional ? .I64 : call.result
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(e.pos.line)}), true
}

// `a?.field(args)`, where `field` holds a function. Only the present edge
// evaluates the arguments; a mutable field is copied before they run.
Lab_Lifted_Indirect :: struct {
	base_expr: ^Expr,
	inner:     ^Type,
	fn_type:   ^Type,
	field:     Field,
	base_id:   int,
	present:   int,
	pos:       Pos,
}

lab_optional_indirect_site :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	v, call := e.v.(Call)
	if !call do return false
	if _, ok := e.res.(Res_Value_Call); !ok do return false
	field, is_field := v.callee.v.(Field_Expr)
	if !is_field do return false
	base_type := lab_body_type(l, field.base)
	return base_type != nil && base_type.kind == .Named && base_type.info == option_info &&
	       len(base_type.args) == 1 && (field_optional(field) || chain_is_optional(field.base)) &&
	       lab_ref_option(base_type)
}

lab_lifted_indirect_base :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (st: Lab_Lifted_Indirect, ok: bool) {
	if call_made(v) != nil do return {}, false
	field, is_field := v.callee.v.(Field_Expr)
	if !is_field do return {}, false
	base_type := lab_body_type(l, field.base)
	if base_type == nil || base_type.kind != .Named || base_type.info != option_info || len(base_type.args) != 1 ||
	   !(field_optional(field) || chain_is_optional(field.base)) || !lab_ref_option(base_type) {
		return {}, false
	}
	t := lab_body_type(l, v.callee)
	if !lab_closure_type(t) || len(res.slots) != len(t.params) do return {}, false
	inner := prune(base_type.args[0])
	is_record := inner.kind == .Named && inner.info.kind == .Record && lab_kind(inner, l.private_owner) == .Obj &&
	             c_struct_of(inner) == nil && len(inner.args) == len(inner.info.params)
	is_union := lab_union(inner)
	if !is_record && !is_union do return {}, false
	fld, found := find_field(inner, field.name)
	if !found || !types_equal(fld.type, t) do return {}, false
	if is_union && fld.is_var do return {}, false
	id := lab_ref_value(l, field.base) or_return
	present := lab_ref_present(l, field.base, id)
	st = {field.base, inner, t, fld, id, present, e.pos}
	return st, true
}

lab_lifted_indirect_closure :: proc(l: ^Lab_Lowering, st: Lab_Lifted_Indirect) -> (int, bool) {
	if !lab_field_layout(l, st.inner) do return 0, false
	inner := lab_ref_get(l, st.base_expr, st.base_id)
	closure: int
	if lab_union(st.inner) {
		key := lab_record_key(st.inner)
		call := Lab_Call{instance = aprintf("fn_union_field_%s_%s_%d", key, lab_member(st.field.name), len(l.fn.calls)),
		                 result = .Obj, params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 records = slice.clone([]string{lab_record_key(st.fn_type), key}), args = slice.clone([]int{inner})}
		closure = lab_shape_call(l, {.UnionField, st.inner, 0, 0, st.field.name, st.fn_type}, call, int(st.pos.line))
	} else {
		get := Lab_Field{owner = lab_record_key(st.inner), member = lab_member(st.field.name),
		                 result = .Obj, record = lab_record_key(st.fn_type), mutable = st.field.is_var}
		closure = lab_project(l, inner, get)
	}
	if !st.field.is_var {
		lab_add(l, {op = .Retain, a = closure})
		append(&l.temps, closure)
	}
	return closure, true
}

// Boxed and nullable results of an optional function-field call.
lab_indirect_optional :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (result: int, success: bool) {
	st, ok := lab_lifted_indirect_base(l, e, v, res)
	if !ok do return 0, false
	et := lab_body_type(l, e)
	if et.kind == .Void {
		zero := lab_add(l, {op = .Const, kind = .I64})
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		_, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		l.fn.code[miss].target = len(l.fn.code)
		return zero, true
	}
	if lab_nullable(et) {
		slot := lab_join_slot(l, .Obj)
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		id, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		ret := st.fn_type.ret
		if !lab_nullable(ret) do id = lab_ref_some(l, e, et, id)
		lab_take(l, id)
		lab_join_store(l, slot, id, .Obj)
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		done := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		none := lab_ref_none(l, e, lab_record_key(et))
		lab_take(l, none)
		lab_join_store(l, slot, none, .Obj)
		l.fn.code[done].target = len(l.fn.code)
		return lab_join_value(l, slot, .Obj), true
	}
	if lab_held_option(et) {
		slot := lab_join_slot(l, .Obj)
		miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
		start := len(l.temps)
		closure, valid := lab_lifted_indirect_closure(l, st)
		if !valid do return 0, false
		id, called := lab_indirect_call(l, e, v, res, closure)
		if !called do return 0, false
		ret := st.fn_type.ret
		if !types_equal(et, ret) {
			if lab_result_option(et) || lab_set_option(et) {
				if !lab_aggregate_arg(ret) do return 0, false
				id = lab_result_part(l, e, .Ok, id)
			} else if lab_numeric_option(et) && (lab_float_type(ret) || lab_f32_type(ret) || lab_number_type(ret)) {
				id = lab_result_part(l, e, .Some_Word, id)
			} else if lab_nested_option(et) {
				if lab_option_type(ret) {
					opt := lab_option_pair(l, id)
					id = lab_result_part(l, e, .Ok, opt.value, present = opt.present)
				} else do id = lab_result_part(l, e, .Ok, id)
			} else do return 0, false
		}
		lab_take(l, id)
		lab_join_store(l, slot, id, .Obj)
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		done := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		none := lab_result_part(l, e, .None, -1)
		lab_take(l, none)
		lab_join_store(l, slot, none, .Obj)
		l.fn.code[done].target = len(l.fn.code)
		return lab_join_value(l, slot, .Obj), true
	}
	return 0, false
}

// A scalar optional result is two words, as for lab_option.
lab_indirect_optional_pair :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, res: Res_Value_Call) -> (result: Lab_Option, success: bool) {
	st, ok := lab_lifted_indirect_base(l, e, v, res)
	if !ok do return {}, false
	et := lab_body_type(l, e)
	if !lab_option_type(et) do return {}, false
	slot_present := lab_join_slot(l, .Bool)
	slot_value := lab_join_slot(l, .I64)
	miss := lab_add(l, {op = .Unless, a = st.present, target = -1})
	start := len(l.temps)
	closure, valid := lab_lifted_indirect_closure(l, st)
	if !valid do return {}, false
	id, called := lab_indirect_call(l, e, v, res, closure)
	if !called do return {}, false
	ret := st.fn_type.ret
	if lab_option_type(ret) {
		opt := lab_option_pair(l, id)
		lab_join_store(l, slot_present, opt.present, .Bool)
		lab_add(l, {op = .Store, a = slot_value, b = opt.value})
	} else {
		if !lab_option_word(ret) do return {}, false
		lab_join_store(l, slot_present, st.present, .Bool)
		lab_join_store(l, slot_value, id, l.fn.code[id].kind)
	}
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[miss].target = len(l.fn.code)
	return {lab_join_value(l, slot_present, .Bool), lab_join_value(l, slot_value, .I64)}, true
}
