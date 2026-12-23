package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

/*
What's only wrong once a generic function, or an interface's default, is made for its types. The checker takes a `T` to be what its bounds
say, so a `T` that turns out to be something that can change, or that isn't an object, passes there, and is caught here, where it's known.

The walk of the program's instances (`walk_concrete`) calls `check_instance` as it comes to each one, for `check` and for a build before it
lowers anything. So each says the same, in the same place. What's said points at the call that made the instance, as `users_place_of` and
`default_taker_of` find it from the instance itself.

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

// The same for a default worked out where it was left out: `inst` is what it's a default of, with its types there.
@(private = "file")
check_default :: proc(inst: ^Instance, file: ^Source_File, value: ^Expr) {
	if len(inst.from) == 0 && len(inst.to) == 0 do return
	w := Instance_Walk{inst = inst, file = file}
	instance_expr(&w, value)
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

/*
The program as it runs: every instance `main` and the tests reach, each checked with `check_instance` as it's come to, and the top-level `let`s they
read, put in an order where each comes after those it needs. What's only wrong once it's known what a `T` is, what grows without end and a `let`
that needs itself are all found here, by following what the checker resolved, with nothing lowered and no C. So `check`, a build through C and a
strict build each say the same, in the same place, and lowering never says a mistake of the program's.

It follows what generating it would: a call to the instance made for its types, a template made for them first (`specialize`), a method of a `T`'s
bound to that type's own, and a value made an interface's to its type's table, whose methods are reached too, as is what a method with type
parameters of its own is called with through an interface, for each table made (`walk_dispatch`). A branch on what's known of the types, as
`$isType`, and an arm no value can take, are passed over, as they're never generated.

Without `codecs`, it doesn't follow `$marshal<T>` and the other codecs to the bodies a strict build makes for them (`walk_codec`). That's only
for a build that leaves the walk to the copy of itself that makes sure of where its passes start, which walks with them: see
`lab_ir_walks_cheaply`.
*/
walk_concrete :: proc(file: ^Source_File, program := true, tests := true, codecs := true) {
	main, ok := c.root.fns["main"]
	has_main := program && ok && main.decl.body != nil && main.owner == nil
	with_tests := tests && len(c.user_ast.tests) > 0
	c.walked_marks = nil
	if !has_main && !with_tests do return
	// It's checking, for `--time`, as the templates it makes are.
	phase := enter_phase(.Check)
	defer enter_phase(phase)
	kept_g, kept_marks, kept_generating := keep_gen(), marks_known, c.generating
	defer {
		restore_gen(kept_g)
		marks_known, c.generating = kept_marks, kept_generating
	}
	c.generating = true
	marks_known = make(map[string]bool)
	// Again if there's a `$mark` that a branch was told there isn't. What asks is come to last, so that's rare: see `walk_asking`.
	from_main: map[string]bool
	c.walks = 0
	for {
		w := Concrete_Walk{file = file, codecs = codecs, waits = waits_graph()}
		walk_gen_fresh(file)
		walk_pass(&w, has_main ? main : nil, with_tests)
		c.walks += 1
		// What the pass kept to say, as of a type that can't be encoded (`marshal_target_of`). A build stops on it here too, before it lowers anything.
		say_gen_errors()
		c.walked = w.made_order
		from_main = w.from_main
		again := false
		for mark in w.unmarked do if mark in w.marks do again = true
		if program_has_errors(file) || !again {
			if !program_has_errors(file) {
				waits_finish(w.waits)
				if linting do c.waits = w.waits
			}
			break
		}
	}
	// What a build lowers is what `main` reaches, so it starts from what `main` marks, and not what the tests mark as well.
	marks := make([dynamic]string, 0, len(from_main))
	for mark in from_main do append(&marks, mark)
	slice.sort(marks[:])
	c.walked_marks = marks[:]
}

// What `walk_concrete` has come to, and what's still to come to. Each table, `dispatch` and `let` is a node by a name of its own, as each instance
// is, for which needs which.
@(private = "file")
Concrete_Walk :: struct {
	file:         ^Source_File,
	codecs:       bool, // following the codecs to their bodies: see `walk_concrete`
	instances:    map[string]^Instance,
	quick:        map[Walk_Key]^Instance, // the same, by `f` and the numbers of up to four interned types
	work:         [dynamic]^Instance,
	asking:       [dynamic]^Instance, // the ones that ask about a `$mark`, still to come to
	made_order:   [dynamic]^Instance, // each instance, as it's made
	let_work:     [dynamic]^Binding,
	left_out:     [dynamic]^Walk_Default, // the defaults still to be walked
	default_of:   map[Walk_Default_Key]^Walk_Default,
	lets:         map[^Binding]string,
	let_of:       map[string]^Binding,
	lets_reached: [dynamic]^Binding,
	needs:        map[string][dynamic]string,
	node_names:   map[string]string, // the program's own functions, by node, for saying what a circle goes through
	tables:       map[string]string,
	tables_of:    map[string][dynamic]Walk_Table, // by the interface's key
	dispatches:   [dynamic]^Walk_Dispatch,
	dispatch_of:  map[string]^Walk_Dispatch,
	said:         map[^Specialization]bool,
	marks:        map[string]bool,
	unmarked:     map[string]bool, // each `$mark` that a branch was told there isn't
	from_main:    map[string]bool, // the `$mark`s of what `main` reaches, as far as it's walked before the tests are
	shown:        map[string]bool, // each type shown, by what `walk_show_name` calls it
	show_names:   [2]map[u32]string, // that, by the number of the interned type, on its own and inside another value
	shows:        [dynamic]Walk_Shows, // each interface whose values are shown by what they hold
	asked:        [dynamic]^Walk_Asked, // each interface whose values are asked for another
	made:         map[^Expr][dynamic]Box_Use, // of the body being walked, by where it's made
	waits:        ^Wait_Graph, // what's told of each body, for which held functions can give way
	// Where the walk is: the node, the file, the expression that asks for what's made, and the instance it's in, with what its type
	// parameters are.
	node:         string,
	from, to:     []^Type,
	in_file:      ^Source_File,
	at:           ^Expr,
	by:           ^Instance,
}

@(private = "file")
Walk_Key :: struct {
	f:   ^Fn_Info,
	ids: [4]u32,
}

// What a call or a literal leaves out, worked out there from the default. It's a node of its own, walked once for each function or type made for
// its types, as it's the same whoever leaves it out.
@(private = "file")
Walk_Default :: struct {
	name:  string,
	value: ^Expr,
	made:  []Box_Use,
	inst:  ^Instance, // what it's a default of: the function that's called, or one that stands for the type
	file:  ^Source_File,
}

@(private = "file")
Walk_Default_Key :: struct {
	value: ^Expr,
	of:    string,
}

// A type's table for an interface, where it was made.
@(private = "file")
Walk_Table :: struct {
	name:            string,
	concrete, iface: ^Type,
	at:              ^Expr,
	file:            ^Source_File,
	by:              ^Instance,
}

