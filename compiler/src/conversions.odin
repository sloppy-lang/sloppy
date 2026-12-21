package sloppy

// A value converted to the type that's wanted: to an interface, through its table of methods, and a function to the function type that's
// wanted. Apart from codegen.odin so they outlive the C generator.

import "core:slice"
import "core:strings"

// A function that turns one representation into another, or "" if they're already the same in memory.
conversion :: proc(from, to: ^Type) -> string {
	// Four calls in five are from a type to the very same one, which needs neither of their C types.
	if from == to do return ""
	if s := g.lab_saving; s == nil || !s.on do return conversion_of(from, to)
	was := lab_ask_begin(&g)
	name := conversion_of(from, to)
	if lab_ask_end(&g, was) do lab_ask_conversion(&g, from, to, name)
	return name
}

@(private = "file")
conversion_of :: proc(from, to: ^Type) -> string {
	from, to := canon(from), canon(to)
	if from.kind == .Variant do from = parent_of(from)
	if to.kind == .Variant do to = parent_of(to)
	// Every function value is a `SlClosure *`, but what its C function takes and gives is its type's.
	if from.kind == .Fn && to.kind == .Fn do return fn_adapter(from, to)
	from_ct, to_ct := ctype(from), ctype(to)
	// The same in memory is no conversion, but for a type of one value that holds the interface, or holds one that does: as the interface's
	// value it's itself, boxed with its own table, as one holding an `int` is. Only the type itself, `from == to`, is held as it is.
	if from_ct == to_ct && !(to.kind == .Named && to.info.kind == .Interface && is_one_value(from)) do return ""

	key := tprintf("%s>%s", from_ct.key, to_ct.key)
	from_id := from_ct.id
	// A type of one value shares storage with its payload, but its
	// interface methods and its tag in a closed set are its own.
	if (to.kind == .Set || to.kind == .Named && to.info.kind == .Interface) && from.kind == .Named && from.info.kind == .Distinct {
		key = tprintf("%s>%s", type_key(from), to_ct.key)
		from_id = stable_id(tprintf("type %s", type_key(from)))
	}
	// And `Box<Shape.Circle>`'s methods can be other instances than `Box<Shape>`'s, which is the same C type: see `key_apart`.
	if to.kind == .Named && to.info.kind == .Interface {
		if apart := key_apart(from, to); apart != type_key(from) {
			key = tprintf("%s>%s", apart, to_ct.key)
			from_id = stable_id(tprintf("type %s", apart))
		}
	}
	if name, ok := g.convs[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("conv_%d_%d", from_id, to_ct.id)
	g.convs[strings.clone(key)] = name
	// One interface's value can't become another's, and what can change can't be a plain interface's value: said where it's written, or for each
	// instance, by `note_interface_value` and `check_instance`. There's nothing to make for the first.
	if to.kind == .Named && to.info.kind == .Interface && from.kind == .Named && from.info.kind == .Interface && from.info != to.info do return ""
	if c.started_lets > 0 do needs(name) // as when it's made already, so a let's start that makes it reaches the methods it boxes for
	saved_node := enter_node(name)
	defer gf.node = saved_node
	sbprintf(&g.protos, "static %s %s(%s x);\n", to_ct.name, name, from_ct.name)
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(%s x) {{\n  %s r = %s;\n", to_ct.name, name, from_ct.name, to_ct.name, to_ct.zero)

	arms := make([dynamic]Lab_Con_Arm, context.temp_allocator)
	member, table := false, ""
	switch {
	// A generic can hold a value of a type that has none, as the `e` in `Err(e)` of a closure that can't fail. It's never reached, but must be valid C.
	case from.kind == .Never || from.kind == .Void:
	case to.kind == .Set && from.kind == .Set:
		strings.write_string(&b, "  switch (x.tag) {\n")
		for m, i in type_members(from) {
			at := member_index(to, m)
			inner := conversion(m, type_members(to)[at])
			sbprintf(&b, "  case %d: r.tag = %d; r.as.sl_m%d = %s(x.as.sl_m%d); break;\n", i, at, at, inner, i)
			append(&arms, Lab_Con_Arm{i, at, inner})
		}
		strings.write_string(&b, "  default: break;\n  }\n")
	case to.kind == .Set:
		at := member_index(to, from)
		inner := conversion(from, type_members(to)[at])
		if g.lab_split_size > 0 && inner == "" && from_ct.heap && from_ct.rc && from_ct == ctype(type_members(to)[at]) {
			g.lab_set_injections[name] = at
		}
		sbprintf(&b, "  r.tag = %d;\n  r.as.sl_m%d = %s(x);\n", at, at, inner)
		member = true
		append(&arms, Lab_Con_Arm{0, at, inner})
	case to.kind == .Named && to.info == result_info && from.kind == .Named && from.info == result_info:
		ok_conv := conversion(from.args[0], to.args[0])
		err_conv := conversion(from.args[1], to.args[1])
		sbprintf(&b, "  r.tag = x.tag;\n  if (x.tag == 0) r.as.v_f_Ok.sl_p0 = %s(x.as.v_f_Ok.sl_p0);\n  else r.as.v_f_Err.sl_p0 = %s(x.as.v_f_Err.sl_p0);\n", ok_conv, err_conv)
		append(&arms, Lab_Con_Arm{0, 0, ok_conv}, Lab_Con_Arm{1, 1, err_conv})
	case to.kind == .Named && to.info == option_info && from.kind == .Named && from.info == option_info:
		inner := conversion(from.args[0], to.args[0])
		sbprintf(&b, "  r.tag = x.tag;\n  if (x.tag == 0) r.as.v_f_Some.sl_p0 = %s(x.as.v_f_Some.sl_p0);\n", inner)
		append(&arms, Lab_Con_Arm{0, 0, inner}, Lab_Con_Arm{1, 1, ""})
	case to.kind == .Named && to.info.kind == .Interface && from_ct.heap:
		table = vtable(from, to)
		sbprintf(&b, "  r.self = (SlObj *)x;\n  r.vt = %s;\n", table)
	case to.kind == .Named && to.info.kind == .Interface:
		// What isn't an object goes in a box, and that's all it costs: a call through the table is the same as for a record.
		held := held_box(from_ct)
		table = vtable(from, to)
		sbprintf(&b, "  %s *o = sl_alloc(sizeof(%s), %s);\n  o->v = x;\n  r.self = &o->h;\n  r.vt = %s;\n", held, held, from_ct.rc ? from_ct.held_drop : "NULL", table)
	case:
		sbprintf(&b, "  /* %s to %s */\n", from_ct.key, to_ct.key)
		gen_error(aprintf("the code generator can't convert `%s` to `%s` yet", type_name(from), type_name(to)))
	}
	strings.write_string(&b, "  return r;\n}\n\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	if !g.no_text {
		if table != "" do lab_con_cut(start, name, lab_con_as_interface(&g, name, from_ct, to_ct, table))
		else if len(arms) != 0 do lab_con_cut(start, name, lab_con_convert(&g, name, from_ct, to_ct, arms[:], member))
		else if from.kind == .Never || from.kind == .Void do lab_con_cut(start, name, lab_con_empty(&g, name, from_ct, to_ct))
	}
	return name
}

/*
A function value where a `fn` is wanted whose C function gives something else: one that gives a value where one that gives nothing is, or one that
never returns where one that gives a value is. `assignable` lets both through, and calling one as the other is a call through the wrong C
type, which UBSan reports. What's given is never let go of, and one given back through memory the caller passes, as a 24-byte `Option<Decimal>` is,
is written over whatever the caller passed there instead. So it's a closure that holds the value, calls it as what it is, and lets go of what it
gave, or makes it what's wanted, which for one that never returns is the zero a call that's unwinding gives. Its parameters are the same as the
value's, as `assignable` asks, and a function by name that's given defaults or whose result is converted is a closure the checker wrote already
(`wrap_named_fn`). Where the two are called the same way, as a variant's union is the variant in memory, it's "". One of each for each pair of C
signatures, so its names come from those.
*/
@(private = "file")
fn_adapter :: proc(from, to: ^Type) -> string {
	from_ret, to_ret := ctype(from.ret), ctype(to.ret)
	same := from_ret.name == to_ret.name && len(from.params) == len(to.params)
	for p, i in from.params {
		if !same do break
		same = ctype(p).name == ctype(to.params[i]).name
	}
	if same do return ""
	if len(from.params) != len(to.params) {
		gen_error(aprintf("the code generator can't call a `%s` as a `%s`", type_name(from), type_name(to)))
		return ""
	}
	key_b := strings.builder_make(context.temp_allocator)
	sbprintf(&key_b, "adapt %s(", type_key(from.ret))
	for p, i in from.params do sbprintf(&key_b, i > 0 ? ",%s" : "%s", type_key(p))
	sbprintf(&key_b, ") to %s", type_key(to.ret))
	key := strings.to_string(key_b)
	if name, ok := g.convs[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	id := stable_id(key)
	name := aprintf("conv_%d", id)
	g.convs[strings.clone(key)] = name
	if c.started_lets > 0 do needs(name)
	saved_node := enter_node(name)
	defer gf.node = saved_node

	// What it holds: the value, whose reference it takes.
	from_ct := ctype(from)
	env := aprintf("Env_%d", id)
	sbprintf(&g.types, "typedef struct {{\n  SlClosure c;\n  %s sl_c0;\n}} %s;\n", from_ct.name, env)
	if debug_lines do sbprintf(&g.debug_types, "'%s':('env','',['adapted',]),\n", env)
	trace := ""
	if v := visit_of(from_ct, from, "x->sl_c0", c_string(" wraps")); v != "" do trace = tprintf("  %s\n", v)
	shared := make([]Share_Field, 1, context.temp_allocator)
	shared[0] = Share_Field{from_ct, "x->sl_c0", ""}
	env_drop := define_drop({
		own = tprintf("env_%d", id),
		plain_header = 24,
		plain_fields = []^C_Type{from_ct},
		struct_name = env,
		body = tprintf("\n  %s *x = (%s *)o;\n  %s\n", env, env, release_of(from_ct, "x->sl_c0")),
		share = {struct_name = env, fields = shared, plain_header = 24}, // SlClosure
		trace = trace,
		shape = {kind = .Fields, header = 24, slots = []Lab_Mem_Slot{lab_mem_slot_of(from_ct, from, "sl_c0", " wraps")}},
		label = c_string("adapted function value"),
		layout = tprintf("closure, %s", layout_place(from_ct)),
	})

	// The closure's C function: the call as the value's own, with what it's given passed on as it came, since the parameters are the same.
	by_pointer := closure_takes_pointer(from.params)
	takes := strings.builder_make(context.temp_allocator)
	called_as := strings.builder_make(context.temp_allocator)
	passed := strings.builder_make(context.temp_allocator)
	strings.write_string(&takes, "(SlClosure *self")
	sbprintf(&called_as, "%s (*)(SlClosure *", from_ret.name)
	strings.write_string(&passed, "f")
	for p, i in from.params {
		ct := ctype(p)
		if by_pointer[i] {
			sbprintf(&takes, ", const %s *sl_p%d", ct.name, i)
			sbprintf(&called_as, ", const %s *", ct.name)
			sbprintf(&passed, ", sl_p%d", i)
		} else {
			sbprintf(&takes, ", %s sl_a%d", ct.name, i)
			sbprintf(&called_as, ", %s", ct.name)
			sbprintf(&passed, ", sl_a%d", i)
		}
	}
	strings.write_string(&takes, ")")
	strings.write_string(&called_as, ")")
	fn_name := aprintf("closure_%d", id)
	signature := tprintf("static %s %s%s", to_ret.name, fn_name, strings.to_string(takes))
	sbprintf(&g.protos, "%s;\n", signature)
	body := strings.builder_make(context.temp_allocator)
	sbprintf(&body, "%s {{\n  SlClosure *f = ((%s *)self)->sl_c0;\n", signature, env)
	sbprintf(&body, "  %s r = ((%s)f->fn)(%s);\n", from_ret.name, strings.to_string(called_as), strings.to_string(passed))
	if canon(to.ret).kind == .Void {
		if rel := release_of(from_ret, "r"); rel != "" do sbprintf(&body, "  %s\n", rel)
		strings.write_string(&body, "  return 0;\n}\n\n")
	} else {
		sbprintf(&body, "  return %s(r);\n}\n\n", conversion(from.ret, to.ret))
	}
	strings.write_string(&g.funcs, strings.to_string(body))

	// Making one takes the value's reference.
	sbprintf(&g.protos, "static SlClosure * %s(SlClosure * x);\n", name)
	sbprintf(&g.funcs, "static SlClosure * %s(SlClosure * x) {{\n  SlClosure * r = sl_alloc(sizeof(%s), %s);\n  r->fn = (void *)%s;\n  ((%s *)r)->sl_c0 = x;\n  return r;\n}}\n\n", name, env, env_drop, fn_name, env)
	return name
}

member_index :: proc(set: ^Type, member: ^Type) -> int {
	m := canon(member)
	if m.kind == .Variant do m = parent_of(m)
	key := type_key(m)
	for candidate, i in type_members(set) {
		if type_key(candidate) == key do return i
	}
	return 0
}

has_member :: proc(set: ^Type, member: ^Type) -> bool {
	m := canon(member)
	if m.kind == .Variant do m = parent_of(m)
	key := type_key(m)
	for candidate in type_members(set) {
		if type_key(candidate) == key do return true
	}
	return false
}

// Whether a value is being asked if it implements an interface, rather than already being a value of that interface.
asking_for_interface :: proc(target, t: ^Type) -> bool {
	return target.kind == .Named && target.info.kind == .Interface && type_key(target) != type_key(t)
}

// C that has `name` hold what's at `place`, which stays where it is, as a value of the interface. A conversion takes what it's given, so an object is
// retained after, as the same object, and what goes in a box of its own is retained before.
bind_as_interface :: proc(name, place: string, t, iface: ^Type, convert: string) -> string {
	from_ct := ctype(t)
	if from_ct.heap do return tprintf("%s = %s(%s); %s", name, convert, place, retain_of(ctype(iface), name))
	return tprintf("%s%s%s = %s(%s);", retain_of(from_ct, place), from_ct.rc ? " " : "", name, convert, place)
}

// Whether a value held as `held` can be asked for `iface` and be one: what it holds is of some type that says both. Only types that are declared say
// an interface, in a package of the program's or in the prelude, or are on an interface's list, so if none says both, the arm is the `0` it was
// before a value held as an interface could be asked, and its C is the same. `Shown`, which a type has by its `toString`, might be had by any.
could_be_both :: proc(held, iface: ^Type) -> bool {
	held, iface := canon(held), canon(iface)
	if !held_as_interface(held) || iface.kind != .Named || iface.info.kind != .Interface do return false
	if held.info == shown_info || iface.info == shown_info do return true
	pair := [2]^Named_Info{held.info, iface.info}
	if said, known := g.both_said[pair]; known do return said
	says :: proc(info, iface: ^Named_Info) -> bool {
		if info == nil do return false
		for target in info.conforms do if p := prune(target); p.kind == .Named && p.info == iface do return true
		for listed in iface.listed do if prune(listed).info == info do return true
		return false
	}
	in_package :: proc(pkg: ^Package, a, b: ^Named_Info) -> bool {
		if pkg == nil do return false
		for _, info in pkg.types do if info.kind != .Interface && says(info, a) && says(info, b) do return true
		return false
	}
	said := in_package(c.prelude, pair[0], pair[1]) || in_package(c.root, pair[0], pair[1])
	for pkg in c.packages do said = said || in_package(pkg, pair[0], pair[1])
	// A type an interface lists, as `int`, isn't in a package's types.
	for listed in pair[0].listed do said = said || says(prune(listed).info, pair[1])
	g.both_said[pair] = said
	return said
}

// Whether `p` asks a value held as an interface for another that no type of the program says both of, so no value takes it: what's in the arm isn't
// written, and what only it calls isn't in the program, as an `http` server's error whose type isn't an `HttpError` and says where too is never asked
// for its status. It's the arm's `if (0)`, with nothing in it.
asks_for_no_type :: proc(p: ^Pattern, t: ^Type) -> bool {
	if _, typed := p.v.(Pat_Typed); !typed do return false
	t := canon(t)
	target := canon(mono(c.pattern_types[p]))
	if !asking_for_interface(target, t) do return false
	if t.kind != .Set do return held_as_interface(t) && !implements_here(t, target) && !could_be_both(t, target)
	held := false
	for m in type_members(t) {
		if implements_here(m, target) || could_be_both(m, target) do return false
		held = held || held_as_interface(canon(m))
	}
	return held
}

// C that has `name` hold what the value of the interface `held` at `place` holds, as a value of `iface`, if its type says that too: the same object,
// retained, with its table for `iface`. `name` stays empty if it doesn't. See `held_as`.
bind_held_as :: proc(name, place: string, iface: ^Type, through: string) -> string {
	return tprintf("{{ void *const *as = %s(%s.vt); if (as) {{ %s.self = %s.self; %s.vt = as; %s }} }}", through, place, name, place, name, retain_of(ctype(iface), name))
}

// Use the ordinary binding code without discovering another table or
// converter. Only inspect a member while its tag is active.
lab_interface_case :: proc(out: ^strings.Builder, from, to: ^Type, part: Lab_Interface_Case) {
	t, place := from, "v"
	if part.member >= 0 {
		t = lab_result_members(from)[part.member]
		place = tprintf("v.as.sl_m%d", part.member)
		sbprintf(out, "if (v.tag == %d) ", part.member)
	}
	bind := part.lookup ? bind_held_as("r", place, to, part.name) : bind_as_interface("r", place, t, to, part.name)
	sbprintf(out, "{{ %s }} ", bind)
}

implements_here :: proc(t, iface: ^Type) -> bool {
	t := canon(t)
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return false
	return implements(t, iface) == ""
}

vtable :: proc(concrete, iface: ^Type) -> string {
	key := tprintf("%s:%s", key_apart(concrete, iface), type_key(iface))
	if name, ok := g.vtables[key]; ok {
		if c.started_lets > 0 do needs(name)
		return name
	}
	name := aprintf("vt_%d", stable_id(tprintf("vt %s", key)))
	g.vtables[strings.clone(key)] = name
	// What `dispatch` looks for, to call a method with type parameters of its own.
	iface_key := type_key(iface)
	if iface_key not_in g.tables_of do g.tables_of[strings.clone(iface_key)] = make([dynamic]Table_Made)
	append(&g.tables_of[iface_key], Table_Made{name, concrete, iface, gf.at, gf.file, gf.emitting})
	if c.started_lets > 0 do needs(name)
	saved_node := enter_node(name)
	defer gf.node = saved_node
	names := sorted_methods(iface.info)
	sbprintf(&g.protos, "static void *const %s[%d];\n", name, max(len(names), 1))
	// The table is in the order of the methods' names, which is how a call finds its place. The thunks, and what they ask to be made, are in the
	// order the interface declares them, and then any it doesn't declare, by name. A split release build counts what's made of one shape in the
	// order it was made (see `release_files`), so in the order of the names a method's rename moved its type's methods from file to file.
	thunks := make(map[string]string, context.temp_allocator)
	if decl := iface.info.iface_decl; decl != nil {
		for m in decl.methods do if m.name in iface.info.methods && m.name not_in thunks do thunks[m.name] = method_thunk(concrete, iface, m.name)
	}
	for method_name in names do if method_name not_in thunks do thunks[method_name] = method_thunk(concrete, iface, method_name)
	b := strings.builder_make()
	start := strings.builder_len(g.funcs)
	items := make([]Lab_Const, len(names))
	sbprintf(&b, "static void *const %s[%d] = {{", name, max(len(names), 1))
	for method_name, i in names {
		if thunks[method_name] != "0" do items[i] = lab_const_name(thunks[method_name])
		if i > 0 do strings.write_string(&b, ", ")
		strings.write_string(&b, thunks[method_name])
	}
	if len(names) == 0 do strings.write_string(&b, "0")
	strings.write_string(&b, "};\n\n")
	strings.write_string(&g.funcs, strings.to_string(b))
	if lab_con_wanted(&g) && !g.lab_in_bridges {
		lab_con_cut(start, name, nil)
		g.cuts[len(g.cuts)-1].only_function = "" // it's data, and stays
		lab_const_note(&g, {name = name, kind = .Table, items = items})
	}
	return name
}

// Adapts a concrete method to the shape the interface promises: an untyped self, and its return type. For a method with type parameters of its
// own, `given` says what they are, and the table's place for it is empty: each set of them has a thunk of its own, which `dispatch` calls.
method_thunk :: proc(concrete, iface: ^Type, method_name: string, given: []^Type = nil) -> string {
	declared := iface.info.methods[method_name]
	if given == nil && len(own_tparams(declared)) > 0 do return "0"
	// What a value held as an interface that says `: Marshal` is written with: the type's own writer, found as writing the type finds it, so
	// a held value is written as the type is. See `declare_wire_of`.
	if declared.decl.is_generated && is_wire_method(method_name) do return wire_thunk(concrete, iface, method_name)
	own := concrete.info.methods[method_name]
	if own == nil do own = listed_default(concrete, iface, method_name) // a type the interface lists, which has the interface's default only through it
	from, to := own_params(own), concrete.args
	iface_from, iface_to := iface.info.params, iface.args
	identity := tprintf("vt %s:%s", key_apart(concrete, iface), type_key(iface))
	if given != nil {
		from = slice.concatenate([][]^Type{own_params(own), own.tparams}, context.temp_allocator)
		to = slice.concatenate([][]^Type{concrete.args, own_type_args(own, concrete.args, given)}, context.temp_allocator)
		iface_from = slice.concatenate([][]^Type{iface.info.params, own_tparams(declared)}, context.temp_allocator)
		iface_to = slice.concatenate([][]^Type{iface.args, given}, context.temp_allocator)
		b := strings.builder_make(context.temp_allocator)
		sbprintf(&b, "%s.%s", identity, method_name)
		for t in given do sbprintf(&b, ",%s", key_telling_variants(t))
		identity = strings.to_string(b)
	}
	inst := instance(own, from, to)
	name := aprintf("thunk_%d_%s", stable_id(identity), c_field(method_name))

	param_types := make([]^Type, len(declared.params))
	for p, i in declared.params do param_types[i] = canon_in(p.type, iface_from, iface_to)
	ret := canon_in(declared.ret, iface_from, iface_to)
	ret_ct := ctype(ret)

	b := strings.builder_make()
	sbprintf(&b, "static %s %s(SlObj *self", ret_ct.name, name)
	for t, i in param_types do sbprintf(&b, ", %s sl_a%d", ctype(t).name, i)
	strings.write_string(&b, ")")
	signature := strings.clone(strings.to_string(b))
	sbprintf(&g.protos, "%s;\n", signature)

	strings.builder_reset(&b)
	self_ct := ctype(concrete)
	self := tprintf("(%s)self", self_ct.name)
	sbprintf(&b, "%s {{\n", signature)
	if !self_ct.heap {
		// It's given the box, and the method is given what's in it, as its own.
		sbprintf(&b, "  %s v = ((%s *)self)->v;\n", self_ct.name, held_box(self_ct))
		if r := retain_of(self_ct, "v"); r != "" do sbprintf(&b, "  %s\n", r)
		strings.write_string(&b, "  sl_release(self);\n")
		self = "v"
	}
	sbprintf(&b, "  %s out = %s(%s", ctype(inst.ret).name, inst.name, self)
	// A method may take a narrower or wider type than the interface says; the checker made sure they fit.
	for _, i in param_types do sbprintf(&b, ", sl_a%d", i)
	// And what it takes beyond those, each with its default, which the checker made sure is written out.
	for i in len(param_types) ..< len(own.params) do sbprintf(&b, ", %s", default_c(own.decl.args[i].default, inst.params[i + (own.has_self ? 1 : 0)]))
	strings.write_string(&b, ");\n")
	f := conversion(inst.ret, ret)
	if f != "" {
		sbprintf(&b, "  return %s(out);\n}}\n\n", f)
	} else {
		strings.write_string(&b, "  return out;\n}\n\n")
	}
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	skip := own.has_self ? 1 : 0
	if !g.no_text && len(own.params) >= len(param_types) && len(inst.params) == len(own.params) + skip && same_cts(param_types, inst.params[skip:][:len(param_types)]) {
		rest := make([dynamic]Lab_Default, context.temp_allocator)
		for i in len(param_types) ..< len(own.params) {
			t := inst.params[i + skip]
			append(&rest, Lab_Default{ctype(t), lab_const_leaf(default_c(own.decl.args[i].default, t))})
		}
		lab_con_cut(start, name, lab_con_thunk(&g, name, inst.name, self_ct, ctypes_of(param_types), ctype(inst.ret), ret_ct, f, rest[:]))
	}
	return name
}

ctypes_of :: proc(types: []^Type) -> []^C_Type {
	out := make([]^C_Type, len(types), context.temp_allocator)
	for t, i in types do out[i] = ctype(t)
	return out
}

@(private = "file")
same_cts :: proc(a, b: []^Type) -> bool {
	if len(a) != len(b) do return false
	for t, i in a do if ctype(t) != ctype(b[i]) do return false
	return true
}

// A table's place for `__marshal` or `__writeJsonSpelled`, which an interface that says `: Marshal` has: the writer of the type that's held,
// given the box, or what's in it, as its own.
@(private = "file")
wire_thunk :: proc(concrete, iface: ^Type, method_name: string) -> string {
	whole := concrete.kind == .Variant ? parent_of(concrete) : concrete
	inst := marshal_target_of(whole, method_name)
	declared := iface.info.methods[method_name]
	name := aprintf("thunk_%d_%s", stable_id(tprintf("vt %s:%s", key_apart(concrete, iface), type_key(iface))), c_field(method_name))
	ret_ct := ctype(canon_in(declared.ret, iface.info.params, iface.args))
	b := strings.builder_make()
	sbprintf(&b, "static %s %s(SlObj *self", ret_ct.name, name)
	for p, i in declared.params do sbprintf(&b, ", %s sl_a%d", ctype(canon_in(p.type, iface.info.params, iface.args)).name, i)
	strings.write_string(&b, ")")
	signature := strings.clone(strings.to_string(b))
	sbprintf(&g.protos, "%s;\n", signature)
	strings.builder_reset(&b)
	self_ct := ctype(concrete)
	self := tprintf("(%s)self", self_ct.name)
	sbprintf(&b, "%s {{\n", signature)
	if !self_ct.heap {
		sbprintf(&b, "  %s v = ((%s *)self)->v;\n", self_ct.name, held_box(self_ct))
		if r := retain_of(self_ct, "v"); r != "" do sbprintf(&b, "  %s\n", r)
		strings.write_string(&b, "  sl_release(self);\n")
		self = "v"
	}
	sbprintf(&b, "  %s%s(%s", ret_ct.name == "void" ? "" : "return ", inst.name, self)
	for _, i in declared.params do sbprintf(&b, ", sl_a%d", i)
	strings.write_string(&b, ");\n}\n\n")
	start := strings.builder_len(g.funcs)
	strings.write_string(&g.funcs, strings.to_string(b))
	param_types := make([]^Type, len(declared.params), context.temp_allocator)
	for p, i in declared.params do param_types[i] = canon_in(p.type, iface.info.params, iface.args)
	if !g.no_text && ret_ct.name != "void" && len(inst.params) == len(param_types)+1 && same_cts(param_types, inst.params[1:]) {
		lab_con_cut(start, name, lab_con_thunk(&g, name, inst.name, self_ct, ctypes_of(param_types), ctype(inst.ret), ret_ct, ""))
	}
	return name
}

// `type_key`, with each variant in it told from its union, at any depth, and one that was handed from one that was meant (see `variant_part`).
// For what's made for a set of types before it's known which method they're for, which keeps them apart if it can tell.
key_telling_variants :: proc(t: ^Type) -> string {
	p := prune(t)
	if p.kind != .Variant && !holds_variant(p) do return type_key(p)
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, type_key(p))
	if p.kind == .Variant do sbprintf(&b, "%s%s", variant_suffix(p), p.taken_apart ? "~" : "")
	for a, i in p.args do sbprintf(&b, "%s%s", i == 0 ? "<" : ",", key_telling_variants(a))
	if len(p.args) > 0 do strings.write_byte(&b, '>')
	return strings.to_string(b)
}

dispatch_signature :: proc(d: ^Dispatch) -> string {
	if d.asks != nil do return tprintf("static void *const *%s(void *const *vt)", d.name)
	switch d.shows {
	case .None:
	case .Plain: return tprintf("static void %s(SlBuilder *b, SlObj *self, void *const *vt, bool top)", d.name)
	case .Cut: return tprintf("static void %s(SlBuilder *b, SlCut *c, SlObj *self, void *const *vt, bool top)", d.name)
	}
	b := strings.builder_make(context.temp_allocator)
	sbprintf(&b, "static %s %s(SlObj *self, void *const *vt", ctype(d.ret).name, d.name)
	for t, i in d.params do sbprintf(&b, ", %s sl_a%d", ctype(t).name, i)
	strings.write_string(&b, ")")
	return strings.to_string(b)
}

// What a float has to be, once truncated, to fit: `lo <= x < hi`. A double can hold these limits exactly, unlike the largest `int`.
float_to_int_range :: proc(p: Prim) -> (lo, hi: string) {
	#partial switch p {
	case .I8: return "-128.0", "128.0"
	case .I16: return "-32768.0", "32768.0"
	case .I32: return "-2147483648.0", "2147483648.0"
	case .U8: return "0.0", "256.0"
	case .U16: return "0.0", "65536.0"
	case .U32: return "0.0", "4294967296.0"
	case .U64: return "0.0", "18446744073709551616.0"
	}
	return "-9223372036854775808.0", "9223372036854775808.0"
}
