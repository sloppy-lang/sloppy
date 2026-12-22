package sloppy

import "core:slice"
import "core:strings"

// The outer record has its own concrete layout for each T.
lab_atom :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || t.info.kind != .Record ||
	   t.info.name != "Atom" || len(t.args) != 1 {
		return false
	}
	item := prune(t.args[0])
	if lab_direct_item(item) != .Void do return true
	return lab_result_closed(item) && (lab_closure_type(item) || lab_ref_option(item) || lab_option_type(item) ||
	       lab_result_option(item) || lab_set_option(item) || lab_double_type(item) || ir_only_build && (lab_decimal_type(item) || lab_result_type(item)))
}

lab_shared_map :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "SharedMap" && len(t.args) == 2
}

// $undoInside takes this concrete cell directly. Only a matching
// SharedMap method may erase it or recover it from the shard list.
lab_shard_cell :: proc(t: ^Type) -> bool {
	if t.kind != .Named || !t.info.is_prelude || t.info.name != "$AtomCell" || len(t.args) != 1 do return false
	table := t.args[0]
	return lab_table(table) && table.info.name == "MutMap"
}

// Mirror builtin_panics: change takes the same writer lock as update,
// but only these three calls set sl_where in the ordinary walk.
lab_shared_checked :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && f.has_self && f.owner != nil && f.owner.is_prelude && f.owner.name == "SharedMap" &&
	       (f.name == "put" || f.name == "remove" || f.name == "update")
}

// Expose the private layout only while lowering its prelude methods.
// Atom, SharedMap, Cancel and Task store counted references behind $Erased; other
// users of $Erased need not have the same ownership convention.
lab_private_owner :: proc(inst: ^Instance) -> ^Type {
	f := inst.f
	if f.library != "prelude" || f.owner == nil || !f.owner.is_prelude do return nil
	if f.owner == redacted_info && !f.has_self && f.name == "new" do return inst.ret
	if lab_local_frame_body(inst) {
		if f.name == "enter" do return inst.ret
		return inst.params[0]
	}
	if f.owner.name == "Cancel" {
		if f.has_self do return inst.params[0]
		if f.name == "new" || f.name == "after" do return inst.ret
	}
	if f.owner.name == "Task" && f.name == "wait" do return inst.params[0]
	if f.owner.name == "Scope" && f.name == "parallel" do return inst.ret
	if f.owner.name == "SharedMap" {
		if f.has_self do return inst.params[0]
		if f.name == "empty" do return inst.ret
	}
	if lab_parallel_map(inst) do return inst.ret
	if owner := lab_counter_body(inst); owner != nil do return owner
	return lab_atom_body(inst)
}

// Counter<T> is an opaque heap cell like Atom, with its methods on the
// concrete prelude owner. Only int and float cells use the ordinary lock.
lab_counter :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || t.info.kind != .Record ||
	   t.info.name != "Counter" || len(t.args) != 1 {
		return false
	}
	item := prune(t.args[0])
	return (lab_direct_item(item) != .Void || lab_float_type(item) || lab_float_word(item)) && lab_result_closed(item)
}

lab_counter_body :: proc(inst: ^Instance) -> ^Type {
	if inst == nil || inst.f == nil || len(inst.params) == 0 do return nil
	f := inst.f
	if f.library != "prelude" || f.owner == nil || !f.owner.is_prelude || f.owner.name != "Counter" do return nil
	if f.name == "new" && !f.has_self && lab_counter(inst.ret) && len(inst.params) == 1 &&
	   types_equal(inst.params[0], inst.ret.args[0]) {
		return inst.ret
	}
	if f.has_self && lab_counter(inst.params[0]) {
		switch f.name {
		case "add", "set", "get": return inst.params[0]
		}
	}
	return nil
}

lab_task :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "Task" && len(t.args) == 1
}

lab_task_handle :: proc(t: ^Type) -> bool {
	return lab_task(t) || t.kind == .Named && t.info.is_prelude && t.info.name == "Scope"
}

lab_task_held :: proc(t: ^Type) -> bool {
	t := prune(t)
	return lab_interface(t) || t.kind == .Prim && t.prim == .Decimal
}

// A wait body can return through its ordinary C entry even when its
// caller cannot yet use the result in IR.
lab_task_entry :: proc(inst: ^Instance) -> bool {
	if !inst.f.has_self || inst.f.name != "wait" || !lab_task(inst.params[0]) do return false
	t := inst.ret
	return t.kind == .Never || t.kind == .Named && t.info == list_info || lab_task_held(t) || lab_double_type(t) || lab_number_type(t)
}

