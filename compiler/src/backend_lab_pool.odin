package sloppy

import "core:slice"
import "core:strings"

// $PoolHeld is spelled void * in the checked header, but is always a
// counted $PoolState. pool_here returns a new owner and pool_keep takes
// one. Do not treat it as an SlHandle or admit other foreign pointers.
lab_pool_held :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.kind == .Foreign && t.info.pkg != nil &&
	       t.info.pkg == c.sql_pkg && t.info.name == "$PoolHeld" && t.info.drops == nil
}

lab_pool_state :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.pkg != nil && t.info.pkg == c.sql_pkg && t.info.name == "$PoolState" && lab_heap_record(t)
}

// $poolOpened erases a newly opened connection; use passes the same
// counted handle to work. Neither operation extracts the driver's pointer.
lab_pool_cast :: proc(body, inst: ^Instance) -> bool {
	if body == nil || body.f.pkg == nil || body.f.pkg != c.sql_pkg do return false
	f := inst.f
	if f.library != "prelude" || f.name != "$as" || f.owner != nil || len(inst.params) != 1 || param_borrowed(f, 0) do return false
	db, any := inst.params[0], inst.ret
	if lab_pool_held(db) do return lab_pool_state(any)
	if lab_pool_held(any) do return body.f.name == "$poolState" && lab_pool_state(db)
	// A hook that replaces `use`, as std/otel's does, leaves the original under `$previousN_use`.
	name := body.f.name
	if strings.has_prefix(name, "$previous") do if under := strings.index_byte(name, '_'); under > 0 do name = name[under + 1:]
	switch name {
	case "use": db, any = any, db
	case "$poolOpened":
	case: return false
	}
	return lab_db_handle(any) && any.info.name == "$DbAny" && lab_db_handle(db) && (db.info.name == "Db" || db.info.database != nil)
}

// On first use or after fork, replace the optional wakeup channel. As
// with the connection watch, install the new owner before dropping the old.
lab_pool_tokens :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base, t: ^Type, index: int) -> bool {
	if v.op != .Set || !lab_ref_option(t) || !lab_channel(t.args[0]) || !types_equal(t, lab_body_type(l, v.value)) do return false
	owner, ok := lab_expr(l, target.base)
	if !ok do return false
	value, valid := lab_ref_value(l, v.value)
	if !valid do return false
	call := Lab_Call{instance = "fn_pool_tokens", result = .I64, params = slice.clone([]Lab_Kind{.Obj, .Obj}),
	                 takes = slice.clone([]bool{false, true}), records = slice.clone([]string{"", lab_record_key(base), lab_record_key(t)}),
	                 args = slice.clone([]int{owner, value})}
	lab_shape_call(l, {.PoolTokens, base, index, 0, "", nil}, call, int(v.target.pos.line))
	lab_end_expr(l)
	return true
}

lab_keeper_scope :: proc(inst: ^Instance, i: int) -> bool {
	if inst == nil || i != 0 || inst.f.pkg == nil || inst.f.pkg != c.sql_pkg || inst.f.name != "$poolKeepers" do return false
	t := inst.params[0]
	return t.kind == .Named && t.info.is_prelude && t.info.name == "Scope"
}

// A ping can be cancelled after removing the slot from idle. Keep one
// counted reference until the check disarms it or the defer closes it.
// NULL means None; even a closed SlHandle is a non-null wrapper.
lab_pool_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	db := prune(t.args[0])
	return lab_db_handle(db) && db.info.pkg == c.sql_pkg && db.info.name == "$DbAny"
}

lab_pool_watch :: proc(l: ^Lab_Lowering, b: ^Binding, e: ^Expr) -> bool {
	f := gf.emitting.f
	if f.pkg == nil || f.pkg != c.sql_pkg || f.name != "$poolReady" && f.name != "$poolAsk" ||
	   b == nil || b.boxed || !b.is_var || l.sql_watch != nil || !types_equal(lab_binding_type(l, b), lab_body_type(l, e)) {
		return false
	}
	none, ok := e.res.(Res_Unit)
	if !ok || none.info != option_info || none.index != 1 do return false
	id := lab_text_call(l, e, {instance = "fn_pool_watch", result = .Obj, no_unwind = true, records = slice.clone([]string{lab_watch_key()})})
	lab_take(l, id)
	append(&l.owned, id)
	l.sql_watch, l.locals[b] = b, id
	return true
}

