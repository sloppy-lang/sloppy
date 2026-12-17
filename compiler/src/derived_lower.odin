package sloppy

import "core:fmt"
import "core:strings"

// `type OrderLineOut = view OrderLine { ... }` and `type UpdateUser = changes User { ... }`: a type declared from another by listing which of its
// fields it has. Each becomes an ordinary record here, before anything else looks at it, with its fields' types taken from the source type, so
// `Marshal`, paths and the rest are generated for it as for a hand-written record. What's made beside it is written as Sloppy, as
// marshal_lower.odin does: a view's `from`, and a change's `applyTo`, `setFields` and `then`.
//
// The source type is either this package's, which hasn't been checked yet, so its fields are read as written, or another package's, which has been
// checked, so a field's type is known but not how to write it here. Such a type is pinned: given a name only generated code has, which means that
// type. See `pins` in packages.odin.
//
// Of a generic record, a view says what it's given, as `view Box<T>` or `view Box<int>`, and each field's type is written with the record's
// parameters replaced by that, so what's made is text as for any other. A generic one is generic in its own parameters, as `BoxOut<T>`.
lower_derived :: proc(file: ^Source_File, ast: ^File_AST) {
	before := enter_phase(.Lower)
	defer enter_phase(before)
	if len(file.diagnostics) > 0 do return
	// One per package, with the previous one restored after, since lowering a change loads a library, which is lowered in the middle of this.
	outer := derived_state
	derived_state = make(map[^Type_Decl]Derived_State)
	defer {
		delete(derived_state)
		derived_state = outer
	}
	// A record's rule, as a method that can be called on a made value, which is what a change does with what it made. The rule's own
	// function belongs to its package, and this method to the record, so a change of another package's record can call it.
	for d in ast.types {
		if d.kind != .Record || d.rule == nil || d.derived != nil || d.is_generated do continue
		parse_generated(file, fmt.tprintf("%sfn %s.$holds(self): bool {{\nreturn %s(self)\n}}\n", d.is_pub ? "pub " : "", d.name, rule_fn_name(d.name)), d.pos, d.end, ast)
	}
	for d in ast.types {
		if text := rule_run_source(file, ast, d); text != "" do parse_generated(file, text, d.pos, d.end, ast)
	}
	for d in ast.types do if len(d.values) > 0 do lower_values(file, ast, d)
	// By index, as each adds a function.
	for i := 0; i < len(ast.fns); i += 1 {
		d := ast.fns[i]
		for &loop in d.value_loops {
			if text := value_loop_source(file, d, &loop); text != "" do parse_generated(file, text, d.pos, d.end, ast)
		}
	}
	// By index, since a change written inside another adds a type.
	for i := 0; i < len(ast.types); i += 1 {
		if ast.types[i].derived != nil do lower_one(file, ast, ast.types[i])
	}
}

@(private = "file")
Derived_State :: enum {
	Lowering,
	Done,
}

@(private = "file")
derived_state: map[^Type_Decl]Derived_State

// A view's or change's source type: this package's, by its declaration, or another's, by what checking found.
@(private = "file")
Derived_Target :: struct {
	decl:  ^Type_Decl,
	info:  ^Named_Info,
	text:  string, // how its type is written here, with what it's given, as `Box<T>`
	// A generic one's parameters, each with the text it's given here: `A` is `X` in `view Pair<X, string>`.
	subst: map[string]string,
	own:   string, // the view or change itself, as a type: `BoxOut<T>`, or `BoxOut`
	lit:   string, // the name a literal of the record is written with, as `Box`, with what it's given worked out
}

// One member a view or a change names in its source type.
@(private = "file")
Member :: struct {
	found:     bool,
	is_method: bool,
	text:      string, // its type, as it can be written here
	expr:      ^Type_Expr, // as written, for this package's
	type:      ^Type, // as known, for another package's
	why:       string, // why it can't be used, if it can't
}

// A name for a type that's known but can't be written here, as when another package's field has a type this file never imported.
@(private = "file")
pinned :: proc(t: ^Type) -> string {
	name := fmt.aprintf("$Pinned%d", len(c.pkg.pins) + 1) // a capital after the `$`, as the parser reads `Name { ... }` as a record literal only then
	c.pkg.pins[name] = t
	return name
}

// A type of this package's generic record as written, with each of its parameters replaced by what the view gives it. Text the parser reads, or
// what was written if nothing's replaced, so a type that needs nothing keeps its place in the file.
@(private = "file")
subst_text :: proc(file: ^Source_File, te: ^Type_Expr, subst: map[string]string) -> (text: string, changed: bool) {
	if te == nil do return "", false
	switch v in te.v {
	case Type_Name:
		if len(v.parts) == 1 && len(v.args) == 0 {
			if to, is_param := subst[v.parts[0]]; is_param do return to, true
		}
		args := make([dynamic]string, context.temp_allocator)
		for a in v.args {
			text, ok := subst_text(file, a, subst)
			changed ||= ok
			append(&args, text)
		}
		if !changed do return type_text(file, te), false
		if strings.has_prefix(v.parts[0], "$Tuple") do return fmt.tprintf("(%s)", strings.join(args[:], ", ", context.temp_allocator)), true
		return fmt.tprintf("%s<%s>", strings.join(v.parts, ".", context.temp_allocator), strings.join(args[:], ", ", context.temp_allocator)), true
	case Type_Optional:
		inner, ok := subst_text(file, v.inner, subst)
		if !ok do return type_text(file, te), false
		// `T?` of an optional `T` is an optional inside an optional, which is written so.
		_, nested := v.inner.v.(Type_Optional)
		if nested || strings.has_suffix(inner, "?") do return fmt.tprintf("Option<%s>", inner), true
		return fmt.tprintf("%s?", inner), true
	case Type_Union:
		parts := make([dynamic]string, context.temp_allocator)
		for m in v.members {
			text, ok := subst_text(file, m, subst)
			changed ||= ok
			append(&parts, text)
		}
		if !changed do return type_text(file, te), false
		return strings.join(parts[:], " | ", context.temp_allocator), true
	case Type_Fn:
		parts := make([dynamic]string, context.temp_allocator)
		for p in v.params {
			text, ok := subst_text(file, p, subst)
			changed ||= ok
			append(&parts, text)
		}
		ret := ""
		if v.ret != nil {
			text, ok := subst_text(file, v.ret, subst)
			changed ||= ok
			ret = fmt.tprintf(": %s", text)
		}
		if !changed do return type_text(file, te), false
		return fmt.tprintf("%sfn(%s)%s", v.mutable ? "mutable " : "", strings.join(parts[:], ", ", context.temp_allocator), ret), true
	}
	return type_text(file, te), false
}

// Whether a type holds any of these parameters.
@(private = "file")
holds :: proc(t: ^Type, params: []^Type) -> bool {
	t := prune(t)
	if t == nil do return false
	#partial switch t.kind {
	case .Param:
		for p in params do if p == t do return true
	case .Named, .Variant:
		for a in t.args do if holds(a, params) do return true
	case .Fn:
		for a in t.params do if holds(a, params) do return true
		return holds(t.ret, params)
	case .Set:
		for a in type_members(t) do if holds(a, params) do return true
	}
	return false
}

// The same for another package's generic record, whose field types are known but perhaps can't be written here: each part that holds none of its
// parameters is pinned, and what's around them is written out, with a pinned name for a type that isn't the prelude's. "" if it can't be written.
@(private = "file")
subst_source :: proc(t: ^Type, params: []^Type, subst: map[string]string) -> string {
	t := prune(t)
	if t == nil do return ""
	if !holds(t, params) do return pinned(t)
	#partial switch t.kind {
	case .Param:
		return subst[t.name]
	case .Named:
		args := make([dynamic]string, context.temp_allocator)
		for a in t.args {
			text := subst_source(a, params, subst)
			if text == "" do return ""
			append(&args, text)
		}
		joined := strings.join(args[:], ", ", context.temp_allocator)
		if t.info.is_tuple do return fmt.tprintf("(%s)", joined)
		if t.info == option_info && !strings.has_suffix(joined, "?") do return fmt.tprintf("%s?", joined)
		// A pinned name stands for the generic type itself here, and what it's given is written after it.
		head := t.info.is_prelude ? t.info.name : pinned(t)
		return fmt.tprintf("%s<%s>", head, joined)
	case .Fn:
		args := make([dynamic]string, context.temp_allocator)
		for a in t.params {
			text := subst_source(a, params, subst)
			if text == "" do return ""
			append(&args, text)
		}
		ret := ""
		if t.ret != nil && prune(t.ret).kind != .Void {
			text := subst_source(t.ret, params, subst)
			if text == "" do return ""
			ret = fmt.tprintf(": %s", text)
		}
		return fmt.tprintf("%sfn(%s)%s", t.mutable ? "mutable " : "", strings.join(args[:], ", ", context.temp_allocator), ret)
	}
	return ""
}

