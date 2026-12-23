/*
Works out what a statement gives back without running it: each column's name, type and whether it can be
NULL, each parameter's type, and how many rows come out.

The rule for nullability is that "not NULL" is a claim that must hold: if the analyzer isn't sure, it says
nullable. A wrong "nullable" costs a `??` at the use site, while a wrong "not NULL" would be a decode error at
run time. sql/real_server runs these claims against a real server to check they hold.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

Statement_Kind :: enum {
	Select,
	Insert,
	Update,
	Delete,
	Merge,
	Utility, // anything else PostgreSQL accepts, which has no result to type
}

Cardinality :: enum {
	Many, // any number of rows: a list
	Optional, // at most one, because of a key or `limit 1`: `T?`
	One, // exactly one, such as an aggregate with no `group by`: `T`
	Count, // no rows come back, only how many were affected
}

Out_Column :: struct {
	name:     string,
	type:     string, // may be a domain or enum, which is why this isn't the server's reported base type
	nullable: bool,
	origin:   string, // "public.users.id" if it comes straight from a table's column
	shape:    ^Json_Shape, // JSON the query builds out of known parts
	location: int, // where the item of the select list that gives it starts, or -1, as for `values`
	collated: bool, // `x collate decimal`, as SQLite compares a decimal column
	// `sum`, `min` or `max` of a pair's amount, with the column of its currency, which is one value in each row, at `pairs_with`: a row reads the
	// two as the pair, as it does the columns themselves. This is the amount's origin, or "".
	pairs_as:   string,
	pairs_with: int,
	money:    ^Money_Val, // an amount, or a currency, for money's rules: see money.odin
	source:   ^Scope_Col, // the column it is, as it's read
	// An array none of whose elements can be NULL, as `array_remove(tags, NULL)` is, or a column whose `check` or `column` line rules it out.
	// PostgreSQL can't say this of a column, so an array's elements can be NULL unless something here does.
	elements_not_null: bool,
}

// What a piece of JSON built in a query is made of, as far as the query says. Nil means it isn't known, which is only ever a plain `json`.
Json_Kind :: enum {
	Value, // a column's or expression's value, as JSON writes it
	Object,
	List,
	Map, // an object whose keys are data, so they're not fields
	Tuple, // an array with a value of its own at each position
}

Json_Shape :: struct {
	kind:             Json_Kind,
	type:             string, // Value: its SQL type
	origin:           string, // Value: as for a column, so a binding reaches inside
	fields:           []Json_Field, // Object, or a Tuple's positions
	element:          ^Json_Shape, // List, or a Map's values
	element_nullable: bool,
	from_array:       bool, // List: a PostgreSQL array's, whose elements can be NULL as the array's can
	// For lowering, once a declared type has said what this becomes.
	target:           string,
	element_wrap:     bool,
}

Json_Field :: struct {
	name:     string,
	shape:    ^Json_Shape,
	nullable: bool,
	wrap:     bool, // for lowering: the declared type says `T?` where this can't be NULL
}

Param :: struct {
	type:     string,
	nullable: bool,
	origin:   string, // the column it's compared with or written to
	location: int,
	// A `numeric(p,s)` column it's written to, as `items.price`, with its p and s, so lowering can refuse what PostgreSQL would round. "" if none.
	numeric:  string,
	precision, scale: int,
	// Written to two columns of which neither holds all the other refuses: held to what both hold, and said as `numeric` and `numeric_kind` are
	// in "... doesn't fit `%s`, which is `%s`", as a message made where it's sent has it: each column with its kind, and which holds the
	// fewest places and which the fewest digits before the point. See `hold_to`.
	numeric_kind: string,
	numeric_last, places_of, digits_of: string, // the last column's kind, and the columns that hold the fewest places and digits
	// An array written to a column whose elements can be NULL, so a list of optionals can go in, a `None` as a NULL element. Anywhere else
	// a NULL element would be refused or match nothing, as one in `x = any(...)` does.
	elements_nullable: bool,
}

Violation :: struct {
	kind:     Violation_Kind,
	name:     string,
	relation: string,
	// A handler in a function can't take it out: it comes at `commit`, from an `initially deferred` key or constraint trigger, or it's what code
	// that can't be read can do.
	kept:     bool,
}

Analysis :: struct {
	kind:        Statement_Kind,
	columns:     []Out_Column,
	params:      []Param,
	cardinality: Cardinality,
	violations:  []Violation, // constraints this statement could break
	errors:      []Error,
	edits:       []Edit, // by `at`: what SQLite needs changed before it's sent, for a `Decimal`
	decimal_refused: bool, // an error is what SQLite would get wrong about a `Decimal`
	trigger_can_skip: bool, // an insert's: a `before insert` row trigger can skip its row, which `insert or replace` doesn't change
	lints:       []Lint, // what `sloppy lint` says of it
	// What the code its triggers, rules and the functions it calls run can do that the type doesn't say all of, for hover: why it can break
	// anything, and what it refuses with that isn't a violation.
	notes:       []string,
	// An `update`'s: the columns of its table that its own `where` says aren't NULL in any row it changes, as `home is not null` and
	// `home = $1` do, which is what a `select` with that `where` reads as never NULL. One side of an `or` says nothing.
	where_not_null: []string,
	// Each parameter written to a column as it is, with no function or cast around it, so the column gets what the program sends, when
	// `keep_writes` is set: `sloppy lint` holds what such a column can take against the rule of the type bound to it (see `column_rule.odin`).
	writes:      []Write,
	// What it writes, itself or in a `with`. An insert that says what to do when the row's there, as `on conflict do nothing`, isn't kept: it
	// makes sure there's one, which can be done again. See lint_undone.odin.
	changes:     bit_set[Change],
	begins:      bool, // it's a transaction's `begin`, `savepoint` or the like
}

Change :: enum {
	Insert,
	Update,
	Delete,
}

Write :: struct {
	param:    int, // 1-based
	relation: ^Relation,
	column:   ^Column,
}

// Whether `Analysis.writes` is kept, which only `sloppy lint` and the editor read.
keep_writes: bool

// A change lowering makes to a SQLite statement before it's sent, for a `Decimal`: `sum` made exact, `collate decimal` after what's ordered, a number
// made text. From `at` to `end` becomes `pieces`, in turn. Each is text, or the statement's own from `from` to `to`, with any edit inside that made too.
Edit :: struct {
	at, end: int,
	pieces:  []Edit_Piece,
}

Edit_Piece :: struct {
	text:     string,
	from, to: int, // when `text` is ""
}

@(private)
Val :: struct {
	type:          string,
	nullable:      bool,
	param:         int, // 1-based, when this is a parameter
	elements_not_null: bool, // an array none of whose elements can be NULL: see `Out_Column`
	origin:        string,
	has_literal:   bool,
	literal:       string,
	number:        string, // a number written in the query, as it's written
	location:      int,
	shape:         ^Json_Shape,
	row:           ^Rel_Ref, // a whole row of this, which is an object if it's made into JSON
	empty_list:    bool, // `'[]'::json`, which fits any list
	empty_object:  bool, // and `'{}'::json`, which fits any map
	is_null:       bool, // `null`, which fits anything
	collated:      bool, // `x collate decimal`, which SQLite compares by value, as it does a decimal column
	money:         ^Money_Val, // a pair's amount, or what's worked out from one, for money's rules
	source:        ^Scope_Col, // the column this is, where it's read as it is
}

@(private)
Rel_Ref :: struct {
	alias:    string,
	relation: ^Relation, // nil for a subquery, CTE or function
	type:     string, // what `select t` gives
	cols:     [dynamic]^Scope_Col,
	extended: bool, // an outer join can make the whole row NULL
	single:   bool, // can't be more than one row
	location: int, // where it's named in the query, or -1
	renamed:  bool, // `users u`, which has a name of its own
	// What the `on` of each outer join that can make it NULL says isn't NULL, which holds in a row where it's there.
	on_held:  [dynamic]^Scope_Col,
}

@(private)
Scope_Col :: struct {
	name:      string,
	type:      string,
	nullable:  bool,
	on_fact:   bool, // an inner join's condition rules out NULL
	where_fact: bool, // `where` rules out NULL, even after outer joins
	rel:       ^Rel_Ref,
	sources:   []^Scope_Col, // USING's merged column is whichever side isn't NULL
	either:    bool, // a full join's merged column, which is one side or the other, so what's said of it isn't said of either
	// The side USING's merged column is, to PostgreSQL, where it's that column as it is; nil where it's an expression of `sources`, as a full
	// join's is, and one that has to change a side's type. What's grouped by follows it.
	is:        ^Scope_Col,
	origin:    string,
	hidden:    bool,
	shape:     ^Json_Shape,
	// A parameter this column is, from `values` in a `with` or a subquery, while nothing has said its type: the first use that does says
	// it, as for a parameter written there. See `col_val`.
	param:     int,
	collated:  bool, // a subquery's `x collate decimal`, which SQLite keeps
	kept_as_float: string, // SQLite: a `numeric` column's type, which a query can't read as a `Decimal`. See `Column`.
	money:     ^Col_Money, // a pair's amount or currency
	elements_not_null: bool, // see `Out_Column`
}

@(private)
Frame :: struct {
	rels: [dynamic]^Rel_Ref,
	cols: [dynamic]^Scope_Col,
}

@(private)
Cte :: struct {
	name:   string,
	cols:   []Out_Column,
	params: []int, // per column, as `Select_Out` has them
	card:   Cardinality,
}

@(private = "file")
Eq :: struct {
	col:   ^Scope_Col,
	other: ^Scope_Col, // nil when the other side doesn't depend on this query's rows
}

@(private)
Scope :: struct {
	parent:        ^Scope,
	frames:        [dynamic]^Frame,
	ctes:          map[string]^Cte,
	eqs:           [dynamic]Eq,
	has_group:     bool,
	grouping_sets: bool,
	saw_aggregate: bool,
	saw_set_fn:    bool,
	// Where what's being read is, when that's somewhere an aggregate or a window function can't be: "`where`", say. A subquery has a scope of its own, so it starts clear.
	no_aggregates: string,
	no_windows:    string,
	in_aggregate:  bool, // inside an aggregate's arguments, where another can't be
	windows:       [dynamic]string, // what `window w as (...)` names
	money:         ^Scope_Money, // what this scope says of currencies, once a query reads an amount
}

@(private)
Select_Out :: struct {
	cols:   []Out_Column,
	params: []int, // per column: the parameter it's made of, if any, so a target can type it
	card:   Cardinality,
}

@(private)
Analyzer :: struct {
	cat:        ^Catalog,
	params:     [dynamic]Param,
	errors:     [dynamic]Error,
	scope:      ^Scope,
	violations: [dynamic]Violation,
	violation_set: map[Violation]bool, // the same, to look up: a cascade can add thousands
	// Once a table or table function is missing, its columns can't be looked up, and saying so for each of them would only bury the real mistake.
	unknown_table: bool,
	text:       string, // the statement, which an edit is worked out on
	edits:      [dynamic]Edit,
	decimal_refused: bool,
	as_float:   bool, // inside `cast(x as real)` and the like, which says a float is wanted
	// Money's rules: the pairs bound as amount and currency, whether this statement reads one, what conditions it's inside of say of currencies,
	// and the row comparisons of a whole pair it's in. See money.odin.
	pairs:       []Money_Pair,
	currencies:  []string, // every column bound to `Currency`, by its origin, for what's said of a code beside a number
	zones:       []string, // and to `TimeZone`, for what's said of a name beside a key
	money_on:    bool,
	money_stack: [dynamic]Money_Fact,
	money_quiet: int,
	lints:       [dynamic]Lint,
	where_not_null: [dynamic]string, // see `Analysis`
	writes:      [dynamic]Write, // see `Analysis`
	changes:     bit_set[Change], // see `Analysis`
	trigger_can_skip: bool, // see `Analysis`
	// A query of the program's, whose use of the session's time zone time's rules check, as against a view in its schema, whose migration can't
	// change once it's run. See time.odin.
	own:         bool,
	// Array columns, by origin, whose `column` line says none of their elements is NULL, as `column posts.tags: List<string>` does.
	stated:      []string,
	// What the code a write runs can break, as runs.odin works it out: where a violation goes while a handler's catch is taken out of it, or
	// while what a node breaks itself is read; what's said for hover, and where it goes while a node is read; the node being read, if one is;
	// and what the handlers and deferred triggers open there do to what's below them.
	sink:        ^[dynamic]Violation,
	notes:       [dynamic]string,
	note_sink:   ^[dynamic]string,
	reading:     ^Summary_Node,
	pass:        Pass,
	replace:     bool, // SQLite's `insert or replace`, which deletes what it replaces
}

// Analyzes one statement. `$n` parameters are typed from how they're used, as PostgreSQL does it. Two passes,
// because `$1 is null or name = $1` only says what $1 is the second time it appears.
// `pairs` are the columns bound as an amount and its currency, whose use money's rules check, `currencies` every column bound to `Currency`, and
// `zones` every one bound to `TimeZone`, and `stated` every array column whose `column` line says it has no NULL element.
analyze :: proc(cat: ^Catalog, text: string, pairs: []Money_Pair = nil, currencies: []string = nil, zones: []string = nil, stated: []string = nil) -> Analysis {
	mode := Conflict_Mode.None
	readable := text
	if cat.dialect == .SQLite do readable, mode = for_parser(text)
	stmts, parse_err := parse(readable)
	if err, failed := parse_err.?; failed {
		if cat.dialect == .SQLite {
			// SQLite accepted it before this runs, so this is a limit of what's understood rather than a mistake in the query.
			if strings.has_prefix(err.message, "`is` takes") {
				err.message = "SQLite's `is` takes a value, but the compiler reads SQL with PostgreSQL's grammar, whose `is` takes only `null`, `true` or `false`"
			} else if err.help == "" {
				err.help = "Rewrite it in standard SQL. SQLite accepts this, but the compiler reads SQL with PostgreSQL's grammar, which can't read this form."
			}
		}
		return Analysis{errors = slice.clone([]Error{err})}
	}
	if len(stmts) != 1 {
		return Analysis{errors = slice.clone([]Error{{second_statement(readable), fmt.aprintf("this has %d statements, and each `sql` block runs exactly one", len(stmts)), ""}})}
	}
	result := analyze_stmt(cat, stmts[0], readable, pairs, own = true, currencies = currencies, zones = zones, stated = stated, replace = mode == .Replace)
	// `insert or replace` always leaves a row, where the `on conflict do nothing` it was read as might not, unless a trigger skips it.
	if mode == .Replace && result.kind == .Insert && result.cardinality == .Optional && !result.trigger_can_skip do result.cardinality = .One
	return result
}

// `text` is what the statement's offsets are in, for the edits a SQLite statement with a `Decimal` needs. `own` is a query of the program's, not the schema's.
analyze_stmt :: proc(cat: ^Catalog, stmt: json.Value, text := "", pairs: []Money_Pair = nil, own := false, currencies: []string = nil, zones: []string = nil, stated: []string = nil, replace := false) -> Analysis {
	a := Analyzer{cat = cat, text = text, pairs = pairs, own = own, currencies = currencies, zones = zones, stated = stated, replace = replace}
	out: Select_Out
	kind: Statement_Kind
	node_kind, body := node(stmt)
	for pass in 0 ..< 2 {
		clear(&a.errors)
		clear(&a.violations)
		clear(&a.violation_set)
		clear(&a.edits)
		clear(&a.lints)
		clear(&a.where_not_null)
		clear(&a.writes)
		clear(&a.money_stack)
		clear(&a.notes)
		a.money_quiet = 0
		a.decimal_refused = false
		a.trigger_can_skip = false
		a.changes = {}
		a.scope = nil
		switch node_kind {
		case "SelectStmt":
			kind = .Select
			out = analyze_select(&a, body, nil)
		case "InsertStmt":
			kind = .Insert
			out = analyze_insert(&a, body)
		case "UpdateStmt":
			kind = .Update
			out = analyze_update(&a, body)
		case "DeleteStmt":
			kind = .Delete
			out = analyze_delete(&a, body)
		case "MergeStmt":
			kind = .Merge
			if cat.dialect == .SQLite {
				fail(&a, -1, "SQLite has no `merge`", "Write `insert ... on conflict (...) do update set ...` instead.")
			} else {
				out = analyze_merge(&a, body)
			}
		case "TruncateStmt":
			a.changes += {.Delete}
			kind = .Utility
			out = Select_Out{card = .Count}
			analyze_truncate(&a, body)
		case "CallStmt":
			// What the procedure does, as a function a `select` calls, where the schema declares it.
			if !cat.declared_funcs || cat.dialect != .Postgres do return Analysis{kind = .Utility, cardinality = .Count}
			kind = .Utility
			out = Select_Out{card = .Count}
		case:
			return Analysis{kind = .Utility, cardinality = .Count, begins = node_kind == "TransactionStmt"}
		}
		// What the functions the schema declares that it calls can break, as `select add_email($1)`. Only for a program's own statement: a view's
		// or a `create table as`'s query, analyzed while the schema loads, keeps nothing of it, and a statement that reads the view follows
		// the view's calls itself.
		if own && cat.declared_funcs && cat.dialect == .Postgres do follow_declared_calls(&a, stmt)
	}
	for &param, i in a.params {
		// SQLite doesn't mind, and anything can be bound as text.
		if a.cat.dialect == .SQLite && (param.type == "" || param.type == UNKNOWN) do param.type = "text"
		// One whose place is already an error, as a value with no column, has nothing more to say.
		said := false
		for e in a.errors do said ||= e.offset == param.location
		if (param.type == "" || param.type == UNKNOWN) && !said {
			fail(&a, param.location, fmt.aprintf("nothing here says what type parameter %d is", i + 1), "Cast it, as in `${x}::int`.")
		}
	}
	// Plain output: unknowns are text by now, and aliases of domains stay as declared.
	for &column in out.cols {
		if column.type == UNKNOWN do column.type = "text"
	}
	slice.stable_sort_by(a.edits[:], proc(x, y: Edit) -> bool {return x.at < y.at || x.at == y.at && x.end < y.end})
	return Analysis {
		kind = kind,
		columns = out.cols,
		params = a.params[:],
		cardinality = out.card,
		violations = a.violations[:],
		errors = a.errors[:],
		edits = a.edits[:],
		decimal_refused = a.decimal_refused,
		lints = a.lints[:],
		where_not_null = a.where_not_null[:],
		writes = a.writes[:],
		changes = a.changes,
		trigger_can_skip = a.trigger_can_skip,
		notes = a.notes[:],
	}
}

@(private = "file")
// Whether writing NULL to a column, as the word and not as a value that might be, is always a mistake. A value that only might be NULL
// is a `NotNullViolation` the query can give instead. SQLite takes NULL for a column with a default in two ways: for its rowid, where it
// means the next one, and under `or replace`, where it means the default. Under `or ignore` it leaves the row out, which may be meant.
never_null :: proc(a: ^Analyzer, column: ^Column, handles_conflicts: bool) -> bool {
	if !column.not_null do return false
	if a.cat.dialect == .SQLite && (column.has_default || handles_conflicts) do return false
	return true
}

fail :: proc(a: ^Analyzer, location: int, message: string, help: string = "") {
	for e in a.errors {
		if e.offset == location && e.message == message do return
	}
	append(&a.errors, Error{location, message, help})
}

// A row of `values` that doesn't have one value for each column written. It points at the first value too many, or at the row's first
// value when there are too few, and names the columns that are left over.
@(private = "file")
wrong_count :: proc(a: ^Analyzer, items: []json.Value, columns: []^Column, fallback: int) {
	n, m := len(items), len(columns)
	location := fallback
	if n > m do location = location_of(items[m])
	else if n > 0 do location = location_of(items[0])
	if location < 0 do location = fallback
	message := fmt.aprintf("%d value%s for %d column%s", n, n == 1 ? "" : "s", m, m == 1 ? "" : "s")
	help := ""
	if n < m {
		left := make([dynamic]string)
		for column in columns[n:] do append(&left, fmt.aprintf("`%s`", column.name))
		help = fmt.aprintf("Nothing here is for %s. Give a value for each, or leave %s out of the column list.", strings.join(left[:], ", "), len(left) == 1 ? "it" : "them")
	} else if n > m {
		help = n - m == 1 ? "Name a column for each value, or take out the last value. Each value goes to a column, in order." : fmt.aprintf("Name a column for each value, or take out the last %d values. Each value goes to a column, in order.", n - m)
	}
	fail(a, location, message, help)
}

@(private = "file")
push_scope :: proc(a: ^Analyzer) -> ^Scope {
	s := new(Scope)
	s.parent = a.scope
	a.scope = s
	return s
}

@(private = "file")
pop_scope :: proc(a: ^Analyzer) {
	a.scope = a.scope.parent
}

// A condition, as `where`, `having` and a join's `on` take. `clause` is which, in backquotes. Rows are picked before they're grouped, so an aggregate can only be in
// `having`, and a window function, which looks across what was picked, in none of them. PostgreSQL refuses what isn't a boolean, where SQLite takes any number.
@(private = "file")
condition :: proc(a: ^Analyzer, n: json.Value, clause: string) {
	aggregates, windows := a.scope.no_aggregates, a.scope.no_windows
	if clause != "`having`" do a.scope.no_aggregates = clause
	a.scope.no_windows = clause
	v := expr(a, n, "bool")
	a.scope.no_aggregates, a.scope.no_windows = aggregates, windows
	set_param(a, v, "bool")
	if a.cat.dialect != .Postgres || v.param != 0 || v.has_literal || v.is_null || v.type == UNKNOWN || v.type == "" do return
	if base_of(a.cat, v.type) == "bool" do return
	fail(a, v.location, fmt.aprintf("%s takes a condition, and this is `%s`", clause, v.type), "Say what's asked of it, as `x is not null`, `x <> 0` or `x = ${...}` do.")
}

@(private = "file")
col_nullable :: proc(c: ^Scope_Col) -> bool {
	if len(c.sources) > 0 {
		if c.where_fact do return false
		for s in c.sources {
			if !col_nullable(s) do return false
		}
		return true
	}
	if c.where_fact do return false
	if c.rel != nil && c.rel.extended do return true
	if c.on_fact do return false
	return c.nullable
}

@(private = "file")
find_cte :: proc(a: ^Analyzer, name: string) -> ^Cte {
	for s := a.scope; s != nil; s = s.parent {
		if cte, ok := s.ctes[name]; ok do return cte
	}
	return nil
}

@(private = "file")
new_rel :: proc(alias: string, type: string) -> ^Rel_Ref {
	r := new(Rel_Ref)
	r.alias, r.type = alias, type
	r.location = -1
	return r
}

@(private = "file")
add_col :: proc(r: ^Rel_Ref, name, type: string, nullable: bool, origin: string = "") -> ^Scope_Col {
	c := new(Scope_Col)
	c.name, c.type, c.nullable, c.rel, c.origin = name, type, nullable, r, origin
	append(&r.cols, c)
	return c
}

@(private = "file")
frame_of :: proc(r: ^Rel_Ref) -> ^Frame {
	f := new(Frame)
	append(&f.rels, r)
	for c in r.cols do append(&f.cols, c)
	return f
}

@(private = "file")
rel_from_relation :: proc(a: ^Analyzer, relation: ^Relation, alias: string) -> ^Rel_Ref {
	r := new_rel(alias != "" ? alias : relation.name, relation.name)
	r.relation = relation
	for column in relation.columns {
		origin := column.origin != "" ? column.origin : strings.concatenate({relation.schema, ".", relation.name, ".", column.name})
		c := add_col(r, column.name, column.type, !column.not_null, origin)
		c.hidden, c.shape, c.kept_as_float = column.hidden, column.shape, column.kept_as_float
		c.elements_not_null = column.elements_not_null || checked_free_of_nulls(relation, column.name) || domain_free_of_nulls(a.cat, column.type) || slice.contains(a.stated, origin)
	}
	return r
}

@(private = "file")
apply_alias :: proc(r: ^Rel_Ref, alias: json.Value) {
	if name := text_of(alias, "aliasname"); name != "" do r.alias, r.renamed = name, true
	names := names_of(field(alias, "colnames"))
	for name, i in names {
		if i < len(r.cols) do r.cols[i].name = name
	}
}

@(private)
find_rel :: proc(a: ^Analyzer, alias: string) -> ^Rel_Ref {
	for s := a.scope; s != nil; s = s.parent {
		for f in s.frames {
			for r in f.rels {
				if r.alias == alias do return r
			}
		}
	}
	return nil
}

// A name's column, searching this query first and then the ones around it.
@(private)
find_scope_col :: proc(a: ^Analyzer, name: string, location: int, local_only: bool = false, quiet: bool = false) -> ^Scope_Col {
	for s := a.scope; s != nil; s = s.parent {
		found: ^Scope_Col
		count := 0
		for f in s.frames {
			for c in f.cols {
				if c.name == name {
					found = c
					count += 1
				}
			}
		}
		if count > 1 {
			if !quiet do fail(a, location, fmt.aprintf("`%s` could be more than one column here", name), fmt.aprintf("Say which, as in `t.%s`.", name))
			return nil
		}
		if count == 1 do return found
		if local_only do return nil
	}
	return nil
}

@(private)
rel_col :: proc(r: ^Rel_Ref, name: string) -> ^Scope_Col {
	for c in r.cols {
		if c.name == name do return c
	}
	return nil
}

@(private = "file")
val_of_col :: proc(c: ^Scope_Col, location: int) -> Val {
	return Val{type = c.type, nullable = col_nullable(c), origin = c.origin, elements_not_null = col_elements_not_null(c), location = location, shape = c.shape, collated = c.collated}
}

// USING's merged column is whichever side isn't NULL, so it has no NULL element only where none of them has.
@(private = "file")
col_elements_not_null :: proc(c: ^Scope_Col) -> bool {
	if len(c.sources) > 0 {
		if c.elements_not_null do return true
		for s in c.sources do if !col_elements_not_null(s) do return false
		return true
	}
	return c.elements_not_null
}

// A column's value where a query names it. One that's a parameter nothing has typed yet is that parameter, so what it's compared with or
// stored in types it: `with r(id) as (values (${id})) ... where items.id = r.id` makes it an `int8`, as `where items.id = ${id}` would.
@(private = "file")
col_val :: proc(a: ^Analyzer, c: ^Scope_Col, location: int) -> Val {
	if c.kept_as_float != "" && !a.as_float do kept_as_float(a, c.origin, c.kept_as_float, location)
	v := val_of_col(c, location)
	v.source = c
	if c.money != nil && c.money.amount do v.money = money_of_col(a, c)
	if c.param == 0 do return v
	p := a.params[c.param - 1]
	if p.type == "" || p.type == UNKNOWN {
		v.type, v.param = UNKNOWN, c.param
	} else {
		v.type = p.type
	}
	return v
}

// The parameter a subquery's or a `with`'s column is, if its type is still to be worked out.
@(private = "file")
untyped_param :: proc(a: ^Analyzer, column: Out_Column, params: []int, i: int) -> int {
	if column.type != UNKNOWN || i >= len(params) || params[i] == 0 do return 0
	p := a.params[params[i] - 1]
	return p.type == "" || p.type == UNKNOWN ? params[i] : 0
}

@(private = "file")
ensure_param :: proc(a: ^Analyzer, number, location: int) -> ^Param {
	for len(a.params) < number do append(&a.params, Param{location = -1})
	p := &a.params[number - 1]
	if p.location < 0 do p.location = location
	return p
}

// A parameter takes the type of the first thing that says what it is.
@(private = "file")
set_param :: proc(a: ^Analyzer, v: Val, type: string, origin: string = "") {
	if a.cat.dialect == .SQLite && type != "" && base_of(a.cat, type) == "numeric" do used_as_decimal(a, v)
	if v.param == 0 || type == "" || type == UNKNOWN || is_polymorphic(type) do return
	p := &a.params[v.param - 1]
	if p.type == "" || p.type == UNKNOWN {
		p.type = type
	} else if p.type != type && !castable(a.cat, p.type, type) {
		fail(a, v.location, fmt.aprintf("parameter %d is used as both `%s` and `%s`", v.param, p.type, type), "Use a separate `${...}`, or cast one of them.")
	}
	if p.origin == "" do p.origin = origin
}

// What's written to a `numeric(p,s)` column has to fit without rounding, which PostgreSQL would do silently. A number written here is checked now, and a
// parameter is marked for the generated code to check before the statement is sent: each item, for a `numeric(p,s)[]`.
@(private = "file")
written_numeric :: proc(a: ^Analyzer, v: Val, column: ^Column, relation: ^Relation) {
	if element, is_array := element_of(a.cat, column.type); is_array && base_of(a.cat, element) == "numeric" {
		if column.precision != 0 && v.param != 0 do hold_to(a, &a.params[v.param - 1], strings.concatenate({relation.name, ".", column.name}), column, true)
		return
	}
	if base_of(a.cat, column.type) != "numeric" do return
	if a.cat.dialect == .SQLite do used_as_decimal(a, v)
	if column.precision == 0 do return
	name := strings.concatenate({relation.name, ".", column.name})
	if v.param != 0 {
		hold_to(a, &a.params[v.param - 1], name, column, false)
	} else if v.number != "" {
		if why := numeric_unfit(v.number, column.precision, column.scale); why != "" {
			fail(a, v.location, fmt.aprintf("`%s` %s, so it doesn't fit `%s`, which is `%s`", v.number, why, name, numeric_kind(a.cat.dialect, column.precision, column.scale)), numeric_unfit_help(a.cat.dialect))
		}
	}
}

// Holds a parameter to a column's digits and places, and to those of any other column it's written to as well: the fewest digits before the
// point and the fewest places of the two, so `${x}` written to `numeric(5, 2)` and `numeric(10, 4)` is held to `(5, 2)`, and not to the last.
// Where neither holds all the other does, what's refused is said with both: "`1.25` has more than 1 places, so it doesn't fit `a`, which is
// `numeric(5, 1)`, and `b`, which is `numeric(6, 3)`: it's held to the places of `a` and the digits before the point of `b`".
@(private = "file")
hold_to :: proc(a: ^Analyzer, p: ^Param, name: string, column: ^Column, array: bool) {
	kind := strings.clone(param_numeric_kind(a.cat.dialect, Param{precision = column.precision, scale = column.scale}, array))
	if p.numeric == "" {
		p.numeric, p.precision, p.scale = name, column.precision, column.scale
		p.numeric_last, p.places_of, p.digits_of = kind, name, name
		return
	}
	places := min(p.scale, column.scale)
	digits := min(p.precision - p.scale, column.precision - column.scale)
	if digits == p.precision - p.scale && places == p.scale do return // what it's held to already holds no more than this column
	if digits == column.precision - column.scale && places == column.scale {
		p.numeric, p.precision, p.scale, p.numeric_kind = name, column.precision, column.scale, ""
		p.numeric_last, p.places_of, p.digits_of = kind, name, name
		return
	}
	if places < p.scale do p.places_of = name
	if digits < p.precision - p.scale do p.digits_of = name
	p.numeric = fmt.aprintf("%s`, which is `%s`, and `%s", p.numeric, p.numeric_last, name)
	p.numeric_last = kind
	// The message's own "`" ends it.
	p.numeric_kind = fmt.aprintf("%s`: it's held to the places of `%s` and the digits before the point of `%s", kind, p.places_of, p.digits_of)
	p.precision, p.scale = digits + places, places
}

// A parameter written to a column as it is, `$1` and not `left($1, 5)` or `$1::varchar(5)`, which SQL makes fit. See `Analysis.writes`.
@(private = "file")
written_as_is :: proc(a: ^Analyzer, value: json.Value, column: ^Column, relation: ^Relation) {
	if !keep_writes do return
	kind, body := node(value)
	if kind != "ParamRef" do return
	if number := int(int_of(body, "number")); number > 0 do append(&a.writes, Write{number, relation, column})
}

// Whether one of a `select`'s targets is a `*`, which can stand for any number of its columns, so the targets after it aren't the columns of the same place.
@(private = "file")
any_star :: proc(targets: []json.Value) -> bool {
	for each in targets {
		_, target := node(each)
		kind, val := node(field(target, "val"))
		steps: []json.Value
		if kind == "ColumnRef" do steps = as_list(field(val, "fields"))
		if kind == "A_Indirection" do steps = as_list(field(val, "indirection"))
		for step in steps do if step_kind, _ := node(step); step_kind == "A_Star" do return true
	}
	return false
}

// What a parameter's `numeric(p,s)` column is declared as, for a message: an array's with `[]`.
param_numeric_kind :: proc(dialect: Dialect, p: Param, array := false) -> string {
	if p.numeric_kind != "" do return p.numeric_kind
	kind := numeric_kind(dialect, p.precision, p.scale)
	return array ? fmt.tprintf("%s[]", kind) : kind
}

// What a `numeric(p,s)` column is declared as, for a message.
numeric_kind :: proc(dialect: Dialect, precision, scale: int) -> string {
	if dialect == .SQLite do return fmt.aprintf("text(%d, %d) collate decimal", precision, scale)
	return fmt.aprintf("numeric(%d, %d)", precision, scale)
}

numeric_unfit_help :: proc(dialect: Dialect) -> string {
	if dialect == .SQLite do return "Write it as it's to be kept. SQLite doesn't check the digits and places its type allows."
	return "Write it as it's to be kept. PostgreSQL would round it without a word."
}

// Why a number written as `text` doesn't fit `numeric(precision, scale)` as it is, or "". As `Decimal.__toNumeric` has it for a value from the program.
numeric_unfit :: proc(text: string, precision, scale: int) -> string {
	mantissa, exponent := text, 0
	if at := strings.index_any(text, "eE"); at >= 0 {
		mantissa = text[:at]
		n, _ := strconv.parse_int(text[at + 1:])
		exponent = n
	}
	mantissa = strings.trim_left(mantissa, "+-")
	digits := strings.builder_make(context.temp_allocator)
	point := -1
	for c, i in mantissa {
		if c == '.' {
			point = i
		} else {
			strings.write_rune(&digits, c)
		}
	}
	d := strings.to_string(digits)
	before := (point < 0 ? len(d) : point) + exponent // digits before the point
	for len(d) > 0 && d[0] == '0' {
		d = d[1:]
		before -= 1
	}
	d = strings.trim_right(d, "0")
	if d == "" do return ""
	if places := len(d) - before; places > scale {
		return scale >= 0 ? fmt.aprintf("has more than %d places", scale) : fmt.aprintf("isn't a whole number of 1%s", strings.repeat("0", -scale, context.temp_allocator))
	}
	if before > precision - scale {
		return precision - scale > 0 ? fmt.aprintf("has more than %d digits before the point", precision - scale) : fmt.aprintf("has to be less than 1e%d", precision - scale)
	}
	return ""
}

@(private = "file")
castable :: proc(cat: ^Catalog, from, to: string) -> bool {
	a, b := base_of(cat, from), base_of(cat, to)
	if a == b do return true
	_, forward := cat.casts[Cast_Key{a, b}]
	_, backward := cat.casts[Cast_Key{b, a}]
	return forward || backward
}

// Only where NULL means something can a parameter be NULL. `x = ${maybe}` isn't one of those: it's never true.
@(private = "file")
allow_null :: proc(a: ^Analyzer, v: Val) {
	if v.param != 0 do a.params[v.param - 1].nullable = true
}

// And an array's element only where it's written to a column that can hold one: not one whose `check`, domain or `column` line rules it out,
// as a value that can be NULL isn't taken for a `not null` column.
@(private = "file")
allow_null_elements :: proc(a: ^Analyzer, v: Val, relation: ^Relation, column: ^Column) {
	if v.param == 0 || !is_array(a.cat, column.type) do return
	origin := column.origin != "" ? column.origin : strings.concatenate({relation.schema, ".", relation.name, ".", column.name})
	if checked_free_of_nulls(relation, column.name, written = true) || domain_free_of_nulls(a.cat, column.type) || slice.contains(a.stated, origin) do return
	a.params[v.param - 1].elements_nullable = true
}

@(private = "file")
expr :: proc(a: ^Analyzer, n: json.Value, hint: string = "") -> Val {
	kind, body := node(n)
	location := int(int_of(body, "location", -1))
	switch kind {
	case "":
		return Val{type = UNKNOWN, location = -1}
	case "A_Const":
		return const_val(a, body, location)
	case "ColumnRef":
		return column_ref(a, body, location)
	case "ParamRef":
		number := int(int_of(body, "number"))
		p := ensure_param(a, number, location)
		// A list sent as an array is a `List<T>`, which can't hold a NULL.
		v := Val{type = (p.type != "" ? p.type : UNKNOWN), param = number, nullable = p.nullable, elements_not_null = true, location = location}
		if p.type == "" && hint != "" do set_param(a, v, hint)
		return v
	case "TypeCast":
		return type_cast(a, body, location)
	case "A_Expr":
		return a_expr(a, body, location)
	case "BoolExpr":
		nullable := false
		// What one side of an `and` says of a currency holds where the other is worked out.
		pushed := a.money_on && text_of(body, "boolop") == "AND_EXPR" ? money_push(a, n) : 0
		for arg in as_list(field(body, "args")) {
			v := expr(a, arg, "bool")
			set_param(a, v, "bool")
			if v.nullable do nullable = true
		}
		money_pop(a, pushed)
		return Val{type = "bool", nullable = nullable, location = location}
	case "NullTest":
		v := expr(a, field(body, "arg"))
		allow_null(a, v)
		return Val{type = "bool", location = location}
	case "BooleanTest":
		v := expr(a, field(body, "arg"), "bool")
		set_param(a, v, "bool")
		allow_null(a, v)
		return Val{type = "bool", location = location}
	case "FuncCall":
		v, _ := func_call(a, body, location)
		return v
	case "CaseExpr":
		return case_expr(a, body, location, hint)
	case "CoalesceExpr", "MinMaxExpr":
		return coalesce(a, as_list(field(body, "args")), location, kind == "CoalesceExpr" ? "COALESCE" : "GREATEST/LEAST", hint)
	case "SubLink":
		return sub_link(a, body, location)
	case "A_ArrayExpr":
		return array_expr(a, body, location, hint)
	case "A_Indirection":
		return indirection(a, body, location)
	case "RowExpr":
		for arg in as_list(field(body, "args")) do expr(a, arg)
		return Val{type = "record", location = location}
	case "SQLValueFunction":
		if a.cat.dialect == .SQLite do return Val{type = "text", location = location}
		time_value_function(a, text_of(body, "op"), location)
		return value_function(text_of(body, "op"), location)
	case "CollateClause":
		v := expr(a, field(body, "arg"), hint)
		if a.cat.dialect == .SQLite && base_of(a.cat, v.type) == "numeric" {
			// What it's compared by is said here, over the column's own.
			_, name := last_name(field(body, "collname"))
			v.collated = strings.equal_fold(name, "decimal")
			if !v.collated do v.origin = ""
		}
		return v
	case "GroupingFunc":
		for arg in as_list(field(body, "args")) do expr(a, arg)
		return Val{type = "int4", location = location}
	case "MergeSupportFunc":
		return Val{type = "text", location = location} // `merge_action()`, which is `INSERT`, `UPDATE` or `DELETE`
	case "SetToDefault":
		return Val{type = UNKNOWN, location = location}
	case "NamedArgExpr":
		return expr(a, field(body, "arg"), hint)
	}
	fail(a, location, fmt.aprintf("`%s` isn't supported yet", kind), "Cast the expression to say its type, or simplify it.")
	return Val{type = UNKNOWN, nullable = true, location = location}
}

@(private = "file")
const_val :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	if flag_of(body, "isnull") do return Val{type = UNKNOWN, nullable = true, location = location, is_null = true}
	if a.cat.dialect == .SQLite {
		if has(body, "ival") do return Val{type = "int8", location = location, number = fmt.aprintf("%d", int_of(field(body, "ival"), "ival", 0))}
		if has(body, "bsval") do return Val{type = "bytea", location = location} // x'ab'
		if has(body, "fval") {
			text := text_of(field(body, "fval"), "fval")
			return Val{type = strings.contains_any(text, ".eE") ? "float8" : "int8", location = location, number = text}
		}
	}
	if has(body, "ival") do return Val{type = "int4", location = location, number = fmt.aprintf("%d", int_of(field(body, "ival"), "ival", 0))}
	if has(body, "boolval") do return Val{type = "bool", location = location}
	if has(body, "bsval") do return Val{type = "bit", location = location}
	if has(body, "sval") {
		literal := text_of(field(body, "sval"), "sval")
		return Val{type = UNKNOWN, has_literal = true, literal = literal, elements_not_null = literal_free_of_nulls(literal), location = location}
	}
	if has(body, "fval") {
		text := text_of(field(body, "fval"), "fval")
		// An integer too big for int4 is an int8 if it fits, and a numeric if not.
		if !strings.contains_any(text, ".eE") {
			if _, ok := strconv.parse_i64(text); ok do return Val{type = "int8", location = location, number = text}
		}
		return Val{type = "numeric", location = location, number = text}
	}
	return Val{type = UNKNOWN, nullable = true, location = location}
}

@(private = "file")
column_ref :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	fields := as_list(field(body, "fields"))
	names := names_of(field(body, "fields"))
	star := len(fields) > 0 && len(names) < len(fields)
	if star {
		// `count(t.*)` and `row_to_json(t.*)`: the whole row.
		if len(names) == 1 {
			if r := find_rel(a, names[0]); r != nil do return Val{type = r.type != "" ? r.type : "record", location = location}
		}
		return Val{type = "record", location = location}
	}
	switch len(names) {
	case 1:
		if c := find_scope_col(a, names[0], location); c != nil do return col_val(a, c, location)
		if r := find_rel(a, names[0]); r != nil {
			return Val{type = r.type != "" ? r.type : "record", nullable = r.extended, location = location, row = r}
		}
		if find_ambiguous(a, names[0]) do return Val{type = UNKNOWN, nullable = true, location = location}
		if a.cat.dialect == .SQLite && is_rowid_name(names[0]) do return Val{type = "int8", location = location}
		if !a.unknown_table do fail(a, location, fmt.aprintf("there's no column named `%s` here", names[0]), columns_hint(a))
	case 2, 3:
		alias := names[len(names) - 2]
		name := names[len(names) - 1]
		r := find_rel(a, alias)
		if r == nil {
			if !a.unknown_table do fail(a, location, fmt.aprintf("`%s` isn't a table in this query", alias))
			return Val{type = UNKNOWN, nullable = true, location = location}
		}
		if c := rel_col(r, name); c != nil do return col_val(a, c, location)
		if a.cat.dialect == .SQLite && is_rowid_name(name) do return Val{type = "int8", nullable = r.extended, location = location}
		if !a.unknown_table do fail(a, location, fmt.aprintf("`%s` has no column named `%s`", alias, name), rel_hint(r))
	}
	return Val{type = UNKNOWN, nullable = true, location = location}
}

// `select name, max(age) from users` is legal in SQLite, and gives a row with a NULL `name` when there aren't any users.
@(private = "file")
bare_columns_can_be_null :: proc(a: ^Analyzer, targets: json.Value, cols: []Out_Column) {
	list := as_list(targets)
	for &column, i in cols {
		// A `*` means there's no lining these up, and everything in it is bare anyway.
		if len(list) != len(cols) || has_bare_column(a, field(field(list[i], "ResTarget"), "val")) do column.nullable = true
	}
}

@(private = "file")
has_bare_column :: proc(a: ^Analyzer, v: json.Value) -> bool {
	#partial switch x in v {
	case json.Array:
		for item in x {
			if has_bare_column(a, item) do return true
		}
	case json.Object:
		for key, value in x {
			switch key {
			case "ColumnRef":
				return true
			case "SubLink":
				continue // a scope of its own
			case "FuncCall":
				if is_aggregate_call(a, value) do continue
			}
			if has_bare_column(a, value) do return true
		}
	}
	return false
}

@(private = "file")
is_aggregate_call :: proc(a: ^Analyzer, call: json.Value) -> bool {
	if has(call, "over") do return false
	_, name := last_name(field(call, "funcname"))
	count := len(as_list(field(call, "args")))
	declared := a.cat.funcs[name]
	for fn in declared {
		if fn.kind == 'a' && len(fn.args) == count do return true
	}
	return flag_of(call, "agg_star")
}

// Every ordinary SQLite table has these, unlisted. SQLite has already refused a table without one.
@(private = "file")
is_rowid_name :: proc(name: string) -> bool {
	return strings.equal_fold(name, "rowid") || strings.equal_fold(name, "_rowid_") || strings.equal_fold(name, "oid")
}

// The ambiguous case has already been reported by the lookup.
@(private = "file")
find_ambiguous :: proc(a: ^Analyzer, name: string) -> bool {
	for s := a.scope; s != nil; s = s.parent {
		count := 0
		for f in s.frames {
			for c in f.cols {
				if c.name == name do count += 1
			}
		}
		if count > 0 do return count > 1
	}
	return false
}

@(private = "file")
rel_hint :: proc(r: ^Rel_Ref) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "It has ")
	for c, i in r.cols {
		if i > 0 do strings.write_string(&b, ", ")
		if i >= 12 {
			strings.write_string(&b, "...")
			break
		}
		fmt.sbprintf(&b, "`%s`", c.name)
	}
	strings.write_string(&b, ".")
	return strings.to_string(b)
}

@(private = "file")
columns_hint :: proc(a: ^Analyzer) -> string {
	if a.scope == nil || len(a.scope.frames) == 0 do return ""
	return rel_hint_frames(a.scope)
}

@(private = "file")
rel_hint_frames :: proc(s: ^Scope) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "This query can see ")
	n := 0
	for f in s.frames {
		for c in f.cols {
			if n > 0 do strings.write_string(&b, ", ")
			if n >= 12 {
				strings.write_string(&b, "...")
				return strings.to_string(b)
			}
			fmt.sbprintf(&b, "`%s`", c.name)
			n += 1
		}
	}
	strings.write_string(&b, ".")
	return strings.to_string(b)
}

@(private = "file")
known_type :: proc(a: ^Analyzer, name: string) -> bool {
	if name in a.cat.types do return true
	if strings.has_prefix(name, "_") do return name[1:] in a.cat.types
	return find_relation(a.cat, "", name) != nil
}

@(private = "file")
type_cast :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	target, _ := type_name(field(body, "typeName"))
	if a.cat.dialect == .SQLite do target = sqlite_cast_type(target)
	if !known_type(a, target) {
		fail(a, location, fmt.aprintf("there's no type named `%s`", target), "Declare it in the schema.")
	}
	was_float := a.as_float
	a.as_float = was_float || target == "float8" || target == "int8" || target == "text"
	v := expr(a, field(body, "arg"), target)
	a.as_float = was_float
	if v.param != 0 do set_param(a, v, target)
	time_cast(a, v, target, location)
	// A cast says what it wants this to be, so it keeps no shape: `::text` and `::jsonb` are how to pass JSON along without reading it.
	is_json := target == "json" || target == "jsonb"
	empty_list := is_json && v.has_literal && v.literal == "[]"
	empty_object := is_json && v.has_literal && v.literal == "{}"
	// An array cast to another keeps its elements, and a domain whose check rules NULL out checks each that's cast to it.
	elements := is_array(a.cat, target) && (v.elements_not_null && (v.type == UNKNOWN || is_array(a.cat, v.type)) || domain_free_of_nulls(a.cat, target))
	return Val{type = target, nullable = v.nullable, param = v.param, elements_not_null = elements, location = location, empty_list = empty_list, empty_object = empty_object, is_null = v.is_null}
}

@(private = "file")
common_type :: proc(a: ^Analyzer, vals: []Val, location: int, what: string, hint: string = "") -> string {
	types := make([]string, len(vals), context.temp_allocator)
	all_unknown := true
	for v, i in vals {
		types[i] = v.type
		if v.type != UNKNOWN do all_unknown = false
	}
	type, ok := common_of(a.cat, types)
	if all_unknown && hint != "" do type = hint
	// On SQLite a `Decimal` among numbers makes them all one, as its text, which a float would lose digits of.
	if a.cat.dialect == .SQLite && ok && type != "numeric" && category_of(a.cat, base_of(a.cat, type)) == 'N' {
		decimal := hint != "" && base_of(a.cat, hint) == "numeric"
		for v in vals do if base_of(a.cat, v.type) == "numeric" do decimal = true
		if decimal do type = "numeric"
	}
	if !ok {
		fail(a, location, fmt.aprintf("the branches of this %s have different types: `%s` and others", what, type), "Cast them to one type.")
	}
	for v in vals do set_param(a, v, type, v.origin)
	check_enum_literals(a, vals, type)
	time_common(a, vals, type)
	return type
}

// A literal against an enum has to be one of its values, so a typo is a compile error.
@(private = "file")
check_enum_literals :: proc(a: ^Analyzer, vals: []Val, type: string) {
	info := a.cat.types[base_of(a.cat, type)]
	if info == nil || info.kind != 'e' do return
	for v in vals {
		if !v.has_literal do continue
		found := false
		for label in info.labels {
			if label == v.literal do found = true
		}
		if !found {
			b := strings.builder_make()
			for label, i in info.labels {
				if i > 0 do strings.write_string(&b, ", ")
				fmt.sbprintf(&b, "'%s'", label)
			}
			fail(a, v.location, fmt.aprintf("'%s' isn't a value of `%s`", v.literal, type), fmt.aprintf("It has %s.", strings.to_string(b)))
		}
	}
}

@(private)
oper_name :: proc(v: json.Value) -> string {
	_, name := last_name(v)
	return name
}

@(private = "file")
resolve_oper :: proc(a: ^Analyzer, name: string, left, right: Val, has_left: bool, location: int) -> Val {
	if a.cat.dialect == .SQLite && !decimal_operator(a, name, left, right, has_left, location) do return Val{type = UNKNOWN, nullable = true, location = location}
	money := a.money_on ? money_operator(a, name, left, right, has_left, location) : nil
	candidates := make([dynamic]Candidate, context.temp_allocator)
	declared := a.cat.opers[name] // ranging over the lookup itself crashes when the key is missing
	for o in declared {
		if has_left != (o.left != "") do continue
		append(&candidates, has_left ? Candidate{oper = o, args = slice.clone([]string{o.left, o.right}, context.temp_allocator)} : Candidate{oper = o, args = slice.clone([]string{o.right}, context.temp_allocator)})
	}
	inputs := has_left ? []string{left.type, right.type} : []string{right.type}
	best, ambiguous := select_candidate(a.cat, candidates[:], inputs)
	if best == nil {
		// SQLite's own words for its types, which a SQLite program's schema uses.
		said :: proc(a: ^Analyzer, type: string) -> string {
			if type == UNKNOWN do return "unknown"
			if a.cat.dialect != .SQLite do return type
			switch type {
			case "int8": return "integer"
			case "float8": return "real"
			case "bytea": return "blob"
			}
			return type
		}
		show_left := has_left ? fmt.tprintf("`%s` and ", said(a, left.type)) : ""
		message := ambiguous ? fmt.aprintf("`%s` could mean more than one operator for %s`%s`", name, show_left, said(a, right.type)) : fmt.aprintf("there's no `%s` for %s`%s`", name, show_left, said(a, right.type))
		fail(a, location, message, has_left ? code_and_number(a, left, right) : "Cast one side so the types match.")
		return Val{type = UNKNOWN, nullable = true, location = location}
	}
	result := resolve_polymorphic(a.cat, best.args, inputs, best.oper.result)
	if result == UNKNOWN do result = "text"
	if has_left {
		// `id = ${x}` makes x an id. `id + ${x}` and `note like ${x}` don't.
		compares := false
		switch name {
		case "=", "<>", "<", ">", "<=", ">=":
			compares = true
		}
		param_type := func_param_type(a, best.args[0], best.args, inputs)
		set_param(a, left, param_type, compares ? right.origin : "")
		param_type = func_param_type(a, best.args[1], best.args, inputs)
		set_param(a, right, param_type, compares ? left.origin : "")
		info := left.type != UNKNOWN ? left.type : right.type
		check_enum_literals(a, {left, right}, info)
		if compares do key_literal(a, left, right)
		time_operator(a, left, right, best.args, location)
	} else {
		set_param(a, right, best.args[0])
	}
	nullable := left.nullable || right.nullable || !best.oper.strict || oper_can_find_nothing(name)
	// `||` of arrays, or of an array and an element, has what each side brings.
	elements := false
	if name == "||" && has_left && is_array(a.cat, result) {
		elements = (is_array(a.cat, left.type) ? left.elements_not_null : !left.nullable) && (is_array(a.cat, right.type) ? right.elements_not_null : !right.nullable)
	}
	return Val{type = result, nullable = nullable, elements_not_null = elements, location = location, money = money}
}

// The help for two values whose types don't meet: a currency's code beside its number goes through `money_currency`, as both are `Currency` in
// the program. Anything else is cast.
@(private = "file")
code_and_number :: proc(a: ^Analyzer, left, right: Val) -> string {
	plain :: "Cast one side so the types match."
	if len(a.currencies) == 0 || left.source == nil || right.source == nil do return plain
	if !slice.contains(a.currencies, left.origin) || !slice.contains(a.currencies, right.origin) do return plain
	code, number := left, right
	if category_of(a.cat, base_of(a.cat, left.type)) == 'N' do code, number = right, left
	if category_of(a.cat, base_of(a.cat, number.type)) != 'N' || category_of(a.cat, base_of(a.cat, code.type)) == 'N' do return plain
	return fmt.aprintf("`%s` is a currency's code and `%s` its number, so join the table of currencies: `join money_currency c on c.code = %s and c.number = %s`.", written_col(a, code.source), written_col(a, number.source), written_col(a, code.source), written_col(a, number.source))
}

// A name written beside a column that holds a zone's key or a currency's number, as `due_zone = 'Europe/Oslo'`, which PostgreSQL can't read as
// a number, and SQLite finds equal to none.
@(private = "file")
key_literal :: proc(a: ^Analyzer, left, right: Val) {
	for pair in ([][2]Val{{left, right}, {right, left}}) {
		column, written := pair[0], pair[1]
		if column.source == nil || !written.has_literal || category_of(a.cat, base_of(a.cat, column.type)) != 'N' do continue
		zone := slice.contains(a.zones, column.origin)
		if !zone && !slice.contains(a.currencies, column.origin) do continue
		if _, is_number := strconv.parse_int(strings.trim_space(written.literal)); is_number do continue
		name := written_col(a, column.source)
		if zone {
			fail(a, written.location, fmt.aprintf("`%s` holds a zone's key, and `'%s'` is a name", name, written.literal), fmt.aprintf("Pass the zone as `${{zone}}`, which sends its key, or join `time_zone` for its name: `join time_zone z on z.key = %s ... where z.name = '%s'`.", name, written.literal))
		} else {
			fail(a, written.location, fmt.aprintf("`%s` holds a currency's number, and `'%s'` is a code", name, written.literal), fmt.aprintf("Pass the currency as `${{Currency.%s}}`, which sends its number, or join `money_currency` for its code: `join money_currency c on c.number = %s ... where c.code = '%s'`.", len(written.literal) == 3 ? written.literal : "NOK", name, written.literal))
		}
	}
}

// A table a library makes, as `money_currency`, is there once the schema names it.
@(private = "file")
tables_help :: proc(name: string) -> string {
	if name == "money_currency" do return "Name it in the schema, as `references money_currency (number)`, and `import std/money` makes it."
	if name == "time_zone" do return "Name it in the schema, as `references time_zone (key)`, and `import std/time` makes it."
	return "Tables come from the schema."
}

// What a parameter becomes when passed where a signature says `arg`.
@(private = "file")
func_param_type :: proc(a: ^Analyzer, arg: string, args, inputs: []string) -> string {
	if !is_polymorphic(arg) do return arg
	resolved := resolve_polymorphic(a.cat, args, inputs, arg)
	return resolved
}

@(private)
row_args :: proc(n: json.Value) -> ([]json.Value, bool) {
	kind, body := node(n)
	if kind == "RowExpr" do return as_list(field(body, "args")), true
	return nil, false
}

@(private = "file")
a_expr :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	kind := text_of(body, "kind")
	lexpr := field(body, "lexpr")
	rexpr := field(body, "rexpr")
	name := oper_name(field(body, "name"))
	switch kind {
	case "AEXPR_OP", "AEXPR_LIKE", "AEXPR_ILIKE", "AEXPR_SIMILAR":
		// `(a, b) = (c, d)` compares each pair.
		if left_row, is_row := row_args(lexpr); is_row {
			if right_row, both := row_args(rexpr); both && len(left_row) == len(right_row) {
				nullable := false
				// `(total_amount, total_currency) = ($2, $3)` is a whole pair, which isn't an amount compared with a number.
				whole := a.money_on ? money_whole_pair(a, name, left_row) : nil
				for item, i in left_row {
					l := expr(a, item)
					r := expr(a, right_row[i])
					quiet := whole != nil && whole[i]
					if quiet do a.money_quiet += 1
					if resolve_oper(a, name, l, r, true, location).nullable do nullable = true
					if quiet do a.money_quiet -= 1
				}
				return Val{type = "bool", nullable = nullable, location = location}
			}
		}
		if lexpr == nil {
			r := expr(a, rexpr)
			return resolve_oper(a, name, {}, r, false, location)
		}
		l := expr(a, lexpr)
		r := expr(a, rexpr)
		return resolve_oper(a, name, l, r, true, location)
	case "AEXPR_OP_ANY", "AEXPR_OP_ALL":
		l := expr(a, lexpr)
		r := expr(a, rexpr)
		element := UNKNOWN
		array_is_param := r.type == UNKNOWN
		if !array_is_param {
			e, ok := element_of(a.cat, r.type)
			if !ok {
				fail(a, location, fmt.aprintf("`any` and `all` need an array, but this is `%s`", r.type))
				return Val{type = "bool", nullable = true, location = location}
			}
			element = e
		}
		element_val := Val{type = element, location = location}
		result := resolve_oper(a, name, l, element_val, true, location)
		if array_is_param {
			element_type := base_of(a.cat, l.type)
			if l.type == UNKNOWN do element_type = "text"
			set_param(a, r, array_of(element_type), l.origin)
		}
		_ = result
		return Val{type = "bool", nullable = l.nullable || r.nullable || !r.elements_not_null, location = location}
	case "AEXPR_DISTINCT", "AEXPR_NOT_DISTINCT":
		l := expr(a, lexpr)
		r := expr(a, rexpr)
		allow_null(a, l)
		allow_null(a, r)
		resolve_oper(a, "=", l, r, true, location)
		return Val{type = "bool", location = location}
	case "AEXPR_NULLIF":
		l := expr(a, lexpr)
		r := expr(a, rexpr)
		resolve_oper(a, "=", l, r, true, location)
		type := l.type
		if type == UNKNOWN do type = r.type
		return Val{type = type, nullable = true, location = location, money = money_worked_out(l.money)}
	case "AEXPR_IN":
		_, left_is_row := row_args(lexpr)
		l := expr(a, lexpr)
		nullable := l.nullable
		items := as_list(rexpr)
		vals := make([dynamic]Val)
		append(&vals, l)
		for item in items {
			v := expr(a, item)
			if v.nullable do nullable = true
			append(&vals, v)
		}
		if !left_is_row {
			if a.money_on do money_in_list(a, vals[:], location)
			type := common_type(a, vals[:], location, "IN list")
			for v in vals do set_param(a, v, type, l.origin)
			// SQLite compares each with the left side's collation.
			if a.cat.dialect == .SQLite && base_of(a.cat, type) == "numeric" && !sorts_as_decimal(a, l) {
				fail_decimal(a, location, "SQLite would compare this `Decimal` with each item a character at a time, as what's on the left isn't a decimal column", "Put a decimal column on the left, or write `x collate decimal in (...)`.")
			}
		}
		return Val{type = "bool", nullable = nullable, location = location}
	case "AEXPR_BETWEEN", "AEXPR_NOT_BETWEEN", "AEXPR_BETWEEN_SYM", "AEXPR_NOT_BETWEEN_SYM":
		l := expr(a, lexpr)
		nullable := l.nullable
		for item in as_list(rexpr) {
			v := expr(a, item)
			if resolve_oper(a, ">=", l, v, true, location).nullable do nullable = true
		}
		return Val{type = "bool", nullable = nullable, location = location}
	}
	fail(a, location, fmt.aprintf("`%s` isn't supported yet", kind))
	return Val{type = UNKNOWN, nullable = true, location = location}
}

@(private = "file")
coalesce :: proc(a: ^Analyzer, args: []json.Value, location: int, what, hint: string) -> Val {
	vals := make([dynamic]Val)
	for arg in args do append(&vals, expr(a, arg, hint))
	type := common_type(a, vals[:], location, what, hint)
	nullable := true
	for v in vals {
		allow_null(a, v)
		if !v.nullable do nullable = false
	}
	money := a.money_on ? money_one_of(a, vals[:], location) : nil
	return Val{type = type, nullable = nullable, elements_not_null = each_free_of_nulls(vals[:]), location = location, shape = merged_shape(vals[:]), money = money}
}

// Whether each of the values something gives one of, as `coalesce` and `case` do, is an array with no NULL element, as `'{}'` is. The word
// `null` brings none.
@(private = "file")
each_free_of_nulls :: proc(vals: []Val) -> bool {
	for v in vals do if !v.is_null && !v.elements_not_null do return false
	return true
}

// SQLite's `ifnull` and `iif` are functions with no type of their own: they give what their arguments give.
@(private = "file")
sqlite_special :: proc(a: ^Analyzer, name: string, args: []json.Value, location: int) -> (Val, bool) {
	switch name {
	case "ifnull":
		if len(args) == 2 do return coalesce(a, args, location, "IFNULL", ""), true
	case "iif", "if":
		if len(args) < 2 || len(args) > 3 do return {}, false
		condition := expr(a, args[0], "bool")
		set_param(a, condition, "bool")
		vals := make([dynamic]Val)
		nullable := len(args) == 2
		for arg, i in args[1:] {
			pushed := a.money_on && i == 0 ? money_push_when(a, nil, args[0]) : 0
			v := expr(a, arg)
			money_pop(a, pushed)
			if v.nullable do nullable = true
			append(&vals, v)
		}
		money := a.money_on ? money_one_of(a, vals[:], location) : nil
		return Val{type = common_type(a, vals[:], location, "IIF"), nullable = nullable, location = location, shape = merged_shape(vals[:]), money = money}, true
	}
	return {}, false
}

@(private = "file")
SQLITE_SPECIAL_FUNC := Func{kind = 'f'}

@(private = "file")
case_expr :: proc(a: ^Analyzer, body: json.Value, location: int, hint: string) -> Val {
	subject: Val
	has_subject := has(body, "arg")
	if has_subject do subject = expr(a, field(body, "arg"))
	vals := make([dynamic]Val)
	nullable := false
	for clause in as_list(field(body, "args")) {
		_, w := node(clause)
		if has_subject {
			resolve_oper(a, "=", subject, expr(a, field(w, "expr")), true, location)
		} else {
			v := expr(a, field(w, "expr"), "bool")
			set_param(a, v, "bool")
		}
		// What a `when` says of a currency holds in its `then`.
		pushed := a.money_on ? money_push_when(a, has_subject ? field(body, "arg") : nil, field(w, "expr")) : 0
		v := expr(a, field(w, "result"), hint)
		money_pop(a, pushed)
		if v.nullable do nullable = true
		append(&vals, v)
	}
	if has(body, "defresult") {
		v := expr(a, field(body, "defresult"), hint)
		if v.nullable do nullable = true
		append(&vals, v)
	} else {
		nullable = true
	}
	type := common_type(a, vals[:], location, "CASE", hint)
	money := a.money_on ? money_one_of(a, vals[:], location) : nil
	return Val{type = type, nullable = nullable, elements_not_null = each_free_of_nulls(vals[:]), location = location, shape = merged_shape(vals[:]), money = money}
}

@(private = "file")
sub_link :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	kind := text_of(body, "subLinkType")
	subject: Val
	has_subject := has(body, "testexpr")
	if has_subject do subject = expr(a, field(body, "testexpr"))
	_, query := node(field(body, "subselect"))
	// `x in (values (${a}), (${b}))`: what's listed is compared with `x`, which is the only thing saying what those are.
	hints: []string
	if has_subject && (kind == "ANY_SUBLINK" || kind == "ALL_SUBLINK") && subject.type != UNKNOWN do hints = []string{subject.type}
	out := analyze_select(a, query, hints)
	if hints != nil && len(out.params) == 1 && out.params[0] != 0 {
		set_param(a, Val{param = out.params[0], location = location}, subject.type, subject.origin)
	}
	switch kind {
	case "EXISTS_SUBLINK":
		return Val{type = "bool", location = location}
	case "ARRAY_SUBLINK":
		if len(out.cols) != 1 {
			fail(a, location, "an `array(...)` subquery must give one column")
			return Val{type = UNKNOWN, location = location}
		}
		column := out.cols[0]
		type := column.type == UNKNOWN ? "text" : column.type
		return Val{type = is_array(a.cat, type) ? type : array_of(base_of(a.cat, type)), elements_not_null = !column.nullable, location = location}
	case "EXPR_SUBLINK":
		if len(out.cols) != 1 {
			fail(a, location, "a subquery used as a value must give one column")
			return Val{type = UNKNOWN, nullable = true, location = location}
		}
		column := out.cols[0]
		// A parameter nothing has typed yet, as `(select r.qty from r)` of a `with r(qty) as (values ${rows})`, is typed by where the subquery's value goes.
		if p := untyped_param(a, column, out.params, 0); p != 0 do return Val{type = UNKNOWN, param = p, nullable = true, location = location}
		// Empty gives NULL, unless it can't be empty.
		return Val{type = column.type == UNKNOWN ? "text" : column.type, nullable = column.nullable || out.card != .One, elements_not_null = column.elements_not_null, location = location, shape = column.shape, money = money_from_subquery(a, column)}
	case "ANY_SUBLINK", "ALL_SUBLINK":
		row, subject_is_row := row_args(field(body, "testexpr"))
		if wanted := subject_is_row ? len(row) : 1; a.cat.dialect == .Postgres && len(out.cols) != wanted && len(out.cols) > 0 {
			fail(a, location, fmt.aprintf("this subquery gives %d columns, to compare with %d", len(out.cols), wanted), wanted == 1 ? "Select the one column that's compared." : "Select as many as are in the parentheses on the left.")
		}
		nullable := subject.nullable
		for column in out.cols {
			if column.nullable do nullable = true
		}
		if !subject_is_row && len(out.cols) == 1 {
			name := has(body, "operName") ? oper_name(field(body, "operName")) : "="
			column := out.cols[0]
			resolve_oper(a, name, subject, Val{type = column.type, origin = column.origin, location = location, money = money_from_subquery(a, column)}, true, location)
		}
		return Val{type = "bool", nullable = nullable, location = location}
	}
	fail(a, location, fmt.aprintf("`%s` isn't supported yet", kind))
	return Val{type = UNKNOWN, nullable = true, location = location}
}

@(private = "file")
array_expr :: proc(a: ^Analyzer, body: json.Value, location: int, hint: string) -> Val {
	element_hint := ""
	if hint != "" {
		if e, ok := element_of(a.cat, hint); ok do element_hint = e
	}
	vals := make([dynamic]Val)
	nullable := false
	for item in as_list(field(body, "elements")) {
		v := expr(a, item, element_hint)
		if v.nullable || !v.elements_not_null && is_array(a.cat, v.type) do nullable = true
		append(&vals, v)
	}
	if len(vals) == 0 {
		if hint != "" do return Val{type = hint, elements_not_null = true, location = location}
		fail(a, location, "an empty `array[]` needs a cast to say what it holds", "As in `array[]::int[]`.")
		return Val{type = UNKNOWN, location = location}
	}
	type := common_type(a, vals[:], location, "array", element_hint)
	// `array[array[1], array[2]]` stays an `_int4`: PostgreSQL has no arrays of arrays.
	return Val{type = is_array(a.cat, type) ? type : array_of(base_of(a.cat, type)), elements_not_null = !nullable, location = location}
}

@(private = "file")
indirection :: proc(a: ^Analyzer, body: json.Value, location: int) -> Val {
	v := expr(a, field(body, "arg"))
	for step in as_list(field(body, "indirection")) {
		kind, part := node(step)
		switch kind {
		case "A_Indices":
			index_type := base_of(a.cat, v.type) == "jsonb" ? "text" : "int4"
			if has(part, "lidx") {
				i := expr(a, field(part, "lidx"), index_type)
				set_param(a, i, index_type)
			}
			if has(part, "uidx") {
				i := expr(a, field(part, "uidx"), index_type)
				set_param(a, i, index_type)
			}
			if flag_of(part, "is_slice") {
				v = Val{type = v.type, nullable = true, elements_not_null = v.elements_not_null, location = location}
			} else if e, ok := element_of(a.cat, v.type); ok {
				v = Val{type = e, nullable = true, location = location}
			} else if base_of(a.cat, v.type) == "jsonb" {
				v = Val{type = "jsonb", nullable = true, location = location}
			} else {
				fail(a, location, fmt.aprintf("`%s` can't be indexed", v.type))
				return Val{type = UNKNOWN, nullable = true, location = location}
			}
		case "String":
			name := text_of(part, "sval")
			column := composite_field(a, v.type, name)
			if column == nil {
				fail(a, location, fmt.aprintf("`%s` has no field named `%s`", v.type, name))
				return Val{type = UNKNOWN, nullable = true, location = location}
			}
			v = Val{type = column.type, nullable = true, location = location}
		case "A_Star":
			return v
		case:
			fail(a, location, fmt.aprintf("`%s` isn't supported yet", kind))
		}
	}
	return v
}

// A field of a composite, or of a domain over one, which is the composite with a check.
@(private = "file")
composite_field :: proc(a: ^Analyzer, type, name: string) -> ^Column {
	if t := a.cat.types[base_of(a.cat, type)]; t != nil {
		for &column in t.fields {
			if column.name == name do return &column
		}
	}
	if r := find_relation(a.cat, "", type); r != nil do return find_column(r, name)
	return nil
}

@(private = "file")
value_function :: proc(op: string, location: int) -> Val {
	switch op {
	case "SVFOP_CURRENT_DATE": return Val{type = "date", location = location}
	case "SVFOP_CURRENT_TIME", "SVFOP_CURRENT_TIME_N": return Val{type = "timetz", location = location}
	case "SVFOP_CURRENT_TIMESTAMP", "SVFOP_CURRENT_TIMESTAMP_N": return Val{type = "timestamptz", location = location}
	case "SVFOP_LOCALTIME", "SVFOP_LOCALTIME_N": return Val{type = "time", location = location}
	case "SVFOP_LOCALTIMESTAMP", "SVFOP_LOCALTIMESTAMP_N": return Val{type = "timestamp", location = location}
	case "SVFOP_CURRENT_SCHEMA": return Val{type = "name", nullable = true, location = location}
	}
	return Val{type = "name", location = location} // current_user and friends
}

@(private = "file")
func_call :: proc(a: ^Analyzer, body: json.Value, location: int) -> (Val, ^Func) {
	_, name := last_name(field(body, "funcname"))
	if a.cat.dialect == .SQLite {
		if v, done := sqlite_special(a, name, as_list(field(body, "args")), location); done do return v, &SQLITE_SPECIAL_FUNC
	}
	spread := flag_of(body, "func_variadic")
	// What can't be where: said before the arguments are read, so one mistake isn't said again for each of them.
	windowed := has(body, "over")
	aggregates := a.cat.dialect == .Postgres && a.scope != nil && !windowed && is_aggregate_call(a, body)
	was_in_aggregate := a.scope != nil && a.scope.in_aggregate
	if a.cat.dialect == .Postgres && a.scope != nil {
		switch {
		case aggregates && was_in_aggregate:
			fail(a, location, fmt.aprintf("`%s` is inside another aggregate, which takes rows and not what one made of them", name), "Compute the inner one first, in a subquery or a `with`, and aggregate what that gives.")
		case aggregates && a.scope.no_aggregates != "":
			fail(a, location, fmt.aprintf("an aggregate can't be in %s", a.scope.no_aggregates), a.scope.no_aggregates == "`where`" ? "Move it to `having`, which asks about groups. `where` picks the rows before they're aggregated." : "Use a subquery that makes one of its own. This aggregate would be made of the rows it's still choosing.")
		case windowed && was_in_aggregate:
			fail(a, location, fmt.aprintf("`%s` is a window function inside an aggregate, and windows are computed after aggregates", name), "Compute it first, in a subquery or a `with`, and aggregate what that gives.")
		case windowed && a.scope.no_windows != "":
			fail(a, location, fmt.aprintf("a window function can't be in %s", a.scope.no_windows), "Select it in a subquery or a `with`, and ask this of that. A window function can only be in what's selected or ordered by.")
		}
	}
	if aggregates do a.scope.in_aggregate = true
	defer if aggregates do a.scope.in_aggregate = was_in_aggregate
	// What `filter (where ...)` says of a currency holds for the rows the aggregate is given.
	filtered := a.money_on && has(body, "agg_filter") ? money_push_when(a, nil, field(body, "agg_filter")) : 0
	defer money_pop(a, filtered)
	vals := make([dynamic]Val)
	arg_names := make([dynamic]string)
	any_named := false
	for arg in as_list(field(body, "args")) {
		append(&vals, expr(a, arg))
		kind, inner := node(arg)
		arg_name := kind == "NamedArgExpr" ? text_of(inner, "name") : ""
		if arg_name != "" do any_named = true
		append(&arg_names, arg_name)
	}
	// An ordered-set aggregate's sort key is one of its arguments: percentile_cont(0.5) within group (order by x).
	if flag_of(body, "agg_within_group") {
		for sort in as_list(field(body, "agg_order")) {
			_, by := node(sort)
			append(&vals, expr(a, field(by, "node")))
			append(&arg_names, "")
		}
	}

	inputs := make([]string, len(vals), context.temp_allocator)
	for v, i in vals do inputs[i] = v.type
	time_sqlite_call(a, name, as_list(field(body, "args")))

	candidates := make([dynamic]Candidate, context.temp_allocator)
	declared := a.cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
	for fn in declared {
		// A named call lines arguments up by name.
		if any_named {
			if !named_call_fits(fn, arg_names[:]) do continue
			args := make([]string, len(vals), context.temp_allocator)
			for arg_name, i in arg_names {
				at := i
				if arg_name != "" {
					for declared, j in fn.arg_names {
						if declared == arg_name do at = j
					}
				}
				args[i] = at < len(fn.args) ? fn.args[at] : UNKNOWN
			}
			append(&candidates, Candidate{fn = fn, args = args})
			continue
		}
		if args, fits := expanded_args(a.cat, fn, len(vals), spread); fits {
			append(&candidates, Candidate{fn = fn, args = args})
		}
	}
	best, ambiguous := select_candidate(a.cat, candidates[:], inputs)
	if a.cat.dialect == .SQLite && !decimal_call(a, name, body, vals[:], best != nil ? best.fn : nil, location) do return Val{type = UNKNOWN, nullable = true, location = location}, nil
	if best == nil {
		if len(declared) == 0 {
			fail(a, location, fmt.aprintf("there's no function named `%s`", name), "Declare it in the schema. An extension's functions aren't known yet.")
		} else if ambiguous {
			fail(a, location, fmt.aprintf("`%s(...)` could mean more than one function for these arguments", name), "Cast the arguments so only one fits.")
		} else {
			b := strings.builder_make()
			for input, i in inputs {
				if i > 0 do strings.write_string(&b, ", ")
				strings.write_string(&b, input)
			}
			fail(a, location, fmt.aprintf("`%s` doesn't take (%s)", name, strings.to_string(b)), "Cast the arguments to what it takes.")
		}
		return Val{type = UNKNOWN, nullable = true, location = location}, nil
	}
	fn := best.fn

	any_nullable := false
	for v, i in vals {
		if v.nullable do any_nullable = true
		set_param(a, v, func_param_type(a, best.args[i], best.args, inputs), "")
		if !fn.strict do allow_null(a, v)
	}
	time_call(a, name, best.args, vals[:], as_list(field(body, "args")), location)

	// Everything else about the call: FILTER, ORDER BY inside, OVER.
	has_filter := has(body, "agg_filter")
	if has_filter do set_param(a, expr(a, field(body, "agg_filter"), "bool"), "bool")
	if !flag_of(body, "agg_within_group") {
		keys := make([dynamic]Val, context.temp_allocator)
		for sort in as_list(field(body, "agg_order")) {
			_, by := node(sort)
			v := expr(a, field(by, "node"))
			decimal_key(a, v, field(by, "node"))
			append(&keys, v)
		}
		if a.money_on do money_ordered(a, keys[:], nil, .Aggregate)
	}
	is_aggregate := fn.kind == 'a'
	is_window := has(body, "over")
	if is_window {
		window_def(a, field(body, "over"))
	} else if is_aggregate && a.scope != nil {
		if a.scope.no_aggregates == "" do a.scope.saw_aggregate = true
	} else if fn.kind == 'w' && a.cat.dialect == .Postgres {
		fail(a, location, fmt.aprintf("`%s` is a window function, and has no `over`", name), fmt.aprintf("Say which rows it looks across and in what order: `%s(...) over (order by ...)`.", name))
	}
	if fn.returns_set && a.scope != nil do a.scope.saw_set_fn = true

	in_group := a.scope != nil && a.scope.has_group
	grouping := a.scope != nil && a.scope.grouping_sets
	nullable := call_is_nullable(fn, any_nullable, is_aggregate, is_window, in_group, has_filter, grouping)
	type := resolve_polymorphic(a.cat, best.args, inputs, fn.ret)
	if type == UNKNOWN do type = "text"
	shape: ^Json_Shape
	if !spread && !is_window do shape = json_call_shape(a, fn, vals[:])
	money := a.money_on ? money_call(a, body, fn, name, type, vals[:], location) : nil
	elements, element_nullable := call_elements(a, name, fn, body, vals[:], type)
	// They take NULL as an element to look for, so they aren't strict, but give NULL only for a NULL array.
	if (name == "array_remove" || name == "array_replace") && !fn.user && !is_aggregate && !is_window && len(vals) > 0 do nullable = vals[0].nullable
	return Val{type = type, nullable = nullable || element_nullable, elements_not_null = elements, location = location, shape = shape, money = money}, fn
}

// What a call says of NULL inside an array. `elements_not_null` is for an array it gives, none of whose elements can be NULL: one made only of
// what can't be, as `array_agg(x)` of an `x` that can't be NULL or `array_append(tags, 'x')` of tags that have none, and what leaves them out, as
// `array_remove(tags, NULL)`. `element_nullable` is for an element it takes out of one, as `unnest(tags)` does, which can be NULL where the
// array's elements can. A function of the schema's own is left alone, as nothing says what its body does.
@(private = "file")
call_elements :: proc(a: ^Analyzer, name: string, fn: ^Func, body: json.Value, vals: []Val, type: string) -> (elements_not_null, element_nullable: bool) {
	if fn.user do return false, false
	polymorphic :: proc(arg: string) -> bool {
		switch arg {
		case "anyarray", "anycompatiblearray", "anyelement", "anycompatible", "anynonarray", "anycompatiblenonarray": return true
		}
		return false
	}
	whole_array :: proc(arg: string) -> bool {return arg == "anyarray" || arg == "anycompatiblearray"}
	if fn.ret == "anyelement" || fn.ret == "anycompatible" {
		for arg, i in fn.args do if i < len(vals) && whole_array(arg) && !vals[i].elements_not_null do element_nullable = true
	}
	if !is_array(a.cat, type) do return false, element_nullable
	switch name {
	case "array_remove":
		if len(vals) == 2 && vals[1].is_null do return true, element_nullable
	case "string_to_array":
		// A third argument names text that becomes NULL.
		return len(vals) == 2, element_nullable
	case "regexp_split_to_array", "array_positions":
		return true, element_nullable
	case "array_agg":
		// `filter (where x is not null)` leaves out the rows where it's NULL.
		args := as_list(field(body, "args"))
		if len(args) == 1 && has(body, "agg_filter") && rules_out_null(a, field(body, "agg_filter"), args[0]) do return true, element_nullable
	}
	// What gives back what it was given, or puts arrays and elements together, as `array_append`, `array_cat`, `max` and `lag` do, has a NULL
	// element only if something it was given does.
	if !polymorphic(fn.ret) do return false, element_nullable
	for arg, i in fn.args {
		if i >= len(vals) || !polymorphic(arg) do continue
		given_array := whole_array(arg) || (arg == "anyelement" || arg == "anycompatible") && is_array(a.cat, vals[i].type)
		if given_array && !vals[i].elements_not_null do return false, element_nullable
		if !given_array && vals[i].nullable do return false, element_nullable
	}
	return true, element_nullable
}

// Whether a condition holds only where `value` isn't NULL, as an aggregate's `filter (where x is not null)` does.
@(private = "file")
rules_out_null :: proc(a: ^Analyzer, condition, value: json.Value) -> bool {
	kind, body := node(condition)
	switch kind {
	case "BoolExpr":
		if text_of(body, "boolop") != "AND_EXPR" do return false
		for arg in as_list(field(body, "args")) do if rules_out_null(a, arg, value) do return true
	case "NullTest":
		return text_of(body, "nulltesttype") == "IS_NOT_NULL" && same_expr(a, field(body, "arg"), value)
	case "BooleanTest":
		test := text_of(body, "booltesttype")
		return (test == "IS_TRUE" || test == "IS_FALSE") && same_expr(a, field(body, "arg"), value)
	case "A_Expr":
		if text_of(body, "kind") != "AEXPR_OP" do return false
		switch oper_name(field(body, "name")) {
		case "=", "<>", "<", ">", "<=", ">=":
			return same_expr(a, field(body, "lexpr"), value) || same_expr(a, field(body, "rexpr"), value)
		}
	}
	return false
}

// `row_to_json`, `json_agg` and `json_build_object` say what they make, as long as their keys are written out.
@(private = "file")
json_call_shape :: proc(a: ^Analyzer, fn: ^Func, vals: []Val) -> ^Json_Shape {
	sqlite := a.cat.dialect == .SQLite
	switch fn.name {
	case "json_build_object", "jsonb_build_object":
		if !sqlite do return object_shape(a, vals)
	case "json_objec_": // SQLite's, which the catalog spells so that it isn't PostgreSQL's
		if sqlite do return object_shape(a, vals)
	case "json_agg", "jsonb_agg", "json_group_array", "jsonb_group_array":
		if len(vals) != 1 do return nil
		element := value_shape(a, vals[0])
		if element == nil do return nil
		return new_clone(Json_Shape{kind = .List, element = element, element_nullable = vals[0].nullable})
	case "json_object_agg", "jsonb_object_agg", "json_group_object", "json_object_agg_unique", "jsonb_object_agg_unique":
		if len(vals) != 2 do return nil
		element := value_shape(a, vals[1])
		if element == nil do return nil
		return new_clone(Json_Shape{kind = .Map, element = element, element_nullable = vals[1].nullable})
	case "json_object_agg_strict", "jsonb_object_agg_strict", "json_object_agg_unique_strict", "jsonb_object_agg_unique_strict":
		if len(vals) != 2 do return nil
		element := value_shape(a, vals[1])
		if element == nil do return nil
		return new_clone(Json_Shape{kind = .Map, element = element})
	case "json_build_array", "jsonb_build_array":
		if !sqlite do return array_shape(a, vals)
	case "json_arra_": // SQLite's, as `json_objec_` is
		if sqlite do return array_shape(a, vals)
	case "row_to_json", "to_json", "to_jsonb":
		if len(vals) == 0 do return nil
		if vals[0].row != nil do return row_shape(a, vals[0].row)
		return vals[0].shape
	}
	return nil
}

@(private = "file")
object_shape :: proc(a: ^Analyzer, vals: []Val) -> ^Json_Shape {
	if len(vals) == 0 || len(vals) % 2 != 0 do return nil
	fields := make([dynamic]Json_Field)
	for i := 0; i < len(vals); i += 2 {
		key := vals[i]
		if !key.has_literal || !is_json_key(key.literal) do return nil
		for f in fields do if f.name == key.literal do return nil
		value := value_shape(a, vals[i + 1])
		if value == nil do return nil
		append(&fields, Json_Field{name = key.literal, shape = value, nullable = vals[i + 1].nullable})
	}
	return new_clone(Json_Shape{kind = .Object, fields = fields[:]})
}

// The query says how long it is and what's at each position, so that's a tuple, which holds 2 to 8. One value is a list of one.
@(private = "file")
array_shape :: proc(a: ^Analyzer, vals: []Val) -> ^Json_Shape {
	if len(vals) == 0 || len(vals) > 8 do return nil
	if len(vals) == 1 {
		element := value_shape(a, vals[0])
		if element == nil do return nil
		return new_clone(Json_Shape{kind = .List, element = element, element_nullable = vals[0].nullable})
	}
	fields := make([]Json_Field, len(vals))
	for v, i in vals {
		value := value_shape(a, v)
		if value == nil do return nil
		fields[i] = Json_Field{shape = value, nullable = v.nullable}
	}
	return new_clone(Json_Shape{kind = .Tuple, fields = fields})
}

// What can become a field. Any other key is still JSON, just not one a type can say.
@(private = "file")
is_json_key :: proc(key: string) -> bool {
	if key == "" do return false
	for c, i in key {
		if !(c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (i > 0 && c >= '0' && c <= '9')) do return false
	}
	return true
}

// A row made into JSON has a field for each column it shows.
@(private = "file")
row_shape :: proc(a: ^Analyzer, r: ^Rel_Ref) -> ^Json_Shape {
	if len(r.cols) == 0 do return nil
	fields := make([dynamic]Json_Field)
	for c in r.cols {
		if c.hidden do continue
		if !is_json_key(c.name) do return nil
		value := value_shape(a, Val{type = c.type, origin = c.origin, shape = c.shape, elements_not_null = col_elements_not_null(c)})
		if value == nil do return nil
		append(&fields, Json_Field{name = c.name, shape = value, nullable = c.nullable})
	}
	return new_clone(Json_Shape{kind = .Object, fields = fields[:]})
}

// What a value is once it's in JSON. Nil for what JSON writes in a way this can't follow, such as a composite.
@(private = "file")
value_shape :: proc(a: ^Analyzer, v: Val) -> ^Json_Shape {
	if v.row != nil do return row_shape(a, v.row)
	if v.shape != nil do return v.shape
	if v.param != 0 && v.type == UNKNOWN do return nil
	type := v.type == UNKNOWN ? "text" : v.type
	base := base_of(a.cat, type)
	if element, is_array := element_of(a.cat, base); is_array {
		inner := value_shape(a, Val{type = element, origin = v.origin})
		if inner == nil do return nil
		return new_clone(Json_Shape{kind = .List, element = inner, element_nullable = !v.elements_not_null, from_array = true})
	}
	if base == "record" || find_relation(a.cat, "", base) != nil do return nil
	if info := a.cat.types[base]; info != nil && len(info.fields) > 0 do return nil
	return new_clone(Json_Shape{kind = .Value, type = type, origin = v.origin})
}

// `coalesce` and `case` give one of several values, so what they give is known if each of those is the same. `coalesce(json_agg(x), '[]')` is how a list
// that can have no rows is written, and `'{}'` is the same for a map. NULL is said by whether the whole thing can be NULL.
@(private = "file")
merged_shape :: proc(vals: []Val) -> ^Json_Shape {
	shape: ^Json_Shape
	empty_list, empty_object := false, false
	for v in vals {
		if v.is_null do continue
		if v.empty_list || (v.has_literal && v.literal == "[]") {
			empty_list = true
			continue
		}
		if v.empty_object || (v.has_literal && v.literal == "{}") {
			empty_object = true
			continue
		}
		if v.shape == nil do return nil
		shape = shape == nil ? v.shape : merge_shapes(shape, v.shape)
		if shape == nil do return nil
	}
	if shape == nil || (empty_list && shape.kind != .List) || (empty_object && shape.kind != .Map) do return nil
	return shape
}

// What two values' shapes come to together, or nil if they're different things: the same as a `union` does for columns, where what either can be NULL for, it can be,
// and a binding only stands if both have it. An object's keys are by name, as their order means nothing.
@(private = "file")
merge_shapes :: proc(a, b: ^Json_Shape) -> ^Json_Shape {
	if a == nil || b == nil || a.kind != b.kind || a.type != b.type || len(a.fields) != len(b.fields) do return nil
	out := new_clone(a^)
	if a.origin != b.origin do out.origin = ""
	out.element_nullable ||= b.element_nullable
	if a.element != nil {
		out.element = merge_shapes(a.element, b.element)
		if out.element == nil do return nil
	}
	if len(a.fields) == 0 do return out
	fields := make([]Json_Field, len(a.fields))
	for f, i in a.fields {
		other := &b.fields[i]
		if a.kind == .Object {
			other = nil
			for &candidate in b.fields do if candidate.name == f.name do other = &candidate
			if other == nil do return nil
		}
		shape := merge_shapes(f.shape, other.shape)
		if shape == nil do return nil
		fields[i] = Json_Field{name = f.name, shape = shape, nullable = f.nullable || other.nullable}
	}
	out.fields = fields
	return out
}

@(private = "file")
named_call_fits :: proc(fn: ^Func, names: []string) -> bool {
	if len(names) > len(fn.args) do return false
	for name in names {
		if name == "" do continue
		found := false
		for declared in fn.arg_names {
			if declared == name do found = true
		}
		if !found do return false
	}
	return true
}

@(private = "file")
add_from :: proc(a: ^Analyzer, list: json.Value) {
	for item in as_list(list) {
		f := from_item(a, item)
		if f != nil do append(&a.scope.frames, f)
	}
	names_once(a)
}

// PostgreSQL refuses two tables under one name in a query, whether or not anything reads a column through it. Two tables of different schemas can keep their own
// name, as `from a.users, b.users`, where neither was given another. SQLite takes any of it, and only refuses a column that could then be either's.
@(private = "file")
names_once :: proc(a: ^Analyzer) {
	if a.cat.dialect != .Postgres do return
	seen := make([dynamic]^Rel_Ref, context.temp_allocator)
	for f in a.scope.frames {
		each: for r in f.rels {
			if r.alias == "" do continue
			for other in seen {
				if other.alias != r.alias do continue
				if other.relation != nil && r.relation != nil && other.relation != r.relation && !other.renamed && !r.renamed do continue
				fail(a, r.location, fmt.aprintf("`%s` names two tables in this query", r.alias), fmt.aprintf("Give one of them a name of its own, as `%s %s2`.", r.relation != nil ? r.relation.name : "(...)", r.alias))
				continue each
			}
			append(&seen, r)
		}
	}
}

@(private = "file")
from_item :: proc(a: ^Analyzer, n: json.Value) -> ^Frame {
	kind, body := node(n)
	location := int(int_of(body, "location", -1))
	switch kind {
	case "RangeVar":
		schema := text_of(body, "schemaname")
		name := text_of(body, "relname")
		if schema == "" {
			if cte := find_cte(a, name); cte != nil {
				r := new_rel(name, "record")
				for column, i in cte.cols {
					c := add_col(r, column.name, column.type, column.nullable, column.origin)
					c.shape, c.collated, c.elements_not_null = column.shape, column.collated, column.elements_not_null
					c.param = i < len(cte.params) ? cte.params[i] : 0
				}
				r.single = cte.card == .One || cte.card == .Optional
				r.location = location
				apply_alias(r, field(body, "alias"))
				money_derive(a, r, cte.cols)
				return frame_of(r)
			}
		}
		relation := find_relation(a.cat, schema, name)
		if relation == nil {
			fail(a, location, fmt.aprintf("there's no table named `%s`", written_name(schema, name)), tables_help(name))
			a.unknown_table = true
			r := new_rel(name, "record")
			return frame_of(r)
		}
		r := rel_from_relation(a, relation, "")
		r.location = location
		apply_alias(r, field(body, "alias"))
		if len(a.pairs) > 0 do money_mark(a, r)
		return frame_of(r)
	case "JoinExpr":
		return join_expr(a, body)
	case "RangeSubselect":
		_, query := node(field(body, "subquery"))
		out := analyze_select(a, query, nil)
		r := new_rel("", "record")
		for column, i in out.cols {
			c := add_col(r, column.name, column.type == UNKNOWN ? "text" : column.type, column.nullable, column.origin)
			c.shape, c.collated, c.elements_not_null = column.shape, column.collated, column.elements_not_null
			c.param = untyped_param(a, column, out.params, i)
		}
		r.single = out.card == .One || out.card == .Optional
		apply_alias(r, field(body, "alias"))
		money_derive(a, r, out.cols)
		return frame_of(r)
	case "RangeFunction":
		return range_function(a, body, location)
	}
	fail(a, location, fmt.aprintf("`%s` in FROM isn't supported yet", kind))
	return nil
}

@(private = "file")
range_function :: proc(a: ^Analyzer, body: json.Value, location: int) -> ^Frame {
	r := new_rel("", "record")
	saved_set := a.scope.saw_set_fn
	all_single := true
	for pair in as_list(field(body, "functions")) {
		_, pair_list := node(pair)
		parts := as_list(field(pair_list, "items"))
		if len(parts) == 0 do continue
		call_kind, call_body := node(parts[0])
		if call_kind != "FuncCall" {
			v := expr(a, parts[0])
			fallback := "?column?"
			switch call_kind {
			case "SQLValueFunction":
				fallback = column_name_for(a, parts[0])
			}
			add_col(r, fallback, v.type, v.nullable).elements_not_null = v.elements_not_null
			continue
		}
		_, fname := last_name(field(call_body, "funcname"))
		if r.alias == "" do r.alias = fname
		// `unnest(a, b)` only exists here, as a spelling of `rows from (unnest(a), unnest(b))`. The shorter list is padded with NULLs,
		// so every column can be NULL however the lists were declared.
		if unnest_args := as_list(field(call_body, "args")); fname == "unnest" && len(unnest_args) > 1 {
			all_single = false
			for arg in unnest_args {
				v := expr(a, arg)
				if v.param != 0 && v.type == UNKNOWN {
					fail(a, v.location, fmt.aprintf("nothing here says what type parameter %d is", v.param), "Cast it, as in `${x}::text[]`.")
					a.unknown_table = true
					continue
				}
				element, is_array := element_of(a.cat, v.type)
				if !is_array {
					fail(a, v.location, fmt.aprintf("`unnest` takes arrays, and this is `%s`", v.type))
					a.unknown_table = true
					continue
				}
				add_col(r, "unnest", element, true)
			}
			continue
		}
		v, fn := func_call(a, call_body, location)
		if fn == nil {
			a.unknown_table = true
			continue
		}
		if fn.returns_set do all_single = false
		// `from json_to_record(x) as t(a int, b text)`: the columns are declared here.
		defs := as_list(field(body, "coldeflist"))
		if len(parts) > 1 {
			if list_kind, list_body := node(parts[1]); list_kind == "List" do defs = as_list(field(list_body, "items"))
		}
		if defs != nil {
			for def in defs {
				_, column := node(def)
				type, _ := type_name(field(column, "typeName"))
				add_col(r, text_of(column, "colname"), type, true)
			}
			continue
		}
		if len(fn.out_names) > 0 {
			for name, i in fn.out_names {
				add_col(r, name, i < len(fn.out_types) ? fn.out_types[i] : UNKNOWN, true)
			}
			continue
		}
		if relation := find_relation(a.cat, "", v.type); relation != nil {
			for column in relation.columns {
				add_col(r, column.name, column.type, true)
			}
			r.type = v.type
			continue
		}
		if t := a.cat.types[base_of(a.cat, v.type)]; t != nil && len(t.fields) > 0 {
			for column in t.fields do add_col(r, column.name, column.type, true)
			r.type = v.type
			continue
		}
		// `unnest` of one array is a row for each element, which is NULL only where an element is.
		nullable := v.nullable
		if unnest_args := as_list(field(call_body, "args")); fname == "unnest" && !fn.user && len(unnest_args) == 1 {
			if array := expr(a, unnest_args[0]); is_array(a.cat, array.type) do nullable = !array.elements_not_null
		}
		add_col(r, fname, v.type, nullable).elements_not_null = v.elements_not_null
	}
	a.scope.saw_set_fn = saved_set
	if flag_of(body, "ordinality") do add_col(r, "ordinality", "int8", false)
	r.single = all_single
	// One column takes the alias as its name as well: `unnest(x) as n` gives a column `n`.
	alias := field(body, "alias")
	if len(r.cols) == 1 && len(names_of(field(alias, "colnames"))) == 0 {
		if name := text_of(alias, "aliasname"); name != "" do r.cols[0].name = name
	}
	apply_alias(r, alias)
	return frame_of(r)
}

@(private = "file")
join_expr :: proc(a: ^Analyzer, body: json.Value) -> ^Frame {
	left := from_item(a, field(body, "larg"))
	// LATERAL and function arguments can see what's to their left.
	if left != nil do append(&a.scope.frames, left)
	right := from_item(a, field(body, "rarg"))
	if left != nil do pop(&a.scope.frames)
	if left == nil || right == nil do return left != nil ? left : right

	join_type := text_of(body, "jointype")
	mark :: proc(f: ^Frame) {
		for r in f.rels do r.extended = true
	}

	joined := new(Frame)
	append(&joined.rels, ..left.rels[:])
	append(&joined.rels, ..right.rels[:])

	using_names := names_of(field(body, "usingClause"))
	if flag_of(body, "isNatural") {
		names := make([dynamic]string)
		for c in left.cols {
			for d in right.cols {
				if c.name == d.name do append(&names, c.name)
			}
		}
		using_names = names[:]
	}

	// USING merges the columns: the merged one comes first, and the originals stay reachable by alias.
	merged := make(map[string]bool, allocator = context.temp_allocator)
	for name in using_names {
		l := frame_col(left, name)
		r := frame_col(right, name)
		if l == nil || r == nil {
			fail(a, -1, fmt.aprintf("`using (%s)` needs that column on both sides of the join", name))
			continue
		}
		merged[name] = true
		// USING compares them, so they have to be comparable.
		resolve_oper(a, "=", Val{type = l.type, location = -1}, Val{type = r.type, location = -1}, true, -1)
		c := new(Scope_Col)
		c.name = name
		types := []string{l.type, r.type}
		c.type, _ = common_of(a.cat, types)
		c.origin = l.origin
		// A side whose type, or length or precision, isn't the merged column's is converted, and isn't a column any more.
		l_mod, l_known := type_mod_of(l)
		r_mod, r_known := type_mod_of(r)
		mods_differ := l_known && r_known && l_mod != r_mod
		as_is :: proc(side, c: ^Scope_Col, mod: [3]int, mods_differ: bool) -> ^Scope_Col {
			return side.type == c.type && !(mods_differ && mod != {}) ? side : nil
		}
		l_is, r_is := as_is(l, c, l_mod, mods_differ), as_is(r, c, r_mod, mods_differ)
		switch join_type {
		case "JOIN_LEFT":
			c.sources = slice.clone([]^Scope_Col{l})
			c.is = l_is
		case "JOIN_RIGHT":
			c.sources = slice.clone([]^Scope_Col{r})
			c.is = r_is
		case:
			c.sources = slice.clone([]^Scope_Col{l, r})
			c.either = join_type == "JOIN_FULL"
			// An inner join's is the left side, or the right where only the left is converted. A full join's is `coalesce` of the two.
			if !c.either do c.is = l_is != nil ? l_is : r_is
		}
		append(&joined.cols, c)
	}
	for c in left.cols {
		if !merged[c.name] do append(&joined.cols, c)
	}
	for c in right.cols {
		if !merged[c.name] do append(&joined.cols, c)
	}

	// The condition can see both sides, and only they count for what it pins down.
	if has(body, "quals") {
		append(&a.scope.frames, joined)
		quals := field(body, "quals")
		if join_type == "JOIN_INNER" do time_where(a, quals)
		// What it says of a currency holds for the rows it finds: either side's for an inner join, and the side that can be missing for an outer one.
		if a.money_on {
			switch join_type {
			case "JOIN_INNER": money_where(a, quals, nil)
			case "JOIN_LEFT": money_where(a, quals, right)
			case "JOIN_RIGHT": money_where(a, quals, left)
			}
		}
		condition(a, quals, "a join's `on`")
		switch join_type {
		case "JOIN_INNER":
			collect_facts(a, quals, false)
			collect_eqs(a, quals, nil)
		case "JOIN_LEFT", "JOIN_RIGHT":
			side := join_type == "JOIN_LEFT" ? right : left
			collect_eqs(a, quals, side)
			held := make([dynamic]^Scope_Col, context.temp_allocator)
			collect_facts(a, quals, true, &held)
			held_where_there(side, ..held[:])
		}
		pop(&a.scope.frames)
	}
	for name in using_names {
		l := frame_col(left, name)
		r := frame_col(right, name)
		if l == nil || r == nil do continue
		if a.money_on && join_type != "JOIN_FULL" do money_link(a, l, r)
		switch join_type {
		case "JOIN_INNER":
			l.on_fact, r.on_fact = true, true
			append(&a.scope.eqs, Eq{l, r}, Eq{r, l})
		case "JOIN_LEFT":
			append(&a.scope.eqs, Eq{r, l})
			held_where_there(right, l, r)
		case "JOIN_RIGHT":
			append(&a.scope.eqs, Eq{l, r})
			held_where_there(left, l, r)
		}
	}

	switch join_type {
	case "JOIN_LEFT": mark(right)
	case "JOIN_RIGHT": mark(left)
	case "JOIN_FULL":
		mark(left)
		mark(right)
	}

	// `(a join b) as j` hides `a` and `b` and shows `j`.
	if has(body, "alias") {
		r := new_rel(text_of(field(body, "alias"), "aliasname"), "record")
		for c in joined.cols do append(&r.cols, c)
		aliased := new(Frame)
		append(&aliased.rels, r)
		for c in joined.cols do append(&aliased.cols, c)
		return aliased
	}
	return joined
}

// A table's column's length, or precision and scale, which PostgreSQL's type modifier holds, all 0 where it has none, and whether that's known.
@(private = "file")
type_mod_of :: proc(c: ^Scope_Col) -> (mod: [3]int, known: bool) {
	if c.is != nil do return type_mod_of(c.is)
	if c.rel == nil || c.rel.relation == nil || len(c.sources) > 0 do return {}, false
	for each, i in c.rel.cols do if each == c && i < len(c.rel.relation.columns) {
		column := c.rel.relation.columns[i]
		return {column.length, column.precision, column.scale}, true
	}
	return {}, false
}

@(private = "file")
frame_col :: proc(f: ^Frame, name: string) -> ^Scope_Col {
	for c in f.cols {
		if c.name == name do return c
	}
	return nil
}

// Finds a column in this query's FROM only, for facts: `where` here says nothing about an outer query's rows.
@(private)
local_col :: proc(a: ^Analyzer, n: json.Value) -> ^Scope_Col {
	kind, body := node(n)
	switch kind {
	case "ColumnRef":
		names := names_of(field(body, "fields"))
		switch len(names) {
		case 1:
			return find_scope_col(a, names[0], -1, local_only = true, quiet = true)
		case 2, 3:
			alias := names[len(names) - 2]
			for f in a.scope.frames {
				for r in f.rels {
					if r.alias == alias do return rel_col(r, names[len(names) - 1])
				}
			}
		}
	case "TypeCast", "CollateClause":
		// A cast keeps NULL as NULL, so what's true of the value is true of the column.
		return local_col(a, field(body, "arg"))
	}
	return nil
}

@(private = "file")
mark_not_null :: proc(c: ^Scope_Col, in_where: bool) {
	if c == nil do return
	// A row of a full join can have one side only, and the merged column is that side's. What `on` says of it can be undone by an outer join
	// around this one, so only what `where` says is kept.
	if c.either {
		if in_where do c.where_fact = true
		return
	}
	if len(c.sources) > 0 {
		for s in c.sources do mark_not_null(s, in_where)
		return
	}
	if in_where {
		c.where_fact = true
		// A row that passes has this column, and the column can only be missing if the join found nothing. So the join found it, and its `on` held.
		if !c.nullable && c.rel != nil && c.rel.extended {
			c.rel.extended = false
			for held in c.rel.on_held do mark_not_null(held, true)
		}
	} else {
		c.on_fact = true
	}
}

@(private = "file")
mark_null_free :: proc(c: ^Scope_Col) {
	if c == nil do return
	if !c.either do for s in c.sources do mark_null_free(s)
	c.elements_not_null = true
}

// What must be true of a row for a condition to hold: `x = 1` and `x is not null` both rule out a NULL `x`. With `into`, the columns are
// gathered there and not marked, for an outer join's `on`, which says this only of the rows where the side it can make NULL is there.
@(private = "file")
collect_facts :: proc(a: ^Analyzer, n: json.Value, in_where: bool, into: ^[dynamic]^Scope_Col = nil) {
	said :: proc(c: ^Scope_Col, in_where: bool, into: ^[dynamic]^Scope_Col) {
		if into == nil do mark_not_null(c, in_where)
		else if c != nil do append(into, c)
	}
	// `array_position(tags, NULL) is null` says of each row's array what a `check` would say of the column's.
	if array, ok := null_free_array(n); ok && into == nil do mark_null_free(local_col(a, array))
	kind, body := node(n)
	switch kind {
	case "BoolExpr":
		if text_of(body, "boolop") == "AND_EXPR" {
			for arg in as_list(field(body, "args")) do collect_facts(a, arg, in_where, into)
		}
	case "NullTest":
		if text_of(body, "nulltesttype") == "IS_NOT_NULL" do said(local_col(a, field(body, "arg")), in_where, into)
	case "BooleanTest":
		if text_of(body, "booltesttype") == "IS_TRUE" || text_of(body, "booltesttype") == "IS_FALSE" {
			said(local_col(a, field(body, "arg")), in_where, into)
		}
	case "ColumnRef":
		said(local_col(a, n), in_where, into) // `where active`
	case "A_Expr":
		switch text_of(body, "kind") {
		case "AEXPR_OP":
			switch oper_name(field(body, "name")) {
			case "=", "<>", "<", ">", "<=", ">=", "~~", "!~~", "~~*", "!~~*", "~", "~*":
				said(local_col(a, field(body, "lexpr")), in_where, into)
				said(local_col(a, field(body, "rexpr")), in_where, into)
			}
		case "AEXPR_LIKE", "AEXPR_ILIKE", "AEXPR_BETWEEN", "AEXPR_OP_ANY", "AEXPR_IN":
			said(local_col(a, field(body, "lexpr")), in_where, into)
		}
	}
}

// What an outer join's `on` says isn't NULL holds in a row where `side`, which it can make NULL, is there, which a `where` can say it is.
@(private = "file")
held_where_there :: proc(side: ^Frame, cols: ..^Scope_Col) {
	for r in side.rels do append(&r.on_held, ..cols)
}

// Does this expression read a row of this query? If not, it's the same value for every row.
@(private)
reads_rows :: proc(a: ^Analyzer, n: json.Value) -> bool {
	#partial switch v in n {
	case json.Object:
		if key, inner := node(n); key == "ColumnRef" {
			return local_col(a, n) != nil || len(names_of(field(inner, "fields"))) == 0
		}
		if key, _ := node(n); key == "SubLink" || key == "FuncCall" {
			return true // it might be volatile, or set-returning
		}
		for _, value in v {
			if reads_rows(a, value) do return true
		}
	case json.Array:
		for value in v {
			if reads_rows(a, value) do return true
		}
	}
	return false
}

// Equalities that can pin a table down to one row. `only` keeps those about one side of an outer join.
@(private = "file")
collect_eqs :: proc(a: ^Analyzer, n: json.Value, only: ^Frame) {
	kind, body := node(n)
	switch kind {
	case "BoolExpr":
		if text_of(body, "boolop") == "AND_EXPR" {
			for arg in as_list(field(body, "args")) do collect_eqs(a, arg, only)
		}
	case "A_Expr":
		if text_of(body, "kind") != "AEXPR_OP" || oper_name(field(body, "name")) != "=" do return
		left := field(body, "lexpr")
		right := field(body, "rexpr")
		lcol := local_col(a, left)
		rcol := local_col(a, right)
		allowed :: proc(only: ^Frame, c: ^Scope_Col) -> bool {
			if only == nil do return true
			for r in only.rels {
				if c.rel == r do return true
			}
			return false
		}
		switch {
		case lcol != nil && rcol != nil:
			if allowed(only, lcol) do append(&a.scope.eqs, Eq{lcol, rcol})
			if allowed(only, rcol) do append(&a.scope.eqs, Eq{rcol, lcol})
		case lcol != nil && !reads_rows(a, right):
			if allowed(only, lcol) do append(&a.scope.eqs, Eq{lcol, nil})
		case rcol != nil && !reads_rows(a, left):
			if allowed(only, rcol) do append(&a.scope.eqs, Eq{rcol, nil})
		}
	}
}

// Whether every table here is pinned to at most one row, so the whole query can't return more than one.
@(private)
at_most_one_row :: proc(s: ^Scope) -> bool {
	pinned := make(map[^Rel_Ref]bool, allocator = context.temp_allocator)
	rels := make([dynamic]^Rel_Ref, context.temp_allocator)
	for f in s.frames {
		for r in f.rels do append(&rels, r)
	}
	if len(rels) == 0 do return false
	for r in rels {
		if r.single do pinned[r] = true
	}
	for {
		grew := false
		for r in rels {
			if pinned[r] || r.relation == nil do continue
			for key in r.relation.unique_keys {
				// A deferrable key is checked at `commit`, so until then a transaction can see two rows with the same key.
				if key.deferrable do continue
				all_fixed := len(key.columns) > 0
				for column in key.columns {
					fixed := false
					for eq in s.eqs {
						if eq.col.rel != r || eq.col.name != column do continue
						if eq.other == nil || (eq.other.rel != nil && pinned[eq.other.rel]) do fixed = true
					}
					if !fixed do all_fixed = false
				}
				if all_fixed {
					pinned[r] = true
					grew = true
					break
				}
			}
		}
		if !grew do break
	}
	for r in rels {
		if !pinned[r] do return false
	}
	return true
}

// PostgreSQL's FigureColname: what a column is called when nothing names it.
@(private = "file")
column_name_for :: proc(a: ^Analyzer, n: json.Value) -> string {
	kind, body := node(n)
	switch kind {
	case "ColumnRef":
		names := names_of(field(body, "fields"))
		if len(names) > 0 do return names[len(names) - 1]
	case "A_Indirection":
		steps := as_list(field(body, "indirection"))
		for i := len(steps) - 1; i >= 0; i -= 1 {
			if step_kind, step := node(steps[i]); step_kind == "String" do return text_of(step, "sval")
		}
		return column_name_for(a, field(body, "arg"))
	case "FuncCall":
		_, name := last_name(field(body, "funcname"))
		return a.cat.dialect == .SQLite ? sqlite_function_name(name) : name
	case "A_Expr":
		if text_of(body, "kind") == "AEXPR_NULLIF" do return "nullif"
	case "TypeCast":
		if name := column_name_for(a, field(body, "arg")); name != "?column?" do return name
		_, type := last_name(field(field(body, "typeName"), "names"))
		return type
	case "CollateClause":
		return column_name_for(a, field(body, "arg"))
	case "GroupingFunc":
		return "grouping"
	case "MergeSupportFunc":
		return "merge_action"
	case "SubLink":
		switch text_of(body, "subLinkType") {
		case "EXISTS_SUBLINK": return "exists"
		case "ARRAY_SUBLINK": return "array"
		case "EXPR_SUBLINK":
			_, query := node(field(body, "subselect"))
			targets := as_list(field(query, "targetList"))
			if len(targets) == 1 {
				_, target := node(targets[0])
				if name := text_of(target, "name"); name != "" do return name
				return column_name_for(a, field(target, "val"))
			}
		}
	case "CaseExpr":
		if has(body, "defresult") {
			if name := column_name_for(a, field(body, "defresult")); name != "?column?" do return name
		}
		return "case"
	case "A_ArrayExpr": return "array"
	case "RowExpr": return "row"
	case "CoalesceExpr": return "coalesce"
	case "MinMaxExpr": return text_of(body, "op") == "IS_GREATEST" ? "greatest" : "least"
	case "SQLValueFunction":
		switch text_of(body, "op") {
		case "SVFOP_CURRENT_DATE": return "current_date"
		case "SVFOP_CURRENT_TIME", "SVFOP_CURRENT_TIME_N": return "current_time"
		case "SVFOP_CURRENT_TIMESTAMP", "SVFOP_CURRENT_TIMESTAMP_N": return "current_timestamp"
		case "SVFOP_LOCALTIME", "SVFOP_LOCALTIME_N": return "localtime"
		case "SVFOP_LOCALTIMESTAMP", "SVFOP_LOCALTIMESTAMP_N": return "localtimestamp"
		case "SVFOP_CURRENT_ROLE": return "current_role"
		case "SVFOP_CURRENT_USER": return "current_user"
		case "SVFOP_USER": return "user"
		case "SVFOP_SESSION_USER": return "session_user"
		case "SVFOP_CURRENT_CATALOG": return "current_catalog"
		case "SVFOP_CURRENT_SCHEMA": return "current_schema"
		}
	}
	return "?column?"
}

// The columns a target list produces, with `*` expanded from what's known about the tables.
@(private = "file")
target_list :: proc(a: ^Analyzer, list: json.Value, cols: ^[dynamic]Out_Column, params: ^[dynamic]int, hints: []string) {
	for item in as_list(list) {
		_, target := node(item)
		val := field(target, "val")
		kind, body := node(val)
		location := int(int_of(target, "location", -1))
		if kind == "ColumnRef" {
			fields := as_list(field(body, "fields"))
			names := names_of(field(body, "fields"))
			if len(names) < len(fields) {
				expand_star(a, names, location, cols, params)
				continue
			}
		}
		if kind == "A_Indirection" {
			steps := as_list(field(body, "indirection"))
			if len(steps) > 0 {
				if step_kind, _ := node(steps[len(steps) - 1]); step_kind == "A_Star" {
					v := expr(a, val)
					expand_composite(a, v, location, cols, params)
					continue
				}
			}
		}
		hint := len(cols^) < len(hints) ? hints[len(cols^)] : ""
		v := expr(a, val, hint)
		name := text_of(target, "name")
		if name == "" do name = column_name_for(a, val)
		append(cols, Out_Column{name = name, type = v.type, nullable = v.nullable, origin = v.origin, shape = v.shape, location = location, collated = v.collated, money = v.money, source = v.source, elements_not_null = v.elements_not_null})
		append(params, v.param)
	}
}

@(private = "file")
expand_composite :: proc(a: ^Analyzer, v: Val, location: int, cols: ^[dynamic]Out_Column, params: ^[dynamic]int) {
	if relation := find_relation(a.cat, "", v.type); relation != nil {
		for column in relation.columns {
			append(cols, Out_Column{name = column.name, type = column.type, nullable = true, location = location})
			append(params, 0)
		}
		return
	}
	if t := a.cat.types[base_of(a.cat, v.type)]; t != nil && len(t.fields) > 0 {
		for column in t.fields {
			append(cols, Out_Column{name = column.name, type = column.type, nullable = true, location = location})
			append(params, 0)
		}
		return
	}
	fail(a, location, fmt.aprintf("`.*` needs a composite type, but this is `%s`", v.type))
}

@(private = "file")
expand_star :: proc(a: ^Analyzer, names: []string, location: int, cols: ^[dynamic]Out_Column, params: ^[dynamic]int) {
	add :: proc(a: ^Analyzer, c: ^Scope_Col, location: int, cols: ^[dynamic]Out_Column, params: ^[dynamic]int) {
		if c.hidden do return
		if c.kept_as_float != "" do kept_as_float(a, c.origin, c.kept_as_float, location)
		append(cols, Out_Column{name = c.name, type = c.type, nullable = col_nullable(c), origin = c.origin, shape = c.shape, location = location, collated = c.collated, money = c.money != nil && c.money.amount ? money_of_col(a, c) : nil, source = c, elements_not_null = col_elements_not_null(c)})
		append(params, 0)
	}
	if len(names) == 0 {
		if len(a.scope.frames) == 0 {
			fail(a, location, "`select *` needs a table to read")
			return
		}
		for f in a.scope.frames {
			for c in f.cols do add(a, c, location, cols, params)
		}
		return
	}
	r := find_rel(a, names[len(names) - 1])
	if r == nil {
		fail(a, location, fmt.aprintf("`%s` isn't a table in this query", names[len(names) - 1]))
		return
	}
	for c in r.cols do add(a, c, location, cols, params)
}

// Group, order and distinct items: a number is a column position, and a bare name may be an output column.
@(private = "file")
sort_item :: proc(a: ^Analyzer, n: json.Value, outputs: []Out_Column, prefer_output: bool) -> Val {
	kind, body := node(n)
	location := int(int_of(body, "location", -1))
	// SQL binds a parameter as a value, never as a name, so this would be the same for every row: no order, or one group.
	if kind == "ParamRef" {
		number := int(int_of(body, "number"))
		fail(a, location, fmt.aprintf("`${{$%d}}` is a value, the same for every row, so it doesn't choose a column to order or group by", number), "To choose one when the program runs, `match` on a union of the choices, with a query for each. A query's columns are fixed where it's written.")
		return Val{type = UNKNOWN, location = location}
	}
	if kind == "A_Const" {
		if has(body, "ival") {
			position := int(int_of(field(body, "ival"), "ival"))
			if position >= 1 && position <= len(outputs) do return output_val(outputs[position - 1], location)
			if a.cat.dialect == .Postgres do fail(a, location, fmt.aprintf("there's no column %d: this selects %d", position, len(outputs)), "A number here is a position in what's selected, counted from 1.")
		}
		return Val{type = UNKNOWN, location = location}
	}
	if kind == "ColumnRef" {
		names := names_of(field(body, "fields"))
		if len(names) == 1 {
			found := -1
			for column, i in outputs {
				if column.name == names[0] do found = i
			}
			if found >= 0 && (prefer_output || find_scope_col(a, names[0], -1, local_only = true, quiet = true) == nil) do return output_val(outputs[found], location)
		}
	}
	return expr(a, n)
}

@(private = "file")
output_val :: proc(column: Out_Column, location: int) -> Val {
	return Val{type = column.type, nullable = column.nullable, origin = column.origin, location = location, collated = column.collated, money = column.money, source = column.source, elements_not_null = column.elements_not_null}
}

@(private = "file")
is_one_literal :: proc(n: json.Value) -> bool {
	kind, body := node(n)
	if kind != "A_Const" do return false
	if ival := field(body, "ival"); ival != nil {
		value := int_of(ival, "ival", 0)
		return value == 1 || value == 0
	}
	return false
}

@(private = "file")
analyze_with :: proc(a: ^Analyzer, with: json.Value) {
	recursive := flag_of(with, "recursive")
	for item in as_list(field(with, "ctes")) {
		_, body := node(item)
		name := text_of(body, "ctename")
		query_kind, query := node(field(body, "ctequery"))
		aliases := names_of(field(body, "aliascolnames"))
		rename :: proc(cols: []Out_Column, aliases: []string) {
			for alias, i in aliases {
				if i < len(cols) do cols[i].name = alias
			}
		}
		cte := new(Cte)
		cte.name = name
		if recursive && query_kind == "SelectStmt" && text_of(query, "op") == "SETOP_UNION" {
			// The anchor says what the columns are. The recursive arm can then only widen nullability.
			_, anchor := node_of_body(field(query, "larg"))
			first := analyze_select(a, anchor, nil)
			cte.cols = first.cols
			rename(cte.cols, aliases)
			a.scope.ctes[name] = cte
			_, step := node_of_body(field(query, "rarg"))
			second := analyze_select(a, step, nil)
			for column, i in second.cols {
				if i < len(cte.cols) && column.nullable do cte.cols[i].nullable = true
				if i < len(cte.cols) && !column.elements_not_null do cte.cols[i].elements_not_null = false
			}
			if len(second.cols) != len(first.cols) {
				fail(a, -1, fmt.aprintf("both arms of the recursive query `%s` must have the same columns", name))
			}
			second = analyze_select(a, step, nil)
			for column, i in second.cols {
				if i < len(cte.cols) && column.nullable do cte.cols[i].nullable = true
				if i < len(cte.cols) && !column.elements_not_null do cte.cols[i].elements_not_null = false
			}
			cte.card = .Many
			continue
		}
		out: Select_Out
		switch query_kind {
		case "SelectStmt": out = analyze_select(a, query, nil)
		case "InsertStmt": out = analyze_insert(a, query)
		case "UpdateStmt": out = analyze_update(a, query)
		case "DeleteStmt": out = analyze_delete(a, query)
		case: fail(a, -1, fmt.aprintf("`%s` in a WITH isn't supported yet", query_kind))
		}
		cte.cols = out.cols
		cte.card = out.card
		cte.params = make([]int, len(out.cols))
		for &column, i in cte.cols {
			cte.params[i] = untyped_param(a, column, out.params, i)
			if column.type == UNKNOWN do column.type = "text"
		}
		rename(cte.cols, aliases)
		a.scope.ctes[name] = cte
	}
}

// `larg` and `rarg` hold the select's fields directly, not wrapped in a node.
@(private = "file")
node_of_body :: proc(v: json.Value) -> (string, json.Value) {
	return "SelectStmt", v
}

@(private = "file")
analyze_select :: proc(a: ^Analyzer, body: json.Value, hints: []string) -> Select_Out {
	scope := push_scope(a)
	defer pop_scope(a)
	scope.ctes = make(map[string]^Cte)
	if has(body, "withClause") do analyze_with(a, field(body, "withClause"))

	limited := has(body, "limitCount") && is_one_literal(field(body, "limitCount"))

	// UNION and friends: columns are named by the left, and typed by both.
	op := text_of(body, "op")
	if op != "" && op != "SETOP_NONE" {
		left := analyze_select(a, field(body, "larg"), hints)
		right := analyze_select(a, field(body, "rarg"), hints)
		if len(left.cols) != len(right.cols) {
			fail(a, -1, fmt.aprintf("both sides of this %s must have the same number of columns: %d and %d", strings.to_lower(op[6:]), len(left.cols), len(right.cols)))
		}
		for i in 0 ..< min(len(left.cols), len(right.cols)) {
			l := Val{type = left.cols[i].type, param = left.params[i], location = -1}
			r := Val{type = right.cols[i].type, param = right.params[i], location = -1}
			type := common_type(a, {l, r}, -1, "set operation", i < len(hints) ? hints[i] : "")
			left.cols[i].type = type
			left.cols[i].nullable ||= right.cols[i].nullable
			left.cols[i].elements_not_null &&= right.cols[i].elements_not_null
			// SQLite compares the result's column with the collation of the first side that has one.
			left.cols[i].collated ||= left.cols[i].origin != "" || right.cols[i].collated || right.cols[i].origin != ""
			if left.cols[i].origin != right.cols[i].origin do left.cols[i].origin = ""
			left.cols[i].shape = merge_shapes(left.cols[i].shape, right.cols[i].shape)
		}
		if a.money_on do money_set_operation(a, body, left.cols, right.cols)
		if a.cat.dialect == .SQLite {
			// Only what's selected can be ordered by here, and a `union` without `all` drops what's the same.
			if !flag_of(body, "all") do distinct_decimals(a, left.cols, fmt.tprintf("`%s`", strings.to_lower(op[6:])))
			for sort in as_list(field(body, "sortClause")) {
				_, by := node(sort)
				key := field(by, "node")
				kind, inner := node(key)
				location := int(int_of(inner, "location", -1))
				found := -1
				switch kind {
				case "A_Const":
					if position := int(int_of(field(inner, "ival"), "ival", 0)); position >= 1 && position <= len(left.cols) do found = position - 1
				case "ColumnRef":
					if names := names_of(field(inner, "fields")); len(names) == 1 {
						for column, i in left.cols do if column.name == names[0] do found = i
					}
				}
				if found >= 0 do decimal_key(a, output_val(left.cols[found], location), key)
			}
		}
		limit_params(a, body)
		return Select_Out{left.cols, left.params, limited ? .Optional : .Many}
	}

	// VALUES (...), (...).
	if lists := as_list(field(body, "valuesLists")); lists != nil {
		rows := make([dynamic][]Val)
		width := 0
		for row in lists {
			_, list := node(row)
			items := as_list(field(list, "items"))
			vals := make([]Val, len(items))
			for item, i in items {
				vals[i] = expr(a, item, i < len(hints) ? hints[i] : "")
			}
			append(&rows, vals)
			width = max(width, len(items))
		}
		cols := make([]Out_Column, width)
		params := make([]int, width)
		for i in 0 ..< width {
			vals := make([dynamic]Val)
			for row in rows {
				if i < len(row) do append(&vals, row[i])
			}
			nullable := false
			for v in vals {
				if v.nullable do nullable = true
			}
			elements := each_free_of_nulls(vals[:])
			if len(vals) > 0 do params[i] = vals[0].param
			hint := i < len(hints) ? hints[i] : ""
			// Parameters alone, with nothing to say what they are, are left for where the column is used to say.
			untyped := hint == "" && len(vals) > 0
			for v in vals do if v.param == 0 || v.type != UNKNOWN do untyped = false
			type := untyped ? UNKNOWN : common_type(a, vals[:], -1, "VALUES", hint)
			cols[i] = Out_Column{name = fmt.aprintf("column%d", i + 1), type = type, nullable = nullable, location = -1, elements_not_null = elements}
		}
		limit_params(a, body)
		return Select_Out{cols, params, len(lists) == 1 ? .One : (limited ? .Optional : .Many)}
	}

	add_from(a, field(body, "fromClause"))
	wrong_before := len(a.errors)
	// What `where`, `group by` and `having` say of a currency, before what reads an amount is.
	if a.money_on do money_select(a, body)
	if has(body, "whereClause") do time_where(a, field(body, "whereClause"))

	if has(body, "whereClause") {
		where_clause := field(body, "whereClause")
		collect_facts(a, where_clause, true)
		collect_eqs(a, where_clause, nil)
		condition(a, where_clause, "`where`")
	}

	group := as_list(field(body, "groupClause"))
	scope.has_group = len(group) > 0
	rollup_outputs := make([dynamic]json.Value, context.temp_allocator)
	for item in group {
		kind, _ := node(item)
		if kind == "GroupingSet" {
			scope.grouping_sets = true
			mark_grouping(a, item, &rollup_outputs)
		}
	}

	// `window w as (...)`: each can build on one named before it, and what it's partitioned and ordered by is read like any other expression of the query.
	for item in as_list(field(body, "windowClause")) {
		_, window := node(item)
		window_def(a, window)
		append(&scope.windows, text_of(window, "name"))
	}

	cols := make([dynamic]Out_Column)
	params := make([dynamic]int)
	target_list(a, field(body, "targetList"), &cols, &params, hints)
	if a.cat.dialect == .SQLite && scope.saw_aggregate && !scope.has_group do bare_columns_can_be_null(a, field(body, "targetList"), cols[:])

	// A grouping set can leave a column out of a row, by giving NULL there.
	for n in rollup_outputs {
		kind, inner := node(n)
		switch kind {
		case "A_Const":
			position := int(int_of(field(inner, "ival"), "ival"))
			if position >= 1 && position <= len(cols) do cols[position - 1].nullable = true
		case "ColumnRef":
			names := names_of(field(inner, "fields"))
			if len(names) == 1 {
				for &column in cols {
					if column.name == names[0] do column.nullable = true
				}
			}
		}
	}

	scope.no_aggregates, scope.no_windows = "`group by`", "`group by`"
	for item in group {
		if kind, _ := node(item); kind != "GroupingSet" do decimal_key(a, sort_item(a, item, cols[:], false), item)
	}
	scope.no_aggregates, scope.no_windows = "", ""
	if has(body, "havingClause") do condition(a, field(body, "havingClause"), "`having`")
	for item in as_list(field(body, "distinctClause")) do sort_item(a, item, cols[:], true)
	if a.cat.dialect == .SQLite && has(body, "distinctClause") do distinct_decimals(a, cols[:], "`select distinct`")
	keys := make([dynamic]Val, context.temp_allocator)
	for sort in as_list(field(body, "sortClause")) {
		_, by := node(sort)
		v := sort_item(a, field(by, "node"), cols[:], true)
		decimal_key(a, v, field(by, "node"))
		append(&keys, v)
	}
	if a.money_on {
		money_ordered(a, keys[:], nil, .Query)
		money_finish(a, cols[:])
	}
	// Only for a query with nothing else wrong, as an aggregate where one can't be would be said again as a column that isn't grouped.
	if a.cat.dialect == .Postgres && len(a.errors) == wrong_before {
		if (scope.has_group || scope.saw_aggregate || has(body, "havingClause")) && !scope.grouping_sets do check_grouped(a, body, group, cols[:])
		check_distinct_order(a, body, cols[:])
	}
	limit_params(a, body)

	card := Cardinality.Many
	has_from := len(scope.frames) > 0
	has_where := has(body, "whereClause")
	has_having := has(body, "havingClause")
	has_offset := has(body, "limitOffset")
	switch {
	case scope.saw_set_fn:
		card = limited ? .Optional : .Many
	case scope.saw_aggregate && !scope.has_group:
		card = has_having || has_offset || limited_to_zero(body) ? .Optional : .One
	case !has_from && !scope.has_group:
		card = has_where || has_having || has_offset || limited_to_zero(body) ? .Optional : .One
	case limited, at_most_one_row(scope):
		card = .Optional
	}
	return Select_Out{cols[:], params[:], card}
}

// What a window is: `over w` and `over (w order by ...)` name one that the query's `window` has to declare, and the rest is read here.
@(private = "file")
window_def :: proc(a: ^Analyzer, over: json.Value) {
	named := text_of(over, "refname")
	if named == "" && !has(over, "partitionClause") && !has(over, "orderClause") do named = text_of(over, "name")
	if named != "" && a.scope != nil && !slice.contains(a.scope.windows[:], named) {
		fail(a, int(int_of(over, "location", -1)), fmt.aprintf("there's no window named `%s`", named), fmt.aprintf("Say what it is after `where` and `group by`: `window %s as (partition by ... order by ...)`. Or write it here, as `over (order by ...)`.", named))
	}
	for part in as_list(field(over, "partitionClause")) do decimal_key(a, expr(a, part), part)
	keys := make([dynamic]Val, context.temp_allocator)
	for sort in as_list(field(over, "orderClause")) {
		_, by := node(sort)
		v := expr(a, field(by, "node"))
		decimal_key(a, v, field(by, "node"))
		append(&keys, v)
	}
	if a.money_on do money_ordered(a, keys[:], over, .Window)
}

// Where a column of this query's own tables is read in `v`, or -1. A subquery is a scope of its own, and may read its own.
@(private = "file")
own_column_in :: proc(a: ^Analyzer, v: json.Value) -> int {
	#partial switch x in v {
	case json.Array:
		for item in x {
			if at := own_column_in(a, item); at >= 0 do return at
		}
	case json.Object:
		for key, value in x {
			switch key {
			case "SubLink":
				continue
			case "ColumnRef":
				names := names_of(field(value, "fields"))
				own := false
				switch len(names) {
				case 1:
					for f in a.scope.frames {
						for c in f.cols do own ||= c.name == names[0]
					}
				case 2, 3:
					for f in a.scope.frames {
						for r in f.rels do own ||= r.alias == names[len(names) - 2]
					}
				}
				if own do return max(int(int_of(value, "location", 0)), 0)
				continue
			}
			if at := own_column_in(a, value); at >= 0 do return at
		}
	}
	return -1
}

@(private = "file")
limited_to_zero :: proc(body: json.Value) -> bool {
	if !has(body, "limitCount") do return false
	kind, inner := node(field(body, "limitCount"))
	if kind == "A_Const" {
		if ival := field(inner, "ival"); ival != nil do return int_of(ival, "ival", 0) != 1
		return false
	}
	return true // a parameter could be zero
}

@(private = "file")
limit_params :: proc(a: ^Analyzer, body: json.Value) {
	for key in ([]string{"limitCount", "limitOffset"}) {
		if !has(body, key) do continue
		// How many rows is settled before any is read, so it can't be a column of theirs.
		if at := own_column_in(a, field(body, key)); at >= 0 {
			fail(a, at, fmt.aprintf("`%s` can't read a column, as it's computed before any row", key == "limitCount" ? "limit" : "offset"), "Give it a number or a parameter. For so many rows of each group, number them with `row_number() over (partition by ...)` and keep those up to it.")
			continue
		}
		v := expr(a, field(body, key), "int8")
		set_param(a, v, "int8")
	}
}

@(private = "file")
mark_grouping :: proc(a: ^Analyzer, n: json.Value, outputs: ^[dynamic]json.Value) {
	kind, body := node(n)
	switch kind {
	case "GroupingSet":
		for item in as_list(field(body, "content")) do mark_grouping(a, item, outputs)
	case "ColumnRef":
		if c := local_col(a, n); c != nil {
			c.nullable, c.where_fact, c.on_fact = true, false, false
		}
		append(outputs, n)
	case "RowExpr":
		for item in as_list(field(body, "args")) do mark_grouping(a, item, outputs)
	case "A_Const":
		append(outputs, n)
	}
}

// What a grouped query's rows are made by: the columns in `group by`, and what's there that isn't a column, to be matched as it's written.
@(private = "file")
Grouped :: struct {
	cols:  [dynamic]^Scope_Col,
	exprs: [dynamic]json.Value,
	said:  [dynamic]^Scope_Col, // refused already, which is said where it's first read and not again for each place after
}

// PostgreSQL refuses a column that's read outside an aggregate when the query groups, or has an aggregate, unless every row of a group has the same
// value there: it's in `group by`, or a key of its table is. This only says what PostgreSQL certainly would, so a `*`, a grouping set, a subquery and
// what's read from an outer query are left to the server.
@(private = "file")
check_grouped :: proc(a: ^Analyzer, body: json.Value, group: []json.Value, outputs: []Out_Column) {
	if a.unknown_table do return
	targets := as_list(field(body, "targetList"))
	if len(targets) != len(outputs) do return // a `*` was written out, so a position or a name isn't the target it counts to
	g := Grouped{make([dynamic]^Scope_Col, context.temp_allocator), make([dynamic]json.Value, context.temp_allocator), make([dynamic]^Scope_Col, context.temp_allocator)}
	for item in group {
		by := item
		kind, inner := node(item)
		switch kind {
		case "A_Const":
			position := int(int_of(field(inner, "ival"), "ival"))
			if position < 1 || position > len(targets) do return
			by = field(field(targets[position - 1], "ResTarget"), "val")
		case "ColumnRef":
			names := names_of(field(inner, "fields"))
			if len(names) == 1 && find_scope_col(a, names[0], -1, local_only = true, quiet = true) == nil {
				found := false
				for column, i in outputs {
					if column.name != names[0] do continue
					by, found = field(field(targets[i], "ResTarget"), "val"), true
					break
				}
				if !found do return
			}
		}
		if by_kind, _ := node(by); by_kind == "ColumnRef" {
			if c := local_col(a, by); c != nil {
				append(&g.cols, c)
				continue
			}
		}
		append(&g.exprs, by)
	}
	// A key pins the rest of its row down, but PostgreSQL only takes a primary key that isn't deferrable for this. A unique key doesn't count, as
	// its rows with NULL there are one group, and neither does a deferrable one, which can have two rows with the same key until `commit`.
	for f in a.scope.frames {
		for r in f.rels {
			if r.relation == nil do continue
			for key in r.relation.unique_keys {
				if !key.primary || key.deferrable do continue
				all := len(key.columns) > 0
				for name in key.columns {
					c := rel_col(r, name)
					all = all && c != nil && is_grouped(&g, c)
				}
				if !all do continue
				append(&g.cols, ..r.cols[:])
				break
			}
		}
	}
	for item in targets do ungrouped(a, &g, field(field(item, "ResTarget"), "val"), len(group) == 0)
	if has(body, "havingClause") do ungrouped(a, &g, field(body, "havingClause"), len(group) == 0)
	for sort in as_list(field(body, "sortClause")) {
		_, by := node(sort)
		n := field(by, "node")
		kind, inner := node(n)
		if kind == "A_Const" do continue
		if kind == "ColumnRef" {
			names := names_of(field(inner, "fields"))
			is_output := false
			for column in outputs do is_output = is_output || (len(names) == 1 && column.name == names[0])
			if is_output do continue
		}
		ungrouped(a, &g, n, len(group) == 0)
	}
}

// `select distinct` keeps one of each row it gives, so what it's ordered by has to be in those rows, and `distinct on (a, b)` keeps the first of each `a, b`, so
// those are what it's ordered by first.
@(private = "file")
check_distinct_order :: proc(a: ^Analyzer, body: json.Value, outputs: []Out_Column) {
	kept := as_list(field(body, "distinctClause"))
	sorts := as_list(field(body, "sortClause"))
	targets := as_list(field(body, "targetList"))
	if len(kept) == 0 || len(sorts) == 0 || len(targets) != len(outputs) || a.unknown_table do return
	// What an item is, when it's a position or a selected column's name, which both of these take before a table's column of that name.
	selected :: proc(a: ^Analyzer, n: json.Value, targets: []json.Value, outputs: []Out_Column) -> (json.Value, bool) {
		kind, inner := node(n)
		switch kind {
		case "A_Const":
			if !has(inner, "ival") do return nil, false
			position := int(int_of(field(inner, "ival"), "ival"))
			if position < 1 || position > len(targets) do return nil, false
			return field(field(targets[position - 1], "ResTarget"), "val"), true
		case "ColumnRef":
			names := names_of(field(inner, "fields"))
			if len(names) != 1 do break
			for column, i in outputs {
				if column.name == names[0] do return field(field(targets[i], "ResTarget"), "val"), true
			}
		}
		return n, true
	}
	on := make([dynamic]json.Value, context.temp_allocator)
	for item in kept {
		if kind, _ := node(item); kind == "" do continue // plain `distinct` is a list of one empty thing
		what, known := selected(a, item, targets, outputs)
		if !known do return
		append(&on, what)
	}
	for sort, i in sorts {
		_, by := node(sort)
		n := field(by, "node")
		_, inner := node(n)
		location := int(int_of(inner, "location", int_of(by, "location", -1)))
		what, known := selected(a, n, targets, outputs)
		if !known do return
		found := false
		if len(on) == 0 {
			for item in targets do found = found || same_expr(a, field(field(item, "ResTarget"), "val"), what)
			if !found do fail(a, location, "with `distinct`, what it's ordered by has to be selected", "Select it too, or order by what's selected. Rows that `distinct` counts as one can differ in this.")
			continue
		}
		if i >= len(on) do return
		for item in on do found = found || same_expr(a, item, what)
		if !found {
			fail(a, location, "`distinct on` keeps the first row of each, so what it's on comes first in `order by`", "Order by what's in `distinct on (...)` first, and then by what says which row is first.")
			return
		}
	}
}

// The column a merged one is, to PostgreSQL, following `is`, or the one given.
@(private = "file")
same_col :: proc(c: ^Scope_Col) -> ^Scope_Col {
	c := c
	for c.is != nil do c = c.is
	return c
}

// A column that `using` merged is, to PostgreSQL, one side's column where that's what it is, so grouping by one is grouping by the other.
// Where it's an expression of them, grouping by it is grouping by that expression only, and it can be read where what it's made of is grouped.
@(private = "file")
is_grouped :: proc(g: ^Grouped, c: ^Scope_Col) -> bool {
	for have in g.cols do if same_col(have) == same_col(c) do return true
	if c := same_col(c); len(c.sources) > 0 {
		// Inner and left joins convert the left side, a right join the right side, and a full join has both.
		parts := c.sources
		if !c.either do parts = parts[:1]
		for part in parts do if !is_grouped(g, part) do return false
		return true
	}
	return false
}

@(private = "file")
ungrouped :: proc(a: ^Analyzer, g: ^Grouped, n: json.Value, no_group: bool) {
	for by in g.exprs {
		if same_expr(a, by, n) do return
	}
	#partial switch x in n {
	case json.Array:
		for item in x do ungrouped(a, g, item, no_group)
	case json.Object:
		if len(x) == 1 {
			kind, inner := node(n)
			switch kind {
			case "ColumnRef":
				names := names_of(field(inner, "fields"))
				if len(names) < len(as_list(field(inner, "fields"))) do return
				c := local_col(a, n)
				if c == nil || is_grouped(g, c) || slice.contains(g.said[:], c) do return
				append(&g.said, c)
				written := strings.join(names, ".")
				if no_group {
					fail(a, int(int_of(inner, "location", -1)), fmt.aprintf("`%s` is read beside an aggregate, in a query with no `group by`", written), fmt.aprintf("Add `group by %s` for a row for each, or say which `%s` is wanted, as `max(%s)` does. An aggregate makes one row of them all.", written, written, written))
				} else {
					fail(a, int(int_of(inner, "location", -1)), fmt.aprintf("`%s` isn't in `group by`, and isn't inside an aggregate", written), fmt.aprintf("Add it to `group by`, or say which `%s` is wanted, as `max(%s)` does. A group has one row, and the rows in it can differ in this.", written, written))
				}
				return
			case "SubLink":
				return
			case "FuncCall":
				if is_any_aggregate(a, inner) do return
			case "CoalesceExpr":
				// `coalesce(a.id, b.id)` is what a full join's merged `id` is, so grouping by that is grouping by this.
				args := as_list(field(inner, "args"))
				if len(args) != 2 do break
				l, r := local_col(a, args[0]), local_col(a, args[1])
				if l == nil || r == nil do break
				for have in g.cols do if have.either && len(have.sources) == 2 && same_col(have.sources[0]) == same_col(l) && same_col(have.sources[1]) == same_col(r) do return
			}
		}
		for _, value in x do ungrouped(a, g, value, no_group)
	}
}

// Whether a call is an aggregate, whatever it's given. `is_aggregate_call` counts arguments to tell SQLite's `max(a, b)` from `max(a)`, and here a call that might be one is one.
@(private = "file")
is_any_aggregate :: proc(a: ^Analyzer, call: json.Value) -> bool {
	if has(call, "over") do return false
	if flag_of(call, "agg_star") || flag_of(call, "agg_within_group") || flag_of(call, "agg_distinct") || has(call, "agg_filter") || has(call, "agg_order") do return true
	_, name := last_name(field(call, "funcname"))
	declared := a.cat.funcs[name]
	for fn in declared {
		if fn.kind == 'a' do return true
	}
	return len(declared) == 0
}

// Whether two expressions are the same thing written twice. Where each was written doesn't count, and a column is the column it reads, however it was named.
@(private = "file")
same_expr :: proc(a: ^Analyzer, x, y: json.Value) -> bool {
	switch left in x {
	case json.Null:
		_, same := y.(json.Null)
		return same
	case json.Integer:
		right, same := y.(json.Integer)
		return same && left == right
	case json.Float:
		right, same := y.(json.Float)
		return same && left == right
	case json.Boolean:
		right, same := y.(json.Boolean)
		return same && left == right
	case json.String:
		right, same := y.(json.String)
		return same && left == right
	case json.Array:
		right, same := y.(json.Array)
		if !same || len(left) != len(right) do return false
		for item, i in left {
			if !same_expr(a, item, right[i]) do return false
		}
		return true
	case json.Object:
		right, same := y.(json.Object)
		if !same do return false
		if "ColumnRef" in left && "ColumnRef" in right {
			l, r := local_col(a, x), local_col(a, y)
			if l != nil && r != nil do return l == r
		}
		count := 0
		for key, value in left {
			if key == "location" do continue
			count += 1
			if !(key in right) || !same_expr(a, value, right[key]) do return false
		}
		for key in right {
			if key != "location" do count -= 1
		}
		return count == 0
	}
	return x == nil && y == nil
}

// A table's name as a query wrote it, with its schema if it gave one, so what's said is missing is what was asked for.
@(private = "file")
written_name :: proc(schema, name: string) -> string {
	return schema == "" ? name : strings.concatenate({schema, ".", name})
}

@(private = "file")
target_relation :: proc(a: ^Analyzer, v: json.Value) -> (^Relation, ^Rel_Ref) {
	schema := text_of(v, "schemaname")
	name := text_of(v, "relname")
	relation := find_relation(a.cat, schema, name)
	location := int(int_of(v, "location", -1))
	if relation == nil {
		fail(a, location, fmt.aprintf("there's no table named `%s`", written_name(schema, name)), tables_help(name))
		a.unknown_table = true
		return nil, nil
	}
	if relation.kind != 'r' {
		fail(a, location, fmt.aprintf("`%s` is a view, and writing through views isn't supported yet", name))
		return nil, nil
	}
	r := rel_from_relation(a, relation, "")
	r.location = location
	apply_alias(r, field(v, "alias"))
	if len(a.pairs) > 0 do money_mark(a, r)
	return relation, r
}

@(private)
add_violation :: proc(a: ^Analyzer, kind: Violation_Kind, name: string, relation: ^Relation) {
	add_violation_of(a, Violation{kind = kind, name = name, relation = relation.name})
}

@(private)
add_violation_of :: proc(a: ^Analyzer, v: Violation) {
	// Held to be kept, or for what a handler around it catches: see runs.odin.
	if a.sink != nil {
		// Once each: what's met again by many ways would otherwise be held once for each.
		if !slice.contains(a.sink[:], v) do append(a.sink, v)
		return
	}
	// One kind and name is one violation, whichever table says it.
	if (Violation{kind = v.kind, name = v.name}) in a.violation_set do return
	a.violation_set[Violation{kind = v.kind, name = v.name}] = true
	append(&a.violations, v)
}

@(private = "file")
returning :: proc(a: ^Analyzer, body: json.Value, card_with_rows: Cardinality) -> Select_Out {
	list := field(body, "returningList")
	if len(as_list(list)) == 0 do return Select_Out{card = .Count}
	cols := make([dynamic]Out_Column)
	params := make([dynamic]int)
	target_list(a, list, &cols, &params, nil)
	if a.money_on do money_finish(a, cols[:])
	return Select_Out{cols[:], params[:], card_with_rows}
}

@(private)
key_touched :: proc(columns: []string, touched: []string) -> bool {
	for column in columns {
		for t in touched {
			if column == t do return true
		}
	}
	return false
}

@(private)
same_columns :: proc(a, b: []string) -> bool {
	if len(a) != len(b) do return false
	for x in a {
		found := false
		for y in b {
			if x == y do found = true
		}
		if !found do return false
	}
	return true
}

@(private = "file")
analyze_insert :: proc(a: ^Analyzer, body: json.Value) -> Select_Out {
	scope := push_scope(a)
	defer pop_scope(a)
	scope.ctes = make(map[string]^Cte)
	if has(body, "withClause") do analyze_with(a, field(body, "withClause"))

	relation, rel := target_relation(a, field(body, "relation"))
	if relation == nil do return {}
	location := int(int_of(field(body, "relation"), "location", -1))

	// Which columns are written, in order.
	columns := make([dynamic]^Column)
	for item in as_list(field(body, "cols")) {
		_, target := node(item)
		name := text_of(target, "name")
		column := find_column(relation, name)
		if column == nil {
			fail(a, int(int_of(target, "location", -1)), fmt.aprintf("`%s` has no column named `%s`", relation.name, name))
			continue
		}
		if column.generated {
			fail(a, int(int_of(target, "location", -1)), fmt.aprintf("`%s` is generated, so it can't be written", name))
		}
		if column.kept_as_float != "" do kept_as_float(a, rel_key(relation.schema, strings.concatenate({relation.name, ".", column.name})), column.kept_as_float, int(int_of(target, "location", -1)))
		append(&columns, column)
	}
	if !has(body, "cols") {
		for &column in relation.columns {
			if column.kept_as_float != "" do kept_as_float(a, rel_key(relation.schema, strings.concatenate({relation.name, ".", column.name})), column.kept_as_float, location)
			if !column.generated do append(&columns, &column)
		}
	}
	hints := make([]string, len(columns))
	for column, i in columns do hints[i] = column.type

	source := field(body, "selectStmt")
	source_kind, source_body := node(source)
	card_rows := Cardinality.Many
	// A row inserted into a partitioned table is in a partition, which can say `not null` of a column the table doesn't.
	below := inserts_below(relation)
	written: Select_Out
	if source_kind == "SelectStmt" {
		written = analyze_select(a, source_body, hints)
		// Each row of `values` is said below, where it is.
		if len(written.cols) > len(columns) && !(has(body, "cols") && has(source_body, "valuesLists")) {
			fail(a, location, fmt.aprintf("this gives %d values, but the insert writes %d column%s", len(written.cols), len(columns), len(columns) == 1 ? "" : "s"))
		}
		for column, i in written.cols {
			if i >= len(columns) do break
			target := columns[i]
			param := i < len(written.params) ? written.params[i] : 0
			if param != 0 {
				origin := strings.concatenate({relation.schema, ".", relation.name, ".", target.name})
				set_param(a, Val{param = param}, target.type, target.origin != "" ? target.origin : origin)
				written_numeric(a, Val{param = param}, target, relation)
				// `insert ... select $1`; a row of `values` is each its own, below.
				if keep_writes && !has(source_body, "valuesLists") {
					if targets := as_list(field(source_body, "targetList")); len(targets) == len(written.cols) && !any_star(targets[:i]) {
						_, each := node(targets[i])
						written_as_is(a, field(each, "val"), target, relation)
					}
				}
				if !target.not_null do allow_null(a, Val{param = param})
				allow_null_elements(a, Val{param = param}, relation, target)
				if !target.not_null && below && not_null_below(relation, target.name) do add_violation(a, .Not_Null, target.name, relation)
			} else if column.nullable && (target.not_null || below && not_null_below(relation, target.name)) {
				add_violation(a, .Not_Null, target.name, relation)
			}
			// `values` has each row's own, below.
			if param == 0 && !has(source_body, "valuesLists") do time_written(a, Val{type = column.type, location = column.location, source = column.source}, target)
		}
		// Multiple VALUES rows keep their own parameters, which the first row's slots don't see.
		if lists := as_list(field(source_body, "valuesLists")); lists != nil {
			card_rows = len(lists) == 1 ? .One : .Many
			for row in lists {
				_, list := node(row)
				items := as_list(field(list, "items"))
				if has(body, "cols") && len(items) != len(columns) {
					wrong_count(a, items, columns[:], location)
				}
				for item, i in items {
					if i >= len(columns) do break
					target := columns[i]
					if kind, p := node(item); kind == "ParamRef" {
						origin := strings.concatenate({relation.schema, ".", relation.name, ".", target.name})
						v := Val{param = int(int_of(p, "number"))}
						set_param(a, v, target.type, origin)
						written_numeric(a, v, target, relation)
						written_as_is(a, item, target, relation)
						if !target.not_null do allow_null(a, v)
						allow_null_elements(a, v, relation, target)
						if !target.not_null && below && not_null_below(relation, target.name) do add_violation(a, .Not_Null, target.name, relation)
					} else if kind == "A_Const" && flag_of(p, "isnull") && never_null(a, target, has(body, "onConflictClause")) {
						fail(a, int(int_of(p, "location", i64(location))), fmt.aprintf("`%s.%s` can't be NULL, which this is", relation.name, target.name))
					} else if kind == "A_Const" {
						if flag_of(p, "isnull") && below && not_null_below(relation, target.name) do add_violation(a, .Not_Null, target.name, relation)
						v := const_val(a, p, int(int_of(p, "location", i64(location))))
						written_numeric(a, v, target, relation)
						time_written(a, v, target)
					} else if i < len(written.cols) {
						time_written(a, Val{type = written.cols[i].type, location = location_of(item)}, target)
					}
				}
			}
		}
	} else {
		card_rows = .One // DEFAULT VALUES
	}

	// Everything without a default has to be given.
	for &column in relation.columns {
		if !column.not_null || column.has_default || column.generated do continue
		given := false
		for c in columns {
			if c == &column do given = true
		}
		// `default values` gives nothing, whatever `columns` says it could have.
		if !given && source_kind == "SelectStmt" || !has(body, "selectStmt") {
			fail(a, location, fmt.aprintf("`%s.%s` can't be NULL and has no default, so this insert has to set it", relation.name, column.name))
		}
	}
	// A partition's own `not null`, which the row is held to where it goes.
	if below do for &column in relation.columns {
		if column.not_null || column.has_default || column.generated || !not_null_below(relation, column.name) do continue
		given := false
		for c in columns do given = given || c == &column
		if !given || !has(body, "selectStmt") do add_violation(a, .Not_Null, column.name, relation)
	}

	frame := frame_of(rel)
	append(&scope.frames, frame)

	touched := make([dynamic]string)
	for column in columns do append(&touched, column.name)
	covered := make([dynamic]string) // unique keys the conflict clause handles

	conflict := field(body, "onConflictClause")
	action := text_of(conflict, "action")
	if conflict == nil && !a.replace do a.changes += {.Insert}
	upsert_set := make([dynamic]string)
	// The columns `do update set` gives what was coming for them, as `set email = excluded.email`, which keeps a key the conflict was on.
	kept_as_coming := make([dynamic]string, context.temp_allocator)
	if conflict != nil {
		infer := field(conflict, "infer")
		target_columns := make([dynamic]string)
		for item in as_list(field(infer, "indexElems")) {
			_, element := node(item)
			append(&target_columns, text_of(element, "name"))
			if name := text_of(element, "name"); name != "" && find_column(relation, name) == nil {
				fail(a, location, fmt.aprintf("`%s` has no column named `%s`", relation.name, name))
			}
		}
		named := text_of(infer, "conname")
		matched, named_found := false, false
		// PostgreSQL refuses a `deferrable` key or exclusion constraint as what a conflict is on, as its violation can come later than the row.
		deferrable := ""
		// The table's own keys, by name or by their columns, and a partition's indexes for its partitioned table's keys, which cover those
		// keys by their names there; and the partitioned table's keys by their columns.
		for keys in ([][]Key{own_keys(relation), relation.partition_keys[:]}) do for key in keys {
			by_name := named != "" && key.name == named
			if !by_name && !same_columns(key.columns, target_columns[:]) do continue
			append(&covered, key.name)
			append(&covered, ..names_up(a.cat, relation, key))
			matched = true
			if by_name && key.index_only do fail(a, location, fmt.aprintf("`%s` is a unique index, not a constraint, which is what `on conflict on constraint` names", named), "Name its columns instead, as `on conflict (a, b)`.")
			named_found = named_found || by_name
			if key.deferrable && deferrable == "" do deferrable = key.name
		}
		for parent in ancestors(a.cat, relation) do if parent.partitioned do for key in own_keys(parent) {
			if !same_columns(key.columns, target_columns[:]) do continue
			append(&covered, key.name)
			matched = true
			if key.deferrable && deferrable == "" do deferrable = key.name
		}
		for excl in relation.exclusions do if named != "" && excl.name == named && excl.deferrable do deferrable = excl.name
		if deferrable != "" {
			fail(a, location, fmt.aprintf("`%s` is `deferrable`, and PostgreSQL refuses a deferrable constraint as what `on conflict` is about", deferrable), "Name one that isn't deferrable, or make this one not deferrable: in a migration, drop it and add it again without `deferrable`.")
		}
		if named != "" && !named_found do unknown_conflict_constraint(a, relation, named, name_after(a.text, int(int_of(infer, "location", -1)), "constraint", location))
		// `on conflict (a, b) where ...` names a partial index by its columns. Whether its `where` implies the index's is the engine's word, when it's prepared.
		if has(infer, "whereClause") {
			for key in relation.partial_keys {
				if same_columns(key.columns, target_columns[:]) do append(&covered, key.name)
			}
		}
		if len(target_columns) > 0 && !matched && !has(infer, "whereClause") {
			fail(a, location, "this `on conflict` doesn't match any unique key", "Name the exact columns of a primary key or unique constraint.")
		}
		if !has(conflict, "infer") {
			if action == "ONCONFLICT_UPDATE" {
				fail(a, location, "`on conflict do update` has to say which key it's about", "As in `on conflict (email) do update ...`.")
			}
			// Every unique index of the table the row goes in is one this is about.
			for key in own_keys(relation) do append(&covered, key.name)
			for key in relation.other_unique do append(&covered, key.name)
			for parent in ancestors(a.cat, relation) do if parent.partitioned {
				for key in own_keys(parent) do append(&covered, key.name)
				for key in parent.other_unique do append(&covered, key.name)
			}
			if inserts_below(relation) do for below in descendants(relation) {
				for key in own_keys(below) do append(&covered, key.name)
				for key in below.other_unique do append(&covered, key.name)
			}
			// And every exclusion constraint. PostgreSQL refuses a deferrable one among them when it comes to it, which is for any row that
			// conflicts with nothing checked before it, so every row that's new.
			deferrable := deferrable_of(relation)
			if inserts_below(relation) do for below in descendants(relation) do if deferrable == "" do deferrable = deferrable_of(below)
			if action == "ONCONFLICT_NOTHING" && deferrable != "" {
				fail(a, location, fmt.aprintf("`on conflict` without a key is about every key of `%s`, and PostgreSQL refuses it there, as `%s` is `deferrable`", relation.name, deferrable), "Name a key that isn't deferrable, as `on conflict (a, b)`, or make that one not deferrable: in a migration, drop it and add it again without `deferrable`.")
			}
		}
		if action == "ONCONFLICT_UPDATE" {
			excluded := rel_from_relation(a, relation, "excluded")
			// A key with the currency in it says the row there and the one coming are in the same currency.
			if len(a.pairs) > 0 do money_conflict(a, rel, excluded, target_columns[:])
			excluded_frame := new(Frame)
			append(&excluded_frame.rels, excluded)
			append(&scope.frames, excluded_frame)
			for item in as_list(field(conflict, "targetList")) {
				_, target := node(item)
				name := text_of(target, "name")
				append(&upsert_set, name)
				if ref_kind, ref := node(field(target, "val")); ref_kind == "ColumnRef" && len(as_list(field(target, "indirection"))) == 0 {
					if names := names_of(field(ref, "fields")); len(names) == 2 && names[0] == "excluded" && names[1] == name do append(&kept_as_coming, name)
				}
				column := find_column(relation, name)
				if column == nil {
					fail(a, int(int_of(target, "location", -1)), fmt.aprintf("`%s` has no column named `%s`", relation.name, name))
					continue
				}
				v := expr(a, field(target, "val"), column.type)
				set_param(a, v, column.type, strings.concatenate({relation.schema, ".", relation.name, ".", name}))
				written_numeric(a, v, column, relation)
				written_as_is(a, field(target, "val"), column, relation)
				time_written(a, v, column)
				if !column.not_null do allow_null(a, v)
				allow_null_elements(a, v, relation, column)
				// What the update writes is held to `not null` as an update's `set` is.
				if v.nullable && column.not_null && v.param == 0 do add_violation(a, .Not_Null, name, relation)
			}
			if has(conflict, "whereClause") {
				v := expr(a, field(conflict, "whereClause"), "bool")
				set_param(a, v, "bool")
			}
			pop(&scope.frames)
		}
		// It might not return a row, and an update's `before` row trigger can skip the one it would.
		// The row it updates is in a partition, whose own trigger runs.
		if action == "ONCONFLICT_NOTHING" || has(conflict, "whereClause") || action == "ONCONFLICT_UPDATE" && before_trigger(a, relation, BEFORE_UPDATE, relation.partitioned) {
			if card_rows == .One do card_rows = .Optional
		}
	}
	// A `before insert` row trigger can skip the row, as `return null` or `raise(ignore)` does.
	if before_trigger(a, relation, BEFORE_INSERT, relation.partitioned) {
		a.trigger_can_skip = true
		if card_rows == .One do card_rows = .Optional
	}

	written_can_break(a, relation, touched[:], covered[:], inserts_below(relation))
	// The row an upsert updates is held to what an update of those columns is: its keys, foreign keys and checks, and the foreign keys that
	// refer to it.
	if action == "ONCONFLICT_UPDATE" {
		// A key the conflict was on can't be broken by giving its columns what was coming, which is what they hold.
		kept_keys := make([dynamic]string, context.temp_allocator)
		owners := make([dynamic]^Relation, context.temp_allocator)
		append(&owners, relation)
		append(&owners, ..ancestors(a.cat, relation))
		for owner in owners do for keys in ([][]Key{own_keys(owner), owner.partition_keys[:]}) do for key in keys {
			if !slice.contains(covered[:], key.name) do continue
			kept := true
			for column in key.columns do kept = kept && (!slice.contains(upsert_set[:], column) || slice.contains(kept_as_coming[:], column))
			if kept do append(&kept_keys, key.name)
		}
		written_can_break(a, relation, upsert_set[:], kept_keys[:], relation.partitioned)
		add_incoming_keys(a, relation, upsert_set[:], false, relation.partitioned)
	}
	// What its triggers and rules write and raise, and what's called when its rows are written; the update's too for an upsert, and on SQLite
	// a replace deletes the row in the way, through its delete triggers.
	runs_on(a, relation, TRIGGER_INSERT, touched[:], covered[:], inserts_below(relation))
	if action == "ONCONFLICT_UPDATE" do runs_on(a, relation, TRIGGER_UPDATE, upsert_set[:], nil, relation.partitioned)
	if a.cat.dialect == .SQLite && (a.replace || relation.replaces) do runs_on(a, relation, TRIGGER_DELETE, nil, nil, false)

	return returning(a, body, card_rows)
}

@(private = "file")
analyze_update :: proc(a: ^Analyzer, body: json.Value) -> Select_Out {
	scope := push_scope(a)
	defer pop_scope(a)
	scope.no_aggregates, scope.no_windows = "an `update`", "an `update`" // which has no groups to make one of, and a subquery in it has a scope of its own
	scope.ctes = make(map[string]^Cte)
	if has(body, "withClause") do analyze_with(a, field(body, "withClause"))

	relation, rel := target_relation(a, field(body, "relation"))
	if relation == nil do return {}
	a.changes += {.Update}
	append(&scope.frames, frame_of(rel))
	add_from(a, field(body, "fromClause"))
	if has(body, "whereClause") {
		where_clause := field(body, "whereClause")
		collect_facts(a, where_clause, true)
		// Read before the assignments, which say what `returning` sees, and only of the statement itself, not of one in a `with`.
		if scope.parent == nil {
			for c in rel.cols do if c.where_fact do append(&a.where_not_null, c.name)
		}
		collect_eqs(a, where_clause, nil)
		if a.money_on do money_where(a, where_clause, nil)
		time_where(a, where_clause)
		condition(a, where_clause, "`where`")
	}

	touched := make([dynamic]string)
	reach := flag_of(field(body, "relation"), "inh")
	assignments(a, relation, rel, field(body, "targetList"), &touched, reach)
	written_can_break(a, relation, touched[:], nil, reach)
	add_incoming_keys(a, relation, touched[:], false, reach)
	// A row an update moves to another partition is inserted there, through that partition's `before insert` triggers.
	written_by_trigger(a, relation, rel, reach, relation.partitioned ? BEFORE_UPDATE | BEFORE_INSERT : BEFORE_UPDATE, touched[:])
	runs_on(a, relation, TRIGGER_UPDATE, touched[:], nil, reach)
	if a.cat.dialect == .SQLite && (a.replace || relation.replaces) do runs_on(a, relation, TRIGGER_DELETE, nil, nil, false)

	return returning(a, body, at_most_one_row(scope) ? .Optional : .Many)
}

// What a `set` assigns, in an `update` or a `merge`'s: each value is typed by its column, and `touched` gets the columns' names.
@(private = "file")
assignments :: proc(a: ^Analyzer, relation: ^Relation, rel: ^Rel_Ref, targets: json.Value, touched: ^[dynamic]string, below: bool) {
	assigned := make(map[string]bool, allocator = context.temp_allocator)
	may_be_null := make(map[string]bool, allocator = context.temp_allocator)
	only_params := make(map[string]bool, allocator = context.temp_allocator)
	for item in as_list(targets) {
		_, target := node(item)
		name := text_of(target, "name")
		location := int(int_of(target, "location", -1))
		column := find_column(relation, name)
		if column == nil {
			fail(a, location, fmt.aprintf("`%s` has no column named `%s`", relation.name, name))
			continue
		}
		if column.generated do fail(a, location, fmt.aprintf("`%s` is generated, so it can't be written", name))
		if column.kept_as_float != "" do kept_as_float(a, rel_key(relation.schema, strings.concatenate({relation.name, ".", column.name})), column.kept_as_float, location)
		// Two assignments that are each a parameter alone are let by: a `set` that takes changes is checked with every assignment it could send, and sends the ones
		// that are set, so a record that's cleared or merged into has both of those for each of its columns here, and only ever sends one.
		value_kind, _ := node(field(target, "val"))
		if a.cat.dialect == .Postgres && len(as_list(field(target, "indirection"))) == 0 && slice.contains(touched[:], name) && (value_kind != "ParamRef" || !only_params[name]) {
			fail(a, location, fmt.aprintf("`%s` is set twice", name), "Set each column once.")
		}
		only_params[name] = value_kind == "ParamRef" && (only_params[name] or_else true)
		append(touched, name)
		value := field(target, "val")
		// `set tags[$1] = $2` writes one element, and says nothing about the whole column being non-NULL. A `jsonb` column's
		// `set home['city'] = $1` writes one key, which is `jsonb` too, and one assignment of that kind for each key is allowed.
		if steps := as_list(field(target, "indirection")); len(steps) > 0 {
			element, is_arr := element_of(a.cat, column.type)
			is_json := !is_arr && base_of(a.cat, column.type) == "jsonb"
			for step in steps {
				if kind, part := node(step); kind == "A_Indices" && !is_json {
					for key in ([]string{"lidx", "uidx"}) {
						if has(part, key) do set_param(a, expr(a, field(part, key), "int4"), "int4")
					}
				}
			}
			if is_json do element, is_arr = "jsonb", true
			v := expr(a, value, is_arr ? element : "")
			if is_arr do set_param(a, v, element)
			allow_null(a, v)
			continue
		}
		// `set (a, b) = (select x, y ...)`.
		if kind, multi := node(value); kind == "MultiAssignRef" {
			source_kind, source := node(field(multi, "source"))
			if source_kind == "SubLink" {
				_, query := node(field(source, "subselect"))
				analyze_select(a, query, nil)
			} else if source_kind == "RowExpr" {
				number := int(int_of(multi, "colno"))
				args := as_list(field(source, "args"))
				if number >= 1 && number <= len(args) {
					v := expr(a, args[number - 1], column.type)
					set_param(a, v, column.type, strings.concatenate({relation.schema, ".", relation.name, ".", name}))
					written_numeric(a, v, column, relation)
					written_as_is(a, args[number - 1], column, relation)
					time_written(a, v, column)
					if !column.not_null do allow_null(a, v)
					allow_null_elements(a, v, relation, column)
				}
			}
			continue
		}
		v := expr(a, value, column.type)
		set_param(a, v, column.type, strings.concatenate({relation.schema, ".", relation.name, ".", name}))
		written_numeric(a, v, column, relation)
		written_as_is(a, value, column, relation)
		time_written(a, v, column)
		if !column.not_null do allow_null(a, v)
		allow_null_elements(a, v, relation, column)
		if v.is_null && never_null(a, column, false) {
			fail(a, v.location, fmt.aprintf("`%s.%s` can't be NULL, which this is", relation.name, name))
		} else if v.nullable && column.not_null && v.param == 0 {
			add_violation(a, .Not_Null, name, relation)
		} else if !column.not_null && (v.nullable || v.param != 0) && below && not_null_below(relation, name) {
			// A table below it, whose rows this reaches, can say `not null` of a column this one doesn't, and a parameter here can be NULL.
			add_violation(a, .Not_Null, name, relation)
		}
		// RETURNING sees what was just written. A column written twice, which SQLite allows and the assignments a change can leave out
		// make, is only known not to be NULL if neither can be.
		maybe_null := v.nullable || (v.param != 0 && a.params[v.param - 1].nullable)
		if maybe_null do may_be_null[name] = true
		if c := rel_col(rel, name); c != nil {
			if may_be_null[name] && assigned[name] do c.where_fact = false
			else if !maybe_null && v.type != UNKNOWN do c.where_fact = true
		}
		assigned[name] = true
	}
}

// What writing these columns of a table can break: a key any of them is in, unless it's one of `covered`, which an `on conflict` handles, a foreign key, and a check.
// With `reach`, the rows can be in the tables below it, as a row inserted through a partitioned table is and an `update` without `only` reaches,
// and they're held to those tables' own constraints too, and to what those inherit from elsewhere. `except` is a foreign key that can't be
// broken by the change, as one whose rows a cascade sets to NULL.
@(private)
written_can_break :: proc(a: ^Analyzer, relation: ^Relation, touched: []string, covered: []string, reach: bool, except: ^Foreign_Key = nil) {
	from :: proc(a: ^Analyzer, relation, owner: ^Relation, touched, covered: []string, inherited: bool, except: ^Foreign_Key) {
		if !inherited || owner.partitioned {
			for key in own_keys(owner) {
				// A key the statement doesn't write can only come from its default, such as a serial.
				// One that's `initially deferred` is checked at `commit`, past a handler in a function that wrote it.
				if !slice.contains(covered, key.name) && key_touched(key.columns, touched) do add_violation_of(a, Violation{kind = .Unique, name = key.name, relation = relation.name, kept = key.deferred})
			}
			for key in owner.other_unique {
				if !slice.contains(covered, key.name) && (len(key.columns) == 0 || key_touched(key.columns, touched)) do add_violation(a, .Unique, key.name, relation)
			}
			for fk in owner.foreign_keys {
				// SQLite's have no names.
				if except != nil && fk.name == except.name && fk.target == except.target && slice.equal(fk.columns, except.columns) do continue
				if key_touched(fk.columns, touched) do add_violation_of(a, Violation{kind = .Foreign_Key, name = fk.name, relation = relation.name, kept = fk.deferred})
			}
		}
		for check in owner.checks {
			if inherited && check.no_inherit do continue
			if len(check.columns) == 0 || key_touched(check.columns, touched) do add_violation(a, .Check, check.name, relation)
		}
	}
	from(a, relation, relation, touched, covered, false, except)
	for parent in ancestors(a.cat, relation) do from(a, relation, parent, touched, covered, true, except)
	if !reach do return
	for below in descendants(relation) {
		from(a, relation, below, touched, covered, false, except)
		for parent in ancestors(a.cat, below) do from(a, relation, parent, touched, covered, true, except)
	}
}

// Whether a row inserted into the table goes into a table below it: a partitioned table's rows are its partitions'.
@(private)
inserts_below :: proc(r: ^Relation) -> bool {
	return r.partitioned && r.partition_by
}

// The name of a key or exclusion constraint of the table's that's `deferrable`, or "".
@(private = "file")
deferrable_of :: proc(r: ^Relation) -> string {
	for keys in ([][]Key{own_keys(r), r.partition_keys[:]}) do for key in keys do if key.deferrable do return key.name
	for excl in r.exclusions do if excl.deferrable do return excl.name
	return ""
}

// Whether a table below this one, a partition or a child, says `not null` of a column this one doesn't: a row there is held to it.
@(private)
not_null_below :: proc(r: ^Relation, name: string) -> bool {
	for each in descendants(r) do if column := find_column(each, name); column != nil && column.not_null do return true
	return false
}

// The names a partition's index for a key has in the tables it's in: the partitioned table's key it's for, and that one's in turn.
@(private = "file")
names_up :: proc(cat: ^Catalog, r: ^Relation, key: Key) -> []string {
	out := make([dynamic]string, context.temp_allocator)
	name := key.copy_of
	for up in ancestors(cat, r) {
		if name == "" do break
		next, found := "", false
		for keys in ([][]Key{own_keys(up), up.partition_keys[:]}) do for k in keys do if !found && k.name == name do next, found = k.copy_of, true
		if !found do continue
		append(&out, name)
		name = next
	}
	return out[:]
}

// `on conflict on constraint` with a name the table has no key by: the server refuses it each time, so it's an error, where what the table
// has by name is followed here.
@(private = "file")
unknown_conflict_constraint :: proc(a: ^Analyzer, relation: ^Relation, named: string, location: int) {
	for excl in relation.exclusions do if excl.name == named do return
	// A partition's copy of a partitioned table's exclusion constraint isn't followed.
	for up in ancestors(a.cat, relation) do if up.partitioned && len(up.exclusions) > 0 do return
	for check in relation.checks do if check.name == named {
		fail(a, location, fmt.aprintf("`%s` is a check, and `on conflict on constraint` names a unique key or an exclusion constraint", named), "Name the key the row can conflict on, or its columns, as `on conflict (a, b)`.")
		return
	}
	for fk in relation.foreign_keys do if fk.name == named {
		fail(a, location, fmt.aprintf("`%s` is a foreign key, and `on conflict on constraint` names a unique key or an exclusion constraint", named), "Name the key the row can conflict on, or its columns, as `on conflict (a, b)`.")
		return
	}
	// A name that's numbered, or that something unfollowed may have made or changed, may be another in the database.
	if a.cat.dialect != .Postgres || a.cat.unfollowed != 0 || relation.copied == "like" do return
	for keys in ([][]Key{own_keys(relation), relation.partition_keys[:]}) do for key in keys do if key.doubt != "" do return
	known := make([dynamic]string, context.temp_allocator)
	for keys in ([][]Key{own_keys(relation), relation.partition_keys[:]}) do for key in keys do if !key.index_only do append(&known, fmt.tprintf("`%s`", key.name))
	for excl in relation.exclusions do append(&known, fmt.tprintf("`%s`", excl.name))
	help := len(known) > 0 ? fmt.aprintf("It has %s.", strings.join(known[:], ", ")) : "It has none: name the columns of a unique index instead, as `on conflict (a, b)`."
	fail(a, location, fmt.aprintf("`%s` has no unique key or exclusion constraint named `%s`, so the server refuses this", relation.name, named), help)
}

// Where the name after `word` is in `text`, looking from `from`: as `on constraint name` says it. Or `otherwise`, if it's not there.
@(private = "file")
name_after :: proc(text: string, from: int, word: string, otherwise: int) -> int {
	if from < 0 || from >= len(text) do return otherwise
	at := strings.index(strings.to_lower(text[from:], context.temp_allocator), word)
	if at < 0 do return otherwise
	at += from + len(word)
	for at < len(text) && strings.is_space(rune(text[at])) do at += 1
	return at < len(text) ? at : otherwise
}

// `merge into t using s on ... when matched then update ... when not matched then insert ...`: each row of the source goes to the first `when` it fits, so
// the statement can break whatever any of its branches can, and what it returns is a row for each one a branch wrote.
@(private = "file")
analyze_merge :: proc(a: ^Analyzer, body: json.Value) -> Select_Out {
	scope := push_scope(a)
	defer pop_scope(a)
	scope.no_aggregates, scope.no_windows = "a `merge`", "a `merge`"
	scope.ctes = make(map[string]^Cte)
	if has(body, "withClause") do analyze_with(a, field(body, "withClause"))

	relation, rel := target_relation(a, field(body, "relation"))
	if relation == nil do return {}
	a.changes += {.Update}
	location := int(int_of(field(body, "relation"), "location", -1))
	append(&scope.frames, frame_of(rel))
	source := from_item(a, field(body, "sourceRelation"))
	if source != nil do append(&scope.frames, source)
	names_once(a)
	if a.money_on && has(body, "joinCondition") do money_where(a, field(body, "joinCondition"), nil)
	if has(body, "joinCondition") do condition(a, field(body, "joinCondition"), "a `merge`'s `on`")

	touched := make([dynamic]string)
	updated := make([dynamic]string)
	deletes, inserts, target_can_be_missing, source_can_be_missing := false, false, false, false
	reach := flag_of(field(body, "relation"), "inh")
	for item in as_list(field(body, "mergeWhenClauses")) {
		_, clause := node(item)
		match_kind := text_of(clause, "matchKind")
		if has(clause, "condition") do condition(a, field(clause, "condition"), "a `when`'s `and`")
		switch text_of(clause, "commandType") {
		case "CMD_UPDATE":
			own := make([dynamic]string)
			assignments(a, relation, rel, field(clause, "targetList"), &own, reach)
			append(&touched, ..own[:])
			append(&updated, ..own[:])
		case "CMD_DELETE":
			deletes = true
		case "CMD_INSERT":
			// A row it inserts into a partitioned table is in a partition, `only` or not.
			merge_insert(a, relation, clause, location, &touched, reach || inserts_below(relation))
			inserts = true
		}
		if match_kind == "MERGE_WHEN_NOT_MATCHED_BY_SOURCE" do source_can_be_missing = true
		if match_kind == "MERGE_WHEN_NOT_MATCHED_BY_TARGET" do target_can_be_missing = true
	}
	_ = target_can_be_missing
	written_can_break(a, relation, touched[:], nil, reach || inserts && inserts_below(relation))
	if deletes do add_incoming_keys(a, relation, nil, true, reach)
	if len(updated) > 0 do add_incoming_keys(a, relation, updated[:], false, reach)
	if inserts do runs_on(a, relation, TRIGGER_INSERT, touched[:], nil, reach || inserts_below(relation))
	if len(updated) > 0 do runs_on(a, relation, TRIGGER_UPDATE, updated[:], nil, reach)
	if deletes do runs_on(a, relation, TRIGGER_DELETE, nil, nil, reach)

	// A row a branch wrote with nothing in the source for it has NULL for the source's columns.
	if source_can_be_missing && source != nil {
		for r in source.rels do r.extended = true
	}
	written_by_trigger(a, relation, rel, flag_of(field(body, "relation"), "inh"), BEFORE_UPDATE | BEFORE_INSERT, nil)
	return returning(a, body, .Many)
}

// A `merge`'s `insert (a, b) values (x, y)`, which is an `insert` of one row from what the source gave.
@(private = "file")
merge_insert :: proc(a: ^Analyzer, relation: ^Relation, clause: json.Value, location: int, touched: ^[dynamic]string, below: bool) {
	columns := make([dynamic]^Column)
	named := as_list(field(clause, "targetList"))
	for item in named {
		_, target := node(item)
		name := text_of(target, "name")
		column := find_column(relation, name)
		if column == nil {
			fail(a, int(int_of(target, "location", -1)), fmt.aprintf("`%s` has no column named `%s`", relation.name, name))
			continue
		}
		if column.generated do fail(a, int(int_of(target, "location", -1)), fmt.aprintf("`%s` is generated, so it can't be written", name))
		append(&columns, column)
	}
	if len(named) == 0 {
		for &column in relation.columns {
			if !column.generated do append(&columns, &column)
		}
	}
	values := as_list(field(clause, "values"))
	if len(values) > len(columns) || len(named) > 0 && len(values) > 0 && len(values) != len(columns) {
		wrong_count(a, values, columns[:], location)
	}
	given := make([dynamic]^Column)
	for value, i in values {
		if i >= len(columns) do break
		target := columns[i]
		if kind, _ := node(value); kind == "SetToDefault" do continue
		append(&given, target)
		append(touched, target.name)
		v := expr(a, value, target.type)
		set_param(a, v, target.type, strings.concatenate({relation.schema, ".", relation.name, ".", target.name}))
		written_numeric(a, v, target, relation)
		written_as_is(a, value, target, relation)
		time_written(a, v, target)
		if !target.not_null do allow_null(a, v)
		allow_null_elements(a, v, relation, target)
		if v.is_null && never_null(a, target, false) {
			fail(a, v.location, fmt.aprintf("`%s.%s` can't be NULL, which this is", relation.name, target.name))
		} else if v.nullable && target.not_null && v.param == 0 {
			add_violation(a, .Not_Null, target.name, relation)
		} else if !target.not_null && (v.nullable || v.param != 0) && below && not_null_below(relation, target.name) {
			add_violation(a, .Not_Null, target.name, relation)
		}
	}
	for &column in relation.columns {
		if column.has_default || column.generated || slice.contains(given[:], &column) do continue
		if column.not_null do fail(a, location, fmt.aprintf("`%s.%s` can't be NULL and has no default, so this insert has to set it", relation.name, column.name))
		else if below && not_null_below(relation, column.name) do add_violation(a, .Not_Null, column.name, relation)
	}
}

// Other tables' foreign keys can stop this row from changing or going away: those to it, to a partitioned table it's a partition of, and with
// `reach`, to a table below it whose rows the statement reaches. One that cascades, or sets its columns to NULL or their default, changes
// the rows that refer to it instead, which can break what those rows are held to in turn: a key that restricts, a check, NOT NULL.
@(private)
add_incoming_keys :: proc(a: ^Analyzer, relation: ^Relation, touched: []string, deleting: bool, reach: bool, seen: ^map[string]bool = nil) {
	// The first, which the statement makes, is worked out once for the catalog, as a node of runs.odin's: what's added on the way, in order,
	// as every table the cascade reaches is visited again otherwise, for each statement, twice.
	if seen == nil {
		follow_cascade(a, relation, touched, deleting, reach)
		return
	}
	// A table and what's changed in it once, however many ways a cascade comes to it.
	visit := cascade_visit(relation, touched, deleting, reach)
	if visit in seen do return
	seen[visit] = true
	incoming_from(a, relation, touched, deleting, reach, seen)
}

@(private = "file")
cascade_visit :: proc(relation: ^Relation, touched: []string, deleting, reach: bool) -> string {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%p %v %v ", relation, deleting, reach)
	key_list(&b, touched)
	return strings.to_string(b)
}

// What a cascade's node is read as (see runs.odin): the walk from its table, which is visited.
@(private)
cascade_breaks :: proc(a: ^Analyzer, relation: ^Relation, touched: []string, deleting, reach: bool) {
	visited := make(map[string]bool, allocator = context.temp_allocator)
	visited[cascade_visit(relation, touched, deleting, reach)] = true
	incoming_from(a, relation, touched, deleting, reach, &visited)
}

@(private = "file")
incoming_from :: proc(a: ^Analyzer, relation: ^Relation, touched: []string, deleting: bool, reach: bool, seen: ^map[string]bool) {
	found := make([dynamic]Incoming_Key, context.temp_allocator)
	append(&found, ..incoming_keys(a.cat, rel_key(relation.schema, relation.name)))
	for parent in ancestors(a.cat, relation) do if parent.partitioned do append(&found, ..incoming_keys(a.cat, rel_key(parent.schema, parent.name)))
	if reach do for below in descendants(relation) do append(&found, ..incoming_keys(a.cat, rel_key(below.schema, below.name)))
	// In the order the tables are in the catalog, as each key is met in walking them.
	slice.sort_by(found[:], proc(x, y: Incoming_Key) -> bool {return x.order < y.order})
	for each in found {
		other, fk := each.from, each.from.foreign_keys[each.index]
		if !deleting && !key_touched(fk.targets, touched) do continue
		// A cascade's change is to the table's own rows, or a partitioned table's partitions'.
		below := other.partitioned && other.partition_by
		switch action := deleting ? fk.on_delete : fk.on_update; action {
		case 'c':
			if deleting {
				add_incoming_keys(a, other, nil, true, below, seen)
				// The rows it deletes run that table's delete triggers.
				runs_on(a, other, TRIGGER_DELETE, nil, nil, below)
			} else {
				changed_by_cascade(a, other, fk, action, false, below, seen)
			}
		case 'n', 'd':
			changed_by_cascade(a, other, fk, action, deleting, below, seen)
		case:
			add_violation_of(a, Violation{kind = .Foreign_Key, name = fk.name, relation = other.name, kept = fk.deferred})
		}
	}
}

// What a cascade changes in a table that refers to another: its foreign key's columns, set to the new key (`c`), to NULL (`n`) or to their
// default (`d`), which only that one of the three can make break the foreign key itself. NULL, or a default that's NULL as no default is,
// breaks `not null`, the table's or, below it, a partition's or a child's.
@(private = "file")
changed_by_cascade :: proc(a: ^Analyzer, other: ^Relation, fk: Foreign_Key, action: u8, deleting, below: bool, seen: ^map[string]bool) {
	// `on delete set null (a)` sets only those.
	written := fk.columns
	if deleting && action != 'c' && len(fk.set_columns) > 0 do written = fk.set_columns
	nulls := 0
	if action != 'c' do for name in written {
		column := find_column(other, name)
		if column == nil || action == 'd' && column.has_default do continue
		nulls += 1
		if column.not_null || below && not_null_below(other, name) do add_violation(a, .Not_Null, name, other)
	}
	// What a cascade sets the key to is a row that's there, and a key with a NULL in it refers to nothing, but with `match full`, where a
	// key that's part NULL breaks it.
	breaks := action != 'c' && (nulls == 0 || fk.match_full && nulls < len(fk.columns))
	set := fk
	written_can_break(a, other, written, cannot_collide(a, other, fk, action, written), below, nil if breaks else &set)
	add_incoming_keys(a, other, written, false, below, seen)
	// The rows it changes run that table's update triggers.
	runs_on(a, other, TRIGGER_UPDATE, written, nil, below)
}

// The keys of the table a cascade changes that what it writes can't break. NULL is never equal to another, so `set null` breaks no key that
// has one of the columns it sets and isn't `nulls not distinct`. And a key on just the foreign key's columns can't be broken by `on update cascade`:
// another row with the new values would refer to a row that has them, and none did, when the key it refers to is checked at once.
@(private = "file")
cannot_collide :: proc(a: ^Analyzer, other: ^Relation, fk: Foreign_Key, action: u8, written: []string) -> []string {
	same_set :: proc(x, y: []string) -> bool {
		if len(x) != len(y) do return false
		for each in x do if !slice.contains(y, each) do return false
		return true
	}
	// A key added `not valid` can have rows that don't refer to anything, with the new values among them.
	immediate := false
	if action == 'c' && !fk.deferrable && !fk.not_valid {
		if target := a.cat.relations[fk.target]; target != nil {
			for keys in ([][]Key{own_keys(target), target.uninherited_keys[:], target.partition_keys[:]}) {
				for key in keys do if same_set(key.columns, fk.targets) do immediate = !key.deferrable
			}
		}
	}
	out := make([dynamic]string, context.temp_allocator)
	for keys in ([][]Key{own_keys(other), other.partition_keys[:]}) {
		for key in keys {
			switch {
			case action == 'n' && !key.nulls_not_distinct && key_touched(key.columns, written): append(&out, key.name)
			case action == 'c' && immediate && same_set(key.columns, fk.columns): append(&out, key.name)
			}
		}
	}
	return out[:]
}

@(private = "file")
analyze_delete :: proc(a: ^Analyzer, body: json.Value) -> Select_Out {
	scope := push_scope(a)
	defer pop_scope(a)
	scope.no_aggregates, scope.no_windows = "a `delete`", "a `delete`" // which has no groups to make one of, and a subquery in it has a scope of its own
	scope.ctes = make(map[string]^Cte)
	if has(body, "withClause") do analyze_with(a, field(body, "withClause"))

	relation, rel := target_relation(a, field(body, "relation"))
	if relation == nil do return {}
	a.changes += {.Delete}
	append(&scope.frames, frame_of(rel))
	add_from(a, field(body, "usingClause"))
	if has(body, "whereClause") {
		where_clause := field(body, "whereClause")
		collect_facts(a, where_clause, true)
		collect_eqs(a, where_clause, nil)
		if a.money_on do money_where(a, where_clause, nil)
		time_where(a, where_clause)
		condition(a, where_clause, "`where`")
	}
	add_incoming_keys(a, relation, nil, true, flag_of(field(body, "relation"), "inh"))
	runs_on(a, relation, TRIGGER_DELETE, nil, nil, flag_of(field(body, "relation"), "inh"))
	return returning(a, body, at_most_one_row(scope) ? .Optional : .Many)
}

/*
A `Decimal` on SQLite is a text column with `collate decimal`, from SQLite's decimal extension. Where one side of a comparison is such a column, SQLite
compares by value, and so it does in `order by`, `group by`, `min` and `max`, as the column's collation goes with it. Everything else would be a float or
text compared a character at a time, so a statement is changed or refused: `sum` becomes the extension's exact sum, `collate decimal` goes after what's
ordered or grouped by, and a number written in the query becomes text. Arithmetic, `avg` and comparisons with no decimal column on either side are refused,
and the help says which of the extension's functions to write.
*/

