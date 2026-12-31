package sloppy

import "core:slice"
import "core:strings"

// Keep the storage type on the C side: in particular, a Char occupies
// four bytes in the list but travels as a word across the adapter.
lab_list_item :: proc(t: ^Type, owner: ^Type = nil) -> Lab_Kind {
	t := prune(t)
	if t != nil && is_one_value(t) do t = prune(lab_wrapper_leaf(t))
	if t == nil || t.kind != .Named || t.info != list_info || len(t.args) != 1 do return .Void
	if lab_boxed_number(t.args[0]) do return .Obj
	if lab_shared_map(owner) && lab_erased(t.args[0]) do return .Obj
	return lab_collection_item(t.args[0])
}

lab_list_matches :: proc(list, actual: ^Type, item: Lab_Kind) -> bool {
	expected := prune(list).args[0]
	if actual != nil && actual.kind == .Never || expected.kind == .Never || expected.kind == .Void || actual != nil && actual.kind == .Void do return true
	if item == .Optional do return types_equal(expected, actual)
	if item == .Obj {
		if lab_reply_set(expected) && lab_result_member(expected, actual) >= 0 do return true
		return lab_same_object(expected, actual)
	}
	if item == .I64 && lab_float_word(expected) do return types_equal(expected, actual)
	if item == .I64 do return lab_kind(actual) == .I64 || lab_number_type(actual) || lab_char_type(actual)
	if item == .Str do return lab_kind(actual) == .Str || lab_string_wrapper(actual)
	if lab_char_type(expected) do return lab_char_type(actual)
	if lab_float_type(expected) do return lab_float_type(actual)
	return item == lab_kind(actual)
}

// Publish these with the finished body, never on a failed probe.
Lab_List :: struct {
	op: enum {Length, Index, Make, Reserve, Append, Exchange, SetChanges, TableUsed, TableLive, TableKey, MapValue, PushNone, Item, Items, At, AtKnown, Put, PutKnown, Check},
	key, at: string,
	item: ^Type,
}

// By the list's own layout, not the apparent item type at a use (which can be a
// projection). A mutable twin may reserve a cycle slot on both layouts.
Lab_List_Layout :: struct {
	room: bool,
	item: ^C_Type,
	owner: ^C_Type,
}

lab_list_call :: proc(l: ^Lab_Lowering, list: Lab_List, call: Lab_Call, line: int) -> int {
	l.lists[call.instance] = list
	site := call
	site.symbol = site.instance
	site.no_unwind = lab_list_no_unwind(list)
	append(&l.fn.calls, site)
	kind := site.result == .Optional ? .I64 : site.result
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = line})
}

// Whether it checks nothing, so no guard has to follow it. After a write to a list's items, a guard is a read of the task's flag that LLVM can't
// move out of the loop, as the write might be to it, so a loop that writes a list in a program with tasks was never vectorized. After each few
// items put in a list literal, all worked out by then, it would have an exit that lets go of all the rest, and none of those exits share any of it.
@(private = "file")
lab_list_no_unwind :: proc(list: Lab_List) -> bool {
	switch list.op {
	case .Length, .Make, .Reserve, .Append, .SetChanges, .TableLive, .TableKey, .MapValue, .Item, .Items, .AtKnown, .PutKnown: return true
	case .TableUsed: return list.at == "" // with a place to say, it checks that the set is as it was
	case .Index, .Exchange, .At, .Put, .Check:
	case .PushNone: // the list's own push
	}
	return false
}

lab_list_read :: proc(l: ^Lab_Lowering, e, base, index: ^Expr) -> (result: int, success: bool) {
	list := lab_body_type(l, base)
	if local, ok := base.res.(Res_Local); ok && local.binding != nil {
		if bt := lab_binding_type(l, local.binding); bt != nil && is_one_value(bt) {
			if leaf := prune(lab_wrapper_leaf(bt)); leaf != nil && leaf.kind == .Named && leaf.info == list_info && lab_result_closed(leaf) {
				list = leaf
			}
		}
	}
	if list != nil && is_one_value(list) do list = prune(lab_wrapper_leaf(list))
	item := lab_mutlist(list) ? lab_collection_item(list.args[0]) : lab_list_item(list, l.private_owner)
	if lab_float_array(list) && lab_float_type(list.args[0]) do item = .I64
	if list.kind == .Named && is_list(list.info) && lab_boxed_number(list.args[0]) do item = .Obj
	if lab_float_list(list) do item = .I64
	if item == .Void do return 0, false
	a := lab_expr(l, base) or_return
	key := lab_list_key(list) or_return
	t := lab_body_type(l, e)
	once, read_once := lab_read_once_of(l, base)
	read_once &&= types_equal(list, lab_binding_type(l, once.list))
	if index == nil {
		if lab_kind(t) != .I64 do return 0, false
		if read_once do return once.length, true
		return lab_list_length(l, key, a, e.pos), true
	}
	if lab_kind(lab_body_type(l, index)) != .I64 do return 0, false
	if lab_float_list(list) {
		if !types_equal(t, list.args[0]) do return 0, false
	} else if !lab_list_matches(list, t, item) do return 0, false
	b := lab_expr(l, index) or_return
	if _, word := lab_list_word_item(l, list, item); word && ir_only_release {
		if read_once do return lab_list_at(l, key, item, t, once, b, lab_in_range(l, base, index), e.pos), true
		if lab_fixed_list(l, base) != nil && lab_in_range(l, base, index) do return lab_list_walk_item(l, key, item, t, a, b, e.pos, false), true
	}
	if lab_list_apart(l, list, item) {
		lab_list_check(l, key, .Obj, a, b, e.pos)
		return lab_list_walk_item(l, key, item, t, a, b, e.pos, false), true
	}
	return lab_list_index(l, key, item, t, a, b, e.pos), true
}

