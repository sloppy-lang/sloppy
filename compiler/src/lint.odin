package sloppy

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import sql "../sql"

// `sloppy lint`: what a program that checks most likely didn't mean. The checker has no warnings, so this only finds what's allowed but nearly never
// wanted: something nothing uses, code that can't run, and an expression that says less than it seems to. Each finding has a name, for readers of `--machine`,
// and says what to write, as an error does. A rule that would often misjudge what was meant doesn't belong here, as there's no way to silence one.
//
// It reads the tree the checker left, with every expression's type on it, and, for what's unused, the same index of names that `references` reads.

@(private = "file")
Lint :: struct {
	pkg:   ^Package,
	file:  ^Source_File,
	index: ^Index,
	rule:  ^Type_Decl, // the type whose `where` is being looked at
	asked: ^Expr, // the owner of the member being looked at, as `self.value` is in `self.value.length`
	// In a match arm's guard: the name its pattern binds a violation's `constraint` to, as `Err(UniqueViolation { constraint, .. })` does,
	// and that violation's type.
	constraint_name: string,
	violation:       ^Named_Info,
}

// Set before checking a program that `lint_program` will look at, so what only a lint reads is kept as it's checked: see `writes_fit_rules`.
// A build, `check` and `test` leave it unset and do none of it.
linting: bool

start_linting :: proc() {
	linting = true
	sql.keep_writes = true
}

// Lints a program that checked with no errors, reporting each finding as the checker reports an error, with `lint` set to the rule's name.
// They're all in its own package, but for what only the whole program can tell of the project's others, which `of_project` asks for too.
lint_program :: proc(file: ^Source_File, of_project := false) -> int {
	pkg := c.root
	if pkg == nil || pkg.ast == nil || pkg.file != file do return 0
	before := len(file.diagnostics)
	index: Index
	walk_package(&index, pkg)
	l := Lint{pkg = pkg, file = file, index = &index}
	lint_unused(&l)
	for d in pkg.ast.fns {
		if !has_written_body(&l, d) do continue
		lint_block(&l, d.body)
	}
	for d in pkg.ast.tests do lint_block(&l, d.body)
	lint_constraint_overlaps(&l)
	// A `where` is written by hand, though the function made from it isn't.
	for d in pkg.ast.types {
		if d.rule == nil || d.is_generated || !is_written(d, d.pos) do continue
		l.rule = d
		lint_expr(&l, d.rule)
		l.rule = nil
	}
	for d in pkg.ast.consts {
		if d.value != nil && is_written(d, d.pos) do lint_expr(&l, d.value)
	}
	// What's known of its queries once they're lowered, as a filter by a currency that no index starts with.
	// One of a type's values written as it is to a column is said once, at the first place in this file, with how many others write it so and
	// where, as a cast is one statement's.
	said := make(map[string]bool, context.temp_allocator)
	for q in pkg.sql_lints {
		if q.file != file || q.db != "" && query_database(pkg, q.query) != q.db do continue
		message := q.message
		others := make([dynamic]Sql_Lint, context.temp_allocator)
		if q.once != "" {
			if q.once in said do continue
			said[q.once] = true
			for other in pkg.sql_lints do if other.once == q.once && (other.file != q.file || other.pos.offset != q.pos.offset) && (other.db == "" || query_database(pkg, other.query) == other.db) do append(&others, other)
			if len(others) > 0 do message = fmt.aprintf("%s; it's written so in %d more %s", message, len(others), len(others) == 1 ? "place" : "places")
		}
		d := found(&l, q.rule, q.pos, q.end, message, q.help)
		for place in q.related do relate(d, place.pos, place.end, place.label, place.file)
		for other in others do relate(d, other.pos, other.end, "written so here too", other.file == file ? nil : other.file)
	}
	lint_undone(file, of_project)
	lint_waits(file, of_project)
	return len(file.diagnostics) - before
}

// The key of the database a query is on, as its errors are kept under (see `query_not_on`), where a package has more than one, or "".
@(private = "file")
query_database :: proc(pkg: ^Package, id: int) -> string {
	for q in pkg.ast.sql.queries {
		if q.id != id do continue
		call, is_call := q.call.v.(Call)
		if !is_call || call.callee == nil do return ""
		method, is_method := call.callee.v.(Field_Expr)
		if !is_method || method.base == nil || method.base.type == nil do return ""
		receiver := prune(method.base.type)
		if receiver.kind != .Named do return ""
		return receiver.info.pkg == pkg || is_sql_pkg(receiver.info.pkg) ? receiver.info.name : database_key(receiver.info.pkg, receiver.info.name)
	}
	return ""
}

// Whether this declaration was written in this package's files, rather than made from a query or a `where`.
@(private = "file")
is_written :: proc(decl: rawptr, pos: Pos) -> bool {
	if _, merged := merged_sources[decl]; merged do return false
	return pos.offset >= 0
}

// A function made for a `Marshal` type, or from a `where`, sits at the type's own position, with no `{` of its own after its name.
@(private = "file")
has_written_body :: proc(l: ^Lint, d: ^Fn_Decl) -> bool {
	if d.body == nil || d.is_generated || !is_written(d, d.pos) || strings.has_prefix(d.name, "$") do return false
	at := d.body.pos.offset
	return at > d.pos.offset && at < len(l.file.text) && l.file.text[at] == '{'
}

@(private = "file")
found :: proc(l: ^Lint, rule: string, pos: Pos, end: int, message: string, help: string) -> ^Diagnostic {
	if pos.offset < 0 || end > len(l.file.text) do return nil
	d := report(l.file, pos, end, message, help)
	if d != nil do d.lint = rule
	return d
}

@(private = "file")
text_of_span :: proc(l: ^Lint, from, to: int) -> string {
	if from < 0 || to > len(l.file.text) || from >= to do return ""
	return l.file.text[from:to]
}

// An expression's source text, with line breaks and indentation collapsed to one space, so two can be compared.
@(private = "file")
source_of :: proc(l: ^Lint, e: ^Expr) -> string {
	if e == nil do return ""
	return strings.join(strings.fields(text_of_span(l, e.pos.offset, e.end), context.temp_allocator), " ", context.temp_allocator)
}

