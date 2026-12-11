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

// `choose_name`, with why the name can't be relied on when a program is built, or "": a numbered one depends on what else the database has,
// and where a name that isn't ASCII is cut on its encoding.
chosen_name :: proc(cat: ^Catalog, schema, name1, name2, label: string, relations, constraints: bool) -> (name, doubt: string) {
	numbered, cut: bool
	name, numbered, cut = choose_name(cat, schema, name1, name2, label, relations, constraints)
	if numbered {
		first, _ := object_name(name1, name2, label)
		doubt = fmt.aprintf("PostgreSQL names it `%s` because `%s` was taken already, and which number it gets depends on everything in the database with such a name, which the schema doesn't say", name, first)
	} else if cut {
		for i in 0 ..< len(name1) + len(name2) {
			b := i < len(name1) ? name1[i] : name2[i - len(name1)]
			if b >= 0x80 {
				doubt = fmt.aprintf("its name is over 63 bytes, so PostgreSQL cuts it, and where it cuts one that isn't all ASCII depends on the database's encoding")
				break
			}
		}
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

// What a check's expression reads of `r`: each column once, in the order it's first written. `whole_row` is a reference to the row
// itself, as `check (t is not null)`, and `other` one to something that isn't a column of `r`, as a system column. The parse tree's
// objects are maps, which are walked in no set order, so each reference is ordered by where it is in the text.
check_reads :: proc(r: ^Relation, expression: json.Value) -> (reads: []string, whole_row, other: bool) {
	Found :: struct {
		r:         ^Relation,
		reads:     [dynamic]Read_At,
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
					append(&found.reads, Read_At{names[len(names) - 1], int_of(value, "location", -1)})
				case:
					found.other = true
				}
			}
		}
	}
	walk(expression, &found)
	return in_written_order(found.reads[:]), found.whole_row, found.other
}

// A column a parse tree reads, and where in the text.
Read_At :: struct {
	name: string,
	at:   i64,
}

// Each column once, in the order the text first has it.
in_written_order :: proc(reads: []Read_At) -> []string {
	slice.sort_by(reads, proc(a, b: Read_At) -> bool {return a.at < b.at || a.at == b.at && a.name < b.name})
	out := make([dynamic]string)
	for read in reads do if !slice.contains(out[:], read.name) do append(&out, read.name)
	return out[:]
}

Constraint_Kind :: enum {
	Primary_Key,
	Unique,
	Foreign_Key,
	Check,
}

// A constraint as a program can name it, as `Db.sql { unique users (email) }`, on either engine.
Named_Constraint :: struct {
	kind:       Constraint_Kind,
	name:       string, // what the schema or the engine calls it; on SQLite a key's is its index's, which no violation says
	declared:   bool, // the schema gave it its name
	columns:    []string, // a key's or a foreign key's columns, or the columns a check reads; none for a key on an expression
	text:       string, // what a violation's `constraint` says when it's broken
	partial:    bool,
	expression: bool,
	index_only: bool, // PostgreSQL: a unique index that isn't a constraint
	doubt:      string, // why `text` can't be relied on, or ""
	help:       string, // and what to do about it
	made:       Made, // PostgreSQL: the script and offset that made it
	statement:  string, // SQLite: the `create` statement it's in, as SQLite keeps it, and `made.at` is the offset in that
	checked:    int, // a key: when its uniqueness is checked, a row at a time, lowest first; on SQLite the row's id before any index, at -1
	covered_by: string, // a key a row breaks first whenever it breaks this one, whose violation comes instead, by its text
	nulls_not_distinct: bool, // PostgreSQL: a key that two rows with NULL in the same columns break
	columns_exact: bool, // PostgreSQL: `columns` is what its catalog lists for it, which `db.migrate()` compares
	reads:      []string, // a key on an expression: the columns the expression reads, or nil if that isn't known
	resolved:   bool, // SQLite: `on conflict ignore` or `replace`, so a conflict is settled and never a violation
	ignored:    bool, // SQLite: `on conflict ignore`, so a row that breaks it is left out, and breaks no key checked after
	collations: []string, // SQLite: each column's collation, which decides which rows are the same in it; nil where that's bytes
	null_free:  bool, // a key on an expression: it's never NULL, and the same, for rows the same in the columns it reads, none of them NULL
	// A key on generated columns, which is a key on their expressions: `reads` is the columns those read, and its other columns, or nil if
	// that isn't known, and `null_free` is as for an expression.
	generated:  bool,
	deferrable: bool, // PostgreSQL: checked when the statement's done, after every key that isn't
	// Keys a row that breaks this one can break too and be checked before it, or may be, so that the violation is theirs: by index in the
	// list. For the lint, which asks a guard to answer those too.
	overlaps:   []int,
}

