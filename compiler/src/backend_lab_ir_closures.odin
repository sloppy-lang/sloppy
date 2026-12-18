package sloppy

// The box itself is one counted pointer in the environment. A value
// that can reach an arbitrary closure could reach this box again.
lab_ir_box_pointer := C_Type{heap = true, rc = true}

lab_ir_box :: proc(g: ^Gen, raw: ^Type) -> (box: Lab_Box, ok: bool) {
	t := lab_canon(raw)
	option := lab_option_type(t) || lab_ref_option(t)
	held := !option && lab_held_option(t)
	if option || held {
		if !lab_ir_require(g, t) do return
	} else if !lab_ir_closure_word(g, t) do return
	ct := lab_ir_layout(g, t)
	if known, found := g.lab_boxes[ct.lab_id]; found do return known, true
	// Even a scalar variable needs a drop identity: the worker walk must
	// reject this mutable cell if a closure hides it.
	box = {name = ct.lab_id, type = t, ct = ct, kind = lab_kind(t), drop = aprintf("lab_drop_box_%s", ct.lab_id),
	       key = lab_layout_id(lab_stable_id(tprintf("ir box %s", ct.lab_id)))}
	if option {
		box.kind, box.rep = "optional", .Option
		if lab_ref_option(t) {
			box.kind, box.layout, box.rep = "obj", ct.lab_id, .RefOption
			box.root = reaches_anything(t)
			g.has_roots ||= box.root
		}
	}
	// A nested option has two independent tags. Store it inline in the
	// mutable cell and transfer counted, held copies across its accessors.
	if held do box.rep = .Held
	if held || ct.heap && !types_equal(t, t_string) {
		box.kind, box.layout = "obj", ct.lab_id
		box.root = reaches_anything(t)
		g.has_roots ||= box.root
	}
	if lab_number_type(t) || lab_char_type(t) do box.kind = "i64"
	if lab_float_word(t) do box.kind, box.rep = "i64", .Float
	g.lab_boxes[box.name] = box
	return box, true
}

lab_ir_box_update :: proc(l: ^Lab_Lowering, v: Assign_Stmt, t: ^Type, old, value: int) -> (int, bool) {
	op: Binary_Op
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
	case: return 0, false
	}
	if lab_float_word(t) || lab_f32_type(t) {
		name, _ := lab_float_arithmetic(op)
		if name == "" do return 0, false
		if lab_f32_type(t) do return lab_single_call(l, v.target, name, "", {old, value}), true
		return lab_float_call(l, v.target.pos, name, "", "i64", {old, value}), true
	}
	return lab_math_call(l, op, old, value, v.target.pos, types_equal(t, t_int) ? nil : t), true
}

// The maker, drop and entry share the same sequence of checked capture
// types. The first 24 bytes are SlObj and the entry pointer.
Lab_IR_Lambda :: struct {
	body: string,
	caller: string,
	label: string,
	signature: ^Type,
	captures: []^Binding,
	types: []^Type,
	layouts: []^C_Type,
}

// The scoped callback made by lab_con_held_still borrows its work
// closure and a stack box. Only a completed call initializes Some.
lab_ir_cancel_work :: proc(g: ^Gen, env: Lab_Closure) -> ^Lab_Function {
	if len(env.options) != 1 || !lab_result_option(env.options[0]) do return nil
	opt := lab_ir_layout(g, env.options[0])
	layout, ok := lab_mem_layout(g, opt)
	if !ok do return nil
	c: Lab_Con
	if !lab_con_begin(&c, g, env.entry, {&lab_con_pointer}, lab_ir_layout(g, t_void)) do return nil
	c.fn.params[0], c.fn.code[0].kind = "obj", "obj"
	box := lab_mem_op(&c.b, "read", "obj", 0, value = 24, width = 8)
	work := lab_mem_op(&c.b, "read", "obj", 0, value = 32, width = 8)
	entry := lab_mem_op(&c.b, "read", "obj", work, value = 16, width = 8)
	self := Lab_Con_Value{ct = &lab_con_pointer, count = 1, room = -1, words = {work, 0}}
	result, done := lab_con_call(&c, "", {self}, lab_ir_layout(g, opt.type.args[0]), entry)
	if !done do return nil
	stop := lab_mem_op(&c.b, "unless", "", lab_con_is(&c, lab_con_unwinding(&c), 0))
	lab_con_store(&c, box, 16 + layout.payload, result)
	lab_mem_op(&c.b, "write", "", box, lab_mem_const(&c.b, 0), 16, 1)
	lab_mem_land(&c.b, stop)
	lab_con_zero(&c)
	return lab_con_end(&c)
}

