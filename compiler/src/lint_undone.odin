package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"

/*
`write-not-undone`: a function that has written to the database, with no transaction open, and can then return an `Err` that the program decides on, as
for a row that isn't there. Whoever called it is told that it failed, and part of it is done.

A lint can't be silenced, so nothing is said where it isn't known that all three hold:

- No transaction is open. `Stretch` has what each body calls, and `find_free` follows that from `main`. A closure that's kept, as a route's handler
  is, runs when whoever has it calls it. If anything of its type is called in a transaction, anywhere, nothing is said of it.
- It has written. `go_through` takes each body in order and keeps how things stand. A write counts once it's known to have worked, so one whose
  failure is ignored never does. One in a `db.transaction` in the same body doesn't either, as that says what belongs together.
- What it returns then is its own decision, and one it could have made before it wrote. That's an `Err` it makes, or a constraint that's broken, in
  it or in what it calls, and not that the database failed. It isn't one that depends on what the write gave, reads back what was written, was
  asked before the write as well, or comes after waiting on something else, as another server, which a transaction shouldn't be held over.
*/

// What a function does with one that it's handed.
@(private = "file")
Way :: enum {
	Here, // calls it there and then, as `xs.map` does
	Held, // calls it in a transaction that it opens
	Lent, // calls it with a connection of its own, as `pool.use` does, on which no transaction is open
	Kept, // keeps it, or hands it to something that isn't known
}

@(private = "file")
Use :: struct {
	ways: bit_set[Way],
	// For `Kept`, the types of what it's kept as. In `keep(x => f(x))` that's the closure's, as whoever has the closure is who calls `f`. It's nil
	// where `f` itself is what's kept.
	as:   []^Type,
}

// A body, of a function or a closure, or what a top-level `let` is, which is worked out as the program starts.
@(private = "file")
Stretch :: struct {
	f:        ^Fn_Info, // or the one a closure is in
	closure:  ^Expr,
	value:    ^Expr, // the `let`'s
	outer:    ^Stretch,
	file:     ^Source_File, // or nil, for a closure that's written somewhere else than what it's come across in, as a default is
	from, to: int, // where it's written there
	calls:    [dynamic]^Fn_Info,
	asks:     [dynamic]^Fn_Info, // methods called through an interface
	invokes:  [dynamic]^Type, // function values it calls that come from somewhere else
	runs:     [dynamic]Run,
	keeps:    [dynamic]Keep,
	params:   [dynamic]Run_Param,
	uses:     map[int]Use,
	read:     Fn_State,
	// Where it's come to: from `main` at all, in a transaction, by something that kept it that calls it in one, and certainly outside any.
	reached, held, kept_held, free: bool,
	is_kept:  bool,
	gone:     Fn_State, // whether `go_through` has been
	facts:    Facts,
	found:    []Found,
}

@(private = "file")
Run :: struct {
	to:  ^Stretch,
	way: Way,
}

@(private = "file")
Keep :: struct {
	to:   ^Stretch,
	type: ^Type,
}

// What's done with one of the function's own parameters.
@(private = "file")
Run_Param :: struct {
	index: int,
	use:   Use,
}

// What a call of it can do.
@(private = "file")
Facts :: struct {
	refused: []Refusal, // before it has waited on anything but the database and files
	writes:  bool, // it has written whenever it returns, or when that's `Ok`
	may:     bool, // it can write
	many:    bool, // more than one statement can
	reads:   bool, // it asks the database for something
	waits:   bool, // and it has waited then on something that a transaction shouldn't be held over
}

// Of a function that calls itself, or one too deep in what others call, nothing is known but that it could do anything.
@(private = "file")
UNKNOWN :: Facts{may = true, waits = true}

@(private = "file")
DEEPEST :: 100

// An `Err` the program decides on.
@(private = "file")
Refusal :: struct {
	what: ^Type, // the error's, or nil if that isn't known
	file: ^Source_File,
	pos:  Pos,
	end:  int,
	// Who decides on it, and by what, as `path_of` has it. Asked again with the same, it most likely says the same. A caller sees a parameter as
	// `$2`. Nothing if that isn't known.
	by:   By,
	args: []string,
}

// A function, a type's `where`, or a table's constraint, for which `args` are what its columns get.
@(private = "file")
By :: union {
	^Fn_Info,
	^Named_Info,
	Constraint,
}

@(private = "file")
Constraint :: distinct rawptr

@(private = "file")
Found :: struct {
	at:      ^Expr,
	refused: Refusal,
	wrote:   Wrote,
	ends:    bool, // it only reads, and nothing has been written after it, as in reading back what was
}

@(private = "file")
Wrote :: struct {
	at:    ^Expr, // the call that did
	given: []string, // what it was given, as `path_of` has it
	turn:  bool, // on an earlier turn of a loop
}

// How things stand somewhere in a body.
@(private = "file")
Stand :: struct {
	wrote:  [dynamic]int, // what may have been written by now, in `Pass.wrote`
	every:  bool, // something has, whichever way led here
	passed: [dynamic]Refusal, // what could have been refused before here, and wasn't
	ends:   [dynamic]int, // in `Pass.found`, those that hold only if something's written after them
	asked:  []Asked, // what was asked on the way here, the innermost last
	waited: bool, // it has waited on something else, whichever way led here
	left:   bool, // nothing goes on from here
	gave_up: bool, // as it returned an `Err`
	// The last of `Pass.waiting` on the way here, and how many of `Pass.wrote` came before it, and before the one before it.
	waiter: ^Expr,
	old, older: int,
}

// What's known of a value that's a `Result`.
@(private = "file")
Answer :: struct {
	refused: []Refusal,
	on:      []int, // the writes it depends on
	called:  ^Expr, // what it's the answer of
	wrote:   int, // one more than the write its `Ok` says worked, or 0
	writes:  bool, // as `Facts.writes`, for a transaction's
	may:     bool,
	reads:   bool,
	waits:   bool,
	is_err:  bool, // it's written out as an `Err`
	unused:  bool, // it's only asked whether it's `Ok`, not what that has
}

// What was asked on the way to a branch.
@(private = "file")
Asked :: struct {
	id:      int, // each has its own
	on:      []int, // the writes the answer depends on
	failed:  bool, // it's where `answer` was an `Err`
	answer:  Answer,
	touched: int, // `Pass.touched` as it was entered
}

@(private = "file")
Fork :: struct {
	yes, no:       Stand,
	if_yes, if_no: Asked,
}

@(private = "file")
Pass :: struct {
	u:       ^Undone,
	s:       ^Stretch,
	facts:   Facts, // all but what's refused
	refused: [dynamic]Refusal,
	wrote:   [dynamic]Wrote,
	came:    map[^Binding][]int, // the writes a name's value depends on
	held:    map[^Binding]Answer, // a `Result` with a name
	errors:  map[^Binding]Answer, // what a name for an error is the error of
	found:   [dynamic]Found,
	branches: int, // how many `Asked` there have been
	touched: int, // how often something may have been written so far
	out:     ^Stand, // where `break` and `continue` lead
	loops:   int,
	waiting: map[^Expr]bool, // the calls that wait for somebody else, as `waits_in` has them
	waits:   int, // how many of those it has come to
	returns: bool, // it has returned something other than an `Err`
	quiet:   bool, // a `defer` writes, so it may undo things itself
}

@(private = "file")
Undone :: struct {
	of_fn:      map[^Fn_Info]^Stretch,
	of_closure: map[^Expr]^Stretch,
	named:      map[^Binding]^Stretch, // a closure that's a `let`
	takes:      map[^Named_Info][dynamic]^Named_Info, // the types that are each interface
	kept:       [dynamic]Keep,
	roots:      map[string]^Binding, // the name each path begins with, as `path_of` has them
	depth:      int,
}

