/*
Reads a project's schema: plain DDL, as in a schema dump or a directory of migrations applied in order. Nothing
but the catalog changes. A statement this doesn't understand and that can't affect types is skipped.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

// Applies a script of DDL statements to the catalog.
// Whether a script has a name that isn't all ASCII outside quotes: PostgreSQL folds such a name to lower case by the database's encoding,
// which in UTF-8 leaves all but ASCII as it is, and in an encoding of one byte a character doesn't.
has_unquoted_non_ascii :: proc(text: string) -> bool {
	for i := 0; i < len(text); {
		switch {
		case text[i] == '\'' || text[i] == '"':
			quote := text[i]
			i += 1
			for i < len(text) {
				if text[i] == quote {
					if i + 1 < len(text) && text[i + 1] == quote {
						i += 2
						continue
					}
					break
				}
				i += 1
			}
			i += 1
		case strings.has_prefix(text[i:], "--"):
			for i < len(text) && text[i] != '\n' do i += 1
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + 2 + end + 2
		case text[i] == '$':
			// `$$ ... $$` or `$tag$ ... $tag$`, a function's body.
			close := strings.index_byte(text[i + 1:], '$')
			if close < 0 {
				i += 1
				continue
			}
			tag := text[i:i + 1 + close + 1]
			valid := true
			for ch in transmute([]u8)tag[1:len(tag) - 1] do valid = valid && (ch == '_' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch >= 0x80)
			if !valid {
				i += 1
				continue
			}
			end := strings.index(text[i + len(tag):], tag)
			i = end < 0 ? len(text) : i + len(tag) + end + len(tag)
		case text[i] >= 0x80:
			return true
		case:
			i += 1
		}
	}
	return false
}

apply_schema :: proc(cat: ^Catalog, text: string) -> []Error {
	stmts, parse_err := parse(text)
	if err, failed := parse_err.?; failed {
		return slice.clone([]Error{err})
	}
	errors := make([dynamic]Error)
	cat.scripts += 1
	cat.script = text
	cat.unquoted_non_ascii = cat.unquoted_non_ascii || has_unquoted_non_ascii(text)
	for stmt in stmts {
		kind, body := node(stmt)
		cat.statements += 1
		forget_derived(cat)
		switch kind {
		case "CreateStmt": create_table(cat, body, &errors)
		case "AlterTableStmt": alter_table(cat, body, &errors)
		case "IndexStmt": create_index(cat, body, &errors)
		case "CreateEnumStmt": create_enum(cat, body)
		case "AlterEnumStmt": alter_enum(cat, body)
		case "CreateDomainStmt": create_domain(cat, body)
		case "AlterDomainStmt": alter_domain(cat, body)
		case "CompositeTypeStmt": create_composite(cat, body)
		case "ViewStmt": create_view(cat, body, &errors, text)
		case "CreateTableAsStmt": create_table_as(cat, body, &errors, text)
		case "CreateFunctionStmt": create_function(cat, body)
		case "DefineStmt":
			create_aggregate(cat, body)
			create_operator(cat, body)
		case "CreateCastStmt": create_cast(cat, body)
		case "RenameStmt": rename(cat, body, &errors)
		case "DropStmt": drop(cat, body)
		case "CreateTrigStmt": create_trigger(cat, body)
		case "RuleStmt": create_rule(cat, body)
		case "AlterFunctionStmt": alter_function(cat, body)
		case "CreateRangeStmt":
			declare_type(cat, last_of(field(body, "typeName")), 'R', 'r')
		case "AlterObjectSchemaStmt": move_to_schema(cat, body)
		case "CreateSeqStmt": create_sequence(cat, body)
		case "CreateSchemaStmt":
			// `create schema authorization someone` is named after a role, which isn't known here, so after one any name is taken.
			name := text_of(body, "schemaname")
			cat.schemas[name == "" ? ANY_SCHEMA : name] = true
		case "VariableSetStmt": set_variable(body, text, &errors)
		case "DoStmt", "CallStmt", "SelectStmt", "ExecuteStmt":
			// What these run isn't followed, and it could be `alter table ... type`.
			cat.unfollowed = cat.statements
		case "TransactionStmt":
			// What a `rollback` undoes isn't followed: the catalog has kept it.
			if strings.has_prefix(text_of(body, "kind"), "TRANS_STMT_ROLLBACK") do cat.unfollowed = cat.statements
		}
		// Nor is a function the schema declared, which any statement can run: an `insert ... select f()`, a `default f()` that
		// `add column` fills rows with, an index on `f(x)`. Declaring a function, a trigger, a view or a rule runs nothing, but what it declares
		// runs when rows are written: a trigger, a rule, or a default, a check or a view that calls one. After one, any statement that writes
		// rows can run what isn't followed, as `insert into log default values` does, and after an event trigger any statement can.
		calls := cat.declared_funcs && kind != "CreateFunctionStmt" && runs_declared(cat, body, 0)
		switch kind {
		case "CreateTrigStmt", "RuleStmt": cat.runs_on_write = true
		case "CreateEventTrigStmt": cat.runs_on_any = true
		case "CreateFunctionStmt", "ViewStmt", "CreateStmt", "CreateDomainStmt":
			if calls do cat.runs_on_write = true
		case "InsertStmt", "UpdateStmt", "DeleteStmt", "MergeStmt", "CopyStmt", "TruncateStmt", "CreateTableAsStmt", "RefreshMatViewStmt":
			if calls || cat.runs_on_write do cat.unfollowed = cat.statements
		case:
			if calls do cat.unfollowed = cat.statements
		}
		if calls && (kind == "AlterTableStmt" || kind == "AlterDomainStmt") do cat.runs_on_write = true
		// What's worked out while a statement is applied, as a view's query is analyzed, is against the schema before it: worked out again
		// after it, as before each (see `forget_derived`).
		forget_derived(cat)
		// And what it calls through an operator or a cast of the schema's, which that doesn't look for.
		if calls || cat.declared_funcs && (len(cat.operators) > 0 || len(cat.cast_functions) > 0) do note_declared_calls(cat, kind, body)
		if cat.runs_on_any do cat.unfollowed = cat.statements
		if kind == "RenameStmt" && text_of(body, "renameType") == "OBJECT_SCHEMA" do cat.schemas[text_of(body, "newname")] = true
		// COMMENT, GRANT, triggers, policies: they don't change a query's types.
	}
	return errors[:]
}

@(private = "file")
ANY_SCHEMA :: "*"

// Whether a statement's tree calls a function the schema declared. Too deep a tree is taken to.
@(private = "file")
runs_declared :: proc(cat: ^Catalog, v: json.Value, depth: int) -> bool {
	if depth > 400 do return true
	#partial switch x in v {
	case json.Object:
		for key, item in x {
			called := make([dynamic]Declared_Call, context.temp_allocator)
			node_calls(cat, key, item, &called)
			for each in called {
				declared := cat.funcs[each.name] // ranging over the lookup itself crashes when the key is missing
				for fn in declared do if fn.user do return true
			}
			if runs_declared(cat, item, depth + 1) do return true
		}
	case json.Array:
		for item in x do if runs_declared(cat, item, depth + 1) do return true
	}
	return false
}

// Whether a table can be made in a schema: one that's always there, or that a `create schema` before it made. PostgreSQL would
// refuse it when the migration runs, which is later than this and on someone's database. SQLite's are files it has attached, which
// a schema doesn't say.
@(private = "file")
schema_is_there :: proc(cat: ^Catalog, range: json.Value, errors: ^[dynamic]Error) {
	schema := text_of(range, "schemaname")
	if cat.dialect == .SQLite || schema == "" || cat.schemas[schema] || cat.schemas[ANY_SCHEMA] do return
	switch schema {
	case "public", "pg_temp", "pg_catalog", "information_schema": return
	}
	append(errors, Error{int(int_of(range, "location", -1)), fmt.aprintf("there's no schema named `%s`", schema), fmt.aprintf("Write `create schema %s;` before this.", schema)})
	cat.schemas[schema] = true // said once
}

// `set search_path` changes where a name with no schema is looked for and made, for the session that runs it. Nothing here follows
// it, so a table made after one would be taken for `public`'s while the database puts it somewhere else, and that's refused. One
// that leaves `public` first, or leaves nothing, as a dump does, changes nothing a name written out in full doesn't already say.
@(private = "file")
set_variable :: proc(body: json.Value, text: string, errors: ^[dynamic]Error) {
	if strings.to_lower(text_of(body, "name"), context.temp_allocator) != "search_path" do return
	first := ""
	for arg in as_list(field(body, "args")) {
		_, value := node(arg)
		said := text_of(field(value, "sval"), "sval")
		if said == "$user" do continue
		first = said
		break
	}
	if first == "" || first == "public" do return
	offset := int(int_of(body, "location", -1))
	if offset < 0 do offset = strings.index(strings.to_lower(text, context.temp_allocator), "search_path")
	append(errors, Error{offset, fmt.aprintf("a schema's `set search_path` isn't followed, so what's made after it would be taken for `public`'s and not `%s`'s", first), fmt.aprintf("Leave it out, and write the schema on each name, as `%s.invoices`.", first)})
}

@(private = "file")
last_of :: proc(names: json.Value) -> string {
	_, name := last_name(names)
	return name
}

@(private = "file")
type_set :: proc(cat: ^Catalog, column: ^Column, at: int, definition: json.Value) {
	column.set_statement, column.set_script, column.set_at = cat.statements, cat.scripts, at
	if cat.declarations != nil && cat.dialect == .Postgres {
		typ := field(definition, "typeName")
		start := int(int_of(typ, "location", -1))
		// ALTER can give several columns the same fallback location. Don't
		// attribute another column's spelling to one of them.
		key := [2]int{cat.scripts, at}
		if old, seen := cat.declarations.postgres_types[key]; start >= 0 && at >= 0 {
			value := Declared_Type{written_type(cat.script, start), canonical_type(cat, column, typ)}
			cat.declarations.postgres_types[key] = seen && old != value ? Declared_Type{} : value
		}
	}
}

// The spelling format_type gives built-in PostgreSQL types. A type the server
// might qualify, or a modifier we can't reproduce, has no comparable spelling.
@(private = "file")
canonical_type :: proc(cat: ^Catalog, column: ^Column, typ: json.Value) -> string {
	schema, _ := last_name(field(typ, "names"))
	if schema != "" && schema != "pg_catalog" do return ""
	base := column.type
	suffix := ""
	if has(typ, "arrayBounds") {
		base = strings.trim_prefix(base, "_")
		suffix = "[]"
	}
	if t := cat.types[base]; t == nil || t.named_twice || t.set_statement != 0 do return ""
	mods := as_list(field(typ, "typmods"))
	name := base
	switch base {
	case "int2": name = "smallint"
	case "int4": name = "integer"
	case "int8": name = "bigint"
	case "float4": name = "real"
	case "float8": name = "double precision"
	case "bool": name = "boolean"
	case "char": name = `"char"`
	case "bit", "varbit":
		if base == "varbit" do name = "bit varying"
		if len(mods) > 0 {
			_, value := node(mods[0])
			length := int_of(field(value, "ival"), "ival", 0)
			if len(mods) != 1 || length < 1 do return ""
			name = fmt.aprintf("%s(%d)", name, length)
		} else if base == "bit" {
			// Without a modifier the SQL keyword bit would imply bit(1).
			name = `"bit"`
		}
	case "varchar", "bpchar":
		name = base == "varchar" ? "character varying" : "character"
		length := char_length(typ, base)
		if length > 0 do name = fmt.aprintf("%s(%d)", name, length)
		else if len(mods) > 0 do return ""
		// Bare bpchar is unlimited; writing character would imply character(1).
		else if base == "bpchar" do name = "bpchar"
	case "numeric":
		if column.precision > 0 do name = fmt.aprintf("numeric(%d,%d)", column.precision, column.scale)
		else if len(mods) > 0 do return ""
	case "time", "timetz", "timestamp", "timestamptz":
		name = strings.trim_suffix(base, "tz")
		if len(mods) > 0 {
			_, value := node(mods[0])
			if len(mods) != 1 || !has(value, "ival") do return ""
			precision := int_of(field(value, "ival"), "ival", 0)
			name = fmt.aprintf("%s(%d)", name, min(precision, 6))
		}
		name = strings.concatenate({name, strings.has_suffix(base, "tz") ? " with time zone" : " without time zone"})
	case "text", "bytea", "uuid", "json", "jsonb", "date", "inet", "cidr", "macaddr", "money", "xml", "oid", "interval", "name", "tsvector":
		if len(mods) > 0 do return ""
	case:
		return ""
	}
	return strings.concatenate({name, suffix})
}

@(private = "file")
declare_type :: proc(cat: ^Catalog, name: string, category, kind: u8) -> ^Type_Info {
	t := new(Type_Info)
	t.name, t.category, t.kind = name, category, kind
	t.named_twice = name in cat.types
	t.set_statement = cat.statements
	cat.types[name] = t
	array := new(Type_Info)
	array.name, array.category, array.kind, array.element = array_of(name), 'A', 'b', name
	cat.types[array.name] = array
	return t
}

@(private = "file")
create_table :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error) {
	range := field(body, "relation")
	schema_is_there(cat, range, errors)
	schema := text_of(range, "schemaname")
	if schema == "" do schema = "public"
	name := text_of(range, "relname")
	// PostgreSQL passes over `create table if not exists` for a table that's there, whatever columns it says.
	if flag_of(body, "if_not_exists") && rel_key(schema, name) in cat.relations do return

	r := new(Relation)
	r.schema, r.name, r.kind = schema, name, 'r'
	cat.relations[rel_key(schema, name)] = r
	note_name(&cat.relation_names, schema, name)
	// A partitioned table's constraints are its partitions', and a partition's are made from its parent's, with names of their own.
	r.partitioned = has(body, "partspec") || has(body, "partbound")
	r.partition_by = has(body, "partspec")
	partition_of: ^Relation

	// A parent's unique keys don't span its children, so they can't pin a row down any more.
	for parent in as_list(field(body, "inhRelations")) {
		_, range_body := node(parent)
		if inherited := find_relation(cat, text_of(range_body, "schemaname"), text_of(range_body, "relname")); inherited != nil {
			for column in inherited.columns {
				copy := column
				// INHERITS keeps NOT NULL and ordinary defaults, but not identity.
				// Partitions share the parent's identity from PostgreSQL 17 on.
				if !has(body, "partbound") && copy.generation != 0 do set_identity(cat, &copy, 0)
				append(&r.columns, copy)
			}
			// A parent's key holds for its own rows only, so a query isn't typed by it; it's still a key of the table, and a constraint to name.
			append(&inherited.uninherited_keys, ..inherited.unique_keys[:])
			clear(&inherited.unique_keys)
			append(&inherited.children, r)
			append(&r.parents, inherited)
			inherited.copied = "inherited"
			if inherited.partitioned do r.partitioned = true
			if inherited.partitioned && has(body, "partbound") do partition_of = inherited
			if !r.partitioned do r.copied = "inherits"
		}
	}

	pending := make([dynamic]Pending_Constraint, context.temp_allocator)
	for item in as_list(field(body, "tableElts")) {
		kind, element := node(item)
		switch kind {
		case "ColumnDef":
			add_column_def(cat, r, element, &pending)
		case "Constraint":
			append(&pending, Pending_Constraint{element, "", {}})
		case "TableLikeClause":
			// `including constraints` or `including indexes`, or `all`, copies keys and checks with names PostgreSQL chooses as it makes them.
			LIKE_CONSTRAINTS :: 1 << 2
			LIKE_INDEXES :: 1 << 6
			if int_of(element, "options") & (LIKE_CONSTRAINTS | LIKE_INDEXES) != 0 do r.copied = "like"
			_, source_range := node(field(element, "relation"))
			if source_range == nil do source_range = field(element, "relation")
			if source := find_relation(cat, text_of(source_range, "schemaname"), text_of(source_range, "relname")); source != nil {
				for column in source.columns {
					copy := column
					// LIKE keeps NOT NULL only, unless told to take defaults and so on, and a domain's default comes with its type.
					copy.has_default, copy.own_default = domain_default(cat, copy.type), 0
					copy.generated = false
					copy.generation = 0
					copy.generated_reads = nil
					append(&r.columns, copy)
				}
			}
		}
	}
	add_constraints(cat, r, pending[:])
	if partition_of != nil do copy_keys_to_partition(cat, partition_of, r, partition_keys_of(partition_of), .None)

	t := declare_type(cat, name, 'C', 'c')
	t.fields = r.columns[:]
}

// A constraint of a `create table` or an `alter table`, and the column it's written on, or "" for the table's own.
@(private = "file")
Pending_Constraint :: struct {
	constraint: json.Value,
	column:     string,
	after:      Deferral,
}

// What a column's constraint says after it, as words of their own: `unique deferrable initially deferred`.
@(private = "file")
Deferral :: bit_set[enum {
	Deferrable,
	Deferred,
}]

// The order PostgreSQL makes them in, and so names them in: checks with the table, then the primary key, then unique keys and exclusion
// constraints as written, then foreign keys, so a foreign key to the table's own key finds it wherever it's written. Two keys that make the
// same index are one.
@(private = "file")
add_constraints :: proc(cat: ^Catalog, r: ^Relation, pending: []Pending_Constraint) {
	first_key := len(r.unique_keys)
	phase :: proc(contype: string) -> int {
		switch contype {
		case "CONSTR_PRIMARY": return 1
		case "CONSTR_UNIQUE", "CONSTR_EXCLUSION": return 2
		case "CONSTR_FOREIGN": return 3
		}
		return 0
	}
	for step in 0 ..= 3 {
		for p in pending {
			if phase(text_of(p.constraint, "contype")) != step do continue
			if (step == 1 || step == 2) && merge_same_key(cat, r, p, first_key) do continue
			add_constraint(cat, r, p.constraint, p.column, p.after)
		}
	}
}

// A key written in the same statement as one before it that makes the same index is that one, and takes its name if it has none of its own,
// as `transformIndexConstraints` does: the same columns in the same order, the same `include`, `nulls not distinct` and deferral.
@(private = "file")
merge_same_key :: proc(cat: ^Catalog, r: ^Relation, p: Pending_Constraint, first_key: int) -> bool {
	contype := text_of(p.constraint, "contype")
	if contype == "CONSTR_EXCLUSION" || text_of(p.constraint, "indexname") != "" do return false
	columns := key_columns_of(p.constraint, p.column)
	include := names_of(field(p.constraint, "including"))
	nulls := flag_of(p.constraint, "nulls_not_distinct")
	deferrable := .Deferrable in p.after || flag_of(p.constraint, "deferrable")
	deferred := .Deferred in p.after || flag_of(p.constraint, "initdeferred")
	for &key in r.unique_keys[first_key:] {
		if !slice.equal(key.columns, columns) || !slice.equal(key.include, include) || key.nulls_not_distinct != nulls || key.deferrable != deferrable || key.deferred != deferred do continue
		// A primary key is made before the rest, so it's never the later one.
		if contype == "CONSTR_PRIMARY" do return false
		given := text_of(p.constraint, "conname")
		if !key.named && given != "" {
			forget_key(cat, r, key)
			key.name, key.named, key.doubt = given, true, ""
			note_name(&cat.relation_names, r.schema, key.name)
			note_name(&cat.constraint_names, r.schema, key.name)
		}
		return true
	}
	return false
}

// A key's columns: those it lists, or the one it's written on.
@(private = "file")
key_columns_of :: proc(constraint: json.Value, column: string) -> []string {
	columns := names_of(field(constraint, "keys"))
	if len(columns) == 0 && column != "" do return slice.clone([]string{column})
	return columns
}

@(private = "file")
add_column_def :: proc(cat: ^Catalog, r: ^Relation, element: json.Value, pending: ^[dynamic]Pending_Constraint) {
	type, serial := type_name(field(element, "typeName"))
	column := Column{name = text_of(element, "colname"), type = type}
	column.precision, column.scale = numeric_mods(field(element, "typeName"), type)
	column.length = char_length(field(element, "typeName"), type)
	type_set(cat, &column, int(int_of(element, "location", -1)), element)
	if serial {
		column.not_null = true
		column.own_default = 'd'
		column.has_default = true
	}
	if t := cat.types[type]; t != nil && t.not_null do column.not_null = true
	column.has_default = column.has_default || domain_default(cat, type)
	if flag_of(element, "is_not_null") do column.not_null = true
	append(&r.columns, column)
	sequence := serial
	for item in as_list(field(element, "constraints")) {
		_, constraint := node(item)
		switch text_of(constraint, "contype") {
		case "CONSTR_IDENTITY":
			sequence = true
		// Said of the constraint before it, as words of their own.
		case "CONSTR_ATTR_DEFERRABLE":
			if len(pending) > 0 do pending[len(pending) - 1].after += {.Deferrable}
			continue
		case "CONSTR_ATTR_DEFERRED":
			if len(pending) > 0 do pending[len(pending) - 1].after += {.Deferred}
			continue
		case "CONSTR_ATTR_NOT_DEFERRABLE", "CONSTR_ATTR_IMMEDIATE":
			continue
		}
		append(pending, Pending_Constraint{constraint, column.name, {}})
	}
	// A serial or identity column's sequence is `table_column_seq`, in `pg_class`, made before the table.
	if sequence {
		name, _, _ := choose_name(cat, r.schema, r.name, column.name, "seq", true, false)
		note_name(&cat.relation_names, r.schema, name)
		append(&r.sequences, name)
	}
}

// The name of a key, a check or a foreign key: the one the schema gives, or the one PostgreSQL chooses (see names.odin), with why that can't
// be relied on, if it can't. A key's index is in `pg_class` under its name too.
@(private = "file")
constraint_name :: proc(cat: ^Catalog, r: ^Relation, given, name2, label: string, index: bool) -> (name, doubt: string) {
	name = given
	if name == "" do name, doubt = chosen_name(cat, r.schema, r.name, name2, label, index, true)
	note_name(&cat.constraint_names, r.schema, name)
	if index do note_name(&cat.relation_names, r.schema, name)
	return
}

@(private = "file")
add_constraint :: proc(cat: ^Catalog, r: ^Relation, constraint: json.Value, on_column: string, after: Deferral) {
	column := on_column != "" ? find_column(r, on_column) : nil
	own := on_column != "" ? []string{on_column} : nil
	key_columns := key_columns_of(constraint, on_column)
	given := text_of(constraint, "conname")
	deferrable := .Deferrable in after || flag_of(constraint, "deferrable")
	deferred := .Deferred in after || flag_of(constraint, "initdeferred")
	cat.made += 1
	made := Made{cat.script, int(int_of(constraint, "location", -1)), cat.made}
	switch text_of(constraint, "contype") {
	case "CONSTR_NOTNULL":
		if column != nil do column.not_null = true
	case "CONSTR_DEFAULT":
		// `default null` is what no default is, and in place of its domain's.
		if column != nil do column_default(cat, column, field(constraint, "raw_expr"))
	case "CONSTR_IDENTITY":
		if column != nil do set_identity(cat, column, text_of(constraint, "generated_when") == "a" ? 'a' : 'd')
	case "CONSTR_GENERATED":
		if column != nil {
			column.generated = true
			expr := field(constraint, "raw_expr")
			column.generated_reads = expression_reads(expr)
			column.generated_null_free = never_null(cat, expr)
		}
	case "CONSTR_PRIMARY":
		for name in key_columns {
			if c := find_column(r, name); c != nil do c.not_null = true
		}
		if index := text_of(constraint, "indexname"); index != "" {
			using_index(cat, r, index, given, true, deferrable, deferred)
			return
		}
		include := names_of(field(constraint, "including"))
		name, doubt := constraint_name(cat, r, given, "", "pkey", true)
		append(&r.unique_keys, Key{name = name, columns = slice.clone(key_columns), primary = true, include = include, deferrable = deferrable, deferred = deferred, named = given != "", made = made, doubt = doubt})
		to_partitions(cat, r, r.unique_keys[len(r.unique_keys) - 1])
	case "CONSTR_UNIQUE":
		if index := text_of(constraint, "indexname"); index != "" {
			using_index(cat, r, index, given, false, deferrable, deferred)
			return
		}
		include := names_of(field(constraint, "including"))
		all := make([dynamic]string, context.temp_allocator)
		append(&all, ..key_columns)
		append(&all, ..include)
		name, doubt := constraint_name(cat, r, given, index_name_addition(all[:]), "key", true)
		append(&r.unique_keys, Key{name = name, columns = slice.clone(key_columns), include = include, nulls_not_distinct = flag_of(constraint, "nulls_not_distinct"), deferrable = deferrable, deferred = deferred, named = given != "", made = made, doubt = doubt})
		to_partitions(cat, r, r.unique_keys[len(r.unique_keys) - 1])
	case "CONSTR_EXCLUSION":
		// Not a key a statement is typed by, but its name and its index's are taken.
		columns := make([dynamic]string, context.temp_allocator)
		for pair in as_list(field(constraint, "exclusions")) {
			if parts := as_list(pair); len(parts) > 0 {
				_, element := node(parts[0])
				name, _ := index_column_name(element)
				append(&columns, name)
			}
		}
		name, _ := constraint_name(cat, r, given, index_name_addition(columns[:]), "excl", true)
		append(&r.exclusions, Exclusion{name, deferrable})
	case "CONSTR_CHECK":
		calls := make([dynamic]Check_Call)
		check_calls(field(constraint, "raw_expr"), &calls)
		// Named after the one column it reads, wherever it's written, or after none.
		reads, whole_row, other := check_reads(r, field(constraint, "raw_expr"))
		// A system column read is one more thing it reads, so `check (a > 0 and tableoid is not null)` is named after none.
		name, doubt := constraint_name(cat, r, given, len(reads) == 1 && !whole_row && !other ? reads[0] : "", "check", false)
		// Named after the one thing it reads, a system column's name too, which this can't follow.
		if given == "" && other && len(reads) + (whole_row ? 1 : 0) == 0 do doubt = "it reads something that isn't one of the table's columns, and PostgreSQL may name it after that"
		append(&r.checks, Check{name = name, columns = slice.clone(own), calls = calls[:], null_free = check_null_free(field(constraint, "raw_expr")), unvalidated = flag_of(constraint, "skip_validation"), reads = reads, named = given != "", made = made, doubt = doubt, reads_only = !whole_row && !other, no_inherit = flag_of(constraint, "is_no_inherit")})
	case "CONSTR_FOREIGN":
		fk_columns := names_of(field(constraint, "fk_attrs"))
		if len(fk_columns) == 0 do fk_columns = own
		table := field(constraint, "pktable")
		target := rel_key(text_of(table, "schemaname"), text_of(table, "relname"))
		targets := names_of(field(constraint, "pk_attrs"))
		// Without columns, it refers to the primary key, which is among those a table keeps for itself once another inherits it or it has a
		// partition.
		if len(targets) == 0 {
			if pointed := cat.relations[target]; pointed != nil {
				for keys in ([][]Key{pointed.unique_keys[:], pointed.uninherited_keys[:]}) do for key in keys do if key.primary && len(targets) == 0 do targets = key.columns
			}
		}
		action := text_of(constraint, "fk_del_action")
		on_update := text_of(constraint, "fk_upd_action")
		name, doubt := constraint_name(cat, r, given, index_name_addition(fk_columns), "fkey", false)
		append(&r.foreign_keys, Foreign_Key{
			name      = name,
			made      = made,
			doubt     = doubt,
			columns   = slice.clone(fk_columns),
			target    = target,
			targets   = slice.clone(targets),
			on_delete = action == "" ? 'a' : action[0],
			on_update = on_update == "" ? 'a' : on_update[0],
			set_columns = slice.clone(names_of(field(constraint, "fk_del_set_cols"))),
			match_full = text_of(constraint, "fk_matchtype") == "f",
			not_valid = flag_of(constraint, "skip_validation"),
			deferrable = deferrable,
			deferred  = deferred,
			named     = given != "",
		})
	}
}

// `alter table ... add constraint name unique using index index`: the unique index becomes the key, and takes the constraint's name if it's
// given one, as PostgreSQL renames the index to it. It's `deferrable` if the constraint says so, as the index can't be by itself.
@(private = "file")
using_index :: proc(cat: ^Catalog, r: ^Relation, index, given: string, primary, deferrable, deferred: bool) {
	for &key in r.unique_keys {
		if key.name != index || !key.index_only do continue
		key.index_only, key.primary, key.deferrable, key.deferred = false, primary, deferrable, deferred
		if given != "" && given != index {
			note_name(&cat.relation_names, r.schema, index, -1)
			key.name, key.named, key.doubt = given, true, ""
			note_name(&cat.relation_names, r.schema, given)
		}
		note_name(&cat.constraint_names, r.schema, key.name)
		if primary {
			for name in key.columns {
				if c := find_column(r, name); c != nil do c.not_null = true
			}
		}
		return
	}
}

// Each call in a check whose first argument is a column, cast or not.
@(private = "file")
check_calls :: proc(n: json.Value, into: ^[dynamic]Check_Call) {
	#partial switch v in n {
	case json.Object:
		if call, ok := v["FuncCall"]; ok {
			if args := as_list(field(call, "args")); len(args) > 0 {
				arg := args[0]
				for {
					kind, body := node(arg)
					if kind != "TypeCast" do break
					arg = field(body, "arg")
				}
				if kind, ref := node(arg); kind == "ColumnRef" {
					_, function := last_name(field(call, "funcname"))
					if names := names_of(field(ref, "fields")); len(names) > 0 do append(into, Check_Call{function, names[len(names) - 1]})
				}
			}
		}
		for _, inner in v do check_calls(inner, into)
	case json.Array:
		for inner in v do check_calls(inner, into)
	}
}

@(private = "file")
alter_table :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error) {
	range := field(body, "relation")
	r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if r == nil do return // IF EXISTS, or a table this schema doesn't declare
	// What it adds, which PostgreSQL makes after the rest, in the order `create table` would.
	pending := make([dynamic]Pending_Constraint, context.temp_allocator)
	for item in as_list(field(body, "cmds")) {
		_, cmd := node(item)
		name := text_of(cmd, "name")
		definition := field(cmd, "def")
		switch text_of(cmd, "subtype") {
		case "AT_AddColumn":
			if _, column_def := node(definition); column_def != nil do add_column_def(cat, r, column_def, &pending)
		case "AT_DropColumn":
			remove_column(cat, r, name)
		case "AT_SetExpression":
			if column := find_column(r, name); column != nil && column.generated {
				column.generated_reads = expression_reads(definition)
				column.generated_null_free = never_null(cat, definition)
			}
		case "AT_DropExpression":
			if column := find_column(r, name); column != nil do column.generated, column.generated_reads = false, nil
		case "AT_AlterColumnType":
			if column := find_column(r, name); column != nil {
				_, column_def := node(definition)
				column.type, _ = type_name(field(column_def, "typeName"))
				column.precision, column.scale = numeric_mods(field(column_def, "typeName"), column.type)
				column.length = char_length(field(column_def, "typeName"), column.type)
				at := int(int_of(column_def, "location", -1))
				if at < 0 do at = int(int_of(range, "location", -1))
				type_set(cat, column, at, column_def)
				alter_children(r, column^, 0)
			}
		case "AT_AttachPartition", "AT_AddInherit":
			// `attach partition piece` makes the named table a child, and `inherit parent` makes this one a child.
			_, inner := node(definition)
			named := field(inner, "name") if text_of(cmd, "subtype") == "AT_AttachPartition" else definition
			if _, range_body := node(named); range_body != nil do named = range_body
			other := find_relation(cat, text_of(named, "schemaname"), text_of(named, "relname"))
			if other == nil || other == r do break
			if text_of(cmd, "subtype") == "AT_AttachPartition" {
				append(&r.children, other)
				append(&other.parents, r)
				// ATTACH sets identity on the attached table itself. Its columns
				// needn't be in the same order as the parent's.
				for parent in r.columns do if parent.generation != 0 {
					if column := find_column(other, parent.name); column != nil do set_identity(cat, column, parent.generation)
				}
				if r.partitioned do copy_keys_to_partition(cat, r, other, partition_keys_of(r), .Attached)
			} else {
				append(&other.children, r)
				append(&r.parents, other)
			}
		case "AT_DetachPartition", "AT_DropInherit":
			_, inner := node(definition)
			named := field(inner, "name") if text_of(cmd, "subtype") == "AT_DetachPartition" else definition
			if _, range_body := node(named); range_body != nil do named = range_body
			// It runs in two transactions, so it can't be in a migration, which is one, and what it leaves differs by version.
			if flag_of(inner, "concurrent") {
				append(errors, Error{int(int_of(named, "location", -1)), "`detach partition ... concurrently` can't run in a migration, which runs in a transaction", "Detach it without `concurrently`."})
				break
			}
			other := find_relation(cat, text_of(named, "schemaname"), text_of(named, "relname"))
			parent, child := r, other
			if text_of(cmd, "subtype") == "AT_DropInherit" do parent, child = other, r
			if parent == nil || child == nil do break
			before := slice.clone(ancestors(cat, child), context.temp_allocator)
			for each, i in parent.children do if each == child {
				ordered_remove(&parent.children, i)
				break
			}
			for each, i in child.parents do if each == parent {
				ordered_remove(&child.parents, i)
				if parent.partition_by {
					for &column in child.columns do if column.generation != 0 do set_identity(cat, &column, 0, child)
				}
				break
			}
			keep_what_was_inherited(cat, child, before)
		case "AT_SetNotNull":
			if column := find_column(r, name); column != nil do column.not_null = true
		case "AT_DropNotNull":
			if column := find_column(r, name); column != nil do column.not_null = false
		case "AT_ColumnDefault":
			if column := find_column(r, name); column != nil do column_default(cat, column, definition)
		case "AT_AddIdentity":
			if column := find_column(r, name); column != nil {
				_, identity := node(definition)
				set_identity(cat, column, text_of(identity, "generated_when") == "a" ? 'a' : 'd', r)
				sequence, _, _ := choose_name(cat, r.schema, r.name, name, "seq", true, false)
				note_name(&cat.relation_names, r.schema, sequence)
				append(&r.sequences, sequence)
			}
		case "AT_SetIdentity":
			if column := find_column(r, name); column != nil {
				_, options := node(definition)
				for option in as_list(field(options, "items")) {
					_, setting := node(option)
					if text_of(setting, "defname") != "generated" do continue
					_, value := node(field(setting, "arg"))
					set_identity(cat, column, u8(int_of(value, "ival")), r)
				}
			}
		case "AT_DropIdentity":
			if column := find_column(r, name); column != nil && column.generation != 0 do set_identity(cat, column, 0, r)
		case "AT_AddConstraint":
			if _, constraint := node(definition); constraint != nil do append(&pending, Pending_Constraint{constraint, "", {}})
		case "AT_DropConstraint":
			remove_constraint(cat, r, name)
		case "AT_ValidateConstraint":
			for &check in r.checks do if check.name == name do check.unvalidated = false
			for &fk in r.foreign_keys do if fk.name == name do fk.not_valid = false
		}
	}
	add_constraints(cat, r, pending[:])
	if t := cat.types[r.name]; t != nil do t.fields = r.columns[:]
}

@(private = "file")
column_default :: proc(cat: ^Catalog, column: ^Column, definition: json.Value) {
	column.own_default = definition == nil ? 0 : null_literal(definition) ? 'n' : 'd'
	column.has_default = column.generation != 0 || ordinary_default(cat, column)
}

@(private = "file")
ordinary_default :: proc(cat: ^Catalog, column: ^Column) -> bool {
	if column.own_default != 0 do return column.own_default == 'd'
	return domain_default(cat, column.type)
}

// PostgreSQL 17 changes identity throughout the partition tree, never through
// INHERITS. Dropping it keeps NOT NULL and reveals any partition-local default.
@(private = "file")
set_identity :: proc(cat: ^Catalog, column: ^Column, mode: u8, r: ^Relation = nil, depth := 0) {
	column.generation = mode
	column.has_default = mode != 0 || ordinary_default(cat, column)
	if mode != 0 do column.not_null = true
	if r == nil || !r.partition_by || depth > 32 do return
	for child in r.children {
		if part := find_column(child, column.name); part != nil do set_identity(cat, part, mode, child, depth + 1)
	}
}

// PostgreSQL changes an inherited column's type in every child and partition with the parent's, as it refuses to change the parent's alone.
@(private = "file")
alter_children :: proc(r: ^Relation, altered: Column, depth: int) {
	if depth > 32 do return
	for child in r.children {
		column := find_column(child, altered.name)
		if column == nil do continue
		column.type, column.precision, column.scale, column.length = altered.type, altered.precision, altered.scale, altered.length
		column.set_statement, column.set_script, column.set_at = altered.set_statement, altered.set_script, altered.set_at
		alter_children(child, altered, depth + 1)
	}
}

@(private = "file")
remove_column :: proc(cat: ^Catalog, r: ^Relation, name: string) {
	for column, i in r.columns {
		if column.name == name {
			ordered_remove(&r.columns, i)
			break
		}
	}
	// A dropped column takes with it every index and constraint that reads it, a check of the table's whatever else it reads.
	for i := len(r.unique_keys) - 1; i >= 0; i -= 1 {
		key := r.unique_keys[i]
		if slice.contains(key.columns, name) || slice.contains(key.include, name) {
			forget_key(cat, r, key)
			ordered_remove(&r.unique_keys, i)
		}
	}
	// What a partial or expression index reads is in its `columns`, its `where` too, and a partial one is in `partial_keys` by the same name.
	for i := len(r.other_unique) - 1; i >= 0; i -= 1 {
		index := r.other_unique[i]
		if !slice.contains(index.columns, name) do continue
		forget_key(cat, r, index)
		ordered_remove(&r.other_unique, i)
		for j := len(r.partial_keys) - 1; j >= 0; j -= 1 do if r.partial_keys[j].name == index.name do ordered_remove(&r.partial_keys, j)
	}
	for i := len(r.plain_indexes) - 1; i >= 0; i -= 1 {
		if !slice.contains(r.plain_indexes[i].columns, name) do continue
		note_name(&cat.relation_names, r.schema, r.plain_indexes[i].name, -1)
		ordered_remove(&r.plain_indexes, i)
	}
	for i := len(r.checks) - 1; i >= 0; i -= 1 {
		if slice.contains(r.checks[i].reads, name) || slice.contains(r.checks[i].columns, name) {
			note_name(&cat.constraint_names, r.schema, r.checks[i].name, -1)
			ordered_remove(&r.checks, i)
		}
	}
	for i := len(r.indexed) - 1; i >= 0; i -= 1 {
		if r.indexed[i] == name do ordered_remove(&r.indexed, i)
	}
	for i := len(r.expression_indexed) - 1; i >= 0; i -= 1 {
		if r.expression_indexed[i] == name do ordered_remove(&r.expression_indexed, i)
	}
	for i := len(r.foreign_keys) - 1; i >= 0; i -= 1 {
		if slice.contains(r.foreign_keys[i].columns, name) {
			note_name(&cat.constraint_names, r.schema, r.foreign_keys[i].name, -1)
			ordered_remove(&r.foreign_keys, i)
		}
	}
}

// A key's or a unique index's names, which are free again once it's gone.
@(private = "file")
forget_key :: proc(cat: ^Catalog, r: ^Relation, key: Key) {
	note_name(&cat.relation_names, r.schema, key.name, -1)
	if !key.index_only do note_name(&cat.constraint_names, r.schema, key.name, -1)
}

// `alter table ... drop constraint`. A unique index that isn't a constraint can't be dropped this way.
@(private = "file")
remove_constraint :: proc(cat: ^Catalog, r: ^Relation, name: string) {
	// A table with children or partitions keeps its keys in `uninherited_keys`.
	for keys in ([]^[dynamic]Key{&r.unique_keys, &r.uninherited_keys}) {
		for key, i in keys {
			if key.name == name && !key.index_only {
				forget_key(cat, r, key)
				ordered_remove(keys, i)
				drop_partition_indexes(cat, r, name, 0)
				return
			}
		}
	}
	for fk, i in r.foreign_keys {
		if fk.name == name {
			note_name(&cat.constraint_names, r.schema, name, -1)
			ordered_remove(&r.foreign_keys, i)
			return
		}
	}
	for check, i in r.checks {
		if check.name == name {
			note_name(&cat.constraint_names, r.schema, name, -1)
			ordered_remove(&r.checks, i)
			return
		}
	}
	for excl, i in r.exclusions {
		if excl.name == name {
			note_name(&cat.constraint_names, r.schema, name, -1)
			note_name(&cat.relation_names, r.schema, name, -1)
			ordered_remove(&r.exclusions, i)
			return
		}
	}
}

@(private = "file")
create_index :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error) {
	range := field(body, "relation")
	r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if r == nil do return
	if params := as_list(field(body, "indexParams")); len(params) > 0 && !has(body, "whereClause") {
		_, first := node(params[0])
		if name := text_of(first, "name"); name != "" do append(&r.indexed, name)
		else do columns_read(field(first, "expr"), &r.expression_indexed)
	}
	// Its name, the one given or the one PostgreSQL chooses after its columns and `include` columns, is in `pg_class`.
	index_name := text_of(body, "idxname")
	if index_name != "" && flag_of(body, "if_not_exists") && cat.relation_names[name_key(r.schema, index_name)] > 0 do return
	doubt := ""
	if index_name == "" {
		params := make([dynamic]json.Value, context.temp_allocator)
		append(&params, ..as_list(field(body, "indexParams")))
		append(&params, ..as_list(field(body, "indexIncludingParams")))
		names, known := index_column_names(params[:])
		index_name, doubt = chosen_name(cat, r.schema, r.name, index_name_addition(names), "idx", true, false)
		if !known do doubt = UNKNOWN_EXPRESSION
	}
	cat.made += 1
	made := Made{cat.script, int(int_of(field(body, "relation"), "location", -1)), cat.made}
	note_name(&cat.relation_names, r.schema, index_name)
	named := text_of(body, "idxname") != ""
	include := names_of_elements(field(body, "indexIncludingParams"))
	if !flag_of(body, "unique") {
		read := make([dynamic]string)
		append(&read, ..columns_in_index(body))
		append(&read, ..include)
		append(&r.plain_indexes, Key{name = index_name, columns = read[:], named = named})
		return
	}
	// A partial index only holds for some rows, and an expression isn't a column, so neither pins a row. A write can still break them.
	partial := has(body, "whereClause")
	on_columns := true
	columns := make([dynamic]string)
	for item in as_list(field(body, "indexParams")) {
		_, element := node(item)
		name := text_of(element, "name")
		if name == "" do on_columns = false
		else do append(&columns, name)
	}
	key := Key{name = index_name, columns = columns[:], include = include, index_only = true, named = named, nulls_not_distinct = flag_of(body, "nulls_not_distinct"), made = made, doubt = doubt}
	if on_columns && !partial {
		append(&r.unique_keys, key)
		to_partitions(cat, r, key)
	} else {
		other := key
		other.columns = columns_in_index(body)
		other.null_free = true
		for item in as_list(field(body, "indexParams")) {
			_, element := node(item)
			if text_of(element, "name") == "" && !(never_null(cat, field(element, "expr")) && reads_exact(r, field(element, "expr"))) do other.null_free = false
		}
		append(&r.other_unique, other)
	}
	if on_columns && partial do append(&r.partial_keys, key)
}

// The columns an index's `include` names.
@(private = "file")
names_of_elements :: proc(list: json.Value) -> []string {
	out := make([dynamic]string)
	for item in as_list(list) {
		_, element := node(item)
		if name := text_of(element, "name"); name != "" do append(&out, name)
	}
	return out[:]
}

// Every column an index reads, in its expressions and its `where` too.
columns_in_index :: proc(body: json.Value) -> []string {
	found := make([dynamic]string)
	walk :: proc(v: json.Value, found: ^[dynamic]string) {
		#partial switch x in v {
		case json.Array:
			for item in x do walk(item, found)
		case json.Object:
			for key, value in x {
				if key == "ColumnRef" {
					names := names_of(field(value, "fields"))
					if len(names) > 0 do append(found, names[len(names) - 1])
				} else if key == "IndexElem" && text_of(value, "name") != "" {
					append(found, text_of(value, "name"))
				}
				walk(value, found)
			}
		}
	}
	walk(field(body, "indexParams"), &found)
	walk(field(body, "whereClause"), &found)
	return found[:]
}

// The columns an expression reads, each once.
@(private = "file")
expression_reads :: proc(expr: json.Value) -> []string {
	found := make([dynamic]Read_At, context.temp_allocator)
	walk :: proc(v: json.Value, found: ^[dynamic]Read_At) {
		#partial switch x in v {
		case json.Array:
			for item in x do walk(item, found)
		case json.Object:
			for key, value in x {
				if key == "ColumnRef" {
					names := names_of(field(value, "fields"))
					if len(names) > 0 do append(found, Read_At{names[len(names) - 1], int_of(value, "location", -1)})
				}
				walk(value, found)
			}
		}
	}
	walk(expr, &found)
	return in_written_order(found[:])
}

// Whether every column an index's expression reads is of an `exact_type`, where two values that are the same are the same value written out.
@(private = "file")
reads_exact :: proc(r: ^Relation, expr: json.Value) -> bool {
	all := true
	walk :: proc(r: ^Relation, v: json.Value, all: ^bool) {
		#partial switch x in v {
		case json.Array:
			for item in x do walk(r, item, all)
		case json.Object:
			for key, value in x {
				if key == "ColumnRef" {
					names := names_of(field(value, "fields"))
					column := len(names) > 0 ? find_column(r, names[len(names) - 1]) : nil
					if column == nil || !exact_type(column.type) do all^ = false
				}
				walk(r, value, all)
			}
		}
	}
	walk(r, expr, &all)
	return all
}

// Whether an expression is never NULL where none of the columns it reads is: columns, literals, `||`, `+`, `-`, `*`, casts, and PostgreSQL's
// own functions that keep a NULL out, as `lower`, where the schema makes no function called that. `nullif`, `->`, `/` and a `case` can each
// make one, and so can what isn't known.
@(private = "file")
never_null :: proc(cat: ^Catalog, v: json.Value) -> bool {
	KEEP_NULL_OUT :: []string{"lower", "upper", "btrim", "ltrim", "rtrim", "abs", "length", "char_length", "octet_length", "md5", "concat"}
	kind, body := node(v)
	switch kind {
	case "ColumnRef":
		return true
	case "A_Const":
		return !flag_of(body, "isnull")
	case "TypeCast", "CollateClause":
		return never_null(cat, field(body, "arg"))
	case "CoalesceExpr":
		for arg in as_list(field(body, "args")) do if never_null(cat, arg) do return true
	case "A_Expr":
		if text_of(body, "kind") != "AEXPR_OP" || !slice.contains([]string{"||", "+", "-", "*"}, oper_name(field(body, "name"))) do return false
		return (!has(body, "lexpr") || never_null(cat, field(body, "lexpr"))) && never_null(cat, field(body, "rexpr"))
	case "FuncCall":
		schema, name := last_name(field(body, "funcname"))
		if !slice.contains(KEEP_NULL_OUT, name) || schema != "" && schema != "pg_catalog" do return false
		declared := cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
		for f in declared do if f.user do return false
		for arg in as_list(field(body, "args")) do if !never_null(cat, arg) do return false
		return true
	}
	return false
}

@(private = "file")
create_enum :: proc(cat: ^Catalog, body: json.Value) {
	t := declare_type(cat, last_of(field(body, "typeName")), 'E', 'e')
	t.labels = names_of(field(body, "vals"))
}

@(private = "file")
alter_enum :: proc(cat: ^Catalog, body: json.Value) {
	t := cat.types[last_of(field(body, "typeName"))]
	if t == nil do return
	old_value := text_of(body, "oldVal")
	new_value := text_of(body, "newVal")
	if old_value != "" {
		for &label in t.labels {
			if label == old_value do label = new_value
		}
		return
	}
	labels := make([dynamic]string)
	append(&labels, ..t.labels)
	append(&labels, new_value)
	t.labels = labels[:]
}

@(private = "file")
create_domain :: proc(cat: ^Catalog, body: json.Value) {
	schema, name := last_name(field(body, "domainname"))
	t := declare_type(cat, name, 'U', 'd')
	t.base, _ = type_name(field(body, "typeName"))
	t.length = char_length(field(body, "typeName"), t.base)
	t.category = category_of(cat, t.base)
	for item in as_list(field(body, "constraints")) {
		_, constraint := node(item)
		if text_of(constraint, "contype") == "CONSTR_NOTNULL" do t.not_null = true
		if text_of(constraint, "contype") == "CONSTR_DEFAULT" do t.domain_default = null_literal(field(constraint, "raw_expr")) ? 'n' : 'd'
		if text_of(constraint, "contype") == "CONSTR_CHECK" {
			if slice.contains(check_null_free(field(constraint, "raw_expr")), "value") do t.null_free = true
			// A constraint of the schema's, whose name a table's check can't then take: `domain_check`.
			given := text_of(constraint, "conname")
			if given == "" do given, _, _ = choose_name(cat, schema, name, "", "check", false, true)
			note_name(&cat.constraint_names, schema, given)
			append(&t.checks, given)
		}
	}
	// One over another domain with no default of its own has that one's, as it is now.
	if base := cat.types[t.base]; t.domain_default == 0 && base != nil && base.kind == 'd' do t.domain_default = base.domain_default
}

// Whether a column of this type has a default from its domain. Only its own domain's counts: a domain over another took that one's default when
// it was made, as PostgreSQL copies it then, and isn't changed by what's done to that one later.
domain_default :: proc(cat: ^Catalog, type: string) -> bool {
	t := cat.types[type]
	return t != nil && t.kind == 'd' && t.domain_default == 'd'
}

// `alter domain ... set default` and `drop default`, which change the default of every column of the domain that has none of its own, and not of
// a domain over it.
@(private = "file")
alter_domain :: proc(cat: ^Catalog, body: json.Value) {
	schema, name := last_name(field(body, "typeName"))
	t := cat.types[name]
	if t == nil || t.kind != 'd' do return
	// `add constraint` and `drop constraint`, for what its checks are called.
	switch text_of(body, "subtype") {
	case "C":
		_, constraint := node(field(body, "def"))
		if text_of(constraint, "contype") != "CONSTR_CHECK" do return
		given := text_of(constraint, "conname")
		if given == "" do given, _, _ = choose_name(cat, schema, name, "", "check", false, true)
		append(&t.checks, given)
		return
	case "X":
		for i := len(t.checks) - 1; i >= 0; i -= 1 do if t.checks[i] == text_of(body, "name") do ordered_remove(&t.checks, i)
		return
	case "T":
	case:
		return
	}
	definition := field(body, "def")
	t.domain_default = definition == nil ? 0 : null_literal(definition) ? 'n' : 'd'
	for _, r in cat.relations do for &column in r.columns {
		if column.own_default != 0 || column.generation != 0 || column.generated || column.type != name do continue
		column.has_default = t.domain_default == 'd'
	}
}

@(private = "file")
create_composite :: proc(cat: ^Catalog, body: json.Value) {
	name := text_of(field(body, "typevar"), "relname")
	note_name(&cat.relation_names, text_of(field(body, "typevar"), "schemaname"), name)
	t := declare_type(cat, name, 'C', 'c')
	fields := make([dynamic]Column)
	for item in as_list(field(body, "coldeflist")) {
		_, element := node(item)
		type, _ := type_name(field(element, "typeName"))
		append(&fields, Column{name = text_of(element, "colname"), type = type})
	}
	t.fields = fields[:]
}

// A view is a query, so its columns are whatever the analyzer says that query gives.
@(private = "file")
create_view :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error, text: string) {
	range := field(body, "view")
	result := analyze_stmt(cat, field(body, "query"), text)
	for e in result.errors do append(errors, e)
	if len(result.edits) > 0 || result.decimal_refused do append(&cat.decimal_views, text_of(range, "relname"))
	add_derived(cat, range, result, 'v', names_of(field(body, "aliases")))
	if r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname")); r != nil && r.kind == 'v' do r.writes_through = view_base(cat, field(body, "query"))
}

// What a view's query reads, if a write into the view goes on to it: one table or view, with no `with`, `distinct`, grouping, `limit` or set
// operation, and each of its columns, by the name it has there, for a column of the view that's one of them.
@(private = "file")
view_base :: proc(cat: ^Catalog, query: json.Value) -> ^View_Base {
	kind, select := node(query)
	if kind != "SelectStmt" || has(select, "withClause") || has(select, "distinctClause") || has(select, "groupClause") || has(select, "havingClause") || has(select, "limitCount") || has(select, "limitOffset") || has(select, "windowClause") do return nil
	if has(select, "op") && text_of(select, "op") != "SETOP_NONE" do return nil
	from := as_list(field(select, "fromClause"))
	if len(from) != 1 do return nil
	from_kind, range := node(from[0])
	if from_kind != "RangeVar" do return nil
	base := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if base == nil do return nil
	columns := make([dynamic]string)
	for item in as_list(field(select, "targetList")) {
		_, target := node(item)
		ref_kind, ref := node(field(target, "val"))
		if ref_kind != "ColumnRef" {
			append(&columns, "")
			continue
		}
		fields := as_list(field(ref, "fields"))
		if len(fields) == 0 do return nil
		if last_kind, _ := node(fields[len(fields) - 1]); last_kind == "A_Star" {
			for column in base.columns do append(&columns, column.name)
			continue
		}
		names := names_of(field(ref, "fields"))
		append(&columns, len(names) > 0 ? names[len(names) - 1] : "")
	}
	return new_clone(View_Base{base, columns[:]})
}

@(private = "file")
create_table_as :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error, text: string) {
	into := field(body, "into")
	result := analyze_stmt(cat, field(body, "query"), text)
	for e in result.errors do append(errors, e)
	if len(result.edits) > 0 || result.decimal_refused do append(&cat.decimal_views, text_of(field(into, "rel"), "relname"))
	add_derived(cat, field(into, "rel"), result, text_of(body, "objtype") == "OBJECT_MATVIEW" ? 'm' : 'r', names_of(field(into, "colNames")))
}

@(private = "file")
add_derived :: proc(cat: ^Catalog, range: json.Value, result: Analysis, kind: u8, names: []string) {
	schema := text_of(range, "schemaname")
	if schema == "" do schema = "public"
	r := new(Relation)
	r.schema, r.name, r.kind = schema, text_of(range, "relname"), kind
	for column, i in result.columns {
		// A view's rows always come from its query, so what's known about that holds, even though the server
		// doesn't track NOT NULL through one. A table made by CREATE TABLE AS can take any rows afterwards.
		not_null := kind != 'r' && !column.nullable
		// And so is what's in its JSON, for the same reason.
		shape := kind != 'r' ? column.shape : nil
		append(&r.columns, Column{name = i < len(names) ? names[i] : column.name, type = column.type, not_null = not_null, origin = column.origin, shape = shape, elements_not_null = kind != 'r' && column.elements_not_null})
	}
	cat.relations[rel_key(schema, r.name)] = r
	note_name(&cat.relation_names, schema, r.name)
}

// `create function`, kept with its body, its language and its `set search_path` for what it can break (see effects.odin). `create or replace`
// with the same parameters changes the function that's there, which a trigger bound to it then runs.
@(private = "file")
create_function :: proc(cat: ^Catalog, body: json.Value) {
	fn := new(Func)
	schema: string
	schema, fn.name = last_name(field(body, "funcname"))
	fn.user = true
	cat.declared_funcs = true
	fn.kind = flag_of(body, "is_procedure") ? 'p' : 'f'
	args := make([dynamic]string)
	arg_names := make([dynamic]string)
	out_names := make([dynamic]string)
	out_types := make([dynamic]string)
	for item in as_list(field(body, "parameters")) {
		_, param := node(item)
		type, _ := type_name(field(param, "argType"))
		name := text_of(param, "name")
		mode := text_of(param, "mode")
		if mode == "FUNC_PARAM_OUT" || mode == "FUNC_PARAM_TABLE" || mode == "FUNC_PARAM_INOUT" {
			append(&out_names, name)
			append(&out_types, type)
		}
		if mode != "FUNC_PARAM_OUT" && mode != "FUNC_PARAM_TABLE" {
			append(&args, type)
			append(&arg_names, name)
		}
		if mode == "FUNC_PARAM_VARIADIC" do fn.variadic = true
		if has(param, "defexpr") do fn.defaults += 1
	}
	fn.args, fn.arg_names = args[:], arg_names[:]
	fn.out_names, fn.out_types = out_names[:], out_types[:]
	ret := field(body, "returnType")
	if ret != nil {
		fn.ret, _ = type_name(ret)
		fn.returns_set = flag_of(ret, "setof")
	} else if len(out_types) == 1 {
		fn.ret = out_types[0]
	} else {
		fn.ret = "record"
	}
	d := new(Declared_Func)
	d.schema = schema == "" ? "public" : schema
	d.parameters, d.returns, d.sql_body = field(body, "parameters"), ret, field(body, "sql_body")
	d.trigger = fn.ret == "trigger"
	d.language = d.sql_body != nil ? "sql" : ""
	for item in as_list(field(body, "options")) {
		_, option := node(item)
		switch text_of(option, "defname") {
		case "language":
			_, value := node(field(option, "arg"))
			d.language = strings.to_lower(text_of(value, "sval"))
		case "as":
			if list := as_list(field(option, "arg")); len(list) > 0 {
				_, text := node(list[0])
				d.body = text_of(text, "sval")
			}
		case "set":
			if path, ok := search_path_of(field(option, "arg")); ok do d.search_path = path
		}
	}
	fn.declared = d
	if flag_of(body, "replace") {
		for existing in cat.declared {
			if existing.name == fn.name && existing.declared.schema == d.schema && slice.equal(existing.args, fn.args) {
				existing^ = fn^
				return
			}
		}
	}
	append(&cat.declared, fn)
	if fn.ret == "trigger" || fn.ret == "event_trigger" do return
	append_func(cat, fn)
}

// `set search_path = a, b` on a function: the schemas its names are looked up in, or not if it's set from the session's.
@(private = "file")
search_path_of :: proc(set: json.Value) -> (path: []string, ok: bool) {
	_, body := node(set)
	if body == nil do body = set
	if strings.to_lower(text_of(body, "name"), context.temp_allocator) != "search_path" || text_of(body, "kind") != "VAR_SET_VALUE" do return nil, false
	out := make([dynamic]string)
	for arg in as_list(field(body, "args")) {
		_, value := node(arg)
		said := text_of(field(value, "sval"), "sval")
		if said != "" && said != "$user" do append(&out, said)
	}
	return out[:], true
}

// The function an `alter function`, a `drop function` or a trigger names, by its schema, its name and, if given, its parameters' types.
@(private = "file")
find_declared :: proc(cat: ^Catalog, names: json.Value, args: json.Value, any_args: bool) -> ^Func {
	schema, name := last_name(names)
	if schema == "" do schema = "public"
	types := make([dynamic]string, context.temp_allocator)
	for item in as_list(args) {
		_, arg := node(item)
		type, _ := type_name(arg)
		append(&types, type)
	}
	found: ^Func
	for fn in cat.declared {
		if fn.name != name || fn.declared.schema != schema do continue
		if !any_args && !slice.equal(fn.args, types[:]) do continue
		found = fn
	}
	return found
}

@(private = "file")
alter_function :: proc(cat: ^Catalog, body: json.Value) {
	_, object := node(field(body, "func"))
	fn := find_declared(cat, field(object, "objname"), field(object, "objargs"), flag_of(object, "args_unspecified"))
	if fn == nil do return
	for item in as_list(field(body, "actions")) {
		_, option := node(item)
		if text_of(option, "defname") != "set" do continue
		if path, ok := search_path_of(field(option, "arg")); ok do fn.declared.search_path = path
		else do fn.declared.search_path = nil
		fn.declared.effects = nil
	}
}

// What a default, a generated column, a check, an index, a policy or a view calls of what the schema declares, which runs when its rows are written
// or read: kept on the table, or on a domain for its checks.
@(private = "file")
note_declared_calls :: proc(cat: ^Catalog, kind: string, body: json.Value) {
	called := make([dynamic]string, context.temp_allocator)
	collect_calls(cat, body, &called, 0)
	found := make([dynamic]string, context.temp_allocator)
	for name in called {
		declared := cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
		for fn in declared do if fn.user && !slice.contains(found[:], name) do append(&found, name)
	}
	if len(found) == 0 do return
	range: json.Value
	switch kind {
	case "CreateStmt", "AlterTableStmt", "IndexStmt": range = field(body, "relation")
	case "CreatePolicyStmt", "AlterPolicyStmt": range = field(body, "table")
	case "ViewStmt": range = field(body, "view")
	case "CreateDomainStmt", "AlterDomainStmt":
		_, name := last_name(kind == "CreateDomainStmt" ? field(body, "domainname") : field(body, "typeName"))
		if t := cat.types[name]; t != nil {
			for each in found do if !slice.contains(t.calls[:], each) do append(&t.calls, each)
			cat.runs_code = true
		}
		return
	case:
		return
	}
	r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if r == nil do return
	for each in found do if !slice.contains(r.calls[:], each) do append(&r.calls, each)
	cat.runs_code = true
}

// `create aggregate total(numeric, text) (sfunc = ..., stype = ..., finalfunc = ...)`: what it takes, and what it gives, which is its final function's
// result, or its state's type without one.
@(private = "file")
create_aggregate :: proc(cat: ^Catalog, body: json.Value) {
	if text_of(body, "kind") != "OBJECT_AGGREGATE" do return
	fn := new(Func)
	_, fn.name = last_name(field(body, "defnames"))
	fn.user, fn.kind = true, 'a'
	args := make([dynamic]string)
	if lists := as_list(field(body, "args")); len(lists) > 0 {
		for item in as_list(lists[0]) {
			_, param := node(item)
			type, _ := type_name(field(param, "argType"))
			append(&args, type)
		}
	}
	fn.args = args[:]
	state, final: string
	parts := make([dynamic]Declared_Call)
	for item in as_list(field(body, "definition")) {
		_, def := node(item)
		_, arg := node(field(def, "arg"))
		switch text_of(def, "defname") {
		case "stype": state, _ = type_name(arg)
		case "finalfunc": _, final = last_name(field(arg, "names"))
		}
		// What a call of it runs, for what it can break (see runs.odin).
		switch text_of(def, "defname") {
		case "sfunc", "finalfunc", "combinefunc", "serialfunc", "deserialfunc", "msfunc", "minvfunc", "mfinalfunc":
			schema, name := last_name(field(arg, "names"))
			append(&parts, Declared_Call{schema, name})
		}
	}
	fn.parts = parts[:]
	fn.ret = state
	if final != "" {
		declared := cat.funcs[final] // ranging over the lookup itself crashes when the key is missing
		for f in declared do if f.user do fn.ret = f.ret
	}
	if fn.ret == "" do return
	if flag_of(body, "replace") {
		list := cat.funcs[fn.name]
		for existing, i in list {
			if existing.user && slice.equal(existing.args, fn.args) {
				list[i] = fn
				return
			}
		}
	}
	append_func(cat, fn)
}

// `create operator === (function = f, leftarg = int, rightarg = int)`: the function code that uses it runs.
@(private = "file")
create_operator :: proc(cat: ^Catalog, body: json.Value) {
	if text_of(body, "kind") != "OBJECT_OPERATOR" do return
	_, name := last_name(field(body, "defnames"))
	for item in as_list(field(body, "definition")) {
		_, def := node(item)
		if defname := text_of(def, "defname"); defname != "function" && defname != "procedure" do continue
		_, arg := node(field(def, "arg"))
		schema, function := last_name(field(arg, "names"))
		if name not_in cat.operators do cat.operators[strings.clone(name)] = make([dynamic]Declared_Call)
		append(&cat.operators[name], Declared_Call{schema, function})
	}
}

// `create cast (a as b) with function f(a)`: the function code that casts to `b` runs, and with `as assignment` or `as implicit`, a write of
// a value to a column of `b`.
@(private = "file")
create_cast :: proc(cat: ^Catalog, body: json.Value) {
	function := field(body, "func")
	if function == nil do return // `without function` or `with inout`
	source, _ := type_name(field(body, "sourcetype"))
	target, _ := type_name(field(body, "targettype"))
	schema, name := last_name(field(function, "objname"))
	if target not_in cat.cast_functions do cat.cast_functions[strings.clone(target)] = make([dynamic]Declared_Cast)
	assignment := text_of(body, "context") != "COERCION_EXPLICIT"
	append(&cat.cast_functions[target], Declared_Cast{source, Declared_Call{schema, name}, assignment})
	if assignment do cat.runs_code = true
}

@(private = "file")
move_to_schema :: proc(cat: ^Catalog, body: json.Value) {
	range := field(body, "relation")
	if range == nil do return // a type: they aren't tracked by schema
	r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if r == nil do return
	old_key := rel_key(r.schema, r.name)
	delete_key(&cat.relations, old_key)
	// Its indexes, sequences and constraints go with it.
	hold_names(cat, r, -1)
	r.schema = text_of(body, "newschema")
	hold_names(cat, r, 1)
	cat.relations[rel_key(r.schema, r.name)] = r
	retarget(cat, old_key, rel_key(r.schema, r.name))
}

// Counts every name a table has as taken, or with -1 as freed: its own, its indexes' and sequences', and its constraints'.
@(private = "file")
hold_names :: proc(cat: ^Catalog, r: ^Relation, by: int) {
	note_name(&cat.relation_names, r.schema, r.name, by)
	for name in r.sequences do note_name(&cat.relation_names, r.schema, name, by)
	for index in r.plain_indexes do note_name(&cat.relation_names, r.schema, index.name, by)
	for excl in r.exclusions {
		note_name(&cat.relation_names, r.schema, excl.name, by)
		note_name(&cat.constraint_names, r.schema, excl.name, by)
	}
	for keys in ([][dynamic]Key{r.unique_keys, r.other_unique, r.uninherited_keys, r.partition_keys}) {
		for key in keys {
			note_name(&cat.relation_names, r.schema, key.name, by)
			if !key.index_only do note_name(&cat.constraint_names, r.schema, key.name, by)
		}
	}
	for fk in r.foreign_keys do note_name(&cat.constraint_names, r.schema, fk.name, by)
	for check in r.checks do note_name(&cat.constraint_names, r.schema, check.name, by)
}

// A foreign key to a table is to it wherever it goes, as the server keeps them by what they refer to.
@(private = "file")
retarget :: proc(cat: ^Catalog, old_key, new_key: string) {
	for _, other in cat.relations {
		for &fk in other.foreign_keys {
			if fk.target == old_key do fk.target = new_key
		}
	}
}

// A sequence can be read like a one-row table.
@(private = "file")
create_sequence :: proc(cat: ^Catalog, body: json.Value) {
	range := field(body, "sequence")
	r := new(Relation)
	r.schema, r.name, r.kind = text_of(range, "schemaname"), text_of(range, "relname"), 'S'
	if r.schema == "" do r.schema = "public"
	append(&r.columns, Column{name = "last_value", type = "int8", not_null = true}, Column{name = "log_cnt", type = "int8", not_null = true}, Column{name = "is_called", type = "bool", not_null = true})
	cat.relations[rel_key(r.schema, r.name)] = r
	note_name(&cat.relation_names, r.schema, r.name)
}

@(private = "file")
rename :: proc(cat: ^Catalog, body: json.Value, errors: ^[dynamic]Error) {
	range := field(body, "relation")
	new_name := text_of(body, "newname")
	schema := text_of(range, "schemaname")
	switch text_of(body, "renameType") {
	case "OBJECT_TRIGGER":
		// `alter trigger old on table rename to new`, so that a `drop trigger new` finds it.
		if r := find_relation(cat, schema, text_of(range, "relname")); r != nil {
			for &trigger in r.before_triggers do if trigger.name == text_of(body, "subname") do trigger.name = new_name
			for &trigger in r.triggers do if trigger.name == text_of(body, "subname") do trigger.name = new_name
		}
	case "OBJECT_RULE":
		if r := find_relation(cat, schema, text_of(range, "relname")); r != nil {
			for &rule in r.rules do if rule.name == text_of(body, "subname") do rule.name = new_name
		}
	case "OBJECT_FUNCTION", "OBJECT_PROCEDURE":
		// A trigger bound to it runs it by its new name, and a new function of the old name is another.
		_, object := node(field(body, "object"))
		fn := find_declared(cat, field(object, "objname"), field(object, "objargs"), flag_of(object, "args_unspecified"))
		if fn == nil do return
		if list, ok := &cat.funcs[fn.name]; ok {
			for i := len(list) - 1; i >= 0; i -= 1 do if list[i] == fn do ordered_remove(list, i)
		}
		fn.name = new_name
		if !fn.declared.trigger do append_func(cat, fn)
	case "OBJECT_TYPE", "OBJECT_DOMAIN":
		_, old_name := last_name(field(body, "object"))
		t := cat.types[old_name]
		if t == nil do return
		delete_key(&cat.types, old_name)
		t.name = new_name
		cat.types[new_name] = t
		array := cat.types[array_of(old_name)]
		if array != nil {
			delete_key(&cat.types, array.name)
			array.name, array.element = array_of(new_name), new_name
			cat.types[array.name] = array
		}
		// Whatever had the old type has the new one.
		for _, r in cat.relations {
			for &column in r.columns {
				if column.type == old_name do column.type = new_name
				if column.type == array_of(old_name) do column.type = array_of(new_name)
			}
		}
	case "OBJECT_TABLE", "OBJECT_VIEW", "OBJECT_MATVIEW", "OBJECT_SEQUENCE", "OBJECT_INDEX":
		r := find_relation(cat, schema, text_of(range, "relname"))
		if r == nil || text_of(body, "renameType") == "OBJECT_INDEX" {
			// `alter table` and `alter index` rename an index or a sequence too, and a key's constraint with its index.
			rename_index(cat, schema, text_of(range, "relname"), new_name)
			return
		}
		old_key := rel_key(r.schema, r.name)
		delete_key(&cat.relations, old_key)
		note_name(&cat.relation_names, r.schema, r.name, -1)
		note_name(&cat.relation_names, r.schema, new_name)
		r.name = new_name
		cat.relations[rel_key(r.schema, r.name)] = r
		retarget(cat, old_key, rel_key(r.schema, r.name))
	case "OBJECT_COLUMN":
		r := find_relation(cat, schema, text_of(range, "relname"))
		if r == nil do return
		old_name := text_of(body, "subname")
		if column := find_column(r, old_name); column != nil do column.name = new_name
		// What a generated column's expression reads.
		for column in r.columns do for &name in column.generated_reads do if name == old_name do name = new_name
		for &name in r.indexed do if name == old_name do name = new_name
		for &name in r.expression_indexed do if name == old_name do name = new_name
		for fk in r.foreign_keys {
			for &name in fk.columns {
				if name == old_name do name = new_name
			}
			for &name in fk.set_columns do if name == old_name do name = new_name
		}
		for keys in ([][dynamic]Key{r.unique_keys, r.other_unique, r.partial_keys, r.plain_indexes}) {
			for key in keys {
				for &name in key.columns {
					if name == old_name do name = new_name
				}
				for &name in key.include {
					if name == old_name do name = new_name
				}
			}
		}
		for check in r.checks {
			for &name in check.columns {
				if name == old_name do name = new_name
			}
			for &name in check.null_free {
				if name == old_name do name = new_name
			}
			for &name in check.reads {
				if name == old_name do name = new_name
			}
		}
		// And a view's column that's this one.
		for _, view in cat.relations do if view.writes_through != nil && view.writes_through.relation == r {
			for &name in view.writes_through.columns do if name == old_name do name = new_name
		}
		// And a foreign key in another table that refers to the column.
		key := rel_key(r.schema, r.name)
		for _, other in cat.relations {
			for fk in other.foreign_keys {
				if fk.target != key do continue
				for &name in fk.targets {
					if name == old_name do name = new_name
				}
			}
		}
	case "OBJECT_TABCONSTRAINT":
		r := find_relation(cat, schema, text_of(range, "relname"))
		if r == nil do return
		old_name := text_of(body, "subname")
		// A key's index is renamed with it, so its name in `pg_class` is the new one too.
		for &key in r.unique_keys {
			if key.name != old_name || key.index_only do continue
			for child in r.children do for &copy in child.partition_keys do if copy.copy_of == old_name do copy.copy_of = new_name
			forget_key(cat, r, key)
			key.name, key.named, key.doubt = new_name, true, ""
			note_name(&cat.relation_names, r.schema, new_name)
			note_name(&cat.constraint_names, r.schema, new_name)
		}
		for &fk in r.foreign_keys {
			if fk.name != old_name do continue
			note_name(&cat.constraint_names, r.schema, old_name, -1)
			fk.name, fk.named, fk.doubt = new_name, true, ""
			note_name(&cat.constraint_names, r.schema, new_name)
		}
		for &check in r.checks {
			if check.name != old_name do continue
			note_name(&cat.constraint_names, r.schema, old_name, -1)
			check.name, check.named, check.doubt = new_name, true, ""
			note_name(&cat.constraint_names, r.schema, new_name)
		}
		for &excl in r.exclusions {
			if excl.name != old_name do continue
			note_name(&cat.constraint_names, r.schema, old_name, -1)
			note_name(&cat.relation_names, r.schema, old_name, -1)
			excl.name = new_name
			note_name(&cat.constraint_names, r.schema, new_name)
			note_name(&cat.relation_names, r.schema, new_name)
		}
	}
}

// An index or a sequence, renamed by `alter index`, `alter sequence` or `alter table`: a key's is its constraint's name too, which goes with it.
@(private = "file")
rename_index :: proc(cat: ^Catalog, schema, old_name, new_name: string) {
	in_schema := schema == "" ? "public" : schema
	for _, r in cat.relations {
		if r.schema != in_schema do continue
		found, constraint := false, false
		for &name in r.sequences do if name == old_name {
			name, found = new_name, true
		}
		for keys in ([]^[dynamic]Key{&r.unique_keys, &r.other_unique, &r.partial_keys, &r.plain_indexes, &r.uninherited_keys, &r.partition_keys}) {
			for &key in keys^ {
				if key.name != old_name do continue
				// The partitions' indexes for it are for it by its new name.
				for child in r.children do for &copy in child.partition_keys do if copy.copy_of == old_name do copy.copy_of = new_name
				key.name, key.named, key.doubt, found = new_name, true, "", true
				if keys != &r.partial_keys && keys != &r.plain_indexes && !key.index_only do constraint = true
			}
		}
		for &excl in r.exclusions do if excl.name == old_name {
			excl.name, found, constraint = new_name, true, true
		}
		if !found do continue
		note_name(&cat.relation_names, in_schema, old_name, -1)
		note_name(&cat.relation_names, in_schema, new_name)
		if constraint {
			note_name(&cat.constraint_names, in_schema, old_name, -1)
			note_name(&cat.constraint_names, in_schema, new_name)
		}
		return
	}
}

@(private = "file")
drop :: proc(cat: ^Catalog, body: json.Value) {
	switch text_of(body, "removeType") {
	case "OBJECT_TABLE", "OBJECT_VIEW", "OBJECT_MATVIEW":
		for item in as_list(field(body, "objects")) {
			_, inner := node(item)
			schema, name := last_name(field(inner, "items"))
			if r := find_relation(cat, schema, name); r != nil do drop_relation(cat, r)
		}
	case "OBJECT_TRIGGER":
		// `drop trigger name on table`: the table's name, then the trigger's.
		for item in as_list(field(body, "objects")) {
			_, inner := node(item)
			names := names_of(field(inner, "items"))
			if len(names) < 2 do continue
			table := find_relation(cat, len(names) > 2 ? names[0] : "", names[len(names) - 2])
			if table != nil do forget_trigger(table, names[len(names) - 1])
		}
	case "OBJECT_RULE":
		for item in as_list(field(body, "objects")) {
			_, inner := node(item)
			names := names_of(field(inner, "items"))
			if len(names) < 2 do continue
			table := find_relation(cat, len(names) > 2 ? names[0] : "", names[len(names) - 2])
			if table != nil do for i := len(table.rules) - 1; i >= 0; i -= 1 do if table.rules[i].name == names[len(names) - 1] do ordered_remove(&table.rules, i)
		}
	case "OBJECT_OPERATOR":
		for item in as_list(field(body, "objects")) {
			_, object := node(item)
			_, name := last_name(field(object, "objname"))
			if list, ok := &cat.operators[name]; ok do clear(list)
		}
	case "OBJECT_CAST":
		for item in as_list(field(body, "objects")) {
			types := as_list(item)
			if len(types) != 2 do continue
			_, from := node(types[0])
			_, to := node(types[1])
			source, _ := type_name(from)
			target, _ := type_name(to)
			if list, ok := &cat.cast_functions[target]; ok do for i := len(list) - 1; i >= 0; i -= 1 do if list[i].source == source do ordered_remove(list, i)
		}
	case "OBJECT_FUNCTION", "OBJECT_PROCEDURE":
		// A trigger that runs it goes with it, by `cascade`, as PostgreSQL won't drop it otherwise.
		for item in as_list(field(body, "objects")) {
			_, object := node(item)
			fn := find_declared(cat, field(object, "objname"), field(object, "objargs"), flag_of(object, "args_unspecified"))
			if fn == nil do continue
			for i := len(cat.declared) - 1; i >= 0; i -= 1 do if cat.declared[i] == fn do ordered_remove(&cat.declared, i)
			if list, ok := &cat.funcs[fn.name]; ok {
				for i := len(list) - 1; i >= 0; i -= 1 do if list[i] == fn do ordered_remove(list, i)
			}
			for _, r in cat.relations do for i := len(r.triggers) - 1; i >= 0; i -= 1 do if r.triggers[i].function == fn do ordered_remove(&r.triggers, i)
		}
	case "OBJECT_INDEX":
		// One that's a constraint's can't be dropped this way, and its name stays.
		for item in as_list(field(body, "objects")) {
			_, inner := node(item)
			schema, name := last_name(field(inner, "items"))
			drop_index(cat, schema == "" ? "public" : schema, name)
		}
	case "OBJECT_SCHEMA":
		// With `cascade`, what's in it goes; without, only an empty one can be dropped.
		for item in as_list(field(body, "objects")) {
			kind, inner := node(item)
			schema := kind == "String" ? text_of(inner, "sval") : ""
			gone := make([dynamic]^Relation, context.temp_allocator)
			for _, r in cat.relations do if r.schema == schema do append(&gone, r)
			for r in gone do drop_relation(cat, r)
			delete_key(&cat.schemas, schema)
		}
	}
}

// A table, view or sequence dropped: its names are free again, and a foreign key in another table that refers to it went with it, by
// `cascade`, as a table another refers to can't be dropped without.
@(private = "file")
drop_relation :: proc(cat: ^Catalog, r: ^Relation) {
	key := rel_key(r.schema, r.name)
	delete_key(&cat.relations, key)
	hold_names(cat, r, -1)
	// A partition or a table that inherits goes from what it's in.
	for _, other in cat.relations {
		for i := len(other.children) - 1; i >= 0; i -= 1 do if other.children[i] == r do ordered_remove(&other.children, i)
		for i := len(other.parents) - 1; i >= 0; i -= 1 do if other.parents[i] == r do ordered_remove(&other.parents, i)
	}
	// A view of it went with it, by `cascade`, as one can't be dropped otherwise.
	for _, other in cat.relations do if other.writes_through != nil && other.writes_through.relation == r do other.writes_through = nil
	for _, other in cat.relations {
		for i := len(other.foreign_keys) - 1; i >= 0; i -= 1 {
			if other.foreign_keys[i].target != key do continue
			note_name(&cat.constraint_names, other.schema, other.foreign_keys[i].name, -1)
			ordered_remove(&other.foreign_keys, i)
		}
	}
}

@(private = "file")
drop_index :: proc(cat: ^Catalog, schema, name: string) {
	for _, r in cat.relations {
		if r.schema != schema do continue
		for keys in ([]^[dynamic]Key{&r.unique_keys, &r.uninherited_keys, &r.other_unique, &r.partial_keys, &r.plain_indexes}) {
			for i := len(keys) - 1; i >= 0; i -= 1 {
				if keys[i].name != name do continue
				if keys != &r.plain_indexes && !keys[i].index_only do return
				if keys != &r.partial_keys do note_name(&cat.relation_names, schema, name, -1)
				ordered_remove(keys, i)
				if keys == &r.unique_keys || keys == &r.uninherited_keys do drop_partition_indexes(cat, r, name, 0)
			}
		}
	}
}

UNKNOWN_EXPRESSION :: "PostgreSQL names an index on an expression after what the expression is, and this one has a part whose name isn't known when the program is built"

// The keys of a partitioned table a partition has an index for: its own, and, if it's a partition too, its indexes for the keys of the table
// it's in.
@(private = "file")
partition_keys_of :: proc(r: ^Relation) -> []Key {
	all := make([dynamic]Key, context.temp_allocator)
	append(&all, ..own_keys(r))
	append(&all, ..r.partition_keys[:])
	return all[:]
}

// A key made on a partitioned table that has partitions already, which each gets an index for, and theirs.
@(private = "file")
to_partitions :: proc(cat: ^Catalog, r: ^Relation, key: Key) {
	if !r.partitioned || !r.partition_by do return
	for child in r.children do copy_keys_to_partition(cat, r, child, {key}, .Added)
}

// What PostgreSQL makes in partition `p` for each of these keys of `parent`, the partitioned table it's in, and in `p`'s partitions in turn:
// an index named as it names one after the partition and the key's columns, `p_pkey`, `p_a_b_key`, or `p_a_b_idx` for a unique index that
// isn't a constraint, numbered while that's taken. When a table is attached, or a key is added to a table with partitions, a key the
// partition has already on the same columns is taken instead, and keeps its name.
@(private = "file")
copy_keys_to_partition :: proc(cat: ^Catalog, parent, p: ^Relation, keys: []Key, taking: Taking, depth := 0) {
	if depth > 32 do return
	made := make([dynamic]Key, context.temp_allocator)
	for key in keys {
		taken, versions := false, false
		if taking != .None {
			// An index of the partition's own that's the same index: on the same columns, with the same `include` and `nulls not distinct`.
			// For a key that's a constraint, one that's a constraint too; and on `attach`, of the same kind, a primary key for a primary key,
			// from PostgreSQL 17 on, where 15 and 16 take either.
			for &own in p.unique_keys {
				if own.copy_of != "" || !slice.equal(own.columns, key.columns) || !slice.equal(own.include, key.include) || own.nulls_not_distinct != key.nulls_not_distinct do continue
				if !key.index_only && own.index_only do continue
				if !key.index_only && taking == .Attached && own.primary != key.primary {
					versions = true
					continue
				}
				own.copy_of, taken = key.name, true
				append(&made, own)
				break
			}
		}
		if taken do continue
		copy := key
		copy.copy_of, copy.named, copy.made.at = key.name, false, -1
		all := make([dynamic]string, context.temp_allocator)
		append(&all, ..key.columns)
		append(&all, ..key.include)
		label := key.primary ? "pkey" : key.index_only ? "idx" : "key"
		copy.name, copy.doubt = chosen_name(cat, p.schema, p.name, key.primary ? "" : index_name_addition(all[:]), label, true, !key.index_only)
		if versions && copy.doubt == "" do copy.doubt = fmt.aprintf("PostgreSQL 15 and 16 take `%s.%s` for the index of `%s.%s` when it's attached, and make no `%s`, where 17 and later make it", p.name, own_of_other_kind(p, key), parent.name, key.name, copy.name)
		note_name(&cat.relation_names, p.schema, copy.name)
		if !key.index_only do note_name(&cat.constraint_names, p.schema, copy.name)
		append(&p.partition_keys, copy)
		append(&made, copy)
	}
	if p.partitioned && p.partition_by do for child in p.children do copy_keys_to_partition(cat, p, child, made[:], taking, depth + 1)
}

// A partitioned table's key dropped takes with it each partition's index for it, its copy or one of its own it took, and theirs.
@(private = "file")
drop_partition_indexes :: proc(cat: ^Catalog, r: ^Relation, name: string, depth: int) {
	if depth > 32 do return
	for child in r.children {
		for keys in ([]^[dynamic]Key{&child.partition_keys, &child.unique_keys}) {
			for i := len(keys) - 1; i >= 0; i -= 1 {
				if keys[i].copy_of != name do continue
				gone := keys[i]
				forget_key(cat, child, gone)
				ordered_remove(keys, i)
				drop_partition_indexes(cat, child, gone.name, depth + 1)
			}
		}
	}
}

// `null`, or `null::int`.
@(private = "file")
null_literal :: proc(v: json.Value) -> bool {
	kind, body := node(v)
	if kind == "TypeCast" do return null_literal(field(body, "arg"))
	return kind == "A_Const" && flag_of(body, "isnull")
}

// How a partition comes to have indexes for a partitioned table's keys: made with it, or attached, or by a key added to the partitioned
// table, where it takes one of its own that's the same index instead, if it has one.
Taking :: enum {
	None,
	Attached,
	Added,
}

@(private = "file")
has_constraint_named :: proc(r: ^Relation, name: string) -> bool {
	for check in r.checks do if check.name == name do return true
	for keys in ([][]Key{r.unique_keys[:], r.partition_keys[:]}) do for key in keys do if !key.index_only && key.name == name do return true
	for each in r.exclusions do if each.name == name do return true
	return false
}

// The partition's own key on a key's columns that's a primary key where the key isn't, or the other way round.
@(private = "file")
own_of_other_kind :: proc(p: ^Relation, key: Key) -> string {
	for own in p.unique_keys do if !own.index_only && own.primary != key.primary && slice.equal(own.columns, key.columns) do return own.name
	return ""
}

// A table that stops being a partition or inheriting keeps what it had from the tables it no longer inherits, as its own: their checks by
// their names, and from a partitioned table, its foreign keys by their names and its indexes for that table's keys by the names they have.
@(private = "file")
keep_what_was_inherited :: proc(cat: ^Catalog, child: ^Relation, before: []^Relation) {
	after := ancestors(cat, child)
	for gone in before {
		still := false
		for each in after do still = still || each == gone
		if still do continue
		for check in gone.checks {
			if check.no_inherit do continue
			have := false
			for each in child.checks do have = have || each.name == check.name
			if have do continue
			append(&child.checks, check)
			note_name(&cat.constraint_names, child.schema, check.name)
		}
		if !gone.partitioned do continue
		for fk in gone.foreign_keys {
			have := false
			for each in child.foreign_keys do have = have || each.name == fk.name
			if have do continue
			kept := fk
			// A partition with a constraint of the foreign key's name has the key by another, numbered differently by version.
			if kept.doubt == "" && has_constraint_named(child, fk.name) {
				kept.doubt = fmt.aprintf("`%s` has a constraint named `%s` already, so PostgreSQL named its copy of `%s`'s foreign key another way, `%s_%s_fkey` up to 17 and `%s_1` from 18 on, numbered while that's taken", child.name, fk.name, gone.name, child.name, strings.join(fk.columns, "_", context.temp_allocator), fk.name)
			}
			append(&child.foreign_keys, kept)
			note_name(&cat.constraint_names, child.schema, fk.name)
		}
	}
	// Its indexes for the keys of what it's no longer in are its own keys.
	if len(after) == 0 || !after[0].partitioned {
		for key in child.partition_keys {
			own := key
			own.copy_of = ""
			append(&child.unique_keys, own)
		}
		clear(&child.partition_keys)
		for &key in child.unique_keys do key.copy_of = ""
		child.partitioned = child.partition_by
	}
}

// `create trigger` and `create constraint trigger`: when it runs and the function it's bound to, which the function keeps through a rename.
// `create or replace` puts one in the place of the one with its name.
@(private = "file")
create_trigger :: proc(cat: ^Catalog, body: json.Value) {
	range := field(body, "relation")
	r := find_relation(cat, text_of(range, "schemaname"), text_of(range, "relname"))
	if r == nil do return
	name := text_of(body, "trigname")
	forget_trigger(r, name)
	TIMING_BEFORE :: 2
	TIMING_INSTEAD :: 64
	t := Trigger{name = name, row = flag_of(body, "row"), deferred = flag_of(body, "initdeferred")}
	switch int_of(body, "timing") {
	case TIMING_BEFORE: t.timing = .Before
	case TIMING_INSTEAD: t.timing = .Instead
	case: t.timing = .After
	}
	t.events = u8(int_of(body, "events")) & (TRIGGER_INSERT | TRIGGER_DELETE | TRIGGER_UPDATE | TRIGGER_TRUNCATE)
	t.update_of = names_of(field(body, "columns"))
	transitions := make([dynamic]string)
	for item in as_list(field(body, "transitionRels")) {
		_, transition := node(item)
		append(&transitions, text_of(transition, "name"))
	}
	t.transitions = transitions[:]
	if condition := field(body, "whenClause"); condition != nil {
		calls := make([dynamic]string)
		collect_calls(cat, condition, &calls, 0)
		t.when_calls = calls[:]
	}
	// `execute function tf()` runs the `tf` that takes no arguments, whatever others of the name there are.
	t.function = find_declared(cat, field(body, "funcname"), nil, false)
	append(&r.triggers, t)
	cat.runs_code = true
	if t.row && t.timing == .Before && t.events & (BEFORE_INSERT | BEFORE_DELETE | BEFORE_UPDATE) != 0 do cat.before_triggers = true
}

// Every function a tree calls, by name, each once: those it names, and those it calls through the schema's operators, casts and attribute
// notation (see `node_calls`).
collect_calls :: proc(cat: ^Catalog, v: json.Value, into: ^[dynamic]string, depth: int) {
	if depth > 400 do return
	#partial switch x in v {
	case json.Object:
		for key, item in x {
			called := make([dynamic]Declared_Call, context.temp_allocator)
			node_calls(cat, key, item, &called)
			for each in called do if !slice.contains(into[:], each.name) do append(into, each.name)
			collect_calls(cat, item, into, depth + 1)
		}
	case json.Array:
		for item in x do collect_calls(cat, item, into, depth + 1)
	}
}

@(private = "file")
forget_trigger :: proc(r: ^Relation, name: string) {
	for i := len(r.before_triggers) - 1; i >= 0; i -= 1 do if r.before_triggers[i].name == name do ordered_remove(&r.before_triggers, i)
	for i := len(r.triggers) - 1; i >= 0; i -= 1 do if r.triggers[i].name == name do ordered_remove(&r.triggers, i)
}

// `create rule ... as on insert to t do also (...)`: its actions are statements of their own, which run with the statement. One on `select`
// is a view's.
@(private = "file")
create_rule :: proc(cat: ^Catalog, body: json.Value) {
	r := find_relation(cat, text_of(field(body, "relation"), "schemaname"), text_of(field(body, "relation"), "relname"))
	if r == nil do return
	rule := Rule{name = text_of(body, "rulename"), instead = flag_of(body, "instead"), actions = as_list(field(body, "actions"))}
	switch text_of(body, "event") {
	case "CMD_INSERT": rule.event = TRIGGER_INSERT
	case "CMD_UPDATE": rule.event = TRIGGER_UPDATE
	case "CMD_DELETE": rule.event = TRIGGER_DELETE
	case: return
	}
	calls := make([dynamic]string)
	collect_calls(cat, field(body, "whereClause"), &calls, 0)
	rule.calls = calls[:]
	for i := len(r.rules) - 1; i >= 0; i -= 1 do if r.rules[i].name == rule.name do ordered_remove(&r.rules, i)
	append(&r.rules, rule)
	cat.runs_code = true
}