// Whether SQLite orders and compares this by value: a decimal column, through any subquery, `with` or view, or `x collate decimal`.
@(private = "file")
sorts_as_decimal :: proc(a: ^Analyzer, v: Val) -> bool {
	return base_of(a.cat, v.type) == "numeric" && (v.collated || v.origin != "")
}

// A `numeric` or `decimal` column SQLite keeps as a float, which a query reads or writes. `origin` is `public.items.price`.
@(private = "file")
kept_as_float :: proc(a: ^Analyzer, origin, declared: string, location: int) {
	name := origin
	if dot := strings.index_byte(name, '.'); dot >= 0 do name = name[dot + 1:]
	column := name[strings.last_index_byte(name, '.') + 1:]
	numbers := ""
	if open := strings.index_byte(declared, '('); open >= 0 do numbers = declared[open:]
	fail_decimal(a, location, fmt.aprintf("`%s` is `%s`, which SQLite keeps as a float: `12.50` would be 12.5, and digits past the 15th would be lost", name, declared), fmt.aprintf("For a `Decimal`, declare it `%s text%s collate decimal`, which keeps every digit. For a float, read it as `cast(%s as real)`, or declare it `real`.", column, numbers, column))
}

@(private = "file")
fail_decimal :: proc(a: ^Analyzer, location: int, message: string, help: string) {
	a.decimal_refused = true
	fail(a, location, message, help)
}

