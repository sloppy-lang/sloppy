package sloppy

import "core:slice"
import "core:strings"

lab_reference :: proc(kind: Lab_Kind) -> bool {return kind == .Str || kind == .Obj}

// These prelude declarations use the same generated heap representation
// as user records. Opaque records may travel by reference without exposing
// their private payloads to a constructor.
lab_heap_record :: proc(t: ^Type) -> bool {
	if t.kind != .Named || t.info.kind != .Record || t.info.database != nil do return false
	if !t.info.is_prelude || t.info.is_tuple do return true
	if t.info.name == "MapEntry" do return len(t.args) == 2 && lab_result_closed(t)
	if t.info.name == "$AtomCell" do return lab_shard_cell(t)
	if t.info == redacted_info do return len(t.args) == 1 && lab_result_closed(t)
	if t.info.name == "TaskLocal" || t.info.name == "$Holding" || t.info.name == "$Shared" do return len(t.args) == 1 && lab_result_closed(t)
	if lab_field_path(t) do return true
	if len(t.args) != 0 do return false
	switch t.info.name {
	case "Range": return true
	case "fs.Info", "fs.Space", "fs.Progress": return true
	case "$LocalFrame", "Restore": return true
	case "Choices", "$Bounds": return true // what `any<T>()` makes a value from, in a `sim test`
	case "$Any", "Rule", "Literal", "Refusal", "Cancel", "Cancelled", "Html", "StringTemplate", "RenderedTemplate", "TemplatePart", "HtmlTemplate", "$HtmlText": return true
	}
	return false
}

// These are ordinary Sloppy records owned by http. The reader is the
// counted handle, not the C pointer stored inside it.
lab_http_reader :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	if l.early || gf.emitting.f.library != "http" || t.kind != .Named || t.info.pkg != gf.emitting.f.pkg do return false
	return t.info.name == "Multipart" || t.info.name == "Part" || t.info.name == "Incoming"
}

// Only counted SQL handles cross as objects, never DbRows or $PoolHeld.
// As in canon_in, a named schema uses its engine's Db. The driver still
// owns the raw pointer, the closed-handle check and the drop function.
lab_db_handle :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || len(t.args) != 0 do return false
	info := t.info
	if info.database != nil do info = info.database
	if info.kind != .Foreign || info.drops == nil || !is_sql_pkg(info.pkg) do return false
	return info.name == "Db" || info.name == "$DbAny" || info.name == "$DbStreamReader"
}

lab_db_owner :: proc(t: ^Type) -> bool {
	return lab_db_handle(t) || lab_stream_type(t)
}

lab_process_child :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.name == "Child" && t.info.pkg != nil &&
	       t.info.pkg.lib != nil && t.info.pkg.lib.name == "process"
}

// A counted wrapper's last release can close its handle, too. Preserve
// the generator's exact move and post-call loan sites, even inside a
// conditional or a nested argument.
lab_movable_owner :: proc(t: ^Type) -> bool {
	t := prune(t)
	if lab_db_owner(t) || lab_process_child(t) || lab_extern_handle(t) do return true
	if t == nil || !lab_heap_record(t) || t.info.pkg == nil || t.info.pkg.lib == nil do return false
	lib := t.info.pkg.lib.name
	switch lib {
	case "crypto", "http", "fetch", "net", "archive", "brotli", "gzip", "zstd", "watch", "dynamicsql":
		return lab_handle_owner(t)
	}
	return false
}

// An immutable local can move on one branch and stay live on another.
// Keep its cleanup slot initialized on both, just like C's zeroed place.
// Only the slot's release sees the empty pointer, never a driver call.
lab_db_slot :: proc(l: ^Lab_Lowering, b: ^Binding, id: int) -> int {
	if l.early || b == nil || b.no_move || b.boxed || b.is_var do return id
	t := prune(lab_binding_type(l, b))
	if !lab_movable_owner(t) || t.info.name == "$DbStreamReader" do return id
	slot := lab_join_slot(l, .Obj)
	lab_add(l, {op = .Store, a = slot, b = id})
	return slot
}

lab_db_move :: proc(l: ^Lab_Lowering, e: ^Expr, slot: int, t: ^Type) -> int {
	key := lab_record_key(t)
	empty := lab_text_call(l, e, {instance = aprintf("fn_ref_none_%s", key), result = .Obj, records = slice.clone([]string{key})})
	lab_take(l, empty)
	value := lab_join_value(l, slot, .Obj)
	lab_add(l, {op = .Store, a = slot, b = empty})
	return value
}

lab_db_local :: proc(l: ^Lab_Lowering, arg: ^Expr) -> bool {
	local, ok := arg.res.(Res_Local)
	return ok && local.binding in l.locals && l.fn.code[l.locals[local.binding]].kind == .Obj_Slot
}

Lab_Db_Lend :: struct {
	index: int,
	arg: ^Expr,
}

// As in finish_call, lend an immutable place after evaluating the other
// operands and the receiver last. Another operand may use the same Db.
lab_db_lend :: proc(l: ^Lab_Lowering, call: ^Lab_Call, lends: []Lab_Db_Lend, offset: int) -> bool {
	ids := make([]int, len(lends))
	first := lends[0].index < offset ? 1 : 0
	for &id, i in ids {
		lend := lends[(i+first)%len(lends)]
		value, ok := lab_expr(l, lend.arg)
		if !ok || !slice.contains(l.temps[:], value) do return false
		call.args[lend.index], id = value, value
	}
	l.sql_lends[len(l.fn.calls)] = ids
	return true
}

// Transfer a last use straight into a return, Ok(handle), or a tail
// call. Only look past plain reads: if an earlier operand can fail the
// handle must still be a local on its unwind edge.
lab_move_handle_return :: proc(l: ^Lab_Lowering, e: ^Expr) -> (at, id: int) {
	if l.early || len(l.owned) == 0 do return -1, 0
	arg := e
	#partial switch res in e.res {
	case Res_Variant_Call:
		if res.info != result_info || len(res.slots) != 1 || res.slots[0] == nil do return -1, 0
		arg = res.slots[0]
		// process.start moves its sole Proc straight into Ok(Child { proc }).
		if record, ok := arg.v.(Record_Lit); ok && len(record.fields) == 1 &&
		   gf.emitting.f.library == "process" && lab_process_child(lab_body_type(l, arg)) {
			proc_value := record.fields[0].value
			if proc_value != nil && lab_moves(l, proc_value) do return lab_move_local(l, proc_value)
		}
		if call, ok := arg.res.(Res_Call); ok && lab_last_fs_job(call) do return lab_move_local(l, call.slots[0])
	case Res_Call:
		if len(res.slots) == 0 do return -1, 0
		arg = res.slots[0]
		if arg == nil || !lab_moves(l, arg) do return -1, 0
		t := lab_body_type(l, arg)
		if res.receiver == nil && lab_db_handle(t) {
			if !gf.fc.lab_db_moves[arg] || lab_db_local(l, arg) do return -1, 0
			return lab_move_local(l, arg)
		}
		// An extern borrows in place. A normal lent parameter can
		// also stay local while a later operand fails.
		if !lab_extern_handle(t) || res.f.decl == nil || res.f.decl.is_extern do return -1, 0
		if param_borrowed(res.f, res.f.has_self ? 1 : 0) do return -1, 0
		if res.receiver != nil {
			if _, local := res.receiver.res.(Res_Local); !local do return -1, 0
		}
		return lab_move_local(l, arg)
	case Res_Value_Call:
		call, ok := e.v.(Call)
		if !ok do return -1, 0
		field, selected := call.callee.v.(Field_Expr)
		if !selected || field_optional(field) || !stays_put(call.callee) do return -1, 0
		if _, local := field.base.res.(Res_Local); !local do return -1, 0
		for slot in res.slots {
			if slot == nil do return -1, 0
			if _, local := slot.res.(Res_Local); !local do return -1, 0
			if lab_moves(l, slot) && lab_extern_handle(lab_body_type(l, slot)) do return lab_move_local(l, slot)
		}
		return -1, 0
	case Res_Local:
	case: return -1, 0
	}
	if arg == nil || !lab_moves(l, arg) do return -1, 0
	if lab_db_local(l, arg) do return -1, 0
	t := lab_body_type(l, arg)
	if lab_db_handle(t) || lab_process_child(t) {
		if !gf.fc.lab_db_moves[arg] || lab_db_local(l, arg) do return -1, 0
	} else if lab_kind(t) != .Obj || !lab_handle_owner(t) do return -1, 0
	return lab_move_local(l, arg)
}

// Layout keys belong to the IR, not the namespace of generated C identifiers.
lab_layout_id :: proc(id: int) -> string {return aprintf("T%d", id)}

// Wrappers can share a C type. Only the spelling of its number is
// shared, not the decision whether this value needs that key.
lab_numeric_layout :: proc(ct: ^C_Type) -> string {
	if ct.lab_id == "" {
		lab_door(.Layout_Memo, ct)
		defer lab_door_close()
		ct.lab_id = lab_layout_id(ct.id)
	}
	return ct.lab_id
}

lab_layout_key :: proc(t: ^Type, ct: ^C_Type) -> string {
	// A generated heap struct already spells T<id>. Both the opaque
	// and ordinary paths below give that same key for it.
	if ct.heap && ct.rc && strings.has_prefix(ct.name, "sl_T") {
		return strings.trim_suffix(ct.name[3:], " *")
	}
	// A held aggregate gets its own canonical ID, never that of a payload.
	if lab_nullable(t) || lab_wrapped_option(t) != nil || lab_held_union(t) || lab_reply_set(t) || lab_task_held(t) || lab_decimal_type(t) ||
	   lab_pool_held(t) || lab_log_held(t) || lab_json_opaque(t) {
		return lab_numeric_layout(ct)
	}
	assert(ct.heap && (ct.rc || lab_enum(t)))
	// Opaque runtime objects have stable IDs but no sl_T… struct spelling.
	if lab_bytes(t) || lab_mut_bytes(t) || lab_weak(t) || lab_channel(t) || lab_json_in(t) || lab_json_out(t) || lab_db_handle(t) ||
	   ct.name == "SlScope *" || ct.name == "SlHandle *" || prune(t).kind == .Fn ||
	   lab_heap_wrapper(t) && lab_closure_type(lab_wrapper_base(t)) {
		return lab_numeric_layout(ct)
	}
	return strings.trim_suffix(strings.trim_prefix(ct.name, "sl_"), " *")
}

