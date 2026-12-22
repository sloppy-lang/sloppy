package sloppy

import "core:slice"
import "core:strings"

// Local options never cross the machine ABI as an aggregate. Keep two
// ordinary value IDs so Some(-1) is distinct from None. Only a producer
// with a non-negative range (a code point or a byte offset) uses -1.
Lab_Option :: struct {
	present, value: int,
}

// Only a borrowed presence test can accept an otherwise unrepresentable
// payload. The ordinary C entry projects the outer tag (Some(None) is
// present). Never publish this reduced signature as an ordinary callee.
lab_option_tag_self :: proc(inst: ^Instance) -> bool {
	f := inst.f
	return f.owner == option_info && f.library == "prelude" && f.has_self &&
	       (f.name == "isSome" || f.name == "isNone") && len(inst.params) == 1 &&
	       types_equal(inst.ret, t_bool) && !lab_instance_value(inst.params[0]) && param_borrowed(f, 0)
}

lab_arity :: proc(params: []^Type) -> int {
	n := len(params)
	for t in params do if lab_option_type(t) do n += 1
	return n
}

lab_expect :: proc(f: ^Fn_Info) -> bool {
	return f.library == "prelude" && f.has_self && f.name == "expect" &&
	       (f.owner == option_info || f.owner == result_info)
}

// Adapt a call to a function still emitted as ordinary C. Don't inspect
// the inactive union member. A direct lab-to-lab call needs no adapter.
lab_option_adapter :: proc(out: ^strings.Builder, name: string, inst: ^Instance) {
	lab_copy_result_args(out, inst.params, inst)
	pair := lab_kind(inst.ret) == .Optional
	ref := lab_ref_option(inst.ret)
	io := lab_interface_option(inst.ret)
	lab_unpack_args(out, inst)
	if pair || ref || io || lab_float_word(inst.ret) || lab_f32_type(inst.ret) || lab_interface(inst.ret) {
		sbprintf(out, "%s r = ", lab_option_c_type(inst.ret))
	} else do strings.write_string(out, "return ")
	sbprintf(out, "%s(", name)
	lab_option_arguments(out, inst.params, inst)
	strings.write_string(out, "); ")
	lab_option_result(out, pair, ref)
	if lab_interface(inst.ret) do lab_interface_result(out, lab_result_box(inst.ret))
	if io {
		payload := prune(inst.ret).args[0]
		ct := lab_result_box(payload)
		sbprintf(out, "void *out = NULL; if (r.tag == 0) {{ %s *b = sl_alloc(sizeof(*b), %s); b->v = r.as.v_f_Some.sl_p0; out = b; }} return out; ", ct.held, ct.rc ? ct.held_drop : "NULL")
	}
	if lab_float_word(inst.ret) do strings.write_string(out, "int64_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	if lab_f32_type(inst.ret) do strings.write_string(out, "uint32_t bits; memcpy(&bits, &r, sizeof bits); return bits; ")
	strings.write_string(out, "}\n")
}

lab_unpack_args :: proc(out: ^strings.Builder, inst: ^Instance) {
	lab_unpack_arguments(out, inst.params, 0, inst.f)
}

// Restore typed locals before lab_option_arguments emits the argument list.
lab_unpack_arguments :: proc(out: ^strings.Builder, params: []^Type, first: int, f: ^Fn_Info = nil) {
	at := first
	for t, i in params {
		if lab_float_word(t) do sbprintf(out, "double x%d; memcpy(&x%d, &sl_a%d, sizeof(double)); ", at, at, at)
		if lab_f32_type(t) do sbprintf(out, "uint32_t b%d = (uint32_t)sl_a%d; float x%d; memcpy(&x%d, &b%d, sizeof(float)); ", at, at, at, at, at)
		if lab_interface_option(t) do lab_interface_unpack(out, t, at, f != nil && param_borrowed(f, i))
		at += lab_option_type(t) ? 2 : 1
	}
}

lab_option_result :: proc(out: ^strings.Builder, pair, ref: bool) {
	if pair do strings.write_string(out, "return (LabOptional){r.tag, r.tag == 0 ? r.as.v_f_Some.sl_p0 : 0}; ")
	if ref do strings.write_string(out, "return r.tag == 0 ? r.as.v_f_Some.sl_p0 : NULL; ")
}

lab_option_arguments :: proc(out: ^strings.Builder, params: []^Type, inst: ^Instance = nil, by_pointer: []bool = nil) {
	at := inst == nil ? 1 : 0
	for t, i in params {
		if at > 0 do strings.write_string(out, ", ")
		if inst == nil ? lab_aggregate_arg(t) : lab_box_param(inst, i) {
			if by_pointer != nil && by_pointer[i] do strings.write_string(out, "&")
			sbprintf(out, "((%s *)sl_a%d)->v", lab_result_box(t).held, at)
			at += 1
		} else if lab_float_word(t) || lab_f32_type(t) {
			sbprintf(out, "x%d", at)
			at += 1
		} else if lab_interface_arg(t) {
			sbprintf(out, "sl_t%d", at)
			at += 1
		} else do at = lab_value_argument(out, t, at)
	}
}

// Restore a stored or passed option from its IR words. A null reference
// denotes None; a scalar's presence is independent of its payload.
lab_value_argument :: proc(out: ^strings.Builder, t: ^Type, at: int) -> int {
	if lab_ref_option(t) {
		sbprintf(out, "(%s){{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}}", lab_option_c_type(t), at, at)
	} else if w := lab_wrapped_option(t); w != nil {
		sbprintf(out, "(%s){{.tag = sl_a%d == NULL, .as.v_f_Some.sl_p0 = sl_a%d}}", lab_option_c_type(w), at, at)
	} else if lab_option_type(t) {
		sbprintf(out, "(%s){{.tag = !sl_a%d, .as.v_f_Some.sl_p0 = sl_a%d}}", lab_option_c_type(t), at, at+1)
		return at + 2
	} else do sbprintf(out, "sl_a%d", at)
	return at + 1
}

// A list takes its items and a closure entry takes its arguments. Keep
// ownership with the caller until lab_invoke has every argument.
lab_taken_argument :: proc(l: ^Lab_Lowering, call: ^Lab_Call, at: int, t: ^Type, arg: ^Expr, borrowed := false) -> (next: int, success: bool) {
	if lab_option_type(t) {
		opt := lab_option(l, arg) or_return
		call.params[at], call.args[at] = .Bool, opt.present
		call.params[at+1], call.args[at+1] = .I64, opt.value
		return at + 2, true
	}
	if lab_reply_set(t) {
		call.params[at], call.records[at+1] = .Obj, lab_record_key(t)
		call.args[at] = lab_set_expr(l, arg, t) or_return
		append(&l.held_types, t)
	} else if lab_boxed_number(t) || lab_json_wrapper(t) || lab_held_option(t) || lab_json_box(t) || lab_result_type(t) {
		// The typed adapter copies the payload. The IR keeps its box.
		if l.early || !types_equal(t, lab_body_type(l, arg)) do return 0, false
		if lab_held_union(t) || lab_reply_set(t) || lab_task_held(t) || lab_json_box(t) do append(&l.held_types, t)
		call.params[at], call.records[at+1] = .Obj, lab_record_key(t)
		call.args[at] = lab_expr(l, arg) or_return
	} else if lab_number_type(t) {
		call.params[at] = .I64
		call.args[at] = lab_number_value(l, arg, t) or_return
	} else if lab_char_type(t) {
		call.params[at] = .I64
		call.args[at] = lab_char_value(l, arg) or_return
	} else if lab_float_word(t) {
		call.params[at] = .I64
		call.args[at] = lab_float_value(l, arg) or_return
	} else {
		k := lab_ref_option(t) ? .Obj : lab_kind(t)
		call.params[at], call.takes[at] = k, lab_reference(k) && !borrowed
		if k == .Obj do call.records[at+1] = lab_record_key(t)
		local, bound := arg.res.(Res_Local)
		lent := false
		if bound && lab_moves(l, arg) {
			if borrowed {
				lent = true
			} else if local.binding != nil && lab_handle_owner(lab_body_type(l, arg)) && slice.contains(l.owned[:], l.locals[local.binding]) {
				lab_move_local(l, arg)
				lent = true // moved already
			}
		}
		if lent do lab_lend(l, arg)
		id, ok := lab_expr(l, arg)
		if lent do lab_lent_end(l, arg)
		if !ok do return 0, false
		call.args[at] = id
	}
	return at + 1, true
}

// A bool payload uses the same word as an int. In particular the zero
// payload of Some(false) says nothing about presence.
lab_option_word :: proc(t: ^Type) -> bool {
	kind := lab_kind(t)
	return kind == .I64 || kind == .Bool || lab_duration(t) || prune(t).kind == .Void
}

lab_bool_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && types_equal(t.args[0], t_bool)
}