@(private = "file")
lower_one :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) {
	if state, seen := derived_state[d]; seen {
		if state == .Lowering do report(file, d.pos, d.end, fmt.tprintf("`%s` is made from itself", d.name), "Make it of a type declared by its fields.")
		return
	}
	derived_state[d] = .Lowering
	defer derived_state[d] = .Done
	word := d.derived.changes ? "change" : "view"
	if d.rule != nil {
		report(file, d.rule.pos, d.rule.end, fmt.tprintf("a %s has no rule of its own", word), d.derived.changes ? "Take the `where` out. `applyTo` checks the rule of what it makes." : "Take the `where` out. A view is made from a value that has passed its own rule.")
		return
	}
	if d.is_mutable || d.is_opaque {
		report(file, d.pos, d.end, fmt.tprintf("a %s can't be `%s`", word, d.is_mutable ? "mutable" : "opaque"))
		return
	}
	target, ok := target_of(file, ast, d, word)
	if !ok do return
	d.derived.target, d.derived.target_info = target.decl, target.info
	seen := make(map[string]bool, context.temp_allocator)
	for item in d.derived.items {
		if seen[item.name] {
			report(file, item.pos, item.end, fmt.tprintf("`%s` is listed twice", item.name))
			return
		}
		seen[item.name] = true
	}
	if d.derived.changes {
		lower_changes(file, ast, d, target)
	} else {
		lower_view(file, ast, d, target)
	}
}

@(private = "file")
target_of :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl, word: string) -> (target: Derived_Target, ok: bool) {
	te := d.derived.of
	refuse :: proc(file: ^Source_File, te: ^Type_Expr, word: string, why: string) {
		report(file, te.pos, te.end, fmt.tprintf("a %s is of a record, and %s", word, why), "Make it of a type declared with fields, as `type User = { ... }`.")
	}
	name, is_name := te.v.(Type_Name)
	if !is_name || len(name.parts) > 2 {
		refuse(file, te, word, "this isn't the name of one")
		return
	}
	target.text = type_text(file, te)
	target.own = own_text(d)
	target.lit = strings.join(name.parts, ".")
	info: ^Named_Info
	pin_args: []^Type // what a pinned instance of a generic record was given, as a change inside a change of `Box<int>` is of one
	if len(name.parts) == 1 {
		if pin, is_pin := c.pkg.pins[name.parts[0]]; is_pin {
			t := prune(pin)
			if t.kind == .Named do info, pin_args = t.info, t.args
		} else {
			for t in ast.types {
				if t.name != name.parts[0] do continue
				if t.derived != nil {
					lower_one(file, ast, t)
					if derived_state[t] == .Lowering do return // it's made from itself, which has already been reported
				}
				if t.kind != .Record || (t.derived != nil && t.fields == nil) {
					refuse(file, te, word, fmt.tprintf("`%s` isn't one", t.name))
					return
				}
				target.decl = t
				names := make([dynamic]string, context.temp_allocator)
				defaults := make([dynamic]string, context.temp_allocator)
				for p in t.params {
					append(&names, p.name)
					append(&defaults, p.default != nil ? type_text(file, p.default) : "")
				}
				if !given(file, d, te, name, &target, names[:], defaults[:], word) do return
				carry_bounds(file, d, name, t.params, nil)
				return target, true
			}
			if name.parts[0] in c.prims {
				refuse(file, te, word, fmt.tprintf("`%s` isn't one", name.parts[0]))
				return
			}
			found: bool
			info, found = type_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true)
			if !found do info = nil
		}
	} else if pkg := qualifier_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true); pkg != nil {
		if found, exists := pkg.types[name.parts[1]]; exists && found.is_pub do info = found
	}
	if info == nil {
		report(file, te.pos, te.end, fmt.tprintf("there's no type called `%s`", target.text), NOTHING_BY_THAT_NAME)
		return
	}
	if info.kind != .Record || info.type_decl == nil || info.is_prelude {
		refuse(file, te, word, fmt.tprintf("`%s` isn't one", target.text))
		return
	}
	if info.is_opaque {
		refuse(file, te, word, fmt.tprintf("`%s` is opaque, so its fields are its own package's", target.text))
		return
	}
	target.decl, target.info = info.type_decl, info
	if len(pin_args) > 0 && len(name.args) == 0 {
		target.subst = make(map[string]string)
		for p, i in info.params do if i < len(pin_args) do target.subst[p.name] = pinned(pin_args[i])
		return target, true
	}
	names := make([dynamic]string, context.temp_allocator)
	defaults := make([dynamic]string, context.temp_allocator)
	for p, i in info.params {
		append(&names, p.name)
		append(&defaults, i < len(info.defaults) && info.defaults[i] != nil ? pinned(info.defaults[i]) : "")
	}
	if !given(file, d, te, name, &target, names[:], defaults[:], word) do return
	carry_bounds(file, d, name, nil, info.params)
	return target, true
}

// The view or change as a type, with its own parameters: `BoxOut<T>`.
@(private = "file")
own_text :: proc(d: ^Type_Decl) -> string {
	if len(d.params) == 0 do return d.name
	names := make([dynamic]string, context.temp_allocator)
	for p in d.params do append(&names, p.name)
	return fmt.tprintf("%s<%s>", d.name, strings.join(names[:], ", ", context.temp_allocator))
}

// What a generic record is given in `view Box<T>`, as the text each of its parameters stands for. One that isn't generic is given nothing, and
// one that is has to be given something for each parameter with no default, as anywhere else it's written.
@(private = "file")
given :: proc(file: ^Source_File, d: ^Type_Decl, te: ^Type_Expr, name: Type_Name, target: ^Derived_Target, params: []string, defaults: []string, word: string) -> bool {
	written := name.parts[len(name.parts) - 1]
	if len(params) == 0 {
		if len(name.args) == 0 do return true
		report(file, te.pos, te.end, fmt.tprintf("`%s` isn't generic, so it takes no types", written), fmt.tprintf("Write `%s %s`.", word == "change" ? "changes" : "view", strings.join(name.parts, ".", context.temp_allocator)))
		return false
	}
	needed := 0
	for default in defaults do if default == "" do needed += 1
	if len(name.args) < needed || len(name.args) > len(params) {
		own := make([dynamic]string, context.temp_allocator)
		for p in d.params do append(&own, p.name)
		example := len(own) == len(params) ? strings.join(own[:], ", ", context.temp_allocator) : strings.join(params, ", ", context.temp_allocator)
		if len(name.args) == 0 {
			report(file, te.pos, te.end, fmt.tprintf("`%s` is generic, so a %s of it says what it's given", written, word), fmt.tprintf("A %s for every one is `type %s<%s> = %s %s<%s> {{ ... }}`, and one for a single kind is `%s %s<int>`.", word, d.name, example, word == "change" ? "changes" : "view", strings.join(name.parts, ".", context.temp_allocator), example, word == "change" ? "changes" : "view", strings.join(name.parts, ".", context.temp_allocator)))
		} else {
			report(file, te.pos, te.end, fmt.tprintf("`%s` takes %d type%s, and this gives it %d", written, len(params), len(params) == 1 ? "" : "s", len(name.args)), fmt.tprintf("Write `%s<%s>`.", strings.join(name.parts, ".", context.temp_allocator), example))
		}
		return false
	}
	// A name in what it's given is the view's own parameter, or a type there is. One that's neither is most likely a parameter it forgot to declare.
	for arg in name.args {
		if missing := undeclared_in(file, d, arg); missing != "" {
			own := make([dynamic]string, context.temp_allocator)
			for p in d.params do append(&own, p.name)
			append(&own, missing)
			report(file, arg.pos, arg.end, fmt.tprintf("there's no type called `%s`", missing), fmt.tprintf("A %s that's generic says so: `type %s<%s> = %s %s {{ ... }}`.", word, d.name, strings.join(own[:], ", ", context.temp_allocator), word == "change" ? "changes" : "view", type_text(file, te)))
			return false
		}
	}
	target.subst = make(map[string]string)
	parts := make([dynamic]string, context.temp_allocator)
	for p, i in params {
		text := i < len(name.args) ? type_text(file, name.args[i]) : defaults[i]
		target.subst[p] = text
		append(&parts, text)
	}
	// With the defaults written out, so the generated code doesn't depend on them.
	target.text = fmt.aprintf("%s<%s>", strings.join(name.parts, ".", context.temp_allocator), strings.join(parts[:], ", ", context.temp_allocator))
	return true
}

