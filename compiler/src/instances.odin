package sloppy

// Instances: each function made for the types it's called with, how one is found, named and specialized, and what a call reaches. Apart
// from codegen.odin so they outlive the C generator.

import "core:fmt"
import "core:slice"
import "core:strings"

// A default that `is_default_literal` allows, as C.
default_c :: proc(e: ^Expr, t: ^Type) -> string {
	#partial switch v in e.v {
	case Int_Lit:
		return int_literal(v.text, canon(t), false)
	case Bool_Lit:
		return v.value ? "true" : "false"
	}
	panic("a default through an interface that isn't written out")
}

instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	inst := instance_called(f, from, to)
	if inst.given != max(u64) {
		lab_door(.Instance_Memo, inst)
		defer lab_door_close()
		inst.given = max(u64) // a function's value, an interface's table or anything else can pass it whatever it likes
	}
	return inst
}

// An instance for a call written out, which says itself which parameters it gives. A method a type takes from its interface's default is the
// default's body, made for the type (`taken_instance`).
instance_called :: proc(f: ^Fn_Info, from, to: []^Type, may_mix := true) -> ^Instance {
	f, from, to := f, from, to
	taken := f.taken != nil
	if taken do f, from, to = taken_instance(f, from, to)
	ready_body(f)
	if may_mix || taken do note_called_ways(f, to)
	inst := find_instance(f, from, to)
	if c.started_lets > 0 do needs(inst.name, f)
	return inst
}

// Whether what grows without end is still to be said, which it is once in a pass. Taken, as whoever asks says it: see `check_instance`.
grown_to_say :: proc() -> bool {
	if g.grew_said do return false
	g.grew_said = true
	return true
}

// `type Nest<T> = | Flat(T) | Deeper(Nest<List<T>>)` holds itself at a bigger type, so laying one out asks for the next, without end. Said once, at the
// type that does it.
grows_without_end :: proc(t: ^Type) -> bool {
	if !too_big(t) do return false
	if g.grew_said do return true
	g.grew_said = true
	info := t.kind == .Named || t.kind == .Variant ? t.info : nil
	// A function given a type more than half as deep as any is made, which makes one too deep, as `fn Box.grow(self) { Box { v: [self.v] }.grow() }`
	// does, is what grows, and the type only holds what it's given.
	if inst := gf.emitting; inst != nil && inst.asked_in != nil {
		for arg in inst.to do if type_size(arg) > MAX_TYPE_SIZE / 2 || type_nesting(arg, 0) > MAX_TYPE_NESTING / 2 {
			report_grown_call(inst.asked_in, inst.asked_at, inst.asked_end, inst.f.name, arg)
			return true
		}
	}
	if info != nil && info.type_decl != nil && info.pkg != nil && info.pkg.file != nil && !info.is_prelude {
		report(info.pkg.file, info.type_decl.pos, info.type_decl.pos.offset + len(info.name), tprintf("`%s` holds itself at a bigger type each time, so it would need a type for every depth", info.name), tprintf("Have it hold itself as it is, `%s<T>`, and keep what grows in a list. A generic type is compiled once for each type it's given.", info.name))
	} else {
		gen_error(aprintf("a type nested %d deep, `%s`, which is deeper than any is made", MAX_TYPE_NESTING + 1, type_name(t)[:min(80, len(type_name(t)))]))
	}
	return true
}

// What the call is given is past the limit itself. Half the limit is only how the argument that grows is told from the others, as what a
// function is given is under the limit when what it gives on is over.
report_grown_call :: proc(file: ^Source_File, pos: Pos, end: int, name: string, given: ^Type) {
	said := type_size(given) > MAX_TYPE_SIZE / 2 && type_nesting(given, 0) <= MAX_TYPE_NESTING / 2 ? tprintf("a type of over %d types here, which is bigger than any is made", MAX_TYPE_SIZE) : tprintf("a type %d deep here, which is deeper than any is made", MAX_TYPE_NESTING + 1)
	report(file, pos, end, tprintf("`%s` is given %s", name, said), "Give it the same type again, or keep what grows in a list or a type that holds itself. A generic function is compiled once for each type it's given.")
}

