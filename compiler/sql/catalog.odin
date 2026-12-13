/*
What the analyzer knows about a database: built-in PostgreSQL, from pg17_catalog.txt, plus whatever the
project's schema declares. No connection is involved, so a build needs no server and gives the same answer
on every machine. sql/real_server/gen_catalog.py regenerates the built-in part from a real server.
*/
package sql

import "core:encoding/json"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"

BUILTIN_CATALOG := #load("pg17_catalog.txt", string)
SQLITE_CATALOG := #load("sqlite_catalog.txt", string)

Dialect :: enum {
	Postgres,
	SQLite,
}

Type_Info :: struct {
	name:      string,
	category:  u8, // PostgreSQL's typcategory: N, S, B, A, D, ...
	preferred: bool,
	element:   string, // an array's element type
	kind:      u8, // b(ase), c(omposite), d(omain), e(num), p(seudo), r(ange), m(ultirange)
	base:      string, // a domain's underlying type
	length:    int, // a domain's over `varchar(n)` or `char(n)`: its n, as a column's `length`
	set_statement: int, // the statement that declared it, as a column's
	named_twice: bool, // declared where another type of its name was, in another schema or built in, which the catalog keeps by name alone
	not_null:  bool, // a domain declared NOT NULL
	// A domain's default: `'d'` for one, `'n'` for `default null`, which is none, and `0` for none written. A domain over another has that one's
	// as it was when this was made, unless it has one of its own.
	domain_default: u8,
	null_free: bool, // a domain over an array whose check rules out a NULL element: see elements.odin
	labels:    []string, // an enum's values
	fields:    []Column, // a composite type's fields
	calls:     [dynamic]string, // a domain's: the functions the schema declares that its checks call
	checks:    [dynamic]string, // a domain's, by name: what a value cast to it, or given to a variable or a column of it, can break
}

Func :: struct {
	name:      string,
	args:      []string,
	arg_names: []string,
	ret:       string,
	returns_set: bool,
	strict:    bool,
	kind:      u8, // f(unction), a(ggregate), w(indow), p(rocedure)
	variadic:  bool,
	defaults:  int,
	out_names: []string,
	out_types: []string,
	user:      bool, // declared by the schema, so its body isn't known
	// PostgreSQL: a function the schema declared, as it was declared, which what it can break is worked out from (see effects.odin): its
	// schema, its language, its body's text or `begin atomic`'s statements, and the `set search_path` it runs with. A trigger is bound to the
	// function, so a rename keeps the body with it, and `create or replace` changes the body it runs.
	declared:  ^Declared_Func,
	parts:     []Declared_Call, // an aggregate's: its state function, its final function and the rest, which a call of it runs
}

// A function code calls other than by a call that names it, as an operator's or a cast's: by its schema, if given, and its name.
Declared_Call :: struct {
	schema, name: string,
}

// `create cast (a as b) with function f(a)`: what it's from, and whether a value is cast with it where it's written to a column, as one
// `as assignment` or `as implicit` is, and not only where code writes the cast.
Declared_Cast :: struct {
	source:     string,
	function:   Declared_Call,
	assignment: bool,
}

Declared_Func :: struct {
	schema:      string,
	language:    string,
	body:        string,
	sql_body:    json.Value,
	parameters:  json.Value, // `create function`'s, to write a function the PL/pgSQL parser reads with the names it has
	returns:     json.Value,
	trigger:     bool, // `returns trigger`
	search_path: []string,
	effects:     ^Effects, // worked out when first wanted
}

Oper :: struct {
	name:   string,
	left:   string, // "" for a prefix operator
	right:  string,
	result: string,
	strict: bool,
}

