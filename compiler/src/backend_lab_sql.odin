package sloppy

import "core:slice"
import "core:strings"

// generate_database wraps the engine's Db in the schema's opaque type.
// canon_in erases that distinction, including inside the returned Result.
lab_schema_constructor :: proc(f: ^Fn_Info) -> bool {
	if !f.decl.is_generated || f.has_self || f.owner == nil || f.owner.database == nil do return false
	if !lab_result_type(f.ret) || f.ret.args[0].info != f.owner do return false
	db := f.owner.database
	return is_sql_pkg(db.pkg) && (db.pkg.engine == "sqlite" && f.name == "open" ||
	                              db.pkg.engine == "postgres" && f.name == "connect")
}

lab_schema_handle :: proc(db, schema: ^Type) -> bool {
	db, schema := prune(db), prune(schema)
	return lab_db_handle(db) && lab_db_handle(schema) && schema.info.database == db.info
}

// A handler can receive a wider set of violations than a single statement
// can raise. Preserve the active member when passing or showing the set.
lab_sql_errors :: proc(t: ^Type) -> bool {
	t := prune(t)
	if c.sql_pkg == nil || t.kind != .Set do return false
	for member in type_members(t) {
		m := prune(member)
		if m.kind != .Named || m.info.pkg != c.sql_pkg do return false
		switch m.info.name {
		case "DbError", "UniqueViolation", "ForeignKeyViolation", "CheckViolation", "NotNullViolation":
		case: return false
		}
	}
	return lab_reply_set(t)
}

// The generated query's written_at is also the location for all its checks.
lab_sql_body :: proc(f: ^Fn_Info) -> bool {
	return f.decl.written_at != nil && f.pkg != nil && strings.has_prefix(f.name, "$sql_")
}

lab_sql_entry :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if !lab_sql_body(f) do return false
	if len(inst.from) == 0 do return true
	if f.state != .Done || f.check_moves do return false
	// write_set_variants' match type has already selected a checked arm.
	if sp := f.specialization; sp != nil do return len(sp.said) == 0 && sp.values == nil
	// Generated queries with a generic row, value or set parameter are
	// concrete at this instance and lower through ordinary substitution.
	return f.decl.body != nil && len(f.tparams) > 0
}

// The verification query has the same run/clear pair, but retains the
// locations of prelude_pg_constraints.slop rather than a query site.
lab_sql_constraints :: proc(f: ^Fn_Info) -> bool {
	return is_sql_pkg(f.pkg) && f.pkg.engine == "postgres" && f.name == "$pgConstraints"
}

// In strict mode discover even the calls folded into another entry (clear
// and affected). They must pass the same header checks as direct calls.
lab_sql_driver :: proc(l: ^Lab_Lowering, e: ^Expr, pkg: ^Package, op: string, arity: int) -> (res: Res_Call, ok: bool) {
	if e == nil do return
	res, ok = e.res.(Res_Call)
	if !ok do return
	f := res.f
	name := tprintf("%s%s", engine_c_prefix(pkg.engine), op)
	if f.pkg != pkg || f.name != name || !f.decl.is_extern || f.decl.is_blocking ||
	   f.decl.c_sig == nil || !f.decl.c_sig.checked || len(res.slots) != arity || res.receiver != nil {return res, false}
	if l.gen.ir_only != nil do return res, lab_ir_bundle_signature(l.gen, f)
	return res, l.gen.fc.lab_extern_names[e] == name
}

// SQLite's batched insert uses the driver's row-list entry point.
lab_sql_run_driver :: proc(l: ^Lab_Lowering, e: ^Expr, pkg: ^Package) -> (res: Res_Call, ok: bool) {
	res, ok = lab_sql_driver(l, e, pkg, "run", 6)
	if !ok do res, ok = lab_sql_driver(l, e, pkg, "run_rows", 6)
	return
}