// Keep the payload an i64 through joins, mutable locals and calls. Only
// widen at Some and recover an IR boolean where the value is unwrapped.
lab_some_word :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	t := lab_body_type(l, e)
	if lab_char_type(t) do return lab_char_value(l, e)
	if lab_number_type(t) do return lab_number_value(l, e, t)
	id := lab_expr(l, e) or_return
	if l.fn.code[id].kind == .Bool {
		if l.fn.code[id].op == .Const do return lab_add(l, {op = .Const, kind = .I64, value = l.fn.code[id].value}), true
		return lab_join_value(l, lab_bool_slot(l, id), .I64), true
	}
	return id, l.fn.code[id].kind == .I64
}

lab_unwrap_bool :: proc(l: ^Lab_Lowering, word: int) -> int {
	zero := lab_add(l, {op = .Const, kind = .I64})
	return lab_add(l, {op = .Ne, kind = .Bool, a = word, b = zero})
}

lab_option_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	inner := prune(t.args[0])
	// An infallible handler's never? has the same SlUnit field as void?.
	// Transport the pair without admitting a never expression as a word.
	return lab_option_word(inner) || inner.kind == .Never || inner.kind == .Prim && inner.prim == .Char
}

lab_option_bridge :: proc(out: ^strings.Builder, name: string) -> bool {
	switch name {
	case "fn_option_equal":
		strings.write_string(out, "return sl_a0 == sl_a2 && (!sl_a0 || sl_a1 == sl_a3); }\n")
	case "fn_peek_char":
		// The same validity check and decoder as the string.peek builtin.
		strings.write_string(out, `
    if ((uint64_t)sl_a1 >= (uint64_t)sl_a0->len ||
        ((unsigned char)sl_a0->bytes[sl_a1] & 0xc0) == 0x80) return -1;
    int64_t next;
    return sl_char_at(sl_a0, sl_a1, &next);
}
`)
	case "fn_char_width":
		strings.write_string(out, "return sl_a0 < 0x80 ? 1 : sl_a0 < 0x800 ? 2 : sl_a0 < 0x10000 ? 3 : 4; }\n")
	case "fn_grapheme_end":
		strings.write_string(out, "return sl_grapheme_end(sl_a0, sl_a1); }\n")
	case: return false
	}
	return true
}