// `of_project` asks for what there is to say of the project's other packages too.
lint_undone :: proc(file: ^Source_File, of_project: bool) {
	main, has_main := c.root.fns["main"]
	if !has_main || main.decl.body == nil do return
	writes := false
	for pkg in c.packages {
		if pkg.lib == nil do writes ||= len(pkg.writing_queries) > 0
		// One that begins a transaction by hand is left alone, as nothing says where that ends.
		if pkg.begins_by_hand do return
	}
	if !writes do return
	u: Undone
	find_free(&u, main)
	ours := make([dynamic]^Stretch, context.temp_allocator)
	add :: proc(ours: ^[dynamic]^Stretch, s: ^Stretch, main: ^Fn_Info, file: ^Source_File, of_project: bool) {
		if !s.reached || !s.free || s.file == nil || s.file != file && !(of_project && is_users(s.file)) do return
		if s.f != nil && (s.f.decl.is_generated || rawptr(s.f.decl) in merged_sources) do return
		if s.f == main && !is_kept(s) do return // it ends the program, and says why
		append(ours, s)
	}
	for _, s in u.of_fn do add(&ours, s, main, file, of_project)
	for _, s in u.of_closure do add(&ours, s, main, file, of_project)
	// In one order, as of functions that call each other, the one that's asked after first is `UNKNOWN` to the rest.
	slice.sort_by(ours[:], proc(a, b: ^Stretch) -> bool {return a.file.path != b.file.path ? a.file.path < b.file.path : a.from < b.from})
	for s in ours {
		facts_of(&u, s)
		if len(s.found) == 0 do continue
		// A transaction shouldn't be held over a request or the like, so what's written before one is a piece of work of its own.
		waiting := waits_in(file, s.f, s.closure)
		if len(waiting) > 0 {
			s.gone = .Checking // as it was the first time, for one that calls itself
			pass_through(&u, s, waiting)
			s.gone = .Done
		}
		if len(s.found) > 0 do say_undone(s, waiting)
	}
}

@(private = "file")
is_kept :: proc(s: ^Stretch) -> bool {
	for at := s; at != nil; at = at.outer do if at.is_kept do return true
	return false
}

@(private = "file")
say_undone :: proc(s: ^Stretch, waiting: map[^Expr]bool) {
	// Types are named as they are where it's written.
	here := c.pkg
	defer c.pkg = here
	if s.f != nil do c.pkg = s.f.pkg
	first := s.found[0]
	for f in s.found do if f.at.pos.offset < first.at.pos.offset do first = f
	if first.at.pos.offset < 0 || first.at.end > len(s.file.text) do return
	names := make([dynamic]string, context.temp_allocator)
	wrote := first.wrote
	for f in s.found {
		if f.at != first.at do continue
		what := f.refused.what
		if name := what != nil && prune(what).kind != .Prim ? type_name(what) : ""; name != "" && !slice.contains(names[:], name) do append(&names, name)
		if f.wrote.at.pos.offset < wrote.at.pos.offset do wrote = f.wrote
	}
	what := len(names) == 0 || len(names) > 3 ? "an error" : fmt.tprintf("`%s`", strings.join(names[:], "` or `", context.temp_allocator))
	whose := "this closure"
	if s.closure == nil do whose = s.f.owner != nil ? fmt.tprintf("`%s.%s`", s.f.owner.name, s.f.name) : fmt.tprintf("`%s`", s.f.name)
	help := "Check for it before writing, or do it all in `db.transaction(() => { ... })`, which undoes what was written when it returns an `Err`. A write that's meant to stay can have a transaction of its own."
	for e in waiting do if e.pos.offset > wrote.at.pos.offset && e.pos.offset < first.at.end {
		help = "Check for it before writing. A write that's meant to stay can have a transaction of its own. One around all of this would be open while it waits for something else."
	}
	d := report(s.file, first.at.pos, end_on_line(s.file, first.at), fmt.aprintf("this can return %s after %s has written to the database, and nothing undoes that", what, whose), help)
	if d == nil do return
	d.lint = "write-not-undone"
	relate(d, wrote.at.pos, end_on_line(s.file, wrote.at), "what it has written by then")
	r := first.refused
	if r.file == s.file && r.pos.offset >= first.at.pos.offset && r.pos.offset < first.at.end || !is_users(r.file) do return
	relate(d, r.pos, r.end, "what's returned then", r.file == s.file ? nil : r.file)
}

@(private = "file")
end_on_line :: proc(file: ^Source_File, e: ^Expr) -> int {
	if e.pos.offset < 0 || e.end > len(file.text) do return e.end
	if line := strings.index_byte(file.text[e.pos.offset:e.end], '\n'); line >= 0 do return e.pos.offset + line
	return e.end
}

// ---- What runs where

// What `Tree_Visit` doesn't go into, as it's gone by the time that a function's lowered.
@(private = "file")
visit_left_out :: proc(v: ^Tree_Visit, e: ^Expr) -> bool {
	#partial switch x in e.v {
	case Call:
		made := call_made(x)
		if made == nil do return false
		tree_visit_expr(v, made)
	case Into_Expr:
		tree_visit_expr(v, x.base)
		tree_visit_expr(v, x.literal)
	case Path_Expr:
		for step in x.steps do tree_visit_expr(v, step.index)
	case Match_Type:
		for arm in x.arms do tree_visit_expr(v, arm.body)
	case:
		return false
	}
	v.skip = true
	return true
}

@(private = "file")
is_function :: proc(t: ^Type) -> bool {
	return t != nil && prune(t).kind == .Fn
}

opens_transaction :: proc(f: ^Fn_Info) -> bool {
	return f.name == "transaction" && f.owner != nil && is_sql_pkg(f.pkg)
}

@(private = "file")
lends_connection :: proc(f: ^Fn_Info) -> bool {
	return f.name == "use" && f.owner != nil && f.owner.name == "Pool" && is_sql_pkg(f.pkg)
}

@(private = "file")
is_query :: proc(f: ^Fn_Info) -> bool {
	return strings.has_prefix(f.name, "$sql_")
}

@(private = "file")
through_interface :: proc(f: ^Fn_Info) -> bool {
	return f.owner != nil && f.owner.kind == .Interface && f.decl.body == nil
}

// What a call of an interface's method can come to.
@(private = "file")
methods_for :: proc(u: ^Undone, f: ^Fn_Info) -> []^Fn_Info {
	out := make([dynamic]^Fn_Info, context.temp_allocator)
	for info in u.takes[f.owner] do if m, has := info.methods[f.name]; has do append(&out, m)
	return out[:]
}

@(private = "file")
stretch_of :: proc(u: ^Undone, f: ^Fn_Info) -> ^Stretch {
	f := f.taken != nil ? f.taken : f
	if s, known := u.of_fn[f]; known do return s
	s := new(Stretch)
	s.f, s.file, s.from, s.to = f, f.pkg != nil ? f.pkg.file : nil, f.decl.pos.offset, f.decl.body != nil ? f.decl.body.end : f.decl.end
	u.of_fn[f] = s
	return s
}

// A body that's being read, by `Tree_Visit`.
@(private = "file")
Reading :: struct {
	u:     ^Undone,
	s:     ^Stretch,
	named: ^Expr, // the closure that the `let` it's in gives a name
}

@(private = "file")
read_stretch :: proc(u: ^Undone, s: ^Stretch) {
	if s.read != .Unchecked do return
	s.read = .Checking
	reading := Reading{u = u, s = s}
	visit := Tree_Visit{data = &reading, expr = read_expr, stmt = read_let}
	if s.closure != nil do tree_visit_expr(&visit, s.closure.v.(Lambda).body)
	else if s.f == nil do tree_visit_expr(&visit, s.value)
	else {
		tree_visit_block(&visit, s.f.decl.body)
		for arg in s.f.decl.args do tree_visit_expr(&visit, arg.default)
	}
	s.read = .Done
}

@(private = "file")
closure_in :: proc(u: ^Undone, outer: ^Stretch, e: ^Expr) -> ^Stretch {
	if s, known := u.of_closure[e]; known do return s
	s := new(Stretch)
	s.f, s.closure, s.outer, s.from, s.to = outer.f, e, outer, e.pos.offset, e.end
	if s.from >= outer.from && s.to <= outer.to do s.file = outer.file
	u.of_closure[e] = s
	read_stretch(u, s)
	return s
}

@(private = "file")
read_let :: proc(v: ^Tree_Visit, s: ^Stmt) {
	r := (^Reading)(v.data)
	let, is_let := s.v.(Let_Stmt)
	if !is_let || let.is_var || let.value == nil do return
	if _, is_closure := let.value.v.(Lambda); !is_closure do return
	if b := c.bindings[s]; b != nil {
		r.u.named[b] = closure_in(r.u, r.s, let.value)
		r.named = let.value
	}
}