// The first name in a type written in a view's declaration that's neither one of its parameters nor a type, or "".
@(private = "file")
undeclared_in :: proc(file: ^Source_File, d: ^Type_Decl, te: ^Type_Expr) -> string {
	if te == nil do return ""
	switch v in te.v {
	case Type_Name:
		for a in v.args do if missing := undeclared_in(file, d, a); missing != "" do return missing
		if len(v.parts) != 1 do return ""
		name := v.parts[0]
		for p in d.params do if p.name == name do return ""
		if name in c.prims || name == "void" || name == "never" do return ""
		for t in c.pkg.ast.types do if t.name == name do return ""
		if _, found := type_in_scope(name, te.pos, te.pos.offset + len(name), true); found do return ""
		return name
	case Type_Optional:
		return undeclared_in(file, d, v.inner)
	case Type_Union:
		for m in v.members do if missing := undeclared_in(file, d, m); missing != "" do return missing
	case Type_Fn:
		for p in v.params do if missing := undeclared_in(file, d, p); missing != "" do return missing
		return undeclared_in(file, d, v.ret)
	}
	return ""
}

// A parameter of the view's that's given straight to one of the record's takes that one's bounds, so `view Box<T>` of `Box<T: Ord>` is a view
// for each `T` that's `Ord`, and what's made for it checks. Either the declaration's bounds, for this package's record, or what checking found,
// for another's.
@(private = "file")
carry_bounds :: proc(file: ^Source_File, d: ^Type_Decl, name: Type_Name, decls: []Type_Param_Decl, types: []^Type) {
	for arg, i in name.args {
		given, is_name := arg.v.(Type_Name)
		if !is_name || len(given.parts) != 1 || len(given.args) > 0 do continue
		for &p in d.params {
			if p.name != given.parts[0] do continue
			bounds := make([dynamic]^Type_Expr)
			append(&bounds, ..p.bounds)
			has :: proc(file: ^Source_File, bounds: []^Type_Expr, text: string) -> bool {
				for b in bounds do if type_text(file, b) == text do return true
				return false
			}
			if i < len(decls) {
				for b in decls[i].bounds {
					if text := type_text(file, b); !has(file, bounds[:], text) do append(&bounds, parse_generated_type(file, text, d.pos, d.end, c.pkg.ast))
				}
			} else if i < len(types) {
				for b in type_constraints(types[i]) {
					if b == nil do continue
					append(&bounds, parse_generated_type(file, pinned(b), d.pos, d.end, c.pkg.ast))
				}
			}
			p.bounds = bounds[:]
		}
	}
}

@(private = "file")
member_of :: proc(file: ^Source_File, ast: ^File_AST, target: Derived_Target, item: Derived_Item, name: string, methods: bool) -> Member {
	m := member_as_written(file, ast, target, name, methods)
	if !m.found || len(target.subst) == 0 do return m
	// Of a generic record, its type is what the view gives each parameter.
	if m.expr != nil {
		text, changed := subst_text(file, m.expr, target.subst)
		if changed do m.text, m.expr = text, parse_generated_type(file, text, item.pos, item.end, ast)
		return m
	}
	if !holds(m.type, target.info.params) do return m
	text := subst_source(m.type, target.info.params, target.subst)
	if text == "" do return Member{why = fmt.tprintf("`%s.%s` has a type that can't be written here", target.text, name)}
	m.text, m.type, m.expr = text, nil, parse_generated_type(file, text, item.pos, item.end, ast)
	return m
}

@(private = "file")
member_as_written :: proc(file: ^Source_File, ast: ^File_AST, target: Derived_Target, name: string, methods: bool) -> Member {
	if target.info == nil {
		for f in target.decl.fields {
			if f.name == name do return Member{found = true, text = type_text(file, f.type), expr = f.type}
		}
		if !methods do return {}
		for f in ast.fns {
			if f.owner != target.decl.name || f.name != name || f.is_generated do continue
			if !f.has_self || len(f.args) > 0 || len(f.params) > 0 do return Member{why = fmt.tprintf("`%s.%s` takes more than `self`, so a view can't call it", target.decl.name, name)}
			if f.ret == nil do return Member{why = fmt.tprintf("`%s.%s` doesn't say what it returns, which a view needs to know", target.decl.name, name)}
			return Member{found = true, is_method = true, text = type_text(file, f.ret), expr = f.ret}
		}
		return default_member(file, ast, target, name)
	}
	// A library's own field or method, as a problem's `$at`, isn't there for a program to list: see `library_own_field`.
	if library_own_field(target.info, name) do return {}
	for f in target.info.fields {
		if f.name == name do return Member{found = true, text = pinned(f.type), type = f.type}
	}
	if !methods do return {}
	if m, has := target.info.methods[name]; has && m.decl != nil && m.decl.is_pub && !m.decl.is_generated {
		if !m.has_self || len(m.decl.args) > 0 || len(m.decl.params) > 0 do return Member{why = fmt.tprintf("`%s.%s` takes more than `self`, so a view can't call it", target.text, name)}
		if m.ret == nil do return Member{why = fmt.tprintf("`%s.%s` doesn't say what it returns", target.text, name)}
		return Member{found = true, is_method = true, text = pinned(m.ret), type = m.ret}
	}
	return {}
}

// A method the record doesn't write and takes from the default of an interface it says. Views are made before any type has taken a
// default, so it's found as it will be taken: an interface the record says, in this file or by a name that's in scope, whose method of that
// name has a body. One of an interface with type parameters says what it returns in terms of them, which can't be written here.
@(private = "file")
default_member :: proc(file: ^Source_File, ast: ^File_AST, target: Derived_Target, name: string) -> Member {
	for te in target.decl.conforms {
		said, is_name := te.v.(Type_Name)
		if !is_name || len(said.parts) == 0 || len(said.parts) > 2 do continue
		generic :: proc(target: Derived_Target, of, name: string) -> Member {
			return Member{why = fmt.tprintf("`%s.%s` is the default of `%s`, which says what it returns in terms of `%s`'s own type parameters, so a view can't call it unless `%s` writes it", target.decl.name, name, of, of, target.decl.name)}
		}
		if len(said.parts) == 1 {
			for d in ast.interfaces {
				if d.name != said.parts[0] do continue
				for m in d.methods {
					if m.name != name || m.default == nil do continue
					if len(m.args) > 0 || len(m.params) > 0 do return Member{why = fmt.tprintf("`%s.%s` takes more than `self`, so a view can't call it", target.decl.name, name)}
					if m.ret == nil do return Member{why = fmt.tprintf("`%s.%s` doesn't say what it returns, which a view needs to know", target.decl.name, name)}
					if len(d.params) > 0 do return generic(target, d.name, name)
					return Member{found = true, is_method = true, text = type_text(file, m.ret), expr = m.ret}
				}
			}
		}
		info: ^Named_Info
		if len(said.parts) == 1 {
			info, _ = type_in_scope(said.parts[0], te.pos, te.pos.offset + len(said.parts[0]), true)
		} else if pkg := qualifier_in_scope(said.parts[0], te.pos, te.pos.offset + len(said.parts[0]), true); pkg != nil {
			info = pkg.types[said.parts[1]]
		}
		if info == nil || info.kind != .Interface || info.pkg == c.pkg || name not_in info.method_defaults do continue
		m := info.methods[name]
		if m == nil || !info.is_pub do continue
		if len(m.decl.args) > 0 || len(m.decl.params) > 0 do return Member{why = fmt.tprintf("`%s.%s` takes more than `self`, so a view can't call it", target.decl.name, name)}
		if m.ret == nil do return Member{why = fmt.tprintf("`%s.%s` doesn't say what it returns", target.decl.name, name)}
		if len(info.params) > 0 do return generic(target, info.name, name)
		return Member{found = true, is_method = true, text = pinned(m.ret), type = m.ret}
	}
	return {}
}

