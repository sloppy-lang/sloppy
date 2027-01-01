package sloppy

import "core:slice"
import "core:strings"

// Like lab_option_tag_self, keep this reduced signature private to the
// ordinary entry. The decision to return Some is also just a tag test;
// the borrowed payload can stay in its C layout until the entry returns.
lab_result_tag_self :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.owner != result_info || f.library != "prelude" || !f.has_self || len(inst.params) != 1 ||
	   !param_borrowed(f, 0) {
		return false
	}
	self := inst.params[0]
	switch f.name {
	case "isOk", "isErr":
		return types_equal(inst.ret, t_bool) && !lab_result_type(self)
	case "ok", "err":
		return (!lab_result_type(self) || !lab_instance_value(inst.ret) && !lab_held_option(inst.ret) && !lab_interface_option(inst.ret)) &&
		       inst.ret.info == option_info && types_equal(inst.ret.args[0], self.args[f.name == "ok" ? 0 : 1])
	}
	return false
}

// These prelude bodies only match on self. They borrow the box, never
// return it or keep it in an environment. The active payload gets its own
// owner through lab_result_bind. Ordinary parameters may escape instead.
lab_result_receiver :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.owner != result_info || !f.has_self || f.library != "prelude" || f.decl.body == nil do return false
	switch f.name {
	case "isOk", "isErr", "ok", "err", "map", "mapErr", "context":
		return lab_result_type(inst.params[0]) && param_borrowed(f, 0)
	}
	return false
}

// Result is a by-value union in ordinary C. Only these explicit boundaries
// use a held box; in particular lab_kind mustn't admit one as a record
// field or list item. Opaque options and other by-value
// aggregates aren't heap objects, even when they own references.
lab_result_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != result_info || len(t.args) != 2 do return false
	value, err := prune(t.args[0]), prune(t.args[1])
	if value != nil && value.kind == .Var && value.literal == .Int do value = t_int
	if err != nil && err.kind == .Var && err.literal == .Int do err = t_int
	if value.kind != .Never && !lab_unit_param(value) && lab_result_value_kind(value) == .Void do return false
	if !lab_result_closed(value) || !lab_result_closed(err) do return false
	// An infallible generic handler can still have a Result<T, never>
	// signature. Its box may contain no counted payload on either side.
	if err.kind == .Void || err.kind == .Never || lab_interface(err) || lab_held_wrapper(err) do return true
	if err.kind == .Set {
		// Keep the tag inside the Result. A whole error union can
		// also be forwarded when it has a supported held layout.
		for m in type_members(err) {
			m := prune(m)
			simple := lab_simple_type(m) || lab_raw_pointer(m) || lab_interface(m) || lab_nullable(m) || lab_option_type(m) || lab_held_option(m) || lab_nominal_int(m) || lab_string_wrapper(m)
			// Strict enums use the same tagged heap layout as other
			// unions, including when held by an error set.
			if simple || lab_enum(m) || lab_result_type(m) do continue
			// `[Err(Shape.Dot), read()]` has a case by itself, which is laid out as its union.
			if m.kind != .Named && !(m.kind == .Variant && lab_union(m)) || !lab_reference(lab_kind(m)) do return false
		}
		return len(type_members(err)) > 1
	}
	// A Result or a held option as the error, as `Result<int, Result<int, string>>`, is held in a box of its own, as one as the value is: asked
	// last, as this is asked of every Result and the rest answer for most.
	if !lab_simple_type(err) && !lab_raw_pointer(err) && !lab_reference(lab_kind(err)) && !lab_held_wrapper(err) && !lab_float_type(err) && !lab_float_word(err) && !lab_nullable(err) && !lab_option_type(err) &&
	   !lab_result_type(err) && !lab_held_option(err) && !(lab_word_number(err) || lab_decimal_type(err)) {return false}
	return true
}

// Keep the outer tag even for Some(Ok()). Both aggregates use a counted
// box across the IR boundary, each with its own concrete layout key.
lab_result_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 && lab_result_type(t.args[0])
}

// fetch.Failure? needs both tags. The inner closed set, like a nested
// Result, already has a held layout and an active-member retain.
lab_set_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 && lab_reply_set(t.args[0])
}

// An optional inside another, as `int??` / `Option<int?>`, carries its
// inner tag and payload by value. Box it like a result so the outer tag
// (including Some(None)) survives the IR boundary.
lab_nested_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	inner := prune(t.args[0])
	return inner.kind == .Named && inner.info == option_info && len(inner.args) == 1 && lab_result_closed(t)
}

lab_held_option :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind != .Named || t.info != option_info || len(t.args) != 1 do return false
	item := t.args[0]
	return lab_result_type(item) || lab_reply_set(item) || lab_numeric_payload(item) || lab_nested_option(t) || lab_held_wrapper(item) ||
	       lab_field_option(t) && lab_nominal_int(item) && !lab_duration(item)
}

lab_result_abi :: proc(t: ^Type) -> bool {return lab_result_type(t) || lab_held_option(t)}

// Use the local option representations only at the Ok constructor and
// reader. The held aggregate itself always contains the ordinary C option.
lab_result_value_kind :: proc(t: ^Type) -> Lab_Kind {
	// Generated keys and checked wrappers with an int base travel as words.
	if t != nil && prune(t).kind == .Never do return .I64
	if lab_number_type(t) || lab_float_word(t) || lab_char_type(t) do return .I64
	if lab_nullable(t) || lab_result_inner(t) do return .Obj
	if lab_option_type(t) do return .Optional
	return lab_kind(t)
}

// These payloads are inline in C, but carried in their own box in IR.
// Reading or embedding one copies the payload, never the box pointer.
lab_result_inner :: proc(t: ^Type) -> bool {
	return lab_interface(t) || lab_reply_set(t) || lab_result_type(t) || lab_decimal_type(t) || lab_held_option(t) || lab_held_wrapper(t)
}