// An interface whose values are shown by what they hold, as each table of it has its type shown.
@(private = "file")
Walk_Shows :: struct {
	name:    string, // as `walk_show_name` has it
	iface:   ^Type,
	covered: int,
}

// An interface whose values a pattern asks for another one of, as each type held as the first that says the second has its table made.
@(private = "file")
Walk_Asked :: struct {
	name:         string,
	held, target: ^Type,
	covered:      int,
}

// A method with type parameters of its own, called through an interface with these, which each table of the interface has made for them. Or one that
// puts a value on the wire, which a table has only once it's called.
@(private = "file")
Walk_Dispatch :: struct {
	name:    string,
	iface:   ^Type,
	method:  string,
	given:   []^Type,
	at:      ^Expr,
	file:    ^Source_File,
	by:      ^Instance,
	covered: int,
}

// What a body makes a value of a type that can hold an interface's, kept for `walk_concrete`, which makes the tables, as only there is it known
// what a `T` is.
note_made_value :: proc(at: ^Expr, got, want: ^Type) {
	if c.made_into == nil || at == nil || got == nil || want == nil do return
	if !may_hold_interface(want, 0) do return
	append(c.made_into, Box_Use{at, got, want, c.file})
}

@(private = "file")
may_hold_interface :: proc(t: ^Type, depth: int) -> bool {
	t := prune(t)
	if t == nil || depth > 6 do return false
	#partial switch t.kind {
	case .Param, .Var:
		return true
	case .Named:
		if t.info.kind == .Interface do return true
		if t.info != option_info && t.info != result_info do return false
	case .Set:
		for m in type_members(t) do if may_hold_interface(m, depth + 1) do return true
		return false
	case:
		return false
	}
	for a in t.args do if may_hold_interface(a, depth + 1) do return true
	return false
}

@(private = "file")
walk_pass :: proc(w: ^Concrete_Walk, main: ^Fn_Info, tests: bool) {
	w.in_file = w.file
	if main != nil {
		if inst := walk_instance(w, main, nil, nil); inst != nil {
			// What it fails with is said as the program ends.
			w.node, w.by = inst.name, inst
			outer := waits_enter(w.waits, inst.name)
			defer waits_leave(w.waits, outer)
			if ret := canon(inst.ret); ret.kind == .Named && ret.info == result_info do walk_show(w, ret.args[1], !lab_says_text(ret.args[1]))
		}
		walk_drain(w)
		waits_main_walked(w.waits)
		alone := program_has_errors(w.file) || !tests
		if alone do walk_asking(w)
		w.from_main = make(map[string]bool, len(w.marks))
		for mark in w.marks do w.from_main[mark] = true
		if alone {
			walk_order_lets(w)
			return
		}
	}
	if tests {
		for d in c.user_ast.tests {
			w.node, w.by, w.in_file, w.at = "", nil, w.file, nil
			walk_gen_in(nil, nil, w.file)
			walk_collect(w, d.made[:])
			outer := waits_enter(w.waits, fmt.tprintf("test %d", d.pos.offset), nil, w.file)
			defer waits_leave(w.waits, outer)
			w.waits.body.block = d.body
			walk_expr(w, d.timeout_value)
			walk_block(w, d.body)
		}
		walk_drain(w)
	}
	walk_asking(w)
	walk_order_lets(w)
}

// Walks what asks about a `$mark`, once there's nothing else left, as by then nearly every one has been found.
@(private = "file")
walk_asking :: proc(w: ^Concrete_Walk) {
	for len(w.asking) > 0 {
		walk_body(w, pop(&w.asking))
		walk_drain(w)
	}
}

@(private = "file")
walk_drain :: proc(w: ^Concrete_Walk) {
	for {
		if len(w.left_out) > 0 {
			walk_default(w, pop(&w.left_out))
			continue
		}
		if len(w.work) == 0 && len(w.let_work) == 0 {
			if !walk_cover(w) do break
			continue
		}
		if len(w.work) == 0 {
			walk_let(w, pop(&w.let_work))
			continue
		}
		walk_body(w, pop(&w.work))
	}
	w.in_file = w.file
}

// What a body makes an interface's value, by where, so the walk makes the tables as it comes to them.
@(private = "file")
walk_collect :: proc(w: ^Concrete_Walk, made: []Box_Use) {
	clear(&w.made)
	for m in made {
		list := &w.made[m.at]
		if list == nil {
			w.made[m.at] = make([dynamic]Box_Use, context.temp_allocator)
			list = &w.made[m.at]
		}
		append(list, m)
	}
}

@(private = "file")
walk_body :: proc(w: ^Concrete_Walk, inst: ^Instance) {
	f := inst.f
	w.node, w.by, w.at = inst.name, inst, nil
	if f.pkg != nil do w.in_file = f.pkg.file
	walk_gen_in(nil, inst, w.in_file)
	if f.decl.body == nil do return
	check_instance(inst)
	ctx := Fn_Ctx{from = inst.from, to = inst.to, ret = inst.ret, name = inst.name, fn_info = f}
	walk_gen_in(&ctx, inst, w.in_file)
	w.from, w.to = inst.from, inst.to
	defer {
		walk_gen_in(nil, nil, w.file)
		w.from, w.to = nil, nil
	}
	walk_collect(w, f.made[:])
	outer := waits_enter(w.waits, inst.name, f, w.in_file)
	defer waits_leave(w.waits, outer)
	walk_block(w, f.decl.body)
}

@(private = "file")
walk_let :: proc(w: ^Concrete_Walk, b: ^Binding) {
	d := b.at_start
	w.node, w.by, w.at = w.lets[b], nil, nil
	if b.pkg != nil do w.in_file = b.pkg.file
	ctx := Fn_Ctx{}
	walk_gen_in(&ctx, nil, w.in_file)
	defer walk_gen_in(nil, nil, w.file)
	walk_collect(w, d.made[:])
	outer := waits_enter(w.waits, w.node, nil, w.in_file)
	defer waits_leave(w.waits, outer)
	w.waits.body.value = d.value
	walk_expr(w, d.value)
}

@(private = "file")
walk_default :: proc(w: ^Concrete_Walk, d: ^Walk_Default) {
	w.node, w.by, w.at, w.in_file = d.name, d.inst, nil, d.file
	check_default(d.inst, d.file, d.value)
	ctx := Fn_Ctx{from = d.inst.from, to = d.inst.to, name = d.name}
	walk_gen_in(&ctx, d.inst.f.decl.body != nil ? d.inst : nil, d.file)
	w.from, w.to = d.inst.from, d.inst.to
	defer {
		walk_gen_in(nil, nil, w.file)
		w.from, w.to = nil, nil
	}
	walk_collect(w, d.made)
	outer := waits_enter(w.waits, d.name, d.inst.f, d.file)
	defer waits_leave(w.waits, outer)
	w.waits.body.value = d.value
	walk_expr(w, d.value)
}