// A method a type took from an interface's default is the default, made for that type: itself, what it says the interface is of, and the
// method's own type parameters, as this instance of it has them. So it's the function a method written on the type would be.
taken_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> (^Fn_Info, []^Type, []^Type) {
	given := f.taken
	self: ^Type
	if f.owner.kind == .Prim {
		self = f.owner.self_type
	} else {
		self = new(Type)
		self.kind, self.info = .Named, f.owner
		self.args = make([]^Type, len(f.owner.params))
		for p, i in f.owner.params do self.args[i] = canon_in(p, from, to)
	}
	types := make([]^Type, len(given.tparams))
	types[0] = canon(self)
	iface := prune(f.taken_as)
	for a, i in iface.args do if 1 + i < len(types) do types[1 + i] = canon_in(a, from, to)
	for p, i in f.tparams do if at := len(types) - len(f.tparams) + i; at > 0 do types[at] = canon_in(p, from, to)
	for &t in types do if t == nil do t = t_never
	return given, given.tparams, types
}

find_instance :: proc(f: ^Fn_Info, from, to: []^Type) -> ^Instance {
	// What reaches a template other than a call, as a function value does.
	if f.decl.reads_types && f.specialization == nil {
		// A function of a generic type is made for the type's arguments first. What doesn't say them is given what a call that doesn't is.
		to := to
		if missing := len(made_from(f)) - len(to); missing > 0 {
			given := make([]^Type, len(made_from(f)))
			for i in 0 ..< missing do given[i] = t_never
			copy(given[missing:], to)
			to = given
		}
		made := specialized(f, concrete_all(to), gf.at)
		return find_instance(made, made_from(made), to)
	}
	// While a strict pass lowers a function, what it makes is in its log until the function is published: see `Lab_Fn_Log`.
	log := lab_logging()
	if len(to) == 0 {
		if existing, ok := g.plain_instances[f]; ok do return existing
		if log != nil do if existing := lab_log_find_instance(log, f, plain = true); existing != nil do return existing
	}
	quick := Instance_Key{f = f}
	buf: [len(quick.ids)]^Type
	remembered := len(to) <= len(buf)
	concrete := remembered ? buf[:len(to)] : make([]^Type, len(to))
	for t, i in to {
		concrete[i] = canon(t)
		if !is_interned(concrete[i]) do remembered = false
		else if remembered do quick.ids[i] = concrete[i].canon_id
	}
	if remembered && len(to) != 0 {
		if existing, ok := g.instance_of[quick]; ok do return existing
		if log != nil do if existing := lab_log_find_instance(log, f, quick = quick); existing != nil do return existing
	}
	// In C a variant is its union, so one instance does for both, unless the function can tell them apart: see `variant_part`.
	parts := make([]string, len(concrete), context.temp_allocator)
	of := f.specialization != nil ? f.specialization.template : f
	for t, i in concrete do if t.kind == .Variant || (t.kind == .Named && len(t.args) > 0) do parts[i] = variant_part(of, t)
	// With no type arguments `quick` is the whole key. Keep specializations
	// in the second table too so `since_was_made` can find their templates.
	key := ""
	if len(concrete) > 0 || f.specialization != nil {
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "%d", uint(uintptr(f)))
		for t, i in concrete do sbprintf(&b, ",%s%s", type_key(t), parts[i])
		// Every function type is `fn` in a type's key, as each is a closure in C, but an instance can say which, as `nameOf` writes it out. Its
		// C name says it only for the second of two that were one, which `content_id` tells apart, so a program that has none has the C it had.
		for t in concrete do if has_a_fn_type(t) do sbprintf(&b, ";%s", described_name(t))
		key = strings.to_string(b)
		if existing, ok := g.instances[key]; ok {
			if log != nil {
				if len(to) == 0 || remembered do append(&log.instances, Lab_Logged_Instance{inst = existing, quick = quick, plain = len(to) == 0, remembered = remembered, fill = true})
			} else if len(to) == 0 do g.plain_instances[f] = existing
			else if remembered do g.instance_of[quick] = existing
			return existing
		}
		if log != nil do if existing := lab_log_find_instance(log, f, key = key); existing != nil do return existing
	}

	// `fn nest<T>(x: T) { nest([x]) }` asks for itself with a bigger type each time, and a function is made once for each type it's given.
	// Said by `walk_concrete`, which comes to it first. Nothing is made of it, and nothing else that grows is said again.
	grew: ^Type
	for t in concrete do if too_big(t) do grew = t
	if grew != nil do g.grew_said = true
	logged: Lab_Logged_Instance
	inst := new(Instance)
	if len(to) <= len(buf) do concrete = slice.clone(concrete)
	if g.ir_only != nil do lab_never_as_void(f, from, concrete)
	inst.f, inst.from, inst.to = f, from, concrete
	inst.asked_in, inst.asked_by = gf.file, gf.emitting
	if g.ir_only != nil && gf.emitting != nil && gf.emitting.name == "" do inst.asked_by = gf.emitting.asked_by
	if gf.at != nil do inst.asked_at, inst.asked_end = gf.at.pos, gf.at.end
	if g.ir_only != nil {
		// A strict build's objects are kept by what's in them, so the name stays the same when what's made before it changes.
		if log != nil {
			id: [2]u64
			inst.name = instance_id(f, concrete, key, log, &id)
			logged = {inst = inst, key = key != "" ? strings.clone(key) : "", quick = quick, plain = len(to) == 0, remembered = remembered, id = id, push = grew == nil}
		} else do inst.name = instance_id(f, concrete, key)
	} else if g.no_text {
		// The dependency graph for top-level lets still needs a distinct node, but no name has to survive this pass.
		inst.name = aprintf("fn_%d", content_id("fn", ""))
	} else {
		// Named for where it's declared and what it's generated for, like `key` but without the pointer, which changes from run to run.
		identity := strings.builder_make(context.temp_allocator)
		sbprintf(&identity, "fn %s:%s.%s", f.library == "prelude" ? f.library : (f.library != "" ? tprintf("std/%s", f.library) : (f.pkg != nil ? since_package_id(f.pkg) : "")), f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "", f.name)
		for t, i in concrete do sbprintf(&identity, ",%s%s", type_key(t), parts[i])
		if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&identity, apart) // apart from `as_it_was`'s, which has the name it had
		strings.write_string(&identity, given_apart(f, concrete))
		inst.name = aprintf("fn_%d_%s", content_id("fn", strings.to_string(identity)), c_field(f.name)) // two generated in one place, such as an engine's queries, go in order
	}
	offset := f.has_self ? 1 : 0
	inst.params = make([]^Type, len(f.params) + offset)
	if f.has_self {
		if f.default_self != nil {
			inst.params[0] = canon_in(f.default_self, from, concrete) // a default's, which is the type that took it
		} else if f.owner.kind == .Prim {
			inst.params[0] = f.owner.self_type
		} else {
			self := new(Type)
			self.kind, self.info = .Named, f.owner
			self.args = make([]^Type, len(own_params(f)))
			for p, i in own_params(f) do self.args[i] = canon_in(p, from, concrete)
			inst.params[0] = self
		}
	}
	for p, i in f.params do inst.params[i+offset] = canon_in(p.type, from, concrete)
	inst.ret = canon_in(f.ret != nil ? f.ret : t_void, from, concrete)
	if logged.inst != nil {
		// Published with the function: added to the tables and to the worklist then, in the order it was made in.
		append(&log.instances, logged)
	} else {
		if key != "" do g.instances[strings.clone(key)] = inst
		if g.lab_saving != nil do g.lab_saving.instances[inst.name] = inst
		if len(to) == 0 do g.plain_instances[f] = inst
		else if remembered do g.instance_of[quick] = inst
		if grew == nil do append(&g.work, inst)
	}
	if g.ir_only != nil {
		// What it lends is worked out once it's made, as a build through C works it out (`lent_name`, below): a strict pass's lowering of
		// a call reads it, and writes nothing of the checker's tree. One made while a function is lowered has it worked out when it's
		// published (`lab_log_publish_instances`). See `lab_ir_analyze_ahead`.
		if len(inst.params) > 0 && logged.inst == nil do param_borrowed(f, 0)
		return inst
	}
	if g.no_text {
		// Start borrow inference in the same order as a build, including through recursive calls.
		if len(inst.params) > 0 do param_borrowed(f, 0)
		// Visit all the types a prototype would declare, even an unused parameter's.
		_ = ctype(inst.ret)
		for t in inst.params do _ = ctype(t)
		return inst
	}
	for _, i in inst.params {
		if param_borrowed(f, i) {
			inst.lent_name = strings.concatenate({inst.name, "_lent"})
			break
		}
	}
	// A call written out says where it is and calls this one. What calls through a pointer or a table, or what the language calls by itself,
	// calls the other, which says the function's own declaration: see `emit_owned_entry`.
	if about_caller(f) && inst.lent_name == "" do inst.lent_name = strings.concatenate({inst.name, "_lent"})

	declare_instance(inst)
	if g.lab_split_size > 0 && lab_defer_entry(inst) {
		inst.lab_entry = new(Lab_Entry)
		inst.lab_entry.signature_bytes = len(instance_prototype(inst))
	}
	return inst
}

