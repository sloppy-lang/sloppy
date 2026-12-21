package sloppy

// Top-level `let`s: each one reached, worked out at start, and what each needs before it. Apart from codegen.odin so they outlive the C
// generator.

import "core:strings"

/*
Top-level `let`s worked out at start. Each one reached is a static, filled once by a function of its own, which `sl_start_lets` calls before
`main`, or before the first test, in dependency order. Then what it holds is made immortal by the walk that marks what goes to another core, so
reading one is reading a constant: no count, on any thread. Only what's reached is there, so a program with none, or that reaches none, gets the
C it would have without them.

Which needs which is found here, where it's known which functions each calls. While generating, each function, and each method table or helper
written once and used from many places, notes by C name what it calls and which of these it reads. A let needs whatever's read by anything it
reaches, stopping at another let, which needs what it needs for itself. A closure or a method reached through an interface is noted by whatever
made it, which is as early as it can be called.
*/

// The function or helper being generated, by its C name, for what it `needs`.
enter_node :: proc(name: string) -> string {
	saved := gf.node
	gf.node = name
	return saved
}

// Notes that what's being generated calls this function, or uses this helper or let, by its C name. A function is also noted by its Sloppy
// name, for saying what a cycle goes through.
needs :: proc(name: string, f: ^Fn_Info = nil) {
	if gf.node == "" || gf.node == name do return
	if log := lab_logging(); log != nil {
		append(&log.needs, Lab_Logged_Need{node = gf.node, name = f != nil ? name : strings.clone(name), f = f})
		return
	}
	if s := g.lab_saving; s != nil && s.on && s.depth == 0 do lab_ask_need(&g, name, f == nil)
	list := &g.needs[gf.node]
	if list == nil {
		g.needs[gf.node] = make([dynamic]string)
		list = &g.needs[gf.node]
	}
	if len(list) > 0 && list[len(list) - 1] == name do return
	// An instance owns its name. Helper names can be temporary.
	append(list, f != nil ? name : strings.clone(name))
	if f != nil && f.library == "" && !f.decl.is_generated && (f.pkg == nil || f.pkg.lib == nil) && name not_in g.node_names {
		g.node_names[name] = f.owner != nil ? aprintf("%s.%s", f.owner.name, f.name) : f.name
	}
}

// Reading a top-level `let` that's worked out at start, which is reading its static.
started_let :: proc(b: ^Binding) -> string {
	name, known := g.lets[b]
	if !known {
		// Named by `stable_id`, which numbers it on a collision, and started in the order it's come to.
		lab_log_taint(.Let)
		d := b.at_start
		name = aprintf("let_%d_%s", stable_id(tprintf("let %s:%s.%s", b.pkg != nil ? package_key(b.pkg) : "", d.owner, d.name)), c_field(d.name))
		g.lets[b] = name
		g.let_of[name] = b
		append(&g.let_work, b)
		append(&g.lets_reached, b)
		if g.ir_only == nil {
			sbprintf(&g.protos, "static %s %s;\n", ctype(canon(b.type)).name, name)
			lab_const_note(&g, {name = name, kind = .Let, ct = ctype(canon(b.type))})
		}
	}
	// Its own value read while it's worked out, as `let A = A + 1`, is a circle of one, which `needs` leaves out as a function calling itself.
	if gf.node == name {
		if log := lab_logging(); log != nil {
			append(&log.needs, Lab_Logged_Need{node = name, name = name, self = true})
		} else {
			if name not_in g.needs do g.needs[name] = make([dynamic]string)
			append(&g.needs[name], name)
		}
	}
	needs(name)
	return name
}

// Treat the initializer as a function of no arguments.
let_instance :: proc(b: ^Binding, let: string, t: ^Type) -> ^Instance {
	d := b.at_start
	ret, body, decl, f, inst := new(Stmt), new(Block), new(Fn_Decl), new(Fn_Info), new(Instance)
	ret^ = {pos = d.value.pos, end = d.value.end, v = Return_Stmt{value = d.value}}
	body.pos, body.stmts = d.pos, make([]^Stmt, 1)
	body.stmts[0] = ret
	decl.name, decl.pos, decl.body = d.name, d.pos, body
	f.pkg, f.name, f.decl, f.ret = b.pkg, d.name, decl, t
	inst.f, inst.name, inst.ret = f, aprintf("fn_%s", let), t
	inst.let_of = b
	return inst
}

// What `main`, or the tests, start with: each let reached, after those it needs. One that needs itself is an error `walk_concrete` says.
ordered_lets :: proc() -> []^Binding {
	if len(g.lets_reached) == 0 do return nil
	Step :: struct {
		let: ^Binding,
		through: string,
	}
	// What each needs directly: the lets read by anything it reaches, without going on through those lets.
	direct := make(map[^Binding][dynamic]Step, context.temp_allocator)
	for b in g.lets_reached {
		start := g.lets[b]
		// For each thing reached, the first of the program's own functions on the way there.
		via := make(map[string]string, context.temp_allocator)
		via[start] = ""
		stack := make([dynamic]string, context.temp_allocator)
		found := make([dynamic]Step, context.temp_allocator)
		append(&stack, start)
		for len(stack) > 0 {
			at := pop(&stack)
			reached, any := g.needs[at]
			if !any do continue
			for next in reached {
				if next in via && next != start do continue
				if other, is_let := g.let_of[next]; is_let {
					via[next] = ""
					append(&found, Step{other, via[at]})
					continue
				}
				via[next] = via[at] != "" ? via[at] : g.node_names[next]
				append(&stack, next)
			}
		}
		direct[b] = found
	}
	order := make([dynamic]^Binding, context.temp_allocator)
	state := make(map[^Binding]int, context.temp_allocator) // 1 while its needs are being ordered first, 2 once it's in `order`
	path := make([dynamic]Step, context.temp_allocator)
	// A circle is left where it's met, and the walk goes on.
	visit :: proc(b: ^Binding, direct: ^map[^Binding][dynamic]Step, state: ^map[^Binding]int, order: ^[dynamic]^Binding, path: ^[dynamic]Step) {
		switch state[b] {
		case 2:
			return
		case 1:
			// A circle, which `walk_concrete` said, as it finds the same ones.
			return
		}
		state[b] = 1
		append(path, Step{b, ""})
		for step in direct[b] do visit(step.let, direct, state, order, path)
		pop(path)
		state[b] = 2
		append(order, b)
	}
	for b in g.lets_reached do visit(b, &direct, &state, &order, &path)
	return order[:]
}