lab_parallel_map :: proc(inst: ^Instance) -> bool {
	return inst != nil && inst.f.library == "prelude" && inst.f.owner == list_info && inst.f.name == "parallelMap" &&
	       inst.f.has_self && inst.ret.kind == .Named && inst.ret.info == list_info && len(inst.ret.args) == 1
}

// A Task<T> or parallelMap's List<T> shares private List<T?> storage
// with the worker. Each slot has a single writer until the join.
lab_task_list :: proc(t, task: ^Type) -> bool {
	if !(lab_task(task) || task != nil && task.kind == .Named && task.info == list_info) ||
	   t == nil || t.kind != .Named || !t.info.is_prelude ||
	   (t.info != list_info && t.info.name != "MutList") || len(t.args) != 1 {
		return false
	}
	item := t.args[0]
	return item.kind == .Named && item.info == option_info && types_equal(item.args[0], task.args[0])
}

// Scope.parallel starts with a literal None even when T itself is an
// option or aggregate. Construct it in the push entry's exact C layout.
lab_task_push :: proc(l: ^Lab_Lowering, e: ^Expr, inst: ^Instance) -> bool {
	res, ok := e.res.(Res_Call)
	if !ok || len(res.slots) != 1 || res.slots[0] == nil || len(inst.params) != 2 ||
	   !lab_task_list(inst.params[0], l.private_owner) || !types_equal(inst.params[1], inst.params[0].args[0]) {
		return false
	}
	none, unit := res.slots[0].res.(Res_Unit)
	if !unit || none.info != option_info || none.index != 1 do return false
	xs, found := lab_expr(l, res.receiver)
	if !found do return false
	call := Lab_Call{instance = aprintf("fn_task_empty_%s", inst.name), result = .I64,
	                 params = slice.clone([]Lab_Kind{.Obj}), args = slice.clone([]int{xs}),
	                 takes = slice.clone([]bool{!param_borrowed(inst.f, 0)}),
	                 records = slice.clone([]string{"", lab_record_key(inst.params[0])})}
	entry := inst.lent_name != "" ? inst.lent_name : inst.name
	lab_list_call(l, {op = .PushNone, key = entry, at = lab_option_c_type(inst.params[1]), item = inst.params[1]}, call, int(e.pos.line))
	lab_end_expr(l)
	return true
}

// The scheduler must finish the wait (and its unwind guard) before any
// read of the worker's slot. A second wait gets a fresh owner of the same
// answer. Keep the original caller across suspension for the empty case.
lab_task_wait :: proc(l: ^Lab_Lowering, inst: ^Instance) -> bool {
	stmts := inst.f.decl.body.stmts
	if !l.gen.tasks || !about_caller(inst.f) || len(stmts) != 3 || !types_equal(inst.ret, l.private_owner.args[0]) do return false
	wait, first := stmts[0].v.(Expr_Stmt)
	loop, second := stmts[1].v.(For_Stmt)
	fail, last := stmts[2].v.(Expr_Stmt)
	if !first || !second || !last || loop.iterable == nil do return false
	run, called := wait.expr.res.(Res_Call)
	view, read := loop.iterable.res.(Res_Call)
	panic, missed := fail.expr.res.(Res_Call)
	list := lab_body_type(l, loop.iterable)
	if !called || run.f.name != "$parallelWait" || !read || view.f.name != "$as" || len(view.slots) != 1 ||
	   !lab_task_list(list, l.private_owner) || list.info != list_info || !missed || panic.f.name != "panicAtCaller" ||
	   len(panic.slots) != 1 || !lab_erased(lab_body_type(l, view.slots[0])) {
		return false
	}
	op, ok := lab_call(l, wait.expr, false)
	if !ok do return false
	lab_invoke(l, op)
	lab_end_expr(l)
	slot, found := lab_expr(l, view.slots[0])
	if !found do return false
	message, valid := lab_expr(l, panic.slots[0])
	if !valid do return false
	name := aprintf("fn_task_result_%s", lab_record_key(list))
	call := Lab_Call{instance = name, result = l.fn.result, params = slice.clone([]Lab_Kind{.Obj, .I64, .Str}),
	                 takes = make([]bool, 3), args = slice.clone([]int{slot, l.caller, message}),
	                 records = slice.clone([]string{"", lab_record_key(lab_body_type(l, view.slots[0])), "", ""})}
	if call.result == .Obj do call.records[0] = lab_record_key(inst.ret)
	l.caller_calls[name] = true
	id := lab_shape_call(l, {.TaskResult, list, 0, 0, "", nil}, call, int(loop.iterable.pos.line))
	if call.result == .Optional do return lab_return_pair(l, lab_option_pair(l, id))
	lab_finish(l, lab_reference(call.result) ? id : -1)
	lab_add(l, {op = .Return, a = id})
	return true
}