Column :: struct {
	name:        string,
	type:        string,
	precision:   int, // a `numeric(p,s)`'s p and s, or 0 and 0 for a `numeric` that holds anything
	scale:       int,
	length:      int, // PostgreSQL: a `varchar(n)`'s or `char(n)`'s n, which it counts in characters, or 0 for no limit. SQLite holds to neither
	not_null:    bool,
	has_default: bool, // a default, an identity or a serial, so inserts may leave it out; PostgreSQL: or its domain's
	own_default: u8, // PostgreSQL: 'd', 'n' or 0 as for a domain. A partition can have its own default as well as an identity.
	written_default: string, // SQLite: the default as the schema writes it, as `CURRENT_TIMESTAMP`, or ""
	instant_text:    bool, // SQLite: a `column` line reads it as an `Instant`, which is kept as RFC 3339 text
	generated:   bool,
	generation:  u8, // PostgreSQL identity (a/d) or SQLite virtual (v); other generated expressions are stored
	// PostgreSQL: a generated column's expression, as the columns it reads and whether it's never NULL where they aren't, as an index's
	// expression is asked in names.odin.
	generated_reads:     []string,
	generated_null_free: bool,
	origin:      string, // a view's column: the table column it passes through
	hidden:      bool, // can be named, but `*` leaves it out, like FTS5's `rank`
	shape:       ^Json_Shape, // a view's column of JSON its query builds
	// SQLite: a `numeric` or `decimal` column it keeps as a float, as its type as written, which a query can't read or write as a `Decimal`.
	kept_as_float: string,
	elements_not_null: bool, // a view's array column whose query says none of its elements is NULL. A table's checks say it of its own.
	// PostgreSQL: where its type was last set, by `create table` or `alter column ... type`: the statement, counted across the schema's scripts,
	// the script, counted as `Catalog.scripts` counts them, and the place in it, or -1.
	set_statement, set_script, set_at: int,
}

// PostgreSQL: an exclusion constraint, which types no statement, but has its name and its index's, and like a key can't be what `on conflict`
// is on if it's `deferrable`.
Exclusion :: struct {
	name:       string,
	deferrable: bool,
}

Key :: struct {
	name:    string,
	columns: []string,
	primary: bool, // the table's primary key
	index_only: bool, // PostgreSQL: a unique index that isn't a constraint, made by `create unique index`
	// PostgreSQL: what else makes two keys written in one statement two indexes and not one, as `transformIndexConstraints` compares them.
	include: []string, // `include (...)`, whose columns are in the index's name too
	nulls_not_distinct: bool,
	deferrable: bool, // its violation can come at `commit`, and not from the statement
	deferred: bool, // `initially deferred`
	named: bool, // the schema gave it its name
	made:  Made,
	doubt: string, // why PostgreSQL's name for it can't be known when the program is built, or ""
	null_free: bool, // PostgreSQL: a unique index on expressions, each never NULL where none of the columns it reads is
	copy_of: string, // PostgreSQL: in a partition, the name of the partitioned table's key this is the partition's index for
}

// Where a schema made a constraint, for a program that names it: the script `apply_schema` was given, and the offset of the words that made
// it there, or -1.
Made :: struct {
	script: string,
	at:     int,
	order:  int, // how many constraints and indexes the schema had made before it, for which PostgreSQL checks first
}

Violation_Kind :: enum {
	Unique,
	Foreign_Key,
	Check,
	Not_Null,
}

Foreign_Key :: struct {
	name:     string,
	columns:  []string,
	target:   string, // key into Catalog.relations
	targets:  []string,
	// What deleting a row it refers to does, and updating that row's key: `a` no action, `r` restrict, `c` cascade, `n` set null, `d` set
	// default.
	on_delete, on_update: u8,
	// PostgreSQL: the columns `on delete set null (a)` or `set default (a)` sets, where it says which; otherwise all of them.
	set_columns: []string,
	// `match full`, where a key that's part NULL breaks it, rather than referring to nothing.
	match_full: bool,
	not_valid: bool, // added `not valid`, so rows already there needn't keep it
	deferrable, deferred: bool,
	named:    bool,
	made:     Made,
	doubt:    string,
}

Check :: struct {
	name:    string,
	columns: []string, // empty when it's not known which it reads
	calls:   []Check_Call,
	null_free: []string, // array columns it says have no NULL element, as `array_position(tags, NULL) is null` does
	unvalidated: bool, // added `not valid`, so the rows already there may not hold to it
	// PostgreSQL: every column its expression reads, which a drop of any of them takes it with, and what it's named after when it reads one.
	// `columns` is what a statement must write to break it.
	reads:   []string,
	named:   bool,
	made:    Made,
	doubt:   string,
	reads_only: bool, // `reads` is every column PostgreSQL has it read: it reads no whole row, nor anything that isn't a column
	no_inherit: bool, // PostgreSQL: `no inherit`, so the tables that inherit this one don't have it
}