// Whether `xs[i]` is written as the check, then a read with none. In a program with tasks a failed check returns, and the caller looks at
// whether its task is being stopped after each call that can fail so. After one that checks and reads, it looks each time, also when the
// check passed: a read of the task's flag that LLVM can't move out of a loop, and a second way out of it, so no such loop was vectorized.
// A check of its own says whether it failed, so a read that's in range is followed by nothing. Release builds only, as
// what a loop reads once is.
lab_checks_apart :: proc(l: ^Lab_Lowering) -> bool {
	return ir_only_release && l.gen.tasks
}

// The same for a list, whose items must be ones that lab_list_walk_item reads: kept as a word each. A call that takes its place from its
// caller says that place in its own check.
lab_list_apart :: proc(l: ^Lab_Lowering, list: ^Type, item: Lab_Kind) -> bool {
	if !lab_checks_apart(l) || lab_callers_place(gf.emitting.f) do return false
	_, word := lab_list_word_item(l, list, item)
	return word
}

// The check alone, of a position in a list, or against a length read with it. Its Guard goes by what it returns: see lab_check_call.
lab_list_check :: proc(l: ^Lab_Lowering, key: string, of: Lab_Kind, list, index: int, pos: Pos) {
	call := Lab_Call{instance = aprintf("%s%s_%s_%s_%d", LAB_LIST_CHECK, of == .Obj ? "in" : "below", key, gf.fc.name, int(pos.line)), result = .Bool, no_release = true,
	                 params = slice.clone([]Lab_Kind{of, .I64}), takes = make([]bool, 2), records = make([]string, 3), args = slice.clone([]int{list, index})}
	if of == .Obj do call.records[1] = key
	lab_list_call(l, {.Check, key, lab_sum_at(pos), nil}, call, int(pos.line))
}

LAB_LIST_CHECK :: "fn_list_check_"
LAB_BYTES_CHECK :: "fn_bytes_check_"

// A call of a check that returns whether it failed, having panicked: the Guard after it branches on that, and never reads the task's flag.
lab_check_call :: proc(instance: string) -> bool {
	return strings.has_prefix(instance, LAB_LIST_CHECK) || strings.has_prefix(instance, LAB_BYTES_CHECK)
}

lab_list_length :: proc(l: ^Lab_Lowering, key: string, a: int, pos: Pos) -> int {
	return lab_collection_load(l, {.Length, key, "", nil}, "list_length", .I64, pos, a)
}

lab_list_index :: proc(l: ^Lab_Lowering, key: string, item: Lab_Kind, t: ^Type, a, b: int, pos: Pos, lent := false) -> int {
	at := lab_sum_at(pos)
	if lab_callers_place(gf.emitting.f) {
		// Keep the caller's line from the saved sl_at, just as the ordinary
		// caller-place entry uses it for its index check.
		at = ""
		append(&l.fn.calls, Lab_Call{instance = "fn_caller_restore", symbol = "fn_caller_restore", result = .I64, no_unwind = true,
		                             params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
		                             args = slice.clone([]int{l.caller})})
		lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(pos.line)})
	}
	if lent {
		// Checked, with no reference of its own: see lab_list_lend_read.
		call := Lab_Call{instance = aprintf("fn_list_lend_index_%s_%s_%d", key, gf.fc.name, int(pos.line)), result = item, lent = true,
		                 params = slice.clone([]Lab_Kind{.Obj, .I64}), takes = make([]bool, 2), records = make([]string, 3), args = slice.clone([]int{a, b})}
		call.records[0], call.records[1] = lab_record_key(t), key
		return lab_list_call(l, {.Index, key, at, t}, call, int(pos.line))
	}
	return lab_collection_load(l, {.Index, key, at, t}, "list_index", item, pos, a, b)
}

