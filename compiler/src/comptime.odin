package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

/*
Reading types at compile time, level one: `inline for f in fieldsOf<T>() { ... }` copies its body for each field of a record. In it,
`f.name` is the field's name as a string literal, `f.get(x)` reads `x.name`, `f.hasDefault` says whether the field has a default, and `f`
itself is its path, a one-step `FieldPath<T, F>`. `inline for v in variantsOf<U>() { ... }` does the same over a union's variants: `v.name`
is the variant's name and `v.of(x)` is `x` as that variant, or `None`. Over a union of types, `A | B`, each member is a variant: `v.name`
is the member's type's name, `v.Type` the member, and they come in `members_of`'s order. A function with either is a template.

A template is checked twice. First where it's written, like everything else, with `f` standing for every field at once: code outside the
`inline for` is checked as strictly as anywhere, code inside only for how it's written (`break` there, or `f.nme`). That's what an editor
sees. Then, for each set of types the code generator finds it called with, its text is parsed again into a tree of its own, since checking
changes the tree it checks. That tree is checked as an ordinary function, with each pass of the loop parsed again and checked with that
field's `f`. The loop then becomes its passes, one block after another, so nothing after the checker sees it.

What an instance's check says is said once, naming the instance, the field, and where the instance was asked for. A library's template is
the library's to answer for, so what's wrong in one is said at the program's own call that led to it.

`match type T { int => ... }` is level two: an expression whose arms ask what type `T` is. An arm is a type, a generic type's name (for any
instance of it), an interface or a bound, `has` and a method's name, `record`, `union` or `_`. A function with one is a template too. At the
template, every arm is checked as an `inline for`'s body is, then forgotten except for how it's written. In an instance, the `match type`
becomes the first arm that takes the type, before it's checked, so that arm is checked as ordinary code for that type and the others aren't.
*/

// An `inline for`'s `f` or `v`, or its `i`.
Comptime_Binding :: struct {
	abstract:   bool, // the template's own check, where it stands for every field or variant at once
	is_index:   bool, // `i` in `inline for i, f in ...`: an `int` literal in each pass
	is_variant: bool, // `v` in `inline for v in variantsOf<U>()`
	is_arg:     bool, // `a` in `inline for a in typeArgsOf<T>()`, whose `field` has the argument as its type
	index:      int,
	field:      Field,
	variant:    int, // which of its union's variants `v` is
	owner:      ^Type, // the type it's a field or variant of
}

// A template made for one set of types.
Specialization :: struct {
	f:        ^Fn_Info, // the generated function, an ordinary one
	template: ^Fn_Info,
	label:    string, // `describe<User>`
	asked_at: Pos,
	asked_end: int,
	asked_in: ^Source_File,
	asked_by: ^Instance, // what was being generated when this was asked for; its own `asked_by` goes a step further back
	said:     [dynamic]Said_In, // what checking it said, and where to say each
	values:   ^Comptime_Values, // what a build worked out from the call's `comptime` arguments, for a function made for those too
}

Said_In :: struct {
	file: ^Source_File,
	d:    Diagnostic,
}

Comptime_State :: struct {
	kept:     map[Said]bool, // what a template's own check says about how an `inline for` is written: kept when the rest said inside it is forgotten
	unrolled: map[^Stmt][]^Block, // each `inline for` of the instance being checked, and its passes, until it becomes them
	made:     map[string]^Specialization, // by the template and its types
	fields:   map[Said][]string, // while an instance is checked: the field or variant each thing it said was for, outermost first
	at_call:  map[Said]bool, // what an instance says that's the caller's to answer for, such as a type no arm of a `match type` takes
	tokens:   map[Template_Span][]Token, // each span of a template that's been parsed again, for an instance or a pass
	trees:    map[^Fn_Decl]^Tree_Kept, // each template's tree as parsed again, for its instances to copy: see `tree_for_instance`
	passes:   map[Template_Span]^Tree_Kept, // and each `inline for`'s body, for its passes: see `tree_for_pass`
	in_place: []^Stmt, // what the statement just checked becomes in its block, if `put_in_place`: see `check_held_let`
	put_in_place: bool,
	typed_by: map[^Type_Expr]^Binding, // each `f.Type` of a template as it's written, and its `f`, for what reads the tree afterwards
	dropped:  bool, // the instance being checked left out an arm of a `match type`, which may be all that used a local
}

// A value for each field, from `let parts = (inline for f in fieldsOf<T>() { ... })`. Each is a local of its own, so there's as many as the
// type has fields and nothing is made to hold them. `parts[i]` in a later `inline for` is the local for that pass's field.
Held_Values :: struct {
	abstract: bool, // the template's own check, where there's one for every field at once
	is_var:   bool, // `var parts = (inline for ...)`, whose `parts[i]` can be assigned to
	of:       ^Type, // whose fields
	each:     []^Binding,
}

Template_Span :: struct {
	file:     ^Source_File,
	from, to: int,
}

keep_said :: proc(d: ^Diagnostic) {
	if d != nil do c.comptime.kept[Said{d.pos.offset, d.message}] = true
}

// What an `inline for` goes over.
Comptime_Over :: enum {
	Fields,
	Variants,
	Args, // `typeArgsOf<T>()`: what a generic type was given, as `int` in `List<int>`
	Given, // `typeArgsOf<T, I>()`: what `T`'s declaration gives the interface `I`, as `string` in `type Stamp: Marshal<string>`
	Union, // `unionOf<T>()`: a variant's union, as `Denial` for `Denial.Banned`, and nothing for any other type
}

// If `e` is `fieldsOf<T>()` or `variantsOf<T>()`: its `T`, and which of the two.
comptime_header :: proc(e: ^Expr) -> (written: ^Type_Expr, over: Comptime_Over) {
	call, is_call := e.v.(Call)
	if !is_call do return nil, .Fields
	name, is_name := call.callee.v.(Ident)
	if !is_name || len(call.args) > 0 || call_trailing(call) != nil do return nil, .Fields
	if len(call.type_args) == 2 && name.name == "typeArgsOf" do return call.type_args[0], .Given
	if len(call.type_args) != 1 do return nil, .Fields
	switch name.name {
	case "fieldsOf": return call.type_args[0], .Fields
	case "variantsOf": return call.type_args[0], .Variants
	case "typeArgsOf": return call.type_args[0], .Args
	case "unionOf": return call.type_args[0], .Union
	}
	return nil, .Fields
}

// The interface `typeArgsOf<T, I>()` asks about, resolved, or nil for any other header. One that isn't an interface is said here, once.
comptime_given :: proc(e: ^Expr) -> ^Type {
	call, is_call := e.v.(Call)
	if !is_call || len(call.type_args) != 2 do return nil
	te := call.type_args[1]
	// An interface, as a bound names one: `Marshal` alone is `Marshal<void>`.
	saved := resolving_bound
	resolving_bound = true
	t := prune(resolve_type(te, c.type_params))
	resolving_bound = saved
	if t.kind == .Poison do return nil
	if t.kind != .Named || t.info.kind != .Interface {
		keep_said(report(c.file, te.pos, te.end, fmt.tprintf("`%s` isn't an interface, so no type's declaration gives it anything", type_name(t)), "Write an interface whose type parameters a declaration gives, as `typeArgsOf<T, Marshal>()` for the `string` in `type Stamp: Marshal<string>`."))
		return nil
	}
	return t
}

// Why a type has no fields (or variants) to read here, or empty strings if it has them.
@(private = "file")
comptime_problem :: proc(t: ^Type, over: Comptime_Over) -> (message, help: string) {
	// Any type has type arguments, as many as it was given, which for most is none, and any type has a union, which for most is none too.
	if over == .Args || over == .Given || over == .Union do return "", ""
	if over == .Variants {
		#partial switch t.kind {
		case .Named:
			if t.info.kind == .Union {
				if t.info.is_opaque && t.info.pkg != c.pkg do return fmt.tprintf("`%s` is `opaque`, so its variants are %s own", type_name(t), t.info.is_prelude ? "the prelude's" : fmt.tprintf("`%s`'s", t.info.pkg.path)), "Use its methods instead, which are what it shows other packages."
				return "", ""
			}
			if t.info.kind == .Record do return fmt.tprintf("`%s` is a record, so it has fields, not variants", type_name(t)), fmt.tprintf("Its fields are `fieldsOf<%s>()`.", type_name(t))
		case .Variant, .Set:
			return "", ""
		}
		return fmt.tprintf("`%s` isn't a union, so `variantsOf` has no variants to give", type_name(t)), "Use it on a union, as `type Shape = | Circle { radius: float } | Dot` or `Circle | Dot`. A variant gives only itself."
	}
	#partial switch t.kind {
	case .Named:
		if t.info.kind == .Record {
			if t.info.is_opaque && t.info.pkg != c.pkg do return fmt.tprintf("`%s` is `opaque`, so its fields are %s own", type_name(t), t.info.is_prelude ? "the prelude's" : fmt.tprintf("`%s`'s", t.info.pkg.path)), "Use its methods or the fields it marks `pub`, which are what it shows other packages."
			return "", ""
		}
		if t.info.kind == .Union do return fmt.tprintf("`%s` is a union, so it has variants, not fields", type_name(t)), fmt.tprintf("Its variants are `variantsOf<%s>()`, and one variant's fields are `fieldsOf<%s.%s>()`.", type_name(t), type_name(t), len(t.info.variants) > 0 ? t.info.variants[0].name : "Variant")
		// A type of one value has the one field it's read by, as `age.years` or `id.value`.
		if t.info.kind == .Distinct && t.info.base != nil {
			// One that marks what it holds `pub` is still not looped over, as an opaque record with `pub` fields isn't.
			if t.info.is_opaque && t.info.pkg != c.pkg && !held_hidden(t.info) do return fmt.tprintf("`%s` is `opaque`, so `fieldsOf` doesn't look inside it", type_name(t)), fmt.tprintf("Read `.%s`, which it marks `pub`, or use its methods.", held_name(t.info.type_decl))
			if t.info.is_opaque && t.info.pkg != c.pkg do return fmt.tprintf("`%s` is `opaque`, so what it holds is %s own", type_name(t), t.info.is_prelude ? "the prelude's" : fmt.tprintf("`%s`'s", t.info.pkg.path)), "Use its methods instead, which are what it shows other packages."
			return "", ""
		}
	case .Variant:
		return "", ""
	case .Set:
		return fmt.tprintf("`%s` is a union, so it has members, not fields", type_name(t)), fmt.tprintf("Write `variantsOf<%s>()` for its members.", type_name(t))
	}
	return fmt.tprintf("`%s` isn't a record, so `fieldsOf` has no fields to give", type_name(t)), "Use it on a record, as `type User = { name: string }`, or on a variant."
}

// A record's or variant's fields. A variant's positional values are fields `0`, `1` and so on, as `x[0]` reads them.
fields_of :: proc(t: ^Type) -> []Field {
	if t.kind == .Variant && len(t.info.variants[t.variant].payload) > 0 {
		held := t.info.variants[t.variant].payload
		out := make([]Field, len(held))
		for p, i in held do out[i] = Field{fmt.aprintf("%d", i), subst(p, t.info.params, t.args), false, nil}
		return out
	}
	if t.kind == .Named && t.info.kind == .Distinct && t.info.base != nil {
		out := make([]Field, 1)
		out[0] = Field{held_name(t.info.type_decl), subst(t.info.base, t.info.params, t.args), false, nil}
		return out
	}
	written := t.info.fields if t.kind == .Named else t.info.variants[t.variant].fields
	out := make([dynamic]Field, 0, len(written))
	for f in written {
		// A library's own field, as a problem's `$at`, isn't there for a program, which can't name it: see `library_own_field`.
		if library_own_field(t.info, f.name) do continue
		append(&out, Field{f.name, subst(f.type, t.info.params, t.args), f.is_var, f.default})
	}
	return out[:]
}