// A function a check calls with a column, as `sloppy_currency_places(total_currency)`, which says what the check guards.
Check_Call :: struct {
	function, column: string,
}

Relation :: struct {
	schema:       string,
	name:         string,
	kind:         u8, // r(table), v(iew), m(aterialized view)
	columns:      [dynamic]Column,
	unique_keys:  [dynamic]Key, // one that isn't deferrable pins a row to one where each of its columns equals one value, as NULL equals nothing
	other_unique: [dynamic]Key, // partial and expression indexes: a write can break one, but it can't pin a row. No columns means unknown
	partial_keys: [dynamic]Key, // the partial ones on plain columns, by those columns alone, for what `on conflict (a, b) where ...` can name
	foreign_keys: [dynamic]Foreign_Key,
	checks:       [dynamic]Check,
	indexed:      [dynamic]string, // the first column of each index on every row, with or without `unique`, as an index can be used by it alone
	expression_indexed: [dynamic]string, // the columns read by the first expression of an index, as `((due_at at time zone 'Europe/Oslo')::date)`
	children:     [dynamic]^Relation, // the tables that inherit from it, and its partitions, which take an `alter column ... type` with it
	parents:      [dynamic]^Relation, // the tables it inherits, or the partitioned table it's a partition of
	// PostgreSQL: names it has in `pg_class` and among constraints besides its keys', which a drop of it frees: its sequences, its indexes that
	// aren't unique, with the columns they read, and its exclusion constraints, which are a constraint's name and an index's.
	sequences:    [dynamic]string,
	plain_indexes: [dynamic]Key,
	exclusions:   [dynamic]Exclusion,
	partitioned:  bool, // PostgreSQL: a partitioned table, or a partition, whose violations name a partition's constraint
	// PostgreSQL: how it was made, when that gave it constraints this doesn't follow, or "": `like` with what it copies, `inherited` for a
	// table another inherits, whose keys this no longer has, or `inherits` for the table that inherits, whose inherited checks it doesn't have.
	copied:       string,
	// PostgreSQL: the keys it had when another table first inherited it, which `unique_keys` no longer has, as they don't hold for the rows
	// of the table that inherits it. Still its constraints, for a program that names one.
	uninherited_keys: [dynamic]Key,
	// PostgreSQL: a partition's index for each key of the partitioned table it's in, by the name the partition gives it, with `copy_of` the
	// key's, as far as they're followed: those made with `partition of`, by `attach partition`, and added to the partitioned table later.
	partition_keys: [dynamic]Key,
	partition_by: bool, // PostgreSQL: it's partitioned itself, by `partition by`, which a partition that's detached still is
	// SQLite: its `before` row triggers, by name and by the events they're for, as `BEFORE_INSERT | BEFORE_UPDATE`. Such a trigger can skip
	// the row, with `raise(ignore)`, or change the row an update reads again for `returning`.
	before_triggers: [dynamic]Before_Trigger,
	// Its triggers, in the order they were made, and its rules: what runs when its rows are written, which can break what other tables hold to.
	triggers:     [dynamic]Trigger,
	rules:        [dynamic]Rule,
	// The functions the schema declares that run when its rows are written or read, by name: those its defaults, generated columns, checks,
	// indexes and policies call, and a view's query.
	calls:        [dynamic]string,
	replaces:     bool, // SQLite: a constraint of its own says `on conflict replace`, so a write can delete a row in the way
	// PostgreSQL: a view whose query reads one table or view and nothing else, which a write into it goes on to, as PostgreSQL updates a view
	// like that by itself: that one, and what each of its columns is there, or "" for one that's no column of it.
	writes_through: ^View_Base,
}

// What a view reads is bound to it, as PostgreSQL binds it: renaming that, moving it to another schema or making another of its old name
// doesn't change which it is, and renaming a column of it renames it here too.
View_Base :: struct {
	relation: ^Relation,
	columns:  []string,
}

// A trigger, on either engine. PostgreSQL's runs `function`; SQLite's is its statements, read when the schema is loaded.
Trigger :: struct {
	name:      string,
	timing:    Trigger_Timing,
	events:    u8, // TRIGGER_INSERT and the rest
	update_of: []string, // `update of a, b`: it runs only for an update whose `set` has one of them
	row:       bool, // `for each row`, not `for each statement`
	when_calls: []string, // the functions its `when` calls, which run whether or not it's true
	transitions: []string, // `referencing new table as fresh`: names that are rows, not tables
	function:  ^Func, // PostgreSQL, or nil where it isn't one the schema declares
	deferred:  bool, // a constraint trigger that's `initially deferred`: what it raises comes at `commit` inside a transaction
	effects:   ^Effects, // SQLite: what its statements do; nil when they can't be read
	unread:    string, // SQLite: why its text couldn't be read, or ""
}