// Evaluating it twice gives the same result and has no other effect: names, fields, literals and expressions built from those.
@(private = "file")
is_plain :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Ident, Int_Lit, Float_Lit, Char_Lit, Bool_Lit: return true
	case String_Lit:
		for part in v.parts do if !is_plain(part) do return false
		return true
	case Field_Expr: return is_plain(v.base)
	case Index_Expr: return is_plain(v.base) && is_plain(v.index)
	case Unary: return is_plain(v.value)
	case Binary: return is_plain(v.left) && is_plain(v.right)
	}
	return false
}

@(private = "file")
is_type :: proc(e: ^Expr, t: ^Type) -> bool {
	return e != nil && e.type != nil && prune(e.type) == t
}

@(private = "file")
is_float :: proc(e: ^Expr) -> bool {
	if e == nil || e.type == nil do return false
	t := prune(e.type)
	return t.kind == .Prim && (t.prim == .Float || t.prim == .F32) || t.kind == .Var && t.literal == .Float
}

@(private = "file")
op_text :: proc(op: Binary_Op) -> string {
	#partial switch op {
	case .Eq: return "=="
	case .Ne: return "!="
	case .Lt: return "<"
	case .Gt: return ">"
	case .Le: return "<="
	case .Ge: return ">="
	case .And: return "&&"
	case .Or: return "||"
	case .Coalesce: return "??"
	}
	return ""
}

@(private = "file")
lint_block :: proc(l: ^Lint, b: ^Block) {
	if b == nil do return
	said := false
	for s, i in b.stmts {
		lint_stmt(l, s)
		if said || i + 1 >= len(b.stmts) || !always_leaves(s) do continue
		next := b.stmts[i + 1]
		d := found(l, "unreachable", next.pos, line_end(l, next.pos.offset), "this never runs, as what's before it always leaves", "Take it out, or move it to before that.")
		relate(d, s.pos, line_end(l, s.pos.offset), "what always leaves")
		said = true
	}
}

// The end of this line, so only one line of something long is marked.
@(private = "file")
line_end :: proc(l: ^Lint, from: int) -> int {
	at := from
	for at < len(l.file.text) && l.file.text[at] != '\n' do at += 1
	return at
}

// A statement after which nothing in its block can run. `provide` isn't one: it comes back once its fixture is done with,
// which is when code after it would run, if a fixture could have any.
@(private = "file")
always_leaves :: proc(s: ^Stmt) -> bool {
	#partial switch v in s.v {
	case Return_Stmt: return !v.is_provide
	case Jump_Stmt: return true
	case Expr_Stmt: return v.expr != nil && v.expr.type != nil && prune(v.expr.type).kind == .Never
	}
	return false
}

@(private = "file")
lint_stmt :: proc(l: ^Lint, s: ^Stmt) {
	if s == nil do return
	switch v in s.v {
	case Let_Stmt:
		lint_expr(l, v.value)
		lint_block(l, v.otherwise)
		if v.is_var && let_pattern(v) == nil {
			if b, known := c.bindings[rawptr(s)]; known && b != nil && !b.assigned && !b.boxed {
				d := found(l, "var-never-changed", v.name_pos, v.name_end, fmt.aprintf("`%s` is a `var`, and nothing gives it another value", v.name), "Write `let`.")
				if text_of_span(l, s.pos.offset, s.pos.offset + 4) == "var " do fixed(d, s.pos.offset, s.pos.offset + 3, "let")
			}
		}
	case Assign_Stmt:
		lint_expr(l, v.target)
		lint_expr(l, v.value)
		if v.op == .Set && is_plain(v.target) && source_of(l, v.target) == source_of(l, v.value) && source_of(l, v.target) != "" {
			found(l, "self-assign", s.pos, s.end, fmt.aprintf("this gives `%s` the value it already has", source_of(l, v.target)), "Take it out, or put what was meant on one side.")
		}
	case Expr_Stmt:
		lint_expr(l, v.expr)
	case Return_Stmt:
		lint_expr(l, v.value)
	case Jump_Stmt:
	case While_Stmt:
		lint_expr(l, v.cond)
		lint_block(l, v.body)
		if lit, is_lit := v.cond.v.(Bool_Lit); is_lit && !lit.value && v.pattern == nil && v.let_name == "" {
			found(l, "constant-condition", v.cond.pos, v.cond.end, "this is never true, so the loop never runs", "Take the loop out.")
		}
		lint_runs_once(l, s, v.body)
	case For_Stmt:
		lint_expr(l, v.iterable)
		lint_block(l, v.body)
		if !for_is_inline(v) do lint_runs_once(l, s, v.body)
	case Defer_Stmt:
		lint_expr(l, v.expr)
	case Assert_Stmt:
		lint_expr(l, v.cond)
	case Scope_Stmt:
		lint_block(l, v.body)
	}
}

// A loop whose body always ends by leaving it, with no `continue` to go round again: it's really an `if`.
@(private = "file")
lint_runs_once :: proc(l: ^Lint, s: ^Stmt, body: ^Block) {
	if body == nil || len(body.stmts) == 0 do return
	last := body.stmts[len(body.stmts) - 1]
	leaves := false
	#partial switch v in last.v {
	case Return_Stmt: leaves = !v.is_provide && !v.is_skip
	case Jump_Stmt: leaves = !v.is_continue
	}
	if !leaves || block_continues(body) do return
	found(l, "loop-once", s.pos, line_end(l, s.pos.offset), "this loop never goes round again, as its body always ends by leaving it", "Write an `if`, or for the first of a list, `xs.first()`.")
}

