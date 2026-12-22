package sloppy

import "core:slice"
import "core:strings"

Lab_Extern :: struct {
	f: ^Fn_Info,
	name, location: string,
	sql: Lab_Sql_Op,
	pos: Pos,
	abi: string,
	deferred: bool,
}

lab_adapted_extern :: proc(f: ^Fn_Info) -> bool {
	if f.library == "http" || f.library == "fetch" do return true
	if f.library == "prelude" && strings.has_prefix(f.name, "sl_fs_job_") ||
	   f.library == "process" && strings.has_prefix(f.name, "sl_process_") {
		return f.decl.c_sig != nil && f.decl.c_sig.checked
	}
	// Keep the checked cint conversion and the scheduler's blocking wrapper.
	if f.library == "log" do return f.name == "sl_colors_for" || f.name == "sl_log_wait"
	// These libraries lend runtime strings and counted buffers, or use
	// checked handles. Let extern_call select the declared ABI and keep
	// blocking calls on the ordinary task path.
	if f.library == "time" || f.library == "crypto" || f.library == "net" || f.library == "archive" ||
	   f.library == "brotli" || f.library == "gzip" || f.library == "zstd" || f.library == "watch" {
		return f.decl.c_sig != nil && f.decl.c_sig.checked
	}
	if f.library == "dynamicsql" || f.library == "notify" {
		// The dynamic query and notify libraries keep their own SlString and
		// handle ABI; reuse the checked/unchecked C adapter verbatim.
		return true
	}
	if is_sql_pkg(f.pkg) {
		if f.pkg.engine == "sqlite" && (f.decl.c_sig == nil || f.decl.c_sig.checked) {
			// SQLite notify helpers keep their connection handling in the
			// driver; their checked string copies match the ordinary adapter.
			op := strings.trim_prefix(f.name, engine_c_prefix(f.pkg.engine))
			if op == "notify_publish" || op == "notify_channel" || op == "notify_payload" do return true
		}
		// PostgreSQL's array text helpers keep no connection state; keep
		// their checked string and NULL handling through the ordinary adapter.
		if f.pkg.engine != "postgres" || f.decl.c_sig == nil || !f.decl.c_sig.checked do return false
		op := strings.trim_prefix(f.name, engine_c_prefix(f.pkg.engine))
		return op == "array_count" || op == "array_next" || op == "array_end" || op == "array_quote"
	}
	// What gooey gives back as text or a handle, as a user's own library does.
	// And what a test drives it with: anything that takes a test's handle, which the adapter lends.
	if f.library == "gooey" {
		if f.decl.c_sig != nil && len(f.params) > 0 && lab_extern_handle(f.params[0].type) do return true
		return f.decl.c_sig != nil && (!lab_simple_type(f.ret) || types_equal(f.ret, t_string)) && !lab_float_type(f.ret) && f.ret.kind != .Void
	}
	if f.library != "" do return false
	// A user may redeclare a checked driver read. Its first argument
	// still requires the driver's header, closed check and borrowed ABI.
	return len(f.params) == 0 || !lab_db_handle(f.params[0].type)
}

// log.Held is a counted Config or flush closure behind a private void *.
// sl_log_config returns an owner and sl_log_install takes both references.
lab_log_held :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.kind == .Foreign && t.info.name == "Held" &&
	       t.info.pkg != nil && t.info.pkg.lib != nil && t.info.pkg.lib.name == "log" && t.info.drops == nil
}

// A plain foreign pointer with no drop function or special runtime wrapper.
// Sloppy never owns it, so the IR carries only the raw pointer bits.
lab_raw_pointer :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info.kind != .Foreign || t.info.drops != nil do return false
	if is_sql_pkg(t.info.pkg) do return false
	return !lab_log_held(t)
}

lab_extern_handle :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info.kind != .Foreign || t.info.drops == nil || is_sql_pkg(t.info.pkg) do return false
	lib := t.info.drops.library
	if lib == "prelude" do return t.info.name == "$FsJob" && t.info.drops.name == "sl_fs_job_free"
	if lib == "process" do return t.info.name == "Proc" && t.info.drops.name == "sl_process_free"
	if lib == "dynamicsql" do return t.info.name == "DynamicHandle" && t.info.drops.name == "sl_dyn_free"
	// Only what a test holds: a program that shows windows has none.
	if lib == "gooey" do return t.info.name == "GooeyTest" && t.info.drops.name == "gooey_test_close"
	switch lib {
	case "", "fetch", "http", "crypto", "net", "archive", "brotli", "gzip", "zstd", "watch":
		return true
	}
	return false
}