@(private = "file")
Shape :: enum {
	Plain,
	Optional,
	List,
}

// Whether something is a single value, an optional one, or a list, which decides how a view of it wraps each.
@(private = "file")
shape_of :: proc(m: Member) -> Shape {
	if m.expr != nil {
		#partial switch v in m.expr.v {
		case Type_Optional:
			return .Optional
		case Type_Name:
			if len(v.parts) == 1 && v.parts[0] == "List" && len(v.args) == 1 do return .List
			if len(v.parts) == 1 && v.parts[0] == "Option" && len(v.args) == 1 do return .Optional
		}
		return .Plain
	}
	t := prune(m.type)
	if t != nil && t.kind == .Named && t.info == option_info do return .Optional
	if t != nil && t.kind == .Named && t.info == list_info do return .List
	return .Plain
}

// Whether a field is a record written field by field, which a change goes into, and whether it can be missing. A one-value type, or one with its
// own form on the wire, counts as a plain value there and is replaced whole.
@(private = "file")
record_of :: proc(file: ^Source_File, ast: ^File_AST, m: Member) -> (is_record: bool, optional: bool) {
	plain :: proc(d: ^Type_Decl) -> bool {
		if d == nil || d.kind != .Record do return false
		says := says_marshal(d)
		return says == nil || len(says.v.(Type_Name).args) == 0
	}
	if m.expr != nil {
		te := m.expr
		if inner, is_optional := te.v.(Type_Optional); is_optional do te, optional = inner.inner, true
		if wrapped, is_name := te.v.(Type_Name); is_name && !optional && len(wrapped.parts) == 1 && wrapped.parts[0] == "Option" && len(wrapped.args) == 1 do te, optional = wrapped.args[0], true
		name, is_name := te.v.(Type_Name)
		if !is_name do return false, optional
		if len(name.parts) == 1 {
			for t in ast.types {
				if t.name == name.parts[0] do return plain(t), optional
			}
			if info, found := type_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true); found {
				return info.kind == .Record && !info.is_prelude && plain(info.type_decl), optional
			}
		} else if len(name.parts) == 2 {
			if pkg := qualifier_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true); pkg != nil {
				if info, exists := pkg.types[name.parts[1]]; exists do return info.kind == .Record && plain(info.type_decl), optional
			}
		}
		return false, optional
	}
	t := prune(m.type)
	if t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 do t, optional = prune(t.args[0]), true
	if t == nil || t.kind != .Named do return false, optional
	return t.info.kind == .Record && !t.info.is_prelude && plain(t.info.type_decl), optional
}

@(private = "file")
no_member :: proc(file: ^Source_File, target: Derived_Target, item: Derived_Item, m: Member, methods: bool) {
	// `usrId` in `"user-id" = usrId`, and the name itself when that's all there is.
	at, end := item.pos, item.end
	if item.from_pos.line != 0 do at, end = item.from_pos, item.from_pos.offset + len(item.from)
	if m.why != "" {
		report(file, at, end, m.why, methods ? "A view calls a method that takes only `self` and says what it returns, as `fn Line.amount(self): int`." : "")
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	if target.info != nil {
		for f in target.info.fields do if !library_own_field(target.info, f.name) do append(&names, f.name)
	} else {
		for f in target.decl.fields do append(&names, f.name)
	}
	help := methods ? "A view lists fields, and methods that take only `self`." : "A change lists fields."
	if close := closest_name(item.from, names[:]); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
	report(file, at, end, fmt.tprintf("`%s` has no %s called `%s`", target.text, methods ? "field or method" : "field", item.from), help)
}

@(private = "file")
has_own :: proc(ast: ^File_AST, d: ^Type_Decl, name: string) -> bool {
	for f in ast.fns {
		if f.owner == d.name && f.name == name && !f.is_generated do return true
	}
	return false
}

@(private = "file")
lower_view :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl, target: Derived_Target) {
	fields := make([dynamic]Field_Decl)
	called := make([dynamic]Derived_Item)
	made := strings.builder_make(context.temp_allocator)
	for item, i in d.derived.items {
		m := member_of(file, ast, target, item, item.from, true)
		if !m.found {
			no_member(file, target, item, m, true)
			return
		}
		if m.is_method do append(&called, item)
		if m.is_method && returns_result(m) {
			report(file, item.pos, item.end, fmt.tprintf("`%s.%s` gives a `Result`, and making a view can't fail", target.text, item.from), "Compute it before the view is made, and keep it in a field.")
			return
		}
		read := fmt.tprintf("$v.%s%s", item.from, m.is_method ? "()" : "")
		type: ^Type_Expr
		if item.type != nil {
			through := type_text(file, item.type)
			maker := callee_text(file, item.type)
			switch shape_of(m) {
			case .Plain:
				type = item.type
				read = fmt.tprintf("%s.from(%s)", maker, read)
			case .Optional:
				type = parse_generated_type(file, fmt.aprintf("Option<%s>", through), item.pos, item.end, ast)
				read = fmt.tprintf("%s.map($e => %s.from($e))", read, maker)
			case .List:
				type = parse_generated_type(file, fmt.aprintf("List<%s>", through), item.pos, item.end, ast)
				read = fmt.tprintf("%s.map($e => %s.from($e))", read, maker)
			}
		} else if m.expr != nil {
			type = m.expr
		} else {
			type = parse_generated_type(file, m.text, item.pos, item.end, ast)
		}
		for other in d.derived.items[:i] {
			if (other.key != "" ? other.key : other.name) == (item.key != "" ? item.key : item.name) {
				report(file, item.pos, item.end, fmt.tprintf("`%s` is the key of two fields", item.key != "" ? item.key : item.name))
				return
			}
		}
		append(&fields, Field_Decl{name = item.name, pos = item.pos, end = item.end, type = type, wire = item.key})
		fmt.sbprintf(&made, "%s%s: %s", i > 0 ? ", " : "", item.name, read)
	}
	d.fields = fields[:]
	d.derived.called = called[:]
	if has_own(ast, d, "from") do return
	text := fmt.tprintf("%sfn %s.from(value: %s): %s {{\nlet $v = value\nreturn %s {{ %s }}\n}}\n", d.is_pub ? "pub " : "", d.name, target.text, target.own, d.name, strings.to_string(made))
	parse_generated(file, text, d.pos, d.end, ast)
}

// How a type is named where something's called on it: `InnerOut` for `InnerOut<T>`, as what it's given is worked out from the call.
@(private = "file")
callee_text :: proc(file: ^Source_File, te: ^Type_Expr) -> string {
	if name, is_name := te.v.(Type_Name); is_name && len(name.args) > 0 do return strings.join(name.parts, ".", context.temp_allocator)
	return type_text(file, te)
}

// The first field of a view's source type that the view doesn't list as a field, or "" if it lists them all, perhaps renamed or through views
// of their own. Such a view can be read back into its source type, ignoring what its methods gave; one that leaves a field out can only be written.
view_left_out :: proc(d: ^Type_Decl) -> string {
	if d == nil || d.derived == nil || d.derived.changes || d.derived.target == nil do return ""
	next: for f in d.derived.target.fields {
		for item in d.derived.items {
			if item.from == f.name && !view_calls(d, item.name) do continue next
		}
		return f.name
	}
	return ""
}

// Whether a view is read as itself, as a record of its own: one whose list ends with `..`, saying it's part of what it's of, and that lists only
// fields and no methods, so nothing a client sends stands in for what a method works out. It's written, not worked out from whether the list happens
// to be complete, so adding a field to what it's of doesn't change how it's read. What it's of, and that record's rule, is made from it elsewhere, by a literal, `into` or a conversion.
view_reads_as_itself :: proc(d: ^Type_Decl) -> bool {
	return d != nil && d.derived != nil && !d.derived.changes && d.derived.target != nil && d.derived.rest && len(d.derived.called) == 0
}

// Whether a view's item is one of its methods, which is written but not read.
view_calls :: proc(d: ^Type_Decl, name: string) -> bool {
	for item in d.derived.called do if item.name == name do return true
	return false
}

@(private = "file")
returns_result :: proc(m: Member) -> bool {
	if m.expr != nil {
		name, is_name := m.expr.v.(Type_Name)
		return is_name && len(name.parts) == 1 && name.parts[0] == "Result"
	}
	t := prune(m.type)
	return t != nil && t.kind == .Named && t.info == result_info
}