@(private = "file")
add_edit :: proc(a: ^Analyzer, e: Edit) {
	for other in a.edits do if other.at == e.at && other.end == e.end do return
	append(&a.edits, e)
}

// What a `Decimal` is made of here: a number written in the query goes as its text, so `12.50` keeps its places and every digit. A float can't be one,
// as SQLite would give its value with digits it never had.
@(private = "file")
used_as_decimal :: proc(a: ^Analyzer, v: Val) {
	if v.number != "" {
		at := v.location
		if at < 0 || at + len(v.number) > len(a.text) || a.text[at:at + len(v.number)] != v.number {
			fail_decimal(a, v.location, fmt.aprintf("`%s` is a `Decimal` here, which SQLite would read as a float", v.number), fmt.aprintf("Write it as text, `'%s'`, so every digit is kept.", v.number))
			return
		}
		add_edit(a, Edit{at = at, end = at + len(v.number), pieces = slice.clone([]Edit_Piece{{text = fmt.aprintf("'%s'", v.number)}})})
		return
	}
	if v.param == 0 && base_of(a.cat, v.type) == "float8" {
		fail_decimal(a, v.location, "this is a float, which SQLite would give as a `Decimal` with whatever digits the float has", "Use a decimal column or a `Decimal` here, or read the float as a float.")
	}
}