// A handle of the program's own C, in a strict build. It's an object like any other there: a `var` of one or a field that can be set is read
// by holding what it has, so a call has it until it's back, whatever is put in its place.
lab_program_handle :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	return l.gen.ir_only != nil && lab_extern_handle(t) && prune(t).info.drops.library == ""
}

// fs.info returns Ok($fsInfo(job, 0)). The literal index cannot fail
// between moving the last owner and lending it to the metadata reader.
lab_last_fs_job :: proc(res: Res_Call) -> bool {
	if res.f.library != "prelude" || res.f.name != "$fsInfo" || res.receiver != nil ||
	   len(res.slots) != 2 || res.slots[0] == nil || !res.slots[0].moves || res.slots[1] == nil ||
	   !param_borrowed(res.f, 0) {
		return false
	}
	_, literal := res.slots[1].v.(Int_Lit)
	return literal
}

// Only a move that the ordinary walk actually zeroes needs the special
// handle staging. Borrowed reads, fields and tail transfers stay in IR;
// a moved aggregate or value without a transfer path falls back to C.
lab_handle_fallback :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if local, ok := e.res.(Res_Local); ok {
		if !lab_moves(l, e) do return false
		t := lab_body_type(l, e)
		if !lab_handle_owner(t) do return false
		if lab_movable_owner(t) && lab_db_local(l, e) do return false
		id, found := l.locals[local.binding]
		if !l.early && e not_in gf.fc.lab_moves do return false
		if !l.early && found && e in gf.fc.lab_moves && lab_move_slot_type(t) do return false
		return lab_aggregate_arg(t) || found && slice.contains(l.owned[:], id)
	}
	return false
}

// gen_extern_call borrows a handle in place even on its last use. C reads
// the pointer after all arguments, so don't snapshot a replaceable field.
lab_extern_borrow :: proc(l: ^Lab_Lowering, arg: ^Expr) -> (int, bool) {
	if local, ok := arg.res.(Res_Local); ok {
		// One a closure or a cleanup shares is read out of its box or cell.
		if _, cell := l.defer_refs[local.binding]; (cell || local.binding.boxed) && lab_program_handle(l, lab_body_type(l, arg)) do return lab_expr(l, arg)
		id, found := l.locals[local.binding]
		if !found || local.binding.boxed || local.binding.is_var && !lab_program_handle(l, lab_body_type(l, arg)) ||
		   !types_equal(lab_binding_type(l, local.binding), lab_body_type(l, arg)) {
			return 0, false
		}
		if l.fn.code[id].op == .Slot {
			if l.fn.code[id].kind != .Obj_Slot do return 0, false
			id = lab_local_read(l, id, .Obj)
		}
		return id, l.fn.code[id].kind == .Obj
	}
	if _, field := arg.v.(Field_Expr); field && !stays_put(arg) && !lab_program_handle(l, lab_body_type(l, arg)) do return 0, false
	return lab_expr(l, arg)
}

// Capture only an immutable local. Read a handle's
// raw pointer at cleanup, since an alias could close it in the meantime.
lab_defer_extern :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: Lab_Op, success: bool) {
	f := res.f
	if l.early || !lab_adapted_extern(f) || f.ret.kind != .Void || f.owner != nil || f.decl.is_blocking ||
	   len(f.params) != 1 || len(res.slots) != 1 || res.slots[0] == nil {
		return
	}
	t := f.params[0].type
	arg := res.slots[0]
	name, reached := gf.fc.lab_extern_names[e]
	if !reached || !types_equal(t, lab_body_type(l, arg)) do return
	if !closes_handle(f) || !lab_extern_handle(t) do return
	if _, local := arg.res.(Res_Local); !local do return
	id := lab_extern_borrow(l, arg) or_return
	key := aprintf("fn_extern_%s_%d", gf.fc.name, len(l.fn.calls))
	l.externs[key] = {f = f, name = name, pos = e.pos, deferred = true}
	call := Lab_Call{instance = key, symbol = key, deferred = true, params = slice.clone([]Lab_Kind{lab_kind(t)}),
	                 takes = make([]bool, 1), args = slice.clone([]int{id})}
	call.records = slice.clone([]string{"", lab_record_key(t)})
	append(&l.fn.calls, call)
	return {op = .Defer_Call, a = len(l.fn.calls) - 1, line = int(e.pos.line)}, true
}