@(private = "file")
read_expr :: proc(v: ^Tree_Visit, e: ^Expr) {
	r := (^Reading)(v.data)
	if visit_left_out(v, e) do return
	#partial switch x in e.v {
	case Lambda:
		if e != r.named do hand(r, e, kept_as_it_is())
		v.skip = true
	case Ident, Field_Expr:
		if hand(r, e, kept_as_it_is()) do v.skip = true
	case Call:
		#partial switch res in e.res {
		case Res_Call:
			tree_visit_expr(v, res.receiver)
			if through_interface(res.f) do append(&r.s.asks, res.f)
			else do append(&r.s.calls, res.f)
			for slot, i in res.slots {
				if slot != nil && is_function(slot.type) && hand(r, slot, use_of(r.u, res.f, i)) do continue
				tree_visit_expr(v, slot)
			}
			v.skip = true
		case Res_Value_Call:
			if !hand(r, x.callee, Use{ways = {.Here}}) {
				append(&r.s.invokes, x.callee.type)
				tree_visit_expr(v, x.callee)
			}
			for slot in res.slots do tree_visit_expr(v, slot)
			v.skip = true
		}
	}
}

// Notes what becomes of a function here, if it's known which it is.
@(private = "file")
hand :: proc(r: ^Reading, value: ^Expr, use: Use) -> bool {
	to := function_at(r.u, r.s, value)
	if to == nil {
		local, is_local := value.res.(Res_Local)
		if !is_local || r.s.f == nil || !is_function(local.binding.type) do return false
		index, is_param := slice.linear_search(r.s.f.bindings, local.binding)
		if is_param do append(&r.s.params, Run_Param{index, use})
		return is_param
	}
	for way in use.ways do if way != .Kept do append(&r.s.runs, Run{to, way})
	for as in use.as do append(&r.s.keeps, Keep{to, as != nil ? as : value.type})
	return true
}

// The function that `value` is, written there or by its name.
@(private = "file")
function_at :: proc(u: ^Undone, s: ^Stretch, value: ^Expr) -> ^Stretch {
	if _, is_lambda := value.v.(Lambda); is_lambda do return closure_in(u, s, value)
	#partial switch res in value.res {
	case Res_Fn: return stretch_of(u, res.f)
	case Res_Local: return u.named[res.binding]
	case Res_Const:
		of := res.binding.const_value
		if of == nil && res.binding.at_start != nil do of = res.binding.at_start.value
		if of != nil do if _, is_lambda := of.v.(Lambda); is_lambda do return closure_in(u, s, of)
	}
	return nil
}

@(private = "file")
kept_as_it_is :: proc() -> Use {
	return {ways = {.Kept}, as = slice.clone([]^Type{nil})}
}

// What `f` does with the function it's handed for a parameter.
@(private = "file")
use_of :: proc(u: ^Undone, f: ^Fn_Info, index: int) -> (use: Use) {
	if opens_transaction(f) do return {ways = {.Held}}
	if lends_connection(f) do return {ways = {.Lent}}
	s := stretch_of(u, f)
	if s.f.decl.body == nil do return through_interface(f) || f.decl.is_extern ? kept_as_it_is() : Use{ways = {.Here}}
	read_stretch(u, s)
	if s.read != .Done do return kept_as_it_is()
	if index in s.uses do return s.uses[index]
	// Through its closures too, by what's done with each of them.
	around := make(map[^Stretch]Use, context.temp_allocator)
	queue := make([dynamic]^Stretch, context.temp_allocator)
	around[s] = {ways = {.Here}}
	append(&queue, s)
	for i := 0; i < len(queue); i += 1 {
		at := queue[i]
		note :: proc(around: ^map[^Stretch]Use, queue: ^[dynamic]^Stretch, to: ^Stretch, use: Use) {
			if to.closure == nil do return
			known := around[to]
			with := joined(known, use)
			if with.ways == known.ways && len(with.as) == len(known.as) do return
			around[to] = with
			append(queue, to)
		}
		for run in at.runs do note(&around, &queue, run.to, run.way == .Here ? around[at] : {ways = {run.way}})
		for keep in at.keeps do note(&around, &queue, keep.to, {ways = {.Kept}, as = slice.clone([]^Type{keep.type})})
	}
	for at, outer in around do for p in at.params do if p.index == index {
		inner := p.use
		if .Here in inner.ways do use = joined(use, outer)
		inner.ways -= {.Here}
		use = joined(use, inner)
	}
	s.uses[index] = use
	return
}

@(private = "file")
joined :: proc(a, b: Use) -> Use {
	as := slice.clone_to_dynamic(a.as)
	add: for t in b.as {
		for known in as do if known == t || known != nil && t != nil && types_equal(known, t) do continue add
		append(&as, t)
	}
	return {a.ways + b.ways, as[:]}
}

// Whether a function kept as a `kept` could be one that's called as a `called`. What isn't known to differ is taken to be the same.
@(private = "file")
could_be :: proc(kept, called: ^Type, depth := 0) -> bool {
	a, b := prune(kept), prune(called)
	if a == nil || b == nil || depth > 8 do return true
	if a.kind == .Variant do a = parent_of(a)
	if b.kind == .Variant do b = parent_of(b)
	loose :: proc(t: ^Type) -> bool {
		return t.kind == .Param || t.kind == .Var || t.kind == .Set || t.kind == .Poison || t.kind == .Never || t.kind == .Named && t.info.kind == .Interface
	}
	if loose(a) || loose(b) do return true
	if a.kind != b.kind do return false
	#partial switch a.kind {
	case .Fn:
		if len(a.params) != len(b.params) do return false
		for p, i in a.params do if !could_be(p, b.params[i], depth + 1) do return false
		return could_be(a.ret, b.ret, depth + 1)
	case .Named:
		if a.info != b.info || len(a.args) != len(b.args) do return false
		for arg, i in a.args do if !could_be(arg, b.args[i], depth + 1) do return false
		return true
	}
	return types_equal(a, b)
}

// Finds which bodies are come to from `main` with no transaction open.
@(private = "file")
find_free :: proc(u: ^Undone, main: ^Fn_Info) {
	is_one :: proc(u: ^Undone, type, of: ^Named_Info) {
		if type == nil || of == nil do return
		if of not_in u.takes do u.takes[of] = make([dynamic]^Named_Info)
		append(&u.takes[of], type)
	}
	note_types :: proc(u: ^Undone, pkg: ^Package) {
		for _, info in pkg.types {
			for of in info.conforms do if t := prune(of); t != nil do is_one(u, info, t.info)
			for each in info.listed do if t := prune(each); t != nil do is_one(u, t.info, info)
		}
	}
	if c.prelude != nil && !slice.contains(c.packages[:], c.prelude) do note_types(u, c.prelude)
	starts := make([dynamic]^Stretch, context.temp_allocator)
	for pkg in c.packages {
		note_types(u, pkg)
		if pkg.ast != nil do for d in pkg.ast.consts do if d.value != nil {
			s := new(Stretch)
			s.value, s.file, s.from, s.to = d.value, pkg.file, d.value.pos.offset, d.value.end
			append(&starts, s)
		}
	}
	for _, &types in u.takes do slice.sort_by(types[:], proc(a, b: ^Named_Info) -> bool {
		from, to := a.pkg != nil ? a.pkg.path : "", b.pkg != nil ? b.pkg.path : ""
		return from != to ? from < to : a.pos.offset != b.pos.offset ? a.pos.offset < b.pos.offset : a.name < b.name
	})

	Queue :: [dynamic]^Stretch
	reach :: proc(queue: ^Queue, s: ^Stretch) {
		if s.reached do return
		s.reached = true
		append(queue, s)
	}
	all: Queue
	for s in starts do reach(&all, s)
	reach(&all, stretch_of(u, main))
	held, free: Queue
	for i := 0; i < len(all); i += 1 {
		s := all[i]
		read_stretch(u, s)
		for f in s.calls do if !is_query(f) do reach(&all, stretch_of(u, f))
		for f in s.asks do for m in methods_for(u, f) do reach(&all, stretch_of(u, m))
		for run in s.runs {
			reach(&all, run.to)
			if run.way == .Held do append(&held, run.to)
			if run.way == .Lent do append(&free, run.to)
		}
		for keep in s.keeps {
			reach(&all, keep.to)
			keep.to.is_kept = true
			append(&u.kept, keep)
		}
	}
	// In a transaction, with every function that something kept could be.
	for i := 0; i < len(held); i += 1 {
		s := held[i]
		if s.held do continue
		s.held = true
		for f in s.calls do if !is_query(f) do append(&held, stretch_of(u, f))
		for run in s.runs do if run.way == .Here do append(&held, run.to)
		for f in s.asks do for m in methods_for(u, f) {
			stretch_of(u, m).kept_held = true
			append(&held, stretch_of(u, m))
		}
		for t in s.invokes do for keep in u.kept do if !keep.to.kept_held && could_be(keep.type, t) {
			keep.to.kept_held = true
			append(&held, keep.to)
		}
	}
	append(&free, ..starts[:])
	append(&free, stretch_of(u, main))
	for i := 0; i < len(free); i += 1 {
		s := free[i]
		if s.free do continue
		s.free = true
		for f in s.calls do if !is_query(f) do append(&free, stretch_of(u, f))
		for run in s.runs do if run.way == .Here do append(&free, run.to)
		for f in s.asks do for m in methods_for(u, f) do if to := stretch_of(u, m); !to.kept_held do append(&free, to)
		for t in s.invokes do for keep in u.kept do if !keep.to.free && !keep.to.kept_held && could_be(keep.type, t) do append(&free, keep.to)
	}
}

