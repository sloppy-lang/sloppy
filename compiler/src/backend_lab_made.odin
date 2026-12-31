package sloppy

import "core:slice"

// Expressions that lowering makes of others, where what's written says the same as a `match`, which has every type and every way out of an arm.

// A name for what a made pattern binds, which nothing in the source has.
@(private = "file")
lab_made_binding :: proc(l: ^Lab_Lowering, at: ^Expr, t: ^Type) -> (pattern: ^Pattern, read: ^Expr) {
	b := new(Binding)
	b.name, b.type, b.pos = "$held", t, at.pos
	pattern = new(Pattern)
	pattern.pos, pattern.end, pattern.v = at.pos, at.end, Pat_Bind{name = b.name}
	l.made_bindings[pattern] = b
	return pattern, lab_made_expr(at, Ident{name = b.name}, t, Res_Local{b})
}

@(private = "file")
lab_made_expr :: proc(at: ^Expr, v: Expr_Variant, t: ^Type, res: Resolved = nil) -> ^Expr {
	e := new(Expr)
	e.pos, e.end, e.v, e.type, e.res = at.pos, at.end, v, t, res
	return e
}

// What `at` came to, `id`, as a name a made expression reads it by. It's lent: whatever holds it still does.
lab_made_local :: proc(l: ^Lab_Lowering, at: ^Expr, id: int) -> ^Expr {
	b := new(Binding)
	b.name, b.type, b.pos = "$worked", lab_body_type(l, at), at.pos
	l.locals[b] = id
	return lab_made_expr(at, Ident{name = b.name}, b.type, Res_Local{b})
}

// `match subject { Some(held) => body, _ => other }`, or `Ok(held)` where it's a `Result`.
@(private = "file")
lab_made_match :: proc(at, subject: ^Expr, info: ^Named_Info, held: ^Pattern, body, other: ^Expr, t: ^Type) -> ^Expr {
	some, rest := new(Pattern), new(Pattern)
	parts, args := make([]string, 1), make([]^Pattern, 1)
	parts[0], args[0] = info == result_info ? "Ok" : "Some", held
	some.pos, some.end, some.v = at.pos, at.end, Pat_Ctor{parts = parts, args = args, has_args = true, info = info}
	rest.pos, rest.end, rest.v = at.pos, at.end, Pat_Wild{}
	arms := make([]Match_Arm, 2)
	arms[0], arms[1] = {pattern = some, body = body}, {pattern = rest, body = other}
	return lab_made_expr(at, Match_Expr{subject = subject, arms = arms}, t)
}

// `Some(value)`, or `value` itself where it's an option already, as an optional chain gives.
lab_made_some :: proc(value: ^Expr, t: ^Type) -> ^Expr {
	if types_equal(prune(value.type), t) do return value
	args, slots := make([]Call_Arg, 1), make([]^Expr, 1)
	args[0].value, slots[0] = value, value
	some := lab_made_expr(value, Ident{name = "Some"}, t)
	return lab_made_expr(value, Call{callee = some, args = args}, t, new_res(Res_Variant_Call_Data{option_info, 0, t.args, slots}))
}

@(private = "file")
lab_made_none :: proc(at: ^Expr, t: ^Type) -> ^Expr {
	return lab_made_expr(at, Ident{name = "None"}, t, new_res(Res_Unit_Data{option_info, 1, t.args}))
}

// `a ?? b` as `match a { Some(held) => held, _ => b }`, where the lowerings of `??` for one type and another have no case for it: a `b` that
// never gives a value, as `{ return }`, and an option of what's kept in a box of its own, as a `Result`, a `u8?` or an interface's value. With
// an option to the right too it's `Some(held)`. Nil where they have.
@(private = "file")
lab_coalesce_made :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary) -> ^Expr {
	left, right := lab_body_type(l, v.left), lab_body_type(l, v.right)
	if left == nil || right == nil || left.kind != .Named || left.info != option_info && left.info != result_info do return nil
	t, item := lab_body_type(l, e), prune(left.args[0])
	keeps := left.info == option_info && types_equal(t, left)
	// `named ?? Dog { .. }` for an interface, and `found ?? 4` for one of several types, are of the wider type, which an arm's value becomes.
	widens := !types_equal(right, t) && (lab_interface(t) || lab_reply_set(t))
	if right.kind == .Never {
		if res, call := v.right.res.(Res_Call); call && res.f.pkg == c.prelude && res.f.owner == nil && res.f.name == "panic" do return nil
	} else if widens {
		if !types_equal(t, item) do return nil
	} else if left.info != option_info || !types_equal(right, t) {
		return nil
	} else if keeps {
		if !lab_interface_option(left) && !lab_held_wrapper(item) && (!lab_held_option(left) || lab_numeric_option(left)) do return nil
	} else if !types_equal(t, item) || !lab_interface(item) && !lab_interface_option(item) && !lab_held_option(item) && !lab_held_wrapper(item) {
		return nil
	}
	held, read := lab_made_binding(l, e, item)
	return lab_made_match(e, v.left, left.info, held, keeps ? lab_made_some(read, t) : read, v.right, t)
}

