package sloppy

import "core:strings"

// An immutable list and its in-range loop index can stand for an item.
// A typed callback can take its own copy directly from the holder.
Lab_List_Slot :: struct {
	key: string,
	holder, index: int,
}

// A list made only for a loop can be read in the table's insertion order. A MutMap
// needs its snapshot. Keep the ordinary list too if an entry itself can escape, or
// either part needs a conversion or has an observable last release.
@(private = "file")
lab_map_walk :: proc(l: ^Lab_Lowering, v: For_Stmt, binding: ^Binding) -> (receiver: ^Expr, method: string) {
	// A Weak can observe the longer lifetime of the map or the part left out by keys/values.
	if !ir_only_release || c.uses_weak do return
	r, ok := v.iterable.res.(Res_Call)
	if !ok || r.receiver == nil || r.f == nil || r.f.pkg != c.prelude || r.f.owner == nil ||
	   r.f.owner.name != "Map" || r.f.decl == nil || r.f.decl.body != nil {return}
	table := lab_body_type(l, r.receiver)
	if !lab_table(table) || table.info != r.f.owner do return
	for part in table.args {
		t := canon(part)
		if t.kind == .Prim && (t.prim == .Int || t.prim == .Bool || t.prim == .String) do continue
		// A closure or interface in a record may itself own a handle.
		if !lab_projection_type(t) || reaches_anything(t) do return
	}
	switch r.f.name {
	case "entries":
		Uses :: struct {binding: ^Binding, needs_entry: bool}
		uses := Uses{binding = binding}
		visit := Tree_Visit{data = &uses, expr = proc(w: ^Tree_Visit, e: ^Expr) {
			u := (^Uses)(w.data)
			if field, read := e.v.(Field_Expr); read && w.lambdas == 0 && (field.name == "key" || field.name == "value") {
				if local, ok := field.base.res.(Res_Local); ok && local.binding == u.binding {
					w.skip = true
					return
				}
			}
			if local, ok := e.res.(Res_Local); ok && local.binding == u.binding do u.needs_entry = true
		}}
		tree_visit_block(&visit, v.body)
		if uses.needs_entry do return
	case "keys", "values":
	case: return
	}
	return r.receiver, r.f.name
}

lab_table_read :: proc(l: ^Lab_Lowering, slot: Lab_List_Slot, t: ^Type, kind: Lab_Kind, pos: Pos, value: bool) -> int {
	if value do return lab_collection_load(l, {.MapValue, slot.key, "", t}, "map_value", kind, pos, slot.holder, slot.index)
	return lab_collection_load(l, {.TableKey, slot.key, "", t}, "table_key", kind, pos, slot.holder, slot.index)
}

// An item and each named part of a pattern live until the iteration exits,
// even if the body removes them from the original collection.
lab_bind_item :: proc(l: ^Lab_Lowering, b: ^Binding, t: ^Type, kind: Lab_Kind, id: int) {
	id := id
	if lab_reference(kind) {
		lab_take(l, id)
		moved := b != nil && b in l.move_bindings && lab_move_slot_type(lab_binding_type(l, b))
		if moved {
			slot := lab_join_slot(l, kind)
			lab_add(l, {op = .Store, a = slot, b = id})
			id = slot
		} else if kind == .Obj do id = lab_db_slot(l, b, id)
		append(&l.owned, id)
	}
	if kind == .Optional {
		l.options[b] = lab_option_pair(l, id)
	} else if lab_char_type(t) {
		l.chars[b] = id
	} else if lab_float_word(t) {
		l.floats[b] = id
	} else do l.locals[b] = id
}