// ---- What each body does, in order

@(private = "file")
facts_of :: proc(u: ^Undone, s: ^Stretch) -> Facts {
	if s.gone == .Done do return s.facts
	if s.gone == .Checking || u.depth == DEEPEST do return UNKNOWN
	s.gone = .Checking
	u.depth += 1
	if s.closure == nil && s.f.decl.body == nil {
		s.facts.waits = waits_elsewhere(s.f)
	} else do s.facts = pass_through(u, s, nil)
	u.depth -= 1
	s.gone = .Done
	return s.facts
}

// What `s` does, having found what it returns after it has written.
@(private = "file")
pass_through :: proc(u: ^Undone, s: ^Stretch, waiting: map[^Expr]bool) -> Facts {
	p := Pass{u = u, s = s, waiting = waiting}
	st := Stand{asked = slice.clone([]Asked{{}})}
	if s.closure == nil do go_through(&p, &st, s.f.decl.body)
	else if block, is_block := s.closure.v.(Lambda).body.v.(Block_Expr); is_block do go_through(&p, &st, block.block)
	else do evaluate(&p, &st, s.closure.v.(Lambda).body, returns = true)
	if !st.left do end_of(&p, &st, {}, nil)
	// What a library refuses isn't the program's to have asked first.
	if is_users(s.file) do p.facts.refused = p.refused[:]
	kept := make([dynamic]Found)
	if !p.quiet do for f in p.found do if !f.ends do append(&kept, f)
	s.found = kept[:]
	return p.facts
}

// Whether what has no body here waits on something other than the database and files: another server, a process, another task or a person.
@(private = "file")
waits_elsewhere :: proc(f: ^Fn_Info) -> bool {
	if f.library == "prelude" && !f.decl.is_extern {
		owner := f.owner != nil ? f.owner.name : ""
		return owner != "fs" && gives_way(owner, f.name)
	}
	if !f.decl.is_extern do return through_interface(f)
	if f.library == "" do return f.decl.is_blocking
	if is_sql_pkg(f.pkg) do return false
	for prefix in ([]string{"sl_brotli_", "sl_gzip_", "sl_zstd_"}) do if strings.has_prefix(f.name, prefix) do return false
	return slice.contains(C_THAT_WAITS[:], c_fn_name(f))
}

@(private = "file")
copy_of :: proc(st: Stand) -> Stand {
	out := st
	out.wrote = slice.clone_to_dynamic(st.wrote[:])
	out.passed = slice.clone_to_dynamic(st.passed[:])
	out.ends = slice.clone_to_dynamic(st.ends[:])
	return out
}

// How things stand where two ways come together.
@(private = "file")
meet :: proc(a, b: Stand) -> Stand {
	// One that no way has led to yet.
	if a.asked == nil do return b
	if b.asked == nil do return a
	common := 0
	for common < min(len(a.asked), len(b.asked)) && a.asked[common].id == b.asked[common].id do common += 1
	if a.left || b.left {
		// After `if x { return Ok(1) }`, all that follows is where `x` was false. After `if x { return Err(e) }` it's the rest of the work.
		out, other := b, a
		if !a.left do out, other = a, b
		if out.left do out.gave_up = a.gave_up && b.gave_up
		else if other.gave_up do out.asked = out.asked[:common]
		return out
	}
	out := copy_of(a)
	out.asked = a.asked[:common]
	out.every, out.waited = a.every && b.every, a.waited && b.waited
	if b.old < a.old do out.waiter, out.old, out.older = b.waiter, b.old, b.older
	for w in b.wrote do if !slice.contains(out.wrote[:], w) do append(&out.wrote, w)
	for f in b.ends do if !slice.contains(out.ends[:], f) do append(&out.ends, f)
	clear(&out.passed)
	for r in a.passed do if same_refusal(r, b.passed[:]) do append(&out.passed, r)
	return out
}

@(private = "file")
same_refusal :: proc(r: Refusal, among: []Refusal) -> bool {
	if r.by == nil do return false
	search: for other in among {
		if other.by != r.by || len(other.args) != len(r.args) do continue
		for arg, i in r.args do if arg != other.args[i] do continue search
		return true
	}
	return false
}

@(private = "file")
go_through :: proc(p: ^Pass, st: ^Stand, b: ^Block, returns := false) -> (last: Answer) {
	if b == nil do return
	for s, i in b.stmts {
		if st.left do break
		last = {}
		switch v in s.v {
		case Expr_Stmt:
			last = evaluate(p, st, v.expr, returns && i == len(b.stmts) - 1, unused = i < len(b.stmts) - 1)
		case Let_Stmt:
			go_through_let(p, st, s, v)
		case Assign_Stmt:
			evaluate(p, st, v.value)
			evaluate(p, st, v.target)
			if local, is_local := v.target.res.(Res_Local); is_local {
				p.came[local.binding] = both(p.came[local.binding], came_of(p, v.value))
				delete_key(&p.held, local.binding)
			}
		case Return_Stmt:
			evaluate(p, st, v.value, returns = true)
			if v.value == nil && !st.left do end_of(p, st, {}, nil)
			st.left = true
		case Jump_Stmt:
			if p.out != nil do p.out^ = meet(p.out^, copy_of(st^))
			st.left = true
		case While_Stmt:
			// What an earlier turn wrote stays, as each turn of one is most often a round of its own: what's come in since, or the next try.
			way := fork(p, st, v.cond, v.pattern, v.let_name != "")
			saved, out := p.out, Stand{left = true}
			p.out = &out
			enter(p, &way.yes, way.if_yes)
			go_through(p, &way.yes, v.body)
			p.out = saved
			st^ = meet(way.no, meet(way.yes, out))
		case For_Stmt:
			go_through_for(p, st, s, v)
		case Defer_Stmt:
			touched := p.touched
			after := copy_of(st^)
			evaluate(p, &after, v.expr)
			if p.touched > touched do p.quiet = true
		case Assert_Stmt:
			evaluate(p, st, v.cond)
		case Scope_Stmt:
			// Its end waits for its tasks.
			go_through(p, st, v.body)
			wait(p, st)
		}
	}
	return
}

// `st` as it is in a branch.
@(private = "file")
enter :: proc(p: ^Pass, st: ^Stand, asked: Asked) {
	asked := asked
	p.branches += 1
	asked.id, asked.touched = p.branches, p.touched
	st.asked = slice.concatenate([][]Asked{st.asked, {asked}})
}

@(private = "file")
go_through_let :: proc(p: ^Pass, st: ^Stand, s: ^Stmt, v: Let_Stmt) {
	a := evaluate(p, st, v.value, unused = v.name == "_")
	a.unused ||= v.name == "_"
	came := came_of(p, v.value)
	if a.wrote > 0 do came = both(came, {a.wrote - 1})
	b := c.bindings[s]
	if v.otherwise != nil {
		empty := copy_of(st^)
		is_result := is_info(v.value.type, result_info)
		if named := c.bindings[rawptr(uintptr(s) + 1)]; named != nil && is_result do p.errors[named] = a
		enter(p, &empty, is_result ? Asked{failed = true, answer = a} : Asked{on = came})
		go_through(p, &empty, v.otherwise)
		if is_result do succeed(p, st, a)
	} else if b != nil && !v.is_var && is_info(v.value.type, result_info) do p.held[b] = a
	if b != nil do p.came[b] = came
	if pattern := let_pattern(v); pattern != nil do came_to(p, pattern, came)
}