// A field of a change's source type, with what making one from nothing needs to know.
@(private = "file")
Target_Field :: struct {
	name:        string,
	optional:    bool,
	has_default: bool,
}

@(private = "file")
fields_of_target :: proc(target: Derived_Target) -> []Target_Field {
	out := make([dynamic]Target_Field, context.temp_allocator)
	if target.info != nil {
		for f in target.info.fields {
			t := prune(f.type)
			append(&out, Target_Field{f.name, t != nil && t.kind == .Named && t.info == option_info, f.default != nil})
		}
		return out[:]
	}
	for f in target.decl.fields {
		optional := false
		#partial switch v in f.type.v {
		case Type_Optional: optional = true
		case Type_Name: optional = len(v.parts) == 1 && v.parts[0] == "Option"
		}
		append(&out, Target_Field{f.name, optional, f.default != nil})
	}
	return out[:]
}

@(private = "file")
Change_Kind :: enum {
	Plain, // a `FieldChange<T>`
	Nested, // a change of a record that's always there
	Maybe, // a change of one that can be missing: keep it, clear it, or change what's in it
}

@(private = "file")
Change_Field :: struct {
	name:    string,
	kind:    Change_Kind,
	through: string, // the change it goes through, for the last two
	decl:    ^Type_Decl, // and its declaration, where it's found
}

// A change named for a field, as `Move` in `address: Move`, by its declaration: this package's, lowered first so what it can make is known, or another
// package's, which is lowered by now.
@(private = "file")
change_named :: proc(file: ^Source_File, ast: ^File_AST, te: ^Type_Expr) -> ^Type_Decl {
	name, is_name := te.v.(Type_Name)
	if !is_name do return nil
	if len(name.parts) == 1 {
		for t in ast.types {
			if t.name != name.parts[0] || t.derived == nil || !t.derived.changes do continue
			if _, seen := derived_state[t]; !seen do lower_one(file, ast, t)
			return t
		}
		if info, found := type_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true); found do return info.type_decl
	} else if len(name.parts) == 2 {
		if pkg := qualifier_in_scope(name.parts[0], te.pos, te.pos.offset + len(name.parts[0]), true); pkg != nil {
			if info, exists := pkg.types[name.parts[1]]; exists do return info.type_decl
		}
	}
	return nil
}

// A change is written and read field by field, as JSON Merge Patch, which is what lets a problem be said at the field it's in. One with a form of
// its own on the wire would be one value, with no field inside it to say a problem at, so it's refused, and a field's type has the form instead.
@(private = "file")
refuse_own_form :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) {
	for f in ast.fns {
		if f.owner != d.name || f.is_generated || (f.name != "marshal" && f.name != "unmarshal") do continue
		report(file, f.pos, f.end, fmt.tprintf("a change has no `%s` of its own, as it's written and read field by field", f.name), "Take it out, so a client is told each problem at the field it's in. A field's type can have a form of its own, with its `marshal` and `unmarshal`, and a change sets that field whole.")
	}
	// It's said once, and then it's as if it said `Marshal`, so nothing more is asked of it, nor of a change written inside this one, which says
	// what this one says.
	if says := says_marshal(d); says != nil && len(says.v.(Type_Name).args) > 0 {
		report(file, says.pos, says.end, fmt.tprintf("a change can't be `%s`, as it's written and read field by field", type_text(file, says)), fmt.tprintf("Write `Marshal`, so a client is told each problem at the field it's in. A field's type can be `%s`, and a change sets that field whole.", type_text(file, says)))
		plain := new(Type_Expr)
		plain^ = says^
		name := says.v.(Type_Name)
		name.args = nil
		plain.v = name
		kept := make([dynamic]^Type_Expr)
		for target in d.conforms do append(&kept, target == says ? plain : target)
		d.conforms = kept[:]
	}
}

