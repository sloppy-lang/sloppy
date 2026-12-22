package sloppy

import "core:slice"
import "core:strings"

// Numeral is the prelude's constrained string. Reading its representation
// is independent of proving its rule at a constructor.
lab_numeral :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && is_one_value(t) && t.info.is_prelude && t.info.name == "Numeral" &&
	       t.info.type_decl != nil && t.info.type_decl.rule != nil && len(t.args) == 0 && types_equal(t.info.base, t_string)
}

// A one-value wrapper around a heap object keeps the same pointer layout.
lab_heap_wrapper :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || !is_one_value(t) do return false
	base := lab_wrapper_base(t)
	return base != nil && lab_kind(base) == .Obj
}

// Only Marshal conformance leaves the representation a plain string.
// Other interfaces can still have their own methods and dispatch.
lab_marshal_only :: proc(info: ^Named_Info) -> bool {
	for c in info.conforms {
		t := prune(c)
		if t.kind != .Named || t.info != marshal_info do return false
	}
	return true
}

// A single string has the same representation even behind an opaque type.
// Its printed representation needn't be its contents.
lab_string_wrapper :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	if !is_one_value(t) || len(t.args) != len(t.info.params) || t.info.base == nil do return false
	info := t.info
	base := prune(subst(info.base, info.params, t.args))
	if info.is_prelude do return len(t.args) == 0 && (info == error_info || info.name == "Uuid" || lab_numeral(t) ||
	       !info.is_mutable && info != bytes_info && types_equal(base, t_string))
	// A public opaque wrapper may name another string wrapper, as Handle(Slug).
	steps := 0
	for base != nil && is_one_value(base) && !base.info.is_prelude && !base.info.is_mutable &&
	      base.info.type_decl != nil && base.info.literal_checker == nil &&
	      len(base.args) == len(base.info.params) && base.info.base != nil && steps < 16 {
		base = prune(subst(base.info.base, base.info.params, base.args))
		steps += 1
	}
	return !info.is_mutable && info.type_decl != nil &&
	       info.literal_checker == nil && types_equal(base, t_string)
}

// The instruction for a string method that has one.
lab_text_check :: proc(name: string) -> Lab_Opcode {
	switch name {
	case "contains":   return .Contains
	case "startsWith": return .Starts_With
	case "endsWith":   return .Ends_With
	}
	panic("not a string check")
}

lab_text_method :: proc(res: Res_Call) -> bool {
	return res.f.library == "prelude" && res.f.has_self && res.receiver != nil && lab_kind(res.receiver.type) == .Str
}

// Primitive self and string wrappers such as log.Logger have no record
// layout. Bind them just like ordinary arguments.
lab_text_self :: proc(f: ^Fn_Info, t: ^Type) -> bool {
	if !f.has_self || f.owner == nil || f.self_binding == nil ||
	   f.self_binding.boxed || f.self_binding.is_var || !types_equal(f.self_binding.type, t) {
		return false
	}
	if lab_string_wrapper(t) do return t.info == f.owner
	if f.library != "prelude" do return false
	return t == t_string && f.owner.name == "string" || t == t_int && f.owner.name == "int" ||
	       t == t_bool && f.owner.name == "bool"
}

lab_prelude_default :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library == "prelude" && f.owner != nil && (f.owner == bytes_info || f.owner.is_prelude && f.owner.name == "MutBytes") do return true
	if f.library == "prelude" && f.owner == nil && (f.name == "$placeOf" || f.name == "debug") do return true
	if f.library != "prelude" || !f.has_self || len(inst.params) != 2 do return false
	return lab_text_location(f) || lab_text_self(f, inst.params[0]) ||
	       (f.name == "upper" || f.name == "lower") && lab_char_type(inst.params[0])
}

// These methods check their second argument at the caller's location.
lab_text_location :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || !f.has_self || f.owner == nil do return false
	return f.owner.name == "string" && (f.name == "chars" || f.name == "toInt") ||
	       f.owner.name == "int" && f.name == "toString"
}

