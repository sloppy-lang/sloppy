package sloppy

import "core:slice"
import "core:strings"

// `Weak<T>` is an opaque one-value wrapper around `$Erased`, so its C type is
// the counted `$Erased` object. The runtime's slot is shared and counted; the
// referent is only borrowed and never kept strongly alive by `Weak.new`.
lab_weak :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info.is_prelude && t.info.name == "Weak" && len(t.args) == 1
}

// Keep Weak in the late pass only: its calls use the runtime directly, and
// the C walk records last-use moves that the IR mirrors for exact timing.
lab_weak_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if l.early || res.f.library != "prelude" || res.f.owner == nil || !res.f.owner.is_prelude ||
	   res.f.owner.name != "Weak" {
		return 0, false
	}
	t := lab_body_type(l, e)
	switch res.f.name {
	case "new":
		if !lab_weak(t) || len(t.args) != 1 || res.receiver != nil || len(res.slots) != 1 || res.slots[0] == nil do return 0, false
		arg := res.slots[0]
		actual := lab_body_type(l, arg)
		if !types_equal(t.args[0], actual) do return 0, false
		kind := lab_kind(actual, l.private_owner)
		if kind != "str" && kind != "obj" do return 0, false
		id := lab_expr(l, arg) or_return
		if l.fn.code[id].kind != kind do return 0, false
		name := aprintf("fn_weak_new_%s_%d", l.gen.fc.name, len(l.fn.calls))
		call := Lab_Call{instance = name, result = "obj", params = slice.clone([]string{kind}),
		                 takes = slice.clone([]bool{false}), args = slice.clone([]int{id}),
		                 records = slice.clone([]string{lab_record_key(t), kind == "obj" ? lab_record_key(actual) : ""})}
		return lab_text_call(l, e, call), true
	case "get":
		if !res.f.has_self || res.receiver == nil || len(res.slots) != 0 || !lab_ref_option(t) || len(t.args) != 1 do return 0, false
		base := lab_body_type(l, res.receiver)
		lifted := false
		weak := base
		if !lab_weak(weak) {
			if !lab_ref_option(base) || len(base.args) != 1 || !lab_weak(base.args[0]) do return 0, false
			lifted, weak = true, prune(base.args[0])
		}
		if !types_equal(t.args[0], weak.args[0]) do return 0, false
		if !lifted {
			id := lab_expr(l, res.receiver) or_return
			if l.fn.code[id].kind != "obj" do return 0, false
			return lab_weak_get(l, e, id, t, weak), true
		}
		// Optional chaining keeps the receiver alive on both edges.
		recv := lab_ref_value(l, res.receiver) or_return
		present := lab_ref_present(l, res.receiver, recv)
		lab_take(l, recv)
		slot := lab_join_slot(l, "obj")
		miss := lab_add(l, {op = "unless", a = present})
		// The receiver is no longer a temporary. Both successful arms
		// release it below, but either getter can also unwind.
		append(&l.owned, recv)
		start := len(l.temps)
		arg := lab_ref_get(l, res.receiver, recv)
		id := lab_weak_get(l, e, arg, t, weak)
		lab_take(l, id)
		lab_join_store(l, slot, id, "obj")
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		pop(&l.owned)
		lab_add(l, {op = "release", a = recv})
		done := lab_add(l, {op = "jump"})
		l.fn.code[miss].target = len(l.fn.code)
		lab_add(l, {op = "release", a = recv})
		none := lab_ref_none(l, e, lab_record_key(t))
		lab_take(l, none)
		lab_join_store(l, slot, none, "obj")
		l.fn.code[done].target = len(l.fn.code)
		return lab_join_value(l, slot, "obj"), true
	}
	return 0, false
}

// A factory can keep a weak reference out of sight of this caller. Move
// a last argument even when the checker wraps the local in Some on the
// way to a nullable parameter. The liveness walk excludes outer captures.
lab_ir_callback_owner :: proc(l: ^Lab_Lowering, slot: ^Expr) {
	if slot == nil do return
	arg := slot
	if some, ok := slot.res.(Res_Variant_Call); ok && some.info == option_info && len(some.slots) == 1 {
		arg = some.slots[0]
	}
	if arg == nil || !arg.moves do return
	local, ok := arg.res.(Res_Local)
	if !ok || local.binding.boxed || local.binding.no_move do return
	t := lab_binding_type(l, local.binding)
	if lab_move_slot_type(t) || lab_interface_option(t) do l.move_bindings[local.binding] = true
}

// Ordinary references whose local can move on its last read. Aggregates
// with their own ABI keep their existing lowering.
lab_move_slot_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	if t.kind == .Named && (t.info.kind == .Foreign || lab_extern_handle(t) || lab_db_handle(t)) do return false
	if lab_ref_option(t) do return !lab_interface_option(t)
	if lab_interface(t) || lab_interface_option(t) || lab_aggregate_arg(t) || lab_result_type(t) do return false
	kind := lab_kind(t)
	return kind == "str" || kind == "obj"
}

// A last-use read moves the owned reference out of its local slot and leaves
// an empty owner behind, matching the C walk's zeroed local.
lab_move_slot_local :: proc(l: ^Lab_Lowering, e: ^Expr, slot: int, kind: string) -> int {
	empty: int
	if kind == "str" {
		empty = lab_text_call(l, e, {instance = "fn_str_none", result = "str"})
	} else {
		empty = lab_ref_none(l, e, lab_record_key(lab_body_type(l, e)))
	}
	lab_take(l, empty)
	value := lab_join_value(l, slot, kind)
	lab_add(l, {op = "store", a = slot, b = empty})
	return value
}

lab_weak_bridge :: proc(out: ^strings.Builder, call: Lab_Call) -> bool {
	switch {
	case strings.has_prefix(call.instance, "fn_weak_new_"):
		strings.write_string(out, "return sl_weak_new((SlObj *)sl_a0); }\n")
	case strings.has_prefix(call.instance, "fn_weak_get_"):
		strings.write_string(out, "return sl_weak_get(sl_a0); }\n")
	case call.instance == "fn_str_none":
		strings.write_string(out, "return NULL; }\n")
	case:
		return false
	}
	return true
}

lab_weak_get :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, t, weak: ^Type) -> int {
	name := aprintf("fn_weak_get_%s_%d", l.gen.fc.name, len(l.fn.calls))
	call := Lab_Call{instance = name, result = "obj", params = slice.clone([]string{"obj"}),
	                 takes = slice.clone([]bool{false}), args = slice.clone([]int{id}),
	                 records = slice.clone([]string{lab_record_key(t), lab_record_key(weak)})}
	return lab_text_call(l, e, call)
}
