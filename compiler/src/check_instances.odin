package sloppy

import "core:fmt"
import "core:strings"

/*
What's only wrong once a generic function, or an interface's default, is made for its types. The checker takes a `T` to be what its bounds
say, so a `T` that turns out to be something that can change, or that isn't an object, passes there, and is caught here, where it's known.

Whatever walks the program's instances calls `check_instance` as it comes to each one, before lowering it: the C generator's walk, and the
strict lowering's, which is also `lower_to_check`'s. So each says the same, in the same place, whichever backend it is. What's said points
at the call that made the instance, as `users_place_of` and `default_taker_of` find it from the instance itself.

An instance with no types of its own is what the checker checked already, so there's nothing to find.
*/
check_instance :: proc(inst: ^Instance) {
	f := inst.f
	if f == nil || f.decl == nil || f.decl.body == nil || f.pkg == nil do return
	if len(inst.from) == 0 && len(inst.to) == 0 do return
	w := Instance_Walk{inst = inst, file = f.pkg.file}
	instance_boxes(&w)
	instance_block(&w, f.decl.body)
}

// The instance being checked, the file it's written in, and the expression in it being looked at.
@(private = "file")
Instance_Walk :: struct {
	inst: ^Instance,
	file: ^Source_File,
	at:   ^Expr,
}

// A type in the instance being checked, as it's made: its type parameters replaced by what they are.
@(private = "file")
made_type :: proc(w: ^Instance_Walk, t: ^Type) -> ^Type {
	return canon(subst(t, w.inst.from, w.inst.to))
}

@(private = "file")
instance_block :: proc(w: ^Instance_Walk, b: ^Block) {
	if b == nil do return
	for s in b.stmts do instance_stmt(w, s)
}

@(private = "file")
instance_stmt :: proc(w: ^Instance_Walk, s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		instance_expr(w, v.value)
		instance_block(w, v.otherwise)
	case Assign_Stmt:
		instance_expr(w, v.target)
		instance_expr(w, v.value)
	case Expr_Stmt:
		instance_expr(w, v.expr)
	case Return_Stmt:
		instance_expr(w, v.value)
	case Jump_Stmt:
	case While_Stmt:
		instance_expr(w, v.cond)
		instance_block(w, v.body)
	case For_Stmt:
		instance_expr(w, v.iterable)
		instance_block(w, v.body)
	case Defer_Stmt:
		instance_expr(w, v.expr)
	case Assert_Stmt:
		instance_expr(w, v.cond)
	case Scope_Stmt:
		instance_block(w, v.body)
	}
}

@(private = "file")
instance_expr :: proc(w: ^Instance_Walk, e: ^Expr) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Ident:
	case String_Lit:
		for part in v.parts do instance_expr(w, part)
	case List_Lit:
		for item in v.items do instance_expr(w, item)
	case Field_Expr:
		instance_expr(w, v.base)
	case Call:
		instance_expr(w, v.callee)
		for arg in v.args do instance_expr(w, arg.value)
		instance_expr(w, call_trailing(v))
		if res, ok := e.res.(Res_Call); ok {
			w.at = e
			instance_call(w, e, res)
		}
	case Record_Lit:
		for field in v.fields do if !field.from_default do instance_expr(w, field.value)
	case With_Expr:
		instance_expr(w, v.base)
		for field in v.fields do instance_expr(w, field.value)
	case Into_Expr:
		instance_expr(w, v.base)
		instance_expr(w, v.literal)
	case Lambda:
		if res, ok := e.res.(Res_Lambda); ok {
			w.at = e
			instance_lambda(w, e, res)
		}
		instance_expr(w, v.body)
	case Binary:
		instance_expr(w, v.left)
		instance_expr(w, v.right)
	case Unary:
		instance_expr(w, v.value)
	case Try_Expr:
		instance_expr(w, v.value)
	case If_Expr:
		for clause in if_clauses(v) do instance_expr(w, clause.value)
		instance_expr(w, v.cond)
		instance_block(w, v.then)
		instance_expr(w, v.otherwise)
	case Match_Expr:
		instance_expr(w, v.subject)
		for arm in v.arms {
			instance_expr(w, arm.guard)
			instance_expr(w, arm.body)
		}
	case Match_Type:
		for arm in v.arms {
			instance_expr(w, arm.guard)
			instance_expr(w, arm.body)
		}
	case Is_Expr:
		instance_expr(w, v.value)
	case Block_Expr:
		instance_block(w, v.block)
	case Range_Expr:
		instance_expr(w, v.from)
		instance_expr(w, v.to)
	case Index_Expr:
		instance_expr(w, v.base)
		instance_expr(w, v.index)
	case Path_Expr:
		for s in v.steps do instance_expr(w, s.index)
	}
}