lab_option_call :: proc(l: ^Lab_Lowering, e: ^Expr, name: string, args: []int) -> int {
	n := len(args)
	call := Lab_Call{instance = name, symbol = name, args = slice.clone(args), result = .I64,
	                 params = make([]Lab_Kind, n), takes = make([]bool, n)}
	for id, i in args do call.params[i] = l.fn.code[id].kind
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = .I64, a = len(l.fn.calls) - 1, line = int(e.pos.line)})
}

lab_char_width :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if res.receiver == nil || len(res.slots) != 0 do return 0, false
	id := lab_char_value(l, res.receiver) or_return
	return lab_option_call(l, e, "fn_char_width", {id}), true
}

// lab_invoke captures the second word immediately after the tag.
lab_option_pair :: proc(l: ^Lab_Lowering, tag: int) -> Lab_Option {
	zero := lab_add(l, {op = .Const, kind = .I64})
	return {lab_add(l, {op = .Eq, kind = .Bool, a = tag, b = zero}), tag + 1}
}

lab_option :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: Lab_Option, success: bool) {
	defer if success && l.assert_values != nil do l.assert_values[e] = result
	if l.early || !lab_option_type(e.type) && !lab_option_type(lab_body_type(l, e)) do return {}, false
	// An auto-wrapped literal still has the payload's value. `None` and the
	// `Some` constructor are handled below.
	if t := lab_body_type(l, e); lab_option_type(t) {
		inner := prune(t.args[0])
		#partial switch v in e.v {
		case Int_Lit:
			if lab_kind(inner) == .I64 || lab_number_type(inner) {
				if n, ok := lab_integer(v.text); ok && n >= 0 {
					value := lab_add(l, {op = .Const, kind = .I64, value = n})
					return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
				}
			}
		case Bool_Lit:
			if types_equal(inner, t_bool) {
				value := lab_add(l, {op = .Const, kind = .I64, value = v.value ? 1 : 0})
				return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
			}
		case Char_Lit:
			if lab_char_type(inner) {
				value := lab_add(l, {op = .Const, kind = .I64, value = i64(v.value)})
				return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
			}
		case Unary:
			if v.op == .Neg {
				if lit, direct := v.value.v.(Int_Lit); direct && (lab_kind(inner) == .I64 || lab_number_type(inner)) {
					if n, ok := lab_integer(lit.text, true); ok {
						value := lab_add(l, {op = .Const, kind = .I64, value = n})
						return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
					}
				}
			}
		}
	}
	// Reuse the ordinary word join for the payload, including Some(-1).
	// The independent boolean slot starts clear on each loop iteration.
	#partial switch v in e.v {
	case Index_Expr:
		if v.optional do return {}, false
		tag := lab_list_read(l, e, v.base, v.index) or_return
		return lab_option_pair(l, tag), true
	case Call:
		if res, ok := e.res.(Res_Value_Call); ok {
			if lab_optional_indirect_site(l, e) do return lab_indirect_optional_pair(l, e, v, res)
			tag := lab_indirect(l, e, v, res) or_return
			return lab_option_pair(l, tag), true
		}
		if res, ok := e.res.(Res_Call); ok && res.f.decl != nil && res.f.decl.is_extern {
			id := lab_extern_call(l, e, res) or_return
			return lab_option_pair(l, id), true
		}
	case If_Expr:
		present := lab_join_slot(l, .Bool)
		value := lab_if_value(l, e, v, .I64, present) or_return
		return {lab_join_value(l, present, .Bool), value}, true
	case Match_Expr:
		present := lab_join_slot(l, .Bool)
		value := lab_match_value(l, v, .I64, present) or_return
		return {lab_join_value(l, present, .Bool), value}, true
	case Binary:
		// `a ?? b` whose result is still optional preserves b's presence.
		// Evaluate b only when a is absent, as the ordinary expression does.
		if v.op != .Coalesce || !lab_option_type(lab_body_type(l, e)) do return {}, false
		if outer := lab_body_type(l, v.left); lab_result_type(outer) && types_equal(outer.args[0], lab_body_type(l, e)) &&
		   lab_result_value_kind(outer.args[0]) == .Optional {
			// `result ?? None`: an Ok keeps its option, None included. The value is
			// read only from an Ok, and an Err takes the right side.
			start := len(l.temps)
			box := lab_expr(l, v.left) or_return
			ok := lab_result_part(l, v.left, .Is_Ok, box)
			present := lab_join_slot(l, .Bool)
			value := lab_join_slot(l, .I64)
			miss := lab_add(l, {op = .Unless, a = ok})
			inner := lab_option_pair(l, lab_result_part(l, v.left, .Value, box))
			lab_bool_store(l, present, inner.present)
			lab_add(l, {op = .Store, a = value, b = inner.value})
			lab_release(l, l.temps[start:])
			skip := lab_add(l, {op = .Jump})
			l.fn.code[miss].target = len(l.fn.code)
			lab_release(l, l.temps[start:])
			resize(&l.temps, start)
			right := lab_option(l, v.right) or_return
			lab_bool_store(l, present, right.present)
			lab_add(l, {op = .Store, a = value, b = right.value})
			lab_release(l, l.temps[start:])
			resize(&l.temps, start)
			l.fn.code[skip].target = len(l.fn.code)
			return {lab_join_value(l, present, .Bool), lab_join_value(l, value, .I64)}, true
		}
		start := len(l.temps)
		left: Lab_Option
		outer_present: int
		if lab_nested_option(lab_body_type(l, v.left)) {
			// `twice ?? Some(1)` takes one layer off: an outer Some keeps
			// its inner value, including None, instead of falling through.
			box := lab_field_value(l, v.left) or_return
			outer_present = lab_result_part(l, v.left, .Is_Ok, box)
			left = lab_option_pair(l, lab_result_part(l, v.left, .Value, box))
		} else {
			left = lab_option(l, v.left) or_return
			outer_present = left.present
		}
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		present := lab_join_slot(l, .Bool)
		value := lab_join_slot(l, .I64)
		miss := lab_add(l, {op = .Unless, a = outer_present})
		lab_bool_store(l, present, left.present)
		lab_add(l, {op = .Store, a = value, b = left.value})
		skip := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		start = len(l.temps)
		right := lab_option(l, v.right) or_return
		lab_bool_store(l, present, right.present)
		lab_add(l, {op = .Store, a = value, b = right.value})
		lab_release(l, l.temps[start:])
		resize(&l.temps, start)
		l.fn.code[skip].target = len(l.fn.code)
		return {lab_join_value(l, present, .Bool), lab_join_value(l, value, .I64)}, true
	}
	if field, ok := e.v.(Field_Expr); ok {
		if field_optional(field) || chain_is_optional(field.base) {
			base := lab_body_type(l, field.base)
			inner := prune(base.args[0]) if len(prune(base).args) > 0 else nil
			if lab_ref_option(base) && field.name == "length" && lab_option_type(lab_body_type(l, e)) &&
			   (types_equal(inner, t_string) || lab_bytes(inner) || lab_mut_bytes(inner) ||
			    inner != nil && inner.kind == .Named && inner.info == range_info) {
				receiver := lab_ref_value(l, field.base) or_return
				present := lab_ref_present(l, field.base, receiver)
				slot := lab_join_slot(l, .I64)
				miss := lab_add(l, {op = .Unless, a = present})
				start := len(l.temps)
				arg := lab_ref_get(l, field.base, receiver)
				length: int
				if inner != nil && inner.kind == .Named && inner.info == range_info {
					length = lab_range_length(l, e, arg, inner)
				} else if types_equal(inner, t_string) {
					length = lab_add(l, {op = .Length, kind = .I64, a = arg})
				} else {
					length = lab_bytes_load(l, e, lab_record_key(inner), arg)
				}
				lab_join_store(l, slot, length, .I64)
				lab_release(l, l.temps[start:])
				resize(&l.temps, start)
				l.fn.code[miss].target = len(l.fn.code)
				return {present, lab_join_value(l, slot, .I64)}, true
			}
		}
		tag := lab_option_field(l, e, field) or_return
		return lab_option_pair(l, tag), true
	}
	if attempt, ok := e.v.(Try_Expr); ok {
		tag := lab_result_try(l, attempt.value) or_return
		return lab_option_pair(l, tag), true
	}
	if local, ok := e.res.(Res_Local); ok {
		if local.binding != nil && local.binding.boxed {
			if box, made := l.box_locals[local.binding]; made && box.meta.rep == .Option {
				return lab_box_get_option(l, e, local.binding)
			}
		}
		if local.binding in gf.fc.dropped {
			return {lab_add(l, {op = .Const, kind = .Bool}), lab_add(l, {op = .Const, kind = .I64})}, true
		}
		if cells, deferred := l.defer_options[local.binding]; deferred {
			present := lab_text_call(l, e, {instance = "fn_sql_flag_get", result = .Bool,
			    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
			    takes = make([]bool, 1), args = slice.clone([]int{cells.present})})
			value := lab_text_call(l, e, {instance = "fn_defer_i64_get", result = .I64,
			    params = slice.clone([]Lab_Kind{.Obj}), records = slice.clone([]string{"", lab_defer_key()}),
			    takes = make([]bool, 1), args = slice.clone([]int{cells.value})})
			return {present, value}, true
		}
		opt, found := l.options[local.binding]
		if found && l.fn.code[opt.present].op == .Slot {
			// Snapshot both words, so a let never aliases mutable storage.
			return {lab_join_value(l, opt.present, .Bool), lab_join_value(l, opt.value, .I64)}, true
		}
		return opt, found
	}
	if none, ok := e.res.(Res_Unit); ok && none.info == option_info && none.index == 1 {
		return {lab_add(l, {op = .Const, kind = .Bool}), lab_add(l, {op = .Const, kind = .I64})}, true
	}
	if some, ok := e.res.(Res_Variant_Call); ok && some.info == option_info && some.index == 0 && len(some.slots) == 1 {
		item := lab_body_type(l, some.slots[0])
		if !lab_option_word(item) && !lab_char_type(item) do return {}, false
		value := lab_some_word(l, some.slots[0]) or_return
		return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
	}
	if res, ok := e.res.(Res_Const); ok {
		if res.binding.at_start == nil && res.binding.const_value != nil && res.binding.const_value != e && lab_option_type(lab_body_type(l, e)) {
			return lab_option(l, res.binding.const_value)
		}
		return {}, false
	}
	res, ok := e.res.(Res_Call)
	if !ok do return {}, false
	if l.gen.ir_only != nil && res.f.owner != nil && res.f.owner.kind == .Interface do lab_ir_dispatch(l, e, res)
	if site, found := gf.fc.lab_dispatches[e]; found && res.receiver != nil {
		if chain_is_optional(e) do return lab_lifted_call(l, e, res, site)
		if !lab_option_type(site.ret) do return {}, false
		tag := lab_dispatch_call(l, e, site) or_return
		return lab_option_pair(l, tag), true
	}
	if chain_is_optional(e) && res.f.library == "prelude" && res.f.owner == bytes_info && res.f.name == "at" {
		return lab_lifted_bytes_at(l, e, res)
	}
	if !l.early && l.gen.ir_only != nil && chain_is_optional(e) && lab_lifted_text_check(l, e, res) {
		return lab_lifted_text_check_call(l, e, res)
	}
	if lab_lifted(l, e, res) do return lab_lifted_call(l, e, res)
	if l.gen.ir_only != nil {
		if res.f.owner == result_info && lab_expect(res.f) {
			tag := lab_ir_expect(l, e, res) or_return
			return lab_option_pair(l, tag), true
		}
		lab_ir_callee(l, e, res)
	}
	// Optional chaining can lift an ordinary scalar result (e.g.
	// c?.byteLength()). Only a concrete optional callee returns two words.
	if inst := gf.fc.lab_calls[e]; inst != nil && lab_kind(inst.ret) == .Optional {
		op := lab_call(l, e, false) or_return
		if l.fn.calls[op.a].result != .Optional do return {}, false
		return lab_option_pair(l, lab_invoke(l, op)), true
	}
	if res.f.library != "prelude" || res.receiver == nil do return {}, false
	value: int
	switch res.f.name {
	case "totalNanos":
		// d?.totalNanos() preserves both words, even for Some(-1).
		t := prune(lab_body_type(l, res.receiver))
		if len(res.slots) != 0 || !lab_option_type(t) || !lab_duration(t.args[0]) || res.f.owner != prune(t.args[0]).info do return {}, false
		return lab_option(l, res.receiver)
	case "indexOf":
		value = lab_index_of(l, e) or_return
	case "peek":
		if lab_kind(res.receiver.type) != .Str || len(res.slots) != 1 || lab_kind(res.slots[0].type) != .I64 do return {}, false
		text := lab_expr(l, res.receiver) or_return
		at := lab_expr(l, res.slots[0]) or_return
		value = lab_option_call(l, e, "fn_peek_char", {text, at})
	case "byteLength":
		if len(res.slots) != 0 || !lab_option_type(res.receiver.type) do return {}, false
		inner := prune(prune(res.receiver.type).args[0])
		if inner.kind != .Prim || inner.prim != .Char do return {}, false
		opt := lab_option(l, res.receiver) or_return
		// Width is pure and total even for an absent payload. Its value
		// is only observed on the present branch.
		return {opt.present, lab_option_call(l, e, "fn_char_width", {opt.value})}, true
	case: return {}, false
	}
	zero := lab_add(l, {op = .Const, kind = .I64})
	return {lab_add(l, {op = .Ge, kind = .Bool, a = value, b = zero}), value}, true
}

