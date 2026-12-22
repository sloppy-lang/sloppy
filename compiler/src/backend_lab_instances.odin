package sloppy

import "core:strings"

// These generated methods have ordinary checked bodies. The normal walk
// still discovers the concrete callees and every referenced layout.
lab_generated_body :: proc(f: ^Fn_Info) -> bool {
	if f.decl.body == nil || f.decl.reads_types || f.specialization != nil do return false
	if d := f.decl.rule_of; d != nil {
		// Check the resolved predicate, including the checker's rewrite of
		// string? rules to a test of the reason's absence. The generated
		// why function is the rule expression itself.
		return !f.has_self && len(f.params) == 1 &&
		       (f.name == rule_fn_name(d.name) && types_equal(f.ret, t_bool) ||
		        f.name == rule_why_name(d.name))
	}
	// What parse_fixture writes for a fixture for the whole run is ordinary code, which a strict test program lowers as any other.
	if lab_testing && f.owner == nil && (strings.has_prefix(f.name, "$fixture_encode_") || strings.has_prefix(f.name, "$fixture_use_")) do return true
	if f.owner == nil {
		// tuple_marshal_source emits ordinary indexed fields and constructors.
		return f.library == "prelude" && (strings.has_prefix(f.name, "$marshal$Tuple") ||
		       strings.has_prefix(f.name, "$writeJson$Tuple") ||
		       strings.has_prefix(f.name, "$writeJsonSpelled$Tuple") || lab_tuple_reader(f))
	}
	// delegate_methods writes a checked forwarding body on a wrapper.
	if f.has_self && f.owner in c.delegated && f.owner.methods[f.name] == f do return true
	if d := f.owner.type_decl; d != nil && d.derived != nil {
		switch f.name {
		case "from": return !d.derived.changes && !f.has_self && len(f.params) == 1
		case "$readJsonInto", "$readJsonSpelledInto", "$unmarshalInto": return !d.derived.changes && !f.has_self
		case "$into": return !d.derived.changes && f.has_self && len(f.params) == 0
		case "$applyTo", "applyTo", "$then", "then": return d.derived.changes && f.has_self && len(f.params) == 1
		case "$build", "$setFields", "setFields": return d.derived.changes && f.has_self && len(f.params) == 0
		}
	}
	switch f.name {
	case "$holds": return f.has_self && len(f.params) == 0 && types_equal(f.ret, t_bool)
	case "open", "connect": return lab_schema_constructor(f)
	case "migrate", "verifyConstraints":
		// generate_migrate passes scripts and checksums to the driver,
		// inside a transaction closure for libraries or constraint checks.
		// Neither form needs the query lowerer's row cursor.
		return f.has_self && len(f.params) == 0 && f.self_binding != nil && lab_db_handle(f.self_binding.type) &&
		       (f.owner.name == "Db" || f.owner.database != nil)
	case "$writeJson", "$writeJsonSpelled", "$marshal", "$unmarshal", "$readJson", "$readJsonSpelled": return true
	case "$literals", "$rule": return !f.has_self && len(f.params) == 0
	}
	return f.has_self && strings.has_prefix(f.name, "$value_")
}

// These two generated methods construct the unchecked record, then call
// $holds themselves to report a broken rule against the fields supplied.
lab_change_body :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.decl != nil && f.decl.is_generated && (f.name == "$applyTo" || f.name == "$build") &&
	       lab_generated_body(f)
}

lab_view_body :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.decl != nil && f.decl.is_generated && f.name == "from" && lab_generated_body(f)
}

// A derived field can pass a distinct record through unchanged. Its
// constructor and conversions are not part of the field operation.
lab_wrapped_record :: proc(t: ^Type) -> bool {
	return is_one_value(t) && len(t.args) == 0 && !t.info.is_prelude &&
	       lab_heap_record(t.info.base) && c_struct_of(t.info.base) == nil
}

// Let the existing prelude instance decide Keep/Set. For these two
// representations only the caller's projection and call ABI are needed.
lab_change_field :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if f.library != "prelude" || !f.has_self || f.owner == nil || f.owner.name != "FieldChange" || len(inst.params) == 0 ||
	   !lab_float_type(inst.ret) && !lab_wrapped_record(inst.ret) {
		return false
	}
	self := inst.params[0]
	return lab_union(self) && self.info == f.owner && len(self.args) == 1 && types_equal(self.args[0], inst.ret) &&
	       (f.name == "$set" && len(inst.params) == 1 || f.name == "or" && len(inst.params) == 2 && types_equal(inst.params[1], inst.ret))
}

// Every call to an instance asks this. Keep only a yes: a no can change
// when a layout is found, or for a caller allowed more (lab_change_field).
lab_simple_instance :: proc(inst: ^Instance, body := false, caller: ^Instance = nil) -> bool {
	known := &inst.lab_simple[body ? 1 : 0]
	if known^ do return true
	if !lab_instance_fits(inst, body, caller) do return false
	lab_door(.Instance_Memo, inst)
	defer lab_door_close()
	known^ = caller == nil || !lab_change_body(caller.f)
	return true
}