// The instances in a function's log, and what it `needs`, added to the program's tables in the order they were made. In a pass that lowers
// one function at a time, nothing else was added to them since, so each takes what it would have taken then.
lab_log_publish_instances :: proc(log: ^Lab_Fn_Log) {
	for &x in log.instances {
		inst := x.inst
		if x.fill {
			if x.plain do g.plain_instances[inst.f] = inst
			else if x.remembered do g.instance_of[x.quick] = inst
			continue
		}
		if _, taken := g.instance_ids[x.id[0]]; taken {
			// Another function published since took the name: lowering this one again would name it as one at a time would.
			log.stale = true
		}
		g.instance_ids[x.id[0]] = x.id[1]
		if x.key != "" do g.instances[x.key] = inst
		if g.lab_saving != nil do g.lab_saving.instances[inst.name] = inst
		if x.plain do g.plain_instances[inst.f] = inst
		else if x.remembered do g.instance_of[x.quick] = inst
		if x.push do append(&g.work, inst)
		if len(inst.params) > 0 do param_borrowed(inst.f, 0)
	}
	clear(&log.instances)
	node := gf.node
	defer gf.node = node
	for x in log.needs {
		if x.self {
			if x.name not_in g.needs do g.needs[x.name] = make([dynamic]string)
			append(&g.needs[x.name], x.name)
		} else {
			gf.node = x.node
			needs(x.name, x.f)
		}
	}
	clear(&log.needs)
}