// `xs[i]` given to a call that only borrows it, in a release build, when it's read in place there
// (`gf.fc.lab_lent`): `xs` is a `List` local that can't be given another, so it holds the item through the call, and the item is lent,
// checked but with no reference of its own. False, with nothing lowered, where it can't be.
lab_list_lend_read :: proc(l: ^Lab_Lowering, e: ^Expr, v: Index_Expr) -> (result: int, success: bool) {
	if !ir_only_release || v.optional || v.index == nil || lab_fixed_list(l, v.base) == nil do return 0, false
	list := lab_body_type(l, v.base)
	if list == nil || list.kind != .Named || list.info != list_info || len(list.args) != 1 do return 0, false
	element := list.args[0]
	t := lab_body_type(l, e)
	if !types_equal(t, element) || lab_kind(lab_body_type(l, v.index)) != .I64 do return 0, false
	if lab_boxed_number(element) || lab_interface(element) || lab_json_box(element) || lab_result_inner(element) do return 0, false
	item := lab_list_item(list, l.private_owner)
	rep, ct := lab_con_kept_rep(l.gen, element)
	if item != .Obj || rep != .Word || ct == nil || !ct.heap || !lab_list_matches(list, t, item) do return 0, false
	key, known := lab_list_key(list)
	if !known do return 0, false
	a := lab_expr(l, v.base) or_return
	b := lab_expr(l, v.index) or_return
	if lab_in_range(l, v.base, v.index) do return lab_list_walk_item(l, key, item, t, a, b, e.pos, true), true
	if lab_list_apart(l, list, item) {
		lab_list_check(l, key, .Obj, a, b, e.pos)
		return lab_list_walk_item(l, key, item, t, a, b, e.pos, true), true
	}
	return lab_list_index(l, key, item, t, a, b, e.pos, true), true
}

// An item of a `List` that a loop goes through, at a position the loop knows is one of it: with no check, as the loop holds the list, which
// can't change. With `lent` it has no reference of its own, but the list's, as when the body only reads it (`lent_item`).
lab_list_walk_item :: proc(l: ^Lab_Lowering, key: string, item: Lab_Kind, t: ^Type, a, b: int, pos: Pos, lent: bool) -> int {
	call := Lab_Call{instance = aprintf("fn_list_%s_%s", lent ? "lend" : "item", key), result = item, lent = lent,
	                 params = slice.clone([]Lab_Kind{.Obj, .I64}), takes = make([]bool, 2), records = make([]string, 3), args = slice.clone([]int{a, b})}
	if item == .Obj do call.records[0] = lab_record_key(t)
	call.records[1] = key
	return lab_list_call(l, {.Item, key, "", t}, call, int(pos.line))
}

// Whether a loop's item can be `lab_list_walk_item`'s, and lent: a release build's, from a `List`, kept in memory as a word.
lab_list_item_read :: proc(l: ^Lab_Lowering, iterable, element: ^Type, item: Lab_Kind, b: ^Binding) -> (unchecked, lent: bool) {
	if !ir_only_release || iterable == nil || iterable.kind != .Named || iterable.info != list_info do return false, false
	if lab_boxed_number(element) || lab_interface(element) || lab_json_box(element) || lab_result_inner(element) do return false, false
	rep, ct := lab_con_kept_rep(l.gen, element)
	if rep != .Word || item != .I64 && item != .Obj && item != .Str do return false, false
	// Any item of a `List` is lent, a string too.
	return true, (item == .Obj || item == .Str) && ct != nil && ct.heap && b.lent_item && !b.boxed && !b.is_var
}

// A list whose length and where its items are a loop read once, before it, in locals.
Lab_Read_Once :: struct {
	list: ^Binding,
	length, items: int, // the items' address as a word
}

// Before a `for` over a range in a release build: the length of each list its body indexes, and where its items are, read once, when
// nothing in the body can change them. Read through the list each time, LLVM has to take a store to an item
// as perhaps a change to where the items are, and can't tell how far the loop reaches into them. Returns how many it read, for the loop to
// take back after.
lab_read_lists_once :: proc(l: ^Lab_Lowering, body: ^Block, pos: Pos) -> int {
	if !ir_only_release do return 0
	lists := make([dynamic]^Binding, context.temp_allocator)
	if !lab_leaves_lists_alone(l, body, &lists) do return 0
	start := len(l.read_once)
	outer: for list in lists {
		for r in l.read_once do if r.list == list do continue outer
		t := lab_binding_type(l, list)
		id, held := l.locals[list]
		if !held || t == nil || t.kind != .Named || !is_list(t.info) || len(t.args) != 1 || l.fn.code[id].kind != .Obj || l.fn.code[id].op == .Slot do continue
		item := lab_mutlist(t) ? lab_collection_item(t.args[0]) : lab_list_item(t, l.private_owner)
		if lab_float_list(t) do item = .I64 // its items' bits, as lab_list_read has them
		if _, word := lab_list_word_item(l, t, item); !word do continue
		key, known := lab_list_key(t)
		if !known do continue
		length := lab_list_length(l, key, id, pos)
		items := lab_collection_load(l, {.Items, key, "", nil}, "list_items", .I64, pos, id)
		append(&l.read_once, Lab_Read_Once{list, length, items})
	}
	return len(l.read_once) - start
}