lab_same_object :: proc(a, b: ^Type) -> bool {
	if types_equal(a, b) do return true
	a, b := prune(a), prune(b)
	if lab_schema_handle(a, b) do return true
	// Both uninhabited types occupy the same no-value layout. Generic
	// instances can pass never where a void type argument is expected.
	if (a.kind == .Never || a.kind == .Void) && (b.kind == .Never || b.kind == .Void) do return true
	// Closures compare by their whole signature; primitives and unresolved
	// params have no nominal layout to share.
	if a.kind == .Fn || b.kind == .Fn {
		if a.kind != .Fn || b.kind != .Fn || len(a.params) != len(b.params) do return false
		for p, i in a.params do if !types_equal(p, b.params[i]) && !lab_same_object(p, b.params[i]) do return false
		return types_equal(a.ret, b.ret) || lab_same_object(a.ret, b.ret)
	}
	if a.kind != .Named && a.kind != .Variant || b.kind != .Named && b.kind != .Variant do return false
	if a.info == nil || a.info != b.info || len(a.args) != len(b.args) do return false
	for arg, i in a.args do if !types_equal(arg, b.args[i]) && !lab_same_literal_layout(arg, b.args[i]) && !lab_same_object(arg, b.args[i]) do return false
	// The same nominal type with equivalent arguments, including variants of
	// one union that the chosen instance cannot tell apart.
	return lab_enum(a) && lab_enum(b) || lab_union(a) && lab_union(b) || a.kind == b.kind
}

// These are ordinary typed runtime imports to the writers. Only the C
// adapter needs the physical layout. Publish it only for a complete body.
Lab_Shape :: struct {
	op: enum {Record, Batch, ReadRecord, With, Defaults, Unit, Tag, Exchange, OptionStoreRef, OptionStoreInterface, OptionStoreHeld, OptionStorePair, AtomStore, PoolTokens, TaskResult, Channel, JsonNew, JsonHeld, JsonWrap, Path, InterfaceStatic, OptionField, WrappedOptionField, LiftField, LiftHeld, VariantField, UnionField, ClosureConvert, Equal, Compare, Detach, Replace, FieldTag, FloatField, RangeLength, LetGo},
	type: ^Type,
	index: int, // variant/field index, Record arity, With/Defaults/ReadRecord field mask, Batch start field or JsonNew source line
	held: int, // ReadRecord field mask or Batch field mask for borrowed decoded options
	field: string, // UnionField member name
	other: ^Type, // UnionField result type
}

// Do not snapshot the receiver of xs = xs.add(x). Evaluate the arguments
// first, then move the old owner to the call. During this interval the
// slot is empty, so a guard must clean up the temporaries instead.
lab_update_local :: proc(l: ^Lab_Lowering, slot: int, t: ^Type, e: ^Expr, field: string) -> bool {
	// `m = m.put(k, m.get(k) ?? 0)`: the walk moved it out at the argument,
	// which read it last. Here the call takes it after that, so it stays.
	outer := l.updating
	l.updating = slot + 1
	op, ok := lab_call(l, e, false, moving_self = true)
	l.updating = outer
	if !ok || op.kind != .Obj do return false
	at, found := slice.linear_search(l.owned[:], slot)
	if !found do return false
	ordered_remove(&l.owned, at)
	defer inject_at(&l.owned, at, slot)
	owner := lab_add(l, {op = .Load, kind = .Obj, a = slot})
	append(&l.temps, owner)
	line := int(e.pos.line)
	key := lab_record_key(t)
	item := l.fn.calls[op.a].records[0]
	index := -1
	receiver := owner
	if field != "" {
		for f, i in t.info.fields do if f.name == field do index = i
		if index < 0 do return false
		ft := subst(t.info.fields[index].type, t.info.params, t.args)
		if lab_kind(ft) != .Obj || lab_record_key(ft) != item do return false
		take := Lab_Call{instance = aprintf("fn_detach_%s_%d", key, index), result = .Obj,
		                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
		                 args = slice.clone([]int{owner}), records = slice.clone([]string{item, key})}
		receiver = lab_shape_call(l, {.Detach, t, index, 0, "", nil}, take, line)
	} else if key != item do return false
	l.fn.calls[op.a].args[0] = receiver
	value := lab_invoke(l, op)
	if field != "" {
		put := Lab_Call{instance = aprintf("fn_replace_%s_%d", key, index), result = .Obj,
		                params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = slice.clone([]bool{true, true}),
		                args = slice.clone([]int{owner, value}), records = slice.clone([]string{key, key, item})}
		value = lab_shape_call(l, {.Replace, t, index, 0, "", nil}, put, line)
	}
	lab_take(l, value)
	lab_add(l, {op = .Store, a = slot, b = value})
	lab_end_expr(l)
	return true
}

// Compare borrowed values with the exact helper discovered for this
// representation. Never compare box addresses or accept a widening cast.
lab_object_equal :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary) -> (result: int, success: bool) {
	t := lab_body_type(l, v.left)
	right := lab_body_type(l, v.right)
	if !lab_equal_layout(t, right) do return 0, false
	if lab_interface(t) do lab_need_interface(l, t)
	a := lab_expr(l, v.left) or_return
	b := lab_expr(l, v.right) or_return
	equal := lab_shape_equal(l, t, a, b, e.pos)
	return v.op == .Eq ? equal : lab_not(l, equal), true
}

lab_shape_equal :: proc(l: ^Lab_Lowering, t: ^Type, a, b: int, pos: Pos) -> int {
	key := lab_record_key(t)
	call := Lab_Call{instance = aprintf("fn_shape_equal_%s", key), result = .Bool,
	                 records = slice.clone([]string{"", key, key}), params = slice.clone([]Lab_Kind{.Obj, .Obj}),
	                 args = slice.clone([]int{a, b}), takes = make([]bool, 2)}
	return lab_shape_call(l, {.Equal, t, 0, 0, "", nil}, call, int(pos.line))
}

lab_shape_call :: proc(l: ^Lab_Lowering, shape: Lab_Shape, call: Lab_Call, line: int) -> int {
	l.shapes[call.instance] = shape
	site := call
	site.symbol = site.instance
	append(&l.fn.calls, site)
	return lab_invoke(l, {op = .Call, kind = site.result == .Optional ? .I64 : site.result, a = len(l.fn.calls) - 1, line = line})
}

lab_unit_type :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, unit: Res_Unit) -> int {
	key := lab_record_key(t)
	call := Lab_Call{instance = aprintf("fn_unit_%s_%d", key, unit.index), result = .Obj, records = slice.clone([]string{key}), immortal = true}
	return lab_shape_call(l, {.Unit, t, unit.index, 0, "", nil}, call, int(e.pos.line))
}

lab_unit :: proc(l: ^Lab_Lowering, e: ^Expr, unit: Res_Unit) -> int {
	return lab_unit_type(l, e, lab_body_type(l, e), unit)
}

lab_tag :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if l.early do return 0, false
	if unit, ok := e.res.(Res_Unit); ok {
		return lab_add(l, {op = .Const, kind = .I64, value = i64(unit.index)}), true
	}
	id := lab_expr(l, e) or_return
	return lab_object_tag(l, lab_body_type(l, e), id, int(e.pos.line)), true
}

lab_object_tag :: proc(l: ^Lab_Lowering, t: ^Type, id, line: int) -> int {
	key := lab_record_key(t)
	call := Lab_Call{instance = aprintf("fn_tag_%s", key), result = .I64, params = slice.clone([]Lab_Kind{.Obj}),
	                 takes = make([]bool, 1), records = slice.clone([]string{"", key}), args = slice.clone([]int{id})}
	return lab_shape_call(l, {.Tag, t, 0, 0, "", nil}, call, line)
}

// `Range.length` is computed from the three fields with the checked overflow.
lab_range_length :: proc(l: ^Lab_Lowering, e: ^Expr, base_id: int, rtype: ^Type) -> int {
	key := lab_record_key(rtype)
	line := int(e.pos.line)
	call := Lab_Call{instance = aprintf("fn_range_length_%s_%d", key, line), result = .I64,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{"", key}), args = slice.clone([]int{base_id})}
	// The strict module shares helpers across files, including lines
	// with the same number. An overflow must name the actual caller.
	if l.gen.ir_only != nil do call.instance = aprintf("fn_range_length_%s_%d", gf.fc.name, line)
	return lab_shape_call(l, {.RangeLength, rtype, line, 0, "", nil}, call, line)
}

// `from..to` and `from..=to` make the same Range record the ordinary walk allocates.
lab_range_expr :: proc(l: ^Lab_Lowering, e: ^Expr, v: Range_Expr) -> (result: int, success: bool) {
	if l.early || v.from == nil || v.to == nil do return 0, false
	t := lab_body_type(l, e)
	if t == nil || t.kind != .Named || t.info != range_info do return 0, false
	inc := Expr{pos = e.pos, type = t_bool, v = Bool_Lit{value = v.inclusive}}
	fields := [3]Record_Field{
		{name = "from", value = v.from},
		{name = "to", value = v.to},
		{name = "inclusive", value = &inc},
	}
	return lab_make_record(l, e, t, fields[:], nil, false)
}