// Notes that what's being walked leaves something out, whose default is `value`, of what `inst` is.
@(private = "file")
walk_leaves_out :: proc(w: ^Concrete_Walk, value: ^Expr, want: ^Type, made: []Box_Use, inst: ^Instance, of: string, file: ^Source_File) {
	if value == nil || asks_nothing(value) && !may_hold_interface(want, 0) do return
	key := Walk_Default_Key{value, of}
	d, known := w.default_of[key]
	if !known {
		d = new(Walk_Default)
		d^ = {fmt.aprintf("default_%d", len(w.default_of) + 1), value, made, inst, file}
		key.of = strings.clone(of)
		w.default_of[key] = d
		append(&w.left_out, d)
	}
	walk_needs(w, d.name)
	waits_call(w.waits, w.at, d.name)
	waits_left_out(w.waits, inst, value, d.name)
}

// The arguments a call leaves out. `inst` is what it calls, made for its types.
@(private = "file")
walk_arguments_left_out :: proc(w: ^Concrete_Walk, res: Res_Call, inst: ^Instance) {
	f := inst.f
	if len(f.decl.args) != len(res.slots) || len(f.params) != len(res.slots) do return
	for slot, i in res.slots {
		if slot != nil || f.decl.args[i].default == nil do continue
		walk_leaves_out(w, f.decl.args[i].default, f.params[i].type, f.made[:], inst, inst.name, f.pkg != nil ? f.pkg.file : w.in_file)
	}
}

// The fields a literal leaves out. What's wrong in a library's default is said at the literal, as what's wrong in its function is at the call.
@(private = "file")
walk_field_left_out :: proc(w: ^Concrete_Walk, e: ^Expr, field: Record_Field) {
	res, ok := e.res.(Res_Record)
	if !ok || res.info == nil do return
	info := res.info
	fields := res.variant >= 0 && res.variant < len(info.variants) ? info.variants[res.variant].fields : info.fields
	want: ^Type
	for f in fields do if f.name == field.name do want = f.type
	if want == nil || asks_nothing(field.value) && !may_hold_interface(want, 0) do return
	of := strings.builder_make(context.temp_allocator)
	to := make([]^Type, len(res.args))
	for t, i in res.args {
		to[i] = walk_type(w, t)
		fmt.sbprintf(&of, ",%s", type_key(to[i]))
	}
	key := Walk_Default_Key{field.value, strings.to_string(of)}
	inst: ^Instance
	if d, known := w.default_of[key]; known {
		inst = d.inst
	} else {
		decl := new(Fn_Decl)
		decl.name, decl.pos, decl.end = info.name, field.value.pos, field.value.end
		f := new(Fn_Info)
		f.name, f.pkg, f.decl = info.name, info.pkg, decl
		inst = new(Instance)
		inst.f, inst.from, inst.to, inst.name = f, info.params, to, info.name
		inst.asked_in, inst.asked_at, inst.asked_end, inst.asked_by = w.in_file, e.pos, e.end, w.by
	}
	made: []Box_Use
	if boxes := c.default_made[field.value]; boxes != nil do made = boxes[:]
	walk_leaves_out(w, field.value, want, made, inst, key.of, info.pkg != nil ? info.pkg.file : w.in_file)
}

// Whether there's nothing in a default for the walk to come to, as most are a number, some text or `None`.
@(private = "file")
asks_nothing :: proc(e: ^Expr) -> bool {
	if _, unit := e.res.(Res_Unit); unit do return true
	#partial switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit: return true
	case String_Lit: return len(v.parts) == 0
	case List_Lit: return len(v.items) == 0
	case Unary: return asks_nothing(v.value)
	}
	return false
}

// A type in what's being walked, its type parameters replaced by what they are.
@(private = "file")
walk_type :: proc(w: ^Concrete_Walk, t: ^Type) -> ^Type {
	return canon_in(t, w.from, w.to)
}

@(private = "file")
walk_block :: proc(w: ^Concrete_Walk, b: ^Block) {
	if b == nil do return
	for s in b.stmts do walk_stmt(w, s)
}

@(private = "file")
walk_stmt :: proc(w: ^Concrete_Walk, s: ^Stmt) {
	switch v in s.v {
	case Let_Stmt:
		walk_expr(w, v.value)
		waits_named(w.waits, v, c.bindings[s])
		if p := let_pattern(v); p != nil do walk_pattern(w, p, walk_type(w, v.value.type), v.value)
		walk_block(w, v.otherwise)
	case Assign_Stmt:
		walk_expr(w, v.target)
		walk_expr(w, v.value)
	case Expr_Stmt:
		walk_expr(w, v.expr)
	case Return_Stmt:
		walk_expr(w, v.value)
		waits_gives(w.waits, v.value)
	case Jump_Stmt:
	case While_Stmt:
		walk_expr(w, v.cond)
		walk_block(w, v.body)
	case For_Stmt:
		walk_expr(w, v.iterable)
		walk_block(w, v.body)
	case Defer_Stmt:
		walk_expr(w, v.expr)
	case Assert_Stmt:
		walk_expr(w, v.cond)
		walk_assert_parts(w, v.cond)
	case Scope_Stmt:
		waits_scope(w.waits, s.pos)
		walk_block(w, v.body)
	}
}

// What a failed assertion shows: each side of a comparison, and each piece of its condition worth showing that's worked out in its own frame,
// not in a closure, an `if`, a `match` or a block.
@(private = "file")
walk_assert_parts :: proc(w: ^Concrete_Walk, e: ^Expr) {
	if e == nil do return
	shown := false
	#partial switch v in e.v {
	case Ident:
		_, shown = e.res.(Res_Local)
	case Field_Expr:
		#partial switch _ in e.res {
		case Res_Unit, Res_Fn, Res_Const:
		case:
			shown = true
		}
		walk_assert_parts(w, v.base)
	case Call:
		#partial switch _ in e.res {
		case Res_Call, Res_Value_Call, Res_Conversion:
			shown = true
		}
		walk_assert_parts(w, v.callee)
		for arg in v.args do walk_assert_parts(w, arg.value)
		if res, is_call := e.res.(Res_Call); is_call do walk_assert_parts(w, res.receiver)
	case String_Lit:
		for part in v.parts do walk_assert_parts(w, part)
	case List_Lit:
		for item in v.items do walk_assert_parts(w, item)
	case Record_Lit:
		for f in v.fields do walk_assert_parts(w, f.value)
	case With_Expr:
		walk_assert_parts(w, v.base)
		for f in v.fields do walk_assert_parts(w, f.value)
	case Binary:
		shown = true
		walk_assert_parts(w, v.left)
		walk_assert_parts(w, v.right)
	case Unary:
		walk_assert_parts(w, v.value)
	case Try_Expr:
		walk_assert_parts(w, v.value)
	case Is_Expr:
		shown = true
		walk_assert_parts(w, v.value)
	case Index_Expr:
		shown = true
		walk_assert_parts(w, v.base)
		walk_assert_parts(w, v.index)
	case Int_Lit, Float_Lit, Bool_Lit, Char_Lit, Dot_Name:
	}
	if !shown || e.type == nil do return
	t := walk_type(w, e.type)
	#partial switch t.kind {
	case .Void, .Never, .Fn, .Poison, .Param, .Var:
		return
	}
	walk_show(w, t, true)
}