// A closure passed where a plain `fn` is expected can only capture what can't change. A `T` looks as if it can't to the checker.
@(private = "file")
instance_lambda :: proc(w: ^Instance_Walk, e: ^Expr, res: Res_Lambda) {
	if !prune(e.type).went_plain do return
	for b in res.captures {
		captured := made_type(w, b.type)
		if is_shareable(captured) do continue
		at, ok := captured_place(e, b.name)
		if !ok do at = {e.pos, e.end}
		report_crossing_here(w, {at.pos, at.end, fmt.tprintf("this closure captures `%s`, which here is `%s` and can change, so it can't be used where a plain `fn` is expected", b.name, type_name(captured)), "", ok ? e : nil})
	}
}

// What a call is given that the checker checked for what it's bound to, checked again for what it is here.
@(private = "file")
instance_call :: proc(w: ^Instance_Walk, e: ^Expr, res: Res_Call) {
	f := res.f
	if f == nil do return
	to := make([]^Type, len(res.to), context.temp_allocator)
	for t, i in res.to do to[i] = made_type(w, t)
	widen_handed(to, res.asks)
	// `fn nest<T>(x: T) { nest([x]) }` asks for itself with a bigger type each time, and a function is made once for each type it's given. Said
	// at the call, which the walk that makes the instance may not know.
	grew: ^Type
	for t in to do if too_big(t) do grew = t
	if grew != nil && grown_to_say() do report_grown_call(w.file, e.pos, e.end, f.name, grew)
	if goes_to_another_core(f, res.slots) {
		for problem in crossing_problems(e, to, f.name, w.inst.from, w.inst.to) do report_crossing_here(w, problem)
	}
	if f.owner == nil {
		// What a pool holds is one engine's `Db` or the other's, as only those start with what `sloppy_db.h` asks of a connection.
		if f.name == "$as" && f.decl.body == nil && len(to) == 2 do instance_pool_as(w, to)
		return
	}
	if !f.owner.is_prelude do return
	owner := f.owner.name
	if owner == "Channel" && f.name == "bounded" || owner == "SharedMap" && f.name == "empty" || owner == "Atom" && (f.name == "new" || f.name == "leaf") {
		for t in to {
			if !holds_connection(t) do continue
			text, help := connection_problem(owner, t)
			report(w.file, e.pos, e.end, text, help)
			break
		}
	}
	switch {
	case owner == "Channel" && f.name == "bounded":
		for t in to {
			if !is_shareable(t) do report_crossing_here(w, {e.pos, e.end, fmt.tprintf("a `Channel` can't carry `%s`, because it can change", type_name(t)), "Send a copy that can't change, such as `.freeze()` of a mutable collection. Messages cross between tasks.", nil})
		}
	case owner == "SharedMap" && f.name == "empty":
		for t in to {
			if !is_shareable(t) do report_crossing_here(w, {e.pos, e.end, fmt.tprintf("a `SharedMap` can't hold `%s`, because it can change", type_name(t)), "Hold the immutable kind, as `Map` for `MutMap`, or `.freeze()` it. Its keys and values are shared, so they can't change.", nil})
		}
	case owner == "Atom" && (f.name == "new" || f.name == "leaf"):
		for t in to {
			if !is_shareable(t) do report_crossing_here(w, {e.pos, e.end, fmt.tprintf("an `Atom` can't hold `%s`, because it can change", type_name(t)), "Hold the immutable kind, as `Map` for `MutMap`, or `.freeze()` it. What it holds is shared and replaced whole, so it can't change.", nil})
		}
	case owner == "TaskLocal" && (f.name == "holding" || f.name == "enter"):
		// And a `TaskLocal` is inherited by every task spawned inside it.
		if len(to) > 0 && !is_shareable(to[0]) {
			report_crossing_here(w, {e.pos, e.end, fmt.tprintf("a `TaskLocal` can't hold `%s`, because it can change, and the tasks spawned inside would share it", type_name(to[0])), "Hold something immutable.", nil})
		}
	case owner == "Weak" && f.name == "new":
		if len(to) > 0 && !is_object(to[0]) do say_made_wrong(w, fmt.tprintf("a `Weak` can only refer to an object, and `%s` isn't one", type_name(to[0])))
	}
}