lab_for :: proc(l: ^Lab_Lowering, s: ^Stmt, v: For_Stmt) -> bool {
	// A test's `cases` table is a loop over the list of its rows.
	if for_is_inline(v) || v.iterable == nil do return false
	if t := prune(v.iterable.type); t != nil && t.kind == .Named && t.info == chars_info do return lab_for_chars(l, s, v)
	if t := prune(v.iterable.type); t != nil && t.kind == .Named && t.info == graphemes_info do return lab_for_graphemes(l, s, v)
	binding := c.bindings[s]
	if binding == nil || binding.boxed || binding.is_var do return false
	pos := v.iterable.pos
	first, limit, holder: int
	key: string
	item: Lab_Kind
	by_slot := false
	inclusive := false
	dynamic_inclusive := -1
	iterable := lab_body_type(l, v.iterable)
	element := lab_binding_type(l, binding)
	bytes := lab_bytes(iterable) || lab_mut_bytes(iterable)
	changing := lab_mutlist(iterable) || lab_mut_bytes(iterable) || lab_float_list(iterable) && iterable.info != list_info
	set := lab_table(iterable) && len(iterable.args) == 1
	receiver, method := lab_map_walk(l, v, binding)
	table := set || receiver != nil
	mutable_set := set && iterable.info.name == "MutSet"
	changes, ordinal: int
	run_data: ^Binding
	run_read: ^Expr
	// What the loop read once, and the positions it goes through, for its body only.
	read_once, in_range := 0, 0
	defer {
		resize(&l.read_once, len(l.read_once) - read_once)
		resize(&l.in_range, len(l.in_range) - in_range)
	}
	if r, ok := v.iterable.v.(Range_Expr); ok {
		if for_index_name(v) != "" do return false
		inclusive = r.inclusive
		first, ok = lab_value_operand(l, r.from, .I64)
		if !ok do return false
		limit, ok = lab_value_operand(l, r.to, .I64)
		if !ok do return false
		if !inclusive do run_data, run_read = lab_byte_run(l, v.body, binding)
		read_once = lab_read_lists_once(l, v.body, pos)
		// `for i in 0..xs.length` only goes through positions of `xs`, a `List` or one read once.
		from, literal := r.from.v.(Int_Lit)
		f, field := r.to.v.(Field_Expr)
		if ir_only_release && !inclusive && literal && !strings.has_prefix(from.text, "-") && field && !field_optional(f) && f.name == "length" {
			list := lab_fixed_list(l, f.base)
			if once, found := lab_read_once_of(l, f.base); list == nil && found do list = once.list
			if list != nil {
				append(&l.in_range, [2]^Binding{list, binding})
				in_range = 1
			}
		}
	} else if iterable.kind == .Named && iterable.info == range_info {
		if for_index_name(v) != "" do return false
		holder, ok = lab_expr(l, v.iterable)
		if !ok do return false
		lab_hold_local(l, holder)
		lab_end_expr(l)
		rkey := lab_record_key(iterable)
		first = lab_project(l, holder, {owner = rkey, member = lab_member("from"), result = .I64})
		limit = lab_project(l, holder, {owner = rkey, member = lab_member("to"), result = .I64})
		dynamic_inclusive = lab_project(l, holder, {owner = rkey, member = lab_member("inclusive"), result = .Bool})
	} else {
		if bytes {
			if lab_kind(element) != .I64 do return false
			item = .I64
		} else {
			item = changing || set ? lab_collection_item(iterable.args[0]) : lab_list_item(iterable, l.private_owner)
			// List.map moves the iteration binding straight into f. For a
			// counted handle let the callback bridge take that one reference,
			// rather than keeping a second owner through the rest of the body.
			f := gf.emitting.f
			// What a float's bits are is all that one read from a list that changes, or from a set, can be: neither stands still for `by_slot`.
			if item == .Void && (changing || set) && lab_float_word(element) do item = .I64
			if item == .Void || f.owner == list_info && f.name == "map" && lab_extern_handle(element) {
				if iterable.kind != .Named || iterable.info != list_info do return false
				if !lab_result_closed(iterable) || !types_equal(iterable.args[0], element) do return false
				by_slot = true
			} else if !lab_list_matches(iterable, element, item) do return false
		}
		source := receiver != nil ? receiver : v.iterable
		holder, ok = lab_expr(l, source)
		if !ok do return false
		if bytes || receiver != nil {
			storage := lab_body_type(l, source)
			if !lab_ir_require(l.gen, storage) do return false
			key = lab_record_key(storage)
		} else {
			key, ok = lab_list_key(iterable)
			if !ok do return false
		}
		// Keep even a temporary collection through every backedge. Both break
		// and exhaustion reach its release; return and panic see it in owned.
		lab_hold_local(l, holder)
		lab_end_expr(l)
		first = lab_add(l, {op = .Const, kind = .I64})
		if bytes {
			limit = lab_bytes_load(l, v.iterable, key, holder)
		} else if table {
			if mutable_set {
				changes = lab_collection_load(l, {.SetChanges, key, "", nil}, "set_changes", .I64, s.pos, holder)
			} else do limit = lab_collection_load(l, {.TableUsed, key, "", nil}, "table_used", .I64, s.pos, holder)
			if for_index_name(v) != "" do ordinal = lab_add(l, {op = .Slot, kind = .Slot, a = first})
		} else if !changing do limit = lab_list_length(l, key, holder, pos)
	}

	one := lab_add(l, {op = .Const, kind = .I64, value = 1})
	slot := lab_add(l, {op = .Slot, kind = .Slot, a = first})
	// Run only the valid prefix: stop where the first read would fail, and fail there after the loop.
	stop, run_bytes := -1, -1
	if run_data != nil {
		receiver := run_read.res.(Res_Call).receiver
		run_bytes = l.locals[run_data]
		run_key := lab_record_key(lab_body_type(l, receiver))
		length := lab_bytes_load(l, receiver, run_key, run_bytes)
		zero := lab_add(l, {op = .Const, kind = .I64})
		cut := lab_add(l, {op = .Slot, kind = .Slot, a = limit})
		before := lab_add(l, {op = .When, a = lab_add(l, {op = .Lt, kind = .Bool, a = first, b = zero})})
		short := lab_add(l, {op = .Unless, a = lab_add(l, {op = .Lt, kind = .Bool, a = length, b = limit})})
		lab_add(l, {op = .Store, a = cut, b = length})
		done := lab_add(l, {op = .Jump})
		l.fn.code[before].target = len(l.fn.code)
		lab_add(l, {op = .Store, a = cut, b = first})
		l.fn.code[short].target = len(l.fn.code)
		l.fn.code[done].target = len(l.fn.code)
		stop = lab_add(l, {op = .Load, kind = .I64, a = cut})
	}
	finished := -1
	if inclusive || dynamic_inclusive >= 0 do finished = lab_join_slot(l, .Bool)
	loop := Lab_Loop{head = lab_add(l, {op = .Loop}), owned = len(l.owned), pending = len(l.defers)}
	// An alias can grow or shrink the list or bytes, even on a continue edge.
	if changing {
		if bytes do limit = lab_bytes_load(l, v.iterable, key, holder)
		else do limit = lab_list_length(l, key, holder, pos)
	}
	// Check before exhaustion, even after the last item or a continue.
	// A break jumps past this check and releases the holder directly.
	if mutable_set {
		at := lab_sum_at(s.pos)
		limit = lab_collection_load(l, {.TableUsed, key, at, nil}, "set_checked", .I64, s.pos, holder, changes)
	}
	i := lab_add(l, {op = .Load, kind = .I64, a = slot})
	if inclusive || dynamic_inclusive >= 0 do lab_add(l, {op = .When, a = lab_join_value(l, finished, .Bool), target = -1})
	more := -1
	if dynamic_inclusive >= 0 {
		le := lab_add(l, {op = .Le, kind = .Bool, a = i, b = limit})
		lt := lab_add(l, {op = .Lt, kind = .Bool, a = i, b = limit})
		cond := lab_join_slot(l, .Bool)
		branch := lab_add(l, {op = .Unless, a = dynamic_inclusive, target = -1})
		lab_join_store(l, cond, le, .Bool)
		done := lab_add(l, {op = .Jump})
		l.fn.code[branch].target = len(l.fn.code)
		lab_join_store(l, cond, lt, .Bool)
		l.fn.code[done].target = len(l.fn.code)
		more = lab_join_value(l, cond, .Bool)
	} else do more = lab_add(l, {op = inclusive ? .Le : .Lt, kind = .Bool, a = i, b = run_data != nil ? stop : limit})
	if run_data != nil {
		// Out of the valid prefix but not the range: the read the body starts with fails here, with its own place.
		go := lab_add(l, {op = .When, a = more})
		lab_add(l, {op = .Unless, a = lab_add(l, {op = .Lt, kind = .Bool, a = i, b = limit}), target = -1})
		receiver := run_read.res.(Res_Call).receiver
		lab_bytes_load(l, run_read, lab_record_key(lab_body_type(l, receiver)), run_bytes, i)
		lab_end_expr(l)
		lab_add(l, {op = .Jump, target = -1})
		l.fn.code[go].target = len(l.fn.code)
	} else do lab_add(l, {op = .Unless, a = more, target = -1})
	// Advance before the body so continue can jump directly to the head.
	// Mark an inclusive endpoint spent without incrementing max(int).
	endpoint := -1
	if inclusive {
		before := lab_add(l, {op = .Lt, kind = .Bool, a = i, b = limit})
		advance := lab_add(l, {op = .When, a = before})
		lab_add(l, {op = .Store, a = finished, b = one})
		endpoint = lab_add(l, {op = .Jump})
		l.fn.code[advance].target = len(l.fn.code)
	} else if dynamic_inclusive >= 0 {
		before := lab_add(l, {op = .Lt, kind = .Bool, a = i, b = limit})
		not_incl := lab_add(l, {op = .Unless, a = dynamic_inclusive})
		before_skip := lab_add(l, {op = .When, a = before})
		lab_add(l, {op = .Store, a = finished, b = one})
		endpoint = lab_add(l, {op = .Jump})
		l.fn.code[not_incl].target = len(l.fn.code)
		l.fn.code[before_skip].target = len(l.fn.code)
	}
	next := lab_add(l, {op = .Add, kind = .I64, a = i, b = one, line = int(pos.line)})
	// This is the compiler's increment, dominated by i < limit on
	// both paths above. Its overflow exit cannot name a wrong caller.
	l.exits[len(l.exits)-1].bounded_step = true
	lab_add(l, {op = .Store, a = slot, b = next})
	if endpoint >= 0 do l.fn.code[endpoint].target = len(l.fn.code)
	value := i
	lent_item := false
	if item != .Void || by_slot {
		if table {
			// Skip a hole before advancing the user-visible index.
			live := lab_collection_load(l, {.TableLive, key, "", nil}, "table_live", .Bool, s.pos, holder, i)
			lab_add(l, {op = .When, a = live, target = len(l.fn.code) + 2})
			lab_add(l, {op = .Jump, target = loop.head})
		}
		if for_index_name(v) != "" {
			index := c.bindings[rawptr(uintptr(s) + 2)]
			if index == nil || index.boxed || index.is_var do return false
			if table {
				n := lab_add(l, {op = .Load, kind = .I64, a = ordinal})
				after := lab_add(l, {op = .Add, kind = .I64, a = n, b = one, line = int(pos.line)})
				lab_add(l, {op = .Store, a = ordinal, b = after})
				l.locals[index] = n
			} else do l.locals[index] = i
			// `i` in `for i, x in xs` is a position of `xs`.
			if list := lab_fixed_list(l, v.iterable); list != nil && ir_only_release && !index.is_var {
				append(&l.in_range, [2]^Binding{list, index})
				in_range += 1
			}
		}
		if v.name == "_" && iterable.kind == .Named && iterable.info == list_info {
			// No projection or retain is needed to count immutable slots.
			by_slot = true
		} else if method == "entries" {
			l.map_entries[binding] = {key, holder, i}
			by_slot = true
		} else if by_slot {
			l.list_slots[binding] = {key, holder, i}
		} else if bytes {
			value = lab_bytes_load(l, v.iterable, key, holder, i)
		} else if table {
			value = lab_table_read(l, {key, holder, i}, element, item, pos, method == "values")
		} else if unchecked, lent := lab_list_item_read(l, iterable, element, item, binding); unchecked {
			value = lab_list_walk_item(l, key, item, element, holder, i, pos, lent)
			lent_item = lent
		} else do value = lab_list_index(l, key, item, element, holder, i, pos)
	}
	// A lent item is the list's, which the loop holds: nothing to take or let go of.
	if lent_item do l.locals[binding] = value
	else if !by_slot do lab_bind_item(l, binding, element, item, value)
	saved_run := l.byte_run
	if run_data != nil do l.byte_run = {run_data, binding}
	defer l.byte_run = saved_run
	if !lab_loop_body(l, &loop, v.body) do return false
	// The ordinary generator keeps the loop's holder as a local of the
	// enclosing frame, released when that block leaves, not at the loop end.
	return true
}