// A block with a value, as the one arm of a `match`, where what's of its type has no case for one.
@(private = "file")
lab_block_made :: proc(l: ^Lab_Lowering, e: ^Expr) -> ^Expr {
	t := lab_body_type(l, e)
	if !lab_char_type(t) && !lab_float_word(t) && !lab_option_type(t) && !lab_nullable(t) && !lab_decimal_type(t) && !lab_interface(t) &&
	   !lab_reply_set(t) && !lab_held_wrapper(t) {
		return nil
	}
	arms := make([]Match_Arm, 1)
	any := new(Pattern)
	any.pos, any.end, any.v = e.pos, e.pos.offset, Pat_Wild{}
	arms[0] = {pattern = any, body = e}
	return lab_made_expr(e, Match_Expr{subject = lab_made_expr(e, Int_Lit{text = "0"}, t_int), arms = arms}, t)
}

// The type of a record's field, or of a union's case's, as it's declared.
@(private = "file")
lab_made_field :: proc(t: ^Type, name: string) -> ^Type {
	if t.kind == .Variant {
		v := t.info.variants[t.variant]
		for f in v.fields do if f.name == name do return subst(f.type, t.info.params, t.args)
		return nil
	}
	if t.kind == .Named && t.info.kind == .Distinct do return lab_held_wrapper(t) && reads_held(t, name) ? lab_wrapper_base(t) : nil
	if t.kind != .Named || t.info.kind != .Record || c_struct_of(t) != nil do return nil
	for f in t.info.fields do if f.name == name do return subst(f.type, t.info.params, t.args)
	return nil
}

// `std/layout.of<T>()` is an immutable record literal. The ordinary constant writer shares it across calls and
// lays out its list and optional records too. Only the description needs to be built, even if T is never constructed.
lab_ir_layout_of_type :: proc(l: ^Lab_Lowering, e: ^Expr, t, result: ^Type) -> (int, bool) {
	if !lab_result_closed(t) || !lab_ir_may_write() do return 0, false
	lab_log_taint(.Constant)
	layout, base := visible_layout(t, gf.emitting.f.pkg)
	record :: proc(t: ^Type, fields: []Record_Field) -> ^Expr {
		assert(len(fields) == len(t.info.fields))
		return new_clone(Expr{type = t, v = Record_Lit{constant = true, fields = slice.clone(fields)}, res = new_res(Res_Record_Data{t.info, -1, nil})})
	}
	text :: proc(name, s: string) -> Record_Field {
		return {name = name, value = new_clone(Expr{type = t_string, v = String_Lit{segments = slice.clone([]string{s})}})}
	}
	number :: proc(name: string, n: int) -> Record_Field {
		return {name = name, value = new_clone(Expr{type = t_int, v = Int_Lit{text = tprintf("%d", n)}})}
	}
	flag :: proc(name: string, b: bool) -> Record_Field {
		return {name = name, value = new_clone(Expr{type = t_bool, v = Bool_Lit{value = b}})}
	}
	list := lab_made_field(result, "fields")
	fields := make([]^Expr, len(layout.fields))
	for f, i in layout.fields {
		fields[i] = record(list.args[0], {
			text("name", f.name), text("typeName", f.type), number("offset", f.offset), number("size", f.size),
			flag("pointer", f.pointer), flag("holdsPointer", f.holds), text("variant", f.variant), flag("runtime", f.runtime),
		})
	}
	items_type, entries_type := lab_made_field(result, "items"), lab_made_field(result, "entries")
	items, entries := lab_made_none(e, items_type), lab_made_none(e, entries_type)
	if base != nil && layout.item_size > 0 {
		items = lab_made_some(record(items_type.args[0], {
			text("typeName", type_name(base.args[0])), number("size", layout.item_size),
			flag("pointer", holds_address(ctype(base.args[0]))), number("inlineBytes", LIST_INSIDE),
		}), items_type)
	}
	if base != nil && layout.entry.size > 0 {
		entry := layout.entry
		offset := lab_made_field(entries_type.args[0], "valueOffset")
		value := lab_made_none(e, offset)
		if len(base.args) > 1 do value = lab_made_some(number("valueOffset", entry.value_at).value, offset)
		entries = lab_made_some(record(entries_type.args[0], {
			number("size", entry.size), flag("keyPointer", holds_address(entry.key)), {name = "valueOffset", value = value},
			flag("valuePointer", holds_address(entry.value)), number("hashOffset", entry.hash_at), number("indexSize", 4),
			number("initialEntries", TABLE_START), number("initialIndexSlots", TABLE_INDEX_START),
		}), entries_type)
	}
	slot, _ := value_size(ctype(t))
	allocation := layout.object && layout.c_name != "" ? layout_block(layout) : 0
	value := record(result, {
		text("name", layout.name), number("size", layout.size), number("alignment", layout.align), number("padding", layout.padding),
		flag("pointer", layout.object), number("slotSize", slot), number("allocationSize", allocation),
		{name = "fields", value = lab_made_expr(e, List_Lit{items = fields}, list)}, {name = "items", value = items}, {name = "entries", value = entries},
	})
	return lab_ir_static(l, e, value, result)
}