lab_pool_watch_set :: proc(l: ^Lab_Lowering, v: Assign_Stmt) -> bool {
	t := lab_binding_type(l, l.sql_watch)
	if v.op != .Set || !types_equal(t, lab_body_type(l, v.value)) do return false
	value, ok := lab_ref_value(l, v.value)
	if !ok do return false
	lab_text_call(l, v.value, {instance = "fn_pool_watch_set", result = .I64, params = slice.clone([]Lab_Kind{.Obj, .Obj}),
	                           records = slice.clone([]string{"", lab_watch_key(), lab_record_key(t)}), takes = slice.clone([]bool{false, true}),
	                           args = slice.clone([]int{l.locals[l.sql_watch], value})})
	lab_end_expr(l)
	return true
}

// A mutable reference read by a deferred block moves into a counted cell.
// Every later read or write in the parent uses the cell; the cleanup gets
// the value at exit with its own reference.
lab_defer_ref_new :: proc(l: ^Lab_Lowering, read: ^Expr, b: ^Binding) -> (int, bool) {
	if b == nil || !b.is_var || b.boxed do return 0, false
	slot, found := l.locals[b]
	if !found || l.fn.code[slot].kind != .Obj_Slot do return 0, false
	at, owned := slice.linear_search(l.owned[:], slot)
	if !owned do return 0, false
	t := lab_binding_type(l, b)
	key := lab_record_key(t)
	value := lab_join_value(l, slot, .Obj)
	l.owned[at] = -1
	cell := lab_text_call(l, read, {instance = lab_defer_ref_instance("fn_defer_ref", key), result = .Obj, no_unwind = true,
	    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{lab_defer_key(), key}),
	    takes = slice.clone([]bool{true}), args = slice.clone([]int{value})})
	lab_take(l, cell)
	ordered_remove(&l.owned, at)
	append(&l.owned, cell)
	delete_key(&l.locals, b)
	l.defer_refs[b] = cell
	return cell, true
}