// Which of its union's variants each pass is: all of them, or a variant's own one. For a union of types, `A | B`, it's which member, in
// `members_of`'s order.
@(private = "file")
variants_of :: proc(t: ^Type) -> []int {
	if t.kind == .Variant {
		out := make([]int, 1)
		out[0] = t.variant
		return out
	}
	out := make([]int, len(type_members(t)) if t.kind == .Set else len(t.info.variants))
	for _, i in out do out[i] = i
	return out
}

// A union of types' members in the order its passes go: by the key the code generator keeps a type by, which is its name with its package
// where that's needed, so the same union gives the same order however it was written.
@(private = "file")
members_of :: proc(t: ^Type) -> []^Type {
	out := slice.clone(type_members(t))
	slice.sort_by(out, proc(a, b: ^Type) -> bool {return type_key(a) < type_key(b)})
	return out
}

// What a generic type was given, in the order its declaration names them: `K` and then `V` for a `Map<K, V>`. A tuple's are its items'.
// With `given`, an interface: what `t`'s declaration gives it, as `string` for `type Stamp: Marshal<string>`, with those at the end it leaves to the
// interface's defaults, or gives `void`, left out, so `type Thing: Marshal` gives none, as a type that doesn't say it implements it at all does.
@(private = "file")
type_args_of :: proc(t: ^Type, given: ^Type = nil) -> []^Type {
	if (t.kind != .Named && t.kind != .Variant) || t.info == nil do return nil
	if given == nil do return t.args
	for target in t.info.conforms {
		said := prune(target)
		if said.kind != .Named || said.info != given.info do continue
		n := len(said.args)
		for n > 0 && (prune(said.args[n - 1]).kind == .Void || n - 1 < len(said.info.defaults) && said.info.defaults[n - 1] != nil && types_equal(said.args[n - 1], said.info.defaults[n - 1])) do n -= 1
		// What it gives in terms of its own parameters, as `T` in `type Created<T>: Marshal<T>`, is what this instance was given.
		out := make([]^Type, n)
		for a, i in said.args[:n] do out[i] = len(t.info.params) > 0 ? subst(a, t.info.params, t.args) : a
		return out
	}
	return nil
}

// A variant's union, as a one-item list, or none for any other type.
@(private = "file")
union_of :: proc(t: ^Type) -> []^Type {
	if t.kind != .Variant || t.info == nil do return nil
	out := make([]^Type, 1)
	out[0] = named_type(t.info, t.args)
	return out
}

@(private = "file")
comptime_count :: proc(t: ^Type, over: Comptime_Over, given: ^Type = nil) -> int {
	switch over {
	case .Fields: return len(fields_of(t))
	case .Variants: return len(variants_of(t))
	case .Args: return len(type_args_of(t))
	case .Given: return len(type_args_of(t, given))
	case .Union: return len(union_of(t))
	}
	return 0
}

// Whether a template is made for its type's arguments as well as its own: a method of a generic type. Its types are the type's and then its own,
// as in a call's `from` and `to`.
made_with_owner :: proc(f: ^Fn_Info) -> bool {
	return f.owner != nil && len(f.owner.params) > 0
}

// The type parameters a template's types go to, in order: see `made_with_owner`.
made_from :: proc(f: ^Fn_Info) -> []^Type {
	if !made_with_owner(f) do return f.tparams
	return slice.concatenate([][]^Type{own_params(f), f.tparams})
}

// Says what a template can't be, at its `inline for` or `match type` (named by `what`).
@(private = "file")
in_template :: proc(pos: Pos, end: int, what: string) {
	f := c.in_fn
	if f == nil {
		keep_said(report(c.file, pos, end, fmt.tprintf("%s only goes in a function", what), "Move it into a function, and call that. Only a function is made again for each type."))
		return
	}
	if f.specialization != nil do return
	if f.decl.ret == nil && f.decl.returns_value {
		report(c.file, f.decl.pos, f.decl.end, fmt.tprintf("`%s` has %s, so its return type has to be written", f.name, what), "Write its return type. It's checked before it's made for any type, which is too soon to infer what it returns.")
	}
}

check_inline_for :: proc(s: ^Stmt, v: For_Stmt) {
	f := c.in_fn
	written, over := comptime_header(v.iterable)
	in_template(s.pos, s.pos.offset + len("inline"), "an `inline for`")
	if written == nil {
		// Over a value: its passes one after another where a build worked the value out for this call, and the loop it reads as anywhere else.
		if f != nil && f.specialization != nil && f.specialization.values != nil {
			if text, known := f.specialization.values.lists[s.pos.offset]; known && unroll_values(s, v, text) do return
		}
		check_for_over(s, v, true)
		if f != nil && f.specialization != nil do for_extra_mut(&s.v.(For_Stmt)).is_inline = false
		if f != nil && f.specialization == nil && !f.decl.is_generated do never_worked_out(s, v, f)
		return
	}
	t := t_poison
	if written != nil do t = prune(resolve_type(written, c.type_params))
	given := comptime_given(v.iterable) if over == .Given else nil
	if over == .Given && given == nil do t = t_poison
	if f != nil && f.specialization != nil && written != nil {
		unroll(s, v, written, t, over, given)
		return
	}
	if written != nil && t.kind != .Param && t.kind != .Poison {
		if problem, help := comptime_problem(t, over); problem != "" do report(c.file, written.pos, written.end, problem, help)
	}
	// Checked once, for every field at once. Then what it said is forgotten except what's about how it's written. Rewrites stay, since
	// nothing checks this again: they're for an editor to read.
	mark := mark_body()
	push_scope()
	if for_index_name(v) != "" do c.bindings[rawptr(uintptr(s) + 2)] = declare(for_index_name(v), t_int, false, for_index_pos(v), for_index_pos(v).offset + len(for_index_name(v)))
	b := declare(v.name, t_poison, false, v.name_pos, v.name_pos.offset + len(v.name))
	// Once the header or the name has been said to be wrong, its uses say nothing more.
	if written != nil && !strings.has_prefix(v.name, "$") do b.comptime = new_clone(Comptime_Binding{abstract = true, is_variant = over == .Variants, is_arg = over == .Args || over == .Given || over == .Union, owner = t})
	else do b.used = true
	c.bindings[s] = b
	saved_loop := c.body.loop
	c.body.loop = {inline = true}
	check_block(v.body, nil, false)
	c.body.loop = saved_loop
	pop_scope()
	said: map[Said]bool
	forget_body(mark, v.body.pos.offset, v.body.end, &said, undo = false)
}

// An `inline for` over a value that names what a build can't know, such as `self` or a local, is only ever a loop, for every call and on
// every machine, so `inline` there does nothing. One a build could unroll for some calls says nothing, whether or not this one does.
@(private = "file")
never_worked_out :: proc(s: ^Stmt, v: For_Stmt, f: ^Fn_Info) {
	text := checked_text()
	if v.iterable == nil || v.iterable.pos.offset >= v.iterable.end || v.iterable.end > len(text) do return
	for token in loop_bare_names(c.file, text[v.iterable.pos.offset:v.iterable.end], v.iterable.pos) {
		// What names an argument or a field, as `strict:` does, isn't read.
		if strings.has_prefix(strings.trim_left_space(text[token.end:v.iterable.end]), ":") do continue
		b := lookup(token.text)
		if b == nil || b.written_out || b.comptime != nil do continue
		help := "Take `inline` out for a plain loop. Of the function's own names, a build only knows its `comptime` parameters."
		for a, i in f.decl.args {
			if i < len(f.bindings) && f.bindings[i] == b && a.type != nil do help = fmt.tprintf("Take `inline` out for a plain loop, or make the parameter `comptime %s`, so each call has to write it out.", text[a.pos.offset:a.type.end])
		}
		said := report(c.file, token.pos, token.end, fmt.tprintf("a build can't know `%s`, so it can't know what this `inline for` goes over", token.text), help)
		keep_said(said)
		word := s.pos.offset + len("inline")
		for word < v.iterable.pos.offset && strings.is_space(rune(text[word])) do word += 1
		fixed(said, s.pos.offset, word, "")
		return
	}
}

// An instance's `inline for`: its body parsed again and checked for each field or variant.
@(private = "file")
unroll :: proc(s: ^Stmt, v: For_Stmt, written: ^Type_Expr, t: ^Type, over: Comptime_Over, given: ^Type) {
	if t.kind == .Poison do return
	if problem, help := comptime_problem(t, over); problem != "" {
		report(c.file, written.pos, written.end, problem, help)
		return
	}
	fields: []Field
	variants: []int
	switch over {
	case .Fields: fields = fields_of(t)
	case .Variants: variants = variants_of(t)
	case .Args, .Given, .Union:
		// Each argument is a field of no name, so `a.Type` is what `f.Type` is.
		args := type_args_of(t) if over == .Args else type_args_of(t, given) if over == .Given else union_of(t)
		fields = make([]Field, len(args))
		for a, i in args do fields[i] = Field{name = fmt.aprintf("%d", i), type = a}
	}
	count := len(variants) if over == .Variants else len(fields)
	blocks := make([]^Block, count)
	saved_elsewhere := said_elsewhere
	defer said_elsewhere = saved_elsewhere
	first := len(c.file.diagnostics)
	for k in 0 ..< count {
		said_elsewhere = {first, len(c.file.diagnostics)}
		block := tree_for_pass(c.file, v.body)
		push_scope()
		if for_index_name(v) != "" {
			i := declare(for_index_name(v), t_int, false, for_index_pos(v), for_index_pos(v).offset + len(for_index_name(v)))
			i.used = true
			i.comptime = new_clone(Comptime_Binding{is_index = true, index = k})
		}
		b := declare(v.name, t_poison, false, v.name_pos, v.name_pos.offset + len(v.name))
		b.used = true
		label: string
		if over == .Args || over == .Given || over == .Union {
			b.comptime = new_clone(Comptime_Binding{is_arg = true, index = k, field = fields[k], owner = t})
			label = fmt.aprintf("type argument %d", k) if over != .Union else "its union"
		} else if over == .Fields {
			b.comptime = new_clone(Comptime_Binding{index = k, field = fields[k], owner = t})
			label = fmt.aprintf("field `%s`", fields[k].name)
		} else {
			b.comptime = new_clone(Comptime_Binding{is_variant = true, index = k, variant = variants[k], owner = t})
			label = fmt.aprintf("member `%s`", comptime_name(b)) if t.kind == .Set else fmt.aprintf("variant `%s`", t.info.variants[variants[k]].name)
		}
		before := len(c.file.diagnostics)
		saved_loop := c.body.loop
		c.body.loop = {inline = true}
		check_block(block, nil, false)
		c.body.loop = saved_loop
		pop_scope()
		for d in c.file.diagnostics[before:] {
			key := Said{d.pos.offset, d.message}
			c.comptime.fields[key] = slice.concatenate([][]string{{label}, c.comptime.fields[key]})
		}
		blocks[k] = block
	}
	c.comptime.unrolled[s] = blocks
}