// What `${value}` shows: text and a character as they are, and anything else as `walk_show` does, by itself.
@(private = "file")
walk_interpolated :: proc(w: ^Concrete_Walk, t: ^Type) {
	t := shown_as(t, false)
	if show_method(t, false) == nil && t.kind == .Prim && (t.prim == .String || t.prim == .Char) do return
	walk_show(w, t, false)
}

// What showing a value of `t` calls: its type's `toString`, or `debug` inside another value, or what it's made of, each shown inside it. An
// interface's value inside another is shown as what it holds is, for each type that's made one.
@(private = "file")
walk_show :: proc(w: ^Concrete_Walk, t: ^Type, inside: bool) {
	t := shown_as(canon(t), inside)
	if t.kind == .Variant do t = canon(parent_of(t))
	name := walk_show_name(w, t, inside)
	waits_call(w.waits, w.at, name)
	if name in w.shown do return
	w.shown[name] = true
	outer := waits_enter(w.waits, name, nil, w.in_file)
	defer waits_leave(w.waits, outer)
	if inside && shows_what_it_holds(t) {
		append(&w.shows, Walk_Shows{iface = t, name = name})
		return
	}
	f := show_method(t, inside)
	if f == nil && hides_its_insides(t) do return
	if f != nil {
		if f.owner.kind != .Interface do walk_instance(w, f, own_params(f), t.args)
		return
	}
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) do walk_show(w, m, true)
	case .Named:
		switch {
		case is_list(t.info) || is_table(t.info):
			for a in t.args do walk_show(w, a, true)
		case t.info.kind == .Interface:
		case len(t.info.variants) > 0:
			for variant in t.info.variants {
				for field in variant.fields do walk_show(w, canon_in(field.type, t.info.params, t.args), true)
				for p in variant.payload do walk_show(w, canon_in(p, t.info.params, t.args), true)
			}
		case:
			for field in t.info.fields do walk_show(w, canon_in(field.type, t.info.params, t.args), true)
		}
	}
}

// The node for showing a value of `t`, on its own or inside another. It's written once for each type, as a program shows the same few all over.
@(private = "file")
walk_show_name :: proc(w: ^Concrete_Walk, t: ^Type, inside: bool) -> string {
	names := &w.show_names[int(inside)]
	if is_interned(t) do if name, ok := names[t.canon_id]; ok do return name
	name := aprintf("show %s|%s", key_telling_variants(t), inside ? "inside" : "alone")
	if is_interned(t) do names[t.canon_id] = name
	return name
}

@(private = "file")
walk_expr :: proc(w: ^Concrete_Walk, e: ^Expr) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name:
	case Ident:
		walk_named(w, e)
	case String_Lit:
		for part in v.parts {
			walk_expr(w, part)
			walk_interpolated(w, walk_type(w, part.type))
		}
	case List_Lit:
		for item in v.items do walk_expr(w, item)
	case Field_Expr:
		if !walk_named(w, e) do walk_expr(w, v.base)
	case Call:
		if made := call_made(v); made != nil {
			walk_expr(w, made)
			break
		}
		// What a method's called on, then the call, then what it's given, in the order they're made.
		if res, ok := e.res.(Res_Call); ok {
			walk_expr(w, res.receiver)
			walk_call(w, e, res)
		} else do walk_expr(w, v.callee)
		for arg in v.args do walk_expr(w, arg.value)
		walk_expr(w, call_trailing(v))
		#partial switch res in e.res {
		case Res_Value_Call:
			waits_invoke(w.waits, e, v.callee)
		case Res_Conversion:
			walk_rule(w, e)
		case Res_Variant_Call:
			// What it holds is made what the variant says it is, as in an `Err(NotFound {})` returned as a `Result<User, HttpError>`.
			payload := res.info.variants[res.index].payload
			for slot, i in res.slots {
				if slot == nil || slot.type == nil || i >= len(payload) do continue
				want := subst(payload[i], res.info.params, res.args)
				if !may_hold_interface(want, 0) do continue
				w.at = slot
				walk_made_value(w, walk_type(w, slot.type), walk_type(w, want))
			}
		}
	case Record_Lit:
		for field in v.fields {
			if field.from_default do walk_field_left_out(w, e, field)
			else do walk_expr(w, field.value)
		}
		waits_makes(w.waits, e)
		walk_rule(w, e)
	case With_Expr:
		walk_expr(w, v.base)
		for field in v.fields do walk_expr(w, field.value)
		walk_rule(w, e)
	case Into_Expr:
		walk_expr(w, v.base)
		walk_expr(w, v.literal)
		walk_rule(w, e)
	case Lambda:
		outer := waits_enter_closure(w.waits, e)
		defer waits_leave(w.waits, outer)
		walk_expr(w, v.body)
	case Binary:
		walk_expr(w, v.left)
		walk_expr(w, v.right)
		#partial switch v.op {
		case .Lt, .Le, .Gt, .Ge:
			w.at = e
			walk_order(w, walk_type(w, v.left.type))
		case .Add, .Sub, .Mul, .Div, .Rem, .Add_Wrap, .Sub_Wrap, .Mul_Wrap:
			walk_rule(w, e)
		}
	case Unary:
		walk_expr(w, v.value)
	case Try_Expr:
		walk_expr(w, v.value)
	case If_Expr:
		// A branch on what's known of the types is only the branch taken.
		if len(if_clauses(v)) == 0 {
			if taken, known := lab_ir_condition(v.cond); known {
				if taken {
					walk_block(w, v.then)
				} else {
					if res := v.cond.res.(Res_Call); res.f.name == "$marked" do w.unmarked[strings.clone(marked_key(res.to))] = true
					walk_expr(w, v.otherwise)
				}
				break
			}
		}
		for clause in if_clauses(v) {
			walk_expr(w, clause.value)
			if clause.pattern != nil do walk_pattern(w, clause.pattern, walk_type(w, clause.value.type), clause.value)
		}
		walk_expr(w, v.cond)
		walk_block(w, v.then)
		walk_expr(w, v.otherwise)
	case Match_Expr:
		walk_expr(w, v.subject)
		subject := walk_type(w, v.subject.type)
		for arm in v.arms {
			if asks_for_no_type(arm.pattern, subject) do continue
			walk_pattern(w, arm.pattern, subject, v.subject)
			walk_expr(w, arm.guard)
			walk_expr(w, arm.body)
		}
	case Match_Type:
	// Only ever in a template, whose instances have the arm they take.
	case Is_Expr:
		walk_expr(w, v.value)
	case Block_Expr:
		walk_block(w, v.block)
	case Range_Expr:
		walk_expr(w, v.from)
		walk_expr(w, v.to)
	case Index_Expr:
		walk_expr(w, v.base)
		walk_expr(w, v.index)
	case Path_Expr:
		for s in v.steps do walk_expr(w, s.index)
	}
	walk_joined(w, e)
	if len(w.made) > 0 {
		if made, ok := w.made[e]; ok {
			w.at = e
			for m in made do walk_made_value(w, walk_type(w, m.from), walk_type(w, m.to))
		}
	}
}