// Match write_run up through `defer clear(rows)`. Only the driver's own
// clear of this exact binding can be replaced by releasing the row owner.
lab_sql_query :: proc(l: ^Lab_Lowering, inst: ^Instance) -> bool {
	f := inst.f
	body := f.decl.body.stmts
	if len(body) == 0 || len(inst.params) == 0 || !lab_db_handle(inst.params[0]) || !lab_result_type(inst.ret) do return false
	start := 0
	if f.has_self {
		// Lower `let db = self` as an ordinary binding. It may take
		// self's owner and release it on just the query's error edge.
		alias, let := body[0].v.(Let_Stmt)
		if !let || alias.is_var || alias.otherwise != nil do return false
		self, local := alias.value.res.(Res_Local)
		if !local || self.binding != f.self_binding do return false
		start = 1
	}
	if f.specialization != nil && !strings.has_suffix(f.name, "_some") && len(body) == start+1 {
		if ret, ok := body[start].v.(Return_Stmt); ok && ret.value != nil do return lab_block(l, f.decl.body, false)
	}
	// Lower the builder and the run in the same lexical scope. In
	// particular, both string lists are still owned on run's error edge.
	for s in body[start:] {
		rows, ok := s.v.(Let_Stmt)
		if !ok do continue
		run, called := rows.value.res.(Res_Call)
		if rows.otherwise == nil {
			// A stream returns an id, not DbRows. The reader installed by
			// $dbStream owns its cleanup, so there is no clear to replace.
			if !called || !lab_stream_type(inst.ret.args[0]) || !is_sql_pkg(run.f.pkg) || run.f.pkg.engine == "" do continue
			if _, stream := lab_sql_driver(l, rows.value, run.f.pkg, "stream", 7); !stream do continue
			l.sql_pkg = run.f.pkg
			return lab_block(l, f.decl.body, false)
		}
		if !called || !is_sql_pkg(run.f.pkg) || run.f.pkg.engine == "" do return false
		l.sql_pkg = run.f.pkg
		l.sql_run = s
		return lab_block(l, f.decl.body, false)
	}
	return false
}

lab_sql_run :: proc(l: ^Lab_Lowering, tail: []^Stmt) -> bool {
	inst := l.gen.emitting
	f := inst.f
	if len(tail) < 3 do return false
	rows, ok := tail[0].v.(Let_Stmt)
	if !ok || rows.otherwise == nil || let_pattern(rows) != nil || rows.is_var do return false
	pkg := l.sql_pkg
	run, called := lab_sql_run_driver(l, rows.value, pkg)
	if !called do return false
	cleanup, deferred := tail[1].v.(Defer_Stmt)
	if !deferred do return false
	clear_rows, clears := lab_sql_driver(l, cleanup.expr, pkg, "clear", 1)
	if !clears do return false
	binding := c.bindings[tail[0]]
	local, bound := clear_rows.slots[0].res.(Res_Local)
	if !bound || binding == nil || binding != local.binding || binding.boxed do return false
	rest := tail[2:]
	query := strings.trim_suffix(strings.trim_suffix(f.name, "_all"), "_some")
	if query not_in f.pkg.row_count_queries {
		return lab_sql_returning(l, pkg, binding, rows, run, rest)
	}
	// The affected count alone can be read and cleared inside run's
	// adapter without allocating an owner.
	if len(rest) < 1 || !types_equal(inst.ret.args[0], t_int) do return false
	ret, returned := rest[len(rest)-1].v.(Return_Stmt)
	if !returned || ret.value == nil || !lab_same_result(inst.ret, lab_body_type(l, ret.value)) do return false
	success, made := ret.value.res.(Res_Variant_Call)
	if !made || success.info != result_info || success.index != 0 || len(success.slots) != 1 do return false
	count, reads := lab_sql_driver(l, success.slots[0], pkg, "affected", 1)
	if !reads do return false
	arg, found := count.slots[0].res.(Res_Local)
	if !found || arg.binding != binding do return false
	tag, valid := lab_extern_call(l, rows.value, run, .Count)
	if !valid do return false
	opt := lab_option_pair(l, tag)
	lab_end_expr(l)
	pass := lab_add(l, {op = "when", a = opt.present})
	falls, handled := lab_sequence(l, rows.otherwise, nil, false)
	if !handled || falls do return false
	l.fn.code[pass].target = len(l.fn.code)
	if len(rest) > 1 {
		falls, handled = lab_sequence(l, &Block{stmts = rest[:len(rest)-1]}, nil, false)
		if !handled || !falls do return false
	}
	result := lab_result_part(l, ret.value, .Ok, opt.value)
	lab_finish(l, result)
	lab_add(l, {op = "return", a = result})
	return true
}

