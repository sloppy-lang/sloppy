package sloppy

import "core:strconv"
import "core:strings"
import "core:slice"

lab_ir_static :: proc(l: ^Lab_Lowering, e, value: ^Expr, t: ^Type) -> (int, bool) {
	name, data, ok := lab_ir_const_make(l.gen, value, t, 0)
	if !ok || name == "" || data.kind != .Name || data.add != 0 do return 0, false
	l.gen.ir_only.const_objects[name] = true
	call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)),
	                 result = .Obj, no_unwind = true, records = slice.clone([]string{lab_record_key(t)})}
	l.globals[call.instance] = name
	return lab_text_call(l, e, call), true
}

// Read the static the walk reached. The walk also records
// the startup dependency graph: don't repeat a constructor, or turn a
// reference to another package's let into a new initialization.
lab_global_literal :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding, kind: Lab_Kind) -> (result: int, success: bool) {
	// A C constant is the synthetic extern read of C's name at each use.
	if b.at_start != nil && b.at_start.extern_const != nil {
		if !types_equal(b.type, lab_body_type(l, e)) || lab_kind(b.type) != kind do return 0, false
		return lab_expr(l, b.at_start.value)
	}
	if b.at_start != nil || kind == .Obj || lab_string_wrapper(b.type) {
		if !types_equal(b.type, lab_body_type(l, e)) || lab_kind(b.type) != kind &&
		   !(kind == .Obj && (lab_result_inner(b.type) || lab_nullable(b.type))) {return 0, false}
		if b.at_start != nil && b.at_start.extern_const != nil {
			if b.at_start.value == nil do return 0, false
			return lab_expr(l, b.at_start.value)
		}
		name: string
		if b.at_start == nil {
			// The literal instruction reads the SlString, not the address
			// of the pointer slot used for static-data relocations.
			if kind == .Str && lab_string_wrapper(b.type) && b.const_value != nil && b.const_value != e {
				return lab_expr(l, b.const_value)
			}
			// `Bytes("hello")` is the literal's own object: read the literal and wrap it as the expression does.
			if lab_bytes(b.type) && b.const_value != nil && b.const_value != e {
				_, conversion := b.const_value.res.(Res_Conversion)
				if call, ok := b.const_value.v.(Call); ok && conversion && len(call.args) == 1 && call.args[0].value != nil {
					if text, literal := call.args[0].value.v.(String_Lit); literal && len(text.parts) == 0 do return lab_expr(l, b.const_value)
				}
			}
			object, value, ok := lab_ir_const_binding(l.gen, b, 0)
			if !ok || object == "" || value.kind != .Name || value.add != 0 {
				if l.gap != nil && l.gap.reason == "" {
					l.gap.pos, l.gap.reason = e.pos, "global constant"
					l.gap.detail = aprintf("%s: %s", b.name, type_name(b.type))
				}
				return 0, false
			}
			name = object
			l.gen.ir_only.const_objects[name] = true
		} else {
			if b.pkg == nil || kind != .Str && kind != .I64 && kind != .Bool && kind != .Obj do return 0, false
			name = lab_ir_global(b)
		}
		// A constant that names another constant shares its object.
		if name == "" && b.at_start == nil && b.const_value != nil && b.const_value != e {
			#partial switch _ in b.const_value.v {
			case Ident, Field_Expr:
				return lab_expr(l, b.const_value)
			}
		}
		if name == "" do return 0, false
		call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = kind, no_unwind = true}
		if kind == .Obj {
			call.records = make([]string, 1)
			call.records[0] = lab_record_key(b.type)
		}
		l.globals[call.instance] = name
		return lab_text_call(l, e, call), true
	}
	value := b.const_value
	if b.at_start != nil || value == nil || lab_kind(b.type) != kind || lab_kind(value.type) != kind do return 0, false
	if kind == .I64 {
		if _, binary := value.v.(Binary); binary do return lab_expr(l, value)
	}
	#partial switch v in value.v {
	case Int_Lit, Bool_Lit:
		return lab_expr(l, value)
	case Unary:
		// Only -<integer>, including min(int), never a computed expression.
		return lab_match_literal(l, value)
	case Binary, Ident, Field_Expr:
		// Scalar constants can be computed from other constants. Lower the
		// original expression so checked arithmetic and its location match.
		if kind == .I64 || kind == .Bool do return lab_expr(l, value)
	case String_Lit:
		if len(v.parts) == 0 do return lab_expr(l, value)
	}
	return 0, false
}