// Whether a `continue` here repeats the loop this is the body of. One in an inner loop or a closure belongs to that instead.
@(private = "file")
block_continues :: proc(b: ^Block) -> bool {
	if b == nil do return false
	for s in b.stmts {
		#partial switch v in s.v {
		case Jump_Stmt:
			if v.is_continue do return true
		case Expr_Stmt:
			if expr_continues(v.expr) do return true
		case Let_Stmt:
			if expr_continues(v.value) || block_continues(v.otherwise) do return true
		case Assign_Stmt:
			if expr_continues(v.value) do return true
		case Return_Stmt:
			if expr_continues(v.value) do return true
		case Scope_Stmt:
			if block_continues(v.body) do return true
		}
	}
	return false
}

@(private = "file")
expr_continues :: proc(e: ^Expr) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case If_Expr: return block_continues(v.then) || expr_continues(v.otherwise)
	case Block_Expr: return block_continues(v.block)
	case Match_Expr:
		for arm in v.arms do if expr_continues(arm.body) do return true
	case Try_Expr: return expr_continues(v.value)
	}
	return false
}

@(private = "file")
lint_expr :: proc(l: ^Lint, e: ^Expr) {
	if e == nil do return
	switch v in e.v {
	case Int_Lit, Char_Lit, Float_Lit, Bool_Lit, Ident, Dot_Name, Match_Type:
	case String_Lit:
		for part in v.parts do lint_expr(l, part)
	case List_Lit:
		for item in v.items do lint_expr(l, item)
	case Field_Expr:
		asked := l.asked
		l.asked = v.base
		lint_expr(l, v.base)
		l.asked = asked
		lint_held(l, e, v)
	case Call:
		lint_expr(l, v.callee)
		for arg in v.args do lint_expr(l, arg.value)
		lint_expr(l, call_trailing(v))
		lint_call(l, e, v)
	case Record_Lit:
		for field in v.fields do if !field.from_default do lint_expr(l, field.value)
	case With_Expr:
		lint_expr(l, v.base)
		for field in v.fields do lint_expr(l, field.value)
	case Into_Expr:
		lint_expr(l, v.base)
		lint_expr(l, v.literal)
	case Lambda:
		lint_expr(l, v.body)
	case Binary:
		lint_expr(l, v.left)
		lint_expr(l, v.right)
		lint_binary(l, e, v)
	case Unary:
		lint_expr(l, v.value)
		if inner, twice := v.value.v.(Unary); twice && v.op == .Not && inner.op == .Not && e.pos.offset < v.value.pos.offset {
			d := found(l, "double-not", e.pos, e.end, "`!!` returns what it was given", fmt.aprintf("Write `%s`.", source_of(l, inner.value)))
			fixed(d, e.pos.offset, inner.value.pos.offset, "")
		}
	case Try_Expr:
		lint_expr(l, v.value)
	case If_Expr:
		lint_if(l, e, v, false)
	case Match_Expr:
		lint_expr(l, v.subject)
		for arm in v.arms {
			l.constraint_name, l.violation = constraint_bound(arm.pattern)
			lint_expr(l, arm.guard)
			l.constraint_name, l.violation = "", nil
			lint_expr(l, arm.body)
		}
	case Is_Expr:
		lint_expr(l, v.value)
	case Block_Expr:
		lint_block(l, v.block)
	case Range_Expr:
		lint_expr(l, v.from)
		lint_expr(l, v.to)
	case Index_Expr:
		lint_expr(l, v.base)
		lint_expr(l, v.index)
	case Path_Expr:
		for s in v.steps do lint_expr(l, s.index)
	}
}

// `self.value` in the rule of a one-value type, where `self` is already what it holds. The type's own name for it, as in `self.years`, says
// something, so that's left alone. And `self.name` is the type's own `name` before the held value's, which is worth pointing out when both have one.
@(private = "file")
lint_held :: proc(l: ^Lint, e: ^Expr, v: Field_Expr) {
	if v.base == nil || v.base.type == nil || field_optional(v) do return
	t := prune(v.base.type)
	if !is_one_value(t) || t.info.type_decl == nil do return
	d := t.info.type_decl
	self, is_name := v.base.v.(Ident)
	in_rule := l.rule == d && is_name && self.name == "self"
	if in_rule && d.held_name == "" && v.name == "value" && l.asked != e {
		found_fix := found(l, "rule-self", v.name_pos, v.name_end, fmt.aprintf("`self` is already what `%s` holds in its rule, so `.value` says nothing more", d.name), "Write `self`.")
		fixed(found_fix, v.base.end, v.name_end, "")
		return
	}
	if !in_rule || is_held_name(d, v.name) do return
	held := prune(t.info.base)
	_, has_field := find_field(held, v.name)
	has_method := false
	if held.kind == .Prim || held.kind == .Named {
		m, has := held.info.methods[v.name]
		has_method = has && m.has_self
	}
	if !has_field && !has_method do return
	found(l, "rule-own-member", v.name_pos, v.name_end, fmt.aprintf("`self.%s` in this rule is `%s.%s`, and not the `%s` of the `%s` it holds", v.name, d.name, v.name, v.name, type_name(held)), fmt.aprintf("Write `self.%s.%s` for the one of what it holds, or give `%s.%s` another name.", held_name(d), v.name, d.name, v.name))
}