// Use the exact builtin instance and its borrowing convention. In
// particular, List.join borrows both operands; the case mappings take self.
lab_text_builtin :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" || f.decl.body != nil do return false
	if f.owner == nil do return f.name == "$intRadix"
	if !f.has_self || len(inst.params) == 0 do return false
	self := inst.params[0]
	if f.owner == list_info && f.name == "join" {
		item := lab_list_item(self)
		return item == .Str || item == .I64 || item == .Bool || item == .Obj
	}
	if self != t_string do return false
	switch f.name {
	case "contains", "startsWith", "endsWith",
	     "$asciiUpper", "$asciiLower", "$unicodeUpper", "$unicodeLower",
	     "$asciiTrim", "$asciiTrimStart", "$asciiTrimEnd", "$unicodeTrim", "$unicodeTrimStart", "$unicodeTrimEnd",
	     "caseFold", "equalsIgnoringCase", "words", "lines", "split", "replace", "toInt", "toFloat", "lastIndexOf":
		return true
	}
	return false
}

lab_text_call :: proc(l: ^Lab_Lowering, e: ^Expr, call: Lab_Call) -> int {
	return lab_call_at(l, e.pos, call)
}

lab_call_at :: proc(l: ^Lab_Lowering, pos: Pos, call: Lab_Call) -> int {
	site := call
	site.symbol = site.instance
	append(&l.fn.calls, site)
	kind := site.result == .Optional ? .I64 : site.result
	return lab_invoke(l, {op = .Call, kind = kind, a = len(l.fn.calls) - 1, line = int(pos.line)})
}

lab_text_ne :: proc(l: ^Lab_Lowering, e: ^Expr, a, b: int) -> int {
	return lab_text_call(l, e, {instance = "fn_text_ne", result = .Bool, params = slice.clone([]Lab_Kind{.Str, .Str}),
	                            takes = make([]bool, 2), args = slice.clone([]int{a, b})})
}

// These prelude defaults are closed literals, so they need no substitution.
lab_text_arg :: proc(res: Res_Call, i: int) -> ^Expr {
	if i < len(res.slots) && res.slots[i] != nil do return res.slots[i]
	if res.f.decl != nil && i < len(res.f.decl.args) do return res.f.decl.args[i].default
	return nil
}

lab_text_slice :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: int, success: bool) {
	if len(res.slots) < 1 || len(res.slots) > 2 || res.slots[0] == nil || lab_kind(res.slots[0].type) != .I64 do return 0, false
	end := lab_text_arg(res, 1)
	if end == nil do return 0, false
	lent_receiver := res.receiver in gf.fc.lab_lent
	text, from: int
	to: Lab_Option
	if !lent_receiver {
		text = lab_expr(l, res.receiver) or_return
		from = lab_expr(l, res.slots[0]) or_return
		to = lab_option(l, end) or_return
	} else {
		from = lab_expr(l, res.slots[0]) or_return
		// Keep the tag through the checked call: a present negative index is
		// an error, not the absent bound returned by a failed search.
		to = lab_option(l, end) or_return
		text = lab_expr(l, res.receiver) or_return
	}
	name := aprintf("fn_text_slice_%s_%d", gf.fc.name, len(l.fn.calls))
	return lab_text_call(l, e, {instance = name, result = .Str, params = slice.clone([]Lab_Kind{.Str, .I64, .Bool, .I64}),
	                            takes = make([]bool, 4), args = slice.clone([]int{text, from, to.present, to.value})}), true
}

lab_text_slice_call :: proc(res: Res_Call) -> bool {
	return res.f != nil && res.f.library == "prelude" && res.f.has_self && res.f.owner != nil &&
	       res.f.owner.name == "string" && res.f.name == "slice"
}