// Lay out immutable objects from checked expressions before writing globals.o.
@(private = "file")
lab_ir_const_add :: proc(g: ^Gen, def: Lab_Const_Def, what := "data") -> (string, bool) {
	def := def
	if !lab_ir_may_write() do return "", false
	// Numbered by how many there are, and the number is in the function's own code: see `Lab_Taint`.
	lab_log_taint(.Constant)
	def.name = aprintf("lab_const_%s_%d", what, len(g.ir_only.const_data))
	datum, fits := lab_const_layout(g, def)
	if !fits do return "", false
	append(&g.ir_only.const_data, datum)
	return def.name, true
}

// One static Refusal per declaration, shared by all specializations.
lab_ir_refusal :: proc(g: ^Gen, info: ^Named_Info) -> (string, bool) {
	if name, known := g.refusals[info]; known do return name, true
	t := named_type(refusal_info, nil)
	if !lab_ir_require(g, t) do return "", false
	text :: proc(g: ^Gen, s: string) -> Lab_Const {
		return {kind = .Name, name = lab_data_symbol(g, s), add = 8}
	}
	d := info.type_decl
	parts := make([]Lab_Const_Part, len(refusal_info.fields), context.temp_allocator)
	for field, i in refusal_info.fields {
		parts[i].index = i
		switch field.name {
		case "code": parts[i].value = text(g, d.rule_code != "" ? d.rule_code : "invalid")
		case "message": parts[i].value = text(g, d.rule_message != "" ? d.rule_message : "this value isn't valid")
		case "rule":
			parts[i].value = {kind = .Union, index = 1}
			if d.rule_message == "" {
				payload := make([]Lab_Const_Part, 1, context.temp_allocator)
				payload[0] = {0, text(g, lab_ir_rule_message(info))}
				parts[i].value = {kind = .Union, index = 0, parts = payload}
			}
		case: return "", false
		}
	}
	name, ok := lab_ir_const_add(g, {kind = .Record, ct = lab_ir_layout(g, t), value = {parts = parts}}, "refusal")
	if ok do g.refusals[info] = name
	return name, ok
}

@(private = "file")
lab_ir_const_int :: proc(text: string, negative: bool) -> (i64, bool) {
	digits, _ := strings.remove_all(text, "_")
	if len(digits) == 0 do return 0, false
	neg := negative
	if strings.has_prefix(digits, "-") {
		neg, digits = !neg, digits[1:]
	}
	if strings.has_prefix(digits, "0x") || strings.has_prefix(digits, "0X") {
		n, ok := strconv.parse_u64_of_base(digits[2:], 16)
		if !ok do return 0, false
		word := transmute(i64)n
		if neg do word = -word
		return word, true
	}
	if len(digits) > 1 && digits[0] == '0' do return 0, false
	if neg {
		if n, ok := strconv.parse_i64(aprintf("-%s", digits)); ok do return n, true
		if n, ok := strconv.parse_u64(digits); ok do return -transmute(i64)n, true
		return 0, false
	}
	if n, ok := strconv.parse_i64(digits); ok do return n, true
	if n, ok := strconv.parse_u64(digits); ok do return transmute(i64)n, true
	return 0, false
}

@(private = "file")
lab_ir_const_float :: proc(text: string, negative: bool) -> (f64, bool) {
	digits, _ := strings.remove_all(text, "_")
	if len(digits) == 0 do return 0, false
	if strings.has_prefix(digits, "0x") || strings.has_prefix(digits, "0X") {
		n, ok := lab_ir_const_int(digits, negative)
		return f64(n), ok
	}
	return strconv.parse_f64(negative ? aprintf("-%s", digits) : digits)
}