lab_result_item :: proc(t: ^Type, op: Lab_Result_Op, member: int) -> ^Type {
	if member >= 0 do return lab_result_members(t.args[1])[member]
	return prune(t.args[op == .Err || op == .Err_Unit || op == .Error ? 1 : 0])
}

// A record may still mention a parameter of the enclosing function.
// Never request a layout for the unsubstituted checked tree in that case.
lab_result_closed :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || t.kind == .Param || t.kind == .Poison || t.kind == .Var && t.literal == .None do return false
	for a in t.args do if !lab_result_closed(a) do return false
	for m in type_members(t) do if !lab_result_closed(m) do return false
	if t.kind == .Fn {
		for p in t.params do if !lab_result_closed(p) do return false
		return lab_result_closed(t.ret)
	}
	return true
}

// Ordinary IR calls lend these boxes. An owning C callee takes a
// separate reference to the active payload, never the caller's box.
lab_aggregate_arg :: proc(t: ^Type) -> bool {
	return lab_result_inner(t) || lab_json_wrapper(t) || t != nil && lab_json_box(t)
}

lab_same_aggregate :: proc(t, actual: ^Type) -> bool {
	// A set's layout alone doesn't describe a widening conversion.
	if lab_reply_set(t) || lab_interface(t) || lab_boxed_number(t) || lab_json_wrapper(t) || lab_held_wrapper(t) || lab_held_wrapper(actual) do return types_equal(t, actual)
	return lab_same_result(t, actual)
}

lab_same_result :: proc(a, b: ^Type) -> bool {
	return lab_result_abi(a) && lab_result_abi(b) && lab_record_key(a) == lab_record_key(b)
}

Lab_Result_Op :: enum {Ok, Err, Err_Unit, Decoded, None, Some_Box, Some_Word, Is_Ok, Is_Err, Is_Member, Value, Error, Call, Indirect, Propagate, Widen, Ruled, Convert, Set_Tag, Set_Value, Set_Widen, Set_Field}

Lab_Result :: struct {
	op: Lab_Result_Op,
	type: ^Type,
	member: int,
	from: ^Type,
	convert: string,
	refusal: string,
	instance: ^Instance,
	signature: ^Type,
	field: string,
	reuse: bool, // every site lends a dying temporary, never a binding
}

// The immediately preceding call produced an owner, and no other operation
// has seen it. Only use this proof before the tag test of try / let-else:
// on failure the anonymous Result is subsequently only released.
lab_fresh_result :: proc(l: ^Lab_Lowering, first, box: int) -> bool {
	return !l.gen.tasks && l.assert_values == nil && box >= first && box == len(l.fn.code)-1 &&
	       l.fn.code[box].op == .Call && l.fn.code[box].kind == .Obj &&
	       len(l.temps) > 0 && l.temps[len(l.temps)-1] == box
}

// Keep the logical arm and layouts through verification. Only the writer
// uses the shared symbol, whose argument always borrows one held box.
lab_result_helper :: proc(call: ^Lab_Call) -> string {
	if call.deferred || call.no_release || len(call.params) != 1 || call.params[0] != .Obj ||
	   len(call.args) != 1 || len(call.records) != 2 || len(call.takes) != 1 || call.takes[0] {
		return ""
	}
	if lab_verify_signature({call.result, call.params, call.takes, call.records}) != "" do return ""
	name := strings.trim_suffix(call.instance, call.records[1])
	if name == call.instance do return ""
	switch name {
	case "fn_result_is_ok_":  if call.result == .Bool do return "lab_result_is_ok"
	case "fn_result_is_err_": if call.result == .Bool do return "lab_result_is_err"
	case "fn_result_value_", "fn_result_error_":
		switch call.result {
		case .Str: return "lab_result_get_str"
		case .Obj: return "lab_result_get_obj"
		case .I64: return "lab_result_get_i64"
		case .Void, .Bool, .Slot, .Str_Slot, .Obj_Slot, .Optional, .F64, .Stack, .Pair_F64, .Sret, .F64_I64, .F64_F64:
		}
	}
	return ""
}

// A conversion consumes a single value and produces an aggregate.
// Keep the same converter identity when boxing its result for the IR.
lab_box_conversion :: proc(l: ^Lab_Lowering, e: ^Expr, id: int, to: ^Type, convert: string, from_override: ^Type = nil) -> (int, bool) {
	if convert == "" do return 0, false
	kind := l.fn.code[id].kind
	from := from_override != nil ? from_override : lab_body_type(l, e)
	// Bytes and string share a C representation and can reuse a converter,
	// but the verifier distinguishes an opaque object from a string.
	name := aprintf("fn_%s_%s_%s", lab_interface(to) ? "interface" : "set", lab_kind_names[kind], convert)
	key := kind == .Obj ? lab_record_key(from) : ""
	l.results[name] = {op = .Convert, type = to, convert = convert, from = from}
	return lab_text_call(l, e, {instance = name, result = .Obj, no_unwind = true, records = slice.clone([]string{lab_record_key(to), key}),
	                            params = slice.clone([]Lab_Kind{kind}), takes = slice.clone([]bool{lab_reference(kind)}),
	                            args = slice.clone([]int{id})}), true
}

// The members in order of their layout, not the order written.
lab_result_member :: proc(set, member: ^Type) -> int {
	for m, i in lab_result_members(set) do if types_equal(m, member) || lab_same_object(m, member) do return i
	return -1
}

lab_error_fits :: proc(from, to: ^Type) -> bool {
	from, to := prune(from), prune(to)
	// An infallible arm contributes no error member to the join.
	if from.kind == .Never || from.kind == .Void || types_equal(from, to) do return true
	if lab_interface(to) do return !lab_interface(from)
	// One case of a union where the union is passed on, as `try read().mapErr(why => Failed.Read { why })` is: it's that union's value.
	if from.kind == .Variant && lab_union(to) && from.info == to.info do return lab_same_object(from, to)
	if to.kind != .Set do return false
	if from.kind != .Set do return lab_result_member(to, from) >= 0
	for m in type_members(from) do if lab_result_member(to, m) < 0 do return false
	return true
}