// Whether a loop's body can't change a list's length or where its items are. It calls no function,
// and its only operators, conversions and comparisons are on numbers and the like. Notes in `lists` each local list it indexes.
lab_leaves_lists_alone :: proc(l: ^Lab_Lowering, b: ^Block, lists: ^[dynamic]^Binding) -> bool {
	if b == nil do return true
	for s in b.stmts {
		#partial switch v in s.v {
		case Let_Stmt:
			if v.otherwise != nil || let_pattern(v) != nil || !lab_leaves_lists_alone_expr(l, v.value, lists) do return false
		case Assign_Stmt:
			if !lab_leaves_lists_alone_expr(l, v.target, lists) || !lab_leaves_lists_alone_expr(l, v.value, lists) do return false
		case Expr_Stmt:
			if !lab_leaves_lists_alone_expr(l, v.expr, lists) do return false
		case Jump_Stmt:
		case:
			return false
		}
	}
	return true
}

lab_leaves_lists_alone_expr :: proc(l: ^Lab_Lowering, e: ^Expr, lists: ^[dynamic]^Binding) -> bool {
	if e == nil do return true
	plain :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
		t := lab_body_type(l, e)
		return t != nil && canon(t).kind == .Prim
	}
	#partial switch v in e.v {
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit:
		return true
	case Ident:
		_, is_local := e.res.(Res_Local)
		return is_local
	case Field_Expr:
		return !field_optional(v) && lab_leaves_lists_alone_expr(l, v.base, lists)
	case Binary:
		return plain(l, e) && plain(l, v.left) && plain(l, v.right) && lab_leaves_lists_alone_expr(l, v.left, lists) && lab_leaves_lists_alone_expr(l, v.right, lists)
	case Unary:
		return plain(l, e) && lab_leaves_lists_alone_expr(l, v.value, lists)
	case If_Expr:
		return v.let_name == "" && len(if_clauses(v)) == 0 && lab_leaves_lists_alone_expr(l, v.cond, lists) && lab_leaves_lists_alone(l, v.then, lists) && lab_leaves_lists_alone_expr(l, v.otherwise, lists)
	case Block_Expr:
		return lab_leaves_lists_alone(l, v.block, lists)
	case Call:
		res, is_conversion := e.res.(Res_Conversion)
		return is_conversion && res.info.kind == .Prim && !v.asks && len(v.args) == 1 && plain(l, v.args[0].value) && lab_leaves_lists_alone_expr(l, v.args[0].value, lists)
	case Index_Expr:
		t := lab_body_type(l, v.base)
		if t != nil do t = canon(t)
		if v.optional || t == nil || t.kind != .Named || !t.info.is_prelude || t.info.name != "List" && t.info.name != "MutList" do return false
		if !lab_leaves_lists_alone_expr(l, v.base, lists) || !lab_leaves_lists_alone_expr(l, v.index, lists) do return false
		if _, is_name := v.base.v.(Ident); is_name {
			res := v.base.res.(Res_Local)
			if !res.binding.is_var && !res.binding.boxed && res.binding in l.locals && !slice.contains(lists[:], res.binding) do append(lists, res.binding)
		}
		return true
	}
	return false
}

// What a loop read of a list once, if `e` names one.
lab_read_once_of :: proc(l: ^Lab_Lowering, e: ^Expr) -> (Lab_Read_Once, bool) {
	if _, is_name := e.v.(Ident); !is_name do return {}, false
	res, is_local := e.res.(Res_Local)
	if !is_local do return {}, false
	for r in l.read_once do if r.list == res.binding do return r, true
	return {}, false
}

// Whether `xs[i]` is at a position of `xs` that a loop around it goes through, so it can't be out of range: `xs` is a `List`, which never
// changes, or one the loop read once, and neither `xs` nor `i` can be given another.
lab_in_range :: proc(l: ^Lab_Lowering, base, index: ^Expr) -> bool {
	if index == nil do return false
	if _, is_name := base.v.(Ident); !is_name do return false
	if _, is_name := index.v.(Ident); !is_name do return false
	list, is_list := base.res.(Res_Local)
	at, is_local := index.res.(Res_Local)
	if !is_list || !is_local do return false
	for r in l.in_range do if r[0] == list.binding && r[1] == at.binding do return true
	return false
}