// A row is checked against a table's keys one at a time, and the first it breaks is the violation. Of two keys one of whose columns are all
// among the other's, a row that breaks the one with more breaks the other too. So when the one with fewer is certainly checked first, the one
// with more is never what a violation says: that's its doubt, and naming it is an error. When which is first isn't certain, or one of them is
// partial or on an expression, a row that breaks one can be said to break the other: that's `overlaps`, which compiles, and which the lint
// says a guard should answer too.
//
// SQLite checks in a known order, `checked`. PostgreSQL checks a table's indexes in the order of their OIDs, which is the order the
// migrations made them in only on a database nothing else made an index on: not after a dump is restored, or after `reindex concurrently`.
// What's certain there is that a key that isn't `deferrable` is checked as each row is written, before one that is, once the statement's done.
mark_covered :: proc(list: []Named_Constraint, table, engine: string) {
	within :: proc(some, all: []string) -> bool {
		for name in some {
			hit := false
			for other in all do hit = hit || ascii_equal_fold(name, other)
			if !hit do return false
		}
		return true
	}
	is_key :: proc(c: Named_Constraint) -> bool {return c.kind == .Unique || c.kind == .Primary_Key}
	// The columns a key's rows are told apart by, or nil when that's an expression's of which nothing is known.
	read :: proc(c: Named_Constraint) -> ([]string, bool) {
		if c.expression || c.generated do return c.reads, c.reads != nil
		return c.columns, true
	}
	postgres := engine == "PostgreSQL"
	first :: proc(a, b: Named_Constraint, postgres: bool) -> (certain, maybe: bool) {
		if postgres {
			if a.deferrable != b.deferrable do return !a.deferrable, !a.deferrable
			return false, true
		}
		return a.checked < b.checked, a.checked < b.checked
	}
	// Whether every two rows `later` takes as the same, `earlier` does too: its columns are among `later`'s, each with the same collation or
	// `later`'s bytes, or it's an expression that's never NULL of columns among `later`'s, compared as bytes there.
	nests :: proc(earlier, later: Named_Constraint) -> bool {
		collation :: proc(c: Named_Constraint, column: string) -> string {
			for name, i in c.columns do if ascii_equal_fold(name, column) && i < len(c.collations) do return c.collations[i]
			return "BINARY"
		}
		if earlier.expression || earlier.generated {
			if earlier.reads == nil || !earlier.null_free || !within(earlier.reads, later.columns) do return false
			for column in earlier.reads do if collation(later, column) != "BINARY" do return false
			return true
		}
		if !within(earlier.columns, later.columns) do return false
		for column in earlier.columns {
			if theirs := collation(later, column); theirs != "BINARY" && theirs != collation(earlier, column) do return false
		}
		return true
	}
	for &later in list {
		if !is_key(later) || later.resolved do continue
		for earlier in list {
			// One with `on conflict replace` settles a row after the others are checked; one with `ignore` leaves the row out when it's
			// checked first, which is a statement that's `Ok`.
			if !is_key(earlier) || earlier.resolved && !earlier.ignored || earlier.text == later.text do continue
			certain, _ := first(earlier, later, postgres)
			// Never broken alone: said rather than any other doubt, as it's why a guard on it would never match. A key that NULLs don't break
			// doesn't cover one they do.
			if !certain || earlier.partial || !nests(earlier, later) || !earlier.nulls_not_distinct && later.nulls_not_distinct do continue
			said := earlier.expression ? fmt.tprintf("the index `%s`, on an expression of (%s),", earlier.name, strings.join(earlier.reads, ", ")) : fmt.tprintf("the key on (%s)", strings.join(earlier.columns, ", "))
			if earlier.generated do said = fmt.tprintf("the key on (%s), generated from (%s),", strings.join(earlier.columns, ", "), strings.join(earlier.reads, ", "))
			if earlier.ignored {
				later.doubt = fmt.aprintf("%s checks %s before it, which is `on conflict ignore`, and a row that breaks this one breaks that one too, so it's left out and the statement is `Ok`: this one's never a violation", engine, said)
				later.help = "Match on what the statement returns, or make the table again in a migration, without `on conflict ignore` or without this key."
			} else {
				later.doubt = fmt.aprintf("%s checks %s before it, and a row that breaks this one breaks that one too, so its violation, `%s`, is the one that comes", engine, said, earlier.text)
				later.help = "Match the violation without comparing its `constraint`, or give the key it's beside a name of its own and compare with that."
				if earlier.expression do later.help = fmt.aprintf("Compare with the index's violation instead, `%s`: a row that breaks either is said to break that one.", earlier.text)
				else if earlier.doubt == "" {
					later.help = fmt.aprintf("Name the key on (%s) instead, as `unique %s (%s)`: a violation of either is that one's.", strings.join(earlier.columns, ", "), table, strings.join(earlier.columns, ", "))
					if earlier.kind == .Primary_Key do later.help = fmt.aprintf("Name the primary key instead, as `primary key %s`: a violation of either is that one's.", table)
				}
			}
			later.covered_by = earlier.text
			break
		}
	}
	for &later, i in list {
		if !is_key(later) || later.resolved || later.covered_by != "" do continue
		overlaps := make([dynamic]int)
		for earlier, j in list {
			if i == j || !is_key(earlier) || earlier.resolved || earlier.covered_by != "" || earlier.text == later.text do continue
			if _, maybe := first(earlier, later, postgres); !maybe do continue
			a, known_a := read(earlier)
			b, known_b := read(later)
			if !known_a || !known_b || within(a, b) || within(b, a) do append(&overlaps, j)
		}
		later.overlaps = overlaps[:]
	}
}