// What names an instance the same way whichever build it's in, as `find_instance` names it when it writes C: where its function is declared, and
// what it's made for. Two can have the same, as two generated in one place do. A strict build's instances are numbered instead, and this is
// what it records what a test entered by: see backend_lab_cover.odin.
instance_identity :: proc(inst: ^Instance) -> string {
	f := inst.f
	of := f.specialization != nil ? f.specialization.template : f
	identity := strings.builder_make()
	sbprintf(&identity, "fn %s:%s.%s", f.library == "prelude" ? f.library : (f.library != "" ? tprintf("std/%s", f.library) : (f.pkg != nil ? since_package_id(f.pkg) : "")), f.owner != nil ? f.owner.name : f.default_of != nil ? f.default_of.name : "", f.name)
	for t in inst.to {
		part := t.kind == .Variant || (t.kind == .Named && len(t.args) > 0) ? variant_part(of, t) : ""
		sbprintf(&identity, ",%s%s", type_key(t), part)
	}
	if had, apart := grew_params(f); had > 0 && len(f.params) > had do strings.write_string(&identity, apart)
	strings.write_string(&identity, given_apart(f, inst.to))
	return strings.to_string(identity)
}

// `type_key`, and which variant each type argument is when a method of `t`'s that a table or helper calls, those `iface` has or `method`, can tell
// a variant from its union (see `variant_part`). `Box<Shape.Circle>`'s table calls other instances than `Box<Shape>`'s then, and otherwise it's
// the same table. Which function types are in `t` are in it too, as in `find_instance`'s key, so `Box<fn(): int>`'s table isn't
// `Box<fn(int): string>`'s, whose methods are other instances; a type that has none has the key, and the C, it had.
key_apart :: proc(t: ^Type, iface: ^Type, method: ^Fn_Info = nil) -> string {
	key := type_key(t)
	if has_a_fn_type(t) do key = tprintf("%s;%s", key, described_name(t))
	if t.kind != .Named do return key
	has_variant := false
	for a in t.args do if prune(a).kind == .Variant do has_variant = true
	if !has_variant do return key
	methods := make([dynamic]^Fn_Info, context.temp_allocator)
	if method != nil do append(&methods, method)
	if iface != nil {
		for name in iface.info.methods {
			if own, ok := t.info.methods[name]; ok do append(&methods, own)
		}
	}
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, key)
	apart := false
	for a in t.args {
		part := ""
		for m in methods do if p := variant_part(m, a); len(p) > len(part) do part = p
		if part != "" do apart = true
		sbprintf(&b, ",%s", part)
	}
	return strings.to_string(b) if apart else key
}