// `+`, `-`, `*`, `/` and `%` on a `Decimal` would be a float's, and a comparison is only by value with a decimal column on one side.
@(private = "file")
decimal_operator :: proc(a: ^Analyzer, name: string, left, right: Val, has_left: bool, location: int) -> bool {
	is_decimal :: proc(a: ^Analyzer, v: Val) -> bool {return base_of(a.cat, v.type) == "numeric"}
	if !is_decimal(a, right) && !(has_left && is_decimal(a, left)) do return true
	switch name {
	case "+", "-", "*", "/", "%":
		if !has_left && name == "+" do return true
		help: string
		switch {
		case !has_left: help = "Write `decimal_sub(0, x)`, which SQLite computes exactly."
		case name == "+": help = "Write `decimal_add(a, b)`, which SQLite computes exactly."
		case name == "-": help = "Write `decimal_sub(a, b)`, which SQLite computes exactly."
		case name == "*": help = "Write `decimal_mul(a, b)`, which SQLite computes exactly."
		case: help = fmt.aprintf("Divide in the program, which says where to stop and how to round: `a.divide(b, scale: 2, rounding: .HalfEven)`. SQLite has no exact `%s`.", name)
		}
		fail_decimal(a, location, fmt.aprintf("SQLite computes `%s` with floats, so a `Decimal` would lose its places and any digit past the 15th", name), help)
		return false
	case "=", "<>", "!=", "<", "<=", ">", ">=":
		if !has_left do return true
		// A column of numbers makes SQLite compare as numbers, which for a `Decimal` means as a float.
		number_column :: proc(a: ^Analyzer, v: Val) -> bool {
			base := base_of(a.cat, v.type)
			return v.origin != "" && (base == "int8" || base == "float8" || base == "bool")
		}
		if sorts_as_decimal(a, left) && !number_column(a, right) || sorts_as_decimal(a, right) && !number_column(a, left) do return true
		message := "SQLite would compare this `Decimal` a character at a time, or as a float, as neither side is a decimal column"
		if number_column(a, left) || number_column(a, right) do message = "SQLite would compare a decimal column with a column of numbers as floats"
		fail_decimal(a, location, message, fmt.aprintf("Write `decimal_cmp(a, b) %s 0`, which compares them by value.", name == "!=" ? "<>" : name))
		return false
	}
	return true
}