// An annotated local needs the same widening as a return. Never label
// the original box with the destination layout, even for a subset.
lab_result_coerce :: proc(l: ^Lab_Lowering, e: ^Expr, box: int, target: ^Type) -> (result: int, success: bool) {
	from, to := lab_body_type(l, e), prune(target)
	if lab_numeric_option(to) do return box, types_equal(from, to)
	if lab_held_option(to) do return box, lab_same_result(from, to)
	if lab_held_wrapper(to) || lab_interface_option(to) do return box, types_equal(from, to)
	if !lab_result_type(from) || !lab_result_type(to) do return 0, false
	if lab_record_key(from) == lab_record_key(to) do return box, true
	if !lab_same_literal_layout(from.args[0], to.args[0]) || !lab_error_fits(from.args[1], to.args[1]) do return 0, false
	return lab_result_convert(l, e, box, to, .Widen), true
}

// A try edge only converts the active error, even when the two success
// types differ. Widening a whole Result requires the same Ok.
lab_result_convert :: proc(l: ^Lab_Lowering, e: ^Expr, box: int, to: ^Type, op: Lab_Result_Op, reuse := false) -> int {
	from := lab_body_type(l, e)
	src, dest := lab_record_key(from), lab_record_key(to)
	symbol := aprintf("fn_result_%s_%s_%s", op == .Propagate ? "propagate" : "widen", src, dest)
	prev, seen := l.results[symbol]
	l.results[symbol] = {op = op, type = to, from = from, reuse = reuse && (!seen || prev.reuse)}
	append(&l.fn.calls, Lab_Call{instance = symbol, symbol = symbol, result = .Obj, no_unwind = true,
	                            params = slice.clone([]Lab_Kind{.Obj}), takes = make([]bool, 1),
	                            args = slice.clone([]int{box}), records = slice.clone([]string{dest, src})})
	return lab_invoke(l, {op = .Call, kind = .Obj, a = len(l.fn.calls) - 1, line = int(e.pos.line)})
}

// Constructors take references but borrow nested boxes to copy by value.
// Readers only copy the active arm. Ok() takes no input.
lab_result_part :: proc(l: ^Lab_Lowering, e: ^Expr, op: Lab_Result_Op, id: int, member := -1, present := -1) -> int {
	return lab_result_access(l, lab_body_type(l, e), int(e.pos.line), op, id, member, present)
}

lab_result_access :: proc(l: ^Lab_Lowering, t: ^Type, line: int, op: Lab_Result_Op, id: int, member := -1, present := -1, reuse := false) -> int {
	key := lab_record_key(t)
	payload := lab_result_item(t, op, member)
	name := ""
	kind, param: Lab_Kind
	switch op {
	case .Ok:    name, kind, param = "ok", .Obj, lab_char_type(payload) ? .I64 : lab_result_value_kind(payload)
	case .Decoded: name, kind, param = "decoded", .Obj, .Obj
	case .None:  name, kind = "none", .Obj
	case .Some_Box: name, kind, param = "some_box", .Obj, .Obj
	case .Some_Word: name, kind, param = "some_word", .Obj, .I64
	case .Err:   name, kind, param = "err", .Obj, lab_result_value_kind(payload)
	case .Err_Unit: name, kind = "err_unit", .Obj
	case .Is_Ok: name, kind, param = "is_ok", .Bool, .Obj
	case .Is_Err: name, kind, param = "is_err", .Bool, .Obj
	case .Is_Member: name, kind, param = "is_member", .Bool, .Obj
	case .Value: name, kind, param = "value", lab_result_value_kind(payload), .Obj
	case .Error: name, kind, param = "error", lab_result_value_kind(payload), .Obj
	case .Call, .Indirect, .Propagate, .Widen, .Ruled, .Convert, .Set_Tag, .Set_Value, .Set_Widen, .Set_Field: panic("expected Result constructor or reader")
	}
	if member >= 0 do name = aprintf("%s_%d", name, member)
	// `Result<void, E>` and `Result<never, E>` can share a layout, and only
	// the second's constructor takes a word.
	if id < 0 && (op == .Ok || op == .Err) do name = aprintf("%s_empty", name)
	symbol := aprintf("fn_result_%s_%s", name, key)
	prev, seen := l.results[symbol]
	l.results[symbol] = {op = op, type = t, member = member, reuse = reuse && (!seen || prev.reuse)}
	call := Lab_Call{instance = symbol, symbol = symbol, result = kind, no_unwind = true}
	if id < 0 || param == .Void {
		call.records = slice.clone([]string{key})
	} else if param == .Optional {
		call.params = slice.clone([]Lab_Kind{.Bool, .I64})
		call.takes = make([]bool, 2)
		call.args = slice.clone([]int{present, id})
		call.records = slice.clone([]string{key, "", ""})
	} else {
		constructor := op == .Ok || op == .Err
		call.params = slice.clone([]Lab_Kind{param})
		call.takes = slice.clone([]bool{constructor && lab_reference(param) && !lab_result_inner(payload)})
		call.args = slice.clone([]int{id})
		call.records = make([]string, 2)
		if op == .Decoded {
			call.records[0], call.records[1] = key, lab_record_key(option_of(payload))
		} else if constructor || op == .Some_Box || op == .Some_Word {
			call.records[0] = key
			if param == .Obj do call.records[1] = lab_record_key(payload)
		} else {
			call.records[1] = key
			if kind == .Obj do call.records[0] = lab_record_key(payload)
		}
	}
	append(&l.fn.calls, call)
	return lab_invoke(l, {op = .Call, kind = kind == .Optional ? .I64 : kind, a = len(l.fn.calls) - 1, line = line})
}

Lab_Rule :: struct {
	instance: ^Instance,
	why: string, // ordinary panic message for a fused expect or a checked constructor
}