// Only use the instance the ordinary walk picked. A method's owner
// parameters precede its own, and self isn't in the written argument list.
@(private = "file")
lab_instance_fits :: proc(inst: ^Instance, body := false, caller: ^Instance = nil) -> bool {
	f := inst.f
	offset := f.has_self ? 1 : 0
	owner := own_params(f)
	// A bound can supply just the owner arguments when a method only
	// repeats those parameters to refine their bounds (e.g. List.sum).
	owner_only := len(inst.from) == len(owner) && len(own_tparams(f)) == 0
	if !owner_only && len(inst.from) != len(owner) + len(f.tparams) ||
	   len(inst.to) != len(inst.from) || len(inst.params) != len(f.params) + offset ||
	   len(f.decl.args) != len(f.params) {
		return false
	}
	for t, i in inst.to {
		param := i < len(owner) ? owner[i] : f.tparams[i - len(owner)]
		// A type used only for reflection (or inside a record) needn't
		// itself be a one-word argument. Check the actual ABI below.
		if inst.from[i] != param || !lab_result_closed(t) do return false
	}
	if !lab_ordinary_body(f, concrete = true) && !lab_sql_entry(inst) do return false
	// The concrete cell, unlike a collection, also supports an inline double.
	atom := lab_atom_body(inst)
	cell_abi := atom != nil && lab_float_type(atom.args[0])
	change := caller != nil && lab_change_body(caller.f)
	if change && lab_change_field(inst) do return true
	for t, i in inst.params[offset:] {
		if lab_keeper_scope(inst, i + offset) do continue
		// $part passes the original value straight to the discovered
		// $wireOf instance, including distinct and floating scalars.
		if f.library == "prelude" && f.owner == nil {
			if f.name == "$part" && i == 1 && (lab_float_type(t) || lab_number_type(t) || body && lab_wrapped_record(t)) do continue
			if (f.name == "$wireFloat" || f.name == "$number") && lab_float_type(t) do continue
		}
		if f.library == "format" {
			// Both diagnostics take their checked comptime strings as
			// ordinary parameters. No argument is folded out of the ABI.
			if f.params[i].comptime && types_equal(t, t_string) &&
			   (f.name == "problemAt" || f.name == "whole" || f.name == "add" && f.owner != nil && f.owner.name == "ProblemsIn") {
				continue
			}
		}
		if cell_abi && types_equal(t, atom.args[0]) do continue
		if lab_json_param(inst, i + offset) && lab_json_opaque(t) do continue
		if !lab_instance_value(t) && !lab_float_word(t) && !lab_closure_type(t) && !lab_unit_param(t) &&
		   !lab_aggregate_arg(t) && !lab_number_type(t) && !lab_interface_param(inst, i + offset) && !lab_variant_param(inst, i + offset) {
			return false
		}
	}
	result_tag := lab_result_tag_self(inst)
	if result_tag && !body do return false
	shard := f.library == "prelude" && f.has_self && f.name == "$shard" && lab_shared_map(inst.params[0]) && lab_erased(inst.ret)
	// One that never returns gives the unit word one that gives nothing does (lab_lower), as `sentOf` made for a `Sent` of `never` does.
	if !result_tag && !shard && inst.ret.kind != .Void && !(lab_strict_build() && inst.ret.kind == .Never) && !lab_instance_value(inst.ret) && !lab_union(inst.ret) && !lab_enum(inst.ret) &&
	   !lab_float_word(inst.ret) && !lab_aggregate_arg(inst.ret) && !(body && lab_task_entry(inst)) &&
	   !lab_number_type(inst.ret) && (body || !lab_tag_box(inst.ret)) &&
	   !lab_field_reader(inst) && !lab_json_decoder(inst) && !lab_enum_default(inst) && !(lab_closure_type(inst.ret) && lab_result_closed(inst.ret)) &&
	   !(cell_abi && types_equal(inst.ret, atom.args[0])) {
		return false
	}
	if !f.has_self do return true
	self := inst.params[0]
	if f.self_binding == nil || f.self_binding.boxed || f.self_binding.is_var ||
	   !types_equal(self, subst(f.self_binding.type, inst.from, inst.to)) {
		return false
	}
	// A checked default is generic over the concrete Self in slot zero.
	// A listed primitive can take the same default as a named type.
	if f.default_self != nil {
		return f.default_of != nil && len(inst.from) > 0 && inst.from[0] == f.default_self &&
		       types_equal(inst.to[0], self) && (lab_instance_type(self) || lab_float_word(self) || lab_char_type(self) ||
		       lab_number_type(self) || lab_held_wrapper(self) || lab_aggregate_arg(self))
	}
	if self.kind != .Named || self.info != f.owner do return false
	if lab_json_param(inst, 0) && lab_json_opaque(self) do return true
	return result_tag || lab_instance_value(self) || lab_nominal_int(self) || lab_float_word(self) ||
	       lab_held_wrapper(self) || lab_result_receiver(inst) || body && lab_option_tag_self(inst) ||
	       lab_option_held_self(inst)
}