// A deferred expression reads fields and evaluates arguments on exit.
// Borrow the original bindings, then run the whole block under one shield
// before the parent releases those bindings on either exit.
lab_cleanup :: proc(l: ^Lab_Lowering, e: ^Expr, block: ^Block) -> (result: Lab_Op, success: bool) {
	f := gf.emitting.f
	frame := lab_local_frame_body(gf.emitting)
	if about_caller(f) || l.private_owner != nil && !frame do return
	parent := gf.fc.name
	name := aprintf("fn_cleanup_%s_%d", parent, len(l.fn.calls))
	cleanup := new(Lab_Lowering)
	cleanup.gen, cleanup.gap = l.gen, l.gap
	if frame do cleanup.private_owner = l.private_owner
	cleanup.fn = {name = aprintf("lab_%s", name), result = .I64, file = path_at(gf.file, e.pos.offset), line = int(e.pos.line)}
	args: [dynamic]int
	keys: [dynamic]string
	append(&keys, "")
	flags: [dynamic]^Binding
	refs: [dynamic]^Binding
	ints: [dynamic]^Binding
	for read in lab_defer_reads(block) {
		local, bound := read.res.(Res_Local)
		if !bound || local.binding in cleanup.locals do continue
		b := local.binding
		// The pool watch already has its own counted cell and record key.
		if b != l.sql_watch && !b.boxed && (b.is_var || b in l.numbers || b in l.floats || b in l.chars) {
			if !lab_ir_defer_capture(l, cleanup, b, &args, &keys) do return
			continue
		}
		if b.boxed {
			box, made := l.box_locals[b]
			if !made || len(args) >= LAB_MAX_ENTRY do return
			append(&args, box.id)
			append(&keys, box.meta.key)
			cleanup.locals[b] = lab_argument(cleanup, .Obj, false)
			cleanup.box_locals[b] = Lab_Box_Local{cleanup.locals[b], box.meta}
			continue
		}
		id: int
		found := true
		if cell, ok := l.defer_ints[b]; ok {
			id = cell
		} else {
			id, found = l.locals[b]
		}
		if opt, pair := l.options[b]; !found && pair && !b.is_var {
			// An option of a word is two words here, whether it's there and what it holds.
			if b in cleanup.options do continue
			if len(args) + 2 > LAB_MAX_ENTRY do return
			append(&args, opt.present, opt.value)
			append(&keys, "", "")
			present := lab_argument(cleanup, .Bool, false)
			cleanup.options[b] = {present, lab_argument(cleanup, .I64, false)}
			continue
		}
		if !found do continue // a binding inside the block
		t := lab_binding_type(l, b)
		if len(args) >= LAB_MAX_ENTRY do return
		if l.fn.code[id].kind == .Obj_Slot && lab_db_handle(t) do return
		key := ""
		kind := l.fn.code[id].kind
		if b == l.sql_watch {
			cleanup.sql_watch = b
			key = lab_watch_key()
		} else if b.is_var {
			// got and counted are set only after success. Read the final
			// value in the cleanup, just like the SQLite transaction flag.
			if existing, made := l.defer_ints[b]; made {
				id = existing
				append(&ints, b)
				kind, key = .Obj, lab_defer_key()
			} else if f.pkg != nil && f.pkg == c.sql_pkg && (f.name == "$poolAcquire" || f.name == "$poolReady") &&
			   l.sql_finished == nil && types_equal(t, t_bool) {
				id = lab_sql_flag(l, read, b) or_return
				append(&flags, b)
				kind, key = .Obj, lab_defer_key()
			} else if types_equal(t, t_bool) {
				if existing, made := l.defer_bools[b]; made {
					id = existing
				} else {
					value := lab_expr(l, read) or_return
					id = lab_text_call(l, read, {instance = "fn_sql_flag", result = .Obj, no_unwind = true,
					    params = slice.clone([]Lab_Kind{.Bool}), records = slice.clone([]string{lab_defer_key(), ""}),
					    takes = make([]bool, 1), args = slice.clone([]int{value})})
					lab_take(l, id)
					append(&l.owned, id)
					delete_key(&l.locals, b)
					l.defer_bools[b] = id
				}
				append(&flags, b)
				kind, key = .Obj, lab_defer_key()
			} else if !lab_db_handle(t) && !lab_movable_owner(t) && (lab_ref_option(t) || lab_kind(t) == .Obj) {
				if existing, made := l.defer_refs[b]; made {
					id = existing
				} else {
					id = lab_defer_ref_new(l, read, b) or_return
				}
				append(&refs, b)
				kind, key = .Obj, lab_defer_key()
			} else if kind == .I64 && !lab_number_type(t) && !lab_duration(t) && !lab_char_type(t) {
				if existing, made := l.defer_ints[b]; made {
					id = existing
				} else {
					value := lab_expr(l, read) or_return
					id = lab_text_call(l, read, {instance = "fn_defer_i64", result = .Obj, no_unwind = true,
					    params = slice.clone([]Lab_Kind{.I64}), records = slice.clone([]string{lab_defer_key(), ""}),
					    takes = make([]bool, 1), args = slice.clone([]int{value})})
					lab_take(l, id)
					append(&l.owned, id)
					delete_key(&l.locals, b)
					l.defer_ints[b] = id
				}
				append(&ints, b)
				kind, key = .Obj, lab_defer_key()
			} else {
				return
			}
		} else if kind == .Obj {
			if lab_kind(t) != .Obj && !lab_nullable(t) && !lab_result_inner(t) do return
			key = lab_record_key(t)
		} else if kind != .I64 && kind != .Bool && kind != .Str do return
		append(&args, id)
		append(&keys, key)
		cleanup.locals[b] = lab_argument(cleanup, kind, false)
	}
	cleanup.fn.records = keys[:]
	// Keep site-local bridges distinct from the enclosing function's.
	gf.fc.name = name
	defer gf.fc.name = parent
	for b in flags {
		cleanup.locals[b] = lab_text_call(cleanup, e, {instance = "fn_sql_flag_get", result = .Bool, no_unwind = true,
			params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
			takes = make([]bool, 1), args = slice.clone([]int{cleanup.locals[b]})})
	}
	for b in refs {
		cleanup.defer_refs[b] = cleanup.locals[b]
	}
	for b in ints {
		cleanup.defer_ints[b] = cleanup.locals[b]
	}
	lab_scan_defer_vars(cleanup, block)
	falls := lab_sequence(cleanup, block, nil, false) or_return
	if falls {
		zero := lab_add(cleanup, {op = .Const, kind = .I64})
		lab_add(cleanup, {op = .Return, a = zero})
	}
	if !lab_complete(cleanup) do return
	append(&l.cleanups, cleanup)
	append(&l.fn.calls, Lab_Call{instance = name, symbol = name, deferred = true, args = args[:],
	                            params = cleanup.fn.params[:], takes = cleanup.fn.takes[:], records = keys[:]})
	return {op = .Defer_Call, a = len(l.fn.calls)-1, line = int(e.pos.line)}, true
}
