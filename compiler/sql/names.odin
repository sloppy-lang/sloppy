/*
The names PostgreSQL gives what a schema doesn't name: a key, an index, a check, a foreign key, a sequence. A statement is typed by them
where it names one, as `on conflict on constraint users_email_key` and `alter table ... validate constraint users_age_check` do, and an
index is dropped by one. These are PostgreSQL 17's rules (src/backend/commands/indexcmds.c, catalog/pg_constraint.c, catalog/heap.c,
parser/parse_utilcmd.c and parse_target.c):

- A primary key is `table_pkey`; a unique key `table_col1_col2_key`; a foreign key `table_col1_col2_fkey`; an exclusion constraint
  `table_col_excl`; an index made by `create index` without a name `table_col1_col2_idx`. An index's columns are its keys and then its
  `include` columns, and an expression is named by what it calls, as `lower`, or `expr` (`FigureIndexColname`).
- A check is `table_col_check` when its expression reads one column, and `table_check` when it reads none, several, or the whole row,
  wherever it's written. A domain's is `domain_check`.
- A serial or identity column's sequence is `table_col_seq`.
- A name that's taken is numbered: `label` becomes `label1`, `label2`, and so on. For a key or an index, taken means by anything in the
  schema's `pg_class` (tables, views, indexes, sequences, composite types) or, for a key, by any constraint in the schema, a domain's too.
  For a check or a foreign key, by any constraint in the schema.
- A name longer than 63 bytes is cut, the longer of the table's and the columns' part first, at a whole character.
- In one `create table` or `alter table`, checks are named first, then the primary key, then unique keys in the order written, then foreign
  keys. Two keys on the same columns there are one index, named as the first unless only a later one has a name.
- `alter table ... rename constraint`, `alter index ... rename to` and `alter table <index> rename to` rename a key and its index together;
  renaming a table renames none of its constraints.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

NAME_BYTES :: 63

// Where `name` belongs in the maps of taken names.
name_key :: proc(schema, name: string) -> string {
	return strings.concatenate({schema == "" ? "public" : schema, ".", name})
}

// Counts a name as taken, or with `by` -1 as freed.
note_name :: proc(names: ^map[string]int, schema, name: string, by: int = 1) {
	if name == "" do return
	key := name_key(schema, name)
	n := names[key] + by
	if n <= 0 do delete_key(names, key)
	else do names[key] = n
}

// PostgreSQL's `makeObjectName`: `name1_name2_label`, the longer of the two names cut until it fits, by whole characters.
object_name :: proc(name1, name2, label: string) -> (name: string, cut: bool) {
	overhead := len(label) + 1
	if name2 != "" do overhead += 1
	available := NAME_BYTES - overhead
	n1, n2 := len(name1), len(name2)
	for n1 + n2 > available {
		cut = true
		if n1 > n2 do n1 -= 1
		else do n2 -= 1
	}
	n1 = clip_utf8(name1, n1)
	n2 = clip_utf8(name2, n2)
	if name2 == "" do return fmt.aprintf("%s_%s", name1[:n1], label), cut
	return fmt.aprintf("%s_%s_%s", name1[:n1], name2[:n2], label), cut
}

// The most of `s`'s first `n` bytes that ends where a character does.
@(private = "file")
clip_utf8 :: proc(s: string, n: int) -> int {
	end := min(n, len(s))
	for end > 0 && end < len(s) && s[end] & 0xC0 == 0x80 do end -= 1
	return end
}

// The name PostgreSQL chooses, numbering it while it's taken. `relations` is whether what's in `pg_class` takes a name too, as for an index;
// `constraints` whether a constraint's name does. `numbered` and `cut` say it isn't the first one tried, or was cut to fit.
choose_name :: proc(cat: ^Catalog, schema, name1, name2, label: string, relations, constraints: bool) -> (name: string, numbered, cut: bool) {
	taken :: proc(cat: ^Catalog, schema, name: string, relations, constraints: bool) -> bool {
		key := name_key(schema, name)
		return relations && cat.relation_names[key] > 0 || constraints && cat.constraint_names[key] > 0
	}
	name, cut = object_name(name1, name2, label)
	for pass := 1; taken(cat, schema, name, relations, constraints) && pass < 1000; pass += 1 {
		name, _ = object_name(name1, name2, fmt.tprintf("%s%d", label, pass))
		numbered = true
	}
	return
}

// PostgreSQL's `ChooseIndexNameAddition`: the columns' names joined with `_`, stopping once that's as long as a name can be.
index_name_addition :: proc(columns: []string) -> string {
	b := strings.builder_make()
	for column in columns {
		if strings.builder_len(b) > 0 do strings.write_byte(&b, '_')
		strings.write_string(&b, column)
		if strings.builder_len(b) >= NAME_BYTES + 1 do break
	}
	return strings.to_string(b)
}

// What PostgreSQL calls an index's column when choosing the index's name: a column's own name, or for an expression what
// `FigureColnameInternal` makes of it. `ok` is false for an expression with a part whose name this doesn't know for certain.
index_column_name :: proc(element: json.Value) -> (name: string, ok: bool) {
	if column := text_of(element, "name"); column != "" do return column, true
	// The strength PostgreSQL gives a name: 2 a name of its own, 1 a type's, 0 none, and -1 here for a part this can't follow.
	figure :: proc(v: json.Value) -> (name: string, strength: int) {
		if v == nil do return "", 0
		kind, body := node(v)
		switch kind {
		case "ColumnRef":
			names := names_of(field(body, "fields"))
			if len(names) > 0 do return names[len(names) - 1], 2
			return "", 0
		case "A_Indirection":
			last := ""
			for item in as_list(field(body, "indirection")) {
				part, part_body := node(item)
				if part == "String" do last = text_of(part_body, "sval")
			}
			if last != "" do return last, 2
			return figure(field(body, "arg"))
		case "FuncCall":
			_, function := last_name(field(body, "funcname"))
			return function, 2
		case "A_Expr":
			if text_of(body, "kind") == "AEXPR_NULLIF" do return "nullif", 2
			return "", 0
		case "TypeCast":
			inner, strength := figure(field(body, "arg"))
			if strength < 0 || strength > 1 do return inner, strength
			_, type := last_name(field(field(body, "typeName"), "names"))
			return type, 1
		case "CollateClause":
			return figure(field(body, "arg"))
		case "CaseExpr":
			inner, strength := figure(field(body, "defresult"))
			if strength < 0 || strength > 1 do return inner, strength
			return "case", 1
		case "A_ArrayExpr":
			return "array", 2
		case "RowExpr":
			return "row", 2
		case "CoalesceExpr":
			return "coalesce", 2
		case "MinMaxExpr":
			switch text_of(body, "op") {
			case "IS_GREATEST": return "greatest", 2
			case "IS_LEAST": return "least", 2
			}
		case "GroupingFunc":
			return "grouping", 2
		case "A_Const", "BoolExpr", "NullTest", "BooleanTest":
			return "", 0
		}
		return "", -1
	}
	found, strength := figure(field(element, "expr"))
	if strength < 0 do return "", false
	if strength == 0 do return "expr", true
	return found, true
}

// PostgreSQL's `ChooseIndexColumnNames`: a name that's already in the list gets a number. `ok` is false if any can't be known.
index_column_names :: proc(params: []json.Value) -> (names: []string, ok: bool) {
	out := make([dynamic]string)
	ok = true
	for item in params {
		_, element := node(item)
		name, known := index_column_name(element)
		if !known do ok = false
		chosen := name
		for i := 1; slice.contains(out[:], chosen); i += 1 do chosen = fmt.aprintf("%s%d", name, i)
		append(&out, chosen)
	}
	return out[:], ok
}

// What a check's expression reads of `r`: each column once, in the order it's first read. `whole_row` is a reference to the row itself,
// as `check (t is not null)`, and `other` one to something that isn't a column of `r`, as a system column.
check_reads :: proc(r: ^Relation, expression: json.Value) -> (reads: []string, whole_row, other: bool) {
	Found :: struct {
		r:         ^Relation,
		reads:     [dynamic]string,
		whole_row: bool,
		other:     bool,
	}
	found := Found{r = r}
	walk :: proc(v: json.Value, found: ^Found) {
		#partial switch x in v {
		case json.Array:
			for item in x do walk(item, found)
		case json.Object:
			for key, value in x {
				if key != "ColumnRef" {
					walk(value, found)
					continue
				}
				fields := as_list(field(value, "fields"))
				names := names_of(field(value, "fields"))
				star := len(fields) > len(names)
				switch {
				case star || len(names) == 1 && find_column(found.r, names[0]) == nil && names[0] == found.r.name:
					found.whole_row = true
				case len(names) > 0 && find_column(found.r, names[len(names) - 1]) != nil:
					if !slice.contains(found.reads[:], names[len(names) - 1]) do append(&found.reads, names[len(names) - 1])
				case:
					found.other = true
				}
			}
		}
	}
	walk(expression, &found)
	return found.reads[:], found.whole_row, found.other
}