// Only ordinary parameters: SlUnit widens to a word, but is neither
// an integer payload nor a supported callback argument.
lab_unit_param :: proc(t: ^Type) -> bool {
	return t != nil && (t.kind == .Void || t.kind == .Never)
}

// In addition to direct one-word arguments, typed adapters can widen
// Char and reconstruct an optional from a nullable reference or two words.
lab_instance_value :: proc(t: ^Type) -> bool {
	// A callback on [1] can still carry the defaulted literal in its parameter.
	if t != nil && t.kind == .Var && t.literal == .Int do return true
	return lab_instance_type(t) || lab_char_type(t) || lab_option_type(t) || lab_ref_option(t)
}

lab_simple_type :: proc(t: ^Type) -> bool {
	return t != nil && t.kind == .Prim && (t.prim == .Int || t.prim == .Bool || t.prim == .String)
}

// Only ordinary one-word values. A named heap object keeps its concrete
// layout key; special aggregate ABIs and closures aren't interchangeable.
lab_instance_type :: proc(t: ^Type) -> bool {
	return lab_simple_type(t) || lab_string_wrapper(t) || t != nil && t.kind == .Named && lab_kind(t) == .Obj
}

// The checked tree is shared. Substitute through the entire type, including
// arguments of intermediate projections, without changing the next instance.
// Generated type rules keep the declaration's parameter objects in their
// body while the rule instance names its own. Substitute by identical
// parameter, then by the same declared name when one was left behind.
lab_subst_type :: proc(t: ^Type, from, to: []^Type) -> ^Type {
	t := prune(t)
	if t == nil || len(from) == 0 do return t
	if t.kind == .Param {
		for f, i in from do if f == t do return to[i]
		for f, i in from do if f.kind == .Param && f.name == t.name do return to[i]
		return t
	}
	return lab_map_children(t, lab_subst_type, from, to)
}

// Compare concrete layouts after settling unconstrained number literals.
// A selected generic instance carries `int`, while the caller's checked
// expression can still spell the same argument as a literal variable.
lab_settle_literals :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if t == nil do return nil
	if t.kind == .Var {
		if t.literal == .Int do return t_int
		if t.literal == .Float do return t_float
		return t
	}
	return lab_map_children(t, lab_settle_literals)
}

lab_same_literal_layout :: proc(a, b: ^Type) -> bool {
	return types_equal(lab_settle_literals(a), lab_settle_literals(b))
}

// Substitute and settle in one walk. A replacement is already in the
// caller's context, so settle it without applying the substitution again.
lab_settle_type :: proc(t: ^Type, from, to: []^Type) -> ^Type {
	t := prune(t)
	if t == nil || is_interned(t) do return t
	#partial switch t.kind {
	case .Param:
		if len(from) == 0 do return t
		return lab_settle_type(lab_subst_type(t, from, to), nil, nil)
	case .Var:
		// As in type_key_of, an unresolved placeholder has void layout.
		return t.literal == .None ? t_void : t
	case .Set:
		// Substitution may flatten a set or collapse it to one union.
		// As before, canonicalize only after the whole substitution.
		if len(from) > 0 do return lab_settle_type(lab_subst_type(t, from, to), nil, nil)
		c := lab_canon(t)
		if c != nil && c.kind != .Set do return c
	case .Named, .Variant:
		if len(t.args) == 0 do return t
	case .Fn:
	case: return t
	}
	return lab_map_children(t, lab_settle_type, from, to)
}

// Lowering reads the checked types. Copy only the path to a changed child,
// comparing pointers rather than layouts: even a pruned variable matters.
lab_map_children :: proc(t: ^Type, $visit: $F, from: []^Type = nil, to: []^Type = nil) -> ^Type {
	children: []^Type
	#partial switch t.kind {
	case .Named, .Variant: children = t.args
	case .Fn: children = t.params
	case .Set: children = type_members(t)
	case: return t
	}
	changed: []^Type
	for child, i in children {
		next: ^Type
		when F == type_of(lab_subst_type) do next = visit(child, from, to)
		else do next = visit(child)
		if changed == nil {
			if child == next do continue
			changed = make([]^Type, len(children))
			copy(changed[:i], children[:i])
		}
		changed[i] = next
	}
	ret := t.ret
	if t.kind == .Fn {
		when F == type_of(lab_subst_type) do ret = visit(ret, from, to)
		else do ret = visit(ret)
	}
	if changed == nil && ret == t.ret do return t
	out := type_clone(t^)
	#partial switch t.kind {
	case .Named, .Variant: out.args = changed
	case .Set: type_extra_mut(out).members = changed
	case .Fn:
		if changed != nil do out.params = changed
		out.ret = ret
	}
	return out
}