// A call with a `Decimal` in it: `sum` becomes exact, `min` and `max` compare by value, and what would take it as a float is refused.
@(private = "file")
decimal_call :: proc(a: ^Analyzer, name: string, body: json.Value, vals: []Val, fn: ^Func, location: int) -> bool {
	first := -1
	for v, i in vals do if first < 0 && base_of(a.cat, v.type) == "numeric" do first = i
	if first < 0 do return true
	floats :: "SQLite computes `%s` with floats, so a `Decimal` would lose its places and any digit past the 15th"
	switch name {
	case "avg":
		fail_decimal(a, location, fmt.aprintf(floats, name), "Select `sum(x)` and `count(x)`, and divide in the program: `total.divide(n, scale: 2, rounding: .HalfEven)`.")
		return false
	case "total":
		fail_decimal(a, location, fmt.aprintf(floats, name), "Write `coalesce(sum(x), 0)`, which SQLite computes exactly.")
		return false
	}
	if fn == nil {
		fail_decimal(a, location, fmt.aprintf("SQLite's `%s` doesn't take a `Decimal`, and would read it as a float or as text", name), "Compute it in the program, or cast it: `cast(x as text)` for its text, `cast(x as real)` for a float.")
		return false
	}
	// `count(distinct x)` and the like tell values apart by their collation.
	if flag_of(body, "agg_distinct") && !sorts_as_decimal(a, vals[first]) do collate_after(a, vals[first].location)
	switch fn.name {
	case "sum":
		// The extension's sum gives 0 for nothing but NULLs, where `sum` gives NULL, so it's given only where there's something to add.
		name_end, end, ok := call_end(a.text, location)
		if !ok {
			fail_decimal(a, location, "SQLite computes `sum` with floats, and this one can't be made exact", "Write `decimal_sum(x)`.")
			return false
		}
		rest := Edit_Piece{from = name_end, to = end}
		add_edit(a, Edit{at = location, end = end, pieces = slice.clone([]Edit_Piece{{text = "(case when count"}, rest, {text = " then decimal_sum"}, rest, {text = " end)"}})})
	case "min", "max":
		for v in vals do if sorts_as_decimal(a, v) do return true
		collate_after(a, vals[first].location)
	}
	return true
}