// A lifted optional chain has already extracted its present receiver.
lab_text_slice_present :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call, text: int) -> (result: int, success: bool) {
	if len(res.slots) < 1 || len(res.slots) > 2 || res.slots[0] == nil || lab_kind(res.slots[0].type) != .I64 do return 0, false
	end := lab_text_arg(res, 1)
	if end == nil do return 0, false
	from := lab_expr(l, res.slots[0]) or_return
	to := lab_option(l, end) or_return
	name := aprintf("fn_text_slice_%s_%d", gf.fc.name, len(l.fn.calls))
	return lab_text_call(l, e, {instance = name, result = .Str, params = slice.clone([]Lab_Kind{.Str, .I64, .Bool, .I64}),
	                            takes = make([]bool, 4), args = slice.clone([]int{text, from, to.present, to.value})}), true
}

// Direct string predicates on an optional chain use the same checked
// operation as their non-optional forms, evaluating the argument only
// when the receiver exists.
lab_lifted_text_check :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> bool {
	if res.receiver == nil || res.f == nil || res.f.decl == nil || res.f.decl.body != nil do return false
	if res.f.library != "prelude" || !res.f.has_self || res.f.owner == nil || res.f.owner.name != "string" do return false
	switch res.f.name {
	case "contains", "startsWith", "endsWith":
	case: return false
	}
	if len(res.slots) != 1 || res.slots[0] == nil || !lab_bool_option(lab_body_type(l, e)) do return false
	base := lab_body_type(l, res.receiver)
	if !lab_ref_option(base) || !types_equal(prune(base.args[0]), t_string) do return false
	return lab_kind(lab_body_type(l, res.slots[0])) == .Str
}

lab_lifted_text_check_call :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> (result: Lab_Option, success: bool) {
	receiver := lab_ref_value(l, res.receiver) or_return
	present := lab_ref_present(l, res.receiver, receiver)
	slot := lab_join_slot(l, .I64)
	miss := lab_add(l, {op = .Unless, a = present})
	start := len(l.temps)
	text := lab_ref_get(l, res.receiver, receiver)
	part := lab_expr(l, res.slots[0]) or_return
	if l.fn.code[text].kind != .Str || l.fn.code[part].kind != .Str do return {}, false
	hit := lab_add(l, {op = lab_text_check(res.f.name), kind = .Bool, a = text, b = part})
	lab_join_store(l, slot, hit, .Bool)
	lab_release(l, l.temps[start:])
	resize(&l.temps, start)
	l.fn.code[miss].target = len(l.fn.code)
	return {present, lab_join_value(l, slot, .I64)}, true
}

// Format at the point of evaluation: a later part can mutate the object
// or panic. In particular a collection must use its element debug methods.
lab_format_value :: proc(l: ^Lab_Lowering, part: ^Expr, t: ^Type) -> (result: int, success: bool) {
	if !gf.fc.lab_parts[part] && !lab_interface(t) && !lab_held_wrapper(t) do return 0, false
	kind := lab_kind(t)
	call := Lab_Call{result = .Str}
	if kind == .Optional {
		opt := lab_option(l, part) or_return
		call.params = slice.clone([]Lab_Kind{.Bool, .I64})
		call.args = slice.clone([]int{opt.present, opt.value})
	} else {
		if lab_ref_option(t) || lab_result_type(t) || lab_sql_errors(t) || lab_reply_set(t) || lab_float_array(t) || lab_boxed_number(t) || lab_interface(t) || lab_nested_option(t) || lab_held_wrapper(t) do kind = .Obj
		if l.gen.ir_only != nil && (lab_held_option(t) || lab_interface_option(t)) do kind = .Obj
		if lab_number_type(t) || lab_unit_param(t) do kind = .I64
		if kind != .Obj && kind != .Str && kind != .I64 do return 0, false
		id: int
		if lab_float_array(t) {
			id, success = lab_extern_array(l, part)
			if !success do id = lab_expr(l, part) or_return
		} else if lab_number_type(t) {
			id = lab_number_value(l, part, t) or_return
		} else do id = lab_expr(l, part) or_return
		if kind == .Obj do call.records = slice.clone([]string{"", lab_record_key(t)})
		call.params = slice.clone([]Lab_Kind{kind})
		call.args = slice.clone([]int{id})
	}
	call.takes = make([]bool, len(call.args))
	call.instance = aprintf("fn_format_%s_%d", gf.fc.name, len(l.fn.calls))
	l.formats[call.instance] = t
	return lab_text_call(l, part, call), true
}