Lab_Sql_Op :: enum {None, Param, Deadline, Count, ErrorText, Run, Length, Cell, Open, Close, Control, NotifyCut, Stream,
                    RowsBegin, CellInt, CellFloat, CellBool, CellText, CellNull, RowsEnd, RowsDone, Quote, MaybeText}

// Only the SQL prelude creates or mutates the opaque stream. Use its
// generated record drop: the reader ends a live stream on last release.
lab_stream_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.pkg != nil && t.info.pkg == c.sql_pkg && t.info.name == "DbStream" &&
	       t.info.is_mutable && lab_heap_record(t)
}

lab_db_stream :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	return !l.early && l.gen.emitting.f.pkg == c.sql_pkg && lab_stream_type(t)
}

// $as changes the layout key, not the SlHandle or its drop. Use the
// discovered consuming builtin for the engine's own erasure only.
lab_sql_any :: proc(body, inst: ^Instance) -> bool {
	if body == nil || !is_sql_pkg(body.f.pkg) || body.f.pkg.engine == "" do return false
	if body.f.name != tprintf("%sAny", engine_helper_prefix(body.f.pkg.engine)) do return false
	f := inst.f
	return f.library == "prelude" && f.name == "$as" && f.owner == nil && len(inst.params) == 1 &&
	       lab_db_handle(inst.params[0]) && inst.params[0].info.pkg == body.f.pkg && inst.params[0].info.name == "Db" &&
	       lab_db_handle(inst.ret) && inst.ret.info.name == "$DbAny" && !param_borrowed(f, 0)
}

lab_defer_ready :: proc(arg: ^Expr) -> bool {
	if arg == nil do return true
	#partial switch v in arg.v {
	case Ident:
		local, bound := arg.res.(Res_Local)
		return !bound || !local.binding.is_var
	case String_Lit: return len(v.parts) == 0
	case Int_Lit, Bool_Lit: return true
	}
	return false
}