lab_atom_body :: proc(inst: ^Instance) -> ^Type {
	if inst == nil || inst.f == nil || len(inst.params) == 0 do return nil
	f := inst.f
	if f.library != "prelude" || f.owner == nil || !f.owner.is_prelude || f.owner.name != "Atom" do return nil
	if lab_atom_write(inst) do return inst.params[0]
	if f.name == "$changed" && f.has_self && len(inst.params) == 5 && lab_atom(inst.params[0]) &&
	   types_equal(inst.params[1], inst.params[0].args[0]) && types_equal(inst.params[2], inst.params[1]) {
		return inst.params[0]
	}
	if len(inst.params) != 1 do return nil
	if f.name == "new" && !f.has_self && lab_atom(inst.ret) && types_equal(inst.params[0], inst.ret.args[0]) do return inst.ret
	if f.name == "leaf" && !f.has_self && lab_atom(inst.ret) && types_equal(inst.params[0], inst.ret.args[0]) do return inst.ret
	if f.name == "get" && f.has_self && lab_atom(inst.params[0]) && types_equal(inst.ret, inst.params[0].args[0]) do return inst.params[0]
	return nil
}

lab_atom_cell :: proc(t, atom: ^Type) -> bool {
	return atom != nil && len(atom.args) == 1 && t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "$AtomCell" &&
	       len(t.args) == 1 && types_equal(t.args[0], atom.args[0])
}

lab_erased :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.is_prelude && t.info.name == "$Erased"
}

lab_local_frame_body :: proc(body: ^Instance) -> bool {
	if body == nil || !body.f.has_self || body.f.library != "prelude" || body.f.owner == nil do return false
	f := body.f
	return f.owner.name == "TaskLocal" && (f.name == "get" || f.name == "holding" || f.name == "enter") ||
	       f.owner.name == "Restore" && f.name == "done"
}

// A frame's key and value are both counted. Only the checked prelude
// casts the value back to $Holding<T>, after comparing the key by identity.
lab_local_import :: proc(body, inst: ^Instance) -> bool {
	p := inst.params
	switch inst.f.name {
	case "$locals": return len(p) == 0 && lab_ref_option(inst.ret) && lab_erased(inst.ret.args[0])
	case "$setLocals": return len(p) == 1 && lab_ref_option(p[0]) && lab_erased(p[0].args[0]) && inst.ret.kind == .Void
	case "$same": return len(p) == 2 && lab_erased(p[0]) && lab_erased(p[1]) && types_equal(inst.ret, t_bool)
	case "$as":
		if len(p) != 1 || body.f.owner.name != "TaskLocal" do return false
		t := p[0]
		if lab_erased(t) {
			if body.f.name != "get" do return false
			t = inst.ret
		} else if !lab_erased(inst.ret) do return false
		if t.kind != .Named || !t.info.is_prelude do return false
		return t.info.name == "$LocalFrame" || types_equal(t, body.params[0]) ||
		       t.info.name == "$Holding" && len(t.args) == 1 && types_equal(t.args[0], body.params[0].args[0])
	}
	return false
}