Trigger_Timing :: enum u8 {
	After,
	Before,
	Instead,
}

// PostgreSQL's numbers for a trigger's events, which `CreateTrigStmt` has; SQLite's are given the same.
TRIGGER_INSERT :: 4
TRIGGER_DELETE :: 8
TRIGGER_UPDATE :: 16
TRIGGER_TRUNCATE :: 32

// `create rule name as on event to table [where ...] do [also | instead] (actions)`. Its actions are statements in their own right, which
// can name `new` and `old`.
Rule :: struct {
	name:    string,
	event:   u8, // TRIGGER_INSERT, TRIGGER_UPDATE or TRIGGER_DELETE
	instead: bool,
	actions: []json.Value,
	calls:   []string, // what its `where` calls
}

// A table's keys, those another table that inherits it doesn't share too: they hold for a row written to the table itself, though they can't
// pin down a row read from it, which can be one of the other's.
own_keys :: proc(r: ^Relation) -> []Key {
	if len(r.uninherited_keys) == 0 do return r.unique_keys[:]
	all := make([dynamic]Key, context.temp_allocator)
	append(&all, ..r.uninherited_keys[:])
	append(&all, ..r.unique_keys[:])
	return all[:]
}

// The tables `r` inherits or is a partition of, and theirs, each once: their checks hold for its rows, and if it's a partition, their keys
// and foreign keys do too, as PostgreSQL makes each of those for every partition.
ancestors :: proc(cat: ^Catalog, r: ^Relation) -> []^Relation {
	if len(r.parents) == 0 do return nil
	found := make([dynamic]^Relation, context.temp_allocator)
	for i := -1; i < len(found); i += 1 {
		child := i < 0 ? r : found[i]
		for parent in child.parents do if parent != r && !slice_has(found[:], parent) do append(&found, parent)
	}
	return found[:]
}

// The tables that inherit `r` or are its partitions, and theirs, each once: a row written through a partitioned table is in one of its
// partitions, and an `update` or a `delete` of a table without `only` reaches the rows of every table that inherits it.
descendants :: proc(r: ^Relation) -> []^Relation {
	if len(r.children) == 0 do return nil
	found := make([dynamic]^Relation, context.temp_allocator)
	for i := -1; i < len(found); i += 1 {
		parent := i < 0 ? r : found[i]
		for child in parent.children do if child != r && !slice_has(found[:], child) do append(&found, child)
	}
	return found[:]
}

@(private = "file")
slice_has :: proc(list: []^Relation, r: ^Relation) -> bool {
	for each in list do if each == r do return true
	return false
}

Before_Trigger :: struct {
	name:   string,
	events: u8,
	writes: bool, // it can change what's written: every one on PostgreSQL, and on SQLite one that writes rows
}

// PostgreSQL's numbers for a trigger's events, which `CreateTrigStmt` has.
BEFORE_INSERT :: 4
BEFORE_DELETE :: 8
BEFORE_UPDATE :: 16

// Whether an index, or a key, starts with this column, so a query that asks for one value of it can be answered without reading every row.
index_starts_with :: proc(r: ^Relation, column: string) -> bool {
	for key in r.unique_keys do if len(key.columns) > 0 && key.columns[0] == column do return true
	for name in r.indexed do if name == column do return true
	return false
}

Cast_Key :: struct {
	from, to: string,
}

// Only requested by `facts sql`. Ordinary analysis needs just the lookup names.
Declared_Type :: struct {
	written, canonical: string,
}

Declarations :: struct {
	ledger_package: string, // empty for the program's own migrations
	checksums: [dynamic]string, // in migration number order
	libraries: [dynamic][2]string, // package and checksum; each has its own ledger
	postgres_types: map[[2]int]Declared_Type, // by the script and location that last set the column's type
	sqlite_tables: map[string]string, // by lookup name; excludes internal and shadow tables
	sqlite_columns: map[[2]string][2]string, // by table and column: original name and type
}