// What a pattern takes as an interface's value, as `known: HttpError` does of an error, is made one, with its type's table. `t` is what it's asked of.
@(private = "file")
walk_pattern :: proc(w: ^Concrete_Walk, p: ^Pattern, t: ^Type, at: ^Expr) {
	t := canon(t)
	#partial switch v in p.v {
	case Pat_Alt:
		for option in v.options do walk_pattern(w, option, t, at)
	case Pat_Ctor:
		if t.kind == .Set {
			// One of a member's own.
			for m in type_members(t) do if canon(m).info == v.info do walk_pattern(w, p, m, at)
			return
		}
		if t.kind == .Variant do t = canon(parent_of(t))
		if t.kind != .Named || len(v.parts) == 0 do return
		for variant in t.info.variants {
			if variant.name != v.parts[len(v.parts) - 1] do continue
			for arg, i in v.args do if i < len(variant.payload) do walk_pattern(w, arg, canon_in(variant.payload[i], t.info.params, t.args), at)
			for field in v.fields {
				if field.pattern == nil do continue
				for f in variant.fields do if f.name == field.name do walk_pattern(w, field.pattern, canon_in(f.type, t.info.params, t.args), at)
			}
		}
	case Pat_Typed:
		target := walk_type(w, c.pattern_types[p])
		if !asking_for_interface(target, t) do return
		w.at = at
		if t.kind != .Set {
			walk_ask(w, t, target)
			return
		}
		for m in type_members(t) do walk_ask(w, canon(m), target)
	}
}

// What the branches of an `if` or a `match` come to is made what the whole of it is, where they're of different types.
@(private = "file")
walk_joined :: proc(w: ^Concrete_Walk, e: ^Expr) {
	if e.type == nil do return
	of_block :: proc(b: ^Block) -> ^Expr {
		if b == nil || len(b.stmts) == 0 do return nil
		last, ok := b.stmts[len(b.stmts) - 1].v.(Expr_Stmt)
		return ok ? last.expr : nil
	}
	join :: proc(w: ^Concrete_Walk, value: ^Expr, want: ^Type) {
		if value == nil || value.type == nil do return
		w.at = value
		walk_made_value(w, walk_type(w, value.type), want)
	}
	#partial switch v in e.v {
	case If_Expr, Match_Expr, Block_Expr:
		if !may_hold_interface(e.type, 0) do return
		want := walk_type(w, e.type)
		#partial switch v in e.v {
		case If_Expr:
			join(w, of_block(v.then), want)
			join(w, v.otherwise, want)
		case Match_Expr:
			for arm in v.arms do join(w, arm.body, want)
		case Block_Expr:
			join(w, of_block(v.block), want)
		}
	}
}

@(private = "file")
walk_ask :: proc(w: ^Concrete_Walk, t, target: ^Type) {
	if t.kind == .Named && t.info.kind == .Interface {
		if type_key(t) == type_key(target) || !implements_here(t, target) && !could_be_both(t, target) do return
		for asked in w.asked {
			if type_key(asked.held) != type_key(t) || type_key(asked.target) != type_key(target) do continue
			walk_needs(w, asked.name)
			return
		}
		asked := new(Walk_Asked)
		asked^ = {name = fmt.aprintf("ask_%d", len(w.asked) + 1), held = t, target = target}
		append(&w.asked, asked)
		walk_needs(w, asked.name)
	} else if implements_here(t, target) {
		walk_table(w, t.kind == .Variant ? canon(parent_of(t)) : t, target)
	}
}

// The rule of the type a value is made one of, which is asked as the program runs unless it's known to hold.
@(private = "file")
walk_rule :: proc(w: ^Concrete_Walk, e: ^Expr) {
	if e.rule_proved do return
	info: ^Named_Info
	args: []^Type
	#partial switch res in e.res {
	case Res_Conversion:
		info, args = res.info, res.args
	case Res_Record:
		if res.variant >= 0 do return
		info, args = res.info, res.args
	case:
		t := prune(e.type)
		if t == nil || t.kind != .Named do return
		// A change that can break the rule gives a `Result` of it.
		if t.info == result_info && len(t.args) > 0 do t = prune(t.args[0])
		if t.kind != .Named do return
		info, args = t.info, t.args
	}
	rule := rule_of(info)
	if rule == nil || len(rule.tparams) != len(args) do return
	to := make([]^Type, len(args))
	for t, i in args do to[i] = walk_type(w, t)
	w.at = e
	walk_instance(w, rule, rule.tparams, to)
}

// What putting two values of `t` in order calls: its type's `compare`, or that of what it's made of.
@(private = "file")
walk_order :: proc(w: ^Concrete_Walk, t: ^Type) {
	t := canon(t)
	if t.kind == .Variant do t = canon(parent_of(t))
	if t.kind != .Named do return
	if method := order_method(t); method != nil {
		walk_instance(w, method, own_params(method), t.args)
	} else if t.info.is_tuple {
		for a in t.args do walk_order(w, a)
	} else if t.info.kind == .Distinct && t.info.base != nil {
		walk_order(w, canon_in(t.info.base, t.info.params, t.args))
	}
}

// A name that's a function, as a value, or a top-level `let` worked out at start. Whether it was one.
@(private = "file")
walk_named :: proc(w: ^Concrete_Walk, e: ^Expr) -> bool {
	#partial switch res in e.res {
	case Res_Fn:
		if res.f == nil do return true
		if res.f.decl.is_extern {
			waits_value(w.waits, e, res.f, nil)
			return true
		}
		w.at = e
		to := make([]^Type, len(res.to), context.temp_allocator)
		for t, i in res.to do to[i] = walk_type(w, t)
		widen_handed(to, res.asks)
		waits_value(w.waits, e, res.f, walk_instance(w, res.f, res.from, to, called = false))
		return true
	case Res_Const:
		b := res.binding
		if b.at_start == nil do return true
		if b.at_start.extern_const != nil {
			walk_expr(w, b.at_start.value)
			return true
		}
		walk_read_let(w, b)
		return true
	case Res_Unit:
		return true
	}
	return false
}