@(private = "file")
lint_binary :: proc(l: ^Lint, e: ^Expr, v: Binary) {
	op := op_text(v.op)
	if op == "" do return
	if v.op == .Eq || v.op == .Ne do lint_constraint_kind(l, e, v)
	// `ok == true` on a `bool`. On a `bool?` it means something, as `None` is neither.
	if v.op == .Eq || v.op == .Ne {
		for side, i in ([2]^Expr{v.left, v.right}) {
			lit, is_lit := side.v.(Bool_Lit)
			other := i == 0 ? v.right : v.left
			if !is_lit || !is_type(other, t_bool) || !is_type(side, t_bool) do continue
			if _, both := other.v.(Bool_Lit); both do continue
			asked := source_of(l, other)
			if asked == "" do continue
			_, simple := other.v.(Ident)
			_, field := other.v.(Field_Expr)
			_, call := other.v.(Call)
			negated := simple || field || call ? fmt.aprintf("!%s", asked) : fmt.aprintf("!(%s)", asked)
			instead := lit.value == (v.op == .Eq) ? asked : negated
			d := found(l, "bool-compare", e.pos, e.end, fmt.aprintf("`%s` is a `bool` already, so comparing it with `%s` says nothing more", asked, lit.value ? "true" : "false"), fmt.aprintf("Write `%s`.", instead))
			fixed(d, e.pos.offset, e.end, instead)
			return
		}
	}
	left, right := source_of(l, v.left), source_of(l, v.right)
	if left == "" || left != right || !is_plain(v.left) || !is_plain(v.right) do return
	// On a float, `x != x` asks whether it's NaN.
	if is_float(v.left) do return
	// `'a' == 'a'` is someone trying it out; there's no other side it could have been meant to be.
	#partial switch _ in v.left.v {
	case Int_Lit, Char_Lit, Bool_Lit, String_Lit, Float_Lit: return
	}
	help := ""
	#partial switch v.op {
	case .Eq, .Le, .Ge: help = "It's always true. One side was meant to be something else."
	case .Ne, .Lt, .Gt: help = "It's always false. One side was meant to be something else."
	case: help = fmt.aprintf("Write `%s`, or what the other side was meant to be.", left)
	}
	found(l, "same-operands", e.pos, e.end, fmt.aprintf("both sides of this `%s` are `%s`", op, left), help)
}

// `.get("/users/me", ...)` after `.get("/users/:id", ...)` on an `http` app, which answers every request the later one could, as the first route that
// matches wins. Only patterns written out are compared, along one chain of calls.
@(private = "file")
lint_route :: proc(l: ^Lint, e: ^Expr, v: Call) {
	method, pattern, at_pattern, ok := route_written(v)
	if !ok do return
	callee := v.callee.v.(Field_Expr)
	for at := callee.base; at != nil; {
		call, is_call := at.v.(Call)
		if !is_call do return
		inner, is_method := call.callee.v.(Field_Expr)
		if !is_method do return
		if m, earlier, _, written := route_written(call); written && m == method && route_covers(earlier, pattern) {
			found(l, "route-never-runs", at_pattern.pos, at_pattern.end, fmt.aprintf("`%s %s` never runs, as `%s %s` is added first and takes every path it does", method, pattern, method, earlier), fmt.aprintf("Add the route for `%s` before the one for `%s`, so it's tried first.", pattern, earlier))
			return
		}
		at = inner.base
	}
}

// A route added on an `http.App`, `Api` or `Group` with its method and pattern written out, as `.get("/users/:id", ...)` or `.route("GET", "/users", ...)`.
@(private = "file")
route_written :: proc(v: Call) -> (method: string, pattern: string, at: ^Expr, ok: bool) {
	callee, is_method := v.callee.v.(Field_Expr)
	if !is_method || callee.base == nil || callee.base.type == nil do return
	t := prune(callee.base.type)
	if t.kind != .Named || t.info == nil || t.info.pkg == nil || t.info.pkg.lib == nil || t.info.pkg.lib.name != "http" do return
	if t.info.name != "App" && t.info.name != "Api" && t.info.name != "Group" do return
	written :: proc(v: Call, at: int) -> (string, ^Expr, bool) {
		if at >= len(v.args) || v.args[at].name != "" do return "", nil, false
		s, is_text := v.args[at].value.v.(String_Lit)
		if !is_text || len(s.parts) != 0 do return "", nil, false
		return strings.concatenate(s.segments, context.temp_allocator), v.args[at].value, true
	}
	switch callee.name {
	case "get", "post", "put", "patch", "delete":
		pattern, at, ok = written(v, 0)
		method = strings.to_upper(callee.name, context.temp_allocator)
	case "route":
		method, _, ok = written(v, 0)
		if ok do pattern, at, ok = written(v, 1)
	}
	return
}

// Whether every path `later` takes is taken by `earlier` too, through a `:name` of its where `later` has a part written out. A `*` is left out, as `static`
// adds one that passes on what it has no file for.
@(private = "file")
route_covers :: proc(earlier, later: string) -> bool {
	a := strings.split(earlier, "/", context.temp_allocator)
	b := strings.split(later, "/", context.temp_allocator)
	if len(a) != len(b) do return false
	wider := false
	for part, i in a {
		if part == b[i] do continue
		if !strings.has_prefix(part, ":") || b[i] == "" || b[i] == "*" do return false
		if !strings.has_prefix(b[i], ":") do wider = true
	}
	return wider
}

@(private = "file")
lint_call :: proc(l: ^Lint, e: ^Expr, v: Call) {
	lint_route(l, e, v)
	// `seen.set(seen.get() + 1)` on an `Atom`, where another task's `set` in between is lost.
	if callee, is_method := v.callee.v.(Field_Expr); is_method && callee.name == "set" && len(v.args) == 1 && callee.base.type != nil {
		held := prune(callee.base.type)
		if held.kind == .Named && held.info.is_prelude && held.info.name == "Atom" && is_plain(callee.base) {
			name := source_of(l, callee.base)
			if name != "" && reads_atom(l, v.args[0].value, name) {
				found(l, "atom-get-set", e.pos, e.end, fmt.aprintf("another task can change `%s` between this `get` and this `set`, and what it wrote is then lost", name), fmt.aprintf("Write `%s.update(now => ...)`, which is given what's there when it runs.", name))
			}
		}
	}
}