// An instance's `inline for` over a value a build worked out: its body parsed again for each item, with the item as a `let` before it.
// The items are Sloppy source, written as `$source` writes them: typed by where they go, which here is what the loop goes over.
@(private = "file")
unroll_values :: proc(s: ^Stmt, v: For_Stmt, text: string) -> bool {
	said := len(c.file.diagnostics)
	whole := prune(check_expr(v.iterable, nil))
	if whole.kind != .Named || whole.info.name != "List" || !whole.info.is_prelude || len(whole.args) != 1 do return false
	listed := parse_generated_expr(c.file, text, v.iterable.pos, v.iterable.end, new(File_AST))
	list, is_list := listed.v.(List_Lit)
	if !is_list || len(c.file.diagnostics) > said do return false
	// The item's type is one the checker knows and nothing here can write, so it's given a name only this has.
	c.next_binding += 1
	pin := fmt.aprintf("$ctItem%d", c.next_binding)
	if c.pkg.pins == nil do c.pkg.pins = make(map[string]^Type)
	c.pkg.pins[pin] = whole.args[0]
	blocks := make([]^Block, len(list.items))
	for item, k in list.items {
		block := tree_for_pass(c.file, v.body)
		of := new(Type_Expr)
		of.pos, of.end = v.name_pos, v.name_pos.offset + len(v.name)
		of.v = Type_Name{parts = slice.clone([]string{pin})}
		of.text = pin
		first := new(Stmt)
		first.pos, first.end = v.name_pos, v.name_pos.offset + len(v.name)
		first.v = Let_Stmt{name = v.name, name_pos = v.name_pos, name_end = v.name_pos.offset + len(v.name), type = of, value = item}
		stmts := make([]^Stmt, len(block.stmts) + 1)
		stmts[0] = first
		copy(stmts[1:], block.stmts)
		block.stmts = stmts
		push_scope()
		if for_index_name(v) != "" {
			i := declare(for_index_name(v), t_int, false, for_index_pos(v), for_index_pos(v).offset + len(for_index_name(v)))
			i.used = true
			i.comptime = new_clone(Comptime_Binding{is_index = true, index = k})
		}
		before := len(c.file.diagnostics)
		saved_loop := c.body.loop
		c.body.loop = {inline = true}
		check_block(block, nil, false)
		c.body.loop = saved_loop
		pop_scope()
		label := fmt.aprintf("item %d", k)
		for d in c.file.diagnostics[before:] {
			key := Said{d.pos.offset, d.message}
			c.comptime.fields[key] = slice.concatenate([][]string{{label}, c.comptime.fields[key]})
		}
		blocks[k] = block
	}
	c.comptime.unrolled[s] = blocks
	return true
}

// The loop becomes its passes, one block after another.
@(private = "file")
lower_unrolled :: proc(s: ^Stmt, blocks: []^Block) {
	loop, is_for := s.v.(For_Stmt)
	if !is_for do return
	stmts := make([]^Stmt, len(blocks))
	for b, k in blocks {
		pass := new(Expr)
		pass.pos, pass.end, pass.v, pass.type = b.pos, b.end, Block_Expr{b}, t_void
		stmts[k] = new(Stmt)
		stmts[k].pos, stmts[k].end, stmts[k].v = b.pos, b.end, Expr_Stmt{pass}
	}
	all := new(Block)
	all.pos, all.end, all.close, all.stmts = s.pos, s.end, loop.body.close, stmts
	passes := new(Expr)
	passes.pos, passes.end, passes.v, passes.type = s.pos, s.end, Block_Expr{all}, t_void
	s.v = Expr_Stmt{passes}
}

// `f` in `f.name` or `f.get(x)`, or `v` in `v.of(x)`, as long as nothing nearer has that name.
comptime_binding_of :: proc(e: ^Expr) -> ^Binding {
	name, is_name := e.v.(Ident)
	if !is_name do return nil
	b := lookup(name.name)
	return b if b != nil && b.comptime != nil && !b.comptime.is_index else nil
}

// What `f.name` or `v.name` is.
@(private = "file")
comptime_name :: proc(b: ^Binding) -> string {
	if b.comptime.is_variant && b.comptime.owner.kind == .Set {
		// A member's name as the program would write it.
		saved := c.pkg
		c.pkg = c.root
		defer c.pkg = saved
		return strings.clone(type_name(members_of(b.comptime.owner)[b.comptime.variant]))
	}
	if b.comptime.is_variant do return b.comptime.owner.info.variants[b.comptime.variant].name
	// What it's called on the wire, which is what a template writes a name for, and only a view's field with a key of its own differs.
	if d := b.comptime.owner.info.type_decl; d != nil {
		for f in d.fields do if f.name == b.comptime.field.name && f.wire != "" do return f.wire
	}
	return b.comptime.field.name
}

@(private = "file")
comptime_node :: proc(at: ^Expr, v: Expr_Variant) -> ^Expr {
	e := new(Expr)
	e.pos, e.end, e.v = at.pos, at.end, v
	return e
}

comptime_ident :: proc(e: ^Expr, b: ^Binding, expected: ^Type) -> ^Type {
	b.used = true
	if b.comptime.is_index {
		append(&c.rewrites, Rewrite{e, e^})
		e.v, e.res = Int_Lit{fmt.aprintf("%d", b.comptime.index)}, nil
		return check_expr(e, expected)
	}
	e.res = Res_Local{b}
	if b.comptime.is_variant {
		keep_said(report(c.file, e.pos, e.end, fmt.tprintf("`%s` is a variant of a type, which can't be used as a value", b.name), fmt.tprintf("`%s.name` is its name, and `%s.of(x)` is `x` as that variant, or `None`.", b.name, b.name)))
		return t_poison
	}
	if b.comptime.is_arg {
		keep_said(report(c.file, e.pos, e.end, fmt.tprintf("`%s` is a type argument, which can't be used as a value", b.name), ARG_HAS))
		return t_poison
	}
	if b.comptime.abstract do return t_poison
	return field_path(e, b)
}

// A field as a value is its path, one step into what it's a field of, as `Address.at.city` is: `FieldPath { $steps: [$Step.Field("city")] }`, a constant
// as one written with `@` is, so it's laid out once (see `Record_Lit.constant`).
@(private = "file")
field_path :: proc(e: ^Expr, b: ^Binding) -> ^Type {
	append(&c.rewrites, Rewrite{e, e^})
	name := make([]string, 1)
	name[0] = b.comptime.field.name
	args := make([]Call_Arg, 1)
	args[0] = Call_Arg{value = comptime_node(e, String_Lit{segments = name})}
	step := comptime_node(e, Call{callee = comptime_node(e, Field_Expr{base = comptime_node(e, Ident{"$Step"}), name = "Field", name_pos = e.pos, name_end = e.end}), args = args})
	items := make([]^Expr, 1)
	items[0] = step
	fields := make([]Record_Field, 1)
	fields[0] = Record_Field{name = "$steps", pos = e.pos, end = e.end, value = comptime_node(e, List_Lit{items = items})}
	info := c.prelude.types["FieldPath"]
	e.v, e.res = Record_Lit{target = comptime_node(e, Ident{"FieldPath"}), fields = fields, known = info, constant = true}, nil
	types := make([]^Type, 2)
	types[0], types[1] = b.comptime.owner, b.comptime.field.type
	want := named_type(info, types)
	check_expr(e, want)
	return want
}

// What a field is, besides its name.
@(private = "file")
FIELD_HAS :: "a field has `name`, `doc`, `get`, `hasDefault`, `default`, `defaultIsLiteral`, `readOnly` and `Type`"

// What the language says of each variant in an `inline for` over `variantsOf`, which a union's declared values can't be called, so `v.name` is always
// the variant's name and `v.code` always a value.
is_variant_word :: proc(name: string) -> bool {
	switch name {
	case "name", "doc", "isMember", "value", "of": return true
	}
	return false
}

@(private = "file")
ARG_HAS :: "A type argument has only `Type`, which goes where a type goes, as `shape.of<a.Type>(types)`."

// A field's own comment: on the line above it, or after it on its own line. A view's field with none of its own has its source's, the field's or the method's.
@(private = "file")
field_doc :: proc(b: ^Binding) -> string {
	owner := b.comptime.owner
	if owner == nil || (owner.kind != .Named && owner.kind != .Variant) || owner.info == nil || owner.info.type_decl == nil do return ""
	info := owner.info
	if info.pkg == nil || info.pkg.file == nil do return ""
	d := info.type_decl
	decls := d.fields
	if owner.kind == .Variant {
		if owner.variant >= len(d.variants) do return ""
		decls = d.variants[owner.variant].fields
	}
	for f in decls {
		if key_of(f) != b.comptime.field.name && f.name != b.comptime.field.name do continue
		doc := own_comment(info.pkg.file, f.pos)
		if doc == "" && is_view(d) && info.pkg.ast != nil do doc = record_comment(info.pkg.file, info.pkg.ast, d, f.name, view_calls(d, f.name))
		return doc
	}
	return ""
}

// A variant's own comment, or for a member of `A | B`, nothing, as its type's is `docOf`'s.
@(private = "file")
variant_doc :: proc(b: ^Binding) -> string {
	owner := b.comptime.owner
	if owner == nil || owner.kind == .Set || owner.info == nil || owner.info.type_decl == nil || owner.info.pkg == nil || owner.info.pkg.file == nil do return ""
	d := owner.info.type_decl
	if b.comptime.variant >= len(d.variants) do return ""
	return own_comment(owner.info.pkg.file, d.variants[b.comptime.variant].pos)
}

@(private = "file")
is_view :: proc(d: ^Type_Decl) -> bool {
	return d != nil && d.derived != nil && !d.derived.changes
}

// Whether a field is a view's that one of its methods gives, which is written and never read.
@(private = "file")
field_read_only :: proc(b: ^Binding) -> bool {
	owner := b.comptime.owner
	if owner == nil || owner.kind != .Named || owner.info == nil || !is_view(owner.info.type_decl) do return false
	for f in owner.info.type_decl.fields do if key_of(f) == b.comptime.field.name || f.name == b.comptime.field.name do return view_calls(owner.info.type_decl, f.name)
	return false
}

// Whether a field's default is written as a literal value, which means the same wherever it's evaluated: a number, text, `true` or `false`, a variant's name, or a list of those.
@(private = "file")
default_is_literal :: proc(b: ^Binding) -> bool {
	return b.comptime.field.default != nil && is_written_value(b.comptime.field.default)
}

// `f.doc`, `f.readOnly` and the like: a literal in each pass, and a value of its type in the template.
@(private = "file")
comptime_literal :: proc(e: ^Expr, b: ^Binding, v: Expr_Variant, t: ^Type) -> ^Type {
	if b.comptime.abstract do return t
	append(&c.rewrites, Rewrite{e, e^})
	e.v, e.res = v, nil
	return t
}

@(private = "file")
text_literal :: proc(text: string) -> Expr_Variant {
	segments := make([]string, 1)
	segments[0] = text
	return String_Lit{segments = segments}
}