// Evaluate parts in source order. The builder borrows its arguments, so a
// later failure uses ordinary IR cleanup, including for earlier projections.
// `adopt`, when it's given, is the text the first part names, already moved out of its `var` and owned here: see `lab_adopt_text`.
lab_interpolate :: proc(l: ^Lab_Lowering, e: ^Expr, v: String_Lit, debug := false, adopt := -1) -> (result: int, success: bool) {
	if l.early || lab_kind(e.type) != .Str || len(v.segments) != len(v.parts) + 1 do return 0, false
	if call := gf.fc.lab_shown[e]; adopt < 0 && call != nil && call in gf.fc.lab_calls do return lab_expr(l, call)
	n := len(v.parts)
	for segment in v.segments do if segment != "" do n += 1
	if n > LAB_VERIFY_LIMIT do return 0, false
	args := make([]int, n)
	at := 0
	fresh := false // the one part is text made for it, as `"${c}"` of a `Char` is, or what its own `toString` or `debug` gives
	for segment, i in v.segments {
		if segment != "" {
			args[at] = lab_literal(l, segment)
			at += 1
		}
		if i == len(v.parts) do break
		if i == 0 && adopt >= 0 {
			args[at] = adopt
			at += 1
			continue
		}
		part := v.parts[i]
		t := lab_body_type(l, part)
		if l.gen.ir_only != nil {
			if !lab_result_closed(t) do return 0, false
			t = lab_canon(t)
			if t.kind == .Variant do t = lab_ir_layout(l.gen, t).type
			if lab_unit_param(t) {
				// Keep the effects of a void expression. A generic option
				// specialized to never can also have a dead payload arm.
				_ = lab_expr(l, part) or_return
				args[at] = lab_literal(l, "()")
				at += 1
				continue
			}
			if is_decimal(t) || t.kind == .Set || t.kind == .Named && t.info != error_info {
				if t.kind == .Named && !(debug && lab_interface(t)) && show_method(shown_as(t, debug), debug) != nil {
					// Run the actual method here, before evaluating any later part.
					shown := shown_by_call(e, String_Lit{segments = {"", ""}, parts = {part}}, debug, true) or_return
					args[at] = lab_expr(l, shown) or_return
					made := l.fn.code[args[at]]
					fresh = n == 1 && made.op == .Call && made.kind == .Str && !l.fn.calls[made.a].lent
					at += 1
					continue
				}
				if !debug && lab_interface(t) {
					// Plain interpolation without a method shows the interface
					// name. Still evaluate the value before the next part.
					_ = lab_expr(l, part) or_return
					args[at] = lab_literal(l, aprintf("<%s>", t.info.name))
					at += 1
					continue
				}
				seen := make(map[^Type]bool, context.temp_allocator)
				if !lab_ir_show(l.gen, t, &seen, debug) do return 0, false
				// A float type of one's own with no show of its own is shown as its float, below.
				if !lab_float_word(t) && !lab_f32_type(t) do gf.fc.lab_parts[part] = true
			} else if t.kind != .Prim && t.info != error_info do return 0, false
		}
		kind := lab_kind(t)
		if kind == .Str && (!lab_string_wrapper(t) || t.info == error_info) || kind == .I64 || kind == .Bool {
			args[at] = lab_expr(l, part) or_return
		} else if gf.fc.lab_parts[part] || lab_interface(t) || lab_held_wrapper(t) {
			args[at] = lab_format_value(l, part, t) or_return
			fresh = n == 1
		} else if lab_narrow_int(t) || t.kind == .Prim && t.prim == .I64 {
			args[at] = lab_number_value(l, part, t) or_return
		} else {
			id: int
			name: string
			if lab_char_type(t) {
				id = lab_char_value(l, part) or_return
				name = "fn_text_char"
			} else if lab_float_word(t) {
				id = lab_float_value(l, part) or_return
				name = "fn_text_float"
			} else if lab_u64_type(t) || lab_f32_type(t) {
				id = lab_number_value(l, part, t) or_return
				name = lab_u64_type(t) ? "fn_text_uint" : "fn_text_f32"
			} else do return 0, false
			args[at] = lab_text_call(l, part, {instance = name, result = .Str, params = slice.clone([]Lab_Kind{.I64}),
			                                    takes = make([]bool, 1), args = slice.clone([]int{id})})
			fresh = n == 1
		}
		at += 1
	}
	// That text is new and this expression's own: copying it into a builder would make it twice.
	if fresh do return args[0], true
	return lab_format_parts(l, e, args, adopt >= 0), true
}