// Whether an expression calls `get()` on `name`, as written.
@(private = "file")
reads_atom :: proc(l: ^Lint, e: ^Expr, name: string) -> bool {
	if e == nil do return false
	#partial switch v in e.v {
	case Call:
		if callee, is_method := v.callee.v.(Field_Expr); is_method && callee.name == "get" && len(v.args) == 0 && source_of(l, callee.base) == name do return true
		if reads_atom(l, v.callee, name) do return true
		for arg in v.args do if reads_atom(l, arg.value, name) do return true
	case Field_Expr: return reads_atom(l, v.base, name)
	case Binary: return reads_atom(l, v.left, name) || reads_atom(l, v.right, name)
	case Unary: return reads_atom(l, v.value, name)
	case String_Lit:
		for part in v.parts do if reads_atom(l, part, name) do return true
	case If_Expr:
		if reads_atom(l, v.cond, name) || reads_atom(l, v.otherwise, name) do return true
		if v.then != nil && len(v.then.stmts) == 1 {
			if last, is_value := v.then.stmts[0].v.(Expr_Stmt); is_value do return reads_atom(l, last.expr, name)
		}
	case Block_Expr:
		if v.block != nil && len(v.block.stmts) == 1 {
			if last, is_value := v.block.stmts[0].v.(Expr_Stmt); is_value do return reads_atom(l, last.expr, name)
		}
	case Record_Lit:
		for field in v.fields do if !field.from_default && reads_atom(l, field.value, name) do return true
	case With_Expr:
		if reads_atom(l, v.base, name) do return true
		for field in v.fields do if reads_atom(l, field.value, name) do return true
	case List_Lit:
		for item in v.items do if reads_atom(l, item, name) do return true
	}
	return false
}

// `chained` means an `else if`, whose conditions the preceding `if` has already linted.
@(private = "file")
lint_if :: proc(l: ^Lint, e: ^Expr, v: If_Expr, chained: bool) {
	lint_expr(l, v.cond)
	for clause in if_clauses(v) do lint_expr(l, clause.value)
	lint_block(l, v.then)
	// A `StringTemplate` argument becomes an `if` nobody wrote.
	if !strings.has_prefix(text_of_span(l, e.pos.offset, e.end), "if") {
		lint_expr(l, v.otherwise)
		return
	}
	plain := v.let_name == "" && len(if_clauses(v)) == 0 && v.cond != nil
	if plain {
		if lit, is_lit := v.cond.v.(Bool_Lit); is_lit {
			found(l, "constant-condition", v.cond.pos, v.cond.end, lit.value ? "this is always true, so the `if` asks nothing" : "this is never true, so what's in the `if` never runs", lit.value ? "Take the `if` out, and keep what's in it." : "Take it out.")
		}
	}
	if v.otherwise == nil {
		// One containing a comment has said why it's empty.
		if v.then != nil && len(v.then.stmts) == 0 && !v.then.unclosed && strings.trim_space(text_of_span(l, v.then.pos.offset + 1, v.then.close.offset)) == "" && v.then.close.offset > v.then.pos.offset {
			found(l, "empty-if", e.pos, e.end, "this `if` does nothing, whatever it finds", "Take it out, or write what it was for.")
		}
		return
	}
	if !chained && plain {
		asked := make([dynamic]string, context.temp_allocator)
		if is_plain(v.cond) do append(&asked, source_of(l, v.cond))
		for next := v.otherwise; next != nil; {
			inner, is_if := next.v.(If_Expr)
			if !is_if || inner.let_name != "" || len(if_clauses(inner)) > 0 || inner.cond == nil do break
			text := source_of(l, inner.cond)
			again := false
			for earlier in asked do again = again || earlier == text
			if again && is_plain(inner.cond) {
				found(l, "same-condition", inner.cond.pos, inner.cond.end, fmt.aprintf("`%s` was asked above, so if it's true this is never reached", text), "One of the two was meant to ask something else.")
			} else if is_plain(inner.cond) {
				append(&asked, text)
			}
			next = inner.otherwise
		}
	}
	if inner, is_if := v.otherwise.v.(If_Expr); is_if {
		lint_if(l, v.otherwise, inner, true)
		return
	}
	lint_expr(l, v.otherwise)
	if block, is_block := v.otherwise.v.(Block_Expr); is_block && !chained && v.then != nil && block.block != nil && len(v.then.stmts) > 0 {
		first := strings.join(strings.fields(text_of_span(l, v.then.pos.offset, v.then.end), context.temp_allocator), " ", context.temp_allocator)
		second := strings.join(strings.fields(text_of_span(l, block.block.pos.offset, block.block.end), context.temp_allocator), " ", context.temp_allocator)
		if first != "" && first == second {
			found(l, "same-branches", e.pos, line_end(l, e.pos.offset), "both branches of this `if` are the same, so it makes no difference what it finds", "Take the `if` out and keep one, or change the other.")
		}
	}
}

// The index's uses, sorted once, so checking each declaration looks only at what names it.
@(private = "file")
Uses :: struct {
	paths:    map[string]int, // a number for each file a symbol can be declared in, so a symbol is a pair of numbers
	declared: map[int]Key, // by where a name of this package is declared
	of_key:   map[Key][dynamic]^Use, // every use that isn't a declaration
	of_type:  map[^Named_Info][dynamic]^Use, // uses of a type's variants, fields and methods, which count as uses of it
	in_file:  map[string][dynamic]^Use, // by the file they're written in
	methods:  map[string][dynamic][2]int, // where each type's methods start and end, by the type's name
}

@(private = "file")
Key :: [2]int

@(private = "file")
sort_uses :: proc(l: ^Lint) -> Uses {
	uses: Uses
	for &use in l.index.uses {
		path, numbered := uses.paths[use.symbol.key.path]
		if !numbered {
			path = len(uses.paths)
			uses.paths[use.symbol.key.path] = path
		}
		key := Key{path, use.symbol.key.at}
		if use.is_def {
			if use.file == l.file do uses.declared[use.offset] = key
			continue
		}
		if key not_in uses.of_key do uses.of_key[key] = make([dynamic]^Use)
		append(&uses.of_key[key], &use)
		if s := &use.symbol; s.info != nil && (s.kind == .Variant || s.kind == .Field || s.kind == .Method) {
			if s.info not_in uses.of_type do uses.of_type[s.info] = make([dynamic]^Use)
			append(&uses.of_type[s.info], &use)
		}
		if use.file == l.file {
			if use.path not_in uses.in_file do uses.in_file[use.path] = make([dynamic]^Use)
			append(&uses.in_file[use.path], &use)
		}
	}
	for f in l.pkg.ast.fns {
		if f.owner == "" || f.body == nil do continue
		if f.owner not_in uses.methods do uses.methods[f.owner] = make([dynamic][2]int)
		append(&uses.methods[f.owner], [2]int{f.pos.offset, f.body.end})
	}
	return uses
}