// Use the concrete consuming imports, including their shared-only locks.
// A mutable field projection retains the snapshot before $atomReadDone.
lab_private_builtin :: proc(body, inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" || f.owner != nil || f.decl.body != nil do return false
	if lab_local_frame_body(body) do return lab_local_import(body, inst)
	if lab_parallel_map(body) {
		if f.name == "$parallelFor" do return len(inst.params) == 3 && inst.ret.kind == .Void
		if f.name != "$as" || len(inst.params) != 1 do return false
		// The input and the single-writer slots are erased separately.
		// The slots are cast back in the host after the join, and both in
		// the closure each core runs.
		from := inst.params[0]
		if lab_erased(from) do return lab_task_list(inst.ret, body.ret) || types_equal(inst.ret, body.params[0])
		return lab_erased(inst.ret) && (types_equal(from, body.params[0]) || lab_task_list(from, body.ret) && from.info == list_info)
	}
	if len(inst.params) != 1 do return false
	if f.name == "$as" && body != nil && body.f.library == "log" && !param_borrowed(f, 0) {
		from, to := inst.params[0], inst.ret
		if lab_log_held(to) && lab_closure_type(from) do return len(from.params) == 0 && from.ret.kind == .Void
		config := lab_log_held(from) ? to : from
		return (lab_log_held(from) || lab_log_held(to)) && lab_heap_record(config) &&
		       config.info.pkg == body.f.pkg && config.info.name == "Config"
	}
	if f.name == "$as" && body != nil && lab_scope_checked(body.f) && body.f.name == "parallel" {
		from, to := inst.params[0], inst.ret
		return lab_task_list(from, body.ret) && lab_erased(to) || lab_erased(from) && lab_task_list(to, body.ret)
	}
	if body == nil do return false
	owner := lab_private_owner(body)
	shards := lab_shared_map(owner)
	if !shards && !lab_atom(owner) && !lab_counter(owner) do return false
	arg := inst.params[0]
	switch f.name {
	case "$atomMakeLeaf":
		return lab_atom(owner) && lab_erased(arg) && inst.ret.kind == .Void
	case "$as":
		cell, erased := inst.ret, arg
		if body.f.name == "new" || body.f.name == "empty" do cell, erased = arg, inst.ret
		if !lab_erased(erased) do return false
		if !shards do return lab_atom_cell(cell, owner)
		if !lab_shard_cell(cell) do return false
		table := cell.args[0]
		return types_equal(table.args[0], owner.args[0]) && types_equal(table.args[1], owner.args[1])
	case "$atomRead", "$atomReadDone":
		return lab_erased(arg) && inst.ret.kind == .Void
	case "$atomWriteBegin", "$atomWriteEnd":
		return (shards || lab_atom_write(body)) && lab_erased(arg) && inst.ret.kind == .Void
	}
	return false
}

// Outside the prelude, keep setting sl_where at the caller even when the
// body is lowered. Both the writer lock and $holdStill can read it.
lab_atom_write :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" || !f.has_self || f.owner == nil || !f.owner.is_prelude || f.owner.name != "Atom" ||
	   len(inst.params) != 2 || !lab_atom(inst.params[0]) {
		return false
	}
	switch f.name {
	case "set": return types_equal(inst.params[1], inst.params[0].args[0]) && inst.ret.kind == .Void
	case "update": return lab_callback(inst.params[1]) && inst.ret.kind == .Void
	case "modify":
		return lab_callback(inst.params[1]) &&
		       (lab_instance_type(inst.ret) || lab_double_type(inst.ret) || lab_f32_type(inst.ret) || ir_only_build && lab_decimal_type(inst.ret) ||
		        lab_number_type(inst.ret) || lab_char_type(inst.ret) || lab_unit_param(inst.ret) ||
		        lab_option_type(inst.ret) || lab_ref_option(inst.ret))
	}
	return false
}

// Inline cell values don't have the one-word ABI of an ordinary field
// exchange. The store consumes a nullable reference or borrows a held
// Result, and drops the old inline value only after installing the new one.
lab_atom_store :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base: ^Type, index: int) -> bool {
	t := base.args[0]
	if v.op != .Set || !types_equal(t, lab_body_type(l, v.value)) do return false
	owner, ok := lab_expr(l, target.base)
	if !ok do return false
	key := lab_record_key(base)
	pair := lab_option_type(t)
	n := pair ? 3 : 2
	call := Lab_Call{instance = aprintf("fn_atom_store_%s", key), result = .I64, params = make([]Lab_Kind, n),
	                 takes = make([]bool, n), records = make([]string, n+1), args = make([]int, n)}
	call.params[0], call.records[1], call.args[0] = .Obj, key, owner
	if pair {
		opt, valid := lab_option(l, v.value)
		if !valid do return false
		call.params[1], call.args[1] = .I64, opt.value
		call.params[2], call.args[2] = .Bool, opt.present
	} else if lab_float_type(t) {
		call.params[1] = .I64
		call.args[1], ok = lab_float_value(l, v.value)
	} else if l.gen.ir_only != nil && lab_word_number(t) {
		call.params[1] = .I64
		call.args[1], ok = lab_update_value(l, v, t)
	} else {
		if !lab_ref_option(t) && !lab_result_option(t) && !lab_set_option(t) && !(l.gen.ir_only != nil && (lab_decimal_type(t) || lab_result_type(t))) {return false}
		call.params[1], call.records[2], call.takes[1] = .Obj, lab_record_key(t), lab_ref_option(t)
		call.args[1], ok = lab_expr(l, v.value)
	}
	if !ok do return false
	lab_shape_call(l, {.AtomStore, base, index, 0, "", nil}, call, int(v.target.pos.line))
	lab_end_expr(l)
	return true
}