// `bytes? .at(i)` keeps the index unevaluated when the bytes are absent.
// The byte check stays in its own site adapter, with the ordinary panic.
lab_lifted_bytes_at :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: Lab_Option, success: bool) {
	base := lab_body_type(l, res.receiver)
	if !lab_ref_option(base) || !lab_bytes(base.args[0]) || len(res.slots) != 1 || res.slots[0] == nil do return {}, false
	if lab_kind(lab_body_type(l, res.slots[0])) != .I64 do return {}, false
	receiver := lab_ref_value(l, res.receiver) or_return
	present := lab_ref_present(l, res.receiver, receiver)
	slot := lab_join_slot(l, .I64)
	miss := lab_add(l, {op = .Unless, a = present})
	start := len(l.temps)
	arg := lab_ref_get(l, res.receiver, receiver)
	index := lab_expr(l, res.slots[0]) or_return
	id := lab_bytes_load(l, e, lab_record_key(base.args[0]), arg, index)
	lab_join_store(l, slot, id, .I64)
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[miss].target = len(l.fn.code)
	return {present, lab_join_value(l, slot, .I64)}, true
}

// `string? .slice(from, to)` keeps the arguments unevaluated on a miss.
lab_lifted_slice :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	base := lab_body_type(l, res.receiver)
	if !lab_ref_option(base) || lab_kind(base.args[0]) != .Str || len(res.slots) != 2 || res.slots[0] == nil do return 0, false
	if lab_kind(lab_body_type(l, res.slots[0])) != .I64 do return 0, false
	end := lab_text_arg(res, 1)
	if end == nil do return 0, false
	t := lab_body_type(l, e)
	slot := lab_join_slot(l, .Obj)
	receiver := lab_ref_value(l, res.receiver) or_return
	present := lab_ref_present(l, res.receiver, receiver)
	miss := lab_add(l, {op = .Unless, a = present})
	start := len(l.temps)
	text := lab_ref_get(l, res.receiver, receiver)
	from := lab_expr(l, res.slots[0]) or_return
	to := lab_option(l, end) or_return
	name := aprintf("fn_text_slice_%s_%d", gf.fc.name, len(l.fn.calls))
	id := lab_text_call(l, e, {instance = name, result = .Str, params = slice.clone([]Lab_Kind{.Str, .I64, .Bool, .I64}),
	                           takes = make([]bool, 4), args = slice.clone([]int{text, from, to.present, to.value})})
	id = lab_ref_some(l, e, t, id)
	lab_take(l, id)
	lab_join_store(l, slot, id, .Obj)
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	done := lab_add(l, {op = .Jump})
	l.fn.code[miss].target = len(l.fn.code)
	none := lab_ref_none(l, e, lab_record_key(t))
	lab_take(l, none)
	lab_join_store(l, slot, none, .Obj)
	l.fn.code[done].target = len(l.fn.code)
	return lab_join_value(l, slot, .Obj), true
}