lab_expected_rule :: proc(l: ^Lab_Lowering, res: Res_Call, expected: ^Type) -> bool {
	return res.f.owner == result_info && lab_expect(res.f) && res.receiver != nil &&
	       gf.fc.lab_rules[res.receiver].why != "" && types_equal(expected, lab_body_type(l, res.receiver).args[0])
}

// The ordinary walk fuses `.expect("why")` on a record made a field at a time
// into the record's own construction, without a Result in between. When that
// happened no call instance was recorded for the `.expect`; build the direct
// record or union variant here instead. A ruled make already has a rule site
// and goes through lab_expected_rule.
lab_fused_expect :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if res.f.owner != result_info || !lab_expect(res.f) || res.receiver == nil || e in gf.fc.lab_calls {
		return 0, false
	}
	r := res.receiver
	rt := lab_body_type(l, r)
	if !lab_result_type(rt) || len(rt.args) != 2 || rt.args[1].info != refusal_info do return 0, false
	payload := prune(rt.args[0])
	if !types_equal(payload, lab_body_type(l, e)) do return 0, false
	if payload.kind == .Named && payload.info != nil && rule_of(payload.info) != nil do return 0, false
	record, is_record := r.v.(Record_Lit)
	if !is_record || !record.asks || record_from(record) != nil || record.rest do return 0, false
	made, known := r.res.(Res_Record)
	if !known || made.info != payload.info do return 0, false
	if made.variant >= 0 {
		if record.constant || !lab_union(payload) do return 0, false
		return lab_union_construct(l, r, payload, made.variant, nil, record.fields)
	}
	if record.constant || record_path(record) != nil || len(record.fields) != len(made.info.fields) do return 0, false
	return lab_make_record(l, r, payload, record.fields, nil, false)
}

lab_ruled_value :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	#partial switch v in e.v {
	case Record_Lit: if v.asks do return lab_record(l, e, v)
	case With_Expr: if v.asks do return lab_with(l, e, v)
	case Call:
		if conv, ok := e.res.(Res_Conversion); ok && v.asks {
			made := lab_body_type(l, e)
			if lab_result_type(made) && len(made.args) == 2 && made.args[1].info == refusal_info {
				base := prune(made.args[0])
				if lab_decimal_type(base) && conv.info == base.info && call_made(v) == nil && len(v.args) == 1 {
					id := lab_decimal_operand(l, v.args[0].value) or_return
					// An asking constructor produces a Result, even when
					// the next operation will immediately expect its value.
					return lab_check_rule(l, e, base, id)
				}
			}
			return lab_wrapper(l, e, v, conv)
		}
	}
	return 0, false
}

// A one-value conversion keeps its base representation. Even a literal
// can have a runtime check, so follow the ordinary constructor's decision.
lab_wrapper :: proc(l: ^Lab_Lowering, e: ^Expr, v: Call, conv: Res_Conversion) -> (result: int, success: bool) {
	if call_made(v) != nil || len(v.args) != 1 do return 0, false
	t := lab_body_type(l, e)
	if v.asks {
		if !lab_result_type(t) || t.args[1].info != refusal_info do return 0, false
		t = prune(t.args[0])
	}
	if conv.info != t.info do return 0, false
	if !lab_string_wrapper(t) && !lab_nominal_int(t) && !lab_heap_wrapper(t) && !lab_float_word(t) && !lab_f32_type(t) && !lab_raw_pointer(t) do return 0, false
	base := lab_wrapper_base(t)
	if base == nil do return 0, false
	arg := v.args[0].value
	value: int
	if lab_f32_type(t) {
		// An `f32`'s word is its bits too.
		actual := lab_body_type(l, arg)
		if !lab_f32_type(actual) do return 0, false
		value = lab_number_value(l, arg, actual) or_return
	} else if lab_float_word(t) {
		// A float's word is its bits, which the rule and the Result take as they are.
		if !lab_float_type(lab_body_type(l, arg)) do return 0, false
		value = lab_float_value(l, arg) or_return
	} else if lab_closure_type(base) {
		actual := lab_body_type(l, arg)
		if !lab_closure_type(actual) do return 0, false
		value = lab_expr(l, arg) or_return
		if !types_equal(actual, base) do value = lab_closure_convert(l, arg, value, actual, base) or_return
	} else {
		if !types_equal(lab_body_type(l, arg), base) do return 0, false
		value = lab_expr(l, arg) or_return
	}
	// Generated decoders ask the rule themselves, with a failure edge
	// that reports a bad field rather than panicking at construction.
	if !v.asks {
		if v.unchecked || gf.in_decoder || e.rule_proved || rule_of(t.info) == nil do return value, true
		return lab_ir_check_value(l, e, t, value)
	}
	return lab_check_rule(l, e, t, value)
}