comptime_field :: proc(e: ^Expr, v: Field_Expr, b: ^Binding) -> ^Type {
	b.used = true
	v.base.res, v.base.type = Res_Local{b}, t_poison
	if b.comptime.is_arg {
		keep_said(report(c.file, v.name_pos, v.name_end, fmt.tprintf("a type argument has `Type`, and not `%s`", v.name), ARG_HAS))
		return t_poison
	}
	if b.comptime.is_variant && (v.name == "doc" || v.name == "isMember") {
		if v.name == "doc" do return comptime_literal(e, b, b.comptime.abstract ? nil : text_literal(variant_doc(b)), t_string)
		return comptime_literal(e, b, Bool_Lit{b.comptime.owner != nil && b.comptime.owner.kind == .Set}, t_bool)
	}
	if !b.comptime.is_variant {
		switch v.name {
		case "doc": return comptime_literal(e, b, b.comptime.abstract ? nil : text_literal(field_doc(b)), t_string)
		case "readOnly": return comptime_literal(e, b, Bool_Lit{!b.comptime.abstract && field_read_only(b)}, t_bool)
		case "defaultIsLiteral": return comptime_literal(e, b, Bool_Lit{!b.comptime.abstract && default_is_literal(b)}, t_bool)
		}
	}
	if b.comptime.is_variant {
		// Over a type parameter's variants, what they have is only known for each type the function is made for.
		over_param := b.comptime.abstract && b.comptime.owner != nil && b.comptime.owner.kind == .Param && v.name != "name" && v.name != "of"
		if v.name == "value" || (!is_variant_word(v.name) && variant_has_value(b, v.name)) || over_param do return variant_value(e, v, b)
		if v.name != "name" {
			help := v.name == "of" ? fmt.tprintf("`%s.of` is called with what to ask: `%s.of(x)`.", b.name, b.name) : fmt.tprintf("`%s.name` is its name, and `%s.of(x)` is `x` as that variant, or `None`.", b.name, b.name)
			keep_said(report(c.file, v.name_pos, v.name_end, fmt.tprintf("a variant has `name`, `doc`, `isMember`, `of` and `Type`, and not `%s`", v.name), help))
			return t_poison
		}
	} else if v.name == "hasDefault" {
		if b.comptime.abstract do return t_bool
		append(&c.rewrites, Rewrite{e, e^})
		e.v, e.res = Bool_Lit{b.comptime.field.default != nil}, nil
		return t_bool
	} else if v.name == "default" {
		// The field's default, which is the expression its type gives it, checked there and shared by everything that uses it, as a
		// literal that leaves the field out does.
		if b.comptime.abstract do return t_poison
		field := b.comptime.field
		if field.default == nil {
			report(c.file, e.pos, e.end, fmt.tprintf("the field `%s` has no default", field.name), fmt.tprintf("Ask first: `if %s.hasDefault {{ ... %s.default ... }} else {{ ... }}` is decided for each field, and only the branch it takes is checked.", b.name, b.name))
			return t_poison
		}
		if !check_field_default(field, b.comptime.owner.info.params) {
			report(c.file, e.pos, e.end, fmt.tprintf("the default of `%s` is being evaluated here", field.name))
			return t_poison
		}
		append(&c.rewrites, Rewrite{e, e^})
		e.v, e.res = field.default.v, field.default.res
		return field.type
	} else if v.name != "name" {
		help := v.name == "get" ? fmt.tprintf("`%s.get` is called with what to read the field of: `%s.get(x)`.", b.name, b.name) : fmt.tprintf("`%s.name` is its name, `%s.get(x)` reads it from `x`, and `%s` itself is its `FieldPath`.", b.name, b.name, b.name)
		keep_said(report(c.file, v.name_pos, v.name_end, fmt.tprintf("%s, and not `%s`", FIELD_HAS, v.name), help))
		return t_poison
	}
	if b.comptime.abstract do return t_string
	append(&c.rewrites, Rewrite{e, e^})
	segments := make([]string, 1)
	segments[0] = comptime_name(b)
	e.v, e.res = String_Lit{segments = segments}, nil
	return t_string
}

// Whether the union `v` is a variant of says what each variant has, and `name` is one of those.
@(private = "file")
variant_has_value :: proc(b: ^Binding, name: string) -> bool {
	owner := b.comptime.owner
	if owner == nil || (owner.kind != .Named && owner.kind != .Variant) || owner.info.type_decl == nil do return false
	for value in owner.info.type_decl.values do if value.name == name do return true
	return false
}

// `v.value`, the variant itself, which only one with nothing in it can be, and `v.code`, what it has as `code`, which is the literal written with it.
@(private = "file")
variant_value :: proc(e: ^Expr, v: Field_Expr, b: ^Binding) -> ^Type {
	if b.comptime.abstract do return t_poison
	owner := b.comptime.owner
	if owner.kind == .Set {
		keep_said(report(c.file, v.name_pos, v.name_end, fmt.tprintf("a member of `%s` is a type, so it has no one value", type_name(owner)), fmt.tprintf("Write `%s.of(x)` for `x` as that member, or `None`.", b.name)))
		return t_poison
	}
	info := owner.info
	if v.name == "value" {
		variant := info.variants[b.comptime.variant]
		if len(variant.payload) > 0 || len(variant.fields) > 0 {
			keep_said(report(c.file, v.name_pos, v.name_end, fmt.tprintf("`%s` holds something, so it has no one value", variant.name), fmt.tprintf("`%s.of(x)` is `x` as that variant, or `None`.", b.name)))
			return t_poison
		}
		// Known, as `v.value.rank` checks it again where it's what `rank` is read from, with nothing to say the type there.
		append(&c.rewrites, Rewrite{e, e^})
		known := named_type(info, owner.args)
		e.v, e.res = Dot_Name{name = variant.name, known = known}, nil
		return check_expr(e, known)
	}
	decl := info.type_decl
	for value, i in decl.values {
		if value.name != v.name do continue
		written := decl.variants[b.comptime.variant].values
		if i >= len(written) do return t_poison // said where it's declared
		append(&c.rewrites, Rewrite{e, e^})
		e.v, e.res = written[i].v, nil
		return check_expr(e, nil)
	}
	return t_poison
}

comptime_call :: proc(e: ^Expr, v: Call, callee: Field_Expr, b: ^Binding, expected: ^Type) -> ^Type {
	b.used = true
	if b.comptime.is_arg {
		callee.base.res, callee.base.type = Res_Local{b}, t_poison
		for a in v.args do check_expr(a.value, nil)
		keep_said(report(c.file, callee.name_pos, callee.name_end, fmt.tprintf("a type argument has `Type`, and nothing to call"), ARG_HAS))
		return t_poison
	}
	if b.comptime.is_variant do return variant_call(e, v, callee, b, expected)
	// A `FieldPath` method, as `f.under(outer)`, is called on `f`'s path.
	if callee.name != "get" && callee.name in c.prelude.types["FieldPath"].methods && !strings.has_prefix(callee.name, "$") {
		if b.comptime.abstract {
			callee.base.res, callee.base.type = Res_Local{b}, t_poison
			// `f.under(@.items[i])` goes where a path into something is wanted, and so does the path it's put under, which says where `@.` starts.
			outer: ^Type
			if x := prune(expected) if expected != nil else nil; x != nil && callee.name == "under" && x.kind == .Named && x.info.is_prelude && len(x.args) == 2 && (x.info.name == "FieldPath" || x.info.name == "Located") {
				args := make([]^Type, 2)
				args[0], args[1] = x.args[0], fresh_vars(1)[0]
				outer = named_type(c.prelude.types["Located"], args)
			}
			for a in v.args do check_expr(a.value, outer)
			return t_poison
		}
		field_path(callee.base, b)
		return check_expr(e, expected)
	}
	callee.base.res, callee.base.type = Res_Local{b}, t_poison
	if callee.name != "get" || len(v.args) != 1 || v.args[0].name != "" || call_trailing(v) != nil || len(v.type_args) > 0 {
		for a in v.args do check_expr(a.value, nil)
		keep_said(report(c.file, callee.name_pos, callee.name_end, fmt.tprintf("`%s.get(x)` is what a field can be called for, with the value to read it from, and what a `FieldPath` has, as `%s.under(outer)`", b.name, b.name), fmt.tprintf("`%s.name` is its name.", b.name)))
		return t_poison
	}
	value := v.args[0].value
	if b.comptime.abstract {
		check_expr(value, nil)
		return t_poison
	}
	append(&c.rewrites, Rewrite{e, e^})
	read := Field_Expr{base = value, name = b.comptime.field.name, name_pos = callee.name_pos, name_end = callee.name_end}
	e.v, e.res = read, nil
	t := taken_apart(check_field(e, read, expected))
	// `get` reads by name, which another type could have too.
	if got := prune(value.type); got != nil && got.kind != .Poison && !types_equal(got, b.comptime.owner) {
		report(c.file, value.pos, value.end, fmt.tprintf("`%s` is a field of `%s`, and this is `%s`", b.name, type_name(b.comptime.owner), type_name(got)), "`f.get(x)` reads the field from a value of the type the loop is over.")
	}
	return t
}

// `v.of(x)`: `x` as that variant, or `None`, written as `match x { $of: U.V => $of, _ => None }`. As an `if let` condition it's
// `if let y: U.V = x` instead, made by `variant_if_let`, so nothing is made to hold the result.
@(private = "file")
variant_call :: proc(e: ^Expr, v: Call, callee: Field_Expr, b: ^Binding, expected: ^Type) -> ^Type {
	callee.base.res, callee.base.type = Res_Local{b}, t_poison
	if callee.name != "of" || len(v.args) != 1 || v.args[0].name != "" || call_trailing(v) != nil || len(v.type_args) > 0 {
		for a in v.args do check_expr(a.value, nil)
		keep_said(report(c.file, callee.name_pos, callee.name_end, fmt.tprintf("`%s.of(x)` is what a variant can be called for, with the value to ask", b.name), fmt.tprintf("`%s.name` is its name.", b.name)))
		return t_poison
	}
	value := v.args[0].value
	if b.comptime.abstract {
		check_expr(value, nil)
		return t_poison
	}
	append(&c.rewrites, Rewrite{e, e^})
	taken := new(Pattern)
	taken.pos, taken.end, taken.v = e.pos, e.end, Pat_Typed{name = "$of", resolved = variant_of(b)}
	rest := new(Pattern)
	rest.pos, rest.end, rest.v = e.pos, e.end, Pat_Wild{}
	arms := make([]Match_Arm, 2)
	arms[0] = Match_Arm{pattern = taken, body = comptime_node(e, Ident{"$of"})}
	arms[1] = Match_Arm{pattern = rest, body = comptime_node(e, Ident{"None"})}
	e.v, e.res = Match_Expr{subject = value, arms = arms}, nil
	want := option_of(variant_of(b))
	check_expr(e, want)
	return want
}

// `v`'s variant, as a type, marked as what the template took apart itself.
@(private = "file")
variant_of :: proc(b: ^Binding) -> ^Type {
	owner := b.comptime.owner
	if owner.kind == .Set do return taken_apart(members_of(owner)[b.comptime.variant])
	return taken_apart(owner if owner.kind == .Variant else variant_type(owner.info, owner.args, b.comptime.variant))
}

// A variant that's meant, and so stays one when it's given to a function that asks what a type is: what a template took apart, as `v.of(x)`,
// what a `match` arm, an `if let` or `is` matched out, and a variant written as a type anywhere. One whose type was only worked out from the
// value, as `Kinds.Late` made and passed, is handed, and is its union there, through any generics between. So a printer that goes from a union to what its variant holds ends.
taken_apart :: proc(t: ^Type) -> ^Type {
	p := prune(t)
	if p == nil || p.kind != .Variant || p.taken_apart do return t
	out := type_clone(p^)
	out.taken_apart = true
	return out
}

// In an instance, `if let y = v.of(x)` becomes `if let y: U.V = x`, which only asks what `x` is. Nil for any other `if`.
@(private = "file")
variant_if_let :: proc(e: ^Expr, v: If_Expr) -> ^Expr {
	// `if let y = ...` is parsed into `let_name`, but `if let _ = ...` stays a clause of its own.
	name, at, asked := v.let_name, if_let_pos(v), v.cond
	if len(if_clauses(v)) == 1 && if_clauses(v)[0].pattern != nil {
		#partial switch p in if_clauses(v)[0].pattern.v {
		case Pat_Wild: name = "_"
		case Pat_Bind: name = p.name
		case: return nil
		}
		at, asked = if_clauses(v)[0].pattern.pos, if_clauses(v)[0].value
	} else if len(if_clauses(v)) > 0 || name == "" {
		return nil
	}
	call, is_call := asked.v.(Call)
	if !is_call || len(call.args) != 1 || call.args[0].name != "" || call_trailing(call) != nil || len(call.type_args) > 0 do return nil
	callee, is_field := call.callee.v.(Field_Expr)
	if !is_field || callee.name != "of" do return nil
	b := comptime_binding_of(callee.base)
	if b == nil || !b.comptime.is_variant || b.comptime.abstract do return nil
	b.used = true
	pattern := new(Pattern)
	pattern.pos, pattern.end, pattern.v = at, at.offset + len(name), Pat_Typed{name = name, resolved = variant_of(b)}
	clauses := make([]If_Clause, 1)
	clauses[0] = If_Clause{pattern = pattern, value = call.args[0].value}
	out := new(Expr)
	out^ = e^
	if_node := If_Expr{then = v.then, otherwise = v.otherwise}
	if_set_clauses(&if_node, clauses)
	out.v = if_node
	return out
}