@(private = "file")
is_info :: proc(t: ^Type, info: ^Named_Info) -> bool {
	if t == nil do return false
	of := prune(t)
	return (of.kind == .Named || of.kind == .Variant) && of.info == info
}

@(private = "file")
go_through_for :: proc(p: ^Pass, st: ^Stand, s: ^Stmt, v: For_Stmt) {
	evaluate(p, st, v.iterable)
	came := came_of(p, v.iterable)
	for key in ([]rawptr{s, rawptr(uintptr(s) + 2)}) do if b := c.bindings[key]; b != nil do p.came[b] = came
	before, waits := copy_of(st^), p.waits
	turn :: proc(p: ^Pass, st: Stand, b: ^Block) -> Stand {
		st := st
		saved, out := p.out, Stand{left = true}
		p.out = &out
		go_through(p, &st, b)
		p.out = saved
		return meet(st, out)
	}
	after := turn(p, copy_of(before), v.body)
	// Once more, for what comes after an earlier turn's writes. One over a list or the like is one piece of work, where one over what comes in,
	// as a channel's values, isn't, and nor is one that waits for somebody else.
	t := v.iterable.type != nil ? prune(v.iterable.type) : nil
	whole := t != nil && t.kind == .Named && (t.info == list_info || t.info == range_info || is_list(t.info) || is_table(t.info))
	if whole && p.loops < 3 && !after.left && p.waits == waits {
		again := copy_of(before)
		again.ends = slice.clone_to_dynamic(after.ends[:])
		for w in after.wrote {
			if slice.contains(before.wrote[:], w) do continue
			given := make([dynamic]string)
			for path in p.wrote[w].given do if !declared_in(path, s) do append(&given, path)
			append(&p.wrote, Wrote{p.wrote[w].at, given[:], true})
			append(&again.wrote, len(p.wrote) - 1)
		}
		p.loops += 1
		after = meet(after, turn(p, again, v.body))
		p.loops -= 1
	}
	st^ = meet(before, after)
}

@(private = "file")
end_of :: proc(p: ^Pass, st: ^Stand, a: Answer, at: ^Expr) {
	if at != nil do refuse(p, st, a, at)
	if !a.is_err {
		p.facts.writes = (st.every || a.wrote > 0 || a.writes) && (!p.returns || p.facts.writes)
		p.facts.waits = (st.waited || a.waits) && (!p.returns || p.facts.waits)
		p.returns = true
	}
	st.left, st.gave_up = true, a.is_err
}

// Goes through an expression in the order it's worked out. `returns` says the body returns what it comes to.
@(private = "file")
evaluate :: proc(p: ^Pass, st: ^Stand, e: ^Expr, returns := false, unused := false) -> (a: Answer) {
	if e == nil || st.left do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Dot_Name, Lambda:
	case Ident:
		if local, is_local := e.res.(Res_Local); is_local do a = p.held[local.binding]
	case String_Lit:
		for part in v.parts do evaluate(p, st, part)
	case List_Lit:
		for item in v.items do evaluate(p, st, item)
	case Field_Expr:
		evaluate(p, st, v.base)
	case Call:
		a = evaluate_call(p, st, e, v)
		if e in p.waiting {
			st.waiter, st.older, st.old = e, st.old, a.wrote > 0 ? a.wrote - 1 : len(p.wrote)
			p.waits += 1
		}
	case Record_Lit:
		for field in v.fields do if !field.from_default do evaluate(p, st, field.value)
	case With_Expr:
		evaluate(p, st, v.base)
		for field in v.fields do evaluate(p, st, field.value)
	case Into_Expr:
		evaluate(p, st, v.base)
		evaluate(p, st, v.literal)
	case Unary:
		evaluate(p, st, v.value)
	case Binary:
		if v.op == .And || v.op == .Or {
			way := fork(p, st, e)
			st^ = meet(way.yes, way.no)
			break
		}
		evaluate(p, st, v.left)
		if v.op == .Coalesce {
			other := copy_of(st^)
			evaluate(p, &other, v.right)
			st^ = meet(st^, other)
		} else do evaluate(p, st, v.right)
	case Try_Expr:
		tried := evaluate(p, st, v.value)
		tried.unused ||= unused
		refuse(p, st, tried, e)
		succeed(p, st, tried)
	case If_Expr:
		return evaluate_if(p, st, v, returns)
	case Match_Expr:
		return evaluate_match(p, st, v, returns)
	case Match_Type:
		out := Stand{left = true}
		for arm in v.arms {
			way := copy_of(st^)
			enter(p, &way, {})
			evaluate(p, &way, arm.body, returns)
			out = meet(out, way)
		}
		st^ = out
		return
	case Is_Expr:
		evaluate(p, st, v.value)
	case Block_Expr:
		return go_through(p, st, v.block, returns)
	case Range_Expr:
		evaluate(p, st, v.from)
		evaluate(p, st, v.to)
	case Index_Expr:
		evaluate(p, st, v.base)
		evaluate(p, st, v.index)
	case Path_Expr:
		for step in v.steps do evaluate(p, st, step.index)
	}
	if e.type != nil && prune(e.type).kind == .Never && !st.left do st.left, st.gave_up = true, true
	if returns && !st.left do end_of(p, st, a, e)
	return
}

@(private = "file")
evaluate_if :: proc(p: ^Pass, st: ^Stand, v: If_Expr, returns: bool) -> Answer {
	way: Fork
	if clauses := if_clauses(v); len(clauses) > 0 {
		way = fork(p, st, clauses[0].value, clauses[0].pattern)
		for clause in clauses[1:] do way = also(p, way, clause.value, clause.pattern)
	} else do way = fork(p, st, v.cond, nil, v.let_name != "")
	enter(p, &way.yes, way.if_yes)
	enter(p, &way.no, way.if_no)
	a := go_through(p, &way.yes, v.then, returns)
	b := evaluate(p, &way.no, v.otherwise, returns)
	st^ = meet(way.yes, way.no)
	return either(a, b)
}

@(private = "file")
either :: proc(a, b: Answer) -> Answer {
	return Answer{refused = slice.concatenate([][]Refusal{a.refused, b.refused}), on = both(a.on, b.on), waits = a.waits || b.waits, may = a.may || b.may}
}

// A condition that's asked once the one before it holds.
@(private = "file")
also :: proc(p: ^Pass, first: Fork, value: ^Expr, pattern: ^Pattern) -> Fork {
	first := first
	before := first.yes.asked
	enter(p, &first.yes, first.if_yes)
	next := fork(p, &first.yes, value, pattern)
	next.yes.asked, next.no.asked = before, before
	out := Fork{yes = next.yes, no = meet(first.no, next.no), if_yes = next.if_yes}
	out.if_yes.on = both(first.if_yes.on, next.if_yes.on)
	if !next.if_yes.failed && first.if_yes.failed do out.if_yes.failed, out.if_yes.answer = true, first.if_yes.answer
	out.if_no.on = both(first.if_no.on, next.if_no.on)
	return out
}

@(private = "file")
fork :: proc(p: ^Pass, st: ^Stand, cond: ^Expr, pattern: ^Pattern = nil, named := false) -> (out: Fork) {
	if pattern != nil || named do return fork_pattern(p, st, cond, pattern)
	#partial switch v in cond.v {
	case Is_Expr:
		return fork_pattern(p, st, v.value, v.pattern)
	case Unary:
		if v.op == .Not {
			way := fork(p, st, v.value)
			return {way.no, way.yes, way.if_no, way.if_yes}
		}
	case Binary:
		if v.op == .And do return also(p, fork(p, st, v.left), v.right, nil)
		if v.op == .Or {
			// Neither holds where it's false.
			first := fork(p, st, v.left)
			way := also(p, {first.no, first.yes, first.if_no, first.if_yes}, negated(v.right), nil)
			return {way.no, way.yes, way.if_no, way.if_yes}
		}
	case Call:
		if res, ok := cond.res.(Res_Call); ok && res.receiver != nil && res.f.owner == result_info && (res.f.name == "isOk" || res.f.name == "isErr") {
			a := evaluate(p, st, res.receiver)
			a.unused = true
			out.yes, out.no = copy_of(st^), copy_of(st^)
			succeed(p, &out.yes, a)
			out.if_no = {failed = true, answer = a}
			if res.f.name == "isErr" do out = {out.no, out.yes, out.if_no, out.if_yes}
			return
		}
	}
	evaluate(p, st, cond)
	out.yes, out.no = copy_of(st^), copy_of(st^)
	out.if_yes.on = came_of(p, cond)
	out.if_no.on = out.if_yes.on
	return
}