lab_lifted :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> bool {
	if res.receiver == nil || res.f.owner == option_info || !chain_is_optional(e) do return false
	if l.gen.ir_only != nil do lab_ir_callee(l, e, res)
	if e not_in gf.fc.lab_calls && !lab_text_slice_call(res) do return false
	base := lab_body_type(l, res.receiver)
	return lab_option_type(base) || lab_ref_option(base) || lab_float_option(base) || lab_held_option(base)
}

// Keep the base alive on both edges. Only the present edge evaluates
// the arguments, owns a receiver copy and can publish a return value.
lab_lifted_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, site := Lab_Dispatch{}) -> (result: Lab_Option, success: bool) {
	base := lab_body_type(l, res.receiver)
	t := lab_body_type(l, e)
	ret := site.result_ret != nil ? site.result_ret : site.ret
	if site.iface != nil {
		if !lab_interface_option(base) || !types_equal(site.iface, base.args[0]) || len(res.slots) != len(site.params) {
			return {}, false
		}
	} else {
		inst := gf.fc.lab_calls[e]
		if inst == nil {
			if !lab_text_slice_call(res) || !types_equal(base.args[0], t_string) do return {}, false
			ret = subst(res.f.ret, res.from, res.to)
		} else {
			if !inst.f.has_self || len(inst.params) == 0 || !types_equal(base.args[0], inst.params[0]) {
				return {}, false
			}
			ret = inst.ret
		}
	}
	if t.kind == .Void && ret.kind != .Void ||
	   t.kind != .Void && !types_equal(t, ret) && !types_equal(t.args[0], ret) {
		return {}, false
	}
	ref := lab_nullable(base)
	receiver: Lab_Option
	if ref {
		receiver.value = lab_ref_value(l, res.receiver) or_return
		receiver.present = lab_ref_present(l, res.receiver, receiver.value)
	} else if lab_float_option(base) {
		receiver.value = lab_field_value(l, res.receiver) or_return
		receiver.present = lab_result_part(l, res.receiver, .Is_Ok, receiver.value)
	} else if lab_held_option(base) {
		receiver.value = lab_field_value(l, res.receiver) or_return
		receiver.present = lab_result_part(l, res.receiver, .Is_Ok, receiver.value)
	} else {
		receiver = lab_option(l, res.receiver) or_return
	}
	held := lab_held_option(t)
	if held do append(&l.held_types, t)
	nullable := held || lab_nullable(t)
	kind := nullable ? Lab_Kind.Obj : Lab_Kind.I64
	value := lab_join_slot(l, kind)
	present := receiver.present
	pair := lab_option_type(ret)
	if pair do present = lab_join_slot(l, .Bool)
	miss := lab_add(l, {op = .Unless, a = receiver.present})
	start := len(l.temps)
	arg := receiver.value
	if ref {
		arg = lab_ref_get(l, res.receiver, arg)
	} else if lab_float_option(base) {
		// Copy the double bits only on the present edge.
		arg = lab_result_part(l, res.receiver, .Value, arg)
	} else if lab_held_option(base) {
		arg = lab_result_part(l, res.receiver, .Value, arg)
	} else if lab_bool_option(base) do arg = lab_unwrap_bool(l, arg)
	id: int
	if site.iface != nil {
		// Neither the generic dispatcher check nor the written arguments
		// may run when the optional interface is absent.
		id = lab_dispatch_present(l, e, res, site, arg) or_return
	} else if lab_text_slice_call(res) {
		id = lab_text_slice_present(l, e, res, arg) or_return
	} else {
		op := lab_call(l, e, false, lifted_self = arg) or_return
		id = lab_invoke(l, op)
	}
	if pair {
		opt := lab_option_pair(l, id)
		lab_join_store(l, present, opt.present, .Bool)
		lab_join_store(l, value, opt.value, .I64)
	} else if nullable {
		if held {
			switch {
			case types_equal(t, ret): // it's an option already
			case lab_float_type(ret): id = lab_result_part(l, e, .Some_Word, id)
			case lab_result_inner(ret):
				append(&l.held_types, ret)
				id = lab_result_part(l, e, .Some_Box, id)
			case: return {}, false
			}
		} else if !lab_ref_option(ret) do id = lab_ref_some(l, e, t, id)
		lab_take(l, id)
		lab_join_store(l, value, id, .Obj)
	} else do lab_join_store(l, value, id, l.fn.code[id].kind)
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	done := -1
	if nullable do done = lab_add(l, {op = .Jump})
	l.fn.code[miss].target = len(l.fn.code)
	if nullable {
		// Both predecessors must move one typed owner into the cell.
		none := held ? lab_result_part(l, e, .None, -1) : lab_ref_none(l, e, lab_record_key(t))
		lab_take(l, none)
		lab_join_store(l, value, none, .Obj)
		l.fn.code[done].target = len(l.fn.code)
	}
	if pair do present = lab_join_value(l, present, .Bool)
	return {present, lab_join_value(l, value, kind)}, true
}