// What's ordered, grouped or partitioned by: by value only if it's a decimal column or says `collate decimal`, which is put after it otherwise.
@(private = "file")
decimal_key :: proc(a: ^Analyzer, v: Val, n: json.Value) {
	if a.cat.dialect != .SQLite || base_of(a.cat, v.type) != "numeric" || sorts_as_decimal(a, v) do return
	if kind, _ := node(n); kind == "CollateClause" do return // another, which was asked for
	collate_after(a, v.location)
}

@(private = "file")
collate_after :: proc(a: ^Analyzer, at: int) {
	if at < 0 || at >= len(a.text) {
		fail_decimal(a, at, "SQLite would order this `Decimal` a character at a time, and `10.00` would come before `9.00`", "Write `collate decimal` after it.")
		return
	}
	end := expression_end(a.text, at)
	add_edit(a, Edit{at = end, end = end, pieces = slice.clone([]Edit_Piece{{text = " collate decimal"}})})
}

// `select distinct` and `union` tell rows apart by their text, unless a column compares by value.
@(private = "file")
distinct_decimals :: proc(a: ^Analyzer, columns: []Out_Column, what: string) {
	for column in columns {
		if base_of(a.cat, column.type) != "numeric" || column.collated || column.origin != "" do continue
		fail_decimal(a, column.location, fmt.aprintf("%s tells this `Decimal` apart by its text, so `1.0` and `1.00` would both be kept", what), "Write `collate decimal` after it, as `coalesce(price, 0) collate decimal as price`.")
	}
}
