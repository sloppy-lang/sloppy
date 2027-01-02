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

// Finds even the calls folded into another entry (clear
// and affected). They must pass the same header checks as direct calls.
lab_sql_driver :: proc(l: ^Lab_Lowering, e: ^Expr, pkg: ^Package, op: string, arity: int) -> (res: Res_Call, ok: bool) {
	if e == nil do return
	res, ok = e.res.(Res_Call)
	if !ok do return
	f := res.f
	name := tprintf("%s%s", engine_c_prefix(pkg.engine), op)
	if f.pkg != pkg || f.name != name || !f.decl.is_extern || f.decl.is_blocking ||
	   f.decl.c_sig == nil || !f.decl.c_sig.checked || len(res.slots) != arity || res.receiver != nil {return res, false}
	return res, lab_ir_own_import(l.gen, f) || lab_ir_bundle_signature(l.gen, f)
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
	inst := gf.emitting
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
	pass := lab_add(l, {op = .When, a = opt.present})
	falls, handled := lab_sequence(l, rows.otherwise, nil, false)
	if !handled || falls do return false
	l.fn.code[pass].target = len(l.fn.code)
	if len(rest) > 1 {
		falls, handled = lab_sequence(l, &Block{stmts = rest[:len(rest)-1]}, nil, false)
		if !handled || !falls do return false
	}
	result := lab_result_part(l, ret.value, .Ok, opt.value)
	lab_finish(l, result)
	lab_add(l, {op = .Return, a = result})
	return true
}

Lab_Sql_Op :: enum {None, Param, Deadline, Count, ErrorText, Run, Length, Cell, Open, Close, Control, Stream,
                    RowsBegin, CellInt, CellFloat, CellBool, CellText, CellNull, RowsEnd, RowsDone, Quote, MaybeText}

// Only the SQL prelude creates or mutates the opaque stream. Use its
// generated record drop: the reader ends a live stream on last release.
lab_stream_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.pkg != nil && t.info.pkg == c.sql_pkg && t.info.name == "DbStream" &&
	       t.info.is_mutable && lab_heap_record(t)
}

lab_db_stream :: proc(t: ^Type) -> bool {
	return gf.emitting.f.pkg == c.sql_pkg && lab_stream_type(t)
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
		stmt := Stmt{pos = e.pos, v = Expr_Stmt{e}}
		return lab_cleanup(l, e, &Block{stmts = {&stmt}})
	}
	f := gf.emitting.f
	return lab_cleanup(l, e, block.block)
}

lab_sql_flag :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: int, success: bool) {
	value := lab_expr(l, e) or_return
	id := lab_text_call(l, e, {instance = "fn_sql_flag", result = .Obj, no_unwind = true, params = slice.clone([]Lab_Kind{.Bool}),
	                           records = slice.clone([]string{lab_defer_key(), ""}), takes = make([]bool, 1), args = slice.clone([]int{value})})
	lab_take(l, id)
	append(&l.owned, id)
	// After capture this variable is only assigned or read by the defer.
	// Reject any ordinary reads instead of using a stale slot.
	delete_key(&l.locals, b)
	l.sql_finished, l.sql_flag = b, id
	return id, true
}

lab_sqlite_set_flag :: proc(l: ^Lab_Lowering, v: Assign_Stmt) -> bool {
	if v.op != .Set || !types_equal(lab_body_type(l, v.value), t_bool) do return false
	value, ok := lab_expr(l, v.value)
	if !ok do return false
	lab_text_call(l, v.value, {instance = "fn_sql_flag_set", result = .I64, no_unwind = true, params = slice.clone([]Lab_Kind{.Obj, .Bool}),
	                           records = slice.clone([]string{"", lab_defer_key(), ""}), takes = make([]bool, 2),
	                           args = slice.clone([]int{l.sql_flag, value})})
	lab_end_expr(l)
	return true
}

// Only the driver's checked declarations reached from its own bodies.
// Abandon detaches inherited state after fork. Unlike close it leaves
// the wrapper's pointer intact for the driver's eventual drop.
lab_db_op :: proc(l: ^Lab_Lowering, e: ^Expr, f: ^Fn_Info) -> Lab_Sql_Op {
	pkg := f.pkg
	if !is_sql_pkg(pkg) || pkg != gf.emitting.f.pkg && pkg != l.sql_pkg &&
	   (gf.emitting.f.pkg == nil || pkg.engine == "" || gf.emitting.f.pkg.engine != pkg.engine) {
		return .None
	}
	if pkg == c.sql_pkg {
		if len(f.params) == 0 || gf.fc.lab_extern_names[e] != f.name do return .None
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
	pkg := gf.emitting.f.pkg
	if !is_sql_pkg(pkg) || b.is_var do return false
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
	present := lab_text_call(l, v.value, {instance = aprintf("fn_ref_present_%s", key), result = .Bool, no_unwind = true,
	                         params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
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
	pass := lab_add(l, {op = .When, a = present})
	falls, handled := lab_sequence(l, rows.otherwise, nil, false)
	if !handled || falls do return false
	l.fn.code[pass].target = len(l.fn.code)
	l.sql_rows.binding, l.sql_rows.id = binding, id
	falls, handled = lab_sequence(l, &Block{stmts = rest}, nil, false)
	return handled && !falls
}

lab_sql_error_text :: proc(l: ^Lab_Lowering, f: ^Fn_Info) -> bool {
	if gf.written_at == nil || !is_sql_pkg(f.pkg) || f.pkg.engine == "" || !types_equal(f.ret, t_string) do return false
	switch strings.trim_prefix(f.name, engine_c_prefix(f.pkg.engine)) {
	case "error_message", "error_state", "error_violation_state", "error_constraint": return true
	}
	return false
}
