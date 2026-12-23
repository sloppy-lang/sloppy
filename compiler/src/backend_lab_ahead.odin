package sloppy

// What a pass does for a function before lowering it, when it's taken from the worklist: what lowering it asks of the checker's
// tree that has to be worked out and written into the tree first. Lowering then only reads the tree, so functions can be lowered side by
// side, two instances of one generic function from one tree. The state check (SLOPPY_LAB_STATE_CHECK=1) fails on a write it finds while
// a function is lowered: see `lab_tree_write`.
//
// That's the function's own analysis (`analyze_fn`: last uses, `Expr.moves`, and what can't be moved, `Binding.no_move`), and the
// borrows of each function its body calls (`param_borrowed`), worked out once for each function and kept in its `Fn_Info`. Analysis asks
// for most of those, but not for what a lambda's body calls, which is analyzed on its own, or for a call that passes nothing.
//
// They're asked in the order the body is written, as lowering asks them: a function on a cycle of calls is worked out as owned by the
// first of the cycle to be asked, so the order can decide what's lent.
lab_ir_analyze_ahead :: proc(f: ^Fn_Info) {
	analyze_fn(f)
	// What the walk asks is the same for each instance of a generic function, as it reads only the body's tree and nothing of the
	// instance's, and is kept once it's been asked: the first instance taken asks it for all of them.
	if f.ahead || f.decl == nil || f.decl.body == nil do return
	f.ahead = true
	visit := Tree_Visit{expr = proc(v: ^Tree_Visit, e: ^Expr) {
		e := e
		// What's only a value shown, as `"${x}"`, is a call of its type's `toString`, which lowering's walk for what's read asks too.
		if text, is_text := e.v.(String_Lit); is_text && len(text.parts) == 1 {
			call, shown := shown_by_call(e, text)
			if !shown do return
			e = call
		}
		res, is_call := e.res.(Res_Call)
		if !is_call || res.f == nil || res.f.decl == nil do return
		_ = param_borrowed(res.f, 0)
	}}
	tree_visit_block(&visit, f.decl.body)
}

// Every statement and expression of a body, a lambda's included, in the order they're written. A call is visited by what it was resolved
// to: its receiver and the arguments in its parameters' places (`slots`), which hold what was written and the defaults filled in.
Tree_Visit :: struct {
	expr: proc(v: ^Tree_Visit, e: ^Expr),
	stmt: proc(v: ^Tree_Visit, s: ^Stmt),
	data: rawptr,
	lambdas: int, // how many lambdas what's visited is in
	skip: bool, // which `expr` sets, to not go into the one it was given
}

tree_visit_block :: proc(v: ^Tree_Visit, b: ^Block) {
	if b == nil do return
	for s in b.stmts do tree_visit_stmt(v, s)
}

tree_visit_stmt :: proc(v: ^Tree_Visit, s: ^Stmt) {
	if s == nil do return
	if v.stmt != nil do v.stmt(v, s)
	switch x in s.v {
	case Let_Stmt:
		tree_visit_expr(v, x.value)
		tree_visit_block(v, x.otherwise)
	case Assign_Stmt:
		tree_visit_expr(v, x.target)
		tree_visit_expr(v, x.value)
	case Expr_Stmt:
		tree_visit_expr(v, x.expr)
	case Return_Stmt:
		tree_visit_expr(v, x.value)
	case Jump_Stmt:
	case While_Stmt:
		tree_visit_expr(v, x.cond)
		tree_visit_block(v, x.body)
	case For_Stmt:
		tree_visit_expr(v, x.iterable)
		tree_visit_block(v, x.body)
	case Defer_Stmt:
		tree_visit_expr(v, x.expr)
	case Assert_Stmt:
		tree_visit_expr(v, x.cond)
	case Scope_Stmt:
		tree_visit_block(v, x.body)
	}
}

tree_visit_expr :: proc(v: ^Tree_Visit, e: ^Expr) {
	if e == nil do return
	if v.expr != nil {
		v.skip = false
		v.expr(v, e)
		if v.skip do return
	}
	switch x in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Path_Expr, Into_Expr, Ident, Match_Type:
	case String_Lit:
		for part in x.parts do tree_visit_expr(v, part)
	case List_Lit:
		for item in x.items do tree_visit_expr(v, item)
	case Field_Expr:
		tree_visit_expr(v, x.base)
	case Call:
		#partial switch res in e.res {
		case Res_Call:
			tree_visit_expr(v, res.receiver)
			for slot in res.slots do tree_visit_expr(v, slot)
		case Res_Variant_Call:
			for slot in res.slots do tree_visit_expr(v, slot)
		case Res_Value_Call:
			tree_visit_expr(v, x.callee)
			for slot in res.slots do tree_visit_expr(v, slot)
		case:
			tree_visit_expr(v, x.callee)
			for arg in x.args do tree_visit_expr(v, arg.value)
		}
	case Record_Lit:
		for field in x.fields do tree_visit_expr(v, field.value)
	case With_Expr:
		tree_visit_expr(v, x.base)
		for field in x.fields do tree_visit_expr(v, field.value)
	case Lambda:
		v.lambdas += 1
		tree_visit_expr(v, x.body)
		v.lambdas -= 1
	case Binary:
		tree_visit_expr(v, x.left)
		tree_visit_expr(v, x.right)
	case Unary:
		tree_visit_expr(v, x.value)
	case Try_Expr:
		tree_visit_expr(v, x.value)
	case If_Expr:
		for clause in if_clauses(x) do tree_visit_expr(v, clause.value)
		tree_visit_expr(v, x.cond)
		tree_visit_block(v, x.then)
		tree_visit_expr(v, x.otherwise)
	case Match_Expr:
		tree_visit_expr(v, x.subject)
		for arm in x.arms {
			tree_visit_expr(v, arm.guard)
			tree_visit_expr(v, arm.body)
		}
	case Is_Expr:
		tree_visit_expr(v, x.value)
	case Block_Expr:
		tree_visit_block(v, x.block)
	case Range_Expr:
		tree_visit_expr(v, x.from)
		tree_visit_expr(v, x.to)
	case Index_Expr:
		tree_visit_expr(v, x.base)
		tree_visit_expr(v, x.index)
	}
}
