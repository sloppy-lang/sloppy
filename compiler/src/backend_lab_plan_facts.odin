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