// `a?.field` as `match a { Some(held) => Some(held.field), _ => None }`, where the field is kept in a box of its own: see `lab_option_field`,
// which reads the others where they are.
@(private = "file")
lab_chain_made :: proc(l: ^Lab_Lowering, e: ^Expr, v: Field_Expr) -> ^Expr {
	if !field_optional(v) && !chain_is_optional(v.base) do return nil
	base, t := lab_body_type(l, v.base), lab_body_type(l, e)
	if base == nil || base.kind != .Named || base.info != option_info || t == nil || t.kind != .Named || t.info != option_info do return nil
	item := prune(base.args[0])
	if !lab_held_wrapper(item) && (!lab_ref_option(base) || lab_option_type(t) || lab_ref_option(t) || lab_numeric_option(t)) do return nil
	field := lab_made_field(item, v.name)
	if field == nil || !types_equal(t, field) && !types_equal(prune(t.args[0]), field) do return nil
	held, read := lab_made_binding(l, e, item)
	value := lab_made_expr(e, Field_Expr{base = read, name = v.name, name_pos = v.name_pos, name_end = v.name_end}, prune(field))
	return lab_made_match(e, v.base, option_info, held, lab_made_some(value, t), lab_made_none(e, t), t)
}

// What `e` is lowered as instead, or nil where it's lowered as it is.
lab_made :: proc(l: ^Lab_Lowering, e: ^Expr) -> ^Expr {
	if e == nil do return nil
	made: ^Expr
	#partial switch v in e.v {
	case Binary: if v.op == .Coalesce do made = lab_coalesce_made(l, e, v)
	case Block_Expr: made = lab_block_made(l, e)
	case Field_Expr: made = lab_chain_made(l, e, v)
	}
	if made != nil && l.assert_values != nil do return lab_made_in_assert(l, e, made)
	return made
}

// An assertion that fails shows the pieces of what's written, and a `match` lets go of its subject. So the subject is worked out first, held
// until the assertion ends, and the `match` is of a name for it.
@(private = "file")
lab_made_in_assert :: proc(l: ^Lab_Lowering, e, made: ^Expr) -> ^Expr {
	m := made.v.(Match_Expr)
	_, block := e.v.(Block_Expr)
	if _, local := m.subject.res.(Res_Local); !local && !block {
		t := lab_body_type(l, m.subject)
		if !lab_nullable(t) && !lab_result_inner(t) do return nil
		id, ok := lab_expr(l, m.subject)
		if !ok || l.fn.code[id].kind != .Obj do return nil
		m.subject = lab_made_local(l, m.subject, id)
		made.v = m
	}
	l.made_for[made] = e
	return made
}