Catalog :: struct {
	declarations: ^Declarations,
	dialect:   Dialect,
	types:     map[string]^Type_Info,
	funcs:     map[string][dynamic]^Func,
	opers:     map[string][dynamic]^Oper,
	casts:     map[Cast_Key]u8,
	relations: map[string]^Relation, // by "schema.name"
	made:      int, // how many constraints and indexes the schema has made: see `Made`
	unquoted_non_ascii: bool, // a name in the schema that isn't all ASCII isn't in quotes: see `has_unquoted_non_ascii`
	schemas:   map[string]bool, // what `create schema` has made, beside the ones that are always there
	// SQLite views whose query would get a `Decimal` wrong, as SQLite runs a view as it's written and a query is changed first: see `Edit`.
	decimal_views: [dynamic]string,
	statements, scripts: int, // how many have been applied
	// The last statement whose effect isn't followed and that could change a column's type, as `do $$ ... $$`, `call`, `select f()`, `rollback`
	// or any statement that runs a function the schema declared can, or 0.
	// What a column was before it isn't known after it.
	unfollowed: int,
	declared_funcs: bool, // whether `create function` or `create procedure` has declared one
	// Whether something declared runs on its own when rows change: a trigger, a rule, or a default, a check or a view that calls a function the
	// schema declared, so any statement that writes rows can run what isn't followed. And an event trigger, which any statement can run.
	runs_on_write, runs_on_any: bool,
	// Worked out from the rest when first wanted, and forgotten when anything changes (`forget_derived`): the foreign keys that refer to each
	// table, by its key into `relations`, in the order a walk of `relations` meets them; and what a `delete` or an `update` of a table can
	// break through the foreign keys that refer to it and what their cascades change, which takes a walk of every table a cascade reaches.
	incoming:      map[string][dynamic]Incoming_Key,
	incoming_made: bool,
	before_triggers: bool, // whether any table has had a `before` row trigger, so a program without one doesn't look
	// Whether any table has a trigger or a rule, or calls a function the schema declares in a default, a check, an index or a policy, or its
	// domain does: what effects.odin reads. A statement on a schema without any looks no further.
	runs_code: bool,
	// Every function the schema declares, trigger functions too, which `funcs` leaves out, as a query can't call one.
	declared:  [dynamic]^Func,
	effects_made: bool, // whether what any of them does has been worked out since `forget_effects`
	// PostgreSQL: the functions the schema's own operators run, by the operator's name, and its casts with a function, by the type they're to,
	// which code that uses one runs as it would a function it names.
	operators: map[string][dynamic]Declared_Call,
	cast_functions: map[string][dynamic]Declared_Cast,
	// What a write, a call of a function and a cascade through foreign keys can break, by what each is (see runs.odin), worked out when first
	// wanted and forgotten with the rest; in an arena of their own, with the violations they hold, each once, and how many each holds all told.
	summary:            map[string]^Summary_Node,
	summary_arena:      ^mem.Dynamic_Arena,
	summary_violations: [dynamic]Violation,
	summary_ids:        map[Violation]u32,
	summary_held:       int,
	// And how many steps settling its groups has taken all told (see `settle`), and the bounds past which a node worked out after can break
	// anything: the constants in runs.odin, unless a test sets them smaller.
	summary_work:       int,
	summary_bound:      Summary_Bound,
	// PostgreSQL: the names in each schema that a name it chooses mustn't take, by "schema.name", as it numbers one that would: what's in
	// `pg_class` (tables, views, indexes, sequences, composite types) and every constraint's name, each counted, as a drop frees one. See names.odin.
	relation_names:   map[string]int,
	constraint_names: map[string]int,
	script:           string, // the script `apply_schema` is reading, for `Made`
}

rel_key :: proc(schema, name: string) -> string {
	return strings.concatenate({schema == "" ? "public" : schema, ".", name})
}

@(private = "file")
split_list :: proc(s: string) -> []string {
	if s == "" do return nil
	return strings.split(s, ",")
}