lab_record :: proc(l: ^Lab_Lowering, e: ^Expr, v: Record_Lit) -> (result: int, success: bool) {
	res, ok := e.res.(Res_Record)
	t := lab_body_type(l, e)
	if v.asks {
		if l.early || !lab_result_type(t) || t.args[1].info != refusal_info do return 0, false
		t = prune(t.args[0])
	}
	if !ok || v.rest || lab_kind(t, l.private_owner) != .Obj {
		return 0, false
	}
	if v.on_stack {
		// make_lazy already checked the renderer. In strict builds the
		// record walk discovers the closure and its captures directly.
		if l.early || t.info != template_info && t.info != html_template_info && !is_lazy_literal(t.info) || len(v.fields) != 1 ||
		   l.gen.ir_only == nil && v.fields[0].value not_in gf.fc.lab_lambdas {
			return 0, false
		}
	}
	if res.variant >= 0 {
		if l.early || v.constant || t.info != res.info do return 0, false
		if !lab_union(t) {
			variant := t.info.variants[res.variant]
			if !lab_enum(t) || len(variant.fields) != 0 || len(variant.payload) != 0 || len(v.fields) != 0 do return 0, false
			return lab_unit(l, e, new_res(Res_Unit_Data{res.info, res.variant, res.args})), true
		}
		if v.asks && (t.kind != .Variant || t.variant != res.variant) do return 0, false
		value := lab_union_construct(l, e, t, res.variant, nil, v.fields) or_return
		if v.asks do return lab_result_part(l, e, .Ok, value), true
		return value, true
	}
	if l.early && (len(res.args) != 0 || !types_equal(t, gf.fc.ret)) do return 0, false
	if t.info != res.info || len(v.fields) != len(res.info.fields) do return 0, false
	if v.constant || record_path(v) != nil do return lab_path_literal(l, e, t, v)
	return lab_make_record(l, e, t, v.fields, nil, v.asks)
}

lab_with :: proc(l: ^Lab_Lowering, e: ^Expr, v: With_Expr) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if v.asks {
		if !lab_result_type(t) || t.args[1].info != refusal_info do return 0, false
		t = prune(t.args[0])
	}
	if !l.early && !v.asks && len(v.fields) == 0 && lab_enum(t) {
		return lab_expr(l, v.base)
	}
	if !l.early && !v.asks && lab_union(t) && t.kind == .Variant do return lab_with_variant(l, e, t, v)
	from := lab_body_type(l, v.base)
	if l.early || !lab_heap_record(t) || t.info.is_mutable || !lab_heap_record(from) ||
	   from.info != t.info || len(from.args) != len(t.args) {
		return 0, false
	}
	return lab_make_record(l, e, t, v.fields, v.base, v.asks)
}

// Read a view's source or the old value in change.or(old). A floating
// field travels as bits; a wrapper around a record borrows its pointer.
lab_derived_projection :: proc(l: ^Lab_Lowering, e: ^Expr, kind: Lab_Kind) -> (result: int, success: bool) {
	v, field := e.v.(Field_Expr)
	if !field || field_optional(v) do return 0, false
	base := lab_body_type(l, v.base)
	if base == nil || !lab_heap_record(base) || c_struct_of(base) != nil do return 0, false
	if kind == .Obj do return lab_field(l, e, v, kind)
	for f, i in base.info.fields {
		if f.name == v.name && types_equal(subst(f.type, base.info.params, base.args), lab_body_type(l, e)) {
			return lab_float_field(l, e, v, base, i)
		}
	}
	return 0, false
}

// A default list of plain literals needs no enclosing substitutions.
lab_closed_list_default :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Int_Lit, Bool_Lit: return true
	case String_Lit: return len(v.parts) == 0
	case Unary:
		if v.op != .Neg do return false
		_, literal := v.value.v.(Int_Lit)
		return literal
	case List_Lit:
		for item in v.items do if !lab_closed_list_default(item) do return false
		return true
	}
	return false
}

// A default of a record with no type parameters means the same wherever it's
// used. These can't panic either, so its line isn't needed.
lab_plain_default :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> bool {
	if lab_float_type(t) && lab_float_digits(e) != "" do return true
	if ref, ok := e.res.(Res_Const); ok do return ref.binding.at_start == nil && types_equal(ref.binding.type, t)
	if inst := gf.fc.lab_calls[e]; inst != nil do return len(inst.params) == 0 && types_equal(inst.ret, t)
	return lab_literal_conversion(e)
}

lab_literal_conversion :: proc(e: ^Expr) -> bool {
	call, ok := e.v.(Call)
	if _, converts := e.res.(Res_Conversion); !ok || !converts || call.asks || len(call.args) != 1 || call.args[0].value == nil do return false
	#partial switch v in call.args[0].value.v {
	case Int_Lit: return true
	case String_Lit: return len(v.parts) == 0
	}
	return false
}

// Only defaults that the adapter can supply without evaluation or
// allocation. The ordinary walk already interned the immortal string.
lab_empty_default :: proc(l: ^Lab_Lowering, field: Record_Field, t: ^Type) -> bool {
	if !field.from_default || field.value == nil do return false
	if unit, ok := field.value.res.(Res_Unit); ok do return unit.info == option_info && unit.index == 1 && lab_ref_option(t)
	text, ok := field.value.v.(String_Lit)
	return ok && len(text.parts) == 0 && text.segments[0] == "" && types_equal(t, t_string) && "" in l.gen.literals
}

// A continuation takes the fresh record in word zero. Keep presence bits
// after this batch's fields and never split an option across two calls.
lab_record_batch :: proc(t: ^Type, start: int) -> (stop, words: int) {
	stop, words = start, start == 0 ? 0 : 1
	for stop < len(t.info.fields) {
		ft := subst(t.info.fields[stop].type, t.info.params, t.args)
		width := lab_option_type(ft) ? 2 : 1
		if words + width > LAB_MAX_ENTRY do break
		words += width
		stop += 1
	}
	return
}

lab_record_batches :: proc(l: ^Lab_Lowering, t: ^Type, all: Lab_Call, presence: []int, held, line: int) -> int {
	key := all.records[0]
	value := 0
	for start := 0; start < len(t.info.fields); {
		stop, words := lab_record_batch(t, start)
		name := aprintf("fn_batch_%s_%d", key, start)
		if held != 0 do name = aprintf("fn_read_batch_%s_%d_%d", key, start, held)
		call := Lab_Call{instance = name, result = .Obj,
		                 params = make([]Lab_Kind, words), takes = make([]bool, words), args = make([]int, words),
		                 records = make([]string, words + 1)}
		call.records[0] = key
		at := 0
		if start != 0 {
			call.params[0], call.takes[0], call.args[0], call.records[1] = .Obj, true, value, key
			at = 1
		}
		bit := at + stop - start
		for i := start; i < stop; i += 1 {
			call.params[at], call.takes[at], call.args[at] = all.params[i], all.takes[i], all.args[i]
			call.records[at+1] = all.records[i+1]
			if p := presence[i]; p != 0 {
				call.params[bit], call.args[bit] = .Bool, all.args[p]
				bit += 1
			}
			at += 1
		}
		value = lab_shape_call(l, {.Batch, t, start, held, "", nil}, call, line)
		start = stop
	}
	return value
}