// `fieldsOf<T>().length` (how many fields a type has) or `variantsOf<U>().length`: an integer literal once the template is made for a
// type, and an `int` before.
comptime_length :: proc(e: ^Expr, written: ^Type_Expr, over: Comptime_Over, expected: ^Type) -> ^Type {
	t := prune(resolve_type(written, c.type_params))
	given: ^Type
	if over == .Given {
		given = comptime_given(e.v.(Field_Expr).base)
		if given == nil do return t_poison
	}
	if t.kind == .Poison do return t_poison
	if t.kind == .Param || t.kind == .Var do return t_int
	if problem, help := comptime_problem(t, over); problem != "" {
		report(c.file, written.pos, written.end, problem, help)
		return t_poison
	}
	// The template keeps what's written, for an editor to read.
	if c.in_fn == nil || c.in_fn.specialization == nil do return t_int
	append(&c.rewrites, Rewrite{e, e^})
	e.v, e.res = Int_Lit{fmt.aprintf("%d", comptime_count(t, over, given))}, nil
	return check_expr(e, expected)
}

// In an instance, an `if` that asks only about what's known in each pass, as `if i == 0` or `if f.name == "id"`, becomes the branch it
// takes in that pass, as in Zig: nothing is asked at run time, and the other branch isn't checked for that pass. A one-expression branch
// becomes that expression, so `$jsonRaw(out, if i == 0 { "{" } else { "," })` passes the literal straight. `if let y = v.of(x)` asks
// only what `x` is. Nil for any other `if`, which is checked as written.
decided_if :: proc(e: ^Expr, v: If_Expr) -> ^Expr {
	if c.in_fn == nil || c.in_fn.specialization == nil do return nil
	if v.let_name != "" || len(if_clauses(v)) > 0 do return variant_if_let(e, v)
	asks := false
	taken, known := known_in_pass(v.cond, &asks)
	if !known || !asks do return nil
	branch := v.then
	if !taken {
		if v.otherwise == nil {
			branch = new(Block)
			branch.pos, branch.end, branch.close = v.then.pos, v.then.end, v.then.close
		} else if block, is_block := v.otherwise.v.(Block_Expr); is_block {
			branch = block.block
		} else {
			return v.otherwise // `else if`, which is decided in turn
		}
	}
	if len(branch.stmts) == 1 {
		if only, is_expr := branch.stmts[0].v.(Expr_Stmt); is_expr do return only.expr
	}
	out := new(Expr)
	out.pos, out.end, out.v = branch.pos, branch.end, Block_Expr{branch}
	return out
}

// What a condition comes to in this pass, if it's made only of what each pass knows: `i`, `f.name`, `v.name`, `f.hasDefault`, `f.defaultIsLiteral`,
// `f.readOnly`, `v.isMember`, `fieldsOf<T>().length` and the like, literals, comparisons, `!`, `&&` and `||`. `asks` says whether it read any of the pass's values, since a
// condition of literals alone is an ordinary one.
@(private = "file")
known_in_pass :: proc(e: ^Expr, asks: ^bool) -> (value, known: bool) {
	// 64-bit like the program's `int`, whatever the compiler's own `int` is: `parse_int` would silently cut a literal down to an `int`.
	number :: proc(e: ^Expr, asks: ^bool) -> (n: i64, known: bool) {
		#partial switch v in e.v {
		case Int_Lit:
			return strconv.parse_i64(v.text)
		case Ident:
			b := lookup(v.name)
			if b == nil || b.comptime == nil || !b.comptime.is_index do return 0, false
			asks^ = true
			return i64(b.comptime.index), true
		case Field_Expr:
			written, over := comptime_header(v.base)
			if written == nil || v.name != "length" do return 0, false
			t := prune(resolve_type(written, c.type_params))
			if t.kind == .Param || t.kind == .Var || t.kind == .Poison do return 0, false
			if problem, _ := comptime_problem(t, over); problem != "" do return 0, false
			given: ^Type
			if over == .Given {
				given = comptime_given(v.base)
				if given == nil do return 0, false
			}
			asks^ = true
			return i64(comptime_count(t, over, given)), true
		}
		return 0, false
	}
	text :: proc(e: ^Expr, asks: ^bool) -> (s: string, known: bool) {
		#partial switch v in e.v {
		case String_Lit:
			if len(v.parts) == 0 && len(v.segments) == 1 do return v.segments[0], true
		case Field_Expr:
			b := comptime_binding_of(v.base)
			if b == nil || b.comptime.abstract || v.name != "name" do return "", false
			asks^ = true
			return comptime_name(b), true
		}
		return "", false
	}
	#partial switch v in e.v {
	case Bool_Lit:
		return v.value, true
	case Field_Expr:
		b := comptime_binding_of(v.base)
		if b == nil || b.comptime.abstract || b.comptime.is_arg do return false, false
		if b.comptime.is_variant {
			if v.name != "isMember" do return false, false
			asks^ = true
			return b.comptime.owner != nil && b.comptime.owner.kind == .Set, true
		}
		switch v.name {
		case "hasDefault":
			asks^ = true
			return b.comptime.field.default != nil, true
		case "defaultIsLiteral":
			asks^ = true
			return default_is_literal(b), true
		case "readOnly":
			asks^ = true
			return field_read_only(b), true
		}
		return false, false
	case Unary:
		if v.op != .Not do return false, false
		inner, ok := known_in_pass(v.value, asks)
		return !inner, ok
	case Binary:
		#partial switch v.op {
		case .And, .Or:
			left, left_known := known_in_pass(v.left, asks)
			right, right_known := known_in_pass(v.right, asks)
			if !left_known || !right_known do return false, false
			return v.op == .And ? left && right : left || right, true
		case .Eq, .Ne, .Lt, .Gt, .Le, .Ge:
			left, left_known := number(v.left, asks)
			right, right_known := number(v.right, asks)
			if !left_known || !right_known {
				if v.op != .Eq && v.op != .Ne do return false, false
				a, a_known := text(v.left, asks)
				z, z_known := text(v.right, asks)
				if !a_known || !z_known do return false, false
				return (a == z) == (v.op == .Eq), true
			}
			#partial switch v.op {
			case .Eq: return left == right, true
			case .Ne: return left != right, true
			case .Lt: return left < right, true
			case .Gt: return left > right, true
			case .Le: return left <= right, true
			case: return left >= right, true
			}
		}
	}
	return false, false
}

// `"\"${f.name}\":"` is one literal in each pass, and so is `"${v.name}"`.
splice_field_names :: proc(e: ^Expr, v: String_Lit) -> String_Lit {
	name_in :: proc(part: ^Expr) -> (string, bool) {
		read, is_field := part.v.(Field_Expr)
		if !is_field || read.name != "name" do return "", false
		b := comptime_binding_of(read.base)
		if b == nil || b.comptime.abstract do return "", false
		b.used = true
		return comptime_name(b), true
	}
	spliced := false
	for part in v.parts {
		if _, is_name := name_in(part); is_name do spliced = true
	}
	if !spliced do return v
	segments := make([dynamic]string)
	parts := make([dynamic]^Expr)
	text := strings.builder_make()
	strings.write_string(&text, v.segments[0])
	for part, i in v.parts {
		if name, is_name := name_in(part); is_name {
			strings.write_string(&text, name)
		} else {
			append(&segments, strings.clone(strings.to_string(text)))
			strings.builder_reset(&text)
			append(&parts, part)
		}
		strings.write_string(&text, v.segments[i + 1])
	}
	append(&segments, strings.to_string(text))
	out := String_Lit{segments = segments[:], parts = parts[:]}
	append(&c.rewrites, Rewrite{e, e^})
	e.v = out
	return out
}

// What a `match type` arm takes, from how it's written.
@(private = "file")
Type_Arm_Test :: struct {
	kind:   Type_Arm_Kind,
	exact:  ^Type, // a type, which takes only itself
	any_of: ^Named_Info, // a generic type's name without arguments, which takes any instance of it
	bound:  ^Type, // an interface or a bound, which takes what satisfies it, as a `T` bound by it would
	name:   string, // `has`'s method
}

// `match type T { ... }`. In an instance: the arm that takes `T`, which the caller puts in its place and checks. At the template: nil and
// the type it would have, with every arm checked and what that said forgotten, as for an `inline for`'s body.
check_match_type :: proc(e: ^Expr, v: Match_Type, expected: ^Type, want_value: bool) -> (chosen: ^Expr, t: ^Type, took: Asked_As) {
	in_template(e.pos, v.subject.end, "a `match type`")
	subject := match_subject(v.subject)
	tests := make([]Type_Arm_Test, len(v.arms), context.temp_allocator)
	rest := false
	for arm, i in v.arms {
		if rest do keep_said(report(c.file, arm.pos, arm.end, "this arm is after `_`, which takes every type, so it's never chosen", "Move it above the `_` arm, or take it out."))
		if arm.binder != "" {
			// Broken code can leave an arm with no type written, which ends before it starts.
			written, subject := checked_text()[arm.type.pos.offset:max(arm.type.pos.offset, arm.type.end)], checked_text()[v.subject.pos.offset:max(v.subject.pos.offset, v.subject.end)]
			d := report(c.file, arm.binder_pos, arm.binder_pos.offset + len(arm.binder), "a `match type` arm has no name to bind", fmt.tprintf("Write `%s =>`. Inside the arm, `%s` is the type it took, so a value of it can be used as one.", written, subject))
			fixed(d, arm.binder_pos.offset, arm.type.pos.offset, "")
			keep_said(d)
		}
		if arm.guard != nil do keep_said(report(c.file, arm.guard.pos, arm.guard.end, "a `match type` arm can't have a guard", "Put an `if` inside the arm. An arm is chosen when the function is made for a type, before anything runs."))
		if arm.kind == .Has && arm.name == "" do keep_said(report(c.file, arm.pos, arm.end, "`has` needs a method's name", "Write it after `has`, as `has toWire =>`, which takes a type with a method called `toWire`."))
		tests[i] = type_arm_test(arm)
		rest = rest || arm.kind == .Rest
	}

	if c.in_fn != nil && c.in_fn.specialization != nil {
		if subject.kind == .Poison do return nil, t_poison, {}
		for test, i in tests {
			if type_arm_takes(subject, test) {
				if len(v.arms) > 1 do c.comptime.dropped = true
				// An interface's arm reaches what makes the type that interface, as a bound does: see `reached_through`.
				return v.arms[i].body, nil, Asked_As{subject, test.bound}
			}
		}
		// A query's `set ${...}` given what isn't a change it can write says why, at the query.
		if set_refused(c.in_fn, subject, e) do return nil, t_poison, {}
		// A type a library's template doesn't take is said at the caller's call, since it's theirs to change.
		names := make([dynamic]string, context.temp_allocator)
		for arm in v.arms do append(&names, fmt.tprintf("`%s`", checked_text()[arm.pos.offset:arm.end]))
		help := "It has no arms."
		if len(names) == 1 do help = fmt.tprintf("Its one arm takes %s.", names[0])
		if len(names) > 1 do help = fmt.tprintf("Its arms take %s and %s.", strings.join(names[:len(names) - 1], ", "), slice.last(names[:]))
		saved := c.pkg
		c.pkg = c.root // named as the program would, since it's said there
		message := fmt.tprintf("`%s` doesn't take `%s`, as no arm of its `match type` does", instance_label(c.in_fn, nil), type_name(subject))
		c.pkg = saved
		d := report(c.file, e.pos, v.subject.end, message, help)
		c.comptime.at_call[Said{d.pos.offset, d.message}] = true
		return nil, t_poison, {}
	}

	// Each arm is checked with `T` as the arm takes it, where that's known, so an editor sees what it would mean: `value.upper()` in a
	// `string` arm is `string`'s, and `value.label()` in a `Shown` arm the interface's. It's first checked once as `T` and undone, so what
	// it settles outside the arm, such as what an empty list declared before it holds, is what `T` would give it.
	target := subject if subject.kind == .Param else nil
	result: ^Type
	for arm, i in v.arms {
		as: ^Type
		if target != nil do as = arm_type_as(target, tests[i].any_of, tests[i].exact)
		if as != nil {
			check_type_arm(arm, expected, want_value, undo = true)
			v.arms[i].taken, v.arms[i].taken_as = target, as
		}
		saved: Type
		refined: Type_Extra
		if target != nil {
			saved = target^
			c.next_var += 1
			if as != nil do target^ = Type{kind = .Var, id = c.next_var, name = saved.name, bound = as}
			else if tests[i].bound != nil {
				refined.constraints = slice.concatenate([][]^Type{type_constraints(&saved), {tests[i].bound}})
				target.extra = &refined
			}
		}
		got, clean := check_type_arm(arm, expected, want_value, undo = false)
		if target != nil do target^ = saved
		if result == nil && clean && as == nil && tests[i].bound == nil do result = got
	}
	if !want_value do return nil, t_void, {}
	return nil, expected if expected != nil else result if result != nil else t_poison, {}
}