// Keep the candidate live through the rule's unwind guard. An owned
// rule gets a separate reference; only a normal return may transfer ours.
lab_check_rule :: proc(l: ^Lab_Lowering, e: ^Expr, made: ^Type, value: int) -> (result: int, success: bool) {
	site := gf.fc.lab_rules[e]
	inst := site.instance
	rule := rule_of(made.info)
	if inst == nil || inst.f != rule || len(inst.params) != 1 ||
	   !types_equal(inst.params[0], made) || !types_equal(inst.ret, t_bool) {
		// A default argument's expression is shared by every instantiation
		// of its template. Its rule site map holds only the last walk, so
		// make the rule instance for the concrete type this call made.
		if rule != nil && len(rule.params) == 1 {
			alt := lab_rule_instance(rule, made)
			if alt != nil && len(alt.params) == 1 && types_equal(alt.params[0], made) && types_equal(alt.ret, t_bool) {
				inst = alt
			}
		}
		if inst == nil || inst.f != rule || len(inst.params) != 1 ||
		   !types_equal(inst.params[0], made) || !types_equal(inst.ret, t_bool) {
			return 0, false
		}
	}
	kind := l.fn.code[value].kind
	key := kind == .Obj ? lab_record_key(made) : ""
	borrow := param_borrowed(inst.f, 0)
	take := lab_reference(kind) && !borrow
	append(&l.fn.calls, Lab_Call{instance = inst.name, symbol = borrow && inst.lent_name != "" ? inst.lent_name : inst.name,
	                            result = .Bool, params = slice.clone([]Lab_Kind{kind}), takes = slice.clone([]bool{take}),
	                            no_release = borrow, records = slice.clone([]string{"", key}), args = slice.clone([]int{value})})
	line := int(e.pos.line)
	if take {
		lab_add(l, {op = .Retain, a = value})
		append(&l.temps, value)
	}
	valid := lab_invoke(l, {op = .Call, kind = .Bool, a = len(l.fn.calls) - 1, line = line})
	if site.why != "" {
		// Preserve the constructor location, including a fused expect.
		lab_rule_panic(l, e, valid, site.why)
		return value, true
	}
	t := lab_body_type(l, e)
	refusal, found := l.gen.refusals[made.info]
	if !lab_result_type(t) || t.args[1].info != refusal_info do return 0, false
	refusal, found = lab_ir_refusal(l.gen, made.info)
	if !found do return 0, false
	dest := lab_record_key(t)
	name := aprintf("fn_result_ruled_%s", dest)
	l.results[name] = {op = .Ruled, type = t, refusal = refusal}
	return lab_text_call(l, e, {instance = name, result = .Obj, no_unwind = !lab_reference(kind), params = slice.clone([]Lab_Kind{kind, .Bool}),
	                            takes = slice.clone([]bool{lab_reference(kind), false}), args = slice.clone([]int{value, valid}),
	                            records = slice.clone([]string{dest, key, ""})}), true
}

lab_rule_panic :: proc(l: ^Lab_Lowering, e: ^Expr, valid: int, why: string) {
	skip := lab_add(l, {op = .When, a = valid})
	message := lab_literal(l, why)
	name := aprintf("fn_panic_string_%s_%d", gf.fc.name, len(l.fn.calls))
	lab_text_call(l, e, {instance = name, result = .I64, params = slice.clone([]Lab_Kind{.Str}),
	                      takes = slice.clone([]bool{true}), args = slice.clone([]int{message})})
	l.fn.code[skip].target = len(l.fn.code)
}

