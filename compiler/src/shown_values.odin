package sloppy

// How a value is shown, as `toString` and interpolation show it. Apart from codegen.odin so it outlives the C generator.

import "core:slice"
import "core:strings"

// The method `${value}` calls, if its type has one. Numbers and strings don't: `int.toString` is written with `${self}`. With `name` as `debug`, it's the
// form a type gives for `debug()` and inside other values instead, such as a URL's with its password as `***`, where its `toString` has to show it.
to_string_method :: proc(t: ^Type, name := "toString") -> ^Fn_Info {
	if t.kind != .Named && t.kind != .Variant do return nil
	f, ok := t.info.methods[name]
	if !ok || !f.has_self || !refines_only(f, t.args) do return nil
	// Anything else it takes has a default written out, which `show_call` gives it.
	for p, i in f.params {
		if !p.has_default || !is_default_literal(f.decl.args[i].default) do return nil
	}
	ret := prune(f.ret)
	if ret == nil || ret.kind != .Prim || ret.prim != .String do return nil
	return f
}

// The method that shows a value: inside another value, its `debug` if it has one, and otherwise its `toString`.
show_method :: proc(t: ^Type, inside: bool) -> ^Fn_Info {
	if inside {
		if f := to_string_method(t, "debug"); f != nil do return f
	}
	return to_string_method(t)
}

// A type of one value holding something with a `toString` of its own shows as that, unless it has one too. Otherwise `type Password(Redacted<string>) where ...` would go straight to the fields.
shown_as :: proc(t: ^Type, inside := true) -> ^Type {
	t := canon(t)
	for t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil && show_method(t, inside) == nil && !hides_its_insides(t) {
		base := canon_in(t.info.base, t.info.params, t.args)
		if base.kind != .Named do break
		t = base
	}
	return t
}

// C that appends a value as it's shown inside another, or by itself in `${value}` when not `inside`. This goes by type and not by C type, as a new type is
// its base in memory. `value` is borrowed, and `toString` owns its `self` like any function, so it gets a reference of its own. Inside
// another, a value of an interface is what it holds, shown as that would be (`held_show`), as its `toString` needn't hide what that type's
// `debug` does.
show_call :: proc(t: ^Type, b, value: string, inside := true) -> string {
	t := shown_as(t, inside)
	if inside && shows_what_it_holds(t) do return held_show_call(t, b, value, false)
	ct := ctype(t)
	f := show_method(t, inside)
	if f == nil && hides_its_insides(t) do return tprintf("sl_b_text(%s, %s);", b, c_string(t.info.name))
	if f == nil do return tprintf("%s(%s, %s);", need_show(ct, t), b, value)
	call: string
	if f.owner.kind == .Interface {
		index := 0
		for name, i in sorted_methods(f.owner) {
			if name == f.name do index = i
		}
		call = tprintf("((SlString *(*)(SlObj *))%s.vt[%d])(%s.self)", value, index, value)
	} else {
		inst := instance(f, own_params(f), t.args)
		defaults := strings.builder_make(context.temp_allocator)
		for _, i in f.params do sbprintf(&defaults, ", %s", default_c(f.decl.args[i].default, inst.params[i + 1]))
		call = tprintf("%s(%s%s)", inst.name, value, strings.to_string(defaults))
	}
	// If it panics or is cancelled there's no string, and whatever is around it mustn't call any more of them.
	if g.tasks do return tprintf("if (!sl_unwinding) {{ %s SlString *sl_shown = %s; if (sl_shown) {{ sl_b_string(%s, sl_shown); sl_release(sl_shown); }} }}", retain_of(ct, value), call, b)
	return tprintf("{{ %s SlString *sl_shown = %s; sl_b_string(%s, sl_shown); sl_release(sl_shown); }}", retain_of(ct, value), call, b)
}

// A prelude type that's only what the runtime holds for it, behind `$Erased`, as `Atom`, `Cancel` and `Weak` are. It shows as its name, as a
// `Channel` does: its fields are nothing a program can read.
hides_its_insides :: proc(t: ^Type) -> bool {
	erased :: proc(t: ^Type) -> bool {
		t := canon(t)
		if t.kind != .Named do return false
		if t.info.is_prelude && t.info.name == "$Erased" do return true
		for a in t.args do if erased(a) do return true
		return false
	}
	if t.kind != .Named || !t.info.is_prelude do return false
	if t.info.kind == .Distinct do return t.info.base != nil && erased(t.info.base)
	if t.info.kind != .Record || len(t.info.fields) == 0 do return false
	for f in t.info.fields do if !erased(f.type) do return false
	return true
}

// C for what `${value}` writes: a string as itself, not quoted. Quotes are for strings shown inside other values. `debug()` is this with a type's
// own `debug` chosen as it is `inside` another value.
interpolate_call :: proc(t: ^Type, b, value: string, inside := false) -> string {
	t := shown_as(t, inside)
	if inside && shows_what_it_holds(t) do return held_show_call(t, b, value, true)
	if show_method(t, inside) == nil && is_string_ct(ctype(t)) do return tprintf("sl_b_string(%s, %s);", b, value)
	if show_method(t, inside) == nil && t.kind == .Prim && t.prim == .Char do return tprintf("sl_b_char(%s, %s);", b, value)
	return show_call(t, b, value, inside)
}