// What nothing in the package uses, among what only the package can use: its imports, and its functions, types and constants that aren't `pub`. Methods are skipped,
// as one can exist for an interface, or for the compiler to call.
@(private = "file")
lint_unused :: proc(l: ^Lint) {
	ast := l.pkg.ast
	uses := sort_uses(l)
	// A use outside these offsets, which are the declaration's own.
	used :: proc(l: ^Lint, uses: ^Uses, name_at: int, own_from, own_to: int) -> (is_used, declared: bool) {
		key := uses.declared[name_at] or_return
		naming := uses.of_key[key]
		for use in naming {
			if use.file == l.file && use.offset >= own_from && use.offset < own_to do continue
			return true, true
		}
		return false, true
	}
	for d in ast.fns {
		if d.owner != "" || d.is_pub || d.is_extern || d.is_fixture || d.fixture_host || d.name == "main" || !has_written_body(l, d) do continue
		name_at := d.end - len(d.name)
		if is_used, declared := used(l, &uses, name_at, d.pos.offset, d.body.end); declared && !is_used {
			found(l, "unused", Pos{offset = name_at, line = d.pos.line, col = d.pos.col + i32(name_at - d.pos.offset)}, d.end, fmt.aprintf("nothing calls `%s`", d.name), "Take it out, or make it `pub` if another package is meant to use it.")
		}
	}
	for d in ast.types {
		// An alias is skipped: the index only knows its uses as uses of what it names.
		if d.is_pub || d.is_generated || d.kind == .Foreign || d.kind == .Alias || d.database != "" || !is_written(d, d.pos) || strings.has_prefix(d.name, "$") do continue
		// A change written inside another, as `home { city }`, is part of that one, and used where it is.
		if d.derived != nil && d.derived.parent != nil do continue
		info := l.pkg.types[d.name]
		if info == nil || info.type_decl != d do continue
		if type_is_used(l, &uses, info, d) do continue
		found(l, "unused", info.pos, info.pos.offset + len(d.name), fmt.aprintf("nothing uses the type `%s`", d.name), "Take it out, with its methods, or make it `pub` if another package is meant to use it.")
	}
	for d in ast.consts {
		if d.owner != "" || d.is_pub || !is_written(d, d.pos) || strings.has_prefix(d.name, "$") do continue
		name_at, has_name := find_word(l.file.text, d.pos.offset, d.end, d.name)
		if !has_name do continue
		if is_used, declared := used(l, &uses, name_at, d.pos.offset, d.end); declared && !is_used {
			line, column := line_and_column(l.file, name_at)
			found(l, "unused", Pos{offset = name_at, line = i32(line), col = i32(column)}, name_at + len(d.name), fmt.aprintf("nothing reads `%s`", d.name), "Take it out, or make it `pub` if another package is meant to use it.")
		}
	}
	lint_imports(l, &uses)
	lint_steps(l)
}

// A step that no scenario's line matches, which nothing runs. When no scenario at all is there, that's said once, at the first step.
@(private = "file")
lint_steps :: proc(l: ^Lint) {
	ast := l.pkg.ast
	if len(ast.steps) == 0 || !features_read do return
	if scenarios_read == 0 {
		first := ast.steps[0]
		found(l, "unused", first.pos, first.end, "no scenario uses these steps, as there's none in a `.feature` file beside them", "Write a scenario that uses them in a `.feature` file beside them, or take them out.")
		return
	}
	for s in ast.steps {
		if s in steps_bound do continue
		found(l, "unused", s.pos, s.end, fmt.aprintf("no scenario uses the step `%s`", strings.trim_space(s.sentence)), "Take it out, or write a line that says it in a scenario.")
	}
}

// A type is used if anything other than itself and its own methods names it, or uses a variant of it.
@(private = "file")
type_is_used :: proc(l: ^Lint, uses: ^Uses, info: ^Named_Info, d: ^Type_Decl) -> bool {
	key, declared := uses.declared[info.pos.offset]
	if !declared do return true
	naming, of_it, methods := uses.of_key[key], uses.of_type[info], uses.methods[d.name]
	for list in ([2][]^Use{naming[:], of_it[:]}) {
		next: for use in list {
			if use.file == l.file && use.offset >= d.pos.offset && use.offset < d.end do continue
			// `fn Basket.total(self)`, and anything inside one of its own methods.
			for span in methods {
				if use.file == l.file && use.offset >= span[0] && use.offset < span[1] do continue next
			}
			return true
		}
	}
	return false
}