lab_result_expr :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if made := lab_made(l, e); made != nil do return lab_result_expr(l, made)
	if lab_handle_fallback(l, e) do return 0, false
	defer if success && l.assert_values != nil do lab_assert_note(l, e, {-1, result})
	#partial switch v in e.v {
	case Record_Lit, With_Expr:
		if gf.fc.lab_rules[e].why != "" do return 0, false
		return lab_ruled_value(l, e)
	case If_Expr: return lab_if_value(l, e, v, .Obj, result_type = lab_body_type(l, e))
	case Field_Expr: return lab_option_field(l, e, v)
	case Binary: if v.op == .Coalesce do return lab_result_default(l, v, .Obj)
	case Match_Expr: return lab_match_value(l, v, .Obj, result_type = lab_body_type(l, e))
	case Try_Expr: return lab_result_try(l, v.value)
	case Index_Expr:
		// Strictly, an item of a list of Results, as `Task.allSettled` gives, which the list holds in its box.
		if !v.optional do return lab_list_read(l, e, v.base, v.index)
	case Block_Expr:
		// Statements end their own expressions. Protect earlier operands
		// across the block, including a return or try that leaves it early.
		outer := len(l.owned)
		append(&l.owned, ..l.temps[:])
		clear(&l.temps)
		join := Lab_Match_Join{slot = lab_join_slot(l, .Obj), present = -1, kind = .Obj, result_type = lab_body_type(l, e)}
		falls := lab_sequence(l, v.block, nil, false, &join) or_return
		if !falls do return 0, false
		append(&l.temps, ..l.owned[outer:])
		resize(&l.owned, outer)
		return lab_join_value(l, join.slot, join.kind), true
	}
	#partial switch res in e.res {
	case Res_Const:
		id, _, ok := lab_held_const(l, e)
		return id, ok
	case Res_Conversion:
		if gf.fc.lab_rules[e].why != "" do return 0, false
		return lab_ruled_value(l, e)
	case Res_Local:
		if id, boxed := lab_box_read(l, e); boxed do return id, true
		if slot, found := l.list_slots[res.binding]; found && types_equal(lab_binding_type(l, res.binding), lab_body_type(l, e)) {
			return lab_list_index(l, slot.key, .Obj, lab_body_type(l, e), slot.holder, slot.index, e.pos), true
		}
		id, found := l.locals[res.binding]
		if !found || res.binding.boxed || !lab_same_result(lab_binding_type(l, res.binding), lab_body_type(l, e)) do return 0, false
		if res.binding.is_var && l.fn.code[id].kind == .Obj_Slot do return lab_local_read(l, id, .Obj), true
		return id, !res.binding.is_var && l.fn.code[id].kind == .Obj
	case Res_Call:
		if lab_ir_expecting(l, res) do return lab_ir_expect(l, e, res)
		lab_ir_callee(l, e, res)
		if lab_same_cast(l, e, res) do return lab_result_expr(l, res.slots[0])
		if site, found := gf.fc.lab_dispatches[e]; found do return lab_dispatch_call(l, e, site)
		inst := gf.fc.lab_calls[e]
		if inst != nil && lab_json_decoder(inst) && lab_tag_box(inst.ret) do return lab_tag_call(l, e)
		if inst == nil || !lab_result_type(inst.ret) do return 0, false
		if self := res.receiver; self != nil && lab_moves(l, self) && len(inst.params) == 1 &&
		   lab_http_reader(inst.params[0]) && inst.params[0].info.name == "Part" {
			return lab_lend_part(l, e, self)
		}
		op := lab_call(l, e, false) or_return
		return lab_invoke(l, op), true
	case Res_Value_Call:
		v, ok := e.v.(Call)
		if !ok do return 0, false
		return lab_indirect(l, e, v, res)
	case Res_Variant_Call:
		if res.info != result_info do return 0, false
		t := lab_body_type(l, e)
		if prune(t.args[res.index]).kind == .Void {
			// Ok(value) in a generic body still evaluates value when T
			// becomes void. The constructor itself is the ordinary Ok().
			if len(res.slots) == 1 {
				arg := res.slots[0]
				if arg == nil || lab_body_type(l, arg).kind != .Void do return 0, false
				_ = lab_expr(l, arg) or_return
			} else if len(res.slots) != 0 do return 0, false
			return lab_result_part(l, e, res.index == 0 ? .Ok : .Err, -1), true
		}
		if len(res.slots) != 1 || res.slots[0] == nil do return 0, false
		arg := res.slots[0]
		payload := prune(t.args[res.index])
		if res.index == 0 && lab_json_decoder(gf.emitting) {
			if box, ok := lab_decoded_local(l, arg, payload); ok do return lab_result_part(l, e, .Decoded, box), true
		}
		if res.index == 0 && lab_char_type(payload) {
			id := lab_char_value(l, arg) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if res.index == 0 && lab_result_type(payload) {
			id := lab_result_payload(l, arg, payload) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if res.index == 0 && lab_boxed_number(payload) {
			if !types_equal(payload, lab_body_type(l, arg)) do return 0, false
			id := lab_expr(l, arg) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if res.index == 0 && lab_float_word(payload) {
			id := lab_float_value(l, arg) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if res.index == 0 && lab_number_type(payload) {
			id := lab_number_value(l, arg, payload) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		member := -1
		if res.index == 1 {
			actual := lab_body_type(l, arg)
			if lab_unit_param(actual) {
				_ = lab_expr(l, arg) or_return
				if !lab_result_inner(payload) do return lab_result_part(l, e, .Err_Unit, -1), true
			}
		}
		if res.index == 1 && payload.kind == .Set && !types_equal(payload, lab_body_type(l, arg)) {
			actual := lab_body_type(l, arg)
			// A whole error union can widen into a larger one; a variant
			// member can enter as its union or as its exact type.
			if !(actual.kind == .Set && lab_reply_set(actual) && lab_reply_set(payload)) {
				member = lab_result_member(payload, actual)
				if member < 0 do return 0, false
				payload = lab_result_members(payload)[member]
			}
		}
		if res.index == 1 && lab_char_type(payload) {
			id := lab_char_value(l, arg) or_return
			return lab_result_part(l, e, .Err, id, member), true
		}
		if lab_closure_type(payload) {
			actual := lab_body_type(l, arg)
			if !lab_closure_type(actual) do return 0, false
			id := lab_expr(l, arg) or_return
			if !types_equal(payload, actual) do id = lab_closure_convert(l, arg, id, actual, payload) or_return
			return lab_result_part(l, e, res.index == 0 ? .Ok : .Err, id, member), true
		}
		if lab_reply_set(payload) && lab_option_type(lab_body_type(l, arg)) {
			// An option of a word, as `Ok(Some(4))` of a `Result<int? | int>`, is a pair, made into the set as it's read.
			id := lab_set_expr(l, arg, payload) or_return
			return lab_result_part(l, e, res.index == 0 ? .Ok : .Err, id, member), true
		}
		if lab_interface(payload) || lab_reply_set(payload) || lab_held_wrapper(payload) {
			id := lab_expr(l, arg) or_return
			if lab_interface(payload) {
				id = lab_interface_coerce(l, arg, id, payload) or_return
			} else if lab_reply_set(payload) {
				id = lab_set_coerce(l, arg, id, payload) or_return
			} else {
				if !types_equal(payload, lab_body_type(l, arg)) do return 0, false
			}
			return lab_result_part(l, e, res.index == 0 ? .Ok : .Err, id, member), true
		}
		if payload.kind == .Set do return 0, false
		if lab_option_type(payload) || lab_nullable(payload) {
			if !types_equal(payload, lab_body_type(l, arg)) do return 0, false
			part := res.index == 0 ? Lab_Result_Op.Ok : .Err
			if lab_option_type(payload) {
				opt := lab_option(l, arg) or_return
				return lab_result_part(l, e, part, opt.value, member, present = opt.present), true
			}
			id := lab_ref_value(l, arg) or_return
			return lab_result_part(l, e, part, id, member), true
		}
		if res.index == 0 && lab_held_option(payload) {
			if !types_equal(payload, lab_body_type(l, arg)) do return 0, false
			id := lab_field_value(l, arg) or_return
			return lab_result_part(l, e, .Ok, id), true
		}
		if res.index == 1 && lab_nested_option(payload) {
			if !types_equal(payload, lab_body_type(l, arg)) do return 0, false
			id := lab_expr(l, arg) or_return
			return lab_result_part(l, e, .Err, id), true
		}
		kind := lab_kind(payload)
		actual := lab_body_type(l, arg)
		if lab_kind(actual) != kind || kind == .Obj && !lab_same_object(payload, actual) do return 0, false
		id := lab_expr(l, arg) or_return
		return lab_result_part(l, e, res.index == 0 ? .Ok : .Err, id, member), true
	}
	return 0, false
}

lab_result_payload :: proc(l: ^Lab_Lowering, arg: ^Expr, item: ^Type) -> (result: int, success: bool) {
	if !lab_result_type(lab_body_type(l, arg)) do return 0, false
	id := lab_result_expr(l, arg) or_return
	return lab_result_coerce(l, arg, id, item)
}

// A binding outlives this expression, including through any defers.
lab_result_bind :: proc(l: ^Lab_Lowering, e: ^Expr, box: int, b: ^Binding, ok: bool, reuse := false) -> bool {
	t := lab_body_type(l, e)
	payload := prune(t.args[ok ? 0 : 1])
	if payload.kind == .Set && !lab_reply_set(payload) do return false
	id := lab_unit_param(payload) ? lab_add(l, {op = .Const, kind = .I64}) :
	      lab_result_access(l, t, int(e.pos.line), ok ? .Value : .Error, box, reuse = reuse)
	return lab_pattern_bind(l, b, payload, id)
}

// Both matches and conditional bindings must test the outer tag before
// reading the error union, and its member tag before taking a binding.
lab_result_pattern :: proc(l: ^Lab_Lowering, t: ^Type, box: int, ctor: Pat_Ctor, pos: Pos, base: int, final: bool) -> bool {
	name := ctor.parts[len(ctor.parts)-1]
	ok := name == "Ok"
	if !ok && name != "Err" || ctor.has_fields || len(ctor.args) > 1 do return false
	test: Lab_Result_Op = ok ? .Is_Ok : .Is_Err
	item := prune(t.args[ok ? 0 : 1])
	member := -1
	p: ^Pattern
	if len(ctor.args) == 1 do p = ctor.args[0]
	else if !ok || item.kind != .Void do return false
	if !ok && item.kind == .Set && p not_in gf.fc.lab_matches {
		member = lab_pattern_member(l, item, p)
		if member >= 0 do test, item = .Is_Member, lab_result_members(item)[member]
	}
	if !final do lab_clause_test(l, base, lab_result_access(l, t, int(pos.line), test, box, member), true)
	if p == nil do return true
	if wild, skip := p.v.(Pat_Wild); skip do return !wild.failed
	if item.kind == .Set && !lab_reply_set(item) do return false
	typed, exact := p.v.(Pat_Typed)
	if exact && member >= 0 && typed.name == "_" do return true
	id: int
	if lab_unit_param(item) do id = lab_add(l, {op = .Const, kind = .I64})
	else do id = lab_result_access(l, t, int(pos.line), ok ? .Value : .Error, box, member)
	if exact && member >= 0 do return lab_pattern_bind(l, c.bindings[p], item, id)
	return lab_pattern(l, item, id, p, base, final)
}

// Cancel.run forwards Err(e) without opening E. Convert only the active
// error in the ABI adapter, including for an infallible callback.
lab_forwards_error :: proc(arm: Match_Arm) -> bool {
	p, found := arm.pattern.v.(Pat_Ctor)
	if !found || arm.guard != nil || p.info != result_info || len(p.parts) == 0 || p.parts[len(p.parts)-1] != "Err" || len(p.args) != 1 do return false
	if _, bind := p.args[0].v.(Pat_Bind); !bind do return false
	ctor, err := arm.body.res.(Res_Variant_Call)
	if !err || ctor.info != result_info || ctor.index != 1 || len(ctor.slots) != 1 || ctor.slots[0] == nil do return false
	local, direct := ctor.slots[0].res.(Res_Local)
	return direct && local.binding == c.bindings[p.args[0]]
}

lab_result_let :: proc(l: ^Lab_Lowering, s: ^Stmt, v: Let_Stmt, loop: ^Lab_Loop) -> bool {
	// `var tree = Tree.decode(bytes) else { ... }` of a text or a record keeps it in a slot of its own, as a `var` of one is.
	slotted: ^Binding
	if v.is_var {
		b, t := c.bindings[s], lab_body_type(l, v.value)
		if b == nil || b.boxed || l.defer_vars[b] || let_err_name(v) != "" || !lab_result_type(t) do return false
		payload := prune(t.args[0])
		if !types_equal(lab_binding_type(l, b), payload) || lab_kind(payload) != .Str && !lab_heap_record(payload) do return false
		slotted = b
	}
	if slotted == nil {
		if ok, applied := lab_project_result(l, s, v); applied do return ok
	}
	first := len(l.fn.code)
	box, valid := lab_result_expr(l, v.value)
	if !valid do return false
	reuse := lab_fresh_result(l, first, box)
	ok := lab_result_part(l, v.value, .Is_Ok, box)
	pass := lab_add(l, {op = .When, a = ok})
	// The else block leaves this scope (including on break/continue).
	// Promote the expression's temporaries for that edge alone.
	owned := len(l.owned)
	append(&l.owned, ..l.temps[:])
	clear(&l.temps)
	base := len(l.owned)
	if let_err_name(v) != "" && !lab_result_bind(l, v.value, box, c.bindings[rawptr(uintptr(s)+1)], false, reuse) do return false
	falls, lowered := lab_sequence(l, v.otherwise, loop, false)
	if !lowered || falls do return false
	append(&l.temps, ..l.owned[owned:base])
	resize(&l.owned, owned)
	l.fn.code[pass].target = len(l.fn.code)
	if slotted != nil {
		id := lab_result_access(l, lab_body_type(l, v.value), int(v.value.pos.line), .Value, box)
		kind := l.fn.code[id].kind
		if !lab_reference(kind) do return false
		lab_take(l, id)
		slot := lab_join_slot(l, kind)
		lab_add(l, {op = .Store, a = slot, b = id})
		append(&l.owned, slot)
		l.locals[slotted] = slot
		lab_end_expr(l)
		return true
	}
	if !lab_result_bind(l, v.value, box, c.bindings[s], true) do return false
	lab_end_expr(l)
	return true
}

lab_result_failure :: proc(l: ^Lab_Lowering, e: ^Expr, box: int, reuse := false) {
	ret := gf.fc.ret
	failure := box
	if !lab_same_result(lab_body_type(l, e), ret) {
		failure = lab_result_convert(l, e, box, ret, .Propagate, reuse)
	}
	lab_finish(l, failure)
	lab_add(l, {op = .Return, a = failure})
}

lab_process_start :: proc(e: ^Expr) -> bool {
	res, ok := e.res.(Res_Call)
	return ok && res.f.library == "process" && res.f.owner == nil && (res.f.name == "start" || res.f.name == "started")
}

lab_result_try :: proc(l: ^Lab_Lowering, e: ^Expr, same_frame_start := false) -> (result: int, success: bool) {
	ret, t := prune(gf.fc.ret), lab_body_type(l, e)
	if gf.fc.in_test && !lab_result_type(ret) do return lab_test_try(l, e, same_frame_start)
	// A fixture's `try` says what failed as `${error}` does, into an `Error`: passing an `Error` on is the same.
	if gf.fc.in_fixture && (!lab_result_type(t) || !lab_error_type(t.args[1])) do return lab_fixture_try(l, e, same_frame_start)
	if !lab_result_type(ret) && !lab_json_decoder(gf.emitting) || !lab_result_type(t) || !lab_error_fits(t.args[1], ret.args[1]) {
		return 0, false
	}
	first := len(l.fn.code)
	box: int
	if same_frame_start {
		op := lab_call(l, e, false) or_return
		box = lab_invoke(l, op)
	} else do box = lab_result_expr(l, e) or_return
	reuse := lab_fresh_result(l, first, box)
	ok := lab_result_part(l, e, .Is_Ok, box)
	pass := lab_add(l, {op = .When, a = ok})
	// Read an owner before releasing the old box on this edge.
	// Keep the enclosing expression's temporaries for the success arm.
	saved := slice.clone(l.temps[:])
	lab_result_failure(l, e, box, reuse)
	append(&l.temps, ..saved)
	delete(saved)
	l.fn.code[pass].target = len(l.fn.code)
	if lab_unit_param(prune(t.args[0])) do return lab_add(l, {op = .Const, kind = .I64}), true
	return lab_result_part(l, e, .Value, box), true
}

lab_result_default :: proc(l: ^Lab_Lowering, v: Binary, kind: Lab_Kind) -> (result: int, success: bool) {
	t := lab_body_type(l, v.left)
	if !lab_result_type(t) && !lab_held_option(t) do return 0, false
	payload, fallback := t.args[0], lab_body_type(l, v.right)
	word := lab_float_type(payload) || lab_number_type(payload) || lab_char_type(payload) || lab_duration(payload)
	if word {
		if kind != .I64 || !types_equal(payload, fallback) do return 0, false
	} else if lab_decimal_type(payload) {
		if kind != .Obj || !types_equal(payload, fallback) do return 0, false
	} else if lab_result_value_kind(payload) != kind || lab_result_value_kind(fallback) != kind do return 0, false
	// A set's member as the default is boxed into the set, as an `if` arm or a return of one is.
	member := kind == .Obj && lab_reply_set(payload) && !types_equal(payload, fallback) && lab_result_member(payload, fallback) >= 0
	if kind == .Obj && !member && !lab_same_object(payload, fallback) do return 0, false
	if lab_float_option(t) {
		if id, ok, applied := lab_project_float(l, v); applied do return id, ok
	}
	box := lab_expr(l, v.left) or_return
	ok := lab_result_part(l, v.left, .Is_Ok, box)
	slot := lab_join_slot(l, kind)
	miss := lab_add(l, {op = .Unless, a = ok})
	value := lab_result_part(l, v.left, .Value, box)
	if lab_reference(kind) do lab_take(l, value)
	lab_join_store(l, slot, value, kind)
	skip := lab_add(l, {op = .Jump})
	l.fn.code[miss].target = len(l.fn.code)
	if !lab_join_arm(l, slot, v.right, kind, word || member ? payload : nil) do return 0, false
	l.fn.code[skip].target = len(l.fn.code)
	return lab_join_value(l, slot, kind), true
}

// A fixture's `try` of any other error: what failed is said as `${error}` says it, into an `Error` of the fixture's
// own Result, which fails the test that asked.
lab_fixture_try :: proc(l: ^Lab_Lowering, e: ^Expr, same_frame_start: bool) -> (result: int, success: bool) {
	ret, t := prune(gf.fc.ret), lab_body_type(l, e)
	if !lab_result_type(t) || !lab_result_type(ret) || !lab_error_type(ret.args[1]) do return 0, false
	err_t := lab_canon(t.args[1])
	kind := lab_kind(err_t)
	plain := kind == .Str && !lab_string_wrapper(err_t)
	if !plain {
		// Or a set of them, as a SQL write's `DbError | UniqueViolation`, held in its box.
		if lab_ref_option(err_t) || lab_result_type(err_t) || lab_interface(err_t) || lab_held_wrapper(err_t) || lab_reply_set(err_t) do kind = .Obj
		if lab_number_type(err_t) do kind = .I64
		if kind != .Obj && kind != .Str && kind != .I64 do return 0, false
		seen := make(map[^Type]bool, context.temp_allocator)
		if !lab_ir_show(l.gen, err_t, &seen, false) do return 0, false
	}
	box: int
	if same_frame_start {
		op := lab_call(l, e, false) or_return
		box = lab_invoke(l, op)
	} else do box = lab_result_expr(l, e) or_return
	ok := lab_result_part(l, e, .Is_Ok, box)
	pass := lab_add(l, {op = .When, a = ok})
	saved := slice.clone(l.temps[:])
	failed := lab_result_part(l, e, .Error, box)
	if l.fn.code[failed].kind != kind do return 0, false
	text := failed
	if !plain {
		call := Lab_Call{result = .Str, params = slice.clone([]Lab_Kind{kind}), takes = make([]bool, 1), args = slice.clone([]int{failed})}
		if kind == .Obj do call.records = slice.clone([]string{"", lab_record_key(err_t)})
		call.instance = aprintf("fn_format_%s_%d", gf.fc.name, len(l.fn.calls))
		l.formats[call.instance] = err_t
		text = lab_text_call(l, e, call)
	}
	out := lab_result_access(l, ret, int(e.pos.line), .Err, text)
	lab_finish(l, out)
	lab_add(l, {op = .Return, a = out})
	append(&l.temps, ..saved)
	delete(saved)
	l.fn.code[pass].target = len(l.fn.code)
	if lab_unit_param(prune(t.args[0])) do return lab_add(l, {op = .Const, kind = .I64}), true
	return lab_result_part(l, e, .Value, box), true
}