@(private = "file")
instance_pool_as :: proc(w: ^Instance_Walk, to: []^Type) {
	named :: proc(t: ^Type) -> ^Named_Info {
		t := canon(t)
		return t.kind == .Named ? t.info : nil
	}
	into := named(to[1])
	if into == nil || into.name != "$DbAny" || !is_sql_pkg(into.pkg) do return
	from := named(to[0])
	if from == nil || !(from.name == "$DbAny" || from.name == "Db" && is_sql_pkg(from.pkg)) {
		say_made_wrong(w, fmt.tprintf("a `Pool` is for a database's connections, and its `open` makes a `%s`", type_name(to[0])))
	}
}

// What's wrong in what's being made, said in the program's own code nearest to it: here, if this is the program's, or the call that asked
// for it. It also points at where a type took the default it's in.
@(private = "file")
say_made_wrong :: proc(w: ^Instance_Walk, message: string) {
	file, pos, end := users_place_of(w.file, w.at, w.inst)
	d := report(file, pos, end, message)
	if taker := default_taker_of(w.inst); taker.label != "" do relate_taker(d, file, taker)
}

// What's found only once a generic function is made for a type is said with the call that made it, as that call is what chose the type,
// and what the program can change. Inside the prelude or a library, it's said at that call instead, as their code isn't the program's.
@(private = "file")
report_crossing_here :: proc(w: ^Instance_Walk, problem: Crossing_Problem) {
	problem := problem
	file := w.file
	if !is_users(file) {
		file, problem.pos, problem.end = users_place_of(w.file, w.at, w.inst)
		// The prelude's own closures that capture a `T` are how `Atom.new` and the like look at what they're given, which has been said in
		// the program's words when anything has.
		if problem.closure != nil && program_has_errors(file) do return
		problem.closure = nil
		if problem.help == "" do problem.help = "The call that made this instance chose that type. Pass something there that can't change."
	}
	if problem.help == "" do problem.help = "The call that made this instance chose that type. Pass something there that can't change, or have this function take or give a `mutable fn`."
	// One capture is one mistake, whichever check came to it first, and both wordings name the type.
	CAPTURES :: "this closure captures "
	for d in file.diagnostics {
		if d.pos.offset != problem.pos.offset || d.end != problem.end do continue
		if d.message == problem.text do return
		// `this closure captures `v`, which is `T`...`: the name and the type are the second and fourth pieces between backquotes.
		said, saying := strings.split(d.message, "`", context.temp_allocator), strings.split(problem.text, "`", context.temp_allocator)
		if strings.has_prefix(d.message, CAPTURES) && strings.has_prefix(problem.text, CAPTURES) && len(said) > 3 && len(saying) > 3 && said[1] == saying[1] && said[3] == saying[3] do return
	}
	before := len(file.diagnostics)
	report_crossing(file, problem)
	if len(file.diagnostics) == before do return
	d := &file.diagnostics[len(file.diagnostics) - 1]
	for by := w.inst; by != nil; by = by.asked_by {
		if !is_users(by.asked_in) || by.asked_end <= 0 do continue
		if by.asked_in != file || by.asked_at.offset != problem.pos.offset {
			relate(d, by.asked_at, by.asked_end, fmt.tprintf("`%s` is made for this call", instance_label(by.f, by.to)), by.asked_in)
		}
		break
	}
}

