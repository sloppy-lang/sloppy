package sloppy

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

// `@NewOrder.lines[2].productId`: a place in a request, written out where it's used, and checked there against the types it goes through. A
// step is `.field` or `[index]`, and goes the way the type is on the wire, as that's what a client sees: `type Stay: Marshal<StayOnWire>` has
// `StayOnWire`'s fields, a view has its keys, and a union has `type` and every field any of its variants has. `@.lines[2]` takes where it
// starts from what's expected, as `.Draft` does. Nothing is made for a type ahead of time, so a program that writes no path pays nothing for
// them. Checking makes it the `FieldPath` literal it means, `FieldPath { $steps: [$Step.Field("lines"), $Step.Index(2), ...] }`, and keeps
// what was written in that literal's `path`, for the editor. A path is a constant, as a top-level `let` is, so the literal is marked `constant`:
// one with no step worked out when the program runs is laid out once, and making it allocates nothing (see `gen_record`).

// What a path can do once it's got to a type.
@(private = "file")
Path_Into :: enum {
	Fields, // go into a field
	List, // take an item
	Tuple, // take a part, by a position written out
	Map, // take a key
	Value, // nothing: it's one value on the wire
	Refused, // nothing, as it isn't on the wire at all
	Unknown, // what a generic type holds, not known yet
	Param, // a type parameter, which could be anything
	Poison,
}

@(private = "file")
Path_Place :: struct {
	into: Path_Into,
	info: ^Named_Info, // what the fields are declared in: the record, the view or the union, as it is on the wire
	args: []^Type,
	item: ^Type, // a list's or a map's
	key:  ^Type, // a map's
	why:  string, // for `Value` and `Refused`, said after the type's name
}

// Where a path can go from `t`. A type that's on the wire as something else is that, so `Stay` is its `StayOnWire`.
@(private = "file")
place_at :: proc(t: ^Type, depth := 0) -> Path_Place {
	t := prune(t)
	if depth > 16 do return {into = .Value, why = "is encoded as itself, too many times over"}
	#partial switch t.kind {
	case .Poison:
		return {into = .Poison}
	case .Var:
		if t.literal != .None do return {into = .Value, why = "is encoded as one value"}
		return {into = .Unknown}
	case .Param:
		return {into = .Param}
	case .Prim:
		return {into = .Value, why = "is encoded as one value"}
	case .Fn:
		return {into = .Refused, why = "is a function, which isn't encoded"}
	case .Named:
		info := t.info
		if info == option_info || is_change(info) do return place_at(t.args[0], depth + 1)
		if info == list_info do return {into = .List, item = t.args[0]}
		// A list of its parts on the wire, so a decoder's problem inside one is at `[1]`, as a list's is.
		if info.is_tuple do return {into = .Tuple, info = info, args = t.args}
		if info.is_prelude && info.name == "Map" do return {into = .Map, key = t.args[0], item = t.args[1]}
		if info.is_prelude && info.name == "Set" do return {into = .Value, why = "is encoded as a list with no order, so it has no item to name"}
		if info.is_prelude || info.type_decl == nil do return {into = .Value, why = "is encoded as one value"}
		if wire := marshal_wire_type(info); wire != nil do return place_at(subst(wire, info.params, t.args), depth + 1)
		switch {
		case info.is_opaque:
			return {into = .Refused, why = "is opaque, so only its package knows what's inside it, and it's encoded as one value"}
		case info.is_mutable:
			return {into = .Refused, why = "is a `mutable type`, which can't be encoded yet"}
		case info.database != nil || info.type_decl.is_test || info.kind == .Interface || info.kind == .Foreign:
			return {into = .Refused, why = "has no encoded form"}
		case "marshal" in info.methods || "unmarshal" in info.methods:
			return {into = .Value, why = "has a `marshal` of its own, so it's encoded as one value"}
		}
		#partial switch info.kind {
		case .Record:
			return {into = .Fields, info = info, args = t.args}
		case .Union:
			for v in info.variants do if len(v.fields) > 0 || len(v.payload) > 0 do return {into = .Fields, info = info, args = t.args}
			return {into = .Value, why = "is encoded as one of its names"}
		case .Distinct:
			if info.base == nil do return {into = .Value, why = "is encoded as one value"}
			inner := place_at(subst(info.base, info.params, t.args), depth + 1)
			if inner.into == .Value do inner.why = "is encoded as one value"
			return inner
		}
	}
	return {into = .Value, why = "is encoded as one value"}
}

