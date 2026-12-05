/*
Picks which function or operator a call means, following PostgreSQL's func_select_candidate and
select_common_type. This is the part that has to agree with the server exactly, so sql/real_server compares
every answer with a real one.
*/
package sql

import "core:strings"

UNKNOWN :: "unknown" // a string literal or a parameter, before anything has said what it is

is_polymorphic :: proc(name: string) -> bool {
	switch name {
	case "any", "anyelement", "anyarray", "anynonarray", "anyenum", "anyrange", "anymultirange", "anycompatible", "anycompatiblearray", "anycompatiblenonarray", "anycompatiblerange", "anycompatiblemultirange":
		return true
	}
	return false
}

// Whether a value can quietly become `to`, the way a function argument can.
can_coerce :: proc(cat: ^Catalog, from, to: string) -> bool {
	if from == to do return true
	if from == UNKNOWN do return to != "internal"
	if is_polymorphic(to) {
		base := base_of(cat, from)
		info := cat.types[base]
		switch to {
		case "any", "anyelement", "anycompatible":
			return true
		case "anyarray", "anycompatiblearray":
			return is_array(cat, base)
		case "anynonarray", "anycompatiblenonarray":
			return !is_array(cat, base)
		case "anyenum":
			return info != nil && info.kind == 'e'
		case "anyrange", "anycompatiblerange":
			if info != nil && info.kind == 'r' do return true
			_, ok := range_subtype(base)
			return ok
		case "anymultirange", "anycompatiblemultirange":
			_, ok := range_subtype(base)
			return ok && strings.contains(base, "multirange")
		}
		return false
	}
	base := base_of(cat, from)
	if base == to do return true
	// Any composite type is a `record`, and any array of them a `_record`.
	if to == "record" {
		if t := cat.types[base]; t != nil && t.kind == 'c' do return true
	}
	if context_of, ok := cat.casts[Cast_Key{base, to}]; ok do return context_of == 'i'
	// A domain accepts what its base accepts.
	if t := cat.types[to]; t != nil && t.kind == 'd' do return can_coerce(cat, from, base_of(cat, to))
	return false
}

// The arguments a function takes when called with `count` of them, expanding a variadic. `any` isn't expanded
// into an array: `variadic "any"` accepts each argument as itself.
expanded_args :: proc(cat: ^Catalog, fn: ^Func, count: int, spread: bool) -> (args: []string, ok: bool) {
	declared := len(fn.args)
	if fn.variadic && !spread {
		if count < declared - 1 do return nil, false
		last := fn.args[declared - 1]
		element := "any"
		if last != "any" {
			if e, is_arr := element_of(cat, last); is_arr {
				element = e
			} else if last == "anyarray" {
				element = "anyelement"
			} else if last == "anycompatiblearray" {
				element = "anycompatible"
			} else {
				element = last
			}
		}
		out := make([]string, count)
		for i in 0 ..< count {
			out[i] = i < declared - 1 ? fn.args[i] : element
		}
		return out, true
	}
	if count > declared || count < declared - fn.defaults do return nil, false
	return fn.args[:count], true
}

Candidate :: struct {
	fn:   ^Func,
	oper: ^Oper,
	args: []string,
}