// An arm at the template, with what checking it said forgotten except how it's written. Its type, if checking said nothing.
@(private = "file")
check_type_arm :: proc(arm: Type_Arm, expected: ^Type, want_value: bool, undo: bool) -> (t: ^Type, clean: bool) {
	mark := mark_body()
	push_scope()
	if want_value {
		t = prune(check_expr(arm.body, expected))
	} else {
		check_discarded(arm.body)
	}
	clean = len(c.file.diagnostics) == mark.diagnostics && t != nil && t.kind != .Var && t.kind != .Poison
	pop_scope()
	said: map[Said]bool
	forget_body(mark, arm.body.pos.offset, arm.body.end, &said, undo = undo)
	return
}

// The type a `match type` asks about, which is the template's own `T` until it's made for one.
@(private = "file")
match_subject :: proc(te: ^Type_Expr) -> ^Type {
	if name, is_name := te.v.(Type_Name); is_name && len(name.parts) == 1 && len(name.args) == 0 {
		word := name.parts[0]
		is_param := false
		for p in c.type_params do is_param = is_param || p.name == word
		_, is_type := type_in_scope(word, te.pos, te.end, true)
		if !is_param && !is_type && word not_in c.prims && lookup(word) != nil {
			keep_said(report(c.file, te.pos, te.end, fmt.tprintf("`%s` is a value, and `match type` asks what a type is", word), fmt.tprintf("Write its type, as in `match type T`, or `match %s {{ ... }}` to match the value.", word)))
			return t_poison
		}
	}
	return prune(resolve_type(te, c.type_params))
}

@(private = "file")
type_arm_test :: proc(arm: Type_Arm) -> Type_Arm_Test {
	if arm.kind != .Type do return Type_Arm_Test{kind = arm.kind, name = arm.name}
	te := arm.type
	if name, is_name := te.v.(Type_Name); is_name && len(name.args) == 0 {
		word := name.parts[0]
		is_param := false
		for p in c.type_params do is_param = is_param || p.name == word
		info: ^Named_Info
		if len(name.parts) == 1 && !is_param && word not_in c.prims && word != "void" && word != "never" {
			found: bool
			info, found = type_in_scope(word, te.pos, te.end, true)
			if !found && word[0] >= 'a' && word[0] <= 'z' {
				keep_said(report(c.file, te.pos, te.end, fmt.tprintf("`%s` isn't something a `match type` arm can ask", word), "An arm is a type, as `int` or `List`, an interface or a bound, as `Shown` or `Arithmetic`, `has` and a method's name, `record`, `union`, `tuple`, `interface`, or `_`."))
				return Type_Arm_Test{exact = t_poison}
			}
		} else if len(name.parts) == 2 {
			if pkg := qualifier_in_scope(word, te.pos, te.end, true); pkg != nil do info = pkg.types[name.parts[1]]
		}
		// `List`, for any list.
		if info != nil && len(info.params) > 0 && info.kind != .Interface do return Type_Arm_Test{any_of = through_alias(info)}
	}
	t := resolve_arm_type(te, c.type_params)
	if t.kind == .Named && t.info.kind == .Interface do return Type_Arm_Test{bound = t}
	return Type_Arm_Test{exact = t}
}

// Whether an arm takes a type. Here it's always a whole type, as an instance's are. A bound asks what it would of a call's `T`.
@(private = "file")
type_arm_takes :: proc(t: ^Type, test: Type_Arm_Test) -> bool {
	switch test.kind {
	case .Rest:
		return true
	case .Record:
		// What `fieldsOf` reads, but not the prelude's collections, which have a `length` of their own. A variant with fields is one too, so a
		// printer that goes from a union to what its variant holds reads that variant's fields and ends, where `union` would take it again for ever.
		if t.info == nil || t.info.is_prelude || (t.info.is_opaque && t.info.pkg != c.pkg) do return false
		return t.kind == .Named && t.info.kind == .Record || t.kind == .Variant && len(fields_of(t)) > 0
	case .Union:
		// Only a whole union, declared or of types as `A | B`. A variant is one of its union's values, and `variantsOf` of one gives only itself.
		// Another package's `opaque` union isn't one here, as its variants are its own, as an opaque record isn't a `record`.
		if t.kind == .Named && t.info.kind == .Union && t.info.is_opaque && t.info.pkg != c.pkg do return false
		return t.kind == .Named && t.info.kind == .Union || t.kind == .Set
	case .Tuple:
		// A tuple of any length, as `(int, string)`: `typeArgsOf` gives its items.
		return t.kind == .Named && t.info != nil && t.info.is_tuple
	case .Interface:
		// A value held as one, which is whichever of its types it holds: nothing about that type is known here.
		return t.kind == .Named && t.info != nil && t.info.kind == .Interface
	case .Has:
		// A method the template's package could call, as code there could: another package's private one isn't there for it, `toString` as
		// much as any other.
		if t.kind != .Named && t.kind != .Variant && t.kind != .Prim || t.info == nil do return false
		m, has := t.info.methods[test.name]
		return has && may_call(m, t.info)
	case .Type:
		switch {
		case test.any_of != nil: return (t.kind == .Named || t.kind == .Variant) && through_alias(t.info) == test.any_of
		// `Marshal<string>` takes a type whose declaration says it's sent as a `string`, as `typeArgsOf<T, Marshal>()` reads it, so its
		// `marshal` gives one. Any other type that can be encoded is `Marshal`, but sent field by field, or as what it is.
		case test.bound != nil && said_wire(test.bound) != nil:
			given := type_args_of(t, test.bound)
			return len(given) == 1 && types_equal(given[0], said_wire(test.bound))
		// A variant is one of its union's values, so it satisfies what its union does, as a call's `T` would.
		case test.bound != nil: return satisfies(t.kind == .Variant ? named_type(t.info, t.args) : t, test.bound) == ""
		case: return types_equal(t, test.exact)
		}
	}
	return false
}

// Whether what's said in `file` is the program's own to answer for, rather than a library's.
is_users :: proc(file: ^Source_File) -> bool {
	if file == nil || (c.prelude != nil && file == c.prelude.file) do return false
	for pkg in c.packages {
		if pkg.file == file do return pkg.lib == nil && pkg.project == c.root.project
	}
	return file == c.root.file
}

// A function made for some types, named as the program would write it: `sums.total<User>`.
instance_label :: proc(f: ^Fn_Info, types: []^Type) -> string {
	label := strings.builder_make()
	if f.owner != nil do fmt.sbprintf(&label, "%s.", f.owner.name)
	else if f.pkg != nil && f.pkg != c.root && f.library != "prelude" do fmt.sbprintf(&label, "%s.", f.pkg.name)
	strings.write_string(&label, f.name)
	if len(types) > 0 {
		strings.write_byte(&label, '<')
		for t, i in types {
			if i > 0 do strings.write_string(&label, ", ")
			strings.write_string(&label, type_name(t))
		}
		strings.write_byte(&label, '>')
	}
	return strings.to_string(label)
}

// A variant is its union everywhere in C, but a template made for one reads that variant's fields, so each variant gets its own instance.
variant_suffix :: proc(t: ^Type) -> string {
	t := prune(t)
	return fmt.tprintf(".%s", t.info.variants[t.variant].name) if t.kind == .Variant else ""
}

// The template `f` made for `types`, once per set in the whole program. The code generator asks for it, since that's where a generic
// function's types are first known. `asked_in` and `at` say where, and `by` is the instance being generated then.
specialize :: proc(f: ^Fn_Info, types: []^Type, asked_in: ^Source_File, at: ^Expr, by: ^Instance) -> ^Specialization {
	key := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&key, "%p", f)
	for t in types do fmt.sbprintf(&key, ",%s%s", type_key(t), variant_part(f, t))
	// And for what a build worked out of the call's `comptime` arguments, if it did: every other call shares the one where its loops are loops.
	values: ^Comptime_Values
	if at != nil && len(f.decl.value_loops) > 0 {
		if call, ok := at.v.(Call); ok do values = call_values(call)
		if values != nil do fmt.sbprintf(&key, "|%s", values.key)
	}
	if made, ok := c.comptime.made[strings.to_string(key)]; ok do return made
	lab_door(.Checker)
	defer lab_door_close()
	sp := new(Specialization)
	sp.values = values
	// Stored before it's checked, so one that asks for itself finds it.
	c.comptime.made[strings.clone(strings.to_string(key))] = sp
	sp.template, sp.asked_in, sp.asked_by = f, asked_in, by
	if at != nil do sp.asked_at, sp.asked_end = at.pos, at.end

	saved_pkg, saved_file, saved_prelude, saved_binding := c.pkg, c.file, c.in_prelude, c.next_binding
	defer c.pkg, c.file, c.in_prelude, c.next_binding = saved_pkg, saved_file, saved_prelude, saved_binding
	// What the arms of the instance that asked for this one took its types as are that one's: this one asks for its own.
	saved_asked := c.asked_as
	c.asked_as = nil
	defer {
		delete(c.asked_as)
		c.asked_as = saved_asked
	}
	c.pkg = c.root // named as the program would write it
	sp.label = instance_label(f, types)
	c.pkg, c.file, c.in_prelude = f.pkg, f.pkg.file, f.library == "prelude"

	spec := new_clone(f^)
	spec.specialization = sp
	sp.f = spec
	before := len(c.file.diagnostics)
	// What's generated from a query is in a text of its own, and is about the query.
	source := c.file
	merged, is_merged := merged_sources[f.decl]
	if is_merged do source = merged
	spec.decl = tree_for_instance(source, f.decl)
	// And its positions are still in that text, which is what's read where checking looks at what was written.
	if is_merged do merged_sources[spec.decl] = merged
	spec.decl.written_at, spec.decl.is_generated = f.decl.written_at, f.decl.is_generated
	resize(&c.file.diagnostics, before)
	// Its `T` is a type variable bound to what it was made for, so checking finds that type, and a variant that was handed to it is its union again
	// at a call that asks, as anywhere.
	// A method of a generic type is made for its type's arguments too, which come first, as they do in a call's types.
	owner_params := made_with_owner(f) ? own_params(f) : nil
	held := len(owner_params)
	spec.tparams = make([]^Type, len(f.tparams))
	for p, i in f.tparams {
		c.next_var += 1
		spec.tparams[i] = new_clone(Type{kind = .Var, id = c.next_var, name = p.name, bound = held + i < len(types) ? types[held + i] : t_poison})
		if c := type_constraints(p); len(c) > 0 do type_extra_mut(spec.tparams[i]).constraints = c
	}
	if held > 0 {
		spec.owner_params = make([]^Type, held)
		for p, j in owner_params {
			// One the method names again is that same parameter.
			if at, refines := slice.linear_search(f.tparams, p); refines {
				spec.owner_params[j] = spec.tparams[at]
				continue
			}
			c.next_var += 1
			spec.owner_params[j] = new_clone(Type{kind = .Var, id = c.next_var, name = p.name, bound = j < len(types) ? types[j] : t_poison})
			if c := type_constraints(p); len(c) > 0 do type_extra_mut(spec.owner_params[j]).constraints = c
		}
	}
	from := slice.concatenate([][]^Type{owner_params, f.tparams})
	to := slice.concatenate([][]^Type{spec.owner_params[:held], spec.tparams})
	spec.params = slice.clone(f.params)
	for &p in spec.params do p.type = subst(p.type, from, to)
	if f.ret != nil do spec.ret = subst(f.ret, from, to)
	spec.state, spec.self_binding, spec.bindings, spec.analyzed, spec.borrow_state, spec.borrows = .Unchecked, nil, nil, false, .Unchecked, nil

	clear(&c.comptime.fields)
	clear(&c.comptime.unrolled)
	clear(&c.comptime.at_call)
	// Kept apart from what's been said already: a mistake is said once, so an earlier instance saying the same would hide it, and this
	// one has to know it went wrong all the same.
	said_before := c.file.diagnostics
	c.file.diagnostics = make([dynamic]Diagnostic)
	// `--time`'s figure for checking includes instances, which the code generator asks for.
	phase := enter_phase(.Check)
	c.comptime.dropped = false
	rules_before := len(pending_rules)
	check_fn_body(spec)
	// A local only an arm this instance left out uses isn't unused: the template's own check, which has every arm, says which are.
	if c.comptime.dropped do clear(&c.locals)
	settle_uses()
	// A value whose rule is of the template's types is asked about for these types, once code is generated, and said as this instance's is.
	// Only one in the body: a parameter's default is asked at each call that leaves it out.
	kept := rules_before
	for p in pending_rules[rules_before:] {
		body := spec.decl.body
		if body == nil || p.expr.pos.offset < body.pos.offset || p.expr.pos.offset >= body.end do continue
		pending_rules[kept] = p
		pending_rules[kept].made_in = sp
		kept += 1
	}
	resize(&pending_rules, kept)
	enter_phase(phase)
	for s, blocks in c.comptime.unrolled do lower_unrolled(s, blocks)
	clear(&c.comptime.unrolled)

	for d in c.file.diagnostics do append(&sp.said, placed(sp, d))
	c.file.diagnostics = said_before
	// What's wrong has been said and its code is never compiled, so it's generated as a function that does nothing.
	if len(sp.said) > 0 {
		empty := new(Block)
		empty.pos, empty.end, empty.close = spec.decl.body.pos, spec.decl.body.end, spec.decl.body.close
		spec.decl.body = empty
	}
	return sp
}