lab_body_type :: proc(l: ^Lab_Lowering, e: ^Expr) -> ^Type {
	inst := gf.emitting
	// A default argument was checked under the callee's substitutions.
	if len(l.default_types) > 0 {
		if t, ok := l.default_types[e]; ok do return t
	}
	// In Cancel.run, E can default to void. The concrete return layout
	// then has a single Cancelled payload, not a void | Cancelled set.
	if l.cancel_out != nil && e.type != nil && types_equal(e.type, inst.f.ret) do return inst.ret
	// A primitive or a name with no arguments is already closed. It
	// needs neither substitution nor the second walk to settle children.
	if t := e.type; t != nil && (t.kind == .Prim || t.kind == .Named && len(t.args) == 0) do return t
	// The checker can leave a generic call's result with an unresolved
	// placeholder (e.g. fieldsOf<T>()'s field type). finish_call already
	// selected the concrete instance and its result type.
	// Only share substitution of the checked type. A synthetic expression
	// may reuse a stack address, and two calls with the same open type can
	// have different concrete results. Resolve those per site as before.
	slot := &l.settled[(uintptr(e.type) >> 4) % len(l.settled)]
	t := slot.result
	if slot.source != e.type {
		t = lab_settle_type(e.type, inst.from, inst.to)
		slot.source, slot.result = e.type, t
	}
	if t != nil && !lab_result_closed(t) {
		if !l.early && gf.fc != nil {
			if call, ok := gf.fc.lab_calls[e]; ok && call != nil && call.ret != nil && lab_result_closed(call.ret) do return call.ret
		}
		if local, ok := e.res.(Res_Local); ok && local.binding != nil {
			if bt := lab_binding_type(l, local.binding); bt != nil && lab_result_closed(bt) do return bt
		}
	}
	return t
}

lab_binding_type :: proc(l: ^Lab_Lowering, b: ^Binding) -> ^Type {
	if t := b.type; t != nil && (t.kind == .Prim || t.kind == .Named && len(t.args) == 0) do return t
	inst := gf.emitting
	return lab_settle_type(b.type, inst.from, inst.to)
}

// $asSame panics for unequal types, even when both share a layout. Check
// the concrete arguments to the builtin as well as its operand and result.
lab_same_cast :: proc(l: ^Lab_Lowering, e: ^Expr, res: Res_Call) -> bool {
	f := res.f
	if l.early || f.library != "prelude" || f.owner != nil || f.name != "$asSame" ||
	   len(res.to) != 2 || len(res.slots) != 1 || res.slots[0] == nil {
		return false
	}
	inst := gf.emitting
	t := lab_body_type(l, e)
	return lab_result_closed(t) && types_equal(t, lab_body_type(l, res.slots[0])) &&
	       types_equal(t, subst(res.to[0], inst.from, inst.to)) && types_equal(t, subst(res.to[1], inst.from, inst.to))
}

// Arithmetic defaults such as `1 << 30` and `16 << 20` are constants too.
lab_default_int_expr :: proc(e: ^Expr) -> (value: i64, ok: bool) {
	if e == nil do return 0, false
	#partial switch v in e.v {
	case Int_Lit: return lab_integer(v.text)
	case Unary:
		if v.op != .Neg && v.op != .Not do return 0, false
		inner, valid := lab_default_int_expr(v.value)
		if !valid do return 0, false
		return (v.op == .Neg ? -inner : ~inner), true
	case Binary:
		a, left := lab_default_int_expr(v.left)
		b, right := lab_default_int_expr(v.right)
		if !left || !right do return 0, false
		#partial switch v.op {
		case .Add: return a + b, true
		case .Sub: return a - b, true
		case .Mul: return a * b, true
		case .Div: if b == 0 do return 0, false; return a / b, true
		case .Rem: if b == 0 do return 0, false; return a % b, true
		case .Bit_And: return a & b, true
		case .Bit_Or: return a | b, true
		case .Bit_Xor: return a ~ b, true
		case .Shl: if b < 0 || b >= 64 do return 0, false; return a << uint(b), true
		case .Shr: if b < 0 || b >= 64 do return 0, false; return a >> uint(b), true
		}
	}
	return 0, false
}

// Each use allocates its own collection. Only a closed layout can share
// the default expression's discovered callee across instantiations.
lab_empty_collection_default :: proc(e: ^Expr) -> bool {
	call, ok := e.res.(Res_Call)
	return ok && call.f != nil && call.f.pkg == c.prelude && call.f.name == "empty" &&
	       len(call.slots) == 0 && e.type != nil && (lab_table(e.type) || lab_mutlist(e.type)) &&
	       lab_result_closed(e.type) && call.f.owner == e.type.info
}

// The default is evaluated for every omitted argument. A fresh Atom may
// share a checked call site across uses, but never its mutable cell.
lab_empty_atom_default :: proc(e: ^Expr) -> bool {
	call, ok := e.res.(Res_Call)
	if !ok || call.f == nil || call.f.pkg != c.prelude || call.f.name != "new" || call.receiver != nil ||
	   len(call.slots) != 1 || call.slots[0] == nil || !lab_result_closed(e.type) || !lab_atom(e.type) ||
	   call.f.owner != e.type.info {return false}
	arg := call.slots[0]
	unit, none := arg.res.(Res_Unit)
	return none && unit.info == option_info && types_equal(arg.type, e.type.args[0])
}

