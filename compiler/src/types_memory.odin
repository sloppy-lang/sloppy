package sloppy

// What a type's objects can hold: whether they can be on a cycle and how the collector traces them, and how they're marked as shared with
// another thread.

import "core:strings"

/*
Cycles. An immutable value can only hold what was made before it, so a cycle has to go through something changed after it was made: a `mutable` object, or a
captured `var`'s box, which only a closure can reach. The runtime's collector never looks at a type whose objects can't be on a cycle, and it costs nothing. One that
can gets a `trace_` beside its `drop_`, and an entry in a table the runtime looks them up in by `drop`. The table is only written out if there's a root: a mutable
type, or a box, that could be on a cycle. Roots are registered while alive, as where trial deletion starts.
*/

// What a value of this type holds, directly. What a closure, an interface or an erased value holds is only known at run time.
@(private = "file")
held_types :: proc(t: ^Type) -> []^Type {
	out := make([dynamic]^Type, context.temp_allocator)
	#partial switch t.kind {
	case .Set:
		append(&out, ..type_members(t))
	case .Named:
		info := t.info
		switch {
		case info.is_prelude && (info.name == "Channel" || info.name == "Scope" || info.name == "Weak"):
		// What's queued in a channel isn't traced, so it counts as held from outside, which can only keep something alive. A `Weak` keeps nothing alive.
		case info.kind == .Distinct:
			if info.base != nil do append(&out, subst(info.base, info.params, t.args))
		case info.is_prelude && info.name == "Atom":
			// It holds its cell as an erased value, which is an `$AtomCell<T>`.
			cell := new(Type)
			cell.kind, cell.info, cell.args = .Named, info.pkg.types["$AtomCell"], t.args
			append(&out, cell)
		case is_list(info) || is_table(info):
			append(&out, ..t.args)
		case info.kind == .Record:
			for f in info.fields do append(&out, subst(f.type, info.params, t.args))
		case info.kind == .Union:
			for v in info.variants {
				for f in v.fields do append(&out, subst(f.type, info.params, t.args))
				for p in v.payload do append(&out, subst(p, info.params, t.args))
			}
		}
	}
	return out[:]
}

@(private = "file")
holds_anything :: proc(t: ^Type) -> bool {
	return t.kind == .Fn || t.kind == .Named && (t.info.kind == .Interface || t.info.is_prelude && t.info.name == "$Erased")
}

@(private = "file")
reachable :: proc(t: ^Type) -> map[string]^Type {
	key := type_key(t)
	if known, ok := g.reachable[key]; ok do return known
	key = strings.clone(key)
	seen := make(map[string]^Type)
	defer if lab_ir_keeps() do g.reachable[key] = seen
	stack := make([dynamic]^Type, context.temp_allocator)
	append(&stack, ..held_types(t))
	for len(stack) > 0 {
		u := canon(pop(&stack))
		if u.kind == .Variant do u = parent_of(u)
		key := type_key(u)
		if key in seen do continue
		seen[strings.clone(key)] = u
		if grows_without_end(u) do continue
		append(&stack, ..held_types(u))
	}
	return seen
}

// Whether what a value of this type holds could lead to a closure, an interface or an erased value, which could hold anything.
reaches_anything :: proc(t: ^Type) -> bool {
	t := canon(t)
	if holds_anything(t) do return true
	for _, u in reachable(t) {
		if holds_anything(u) do return true
	}
	return false
}

// Whether a value of this type could be on a cycle, or hold something that could be: whether it can reach itself through a mutable type, or reach anything at all.
on_cycle :: proc(t: ^Type) -> bool {
	t := canon(t)
	if t.kind == .Variant do t = parent_of(t)
	if holds_anything(t) do return true
	key := type_key(t)
	if known, ok := g.on_cycle[key]; ok do return known
	key = strings.clone(key)
	reach := reachable(t)
	answer := false
	for _, u in reach {
		if holds_anything(u) do answer = true
	}
	if !answer && key in reach {
		answer = t.kind == .Named && t.info.is_mutable
		for _, u in reach {
			if !answer && u.kind == .Named && u.info.is_mutable && key in reachable(u) do answer = true
		}
	}
	if lab_ir_keeps() do g.on_cycle[key] = answer
	return answer
}

lab_mem_slot_of :: proc(ct: ^C_Type, t: ^Type, name, label: string) -> Lab_Mem_Slot {
	return {ct, t, name, label, ct.rc, on_cycle(t) ? .Value : .None}
}

// What an object holds, for marking it as shared with another thread, is said by a `share_` that its row in `sl_share_types` names. Those are written out only
// at the end, because a program that sends nothing to another core wants none of it.

share_refuses :: proc(name: string) -> string {
	return aprintf("`%s`", name)
}

lab_ir_share_refusal :: proc(t: ^Type) -> string {
	if !g.needs_shares || t.info.is_prelude && t.info.name == "$AtomCell" do return ""
	if walk_refuses(t) do return share_refuses(cycle_name(t))
	return ""
}

// `MutList<T>` and `List<T>` are the same in memory, as `freeze` and `toMut` hand one over as the other; so are the maps and sets. So both have a root's place if the
// mutable one is a root.
twin_is_root :: proc(t: ^Type) -> bool {
	twin := type_clone(t^)
	switch t.info.name {
	case "List": twin.info = t.info.pkg.types["MutList"]
	case "Map": twin.info = t.info.pkg.types["MutMap"]
	case "Set": twin.info = t.info.pkg.types["MutSet"]
	}
	return twin.info.is_mutable && on_cycle(twin)
}

is_cycle_root :: proc(t: ^Type) -> bool {
	if t.info.is_mutable && on_cycle(t) {
		g.has_roots = true
		return true
	}
	return false
}

// Look through the stored values, including fields a custom marshal omits.
holds_type :: proc(t: ^Type, seen: ^map[^Named_Info]bool, matches: proc(^Type) -> bool) -> bool {
	t := canon(t)
	#partial switch t.kind {
	case .Set:
		for m in type_members(t) do if holds_type(m, seen, matches) do return true
	case .Named, .Variant:
		info := t.info
		if matches(t) do return true
		for a in t.args do if holds_type(a, seen, matches) do return true
		if info in seen do return false
		seen[info] = true
		for f in info.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
		for v in info.variants {
			for f in v.fields do if holds_type(subst(f.type, info.params, t.args), seen, matches) do return true
			for p in v.payload do if holds_type(subst(p, info.params, t.args), seen, matches) do return true
		}
		if info.kind == .Distinct && info.base != nil do return holds_type(subst(info.base, info.params, t.args), seen, matches)
	}
	return false
}