// Whether a function type is in `t`, which its key doesn't tell from another.
has_a_fn_type :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	if t.kind == .Fn do return true
	for a in t.args do if has_a_fn_type(a) do return true
	for m in type_members(t) do if has_a_fn_type(m) do return true
	return false
}

// What a variant adds to the key and the name of `f`'s instance: nothing where `f` can't tell it from its union, its name where it can, and a `~`
// after that for one that was handed rather than meant (see `taken_apart`), where `f` hands it to something that asks what a type is, which
// widens only that one. `plain<E>(x: E) { asks(x) }` is the same for `Kinds` and a `Kinds.Late` that was handed to it, and another for one
// matched out.
variant_part :: proc(f: ^Fn_Info, t: ^Type) -> string {
	t := prune(t)
	if t.kind == .Named do return held_part(t)
	if t.kind != .Variant do return ""
	seen := sees(f)
	if t.taken_apart do return variant_suffix(t) if .Meant in seen else ""
	if .Handed not_in seen do return ""
	return fmt.tprintf("%s~", variant_suffix(t)) if .Tells in seen else variant_suffix(t)
}

// What `f` can tell apart, for `variant_part`. A template sees a variant of either kind, and so does a built-in that writes out a type's name.
// Another generic sees what it hands its own type parameters to, as they are: at a call that asks what a type is, a variant that's meant stays
// one and one that's handed is its union (`Res_Call.asks`), and anywhere else both are passed on.
@(private = "file")
sees :: proc(f: ^Fn_Info) -> Seen {
	ALL :: Seen{.Meant, .Handed, .Tells}
	f := f.taken != nil ? f.taken : f // a default a type took sees what the default does
	if f.decl.body == nil do return asks_what_type(f) ? {.Meant, .Handed} : {}
	if key, made := g.made_without[f]; made do f = key.f // what's checked is the function as written
	if known, ok := g.sees_of[f]; ok {
		if known.busy do gf.sees_cycle = true
		return known.seen
	}
	ready_body(f)
	g.sees_of[f] = {busy = true}
	outer := gf.sees_cycle
	gf.sees_cycle = false
	seen := f.decl.reads_types ? Seen{.Meant, .Handed} : Seen{}
	uses := c.generic_uses[f] // copied, as Odin ranges over a missing key's nil
	for e in uses {
		if seen == ALL do break
		callee: ^Fn_Info
		to: []^Type
		asks: u64
		#partial switch res in e.res {
		case Res_Call: callee, to, asks = res.f, res.to, res.asks
		case Res_Fn: callee, to, asks = res.f, res.to, res.asks
		case: continue
		}
		for t, i in to {
			if p := prune(t); p == nil || p.kind != .Param {
				seen += sees_through(t)
				continue
			}
			if i < 64 && asks & (1 << u64(i)) != 0 do seen += {.Meant, .Tells}
			else do seen += sees(callee)
		}
	}
	implicit := c.implicit_uses[f]
	for e in implicit {
		if seen == ALL do break
		seen += sees_through(e.type)
	}
	// A partial answer that leaned on a function still being worked out further up can grow once that one's done, so it's only kept at the top.
	if seen == ALL || !gf.sees_cycle do g.sees_of[f] = {seen = seen}
	else do delete_key(&g.sees_of, f)
	gf.sees_cycle = outer || (gf.sees_cycle && seen != ALL)
	return seen
}