// Chooses among candidates that all have the right number of arguments. nil means no match or a tie.
select_candidate :: proc(cat: ^Catalog, candidates: []Candidate, inputs: []string) -> (best: ^Candidate, ambiguous: bool) {
	// An exact match wins. Unknowns take the type of the other side when there is only one known type.
	known := ""
	mixed := false
	for input in inputs {
		if input == UNKNOWN do continue
		if known != "" && known != input do mixed = true
		known = input
	}
	for &candidate in candidates {
		exact := true
		for arg, i in candidate.args {
			wanted := inputs[i]
			if wanted == UNKNOWN {
				if known == "" || mixed || arg != known do exact = false
			} else if arg != wanted {
				exact = false
			}
		}
		if exact do return &candidate, false
	}
	for &candidate in candidates {
		exact := true
		for arg, i in candidate.args {
			wanted := inputs[i]
			if wanted == UNKNOWN {
				if known == "" || mixed || arg != base_of(cat, known) do exact = false
			} else if arg != base_of(cat, wanted) {
				exact = false
			}
		}
		if exact do return &candidate, false
	}

	viable := make([dynamic]^Candidate, context.temp_allocator)
	for &candidate in candidates {
		fits := true
		for arg, i in candidate.args {
			if !can_coerce(cat, inputs[i], arg) {
				fits = false
				break
			}
		}
		if fits && polymorphic_args_agree(cat, candidate.args, inputs) do append(&viable, &candidate)
	}
	if len(viable) == 0 do return nil, false
	if len(viable) == 1 do return viable[0], false

	// Keep those matching the most arguments exactly, then those using the most preferred types.
	keep_best :: proc(viable: ^[dynamic]^Candidate, score: proc(cat: ^Catalog, c: ^Candidate, inputs: []string) -> int, cat: ^Catalog, inputs: []string) {
		top := -1
		for c in viable {
			top = max(top, score(cat, c, inputs))
		}
		kept := 0
		for c in viable {
			if score(cat, c, inputs) == top {
				viable[kept] = c
				kept += 1
			}
		}
		resize(viable, kept)
	}
	keep_best(&viable, proc(cat: ^Catalog, c: ^Candidate, inputs: []string) -> int {
		n := 0
		for arg, i in c.args {
			if inputs[i] != UNKNOWN && base_of(cat, inputs[i]) == arg do n += 1
		}
		return n
	}, cat, inputs)
	if len(viable) == 1 do return viable[0], false
	keep_best(&viable, proc(cat: ^Catalog, c: ^Candidate, inputs: []string) -> int {
		n := 0
		for arg, i in c.args {
			if inputs[i] == UNKNOWN do continue
			if base_of(cat, inputs[i]) == arg || is_preferred(cat, arg) do n += 1
		}
		return n
	}, cat, inputs)
	if len(viable) == 1 do return viable[0], false

	// Unknowns: a string category wins if anything offers it, otherwise all must agree.
	for input, i in inputs {
		if input != UNKNOWN do continue
		category: u8 = 0
		conflict := false
		saw_string := false
		for c in viable {
			got := category_of(cat, c.args[i])
			if got == 'S' do saw_string = true
			if category != 0 && category != got do conflict = true
			category = got
		}
		if saw_string {
			category = 'S'
		} else if conflict {
			return nil, true
		}
		kept := make([dynamic]^Candidate, context.temp_allocator)
		saw_preferred := false
		for c in viable {
			if category_of(cat, c.args[i]) == category && is_preferred(cat, c.args[i]) do saw_preferred = true
		}
		for c in viable {
			if category_of(cat, c.args[i]) != category do continue
			if saw_preferred && !is_preferred(cat, c.args[i]) do continue
			append(&kept, c)
		}
		if len(kept) > 0 do viable = kept
		if len(viable) == 1 do return viable[0], false
	}

	// Last resort: treat unknowns as the one known type.
	if known != "" && !mixed {
		kept := make([dynamic]^Candidate, context.temp_allocator)
		for c in viable {
			fits := true
			for arg, i in c.args {
				if inputs[i] == UNKNOWN && !can_coerce(cat, known, arg) do fits = false
			}
			if fits do append(&kept, c)
		}
		if len(kept) == 1 do return kept[0], false
	}
	return nil, true
}

// `anyelement = anyarray` must describe the same element, and two `anyelement`s must be the same type.
@(private = "file")
polymorphic_args_agree :: proc(cat: ^Catalog, args, inputs: []string) -> bool {
	element := ""
	compatible := make([dynamic]string, context.temp_allocator)
	for arg, i in args {
		if inputs[i] == UNKNOWN do continue
		got := base_of(cat, inputs[i])
		this := ""
		switch arg {
		case "anycompatible", "anycompatiblenonarray":
			append(&compatible, got)
			continue
		case "anycompatiblearray":
			e, ok := element_of(cat, got)
			if !ok do return false
			append(&compatible, e)
			continue
		case "anyelement", "anynonarray", "anyenum":
			this = got
		case "anyarray":
			e, ok := element_of(cat, got)
			if !ok do return false
			this = e
		case "anyrange", "anymultirange":
			e, ok := range_subtype(got)
			if !ok do return false
			this = e
		case:
			continue
		}
		if element != "" && element != this do return false
		element = this
	}
	// The `anycompatible` family has to agree on a common type: `int[] || int[]` isn't `array_append`.
	if len(compatible) > 1 {
		if _, ok := common_of(cat, compatible[:]); !ok do return false
	}
	return true
}

