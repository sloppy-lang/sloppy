package sloppy

// Maps and sets, and the equality, hashing and ordering of what they hold.


// The prelude's collections that change in place.
@(private = "file")
changing_collection :: proc(info: ^Named_Info) -> bool {
	return info.is_prelude && (info.name == "MutList" || info.name == "MutMap" || info.name == "MutSet")
}

// Whether a value of this type can be unequal to itself, field by field, with no object of its own in the way: a float, or a list, an option, a
// result, a map or a union of types holding one. A record or a union is the same as itself as one object, whatever it holds, so it stops the search.
// It has no other end and needs none: each step is to a part of the type as written, an argument, a member or an option's or result's own argument,
// and a type can hold itself only through a record or a union, as an alias of itself is refused.
holds_nan :: proc(t: ^Type) -> bool {
	if t == nil do return false
	#partial switch t.kind {
	case .Prim:
		return is_float_prim(t.prim)
	case .Set:
		for m in type_members(t) do if holds_nan(m) do return true
	case .Named:
		switch {
		case is_by_value_union(t.info):
			for a in t.args do if holds_nan(a) do return true
			return false
		case changing_collection(t.info):
			return false
		case is_list(t.info), is_table(t.info) && !t.info.is_mutable:
			for a in t.args do if holds_nan(a) do return true
		}
	}
	return false
}

MUTSET_CHANGED :: "this `MutSet` changed while being looped over: loop over `set.toList()` to change it as you go"