// What a generic type holding a variant, at any depth, adds to a key: what its methods would be made for. A generic can run them with no call
// written, as `Box<Kinds.Late>`'s `toString` where it's shown and `compare` where it's put in order, or `List<Box<Kinds.Late>>`'s items' where
// that's sorted, and any of them through a bound, as `x.label()` on a `T: Labelled`. Nothing, as for most types, where none can tell.
held_part :: proc(t: ^Type) -> string {
	if !holds_variant(t) do return ""
	b := strings.builder_make(context.temp_allocator)
	apart := false
	for a, i in t.args {
		a := prune(a)
		part := ""
		if a.kind == .Variant {
			for _, m in t.info.methods do if tells_held(m) do if p := variant_part(m, a); len(p) > len(part) do part = p
		} else do part = held_part(a)
		apart = apart || part != ""
		sbprintf(&b, "%s%s", i == 0 ? "<" : ",", part)
	}
	if !apart do return ""
	strings.write_byte(&b, '>')
	return strings.to_string(b)
}

holds_variant :: proc(t: ^Type) -> bool {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) do return false
	for a in t.args {
		if p := prune(a); p != nil && (p.kind == .Variant || holds_variant(p)) do return true
	}
	return false
}

// What a value of a generic type holding a type parameter, at any depth, as `Box<T>` or `List<Box<T>>`, sees of it with no call written:
// what the methods of the type that holds it see (see `held_part`). Marshalling, equality and hashing can't tell a variant from its union, so
// the `__` methods are left out: a `T: Marshal` is always the union, and the other two go by the C type.
@(private = "file")
sees_through :: proc(t: ^Type) -> Seen {
	t := prune(t)
	if t == nil || (t.kind != .Named && t.kind != .Variant) || len(t.args) == 0 do return {}
	seen: Seen
	for a in t.args {
		p := prune(a)
		if p == nil do continue
		if p.kind != .Param {
			seen += sees_through(p)
			continue
		}
		for _, m in t.info.methods do if tells_held(m) do seen += sees(m)
	}
	return seen
}

// A method that could tell what its type holds: the program's or a library's own, as the prelude's `List`, `Option` and the rest only pass
// what they hold on, show it or order it, and none of the `__` ones that marshalling makes.
@(private = "file")
tells_held :: proc(m: ^Fn_Info) -> bool {
	return m.library != "prelude" && !strings.has_prefix(m.name, "$")
}

// A variant a call hands to a function that asks what a type is, as `asks` marks, is its union there, unless it's meant (see `taken_apart`).
// The checker did this where it knew the type, and this is the same where it was still a type parameter.
widen_handed :: proc(to: []^Type, asks: u64) {
	if asks == 0 do return
	for t, i in to {
		if i < 64 && asks & (1 << u64(i)) != 0 && t.kind == .Variant && !t.taken_apart do to[i] = parent_of(t)
	}
}