// What an instance said, with the instance and field it was for, and where. A library's is said at the program's call that led to it,
// back through any generic functions made on the way, and so is a type that a `match type` doesn't take.
@(private = "file")
placed :: proc(sp: ^Specialization, d: Diagnostic) -> Said_In {
	said := Said{d.pos.offset, d.message}
	field := ""
	if fields := c.comptime.fields[said]; len(fields) > 0 do field = fmt.aprintf(", %s", strings.join(fields, ", then "))
	join :: proc(help, more: string) -> string {return help == "" ? more : fmt.aprintf("%s %s", help, more)}
	out := d
	out.fix = {}
	out.related = make([dynamic]Related)
	for r in d.related do append(&out.related, Related{r.pos, r.end, r.label, r.file != nil ? r.file : c.file})
	// Code generated from a query is about the query, where the program's own text is: its positions are in text nobody can see, and
	// its name is one nobody wrote.
	if sp.template.decl.written_at != nil {
		file, at, end := sp.asked_in, sp.asked_at, sp.asked_end
		for by := sp.asked_by; by != nil && by.f.decl != nil && by.f.decl.written_at != nil; by = by.asked_by {
			file, at, end = by.asked_in, by.asked_at, by.asked_end
		}
		out.pos, out.end = at, end
		return Said_In{file, out}
	}
	if is_users(c.file) && !c.comptime.at_call[said] {
		out.help = join(d.help, fmt.aprintf("This is in `%s`%s.", sp.label, field))
		relate(&out, sp.asked_at, sp.asked_end, fmt.tprintf("`%s` is asked for here", sp.label), sp.asked_in)
		return Said_In{c.file, out}
	}
	file, at, end := sp.asked_in, sp.asked_at, sp.asked_end
	through := make([dynamic]string, context.temp_allocator)
	saved := c.pkg
	c.pkg = c.root // named as the program would, as `sp.label` is
	for by := sp.asked_by; !is_users(file) && by != nil; by = by.asked_by {
		// Names nobody writes, such as the prelude's `$writeJson` that `json.encode` goes through, mean nothing to the program.
		label := by.f.specialization != nil ? by.f.specialization.label : instance_label(by.f, by.to)
		if !strings.has_prefix(label, "$") && !strings.contains(label, ".$") do inject_at(&through, 0, fmt.tprintf("`%s`", label))
		file, at, end = by.asked_in, by.asked_at, by.asked_end
	}
	c.pkg = saved
	if !is_users(file) {
		out.help = join(d.help, fmt.aprintf("This is in `%s`%s.", sp.label, field))
		return Said_In{c.file, out}
	}
	out.pos, out.end = at, end
	way := len(through) > 0 ? fmt.tprintf(" through %s", strings.join(through[:], ", then ")) : ""
	// A call inside another instance, as `ser(f.get(value))` in `ser<Inner>`, is that instance's: it's what says which type was asked for,
	// and where the program asked for it.
	if len(through) == 0 && sp.asked_by != nil {
		callers := make([dynamic]string, context.temp_allocator)
		outermost, outermost_label := (^Instance)(nil), ""
		c.pkg = c.root
		for by := sp.asked_by; by != nil; by = by.asked_by {
			label := by.f.specialization != nil ? by.f.specialization.label : instance_label(by.f, by.to)
			if strings.has_prefix(label, "$") || strings.contains(label, ".$") || label == "main" do continue
			append(&callers, fmt.tprintf("`%s`", label))
			if is_users(by.asked_in) && by.asked_end > 0 do outermost, outermost_label = by, label
		}
		c.pkg = saved
		if len(callers) > 0 do way = fmt.tprintf(" in %s", strings.join(callers[:], ", made for one in "))
		if outermost != nil do relate(&out, outermost.asked_at, outermost.asked_end, fmt.tprintf("`%s` is asked for here", outermost_label), outermost.asked_in)
	}
	out.help = join(d.help, fmt.aprintf("This is in `%s`%s, made for this call%s.", sp.label, field, way))
	relate(&out, d.pos, d.end, fmt.tprintf("here, in `%s`", sp.label), c.file)
	return Said_In{file, out}
}

// Says something of an instance once it's been checked, as what it said while it was is said: a library's at the program's call.
report_in_instance :: proc(sp: ^Specialization, pos: Pos, end: int, message, help: string) {
	saved_pkg, saved_file := c.pkg, c.file
	defer c.pkg, c.file = saved_pkg, saved_file
	c.pkg, c.file = sp.template.pkg, sp.template.pkg.file
	s := placed(sp, Diagnostic{pos = pos, end = end, message = message, help = help})
	if d := report(s.file, s.d.pos, s.d.end, s.d.message, s.d.help); d != nil do d.related = s.d.related
}

// The `inline for` a literal is made of, if it is: see `Each`.
each_of :: proc(e: ^Expr) -> ^Each {
	if e == nil do return nil
	lit, is_lit := e.v.(Record_Lit)
	if !is_lit || len(lit.fields) != 1 do return nil
	return lit.fields[0].each
}

// What an `inline for` where values go is over, or nil once it's been said why it can't be: a type's fields, in a function.
@(private = "file")
each_over :: proc(each: ^Each) -> (written: ^Type_Expr, t: ^Type) {
	in_template(each.pos, each.pos.offset + len("inline"), "an `inline for`")
	over: Comptime_Over
	written, over = comptime_header(each.iterable)
	if written == nil || over != .Fields {
		keep_said(report(c.file, each.iterable.pos, each.iterable.end, "an `inline for` where a value goes is over a type's fields", "Write `inline for f in fieldsOf<T>() { ... }`. For a union's variants, use a loop of its own: `inline for v in variantsOf<U>() { ... }`."))
		return nil, t_poison
	}
	t = prune(resolve_type(written, c.type_params))
	if c.in_fn == nil do return nil, t
	if t.kind != .Param && t.kind != .Poison {
		if problem, help := comptime_problem(t, .Fields); problem != "" {
			report(c.file, written.pos, written.end, problem, help)
			return nil, t_poison
		}
	}
	return written, t
}

// The template's own check of the value, for every field at once: what it says is forgotten except what's about how it's written.
@(private = "file")
check_each_as_written :: proc(each: ^Each, value: ^Expr, t: ^Type) {
	mark := mark_body()
	push_scope()
	if each.index_name != "" {
		i := declare(each.index_name, t_int, false, each.index_pos, each.index_pos.offset + len(each.index_name))
		i.used = true
		c.bindings[rawptr(uintptr(each) + 2)] = i
	}
	b := declare(each.name, t_poison, false, each.name_pos, each.name_pos.offset + len(each.name))
	b.comptime = new_clone(Comptime_Binding{abstract = true, owner = t})
	b.used = true
	c.bindings[each] = b
	check_expr(value, nil)
	pop_scope()
	said: map[Said]bool
	forget_body(mark, value.pos.offset, value.end, &said, undo = false)
}

// An instance's: the value parsed again and checked for each field, with that field's `f`, and against `wanted` where the field's own type
// is what it has to be.
@(private = "file")
each_values :: proc(each: ^Each, value: ^Expr, t: ^Type, fields: []Field, fit: bool) -> (values: []^Expr, types: []^Type) {
	values, types = make([]^Expr, len(fields)), make([]^Type, len(fields))
	for field, k in fields {
		pass := reparse_expr(c.file, value)
		push_scope()
		if each.index_name != "" {
			i := declare(each.index_name, t_int, false, each.index_pos, each.index_pos.offset + len(each.index_name))
			i.used = true
			i.comptime = new_clone(Comptime_Binding{is_index = true, index = k})
		}
		b := declare(each.name, t_poison, false, each.name_pos, each.name_pos.offset + len(each.name))
		b.used = true
		b.comptime = new_clone(Comptime_Binding{index = k, field = field, owner = t})
		before := len(c.file.diagnostics)
		types[k] = check_expr(pass, fit ? field.type : nil)
		if fit do coerce(types[k], field.type, pass, fmt.tprintf("the field `%s`", field.name))
		pop_scope()
		label := fmt.aprintf("field `%s`", field.name)
		for d in c.file.diagnostics[before:] {
			key := Said{d.pos.offset, d.message}
			c.comptime.fields[key] = slice.concatenate([][]string{{label}, c.comptime.fields[key]})
		}
		values[k] = pass
	}
	return
}