// Parses the built-in catalog. It takes about a millisecond, and only programs that use SQL pay for it.
load_builtin :: proc(dialect: Dialect = .Postgres) -> ^Catalog {
	cat := new(Catalog)
	cat.dialect = dialect
	cat.summary_bound = {nodes = SUMMARY_NODES, held = SUMMARY_HELD, work = SUMMARY_WORK}
	text := dialect == .SQLite ? SQLITE_CATALOG : BUILTIN_CATALOG
	for line in strings.split_lines_iterator(&text) {
		f := strings.split(line, "\t", context.temp_allocator)
		switch f[0] {
		case "T":
			t := new(Type_Info)
			t.name, t.category, t.preferred, t.kind = f[1], f[2][0], f[3] == "1", f[5][0]
			if f[4] != "-" do t.element = f[4]
			if f[6] != "-" do t.base = f[6]
			cat.types[t.name] = t
		case "F":
			fn := new(Func)
			fn.name, fn.args, fn.ret = f[1], split_list(f[2]), f[3]
			fn.returns_set, fn.strict, fn.kind, fn.variadic = f[4] == "1", f[5] == "1", f[6][0], f[7] == "1"
			fn.out_names, fn.out_types = split_list(f[8]), split_list(f[9])
			fn.defaults, _ = strconv.parse_int(f[10])
			fn.arg_names = split_list(f[11])
			append_func(cat, fn)
		case "O":
			o := new(Oper)
			o.name, o.right, o.result, o.strict = f[1], f[3], f[4], f[5] == "1"
			if f[2] != "-" do o.left = f[2]
			append_oper(cat, o)
		case "C":
			cat.casts[Cast_Key{f[1], f[2]}] = f[3][0]
		case "R":
			r := new(Relation)
			r.schema, r.name, r.kind = f[1], f[2], f[3][0]
			cat.relations[rel_key(f[1], f[2])] = r
		case "A":
			if r := cat.relations[rel_key(f[1], f[2])]; r != nil {
				append(&r.columns, Column{name = f[3], type = f[4], not_null = f[5] == "1"})
			}
		}
	}
	return cat
}

append_func :: proc(cat: ^Catalog, fn: ^Func) {
	list := cat.funcs[fn.name]
	append(&list, fn)
	cat.funcs[fn.name] = list
}

@(private = "file")
append_oper :: proc(cat: ^Catalog, o: ^Oper) {
	list := cat.opers[o.name]
	append(&list, o)
	cat.opers[o.name] = list
}

// An unqualified name means pg_catalog first and then public, as PostgreSQL's default search path does.
find_relation :: proc(cat: ^Catalog, schema, name: string) -> ^Relation {
	if cat.dialect == .SQLite && schema == "main" do return cat.relations[rel_key("public", name)]
	if schema != "" do return cat.relations[rel_key(schema, name)]
	if r := cat.relations[rel_key("pg_catalog", name)]; r != nil do return r
	return cat.relations[rel_key("public", name)]
}

// A PostgreSQL type whose two values are the same only where they're the same value written out, so an expression of it is the same for
// rows a key takes as the same: `text` and `varchar` with a deterministic collation, and the integers. Not `numeric`, where `1.0` is
// `1.00`, nor `citext`, nor a range, nor a domain.
exact_type :: proc(type: string) -> bool {
	switch type {
	case "text", "varchar", "int2", "int4", "int8": return true
	}
	return false
}

find_column :: proc(r: ^Relation, name: string) -> ^Column {
	for &column in r.columns {
		if column.name == name do return &column
	}
	return nil
}

// How many characters a PostgreSQL column holds, as `varchar(n)` and `char(n)` say, through a domain over one: or 0 for no limit.
char_limit :: proc(cat: ^Catalog, column: ^Column) -> int {
	if !type_followed(cat, column) do return 0
	if column.length > 0 do return column.length
	current := column.type
	for _ in 0 ..< 16 {
		t := cat.types[current]
		if t == nil || t.kind != 'd' do return 0
		if t.length > 0 do return t.length
		current = t.base
	}
	return 0
}

// Whether a column's type is known to be what the catalog has: not set before a statement whose effect isn't followed, as a `do` block that
// widens it, nor a domain the catalog can't tell from another of its name, nor one declared before such a statement.
type_followed :: proc(cat: ^Catalog, column: ^Column) -> bool {
	if column.set_statement < cat.unfollowed do return false
	current := column.type
	for _ in 0 ..< 16 {
		t := cat.types[current]
		if t == nil do return true
		if t.named_twice || t.kind == 'd' && t.set_statement < cat.unfollowed do return false
		if t.kind != 'd' do return true
		current = t.base
	}
	return false
}