@(private = "file")
walk_call :: proc(w: ^Concrete_Walk, e: ^Expr, res: Res_Call) {
	f := res.f
	if f == nil || f.decl == nil || is_name_of(f) do return
	if f.decl.is_extern {
		waits_builtin(w.waits, e, f, res.slots)
		return
	}
	to := make([]^Type, len(res.to))
	for t, i in res.to do to[i] = walk_type(w, t)
	widen_handed(to, res.asks)
	from := res.from
	w.at = e
	// A template's call is to what it's made into for these types.
	if f.decl.reads_types && f.specialization == nil {
		f = walk_specialized(w, f, to)
		from = made_from(f)
	}
	// A method of a `T`'s bound, where `T` is a type of its own: that type's method.
	if f.owner != nil && f.owner.kind == .Interface && res.receiver != nil {
		if own, own_from, own_to := bound_method(f, res.receiver, from, to); own != nil do f, from, to = own, own_from, own_to
	}
	if f.owner != nil && f.owner.kind == .Interface {
		// Through the table. One with type parameters of its own is made for them for each table there is, and one for the wire once it's called.
		if len(own_tparams(f)) > 0 || w.codecs && f.decl.is_generated && is_wire_method(f.name) {
			iface := canon(named_type(f.owner, to[:min(len(f.owner.params), len(to))]))
			walk_dispatch(w, e, iface, f, method_args(f, from, to), res.slots)
		} else do waits_dispatch(w.waits, e, canon(named_type(f.owner, to[:min(len(f.owner.params), len(to))])), f, res.slots)
		return
	}
	if f.decl.body == nil {
		waits_builtin(w.waits, e, f, res.slots)
		// Its being in the program is all a `$mark` does.
		if f.pkg == c.prelude && f.owner == nil && f.name == "$mark" && len(to) == 2 {
			mark := strings.clone(marked_key(to))
			w.marks[mark], marks_known[mark] = true, true
		}
		if w.codecs && f.pkg == c.prelude && f.owner == nil && len(to) == 1 do walk_codec(w, f, to[0])
		// What `debug` and a list's `join` show.
		if f.pkg == c.prelude && f.owner == nil && f.name == "debug" && len(res.slots) > 0 && res.slots[0] != nil do walk_show(w, walk_type(w, res.slots[0].type), true)
		// What it panics with says the error.
		if f.owner == result_info && f.name == "expect" && len(to) > 1 do walk_show(w, to[1], false)
		if f.owner == list_info && f.name == "sortedBy" && len(to) > 0 do walk_order(w, to[len(to) - 1])
		if f.owner == list_info && f.name == "join" && res.receiver != nil {
			if list := walk_type(w, res.receiver.type); list.kind == .Named && len(list.args) > 0 do walk_show(w, list.args[0], true)
		}
		return
	}
	if inst := walk_instance(w, f, from, to, called = false); inst != nil {
		waits_call(w.waits, e, inst.name, inst.f, res.slots)
		waits_goes_to(w.waits, e, inst.name, inst.f, res.slots)
		walk_arguments_left_out(w, res, inst)
	}
}

// What `$marshal<T>` and the other codecs come to for a `T`: the body a build makes for it, as `lab_ir_codec_target` finds it, or each of
// a union's. A `$mark` is often in one, as `$unmarshalMap`'s is, and a branch on `$marked` anywhere is taken by it, so a walk that left them out
// would find fewer marks than lowering does, and lowering would have to start again. An interface's is through its table, as for any method.
@(private = "file")
walk_codec :: proc(w: ^Concrete_Walk, f: ^Fn_Info, t: ^Type) {
	switch f.name {
	case "$writeJson", "$writeJsonSpelled", "$readJson", "$readJsonSpelled", "$marshal", "$unmarshal", "$wireOf":
	case: return
	}
	t := canon(t)
	if lab_interface(t) {
		// Through its table, which has it once it's called.
		if method := t.info.methods[f.name]; method != nil do walk_dispatch(w, w.at, t, method, nil)
		if f.name == "$writeJson" {
			if target := marshal_target_of(t, f.name); target != nil && target.f.decl.body != nil do walk_instance(w, target.f, target.from, target.to)
		}
		return
	}
	if t.kind == .Set && f.name == "$wireOf" do return
	if t.kind == .Never && f.name != "$wireOf" do t = t_void
	if t.kind == .Set && f.name != "$readJson" && f.name != "$readJsonSpelled" {
		if f.name == "$unmarshal" do walk_instance(w, marshal_helper("$unionKind"), nil, nil)
		for m in type_members(t) {
			if lab_interface(m) {
				walk_codec(w, f, m)
				continue
			}
			if target := marshal_target_of(m, f.name); target != nil && target.f.decl.body != nil do walk_instance(w, target.f, target.from, target.to)
		}
		return
	}
	to := []^Type{t}
	asked := Instance{f = f, to = to}
	target := lab_ir_codec_target(&asked)
	if target == nil || target.f == f || target.f.decl.body == nil do return
	walk_instance(w, target.f, target.from, target.to)
}

// The template `f` made for `types`, and what checking it said, once a pass.
@(private = "file")
walk_specialized :: proc(w: ^Concrete_Walk, f: ^Fn_Info, types: []^Type) -> ^Fn_Info {
	made := specialized_for(f, types, w.in_file, w.at, w.by)
	if made not_in w.said {
		w.said[made] = true
		for s in made.said {
			if d := report(s.file, s.d.pos, s.d.end, s.d.message, s.d.help); d != nil do d.fix, d.related = s.d.fix, s.d.related
		}
	}
	return made.f
}

// The instance of `f` for these types, which what's being walked calls, unless it's only named or in a table, or the call is told of by whoever asks.
@(private = "file")
walk_instance :: proc(w: ^Concrete_Walk, f: ^Fn_Info, from, to: []^Type, called := true) -> ^Instance {
	inst := walk_made_for(w, f, from, to)
	if called && inst != nil do waits_call(w.waits, w.at, inst.name, inst.f)
	return inst
}

// The instance of `f` for these types, which is come to once. Nothing's made for types that grow without end, which is said once, where it's asked.
@(private = "file")
walk_made_for :: proc(w: ^Concrete_Walk, f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	f, from, to := f, from, to
	if f.taken != nil do f, from, to = taken_instance(f, from, to)
	ready_body(f)
	if f.decl.reads_types && f.specialization == nil {
		// A template reached other than by a call, as a function value is, is made for its type's arguments first, and what it isn't given is `never`.
		given := to
		if missing := len(made_from(f)) - len(to); missing > 0 {
			given = make([]^Type, len(made_from(f)), context.temp_allocator)
			for i in 0 ..< missing do given[i] = t_never
			copy(given[missing:], to)
		}
		concrete := make([]^Type, len(given), context.temp_allocator)
		for t, i in given do concrete[i] = canon(t)
		made := walk_specialized(w, f, concrete)
		return walk_made_for(w, made, made_from(made), given)
	}
	// Found by the numbers of its concrete types first, as `find_instance` does, which is the same instance as its key finds.
	quick := Walk_Key{f = f}
	buf: [len(quick.ids)]^Type
	remembered := len(to) <= len(buf)
	concrete := remembered ? buf[:len(to)] : make([]^Type, len(to))
	for t, i in to {
		concrete[i] = canon(t)
		if !is_interned(concrete[i]) do remembered = false
		else if remembered do quick.ids[i] = concrete[i].canon_id
	}
	if remembered {
		if inst, ok := w.quick[quick]; ok {
			walk_needs(w, inst.name, f)
			return inst
		}
	}
	key := strings.builder_make(context.temp_allocator)
	sbprintf(&key, "%d", uint(uintptr(f)))
	of := f.specialization != nil ? f.specialization.template : f
	for t, i in concrete {
		part := t.kind == .Variant || (t.kind == .Named && len(t.args) > 0) ? variant_part(of, t) : ""
		sbprintf(&key, ",%s%s", type_key(t), part)
	}
	for t in concrete do if has_a_fn_type(t) do sbprintf(&key, ";%s", described_name(t))
	if inst, ok := w.instances[strings.to_string(key)]; ok {
		if remembered do w.quick[quick] = inst
		walk_needs(w, inst.name, f)
		return inst
	}
	if len(to) <= len(buf) do concrete = slice.clone(concrete)
	grew: ^Type
	for t in concrete do if too_big(t) do grew = t
	if grew != nil {
		if grown_to_say() {
			pos, end := f.decl.pos, f.decl.pos.offset
			if w.at != nil do pos, end = w.at.pos, w.at.end
			report_grown_call(w.in_file, pos, end, f.name, grew)
		}
		return nil
	}
	inst := new(Instance)
	inst.f, inst.from, inst.to = f, from, concrete
	inst.asked_in, inst.asked_by = w.in_file, w.by
	if w.at != nil do inst.asked_at, inst.asked_end = w.at.pos, w.at.end
	inst.name = aprintf("fn_%d", len(w.instances) + 1)
	inst.ret = canon_in(f.ret != nil ? f.ret : t_void, from, concrete)
	w.instances[strings.clone(strings.to_string(key))] = inst
	if remembered do w.quick[quick] = inst
	append(f.asks_mark ? &w.asking : &w.work, inst)
	append(&w.made_order, inst)
	walk_needs(w, inst.name, f)
	return inst
}