// What the polymorphic parts of a signature stand for in this call.
resolve_polymorphic :: proc(cat: ^Catalog, args, inputs: []string, ret: string) -> string {
	if !is_polymorphic(ret) do return ret
	element := ""
	range := ""
	compatible := make([dynamic]string, context.temp_allocator)
	for arg, i in args {
		if i >= len(inputs) || inputs[i] == UNKNOWN do continue
		got := base_of(cat, inputs[i])
		switch arg {
		case "anyelement", "anynonarray", "anyenum":
			if element == "" do element = got
		case "anyarray":
			if e, ok := element_of(cat, got); ok && element == "" do element = e
		case "anyrange":
			range = got
			if e, ok := range_subtype(got); ok && element == "" do element = e
		case "anymultirange":
			if e, ok := range_subtype(got); ok && element == "" do element = e
		case "anycompatible", "anycompatiblenonarray":
			append(&compatible, got)
		case "anycompatiblearray":
			if e, ok := element_of(cat, got); ok do append(&compatible, e)
		case "anycompatiblerange", "anycompatiblemultirange":
			if e, ok := range_subtype(got); ok do append(&compatible, e)
		}
	}
	shared := element
	if len(compatible) > 0 do shared, _ = common_of(cat, compatible[:])
	switch ret {
	case "anyelement", "anynonarray", "anyenum", "anycompatible", "anycompatiblenonarray":
		return shared != "" ? shared : UNKNOWN
	case "anyarray", "anycompatiblearray":
		return shared != "" ? array_of(shared) : UNKNOWN
	case "anyrange", "anycompatiblerange":
		return range != "" ? range : UNKNOWN
	case "anymultirange", "anycompatiblemultirange":
		if range != "" {
			if m, ok := multirange_of(range); ok do return m
		}
		return UNKNOWN
	}
	return ret
}

// select_common_type: what a CASE, COALESCE, UNION or array's branches become.
common_of :: proc(cat: ^Catalog, types: []string) -> (string, bool) {
	current := ""
	all_same := true
	for t in types {
		if t == UNKNOWN do continue
		if current != "" && current != t do all_same = false
		if current == "" do current = t
	}
	if current == "" do return "text", true
	if all_same do return current, true // a domain survives only when every branch has it

	current = base_of(cat, current)
	category := category_of(cat, current)
	for t in types {
		if t == UNKNOWN do continue
		other := base_of(cat, t)
		if other == current do continue
		if category_of(cat, other) != category do return current, false
		if !is_preferred(cat, current) && can_coerce(cat, current, other) && !can_coerce(cat, other, current) {
			current = other
		}
	}
	return current, true
}

// Aggregates and window functions that give a value on any row or group, whatever's in it.
@(private = "file")
always_a_value :: proc(name: string) -> bool {
	switch name {
	case "count", "row_number", "rank", "dense_rank", "percent_rank", "cume_dist", "ntile":
		return true
	case "concat", "concat_ws", "format", "printf", "typeof", "cha_", "json_arra_", "json_objec_", "changes", "total_changes", "last_insert_rowid", "sqlite_version", "total", "json_array", "json_group_array", "json_group_object", "json_quote", "num_nulls", "num_nonnulls", "pg_typeof", "gen_random_uuid", "random", "random_normal", "json_build_object", "jsonb_build_object", "json_build_array", "jsonb_build_array", "json_object", "jsonb_object", "now", "clock_timestamp", "statement_timestamp", "transaction_timestamp", "timeofday", "version":
		return true
	}
	return false
}