// The writer lock is acquired conditionally. Register the matching defer
// only after WriteBegin's guard; a rejected nested write owns no lock.
lab_atom_unlock :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	block := e.v.(Block_Expr).block
	if len(block.stmts) != 1 do return false
	stmt, ok := block.stmts[0].v.(Expr_Stmt)
	if !ok do return false
	branch, conditional := stmt.expr.v.(If_Expr)
	if !conditional || branch.cond == nil || branch.otherwise != nil || len(branch.then.stmts) != 1 do return false
	end, called := branch.then.stmts[0].v.(Expr_Stmt)
	if !called do return false
	res, call := end.expr.res.(Res_Call)
	if !call || res.f.library != "prelude" || res.f.name != "$atomWriteEnd" || len(res.slots) != 1 do return false
	// The shared flag and self.cell (or the selected shard) are immutable
	// across the callback. Their owners outlive this defer on every exit.
	flag, local := branch.cond.res.(Res_Local)
	if !local || flag.binding.is_var || !lab_erased(lab_body_type(l, res.slots[0])) do return false
	if lab_shared_map(l.private_owner) {
		shard, bound := res.slots[0].res.(Res_Local)
		if !bound || shard.binding.is_var || shard.binding.boxed do return false
	} else {
		field, projection := res.slots[0].v.(Field_Expr)
		if !projection || field.name != "cell" do return false
		base, self := field.base.res.(Res_Local)
		if !self || base.binding != gf.emitting.f.self_binding do return false
	}
	shared, valid := lab_expr(l, branch.cond)
	if !valid do return false
	cell, found := lab_expr(l, res.slots[0])
	if !found do return false
	key := lab_record_key(lab_body_type(l, res.slots[0]))
	site, line := len(l.fn.calls), int(end.expr.pos.line)
	append(&l.fn.calls, Lab_Call{instance = "fn_atom_unlock", symbol = "fn_atom_unlock", deferred = true,
	                             params = slice.clone([]Lab_Kind{.Bool, .Obj}), takes = make([]bool, 2),
	                             args = slice.clone([]int{shared, cell}), records = slice.clone([]string{"", "", key})})
	lab_add(l, {op = .Defer_Push, a = site, line = line})
	append(&l.defers, Lab_Op{op = .Defer_Call, a = site, line = line})
	return true
}

// Atom snapshots changes before $holdStill; SharedMap does so inside it.
// Only modify has a `var out = None` and a final `return out.expect(...)`.
// Pass the captures as loans: $holdStill calls its stack closure synchronously
// and the callback still calls the concrete $changed or $undoInside.
lab_atom_held :: proc(l: ^Lab_Lowering, deferred: ^Expr, rest: []^Stmt) -> bool {
	if l.early || !l.gen.tasks || !lab_atom_unlock(l, deferred) do return false
	method := gf.emitting.f.name
	modify := method == "modify"
	if lab_shared_map(l.private_owner) {
		if len(rest) != 1 || method != "update" && method != "change" do return false
	} else {
		if !modify && method != "update" || len(rest) != (modify ? 4 : 2) do return false
		seen, binding := rest[0].v.(Let_Stmt)
		if !binding || seen.is_var || seen.otherwise != nil || c.bindings[rest[0]] == nil do return false
		id, valid := lab_expr(l, seen.value)
		if !valid || l.fn.code[id].kind != .I64 do return false
		l.locals[c.bindings[rest[0]]] = id
		lab_end_expr(l)
	}
	stmt, ok := rest[modify ? 2 : len(rest)-1].v.(Expr_Stmt)
	if !ok do return false
	res, called := stmt.expr.res.(Res_Call)
	if !called || res.f.library != "prelude" || res.f.name != "$holdStill" || len(res.slots) != 1 do return false
	arg := res.slots[0]
	lambda, literal := arg.res.(Res_Lambda)
	env, made := gf.fc.lab_lambdas[arg]
	if !literal || !made || len(lambda.captures) > LAB_MAX_ENTRY do return false
	n := len(lambda.captures)
	name := aprintf("fn_atom_hold_%s", gf.fc.name)
	out: ^Binding
	if modify {
		init, declared := rest[1].v.(Let_Stmt)
		out = c.bindings[rest[1]]
		if !declared || !init.is_var || init.otherwise != nil || out == nil || !out.boxed || n == 0 || lambda.captures[n-1] != out do return false
		none, empty := init.value.res.(Res_Unit)
		if !empty || none.info != option_info || none.index != 1 do return false
		n -= 1
	}
	call := Lab_Call{instance = name, symbol = name, result = .I64, params = make([]Lab_Kind, n), takes = make([]bool, n),
	                 args = make([]int, n), records = make([]string, n + 1)}
	for b, i in lambda.captures[:n] {
		value, found := l.locals[b]
		if !found || b.is_var || b.boxed do return false
		t := lab_binding_type(l, b)
		kind := lab_kind(t, l.private_owner)
		if kind == .Void || l.fn.code[value].kind != kind do return false
		call.params[i], call.args[i] = kind, value
		if kind == .Obj do call.records[i+1] = lab_record_key(t)
	}
	if modify {
		t := lab_binding_type(l, out)
		env.atom_option = t
		if lab_ref_option(t) {
			call.result, call.records[0] = .Obj, lab_record_key(t)
		} else if lab_option_type(t) {
			call.result = .Optional
		} else if lab_float_option(t) {
			call.result, call.records[0] = .Obj, lab_record_key(t)
		} else do return false
	}
	l.closures[name] = env
	append(&l.fn.calls, call)
	result := lab_invoke(l, {op = .Call, kind = call.result == .Optional ? .I64 : call.result,
	                         a = len(l.fn.calls)-1, line = int(stmt.expr.pos.line)})
	if !modify do return lab_return(l, nil)
	if call.result == .Optional {
		l.options[out] = lab_option_pair(l, result)
	} else {
		slot := lab_join_slot(l, .Obj)
		lab_take(l, result)
		lab_join_store(l, slot, result, .Obj)
		append(&l.owned, slot)
		l.locals[out] = slot
	}
	l.held_out = out
	ret, returns := rest[3].v.(Return_Stmt)
	return returns && lab_return(l, ret.value)
}