// A `List` local that can't be given another.
lab_fixed_list :: proc(l: ^Lab_Lowering, e: ^Expr) -> ^Binding {
	if _, is_name := e.v.(Ident); !is_name do return nil
	res, is_local := e.res.(Res_Local)
	if !is_local || res.binding.is_var || res.binding.boxed do return nil
	t := lab_binding_type(l, res.binding)
	if t == nil || t.kind != .Named || t.info != list_info do return nil
	return res.binding
}

// Whether a list's items are kept as a word each, which the adapters that read and write through the address of the items take.
lab_list_word_item :: proc(l: ^Lab_Lowering, t: ^Type, item: Lab_Kind) -> (rep: Lab_Con_Rep, ok: bool) {
	if t == nil || len(t.args) != 1 do return .Unknown, false
	element := t.args[0]
	if lab_boxed_number(element) || lab_interface(element) || lab_json_box(element) || lab_result_inner(element) || lab_ref_option(element) do return .Unknown, false
	rep, _ = lab_con_kept_rep(l.gen, element)
	return rep, rep == .Word && (item == .I64 || item == .Obj)
}

// `xs[i]` of a list a loop read once: through the address of its items, checked against the length read with it, or with no check when
// it's at the loop's own position.
lab_list_at :: proc(l: ^Lab_Lowering, key: string, item: Lab_Kind, t: ^Type, r: Lab_Read_Once, index: int, known: bool, pos: Pos) -> int {
	known := known
	if !known && lab_checks_apart(l) {
		lab_list_check(l, key, .I64, r.length, index, pos)
		known = true
	}
	n := known ? 2 : 3
	call := Lab_Call{instance = aprintf("fn_list_%s_%s", known ? "at_known" : "at", key), result = item,
	                 params = make([]Lab_Kind, n), takes = make([]bool, n), records = make([]string, n + 1), args = make([]int, n)}
	at := ""
	if !known {
		at = lab_sum_at(pos)
		call.instance = aprintf("%s_%s_%d", call.instance, gf.fc.name, int(pos.line))
		call.params[2], call.args[2] = .I64, r.length
	}
	call.params[0], call.args[0], call.params[1], call.args[1] = .I64, r.items, .I64, index
	if item == .Obj do call.records[0] = lab_record_key(t)
	return lab_list_call(l, {known ? .AtKnown : .At, key, at, t}, call, int(pos.line))
}

// `xs[i] = value` of a list a loop read once, the same way. Its items are numbers, so nothing is let go of.
lab_list_put :: proc(l: ^Lab_Lowering, key: string, t: ^Type, r: Lab_Read_Once, index, value: int, known: bool, pos: Pos) {
	known := known
	if !known && lab_checks_apart(l) {
		lab_list_check(l, key, .I64, r.length, index, pos)
		known = true
	}
	n := known ? 3 : 4
	call := Lab_Call{instance = aprintf("fn_list_%s_%s", known ? "put_known" : "put", key), result = .I64,
	                 params = make([]Lab_Kind, n), takes = make([]bool, n), records = make([]string, n + 1), args = make([]int, n)}
	at := ""
	if !known {
		at = lab_sum_at(pos)
		call.instance = aprintf("%s_%s_%d", call.instance, gf.fc.name, int(pos.line))
		call.params[3], call.args[3] = .I64, r.length
	}
	call.params[0], call.args[0], call.params[1], call.args[1], call.params[2], call.args[2] = .I64, r.items, .I64, index, .I64, value
	lab_list_call(l, {known ? .PutKnown : .Put, key, at, t}, call, int(pos.line))
}

// Borrow one concrete holder and optionally pass a slot or change counter.
lab_collection_load :: proc(l: ^Lab_Lowering, site: Lab_List, name: string, kind: Lab_Kind, pos: Pos, owner: int, word := -1) -> int {
	// Keep the source site distinct until publication. For index checks
	// lab_invoke adds the location word before we share the adapter.
	n := word < 0 ? 1 : 2
	call := Lab_Call{instance = aprintf("fn_%s_%s", name, site.key), result = kind,
	                 params = make([]Lab_Kind, n), takes = make([]bool, n), records = make([]string, n+1), args = make([]int, n)}
	if site.at != "" do call.instance = aprintf("%s_%s_%d", call.instance, gf.fc.name, int(pos.line))
	if kind == .Obj do call.records[0] = lab_record_key(site.item)
	call.params[0], call.records[1], call.args[0] = .Obj, site.key, owner
	if word >= 0 do call.params[1], call.args[1] = .I64, word
	return lab_list_call(l, site, call, int(pos.line))
}