// `FieldChange<T>` and `NestedChange<T>`, which are what they change, or absent.
@(private = "file")
is_change :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && (info.name == "FieldChange" || info.name == "NestedChange")
}

// What a path leads to is what's there, as if it were set: `billing: Address?` is an `Address`, which is what an `Address`'s problems go under.
@(private = "file")
held_at :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	for t.kind == .Named && len(t.args) > 0 && (t.info == option_info || is_change(t.info)) do t = prune(t.args[0])
	return t
}

// A step as it goes into the `FieldPath`.
@(private = "file")
Step_Kind :: enum {
	Field, // by the program's name, which a format respells
	Key, // as it's spelled on the wire, which no format respells: a view's `"user-id" = userId`
	Tag, // a union's `type`, which a format can call something else
	Index,
	Map_Key,
}

@(private = "file")
Walked :: struct {
	kind: Step_Kind,
	text: string,
}

// The methods a `FieldPath` has, which follow a path as `.under(...)` does.
path_methods :: proc() -> []string {
	out := make([dynamic]string, context.temp_allocator)
	for name in c.prelude.types["FieldPath"].methods do if !is_internal_name(name) do append(&out, name)
	slice.sort(out[:])
	return out[:]
}

check_path :: proc(e: ^Expr, v: Path_Expr, expected: ^Type) -> ^Type {
	v := v
	path_info := c.prelude.types["FieldPath"]
	want_root: ^Type
	if expected != nil {
		x := prune(expected)
		if x.kind == .Named && x.info == option_info do x = prune(x.args[0])
		if x.kind == .Named && len(x.args) == 2 && x.info.is_prelude && (x.info == path_info || x.info.name == "Located") do want_root = prune(x.args[0])
	}
	root: ^Type
	if v.root != nil {
		root = path_root(e, &v)
		if root == nil do return t_poison
		if want_root != nil {
			hint(root, want_root)
			r, w := prune(root), prune(want_root)
			if r.kind == .Named && w.kind == .Named && (r.info != w.info || (!has_unknown(r) && !has_unknown(w) && !types_equal(r, w))) {
				start := qualified_name(w.info)
				report(c.file, e.pos, e.end, fmt.tprintf("this is a place in `%s`, and what goes here is one in `%s`", place_name(r), type_name(w)), fmt.tprintf("Start from `@%s`, or write `@.` and let this say where it starts. What's been found by its place in `%s` goes where a `%s` holds one, with `.under(@%s. ...)`.", start, place_name(r), type_name(w), start))
				for s in v.steps do if s.index != nil do check_expr(s.index, nil)
				return t_poison
			}
		}
	} else {
		unknown := want_root == nil || (want_root.kind == .Var && want_root.literal == .None)
		if found, known := c.path_roots[e]; unknown && known {
			// An earlier pass of this body found what it starts from further on, as `problems.add(@.total, ...)` with `problems` settled at its `return`.
			want_root, unknown = reopened(found), false
		}
		if unknown {
			first := v.steps[0]
			if first.name != "" && is_completing(first.name) do return t_poison
			for s in v.steps do if s.index != nil do check_expr(s.index, nil)
			if c.can_pass_again {
				// Waits to see whether what it's given to is settled later in the body, which is then checked again: see `settle_open_paths`.
				types := make([]^Type, 2)
				types[0], types[1] = want_root if want_root != nil else fresh_var(), fresh_var()
				append(&c.open_paths, e)
				return named_type(path_info, types)
			}
			unrooted(e)
			return t_poison
		}
		root = want_root
	}
	if !path_starts(e, root) {
		for s in v.steps do if s.index != nil do check_expr(s.index, nil)
		return t_poison
	}

	// Each step, against what's there.
	walked := make([]Walked, len(v.steps))
	held := held_at(root)
	steps := make([]Path_Step, len(v.steps))
	copy(steps, v.steps)
	path_ends := "" // set when a step leads somewhere that's only a place, as a field two variants give different types
	failed := false
	for &s, i in steps {
		if failed {
			if s.index != nil do check_expr(s.index, nil)
			continue
		}
		if path_ends != "" {
			if s.index != nil do check_expr(s.index, nil)
			report(c.file, s.pos, s.end, fmt.tprintf("this path ends at `%s`, so it has no `%s`", steps[i - 1].name, s.name != "" ? s.name : "[...]"), path_ends)
			failed = true
			continue
		}
		place := place_at(held)
		if s.index != nil {
			#partial switch place.into {
			case .List:
				walked[i].kind = .Index
				held = held_at(place.item)
				continue
			case .Map:
				walked[i].kind = .Map_Key
				held = held_at(place.item)
				continue
			case .Tuple:
				part, ok := tuple_part(s, place)
				if !ok {
					check_expr(s.index, nil)
					failed = true
					continue
				}
				walked[i].kind = .Index
				held = held_at(part)
				continue
			}
			check_expr(s.index, nil)
			failed = true
			step_refused(s, place, held, "[...]", e)
			continue
		}
		if place.into != .Fields {
			if is_completing(s.name) {
				offer_path_methods(1)
				return t_poison
			}
			failed = true
			if slice.contains(path_methods(), s.name) {
				report(c.file, s.pos, s.end, fmt.tprintf("`%s` is a path's own method, so it's called, as in `.%s(...)`", s.name, s.name), "A step names a field, or an item in brackets, and the path ends before a method's `(`.")
				continue
			}
			step_refused(s, place, held, s.name, e)
			continue
		}
		found, ok := step_field(&s, &walked[i], place, &path_ends)
		if !ok {
			failed = true
			continue
		}
		held = held_at(found)
	}
	if failed do return t_poison

	// What it means, built as a `FieldPath` literal, and checked as one: an index there is checked as `$Step.Index` takes it.
	items := make([]^Expr, len(steps))
	for s, i in steps {
		w := walked[i]
		switch w.kind {
		case .Field, .Key:
			segments := make([]string, 1)
			segments[0] = w.text
			args := make([]Call_Arg, 1)
			args[0] = Call_Arg{value = path_node(s.pos, s.end, String_Lit{segments = segments})}
			items[i] = path_node(s.pos, s.end, Call{callee = step_variant(s, w.kind == .Field ? "Field" : "Key"), args = args})
		case .Tag:
			items[i] = step_variant(s, "Tag")
		case .Index:
			args := make([]Call_Arg, 1)
			args[0] = Call_Arg{value = s.index}
			items[i] = path_node(s.pos, s.end, Call{callee = step_variant(s, "Index"), args = args})
		case .Map_Key:
			args := make([]Call_Arg, 1)
			args[0] = Call_Arg{value = s.index}
			items[i] = path_node(s.pos, s.end, Call{callee = path_node(s.pos, s.end, Ident{"$keyStep"}), args = args})
		}
	}
	fields := make([]Record_Field, 1)
	fields[0] = Record_Field{name = "$steps", pos = e.pos, end = e.end, value = path_node(e.pos, e.end, List_Lit{items = items})}
	kept := new(Path_Expr)
	kept^ = v
	kept.steps = steps
	types := make([]^Type, 2)
	types[0], types[1] = root, held
	want := named_type(path_info, types)
	append(&c.rewrites, Rewrite{e, e^})
	e.v, e.res = Record_Lit{target = path_node(e.pos, e.pos.offset + 1, Ident{"FieldPath"}), fields = fields, known = path_info, extra = record_lit_extra(path = kept), constant = true}, nil
	said := len(c.file.diagnostics)
	check_expr(e, want)
	// A list's position is what `$Step.Index` is given, which nobody wrote, so what's said about it is said of the position.
	for &d in c.file.diagnostics[said:] {
		for s, i in steps {
			if walked[i].kind == .Index && d.pos.offset == s.index.pos.offset && strings.has_prefix(d.message, "the argument `value`: ") {
				d.message = fmt.aprintf("a list's position: %s", strings.trim_prefix(d.message, "the argument `value`: "))
			}
		}
	}

	// A map's key has to be what the map is keyed by, which `$keyStep` alone doesn't ask.
	at := root
	for s, i in steps {
		if walked[i].kind == .Map_Key {
			place := place_at(at)
			if place.into == .Map && s.index.type != nil do coerce(s.index.type, place.key, s.index, "a key of this map")
		}
		at = step_type(at, s, walked[i])
	}
	// The path so far at each step, which is what hover shows on that step's name.
	so_far := root
	for &s, i in kept.steps {
		so_far = step_type(so_far, s, walked[i])
		types := make([]^Type, 2)
		types[0], types[1] = root, held_at(so_far)
		s.so_far = path_node(e.pos, s.end, Ident{})
		s.so_far.type = named_type(path_info, types)
	}
	return want
}