lab_ir_closure_word :: proc(g: ^Gen, t: ^Type) -> bool {
	if !lab_result_closed(t) do return false
	if lab_simple_type(t) || lab_float_word(t) || lab_number_type(t) || lab_char_type(t) || t.kind == .Void do return true
	if lab_string_wrapper(t) || lab_db_handle(t) || lab_extern_handle(t) do return lab_ir_require(g, t)
	if lab_bytes(t) || lab_mut_bytes(t) || lab_weak(t) || lab_heap_wrapper(t) || lab_boxed_number(t) do return lab_ir_require(g, t)
	if !lab_closure_type(t) && !lab_channel(t) && !lab_task_handle(t) && !lab_atom(t) && !lab_counter(t) && !lab_shared_map(t) &&
	   !(t.kind == .Named && (is_list(t.info) || is_table(t.info) || t.info == chars_info)) &&
	   !lab_heap_record(t) && !lab_decoding_record(t) && !lab_union(t) && !lab_enum(t) {return false}
	return lab_ir_require(g, t) && lab_ir_layout(g, t).heap
}

lab_ir_signature :: proc(g: ^Gen, t: ^Type) -> bool {
	if !lab_closure_type(t) || lab_arity(t.params)+1 > LAB_MAX_ENTRY do return false
	for p in t.params {
		// A type mentioned only by an omitted callback defaults to never.
		// lab_callback_word passes it as the same unit word as void.
		if lab_unit_param(p) || lab_option_type(p) || lab_nullable(p) || lab_result_inner(p) {
			if !lab_ir_require(g, p) do return false
		} else if !lab_ir_closure_word(g, p) do return false
	}
	if lab_option_type(t.ret) || lab_ref_option(t.ret) || lab_result_inner(t.ret) do return lab_ir_require(g, t.ret)
	return t.ret.kind == .Void || t.ret.kind == .Never || lab_ir_closure_word(g, t.ret)
}

lab_ir_lambda :: proc(l: ^Lab_Lowering, e: ^Expr) -> (env: Lab_Closure, ok: bool) {
	g := l.gen
	t := lab_canon(lab_body_type(l, e))
	if !lab_ir_signature(g, t) do return
	id := aprintf("ir_%d", len(g.ir_only.lambdas))
	env.entry, env.drop = aprintf("lambda_%s", id), "NULL"
	spec := Lab_IR_Lambda{signature = t, label = aprintf("closure at %s:%d", path_at(g.file, e.pos.offset), e.pos.line)}
	e := e
	if named, found := e.res.(Res_Fn); found && named.f.decl != nil && named.f.decl.is_extern && !named.f.has_self {
		// A C function used as a value is the closure `(a0, ...) => f(a0, ...)`, whose
		// body goes there and back as a call does, `blocking` included.
		e = lab_ir_extern_lambda(e, named.f, t) or_return
	}
	if named, found := e.res.(Res_Fn); found {
		f := named.f
		if f.decl == nil || f.has_self || f.decl.is_extern do return
		if f.pkg != c.root {
			// Prelude helpers are allowlisted; other packages either waited
			// for code generation (libraries) or were checked with the
			// program (its own packages). lab_ordinary_body checks the body
			// is checked before it is lowered.
			if f.pkg == c.prelude && !lab_ir_prelude(f) do return
			ready_body(f)
		}
		if f.decl.reads_types {
			if !lab_ir_template_body(f) do return
		} else if !lab_ordinary_body(f, concrete = about_caller(f)) do return
		to := make([]^Type, len(named.to))
		for arg, i in named.to {
			to[i] = lab_plan_type(arg)
			if !lab_result_closed(to[i]) do return
		}
		g.at = e
		lab_ir_widen_handed(to, named.asks)
		inst := lab_ir_instance(f, named.from, to)
		if len(inst.params) != len(t.params) || !types_equal(inst.ret, t.ret) do return
		// The closure can still take a variant after the template widened
		// it to its union. Both pass the same word with the same ownership.
		for p, i in inst.params do if !lab_plan_same(t.params[i], p) do return
		spec.body = aprintf("lab_%s", inst.name)
		spec.caller = lab_ir_indirect_site(inst.f)
	} else {
		res, found := e.res.(Res_Lambda)
		v, literal := e.v.(Lambda)
		if !found || !literal || len(res.captures) > LAB_MAX_PARAMS do return
		spec.captures = res.captures
		env.captures = len(res.captures)
		spec.types = make([]^Type, env.captures)
		spec.layouts = make([]^C_Type, env.captures)
		for b, i in res.captures {
			if b == nil do return
			capture := lab_call_type(lab_binding_type(l, b))
			if b.boxed {
				local, known := l.box_locals[b]
				if !known || !types_equal(local.meta.type, capture) do return
				spec.types[i], spec.layouts[i] = capture, &lab_ir_box_pointer
				env.slots[i], env.drop = 8, aprintf("lab_drop_%s", env.entry)
				continue
			}
			if b.is_var do return
			if prune(e.type).went_plain && !is_shareable(capture) do return
			if lab_option_type(capture) || lab_ref_option(capture) || lab_result_inner(capture) ||
			   lab_char_type(capture) || lab_atom_cell(capture, l.private_owner) || l.private_owner != nil && lab_erased(capture) {
				if !lab_ir_require(g, capture) do return
			} else if !lab_ir_closure_word(g, capture) do return
			ct := lab_ir_layout(g, capture)
			layout, known := lab_mem_layout(g, ct)
			if !known do return
			spec.types[i], spec.layouts[i] = capture, ct
			env.slots[i] = u8(layout.size)
			if ct.rc do env.drop = aprintf("lab_drop_%s", env.entry)
		}
		// Reserve this name before discovering nested lambdas.
		g.ir_only.lambdas[env.entry] = spec
		outer := g.fc
		ctx := Fn_Ctx{from = outer.from, to = outer.to, parent = outer, name = id, ret = t.ret}
		g.fc = &ctx
		defer g.fc = outer
		gap := Lab_Gap{pos = e.pos}
		spec.body, ok = lab_lower_lambda(g, e, v, res, t, nil, 0, env.entry, spec.layouts, nil, &gap)
		if !ok {
			if l.gap != nil do l.gap^ = gap
			return
		}
	}
	g.ir_only.lambdas[env.entry] = spec
	return env, true
}

