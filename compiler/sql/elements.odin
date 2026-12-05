/*
NULL inside an array. PostgreSQL keeps no `not null` for an array's elements, so a `text[]` is a `List<string?>` unless something says
otherwise: a `check` on the column, or a condition in the query, of one of the forms below, the way the query builds the array (see
`call_elements` in analyze.odin), or a `column` line in the program (`Analyzer.stated`). A form that isn't one of these is taken to allow
NULL, so this only ever says too little.
*/
package sql

import "core:encoding/json"
import "core:strings"

// The arrays a condition rules out a NULL element in, as each is written: a column, or a cast of one. These are the forms that hold for every
// array, empty or not:
//
//   array_position(tags, NULL) is null
//   array_remove(tags, NULL) = tags
//   cardinality(array_remove(tags, NULL)) = cardinality(tags)
//   cardinality(array_positions(tags, NULL)) = 0
//
// `array_length(..., 1)` in place of `cardinality` isn't among them, as it's NULL for an empty array, and `{NULL}` passes. Nor is
// `NULL <> all (tags)`, which is NULL for any array with something in it, and so passes. An `and` of conditions says what each says, and
// `tags is null or ...` what the other side says of `tags`.
null_free_arrays :: proc(n: json.Value, into: ^[dynamic]json.Value) {
	kind, body := node(n)
	if kind == "BoolExpr" && text_of(body, "boolop") == "AND_EXPR" {
		for arg in as_list(field(body, "args")) do null_free_arrays(arg, into)
		return
	}
	if ref, ok := null_free_array(n); ok do append(into, ref)
}

// The array one condition rules out a NULL element in, as `null_free_arrays` lists them, but for an `and`.
null_free_array :: proc(n: json.Value) -> (json.Value, bool) {
	kind, body := node(n)
	switch kind {
	case "NullTest":
		if text_of(body, "nulltesttype") != "IS_NULL" do return nil, false
		if array, ok := given_null(field(body, "arg"), "array_position"); ok do return array, true
	case "A_Expr":
		if text_of(body, "kind") != "AEXPR_OP" || oper_name(field(body, "name")) != "=" do return nil, false
		left, right := field(body, "lexpr"), field(body, "rexpr")
		for pair in ([][2]json.Value{{left, right}, {right, left}}) {
			// array_remove(tags, NULL) = tags
			if array, ok := given_null(pair[0], "array_remove"); ok && same_column(array, pair[1]) do return array, true
			removed, counts_removed := cardinality_of(pair[0])
			if !counts_removed do continue
			// cardinality(array_remove(tags, NULL)) = cardinality(tags)
			if array, ok := given_null(removed, "array_remove"); ok {
				if whole, counts_whole := cardinality_of(pair[1]); counts_whole && same_column(array, whole) do return array, true
			}
			// cardinality(array_positions(tags, NULL)) = 0
			if array, ok := given_null(removed, "array_positions"); ok && is_zero(pair[1]) do return array, true
		}
	case "BoolExpr":
		// `tags is null or array_position(tags, NULL) is null`
		if text_of(body, "boolop") != "OR_EXPR" do return nil, false
		args := as_list(field(body, "args"))
		if len(args) != 2 do return nil, false
		for k in 0 ..< 2 {
			array, ok := null_free_array(args[k])
			if !ok do continue
			other_kind, other := node(args[1 - k])
			if other_kind == "NullTest" && text_of(other, "nulltesttype") == "IS_NULL" && same_column(field(other, "arg"), array) do return array, true
		}
	}
	return nil, false
}

// `f(x, NULL)`, as `array_position(tags, NULL)`: the `x`, when it's a column.
@(private = "file")
given_null :: proc(n: json.Value, function: string) -> (json.Value, bool) {
	kind, body := node(n)
	if kind != "FuncCall" do return nil, false
	if _, name := last_name(field(body, "funcname")); name != function do return nil, false
	args := as_list(field(body, "args"))
	if len(args) != 2 || !is_null_literal(args[1]) do return nil, false
	array := uncast(args[0])
	if array_kind, _ := node(array); array_kind != "ColumnRef" do return nil, false
	return array, true
}