// What one step leads to, as `check_path` already found it could.
@(private = "file")
step_type :: proc(t: ^Type, s: Path_Step, w: Walked) -> ^Type {
	place := place_at(held_at(t))
	switch w.kind {
	case .Index, .Map_Key:
		if place.into == .Tuple {
			part, _ := tuple_part(s, place, quiet = true)
			return part
		}
		return place.item
	case .Tag:
		return t_string
	case .Field, .Key:
		if place.into != .Fields do return t_poison
		if found, ok := field_in(place, s.name); ok do return found
		return named_type(place.info, place.args)
	}
	return t_poison
}

// The type of a tuple's part at `[n]`, where `n` is written out, since each part has a type of its own.
@(private = "file")
tuple_part :: proc(s: Path_Step, place: Path_Place, quiet := false) -> (^Type, bool) {
	count := len(place.info.fields)
	lit, is_int := s.index.v.(Int_Lit)
	n, parsed := strconv.parse_int(is_int ? lit.text : "")
	if !parsed || n < 0 || n >= count {
		if !quiet do report(c.file, s.pos, s.end, fmt.tprintf("a tuple's part is named by its position written out, and this one has `[0]` to `[%d]`", count - 1), "Write the position as a number, as in `[1]`.")
		return nil, false
	}
	return subst(place.info.fields[n].type, place.info.params, place.args), true
}