// `T { inline for f in fieldsOf<T>() { f: value } }`: a `T` with each field given by the same expression, which is checked for each as the
// body of an `inline for` is. In an instance it becomes the literal with every field written out, so nothing after the checker sees it.
check_each :: proc(e: ^Expr, v: Record_Lit, each: ^Each) -> ^Type {
	value := v.fields[0].value
	if each.held {
		check_each_as_written(each, value, t_poison)
		keep_said(report(c.file, e.pos, e.end, "a value for each field has to be given a name, as it isn't one value", "Write `let parts = (inline for f in fieldsOf<T>() { ... })`, and read each as `parts[i]` in a later `inline for i, f in fieldsOf<T>()`."))
		return t_poison
	}
	written, t := each_over(each)
	if written == nil {
		check_each_as_written(each, value, t_poison)
		return t_poison
	}
	// The record that's made is the one whose fields are gone over, and it says so twice, as a literal and a loop each say theirs.
	if v.target != nil && v.target.end <= len(checked_text()) && written.end <= len(checked_text()) {
		made, over := checked_text()[v.target.pos.offset:v.target.end], checked_text()[written.pos.offset:written.end]
		if made != over {
			said := report(c.file, v.target.pos, v.target.end, fmt.tprintf("this makes a `%s` from the fields of `%s`", made, over), fmt.tprintf("Go over the fields of what's made: `%s {{ inline for %s in fieldsOf<%s>() {{ ... }} }}`.", over, each.name, over))
			keep_said(said)
			check_each_as_written(each, value, t)
			return t_poison
		}
	}
	// Through a type parameter, which type it is, and so whether it has a rule, isn't known where it's checked, so it always asks, and is `Ok`
	// for a type without one. A type with a rule that's made a field at a time is made of values that aren't written out.
	asks := names_type_param(v.target) || (t.kind == .Named && rule_of(t.info) != nil && !rule_skipped())
	if c.in_fn == nil || c.in_fn.specialization == nil || t.kind == .Param || t.kind == .Poison {
		check_each_as_written(each, value, t)
		return asks && t.kind != .Poison ? asked(t) : t
	}
	check_may_create(t.info, v.target.pos, v.target.end)
	fields := fields_of(t)
	values, _ := each_values(each, value, t, fields, true)
	// A type of one value is made by calling it with what it holds, which asks its rule as `Age(n)` does.
	if t.kind == .Named && t.info.kind == .Distinct {
		append(&c.rewrites, Rewrite{e, e^})
		e.v = Call{callee = v.target, args = slice.clone([]Call_Arg{{pos = values[0].pos, value = values[0]}})}
		e.res = new_res(Res_Conversion_Data{t.info, t.args})
		if rule_of(t.info) != nil && !rule_skipped() {
			(&e.v.(Call)).asks = true
			return asked(t)
		}
		if asks do return made_ok(e, t)
		return t
	}
	built := make([dynamic]Record_Field, 0, len(fields))
	for field, k in fields do append(&built, Record_Field{name = field.name, pos = values[k].pos, end = values[k].end, value = values[k]})
	// What `fieldsOf` left out, a library's own fields, have their defaults, as they would in a literal that left them out. One without can't be made here.
	if t.kind == .Named do for f in t.info.fields {
		if !library_own_field(t.info, f.name) do continue
		if f.default == nil || !check_field_default(f, t.info.params) {
			keep_said(report(c.file, e.pos, e.end, fmt.tprintf("a `%s` can't be made a field at a time here, as `%s` is its library's own", type_name(t), f.name), "Make it as the library says to, with what it gives for making one."))
			continue
		}
		append(&built, Record_Field{name = f.name, pos = f.default.pos, end = f.default.end, value = f.default, from_default = true})
	}
	out := built[:]
	append(&c.rewrites, Rewrite{e, e^})
	variant := t.kind == .Variant ? t.variant : -1
	// A variant that holds what it holds without names is made by calling it, with the values in their order, which is the fields'.
	if variant >= 0 && len(t.info.variants[variant].payload) > 0 {
		args := make([]Call_Arg, len(values))
		for value, k in values do args[k] = Call_Arg{pos = value.pos, value = value}
		e.v = Call{callee = v.target, args = args}
		e.res = new_res(Res_Variant_Call_Data{t.info, variant, t.args, values})
		if asks do return made_ok(e, t)
		return t
	}
	// One with nothing in it is the one value it has, as `Shape.Dot` is, which nothing has to make.
	if variant >= 0 && len(fields) == 0 {
		e.v = Dot_Name{name = t.info.variants[variant].name}
		e.res = new_res(Res_Unit_Data{t.info, variant, t.args})
		if asks do return made_ok(e, t)
		return t
	}
	e.v = Record_Lit{target = v.target, fields = out, asks = asks}
	e.res = new_res(Res_Record_Data{t.info, variant, t.args})
	ask_type_bounds(e, t.info, t.args)
	if asks do return asked(t)
	if variant < 0 && rule_of(t.info) != nil do append(&c.rule_uses, Rule_Use{e, t.info, c.in_constant})
	return t
}

// Whether a literal's type is written as one of the function's type parameters, or its owner's.
@(private = "file")
names_type_param :: proc(target: ^Expr) -> bool {
	at := target
	if of, is_of := at.v.(Field_Expr); is_of && of.name == "of" do at = of.base
	id, is_ident := at.v.(Ident)
	if !is_ident || c.in_fn == nil || c.in_fn.decl == nil do return false
	for p in c.in_fn.decl.params do if p.name == id.name do return true
	if owner := c.in_fn.owner; owner != nil && owner.type_decl != nil {
		for p in owner.type_decl.params do if p.name == id.name do return true
	}
	return false
}

// `Ok(made)`, for what `.of` makes that has no rule to ask: a variant that holds its values by position.
@(private = "file")
made_ok :: proc(e: ^Expr, t: ^Type) -> ^Type {
	made := new_clone(e^)
	made.type = t
	result := asked(t)
	e.v = Call{callee = comptime_node(e, Ident{"Ok"}), args = slice.clone([]Call_Arg{{pos = e.pos, value = made}})}
	e.res = new_res(Res_Variant_Call_Data{result_info, 0, result.args, slice.clone([]^Expr{made})})
	return result
}

// `let parts = (inline for f in fieldsOf<T>() { value })`: a `let` for each field, with names nothing else can write, and `parts` standing
// for them all. They go where this statement was, which `check_block` sees to, so each is a local like any other from then on.
check_held_let :: proc(s: ^Stmt, v: Let_Stmt, each: ^Each) {
	value := v.value.v.(Record_Lit).fields[0].value
	held := new(Held_Values)
	written, t := each_over(each)
	held.is_var = v.is_var
	if v.type != nil || v.otherwise != nil {
		keep_said(report(c.file, s.pos, v.name_end, "a value for each field is kept as it is: a plain `let` or `var`, with no type and no `else`", fmt.tprintf("Write `let %s = (inline for ...)`. Each value has its own type, which is whatever the expression gives for that field.", v.name)))
	}
	template := written == nil || c.in_fn == nil || c.in_fn.specialization == nil || t.kind == .Param || t.kind == .Poison
	if template {
		check_each_as_written(each, value, t)
		held.abstract = true
	} else {
		fields := fields_of(t)
		values, types := each_values(each, value, t, fields, false)
		held.of = t
		held.each = make([]^Binding, len(fields))
		lets := make([]^Stmt, len(fields))
		for field, k in fields {
			type := types[k]
			if prune(type).kind == .Void {
				report(c.file, values[k].pos, values[k].end, fmt.tprintf("this doesn't produce a value, so `%s` would hold nothing for the field `%s`", v.name, field.name))
				type = t_poison
			}
			name := fmt.aprintf("$%s_%s", v.name, field.name)
			b := declare(name, type, v.is_var, v.name_pos, v.name_end)
			b.used = true
			lets[k] = new(Stmt)
			lets[k].pos, lets[k].end = s.pos, s.end
			lets[k].v = Let_Stmt{name = name, name_pos = v.name_pos, name_end = v.name_end, is_var = v.is_var, value = values[k]}
			c.bindings[lets[k]] = b
			append(&c.lets, b)
			held.each[k] = b
		}
		// With no fields there's nothing to keep, and the statement is none.
		c.comptime.in_place, c.comptime.put_in_place = lets, true
	}
	whole := declare(v.name, t_poison, false, v.name_pos, v.name_end)
	whole.each_held = held
	// Whether it's read is the template's to say, as a type with no fields reads none of it.
	if !template do whole.used = true
	c.bindings[s] = whole
}

// `parts` in `parts[i]`, as long as nothing nearer has that name.
held_binding_of :: proc(e: ^Expr) -> ^Binding {
	name, is_name := e.v.(Ident)
	if !is_name do return nil
	b := lookup(name.name)
	return b if b != nil && b.each_held != nil else nil
}

// `parts[i]`, with `i` an `inline for`'s position: the local for that field, which has to be a field of the type the values were made for.
held_value :: proc(e: ^Expr, v: Index_Expr, b: ^Binding) -> ^Type {
	b.used = true
	v.base.res, v.base.type = Res_Local{b}, t_poison
	help := fmt.tprintf("Read it in an `inline for i, f in fieldsOf<T>()` over the same type, as `%s[i]`.", b.name)
	index: ^Binding
	if name, is_name := v.index.v.(Ident); is_name {
		if found := lookup(name.name); found != nil && found.comptime != nil && found.comptime.is_index do index = found
	}
	if index == nil {
		if at, is_ident := v.index.v.(Ident); is_ident {
			if found := lookup(at.name); found != nil && found.type == t_int && b.each_held.abstract {
				// The template's own check, where the position is every position at once.
				found.used = true
				v.index.res, v.index.type = Res_Local{found}, t_int
				return t_poison
			}
		}
		check_expr(v.index, nil)
		keep_said(report(c.file, v.index.pos, v.index.end, fmt.tprintf("`%s` holds a value for each field, and which one is said by an `inline for`'s position", b.name), help))
		return t_poison
	}
	index.used = true
	if b.each_held.abstract do return t_poison
	// The position's own loop is over some type's fields, and these are the values of one type's.
	owner: ^Type
	for s := c.scope; s != nil && owner == nil; s = s.parent {
		for n in s.bindings {
			other := n.binding
			if other != nil && other.comptime != nil && !other.comptime.is_index && !other.comptime.is_variant && other.comptime.index == index.comptime.index && other.comptime.owner != nil do owner = other.comptime.owner
		}
	}
	if index.comptime.index >= len(b.each_held.each) || (owner != nil && !types_equal(owner, b.each_held.of)) {
		report(c.file, v.index.pos, v.index.end, fmt.tprintf("`%s` holds a value for each field of `%s`, and this position is in another type's fields", b.name, type_name(b.each_held.of)), help)
		return t_poison
	}
	local := b.each_held.each[index.comptime.index]
	local.used = true
	append(&c.rewrites, Rewrite{e, e^})
	e.v, e.res = Ident{local.name}, Res_Local{local}
	return local.type
}

// `parts` on its own, which isn't a value.
held_alone :: proc(e: ^Expr, b: ^Binding) -> ^Type {
	b.used = true
	e.res = Res_Local{b}
	keep_said(report(c.file, e.pos, e.end, fmt.tprintf("`%s` holds a value for each field, so it isn't one value to pass or return", b.name), fmt.tprintf("Read each in an `inline for i, f in fieldsOf<T>()`, as `%s[i]`.", b.name)))
	return t_poison
}

// `f.Type` where a type goes: the type of the field a pass is about, so a function can be asked for it where no value says which, as
// `read<f.Type>(text)` is. `v.Type` is a variant's own type, which `fieldsOf` and a literal take.
comptime_type :: proc(te: ^Type_Expr, v: Type_Name, b: ^Binding) -> ^Type {
	b.used = true
	if b.comptime.abstract do c.comptime.typed_by[te] = b
	if len(v.args) > 0 do keep_said(report(c.file, te.pos, te.end, fmt.tprintf("`%s.Type` is a whole type already, so it takes nothing in `<>`", b.name)))
	if b.comptime.abstract do return t_poison
	if b.comptime.is_variant do return variant_of(b)
	return taken_apart(b.comptime.field.type)
}