// Closed substitutions and literal operands are independent of the
// caller. Evaluate the factory at each omission, preserving its effects.
lab_default_factory :: proc(e: ^Expr) -> bool {
	call, ok := e.res.(Res_Call)
	if !ok || call.receiver != nil || call.f == nil || call.f.decl == nil ||
	   call.f.decl.body == nil || about_caller(call.f) || !lab_result_closed(e.type) {return false}
	for t in call.to do if !lab_result_closed(t) do return false
	// A text with no interpolation is as plain as a number, as in `http.request("GET", "/")`,
	// and so is a parameter the factory leaves to its own such default.
	plain :: proc(e: ^Expr) -> bool {
		if is_default_literal(e) do return true
		if text, ok := e.v.(String_Lit); ok do return len(text.parts) == 0
		if list, ok := e.v.(List_Lit); ok do return len(list.items) == 0
		// A case of an enum, as `json.format(casing: .SnakeCase)` and its `Casing.AsWritten`.
		if unit, ok := e.res.(Res_Unit); ok && lab_enum(e.type) && unit.info == prune(e.type).info do return true
		return false
	}
	for arg, i in call.slots {
		if arg == nil && call.f.has_self do return false
		if arg == nil {
			if i >= len(call.f.decl.args) do return false
			given := call.f.decl.args[i].default
			if given == nil || !lab_result_closed(given.type) || !plain(given) do return false
			continue
		}
		if !lab_result_closed(arg.type) do return false
		if plain(arg) do continue
		some, made := arg.res.(Res_Variant_Call)
		if !made || some.info != option_info || some.index != 0 || len(some.slots) != 1 || !is_default_literal(some.slots[0]) do return false
	}
	return true
}

// The wrapper may have a type argument (e.g. cli.Positionals<T>),
// but the empty list it wraps has a fixed item type. lab_wrapper still
// checks the constructor's rule for the actual parameter.
lab_empty_wrapper_default :: proc(e: ^Expr) -> bool {
	call, ok := e.v.(Call)
	if !ok || call.asks || len(call.args) != 1 || call.args[0].value == nil do return false
	if _, conversion := e.res.(Res_Conversion); !conversion do return false
	arg := call.args[0].value
	list, empty := arg.v.(List_Lit)
	return empty && len(list.items) == 0 && lab_result_closed(arg.type) && lab_heap_wrapper(e.type)
}

// finish_call evaluates a default under the callee's substitutions.
// A closed primitive literal or enum constant needs none. Nested calls
// require a fixed target: one default tree can have several instantiations.
// A list of a closed union's cases that carry nothing, as jwt's `algorithms`: the same value whoever calls, made as a written one is.
// A default that's a list written out, the same whoever calls: of texts or numbers, as oidc.client's `scopes: List<string> = ["openid", "profile"]`,
// or of a union's cases with nothing in them, as jwt's verify has for algorithms.
lab_written_list_default :: proc(e: ^Expr) -> bool {
	list, ok := e.v.(List_Lit)
	t := prune(e.type)
	if !ok || len(list.items) == 0 || t == nil || t.kind != .Named || t.info != list_info || len(t.args) != 1 || !lab_result_closed(t) do return false
	element := prune(t.args[0])
	for item in list.items {
		#partial switch v in item.v {
		case String_Lit: if len(v.parts) != 0 do return false
		case Int_Lit, Bool_Lit, Char_Lit:
		case:
			unit, is_unit := item.res.(Res_Unit)
			if !lab_enum(element) && !lab_union(element) || !is_unit || unit.info != element.info || len(unit.info.variants[unit.index].fields) != 0 ||
			   len(unit.info.variants[unit.index].payload) != 0 {return false}
		}
	}
	return true
}

// A text written out whose pieces are top-level constants or numbers made of them, as jwt's tests' `iss: string = "\"${ISSUER}\""` and
// `exp: string = "${NOW + 3600}"`: the same whoever calls, as a constant is.
lab_closed_text_default :: proc(e: ^Expr) -> bool {
	text, ok := e.v.(String_Lit)
	if !ok || len(text.parts) == 0 do return false
	closed :: proc(e: ^Expr) -> bool {
		if ref, constant := e.res.(Res_Const); constant {
			t := prune(ref.binding.type)
			return ref.binding.at_start == nil && (types_equal(t, t_string) || lab_scalar_type(t))
		}
		#partial switch v in e.v {
		case Int_Lit, Bool_Lit, Char_Lit: return true
		case String_Lit: return len(v.parts) == 0
		case Binary: return (v.op == .Add || v.op == .Sub || v.op == .Mul) && types_equal(e.type, t_int) && closed(v.left) && closed(v.right)
		}
		return false
	}
	for part in text.parts do if !closed(part) do return false
	return true
}