lab_make_record :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, fields: []Record_Field, base: ^Expr, asks: bool) -> (result: int, success: bool) {
	info := t.info
	n := len(info.fields)
	// A sparse update needs one mask bit per field, but only the changed
	// fields count against the adapter's argument limit.
	MASK_BITS :: size_of(int) * 8 - 1
	if n > MASK_BITS && (base != nil || l.early || asks || lab_generated_reader(gf.emitting.f)) do return 0, false
	// Privacy was checked at the literal or update (including a field
	// default in its declaring package). Keep runtime layouts separate.
	ordinary := !l.early && lab_heap_record(t) && (!info.is_mutable || info.pkg == gf.emitting.f.pkg) &&
	            (!info.is_prelude || info == template_info || info == html_template_info ||
	             (info == refusal_info || info.name == "Choices" || info.name == "$Bounds") && gf.emitting.f.pkg == c.prelude) || lab_db_stream(l, t)
	external := !l.early && lab_extern_struct(t)
	change := !l.early && lab_change_body(gf.emitting.f)
	view := !l.early && lab_view_body(gf.emitting.f)
	if t.kind != .Named || info.kind != .Record || info.is_opaque && !ordinary && info != chars_info && info != graphemes_info && (l.private_owner == nil || !types_equal(t, l.private_owner)) ||
	   !info.is_tuple && (info.type_decl == nil || info.type_decl.rule != nil && !asks && !e.rule_proved && !change && !gf.in_decoder && (rule_of(info) == nil || l.gen.ir_only == nil && gf.fc.lab_rules[e].why == "")) ||
	   c_struct_of(t) != nil && !external ||
	   len(t.args) != len(info.params) {
		return 0, false
	}
	// `with` evaluates the base once, even when replacing every field.
	// Keep it live through the replacements and always construct a fresh copy.
	key := lab_record_key(t)
	source := key
	shape := Lab_Shape{.Record, t, n, 0, "", nil}
	name := aprintf("fn_make_%s", key)
	owner, first := 0, 0
	count := len(fields)
	if base != nil {
		source = lab_record_key(lab_body_type(l, base))
		owner = lab_expr(l, base) or_return
	}
	reader := !l.early && base == nil && (asks && lab_reflected_fields(gf.emitting.f) || lab_generated_reader(gf.emitting.f))
	wide := reader && n > LAB_MAX_ENTRY
	full_literal := base == nil && len(fields) == n
	if !full_literal && (base != nil && len(fields) != n || n > LAB_MAX_ENTRY && n <= MASK_BITS && !wide) {
		// Use the same sparse argument layout for wide literals and updates.
		if base == nil {
			if !ordinary || asks do return 0, false
			shape.op, shape.index = .Defaults, 0
		} else {
			first = 1
			shape.op, shape.index = .With, 0
		}
		for field, i in info.fields {
			for init in fields {
				if init.name != field.name do continue
				if base == nil && lab_empty_default(l, init, subst(field.type, info.params, t.args)) {
					count -= 1
				} else do shape.index |= 1 << uint(i)
			}
			// An omitted or updated var field has no default layout to copy.
			if field.is_var && (base != nil || shape.index & (1 << uint(i)) == 0) do return 0, false
			// A change of type arguments can move every later field.
			// Only unchanged field types may cross from the old layout.
			if base != nil && shape.index & (1 << uint(i)) == 0 {
				from := lab_body_type(l, base)
				if !types_equal(subst(field.type, info.params, from.args), subst(field.type, info.params, t.args)) do return 0, false
			}
		}
		name = aprintf("fn_%s_%s_%d", base == nil ? "defaults" : "with", key, shape.index)
		if source != key do name = aprintf("%s_from_%s", name, source)
		if shape.op == .Defaults && count > LAB_MAX_ENTRY {
			shape, count = {.Record, t, n, 0, "", nil}, n
		}
	}
	// Pass only the replacements in declaration order. The adapter copies
	// untouched fields (including inline aggregates) from the borrowed base.
	slots, presence := make([]int, n, context.temp_allocator), make([]int, n, context.temp_allocator)
	next, arity := first, first + count
	for field, i in info.fields {
		if shape.op != .Record && shape.index & (1 << uint(i)) == 0 do continue
		slots[i] = next
		next += 1
		if lab_option_type(subst(field.type, info.params, t.args)) {
			if l.early do return 0, false
			presence[i] = arity
			arity += 1
		}
	}
	if next != first + count do return 0, false
	if arity > LAB_MAX_ENTRY && (shape.op != .Record || !ordinary || base != nil || count != n) do return 0, false
	call := Lab_Call{instance = name, result = .Obj,
	                 params = make([]Lab_Kind, arity), takes = make([]bool, arity), args = make([]int, arity),
	                 records = make([]string, arity + 1)}
	call.records[0] = key
	if shape.op == .With do call.params[0], call.args[0], call.records[1] = .Obj, owner, source
	held := 0
	// Evaluate in source order, pass in declaration order. Don't transfer
	// anything until the last initializer has succeeded: a later panic
	// still owes all earlier temporaries to the enclosing expression.
	for field in fields {
		if field.value == nil do return 0, false
		at := -1
		for f, i in info.fields do if f.name == field.name do at = i
		if at < 0 do return 0, false
		if shape.op == .Defaults && shape.index & (1 << uint(at)) == 0 do continue
		ft := subst(info.fields[at].type, info.params, t.args)
		if field.from_default {
			if l.early do return 0, false
			// A default is checked in the declaring type's scope. Require
			// expressions independent of the enclosing substitutions.
			if len(t.args) != 0 || l.gen.ir_only == nil && !lab_plain_default(l, field.value, ft) do #partial switch x in field.value.v {
			case Int_Lit, Bool_Lit:
			case Float_Lit:
				// A decimal written out, as `rate: Decimal = 0.25`, is the same wherever it's used.
				if l.gen.ir_only == nil || !is_decimal(ft) || !types_equal(ft, field.value.type) do return 0, false
			case Unary:
				// A whole number below zero, as fetch's `rank: int = -1`, is a literal as any other.
				if _, whole := x.value.v.(Int_Lit); whole && x.op == .Neg && types_equal(ft, field.value.type) do break
				// And one below zero, `-1.5`.
				_, digits := x.value.v.(Float_Lit)
				if l.gen.ir_only == nil || x.op != .Neg || !digits || !is_decimal(ft) || !types_equal(ft, field.value.type) do return 0, false
			case String_Lit: if len(x.parts) != 0 do return 0, false
			case List_Lit:
				if len(x.items) == 0 do break
				if !lab_result_closed(field.value.type) do return 0, false
				for item in x.items do if !lab_closed_list_default(item) do return 0, false
			case Lambda:
				if !lab_closure_type(ft) do return 0, false
				if l.gen.ir_only != nil {
					fn, ok := field.value.res.(Res_Lambda)
					if !ok || len(fn.captures) != 0 || !lab_result_closed(field.value.type) do return 0, false
				} else if field.value not_in gf.fc.lab_lambdas do return 0, false
			case Ident, Field_Expr, Dot_Name:
				if _, constant := field.value.res.(Res_Const); constant && lab_simple_type(ft) && types_equal(ft, field.value.type) do break
				_, is_fn := field.value.res.(Res_Fn)
				if is_fn && (l.gen.ir_only != nil || field.value in gf.fc.lab_thunks) && lab_result_closed(field.value.type) {
					break
				}
				unit, ok := field.value.res.(Res_Unit)
				if !ok do return 0, false
				if unit.info == option_info && unit.index == 1 do break
				if !lab_union(ft) && !lab_enum(ft) || ft.info != unit.info do return 0, false
			case Call:
				closed := l.gen.ir_only != nil && types_equal(ft, field.value.type) && lab_empty_collection_default(field.value)
				// In strict builds a default call inside a nested record isn't
				// reached by the body's explicit calls first. Discover this
				// closed nullary call here, with no template substitutions.
				if l.gen.ir_only != nil && gf.fc.lab_calls[field.value] == nil {
					if callee, ok := field.value.res.(Res_Call); ok && callee.f != nil && callee.f.decl != nil &&
					   callee.f.decl.body != nil && !callee.f.decl.reads_types && !callee.f.has_self &&
					   callee.receiver == nil && len(callee.from) == 0 && len(callee.to) == 0 && len(callee.slots) == 0 {
						lab_ir_callee(l, field.value, callee)
					}
				}
				// A closed nullary default has just one discovered instance,
				// independent of the type arguments of the enclosing reader.
				if callee := gf.fc.lab_calls[field.value]; callee != nil && len(callee.from) == 0 &&
				   len(callee.params) == 0 && lab_simple_type(ft) && types_equal(callee.ret, ft) {
					closed = true
				}
				// A default Some("...") needs no substitutions either.
				if !closed {
					if some, ok := field.value.res.(Res_Variant_Call); ok && some.info == option_info &&
					   some.index == 0 && len(some.slots) == 1 && some.slots[0] != nil {
						if types_equal(ft, option_of(t_string)) {
							text, literal := some.slots[0].v.(String_Lit)
							if !literal || len(text.parts) != 0 do return 0, false
							closed = true
						} else if lab_option_type(ft) && lab_option_word(ft.args[0]) &&
						          types_equal(lab_body_type(l, some.slots[0]), ft.args[0]) {
							#partial switch a in some.slots[0].v {
							case Int_Lit, Bool_Lit, Char_Lit: closed = true
							case Unary:
								if a.op == .Neg {
									if _, literal := a.value.v.(Int_Lit); literal do closed = true
								}
							}
						}
					}
				}
				// Strictly, a wrapper around a list of plain literals, as `Tags([])`, is the same wherever it's used too.
				if !closed && l.gen.ir_only != nil && !x.asks && len(x.args) == 1 && x.args[0].value != nil && lab_result_closed(field.value.type) {
					if _, conversion := field.value.res.(Res_Conversion); conversion {
						if list, is_list := x.args[0].value.v.(List_Lit); is_list {
							closed = true
							for item in list.items do closed = closed && lab_closed_list_default(item)
						}
					}
				}
				// A concrete, single integer literal in a wrapper constructor
				// or a Duration factory cannot change across instantiations.
				if !closed {
					if len(x.args) != 1 || !lab_number_type(field.value.type) do return 0, false
					if _, literal := x.args[0].value.v.(Int_Lit); !literal do return 0, false
					if _, conversion := field.value.res.(Res_Conversion); !conversion {
						call, ok := field.value.res.(Res_Call)
						if !ok || !lab_duration_location(call.f) do return 0, false
					}
				}
			case Record_Lit:
				// E.g. Route.policy = Policy {}. Its own defaults pass
				// through these same checks; no caller substitutions apply.
				if len(lab_body_type(l, field.value).args) != 0 do return 0, false
				for nested in x.fields do if !nested.from_default do return 0, false
			case: return 0, false
			}
		}
		index := slots[at]
		if call.params[index] != .Void do return 0, false
		// A default that's one of a set's members, as s3's `body: fetch.Body = ""`, keeps its own type, which lab_set_expr widens.
		set_member := field.from_default && l.gen.ir_only != nil && lab_reply_set(ft) && lab_result_member(ft, lab_body_type(l, field.value)) >= 0
		if field.from_default && !set_member && !types_equal(lab_body_type(l, field.value), ft) {
			if !lab_result_closed(ft) do return 0, false
			l.default_types[field.value] = ft
		}
		kind := lab_kind(ft, l.private_owner)
		actual := lab_body_type(l, field.value)
		if field.from_default {
			if unit, ok := field.value.res.(Res_Unit); ok && (lab_union(ft) || lab_enum(ft)) && unit.info == ft.info {
				call.params[index], call.args[index], call.takes[index] = .Obj, lab_unit_type(l, field.value, ft, unit), true
				if kind == .Obj do call.records[index + 1] = lab_record_key(ft)
				continue
			}
		}
		if (view || change) && (lab_float_type(ft) || lab_wrapped_record(ft)) {
			if !types_equal(ft, actual) do return 0, false
			kind = lab_float_type(ft) ? .I64 : .Obj
			call.params[index], call.takes[index] = kind, kind == .Obj
			if kind == .Obj do call.records[index+1] = lab_record_key(ft)
			if _, projected := field.value.v.(Field_Expr); view && projected {
				call.args[index] = lab_derived_projection(l, field.value, kind) or_return
			} else if view {
				// What one of the view's methods gives, as OpenAPI's `amount`: it's called on the value, as anywhere else.
				if kind != .I64 do return 0, false
				call.args[index] = lab_float_value(l, field.value) or_return
			} else {
				if l.gen.ir_only != nil {
					if res, ok := field.value.res.(Res_Call); ok do lab_ir_callee(l, field.value, res)
				}
				inst := gf.fc.lab_calls[field.value]
				if inst == nil || !lab_change_field(inst) do return 0, false
				op := lab_call(l, field.value, false) or_return
				call.args[index] = lab_invoke(l, op)
			}
			continue
		}
		if !l.early && lab_closure_type(ft) {
			if !lab_closure_type(actual) do return 0, false
			id := lab_expr(l, field.value) or_return
			if !types_equal(ft, actual) do id = lab_closure_convert(l, field.value, id, actual, ft) or_return
			call.params[index], call.args[index], call.takes[index] = .Obj, id, true
			call.records[index+1] = lab_record_key(ft)
			continue
		}
		if !l.early && lab_char_type(ft) {
			if !types_equal(ft, actual) do return 0, false
			call.params[index] = .I64
			call.args[index] = lab_char_value(l, field.value) or_return
			continue
		}
		if !l.early && lab_float_word(ft) {
			if !types_equal(ft, actual) && !(lab_float_type(ft) && lab_float_type(actual)) do return 0, false
			call.params[index] = .I64
			call.args[index] = lab_float_value(l, field.value) or_return
			continue
		}
		if external && lab_float_array(ft) {
			if !types_equal(ft, actual) do return 0, false
			call.params[index], call.takes[index] = .Obj, true
			call.records[index+1] = lab_record_key(ft)
			call.args[index] = lab_extern_array(l, field.value) or_return
			continue
		}
		if reader {
			if !lab_decoded_argument(l, &call, index, field.value, ft) do return 0, false
			if call.params[index] != .Void {
				if call.params[index] == .Obj do held |= 1 << uint(at)
				continue
			}
		}
		if lab_set_option(ft) || !l.early && lab_atom_cell(t, l.private_owner) && lab_result_option(ft) {
			if !types_equal(ft, actual) do return 0, false
			append(&l.held_types, ft)
			call.params[index], call.records[index+1] = .Obj, lab_record_key(ft)
			call.args[index] = lab_expr(l, field.value) or_return
			continue
		}
		if !l.early && lab_char_type(ft) && types_equal(ft, actual) {
			call.params[index] = .I64
			call.args[index] = lab_char_value(l, field.value) or_return
			continue
		}
		if !l.early && lab_number_type(ft) && types_equal(ft, actual) {
			call.params[index] = .I64
			call.args[index] = lab_number_value(l, field.value, ft) or_return
			continue
		}
		if !l.early && lab_json_wrapper(ft) {
			if !types_equal(ft, actual) do return 0, false
			id := lab_expr(l, field.value) or_return
			append(&l.held_types, ft)
			call.params[index], call.args[index], call.records[index+1] = .Obj, id, lab_record_key(ft)
			continue
		}
		if !l.early && lab_char_type(ft) {
			call.params[index] = .I64
			call.args[index] = lab_char_value(l, field.value) or_return
			continue
		}
		if !l.early && lab_held_wrapper(ft) {
			if !types_equal(ft, actual) do return 0, false
			id := lab_expr(l, field.value) or_return
			append(&l.held_types, ft)
			call.params[index], call.args[index], call.records[index+1] = .Obj, id, lab_record_key(ft)
			continue
		}
		// A by-value field copies its active payload out of a borrowed
		// box. The owner of the box survives the other initializers.
		if !l.early && lab_result_inner(ft) {
			id: int
			if lab_reply_set(ft) {
				id = lab_set_expr(l, field.value, ft) or_return
			} else {
				id = lab_expr(l, field.value) or_return
				if lab_boxed_number(ft) {
					if !types_equal(ft, actual) do return 0, false
				} else if lab_interface(ft) {
					id = lab_interface_coerce(l, field.value, id, ft) or_return
				} else do id = lab_result_coerce(l, field.value, id, ft) or_return
			}
			append(&l.held_types, ft)
			call.params[index], call.args[index], call.records[index+1] = .Obj, id, lab_record_key(ft)
			continue
		}
		if !l.early && lab_nullable(ft) {
			if !types_equal(ft, actual) do return 0, false
			id := lab_ref_value(l, field.value) or_return
			call.params[index], call.args[index], call.takes[index] = .Obj, id, true
			call.records[index+1] = lab_record_key(ft)
			continue
		}
		if !l.early && lab_field_option(ft) {
			// The inactive payload never crosses the ABI.
			unit, none := field.value.res.(Res_Unit)
			if !none || unit.info != option_info || unit.index != 1 do return 0, false
			call.params[index] = .I64
			call.args[index] = lab_add(l, {op = .Const, kind = .I64, value = 1})
			continue
		}
		if !l.early && lab_unit_param(ft) && types_equal(ft, actual) {
			call.params[index] = .I64
			call.args[index] = lab_expr(l, field.value) or_return
			continue
		}
		if bit := presence[at]; bit != 0 {
			if !types_equal(ft, actual) do return 0, false
			opt := lab_option(l, field.value) or_return
			call.params[index], call.args[index] = .I64, opt.value
			call.params[bit], call.args[bit] = .Bool, opt.present
			continue
		}
		if field.from_default {
			if unit, ok := field.value.res.(Res_Unit); ok && (lab_union(ft) || lab_enum(ft)) && unit.info == ft.info {
				key := lab_record_key(ft)
				unit_call := Lab_Call{instance = aprintf("fn_unit_%s_%d", key, unit.index), result = .Obj,
				                     records = slice.clone([]string{key}), immortal = true}
				id := lab_shape_call(l, {.Unit, ft, unit.index, 0, "", nil}, unit_call, int(field.value.pos.line))
				call.params[index], call.args[index], call.takes[index] = .Obj, id, true
				call.records[index + 1] = key
				continue
			}
		}
		if kind == .Void || kind == .Optional || kind != lab_kind(actual, l.private_owner) do return 0, false
		if kind == .Obj {
			if !lab_same_object(ft, actual) {
				return 0, false
			}
			call.records[index + 1] = lab_record_key(ft)
		}
		id := lab_expr(l, field.value) or_return
		call.params[index], call.args[index], call.takes[index] = kind, id, lab_reference(kind)
	}
	if held != 0 {
		shape.op, shape.index = .ReadRecord, held
		call.instance = aprintf("fn_read_record_%s_%d", key, held)
	}
	value: int
	if arity > LAB_MAX_ENTRY {
		// There are no more user expressions between these calls. Each
		// adapter only initializes fresh storage and returns its owner.
		value = lab_record_batches(l, t, call, presence, held, int(e.pos.line))
	} else do value = lab_shape_call(l, shape, call, int(e.pos.line))
	// Reflected construction still asks when the concrete type has no rule.
	if asks && (info.is_tuple || info.type_decl.rule == nil) do return lab_result_part(l, e, .Ok, value), true
	if asks do return lab_check_rule(l, e, t, value)
	// A ruled record literal keeps the ordinary constructor's panic check
	// when its rule wasn't proved while the program was built.
	if !change && !gf.in_decoder && !e.rule_proved && info.type_decl != nil && rule_of(info) != nil {
		if l.gen.ir_only != nil do return lab_ir_check_value(l, e, t, value)
		if gf.fc.lab_rules[e].why == "" do return 0, false
		return lab_check_rule(l, e, t, value)
	}
	return value, true
}