// `for i in a..b` whose body starts `let x = bytes.at(i)`, of a `Bytes` that's a `let` and is a value here: the bytes and the read. The
// loop then runs only where the read can't fail, and every `bytes.at(i)` in it needs no check (see lab_bytes_read).
lab_byte_run :: proc(l: ^Lab_Lowering, body: ^Block, index: ^Binding) -> (^Binding, ^Expr) {
	if index == nil || index.is_var || index.boxed || body == nil || len(body.stmts) == 0 do return nil, nil
	// A `-g` debug build checks each read where it is, so a breakpoint on the read sees the index that fails.
	if ir_only_symbols && !ir_only_release do return nil, nil
	let, bound := body.stmts[0].v.(Let_Stmt)
	if !bound || let.value == nil || let.otherwise != nil || let_pattern(let) != nil do return nil, nil
	if _, call := let.value.v.(Call); !call do return nil, nil
	res, ok := let.value.res.(Res_Call)
	if !ok || res.f == nil || res.f.library != "prelude" || res.f.owner != bytes_info || res.f.name != "at" || res.f.decl.body != nil do return nil, nil
	if res.receiver == nil || len(res.slots) != 1 || res.slots[0] == nil || len(res.from) != 0 || len(res.to) != 0 do return nil, nil
	at, at_local := res.slots[0].res.(Res_Local)
	_, at_name := res.slots[0].v.(Ident)
	data, data_local := res.receiver.res.(Res_Local)
	_, data_name := res.receiver.v.(Ident)
	if !at_local || !at_name || at.binding != index || !data_local || !data_name do return nil, nil
	b := data.binding
	if b == nil || b.is_var || b.boxed || !lab_bytes(lab_binding_type(l, b)) || lab_kind(let.value.type) != .I64 do return nil, nil
	id, found := l.locals[b]
	if !found || l.fn.code[id].kind != .Obj || l.fn.code[id].op == .Slot do return nil, nil
	return b, let.value
}