// A subject supplies its presence bit separately. A projection instead
// supplies either a two-word reader result or a nullable reference.
lab_option_pattern :: proc(l: ^Lab_Lowering, t: ^Type, id, tag: int, ctor: Pat_Ctor, pos: Pos, base: int, final: bool) -> bool {
	name := ctor.parts[len(ctor.parts)-1]
	some := name == "Some"
	if !some && name != "None" || ctor.has_fields || len(ctor.args) != (some ? 1 : 0) do return false
	value, present := id, tag
	if tag < 0 {
		if lab_nullable(t) {
			present = lab_ref_read(l, t, id, pos, true)
		} else if lab_option_type(t) {
			opt := lab_option_pair(l, id)
			value, present = opt.value, opt.present
		} else if lab_held_option(t) {
			present = lab_result_access(l, t, int(pos.line), .Is_Ok, id)
		} else do return false
	}
	if !final do lab_clause_test(l, base, present, some)
	if !some do return true
	p := ctor.args[0]
	if wild, skip := p.v.(Pat_Wild); skip do return !wild.failed
	if id < 0 do return false // isSome/isNone only received a tag
	item := prune(t.args[0])
	if lab_held_option(t) {
		value = lab_result_access(l, t, int(pos.line), .Value, id)
	} else if lab_nullable(t) {
		value = lab_ref_read(l, t, id, pos, false)
	} else if lab_bool_option(t) do value = lab_unwrap_bool(l, value)
	return lab_pattern(l, item, value, p, base, final)
}

