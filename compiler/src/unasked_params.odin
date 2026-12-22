package sloppy

// Parameters that a function is never given anything for but their default, which it folds in: which they are, and what each call gives.

// Which of the bindings a walk is given something asks about: what decides an `if`, a `while`, a `match` or its guard, a `let ... else`,
// `??`, `?.`, `?`, `is` or the list a `for` goes over, at any depth, as in `if checks.isEmpty()` or `for check in checks`. A closure's own
// body is its own walk, as what it asks is decided where it runs.
Asks_Walk :: struct {
	of:    []^Binding,
	asked: u64,
	folds: u64, // those a `let ... else` or an `if let` is on, outside a closure
	sets:  u64, // those an assignment gives another value, outside a closure
	handed: [dynamic]Handed_On, // and each place one is given as it is to a function a call names
}

// Which of the walk's bindings `e` is, by its place, or -1.
@(private = "file")
walked_param :: proc(w: ^Asks_Walk, e: ^Expr) -> int {
	if e == nil do return -1
	if _, is_name := e.v.(Ident); !is_name do return -1
	local, is_local := e.res.(Res_Local)
	if !is_local do return -1
	for b, i in w.of do if b == local.binding && i < 64 do return i
	return -1
}

asks_block :: proc(w: ^Asks_Walk, b: ^Block) {
	if b == nil do return
	for s in b.stmts do asks_stmt(w, s)
}

@(private = "file")
asks_stmt :: proc(w: ^Asks_Walk, s: ^Stmt) {
	if s == nil do return
	switch v in s.v {
	case Let_Stmt:
		if at := walked_param(w, v.value); at >= 0 && v.otherwise != nil do w.folds |= 1 << uint(at)
		asks_expr(w, v.value, v.otherwise != nil)
		asks_block(w, v.otherwise)
	case Assign_Stmt:
		if at := walked_param(w, v.target); at >= 0 do w.sets |= 1 << uint(at)
		asks_expr(w, v.target, false)
		asks_expr(w, v.value, false)
	case Expr_Stmt:
		asks_expr(w, v.expr, false)
	case Return_Stmt:
		asks_expr(w, v.value, false)
	case Jump_Stmt:
	case While_Stmt:
		asks_expr(w, v.cond, true)
		asks_block(w, v.body)
	case For_Stmt:
		asks_expr(w, v.iterable, true)
		asks_block(w, v.body)
	case Defer_Stmt:
		asks_expr(w, v.expr, false)
	case Assert_Stmt:
		asks_expr(w, v.cond, false)
	case Scope_Stmt:
		asks_block(w, v.body)
	}
}

asks_expr :: proc(w: ^Asks_Walk, e: ^Expr, asking: bool) {
	if e == nil do return
	#partial switch v in e.v {
	case Ident:
		if !asking do return
		if res, is_local := e.res.(Res_Local); is_local {
			for b, i in w.of do if b == res.binding && i < 64 do w.asked |= 1 << uint(i)
		}
	case String_Lit:
		for part in v.parts do asks_expr(w, part, asking)
	case List_Lit:
		for item in v.items do asks_expr(w, item, asking)
	case Field_Expr:
		asks_expr(w, v.base, asking || field_optional(v))
	case Call:
		if res, is_call := e.res.(Res_Call); is_call && res.f != nil {
			for slot, j in res.slots do if at := walked_param(w, slot); at >= 0 do append(&w.handed, Handed_On{at, res.f, j})
		}
		asks_expr(w, v.callee, asking)
		for arg in v.args do asks_expr(w, arg.value, asking)
		asks_expr(w, call_trailing(v), asking)
	case Record_Lit:
		for field in v.fields do asks_expr(w, field.value, asking)
	case With_Expr:
		asks_expr(w, v.base, asking)
		for field in v.fields do asks_expr(w, field.value, asking)
	case Into_Expr:
		asks_expr(w, v.base, asking)
		asks_expr(w, v.literal, asking)
	case Binary:
		asks_expr(w, v.left, asking || v.op == .Coalesce)
		asks_expr(w, v.right, asking)
	case Unary:
		asks_expr(w, v.value, asking)
	case Try_Expr:
		asks_expr(w, v.value, true)
	case If_Expr:
		if at := walked_param(w, v.cond); at >= 0 && v.let_name != "" do w.folds |= 1 << uint(at)
		asks_expr(w, v.cond, true)
		for clause in if_clauses(v) do asks_expr(w, clause.value, true)
		asks_block(w, v.then)
		asks_expr(w, v.otherwise, asking)
	case Match_Expr:
		asks_expr(w, v.subject, true)
		for arm in v.arms {
			asks_expr(w, arm.guard, true)
			asks_expr(w, arm.body, asking)
		}
	case Match_Type:
		for arm in v.arms do asks_expr(w, arm.body, asking)
	case Is_Expr:
		asks_expr(w, v.value, true)
	case Block_Expr:
		asks_block(w, v.block)
	case Range_Expr:
		asks_expr(w, v.from, asking)
		asks_expr(w, v.to, asking)
	case Index_Expr:
		asks_expr(w, v.base, asking || v.optional)
		asks_expr(w, v.index, asking)
	case Path_Expr:
		for step in v.steps do asks_expr(w, step.index, asking)
	}
}