// The IR carries the counted Sloppy record. Only the import sees the C
// layout, including arrays, lent fields, `..` and out slots. Named fields
// are the record's; C's hidden whole is copied only by its adapter.
lab_extern_struct :: proc(t: ^Type) -> bool {
	return c_struct_of(t) != nil && lab_heap_record(prune(t))
}

// An `f32`, or a one-value type over one, which is held as the `f32` is, as lab_float_word has it for `float`.
lab_f32_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if lab_f32_prim(t) do return true
	// Only in a strict build. Stock C keeps one in a box, unlike one over `float`, which is its `double`, so a build that mixes lowered functions
	// with stock C's would have to unbox it at every crossing; there, it isn't lowered.
	if !ir_only_build do return false
	if t == nil || t.kind != .Named || !is_one_value(t) || t.info.is_prelude || t.info.type_decl == nil || t.info.literal_checker != nil do return false
	base := lab_wrapper_base(t)
	return base != nil && lab_f32_prim(base)
}

// Only `f32` itself, which is what C is passed and gives back.
lab_f32_prim :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Prim && t.prim == .F32
}

lab_float_array :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == list_info && len(t.args) == 1 &&
	       (lab_float_type(t.args[0]) || lab_f32_prim(t.args[0]))
}

// Keep floating lists local to extern fields. In particular a projection
// borrows the list from its record until a constructor takes a reference.
lab_extern_array :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if l.early || !lab_float_array(lab_body_type(l, e)) do return 0, false
	#partial switch v in e.v {
	case List_Lit: return lab_list_literal(l, e, v)
	case Ident:
		if lab_float_type(lab_body_type(l, e).args[0]) do return lab_expr(l, e)
	case Field_Expr:
		if !field_optional(v) && lab_extern_struct(lab_body_type(l, v.base)) do return lab_field(l, e, v, .Obj)
	}
	return 0, false
}

lab_extern_float_field :: proc(l: ^Lab_Lowering, e: ^Expr, v: Field_Expr) -> (result: int, success: bool) {
	if l.early || field_optional(v) do return 0, false
	base, t := lab_body_type(l, v.base), lab_body_type(l, e)
	if !lab_extern_struct(base) || !lab_float_type(t) && !lab_f32_prim(t) do return 0, false
	for field, i in base.info.fields {
		if field.name != v.name || !types_equal(field.type, t) do continue
		return lab_float_field(l, e, v, base, i)
	}
	return 0, false
}