// An import nothing in its file uses, and a name an import lists that nothing uses. A library that changes others just by being imported, as `otel` does, counts as
// used, and so does a package with its own database, which a query here might use.
@(private = "file")
lint_imports :: proc(l: ^Lint, uses: ^Uses) {
	ast := l.pkg.ast
	for &d in ast.imports {
		if d.pos.offset < 0 || strings.has_prefix(d.alias, "$") do continue
		start := part_start(l.file, d.pos.offset)
		part := 0
		for file_part, i in l.file.parts do if file_part.start == start do part = i
		if part >= len(l.pkg.imports) do continue
		given := d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:]
		target: ^Package
		for q in l.pkg.imports[part].qualified do if q.name == given do target = q.pkg
		if target == nil || target.file == nil do continue
		if len(target.sql_public) > 0 || target.engine != "" do continue
		if target.lib != nil && changes_others(target.lib.name) do continue
		// What `gherkin` brings is the word `step`, and the `.feature` files read beside it.
		if target.lib != nil && target.lib.name == "gherkin" do continue
		// The import itself, with the names it lists, mentions them without using them.
		own_to := d.end
		for name in d.names do own_to = max(own_to, name.end)
		any := false
		used_names := make(map[string]bool, context.temp_allocator)
		written_here := uses.in_file[path_key(l.file, d.pos.offset)]
		for use in written_here {
			if use.offset >= d.pos.offset && use.offset < own_to do continue
			s := &use.symbol
			from_it := (s.kind == .Package || s.kind == .Import_Alias) && s.pkg == target || s.def_file == target.file || s.fn != nil && s.fn.pkg == target || s.info != nil && s.info.pkg == target
			// `collections`, `tasks` and `sql` name what's another package's, and what's on it, as `fs` does the prelude's `fs.Info`.
			from_it = from_it || s.info != nil && target.types[s.info.name] == s.info || s.fn != nil && s.fn.owner != nil && target.types[s.fn.owner.name] == s.fn.owner || s.fn != nil && target.fns[s.fn.name] == s.fn
			from_it = from_it || target.lib != nil && s.info != nil && needs_import(s.info) && prelude_library(s.info.name) == target.lib.name
			if !from_it do continue
			any = true
			used_names[s.name] = true
			if s.info != nil do used_names[s.info.name] = true
		}
		// A listed name that's a package made at build time is used by whatever is asked of that package.
		for name in d.names {
			space, is_space := target.spaces[name.name]
			if !is_space || space.file == nil do continue
			for use in written_here {
				s := &use.symbol
				if (s.kind == .Package || s.kind == .Import_Alias) && s.pkg == space || s.def_file == space.file || s.fn != nil && s.fn.pkg == space || s.info != nil && s.info.pkg == space {
					any = true
					used_names[name.name] = true
				}
			}
		}
		if !any {
			said := found(l, "unused-import", d.pos, d.end, fmt.aprintf("nothing in this file uses `%s`", given), "Take the import out.")
			// Its whole line, when the line holds nothing else.
			from, to := d.pos.offset, d.end
			for from > 0 && l.file.text[from - 1] != '\n' do from -= 1
			to = max(to, own_to)
			for to < len(l.file.text) && l.file.text[to] != '\n' do to += 1
			if strings.has_prefix(l.file.text[from:to], "import ") && !strings.contains(l.file.text[d.end:to], "//") && to < len(l.file.text) do fixed(said, from, to + 1, "")
			continue
		}
		for name in d.names {
			if name.name in used_names do continue
			found(l, "unused-import", name.pos, name.end, fmt.aprintf("nothing in this file uses `%s`, which this import lists", name.name), fmt.aprintf("Take `%s` out of the list.", name.name))
		}
	}
}

// Whether importing this library changes another one through a `with`, which is a reason to import it and use none of it.
@(private = "file")
changes_others :: proc(name: string) -> bool {
	for lib in LIBRARIES {
		for with in lib.with do if with.library == name do return true
	}
	return false
}

// `sloppy lint [--machine] [PATH]`: a file, a package directory, or with neither, every package of the project here. Each package is a program to check, so each
// gets its own process, a few at a time. A program with errors gets them reported as `check` reports them, since there's no telling what's meant in code that
// doesn't check. `--part` is how this asks for one of a project's packages: no summary for a person, and a last line with how many findings and how many errors.
run_lint :: proc(args: []string) -> int {
	path := ""
	part := false
	for arg in args {
		switch {
		case arg == "--machine": machine = true
		case arg == "--part": part = true
		case strings.has_prefix(arg, "-") || path != "": return lint_usage()
		case: path = arg
		}
	}
	findings, errors := 0, 0
	if path == "" {
		root := find_project_root(".")
		if root == "" {
			fmt.eprintln("sloppy: there's no `sloppy.scoop` here or above, so say what to look at: `sloppy lint FILE`, or a directory that's a package.")
			return 2
		}
		commands := make([dynamic][]string)
		for target in project_package_paths(root) {
			command := make([dynamic]string)
			append(&command, os.args[0], "lint", "--part")
			if machine do append(&command, "--machine")
			append(&command, shown_path(target))
			append(&commands, command[:])
		}
		// Two programs of the project's can both find something in a package that they share, which is said once.
		said := make(map[string]bool)
		said_before :: proc(said: ^map[string]bool, finding: string, findings: ^int) -> bool {
			if finding in said {
				findings^ -= 1
				return true
			}
			said[finding] = true
			return false
		}
		for run, i in run_children(commands[:], capture = true, at_most = 4) {
			exit_if_told_to_stop()
			if run.cant_start != "" {
				fmt.eprintfln("sloppy: can't run %s: %s", commands[i][0], run.cant_start)
				return 1
			}
			counted, again := false, false
			for line in strings.split_lines(strings.trim_right(string(run.stdout), "\n")) {
				if fields := strings.split(line, "\t"); len(fields) == 3 && fields[0] == "found" {
					findings += strconv.parse_int(fields[1]) or_else 0
					errors += strconv.parse_int(fields[2]) or_else 0
					counted = true
				} else if line != "" {
					// What a finding relates comes after it, and is left out with it.
					if !strings.has_prefix(line, "related\t") do again = strings.has_prefix(line, "lint\t") && said_before(&said, line, &findings)
					if !again do fmt.println(line)
				}
			}
			for block in strings.split_after(string(run.stderr), "\n\n") {
				first := block[:max(0, strings.index_byte(block, '\n'))]
				if strings.contains(first, "lint:") && said_before(&said, block, &findings) do continue
				fmt.eprint(block)
			}
			if !counted do errors += 1
		}
	} else {
		file := load_file(part ? path : program_path(path))
		start_linting()
		check_program(file)
		ask_rules_to_check(file)
		if !program_has_errors(file) do check_as_built(file)
		broken := program_has_errors(file)
		if !broken do lint_program(file, of_project = true)
		for source in files_with_errors(file) {
			if machine {
				print_machine_diagnostics(source)
			} else {
				fmt.eprint(format_diagnostics(source))
			}
			if broken {
				errors += shown_count(source)
			} else {
				findings += shown_count(source)
			}
		}
		if part {
			fmt.printfln("found\t%d\t%d", findings, errors)
			return 0
		}
	}
	if !machine {
		if errors > 0 do fmt.eprintfln("%d error%s, and what has %s wasn't looked at any further", errors, errors == 1 ? "" : "s", errors == 1 ? "it" : "them")
		if findings > 0 do fmt.eprintfln("%d thing%s to look at", findings, findings == 1 ? "" : "s")
	}
	return errors > 0 || findings > 0 ? 1 : 0
}

