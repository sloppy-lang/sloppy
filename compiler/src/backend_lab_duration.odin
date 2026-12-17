package sloppy

import "core:strings"

// Duration is a signed count of nanoseconds, including min(int). Keep it
// out of lab_kind's plain integers: e.g. interpolation needs its toString.
lab_duration :: proc(t: ^Type) -> bool {
	t := prune(t)
	return t != nil && is_one_value(t) && t.info.is_prelude && t.info.name == "Duration" &&
	       len(t.args) == 0 && t.info.type_decl != nil && t.info.type_decl.rule == nil && types_equal(t.info.base, t_int)
}

// Both C and IR callers set sl_where after evaluating the argument.
lab_duration_location :: proc(f: ^Fn_Info) -> bool {
	if f.library != "prelude" || f.has_self || f.owner == nil || !f.owner.is_prelude || f.owner.name != "Duration" do return false
	switch f.name {
	case "millis", "seconds", "minutes", "hours": return true
	}
	return false
}

// Only admit `return Duration(n * literal)`. No intervening call can
// overwrite sl_where or park the task before the checked multiply.
lab_duration_scale :: proc(inst: ^Instance) -> bool {
	f := inst.f
	if !lab_duration_location(f) || !lab_duration(inst.ret) || len(inst.params) != 1 ||
	   !types_equal(inst.params[0], t_int) || len(f.decl.body.stmts) != 1 {
		return false
	}
	ret, ok := f.decl.body.stmts[0].v.(Return_Stmt)
	if !ok || ret.value == nil do return false
	call, made := ret.value.v.(Call)
	conv, converted := ret.value.res.(Res_Conversion)
	if !made || !converted || conv.info != f.owner || len(call.args) != 1 do return false
	product, mul := call.args[0].value.v.(Binary)
	if !mul || product.op != .Mul do return false
	n, local := product.left.res.(Res_Local)
	_, literal := product.right.v.(Int_Lit)
	return local && n.binding == f.bindings[0] && literal
}

lab_duration_bridge :: proc(out: ^strings.Builder, name: string) -> bool {
	switch name {
	case "fn_duration_scale":
		strings.write_string(out, "return SL_MUL(int64_t, sl_a0, sl_a1, sl_where); }\n")
	case: return false
	}
	return true
}

lab_duration_expr :: proc(l: ^Lab_Lowering, e: ^Expr) -> (result: int, success: bool) {
	#partial switch v in e.v {
	case Binary:
		if v.op != .Coalesce do return 0, false
		return lab_coalesce(l, v)
	case If_Expr: return lab_if_value(l, e, v, "i64")
	case Match_Expr: return lab_match_value(l, v, "i64")
	}
	return 0, false
}
