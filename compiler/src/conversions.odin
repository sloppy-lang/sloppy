package sloppy

// A value converted to the type that's wanted: to an interface, through its table of methods, and a function to the function type that's
// wanted.

import "core:strings"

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

implements_here :: proc(t, iface: ^Type) -> bool {
	t := canon(t)
	if t.kind != .Named && t.kind != .Variant && t.kind != .Prim do return false
	return implements(t, iface) == ""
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