// Reduce wide strings in groups, rather than repeatedly copying a growing
// prefix or passing more than six arguments to any one adapter.
// With `adopt`, the first argument is given to the call, which starts from its bytes (`fn_text_format_adopt_*`).
lab_format_parts :: proc(l: ^Lab_Lowering, e: ^Expr, args: []int, adopt := false) -> int {
	n := len(args)
	if n > 6 {
		parts := make([]int, (n + 5) / 6)
		for &part, i in parts do part = lab_format_parts(l, e, args[i*6:min(n, i*6+6)], adopt && i == 0)
		return lab_format_parts(l, e, parts, adopt)
	}
	call := Lab_Call{result = .Str, params = make([]Lab_Kind, n), takes = make([]bool, n), args = args}
	for id, i in args do call.params[i] = l.fn.code[id].kind
	call.takes[0] = adopt
	call.instance = aprintf("fn_text_format_%s%s", adopt ? "adopt_" : "", strings.join(lab_kind_texts(call.params, context.temp_allocator), "_", context.temp_allocator))
	return lab_text_call(l, e, call)
}

// Stock's `appends_to_itself` (codegen.odin), the same conditions: `out = "${out}${c}"`, whose first part is the last read of the `var`
// it replaces, gives that text to the builder (`sl_b_adopt`), so text nothing else holds grows in place instead of being copied whole,
// and the `var` is neither retained nor released for it. Here the part is moved out of its slot, which is left empty as stock leaves the
// local NULL, and `fn_text_format_adopt_*` takes it. Returns false, having lowered nothing, where it doesn't apply.
lab_adopt_text :: proc(l: ^Lab_Lowering, v: Assign_Stmt, slot: int) -> (result: int, adopted, success: bool) {
	text, is_text := v.value.v.(String_Lit)
	if l.early || v.op != .Set || !is_text || len(text.parts) == 0 || len(text.segments) != len(text.parts) + 1 || len(text.segments[0]) > 0 do return
	first := text.parts[0]
	target, is_local := v.target.res.(Res_Local)
	part, part_local := first.res.(Res_Local)
	if _, is_name := first.v.(Ident); !is_name || !is_local || !part_local || target.binding != part.binding || target.binding.boxed do return
	t := lab_canon(lab_body_type(l, first))
	if t.kind != .Prim || t.prim != .String || !lab_moves(l, first) || lab_kind(v.value.type) != .Str do return
	if l.fn.code[slot].op != .Slot || l.fn.code[slot].kind != .Str_Slot || slot+1 == l.updating do return
	moved := lab_move_slot_local(l, first, slot, .Str)
	result, success = lab_interpolate(l, v.value, text, adopt = moved)
	return result, true, success
}