@(private = "file")
lower_changes :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl, target: Derived_Target) {
	refuse_own_form(file, ast, d)
	fields := make([dynamic]Field_Decl)
	listed := make([dynamic]Change_Field, context.temp_allocator)
	for item in d.derived.items {
		m := member_of(file, ast, target, item, item.name, false)
		if !m.found {
			no_member(file, target, item, m, false)
			return
		}
		is_record, optional := record_of(file, ast, m)
		through := ""
		decl: ^Type_Decl
		switch {
		case item.is_nested:
			if !is_record {
				report(file, item.pos, item.end, fmt.tprintf("`%s` isn't a record, so there are no fields of it to list", item.name), fmt.tprintf("Write `%s` alone, and it's replaced whole.", item.name))
				return
			}
			through = fmt.aprintf("%s%s%s", d.name, strings.to_upper(item.name[:1], context.temp_allocator), item.name[1:])
			for t in ast.types {
				if t.name != through do continue
				report(file, item.pos, item.end, fmt.tprintf("the change of `%s` would be called `%s`, which is taken", item.name, through), fmt.tprintf("Declare it by a name of your own, and write `%s: ThatChange`.", item.name))
				return
			}
			inner := new(Type_Decl)
			inner.name, inner.pos, inner.end, inner.is_pub, inner.kind, inner.conforms = through, item.pos, item.end, d.is_pub, .Record, d.conforms
			inner.derived = new(Derived_Decl)
			inner.derived.changes, inner.derived.word, inner.derived.items = true, item.pos, item.nested
			inner.derived.parent, inner.derived.parent_field = d, item.name
			inner.derived.of = inner_type(file, ast, m, item)
			// Of a generic change, it's generic in the parameters of this one that what it's of names, with their bounds.
			inner.params = params_named(file, d, type_text(file, inner.derived.of), item.pos)
			append(&ast.types, inner)
			lower_one(file, ast, inner)
			if inner.fields == nil do return
			through, decl = own_text(inner), inner
		case item.type != nil:
			if !is_record {
				report(file, item.type.pos, item.type.end, fmt.tprintf("`%s` isn't a record, so it has no change of its own to go through", item.name), fmt.tprintf("Write `%s` alone, and it's replaced whole.", item.name))
				return
			}
			through, decl = type_text(file, item.type), change_named(file, ast, item.type)
		case is_record:
			report(file, item.pos, item.end, fmt.tprintf("`%s` is a record, so a change has to say which of its fields can change", item.name), fmt.tprintf("List them, as `%s {{ ... }}`, or name a change of it, as `%s: ThatChange`. Otherwise a field added later could be changed without anyone deciding so.", item.name, item.name))
			return
		}
		switch {
		case through != "" && optional:
			type := parse_generated_type(file, fmt.aprintf("NestedChange<%s>", through), item.pos, item.end, ast)
			append(&fields, Field_Decl{name = item.name, pos = item.pos, end = item.end, type = type, default = parse_generated_expr(file, "NestedChange.Keep", item.pos, item.end, ast), default_text = "NestedChange.Keep"})
			append(&listed, Change_Field{item.name, .Maybe, through, decl})
		case through != "":
			type := item.type != nil ? item.type : parse_generated_type(file, through, item.pos, item.end, ast)
			keeps := fmt.aprintf("%s {{}}", literal_name(through))
			append(&fields, Field_Decl{name = item.name, pos = item.pos, end = item.end, type = type, default = parse_generated_expr(file, keeps, item.pos, item.end, ast), default_text = keeps})
			append(&listed, Change_Field{item.name, .Nested, through, decl})
		case:
			type := parse_generated_type(file, fmt.aprintf("FieldChange<%s>", m.text), item.pos, item.end, ast)
			append(&fields, Field_Decl{name = item.name, pos = item.pos, end = item.end, type = type, default = parse_generated_expr(file, "FieldChange.Keep", item.pos, item.end, ast), default_text = "FieldChange.Keep"})
			append(&listed, Change_Field{item.name, .Plain, "", nil})
		}
	}
	d.fields = fields[:]
	of := fields_of_target(target)
	hidden := make([dynamic]string)
	for f in of {
		is_listed := false
		for l in listed do is_listed = is_listed || l.name == f.name
		if !is_listed do append(&hidden, f.name)
	}
	d.derived.hidden = hidden[:]

	// The library that reports what's wrong and where, under a name only generated code has, since a file with a change needn't import it.
	if "$format" not_in c.pkg.sql_qualifiers {
		here, source := c.pkg, c.file
		library := library_package(find_library("format"))
		c.pkg, c.file = here, source
		enter_phase(.Lower)
		c.pkg.sql_qualifiers["$format"] = library
	}

	b := strings.builder_make(context.temp_allocator)
	visible := d.is_pub ? "pub " : ""
	own := target.own
	// What a change inside this one found, under the field it changes, as `$e.under(@UpdateUser.home)`.
	under :: proc(own: string, l: Change_Field) -> string {
		return fmt.tprintf("$e.under(@%s.%s)", own, l.name)
	}
	// Checks the rule on what was made, where a literal or a `with` would have checked it and panicked. The sender is blamed for the fields it
	// set that the rule reads, or for any it set, if the rule asks about the whole value: the first of those set is where the problem is, and
	// each later one set is `also` where it is. With none set, it's the whole change, which a change around this one says at its field.
	ask_rule :: proc(b: ^strings.Builder, target: Derived_Target, listed: []Change_Field) {
		rule := target.decl.rule
		if rule == nil do return
		reads, simple := rule_reads(target.decl)
		code := quoted(target.decl.rule_code != "" ? target.decl.rule_code : "invalid")
		message := quoted(target.decl.rule_message != "" ? target.decl.rule_message : "this value isn't valid")
		own := target.own
		read := make([dynamic]Change_Field, context.temp_allocator)
		for l in listed {
			is_read := !simple || len(reads) == 0
			for name in reads do is_read = is_read || name == l.name
			if is_read do append(&read, l)
		}
		if len(read) == 0 {
			fmt.sbprintf(b, "if !$made.$holds() {{\nreturn Err($format.FoundIn.whole<%s>(%s, %s))\n}}\n", own, code, message)
			return
		}
		fmt.sbprintf(b, "if !$made.$holds() {{\nvar $p = $format.problemAt(@%s, %s, %s)\n", own, code, message)
		if len(read) > 1 do strings.write_string(b, "var $s = false\n")
		for l, i in read {
			set := l.kind == .Nested ? fmt.tprintf("!self.%s.$setFields().isEmpty()", l.name) : fmt.tprintf("self.%s.isSet()", l.name)
			first := fmt.tprintf("$format.problemAt(@%s.%s, %s, %s)", own, l.name, code, message)
			placed := i == 0 ? first : fmt.tprintf("if $s {{ $p.also(@%s.%s) }} else {{ %s }}", own, l.name, first)
			fmt.sbprintf(b, "if %s {{\n$p = %s\n%s}}\n", set, placed, i < len(read) - 1 ? "$s = true\n" : "")
		}
		strings.write_string(b, "return Err($format.FoundIn.of($p))\n}\n")
	}

	// What it makes is `$applyTo`, `$setFields` and `$then`, which other generated code calls, and the names a program calls go to those unless the
	// change has its own by that name.
	forward :: proc(b: ^strings.Builder, ast: ^File_AST, d: ^Type_Decl, visible, name, params, args, ret: string) {
		if has_own(ast, d, name) do return
		fmt.sbprintf(b, "%sfn %s.%s(self%s): %s {{ return self.$%s(%s) }}\n", visible, d.name, name, params, ret, name, args)
	}
	{
		fmt.sbprintf(&b, "%sfn %s.$applyTo(self, value: %s): Result<%s, $format.FoundIn<%s>> {{\nlet $v = value\n", visible, d.name, target.text, target.text, own)
		for l, i in listed {
			switch l.kind {
			case .Plain:
			case .Nested:
				fmt.sbprintf(&b, "let $n%d = match self.%s.$applyTo($v.%s) {{\nOk($x) => $x\nErr($e) => {{ return Err(%s) }}\n}}\n", i, l.name, l.name, under(own, l))
			case .Maybe:
				// Into one that isn't there, it's made from the change alone, which must then set everything one needs.
				fmt.sbprintf(&b, "let $n%d = match self.%s {{\nNestedChange.Keep => $v.%s\nNestedChange.Clear => None\nNestedChange.Merge($c) => {{\n", i, l.name, l.name)
				fmt.sbprintf(&b, "let $r = if let $old = $v.%s {{ $c.$applyTo($old) }} else {{ $c.$build() }}\nmatch $r {{\nOk($x) => Some($x)\nErr($e) => {{ return Err(%s) }}\n}}\n}}\n}}\n", l.name, under(own, l))
			}
		}
		if len(listed) == 0 {
			strings.write_string(&b, "let $made = $v\n")
		} else {
			strings.write_string(&b, "let $made = $v with { ")
			for l, i in listed {
				if l.kind == .Plain {
					fmt.sbprintf(&b, "%s%s: self.%s.or($v.%s)", i > 0 ? ", " : "", l.name, l.name, l.name)
				} else {
					fmt.sbprintf(&b, "%s%s: $n%d", i > 0 ? ", " : "", l.name, i)
				}
			}
			strings.write_string(&b, " }\n")
		}
		ask_rule(&b, target, listed[:])
		strings.write_string(&b, "return Ok($made)\n}\n")
	}
	forward(&b, ast, d, visible, "applyTo", fmt.tprintf(", value: %s", target.text), "value", fmt.tprintf("Result<%s, $format.FoundIn<%s>>", target.text, own))

	// What it would make from nothing, as a change into a record that isn't there must. One that doesn't list a required field with no default
	// can't, whatever's sent, and nor can one with a record that's always there that its own change can't make: that's said once, of the whole
	// record, as a client can't send what's missing. Otherwise every required field it lists must be set, and each one that isn't is reported.
	kind_of :: proc(listed: []Change_Field, name: string) -> (Change_Field, bool) {
		for l in listed do if l.name == name do return l, true
		return {}, false
	}
	for f in of {
		l, is_listed := kind_of(listed[:], f.name)
		if !is_listed && !f.optional && !f.has_default do d.derived.cannot_make = true
		if l.kind == .Nested && l.decl != nil && l.decl.derived != nil && l.decl.derived.cannot_make do d.derived.cannot_make = true
	}
	fmt.sbprintf(&b, "%sfn %s.$build(self): Result<%s, $format.FoundIn<%s>> {{\n", visible, d.name, target.text, own)
	if d.derived.cannot_make {
		fmt.sbprintf(&b, "return Err($format.FoundIn.whole<%s>(\"not_creatable\", \"this isn't there, and can't be made here\"))\n}}\n", own)
	} else {
		required := 0
		for f in of {
			l, _ := kind_of(listed[:], f.name)
			if f.optional || f.has_default || l.kind == .Nested do continue
			if required == 0 do fmt.sbprintf(&b, "let $missing = $format.ProblemsIn.none<%s>()\n", own)
			fmt.sbprintf(&b, "if !self.%s.isSet() {{ $missing.addProblem($format.problemAt(@%s.%s, \"required\", \"this has to be set, as there's nothing there to keep\")) }}\n", f.name, own, f.name)
			required += 1
		}
		if required > 0 do strings.write_string(&b, "if !$missing.isEmpty() { return Err($missing.freeze()) }\n")
		for l, i in listed {
			switch l.kind {
			case .Plain:
			case .Nested:
				fmt.sbprintf(&b, "let $n%d = match self.%s.$build() {{\nOk($x) => $x\nErr($e) => {{ return Err(%s) }}\n}}\n", i, l.name, under(own, l))
			case .Maybe:
				fmt.sbprintf(&b, "let $n%d = match self.%s {{\nNestedChange.Merge($c) => match $c.$build() {{\nOk($x) => Some($x)\nErr($e) => {{ return Err(%s) }}\n}}\n_ => None\n}}\n", i, l.name, under(own, l))
			}
		}
		// First the fields with no default, since a literal must give those, then the ones with a default that the change set.
		fmt.sbprintf(&b, "let $base: %s = %s {{ ", target.text, target.lit)
		count := 0
		for f in of {
			if f.has_default do continue
			l, is_listed := kind_of(listed[:], f.name)
			value := "None"
			switch {
			case is_listed && l.kind != .Plain:
				for each, i in listed do if each.name == f.name do value = fmt.tprintf("$n%d", i)
			case is_listed && f.optional:
				value = fmt.tprintf("self.%s.or(None)", f.name)
			case is_listed:
				value = fmt.tprintf("self.%s.$set()", f.name)
			}
			fmt.sbprintf(&b, "%s%s: %s", count > 0 ? ", " : "", f.name, value)
			count += 1
		}
		strings.write_string(&b, " }\n")
		count = 0
		for f in of {
			l, is_listed := kind_of(listed[:], f.name)
			if !f.has_default || !is_listed do continue
			value := fmt.tprintf("self.%s.or($base.%s)", f.name, f.name)
			if l.kind != .Plain {
				for each, i in listed do if each.name == f.name do value = fmt.tprintf("$n%d", i)
			}
			fmt.sbprintf(&b, "%s%s: %s", count > 0 ? ", " : "let $made = $base with { ", f.name, value)
			count += 1
		}
		strings.write_string(&b, count > 0 ? " }\n" : "let $made = $base\n")
		ask_rule(&b, target, listed[:])
		strings.write_string(&b, "return Ok($made)\n}\n")
	}

	fmt.sbprintf(&b, "%sfn %s.$setFields(self): List<string> {{\nlet $o = MutList.empty<string>()\n", visible, d.name)
	for l in listed {
		switch l.kind {
		case .Plain:
			fmt.sbprintf(&b, "if self.%s.isSet() {{ $o.push(%s) }}\n", l.name, quoted(l.name))
		case .Nested:
			fmt.sbprintf(&b, "for $p in self.%s.$setFields() {{ $o.push($dotted(%s, $p)) }}\n", l.name, quoted(l.name))
		case .Maybe:
			fmt.sbprintf(&b, "match self.%s {{\nNestedChange.Keep => {{}}\nNestedChange.Clear => {{ $o.push(%s) }}\nNestedChange.Merge($c) => {{ for $p in $c.$setFields() {{ $o.push($dotted(%s, $p)) }} }}\n}}\n", l.name, quoted(l.name), quoted(l.name))
		}
	}
	strings.write_string(&b, "return $o.freeze()\n}\n")
	forward(&b, ast, d, visible, "setFields", "", "", "List<string>")
	fmt.sbprintf(&b, "%sfn %s.$then(self, later: %s): %s {{\nlet $later = later\n", visible, d.name, own, own)
	for l, i in listed {
		if l.kind != .Maybe do continue
		// Two changes that each go into it combine into one that does; otherwise the later one decides, unless it keeps.
		fmt.sbprintf(&b, "let $t%d = match $later.%s {{\nNestedChange.Keep => self.%s\nNestedChange.Clear => $later.%s\nNestedChange.Merge($l) => match self.%s {{\nNestedChange.Merge($s) => NestedChange.Merge($s.$then($l))\n_ => $later.%s\n}}\n}}\n", i, l.name, l.name, l.name, l.name, l.name)
	}
	fmt.sbprintf(&b, "let $then: %s = %s {{ ", own, d.name)
	for l, i in listed {
		if l.kind == .Maybe {
			fmt.sbprintf(&b, "%s%s: $t%d", i > 0 ? ", " : "", l.name, i)
		} else {
			fmt.sbprintf(&b, "%s%s: self.%s.%s($later.%s)", i > 0 ? ", " : "", l.name, l.name, l.kind == .Nested ? "$then" : "then", l.name)
		}
	}
	strings.write_string(&b, " }\nreturn $then\n}\n")
	forward(&b, ast, d, visible, "then", fmt.tprintf(", later: %s", own), "later", own)
	parse_generated(file, strings.to_string(b), d.pos, d.end, ast)
}