// A chain off a local or parameter reads the same place again at the
// assignment, as borrow() spells the chain out each time.
lab_stable_place :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Ident:
		local, ok := e.res.(Res_Local)
		return ok && !local.binding.boxed
	case Field_Expr:
		return !field_optional(v) && !chain_is_optional(e) && lab_stable_place(v.base)
	}
	return false
}

// Move the old field out only after the RHS has succeeded. The setter
// takes the replacement and returns the previous value for ordinary IR
// cleanup, including when both name the very same object.
lab_exchange :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr) -> bool {
	if l.early || field_optional(target) do return false
	base := lab_body_type(l, target.base)
	if lab_kind(base, l.private_owner) != .Obj || base.kind != .Named || base.info.kind != .Record ||
	   !base.info.is_mutable || c_struct_of(base) != nil ||
	   base.info.is_opaque && !lab_db_stream(l, base) && (base.info.is_prelude || !lab_heap_record(base)) {
		return false
	}
	index := -1
	for f, i in base.info.fields do if f.name == target.name && f.is_var do index = i
	if index < 0 do return false
	t := subst(base.info.fields[index].type, base.info.params, base.args)
	if target.name == "tokens" && lab_pool_state(base) do return lab_pool_tokens(l, v, target, base, t, index)
	kind := lab_kind(t)
	if lab_ref_option(t) do kind = .Obj
	if lab_atom_cell(base, l.private_owner) && target.name == "value" && (kind == .Void || kind == .Optional) {
		if !types_equal(t, base.args[0]) do return false
		return lab_atom_store(l, v, target, base, index)
	}
	if lab_ref_option(t) || lab_interface_option(t) || lab_held_option(t) || lab_option_type(t) {
		if v.op != .Set || !types_equal(t, lab_body_type(l, v.value)) do return false
		if lab_interface_option(t) do lab_need_interface(l, t)
		return lab_option_exchange(l, v, target, base, t, index)
	}
	if l.gen.ir_only != nil && (lab_decimal_type(t) || lab_result_type(t) || lab_reply_set(t) || lab_held_wrapper(t)) do return lab_held_exchange(l, v, target, base, t, index)
	if lab_float_type(t) do return lab_float_exchange(l, v, target, base, index)
	if lab_exchanged_word(l, v, t) do return lab_word_exchange(l, v, target, base, t, index)
	if v.op == .Set && kind == .Obj && lab_stable_place(target.base) {
		if e, field := lab_update_receiver(v); e != nil && field == "" && lab_moves_receiver(l, e, t) {
			return lab_exchange_update(l, v, target, base, t, index, e)
		}
	}
	// An assignment's target needn't have an expression type. The field
	// declaration on its concrete base is authoritative, as in emit_assign.
	actual := lab_body_type(l, v.value)
	actual_kind := lab_kind(actual)
	if lab_ref_option(actual) do actual_kind = .Obj
	// A nominal int, as gooey's `Color(int)`, is set as the word it holds: one of its own type, so its rule was asked where it was made.
	if kind == .Void && v.op == .Set && lab_nominal_int(t) && types_equal(t, actual) do kind, actual_kind = .I64, .I64
	if kind == .Void || kind == .Optional || kind != actual_kind do return false
	closure_target := lab_closure_type(t) && lab_closure_type(actual)
	if kind == .Obj {
		if lab_ref_option(t) {
			if !lab_ref_option(actual) || lab_record_key(t) != lab_record_key(actual) do return false
		} else if !closure_target && !lab_same_object(t, actual) do return false
	}
	op: Lab_Opcode
	#partial switch v.op {
	case .Set:
	case .Add: op = .Add
	case .Sub: op = .Sub
	case .Mul: op = .Mul
	case: return false
	}
	if op != .Unset {
		// borrow() leaves a chain of fields as a place, which the RHS
		// could redirect. Don't snapshot that chain before evaluating it.
		if _, chain := target.base.v.(Field_Expr); chain && !lab_stable_place(target.base) do return false
		if kind != .I64 do return false
	}
	deferred := false
	if _, chain := target.base.v.(Field_Expr); chain && lab_stable_place(target.base) do deferred = true
	owner, ok := -1, true
	if !deferred do owner, ok = lab_expr(l, target.base)
	if !ok do return false
	value, valid := lab_expr(l, v.value)
	if !valid do return false
	if closure_target && !types_equal(t, actual) {
		value = lab_closure_convert(l, v.value, value, actual, t) or_return
	}
	if deferred {
		owner, ok = lab_expr(l, target.base)
		if !ok do return false
	}
	key := lab_record_key(base)
	line := int(v.target.pos.line)
	if op != .Unset {
		// The RHS can modify this very field through an alias. Read it
		// only now, from the already evaluated receiver.
		old := lab_project(l, owner, {owner = key, member = lab_member(target.name), result = kind, mutable = true})
		if l.gen.tasks {
			lab_checked_store(l, key, lab_op_names[op], owner, old, value, line)
			lab_end_expr(l)
			return true
		}
		value = lab_add(l, {op = op, kind = kind, a = old, b = value, line = line})
	}
	field_key := kind == .Obj ? lab_record_key(t) : ""
	call := Lab_Call{
		instance = aprintf("fn_exchange_%s_%d", key, index), result = kind,
		params = slice.clone([]Lab_Kind{.Obj, kind}), takes = slice.clone([]bool{false, lab_reference(kind)}),
		args = slice.clone([]int{owner, value}), records = slice.clone([]string{field_key, key, field_key}),
	}
	lab_shape_call(l, {.Exchange, base, index, 0, "", nil}, call, line)
	lab_end_expr(l)
	return true
}