@(private = "file")
lab_ir_const_scalar :: proc(e: ^Expr, want: ^Type) -> (v: Lab_Const, ok: bool) {
	t := prune(want)
	if t == nil || t.kind != .Prim do return
	lit, negative := e, false
	if unary, is_unary := e.v.(Unary); is_unary {
		if unary.op != .Neg || unary.value == nil do return
		negative, lit = true, unary.value
	}
	#partial switch value in lit.v {
	case Int_Lit:
		if t.prim == .Decimal do return lab_ir_decimal_literal(value.text, negative)
		if t.prim == .Float || t.prim == .F32 {
			f, fits := lab_ir_const_float(value.text, negative)
			if !fits do return
			return {kind = .Float, float = f}, true
		}
		if t.prim == .Bool || t.prim == .String do return
		n, fits := lab_ir_const_int(value.text, negative)
		if !fits do return
		return {kind = .Word, word = n}, true
	case Float_Lit:
		if t.prim == .Decimal do return lab_ir_decimal_literal(value.text, negative)
		if t.prim != .Float && t.prim != .F32 do return
		f, fits := lab_ir_const_float(value.text, negative)
		if !fits do return
		return {kind = .Float, float = f}, true
	case Bool_Lit:
		if negative || t.prim != .Bool do return
		return {kind = .Word, word = value.value ? 1 : 0}, true
	case Char_Lit:
		if negative || t.prim == .Bool || t.prim == .String || t.prim == .Float || t.prim == .F32 || t.prim == .Decimal do return
		return {kind = .Word, word = i64(value.value)}, true
	}
	return {}, false
}

lab_ir_const_unit :: proc(g: ^Gen, t: ^Type, index: int) -> string {
	ct := lab_ir_layout(g, t)
	name := aprintf("unit_%d_%d", ct.id, index)
	for unit in g.lab_units do if unit.name == name do return name
	if lab_ir_may_write() {
		lab_log_taint(.Unit)
		append(&g.lab_units, Lab_Unit{name = name, tag = index})
	}
	return name
}

@(private = "file")
lab_ir_const_binding :: proc(g: ^Gen, b: ^Binding, depth: int) -> (name: string, v: Lab_Const, ok: bool) {
	// The binding, not its spelling, identifies a constant across packages.
	if b == nil || b.at_start != nil || b.const_value == nil || b.pkg == nil || depth > 64 do return
	if known, seen := g.ir_only.const_bindings[b]; seen {
		name = known
		v = {kind = .Name, name = known}
		ok = true
		return
	}
	made_name, made_value, made := lab_ir_const_make(g, b.const_value, b.type, depth + 1)
	if !made do return
	// Cache shared heap objects by their symbol. A string literal's symbol
	// has an offset to the SlString object, so it isn't a cacheable object.
	if made_name != "" && made_value.kind == .Name && made_value.add == 0 && lab_ir_may_write() do g.ir_only.const_bindings[b] = made_name
	name, v, ok = made_name, made_value, true
	return
}