lab_list_literal :: proc(l: ^Lab_Lowering, e: ^Expr, v: List_Lit) -> (result: int, success: bool) {
	n := len(v.items)
	list := lab_body_type(l, e)
	if list == nil || list.kind != .Named || list.info != list_info || len(list.args) != 1 do return 0, false
	element := list.args[0]
	item := lab_list_item(list)
	floating := lab_float_word(element) || lab_f32_type(element)
	if floating || lab_narrow_int(element) do item = .I64
	held := lab_interface(element)
	aggregate := held || lab_result_inner(element)
	// A build passes an optional interface as its nullable box, which the list keeps inline.
	nullable := lab_interface_option(element)
	if aggregate || nullable do item = .Obj
	// An empty list needs no item operations, even for an item with no
	// standalone IR representation (such as a generic one-value wrapper).
	if item == .Void && n != 0 do return 0, false
	key := lab_list_key(list) or_return
	// A build's `[]` is one immortal object for each type of list, made once, as a top-level constant's is.
	if n == 0 do return lab_ir_empty_list(l, e.pos, list, key)
	width := item == .Optional ? 2 : 1
	words := n * width
	call := Lab_Call{instance = aprintf("fn_list_make_%s_%d", key, n), result = .Obj,
	                 params = make([]Lab_Kind, words), takes = make([]bool, words), args = make([]int, words),
	                 records = make([]string, words + 1)}
	call.records[0] = key
	line := int(e.pos.line)
	// The list, once there's one, and the words already in it.
	xs, given := -1, 0
	if l.onto == e {
		// It's this body's own, which hands it on.
		xs = l.onto_list
		if own, ok := slice.linear_search(l.owned[:], xs); ok {
			ordered_remove(&l.owned, own)
			append(&l.temps, xs)
		} else do return 0, false
	}
	// Evaluate every item before transferring any references. A long literal's go in a part at a time: see lab_list_part.
	at := 0
	long := Lab_List_Long{start = len(l.fn.code), exits = len(l.exits), may = l.assert_values == nil}
	past := 0 // the items before this one are done
	for value, i in v.items {
		if i < past do continue
		if size := lab_list_part_size(l, &long, i, n); size > 0 {
			if captures, ok := lab_list_part_reads(l, v.items[i:i+size]); ok {
				if xs < 0 do xs = lab_list_reserve(l, key, n, line)
				xs = lab_list_append(l, key, element, call, xs, given, at, width, line)
				at += size * width
				given, past = at, i + size
				if grown, made := lab_list_part(l, list, key, v.items[i:past], captures, xs); made {
					xs = grown
					continue
				}
				// Nothing was added, so these go in as the rest do.
				at -= size * width
				given, past, long.may = at, i, false
			} else do long.here = i + size
		}
		if nullable {
			if !types_equal(element, lab_body_type(l, value)) do return 0, false
			call.args[at] = lab_ref_value(l, value) or_return
			call.params[at], call.takes[at], call.records[at+1] = .Obj, true, lab_record_key(element)
			at += 1
			continue
		}
		if held {
			// List storage owns each pair inline, even if another element
			// uses the same box. Transfer only after every operand succeeds.
			call.args[at] = lab_maybe_interface(l, value, element) or_return
			call.params[at], call.takes[at], call.records[at+1] = .Obj, true, lab_record_key(element)
			at += 1
			continue
		}
		if lab_closure_type(element) {
			actual := lab_body_type(l, value)
			if !lab_closure_type(actual) do return 0, false
			id := lab_expr(l, value) or_return
			if !types_equal(element, actual) do id = lab_closure_convert(l, value, id, actual, element) or_return
			call.args[at] = id
			call.params[at], call.takes[at], call.records[at+1] = .Obj, true, lab_record_key(element)
			at += 1
			continue
		}
		if lab_reply_set(element) {
			id: int
			if lab_option_type(lab_body_type(l, value)) {
				id = lab_set_expr(l, value, element) or_return // a pair, as `[Some(4)]` of a `List<int? | int>`
			} else {
				id = lab_expr(l, value) or_return
				id = lab_set_coerce(l, value, id, element) or_return
			}
			call.args[at] = id
			call.params[at], call.takes[at], call.records[at+1] = .Obj, true, lab_record_key(element)
			at += 1
			continue
		}
		if lab_result_inner(element) {
			call.args[at] = lab_held_value(l, value, element) or_return
			call.params[at], call.takes[at], call.records[at+1] = .Obj, true, lab_record_key(element)
			at += 1
			continue
		}
		if lab_narrow_int(element) {
			call.params[at] = item
			call.args[at] = lab_number_value(l, value, element) or_return
			at += 1
			continue
		}
		if floating {
			if !types_equal(lab_call_type(lab_body_type(l, value)), lab_call_type(element)) do return 0, false
			call.params[at] = item
			if lab_f32_type(element) do call.args[at] = lab_number_value(l, value, element) or_return
			else do call.args[at] = lab_float_value(l, value) or_return
			at += 1
			continue
		}
		if !lab_list_matches(list, lab_body_type(l, value), item) do return 0, false
		at = lab_taken_argument(l, &call, at, element, value) or_return
	}
	if xs < 0 {
		if words <= 6 do return lab_list_call(l, {.Make, key, "", element}, call, line), true
		xs = lab_list_reserve(l, key, n, line)
	}
	return lab_list_append(l, key, element, call, xs, given, at, width, line), true
}