lab_ir_closure_entry :: proc(p: ^Lab_IR_Program, call: ^Lab_Call, env: Lab_Closure,
                            bodies: map[string]^Lab_Function, entries: ^[dynamic]Lab_Function) -> ^Lab_Function {
	g := p.gen
	if env.signature != nil {
		if call.immortal do return nil
		t := lab_canon(env.signature)
		if !lab_ir_signature(g, t) do return nil
		return lab_con_through(g, call, t, env.list, env.boxed)
	}
	spec, known := p.lambdas[env.entry]
	if !known || len(call.params) < len(spec.layouts) do return nil
	fn := bodies[spec.body]
	if fn == nil || len(fn.params) != len(call.params)+lab_arity(spec.signature.params) do return nil
	slots := make([]Lab_Mem_Slot, len(spec.layouts), context.temp_allocator)
	// The maker takes option presence bits last. The body takes each
	// bit immediately before its value, restored by the typed entry.
	bit, at := len(spec.layouts), 0
	for ct, i in spec.layouts {
		b := spec.captures[i]
		if !b.boxed && lab_option_type(spec.types[i]) {
			if bit >= len(call.params) || call.params[bit] != "bool" || fn.params[at] != "bool" do return nil
			bit += 1
			at += 1
		}
		// An inline aggregate is copied from a borrowed box. lab_con_put
		// retains the selected arm, and the environment drops that arm.
		takes := ct.rc && (b.boxed || !lab_aggregate_arg(spec.types[i]))
		if call.params[i] != fn.params[at] || call.takes[i] != takes do return nil
		at += 1
		if b.boxed {
			slots[i] = {ct = ct, counted = true, label = aprintf(" captures var %s", b.name)}
			if reaches_anything(spec.types[i]) do slots[i].visit = .Object
		} else do slots[i] = lab_mem_slot_of(ct, spec.types[i], "", aprintf(" captures %s", b.name))
	}
	if bit != len(call.params) do return nil
	if env.drop != "NULL" {
		if !lab_ir_drop(p, entries, env.drop, spec.label, {kind = .Fields, header = 24, slots = slots}) do return nil
	}
	entry := lab_con_lambda(g, env.entry, fn, spec.signature, spec.captures, spec.layouts, nil, spec.types, spec.caller)
	if entry == nil do return nil
	append(entries, entry^)
	if call.immortal {
		// Nothing captured: an immortal object with the entry, which the maker gives as is.
		if len(call.params) != 0 || env.drop != "NULL" do return nil
		data := Lab_Datum{name = aprintf("lab_static_%s", env.entry), bytes = make([]u8, 24), fixed = true}
		data.bytes[0], data.bytes[4] = 1, 2 // one owner, and SL_IMMORTAL
		append(&data.refs, Lab_Datum_Ref{16, env.entry, 0})
		append(&p.const_data, data)
		b := lab_entry_begin(call.symbol, 0)
		made := new(Lab_Function)
		made^ = lab_entry_end(&b, lab_entry_symbol(&b, data.name))
		return made
	}
	return lab_con_closure(g, call, env)
}