// Only for consumers that explicitly test the signed byte index for -1.
// A missing index is not an ordinary Sloppy integer or a lab optional.
lab_index_of :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	if l.early || e == nil || lab_kind(e.type) != .Optional do return 0, false
	res, ok := e.res.(Res_Call)
	if !ok || !lab_text_method(res) || res.f.name != "indexOf" || len(res.slots) != 2 do return 0, false
	start := lab_text_arg(res, 1)
	if res.slots[0] == nil || start == nil do return 0, false
	if lab_kind(res.slots[0].type) != .Str || lab_kind(start.type) != .I64 do return 0, false
	text := lab_expr(l, res.receiver) or_return
	part := lab_expr(l, res.slots[0]) or_return
	from := lab_expr(l, start) or_return
	return lab_text_call(l, e, {instance = "fn_text_index_of", result = .I64, params = slice.clone([]Lab_Kind{.Str, .Str, .I64}),
	                            takes = make([]bool, 3), args = slice.clone([]int{text, part, from})}), true
}

// Site-specific imports preserve the diagnostic line without passing
// a C location through the object ABI.
lab_set_location :: proc(out: ^strings.Builder, fn: Lab_Function, site: int) {
	for op in fn.code {
		if op.op == .Call && op.a == site {
			sbprintf(out, "sl_where = %s; ", lab_location(fn.file, op.line))
			return
		}
	}
	panic("missing call site")
}

lab_text_bridge :: proc(out: ^strings.Builder, call: Lab_Call) -> bool {
	switch {
	case call.instance == "fn_bool_equal":
		strings.write_string(out, "return sl_a0 == sl_a1; ")
	case call.instance == "fn_text_compare":
		strings.write_string(out, "return sl_string_cmp(sl_a0, sl_a1); ")
	case call.instance == "fn_text_ne":
		strings.write_string(out, "return !sl_string_eq(sl_a0, sl_a1); ")
	case call.instance == "fn_text_char":
		strings.write_string(out, "SlBuilder b; sl_b_init(&b); sl_b_char(&b, sl_a0); return sl_b_finish(&b); ")
	case call.instance == "fn_text_uint":
		strings.write_string(out, "SlBuilder b; sl_b_init(&b); sl_b_uint(&b, (uint64_t)sl_a0); return sl_b_finish(&b); ")
	case call.instance == "fn_text_f32":
		strings.write_string(out, "uint32_t bits = (uint32_t)sl_a0; float x; memcpy(&x, &bits, sizeof x); SlBuilder b; sl_b_init(&b); sl_b_f32(&b, x); return sl_b_finish(&b); ")
	case call.instance == "fn_text_float":
		strings.write_string(out, "double x; memcpy(&x, &sl_a0, sizeof x); SlBuilder b; sl_b_init(&b); sl_b_float(&b, x); return sl_b_finish(&b); ")
	case strings.has_prefix(call.instance, "fn_text_format_"):
		adopt := strings.has_prefix(call.instance, "fn_text_format_adopt_")
		strings.write_string(out, adopt ? "SlBuilder b; sl_b_adopt(&b, sl_a0); " : "SlBuilder b; sl_b_init(&b); ")
		for kind, i in call.params do if !adopt || i > 0 do sbprintf(out, "sl_b_%s(&b, sl_a%d); ", kind == .Str ? "string" : kind == .Bool ? "bool" : "int", i)
		strings.write_string(out, "return sl_b_finish(&b); ")
	case strings.has_prefix(call.instance, "fn_text_slice_"):
		strings.write_string(out, "return sl_string_slice(sl_a0, sl_a1, sl_a2 ? sl_a3 : INT64_MAX); ")
	case strings.has_prefix(call.instance, "fn_text_location_"):
		strings.write_string(out, "return sl_a0; ")
	case call.instance == "fn_text_index_of":
		strings.write_string(out, "return sl_string_index_of(sl_a0, sl_a1, sl_a2); ")
	case: return false
	}
	return true
}
