package sloppy

// What a type is, asked by the checker, the strict lowering and the C generator alike: moved out of codegen.odin, which goes with the C
// generator, ahead of it.

is_by_value_union :: proc(info: ^Named_Info) -> bool {return info == option_info || info == result_info}

is_list :: proc(info: ^Named_Info) -> bool {return info.is_prelude && (info.name == "List" || info.name == "MutList")}

is_table :: proc(info: ^Named_Info) -> bool {return info.is_prelude && (info.name == "Map" || info.name == "MutMap" || info.name == "Set" || info.name == "MutSet")}

// How far a type is nested, as `List<List<int>>` is 2, stopping once it's past what's asked about.
MAX_TYPE_NESTING :: 48

type_nesting :: proc(t: ^Type, above: int) -> int {
	x := prune(t)
	if x == nil || above > MAX_TYPE_NESTING do return above
	deepest := above
	for arg in x.args do deepest = max(deepest, type_nesting(arg, above + 1))
	for param in x.params do deepest = max(deepest, type_nesting(param, above + 1))
	if x.ret != nil do deepest = max(deepest, type_nesting(x.ret, above + 1))
	return deepest
}

// How many types make up `t`, counting each time one is named, as `(int, int)` is 3, stopping once it's past `MAX_TYPE_SIZE`. A type that
// doubles each time, as `grow((b, b))` makes, is far too big to write out long before it's nested too deep. The biggest any program here gives
// a generic is under 30.
MAX_TYPE_SIZE :: 2000

type_size :: proc(t: ^Type) -> int {
	count :: proc(t: ^Type, seen: ^int) {
		x := prune(t)
		if x == nil || seen^ > MAX_TYPE_SIZE do return
		seen^ += 1
		for arg in x.args do count(arg, seen)
		for param in x.params do count(param, seen)
		for member in type_members(x) do count(member, seen)
		if x.ret != nil do count(x.ret, seen)
	}
	seen := 0
	count(t, &seen)
	return seen
}

// Whether `t` is past what's made, nested too deep or too big. The size is asked first, as how deep a big one is nested takes as long to find.
too_big :: proc(t: ^Type) -> bool {
	return type_size(t) > MAX_TYPE_SIZE || type_nesting(t, 0) > MAX_TYPE_NESTING
}