lab_atom_hold_bridge :: proc(out: ^strings.Builder, env: Lab_Closure, call: Lab_Call) {
	sbprintf(out, "%s e = {{.c.h = {{.rc = 1, .flags = SL_IMMORTAL}}, .c.fn = (void *)%s}}; ", env.env, env.entry)
	for _, i in call.params do sbprintf(out, "e.sl_c%d = sl_a%d; ", i, i)
	if call.result != .I64 {
		// Only this non-escaping closure can see the box. Use its actual
		// layout and move the optional payload to the IR guard on return.
		n := len(call.params)
		sbprintf(out, "__typeof__(*e.sl_c%d) out = {{.v.tag = 1}}; e.sl_c%d = &out; ", n, n)
	}
	strings.write_string(out, "sl_hold_still(&e.c); ")
	switch call.result {
	case .I64: strings.write_string(out, "return 0; }\n")
	case .Optional: strings.write_string(out, "return (LabOptional){out.v.tag, out.v.tag ? 0 : out.v.as.v_f_Some.sl_p0}; }\n")
	case .Obj:
		if lab_float_option(env.atom_option) {
			inner := lab_result_box(env.atom_option)
			sbprintf(out, "%s *r = sl_alloc(sizeof(*r), %s); r->v = out.v; ", inner.held, inner.rc ? inner.held_drop : "NULL")
			if inner.rc do sbprintf(out, "%s ", lab_box_retain(lab_box_ctype(env.atom_option), "r->v"))
			strings.write_string(out, "return r; }\n")
		} else do strings.write_string(out, "return out.v.tag ? NULL : out.v.as.v_f_Some.sl_p0; }\n")
	case .Void, .Bool, .Str, .Slot, .Str_Slot, .Obj_Slot, .F64, .Stack, .Pair_F64, .Sret, .F64_I64, .F64_F64:
	}
}