@(private = "file")
path_node :: proc(pos: Pos, end: int, v: Expr_Variant) -> ^Expr {
	e := new(Expr)
	e.pos, e.end, e.v = pos, end, v
	return e
}

@(private = "file")
step_variant :: proc(s: Path_Step, name: string) -> ^Expr {
	return path_node(s.pos, s.end, Field_Expr{base = path_node(s.pos, s.end, Ident{"$Step"}), name = name, name_pos = s.pos, name_end = s.end})
}

// The type a field is in a type that goes field by field, with what that's given. Every variant of a union that has it has to agree, or it's
// only a place.
@(private = "file")
field_in :: proc(place: Path_Place, name: string) -> (^Type, bool) {
	info := place.info
	if info.kind != .Union {
		for f in info.fields do if f.name == name do return subst(f.type, info.params, place.args), true
		return nil, false
	}
	if name == "type" do return t_string, true
	found: ^Type
	for v in info.variants {
		for f in v.fields {
			if f.name != name do continue
			t := subst(f.type, info.params, place.args)
			if found != nil && !types_equal(held_at(found), held_at(t)) do return named_type(info, place.args), true
			found = t
		}
		if name == "value" && len(v.payload) == 1 {
			t := subst(v.payload[0], info.params, place.args)
			if found != nil && !types_equal(held_at(found), held_at(t)) do return named_type(info, place.args), true
			found = t
		}
	}
	return found, found != nil
}