lab_defer_call :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: Lab_Op, success: bool) {
	block, ok := e.v.(Block_Expr)
	if !ok {
		// Simple calls need no separate entry. Avoid speculatively
		// emitting any argument here when it depends on an exit-time read.
		// Strict builds discover callees while lowering the cleanup itself,
		// including ordinary calls whose arguments happen to be ready now.
		if call, direct := e.res.(Res_Call); l.gen.ir_only == nil && direct && call.f.decl != nil {
			if call.f.decl.is_extern && is_sql_pkg(call.f.pkg) && call.f.pkg != c.sql_pkg && lab_db_op(l, e, call.f) == .RowsDone {
				ready := call.receiver == nil
				for arg in call.slots do if !lab_defer_ready(arg) do ready = false
				if !ready do return
				return lab_sql_defer_rows_done(l, e, call)
			}
			if !call.f.decl.is_extern && call.f.ret.kind != .Never || closes_handle(call.f) && lab_adapted_extern(call.f) {
				ready := lab_defer_ready(call.receiver)
				for arg in call.slots do if !lab_defer_ready(arg) do ready = false
				if ready do return lab_call(l, e, true)
			}
		}
		stmt := Stmt{pos = e.pos, v = Expr_Stmt{e}}
		return lab_cleanup(l, e, &Block{stmts = {&stmt}})
	}
	f := l.gen.emitting.f
	if l.gen.ir_only != nil || !is_sql_pkg(f.pkg) || f.pkg == c.sql_pkg do return lab_cleanup(l, e, block.block)
	// The driver captures the mutable predicate by reference and borrows
	// the handle. The checked body decides when to arm and disarm.
	if l.early || f.pkg.engine == "" ||
	   l.sql_finished != nil || len(block.block.stmts) != 1 {
		return
	}
	stmt, expr := block.block.stmts[0].v.(Expr_Stmt)
	if !expr do return
	branch, cond := stmt.expr.v.(If_Expr)
	if !cond || branch.otherwise != nil || branch.cond == nil || branch.let_name != "" ||
	   len(if_clauses(branch)) != 0 || len(branch.then.stmts) != 1 {
		return
	}
	predicate := branch.cond
	nested := -1
	if pair, binary := predicate.v.(Binary); binary {
		// With notify the mark is restored only for a failed savepoint.
		left, bound := pair.left.res.(Res_Local)
		if f.pkg.engine != "sqlite" || pair.op != .And || !bound || left.binding.is_var || !types_equal(left.binding.type, t_bool) do return
		nested = lab_expr(l, pair.left) or_return
		predicate = pair.right
	}
	neg, unary := predicate.v.(Unary)
	if !unary || neg.op != .Not do return
	flag, local := neg.value.res.(Res_Local)
	if !local || !flag.binding.is_var || flag.binding.boxed || !types_equal(flag.binding.type, t_bool) do return
	undo, single := branch.then.stmts[0].v.(Expr_Stmt)
	if !single do return
	id := lab_sql_flag(l, neg.value, flag.binding) or_return
	if nested >= 0 do return lab_sqlite_cut(l, undo.expr, nested, id)
	inst := l.gen.fc.lab_calls[undo.expr]
	if inst == nil || inst.f.pkg != f.pkg || inst.f.name != tprintf("%sUndo", engine_helper_prefix(f.pkg.engine)) || len(inst.params) != 2 ||
	   !lab_db_handle(inst.params[0]) || !types_equal(inst.params[1], t_bool) || !param_borrowed(inst.f, 0) {
		return
	}
	op := lab_call(l, undo.expr, true) or_return
	call := &l.fn.calls[op.a]
	call.instance = aprintf("fn_sql_undo_%s", call.symbol)
	call.symbol = call.instance
	call.params = slice.clone([]string{"obj", "bool", "obj"})
	call.takes = make([]bool, 3)
	call.records = slice.clone([]string{"", call.records[1], "", lab_defer_key()})
	call.args = slice.clone([]int{call.args[0], call.args[1], id})
	return op, true
}

lab_sql_flag :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: int, success: bool) {
	value := lab_expr(l, e) or_return
	id := lab_text_call(l, e, {instance = "fn_sql_flag", result = "obj", params = slice.clone([]string{"bool"}),
	                           records = slice.clone([]string{lab_defer_key(), ""}), takes = make([]bool, 1), args = slice.clone([]int{value})})
	lab_take(l, id)
	append(&l.owned, id)
	// After capture this variable is only assigned or read by the defer.
	// Reject any ordinary reads instead of using a stale slot.
	delete_key(&l.locals, b)
	l.sql_finished, l.sql_flag = b, id
	return id, true
}