// Cancel.run's captured output is fresh and never escapes $cancelRun.
// Own its outer option before calling the runtime, which may suspend, skip
// work entirely, or return with an outer cancellation/panic still pending.
lab_cancel_run :: proc(l: ^Lab_Lowering, inst: ^Instance) -> bool {
	if l.gen.ir_only != nil do l.gen.needs_tasks = true
	stmts := inst.f.decl.body.stmts
	if !l.gen.tasks || len(stmts) < 3 || len(inst.params) != 2 do return false
	init, declared := stmts[0].v.(Let_Stmt)
	run, bound := stmts[1].v.(Let_Stmt)
	out, why := c.bindings[stmts[0]], c.bindings[stmts[1]]
	if !declared || !init.is_var || init.otherwise != nil || out == nil || !out.boxed ||
	   !bound || run.is_var || run.otherwise != nil || why == nil || why.boxed {
		return false
	}
	t := lab_binding_type(l, out)
	none, empty := init.value.res.(Res_Unit)
	if !empty || none.info != option_info || none.index != 1 || !lab_result_option(t) ||
	   !lab_same_result(t, lab_body_type(l, init.value)) {
		return false
	}
	res, call := run.value.res.(Res_Call)
	if !call || res.f.library != "prelude" || res.f.name != "$cancelRun" || len(res.slots) != 2 do return false
	state, closure := res.slots[0], res.slots[1]
	if state == nil || closure == nil do return false
	lambda, literal := closure.res.(Res_Lambda)
	env, made := gf.fc.lab_lambdas[closure]
	work := inst.f.bindings[0]
	if l.gen.ir_only != nil {
		fn := inst.params[1]
		if !lab_ir_signature(l.gen, fn) || len(fn.params) != 0 || !types_equal(fn.ret, t.args[0]) ||
		   !lab_ir_require(l.gen, t) {return false}
		env.entry, made = aprintf("lab_cancel_work_%s", gf.fc.name), true
	}
	if !literal || !made || len(lambda.captures) != 2 || lambda.captures[0] != out || lambda.captures[1] != work ||
	   !lab_erased(lab_body_type(l, state)) {
		return false
	}
	box, ok := lab_expr(l, init.value)
	if !ok do return false
	lab_take(l, box)
	append(&l.owned, box)
	l.cancel_out, l.locals[out] = out, box
	cancel, valid := lab_expr(l, state)
	if !valid do return false
	name := aprintf("fn_cancel_run_%s", gf.fc.name)
	env.options = slice.clone([]^Type{t})
	l.closures[name] = env
	keys := []string{"", lab_record_key(lab_body_type(l, state)), lab_record_key(inst.params[1]), lab_record_key(t)}
	l.locals[why] = lab_text_call(l, run.value, {
		instance = name, result = .I64, params = slice.clone([]Lab_Kind{.Obj, .Obj, .Obj}),
		takes = make([]bool, 3), args = slice.clone([]int{cancel, l.locals[work], box}), records = slice.clone(keys),
	})
	lab_end_expr(l)
	// The source-level test distinguishes timeout from explicit cancellation.
	rest := Block{stmts = stmts[2:]}
	return lab_block(l, &rest, false)
}

lab_cancel_bridge :: proc(out: ^strings.Builder, env: Lab_Closure) {
	ct := lab_result_box(env.options[0])
	sbprintf(out, "%s e = {{.c.h = {{.rc = 1, .flags = SL_IMMORTAL}}, .c.fn = (void *)%s, .sl_c1 = sl_a1}}; ", env.env, env.entry)
	// The captured var's box can include a cycle root. Use that exact
	// layout on the task stack and move its value back before the IR guard.
	sbprintf(out, "%s *dst = sl_a2; __typeof__(*e.sl_c0) box = {{.v = dst->v}}; e.sl_c0 = &box; ", ct.held)
	strings.write_string(out, "int64_t why = sl_cancel_run(sl_a0, &e.c); dst->v = box.v; return why; }\n")
}

lab_channel :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "Channel" || len(t.args) != 1 do return false
	item := prune(t.args[0])
	if item.kind == .Void || item.kind == .Var && item.literal == .Int do return true
	return lab_instance_value(item) || lab_result_type(item) || lab_closure_type(item) ||
	       lab_aggregate_arg(item) || lab_json_box(item) || lab_number_type(item) ||
	       lab_float_word(item) || lab_char_type(item)
}

// The prelude tests sharing and marks the captured item before handing it
// to the consuming builtin. A failed share must name the public call site.
lab_channel_send :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" || !f.has_self || len(inst.params) != 2 || !lab_channel(inst.params[0]) do return false
	return f.name == "send" || f.name == "sendIfOpen" || f.name == "trySend"
}

lab_bounded :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	t := prune(lab_body_type(l, e))
	if l.early || !l.gen.tasks || res.f.library != "prelude" || res.f.owner != t.info ||
	   len(res.slots) != 1 || res.slots[0] == nil || lab_kind(res.slots[0].type) != .I64 {
		return 0, false
	}
	capacity := lab_expr(l, res.slots[0]) or_return
	name := aprintf("fn_channel_new_%s_%d", gf.fc.name, len(l.fn.calls))
	call := Lab_Call{instance = name, result = .Obj, args = slice.clone([]int{capacity}),
	                 params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
	                 records = slice.clone([]string{lab_record_key(t), ""})}
	return lab_shape_call(l, {.Channel, t, 0, 0, "", nil}, call, int(e.pos.line)), true
}