@(private = "file")
negated :: proc(e: ^Expr) -> ^Expr {
	out := new(Expr)
	out.pos, out.end, out.type, out.v = e.pos, e.end, e.type, Unary{.Not, e}
	return out
}

// `pattern` is nil for `if let x = value`, which asks whether there's a value.
@(private = "file")
fork_pattern :: proc(p: ^Pass, st: ^Stand, value: ^Expr, pattern: ^Pattern) -> (out: Fork) {
	a := evaluate(p, st, value)
	came := came_of(p, value)
	if a.wrote > 0 do came = both(came, {a.wrote - 1})
	if pattern != nil do came_to(p, pattern, came)
	out.yes, out.no = copy_of(st^), copy_of(st^)
	out.if_yes.on, out.if_no.on = came, came
	if of, is_error := error_named(p, value); is_error && pattern != nil {
		taken, rest := told_apart(p, of, pattern)
		out.if_yes, out.if_no = {failed = true, answer = taken}, {failed = true, answer = rest}
		return
	}
	if !is_info(value.type, result_info) do return
	name, inside := ctor_of(pattern)
	switch {
	case pattern == nil || name == "Ok":
		succeed(p, &out.yes, a)
		out.if_yes = {}
		out.if_no = {failed = true, answer = a}
	case name == "Err":
		a.unused = true
		taken, rest := told_apart(p, a, inside)
		out.if_yes = {failed = true, answer = taken}
		out.if_no = {}
		if takes_all(inside) do succeed(p, &out.no, a)
		else do out.if_no = {failed = true, answer = rest}
	}
	return
}

// Which `Result` it's the error of, if it's one with a name.
@(private = "file")
error_named :: proc(p: ^Pass, e: ^Expr) -> (of: Answer, is_error: bool) {
	local := e.res.(Res_Local) or_return
	return p.errors[local.binding]
}

// `Err` and `e`, for `Err(e)`.
@(private = "file")
ctor_of :: proc(pattern: ^Pattern) -> (name: string, inside: ^Pattern) {
	if pattern == nil do return
	ctor, is_ctor := pattern.v.(Pat_Ctor)
	if !is_ctor do return
	if len(ctor.parts) > 0 do name = ctor.parts[len(ctor.parts) - 1]
	if len(ctor.args) == 1 do inside = ctor.args[0]
	return
}

@(private = "file")
takes_all :: proc(pattern: ^Pattern) -> bool {
	if pattern == nil do return true
	#partial switch _ in pattern.v {
	case Pat_Wild, Pat_Bind: return true
	}
	return false
}

// What a pattern inside `Err(...)` takes of what an answer can be refused with, and what it leaves.
@(private = "file")
told_apart :: proc(p: ^Pass, a: Answer, pattern: ^Pattern) -> (taken, rest: Answer) {
	defer if b, ok := c.bindings[pattern]; ok && b != nil do p.errors[b] = taken
	if takes_all(pattern) do return a, {}
	takes :: proc(pattern: ^Pattern, what: ^Type) -> bool {
		if what == nil do return true
		t := prune(what)
		#partial switch v in pattern.v {
		case Pat_Typed:
			asked := prune(c.pattern_types[pattern])
			if asked == nil do return true
			if asked.kind == .Set {
				for m in type_members(asked) do if prune(m).info == t.info do return true
				return t.kind == .Set
			}
			return t.kind == .Set || asked.info == t.info || asked.kind == .Named && asked.info.kind == .Interface
		case Pat_Ctor:
			return v.info == nil || t.info == v.info || t.kind == .Set
		case Pat_Alt:
			for option in v.options do if takes(option, what) do return true
			return false
		}
		return true
	}
	taken, rest = a, a
	yes, no := make([dynamic]Refusal), make([dynamic]Refusal)
	for r in a.refused do if takes(pattern, r.what) do append(&yes, r)
	else do append(&no, r)
	taken.refused, rest.refused = yes[:], no[:]
	return
}

@(private = "file")
evaluate_match :: proc(p: ^Pass, st: ^Stand, v: Match_Expr, returns: bool) -> (a: Answer) {
	subject := evaluate(p, st, v.subject)
	for arm in v.arms do if name, inside := ctor_of(arm.pattern); name == "Ok" && inside != nil {
		_, subject.unused = inside.v.(Pat_Wild)
	}
	came := came_of(p, v.subject)
	if subject.wrote > 0 do came = both(came, {subject.wrote - 1})
	is_result := is_info(v.subject.type, result_info)
	left := subject
	of, is_error := error_named(p, v.subject)
	if is_error do left = of
	out := Stand{left = true}
	for arm in v.arms {
		way := copy_of(st^)
		asked := Asked{on = came}
		if arm.pattern != nil do came_to(p, arm.pattern, came)
		if is_error && arm.pattern != nil {
			taken, rest := told_apart(p, left, arm.pattern)
			asked = {failed = true, answer = taken}
			if arm.guard == nil do left = rest
		} else if is_result {
			name, inside := ctor_of(arm.pattern)
			switch name {
			case "Ok":
				succeed(p, &way, subject)
				asked = {}
			case "Err":
				taken, rest := told_apart(p, left, inside)
				asked = {failed = true, answer = taken}
				if arm.guard == nil do left = rest
			case:
				asked = {failed = true, answer = left}
			}
		}
		if arm.guard != nil {
			evaluate(p, &way, arm.guard)
			asked.on = both(asked.on, came_of(p, arm.guard))
		}
		enter(p, &way, asked)
		b := evaluate(p, &way, arm.body, returns)
		a = either(a, b)
		out = meet(out, way)
	}
	st^ = out
	return
}

@(private = "file")
evaluate_call :: proc(p: ^Pass, st: ^Stand, e: ^Expr, v: Call) -> (a: Answer) {
	if made := call_made(v); made != nil do return evaluate(p, st, made)
	#partial switch res in e.res {
	case Res_Call:
		on := evaluate(p, st, res.receiver)
		for slot in res.slots do evaluate(p, st, slot)
		return answer_of(p, st, e, res, on)
	case Res_Value_Call:
		for slot in res.slots do evaluate(p, st, slot)
		to := function_at(p.u, p.s, v.callee)
		if to == nil {
			evaluate(p, st, v.callee)
			// One of its own function's parameters is counted where it's handed over.
			local, is_local := v.callee.res.(Res_Local)
			if is_local && p.s.f != nil && slice.contains(p.s.f.bindings, local.binding) do return
			wait(p, st)
			return
		}
		return done_by(p, st, e, facts_of(p.u, to), nil, res.slots, is_info(e.type, result_info))
	case Res_Variant_Call:
		for slot in res.slots do evaluate(p, st, slot)
		if res.info == result_info && res.index < len(res.info.variants) && res.info.variants[res.index].name == "Err" {
			a = decided(p, st, e, len(res.slots) > 0 && res.slots[0] != nil ? res.slots[0].type : nil)
			a.is_err = true
		}
	case Res_Conversion:
		for arg in v.args do evaluate(p, st, arg.value)
		// `Title(text)`, whose rule can refuse it.
		if v.asks {
			args := make([dynamic]string)
			for arg in v.args do append(&args, path_of(p, arg.value))
			a.refused = slice.clone([]Refusal{{what = error_of(e.type), file = p.s.file, pos = e.pos, end = e.end, by = res.info, args = args[:]}})
			a.called = e
		}
	case:
		evaluate(p, st, v.callee)
		for arg in v.args do evaluate(p, st, arg.value)
	}
	return
}