@(private = "file")
lab_ir_const_make :: proc(g: ^Gen, e: ^Expr, want: ^Type, depth: int) -> (name: string, v: Lab_Const, ok: bool) {
	if e == nil || want == nil || depth > 64 do return
	t := canon(want)
	if !lab_ir_require(g, t) do return
	// `Names(["a"])` or `Maybe(None)`, whose layout is what it wraps.
	if conv, wraps := e.res.(Res_Conversion); wraps && conv.info == t.info && (lab_heap_wrapper(t) || lab_held_wrapper(t)) {
		call, made := e.v.(Call)
		base := lab_wrapper_base(t)
		if !made || call.asks || len(call.args) != 1 || call.args[0].value == nil || base == nil || base.kind != .Set && !types_equal(base, call.args[0].value.type) do return
		return lab_ir_const_make(g, call.args[0].value, base, depth + 1)
	}
	ct := lab_ir_layout(g, t)
	t = ct.type
	if value, fits := lab_ir_const_scalar(e, t); fits do return "", value, true
	// One of several types is kept as which it is and its value.
	if t.kind == .Set && e.type != nil && canon(e.type).kind != .Set {
		member := lab_result_member(t, canon(e.type))
		if member < 0 do return
		_, value, fits := lab_ir_const_make(g, e, lab_result_members(t)[member], depth + 1)
		if !fits do return
		parts := make([]Lab_Const_Part, 1)
		parts[0] = {0, value}
		return "", {kind = .Union, index = member, parts = parts}, true
	}

	#partial switch node in e.v {
	case String_Lit:
		if len(node.parts) != 0 || len(node.segments) != 1 do return
		if !types_equal(t, t_string) do return
		symbol := lab_data_symbol(g, strings.clone(node.segments[0]))
		// The literal symbol is its pointer slot; the SlString object follows.
		return symbol, {kind = .Name, name = symbol, add = 8}, true
	case List_Lit:
		if t.kind != .Named || !is_list(t.info) || len(t.args) != 1 do return
		item_type := canon(t.args[0])
		if !lab_ir_require(g, item_type) do return
		item_ct := lab_ir_layout(g, item_type)
		items := make([]Lab_Const, len(node.items))
		for item, i in node.items {
			_, value, fits := lab_ir_const_make(g, item, item_type, depth + 1)
			if !fits do return
			items[i] = value
		}
		items_name, fits := lab_ir_const_add(g, {kind = .Items, ct = item_ct, items = items})
		if !fits do return
		list_name, added := lab_ir_const_add(g, {kind = .List, ct = ct, count = len(node.items),
			value = {kind = .Name, name = items_name}}, "list")
		if !added do return
		return list_name, {kind = .Name, name = list_name}, true
	case Record_Lit:
		res, is_record := e.res.(Res_Record)
		if !is_record || node.asks || node.rest || t.kind != .Named || t.info != res.info do return
		if !ct.heap do return
		// A checked path written twice has one identity, including a path
		// reached through a top-level constant.
		key := ""
		if node.constant && resolved_data(e) {
			key = constant_record_key(t, e)
			if obj, found := g.constants_laid_out[key]; found do return obj, {kind = .Name, name = obj}, true
		}
		declared := res.variant >= 0 ? t.info.variants[res.variant].fields : t.info.fields
		parts := make([dynamic]Lab_Const_Part, 0, len(node.fields))
		for field in node.fields {
			if field.each != nil || field.value == nil do return
			found := -1
			field_type: ^Type
			for f, i in declared {
				if f.name == field.name {
					found = i
					field_type = subst(f.type, t.info.params, t.args)
					break
				}
			}
			if found < 0 || field_type == nil do return
			_, value, fits := lab_ir_const_make(g, field.value, field_type, depth + 1)
			if !fits do return
			append(&parts, Lab_Const_Part{found, value})
		}
		if res.variant >= 0 {
			object_name, added := lab_ir_const_add(g, {kind = .Variant, ct = ct,
				value = {kind = .Union, index = res.variant, parts = parts[:]}}, "variant")
			if !added do return
			return object_name, {kind = .Name, name = object_name}, true
		}
		object_name, added := lab_ir_const_add(g, {kind = .Record, ct = ct, value = {parts = parts[:]}}, "record")
		if !added do return
		if key != "" do g.constants_laid_out[strings.clone(key)] = object_name
		return object_name, {kind = .Name, name = object_name}, true
	case Call:
		if variant, is_variant := e.res.(Res_Variant_Call); is_variant {
			if variant.info != t.info || variant.index < 0 || variant.index >= len(variant.info.variants) do return
			parts := make([dynamic]Lab_Const_Part, 0, len(variant.slots))
			payload := variant.info.variants[variant.index].payload
			for slot, i in variant.slots {
				if slot == nil || i >= len(payload) do return
				field_type := subst(payload[i], t.info.params, t.args)
				_, value, fits := lab_ir_const_make(g, slot, field_type, depth + 1)
				if !fits do return
				append(&parts, Lab_Const_Part{i, value})
			}
			if !ct.heap {
				return "", {kind = .Union, index = variant.index, parts = parts[:]}, true
			}
			object_name, added := lab_ir_const_add(g, {kind = .Variant, ct = ct,
				value = {kind = .Union, index = variant.index, parts = parts[:]}}, "variant")
			if !added do return
			return object_name, {kind = .Name, name = object_name}, true
		}
		if conv, is_conversion := e.res.(Res_Conversion); is_conversion {
			if node.asks || len(node.args) != 1 || node.args[0].value == nil do return
			// A one-value constructor wraps the same stored value. Keep
			// the nominal slot, but lay out its literal at the base width.
			if t.kind == .Named && conv.info == t.info && (lab_nominal_int(t) || lab_float_word(t) || lab_string_wrapper(t)) {
				base := lab_wrapper_base(t)
				if base == nil || !types_equal(base, node.args[0].value.type) do return
				return lab_ir_const_make(g, node.args[0].value, base, depth + 1)
			}
			// Conversions of literal data are laid out as the target type.
			if t.kind != .Prim do return
			_, value, fits := lab_ir_const_make(g, node.args[0].value, t, depth + 1)
			if !fits do return
			return "", value, true
		}
		return
	case Ident, Field_Expr, Dot_Name:
		if field, is_field := e.v.(Field_Expr); is_field && !field_optional(field) && field.base.type != nil && reads_held(prune(field.base.type), field.name) {
			return lab_ir_const_make(g, field.base, canon(field.base.type), depth + 1)
		}
		#partial switch res in e.res {
		case Res_Const:
			if res.binding == nil || res.binding.const_value == nil do return
			if res.binding.const_value == e do return
			if !ct.heap do return lab_ir_const_make(g, res.binding.const_value, t, depth + 1)
			return lab_ir_const_binding(g, res.binding, depth + 1)
		case Res_Unit:
			if !ct.heap do return "", {kind = .Union, index = res.index}, true
			if res.info != t.info do return
			symbol := lab_ir_const_unit(g, t, res.index)
			return symbol, {kind = .Name, name = symbol}, true
		}
	}
	return "", {}, false
}