// A step that names a field, in what goes field by field.
@(private = "file")
step_field :: proc(s: ^Path_Step, w: ^Walked, place: Path_Place, path_ends: ^string) -> (^Type, bool) {
	info := place.info
	if is_completing(s.name) {
		offer_path_fields(place)
		offer_path_methods(1)
		return nil, false
	}
	whole := named_type(info, place.args)
	if info.kind == .Union && s.name == "type" {
		w.kind = .Tag
		s.owner = info
		return t_string, true
	}
	found, ok := field_in(place, s.name)
	if !ok {
		names := path_field_names(place)
		help := fmt.tprintf("It has `%s`.", strings.join(names, "`, `", context.temp_allocator))
		if close := closest_name(s.name, names); close != "" do help = fmt.tprintf("Did you mean `%s`?", close)
		if slice.contains(path_methods(), s.name) do help = fmt.tprintf("`%s` is a path's own method, so it's called, as in `.%s(...)`.", s.name, s.name)
		report(c.file, s.pos, s.end, fmt.tprintf("`%s` has no encoded field called `%s`, so there's no path to one", qualified_name(info), s.name), help)
		return nil, false
	}
	check_field_is_visible(whole, s.name, s.pos, s.end)
	s.owner = info
	w.kind, w.text = .Field, s.name
	if info.kind == .Union {
		for v, i in info.variants {
			has := s.name == "value" && len(v.payload) == 1
			for f in v.fields do has = has || f.name == s.name
			if has {
				s.variant = i
				break
			}
		}
		if t := prune(found); t.kind == .Named && t.info == info && !(s.name == "value" && union_value_is_itself(info, place.args)) {
			path_ends^ = fmt.tprintf("Its variants give `%s` different types, so the path names where it is, and not what's there.", s.name)
		}
		return found, true
	}
	// A view's key that isn't a name stays as it's written.
	if d := info.type_decl; d != nil {
		for f in d.fields {
			if f.name == s.name && f.wire != "" do w.kind, w.text = .Key, f.wire
		}
	}
	return found, true
}

// Whether a union's one-value variant holds the union itself, which is a type and not a clash.
@(private = "file")
union_value_is_itself :: proc(info: ^Named_Info, args: []^Type) -> bool {
	for v in info.variants {
		if len(v.payload) != 1 do continue
		t := prune(subst(v.payload[0], info.params, args))
		if !(t.kind == .Named && t.info == info) do return false
	}
	return true
}

@(private = "file")
path_field_names :: proc(place: Path_Place) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	info := place.info
	if info.kind == .Union {
		append(&names, "type")
		for v in info.variants {
			for f in v.fields do if !slice.contains(names[:], f.name) do append(&names, f.name)
			if len(v.payload) == 1 && !slice.contains(names[:], "value") do append(&names, "value")
		}
	} else {
		for f in info.fields do append(&names, f.name)
	}
	return names[:]
}

@(private = "file")
offer_path_fields :: proc(place: Path_Place) {
	for name in path_field_names(place) {
		t, _ := field_in(place, name)
		offer_field(name, t, 0)
	}
}

@(private = "file")
offer_path_methods :: proc(rank: int) {
	info := c.prelude.types["FieldPath"]
	for name in path_methods() do offer_method(name, info.methods[name], rank)
}