// Comparisons against None have already tested just the outer tag.
lab_option_equal :: proc(l: ^Lab_Lowering, e: ^Expr, v: Binary) -> (result: int, success: bool) {
	a := lab_option(l, v.left) or_return
	b := lab_option(l, v.right) or_return
	equal := lab_text_call(l, e, {instance = "fn_option_equal", result = .Bool,
	    params = slice.clone([]Lab_Kind{.Bool, .I64, .Bool, .I64}), takes = make([]bool, 4),
	    args = slice.clone([]int{a.present, a.value, b.present, b.value})})
	return v.op == .Eq ? equal : lab_not(l, equal), true
}

// Don't release a temporary belonging to an outer expression, e.g.
// the first argument of a call whose second argument contains `??`.
// For `x ?? panic(...)` only the present arm produces a value. Skip
// evaluation of the entire message on success. On a soft panic the call's
// guard unwinds before the projection, keeping earlier arguments alive.
lab_require_payload :: proc(l: ^Lab_Lowering, v: Binary, panic_call: Res_Call, t: ^Type) -> (result: int, success: bool) {
	if about_caller(gf.emitting.f) do return 0, false
	left := lab_body_type(l, v.left)
	box, present, value: int
	if lab_result_type(left) || lab_float_option(left) {
		box = lab_expr(l, v.left) or_return
		present = lab_result_part(l, v.left, .Is_Ok, box)
	} else if lab_ref_option(left) {
		box = lab_ref_value(l, v.left) or_return
		present = lab_ref_present(l, v.left, box)
	} else if lab_option_type(left) {
		opt := lab_option(l, v.left) or_return
		present, value = opt.present, opt.value
	} else do return 0, false
	if !types_equal(left.args[0], t) do return 0, false
	pass := lab_add(l, {op = .When, a = present})
	start := len(l.temps)
	_ = lab_panic_string(l, v.right, panic_call, .I64) or_return
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[pass].target = len(l.fn.code)
	if lab_result_type(left) || lab_float_option(left) do return lab_result_part(l, v.left, .Value, box), true
	if lab_ref_option(left) do return lab_ref_get(l, v.left, box), true
	if lab_bool_option(left) do return lab_unwrap_bool(l, value), true
	return value, true
}

lab_coalesce :: proc(l: ^Lab_Lowering, v: Binary) -> (result: int, success: bool) {
	right := lab_body_type(l, v.right)
	if lab_kind(lab_body_type(l, v.left)) != .Optional || !lab_option_word(right) && !lab_char_type(right) do return 0, false
	opt := lab_option(l, v.left) or_return
	if lab_bool_option(lab_body_type(l, v.left)) {
		slot := lab_join_slot(l, .Bool)
		miss := lab_add(l, {op = .Unless, a = opt.present})
		lab_add(l, {op = .Store, a = slot, b = opt.value})
		skip := lab_add(l, {op = .Jump})
		l.fn.code[miss].target = len(l.fn.code)
		if !lab_join_arm(l, slot, v.right, .Bool) do return 0, false
		l.fn.code[skip].target = len(l.fn.code)
		return lab_join_value(l, slot, .Bool), true
	}
	slot := lab_add(l, {op = .Slot, kind = .Slot, a = opt.value})
	skip := lab_add(l, {op = .When, a = opt.present})
	start := len(l.temps)
	other := lab_value_operand(l, v.right, .I64, lab_char_type(right) ? right : nil) or_return
	lab_add(l, {op = .Store, a = slot, b = other})
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[skip].target = len(l.fn.code)
	return lab_add(l, {op = .Load, kind = .I64, a = slot}), true
}

// A payload expression of the inner type goes where an optional is expected
// without a written `Some`, as in `fn f(x: int? = 5)`'s default.
lab_auto_option :: proc(l: ^Lab_Lowering, e: ^Expr, t: ^Type) -> (result: Lab_Option, success: bool) {
	if l.early do return {}, false
	expected := prune(t)
	if expected.kind != .Named || expected.info != option_info || len(expected.args) != 1 do return {}, false
	inner := prune(expected.args[0])
	actual := lab_body_type(l, e)
	if !types_equal(actual, inner) && !types_equal(lab_call_type(actual), lab_call_type(inner)) do return {}, false
	if !lab_option_word(inner) && !lab_char_type(inner) do return {}, false
	value, ok := lab_some_word(l, e)
	if !ok do return {}, false
	return {lab_add(l, {op = .Const, kind = .Bool, value = 1}), value}, true
}