// A top-level `let` of what's kept in a box of its own, as a `Result` or a set: the box made at start, or its value made again here where
// it's known without running anything. `found` says `e` names one.
lab_held_const :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, found, ok: bool) {
	res := e.res.(Res_Const) or_return
	found = true
	b := res.binding
	if !types_equal(b.type, lab_body_type(l, e)) do return
	if b.at_start != nil {
		if b.at_start.extern_const != nil do return
		result, ok = lab_global_literal(l, e, b, .Obj)
	} else if b.const_value != nil && b.const_value != e do result, ok = lab_held_value(l, b.const_value, b.type)
	return
}

// The word of a top-level `let` made at start, as a number, a float's bits or a `Char`.
lab_started_word :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: int, ok: bool) {
	if b.at_start == nil || b.at_start.extern_const != nil || !types_equal(b.type, lab_body_type(l, e)) do return
	name := lab_ir_global(b)
	if name == "" do return
	call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .I64, no_unwind = true}
	l.globals[call.instance] = name
	return lab_text_call(l, e, call), true
}

// A top-level `let` of an option that's a pair here, as an `int?`, is one word made at start: the box of `Some(value)`.
lab_started_type :: proc(t: ^Type) -> ^Type {
	return lab_option_type(t) ? canon(option_of(t)) : t
}

lab_started_option :: proc(l: ^Lab_Lowering, e: ^Expr, b: ^Binding) -> (result: Lab_Option, ok: bool) {
	if b.at_start == nil || b.at_start.extern_const != nil || !types_equal(b.type, lab_body_type(l, e)) do return
	name := lab_ir_global(b)
	if name == "" do return
	t := lab_started_type(b.type)
	call := Lab_Call{instance = aprintf("fn_static_%s_%d", gf.fc.name, len(l.fn.calls)), result = .Obj, no_unwind = true, records = slice.clone([]string{lab_record_key(t)})}
	l.globals[call.instance] = name
	box := lab_text_call(l, e, call)
	return lab_option_pair(l, lab_result_access(l, t, int(e.pos.line), .Value, box)), true
}