// Whether `e`, a `List.add`, `Map.put` or the like whose receiver is the place it's assigned to (lab_update_receiver), can be given
// the receiver to keep, as lab_call's `moving_self` does: a receiver of the type it gives back, which it isn't lent.
lab_moves_receiver :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> bool {
	res, ok := e.res.(Res_Call)
	return ok && res.receiver != nil && res.f.has_self && !param_borrowed(res.f, 0) && lab_kind(t) == .Obj &&
	       types_equal(t, lab_body_type(l, e)) && types_equal(t, lab_body_type(l, res.receiver))
}

// `s.items = s.items.add(x)` on a `var` field, as stock's `replaces_receiver` (ownership.odin) has it: the receiver is read, the
// arguments are worked out, and then the field lets go of the receiver if it still holds it, so the call has the only reference and
// changes the list in place rather than copying it. The field is empty until the exchange puts the result back; the call runs no
// Sloppy, so nothing sees it empty, and a panic in between leaves it empty, as stock's does.
lab_exchange_update :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base, t: ^Type, index: int, e: ^Expr) -> bool {
	res := e.res.(Res_Call)
	owner := lab_expr(l, target.base) or_return
	receiver := lab_expr(l, res.receiver) or_return
	op := lab_call(l, e, false, moving_self = true) or_return
	key, item := lab_record_key(base), lab_record_key(t)
	if op.kind != .Obj || l.fn.calls[op.a].records[0] != item || l.fn.code[receiver].kind != .Obj do return false
	line := int(v.target.pos.line)
	let_go := Lab_Call{instance = aprintf("fn_letgo_%s_%d", key, index), result = .I64,
	                   params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = make([]bool, 2),
	                   args = slice.clone([]int{owner, receiver}), records = slice.clone([]string{"", key, item})}
	lab_shape_call(l, {.LetGo, base, index, 0, "", nil}, let_go, line)
	l.fn.calls[op.a].args[0] = receiver
	value := lab_invoke(l, op)
	call := Lab_Call{
		instance = aprintf("fn_exchange_%s_%d", key, index), result = .Obj,
		params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = slice.clone([]bool{false, true}),
		args = slice.clone([]int{owner, value}), records = slice.clone([]string{item, key, item}),
	}
	lab_shape_call(l, {.Exchange, base, index, 0, "", nil}, call, line)
	lab_end_expr(l)
	return true
}

// A double travels as its bits. Float arithmetic can't fail, so even a
// compound assignment is a read, a pure operation and the ordinary setter.
lab_float_exchange :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base: ^Type, index: int) -> bool {
	if !lab_float_type(lab_body_type(l, v.value)) do return false
	name, format: string
	#partial switch v.op {
	case .Set:
	case .Add: name, format = lab_float_arithmetic(.Add)
	case .Sub: name, format = lab_float_arithmetic(.Sub)
	case .Mul: name, format = lab_float_arithmetic(.Mul)
	case .Div: name, format = lab_float_arithmetic(.Div)
	case .Rem: name, format = lab_float_arithmetic(.Rem)
	case: return false
	}
	_, chain := target.base.v.(Field_Expr)
	deferred := chain && lab_stable_place(target.base)
	// As in lab_exchange: the right side could redirect an unstable chain.
	if name != "" && chain && !deferred do return false
	owner, value: int
	ok: bool
	if !deferred {
		owner, ok = lab_expr(l, target.base)
		if !ok do return false
	}
	value, ok = lab_float_value(l, v.value)
	if !ok do return false
	if deferred {
		owner, ok = lab_expr(l, target.base)
		if !ok do return false
	}
	if name != "" {
		// The right side may have changed this field. Read it only now.
		old := lab_option_projection(l, v.target.pos, owner, base, index, t_float)
		value = lab_float_call(l, v.target.pos, name, format, .I64, {old, value})
	}
	key := lab_record_key(base)
	call := Lab_Call{
		instance = aprintf("fn_exchange_%s_%d", key, index), result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, .I64}), takes = make([]bool, 2),
		args = slice.clone([]int{owner, value}), records = slice.clone([]string{"", key, ""}),
	}
	lab_shape_call(l, {.Exchange, base, index, 0, "", nil}, call, int(v.target.pos.line))
	lab_end_expr(l)
	return true
}

// `r.total = y` and `r.total += y` of a field that's held in a box here and laid out in the record, as a `Decimal` and a `Result` are.
lab_held_exchange :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base, t: ^Type, index: int) -> bool {
	_, chain := target.base.v.(Field_Expr)
	deferred := chain && lab_stable_place(target.base)
	if v.op != .Set && chain && !deferred do return false // as in lab_word_exchange
	owner := -1
	if !deferred do owner = lab_expr(l, target.base) or_return
	value := lab_update_value(l, v, t) or_return
	if deferred do owner = lab_expr(l, target.base) or_return
	append(&l.held_types, t)
	if v.op != .Set do value = lab_updated(l, v, t, lab_option_projection(l, v.target.pos, owner, base, index, t), value) or_return
	key := lab_record_key(base)
	call := Lab_Call{
		instance = aprintf("fn_option_store_%s_%d", key, index), result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = make([]bool, 2),
		args = slice.clone([]int{owner, value}), records = slice.clone([]string{"", key, lab_record_key(t)}),
	}
	lab_shape_call(l, {.OptionStoreHeld, base, index, 0, "", nil}, call, int(v.target.pos.line))
	lab_end_expr(l)
	return true
}

// Whether a field is set, or updated, by lab_word_exchange: in a strict build, a number that isn't an `int`, and an `int` by the operators
// lab_exchange has no checked store for.
lab_exchanged_word :: proc(l: ^Lab_Lowering, v: Assign_Stmt, t: ^Type) -> bool {
	if l.gen.ir_only == nil do return false
	if types_equal(t, t_int) do return v.op != .Set && v.op != .Add && v.op != .Sub && (v.op != .Mul || l.gen.tasks)
	return lab_float_word(t) || lab_char_type(t) || lab_number_type(t) && !(v.op == .Set && lab_nominal_int(t) && types_equal(t, lab_body_type(l, v.value)))
}

// `r.a = y` and `r.a op= y` of a number's field that's a word here and as wide as its type in the record. What's checked is checked before the
// field changes, so one that doesn't fit leaves it as it was.
lab_word_exchange :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base, t: ^Type, index: int) -> bool {
	_, chain := target.base.v.(Field_Expr)
	deferred := chain && lab_stable_place(target.base)
	// As in lab_exchange: the right side could redirect an unstable chain.
	if v.op != .Set && chain && !deferred do return false
	owner := -1
	if !deferred do owner = lab_expr(l, target.base) or_return
	value := lab_update_value(l, v, t) or_return
	if deferred do owner = lab_expr(l, target.base) or_return
	key := lab_record_key(base)
	if v.op != .Set {
		// The right side may have changed this field. Read it only now.
		old := lab_float_word(t) || lab_f32_type(t) ? lab_option_projection(l, v.target.pos, owner, base, index, t) :
		       lab_project(l, owner, {owner = key, member = lab_member(target.name), result = .I64, mutable = true})
		value = lab_updated(l, v, t, old, value) or_return
	}
	call := Lab_Call{
		instance = aprintf("fn_exchange_%s_%d", key, index), result = .I64,
		params = slice.clone([]Lab_Kind{.Obj, .I64}), takes = make([]bool, 2),
		args = slice.clone([]int{owner, value}), records = slice.clone([]string{"", key, ""}),
	}
	lab_shape_call(l, {.Exchange, base, index, 0, "", nil}, call, int(v.target.pos.line))
	lab_end_expr(l)
	return true
}

// Evaluate the record before the new option, then replace the field. A
// nullable pointer moves straight into the field; a held option copies its
// boxed C value and retains the active member; a scalar option writes both
// inline words. The old value is released only after the new one is ready.
lab_option_exchange :: proc(l: ^Lab_Lowering, v: Assign_Stmt, target: Field_Expr, base, t: ^Type, index: int) -> bool {
	deferred := false
	if _, chain := target.base.v.(Field_Expr); chain && lab_stable_place(target.base) do deferred = true
	owner, ok := -1, true
	if !deferred do owner, ok = lab_expr(l, target.base)
	if !ok do return false
	key := lab_record_key(base)
	line := int(v.target.pos.line)
	if lab_ref_option(t) || lab_interface_option(t) {
		value, valid := lab_expr(l, v.value)
		if !valid do return false
		if deferred {
			owner, ok = lab_expr(l, target.base)
			if !ok do return false
		}
		call := Lab_Call{
			instance = aprintf("fn_option_store_%s_%d", key, index), result = .I64,
			params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = slice.clone([]bool{false, true}),
			args = slice.clone([]int{owner, value}), records = slice.clone([]string{"", key, lab_record_key(t)}),
		}
		lab_shape_call(l, {lab_interface_option(t) ? .OptionStoreInterface : .OptionStoreRef, base, index, 0, "", nil}, call, line)
	} else if lab_held_option(t) {
		append(&l.held_types, t)
		value, valid := lab_expr(l, v.value)
		if !valid do return false
		if deferred {
			owner, ok = lab_expr(l, target.base)
			if !ok do return false
		}
		call := Lab_Call{
			instance = aprintf("fn_option_store_%s_%d", key, index), result = .I64,
			params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = slice.clone([]bool{false, false}),
			args = slice.clone([]int{owner, value}), records = slice.clone([]string{"", key, lab_record_key(t)}),
		}
		lab_shape_call(l, {.OptionStoreHeld, base, index, 0, "", nil}, call, line)
	} else {
		opt, valid := lab_option(l, v.value)
		if !valid do return false
		if deferred {
			owner, ok = lab_expr(l, target.base)
			if !ok do return false
		}
		call := Lab_Call{
			instance = aprintf("fn_option_store_%s_%d", key, index), result = .I64,
			params = slice.clone([]Lab_Kind{.Obj, .I64, .Bool}), takes = make([]bool, 3),
			args = slice.clone([]int{owner, opt.value, opt.present}), records = slice.clone([]string{"", key, "", ""}),
		}
		lab_shape_call(l, {.OptionStorePair, base, index, 0, "", nil}, call, line)
	}
	lab_end_expr(l)
	return true
}