lab_ir_closure_convert :: proc(g: ^Gen, call: ^Lab_Call, from, to: ^Type, entries: ^[dynamic]Lab_Function) -> ^Lab_Function {
	if len(call.params) != 1 || call.params[0] != "obj" || len(call.takes) != 1 || !call.takes[0] || call.result != "obj" do return nil
	if !lab_ir_signature(g, from) || !lab_ir_signature(g, to) || len(from.params) != len(to.params) do return nil
	for arg, i in from.params do if lab_ir_layout(g, arg) != lab_ir_layout(g, to.params[i]) do return nil
	source, target := lab_ir_layout(g, from.ret), lab_ir_layout(g, to.ret)
	c: Lab_Con
	// A variant and its parent have the same layout. Never and void both give SlUnit.
	if source == target || from.ret.kind == .Never && to.ret.kind == .Void {
		if !lab_con_adapter(&c, g, call) do return nil
		lab_mem_op(&c.b, "return", a = 0)
		return lab_con_end(&c)
	}
	if to.ret.kind != .Void && from.ret.kind != .Never do return nil
	if !lab_ir_require(g, from) do return nil
	env := Lab_Closure{entry = aprintf("entry_%s", call.symbol), drop = aprintf("drop_%s", call.symbol), captures = 1}
	env.slots[0] = 8
	slot := lab_mem_slot_of(lab_ir_layout(g, from), from, "", " wraps")
	if !lab_ir_drop(g.ir_only, entries, env.drop, "adapted function value", {kind = .Fields, header = 24, slots = {slot}}) do return nil

	// Borrow the captured closure and forward the owned arguments once.
	// A memory result needs its own return space even when discarded.
	params := make([]^C_Type, 1+len(to.params), context.temp_allocator)
	params[0] = &lab_con_pointer
	for t, i in to.params do params[i+1] = lab_ir_layout(g, t)
	if !lab_con_begin(&c, g, env.entry, params, target) do return nil
	self := c.params[0].words[0]
	c.fn.params[self], c.fn.code[self].kind = "obj", "obj"
	wrapped := lab_mem_op(&c.b, "read", "obj", self, value = 24, width = 8)
	enter := lab_mem_op(&c.b, "read", "obj", wrapped, value = 16, width = 8)
	c.params[0].words[0] = wrapped
	out, ok := lab_con_call(&c, "", c.params, source, enter)
	if !ok do return nil
	if to.ret.kind == .Void {
		lab_con_count(&c, out, false)
		lab_con_zero(&c)
	} else {
		// A never entry only returns while unwinding. Supply the caller's
		// zero value until its panic guard takes over.
		lab_con_return(&c, lab_con_settle(&c, lab_con_zeros(&c, target)))
	}
	entry := lab_con_end(&c)
	if entry == nil do return nil
	append(entries, entry^)
	return lab_con_closure(g, call, env)
}

// The closure a C function used as a value stands for, as the checker would
// have made it from `(a0, ...) => f(a0, ...)`. Each use makes its own.
lab_ir_extern_lambda :: proc(e: ^Expr, f: ^Fn_Info, t: ^Type) -> (lambda: ^Expr, ok: bool) {
	if len(t.params) != len(f.params) || !types_equal(t.ret, f.ret) do return
	params := make([]^Binding, len(f.params))
	slots := make([]^Expr, len(f.params))
	args := make([]Call_Arg, len(f.params))
	names := make([]Lambda_Param, len(f.params))
	for p, i in f.params {
		if !types_equal(t.params[i], p.type) do return
		name := aprintf("$a%d", i)
		params[i] = new_clone(Binding{name = name, type = t.params[i], pos = e.pos, used = true})
		slots[i] = new_clone(Expr{pos = e.pos, end = e.end, v = Ident{name}, type = t.params[i], res = Res_Local{params[i]}})
		args[i] = {pos = e.pos, value = slots[i]}
		names[i] = {name = name, pos = e.pos}
	}
	callee := new_clone(Expr{pos = e.pos, end = e.end, v = Ident{f.name}, type = t, res = e.res})
	call := new_clone(Expr{pos = e.pos, end = e.end, v = Call{callee = callee, args = args}, type = f.ret,
	                       res = res_call_with(f, nil, nil, slots, nil, 0)})
	lambda = new_clone(Expr{pos = e.pos, end = e.end, v = Lambda{params = names, body = call}, type = e.type,
	                        res = new_res(Res_Lambda_Data{params = params})})
	return lambda, true
}
