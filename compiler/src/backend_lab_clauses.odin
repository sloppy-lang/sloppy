package sloppy

// Each clause can read the preceding bindings. A miss owns this subject
// and all prior bindings, but never the payload about to be extracted.
lab_clause_test :: proc(l: ^Lab_Lowering, base, test: int, positive: bool) {
	if len(l.temps) == 0 && len(l.owned) == base {
		lab_add(l, {op = positive ? "unless" : "when", a = test, target = -1})
		return
	}
	pass := lab_add(l, {op = positive ? "when" : "unless", a = test})
	lab_release(l, l.temps[:])
	lab_release(l, l.owned[base:])
	lab_add(l, {op = "jump", target = -1})
	l.fn.code[pass].target = len(l.fn.code)
}

lab_clause :: proc(l: ^Lab_Lowering, clause: If_Clause, base: int) -> bool {
	if l.early do return false
	e := clause.value
	t := lab_body_type(l, e)
	if clause.pattern == nil {
		test, ok := lab_expr(l, e)
		if !ok || l.fn.code[test].kind != "bool" do return false
		lab_clause_test(l, base, test, true)
		lab_end_expr(l)
		return true
	}
	id, tag, ok := lab_pattern_subject(l, e, t)
	if !ok || !lab_pattern(l, t, id, clause.pattern, base, false, tag) do return false
	lab_end_expr(l)
	return true
}