// A plain i64 field getter would convert the number, not read its bits.
lab_float_field :: proc(l: ^Lab_Lowering, e: ^Expr, v: Field_Expr, base: ^Type, i: int) -> (result: int, success: bool) {
	id := lab_expr(l, v.base) or_return
	key := lab_record_key(base)
	call := Lab_Call{instance = aprintf("fn_float_field_%s_%d", key, i), result = .I64,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", key}), args = slice.clone([]int{id})}
	return lab_shape_call(l, {.FloatField, base, i, 0, "", nil}, call, int(e.pos.line)), true
}

// Only after extern_call has discovered the library and header checks.
// The C compiler still makes the actual call, with the header in scope.
lab_extern_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, sql: Lab_Sql_Op = .None) -> (result: int, success: bool) {
	f := res.f
	if f.library == "prelude" && (strings.has_prefix(f.name, "sl_json_") || strings.has_prefix(f.name, "sl_bytes_")) {
		return lab_json_call(l, e, res)
	}
	d := f.decl
	sig := d.c_sig
	n := len(res.slots)
	if l.early || !d.is_extern || f.has_self || res.receiver != nil ||
	   n > LAB_MAX_PARAMS || n != len(f.params) || !types_equal(f.ret, lab_body_type(l, e)) {
		return 0, false
	}
	name, reached := gf.fc.lab_extern_names[e]
	if !reached && l.gen.ir_only != nil {
		if lab_ir_bundle_signature(l.gen, f) {
			// Only the query's counted owner crosses IR, never a raw DbRows.
			rows := (sql == .Count || sql == .Run) && lab_sql_rows_option(f.ret)
			if !l.gen.tasks && l.gen.needs_tasks || !rows && !lab_ir_require(l.gen, f.ret) do return 0, false
			for p, i in f.params {
				if i == 0 && l.sql_rows.binding != nil && f.pkg == l.sql_rows.pkg && types_equal(p.type, l.sql_rows.binding.type) do continue
				if !lab_ir_require(l.gen, p.type) do return 0, false
			}
			l.gen.ir_only.imports[d] = c_fn_name(f)
		} else if is_sql_pkg(f.pkg) do return 0, false
		// A checked import reached by a path that lowers the call directly,
		// such as `if let` on a nullable string, still uses its checked name.
		if symbol := l.gen.ir_only.imports[f.decl]; symbol != "" {
			name, reached = symbol, true
			gf.fc.lab_extern_names[e] = symbol
		}
	}
	if !reached do return 0, false
	// What the program's own import gives back is laid out before its adapter is made, which reads a handle's drop from the layout, and a
	// C struct's record from its shape: a result used once, as `thing_new().isSome()` or `area(config_make(3, 5))`, has no local of its
	// type that would have asked for it.
	if l.gen.ir_only != nil && lab_ir_own_import(l.gen, f) {
		held := canon(f.ret)
		if held.kind == .Named && held.info == option_info && len(held.args) == 1 do held = canon(held.args[0])
		if (lab_extern_handle(held) || lab_extern_struct(held)) && !lab_ir_require(l.gen, held) do return 0, false
	}
	// User declarations can have no c_sig or extra slots for lengths and
	// out parameters. Only the actual Sloppy arguments cross the IR boundary.
	adapted := lab_adapted_extern(f) || l.gen.ir_only != nil && !is_sql_pkg(f.pkg) && f.pkg.lib != nil && f.pkg.lib.lends_strings && lab_ir_bundled(f)
	// Only lab_extern_abi reuses extern_call's blocking pool and unwind cleanup.
	if !adapted && (d.is_blocking || sig == nil || !sig.checked || sig.is_const || sig.ret_c_type != "" ||
	             sig.frees.text != "" || n != len(sig.params)) {
		return 0, false
	}
	ret := prune(f.ret)
	pool := !adapted && f.pkg != nil && f.pkg == c.sql_pkg && f.pkg == gf.emitting.f.pkg && name == f.name
	log := f.library == "log" && f.pkg == gf.emitting.f.pkg && name == f.name
	kind := lab_kind(ret)
	mode := sql
	if mode == .None && !adapted do mode = lab_db_op(l, e, f)
	if mode == .None && !adapted && is_sql_pkg(f.pkg) && f.pkg.engine != "" && lab_ref_option(ret) && types_equal(ret.args[0], t_string) {
		// Migrations read it in a closure, which has no package of its own to go by.
		if _, ok := lab_sql_driver(l, e, f.pkg, "ledger_read", 3); ok do mode = .MaybeText
	}
	rows := l.sql_rows
	if pool && name == "sl_db_pool_here" && n == 1 && lab_ref_option(ret) && lab_pool_held(ret.args[0]) {
		kind = .Obj
	} else if log && name == "sl_log_config" && n == 0 && lab_ref_option(ret) && lab_log_held(ret.args[0]) {
		kind = .Obj
	} else if mode == .Run || mode == .Open || mode == .Stream {
		kind = .Obj
	} else if rows.binding != nil && f.pkg == rows.pkg {
		if _, length := lab_sql_driver(l, e, rows.pkg, "rows", 1); length && kind == .I64 {
			mode = .Length
		} else if _, cell := lab_sql_driver(l, e, rows.pkg, "value", 3); cell && lab_ref_option(ret) && types_equal(ret.args[0], t_string) {
			mode, kind = .Cell, .Obj
		} else do return 0, false
	} else if mode == .Count {
		kind = .Optional
	} else if mode == .MaybeText {
		kind = .Obj
	} else if mode == .ErrorText || mode == .Quote || lab_sql_error_text(l, f) {
		mode = .ErrorText
		kind = .Str
	} else if adapted && (lab_extern_handle(ret) || lab_extern_struct(ret)) ||
	          (adapted || sig.runtime) && (lab_bytes(ret) || lab_mut_bytes(ret)) {
		kind = .Obj
	} else if adapted && ret.kind == .Named && ret.info.is_tuple {
		// The normal tuple projections read the C result and out slots.
		for raw in ret.args {
			part := prune(raw)
			// A double C returned beside its slots, too, as frexp's: see lab_ir_slot_float.
			if !lab_simple_type(part) && !lab_number_type(part) && !lab_float_type(part) && !lab_extern_struct(part) &&
			   !lab_extern_handle(part) && !lab_ref_option(part) && !lab_option_type(part) &&
			   !lab_bytes(part) && !lab_mut_bytes(part) {
				return 0, false
			}
		}
	} else if adapted && lab_option_type(ret) && lab_raw_pointer(ret.args[0]) {
		kind = .Optional
	} else if (adapted || sig.runtime) && types_equal(ret, t_string) {
		// Either a copy made by the adapter or the runtime's owned string.
		kind = .Str
	} else if (adapted || sig.runtime) && lab_ref_option(ret) &&
	          (types_equal(ret.args[0], t_string) || adapted && lab_extern_handle(ret.args[0]) ||
	           adapted && (lab_bytes(ret.args[0]) || (f.library == "crypto" || f.library == "process") && lab_mut_bytes(ret.args[0])) ||
	           sig.runtime && (lab_bytes(ret.args[0]) || lab_mut_bytes(ret.args[0]))) {
		kind = .Obj
	} else if ret.kind == .Void || lab_float_type(ret) || lab_f32_prim(ret) || adapted && (lab_narrow_int(ret) || lab_u64_type(ret) || lab_i64_type(ret)) || adapted && lab_raw_pointer(ret) {
		kind = .I64
		if l.sql_pkg != nil && f.pkg == l.sql_pkg && ret.kind == .Void {
			if _, valid := lab_sql_driver(l, e, f.pkg, "param", 3); valid {
				mode = .Param
			} else if _, valid := lab_sql_driver(l, e, f.pkg, "deadline", 2); valid {
				mode = .Deadline
			}
		}
	} else if ret.kind != .Prim || kind != .I64 && kind != .Bool do return 0, false

	// Strings and connections are lent, never transferred. Keep their owners
	// live through all later arguments, the call itself and its task unwind guard.
	call := Lab_Call{result = kind, params = make([]Lab_Kind, n), takes = make([]bool, n), args = make([]int, n)}
	if kind == .Obj {
		call.records = make([]string, n + 1)
		call.records[0] = lab_record_key(mode == .Open ? ret.args[0] : ret)
	}
	for arg, i in res.slots {
		t := prune(f.params[i].type)
		if arg == nil do return 0, false
		actual := lab_body_type(l, arg)
		if !types_equal(t, actual) && !(i == 0 && f.pkg == l.sql_pkg && lab_schema_handle(t, actual)) do return 0, false
		if !adapted {
			x := sig.params[i]
			if x.kind != .Plain || x.arg != i || x.c_type != "" || x.pointer ||
			   x.length_of.text != "" || !types_equal(t, x.resolved) {
				return 0, false
			}
		}
		if i == 0 && (mode == .Length || mode == .Cell) {
			local, ok := arg.res.(Res_Local)
			if !ok || local.binding != rows.binding do return 0, false
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.records[1] = rows.key
			call.params[0], call.args[0] = .Obj, rows.id
		} else if adapted && lab_db_handle(t) {
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.records[i+1] = lab_record_key(t)
			call.params[i] = .Obj
			call.args[i] = lab_expr(l, arg) or_return
		} else if adapted && (lab_extern_struct(t) || lab_extern_handle(t)) ||
		          (adapted || sig.runtime) && (lab_bytes(t) || lab_mut_bytes(t)) {
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.records[i+1] = lab_record_key(t)
			call.params[i] = .Obj
			if lab_extern_handle(t) {
				call.args[i] = lab_extern_borrow(l, arg) or_return
			} else do call.args[i] = lab_expr(l, arg) or_return
		} else if pool && name == "sl_db_pool_keep" && n == 2 && i == 1 && lab_pool_held(t) && ret.kind == .Void {
			call.records = slice.clone([]string{"", "", lab_record_key(t)})
			call.params[i], call.takes[i] = .Obj, true
			call.args[i] = lab_expr(l, arg) or_return
		} else if log && name == "sl_log_install" && n == 2 && lab_log_held(t) && ret.kind == .Void {
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.records[i+1] = lab_record_key(t)
			call.params[i], call.takes[i] = .Obj, true
			call.args[i] = lab_expr(l, arg) or_return
		} else if !adapted && lab_db_handle(t) {
			// Only the SQL driver's own connection, never rows, a stream
			// reader or an unrecognized close. The IR sees the counted wrapper.
			if i != 0 || ret.kind == .Void && mode == .None || f.library != "" || t.info.type_decl == nil ||
			   sig.header != t.info.type_decl.c_header || (t.info.name != "Db" && t.info.name != "$DbAny") ||
			   (f == t.info.drops) != (mode == .Close) {
				return 0, false
			}
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.records[1] = lab_record_key(t)
			call.params[i] = .Obj
			// gen_extern_call uses borrow(), even on a last read. The
			// owner stays in its frame through this call and its guard.
			call.args[i] = lab_expr(l, arg) or_return
		} else if adapted && lab_ref_option(t) || mode == .Param && i == 2 {
			// Or `Bytes?` to the program's own C, as an `SlBytes`: see lab_con_extern.
			// And a handle's to C that takes NULL for `None`.
			if !lab_ref_option(t) || !types_equal(t.args[0], t_string) && !(adapted && mode == .None && (lab_bytes(prune(t.args[0])) || lab_extern_handle(t.args[0]))) do return 0, false
			if len(call.records) == 0 do call.records = make([]string, n + 1)
			call.params[i] = .Obj
			call.records[i+1] = lab_record_key(t)
			call.args[i] = lab_ref_value(l, arg) or_return
		} else if lab_float_type(t) {
			call.params[i] = .I64
			call.args[i] = lab_float_value(l, arg) or_return
		} else if lab_f32_prim(t) || adapted && (lab_narrow_int(t) || lab_u64_type(t) || lab_i64_type(t)) {
			call.params[i] = .I64
			call.args[i] = lab_number_value(l, arg, t) or_return
		} else if adapted && lab_raw_pointer(t) {
			call.params[i] = .I64
			call.args[i] = lab_expr(l, arg) or_return
		} else {
			if !lab_simple_type(t) do return 0, false
			call.params[i] = lab_kind(t)
			call.args[i] = lab_expr(l, arg) or_return
		}
	}
	call.instance = aprintf("fn_extern_%s_%d", gf.fc.name, len(l.fn.calls))
	at := gf.written_at != nil ? gf.written_at^ : e.pos
	location := l.gen.ir_only != nil ? lab_sum_at(l.gen, at) : source_location(gf.file, at)
	l.externs[call.instance] = {f = f, name = name, location = location, sql = mode, pos = at}
	if mode == .Count {
		call.symbol = call.instance
		append(&l.fn.calls, call)
		return lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(at.line)}), true
	}
	return lab_text_call(l, e, call), true
}