// `type Status(code: int, title: string) = | Ok(200, "OK") | ...`: `status.code` calls `$value_code`, a `match` over the variants, which C
// makes a table of. A value is written out with its variant, so it's a literal, which is also what lets `v.code` in an `inline for` over the
// variants be that literal itself.
@(private = "file")
lower_values :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) {
	ok := true
	header := make([dynamic]string, context.temp_allocator)
	for f in d.values {
		append(&header, fmt.tprintf("%s: %s", f.name, type_text(file, f.type)))
		// `v.code` reads a value in an `inline for` over the variants, beside what the language says of each variant, so a value can't take one of
		// those words: `v.name` is always the variant's name.
		if len(d.variants) > 0 && is_variant_word(f.name) {
			report(file, f.pos, f.pos.offset + len(f.name), fmt.tprintf("a union's value can't be called `%s`, as `v.%s` is the variant's own in an `inline for` over `variantsOf<%s>()`", f.name, f.name, d.name), "Give it another name. A variant has `name`, `doc`, `isMember`, `value` and `of`, and a value can be called anything else.")
			ok = false
		}
		if !is_primitive_name(f.type) {
			report(file, f.type.pos, f.type.end, fmt.tprintf("`%s` can't be what a variant has, as it's written out with each one", type_text(file, f.type)), "Use a number, text, a `bool` or a `Char`.")
			ok = false
		}
		for g in ast.fns {
			if g.owner == d.name && g.name == f.name && !g.is_generated {
				report(file, g.pos, g.end, fmt.tprintf("`%s` already has a value called `%s`, which `.%s` reads", d.name, f.name, f.name), "Give one of them another name.")
				ok = false
			}
		}
	}
	shape := strings.join(header[:], ", ", context.temp_allocator)
	for v in d.variants {
		if len(v.fields) > 0 || len(v.payload) > 0 {
			report(file, v.pos, v.end, fmt.tprintf("`%s` has values for each variant, so a variant holds nothing else", d.name), fmt.tprintf("Write `%s(...)` with its values, as `%s(%s)` says.", v.name, d.name, shape))
			ok = false
			continue
		}
		if len(v.values) != len(d.values) {
			report(file, v.pos, v.end, fmt.tprintf("`%s` has %d value%s, as `%s(%s)` says, and this gives %d", v.name, len(d.values), len(d.values) == 1 ? "" : "s", d.name, shape, len(v.values)), fmt.tprintf("Write `%s(...)` with them in that order.", v.name))
			ok = false
			continue
		}
		for value, i in v.values {
			if !value_written_as(value, d.values[i].type) {
				report(file, value.pos, value.end, fmt.tprintf("`%s` takes %s", d.values[i].name, literal_wanted(d.values[i].type)), "Write it out. A variant's values are part of the type, the same everywhere.")
				ok = false
			}
		}
	}
	if !ok do return
	for f, i in d.values {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "%sfn %s.$value_%s(self): %s {{\nreturn match self {{\n", d.is_pub ? "pub " : "", d.name, f.name, type_text(file, f.type))
		for v in d.variants do fmt.sbprintf(&b, ".%s => %s\n", v.name, file.text[v.values[i].pos.offset:v.values[i].end])
		strings.write_string(&b, "}\n}\n")
		parse_generated(file, strings.to_string(b), d.pos, d.end, ast)
	}
}

// What a literal of a variant's value is written as, for what's said about one that isn't.
@(private = "file")
literal_wanted :: proc(type: ^Type_Expr) -> string {
	written, is_name := type.v.(Type_Name)
	if !is_name || len(written.parts) == 0 do return "a literal"
	switch written.parts[0] {
	case "string": return "text in quotes, such as `\"OK\"`, with no `${...}` in it"
	case "bool": return "`true` or `false`"
	case "Char": return "a character in single quotes, such as `'a'`"
	case "float", "f32": return "a number written out, such as `1.5`"
	}
	return "a whole number written out, such as `404`"
}

// Whether a variant's value is a literal of the type that says what it is: a number, which a float takes either kind of, text with nothing
// worked out in it, `true` or `false`, or a `Char`.
value_written_as :: proc(e: ^Expr, type: ^Type_Expr) -> bool {
	if !is_primitive_name(type) do return true // said already
	name := type.v.(Type_Name).parts[0]
	#partial switch v in e.v {
	case Int_Lit:
		return name != "string" && name != "bool" && name != "Char"
	case Float_Lit:
		return name == "float" || name == "f32"
	case Unary:
		return v.op == .Neg && value_written_as(v.value, type)
	case String_Lit:
		return name == "string" && len(v.parts) == 0
	case Bool_Lit:
		return name == "bool"
	case Char_Lit:
		return name == "Char"
	}
	return false
}

// The name a literal of a type is written with: `Inner` for `Inner<T>`, as what it's given is worked out from where it goes.
@(private = "file")
literal_name :: proc(text: string) -> string {
	if at := strings.index_byte(text, '<'); at >= 0 do return text[:at]
	return text
}

// The parameters of a generic view or change that a type written in it names, for one made inside it: copies, at `at`, which has no name
// there to find again.
@(private = "file")
params_named :: proc(file: ^Source_File, d: ^Type_Decl, text: string, at: Pos) -> []Type_Param_Decl {
	if len(d.params) == 0 do return nil
	out := make([dynamic]Type_Param_Decl)
	tokens := tokenize(file, text, made = true)
	for p in d.params {
		for token in tokens {
			if token.kind != .Ident || token.text != p.name do continue
			copy := p
			copy.pos = at
			append(&out, copy)
			break
		}
	}
	return out[:]
}