// A value of `from` made one of `to`, which makes `from`'s table for each interface it becomes, inside an option, a result or a union too.
@(private = "file")
walk_made_value :: proc(w: ^Concrete_Walk, from, to: ^Type) {
	from, to := canon(from), canon(to)
	if from == to do return
	if from.kind == .Variant do from = canon(parent_of(from))
	if to.kind == .Variant do to = canon(parent_of(to))
	if from == to do return
	switch {
	case to.kind == .Named && to.info.kind == .Interface:
		if from.kind == .Named && from.info.kind == .Interface do return
		if from.kind != .Named && from.kind != .Prim do return
		walk_table(w, from, to)
	case to.kind == .Set && from.kind == .Set:
		members := type_members(to)
		for m in type_members(from) do if len(members) > 0 do walk_made_value(w, m, members[member_index(to, m)])
	case to.kind == .Set:
		if members := type_members(to); len(members) > 0 do walk_made_value(w, from, members[member_index(to, from)])
	case to.kind == .Named && to.info == result_info && from.kind == .Named && from.info == result_info:
		walk_made_value(w, from.args[0], to.args[0])
		walk_made_value(w, from.args[1], to.args[1])
	case to.kind == .Named && to.info == option_info && from.kind == .Named && from.info == option_info:
		walk_made_value(w, from.args[0], to.args[0])
	case to.kind == .Named && to.info == option_info && len(to.args) == 1:
		walk_made_value(w, from, to.args[0])
	}
}

// A type's table for an interface: each method it has, its own or the interface's default, but those with type parameters of their own.
@(private = "file")
walk_table :: proc(w: ^Concrete_Walk, concrete, iface: ^Type) {
	// A `Box` of a variant has methods made for the variant, though it's the type a `Box` of the union is.
	key := fmt.tprintf("%s:%s", key_telling_variants(concrete), type_key(iface))
	if name, ok := w.tables[key]; ok {
		walk_needs(w, name)
		return
	}
	name := fmt.aprintf("vt_%d", len(w.tables) + 1)
	w.tables[strings.clone(key)] = name
	iface_key := strings.clone(type_key(iface))
	if iface_key not_in w.tables_of do w.tables_of[iface_key] = make([dynamic]Walk_Table)
	append(&w.tables_of[iface_key], Walk_Table{name, concrete, iface, w.at, w.in_file, w.by})
	walk_needs(w, name)
	saved := w.node
	w.node = name
	defer w.node = saved
	// In the order the interface declares them, and then any it doesn't, by name, as the table is made.
	done := make(map[string]bool, context.temp_allocator)
	if decl := iface.info.iface_decl; decl != nil {
		for m in decl.methods {
			if m.name not_in iface.info.methods || m.name in done do continue
			done[m.name] = true
			walk_thunk(w, concrete, iface, m.name, nil)
		}
	}
	for method_name in sorted_methods(iface.info) {
		if method_name in done do continue
		done[method_name] = true
		walk_thunk(w, concrete, iface, method_name, nil)
	}
}

// The method a table holds for `method_name`, or for one with type parameters of its own, what `given` makes of it.
@(private = "file")
walk_thunk :: proc(w: ^Concrete_Walk, concrete, iface: ^Type, method_name: string, given: []^Type) {
	declared := iface.info.methods[method_name]
	if declared == nil || given == nil && len(own_tparams(declared)) > 0 do return
	if declared.decl.is_generated && is_wire_method(method_name) do return
	if concrete.info == nil do return
	own := concrete.info.methods[method_name]
	if own == nil do own = listed_default(concrete, iface, method_name)
	if own == nil do return
	from, to := own_params(own), concrete.args
	iface_from, iface_to := iface.info.params, iface.args
	if given != nil {
		from = slice.concatenate([][]^Type{own_params(own), own.tparams}, context.temp_allocator)
		to = slice.concatenate([][]^Type{concrete.args, own_type_args(own, concrete.args, given)}, context.temp_allocator)
		iface_from = slice.concatenate([][]^Type{iface.info.params, own_tparams(declared)}, context.temp_allocator)
		iface_to = slice.concatenate([][]^Type{iface.args, given}, context.temp_allocator)
	}
	inst := walk_instance(w, own, from, to, called = given != nil)
	if inst != nil && given == nil do waits_table_method(w.waits, iface, method_name, inst)
	if inst == nil || declared.ret == nil do return
	// A method may give a narrower type than the interface says, which is made what it says.
	walk_made_value(w, inst.ret, canon_in(declared.ret, iface_from, iface_to))
}

@(private = "file")
walk_dispatch :: proc(w: ^Concrete_Walk, e: ^Expr, iface: ^Type, f: ^Fn_Info, given: []^Type, slots: []^Expr = nil) {
	key := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&key, "%s.%s", type_key(iface), f.name)
	for t in given do fmt.sbprintf(&key, ",%s", key_telling_variants(t))
	d, made := w.dispatch_of[strings.to_string(key)]
	if !made {
		d = new(Walk_Dispatch)
		d^ = {name = fmt.aprintf("dyn_%d", len(w.dispatches) + 1), iface = iface, method = f.name, given = slice.clone(given), at = e, file = w.in_file, by = w.by}
		w.dispatch_of[strings.clone(strings.to_string(key))] = d
		append(&w.dispatches, d)
	}
	walk_needs(w, d.name)
	waits_call(w.waits, e, d.name, f, slots)
	waits_goes_to(w.waits, e, d.name, f, slots)
}