// Says why a step can't go where it's written.
@(private = "file")
step_refused :: proc(s: Path_Step, place: Path_Place, held: ^Type, step: string, e: ^Expr) {
	shown := type_name(held)
	#partial switch place.into {
	case .Poison:
	case .Unknown:
		report(c.file, s.pos, s.end, fmt.tprintf("nothing says what this path goes through here, so it can't go into it with `%s`", step), "Write what the type it starts from holds, after the `@`, as in `@Page<Job>.items[0].title`.")
	case .Param:
		report(c.file, s.pos, s.end, fmt.tprintf("this path is at `%s`, which could be anything, so it has no `%s`", shown, step), fmt.tprintf("What's found in a `%s` goes here with `.under(...)`.", shown))
	case .List:
		report(c.file, s.pos, s.end, fmt.tprintf("this is the path to a whole list, which has no `%s`", step), fmt.tprintf("Say which item first, as in `%s[0].%s`.", written(new_expr_at(e.pos, s.pos.offset - 1, Ident{}), "@..."), step))
	case .Map:
		report(c.file, s.pos, s.end, fmt.tprintf("this is the path to a whole map, which has no `%s`", step), fmt.tprintf("Say which key first, as in `%s[key].%s`.", written(new_expr_at(e.pos, s.pos.offset - 1, Ident{}), "@..."), step))
	case .Tuple:
		report(c.file, s.pos, s.end, fmt.tprintf("this is the path to a whole tuple, which has no `%s`", step), fmt.tprintf("Say which part first, as in `%s[0].%s`.", written(new_expr_at(e.pos, s.pos.offset - 1, Ident{}), "@..."), step))
	case .Fields:
		report(c.file, s.pos, s.end, fmt.tprintf("`[...]` takes a list's item, a tuple's part or a map's key, and this path is at `%s`, which has fields", shown), "Name a field with `.name`.")
	case:
		if step == "[...]" {
			report(c.file, s.pos, s.end, fmt.tprintf("`[...]` takes a list's item, a tuple's part or a map's key, and this path is at `%s`, which %s", shown, place.why))
		} else {
			report(c.file, s.pos, s.end, fmt.tprintf("this path ends at `%s`, which %s, so it has nothing called `%s`", shown, place.why, step), "End the path here. A path goes through encoded fields to a value, and a type with an encoding of its own, as `Marshal<string>`, is one value.")
		}
	}
}

// The type after `@`, as written. One that's generic can leave out what it's given, as in `@Page.total`, which is worked out from where the
// path goes as `List.empty()`'s is: checking the literal notes it for `settle_open_paths` until then. `@places.Address.city` names a package's type, which parsing couldn't tell from a
// field, so the first step moves into the root.
@(private = "file")
path_root :: proc(e: ^Expr, v: ^Path_Expr) -> ^Type {
	te := v.root
	name := te.v.(Type_Name)
	if len(name.parts) == 1 && len(name.args) == 0 && len(v.steps) > 0 && v.steps[0].name != "" {
		if pkg := qualifier_in_scope(name.parts[0], te.pos, te.end, true); pkg != nil && lookup(name.parts[0]) == nil {
			parts := make([]string, 2)
			parts[0], parts[1] = name.parts[0], v.steps[0].name
			moved := new(Type_Expr)
			moved.pos, moved.end, moved.v = te.pos, v.steps[0].end, Type_Name{parts = parts}
			te, name = moved, moved.v.(Type_Name)
			v.root = moved
			v.steps = v.steps[1:]
		}
	}
	params := type_params_in_scope()
	first := name.parts[0]
	if len(name.parts) == 1 {
		for p in params do if p.name == first && len(name.args) == 0 do return p
		if t, ok := c.prims[first]; ok && len(name.args) == 0 do return t
	}
	info: ^Named_Info
	if len(name.parts) == 2 {
		pkg := qualifier_in_scope(first, te.pos, te.pos.offset + len(first), true)
		if pkg != nil {
			if found, ok := pkg.types[name.parts[1]]; ok && found.is_pub {
				info = found
			} else if is_completing(name.parts[1]) {
				complete_package(pkg, types_only = true)
				return nil
			} else {
				report_no_member(pkg, name.parts[1], te.pos, te.end)
				return nil
			}
		}
	} else if found, ok := type_in_scope(first, te.pos, te.pos.offset + len(first), true); ok {
		info = found
	}
	if info == nil {
		if is_completing(first) {
			complete_types(te.pos, params)
			return nil
		}
		names := make([dynamic]string, context.temp_allocator)
		names_in_scope(&names, .Type, te.pos.offset)
		if help := import_hint(first, te.pos.offset, types_only = true); help != "" {
			if !already_hinted(first, te.pos.offset) do import_fix(report(c.file, te.pos, te.pos.offset + len(first), fmt.tprintf("there's no type called `%s`", first), help), first, te.pos.offset, types_only = true)
		} else if close := closest_name(first, names[:]); close != "" && len(v.steps) > 0 {
			report(c.file, te.pos, te.pos.offset + len(first), fmt.tprintf("there's no type called `%s`", first), fmt.tprintf("Did you mean `%s`?", close))
		} else {
			// `@Override` or `@deprecated`, out of habit.
			report(c.file, v.at, te.end, "Sloppy has no annotations", fmt.tprintf("Delete this. `@` starts a path into a type, and there's no type called `%s` here.", first))
		}
		return nil
	}
	if type_clashes(first, te.pos) do return nil
	if len(name.args) > 0 || len(info.params) == 0 || (info.type_decl != nil && info.type_decl.kind == .Alias) do return resolve_type(te, params)
	// What it holds is left out: each is worked out, unless it has a default.
	args := fresh_vars(len(info.params))
	for p, i in info.params {
		if info.type_decl != nil && i < len(info.type_decl.params) && info.type_decl.params[i].default != nil {
			saved_pkg, saved_file := enter_package(info.pkg)
			unify(args[i], resolve_type(info.type_decl.params[i].default, info.params))
			c.pkg, c.file = saved_pkg, saved_file
		}
		_ = p
	}
	return named_type(info, args)
}