// `specialize`, found first by the numbers of up to four interned types, as `find_instance` finds an instance, which is what their key finds.
// Not for a template whose loops are over a call's `comptime` arguments, which are part of its key.
specialized_for :: proc(f: ^Fn_Info, types: []^Type, asked_in: ^Source_File, at: ^Expr, by: ^Instance) -> ^Specialization {
	quick := Instance_Key{f = f}
	remembered := len(types) <= len(quick.ids) && len(f.decl.value_loops) == 0
	for t, i in types {
		if !remembered do break
		if !is_interned(t) do remembered = false
		else do quick.ids[i] = t.canon_id
	}
	if remembered {
		if made, ok := g.made_of[quick]; ok do return made
	}
	made := specialize(f, types, asked_in, at, by)
	if remembered do g.made_of[quick] = made
	return made
}

// A template, made for these types: see comptime.odin. Its checking messages are reported in each pass, as the first pass's are taken back.
specialized :: proc(f: ^Fn_Info, types: []^Type, at: ^Expr) -> ^Fn_Info {
	made := specialized_for(f, types, gf.file, at, gf.emitting)
	if made in g.specializations_said do return made.f
	// While a strict pass lowers a function, it's said when the function is published, in its order: see `Lab_Fn_Log`.
	if log := lab_logging(); log != nil do append(&log.said, made)
	else do specialization_say(made)
	return made.f
}

// What checking a template's instance said, reported once per pass.
specialization_say :: proc(made: ^Specialization) {
	if made in g.specializations_said do return
	g.specializations_said[made] = true
	for s in made.said {
		if d := report(s.file, s.d.pos, s.d.end, s.d.message, s.d.help); d != nil do d.fix, d.related = s.d.fix, s.d.related
	}
}

@(private = "file")
declare_instance :: proc(inst: ^Instance) {
	// Request the layouts first: their helpers can write prototypes too.
	ret := ctype(inst.ret).name
	local: [16]string
	n := len(inst.params)
	params := n <= len(local) ? local[:n] : make([]string, n, context.temp_allocator)
	for t, i in inst.params do params[i] = declared_ctype(t)
	write :: proc(ret, name: string, params: []string) {
		sbprintf(&g.protos, "static %s %s(", ret, name)
		for t, i in params {
			if i > 0 do strings.write_string(&g.protos, ", ")
			sbprintf(&g.protos, "%s sl_a%d", t, i)
		}
		if len(params) == 0 do strings.write_string(&g.protos, "void")
		strings.write_string(&g.protos, ");\n")
	}
	inst.prototype[0] = strings.builder_len(g.protos)
	write(ret, inst.name, params)
	inst.prototype[1] = strings.builder_len(g.protos) - len(";\n")
	if inst.lent_name != "" do write(ret, inst.lent_name, params)
}

// Fetch just before copying into the definition: discovery can grow g.protos.
instance_prototype :: proc(inst: ^Instance, owned := false) -> string {
	from, end := inst.prototype[0], inst.prototype[1]
	if !owned && inst.lent_name != "" {
		size := end - from + len(inst.lent_name) - len(inst.name)
		from = end + len(";\n")
		end = from + size
	}
	return strings.to_string(g.protos)[from:end]
}

concrete_all :: proc(types: []^Type) -> []^Type {
	out := make([]^Type, len(types))
	for t, i in types do out[i] = mono(t)
	return out
}

// What `$isType<A, B>()` or `$isVoid<T>()` comes to once `T` is settled, if that's the whole condition.
known_condition :: proc(cond: ^Expr) -> (taken, known: bool) {
	if _, is_call := cond.v.(Call); !is_call do return false, false
	res, resolved := cond.res.(Res_Call)
	if !resolved || res.f == nil || res.f.owner != nil || res.f.pkg != c.prelude || res.f.decl.body != nil do return false, false
	switch res.f.name {
	case "$isType":
		return types_equal(canon(mono(res.to[0])), canon(mono(res.to[1]))), true
	case "$isVoid":
		return mono(res.to[0]).kind == .Void, true
	case "$marked":
		return marked_key(res.to) in marks_known, true
	}
	return false, false
}

marked_key :: proc(types: []^Type) -> string {
	return tprintf("%s|%s", type_key(canon(mono(types[0]))), type_key(canon(mono(types[1]))))
}
