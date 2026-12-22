package sloppy

// What the strict lowering asks of a function or a type before it plans a body: whether it's ordinary enough to lower as written, and what the
// body returns, updates and tries.

lab_ordinary_fn :: proc(f: ^Fn_Info) -> bool {
	return f.library == "" && f.owner == nil && !f.has_self && lab_ordinary_body(f)
}

// Early discovery needs a monomorphic function with no parameter folding.
// Its checked signature already says exactly what finish_call will ask for.
lab_plain_fn :: proc(f: ^Fn_Info) -> bool {
	if len(f.tparams) != 0 || !lab_ordinary_fn(f) do return false
	for arg in f.decl.args do if arg.default != nil do return false
	return true
}

lab_plan_ret :: proc() -> ^Type {return gf.fc.ret}

lab_plan_update :: proc(t: ^Type) -> bool {
	return lab_heap_record(t) && !t.info.is_prelude && !t.info.is_mutable && len(t.args) == 0 &&
	       c_struct_of(t) == nil && rule_of(t.info) == nil
}

lab_plan_try :: proc(t: ^Type) -> bool {
	ret := gf.fc.ret
	return t.info == result_info && ret.info == result_info && types_equal(t.args[1], ret.args[1])
}

lab_plan_field_target :: proc(v: Assign_Stmt, field: Field_Expr) -> ^Type {
	if field_optional(field) || replaces_receiver(v) do return nil
	base := canon(mono(field.base.type))
	if base.kind != .Named || base.info.kind != .Record do return nil
	f, found := find_field(base, field.name)
	return found ? mono(f.type) : nil
}

lab_plan_type :: proc(t: ^Type) -> ^Type {return mono(t)}

lab_plan_same :: proc(t, want: ^Type) -> bool {
	// A variant already has the layout of its parent union.
	return types_equal(t, want) || t.kind == .Variant && parent_of(t) == want
}

// Restrict the plan to calls for which gen_fn_call goes straight to
// finish_call, and finish_call uses the checked function and all its slots.
lab_plan_named :: proc(res: Res_Call, caller_site := false) -> bool {
	f := res.f
	if f == nil || f.decl == nil || f.decl.is_extern || f.decl.reads_types || f.default_of != nil ||
	   f.has_self != (res.receiver != nil) || g.ir_only == nil && (f.taken != nil || res.asks != 0) || len(res.slots) != len(f.params) ||
	   f.owner != nil && f.owner.kind == .Interface || goes_to_another_core(f, res.slots) ||
	   builtin_panics(f) && !(caller_site && about_caller(f)) || zstd_level_param(f) >= 0 && g.ir_only == nil || len(res.from) != len(res.to) {
		return false
	}
	if f.library == "prelude" || f.pkg == c.prelude || f.owner != nil && f.owner.is_prelude {
		if f.owner == nil {
			// Ordinary checked prelude functions use finish_call too. Keep
			// test hooks and compiler intrinsics on their own paths.
			if f.name == "any" || f.name == "snapshot" do return false
			if f.decl.body == nil && f.name != "print" && f.name != "yield" do return false
		} else if !(g.ir_only != nil && f.library == "json" && f.owner.name == "Value") &&
		          !is_list(f.owner) && f.owner != option_info && f.owner != result_info &&
		          f.owner.kind != .Prim {return false}
	}
	if f.decl.body == nil && f.library != "prelude" do return false
	for arg, i in f.decl.args {
		if arg.default == nil do continue
		if g.ir_only == nil || i >= len(res.slots) do return false
		if res.slots[i] != nil || lab_default_anywhere(f) do continue
		// lab_literal_default checks the concrete type in the caller.
		if _, unit := arg.default.res.(Res_Unit); unit do continue
		// The checker also inserts Some for an implicitly lifted literal.
		// lab_literal_default checks the payload against the concrete type.
		if variant, made := arg.default.res.(Res_Variant_Call); made {
			if variant.info != option_info do continue
			if len(variant.slots) != 1 || variant.slots[0] == nil do return false
			#partial switch payload in variant.slots[0].v {
			case Int_Lit, Bool_Lit, Char_Lit, Float_Lit: continue
			case String_Lit: if len(payload.parts) == 0 do continue
			}
			return false
		}
		if fn, ok := arg.default.res.(Res_Lambda); ok && len(fn.captures) == 0 do continue
		if _, named := arg.default.res.(Res_Fn); named do continue
		if ref, ok := arg.default.res.(Res_Const); ok && lab_result_closed(ref.binding.type) do continue
		if call, ok := arg.default.res.(Res_Call); ok &&
		   (lab_duration_location(call.f) || call.f.pkg == c.prelude && call.f.owner == nil && call.f.name == "callerName") {continue}
		if lab_default_factory(arg.default) || lab_empty_wrapper_default(arg.default) do continue
		if lab_literal_conversion(arg.default) || lab_empty_collection_default(arg.default) || lab_empty_atom_default(arg.default) do continue
		#partial switch v in arg.default.v {
		case Record_Lit:
			// lab_literal_default checks each field under the actual
			// parameter type, including any nested duration defaults.
			if v.asks || !lab_result_closed(arg.default.type) do return false
		case Binary:
			// Fixed, non-overflowing size defaults such as 1 << 30.
			if v.op != .Shl do return false
			if _, left := v.left.v.(Int_Lit); !left do return false
			if _, right := v.right.v.(Int_Lit); !right do return false
			n, ok := lab_default_int_expr(arg.default)
			base, _ := lab_default_int_expr(v.left)
			shift, _ := lab_default_int_expr(v.right)
			if !ok || n < 0 || n >> uint(shift) != base do return false
		case List_Lit: if len(v.items) != 0 && !lab_written_list_default(arg.default) do return false
		case Int_Lit, Bool_Lit, Char_Lit, Float_Lit:
		case String_Lit: if len(v.parts) != 0 && !lab_closed_text_default(arg.default) do return false
		case Unary:
			if v.op != .Neg do return false
			if _, real := v.value.v.(Float_Lit); real do continue
			if _, literal := v.value.v.(Int_Lit); !literal do return false
		case: return false
		}
	}
	return true
}