lab_bind_some :: proc(l: ^Lab_Lowering, b: ^Binding, value: int) -> bool {
	if b == nil || b.boxed || b.is_var do return false
	t := lab_binding_type(l, b)
	if types_equal(t, t_bool) {
		l.locals[b] = lab_unwrap_bool(l, value)
	} else if lab_nominal_int(t) {
		l.numbers[b] = value
	} else if lab_option_word(t) || t.kind == .Never {
		l.locals[b] = value
	} else if t.kind == .Prim && t.prim == .Char {
		l.chars[b] = value
	} else do return false
	return true
}

lab_option_let :: proc(l: ^Lab_Lowering, b: ^Binding, v: Let_Stmt, loop: ^Lab_Loop) -> bool {
	if b == nil || b.boxed || let_err_name(v) != "" do return false
	if v.otherwise != nil && lab_db_handle(lab_binding_type(l, b)) do return lab_sql_open(l, b, v, loop)
	// `var at = s.indexOf("&") else { return s }`: a number or a char, kept in a slot of its own, as a `var` of one is.
	bound_type := lab_binding_type(l, b)
	slotted := v.is_var && v.otherwise != nil && !l.early && (lab_number_type(bound_type) || lab_char_type(bound_type) || lab_kind(bound_type) == .I64)
	if v.is_var && !slotted && (v.otherwise != nil || lab_kind(lab_binding_type(l, b)) != .Optional) do return false
	if v.otherwise != nil && lab_nullable(lab_body_type(l, v.value)) do return lab_ref_test(l, v.value, b, v.otherwise, loop)
	if v.otherwise != nil && lab_field_box(l, lab_body_type(l, v.value)) do return lab_field_bind(l, v.value, b, v.otherwise, loop)
	opt, ok := lab_option(l, v.value)
	if !ok do return false
	lab_end_expr(l)
	if v.otherwise == nil {
		if !lab_option_type(lab_binding_type(l, b)) do return false
		if v.is_var && l.gen.ir_only != nil && l.defer_vars[b] {
			present := lab_text_call(l, v.value, {instance = "fn_sql_flag", result = .Obj,
			    params = slice.clone([]Lab_Kind{.Bool}), records = slice.clone([]string{lab_defer_key(), ""}),
			    takes = make([]bool, 1), args = slice.clone([]int{opt.present})})
			value := lab_text_call(l, v.value, {instance = "fn_defer_i64", result = .Obj,
			    params = slice.clone([]Lab_Kind{.I64}), records = slice.clone([]string{lab_defer_key(), ""}),
			    takes = make([]bool, 1), args = slice.clone([]int{opt.value})})
			lab_take(l, present)
			append(&l.owned, present)
			lab_take(l, value)
			append(&l.owned, value)
			l.defer_options[b] = {present, value}
			return true
		}
		if v.is_var {
			opt.present = lab_bool_slot(l, opt.present)
			opt.value = lab_add(l, {op = .Slot, kind = .Slot, a = opt.value})
		}
		l.options[b] = opt
		return true
	}
	skip := lab_add(l, {op = .When, a = opt.present})
	falls, valid := lab_sequence(l, v.otherwise, loop, false)
	if !valid || falls do return false
	l.fn.code[skip].target = len(l.fn.code)
	if slotted {
		if l.defer_vars[b] do return l.gen.ir_only != nil && lab_defer_cell(l, b, v.value, opt.value)
		id := lab_add(l, {op = .Slot, kind = .Slot, a = opt.value})
		if lab_char_type(bound_type) do l.chars[b] = id
		else if lab_number_type(bound_type) do l.numbers[b] = id
		else do l.locals[b] = id
		return true
	}
	return lab_bind_some(l, b, opt.value)
}

lab_condition :: proc(l: ^Lab_Lowering, e: ^Expr, v: If_Expr) -> bool {
	if len(if_clauses(v)) != 0 {
		base := len(l.owned)
		for clause in if_clauses(v) do if !lab_clause(l, clause, base) do return false
		return true
	}
	if v.cond == nil do return false
	if v.let_name == "" do return lab_branch(l, v.cond, false)
	return lab_condition_binding(l, v.cond, c.bindings[e])
}

lab_condition_binding :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> bool {
	if lab_field_box(l, lab_body_type(l, e)) do return lab_field_bind(l, e, b)
	if lab_nullable(lab_body_type(l, e)) do return lab_ref_test(l, e, b, nil, nil)
	opt, ok := lab_option(l, e)
	if !ok || !lab_bind_some(l, b, opt.value) do return false
	lab_end_expr(l)
	lab_add(l, {op = .Unless, a = opt.present, target = -1})
	return true
}

lab_option_return :: proc(l: ^Lab_Lowering, e: ^Expr) -> bool {
	if lab_kind(lab_body_type(l, e)) != .Optional do return false
	opt, ok := lab_option(l, e)
	if !ok do return false
	return lab_return_pair(l, opt)
}

lab_return_pair :: proc(l: ^Lab_Lowering, opt: Lab_Option) -> bool {
	lab_finish(l)
	miss := lab_add(l, {op = .Unless, a = opt.present})
	lab_add(l, {op = .Some, a = opt.value})
	l.fn.code[miss].target = len(l.fn.code)
	lab_add(l, {op = .None})
	return true
}