// An obj is a pointer at the ABI boundary, but the verifier must distinguish
// different layouts even for calls between lowered functions. When there is
// an object, give the key of the result followed by those of the parameters.
lab_records :: proc(inst: ^Instance, params: []Lab_Kind, result: Lab_Kind) -> (keys: []string) {
	if result == .Obj {
		keys = make([]string, 1 + len(params))
		keys[0] = lab_record_key(inst.ret)
	}
	at := 1
	for t in inst.params {
		// Follow the actual wire signature. An Option<Result> argument
		// is boxed, but isSome/isNone receive only its bool tag.
		if params[at-1] == .Obj {
			if keys == nil do keys = make([]string, 1 + len(params))
			keys[at] = lab_record_key(t)
		}
		at += lab_option_type(t) ? 2 : 1
	}
	return
}

Lab_Field :: struct {
	owner, member: string,
	result: Lab_Kind,
	record: string,
	mutable: bool,
}

// A field projection reads the owner's concrete layout. Strict IR declares a
// layout only when lowering requires it, so a record reached just as a
// parameter (including a generic caller's substituted type) must be asked for
// before its field key is handed to the emitter.
lab_field_layout :: proc(l: ^Lab_Lowering, t: ^Type) -> bool {
	if l.gen.ir_only == nil do return true
	return lab_ir_require(l.gen, t)
}

Lab_Store_Entry :: struct {
	symbol, location: string,
	offset:           int,
	subtract:         bool,
}

lab_field :: proc(l: ^Lab_Lowering, e: ^Expr, v: Field_Expr, kind: Lab_Kind) -> (result: int, success: bool) {
	base := lab_body_type(l, v.base)
	if lab_kind(base, l.private_owner) != .Obj do return 0, false
	field, ok := find_field(base, v.name)
	if !ok || !types_equal(field.type, lab_body_type(l, e)) do return 0, false
	if !lab_field_layout(l, base) do return 0, false
	a := lab_expr(l, v.base) or_return
	get := Lab_Field{owner = lab_record_key(base), member = lab_member(v.name), result = kind, mutable = field.is_var}
	if kind == .Obj do get.record = lab_record_key(field.type)
	return lab_project(l, a, get), true
}

// Snapshot inline fields before another argument can mutate them. In an
// Atom this must copy the active owner or float bits before $atomReadDone.
lab_option_field :: proc(l: ^Lab_Lowering, e: ^Expr, field: Field_Expr, tag_only := false) -> (result: int, success: bool) {
	if l.early do return 0, false
	base, t := lab_body_type(l, field.base), lab_body_type(l, e)
	if w := lab_wrapped_option(base); w != nil && reads_held(base, field.name) {
		if tag_only || !types_equal(t, w) do return 0, false
		return lab_expr(l, field.base)
	}
	if lab_held_wrapper(base) && reads_held(base, field.name) && !field_optional(field) && !chain_is_optional(field.base) {
		if tag_only || !types_equal(t, lab_wrapper_base(base)) do return 0, false
		id := lab_expr(l, field.base) or_return
		// A held wrapper stores both the option tag and its payload.
		// The expression for the payload instead uses a nullable pointer.
		if l.gen.ir_only != nil && lab_ref_option(t) do return lab_json_payload(l, id, base, t, e.pos)
		return id, l.fn.code[id].kind == .Obj
	}
	base_type := base
	// A chain projects from a nullable record. An already optional field
	// stays flat; a required field supplies Some whenever the base exists.
	receiver := base
	lift := field_optional(field) || chain_is_optional(field.base)
	if !lift && !tag_only && lab_union(base) do return lab_variant_field(l, e, field, base)
	if lift {
		if tag_only do return 0, false
		// `Port?.value`: a held scalar option carries its payload in a box. The
		// checked field reads the one-value wrapper's underlying value, so lift
		// it as a fresh scalar option with the same presence tag.
		if lab_held_option(base) {
			inner := prune(base.args[0])
			if lab_nominal_int(inner) && reads_held(inner, field.name) && lab_option_type(t) &&
			   lab_kind(t.args[0]) == .I64 {
				owner := lab_expr(l, field.base) or_return
				key := lab_record_key(base)
				call := Lab_Call{instance = aprintf("fn_lift_held_%s_%s_%d", key, gf.fc.name, len(l.fn.calls)),
				                 result = .Optional, params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
				                 args = slice.clone([]int{owner}), records = slice.clone([]string{"", key})}
				return lab_shape_call(l, {.LiftHeld, base, 0, 0, "", nil}, call, int(e.pos.line)), true
			}
		}
		// `Price?.value` for a one-value type over a decimal: both options are
		// held boxes of the tag and the decimal, so the box is shared as the other.
		if lab_held_option(base) && lab_held_option(t) {
			inner := prune(base.args[0])
			if !is_decimal(inner) && lab_decimal_type(inner) && reads_held(inner, field.name) &&
			   types_equal(prune(t.args[0]), lab_wrapper_base(inner)) {
				owner := lab_expr(l, field.base) or_return
				return lab_ref_cast(l, e, base, t, owner), true
			}
		}
		// `Ratio?.value` for a one-value type over a float: both options are a tag and a double, so the box is shared as the other.
		if l.gen.ir_only != nil && lab_float_option(base) && lab_float_option(t) && !lab_float_type(prune(base.args[0])) &&
		   reads_held(prune(base.args[0]), field.name) && lab_float_type(prune(t.args[0])) {
			owner := lab_expr(l, field.base) or_return
			return lab_ref_cast(l, e, base, t, owner), true
		}
		// `Port?.v` of one over a `u8`, an `f32` or another number that isn't an `int`: both options are a tag and that number.
		if l.gen.ir_only != nil && lab_held_option(base) && lab_held_option(t) && lab_number_type(prune(base.args[0])) &&
		   reads_held(prune(base.args[0]), field.name) && types_equal(prune(t.args[0]), prune(lab_wrapper_base(prune(base.args[0])))) {
			owner := lab_expr(l, field.base) or_return
			return lab_ref_cast(l, e, base, t, owner), true
		}
		// `union?` with a field every member has, as `either(true)?.name`.
		if lab_set_option(base) && lab_ref_option(t) {
			if l.gen.ir_only != nil do return lab_set_field(l, e, field, base)
			inner := prune(base.args[0])
			if inner.kind != .Set || !lab_reply_set(inner) do return 0, false
			members := lab_result_members(inner)
			if len(members) == 0 do return 0, false
			field_index := -1
			ft: ^Type
			for m in members {
				m := prune(m)
				if m.kind != .Named || m.info.kind != .Record do return 0, false
				found := -1
				for f, i in m.info.fields do if f.name == field.name do found = i
				if found < 0 || field_index >= 0 && found != field_index do return 0, false
				field_index = found
				this := subst(m.info.fields[found].type, m.info.params, m.args)
				if ft == nil do ft = this
				else if !types_equal(ft, this) do return 0, false
			}
			if ft == nil || !types_equal(t, option_of(ft)) || !lab_ref_option(t) do return 0, false
			owner := lab_expr(l, field.base) or_return
			return lab_option_projection(l, e.pos, owner, base_type, field_index, t, true), true
		}
		if !lab_ref_option(base) || !lab_option_type(t) && !lab_ref_option(t) && !lab_numeric_option(t) do return 0, false
		base = prune(base.args[0])
	}
	// A one-value string type's held field is itself, so an optional chain
	// through it keeps the same nullable payload pointer.
	if lift && (lab_string_wrapper(base) || lab_heap_wrapper(base)) && reads_held(base, field.name) {
		if !lab_ref_option(t) || !types_equal(lab_wrapper_base(base), prune(t.args[0])) do return 0, false
		from := lab_body_type(l, field.base)
		if !lab_ref_option(from) do return 0, false
		owner := lab_ref_value(l, field.base) or_return
		return lab_ref_cast(l, e, from, t, owner), true
	}
	// An optional chain through a known union variant projects its field
	// only when the option is present. The nullable pointer is the variant
	// object itself, so the lifted field keeps the same C layout.
	if lift && base != nil && base.kind == .Variant && lab_union(base) {
		v := base.info.variants[base.variant]
		for i in 0 ..< len(v.fields) + len(v.payload) {
			part := lab_variant_part(base, i)
			if part.name != field.name do continue
			ft := subst(part.type, base.info.params, base.args)
			if !types_equal(t, ft) && !(lift && len(t.args) == 1 && types_equal(t.args[0], ft)) do return 0, false
			owner := lab_expr(l, field.base) or_return
			return lab_option_projection(l, e.pos, owner, receiver, i, t, true), true
		}
		return 0, false
	}
	if base == nil || base.kind != .Named || base.info.kind != .Record || lab_kind(base, l.private_owner) != .Obj ||
	   c_struct_of(base) != nil || len(base.args) != len(base.info.params) {
		return 0, false
	}
	for f, i in base.info.fields {
		if f.name != field.name do continue
		ft := subst(f.type, base.info.params, base.args)
		if !types_equal(t, ft) && !(lift && types_equal(t.args[0], ft)) do return 0, false
		owner := lab_expr(l, field.base) or_return
		if lift do return lab_option_projection(l, e.pos, owner, receiver, i, t, true), true
		if tag_only {
			// An `is` test can borrow just the inline tag even for an
			// unsupported payload, such as http.Route.takes's closure.
			if t.kind != .Named || t.info != option_info && t.info != result_info do return 0, false
			key := lab_record_key(base)
			call := Lab_Call{instance = aprintf("fn_field_tag_%s_%d", key, i), result = .I64,
			                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
			                 records = slice.clone([]string{"", key}), args = slice.clone([]int{owner})}
			return lab_shape_call(l, {.FieldTag, base, i, 0, "", nil}, call, int(e.pos.line)), true
		}
		return lab_option_projection(l, e.pos, owner, base, i, t), true
	}
	return 0, false
}