// Whether a path can start at this type: one that has something inside it on the wire.
@(private = "file")
path_starts :: proc(e: ^Expr, root: ^Type) -> bool {
	place := place_at(root)
	at := e.pos
	end := e.end
	#partial switch place.into {
	case .Fields, .List, .Tuple, .Map, .Unknown:
		return true
	case .Poison:
		return false
	case .Param:
		report(c.file, at, end, fmt.tprintf("`%s` could be anything, so there's no path into it", type_name(root)), "Start the path at a type that's encoded field by field.")
	case:
		report(c.file, at, end, fmt.tprintf("`%s` %s, so there's no path into it", type_name(root), place.why), "Start the path at a type that's encoded field by field: a record, a union with fields, a view, a list or a map.")
	}
	return false
}

// A path whose root left out what it holds, where nothing settled that by the end of what it's in. What's unknown becomes poison, so a `let`
// that holds the path isn't a second error.
settle_open_paths :: proc() {
	// While completing, what's offered says what it's into as far as that's known.
	if completing.on do clear(&c.open_paths)
	for e in c.open_paths {
		if e.type == nil do continue
		// An `@.` that waited: what it was given to says now what it starts from, or nothing ever did.
		if _, waited := e.v.(Path_Expr); waited {
			root, _, _ := place_of(e.type)
			if root != nil && prune(root).kind == .Named && c.can_pass_again {
				c.path_roots[e] = prune(root)
				c.widenings += 1
			} else {
				unrooted(e)
			}
			poison_unknowns(e.type)
			continue
		}
		root, _, is_place := place_of(e.type)
		if !is_place || !has_unknown(root) || root.kind != .Named do continue
		info := root.info
		unknown := make([dynamic]string, context.temp_allocator)
		written := make([dynamic]string, context.temp_allocator)
		shown := make([dynamic]string, context.temp_allocator)
		for a, i in root.args {
			name := info.type_decl != nil && i < len(info.type_decl.params) ? info.type_decl.params[i].name : "T"
			if has_unknown(a) {
				append(&unknown, fmt.tprintf("`%s`", name))
				append(&written, name)
				append(&shown, "...")
			} else {
				append(&written, type_name(a))
				append(&shown, type_name(a))
			}
		}
		what := fmt.tprintf("%s<%s>", qualified_name(info), strings.join(written[:], ", ", context.temp_allocator))
		message := fmt.tprintf("can't infer what %s is in this path into `%s`, because nothing uses it in a way that says", strings.join(unknown[:], " or ", context.temp_allocator), what)
		help := fmt.tprintf("Write it after the `@`, as in `@%s<%s>`.", qualified_name(info), strings.join(shown[:], ", ", context.temp_allocator))
		report(c.file, e.pos, e.end, message, help)
		poison_unknowns(e.type)
	}
	clear(&c.open_paths)
}