// Aggregates that can only give NULL from no rows, or from nothing but NULLs. A group always has a row.
aggregate_keeps_value :: proc(name: string) -> bool {
	switch name {
	case "sum", "avg", "min", "max", "array_agg", "string_agg", "json_agg", "jsonb_agg", "json_object_agg", "jsonb_object_agg", "bool_and", "bool_or", "every", "bit_and", "bit_or", "bit_xor", "any_value", "stddev_pop", "var_pop", "variance_pop":
		return true
	}
	return false
}

// Not marked strict, but with no NULLs going in, none come out.
@(private = "file")
null_only_from_null :: proc(name: string) -> bool {
	switch name {
	case "array_append", "array_prepend", "array_cat", "array_remove", "array_replace", "to_json", "to_jsonb", "row_to_json", "array_to_json", "date_part", "extract":
		return true
	}
	return false
}

// Strict functions whose whole job can be to find nothing, so a NULL comes out of non-NULL input.
@(private = "file")
can_find_nothing :: proc(fn: ^Func) -> bool {
	name := fn.name
	switch name {
	case "array_length", "array_lower", "array_upper", "array_ndims", "array_position", "array_dims", "regexp_match", "regexp_substr", "current_setting", "lower", "upper", "lower_inf", "upper_inf", "obj_description", "col_description", "shobj_description", "unnest", "nullif", "to_regclass", "to_regproc", "to_regprocedure", "to_regoper", "to_regoperator", "to_regtype", "to_regtypemod", "to_regrole", "to_regnamespace", "to_regcollation", "age", "json_typeof", "xpath", "xmlexists", "inet_client_addr", "inet_client_port", "inet_server_addr", "inet_server_port", "lastval", "currval", "setval", "txid_status", "cardinality":
		// `lower` and `upper` only find nothing on a range, and are plain string functions otherwise.
		if name == "lower" || name == "upper" {
			return len(fn.args) == 1 && (fn.args[0] == "anyrange" || fn.args[0] == "anymultirange")
		}
		if name == "cardinality" || name == "age" do return false
		return true
	case "substring", "substr":
		// With a pattern rather than positions: `substring(text, text)` finds nothing if it doesn't match.
		return len(fn.args) >= 2 && fn.args[1] == "text"
	}
	switch {
	case strings.has_prefix(name, "pg_"),
	     strings.has_prefix(name, "has_"),
	     strings.has_prefix(name, "json_extract_path"),
	     strings.has_prefix(name, "jsonb_extract_path"),
	     strings.has_prefix(name, "json_array_element"),
	     strings.has_prefix(name, "jsonb_array_element"),
	     strings.has_prefix(name, "json_object_field"),
	     strings.has_prefix(name, "jsonb_object_field"),
	     strings.has_prefix(name, "jsonb_path_"),
	     strings.has_prefix(name, "json_populate"),
	     strings.has_prefix(name, "jsonb_populate"),
	     strings.has_prefix(name, "xpath"):
		return true
	}
	return false
}

// Whether a call might give NULL. Saying yes when it can't only costs a `??` at the use site. Saying no when it
// can costs a decode error at run time, so an unknown function gets yes.
call_is_nullable :: proc(fn: ^Func, any_arg_nullable, is_aggregate, is_window, in_group, has_filter, grouping_sets: bool) -> bool {
	if fn.user do return true
	if always_a_value(fn.name) do return false
	if is_aggregate && !is_window {
		if in_group && !grouping_sets && !has_filter && aggregate_keeps_value(fn.name) do return any_arg_nullable
		return true
	}
	if is_window || fn.kind == 'w' || fn.kind == 'a' do return true
	if len(fn.out_names) > 0 do return true
	if can_find_nothing(fn) do return true
	if fn.strict || null_only_from_null(fn.name) do return any_arg_nullable
	return true
}

// Operators whose whole job can be to find nothing. The rest are as strict as the function behind them.
oper_can_find_nothing :: proc(name: string) -> bool {
	switch name {
	case "->", "->>", "#>", "#>>", "@?", "@@":
		return name != "@@"
	}
	return false
}