lab_option_projection :: proc(l: ^Lab_Lowering, pos: Pos, owner: int, base: ^Type, index: int, t: ^Type, lift := false) -> int {
	key := lab_record_key(base)
	kind, layout := Lab_Kind.Optional, ""
	if lab_nullable(t) || lab_result_option(t) do kind, layout = .Obj, lab_record_key(t)
	if lab_result_inner(t) || lab_set_option(t) || lab_json_box(t) || lab_interface(t) {
		append(&l.held_types, t)
		kind, layout = .Obj, lab_record_key(t)
	}
	if lab_float_word(t) || lab_f32_type(t) do kind = .I64
	call := Lab_Call{instance = aprintf("fn_%s_field_%s_%d", lift ? "lift" : "option", key, index), result = kind,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{layout, key}), args = slice.clone([]int{owner})}
	return lab_shape_call(l, {lift ? .LiftField : .OptionField, base, index, 0, "", nil}, call, int(pos.line))
}

lab_wrapped_option_projection :: proc(l: ^Lab_Lowering, pos: Pos, owner: int, base: ^Type, index: int, opt: ^Type) -> int {
	if lab_interface_option(opt) do append(&l.held_types, opt.args[0])
	key, layout := lab_record_key(base), lab_record_key(opt)
	call := Lab_Call{instance = aprintf("fn_wrapped_field_%s_%d", key, index), result = .Obj,
	                 params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                 records = slice.clone([]string{layout, key}), args = slice.clone([]int{owner})}
	return lab_shape_call(l, {.WrappedOptionField, base, index, 0, "", nil}, call, int(pos.line))
}

lab_project :: proc(l: ^Lab_Lowering, a: int, get: Lab_Field) -> int {
	append(&l.fn.fields, get)
	id := lab_add(l, {op = .Field, kind = get.result, a = a, b = len(l.fn.fields) - 1})
	// An immutable projection borrows through the base, held at least
	// through this expression. A later argument may replace a var field
	// through an alias, so take an independent reference right here.
	if get.mutable && lab_reference(get.result) {
		lab_add(l, {op = .Retain, a = id})
		append(&l.temps, id)
	}
	return id
}

// A task panic returns from SL_ADD and friends. As in emit_assign, the
// wrapped result must be visible to defers and catchPanic before unwinding.
// A checked IR op would branch to cleanup without doing the store.
lab_checked_store :: proc(l: ^Lab_Lowering, key, op: string, owner, old, value, line: int) {
	name := aprintf("fn_store_%s_%s_%d", op, gf.fc.name, len(l.fn.calls))
	call := Lab_Call{instance = name, symbol = name, result = .I64,
	                 params = slice.clone([]Lab_Kind{.Obj, .I64, .I64}), takes = make([]bool, 3),
	                 args = slice.clone([]int{owner, old, value}), records = slice.clone([]string{"", key, "", ""})}
	append(&l.fn.calls, call)
	lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = line})
}

// The C tail sees the real struct definitions (including padding and any
// cycle root). A getter is a non-panicking borrowed call.
// Where a field is that isn't after only words.
lab_known_field :: proc(g: ^Gen, owner, member: string, result: Lab_Kind) -> (at: int, ok: bool) {
	if !lab_con_wanted(g) || g.lab_ref_runtime != .Shared do return
	if layout, list := g.lab_list_layouts[owner]; list do return layout.room ? 24 : 16, member == "f_length" && result == .I64
	if room, table := g.lab_table_rooms[owner]; table do return room ? 24 : 16, member == "f_length" && result == .I64
	shape := g.lab_mem_shapes[tprintf("sl_%s", owner)] or_return
	if shape.kind != .Fields do return
	offsets := make([]int, len(shape.slots), context.temp_allocator)
	_, _ = lab_mem_fields(g, shape.slots, shape.header, offsets) or_return
	for slot, i in shape.slots {
		if slot.name != member do continue
		switch result {
		case .Bool: return offsets[i], slot.ct.name == "bool"
		case .I64: return offsets[i], slot.ct.name == "int64_t"
		case .Obj, .Str: return offsets[i], slot.ct.heap
		case .Void, .Slot, .Str_Slot, .Obj_Slot, .Optional, .F64, .Stack, .Pair_F64, .Sret, .F64_I64, .F64_F64:
		}
	}
	return
}

// Reads one that's narrower than a word.
lab_con_getter :: proc(g: ^Gen, symbol: string, field: Lab_Field) -> ^Lab_Function {
	shape, known := g.lab_mem_shapes[tprintf("sl_%s", field.owner)]
	if !lab_con_wanted(g) || !known || shape.kind != .Fields || field.result != .I64 do return nil
	offsets := make([]int, len(shape.slots), context.temp_allocator)
	if _, _, ok := lab_mem_fields(g, shape.slots, shape.header, offsets); !ok do return nil
	for slot, i in shape.slots {
		if slot.name != field.member do continue
		if _, whole := lab_con_mask(slot.ct); !whole || slot.ct.heap || slot.ct.name == "float" || slot.ct.name == "double" do return nil
		layout := lab_mem_layout(g, slot.ct) or_break
		c: Lab_Con
		if !lab_con_begin(&c, g, symbol, {&lab_con_pointer}, &lab_con_word) do return nil
		c.fn.params[0], c.fn.code[0].kind = .Obj, .Obj
		lab_mem_op(&c.b, .Return, a = lab_con_narrow(&c, slot.ct, lab_mem_op(&c.b, .Read, .I64, 0, value = i64(offsets[i]), width = layout.size)))
		return lab_con_end(&c)
	}
	return nil
}

lab_getters :: proc(g: ^Gen, fn: Lab_Function, out: ^strings.Builder, written: ^map[string]bool, reached: ^int) {
	if len(fn.fields) == 0 do return
	for field in fn.fields {
		symbol := aprintf("lab_field_%s_%s", field.owner, field.member)
		if written[symbol] do continue
		written[symbol] = true
		if slot, ok := g.lab_slots[{field.owner, field.member}]; ok && slot.result == lab_kind_names[field.result] {
			append(&g.lab_loads, Lab_Field_Load{symbol, slot.offset, slot.result == "bool", false})
			continue
		}
		if at, ok := lab_known_field(g, field.owner, field.member, field.result); ok {
			append(&g.lab_loads, Lab_Field_Load{symbol, at, field.result == .Bool, false})
			continue
		}
		start := strings.builder_len(out^)
		sbprintf(out, "%s %s(void *p) {{ return ((sl_%s *)p)->%s; }}\n", lab_c_type(field.result), symbol, field.owner, field.member)
		lab_bridge_cut(g, fn.name, start, len(g.reached), reached, lab_con_getter(g, symbol, field))
	}
	// Emit the checked setters alongside their getters, marking each
	// bridge as written for lab_bridges. Each site has its own location;
	// the second argument is the projection to write back to.
	for op in fn.code {
		if op.op != .Call do continue
		call := fn.calls[op.a]
		check: string
		switch {
		case strings.has_prefix(call.instance, "fn_store_add_"): check = "SL_ADD"
		case strings.has_prefix(call.instance, "fn_store_sub_"): check = "SL_SUB"
		case strings.has_prefix(call.instance, "fn_store_mul_"): check = "SL_MUL"
		case: continue
		}
		field := fn.fields[fn.code[call.args[1]].b]
		symbol := aprintf("lab_call_%s", call.instance)
		written[symbol] = true
		// lab_bridges clears the physical slots unless the split is guaranteed.
		if lab_forward_native_supported() && field.mutable && field.result == .I64 && check != "SL_MUL" {
			if slot, ok := g.lab_slots[{field.owner, field.member}]; ok && slot.result == "i64" {
				append(&g.lab_stores, Lab_Store_Entry{symbol, aprintf("%s:%d", fn.file, op.line), slot.offset, check == "SL_SUB"})
				continue
			}
			if at, ok := lab_known_field(g, field.owner, field.member, .I64); ok {
				append(&g.lab_stores, Lab_Store_Entry{symbol, aprintf("%s:%d", fn.file, op.line), at, check == "SL_SUB"})
				continue
			}
		}
		sbprintf(out, "int64_t %s(void *p, int64_t old, int64_t rhs) {{ return ((sl_%s *)p)->%s = %s(int64_t, old, rhs, %s); }}\n",
		         symbol, field.owner, field.member, check, lab_location(fn.file, op.line))
	}
}

// `home with { address: ... }` where `home` is a union's case, as `Delivery.Home`: that case made again, each field not given read from `home`
// as `home.street` would be. Only of a name, which reading again gives the same.
lab_with_variant :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type, v: With_Expr) -> (result: int, success: bool) {
	from := lab_body_type(l, v.base)
	if from == nil || from.kind != .Variant || from.info != t.info || from.variant != t.variant || !types_equal(from, t) do return 0, false
	#partial switch r in v.base.res {
	case Res_Local: if r.binding == nil || r.binding.boxed do return 0, false
	case Res_Const:
	case: return 0, false
	}
	variant := t.info.variants[t.variant]
	if len(variant.payload) != 0 || len(variant.fields) == 0 do return 0, false
	fields := make([]Record_Field, len(variant.fields))
	for f, i in variant.fields {
		given := -1
		for g, k in v.fields do if g.name == f.name do given = k
		if given >= 0 {
			fields[i] = v.fields[given]
			continue
		}
		base := new(Expr)
		base^ = v.base^
		base.moves = false
		read := new(Expr)
		read^ = Expr{pos = e.pos, end = e.end, v = Field_Expr{base = base, name = f.name}, type = subst(f.type, t.info.params, t.args)}
		fields[i] = Record_Field{name = f.name, pos = e.pos, value = read}
	}
	return lab_union_construct(l, e, t, t.variant, nil, fields)
}