// The runtime's function that shows a value of a primitive type inside another.
prim_shown :: proc(ct: ^C_Type, t: ^Type) -> string {
	switch {
	case is_string_ct(ct): return "sl_b_quoted"
	case t.prim == .Bool: return "sl_b_bool"
	case t.prim == .Char: return "sl_b_char_quoted"
	case t.prim == .F32: return "sl_b_f32"
	case t.prim == .Decimal: return "sl_b_dec"
	case is_float_prim(t.prim): return "sl_b_float"
	case t.prim == .U8, t.prim == .U16, t.prim == .U32, t.prim == .U64: return "sl_b_uint"
	}
	return "sl_b_int"
}

// The prelude's `debug`, which takes limits.
is_debug :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.owner == nil && f.library == "prelude" && f.name == "debug"
}

sorted_methods :: proc(info: ^Named_Info) -> []string {
	names := make([dynamic]string)
	for name in info.methods do append(&names, name)
	slice.sort(names[:])
	return names[:]
}

// Whether `debug` shows a value of `t` by what it holds: a value of an interface that can be one.
shows_what_it_holds :: proc(t: ^Type) -> bool {
	return t.kind == .Named && t.info.kind == .Interface && !is_bound_only(t.info)
}

// C that shows what `value`, of the interface `t`, holds, as `debug` shows a value of that type: with `debug`'s limits, `c`, if
// `with_limits`, and `top` if it's the value `debug` was given, which shows a string unquoted. See `held_show`.
held_show_call :: proc(t: ^Type, b, value: string, top: bool, with_limits := false) -> string {
	d := held_show(t, with_limits)
	return tprintf("%s_made(); %s(%s%s, %s.self, %s.vt, %s);", d, d, b, with_limits ? ", c" : "", value, value, top ? "true" : "false")
}

// The function that names the type a value of `iface` holds, for `shape.nameOfValue`. Only the program's tables know which types it can be,
// so it's a `dispatch` with a case for each, made as they are, and a program that doesn't ask has none.
held_name_dispatch :: proc(iface: ^Type) -> string {
	key := tprintf("name %s", type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.ret, d.names = iface, "nameOfValue", t_string, true
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// The function that shows what a value of `iface` holds, as `debug` shows a value of that type, `with_limits` for `debug` given any. Only the
// program's tables know which types it can be, so it's a `dispatch` with a case for each, as `held_name_dispatch` is, and a program that never shows
// one has none, and its tables are as they'd be without it. Each case is given whether the value is `debug`'s own, which shows a string
// unquoted.
held_show :: proc(iface: ^Type, with_limits: bool) -> string {
	key := tprintf("%s %s", with_limits ? "cut" : "show", type_key(iface))
	d, made := g.dispatch_of[key]
	if !made {
		d = new(Dispatch)
		d.name = aprintf("dyn_%d", stable_id(tprintf("dyn %s", key)))
		d.iface, d.method, d.shows = iface, "debug", with_limits ? .Cut : .Plain
		d.at, d.file, d.by = gf.at, gf.file, gf.emitting
		g.dispatch_of[strings.clone(key)] = d
		append(&g.dispatches, d)
		sbprintf(&g.protos, "static void %s_made(void);\n%s;\n", d.name, dispatch_signature(d))
	}
	if c.started_lets > 0 do needs(d.name)
	return d.name
}

// `nameOf<T>()`, which is text known once `T` is, so it's never called: see `finish_call`.
is_name_of :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.owner == nil && f.pkg == c.prelude && f.name == "nameOf" && f.decl.body == nil
}

// `"${value}"`, all of the text, of a value with a `toString` of its own, is what that gives: the call, as `value.toString()`, with nothing
// built around it.
shown_by_call :: proc(e: ^Expr, v: String_Lit, inside := false, through_distinct := false) -> (^Expr, bool) {
	if len(v.parts) != 1 || v.segments[0] != "" || v.segments[1] != "" do return nil, false
	part := v.parts[0]
	t := canon(mono(part.type))
	if g.ir_only != nil && t.kind == .Variant do t = parent_of(t)
	if through_distinct do t = shown_as(t, inside)
	if t.kind != .Named do return nil, false
	if !through_distinct && shown_as(t, inside) != t do return nil, false
	f := show_method(t, inside)
	if f == nil || f.owner == nil || f.owner != t.info do return nil, false
	from, to: []^Type
	if len(f.owner.params) > 0 {
		owner := own_params(f)
		from = slice.concatenate([][]^Type{owner, f.tparams})
		mine := make([]^Type, len(f.tparams))
		for p, i in f.tparams {
			at, refines := slice.linear_search(owner, p)
			if !refines || at >= len(t.args) do return nil, false
			mine[i] = t.args[at]
		}
		to = slice.concatenate([][]^Type{t.args, mine})
	} else if len(f.tparams) > 0 {
		return nil, false
	}
	callee := new(Expr)
	callee.pos, callee.end = part.pos, part.end
	callee.v = Field_Expr{base = part, name = f.name, name_pos = part.pos, name_end = part.end}
	call := new(Expr)
	call.pos, call.end, call.type = e.pos, e.end, e.type
	call.v = Call{callee = callee}
	call.res = res_call_with(f, from, to, make([]^Expr, len(f.params)), part, 0)
	return call, true
}

// Whether what `main` failed with is said as `${value}` says it, with no name: an `Error`, a primitive, or a union of only those.
says_failed_as_text :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Set {
		for m in type_members(t) do if !says_failed_as_text(m) do return false
		return true
	}
	return t.kind == .Prim || t.kind == .Named && t.info == error_info
}