// A value made an interface's: one interface's can't be another's, which is said here when both are known, and for each instance when either
// is still a type parameter, as is what can change made a plain interface's.
note_interface_value :: proc(at: ^Expr, got, want: ^Type) {
	to := prune(want)
	if to == nil || to.kind != .Named || to.info.kind != .Interface do return
	from := prune(got)
	if from == nil do return
	if holds_type_param(from) || holds_type_param(to) {
		if c.in_fn != nil do append(&c.in_fn.boxes, Box_Use{at, got, want, c.file})
		return
	}
	if from.kind != .Named || from.info.kind != .Interface || from.info == to.info do return
	// A template made for its types is checked as it's made, and the rest once everything is, if nothing else is wrong: what the checker
	// says first is what to fix first, and a value that's checked to see whether it fits isn't always made one.
	if c.generating do say_interface_to_interface(c.file, at.pos, at.end, from, to)
	else do append(&c.interface_values, Box_Use{at, from, to, c.file})
}

// What `note_interface_value` kept to say, once the whole program is checked with nothing else wrong.
say_interface_values :: proc(file: ^Source_File) {
	defer clear(&c.interface_values)
	if program_has_errors(file) do return
	for v in c.interface_values do say_interface_to_interface(v.file, v.at.pos, v.at.end, v.from, v.to)
}

// Whether a type still has a type parameter in it.
@(private = "file")
holds_type_param :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	if t.kind == .Param do return true
	for arg in t.args do if holds_type_param(arg) do return true
	for param in t.params do if holds_type_param(param) do return true
	for member in type_members(t) do if holds_type_param(member) do return true
	return t.ret != nil && holds_type_param(t.ret)
}

// One interface's value where another's goes: a `T: Shown` can be a `Measured` and call its `label`, but making a `Shown` of it needs the methods of
// what it holds, which is only known when the program runs. Said once for each two.
@(private = "file")
say_interface_to_interface :: proc(file: ^Source_File, pos: Pos, end: int, from, to: ^Type) {
	text := fmt.tprintf("a `%s` can't become a `%s` here: it's a value of the interface `%s`, and what it holds is only known when the program runs", type_name(from), type_name(to), from.info.name)
	for d in file.diagnostics do if d.message == text do return
	report(file, pos, end, text, "Pass what it was made from, which has the methods themselves.")
}

// What's made an interface's value in this instance. A `T` looks shareable to the checker, which doesn't know what it will be, so a generic
// function can make what can change into a plain interface's value. Here it's known, however many generic calls it came through. Each is said once
// for each two types.
@(private = "file")
instance_boxes :: proc(w: ^Instance_Walk) {
	for box in w.inst.f.boxes {
		from, to := made_type(w, box.from), made_type(w, box.to)
		if to.kind != .Named || to.info.kind != .Interface do continue
		file, pos, end := users_place_of(w.file, box.at, w.inst)
		if from.kind == .Named && from.info.kind == .Interface {
			if from.info != to.info do say_interface_to_interface(file, pos, end, from, to)
			continue
		}
		if to.info.is_mutable || (from.kind != .Named && from.kind != .Variant) do continue
		part, _ := unshared_part(from)
		if part == "" && !from.info.is_mutable do continue
		text := fmt.tprintf("`%s` can't be a `%s` here: %s", type_name(from), type_name(to), implements(from, to))
		said := false
		for d in file.diagnostics do if d.message == text do said = true
		if !said do report(file, pos, end, text, interface_sharing_help(from, to))
	}
}