// The answer an `Err` that's written here is.
@(private = "file")
decided :: proc(p: ^Pass, st: ^Stand, e: ^Expr, what: ^Type) -> Answer {
	// Something was written on this very way out, as a count of failed tries is, so what's in the database was thought of.
	if p.touched > st.asked[len(st.asked) - 1].touched do return {}
	#reverse for asked in st.asked do if asked.failed {
		// It says that something else failed. What that was refused with is what's decided, and nothing if it only failed.
		out := asked.answer
		out.refused, out.wrote, out.writes, out.waits = returned_as(out.refused, what), 0, false, false
		return out
	}
	r := Refusal{what = what, file = p.s.file, pos = e.pos, end = e.end}
	if p.s.closure == nil && p.s.f != nil {
		args := make([dynamic]string)
		if p.s.f.self_binding != nil do append(&args, path_of_binding(p.u, p.s.f.self_binding))
		for b in p.s.f.bindings do if !is_connection(b.type) do append(&args, path_of_binding(p.u, b))
		if !slice.contains(args[:], "") do r.by, r.args = p.s.f, args[:]
	}
	return {refused = slice.clone([]Refusal{r})}
}

// What's refused as one error and returned as another, as in `Err(e) => Err(Refused { why: "${e}" })`. A union has it as it is, and a text, as in
// `Err("${e}")`, tells of it.
@(private = "file")
returned_as :: proc(refused: []Refusal, error: ^Type) -> []Refusal {
	if error == nil || prune(error).kind == .Set || prune(error).kind == .Prim do return refused
	out := slice.clone(refused)
	for &r in out do r.what = error
	return out
}

@(private = "file")
answer_of :: proc(p: ^Pass, st: ^Stand, e: ^Expr, res: Res_Call, on: Answer) -> (a: Answer) {
	f := res.f
	is_result := is_info(e.type, result_info)
	if f.library == "prelude" && f.owner != nil && (f.owner == result_info || f.owner == option_info) {
		switch f.name {
		case "map", "ok":
			if f.owner == result_info do return on
		case "mapErr", "context":
			a = on
			a.refused = returned_as(on.refused, error_of(e.type))
			return
		case "expect":
			succeed(p, st, on)
			return
		case "orErr":
			// As `value else { return Err(error) }` is.
			empty := copy_of(st^)
			enter(p, &empty, {})
			a = decided(p, &empty, e, error_of(e.type))
			a.on = both(a.on, came_of(p, res.receiver))
			return
		}
	}
	if is_query(f) {
		facts: Facts
		write: Query_Write
		refused: [dynamic]Refusal
		if f.pkg != nil do write, facts.writes = f.pkg.writing_queries[f.name]
		facts.may, facts.reads = facts.writes, !facts.writes
		if err := error_of(e.type); err != nil {
			members := err.kind == .Set ? type_members(err) : []^Type{err}
			for broken in write.breaks do for m in members {
				t := prune(m)
				if t.kind != .Named || t.info.pkg != c.sql_pkg || t.info.name != broken.error do continue
				args := make([dynamic]string)
				for value in broken.values do append(&args, path_of(p, value))
				known := len(args) > 0 && !slice.contains(args[:], "")
				r := Refusal{what = t, file = p.s.file, pos = e.pos, end = e.end}
				if known do r.by, r.args = Constraint(broken.constraint), args[:]
				append(&refused, r)
			}
		}
		facts.refused = refused[:]
		a = done_by(p, st, e, facts, res.receiver, res.slots, is_result)
		// What's deleted isn't there to be read back.
		if a.wrote > 0 && write.deletes do p.wrote[a.wrote - 1].given = nil
		return
	}
	if opens_transaction(f) || lends_connection(f) {
		for slot in res.slots {
			if slot == nil || !is_function(slot.type) do continue
			to := function_at(p.u, p.s, slot)
			if to == nil do continue
			facts := facts_of(p.u, to)
			a = done_by(p, st, e, facts, nil, nil, is_result)
			// What's in a transaction of its own here is told apart from the rest on purpose. For whoever calls this it's written, unless it's
			// one statement, which a transaction does nothing for but say that it stays.
			if opens_transaction(f) && a.wrote > 0 do a.wrote, a.writes = 0, facts.many
		}
		return
	}
	if through_interface(f) {
		// It can be any of them, so it has written, or waited, only if every one has.
		methods := methods_for(p.u, f)
		facts := Facts{writes = len(methods) > 0, waits = true}
		for m in methods {
			of := facts_of(p.u, stretch_of(p.u, m))
			facts.writes, facts.waits = facts.writes && of.writes, facts.waits && of.waits
			facts.may, facts.many, facts.reads = facts.may || of.may, facts.many || of.many, facts.reads || of.reads
		}
		return done_by(p, st, e, facts, res.receiver, res.slots, is_result)
	}
	facts := facts_of(p.u, stretch_of(p.u, f))
	refused := slice.clone_to_dynamic(facts.refused)
	for &r in refused do r = seen_from(p, r, res)
	for slot in res.slots {
		if slot == nil || !is_function(slot.type) do continue
		if to := function_at(p.u, p.s, slot); to != nil {
			of := facts_of(p.u, to)
			facts.may ||= of.may
			// `retried(() => save(db))` passes on what it's handed.
			if is_result && !is_users(f.pkg != nil ? f.pkg.file : nil) do append(&refused, ..of.refused)
		} else do facts.waits = true
	}
	facts.refused = refused[:]
	return done_by(p, st, e, facts, res.receiver, res.slots, is_result)
}

@(private = "file")
error_of :: proc(t: ^Type) -> ^Type {
	if !is_info(t, result_info) do return nil
	of := prune(t)
	return len(of.args) == 2 ? prune(of.args[1]) : nil
}

// What a call that does this comes to. If it can't fail, it's done.
@(private = "file")
done_by :: proc(p: ^Pass, st: ^Stand, e: ^Expr, facts: Facts, receiver: ^Expr, slots: []^Expr, is_result: bool) -> (a: Answer) {
	a = {refused = facts.refused, called = e, may = facts.may, waits = facts.waits, reads = facts.reads}
	p.facts.reads ||= facts.reads
	if facts.may {
		p.touched += 1
		p.facts.may = true
		p.facts.many ||= facts.many || p.touched > 1
		for i in st.ends do p.found[i].ends = false
		clear(&st.ends)
	}
	if facts.writes {
		given := make([dynamic]string)
		if receiver != nil do paths_in(p, receiver, &given)
		// `self.db.sql { ... }` is `self`'s.
		if of, is_field := receiver_field(receiver); is_field do paths_in(p, of, &given)
		for slot in slots do if slot != nil do paths_in(p, slot, &given)
		append(&p.wrote, Wrote{at = e, given = given[:]})
		a.wrote = len(p.wrote)
	}
	if !is_result do succeed(p, st, a)
	return
}

@(private = "file")
receiver_field :: proc(receiver: ^Expr) -> (of: ^Expr, is_field: bool) {
	if receiver == nil || !is_connection(receiver.type) do return
	field := receiver.v.(Field_Expr) or_return
	return field.base, field.base != nil
}

@(private = "file")
wait :: proc(p: ^Pass, st: ^Stand) {
	clear(&st.wrote)
	st.waited = true
}

// It was `Ok`.
@(private = "file")
succeed :: proc(p: ^Pass, st: ^Stand, a: Answer) {
	if a.waits do wait(p, st)
	if a.wrote > 0 {
		if !slice.contains(st.wrote[:], a.wrote - 1) do append(&st.wrote, a.wrote - 1)
		st.every = true
	}
	if a.writes do st.every = true
	for r in a.refused do if r.by != nil do append(&st.passed, r)
}

// It's returned if it's an `Err`.
@(private = "file")
refuse :: proc(p: ^Pass, st: ^Stand, a: Answer, at: ^Expr) {
	if !st.waited do for r in a.refused do if len(p.refused) < 64 {
		seen := seen_outside(p, r)
		known := same_refusal(seen, p.refused[:])
		for other in p.refused do known ||= other.pos == seen.pos && other.file == seen.file && other.what == seen.what
		if !known do append(&p.refused, seen)
	}
	// What waits can be refused by whom it asks, or before it has asked.
	old := st.waiter != nil && a.called == st.waiter ? st.older : st.old
	for r in a.refused {
		if same_refusal(r, st.passed[:]) do continue
		next: for w in st.wrote {
			if w < old do continue
			wrote := p.wrote[w]
			if slice.contains(a.on, w) do continue
			for asked in st.asked do if slice.contains(asked.on, w) do continue next
			if reads_back(p, w, a, r) do continue
			// The same call on the turn before, which was one piece of work, as this is another.
			if wrote.turn && wrote.at == a.called do continue
			append(&p.found, Found{at, r, wrote, a.called != nil && a.wrote == 0 && !a.writes && !a.unused && !gives_nothing(a.called)})
			if p.found[len(p.found) - 1].ends do append(&st.ends, len(p.found) - 1)
		}
	}
}