// Follows domains down to the type they're built on.
base_of :: proc(cat: ^Catalog, name: string) -> string {
	current := name
	for _ in 0 ..< 16 {
		t := cat.types[current]
		if t == nil || t.kind != 'd' || t.base == "" do return current
		current = t.base
	}
	return current
}

array_of :: proc(element: string) -> string {
	return strings.concatenate({"_", element})
}

element_of :: proc(cat: ^Catalog, array: string) -> (string, bool) {
	base := base_of(cat, array)
	if t := cat.types[base]; t != nil && t.element != "" do return t.element, true
	if strings.has_prefix(base, "_") do return base[1:], true
	return "", false
}

is_array :: proc(cat: ^Catalog, name: string) -> bool {
	_, ok := element_of(cat, name)
	return ok
}

category_of :: proc(cat: ^Catalog, name: string) -> u8 {
	if t := cat.types[base_of(cat, name)]; t != nil do return t.category
	return 'U'
}

is_preferred :: proc(cat: ^Catalog, name: string) -> bool {
	if t := cat.types[base_of(cat, name)]; t != nil do return t.preferred
	return false
}

// Ranges' subtypes aren't in the dump, and there are only six.
range_subtype :: proc(range: string) -> (string, bool) {
	switch range {
	case "int4range", "int4multirange": return "int4", true
	case "int8range", "int8multirange": return "int8", true
	case "numrange", "nummultirange": return "numeric", true
	case "tsrange", "tsmultirange": return "timestamp", true
	case "tstzrange", "tstzmultirange": return "timestamptz", true
	case "daterange", "datemultirange": return "date", true
	}
	return "", false
}

multirange_of :: proc(range: string) -> (string, bool) {
	switch range {
	case "int4range": return "int4multirange", true
	case "int8range": return "int8multirange", true
	case "numrange": return "nummultirange", true
	case "tsrange": return "tsmultirange", true
	case "tstzrange": return "tstzmultirange", true
	case "daterange": return "datemultirange", true
	}
	return "", false
}

Incoming_Key :: struct {
	from:  ^Relation,
	index: int, // into `from.foreign_keys`
	order: int,
}

// What's worked out from the catalog, to be worked out again after it changes. What a function's code does is too: which function `x.f` calls
// and whether a function shadows a built-in one depend on the rest of the schema, as do its operators, casts and domains.
forget_derived :: proc(cat: ^Catalog) {
	forget_effects(cat)
	if !cat.incoming_made && len(cat.summary) == 0 do return
	for _, list in cat.incoming do delete(list)
	clear(&cat.incoming)
	cat.incoming_made = false
	clear(&cat.summary)
	if cat.summary_arena != nil do mem.dynamic_arena_free_all(cat.summary_arena)
	// Their memory was the arena's.
	cat.summary_violations, cat.summary_ids, cat.summary_held, cat.summary_work = nil, nil, 0, 0
}

// What each function's code does, worked out again when next wanted.
forget_effects :: proc(cat: ^Catalog) {
	if !cat.effects_made do return
	for fn in cat.declared do if fn.declared != nil do fn.declared.effects = nil
	cat.effects_made = false
}

// The foreign keys that refer to the table with this key into `relations`.
incoming_keys :: proc(cat: ^Catalog, target: string) -> []Incoming_Key {
	if !cat.incoming_made {
		// In the order of the tables' names, which a walk of `relations` isn't in from one run to the next: what a statement can break is
		// listed in this order, and its type's union is written in it.
		all := make([dynamic]Incoming_Key, context.temp_allocator)
		for _, other in cat.relations do for _, i in other.foreign_keys do append(&all, Incoming_Key{other, i, 0})
		slice.sort_by(all[:], proc(x, y: Incoming_Key) -> bool {
			if x.from.schema != y.from.schema do return x.from.schema < y.from.schema
			if x.from.name != y.from.name do return x.from.name < y.from.name
			return x.index < y.index
		})
		for &key, order in all {
			key.order = order
			target := key.from.foreign_keys[key.index].target
			if target not_in cat.incoming do cat.incoming[target] = make([dynamic]Incoming_Key)
			append(&cat.incoming[target], key)
		}
		cat.incoming_made = true
	}
	return cat.incoming[target][:]
}