// `@.total` where nothing says what it starts from.
@(private = "file")
unrooted :: proc(e: ^Expr) {
	v := e.v.(Path_Expr)
	first := v.steps[0]
	shown := written(new_expr_at(Pos{offset = first.pos.offset - 1}, e.end, Ident{}), "")
	report(c.file, e.pos, e.end, "nothing here says what this path starts from", fmt.tprintf("Write the type it goes into after the `@`, as in `@Order%s`.", shown))
}

// A root an earlier pass found, with what it left unknown open again, since the types that pass made are gone.
@(private = "file")
reopened :: proc(t: ^Type) -> ^Type {
	t := prune(t)
	if !has_unknown(t) do return t
	if t.kind != .Named do return fresh_var()
	args := make([]^Type, len(t.args))
	for a, i in t.args do args[i] = fresh_var() if has_unknown(a) else prune(a)
	return named_type(t.info, args)
}

// What a path starts from and leads to, for a `FieldPath<Root, T>`.
place_of :: proc(t: ^Type) -> (root, held: ^Type, ok: bool) {
	t := prune(t)
	if t.kind != .Named || !t.info.is_prelude || t.info.name != "FieldPath" || len(t.args) != 2 do return nil, nil, false
	return prune(t.args[0]), prune(t.args[1]), true
}

// A type a path is into, as an error says it: `Page` where what a `Page` holds isn't known yet, rather than `Page<_>`.
place_name :: proc(t: ^Type) -> string {
	t := prune(t)
	if t.kind == .Named && len(t.args) > 0 && has_unknown(t) do return qualified_name(t.info)
	return type_name(t)
}

// The error for something that isn't the wanted place, which is more useful than saying it doesn't implement an interface nobody wrote.
not_that_place :: proc(got, want: ^Type) -> (message, help: string) {
	root, held, is_place := place_of(got)
	want_root, want_held := prune(want.args[0]), prune(want.args[1])
	switch {
	case !is_place:
		message = fmt.tprintf("a path goes here, and this is `%s`", type_name(got))
		help = "A path is written with `@`, as `@NewOrder.lines[0].quantity`, or `@.lines[0].quantity` where what it goes to says where it starts."
	case want_root.kind != .Var && !types_equal(root, want_root):
		message = fmt.tprintf("this is a place in `%s`, and what goes here is one in `%s`", place_name(root), type_name(want_root))
		start := want_root.kind == .Named ? qualified_name(want_root.info) : type_name(want_root)
		help = fmt.tprintf("Start from `@%s`, or write `@.` and let this say where it starts. What's been found by its place in `%s` goes where a `%s` holds one, with `.under(@%s. ...)`.", start, place_name(root), type_name(want_root), start)
	case:
		message = fmt.tprintf("this path leads to `%s`, and what goes here is one that leads to `%s`", type_name(held), type_name(want_held))
		help = fmt.tprintf("`under` takes the place of what the problems were found in, which is `%s`.", type_name(want_held))
	}
	return
}

// A `FieldPath` asked for something it doesn't have: a field of a path held in a variable can't be reached that way. False for anything
// that isn't a path.
path_has_no_such :: proc(t: ^Type, name: string, pos: Pos, end: int) -> bool {
	root, held, is_place := place_of(t)
	if !is_place do return false
	if _, found := field_in_place(held, name); found {
		report(c.file, pos, end, fmt.tprintf("a `FieldPath` has no `%s`, as its steps are written in the path", name), fmt.tprintf("Write the whole path from the `@`, as `@%s. ...%s`, or put one into a `%s` under this one, with `@%s.%s.under(...)`.", place_name(root), name, type_name(held), type_name(held), name))
		return true
	}
	return false
}

// Whether what a path leads to has a field by this name.
@(private = "file")
field_in_place :: proc(t: ^Type, name: string) -> (^Type, bool) {
	place := place_at(t)
	if place.into != .Fields do return nil, false
	return field_in(place, name)
}