@(private = "file")
gives_nothing :: proc(e: ^Expr) -> bool {
	return is_info(e.type, result_info) && len(prune(e.type).args) > 0 && prune(prune(e.type).args[0]).kind == .Void
}

// The writes that what `e` comes to depends on.
@(private = "file")
came_of :: proc(p: ^Pass, e: ^Expr) -> []int {
	Coming :: struct {
		p:   ^Pass,
		out: [dynamic]int,
	}
	coming := Coming{p = p}
	visit := Tree_Visit{data = &coming, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		coming := (^Coming)(v.data)
		if local, is_local := e.res.(Res_Local); is_local do for w in coming.p.came[local.binding] do if !slice.contains(coming.out[:], w) do append(&coming.out, w)
		if _, is_call := e.v.(Call); is_call do for wrote, w in coming.p.wrote do if wrote.at == e && !slice.contains(coming.out[:], w) do append(&coming.out, w)
		visit_left_out(v, e)
	}}
	tree_visit_expr(&visit, e)
	return coming.out[:]
}

@(private = "file")
both :: proc(a, b: []int) -> []int {
	if len(a) == 0 do return b
	if len(b) == 0 do return a
	out := slice.clone_to_dynamic(a)
	for w in b do if !slice.contains(a, w) do append(&out, w)
	return out[:]
}

// Each name a pattern gives, whose value depends on what it's matched with.
@(private = "file")
came_to :: proc(p: ^Pass, pattern: ^Pattern, came: []int) {
	if b, ok := c.bindings[pattern]; ok && b != nil do p.came[b] = came
	#partial switch v in pattern.v {
	case Pat_Ctor:
		for arg in v.args do came_to(p, arg, came)
		for &field in v.fields {
			if field.pattern != nil do came_to(p, field.pattern, came)
			else if b, ok := c.bindings[&field]; ok && b != nil do p.came[b] = came
		}
	case Pat_Alt:
		for option in v.options do came_to(p, option, came)
	}
}

// ---- What's been asked before

// `task.id` as a text that's the same wherever it's the same value, or nothing if that isn't known. A name begins with where its binding is.
@(private = "file")
path_of :: proc(p: ^Pass, e: ^Expr) -> string {
	#partial switch v in e.v {
	case Ident:
		if local, is_local := e.res.(Res_Local); is_local do return path_of_binding(p.u, local.binding)
	case Field_Expr:
		if field_optional(v) || v.base == nil do return ""
		if base := path_of(p, v.base); base != "" do return fmt.aprintf("%s.%s", base, v.name)
	case Int_Lit: return fmt.aprintf("=%s", v.text)
	case Bool_Lit: return v.value ? "=true" : "=false"
	case String_Lit: if len(v.parts) == 0 do return fmt.aprintf("=\"%s\"", strings.concatenate(v.segments, context.temp_allocator))
	}
	return ""
}

@(private = "file")
path_of_binding :: proc(u: ^Undone, b: ^Binding) -> string {
	if b.assigned do return ""
	path := fmt.aprintf("#%d/%d", b.pos.offset, b.id)
	u.roots[path] = b
	return path
}

@(private = "file")
declared_in :: proc(path: string, s: ^Stmt) -> bool {
	if !strings.has_prefix(path, "#") do return false
	at := 0
	for ch in path[1:] {
		if ch < '0' || ch > '9' do break
		at = at * 10 + int(ch - '0')
	}
	return at >= s.pos.offset && at < s.end
}

// Every value an expression is made of, as `path_of` has them.
@(private = "file")
paths_in :: proc(p: ^Pass, e: ^Expr, out: ^[dynamic]string) {
	Paths :: struct {
		p:   ^Pass,
		out: ^[dynamic]string,
	}
	paths := Paths{p, out}
	visit := Tree_Visit{data = &paths, expr = proc(v: ^Tree_Visit, e: ^Expr) {
		paths := (^Paths)(v.data)
		if path := path_of(paths.p, e); path != "" {
			append(paths.out, path)
			v.skip = true
		} else do visit_left_out(v, e)
	}}
	tree_visit_expr(&visit, e)
}

// Whether what's asked is only of what a write was given, or what came of it, as reading back the row that it made.
@(private = "file")
reads_back :: proc(p: ^Pass, w: int, a: Answer, r: Refusal) -> bool {
	#partial switch by in r.by {
	case Constraint:
		// A foreign key to the row that was written, as an order's line has.
		return all_known(p, w, r.args)
	case ^Fn_Info:
		facts := facts_of(p.u, stretch_of(p.u, by))
		return facts.reads && !facts.may && all_known(p, w, r.args)
	}
	if a.called == nil || a.may || !a.reads do return false
	res, is_call := a.called.res.(Res_Call)
	if !is_call do return false
	paths := make([dynamic]string, context.temp_allocator)
	given := slice.concatenate([][]^Expr{{res.receiver}, res.slots}, context.temp_allocator)
	came := false
	for e in given {
		if e == nil || is_connection(e.type) do continue
		if slice.contains(came_of(p, e), w) {
			came = true
			continue
		}
		before := len(paths)
		paths_in(p, e, &paths)
		if len(paths) == before do return false
	}
	return came && len(paths) == 0 || all_known(p, w, paths[:])
}

@(private = "file")
all_known :: proc(p: ^Pass, w: int, paths: []string) -> bool {
	any := false
	search: for path in paths {
		if strings.has_prefix(path, "=") do continue
		any = true
		for given in p.wrote[w].given do if given == path || strings.has_prefix(path, given) && path[len(given)] == '.' do continue search
		root := path
		if dot := strings.index_byte(path, '.'); dot >= 0 do root = path[:dot]
		if b := p.u.roots[root]; b != nil && slice.contains(p.came[b], w) do continue
		return false
	}
	return any
}

@(private = "file")
is_connection :: proc(t: ^Type) -> bool {
	if t == nil do return false
	of := prune(t)
	return of.kind == .Named && (of.info.database != nil || is_sql_pkg(of.info.pkg) && (of.info.name == "Db" || of.info.name == "Pool"))
}

// A refusal of what's called by `res`, as it is here.
@(private = "file")
seen_from :: proc(p: ^Pass, r: Refusal, res: Res_Call) -> Refusal {
	r := r
	if r.by == nil do return r
	args := make([]string, len(r.args))
	for arg, i in r.args {
		args[i] = arg
		if !strings.has_prefix(arg, "$") do continue
		rest := ""
		index := arg[1:]
		if dot := strings.index_byte(index, '.'); dot >= 0 do index, rest = index[:dot], index[dot:]
		given: ^Expr
		if index == "self" do given = res.receiver
		else {
			at := 0
			for ch in index do at = at * 10 + int(ch - '0')
			if at < len(res.slots) do given = res.slots[at]
		}
		path := given != nil ? path_of(p, given) : ""
		if path == "" {
			r.by, r.args = nil, nil
			return r
		}
		args[i] = strings.concatenate({path, rest})
	}
	r.args = args
	return r
}

// A refusal here, as a caller sees it.
@(private = "file")
seen_outside :: proc(p: ^Pass, r: Refusal) -> Refusal {
	r := r
	if r.by == nil || p.s.f == nil || p.s.closure != nil do return r
	args := make([]string, len(r.args))
	for arg, i in r.args {
		args[i] = arg
		if !strings.has_prefix(arg, "#") do continue
		root, rest := arg, ""
		if dot := strings.index_byte(arg, '.'); dot >= 0 do root, rest = arg[:dot], arg[dot:]
		found := ""
		if p.s.f.self_binding != nil && path_of_binding(p.u, p.s.f.self_binding) == root do found = "$self"
		for b, j in p.s.f.bindings do if path_of_binding(p.u, b) == root do found = fmt.aprintf("$%d", j)
		if found == "" {
			r.by, r.args = nil, nil
			return r
		}
		args[i] = strings.concatenate({found, rest})
	}
	r.args = args
	return r
}

// What a query that writes does, which only a lint keeps.
Query_Write :: struct {
	deletes: bool, // and does nothing else
	breaks:  []Query_Break,
}

// A constraint that it can break.
Query_Break :: struct {
	error:      string, // as `UniqueViolation`
	constraint: rawptr,
	values:     []^Expr, // what the program gives its columns, or nothing if that isn't known
}
