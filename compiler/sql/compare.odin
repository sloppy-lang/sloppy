/*
How a database differs from what a schema says it is: what `sloppy sql verify` reports. Each difference is a line, in the same order every time,
and only what a query's types or errors are worked out from counts, so a comment or a grant never does.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

compare_catalogs :: proc(want, got: ^Catalog) -> []string {
	out := make([dynamic]string)
	builtin := load_builtin(want.dialect)
	keys := make(map[string]bool, context.temp_allocator)
	// A sequence is what `serial` makes, which a migration doesn't say and a dump does, and a query is never on one.
	for key, r in want.relations do if key not_in builtin.relations && r.kind != 'S' do keys[key] = true
	for key, r in got.relations do if key not_in builtin.relations && r.kind != 'S' do keys[key] = true
	sorted := make([dynamic]string, context.temp_allocator)
	for key in keys do append(&sorted, key)
	slice.sort(sorted[:])
	for key in sorted {
		a, b := want.relations[key], got.relations[key]
		name := shown_name(key)
		switch {
		case b == nil:
			append(&out, fmt.aprintf("`%s` is a %s in the schema, and the database has nothing called that", name, kind_word(a.kind)))
		case a == nil:
			append(&out, fmt.aprintf("the database has a %s `%s`, which the schema doesn't", kind_word(b.kind), name))
		case:
			compare_relations(&out, name, a, b)
		}
	}

	types := make(map[string]bool, context.temp_allocator)
	for key, info in want.types do if info.kind == 'e' && key not_in builtin.types do types[key] = true
	for key, info in got.types do if info.kind == 'e' && key not_in builtin.types do types[key] = true
	enums := make([dynamic]string, context.temp_allocator)
	for key in types do append(&enums, key)
	slice.sort(enums[:])
	for key in enums {
		a, b := want.types[key], got.types[key]
		switch {
		case b == nil || b.kind != 'e':
			append(&out, fmt.aprintf("the enum `%s` is in the schema, and not in the database", key))
		case a == nil || a.kind != 'e':
			append(&out, fmt.aprintf("the database has an enum `%s`, which the schema doesn't", key))
		case !slice.equal(a.labels, b.labels):
			append(&out, fmt.aprintf("the enum `%s` is (%s) in the schema, and (%s) in the database", key, strings.join(a.labels, ", "), strings.join(b.labels, ", ")))
		}
	}
	return out[:]
}

// The functions and aggregates a library's script makes, against what a schema dump of the database has: one that's missing, and one that's made
// otherwise. What's compared is what the definition says, with the body as it's written, so a function the database has from an older list differs.
compare_functions :: proc(script, dump, library: string) -> []string {
	out := make([dynamic]string)
	want, got := functions_of(script), functions_of(dump)
	keys := make([dynamic]string, context.temp_allocator)
	for key in want do append(&keys, key)
	slice.sort(keys[:])
	for key in keys {
		there, found := got[key]
		switch {
		case !found: append(&out, fmt.aprintf("`%s` is `import std/%s`'s, and the database hasn't got it", key, library))
		case there != want[key]: append(&out, fmt.aprintf("`%s` in the database isn't what `import std/%s` makes", key, library))
		}
	}
	return out[:]
}

// Each function and aggregate a script makes, as `sloppy_currency_places(text)`, to what defines it: its options in order, and its body.
@(private = "file")
functions_of :: proc(script: string) -> map[string]string {
	out := make(map[string]string)
	stmts, failed := parse(script)
	if _, bad := failed.?; bad do return out
	for stmt in stmts {
		kind, body := node(stmt)
		args := make([dynamic]string, context.temp_allocator)
		said := make([dynamic]string, context.temp_allocator)
		name: string
		switch kind {
		case "CreateFunctionStmt":
			_, name = last_name(field(body, "funcname"))
			for item in as_list(field(body, "parameters")) {
				_, param := node(item)
				type, _ := type_name(field(param, "argType"))
				append(&args, type)
			}
			returns, _ := type_name(field(body, "returnType"))
			append(&said, fmt.tprintf("returns %s", returns))
			// What's left out is what PostgreSQL takes it to be, which is what a dump leaves out.
			options := make(map[string]string, context.temp_allocator)
			options["volatility"], options["parallel"], options["strict"] = "volatile", "unsafe", "false"
			for item in as_list(field(body, "options")) {
				_, option := node(item)
				options[text_of(option, "defname")] = option_text(field(option, "arg"))
			}
			for key, value in options do append(&said, fmt.tprintf("%s %s", key, value))
		case "DefineStmt":
			if text_of(body, "kind") != "OBJECT_AGGREGATE" do continue
			_, name = last_name(field(body, "defnames"))
			if lists := as_list(field(body, "args")); len(lists) > 0 {
				for item in as_list(lists[0]) {
					_, param := node(item)
					type, _ := type_name(field(param, "argType"))
					append(&args, type)
				}
			}
			for item in as_list(field(body, "definition")) {
				_, option := node(item)
				append(&said, fmt.tprintf("%s %s", text_of(option, "defname"), option_text(field(option, "arg"))))
			}
		case:
			continue
		}
		slice.sort(said[:])
		out[fmt.aprintf("%s(%s)", name, strings.join(args[:], ", "))] = strings.join(said[:], "; ")
	}
	return out
}

// A dump without the statements that make or change these objects, as a library's, which a schema gets by naming them. Unchanged if it can't be read.
leave_out :: proc(dump: string, objects: []string) -> string {
	stmts, spans, ok := parse_spans(dump)
	if !ok do return dump
	b := strings.builder_make()
	kept := 0
	for stmt, i in stmts {
		kind, body := node(stmt)
		name: string
		switch kind {
		case "CreateStmt", "AlterTableStmt", "IndexStmt": name = text_of(field(body, "relation"), "relname")
		case "CompositeTypeStmt": name = text_of(field(body, "typevar"), "relname")
		case "CreateFunctionStmt": _, name = last_name(field(body, "funcname"))
		case "DefineStmt": _, name = last_name(field(body, "defnames"))
		}
		if name == "" || !slice.contains(objects, name) do continue
		from, to := max(spans[i][0], kept), spans[i][1]
		for to < len(dump) && (dump[to] == ';' || dump[to] == '\n' || dump[to] == ' ') do to += 1
		strings.write_string(&b, dump[kept:from])
		kept = to
	}
	strings.write_string(&b, dump[kept:])
	return strings.to_string(b)
}

// An option's value as text: a word, a name without its schema, or a function's body.
@(private = "file")
option_text :: proc(arg: json.Value) -> string {
	kind, body := node(arg)
	switch kind {
	case "String": return text_of(body, "sval")
	case "Boolean": return flag_of(body, "boolval") ? "true" : "false"
	case "Integer": return fmt.tprintf("%d", int_of(body, "ival", 0))
	case "TypeName":
		_, name := last_name(field(body, "names"))
		return name
	case "List":
		parts := make([dynamic]string, context.temp_allocator)
		for item in as_list(arg) do append(&parts, option_text(item))
		return strings.join(parts[:], " ")
	}
	return ""
}

@(private = "file")
compare_relations :: proc(out: ^[dynamic]string, name: string, a, b: ^Relation) {
	if a.kind != b.kind {
		append(out, fmt.aprintf("`%s` is a %s in the schema, and a %s in the database", name, kind_word(a.kind), kind_word(b.kind)))
		return
	}
	for column in a.columns {
		other := find_column(b, column.name)
		if other == nil {
			append(out, fmt.aprintf("`%s.%s` is in the schema, and not in the database", name, column.name))
			continue
		}
		if column.type != other.type {
			append(out, fmt.aprintf("`%s.%s` is `%s` in the schema, and `%s` in the database", name, column.name, column.type, other.type))
		}
		if column.not_null != other.not_null {
			append(out, fmt.aprintf("`%s.%s` %s in the schema, and %s in the database", name, column.name, column.not_null ? "can't be NULL" : "can be NULL", other.not_null ? "can't" : "can"))
		}
		if column.has_default != other.has_default && a.kind == 'r' {
			append(out, fmt.aprintf("`%s.%s` %s a default in the schema, and %s in the database", name, column.name, column.has_default ? "has" : "has no", other.has_default ? "has one" : "doesn't"))
		}
	}
	for column in b.columns {
		if find_column(a, column.name) == nil do append(out, fmt.aprintf("the database has `%s.%s`, which the schema doesn't", name, column.name))
	}
	compare_sets(out, name, "a unique key on", keys_of(a.unique_keys[:]), keys_of(b.unique_keys[:]))
	compare_sets(out, name, "a foreign key", foreign_keys_of(a), foreign_keys_of(b))
	compare_sets(out, name, "a check", checks_of(a), checks_of(b))
}

// What's in one and not the other, as `orders` has a unique key on (a, b) in the schema, and not in the database.
@(private = "file")
compare_sets :: proc(out: ^[dynamic]string, name, what: string, a, b: []string) {
	for item in a do if !slice.contains(b, item) do append(out, fmt.aprintf("`%s` has %s %s in the schema, and not in the database", name, what, item))
	for item in b do if !slice.contains(a, item) do append(out, fmt.aprintf("`%s` has %s %s in the database, and not in the schema", name, what, item))
}

@(private = "file")
keys_of :: proc(keys: []Key) -> []string {
	out := make([dynamic]string)
	for key in keys {
		columns := slice.clone(key.columns, context.temp_allocator)
		slice.sort(columns)
		append(&out, fmt.aprintf("(%s)", strings.join(columns, ", ")))
	}
	slice.sort(out[:])
	return out[:]
}

@(private = "file")
foreign_keys_of :: proc(r: ^Relation) -> []string {
	out := make([dynamic]string)
	for fk in r.foreign_keys {
		append(&out, fmt.aprintf("(%s) to `%s` (%s)", strings.join(fk.columns, ", "), shown_name(fk.target), strings.join(fk.targets, ", ")))
	}
	slice.sort(out[:])
	return out[:]
}

// By name, as what a check says is only known to the engine. One without a name counts as what it reads.
@(private = "file")
checks_of :: proc(r: ^Relation) -> []string {
	out := make([dynamic]string)
	for check in r.checks {
		append(&out, check.name != "" ? fmt.aprintf("`%s`", check.name) : fmt.aprintf("on (%s)", strings.join(check.columns, ", ")))
	}
	slice.sort(out[:])
	return out[:]
}

@(private = "file")
shown_name :: proc(key: string) -> string {
	return strings.has_prefix(key, "public.") ? key[len("public."):] : key
}

@(private = "file")
kind_word :: proc(kind: u8) -> string {
	switch kind {
	case 'v': return "view"
	case 'm': return "materialized view"
	}
	return "table"
}