// An empty list with room for `n` items.
@(private = "file")
lab_list_reserve :: proc(l: ^Lab_Lowering, key: string, n, line: int) -> int {
	size := lab_add(l, {op = .Const, kind = .I64, value = i64(n)})
	reserve := Lab_Call{instance = aprintf("fn_list_reserve_%s", key), result = .Obj,
	                    params = slice.clone([]Lab_Kind{.I64}), takes = make([]bool, 1),
	                    args = slice.clone([]int{size}), records = slice.clone([]string{key, ""})}
	return lab_list_call(l, {.Reserve, key, "", nil}, reserve, line)
}

// `xs` with the items added that are these words of `call`, which is what one call to make the list would take.
@(private = "file")
lab_list_append :: proc(l: ^Lab_Lowering, key: string, element: ^Type, call: Lab_Call, xs, from, to, width, line: int) -> int {
	// Keep each chunk in the six register arguments regardless of length.
	// The first word transfers the private owner. Never split a pair.
	xs := xs
	chunk := 5 / width * width
	for start := from; start < to; start += chunk {
		end := min(to, start + chunk)
		count := end - start
		part := Lab_Call{instance = aprintf("fn_list_append_%s_%d", key, count), result = .Obj,
		                 params = make([]Lab_Kind, count+1), takes = make([]bool, count+1),
		                 args = make([]int, count+1), records = make([]string, count+2)}
		part.args[0], part.params[0], part.takes[0] = xs, .Obj, true
		part.records[0], part.records[1] = key, key
		copy(part.args[1:], call.args[start:end])
		copy(part.params[1:], call.params[start:end])
		copy(part.takes[1:], call.takes[start:end])
		copy(part.records[2:], call.records[start+1:end+1])
		xs = lab_list_call(l, {.Append, key, "", element}, part, line)
	}
	return xs
}

// A function holds LAB_VERIFY_LIMIT nodes, which a literal of a few thousand records, or a table of a feature file, is more than, and long
// before that LLVM takes far longer over one function than over the same code in several. So once the items so far say that a literal would
// take its function past a quarter of that, the rest are put in the list by functions of their own, each with about LAB_LIST_PART nodes: the
// closure `(xs) => [...xs, items]`, made and called where the items are written. The items before go in the list first, so everything is
// worked out in the order it's written. If an item panics, the function it's in lets go of the list, as it's been handed it, and of the
// items in it. A part is a literal too, so one with longer items than the first ones is split again.
@(private = "file")
LAB_LIST_PART :: 1024

@(private = "file")
LAB_LIST_LONG :: LAB_VERIFY_LIMIT / 4

@(private = "file")
Lab_List_Long :: struct {
	start: int, // the function's nodes before the literal
	exits: int, // the exits counted in `owed`, from the first in the literal
	owed: int, // the nodes that `lab_complete` writes to let go of what those hold
	may: bool, // whether parts of it can be functions of their own
	size: int, // the items in a part, once it's too long
	here: int, // the items before this one can't be in another function
}

// How many of the items from `i` on go in a function of their own, or 0.
@(private = "file")
lab_list_part_size :: proc(l: ^Lab_Lowering, long: ^Lab_List_Long, i, n: int) -> int {
	if !long.may do return 0
	if long.size == 0 {
		// In a program with tasks each call that can fail is an exit, which lets go of the items so far. Exits share the end of that where
		// they hold the same, but one that holds something else below the last items shares none of theirs, so it can be most of the code.
		for ; long.exits < len(l.exits); long.exits += 1 {
			exit := l.exits[long.exits]
			held := exit.owned[1] - exit.owned[0] + exit.temps[1] - exit.temps[0]
			long.owed += 2 + held - (long.exits > 0 ? lab_exits_share(l, l.exits[long.exits-1], exit) : 0)
		}
		if i < 8 do return 0
		used := max(1, len(l.fn.code) - long.start + long.owed)
		if len(l.fn.code) + long.owed + used * (n - i) / i <= LAB_LIST_LONG do return 0
		long.size = max(1, LAB_LIST_PART * i / used)
	}
	return i < long.here ? 0 : min(long.size, n - i)
}