// `never` given to a type parameter has void's key (type_key_of), so an instance made for it is the one a call giving `void` gets too, if it's
// asked for first, as webSocket's R is for a block that loops for ever beside one that returns nothing. A strict build makes it for `void`, whose
// body is right for both, as a value of the parameter's type can't be had where it's `never`. Not where the parameter is a member of a set
// the function takes or gives, as grpc's `E | Failed`: there `never` is no member, and the set is another type than with `void`.
lab_never_as_void :: proc(f: ^Fn_Info, from, concrete: []^Type) {
	in_set :: proc(t, p: ^Type, member: bool) -> bool {
		t := prune(t)
		if t == nil do return false
		if t == p do return member
		for a in t.args do if in_set(a, p, member) do return true
		for m in type_members(t) do if in_set(m, p, true) do return true
		if t.kind == .Fn {
			for q in t.params do if in_set(q, p, member) do return true
			return in_set(t.ret, p, member)
		}
		return false
	}
	// One made for its types was checked for them, `never` and all, and is shared by key as well (specialized_for).
	if f.specialization != nil do return
	next: for t, i in concrete {
		if t == nil || prune(t).kind != .Never || i >= len(from) do continue
		for q in f.params do if in_set(q.type, from[i], false) do continue next
		if in_set(f.ret, from[i], false) do continue
		concrete[i] = canon(t_void)
	}
}

lab_literal_default :: proc(l: ^Lab_Lowering, inst: ^Instance, i: int) -> ^Expr {
	arg := lab_known_default(l, inst, i)
	if arg != nil || l.early || inst == nil || !lab_default_anywhere(inst.f) do return arg
	at := i - (inst.f.has_self ? 1 : 0)
	return at < 0 || at >= len(inst.f.decl.args) ? nil : inst.f.decl.args[at].default
}

// Whether what a default of this function says is the same whoever calls: one with no type parameters can't name any, so in a strict build a
// call that leaves the argument out lowers the default where it is, as if it were written there, whatever it's made of.
lab_default_anywhere :: proc(f: ^Fn_Info) -> bool {return g.ir_only != nil && len(f.tparams) == 0 && len(f.owner_params) == 0}