// Gives each dispatch what each table of its interface made since it last looked makes of its method. Whether there was any, as that can make more.
@(private = "file")
walk_cover :: proc(w: ^Concrete_Walk) -> bool {
	added := false
	saved_at, saved_file, saved_by, saved_node := w.at, w.in_file, w.by, w.node
	defer w.at, w.in_file, w.by, w.node = saved_at, saved_file, saved_by, saved_node
	walk_gen_in(nil, nil, w.file)
	clear(&w.made)
	for i := 0; i < len(w.shows); i += 1 {
		iface_key := type_key(w.shows[i].iface)
		for w.shows[i].covered < len(w.tables_of[iface_key]) {
			table := w.tables_of[iface_key][w.shows[i].covered]
			w.shows[i].covered += 1
			w.at, w.in_file, w.by, w.node = table.at, table.file, table.by, table.name
			outer := waits_enter(w.waits, w.shows[i].name, nil, table.file)
			walk_show(w, table.concrete, true)
			waits_leave(w.waits, outer)
			added = true
		}
	}
	for i := 0; i < len(w.asked); i += 1 {
		a := w.asked[i]
		held_key := type_key(a.held)
		for a.covered < len(w.tables_of[held_key]) {
			table := w.tables_of[held_key][a.covered]
			a.covered += 1
			w.at, w.in_file, w.by, w.node = table.at, table.file, table.by, a.name
			if implements_here(table.concrete, a.target) do walk_table(w, table.concrete, a.target)
			added = true
		}
	}
	for i := 0; i < len(w.dispatches); i += 1 {
		d := w.dispatches[i]
		w.node = d.name
		outer := waits_enter_any(w.waits, d.name)
		defer waits_leave(w.waits, outer)
		iface_key := type_key(d.iface)
		for d.covered < len(w.tables_of[iface_key]) {
			table := w.tables_of[iface_key][d.covered]
			d.covered += 1
			// Made where the type became the interface's value, unless it's the call's types that grew.
			w.at, w.in_file, w.by = table.at, table.file, table.by
			for t in d.given do if type_size(t) > MAX_TYPE_SIZE / 2 || type_nesting(t, 0) > MAX_TYPE_NESTING / 2 do w.at, w.in_file, w.by = d.at, d.file, d.by
			if is_wire_method(d.method) {
				target := marshal_target_of(table.concrete, d.method)
				if target != nil && target.f.decl.body != nil do walk_instance(w, target.f, target.from, target.to)
			} else do walk_thunk(w, table.concrete, table.iface, d.method, d.given)
			walk_needs(w, table.name)
			added = true
		}
	}
	return added
}

// Reading a top-level `let` worked out at start. Its own value read while it's worked out is a circle of one.
@(private = "file")
walk_read_let :: proc(w: ^Concrete_Walk, b: ^Binding) {
	name, known := w.lets[b]
	if !known {
		name = fmt.aprintf("let_%d", len(w.lets_reached) + 1)
		w.lets[b] = name
		w.let_of[name] = b
		append(&w.let_work, b)
		append(&w.lets_reached, b)
	}
	if w.node == name {
		if name not_in w.needs do w.needs[name] = make([dynamic]string)
		append(&w.needs[name], name)
	}
	walk_needs(w, name)
}

// Notes that the node being walked calls this function, or uses this table or `let`. A function of the program's own is noted by its name too.
@(private = "file")
walk_needs :: proc(w: ^Concrete_Walk, name: string, f: ^Fn_Info = nil) {
	if c.started_lets == 0 || w.node == "" || w.node == name do return
	list := &w.needs[w.node]
	if list == nil {
		w.needs[w.node] = make([dynamic]string)
		list = &w.needs[w.node]
	}
	if len(list) > 0 && list[len(list) - 1] == name do return
	append(list, name)
	if f != nil && f.library == "" && !f.decl.is_generated && (f.pkg == nil || f.pkg.lib == nil) && name not_in w.node_names {
		w.node_names[name] = f.owner != nil ? fmt.aprintf("%s.%s", f.owner.name, f.name) : f.name
	}
}

// Each `let` reached needs whatever's read by anything it reaches, stopping at another `let`. One that needs itself, through whatever it calls, is
// said, naming what's in the circle and what it goes through.
@(private = "file")
walk_order_lets :: proc(w: ^Concrete_Walk) {
	if len(w.lets_reached) == 0 do return
	Step :: struct {
		let:     ^Binding,
		through: string,
	}
	direct := make(map[^Binding][dynamic]Step, context.temp_allocator)
	for b in w.lets_reached {
		start := w.lets[b]
		via := make(map[string]string, context.temp_allocator)
		via[start] = ""
		stack := make([dynamic]string, context.temp_allocator)
		found := make([dynamic]Step, context.temp_allocator)
		append(&stack, start)
		for len(stack) > 0 {
			at := pop(&stack)
			reached, any := w.needs[at]
			if !any do continue
			for next in reached {
				if next in via && next != start do continue
				if other, is_let := w.let_of[next]; is_let {
					via[next] = ""
					append(&found, Step{other, via[at]})
					continue
				}
				via[next] = via[at] != "" ? via[at] : w.node_names[next]
				append(&stack, next)
			}
		}
		direct[b] = found
	}
	Order :: struct {
		direct: ^map[^Binding][dynamic]Step,
		state:  map[^Binding]int, // 1 while its needs are being ordered first, 2 once they are
		path:   [dynamic]Step,
	}
	visit :: proc(o: ^Order, b: ^Binding) {
		switch o.state[b] {
		case 2:
			return
		case 1:
			from := 0
			for step, i in o.path do if step.let == b do from = i
			circle := o.path[from:]
			text := strings.builder_make(context.temp_allocator)
			for step, i in circle {
				next := i + 1 < len(circle) ? circle[i + 1].let : b
				if len(circle) == 1 do fmt.sbprintf(&text, "`%s` needs itself", next.name)
				else if i == 0 do fmt.sbprintf(&text, "`%s` needs `%s`", step.let.name, next.name)
				else do fmt.sbprintf(&text, ", which needs `%s`", next.name)
				for need in o.direct[step.let] {
					if need.let != next do continue
					if need.through != "" do fmt.sbprintf(&text, " (through `%s`)", need.through)
					break
				}
			}
			first := circle[0].let
			report(first.pkg.file, first.pos, first.end, strings.to_string(text), "Make one of them a function, or pass it to what needs it. Each top-level `let` is evaluated once before `main`, after the ones it needs.")
			return
		}
		o.state[b] = 1
		append(&o.path, Step{b, ""})
		for step in o.direct[b] do visit(o, step.let)
		pop(&o.path)
		o.state[b] = 2
	}
	o := Order{direct = &direct, state = make(map[^Binding]int, context.temp_allocator), path = make([dynamic]Step, context.temp_allocator)}
	for b in w.lets_reached do visit(&o, b)
}