// How many of what two exits hold are the same, from the bottom.
@(private = "file")
lab_exits_share :: proc(l: ^Lab_Lowering, a, b: Lab_Exit) -> (same: int) {
	held :: proc(l: ^Lab_Lowering, exit: Lab_Exit, at: int) -> int {
		owned := exit.owned[1] - exit.owned[0]
		if at < owned do return l.exit_ids[exit.owned[0]+at]
		if at - owned < exit.temps[1] - exit.temps[0] do return l.exit_ids[exit.temps[0]+at-owned]
		return -1
	}
	for held(l, a, same) >= 0 && held(l, a, same) == held(l, b, same) do same += 1
	return
}

// The locals that these items read, which a function of their own is handed. Not `ok` if they can't be in one: they leave the function
// they're written in, read a `var` that's kept in it, or name what has to be let go of at its last use.
@(private = "file")
lab_list_part_reads :: proc(l: ^Lab_Lowering, items: []^Expr) -> (captures: []^Binding, ok: bool) {
	Reads :: struct {
		l: ^Lab_Lowering,
		captures: [dynamic]^Binding,
		stays: bool,
	}
	reads := Reads{l = l}
	visit := Tree_Visit{data = &reads, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		reads := (^Reads)(v.data)
		if _, leaves := e.v.(Try_Expr); leaves && v.lambdas == 0 do reads.stays = true
		local, is_local := e.res.(Res_Local)
		if !is_local || local.binding == nil do return
		b, l := local.binding, reads.l
		if !(b in l.locals || b in l.numbers || b in l.floats || b in l.chars || b in l.options || b in l.box_locals || b in l.list_slots) do return
		if slice.contains(reads.captures[:], b) do return
		if t := lab_binding_type(l, b); b.is_var && !b.boxed || lab_movable_owner(t) || lab_handle_owner(t) do reads.stays = true
		append(&reads.captures, b)
	}, stmt = proc(v: ^Tree_Visit, s: ^Stmt) {
		if v.lambdas > 0 do return
		#partial switch _ in s.v {
		case Return_Stmt, Jump_Stmt: (^Reads)(v.data).stays = true
		}
	}}
	for item in items do tree_visit_expr(&visit, item)
	return reads.captures[:], !reads.stays && len(reads.captures) < LAB_MAX_ENTRY
}

// `xs`, which is taken, with these items added by a function of their own. If it can't be made, nothing is taken.
@(private = "file")
lab_list_part :: proc(l: ^Lab_Lowering, list: ^Type, key: string, items: []^Expr, captures: []^Binding, xs: int) -> (grown: int, ok: bool) {
	first, last := items[0], items[len(items)-1]
	t := lab_canon(new_clone(Type{kind = .Fn, params = slice.clone([]^Type{list}), ret = list}))
	param := new_clone(Binding{name = "$items", type = list, pos = first.pos, used = true})
	body := new_clone(Expr{pos = first.pos, end = last.end, v = List_Lit{items}, type = list})
	lambda := new_clone(Expr{pos = first.pos, end = last.end, type = t,
	                         v = Lambda{params = slice.clone([]Lambda_Param{{name = param.name, pos = first.pos}}), body = body, extra = new_clone(Lambda_Extra{appends = true})},
	                         res = new_res(Res_Lambda_Data{captures = captures, params = slice.clone([]^Binding{param})})})
	// What stops it stops only the part, as its items can still go in here.
	gap: Lab_Gap
	if l.gap != nil do gap = l.gap^
	self, made := lab_closure_value(l, lambda)
	if !made {
		if l.gap != nil do l.gap^ = gap
		return 0, false
	}
	name := aprintf("fn_indirect_%s_%d", gf.fc.name, len(l.fn.calls))
	l.closures[name] = {signature = t}
	append(&l.fn.calls, Lab_Call{instance = name, symbol = name, result = .Obj, params = slice.clone([]Lab_Kind{.Obj, .Obj}), takes = slice.clone([]bool{false, true}),
	                             records = slice.clone([]string{key, lab_record_key(t), key}), args = slice.clone([]int{self, xs})})
	grown = lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(first.pos.line)})
	// The closure has done its work, and there can be many.
	if at, held := slice.linear_search(l.temps[:], self); held {
		ordered_remove(&l.temps, at)
		lab_add(l, {op = .Release, a = self})
	}
	return grown, true
}