lab_known_default :: proc(l: ^Lab_Lowering, inst: ^Instance, i: int) -> ^Expr {
	if inst == nil do return nil
	f := inst.f
	at := i - (f.has_self ? 1 : 0)
	if at < 0 || at >= len(f.decl.args) do return nil
	arg := f.decl.args[at].default
	if arg == nil do return nil
	if l.gen.ir_only != nil && (lab_empty_collection_default(arg) || lab_empty_atom_default(arg)) && types_equal(arg.type, inst.params[i]) do return arg
	// The scale and its one integer literal are independent of all
	// substitutions. Use the ordinary discovered call and checked multiply.
	if lab_duration(inst.params[i]) && types_equal(arg.type, inst.params[i]) {
		if call, ok := arg.res.(Res_Call); ok && lab_duration_location(call.f) &&
		   len(call.slots) == 1 && call.slots[0] != nil {
			if _, literal := call.slots[0].v.(Int_Lit); literal do return arg
		}
	}
	// fs.walk, copy and move default to a closed callback. Reuse the
	// concrete lambda discovered in this caller, as for an explicit one.
	if (l.gen.ir_only != nil || f.library == "prelude" && f.owner != nil && f.owner.name == "fs") && types_equal(arg.type, inst.params[i]) {
		if fn, ok := arg.res.(Res_Lambda); ok && len(fn.captures) == 0 do return arg
		if _, literal := arg.v.(Bool_Lit); literal do return arg // writeText's atomic flag
	}
	if list, ok := arg.v.(List_Lit); ok && len(list.items) == 0 &&
	   (types_equal(arg.type, inst.params[i]) || types_equal(subst(arg.type, inst.from, inst.to), inst.params[i])) {
		return arg
	}
	if l.gen.ir_only != nil && !l.early && lab_written_list_default(arg) && types_equal(arg.type, inst.params[i]) do return arg
	if l.gen.ir_only != nil && !l.early && lab_closed_text_default(arg) && types_equal(arg.type, inst.params[i]) do return arg
	// A top-level constant of any other type, as otel's `DEFAULT_BOUNDS` for a histogram's `bounds`: the same value whoever calls, read as the
	// constant is anywhere else.
	if ref, ok := arg.res.(Res_Const); ok && l.gen.ir_only != nil && !l.early && ref.binding.at_start == nil && types_equal(arg.type, inst.params[i]) &&
	   types_equal(ref.binding.type, inst.params[i]) {return arg}
	if lab_char_type(inst.params[i]) && types_equal(arg.type, inst.params[i]) {
		if _, literal := arg.v.(Char_Lit); literal do return arg
	}
	// A string written out, with nothing shown in it, as `bench`'s label.
	if text, ok := arg.v.(String_Lit); ok && l.gen.ir_only != nil && len(text.parts) == 0 && types_equal(arg.type, inst.params[i]) do return arg
	if unit, ok := arg.res.(Res_Unit); ok && (lab_enum(inst.params[i]) || lab_union(inst.params[i])) &&
	   unit.info == inst.params[i].info {
		if v := inst.params[i].info.variants[unit.index]; len(v.fields) == 0 && len(v.payload) == 0 do return arg
	}
	// A named scalar default is the same immutable value reached by the
	// ordinary walk, with no dependency on caller substitutions.
	if ref, ok := arg.res.(Res_Const); ok && lab_simple_type(inst.params[i]) && types_equal(ref.binding.type, inst.params[i]) do return arg
	// A float is one too, where its digits are known, and so is a record or a union laid out once.
	if lab_float_type(inst.params[i]) && types_equal(arg.type, inst.params[i]) {
		if lab_float_digits(arg) != "" do return arg
		if ref, ok := arg.res.(Res_Const); ok && ref.binding.at_start == nil && ref.binding.const_value != nil && lab_float_digits(ref.binding.const_value) != "" do return arg
	}
	if ref, ok := arg.res.(Res_Const); ok && !l.early && (ref.binding.at_start == nil || l.gen.ir_only != nil) && len(inst.params[i].args) == 0 &&
	   (lab_heap_record(inst.params[i]) || lab_union(inst.params[i])) && types_equal(ref.binding.type, inst.params[i]) {return arg}
	// And a variant holding numbers that are written out, as `.Sans(13)`.
	if made, ok := arg.res.(Res_Variant_Call); ok && !l.early && len(inst.params[i].args) == 0 && lab_union(inst.params[i]) &&
	   made.info == inst.params[i].info {
		plain := true
		for slot in made.slots {
			if slot == nil do plain = false
			else if _, whole := slot.v.(Int_Lit); !whole do plain &&= lab_float_digits(slot) != ""
		}
		if plain do return arg
	}
	// So is a constant of a type over an int, as a colour. One worked out at
	// startup is read from its static, which the ordinary walk has to reach.
	if ref, ok := arg.res.(Res_Const); ok && ref.binding.at_start == nil && lab_nominal_int(inst.params[i]) &&
	   types_equal(ref.binding.type, inst.params[i]) {return arg}
	// A closed record of defaults (e.g. Hooks {}) has no caller
	// substitutions. Restrict it to unit values with no nested calls.
	if record, ok := arg.v.(Record_Lit); ok && !record.asks && types_equal(arg.type, inst.params[i]) &&
	   lab_heap_record(inst.params[i]) && len(inst.params[i].args) == 0 {
		for field in record.fields {
			if !field.from_default || field.value == nil do return nil
			if _, unit := field.value.res.(Res_Unit); unit do continue
			#partial switch v in field.value.v {
			case Int_Lit, Bool_Lit:
			case String_Lit: if len(v.parts) != 0 do return nil
			case Unary: if _, literal := v.value.v.(Int_Lit); !literal do return nil
			case Call:
				// Closed duration or named-number defaults such as
				// `Duration.minutes(5)` are constant in every instance.
				if res, ok := field.value.res.(Res_Call); ok && lab_duration_location(res.f) &&
				   len(v.args) == 1 {
					if _, literal := v.args[0].value.v.(Int_Lit); !literal do return nil
				} else if _, conv := field.value.res.(Res_Conversion); conv &&
				          len(v.args) == 1 && v.args[0].value != nil {
					if _, literal := v.args[0].value.v.(Int_Lit); !literal do return nil
				} else do return nil
			case:
				return nil
			}
		}
		return arg
	}
	// The ordinary walk discovers default closures ahead of time. Strict
	// IR discovers them in lab_call under this callee's substitutions.
	if !l.early && lab_result_closed(inst.params[i]) {
		expected := inst.params[i]
		actual := subst(arg.type, inst.from, inst.to)
		if types_equal(actual, expected) {
			if l.gen.ir_only != nil && (lab_default_factory(arg) || lab_empty_wrapper_default(arg)) do return arg
			if _, call := arg.res.(Res_Call); call && lab_result_closed(arg.type) && arg in gf.fc.lab_calls do return arg
			if _, conv := arg.res.(Res_Conversion); conv && arg in gf.fc.lab_rules do return arg
			if res, lambda := arg.res.(Res_Lambda); lambda && len(res.captures) == 0 &&
			   lab_closure_type(expected) && len(prune(expected).params) == len(res.params) &&
			   (l.gen.ir_only != nil || arg in gf.fc.lab_lambdas) {
				return arg
			}
			if _, named := arg.res.(Res_Fn); named && lab_closure_type(expected) &&
			   (l.gen.ir_only != nil || arg in gf.fc.lab_thunks) {return arg}
		}
	}
	if lab_char_type(inst.params[i]) && types_equal(subst(arg.type, inst.from, inst.to), inst.params[i]) {
		if _, literal := arg.v.(Char_Lit); literal do return arg
	}
	// Closed nominal-number defaults such as `Plain(1)` for an opaque
	// wrapper keep their checked conversion and literal at the call site.
	if lab_number_type(inst.params[i]) && types_equal(arg.type, inst.params[i]) {
		#partial switch v in arg.v {
		case Int_Lit: return arg
		case Unary:
			if v.op == .Neg {
				if _, literal := v.value.v.(Int_Lit); literal do return arg
			}
		case Call:
			if _, conv := arg.res.(Res_Conversion); conv && !v.asks && len(v.args) == 1 && v.args[0].value != nil {
				if _, literal := v.args[0].value.v.(Int_Lit); literal do return arg
				if unary, ok := v.args[0].value.v.(Unary); ok && unary.op == .Neg {
					if _, literal := unary.value.v.(Int_Lit); literal do return arg
				}
			}
		}
	}
	if none, ok := arg.res.(Res_Unit); ok && none.info == option_info && none.index == 1 && !l.early && lab_held_option(inst.params[i]) do return arg
	if !lab_prelude_default(inst) && !lab_simple_instance(inst) && !(l.gen.ir_only != nil && lab_scope_checked(f)) do return nil
	if unit, ok := arg.res.(Res_Unit); ok && unit.info == option_info && unit.index == 1 {
		if lab_kind(inst.params[i]) == .Optional || lab_nullable(inst.params[i]) || lab_boxed_number(inst.params[i]) do return arg
		return nil
	}
	// Db.connect's default time zone is a lifted string literal. Keep
	// the checked Some, including its ownership, rather than passing None.
	if f.name == "connect" && (is_sql_pkg(f.pkg) && f.pkg.engine == "postgres" || lab_schema_constructor(f)) && lab_ref_option(inst.params[i]) &&
	   types_equal(inst.params[i].args[0], t_string) {
		if some, ok := arg.res.(Res_Variant_Call); ok && some.info == option_info && some.index == 0 && len(some.slots) == 1 && some.slots[0] != nil {
			if text, literal := some.slots[0].v.(String_Lit); literal && len(text.parts) == 0 do return arg
		}
	}
	// A scalar optional default is wrapped by the caller; the literal or
	// closed expression itself still has the payload's type.
	if expected := prune(inst.params[i]); expected.kind == .Named && expected.info == option_info && len(expected.args) == 1 {
		inner := prune(expected.args[0])
		actual := lab_body_type(l, arg)
		if types_equal(actual, inner) || types_equal(actual, expected) {
			#partial switch x in arg.v {
			case Int_Lit:
				if lab_kind(inner) == .I64 || lab_number_type(inner) do return arg
			case Bool_Lit:
				if types_equal(inner, t_bool) do return arg
			case Char_Lit:
				if lab_char_type(inner) do return arg
			case Unary:
				if x.op == .Neg {
					if _, literal := x.value.v.(Int_Lit); literal && (lab_kind(inner) == .I64 || lab_number_type(inner)) do return arg
				}
			case String_Lit:
				if len(x.parts) == 0 && types_equal(inner, t_string) do return arg
			}
		}
	}
	// A default checked under the template's parameters is still the same
	// expression for this concrete instance. Let lab_expr lower it with
	// default_types set to the caller's parameter.
	if types_equal(subst(arg.type, inst.from, inst.to), inst.params[i]) {
		#partial switch res in arg.res {
		case Res_Conversion: return arg
		case Res_Variant_Call:
			if res.info == option_info && res.index == 0 && len(res.slots) == 1 && res.slots[0] != nil &&
			   (lab_option_type(inst.params[i]) || lab_ref_option(inst.params[i])) {
				return arg
			}
		}
	}
	if res, ok := arg.res.(Res_Call); ok && res.f.pkg == c.prelude && res.f.owner == nil &&
	   res.f.name == "callerName" && res.f.decl.body == nil && len(res.slots) == 0 &&
	   types_equal(inst.params[i], t_string) {
		return arg
	}
	// A default body of "" still passes through the ordinary set converter.
	concrete := prune(subst(f.params[at].type, inst.from, inst.to))
	if !lab_simple_type(concrete) && !lab_float_word(concrete) && !lab_char_type(concrete) && !lab_number_type(concrete) && !lab_reply_set(inst.params[i]) {
		return nil
	}
	kind := lab_kind(arg.type)
	float := lab_float_type(prune(inst.params[i])) || lab_float_word(concrete)
	if lab_char_type(concrete) {
		if _, literal := arg.v.(Char_Lit); literal do return arg
	}
	if kind == .I64 && !float {
		if n, computed := lab_default_int_expr(arg); computed && n >= 0 {
			lit := new(Expr)
			lit.pos, lit.end = arg.pos, arg.end
			lit.v = Int_Lit{text = aprintf("%d", n)}
			lit.type = concrete
			return lit
		}
	}
	#partial switch v in arg.v {
	case Int_Lit: if kind == .I64 || float do return arg
	case Unary:
		if v.op == .Neg && (kind == .I64 || float) {
			if _, literal := v.value.v.(Int_Lit); literal do return arg
		}
	case Float_Lit: if float do return arg
	case Bool_Lit: if kind == .Bool do return arg
	case String_Lit: if kind == .Str && len(v.parts) == 0 do return arg
	}
	return nil
}