lab_extern_reaches :: proc(g: ^Gen, t: ^Type) {
	in_c := c_struct_of(t)
	if in_c == nil do return
	for field, i in prune(t).info.fields {
		if in_c.fields[i].count > 0 || c_struct_of(field.type) != nil {
			if id := lab_canon(field.type).canon_id; id != 0 do append(&g.reached, id)
			lab_extern_reaches(g, field.type)
		}
	}
}

lab_extern_bridge :: proc(out: ^strings.Builder, site: Lab_Extern) {
	if site.abi != "" {
		strings.write_string(out, site.abi)
		strings.write_string(out, "}\n")
		return
	}
	f := site.f
	sig := f.decl.c_sig
	if site.sql == .Close {
		sbprintf(out, "SlHandle *h = sl_a0; if (h->handle) {{ %s(h->handle); h->handle = NULL; }} return 0; }}\n", site.name)
		return
	}
	if site.sql == .Length || site.sql == .Cell {
		strings.write_string(out, "SlHandle *sl_h0 = sl_a0; ")
		if site.sql == .Length {
			sbprintf(out, "return %s(sl_h0->handle); }}\n", site.name)
		} else {
			sbprintf(out, "const char *sl_r0 = %s(sl_h0->handle, sl_a1, sl_a2); ", site.name)
			strings.write_string(out, "return sl_r0 ? sl_string_copy_valid(sl_r0, (int64_t)strlen(sl_r0)) : NULL; }\n")
		}
		return
	}
	zero := site.sql == .Count ? "(LabOptional){1, 0}" : "0"
	for x, i in sig.params {
		if lab_db_handle(x.resolved) {
			// As in extern_lend, read the pointer only after the last
			// argument. On a caught panic the driver's call must not run.
			strings.write_string(out, "SlHandle *sl_h0 = sl_a0; ")
			sbprintf(out, "if (!sl_h0->handle) {{ sl_panic(%s, \"this `Db` was used after `close` closed it\"); return %s; }} ", site.location, zero)
		} else if site.sql == .Param && i == 2 {
			strings.write_string(out, "SlString *sl_t2 = sl_a2; ")
			sbprintf(out, "if (sl_t2 && sl_has_nul(sl_t2)) {{ sl_panic(%s, \"a string with a NUL byte in it was lent to `%s`, and C would only see the part before it\"); return 0; }} ", site.location, f.name)
		} else if lab_float_type(x.resolved) {
			sbprintf(out, "double sl_t%d; memcpy(&sl_t%d, &sl_a%d, sizeof(double)); ", i, i, i)
		} else if (f.library == "" || is_sql_pkg(f.pkg)) && types_equal(x.resolved, t_string) {
			// As in extern_lend, check only after all arguments have run.
			// A soft panic must skip C and return to the IR guard.
			sbprintf(out, "if (sl_has_nul(sl_a%d)) {{ sl_panic(%s, \"a string with a NUL byte in it was lent to `%s`, and C would only see the part before it\"); return %s; }} ", i, site.location, f.name, zero)
		}
	}
	floating := lab_float_type(f.ret)
	if site.sql == .Count || site.sql == .Run do sbprintf(out, "%s *sl_r0 = ", f.pkg.engine == "sqlite" ? "SlSqliteRows" : "SlPgRows")
	else if site.sql == .ErrorText || site.sql == .Quote || site.sql == .MaybeText do strings.write_string(out, "const char *sl_r0 = ")
	else if floating do strings.write_string(out, "double sl_r0 = ")
	else if f.ret.kind != .Void do strings.write_string(out, "return ")
	sbprintf(out, "%s(", site.name)
	for x, i in sig.params {
		if i > 0 do strings.write_string(out, ", ")
		if lab_db_handle(x.resolved) do strings.write_string(out, "sl_h0->handle")
		else if site.sql == .Param && i == 2 do strings.write_string(out, "sl_t2 ? sl_t2->bytes : NULL")
		else if lab_float_type(x.resolved) do sbprintf(out, "sl_t%d", i)
		else if !sig.runtime && types_equal(x.resolved, t_string) do sbprintf(out, "sl_a%d->bytes", i)
		else do sbprintf(out, "sl_a%d", i)
	}
	strings.write_string(out, "); ")
	if site.sql == .Run {
		sbprintf(out, "if (!sl_r0) return NULL; SlHandle *sl_h1 = sl_alloc(sizeof(SlHandle), lab_%sdrop_rows); sl_h1->handle = sl_r0; return sl_h1; ", engine_c_prefix(f.pkg.engine))
	}
	if site.sql == .Count {
		prefix := engine_c_prefix(f.pkg.engine)
		sbprintf(out, "if (!sl_r0) return %s; int64_t sl_t0 = %saffected(sl_r0); %sclear(sl_r0); return (LabOptional){{0, sl_t0}}; ", zero, prefix, prefix)
	}
	if site.sql == .ErrorText || site.sql == .Quote {
		sbprintf(out, "if (!sl_r0) {{ sl_panic(%s, \"%s returned NULL, but its `extern` declaration doesn't say it can be empty\"); return NULL; }} ", site.location, f.name)
		strings.write_string(out, "return sl_string_copy_valid(sl_r0, (int64_t)strlen(sl_r0)); ")
	}
	if site.sql == .MaybeText do strings.write_string(out, "return sl_r0 ? sl_string_copy_valid(sl_r0, (int64_t)strlen(sl_r0)) : NULL; ")
	if floating do strings.write_string(out, "int64_t sl_b0; memcpy(&sl_b0, &sl_r0, sizeof sl_b0); return sl_b0; ")
	if f.ret.kind == .Void do strings.write_string(out, "return 0; ")
	strings.write_string(out, "}\n")
}