// The source type of a change written inside another: the field's type, without the `?` of one that can be missing.
@(private = "file")
inner_type :: proc(file: ^Source_File, ast: ^File_AST, m: Member, item: Derived_Item) -> ^Type_Expr {
	if m.expr != nil {
		if optional, is_optional := m.expr.v.(Type_Optional); is_optional do return optional.inner
		if name, is_name := m.expr.v.(Type_Name); is_name && len(name.parts) == 1 && name.parts[0] == "Option" && len(name.args) == 1 do return name.args[0]
		return m.expr
	}
	t := prune(m.type)
	if t != nil && t.kind == .Named && t.info == option_info && len(t.args) == 1 do return parse_generated_type(file, pinned(t.args[0]), item.pos, item.end, ast)
	return parse_generated_type(file, m.text, item.pos, item.end, ast)
}

rule_run_name :: proc(type_name: string) -> string {return fmt.aprintf("$ruleRun_%s", type_name)}

// A rule that calls a function can't be worked out by the checker, so a build asks the rule itself, in a program made of it: see `rule_runner.odin`.
// This is what that program calls for one type: the value made from its parts, each sent as text, and given to the rule. A part that's a number, text or
// a boolean is sent as it is, and any other as JSON, which is read as its type is from anywhere. A part that can't be read that way answers `!`, and the
// rule waits for when the program runs. Only for a rule that might call something. Nothing reaches it in the program that's built.
@(private = "file")
rule_run_source :: proc(file: ^Source_File, ast: ^File_AST, d: ^Type_Decl) -> string {
	if d.rule == nil || d.derived != nil || d.is_generated || !rule_might_call(d.rule_text) do return ""
	has_why := false
	for f in ast.fns do has_why = has_why || f.rule_of == d && f.name == rule_why_name(d.name)
	if !has_why do return ""
	b := strings.builder_make()
	part :: rule_part_source
	// A generic type's is generic in the same way, and the compiler says which it wants: nothing it takes says.
	type_params, own := "", d.name
	if len(d.params) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		bounded := make([dynamic]string, context.temp_allocator)
		for param in d.params {
			append(&names, param.name)
			// With what the type asks of each, as the rule may be asking it for that.
			held := make([dynamic]string, context.temp_allocator)
			for bound in param.bounds do append(&held, type_text(file, bound))
			append(&bounded, len(held) > 0 ? fmt.tprintf("%s: %s", param.name, strings.join(held[:], " + ", context.temp_allocator)) : param.name)
		}
		own = fmt.tprintf("%s<%s>", d.name, strings.join(names[:], ", ", context.temp_allocator))
		type_params = fmt.tprintf("<%s>", strings.join(bounded[:], ", ", context.temp_allocator))
	}
	fmt.sbprintf(&b, "fn %s%s($leaves: List<string>): string {{\n", rule_run_name(d.name), type_params)
	made := strings.builder_make()
	#partial switch d.kind {
	case .Record:
		if len(d.fields) == 0 do return ""
		fmt.sbprintf(&made, "%s {{ ", d.name)
		for f, i in d.fields {
			value := part(&b, file, f.type, i)
			if value == "" do return ""
			fmt.sbprintf(&made, "%s%s: %s", i > 0 ? ", " : "", f.name, value)
		}
		strings.write_string(&made, " }")
	case .Distinct:
		value := part(&b, file, d.target, 0)
		if value == "" do return ""
		fmt.sbprintf(&made, "%s(%s)", d.name, value)
	case:
		return ""
	}
	fmt.sbprintf(&b, "let $made: %s = %s\nreturn $ruleSaid(%s($made))\n}}\n", own, strings.to_string(made), rule_why_name(d.name))
	return strings.to_string(b)
}

// The name of a part's type if a build sends it as it is, and nothing for one it sends as JSON.
rule_plain_part :: proc(type: ^Type_Expr) -> string {
	if type == nil || !is_primitive_name(type) do return ""
	switch name := type.v.(Type_Name).parts[0]; name {
	case "string", "bool", "int", "float", "i8", "i16", "i32", "u8", "u16", "u32", "f32":
		return name
	}
	return "" // a `Char`, and what an `int` can't hold
}

// How a part that arrived as text is written where its type is wanted: as it is for a number, text or a boolean, and read from JSON for
// anything else, with a line before it that gives up if it can't be.
rule_part_source :: proc(b: ^strings.Builder, file: ^Source_File, type: ^Type_Expr, at: int) -> string {
	if type == nil do return ""
	leaf := fmt.tprintf("$leaves[%d]", at)
	switch name := rule_plain_part(type); name {
	case "string":
		return leaf
	case "bool":
		return fmt.tprintf("(%s == \"true\")", leaf)
	case "int":
		return fmt.tprintf("$ruleInt(%s)", leaf)
	case "float":
		return fmt.tprintf("$ruleFloat(%s)", leaf)
	case "":
		fmt.sbprintf(b, "let $part%d = $ruleJson<%s>(%s) else {{ return \"!\" }}\n", at, type_text(file, type), leaf)
		return fmt.tprintf("$part%d", at)
	case:
		return fmt.tprintf("%s(%s(%s))", name, name == "f32" ? "$ruleFloat" : "$ruleInt", leaf)
	}
}

// What a build calls to work out what an `inline for` goes over: the function's `comptime` parameters made from text, and the list as
// Sloppy source. Only where what's looped over names nothing else of the function's: every name in it is one of those parameters, is
// called, is asked of something, or starts with a capital. Nothing if it isn't, and the loop is then only ever a loop.
@(private = "file")
value_loop_source :: proc(file: ^Source_File, d: ^Fn_Decl, loop: ^Value_Loop) -> string {
	if d.is_generated || d.body == nil || loop.to > len(file.text) || loop.from >= loop.to do return ""
	known := make([dynamic]Param_Decl, context.temp_allocator)
	for a in d.args do if a.comptime do append(&known, a)
	if len(known) == 0 do return ""
	text := file.text[loop.from:loop.to]
	named := make(map[string]bool, context.temp_allocator)
	for token in loop_bare_names(file, text) {
		is_known := false
		for a in known do is_known = is_known || a.name == token.text
		if !is_known do return ""
		named[token.text] = true
	}
	loop.eval = fmt.aprintf("$ctEval_%s%s_%d", d.owner, d.name, loop.at)
	b := strings.builder_make()
	// A generic function's is generic the same way, as a parameter can be of its types, and a build asks it for the types of the call.
	generics := strings.builder_make(context.temp_allocator)
	for p, i in d.params {
		fmt.sbprintf(&generics, "%s%s", i == 0 ? "<" : ", ", p.name)
		for bound, j in p.bounds do fmt.sbprintf(&generics, "%s%s", j == 0 ? ": " : " + ", type_text(file, bound))
		if i == len(d.params) - 1 do strings.write_string(&generics, ">")
	}
	fmt.sbprintf(&b, "fn %s%s($leaves: List<string>): string {{\n", loop.eval, strings.to_string(generics))
	lines := strings.builder_make()
	for a, i in known {
		// Only what the loop names, as anything else would be a name that's never used.
		if !named[a.name] do continue
		value := rule_part_source(&b, file, a.type, i)
		if value == "" {
			loop.eval = ""
			return ""
		}
		fmt.sbprintf(&lines, "let %s = %s\n", a.name, value)
	}
	fmt.sbprintf(&b, "%sreturn $ctSaid(%s)\n}}\n", strings.to_string(lines), text)
	return strings.to_string(b)
}

// The names in what an `inline for` goes over that a build only reads if they're the function's `comptime` parameters: each one that isn't
// called, asked of something, or written with a capital. Any other there and the loop is only ever a loop.
loop_bare_names :: proc(file: ^Source_File, text: string, start: Pos = {0, 1, 1}) -> []Token {
	tokens := tokenize(file, text, start)
	out := make([dynamic]Token, context.temp_allocator)
	for token, i in tokens {
		if token.kind != .Ident || len(token.text) == 0 do continue
		if i > 0 && tokens[i - 1].kind == .Dot do continue
		if i + 1 < len(tokens) && tokens[i + 1].kind == .LParen do continue
		if token.text[0] >= 'A' && token.text[0] <= 'Z' do continue
		append(&out, token)
	}
	return out[:]
}