@(private = "file")
lint_usage :: proc() -> int {
	fmt.eprintln("usage: sloppy lint [--machine] [PATH]")
	return 2
}

// The SQL package's violation type `t` is, or nil.
@(private = "file")
violation_type :: proc(t: ^Type) -> ^Named_Info {
	if c.sql_pkg == nil || t == nil do return nil
	held := prune(t)
	if held.kind != .Named do return nil
	for kind in ([]string{"UniqueViolation", "ForeignKeyViolation", "CheckViolation"}) {
		if info, ok := c.sql_pkg.types[kind]; ok && held.info == info do return info
	}
	return nil
}

// What a pattern binds a violation's `constraint` to, as `Err(UniqueViolation { constraint, .. })` or `{ constraint: said }` does, and the
// violation's type.
@(private = "file")
constraint_bound :: proc(p: ^Pattern) -> (string, ^Named_Info) {
	if p == nil || c.sql_pkg == nil do return "", nil
	#partial switch v in p.v {
	case Pat_Ctor:
		if v.info != nil && v.has_fields {
			for kind in ([]string{"UniqueViolation", "ForeignKeyViolation", "CheckViolation"}) {
				if info, ok := c.sql_pkg.types[kind]; !ok || info != v.info do continue
				for f in v.fields {
					if f.name != "constraint" do continue
					if f.pattern == nil do return "constraint", v.info
					if bind, is_bind := f.pattern.v.(Pat_Bind); is_bind do return bind.name, v.info
				}
			}
		}
		for arg in v.args {
			if name, info := constraint_bound(arg); info != nil do return name, info
		}
	}
	return "", nil
}

// `v.constraint == Db.sql { check users adult }` with `v` a `UniqueViolation`: a violation of one kind never has the name of a constraint of
// another, so the comparison is always false, and the arm it guards never runs. The same for a `constraint` a pattern binds.
@(private = "file")
lint_constraint_kind :: proc(l: ^Lint, e: ^Expr, v: Binary) {
	if c.sql_pkg == nil do return
	for side, i in ([2]^Expr{v.left, v.right}) {
		lit, is_lit := side.v.(String_Lit)
		if !is_lit || lit.name == nil || lit.name.failed || lit.name.text == "" do continue
		named := lit.name
		other := i == 0 ? v.right : v.left
		held: ^Named_Info
		#partial switch o in other.v {
		case Field_Expr:
			if o.name == "constraint" do held = violation_type(o.base.type)
		case Ident:
			if l.constraint_name != "" && o.name == l.constraint_name do held = l.violation
		}
		if held == nil do return
		want := "UniqueViolation"
		#partial switch named.kind {
		case .Foreign_Key: want = "ForeignKeyViolation"
		case .Check: want = "CheckViolation"
		}
		if info, ok := c.sql_pkg.types[want]; ok && held == info do return
		found(l, "constraint-kind", e.pos, e.end, fmt.aprintf("`%s` is the name of a %s's constraint, which a `%s` never has, so this is always %s", named.shown, want, held.name, v.op == .Eq ? "false" : "true"), fmt.aprintf("Compare it with a `%s`'s `constraint`.", want))
		return
	}
}

// `Db.sql { unique users (email) }` where a row that breaks that key can break another first, one on a column of it or on an expression of
// its columns, so that the violation says the other: the guard would miss it. Wherever the form is written: in a function, a constant, a
// default argument or a test. Unless the package names the other too, anywhere in it: a name is a value, kept in a constant or passed to a
// helper, and which statement it ends up compared with for isn't followed, so a package that names both is taken to answer both. That
// misses one function with two statements on the table, each answering one key, and never reports a guard that does answer both.
@(private = "file")
lint_constraint_overlaps :: proc(l: ^Lint) {
	// A `test` that names the other key asserts its text, likely, and answers nothing outside tests.
	in_test :: proc(l: ^Lint, n: ^Sql_Name) -> bool {
		for d in l.pkg.ast.tests do if n.file == l.file && d.body != nil && n.pos.offset >= d.body.pos.offset && n.pos.offset < d.body.end do return true
		return false
	}
	for n in l.pkg.ast.sql.names {
		if n.file != l.file || n.failed || n.text == "" || len(n.overlaps) == 0 do continue
		missed := make([dynamic]string, context.temp_allocator)
		forms := make([dynamic]string, context.temp_allocator)
		unnamed := make([dynamic]string, context.temp_allocator)
		certain := true
		for o in n.overlaps {
			named := false
			for other in l.pkg.ast.sql.names do if other != n && !other.failed && other.text == o.text && other.database == n.database && other.from == n.from && !in_test(l, other) do named = true
			if named do continue
			append(&missed, fmt.tprintf("`%s`", o.form != "" ? o.form : o.text))
			if o.form != "" do append(&forms, fmt.tprintf("`%s.sql {{ %s }}`", receiver_written(n), o.form))
			else do append(&unnamed, fmt.tprintf("`%s`", o.text))
			certain = certain && o.certain
		}
		if len(missed) == 0 do continue
		what := len(missed) == 1 ? missed[0] : strings.join(missed[:], " or ")
		first := certain ? fmt.tprintf("%s checks first", n.engine) : fmt.tprintf("%s may check first", n.engine)
		message := fmt.aprintf("a row that breaks `%s` can break %s too, which %s, and then the violation says that one", n.shown, what, first)
		help := fmt.aprintf("Answer %s too, in this package.", strings.join(forms[:], " and "))
		if len(unnamed) > 0 {
			message = fmt.aprintf("%s; %s can't be named, so no guard can answer it", message, strings.join(unnamed[:], " and "))
			help = "Match the violation without comparing its `constraint`, or give the other key a name of its own in a new migration and answer it by that."
		}
		found(l, "constraint-overlap", n.pos, n.end, message, help)
	}
}