ascii_equal_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) do return false
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' do x += 32
		if y >= 'A' && y <= 'Z' do y += 32
		if x != y do return false
	}
	return true
}

// A name as PostgreSQL's SQL writes it: as it is, or in quotes when it has to be.
pg_ident :: proc(name: string) -> string {
	plain := len(name) > 0 && !(name[0] >= '0' && name[0] <= '9')
	for ch in transmute([]u8)name {
		if !(ch == '_' || ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'z') do plain = false
	}
	if plain do return name
	escaped, _ := strings.replace_all(name, `"`, `""`)
	return fmt.aprintf(`"%s"`, escaped)
}

@(private = "file")
same_foreign_key :: proc(x, y: Foreign_Key) -> bool {
	return x.target == y.target && slice.equal(x.columns, y.columns) && slice.equal(x.targets, y.targets) && x.on_delete == y.on_delete && x.on_update == y.on_update && x.match_full == y.match_full && x.deferrable == y.deferrable && x.deferred == y.deferred
}

// Every constraint a PostgreSQL table has, as a program can name it, with why its name can't be relied on and what to do, for each that
// can't.
pg_constraints :: proc(cat: ^Catalog, r: ^Relation) -> []Named_Constraint {
	out := make([dynamic]Named_Constraint)
	table := pg_ident(r.name)
	if r.schema != "public" do table = fmt.aprintf("%s.%s", pg_ident(r.schema), table)
	// What a key or an index that has a name PostgreSQL chose, which can't be relied on, can be given instead.
	// A rename from a name the model has wrong does nothing to it, so where the database's isn't the one here, matching without the name is
	// what's left.
	rename_help :: proc(table, name: string, index_only: bool) -> string {
		if index_only do return fmt.aprintf("Give the index a name of your own: in the `create unique index` that makes it, or, if that migration has already run, in a new one with `alter index %s rename to ...` (that's its name if nothing else had it first; `\\d %s` lists what it has). Then name it by that here. Where `\\d` shows another name, a rename from that one isn't followed here: match the violation without comparing its `constraint`.", pg_ident(name), table)
		return fmt.aprintf("Give it a name of your own: with `constraint ...` where it's made, or, if that migration has already run, in a new one with `alter table %s rename constraint %s to ...` (that's its name if nothing else had it first; `\\d %s` lists what it has). Then name it by that here. Where `\\d` shows another name, a rename from that one isn't followed here: match the violation without comparing its `constraint`.", table, pg_ident(name), table)
	}
	UNKNOWN_HELP :: "Give the index a name of your own in the `create unique index` that makes it, and name it by that here. If that migration has already run, match the violation without comparing its `constraint`: the name PostgreSQL chose isn't known here, so a rename from it isn't followed."
	DEFERRED :: "it's `initially deferred`, so it's checked when the transaction commits, and a statement's result never has its violation"
	PARTITIONED :: "it's a partitioned table's, and a violation names the constraint PostgreSQL made for it in the partition the row is in, with a name of its own"
	PARTITIONED_HELP :: "Match the violation without comparing its `constraint`."
	COPIED :: "the table is made with `like ... including`, which copies keys and checks with names PostgreSQL chooses as it makes them, and those aren't followed here"
	COPIED_HELP :: "Write the table's keys and checks in its `create table` rather than copying them with `including constraints`, `including indexes` or `including all`; or match the violation without comparing its `constraint`."
	INHERITED :: "another table inherits this one, and the keys of a table that's inherited aren't followed here"
	INHERITED_HELP :: "Match the violation without comparing its `constraint`."
	whole :: proc(r: ^Relation, c: ^Named_Constraint) {
		if r.copied == "like" do c.doubt, c.help = COPIED, COPIED_HELP
		if r.copied == "inherited" && c.kind != .Check do c.doubt, c.help = INHERITED, INHERITED_HELP
		// A check is made in each partition with the partitioned table's name for it.
		if r.partitioned && c.kind != .Check do c.doubt, c.help = PARTITIONED, PARTITIONED_HELP
	}
	keys := make([dynamic]Key, context.temp_allocator)
	append(&keys, ..r.uninherited_keys[:])
	append(&keys, ..r.unique_keys[:])
	for key in keys {
		// Checked in the order the indexes were made, those `deferrable` once the statement's done, and those `initially deferred` at commit.
		checked := key.made.order + (key.deferred ? 2 * cat.made : key.deferrable ? cat.made : 0)
		c := Named_Constraint{kind = key.primary ? .Primary_Key : .Unique, name = key.name, declared = key.named, columns = key.columns, text = key.name, index_only = key.index_only, made = key.made, checked = checked, nulls_not_distinct = key.nulls_not_distinct, columns_exact = true, deferrable = key.deferrable}
		if key.doubt != "" do c.doubt, c.help = key.doubt, rename_help(table, key.name, key.index_only)
		if key.deferred do c.doubt, c.help = DEFERRED, "Answer it where the transaction commits, or make the key not deferrable: in a migration, drop it and add it again without `deferrable`."
		// On generated columns, it's a key on their expressions.
		for name in key.columns do if column := find_column(r, name); column != nil && column.generated do c.generated = true
		if c.generated {
			reads := make([dynamic]string)
			c.null_free = true
			for name in key.columns {
				column := find_column(r, name)
				from := column != nil && column.generated ? column.generated_reads : []string{name}
				if column != nil && column.generated && !column.generated_null_free do c.null_free = false
				for each in from {
					if !slice.contains(reads[:], each) do append(&reads, each)
					read := find_column(r, each)
					if read == nil || read.generated || !exact_type(read.type) || !type_followed(cat, read) do c.null_free = false
				}
			}
			c.reads = reads[:]
			// One that reads another generated column reads what that reads, which isn't followed here.
			for each in reads do if read := find_column(r, each); read != nil && read.generated do c.reads, c.null_free = nil, false
		}
		whole(r, &c)
		append(&out, c)
	}
	for key in r.other_unique {
		c := Named_Constraint{kind = .Unique, name = key.name, declared = key.named, text = key.name, index_only = true, made = key.made, checked = key.made.order}
		for partial in r.partial_keys do if partial.name == key.name {
			c.partial = true
			c.columns = partial.columns
		}
		if !c.partial {
			c.expression = true
			c.null_free = key.null_free
			// The columns the expression reads, when it reads any: each once, by name, as the tree they're found in is walked in no set order.
			// A generated column is read as what its expression reads, and is never NULL where they aren't only if that expression keeps NULL
			// out; one generated from another generated column reads what isn't followed here.
			if len(key.columns) > 0 {
				reads := make([dynamic]string)
				chained := false
				for name in key.columns {
					column := find_column(r, name)
					from := []string{name}
					if column != nil && column.generated {
						from = column.generated_reads
						if !column.generated_null_free do c.null_free = false
						for each in from do if read := find_column(r, each); read != nil && read.generated do chained = true
					}
					for each in from do if !slice.contains(reads[:], each) do append(&reads, each)
				}
				slice.sort(reads[:])
				c.reads = reads[:]
				if chained do c.reads, c.null_free = nil, false
			}
			// Of a type whose same is one value, as it is now: a type set after the index, or before what the catalog doesn't follow, may be another.
			for name in c.reads do if column := find_column(r, name); column == nil || !exact_type(column.type) || !type_followed(cat, column) do c.null_free = false
		}
		c.deferrable = key.deferrable
		c.columns_exact = c.partial
		if key.doubt != "" do c.doubt, c.help = key.doubt, key.doubt == UNKNOWN_EXPRESSION ? UNKNOWN_HELP : rename_help(table, key.name, true)
		whole(r, &c)
		append(&out, c)
	}
	for fk in r.foreign_keys {
		c := Named_Constraint{kind = .Foreign_Key, name = fk.name, declared = fk.named, columns = fk.columns, text = fk.name, made = fk.made, columns_exact = true}
		if fk.doubt != "" do c.doubt, c.help = fk.doubt, rename_help(table, fk.name, false)
		if fk.deferred do c.doubt, c.help = DEFERRED, "Answer it where the transaction commits, or make it checked by the statement: in a migration, drop it and add it again without `initially deferred`."
		// One to a partition that isn't partitioned itself is broken under its own name.
		if target := cat.relations[fk.target]; target != nil && target.partitioned && target.partition_by {
			c.doubt, c.help = "it refers to a partitioned table, and a row deleted from or updated in one of its partitions breaks a constraint PostgreSQL made for that partition, with a name it numbers, and numbers another way from version 18 on", PARTITIONED_HELP
		}
		whole(r, &c)
		append(&out, c)
	}
	// A partition has each foreign key of the partitioned tables above it, which PostgreSQL makes in it by the same name, but where the
	// partition had a constraint of that name when it was attached, which isn't followed here.
	for up in ancestors(cat, r) {
		if !up.partitioned do continue
		for fk in up.foreign_keys {
			// One the partition has of its own that's the same, on the same columns, to the same, with the same actions and checked when it
			// is, is the one PostgreSQL takes for it, and it makes none.
			own := false
			for each in r.foreign_keys do own = own || each.name == fk.name || same_foreign_key(each, fk)
			if own do continue
			c := Named_Constraint{kind = .Foreign_Key, name = fk.name, columns = fk.columns, text = fk.name, made = fk.made, columns_exact = true}
			c.doubt, c.help = fmt.aprintf("it's `%s`'s, which PostgreSQL makes in each partition, by its name unless the partition had a constraint by that name when it was attached, and that isn't followed here", up.name), PARTITIONED_HELP
			append(&out, c)
		}
	}
	for check in r.checks {
		c := Named_Constraint{kind = .Check, name = check.name, declared = check.named, columns = check.reads, text = check.name, made = check.made, columns_exact = check.reads_only}
		if check.doubt != "" do c.doubt, c.help = check.doubt, rename_help(table, check.name, false)
		whole(r, &c)
		append(&out, c)
	}
	// A name PostgreSQL chose from names that aren't all ASCII and aren't in quotes is folded by the database's encoding.
	if cat.unquoted_non_ascii {
		for &c in out {
			if c.doubt != "" do continue
			for ch in transmute([]u8)c.text do if ch >= 0x80 {
				c.doubt = "PostgreSQL chose its name from one that isn't all ASCII and isn't in quotes, which it folds to lower case as the database's encoding says"
				c.help = fmt.aprintf("Give it a name of your own in a new migration, with `alter %s %s rename %sto ...` and the name `\\d %s` lists for it, and name it by that here.", c.index_only ? "index" : "table", c.index_only ? "..." : table, c.index_only ? "" : "constraint ... ", table)
				break
			}
		}
	}
	mark_covered(out[:], table, "PostgreSQL")
	return out[:]
}