// `cardinality(x)`: the `x`.
@(private = "file")
cardinality_of :: proc(n: json.Value) -> (json.Value, bool) {
	kind, body := node(n)
	if kind != "FuncCall" do return nil, false
	if _, name := last_name(field(body, "funcname")); name != "cardinality" do return nil, false
	args := as_list(field(body, "args"))
	if len(args) != 1 do return nil, false
	return args[0], true
}

@(private = "file")
is_null_literal :: proc(n: json.Value) -> bool {
	kind, body := node(uncast(n))
	return kind == "A_Const" && flag_of(body, "isnull")
}

@(private = "file")
is_zero :: proc(n: json.Value) -> bool {
	kind, body := node(uncast(n))
	return kind == "A_Const" && has(body, "ival") && int_of(field(body, "ival"), "ival", 0) == 0
}

// What's inside any casts, which keep NULL as NULL.
@(private = "file")
uncast :: proc(n: json.Value) -> json.Value {
	n := n
	for {
		kind, body := node(n)
		if kind != "TypeCast" do return n
		n = field(body, "arg")
	}
}

// Whether two expressions are one column, as each writes it.
@(private = "file")
same_column :: proc(x, y: json.Value) -> bool {
	x_kind, x_body := node(uncast(x))
	y_kind, y_body := node(uncast(y))
	if x_kind != "ColumnRef" || y_kind != "ColumnRef" do return false
	xs, ys := names_of(field(x_body, "fields")), names_of(field(y_body, "fields"))
	if len(xs) != len(ys) || len(xs) == 0 do return false
	for name, i in xs do if name != ys[i] do return false
	return true
}

// The columns of a table that one of its checks says have no NULL element. One added `not valid` says nothing of the rows already there, and
// still holds for what's `written` now.
checked_free_of_nulls :: proc(r: ^Relation, column: string, written := false) -> bool {
	for check in r.checks {
		if check.unvalidated && !written do continue
		for name in check.null_free do if name == column do return true
	}
	return false
}

// A domain over an array whose check rules out a NULL element, as `create domain tags as text[] check (array_position(value, NULL) is null)`.
domain_free_of_nulls :: proc(cat: ^Catalog, type: string) -> bool {
	current := type
	for _ in 0 ..< 16 {
		t := cat.types[current]
		if t == nil || t.kind != 'd' do return false
		if t.null_free do return true
		current = t.base
	}
	return false
}

// The column names a check's condition says have no NULL element. A domain's check names its value `value`.
check_null_free :: proc(condition: json.Value) -> []string {
	refs := make([dynamic]json.Value, context.temp_allocator)
	null_free_arrays(condition, &refs)
	names := make([dynamic]string)
	for ref in refs {
		_, body := node(ref)
		if written := names_of(field(body, "fields")); len(written) > 0 do append(&names, written[len(written) - 1])
	}
	return names[:]
}

// Whether text is an array's text form with no NULL element, as in `'{a,b}'::text[]`. Only an unquoted `NULL`, in any case, is one, and `"NULL"`
// is the word.
literal_free_of_nulls :: proc(text: string) -> bool {
	at := strings.trim_left_space(text)
	// `[0:1]={a,b}` says where it starts.
	if strings.has_prefix(at, "[") {
		equals := strings.index_byte(at, '=')
		if equals < 0 do return false
		at = strings.trim_left_space(at[equals + 1:])
	}
	if !strings.has_prefix(at, "{") do return false
	i := 0
	for i < len(at) {
		switch at[i] {
		case '{', '}', ',', ' ', '\t', '\n', '\r':
			i += 1
		case '"':
			i += 1
			for i < len(at) && at[i] != '"' {
				if at[i] == '\\' do i += 1
				i += 1
			}
			i += 1
		case:
			start := i
			for i < len(at) && !strings.contains_rune("{},\" \t\n\r", rune(at[i])) {
				if at[i] == '\\' do i += 1
				i += 1
			}
			if strings.equal_fold(at[start:min(i, len(at))], "null") do return false
		}
	}
	return true
}