lab_sql_defer_rows_done :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: Lab_Op, success: bool) {
	if len(res.slots) != 1 || res.slots[0] == nil || res.receiver != nil do return
	f := res.f
	name, reached := l.gen.fc.lab_extern_names[e]
	if !reached do return
	arg := res.slots[0]
	t := prune(f.params[0].type)
	local, bound := arg.res.(Res_Local)
	if !bound || local.binding.is_var || local.binding.boxed || !types_equal(t, lab_body_type(l, arg)) do return
	id, found := l.locals[local.binding]
	if !found || l.fn.code[id].kind != "obj" do return
	at := l.gen.written_at != nil ? l.gen.written_at^ : e.pos
	key := aprintf("fn_extern_%s_%d", l.gen.fc.name, len(l.fn.calls))
	l.externs[key] = {f = f, name = name, location = source_location(l.gen.file, at), sql = .RowsDone, pos = at, deferred = true}
	call := Lab_Call{instance = key, symbol = key, deferred = true,
	                 params = slice.clone([]string{"obj"}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", lab_record_key(t)}), args = slice.clone([]int{id})}
	append(&l.fn.calls, call)
	return {op = "defer_call", a = len(l.fn.calls) - 1, line = int(e.pos.line)}, true
}

lab_sqlite_cut :: proc(l: ^Lab_Lowering, e: ^Expr, nested, flag: int) -> (result: Lab_Op, success: bool) {
	res := lab_sql_driver(l, e, l.gen.emitting.f.pkg, "notify_cut", 2) or_return
	db := lab_body_type(l, res.slots[0])
	if res.f.ret.kind != .Void || !lab_db_handle(db) || db.info.pkg != res.f.pkg || db.info.name != "Db" ||
	   !types_equal(lab_body_type(l, res.slots[1]), t_int) {
		return
	}
	for arg in res.slots {
		local, ok := arg.res.(Res_Local)
		if !ok || local.binding.is_var || local.binding.boxed do return
	}
	handle := lab_expr(l, res.slots[0]) or_return
	mark := lab_expr(l, res.slots[1]) or_return
	name := aprintf("fn_sql_cut_%s_%d", l.gen.fc.name, len(l.fn.calls))
	l.externs[name] = {f = res.f, name = res.f.name, location = source_location(l.gen.file, e.pos), sql = .NotifyCut}
	append(&l.fn.calls, Lab_Call{instance = name, symbol = name, deferred = true,
	                            params = slice.clone([]string{"obj", "i64", "bool", "obj"}), takes = make([]bool, 4),
	                            args = slice.clone([]int{handle, mark, nested, flag}),
	                            records = slice.clone([]string{"", lab_record_key(db), "", "", lab_defer_key()})})
	return {op = "defer_call", a = len(l.fn.calls)-1, line = int(e.pos.line)}, true
}

lab_sqlite_set_flag :: proc(l: ^Lab_Lowering, v: Assign_Stmt) -> bool {
	if v.op != .Set || !types_equal(lab_body_type(l, v.value), t_bool) do return false
	value, ok := lab_expr(l, v.value)
	if !ok do return false
	lab_text_call(l, v.value, {instance = "fn_sql_flag_set", result = "i64", params = slice.clone([]string{"obj", "bool"}),
	                           records = slice.clone([]string{"", lab_defer_key(), ""}), takes = make([]bool, 2),
	                           args = slice.clone([]int{l.sql_flag, value})})
	lab_end_expr(l)
	return true
}

lab_sqlite_bridge :: proc(out: ^strings.Builder, call: Lab_Call, site: Lab_Extern, tasks: bool) -> bool {
	switch {
	case call.instance == "fn_pool_watch":
		strings.write_string(out, "return sl_alloc(sizeof(LabPoolWatch), lab_pool_watch_drop); }\n")
	case call.instance == "fn_pool_watch_set":
		strings.write_string(out, "LabPoolWatch *p = sl_a0; void *old = p->db; p->db = sl_a1; sl_release(old); return 0; }\n")
	case call.instance == "fn_pool_watch_get":
		strings.write_string(out, "void *db = ((LabPoolWatch *)sl_a0)->db; sl_retain(db); return db; }\n")
	case call.instance == "fn_sql_flag":
		strings.write_string(out, "LabDeferFlag *p = sl_alloc(sizeof(*p), NULL); p->value = sl_a0; return p; }\n")
	case call.instance == "fn_sql_flag_set":
		strings.write_string(out, "((LabDeferFlag *)sl_a0)->value = sl_a1; return 0; }\n")
	case call.instance == "fn_sql_flag_get":
		strings.write_string(out, "return ((LabDeferFlag *)sl_a0)->value; }\n")
	case call.instance == "fn_defer_ref":
		strings.write_string(out, "LabDeferRef *p = sl_alloc(sizeof(*p), lab_defer_ref_drop); p->value = sl_a0; return p; }\n")
	case call.instance == "fn_defer_ref_set":
		strings.write_string(out, "LabDeferRef *p = sl_a0; void *old = p->value; p->value = sl_a1; sl_release(old); return 0; }\n")
	case call.instance == "fn_defer_ref_get":
		strings.write_string(out, "void *v = ((LabDeferRef *)sl_a0)->value; sl_retain(v); return v; }\n")
	case call.instance == "fn_defer_i64":
		strings.write_string(out, "LabDeferInt *p = sl_alloc(sizeof(*p), NULL); p->value = sl_a0; return p; }\n")
	case call.instance == "fn_defer_i64_set":
		strings.write_string(out, "((LabDeferInt *)sl_a0)->value = sl_a1; return 0; }\n")
	case call.instance == "fn_defer_i64_get":
		strings.write_string(out, "return ((LabDeferInt *)sl_a0)->value; }\n")
	case call.instance == "fn_option_recast":
		strings.write_string(out, "return sl_a0; }\n")
	case call.deferred && (site.sql == .NotifyCut || site.sql == .RowsDone || strings.has_prefix(call.instance, "fn_sql_undo_")):
		// Shield the action even on the cold edge. The handle is read at
		// execution, never at registration: work can close an alias.
		if tasks do strings.write_string(out, "SlDefer saved = sl_defer_begin(); ")
		if site.sql == .NotifyCut {
			strings.write_string(out, "if (sl_a2 && !((LabDeferFlag *)sl_a3)->value) { SlHandle *h = sl_a0; ")
			sbprintf(out, "if (!h->handle) sl_panic(%s, \"this `Db` was used after `close` closed it\"); else %s(h->handle, sl_a1); }} ", site.location, site.name)
		} else if site.sql == .RowsDone {
			strings.write_string(out, "SlHandle *h = sl_a0; ")
			sbprintf(out, "if (!h->handle) sl_panic(%s, \"this `Db` was used after `close` closed it\"); else %s(h->handle); ", site.location, site.name)
		} else {
			sbprintf(out, "if (!((LabDeferFlag *)sl_a2)->value) %s(sl_a0, sl_a1); ", strings.trim_prefix(call.instance, "fn_sql_undo_"))
		}
		if tasks do strings.write_string(out, "sl_defer_end(saved); ")
		strings.write_string(out, "}\n")
	case: return false
	}
	return true
}

// Only the driver's checked declarations reached from its own bodies.
// Abandon detaches inherited state after fork. Unlike close it leaves
// the wrapper's pointer intact for the driver's eventual drop.
lab_db_op :: proc(l: ^Lab_Lowering, e: ^Expr, f: ^Fn_Info) -> Lab_Sql_Op {
	pkg := f.pkg
	if !is_sql_pkg(pkg) || pkg != l.gen.emitting.f.pkg && pkg != l.sql_pkg &&
	   (l.gen.emitting.f.pkg == nil || pkg.engine == "" || l.gen.emitting.f.pkg.engine != pkg.engine) {
		return .None
	}
	if pkg == c.sql_pkg {
		if len(f.params) == 0 || l.gen.fc.lab_extern_names[e] != f.name do return .None
		db := prune(f.params[0].type)
		if !lab_db_handle(db) || db.info.pkg != pkg || db.info.name != "$DbAny" do return .None
		switch f.name {
		case "sl_db_stream_reader":
			if len(f.params) == 2 && lab_db_handle(f.ret) && f.ret.info.pkg == pkg && f.ret.info.name == "$DbStreamReader" do return .Stream
		case "sl_db_stream_value":
			if len(f.params) == 3 && lab_ref_option(f.ret) && types_equal(f.ret.args[0], t_string) do return .Stream
		case "sl_db_error_state", "sl_db_error_message":
			if types_equal(f.ret, t_string) do return .ErrorText
		case "sl_db_close":
			if f == db.info.drops && f.ret.kind == .Void do return .Close
		case "sl_db_abandon", "sl_db_rollback", "sl_db_finish", "sl_db_stream_close":
			if f.ret.kind == .Void do return .Control
		}
		return .None
	}
	if pkg.engine != "sqlite" && pkg.engine != "postgres" do return .None
	op := strings.trim_prefix(f.name, engine_c_prefix(pkg.engine))
	switch op {
	case "open_error", "connect_state", "connect_error", "error_state", "error_message":
		arity := op == "error_state" || op == "error_message" ? 1 : 0
		if _, ok := lab_sql_driver(l, e, pkg, op, arity); ok && types_equal(f.ret, t_string) do return .ErrorText
	case "close", "finish", "rollback", "notify_flush", "notify_cut", "lock_timeout":
		int_arg := op == "lock_timeout" || op == "notify_cut"
		arity := op == "rollback" || int_arg ? 2 : 1
		if _, ok := lab_sql_driver(l, e, pkg, op, arity); !ok || f.ret.kind != .Void do return .None
		db := prune(f.params[0].type)
		if !lab_db_handle(db) || db.info.pkg != pkg || db.info.name != "Db" do return .None
		if int_arg && !types_equal(f.params[1].type, t_int) do return .None
		if op == "close" do return f == db.info.drops ? .Close : .None
		return .Control
	case "rows_begin":
		if _, ok := lab_sql_driver(l, e, pkg, op, 5); !ok || f.ret.kind != .Void do return .None
		if !lab_db_handle(f.params[0].type) || !types_equal(f.params[1].type, t_int) do return .None
		if !types_equal(f.params[2].type, t_string) || !types_equal(f.params[3].type, t_int) do return .None
		if !types_equal(f.params[4].type, t_int) do return .None
		return .RowsBegin
	case "cell_int":
		if _, ok := lab_sql_driver(l, e, pkg, op, 2); !ok || f.ret.kind != .Void do return .None
		if !lab_db_handle(f.params[0].type) || !types_equal(f.params[1].type, t_int) do return .None
		return .CellInt
	case "cell_float":
		if _, ok := lab_sql_driver(l, e, pkg, op, 2); !ok || f.ret.kind != .Void do return .None
		if !lab_db_handle(f.params[0].type) || !lab_float_type(f.params[1].type) do return .None
		return .CellFloat
	case "cell_bool":
		if _, ok := lab_sql_driver(l, e, pkg, op, 2); !ok || f.ret.kind != .Void do return .None
		if !lab_db_handle(f.params[0].type) || !types_equal(f.params[1].type, t_bool) do return .None
		return .CellBool
	case "cell_text":
		if _, ok := lab_sql_driver(l, e, pkg, op, 2); !ok || f.ret.kind != .Void do return .None
		if !lab_db_handle(f.params[0].type) || !types_equal(f.params[1].type, t_string) do return .None
		return .CellText
	case "cell_null":
		if _, ok := lab_sql_driver(l, e, pkg, op, 1); ok && f.ret.kind == .Void && lab_db_handle(f.params[0].type) do return .CellNull
	case "rows_end":
		if _, ok := lab_sql_driver(l, e, pkg, op, 1); ok && f.ret.kind == .Void && lab_db_handle(f.params[0].type) do return .RowsEnd
	case "rows_done":
		if _, ok := lab_sql_driver(l, e, pkg, op, 1); ok && f.ret.kind == .Void && lab_db_handle(f.params[0].type) do return .RowsDone
	case "json_quote":
		if pkg.engine == "sqlite" && types_equal(f.ret, t_string) {
			if _, ok := lab_sql_driver(l, e, pkg, op, 1); ok && types_equal(f.params[0].type, t_string) do return .Quote
		}
	}
	return .None
}

// Keep the nullable handle private to the driver's open/connect binding.
// The success edge takes the actual owner; no option copy can delay the
// last release (and hence the release of SQLite's locks).
lab_sql_open :: proc(l: ^Lab_Lowering, b: ^Binding, v: Let_Stmt, loop: ^Lab_Loop) -> bool {
	pkg := l.gen.emitting.f.pkg
	if l.early || !is_sql_pkg(pkg) || b.is_var do return false
	op, arity := "open", 4
	if pkg.engine == "postgres" do op, arity = "connect", 7
	else if pkg.engine != "sqlite" do return false
	res, called := lab_sql_driver(l, v.value, pkg, op, arity)
	if !called do return false
	t, db := prune(res.f.ret), lab_binding_type(l, b)
	if t.kind != .Named || t.info != option_info || !types_equal(t.args[0], db) || db.info.pkg != pkg || db.info.name != "Db" do return false
	id, ok := lab_extern_call(l, v.value, res, .Open)
	if !ok do return false
	key := lab_record_key(db)
	present := lab_text_call(l, v.value, {instance = aprintf("fn_ref_present_%s", key), result = "bool",
	                         params = slice.clone([]string{"obj"}), takes = make([]bool, 1),
	                         records = slice.clone([]string{"", key}), args = slice.clone([]int{id})})
	if !lab_option_pass(l, present, v.otherwise, loop) do return false
	lab_take(l, id)
	lab_end_expr(l)
	append(&l.owned, id)
	l.locals[b] = id
	return true
}

// DbRows itself is an uncounted driver pointer. Keep it out of lab_kind:
// only this query can borrow the owner, under the key of its DbRows?.
Lab_Sql_Rows :: struct {
	pkg: ^Package,
	binding: ^Binding,
	key: string,
	id: int,
}

lab_sql_rows_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	item := prune(t.args[0])
	return item.kind == .Named && item.info.kind == .Foreign && item.info.name == "DbRows" &&
	       is_sql_pkg(item.info.pkg) && item.info.drops == nil
}

lab_sql_returning :: proc(l: ^Lab_Lowering, pkg: ^Package, binding: ^Binding, rows: Let_Stmt, run: Res_Call, rest: []^Stmt) -> bool {
	t := prune(run.f.ret)
	if !lab_sql_rows_option(t) || prune(t.args[0]).info.pkg != pkg || !types_equal(t.args[0], binding.type) do return false
	l.sql_rows = {pkg = pkg, key = lab_record_key(t)}
	id, valid := lab_extern_call(l, rows.value, run, .Run)
	if !valid do return false
	// lab_invoke already recorded the temporary on the call's unwind
	// edge. Transfer it to the scope before testing presence. A failed
	// run returns NULL, whose release on the error arm is a no-op.
	lab_take(l, id)
	append(&l.owned, id)
	lab_end_expr(l)
	present := lab_ref_present(l, rows.value, id)
	pass := lab_add(l, {op = "when", a = present})
	falls, handled := lab_sequence(l, rows.otherwise, nil, false)
	if !handled || falls do return false
	l.fn.code[pass].target = len(l.fn.code)
	l.sql_rows.binding, l.sql_rows.id = binding, id
	falls, handled = lab_sequence(l, &Block{stmts = rest}, nil, false)
	return handled && !falls
}

// The drop has the runtime's SlObj signature. Only unwrap the counted
// header here; the driver's pointer is passed back to its own clear.
lab_sql_drop :: proc(out: ^strings.Builder, site: Lab_Extern, written: ^map[string]bool) {
	prefix := engine_c_prefix(site.f.pkg.engine)
	name := aprintf("lab_%sdrop_rows", prefix)
	if written^[name] do return
	written^[name] = true
	sbprintf(out, "static void %s(SlObj *o) {{ %sclear(((SlHandle *)o)->handle); }}\n", name, prefix)
}

lab_sql_error_text :: proc(l: ^Lab_Lowering, f: ^Fn_Info) -> bool {
	if l.gen.written_at == nil || !is_sql_pkg(f.pkg) || f.pkg.engine == "" || !types_equal(f.ret, t_string) do return false
	switch strings.trim_prefix(f.name, engine_c_prefix(f.pkg.engine)) {
	case "error_message", "error_state", "error_violation_state", "error_constraint": return true
	}
	return false
}
