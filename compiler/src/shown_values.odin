package sloppy

// How a value is shown, as `toString` and interpolation show it.

import "core:slice"

// The method `${value}` calls, if its type has one. Numbers and strings don't: `int.toString` is written with `${self}`. With `name` as `debug`, it's the
// form a type gives for `debug()` and inside other values instead, such as a URL's with its password as `***`, where its `toString` has to show it.
to_string_method :: proc(t: ^Type, name := "toString") -> ^Fn_Info {
	if t.kind != .Named && t.kind != .Variant do return nil
	f, ok := t.info.methods[name]
	if !ok || !f.has_self || !refines_only(f, t.args) do return nil
	// Anything else it takes has a default written out, which its call is given.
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

// `nameOf<T>()`, which is text known once `T` is, so it's never called.
is_name_of :: proc(f: ^Fn_Info) -> bool {
	return f != nil && f.owner == nil && f.pkg == c.prelude && f.name == "nameOf" && f.decl.body == nil
}

// `"${value}"`, all of the text, of a value with a `toString` of its own, is what that gives: the call, as `value.toString()`, with nothing
// built around it.
shown_by_call :: proc(e: ^Expr, v: String_Lit, inside := false, through_distinct := false) -> (^Expr, bool) {
	if len(v.parts) != 1 || v.segments[0] != "" || v.segments[1] != "" do return nil, false
	part := v.parts[0]
	t := canon(mono(part.type))
	if t.kind == .Variant do t = parent_of(t)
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