// Keep one owner of the scope until its cleanup runs, even if a handle
// escapes. Normal fallthrough waits first; sl_scope_end is idempotent
// for an already joined scope.
lab_scope :: proc(l: ^Lab_Lowering, b: ^Binding, v: Scope_Stmt, loop: ^Lab_Loop) -> (falls, success: bool) {
	if l.gen.ir_only != nil do l.gen.needs_tasks = true
	if l.early || !l.gen.tasks || b == nil || b.boxed || v.body == nil do return false, false
	owned, pending := len(l.owned), len(l.defers)
	defer resize(&l.owned, owned)
	defer resize(&l.defers, pending)
	key := lab_record_key(b.type)
	line := int(v.name_pos.line)
	make_scope := Lab_Call{instance = "fn_scope_new", symbol = "fn_scope_new", result = .Obj, records = slice.clone([]string{key})}
	append(&l.fn.calls, make_scope)
	scope := lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls)-1, line = line})
	lab_take(l, scope)
	append(&l.owned, scope)
	l.locals[b] = scope
	end := Lab_Call{instance = "fn_scope_cancel", symbol = "fn_scope_cancel", deferred = true,
	                params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                args = slice.clone([]int{scope}), records = slice.clone([]string{"", key})}
	fixture := lab_fixture_scope(l, v)
	if fixture {
		// The one a fixture provides from, whose tasks have a while to end in once the test is over, as stock's C has it
		// (sl_scope_end_within): see sl_lab_fixture_scope_end.
		name := lab_literal(l, gf.emitting.f.name)
		end.instance, end.symbol = "fn_fixture_scope_cancel", "fn_fixture_scope_cancel"
		end.params, end.takes = slice.clone([]Lab_Kind{.Obj, .Str}), make([]bool, 2)
		end.args, end.records = slice.clone([]int{scope, name}), slice.clone([]string{"", key, ""})
	}
	append(&l.fn.calls, end)
	site := len(l.fn.calls)-1
	lab_add(l, {op = .Defer_Push, a = site, line = line})
	append(&l.defers, Lab_Op{op = .Defer_Call, a = site, line = line})
	joins := lab_sequence(l, v.body, loop, false) or_return
	if !joins do return false, true
	end.instance, end.symbol, end.deferred, end.result = "fn_scope_wait", "fn_scope_wait", false, .I64
	if fixture do end.instance, end.symbol = "fn_fixture_scope_end", "fn_fixture_scope_end"
	end.params, end.takes, end.args, end.records = slice.clone(end.params), slice.clone(end.takes), slice.clone(end.args), slice.clone(end.records)
	append(&l.fn.calls, end)
	lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls)-1, line = line})
	lab_leave(l, owned, pending)
	return true, true
}

// Whether this `scope` is the one a fixture provides from, its last statement ending in `provide`, as stock's `Scope_Stmt` decides.
lab_fixture_scope :: proc(l: ^Lab_Lowering, v: Scope_Stmt) -> bool {
	if !gf.fc.in_fixture || gf.emitting == nil || l.gen.ir_only == nil || v.body == nil || len(v.body.stmts) == 0 do return false
	body := gf.emitting.f.decl.body
	if body == nil || len(body.stmts) == 0 do return false
	last, is_scope := body.stmts[len(body.stmts) - 1].v.(Scope_Stmt)
	if !is_scope || last.body != v.body do return false
	ret, is_return := v.body.stmts[len(v.body.stmts) - 1].v.(Return_Stmt)
	return is_return && ret.is_provide
}

// The ordinary entries consume their arguments, select the requested core
// and use the call site for both diagnostics and the watchdog.
lab_scope_checked :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && f.has_self && f.owner != nil && f.owner.is_prelude && f.owner.name == "Scope" &&
	       (f.name == "spawn" || f.name == "onEnd" || f.name == "parallel")
}

lab_task_bridge :: proc(out: ^strings.Builder, fn: Lab_Function, i: int) -> bool {
	name := fn.calls[i].instance
	switch {
	case name == "fn_atom_panic_held":
		strings.write_string(out, "sl_panic_held(sl_a0); return 0; }\n")
	case name == "fn_atom_unlock":
		strings.write_string(out, "SlDefer saved = sl_defer_begin(); if (sl_a0) sl_atom_write_end(sl_a1); sl_defer_end(saved); }\n")
	case strings.has_prefix(name, "fn_channel_new_"):
		lab_set_location(out, fn, i)
		return false // The channel layout supplies the item drop function.
	case name == "fn_scope_new":
		strings.write_string(out, "return sl_scope_new(); }\n")
	case name == "fn_scope_wait":
		strings.write_string(out, "sl_scope_end(sl_a0, false); return 0; }\n")
	case name == "fn_scope_cancel":
		// A scope exit, unlike a user defer, sees the pending unwind.
		strings.write_string(out, "sl_scope_end(sl_a0, true); }\n")
	case: return false
	}
	return true
}
