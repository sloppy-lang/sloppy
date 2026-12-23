package sloppy

// Turns `db.sql { ... }` into ordinary Sloppy. The analyzer in ../sql works out what a query takes and returns,
// and each query becomes a generated function with that signature. Everything after this, including the type
// checker, ownership and lowering, sees plain code, and `${...}` values are checked as plain arguments.

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

import sql "../sql"

PRELUDE_SQL := #load("prelude_sql.slop", string)
PRELUDE_PG := #load("prelude_pg.slop", string)
PRELUDE_SQLITE := #load("prelude_sqlite.slop", string)
PRELUDE_ENGINE := #load("prelude_engine.slop", string)
// Added to the two above, like a library's `with`, only in a program that imports `otel`.
PRELUDE_SQL_OTEL := #load("prelude_sql_otel.slop", string)
PRELUDE_ENGINE_OTEL := #load("prelude_engine_otel.slop", string)
// Added to SQLite's, in the same way, only in a program that imports `notify`: its `Db.transaction` hands over what was published once it has committed.
PRELUDE_SQLITE_NOTIFY := #load("prelude_sqlite_notify.slop", string)
// Added to PostgreSQL's, last, only in a program that names a constraint: what `db.verifyConstraints()` compares with the database.
PRELUDE_PG_CONSTRAINTS := #load("prelude_pg_constraints.slop", string)
// Added to PostgreSQL's after everything, so no line above it moves: those lines are in a program's panics, and a program's binary
// stays as it was. The error's state, with 23001 as 23503, for telling a statement's violations apart: see `write_run`.
PRELUDE_PG_VIOLATION :: "\nextern \"sloppy_pg.h\" checked {\n  fn sl_db_error_violation_state(db: Db): string\n}\n"

// How many parameters a query can send, as a connection has room for that many: `SL_PG_MAX_PARAMS` and `SL_SQLITE_MAX_PARAMS` in the runtime.
SQL_MAX_PARAMS :: 256

// One database a package's queries can run on: `Db`, from its unnamed schemas, or one named by its `schema`, which is its own type.
Database :: struct {
	name:    string, // "Db", or `Orders`
	engine:  string,
	schemas: [dynamic]Sql_Schema,
	// A database named by another package this one imports: its schema and its type are that package's.
	from:      ^Package,
	info:      ^Named_Info,
	key:       string, // the key its errors are kept under: its name, or `shop.Orders` for one from elsewhere
	owner:     string, // what generated code declares its query methods on; for one from elsewhere, a stand-in for its type
	qualifier: string, // what generated code here calls the package it's from, such as `$sqlpkg1.`, a name no file imports it by
	enum_tag:  string, // and what its enums' helpers here have in their names, so they don't clash with this package's own
}

// What a package's databases share, as one file's types: rows of the same shape are one type, and so are enums of the same name.
@(private = "file")
Lower_Shared :: struct {
	verify_nothing: [dynamic]string, // the databases whose `verifyConstraints` has nothing to compare
	types:     strings.Builder,
	rows:      map[string]string, // a row's shape to the type generated for it
	row_names: map[string]int, // the names rows have, and the names of the program's own types, which they can't have
	enums:     map[string]string, // enums whose code is generated, to their labels
	enum_from: map[string]string, // and which database they came from
	bound:     map[int]bool, // a `column` that found its table in a database, by where it's written
	json_used: bool, // `import std/json` and the helpers for reading it, which only a query that reads JSON needs
	set_helpers: bool, // what `set ${patch}` calls, which only such a query needs
	json_set_helpers: [sql.Dialect]bool, // and for a change of a record inside it, into a column of JSON, on each engine
	clears:    map[string]string, // a type to the function that turns a `NestedChange`'s `Clear` into a change that sets it to `None`
	made_for:  map[string]^Sql_Query, // what's made for a `set ${...}` that checking settles, by the name of each function, to the query it's for
	// For `sloppy lint`: what's found of a type with a rule and a column a parameter of it is written to, on one database, by `writes_fit_rules`.
	rules_said: map[string]Column_Rule_Said,
}

@(private = "file")
Lower :: struct {
	file:     ^Source_File,
	ast:      ^File_AST,
	cat:      ^sql.Catalog,
	bindings: map[string]string, // "public.users.id" to `UserId`
	out:      strings.Builder,
	decls:    strings.Builder, // helpers, which may be needed in the middle of writing a function
	shared:   ^Lower_Shared,
	elements: map[string]string, // an array element's decoder
	first_query: int, // the statement number this database's queries start after
	engine:   sql.Dialect,
	sqlite:   ^sql.Sqlite, // the real thing, with the migrations run on it
	migrations: [dynamic]string,
	db:       ^Database,
	index:    int, // which of the package's databases, for the names of its helpers
	methods:  bool, // a query is a method of each database, since there's more than one, or one is from another package
	types_ast: ^File_AST, // where the types its bindings name are declared: the other package, for one from elsewhere
	private:  map[string]string, // a column bound to a type its package keeps private, which a query here can't return
	query:    ^Sql_Query, // being lowered, for errors about what it uses
	json_readers: map[string]string, // a shape of JSON, and where it is in a column, to the function that reads it
	fitting:  Field, // the column being fitted to where it goes, for errors about it: see `report_fit`
	pairs:    [dynamic]Sql_Pair, // `column orders.total: Money`, two columns a row reads as one value
	spreads:  map[int]Sql_Spread, // in the query being lowered: a `${m}` sent as a pair's parameters, by the first of them, 0-based
	money_pairs: [dynamic]sql.Money_Pair, // those of them that are an amount and a `Currency`, whose use in a query money's rules check
	currencies: [dynamic]string, // every column bound to `Currency`, as `public.orders.total_currency`
	zones:    [dynamic]string, // and to `TimeZone`
	// Array columns whose `column` line says none of their elements is NULL, as `column posts.tags: List<string>` does, by origin, to that line
	// as it's shown in what a row that breaks it fails with.
	stated:   map[string]string,
	stated_origins: [dynamic]string,
	// In the query being lowered: the array parameters that take a `List<T?>` as well as a `List<T>`, as they're written to a column whose
	// elements can be NULL. See `takes_items`.
	items:    []bool,
	// Columns bound to a library's type whose `$toColumnInt` gives a `Result`, as a zone with no key can't be written: by origin.
	form_can_fail: map[string]bool,
	library_parts: []^Library_Part, // what libraries make in the database that its schema names, as `money_currency`
	library_scripts: []Library_Script, // and each library's script of them, which `db.migrate()` runs first
	// For `sloppy lint`: where each `column` line binding a type with a rule is, by the column it binds; the column a foreign key takes its type
	// from, by the column the key is on; and each script the catalog has read, by its number there.
	bound_at: map[string]Pos_Range,
	bound_through: map[string]string,
	scripts: map[int]Schema_Script,
	name_scripts: [dynamic]Name_Script, // the migrations, for where a constraint a program names was made
	name_checks:  []^Sql_Name, // and on PostgreSQL those `db.verifyConstraints()` compares with the database, which `db.migrate()` calls
}

@(private = "file")
Pos_Range :: struct {
	pos: Pos,
	end: int,
}

// What `sloppy lint` says of a query, which is known when it's lowered, and said only if a lint is asked for.
Sql_Lint :: struct {
	file:    ^Source_File,
	pos:     Pos,
	end:     int,
	message: string,
	help:    string,
	rule:    string,
	related: []Related,
	// Said for the first of these with the same `once`, if it isn't "". With more than one database, the query's number and the database it
	// was lowered against, as it's lowered against each and said only for the one it's on.
	once:    string,
	query:   int,
	db:      string,
}

// `column orders.total: Money`: columns that a row reads into one value, and that `${m}` writes, one parameter each. A record's parts are its fields,
// and a type that says `$fromColumns`, as `ZonedDateTime` does, has that function's parameters as its parts, and `$toColumns` to take one apart.
@(private = "file")
Sql_Pair :: struct {
	name:     string, // `total`, what a row's field is called
	relation: string, // `public.orders`
	type:     string, // as generated code names it, as `$sqlmoney.Money`
	shown:    string, // as the binding wrote it, for errors
	parts:    []Sql_Pair_Part,
	by_columns: bool, // made by `$fromColumns`, rather than as a record
	ruled:    bool, // a record with a rule, which each row is asked
}

@(private = "file")
Sql_Pair_Part :: struct {
	name:   string, // `amount`
	column: string, // `total_amount`
	origin: string, // `public.orders.total_amount`
}

// `${m}` where a pair goes, sent as a parameter for each of its parts, in the order the query names their columns.
@(private = "file")
Sql_Spread :: struct {
	pair:  int, // in `Lower.pairs`
	order: []int, // the part each parameter is, from the first
}

// `DbError` and the violation types are one thing in a program, and so is each engine's `Db`, so a library can take its caller's connection
// and join its transaction. So what a program's SQL needs is decided before any package is checked: whether there's any, and which engines. A
// package gets its schema and generated functions from `lower_sql`, and shares the rest, which is checked once as its own package, with
// another package for each engine's `Db`.
scan_for_sql :: proc(root: ^Source_File) {
	Scan :: struct {
		seen: map[string]bool,
		used: bool,
		named: bool, // a constraint, as `Db.sql { unique users (email) }`
		engines: map[string]bool,
	}
	visit :: proc(scan: ^Scan, file: ^Source_File, project: ^Project) -> ^File_AST {
		// Kept, with its parse errors, for when it's checked, so it's read and parsed once.
		check_source_is_text(file)
		ast := parse_file(file)
		if len(ast.sql.schemas) > 0 || len(ast.sql.queries) > 0 do scan.used = true
		if len(ast.sql.names) > 0 do scan.named = true
		if len(ast.sql.schemas) > 0 {
			if c.sql_engine == "" do c.sql_engine = engine_of(ast)
			scan.engines[engine_of(ast)] = true
			for schema in ast.sql.schemas do scan.engines[schema.engine == "sqlite" ? "sqlite" : "postgres"] = true
		}
		for d in ast.imports {
			if lib := std_library(d.path); lib != nil {
				if lib.sqlite != "" || lib.postgres != "" do scan.used = true
				if lib.sqlite == "" && lib.postgres != "" do scan.engines["postgres"] = true
				c.libraries_imported[lib.name] = true
				continue
			}
			// Nothing else under `std/` is a package: `resolve_imports` says so.
			if d.path == "std" || strings.has_prefix(d.path, STD) do continue
			dir, owner := import_dir(project, d.path)
			if dir == "" do continue
			paths := slop_files_in(dir)
			real, err := absolute_path(dir, context.allocator)
			if err != nil do real = dir
			if len(ast.sql.names) > 0 {
				listed := make([dynamic]string)
				for each in d.names do append(&listed, each.name)
				if ast not_in c.scanned_imports do c.scanned_imports[ast] = make([dynamic]Scanned_Import)
				append(&c.scanned_imports[ast], Scanned_Import{d.alias != "" ? d.alias : d.path[strings.last_index_byte(d.path, '/') + 1:], listed[:], real})
			}
			if real in scan.seen do continue
			scan.seen[real] = true
			file := load_files(dir, paths)
			c.parsed[real] = {file, visit(scan, file, owner)}
		}
		return ast
	}
	scan: Scan
	if c.root.dir != "" do scan.seen[c.root.dir] = true
	c.root.ast = visit(&scan, root, c.project)
	if !scan.used do return
	// A library with SQL that isn't for one engine follows the program's first `schema`.
	if c.sql_engine == "" do c.sql_engine = "postgres"
	scan.engines[c.sql_engine] = true

	source := new(Source_File)
	source.path = "<sql prelude>"
	source.internal = true
	traced := c.libraries_imported["otel"]
	notified := c.libraries_imported["notify"]
	source.text = traced ? strings.concatenate({PRELUDE_SQL, PRELUDE_SQL_OTEL}) : PRELUDE_SQL
	c.sql_pkg = new_package(source, "<sql>")
	c.sql_pkg.name = "sql"
	check_package(c.sql_pkg)
	for engine in ([]string{"postgres", "sqlite"}) {
		if !scan.engines[engine] do continue
		sqlite := engine == "sqlite"
		text, _ := strings.replace_all(PRELUDE_ENGINE, "ENGINE_LINK", sqlite ? "pkg:sqlite3" : "pkg:libpq", context.temp_allocator)
		text, _ = strings.replace_all(text, "ENGINE_HEADER", sqlite ? "sloppy_sqlite.h" : "sloppy_pg.h", context.temp_allocator)
		text, _ = strings.replace_all(text, "ENGINE_DB", sqlite ? "SlSqliteDb" : "SlPgDb", context.temp_allocator)
		text, _ = strings.replace_all(text, "ENGINE_ROWS", sqlite ? "SlSqliteRows" : "SlPgRows", context.temp_allocator)
		// Each engine's C has its own names, so a program can have both.
		text, _ = strings.replace_all(strings.concatenate({text, sqlite ? PRELUDE_SQLITE : PRELUDE_PG, traced ? PRELUDE_ENGINE_OTEL : "", sqlite && notified ? PRELUDE_SQLITE_NOTIFY : "", !sqlite && scan.named ? PRELUDE_PG_CONSTRAINTS : "", sqlite ? "" : PRELUDE_PG_VIOLATION}, context.temp_allocator), "sl_db_", engine_c_prefix(engine))
		text, _ = strings.replace_all(text, "ENGINE_SYSTEM", sqlite ? "sqlite" : "postgresql")
		text, _ = strings.replace_all(text, "$DBX_", engine_helper_prefix(engine))
		engine_source := new(Source_File)
		engine_source.path = fmt.aprintf("<sql %s>", engine)
		engine_source.internal = true
		engine_source.text = text
		pkg := new_package(engine_source, fmt.aprintf("<sql %s>", engine))
		pkg.name = "sql"
		pkg.engine = engine
		c.sql_engines[engine] = pkg
		check_package(pkg)
	}
}

engine_c_prefix :: proc(engine: string) -> string {
	return engine == "sqlite" ? "sl_sqlite_" : "sl_pg_"
}

// And its own helpers, such as `__pgError`, so a package with a database on each engine can name both.
engine_helper_prefix :: proc(engine: string) -> string {
	return engine == "sqlite" ? "$sqlite" : "$pg"
}

// The engine a package's `Db` and queries are for: its own `schema`'s, or the program's only one. Nil in a package that has neither, in a program with both.
engine_pkg :: proc() -> ^Package {
	if c.pkg.engine != "" do return c.sql_engines[c.pkg.engine]
	if c.pkg.ast != nil && len(c.pkg.ast.sql.schemas) > 0 do return c.sql_engines[engine_of(c.pkg.ast)]
	if len(c.sql_engines) == 1 {
		for _, pkg in c.sql_engines do return pkg
	}
	return nil
}

// The engine a package's own `schema`s give its `Db`: from those without a name, or else the first one. No engine word means PostgreSQL.
engine_of :: proc(ast: ^File_AST) -> string {
	unnamed := false
	for schema in ast.sql.schemas {
		if schema.name != "" do continue
		unnamed = true
		if schema.engine == "sqlite" do return "sqlite"
	}
	if !unnamed && len(ast.sql.schemas) > 0 && ast.sql.schemas[0].engine == "sqlite" do return "sqlite"
	return "postgres"
}

// A library with SQL has a file per engine: this returns its source with the one this program uses.
library_source :: proc(lib: ^Library) -> string {
	b := strings.builder_make()
	strings.write_string(&b, lib.slop)
	if lib.sqlite != "" || lib.postgres != "" do strings.write_string(&b, c.sql_engine == "sqlite" && lib.sqlite != "" ? lib.sqlite : lib.postgres)
	if lib.beside_sqlite != "" && c.sql_engine == "sqlite" do strings.write_string(&b, lib.beside_sqlite)
	else if lib.beside_postgres != "" && c.sql_engines["postgres"] != nil do strings.write_string(&b, lib.beside_postgres)
	for each, i in lib.with {
		if c.libraries_imported[each.library] {
			strings.write_string(&b, each.slop)
			continue
		}
		// A part left out still takes up its room, as blanks, if a later part is kept, since an editor finds things by their offset in the whole.
		for later in lib.with[i + 1:] {
			if !c.libraries_imported[later.library] do continue
			for char in transmute([]u8)each.slop do strings.write_byte(&b, char == '\n' ? '\n' : ' ')
			break
		}
	}
	return strings.to_string(b)
}

lower_sql :: proc(file: ^Source_File, ast: ^File_AST) {
	before := enter_phase(.Lower)
	defer enter_phase(before)
	if len(ast.sql.queries) == 0 && len(ast.sql.schemas) == 0 {
		// `Db.sql { unique ... }` with neither: it can only be on another package's `pub schema`, and nothing else is generated.
		if len(ast.sql.names) > 0 do resolve_imported_names(file, ast, nil)
		return
	}
	defer column_rule_done()
	own := len(ast.sql.schemas) > 0 ? engine_of(ast) : c.sql_engine
	c.pkg.engine = own
	// Schemas with the same name make one database, on one engine.
	databases := make([dynamic]^Database)
	for schema in ast.sql.schemas {
		name := schema.name != "" ? schema.name : "Db"
		engine := schema.engine == "sqlite" ? "sqlite" : "postgres"
		db: ^Database
		for each in databases do if each.name == name do db = each
		if db == nil {
			db = new(Database)
			db.name, db.engine = name, engine
			append(&databases, db)
		} else if db.engine != engine {
			what := name == "Db" ? "this package's other `schema` without a name" : fmt.tprintf("the other `schema %s`", name)
			// `schema Stats sqlite`, up to its SQL or its path.
			head := file.text[schema.pos.offset:min(schema.end, len(file.text))]
			if cut := strings.index_any(head, "{\""); cut > 0 do head = strings.trim_right_space(head[:cut])
			d := report(file, schema.pos, schema.pos.offset + len(head), fmt.tprintf("%s says `%s`, and one database is on one engine", what, db.engine == "sqlite" ? "sqlite" : "postgres"), db.engine == "sqlite" ? "Write `sqlite` here as well, or give this one a name of its own." : "Take `sqlite` out, or give this one a name of its own.")
			other := db.schemas[0].pos
			relate(d, other, other.offset + len("schema"), "the other one is here")
			continue
		}
		append(&db.schemas, schema)
	}
	// `Db` goes first, so a package with both `Db` and named databases still has its queries' plain functions on `Db` where it can.
	slice.stable_sort_by(databases[:], proc(a, b: ^Database) -> bool { return a.name == "Db" && b.name != "Db" })
	// A package with queries and no schema has its program's `Db`.
	if len(databases) == 0 {
		db := new(Database)
		db.name, db.engine = "Db", own
		append(&databases, db)
	}
	for db in databases do db.key, db.owner = db.name, db.name
	// And each public one named by a package this imports: a query here can run on it, checked against that package's schema.
	imported := false
	if len(ast.sql.queries) > 0 && c.pkg.lib == nil {
		seen := make(map[^Package]bool, context.temp_allocator)
		for imports in c.pkg.imports {
			for q in imports.qualified {
				from := q.pkg
				if from.failed || from == c.pkg || seen[from] do continue
				seen[from] = true
				for name in from.sql_public {
					info := from.types[name]
					if info == nil || info.database == nil do continue
					k := len(c.pkg.sql_qualifiers) + 1
					qualifier := fmt.aprintf("$sqlpkg%d", k)
					c.pkg.sql_qualifiers[qualifier] = from
					db := new(Database)
					db.name, db.from, db.info = name, from, info
					db.engine = from.sql_catalogs[name].dialect == .SQLite ? "sqlite" : "postgres"
					db.key = database_key(from, name)
					db.owner = fmt.aprintf("$SqlDb%d", k)
					db.qualifier = strings.concatenate({qualifier, "."})
					db.enum_tag = fmt.aprintf("q%d_", k)
					c.pkg.foreign_owners[db.owner] = info
					append(&databases, db)
					imported = true
				}
			}
		}
	}
	for db in databases {
		append(&c.pkg.databases, db.from != nil ? fmt.aprintf("%s.%s", db.from.name, db.name) : db.name)
		if !slice.contains(c.pkg.db_engines[:], db.engine) do append(&c.pkg.db_engines, db.engine)
	}

	shared := new(Lower_Shared)
	shared.types = strings.builder_make()
	// A row's type is named for its columns, so one of the program's own types can have the name it would get, which it then doesn't.
	for d in ast.types do shared.row_names[d.name] = 1
	text := strings.builder_make()
	methods := len(databases) > 1 || imported
	for db, index in databases {
		engine := db.engine == "sqlite" ? sql.Dialect.SQLite : sql.Dialect.Postgres
		l := Lower {
			file   = file,
			ast    = ast,
			cat    = sql.load_builtin(engine),
			out    = strings.builder_make(),
			decls  = strings.builder_make(),
			shared = shared,
			engine = engine,
			first_query = c.sql_queries,
			db     = db,
			index  = index,
			methods = methods,
			types_ast = ast,
			fitting = Field{location = -1},
		}
		// A statement is prepared once per connection, by its number, and a connection is shared across packages and a package's databases.
		c.sql_queries += len(ast.sql.queries)
		if engine == .SQLite do l.sqlite = sql.sqlite_open()
		defer if l.sqlite != nil do sql.sqlite_close(l.sqlite)
		if collecting_sql_facts && c.pkg == c.root && len(db.schemas) > 0 do l.cat.declarations = new(sql.Declarations)
		schemas_ok := db.from != nil || load_schemas(&l)
		if engine == .SQLite && db.from == nil && schemas_ok {
			sql.sqlite_fill_catalog(l.sqlite, l.cat)
			// A query is changed before it's sent, as `edit_for_decimals` does, and a view's is run as it's written.
			for view in l.cat.decimal_views {
				// At its name, in the inline schema that makes it, or at the last `schema`.
				schema := db.schemas[len(db.schemas) - 1]
				at := -1
				for each in db.schemas {
					if each.path != "" do continue
					if found := sql.word_in(each.text, view); found >= 0 {
						schema, at = each, found
						break
					}
				}
				report_in_schema(&l, schema, sql.Error{at, fmt.aprintf("SQLite runs the view `%s` as written, which gets a `Decimal` wrong: it adds floats, and orders and compares text a character at a time", view), "In the view, write `decimal_sum(x)` for `sum(x)`, `collate decimal` after what's ordered or grouped by, numbers as text such as `'12.50'`, and `decimal_add`, `decimal_sub`, `decimal_mul` or `decimal_cmp` for arithmetic and comparisons."})
			}
		}
		if engine == .SQLite && sql.has_decimal_column(db.from != nil ? db.from.sql_catalogs[db.name] : l.cat) do c.sqlite_decimal = true
		// `Db.sql { unique users (email) }`, against the schema as it is after every migration.
		if db.from == nil && len(ast.sql.names) > 0 && len(db.schemas) > 0 {
			if schemas_ok do l.name_checks = resolve_names(file, ast, databases[:], db, engine, l.cat, l.sqlite, l.name_scripts[:])
			else do for n in ast.sql.names {
				// The schema's errors are said; a name on it is left unchecked rather than said wrong.
				from, name, ok := receiver_database(file, n, databases[:])
				if !ok || from != nil || name != db.name || n.resolved do continue
				n.resolved, n.failed = true, true
				n.value.v = Ident{"<error>"}
			}
		}
		// On PostgreSQL, what other packages name on a `pub schema` is compared too, by `migrate` and `verifyConstraints`, which are this
		// package's. Every package is parsed before any is checked, so they're all known here; each is said, if it's wrong, where it's written.
		if db.from == nil && engine == .Postgres && schemas_ok && is_public(db) {
			checks := make([dynamic]^Sql_Name)
			append(&checks, ..l.name_checks)
			for n in names_from_importers(db.name, l.cat, l.name_scripts[:]) {
				seen := false
				for each in checks do seen = seen || each.table_found == n.table_found && each.text == n.text
				if !seen do append(&checks, n)
			}
			l.name_checks = checks[:]
		}
		if db.from == nil do generate_migrate(&l)
		if db.from != nil {
			// Its schema is the other package's, as that package found it, and SQLite reruns that package's migrations.
			l.cat = db.from.sql_catalogs[db.name]
			l.types_ast = db.from.ast
			if l.sqlite != nil {
				for script in db.from.sql_migrations[db.name] do sql.sqlite_apply(l.sqlite, script)
			}
			for column, line in db.from.sql_stated[db.name] do l.stated[column] = line
			for column, type in db.from.sql_bindings[db.name] {
				// A library's type is the same here, through the same name for its package.
				if library_bound(type) {
					qualifier := type[:strings.index_byte(type, '.')]
					c.pkg.sql_qualifiers[qualifier] = db.from.sql_qualifiers[qualifier]
					l.bindings[column] = type
				} else if info := db.from.types[type]; info != nil && info.is_pub {
					l.bindings[column] = strings.concatenate({db.qualifier, type})
				} else {
					l.private[column] = type
				}
			}
		}
		if len(db.schemas) > 0 {
			c.pkg.sql_catalogs[db.name] = l.cat
			c.pkg.sql_migrations[db.name] = l.migrations[:]
			c.pkg.sql_name_scripts[db.name] = l.name_scripts[:]
			if len(l.library_scripts) > 0 {
				replayed := make([dynamic]string)
				for each in l.library_scripts do append(&replayed, each.script)
				append(&replayed, ..l.migrations[:])
				c.pkg.sql_migrations[db.name] = replayed[:]
				c.pkg.sql_library[db.name] = l.library_parts
			}
			for schema in db.schemas do if schema.is_pub && !slice.contains(c.pkg.sql_public[:], db.name) do append(&c.pkg.sql_public, db.name)
		}
		if db.name != "Db" && db.from == nil do generate_database(&l)
		if db.from == nil {
			resolve_bindings(&l, databases[:])
			c.pkg.sql_bindings[db.name] = l.bindings
			c.pkg.sql_stated[db.name] = l.stated
		}
		for column in l.stated do append(&l.stated_origins, column)
		for column, type in l.bindings {
			if type == "$sqlmoney.Currency" do append(&l.currencies, column)
			if type == "$sqltime.TimeZone" do append(&l.zones, column)
		}
		// A schema's enums are types a program can name, whether or not a query uses them yet. One from elsewhere has them in its own package.
		enum_names := make([dynamic]string, context.temp_allocator)
		for name, info in l.cat.types {
			if info.kind == 'e' && db.from == nil do append(&enum_names, name)
		}
		slice.sort(enum_names[:])
		for name in enum_names do ensure_enum(&l, l.cat.types[name])
		for q in ast.sql.queries {
			before := len(file.diagnostics)
			if schemas_ok && !q.broken do lower_query(&l, q)
			failed := !schemas_ok || q.broken || len(file.diagnostics) > before
			if !methods {
				// A query with a mistake has no type to return, and that shouldn't cause more errors downstream.
				if failed do q.call.v = Ident{"<error>"}
				continue
			}
			// With more than one database, a query's errors are only reported if it's run on the database they apply to.
			name := fmt.aprintf("$sql_%d", q.id)
			if name not_in c.pkg.sql_failures do c.pkg.sql_failures[name] = make(map[string][]Diagnostic)
			failures := &c.pkg.sql_failures[name]
			if len(file.diagnostics) > before {
				failures[db.key] = slice.clone(file.diagnostics[before:])
				resize(&file.diagnostics, before)
			} else if !schemas_ok || q.broken {
				failures[db.key] = {}
			}
		}
		strings.write_string(&text, engine_names(strings.concatenate({strings.to_string(l.decls), strings.to_string(l.out)}), db.engine))
	}
	if len(ast.sql.names) > 0 do resolve_imported_names(file, ast, databases[:])
	// Last, so that what's generated before it keeps the lines it had.
	for name in shared.verify_nothing do fmt.sbprintf(&text, "pub fn %s.verifyConstraints(self): Result<void, DbError> {{ return Ok() }}\n", name)
	// Each query becomes a method, `db.$sql_1(...)`, so the receiver's type picks the database's function.
	if methods {
		for q in ast.sql.queries {
			call, is_call := &q.call.v.(Call)
			if !is_call || len(call.args) == 0 do continue
			receiver := call.args[0].value
			callee := new(Expr)
			callee.pos, callee.end = call.callee.pos, call.callee.end
			callee.v = Field_Expr{base = receiver, name = fmt.aprintf("$sql_%d", q.id), name_pos = call.callee.pos, name_end = call.callee.end}
			call.callee = callee
			call.args = call.args[1:]
		}
	}
	merge_source(ast, databases[:], "<generated from SQL>", strings.concatenate({strings.to_string(shared.types), strings.to_string(text)}), shared.made_for)
}

// Renames `sl_db_` to the engine's own C prefix and `$DBX_` to its own helpers' prefix in generated code, but not inside its strings, which hold SQL that can say anything.
@(private = "file")
engine_names :: proc(text, engine: string) -> string {
	prefix, helpers := engine_c_prefix(engine), engine_helper_prefix(engine)
	b := strings.builder_make()
	in_string := false
	for i := 0; i < len(text); i += 1 {
		if in_string && text[i] == '\\' {
			strings.write_string(&b, text[i:min(i + 2, len(text))])
			i += 1
			continue
		}
		if text[i] == '"' do in_string = !in_string
		if !in_string && strings.has_prefix(text[i:], "sl_db_") {
			strings.write_string(&b, prefix)
			i += len("sl_db_") - 1
			continue
		}
		if !in_string && strings.has_prefix(text[i:], "$DBX_") {
			strings.write_string(&b, helpers)
			i += len("$DBX_") - 1
			continue
		}
		strings.write_byte(&b, text[i])
	}
	return strings.to_string(b)
}

@(private = "file")
merge_source :: proc(ast: ^File_AST, databases: []^Database, path, text: string, made_for: map[string]^Sql_Query) {
	source := new(Source_File)
	source.path, source.text, source.made = path, text, true
	parsed := parse_file(source)
	// What a query names is checked before its code is written, so this is the compiler's mistake. It's an error at the first query, and not a
	// panic, as a program can reach it and the LSP checks as it's typed: what parsed is merged, as a program's own broken file is.
	if len(source.diagnostics) > 0 {
		pos, end := Pos{}, 0
		if len(ast.sql.queries) > 0 do pos, end = ast.sql.queries[0].pos, ast.sql.queries[0].end
		first := source.diagnostics[0]
		report(c.file, pos, end, fmt.tprintf("the code Sloppy writes for this file's SQL doesn't parse, which is Sloppy's mistake: %s", first.message), "Please report it with the query. Renaming a column with `as` may get around it.")
	}
	for d in parsed.types do d.is_generated = true
	for d in parsed.fns do d.is_generated = d.owner == "Db"
	// A database's type sits where its first `schema` names it, and is public if any of its `schema`s is.
	for db in databases {
		if db.name == "Db" do continue
		for d in parsed.types {
			if db.from != nil do break
			if d.name != db.name do continue
			first := db.schemas[0]
			d.is_generated = false
			d.database = db.engine
			d.pos, d.end = first.name_pos, first.name_pos.offset + len(db.name)
			for schema in db.schemas do d.is_pub = d.is_pub || schema.is_pub
		}
		for d in parsed.fns do if d.owner == db.owner do d.is_generated = true
	}
	// Positions in this text mean nothing to anyone, so a panic in one of these points at its query.
	// Each query's names, spelled once. A later query with the same name wins, as it did when each was compared in turn.
	query_of := make(map[string]^Sql_Query, 3 * len(ast.sql.queries), context.temp_allocator)
	for q in ast.sql.queries {
		name := fmt.tprintf("$sql_%d", q.id)
		query_of[name], query_of[fmt.tprintf("%s_all", name)], query_of[fmt.tprintf("%s_some", name)] = q, q, q
	}
	for d in parsed.fns {
		if q, named := query_of[d.name]; named do d.written_at = &q.pos
	}
	for d in parsed.fns {
		if q, made := made_for[d.name]; made do d.written_at = &q.pos
	}
	note_merged_source(parsed, source)
	append(&ast.types, ..parsed.types[:])
	append(&ast.fns, ..parsed.fns[:])
	append(&ast.includes, ..parsed.includes[:])
	append(&ast.links, ..parsed.links[:])
}

// `db.migrate()`: a program carries its migrations and brings any database it's given up to date. So does each library with a `schema`, since
// each records its own under its own name: its import path, or empty for the program, so a program's file doesn't change name under it. Only
// the program's own migrations were once counted in SQLite's `user_version`, so only it adopts that.
@(private = "file")
generate_migrate :: proc(l: ^Lower) {
	key := c.pkg == c.root ? "" : package_key(c.pkg)
	// Capture the ledger arguments here. sql_migrations also contains the
	// library scripts for replay, but they don't take an application number.
	facts := l.cat.declarations
	if facts != nil do facts.ledger_package = key
	adopt := c.pkg == c.root && l.engine == .SQLite
	fmt.sbprintf(&l.decls, "pub fn %s.migrate(self): Result<void, DbError> {{\n", l.db.name)
	// The constraints the program names are compared with the database's once the migrations are in, before they're committed.
	checked := len(l.name_checks) > 0
	// What libraries make that the schema names goes first, in the same transaction, as the schema's migrations can name it.
	if len(l.library_scripts) > 0 || checked {
		strings.write_string(&l.decls, "  return self.transaction(() => {\n")
		for each in l.library_scripts {
			library := strings.concatenate({STD, each.library})
			if facts != nil do append(&facts.libraries, [2]string{library, each.checksum})
			fmt.sbprintf(&l.decls, "    try $DBX_Library(self, %s, %s, %s, \"%s\")\n", quoted(library), quoted(l.db.name), quoted(each.script), each.checksum)
		}
	}
	fmt.sbprintf(&l.decls, "  %s$DBX_Migrate(self, %s, %s, [", checked ? "  try " : "return ", quoted(key), quoted(l.db.name))
	for script, i in l.migrations {
		if i > 0 do strings.write_string(&l.decls, ", ")
		strings.write_string(&l.decls, quoted(script))
	}
	strings.write_string(&l.decls, "], [")
	for script, i in l.migrations {
		if i > 0 do strings.write_string(&l.decls, ", ")
		checksum := migration_checksum(script)
		if facts != nil do append(&facts.checksums, checksum)
		fmt.sbprintf(&l.decls, "\"%s\"", checksum)
	}
	fmt.sbprintf(&l.decls, "], %s)\n", adopt ? "true" : "false")
	if checked do strings.write_string(&l.decls, "    return self.verifyConstraints()\n")
	if len(l.library_scripts) > 0 || checked do strings.write_string(&l.decls, "  })\n")
	strings.write_string(&l.decls, "}\n\n")
	// And on their own, as on a database that was migrated by another program. With nothing to compare, as on SQLite, whose names are
	// checked against the schema when the program is built, it does nothing, so a program can call it whatever it names; a function that's
	// never called isn't in the program.
	if !checked {
		append(&l.shared.verify_nothing, l.db.name)
		return
	}
	c.sql_queries += 1
	list :: proc(b: ^strings.Builder, names: []^Sql_Name, each: proc(n: ^Sql_Name) -> string) {
		strings.write_string(b, "[")
		for n, i in names do fmt.sbprintf(b, "%s%s", i > 0 ? ", " : "", each(n))
		strings.write_string(b, "]")
	}
	// PostgreSQL's array literals, as literals of the program, so nothing builds them when it runs.
	array :: proc(names: []^Sql_Name, each: proc(n: ^Sql_Name) -> string) -> string {
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, "{")
		for n, i in names {
			if i > 0 do strings.write_string(&b, ",")
			strings.write_byte(&b, '"')
			for ch in transmute([]byte)each(n) {
				if ch == '"' || ch == '\\' do strings.write_byte(&b, '\\')
				strings.write_byte(&b, ch)
			}
			strings.write_byte(&b, '"')
		}
		strings.write_string(&b, "}")
		return quoted(strings.to_string(b))
	}
	fmt.sbprintf(&l.decls, "pub fn %s.verifyConstraints(self): Result<void, DbError> {{\n  return $DBX_Constraints(self, %d, %s, %s, %s, ", l.db.name, c.sql_queries,
		array(l.name_checks, proc(n: ^Sql_Name) -> string {return n.table_found}),
		array(l.name_checks, proc(n: ^Sql_Name) -> string {return n.text}),
		array(l.name_checks, proc(n: ^Sql_Name) -> string {return n.columns_compared ? "t" : "f"}))
	list(&l.decls, l.name_checks, proc(n: ^Sql_Name) -> string {return quoted(fmt.tprintf("`%s` is `%s` on `%s`", n.shown, n.text, n.table_found))})
	strings.write_string(&l.decls, ", ")
	// What the query says the database has, if it matches.
	list(&l.decls, l.name_checks, proc(n: ^Sql_Name) -> string {
		kind: string
		switch n.kind {
		case .Primary_Key: kind = "a primary key"
		case .Unique: kind = "a unique key"
		case .Foreign_Key: kind = "a foreign key"
		case .Check: kind = "a check"
		}
		if !n.columns_compared do return quoted(kind)
		return quoted(fmt.tprintf("%s on (%s)", kind, strings.join(n.columns_found, ", ", context.temp_allocator)))
	})
	strings.write_string(&l.decls, ")\n}\n\n")
}

// A checksum that tells whether a migration changed since a database ran it. Line endings don't count, so a Windows checkout doesn't look like a change.
migration_checksum :: proc(script: string) -> string {
	h: u64 = 0xcbf29ce484222325
	for i in 0 ..< len(script) {
		if script[i] == '\r' && i + 1 < len(script) && script[i + 1] == '\n' do continue
		h = (h ~ u64(script[i])) * 0x100000001b3
	}
	return fmt.aprintf("%016x", h)
}

// `schema Orders "db/orders"` is its own type: its engine's `Db` underneath, which it widens to, and it connects as a `Db` does.
@(private = "file")
generate_database :: proc(l: ^Lower) {
	name := l.db.name
	fmt.sbprintf(&l.decls, "pub opaque type %s(Db)\n\n", name)
	if l.engine == .SQLite {
		fmt.sbprintf(&l.decls, "pub fn %s.open(path: string, statementTimeout: Duration? = None, lockTimeout: Duration? = None, wal: bool = true): Result<%s, DbError> {{\n  return Ok(%s(try $DBX_Open(path, statementTimeout, lockTimeout, wal)))\n}}\n\n", name, name, name)
		return
	}
	fmt.sbprintf(&l.decls, "pub fn %s.connect(\n  url: string,\n  statementTimeout: Duration? = None,\n  lockTimeout: Duration? = None,\n  idleInTransactionTimeout: Duration? = None,\n  applicationName: string? = None,\n  oauthToken: Redacted<string>? = None,\n  timeZone: string? = \"UTC\",\n): Result<%s, DbError> {{\n  return Ok(%s(try $DBX_Connect(url, statementTimeout, lockTimeout, idleInTransactionTimeout, applicationName, oauthToken: oauthToken, timeZone: timeZone)))\n}}\n\n", name, name, name)
}

// A position from a byte offset in the file, since the SQL parser only gives offsets.
pos_at :: proc(file: ^Source_File, offset: int) -> Pos {
	// When a directory's files are joined, lines count from the start of the file holding this.
	line, col, from := 1, 1, 0
	for part in file.parts {
		if part.start > offset do break
		from = part.start
	}
	for i in from ..< min(offset, len(file.text)) {
		if file.text[i] == '\n' {
			line += 1
			col = 1
		} else if file.text[i] & 0xC0 != 0x80 {
			col += 1
		}
	}
	return Pos{offset, i32(line), i32(col)}
}

// Where an offset into a query's SQL is in the file. Parameters are `${x}` in the file but `$1` in the text, so it's mapped back to where
// that was written.
@(private = "file")
query_source_offset :: proc(q: ^Sql_Query, offset: int) -> int {
	return literal_source_byte(q.body_offset, q.placeholders, 0, offset)
}

// Where a column of a query's result is named: `items` in `... as items`, `id` in `u.id`, or else the item of the select list that gives it,
// as a `*`. The whole query when nothing says.
@(private = "file")
column_place :: proc(l: ^Lower, q: ^Sql_Query, location: int, name: string) -> (Pos, int) {
	if location < 0 do return q.pos, q.end
	text := l.file.text
	limit := min(q.end, len(text))
	start := query_source_offset(q, location)
	word :: proc(b: u8) -> bool {return b == '_' || b == '$' || b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= 0x80}
	// The item goes up to a comma or a clause, outside brackets. What's named last in it is its name, as an `as` is at its end.
	named, named_end := -1, -1
	depth := 0
	stop := start
	scan: for stop < limit {
		c := text[stop]
		switch {
		case c == '\'':
			close := strings.index_byte(text[stop + 1:limit], '\'')
			stop = close < 0 ? limit : stop + close + 2
			continue
		case c == '$' && stop + 1 < limit && text[stop + 1] == '{':
			close := strings.index_byte(text[stop:limit], '}')
			stop = close < 0 ? limit : stop + close + 1
			continue
		case c == '(' || c == '[':
			depth += 1
		case c == ')' || c == ']':
			if depth == 0 do break scan
			depth -= 1
		case c == '}' || c == ';' || c == ',' && depth == 0:
			break scan
		case word(c):
			from := stop
			for stop < limit && word(text[stop]) do stop += 1
			w := text[from:stop]
			if depth == 0 && from > start {
				for clause in ([]string{"from", "where", "group", "order", "limit", "having", "window", "union", "intersect", "except", "into", "returning", "on"}) {
					if strings.equal_fold(w, clause) do break scan
				}
			}
			if strings.equal_fold(w, name) do named, named_end = from, stop
			continue
		}
		stop += 1
	}
	if named >= 0 do return pos_at(l.file, named), named_end
	end := stop
	for end > start && (text[end - 1] == ' ' || text[end - 1] == '\t' || text[end - 1] == '\n' || text[end - 1] == '\r') do end -= 1
	if line_end := strings.index_byte(text[start:end], '\n'); line_end >= 0 do end = start + line_end
	return pos_at(l.file, start), max(end, start + 1)
}

// Reports what's wrong with the column `l.fitting`, at where it's named.
@(private = "file")
report_fit :: proc(l: ^Lower, q: ^Sql_Query, message: string, help: string = "") {
	at, end := column_place(l, q, l.fitting.location, l.fitting.column)
	report(l.file, at, end, message, help)
}

// The type in `db.sql<User> { ... }`, or the query when it can't be found.
@(private = "file")
target_place :: proc(l: ^Lower, q: ^Sql_Query) -> (Pos, int) {
	before := l.file.text[max(q.pos.offset - 200, 0):q.pos.offset]
	if at := strings.last_index(before, fmt.tprintf("<%s>", q.target)); q.target != "" && at >= 0 {
		from := q.pos.offset - len(before) + at + 1
		return pos_at(l.file, from), from + len(q.target)
	}
	return q.pos, q.end
}

// Whether a query has `$1` written in it, which reading it has already said is written `${value}` here.
@(private = "file")
wrote_numbered_parameter :: proc(l: ^Lower, q: ^Sql_Query) -> bool {
	body := l.file.text[q.body_offset:min(q.end, len(l.file.text))]
	for i in 0 ..< max(len(body) - 1, 0) do if body[i] == '$' && body[i + 1] >= '0' && body[i + 1] <= '9' do return true
	return false
}

@(private = "file")
report_sql_error :: proc(l: ^Lower, q: ^Sql_Query, e: sql.Error) {
	at, end := sql_error_place(l, q, e.offset)
	report(l.file, at, end, with_sources(l, q, e.message), with_sources(l, q, e.help))
}

// What the analyzer says of a query, with each `${$1}` it writes for a parameter made the `${...}` the program wrote, as `${day}`. Followed by more, as
// in `${$1.startOfDay(zone)}`, a value that isn't a name or a field of one goes in brackets.
@(private = "file")
with_sources :: proc(l: ^Lower, q: ^Sql_Query, text: string) -> string {
	if !strings.contains(text, "${$") do return text
	b := strings.builder_make()
	i := 0
	for i < len(text) {
		if strings.has_prefix(text[i:], "${$") {
			j := i + 3
			for j < len(text) && text[j] >= '0' && text[j] <= '9' do j += 1
			number, _ := strconv.parse_int(text[i + 3:j])
			source := ""
			for ph in q.placeholders do if ph.number == number && ph.source_end - 1 <= len(l.file.text) {
				source = strings.trim_space(l.file.text[ph.source + 2:ph.source_end - 1])
				break
			}
			if source != "" {
				plain := true
				for ch in source do if !(ch == '_' || ch == '.' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9') do plain = false
				bracketed := !plain && j < len(text) && text[j] == '.'
				strings.write_string(&b, bracketed ? fmt.tprintf("${{(%s)", source) : fmt.tprintf("${{%s", source))
				i = j
				continue
			}
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

// Where in the file an offset in a query's SQL is, to the end of the word there, or the query's start if it has none.
@(private = "file")
sql_error_place :: proc(l: ^Lower, q: ^Sql_Query, offset: int) -> (Pos, int) {
	if offset < 0 do return q.pos, q.pos.offset + 1
	source := query_source_offset(q, offset)
	word_end := source
	for word_end < len(l.file.text) && word_end - source < 60 {
		c := l.file.text[word_end]
		if c == ' ' || c == '\n' || c == ',' || c == ')' || c == '\t' do break
		word_end += 1
	}
	return pos_at(l.file, source), max(word_end, source + 1)
}

// How far the SQL word at `at` goes: a name, a quoted name or a number whole, and anything else one character.
sql_word_end :: proc(text: string, at: int) -> int {
	if at >= len(text) do return at + 1
	word :: proc(b: u8) -> bool {return b == '_' || b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= 0x80}
	if text[at] == '"' {
		close := strings.index_byte(text[at + 1:], '"')
		if close >= 0 && !strings.contains(text[at:at + 1 + close], "\n") do return at + close + 2
	}
	end := at
	for end < len(text) && word(text[end]) do end += 1
	return max(end, at + 1)
}

// A mistake in an inline schema, at the word the database names, or at the schema when it names none.
@(private = "file")
report_in_schema :: proc(l: ^Lower, schema: Sql_Schema, e: sql.Error) {
	if e.offset < 0 {
		report(l.file, schema.pos, schema.pos.offset + len("schema"), e.message, e.help)
		return
	}
	at := pos_at(l.file, schema.body_offset + e.offset)
	report(l.file, at, sql_word_end(l.file.text, at.offset), e.message, e.help)
}

// A mistake in a migration is said in its file, at the word the database names, with the `schema` that reads it. One the database gives
// no place for is said at the `schema`, naming the file.
@(private = "file")
report_in_migration :: proc(l: ^Lower, schema: Sql_Schema, script, text: string, e: sql.Error) {
	if e.offset < 0 {
		report(l.file, schema.pos, schema.pos.offset + len("schema"), fmt.tprintf("in `%s`: %s", shown_path(script), e.message), e.help)
		return
	}
	file := file_with_mistakes(script, text)
	d := report(file, pos_of_offset(text, e.offset), sql_word_end(text, e.offset), e.message, e.help)
	relate(d, schema.pos, schema.end, "read by this schema", l.file)
}

// The path in `schema "db"`, or the whole `schema` if it can't be found.
@(private = "file")
schema_path_place :: proc(l: ^Lower, schema: Sql_Schema) -> (Pos, int) {
	text := l.file.text[schema.pos.offset:min(schema.end, len(l.file.text))]
	open := strings.index_byte(text, '"')
	if open < 0 do return schema.pos, schema.end
	close := strings.index_byte(text[open + 1:], '"')
	if close < 0 do return schema.pos, schema.end
	return pos_at(l.file, schema.pos.offset + open), schema.pos.offset + open + close + 2
}

// A migration as a schema has it: written in the `schema`, or a file it names.
@(private = "file")
Schema_Script :: struct {
	schema: Sql_Schema,
	path:   string, // "" for one written in the `schema`
	text:   string,
	refused: bool, // names a library's part it can't, which is said already, so it isn't run
}

@(private = "file")
load_schemas :: proc(l: ^Lower) -> bool {
	ok := true
	source_dir := path_is_dir(l.file.path) ? l.file.path : filepath.dir(l.file.path)
	decimals_seen := make(map[string]bool, context.temp_allocator)
	scripts := make([dynamic]Schema_Script, context.temp_allocator)
	for schema in l.db.schemas {
		if schema.path == "" {
			append(&scripts, Schema_Script{schema = schema, text = schema.text})
			continue
		}
		ok = read_schema_files(l, schema, source_dir, &scripts) && ok
	}
	texts := make([dynamic]string, context.temp_allocator)
	for s in scripts do append(&texts, s.text)
	if parts := library_parts_named(texts[:]); len(parts) > 0 do ok = apply_library_parts(l, parts, scripts[:]) && ok
	say :: proc(l: ^Lower, s: Schema_Script, e: sql.Error) {
		if s.path == "" do report_in_schema(l, s.schema, e)
		else do report_in_migration(l, s.schema, s.path, s.text, e)
	}
	for s in scripts {
		append(&l.migrations, s.text)
		append(&l.name_scripts, Name_Script{path = s.path, text = s.text, offset = s.path == "" ? s.schema.body_offset : 0})
		if s.refused do continue
		if l.engine == .SQLite {
			if e, failed := sql.sqlite_apply(l.sqlite, s.text).?; failed {
				say(l, s, e)
				ok = false
			}
			for e in sql.sqlite_decimal_mistakes(l.sqlite, s.text, &decimals_seen) do say(l, s, e)
			continue
		}
		for e in sql.apply_schema(l.cat, s.text) {
			say(l, s, e)
			ok = false
		}
		if linting do l.scripts[l.cat.scripts] = s
	}
	return ok
}

// What libraries make in the database that the schema names, as `money_currency`, made in the catalog ahead of the schema's own, and kept for
// `db.migrate()` to make ahead of its migrations. A schema can't make one of them itself, nor name one SQLite can't have.
@(private = "file")
apply_library_parts :: proc(l: ^Lower, parts: []^Library_Part, scripts: []Schema_Script) -> bool {
	ok := true
	for &s in scripts {
		at, object, library := library_object_made(s.text, parts)
		if at < 0 do continue
		help := fmt.tprintf("Take this out: a `references`, a `check` or a view that names `%s` is enough, and `db.migrate()` makes it before the schema's own migrations.", object)
		if object == "time_zone" do help = "Take this out, or give your own table another name. `references time_zone (key)` is enough, and `db.migrate()` makes the table before the schema's own migrations."
		e := sql.Error{at, fmt.tprintf("`%s` is `import std/%s`'s, and a schema gets it by naming it", object, library), help}
		if s.path == "" do report_in_schema(l, s.schema, e)
		else do report_in_migration(l, s.schema, s.path, s.text, e)
		s.refused = true
		ok = false
	}
	if l.engine == .SQLite {
		for part in parts {
			if part.sqlite != nil do continue
			for &s in scripts {
				at := sql.word_in(s.text, part.name)
				if at < 0 do continue
				help := "Use `references money_currency (code)` instead, which SQLite checks itself. The places are checked as each row is read."
				switch part.name {
				case "sloppy_sum_one_currency": help = "Take it out. On SQLite too, a query that adds amounts in different currencies doesn't build."
				case "sloppy_is_zone": help = "Use `references time_zone (name)` instead, which SQLite checks itself."
				}
				e := sql.Error{at, fmt.tprintf("SQLite has no `%s`: it's a %s `import std/%s` makes on PostgreSQL", part.name, part.kind, part.library), help}
				if s.path == "" do report_in_schema(l, s.schema, e)
				else do report_in_migration(l, s.schema, s.path, s.text, e)
				s.refused = true
				ok = false
				break
			}
		}
	}
	l.library_parts = parts
	l.library_scripts = library_scripts(parts, l.engine == .SQLite)
	for each in l.library_scripts {
		if l.engine == .SQLite {
			if e, failed := sql.sqlite_apply(l.sqlite, each.script).?; failed do fmt.panicf("`import std/%s`'s SQL doesn't run on SQLite: %s", each.library, e.message)
			continue
		}
		for e in sql.apply_schema(l.cat, each.script) do fmt.panicf("`import std/%s`'s SQL can't be read: %s", each.library, e.message)
	}
	return ok
}

// The files a `schema` names: one, or each `.sql` file of a directory, in order.
@(private = "file")
read_schema_files :: proc(l: ^Lower, schema: Sql_Schema, source_dir: string, into: ^[dynamic]Schema_Script) -> bool {
	ok := true
	path, _ := filepath.join({source_dir, schema.path}, context.allocator)
	scripts := make([dynamic]string)
	if path_is_dir(path) {
		// Migrations, in order.
		note_input(.Dir, path)
		entries, _ := read_directory(path, context.allocator)
		for entry in entries {
			if strings.has_suffix(entry.name, ".sql") do append(&scripts, entry.fullpath)
		}
		slice.sort(scripts[:])
	} else {
		append(&scripts, path)
	}
	path_at, path_end := schema_path_place(l, schema)
	if len(scripts) == 0 {
		report(l.file, path_at, path_end, fmt.tprintf("there's no SQL at `%s`", schema.path))
		ok = false
	}
	for script in scripts {
		note_input(.File, script)
		data, err := os.read_entire_file(script, context.allocator)
		if err != nil {
			report(l.file, path_at, path_end, fmt.tprintf("can't read `%s`", shown_path(script)))
			ok = false
			continue
		}
		append(into, Schema_Script{schema = schema, path = script, text = string(data)})
	}
	return ok
}

// The parts of `column billing.users.id in Orders: UserId`.
@(private = "file")
Binding_Part :: enum {
	Path,
	Table,
	Column,
	Database,
	Type,
}

// Where a part of a binding is written, or the whole binding if it can't be found.
@(private = "file")
binding_place :: proc(l: ^Lower, b: Sql_Binding, part: Binding_Part) -> (Pos, int) {
	if part == .Type && b.type_end > b.type_pos.offset do return b.type_pos, b.type_end
	text := l.file.text[b.pos.offset:min(b.end, len(l.file.text))]
	space :: proc(c: u8) -> bool {return c == ' ' || c == '\t'}
	i := 0
	if keyword := strings.index(text, "column"); keyword >= 0 do i = keyword + len("column")
	for i < len(text) && space(text[i]) do i += 1
	path_from := i
	for i < len(text) && !space(text[i]) && text[i] != ':' do i += 1
	path_to := i
	from, to := path_from, path_to
	switch part {
	case .Path:
	case .Table, .Column:
		path := text[path_from:path_to]
		last := strings.last_index_byte(path, '.')
		if last < 0 do break
		if part == .Column {
			from = path_from + last + 1
		} else {
			from = path_from + strings.last_index_byte(path[:last], '.') + 1
			to = path_from + last
		}
	case .Database, .Type:
		colon := strings.index_byte(text[path_to:], ':')
		if part == .Database {
			if inside := strings.index(text[path_to:], " in "); inside >= 0 {
				from = path_to + inside + len(" in ")
				for from < len(text) && space(text[from]) do from += 1
				to = from
				for to < len(text) && !space(text[to]) && text[to] != ':' do to += 1
			}
		} else if colon >= 0 {
			from = path_to + colon + 1
			for from < len(text) && space(text[from]) do from += 1
			to = len(text)
			if comment := strings.index(text[from:], "//"); comment >= 0 do to = from + comment
			for to > from && (space(text[to - 1]) || text[to - 1] == '\n' || text[to - 1] == '\r') do to -= 1
		}
	}
	if to <= from do return b.pos, b.end
	return pos_at(l.file, b.pos.offset + from), b.pos.offset + to
}

// `column users.id: UserId`. A foreign key to a bound column gets the same type, so an ID type is only declared once.
@(private = "file")
resolve_bindings :: proc(l: ^Lower, databases: []^Database) {
	for b in l.ast.sql.bindings {
		if b.database != "" {
			known := false
			for db in databases do known = known || db.name == b.database
			if !known && l.index == 0 {
				names := make([dynamic]string, context.temp_allocator)
				for db in databases do if db.name != "Db" do append(&names, fmt.tprintf("`%s`", db.name))
				at, at_end := binding_place(l, b, .Database)
				report(l.file, at, at_end, fmt.tprintf("this package has no database called `%s`", b.database), len(names) > 0 ? fmt.tprintf("Its databases with names are %s.", strings.join(names[:], ", ")) : "Give a database a name in its `schema`, as `schema Orders \"db/orders\"`.")
			}
			if b.database != l.db.name do continue
		}
		parts := strings.split(b.column, ".")
		schema := "public"
		if len(parts) == 3 do schema = parts[0]
		if len(parts) < 2 || len(parts) > 3 {
			at, at_end := binding_place(l, b, .Path)
			report(l.file, at, at_end, "a binding names a column, as in `users.id`")
			continue
		}
		table, column := parts[len(parts) - 2], parts[len(parts) - 1]
		if l.engine == .SQLite do table, column = strings.to_lower(table), strings.to_lower(column)
		relation := l.cat.relations[sql.rel_key(schema, table)]
		if relation == nil {
			// Without `in`, a binding applies to each of this package's databases that has the table.
			at, at_end := binding_place(l, b, .Table)
			if b.database != "" || len(databases) == 1 {
				report(l.file, at, at_end, fmt.tprintf("there's no table named `%s`", table))
			} else if l.index == len(databases) - 1 && !l.shared.bound[b.pos.offset] {
				report(l.file, at, at_end, fmt.tprintf("none of this package's databases has a table named `%s`", table))
			}
			continue
		}
		l.shared.bound[b.pos.offset] = true
		found := sql.find_column(relation, column)
		// `column orders.total: Money` names no column: its parts are `total_amount` and `total_currency`.
		if (found == nil || len(b.parts) > 0) && bind_pair(l, b, schema, table, column, relation) do continue
		if found == nil {
			at, at_end := binding_place(l, b, .Column)
			report(l.file, at, at_end, fmt.tprintf("`%s` has no column named `%s`", table, column))
			continue
		}
		if strings.has_prefix(b.type, "List<") {
			bind_elements(l, b, fmt.aprintf("%s.%s.%s", schema, table, column), table, column, found)
			continue
		}
		bind_column(l, b, fmt.aprintf("%s.%s.%s", schema, table, column), table, column, found, b.type)
	}
	for {
		grew := false
		for _, relation in l.cat.relations {
			for fk in relation.foreign_keys {
				for column, i in fk.columns {
					if i >= len(fk.targets) do continue
					key := fmt.aprintf("%s.%s.%s", relation.schema, relation.name, column)
					if key in l.bindings do continue
					if bound, ok := l.bindings[fmt.aprintf("%s.%s", fk.target, fk.targets[i])]; ok {
						l.bindings[key] = bound
						if linting do l.bound_through[key] = fmt.aprintf("%s.%s", fk.target, fk.targets[i])
						grew = true
					}
				}
			}
		}
		if !grew do break
	}
}

// `column posts.tags: List<string>`. PostgreSQL can't say that an array has no NULL element, and this does, for every query that reads the column, so
// a row reads it as a `List<string>` and not a `List<string?>`. What's in the database isn't checked by it: a row whose array has a NULL fails with
// `SL002`, naming this line. The list holds what the column's elements are read as, and `List<string?>` is what's read anyway.
@(private = "file")
bind_elements :: proc(l: ^Lower, b: Sql_Binding, key, table, column: string, found: ^sql.Column) {
	type_at, type_end := binding_place(l, b, .Type)
	element, is_array := sql.element_of(l.cat, found.type)
	if !is_array || l.engine == .SQLite {
		report(l.file, type_at, type_end, fmt.tprintf("`%s.%s` isn't an array, so it isn't read as a list", table, column), fmt.tprintf("Bind `%s.%s` to a type of one value, as `type Tag(string)`, or leave the line out. A `List` here is only for an array's elements.", table, column))
		return
	}
	held := base_sloppy_type(l, element)
	inner := strings.has_suffix(b.type, ">") ? b.type[len("List<"):len(b.type) - 1] : ""
	optional := strings.has_suffix(inner, "?")
	if optional do inner = inner[:len(inner) - 1]
	if !same_sql_type(held, inner) {
		shown := shown_type(held)
		report(l.file, type_at, type_end, fmt.tprintf("`%s.%s` holds `%s`, so a list of them is a `List<%s>`", table, column, shown_sql_type(element), shown), fmt.tprintf("Write `column %s: List<%s>`.", b.column, shown))
		return
	}
	if !optional do l.stated[key] = fmt.aprintf("column %s: %s", b.column, b.type)
}

// One column bound to a type: one of this file's, held as it is or read through its rule or `unmarshal`, or a library's that says how it's kept in a
// column, as `Currency` does. `written` is the type as this file names it, or `library` is a library's type, which a pair's part can be.
@(private = "file")
bind_column :: proc(l: ^Lower, b: Sql_Binding, key, table, column: string, found: ^sql.Column, written: string, library: ^Named_Info = nil) -> bool {
	if library != nil do return bind_form(l, b, key, table, column, found, library)
	decl := find_type_decl(l.ast, written)
	type_at, type_end := binding_place(l, b, .Type)
	if decl == nil {
		if info, _ := library_type(l, written, b.type_pos, b.type_end); info != nil do return bind_form(l, b, key, table, column, found, info)
	}
	if decl != nil && holds_document(l, base_sloppy_type(l, found.type), decl) {
		if says_marshal(decl) == nil do append(&c.pkg.sql_wire_asks, Sql_Wire_Ask{written, fmt.aprintf("column %s", b.column), type_at, type_end, true, false})
		l.bindings[key] = written
		return true
	}
	if decl == nil || decl.target == nil || decl.kind != .Distinct {
		report(l.file, type_at, type_end, fmt.tprintf("`%s` has to be a type of one value, like `type UserId(int)`, declared in this file", written))
		return false
	}
	base := base_sloppy_type(l, found.type)
	held := ""
	if name, is_name := decl.target.v.(Type_Name); is_name && len(name.parts) <= 2 do held = strings.join(name.parts, ".")
	// An `int4` column holds a `type UserId(int)`: what's read loses nothing, and what's written that doesn't fit fails the query.
	if _, widens := widened(base, held); widens do base = held
	if !same_sql_type(base, held) {
		report(l.file, type_at, type_end, fmt.tprintf("`%s` is made of `%s`, but `%s.%s` is a `%s`", written, held, table, column, shown_type(base)), binding_help(base, held, written))
		return false
	}
	// Only its package decides what makes an opaque type, so a row must go through that, as a decoded document would, not just be wrapped.
	if decl.is_opaque && decl.rule == nil && !unmarshals_from(decl, base) {
		help := fmt.tprintf("Declare `: Marshal<%s>` and write `unmarshal`, which each row then goes through, or give it a `where`.", base)
		if says_marshal(decl) != nil do help = fmt.tprintf("Give it a `where`, which each row then goes through. Its `unmarshal` takes something other than the `%s` that `%s.%s` holds, so it can't be used.", base, table, column)
		report(l.file, type_at, type_end, fmt.tprintf("`%s` is opaque, so a row can't make one without asking it", written), help)
		return false
	}
	if linting && decl.rule != nil {
		type_at, type_end := binding_place(l, b, .Type)
		l.bound_at[key] = {type_at, type_end}
	}
	l.bindings[key] = written
	return true
}

// What `sloppy lint` finds of a type with a rule and a column on one database, worked out once for every parameter of the type written there.
Column_Rule_Said :: struct {
	found:   bool,
	message: string,
	help:    string, // up to the way out in the SQL, whose text is the parameter's own: see `way_out`
	cast_to: string, // what to cast to, as `varchar(5)`
	related: []Related,
	room:    type_of(Column_Room{}.kind), // what the column holds, as text, a whole number or a decimal
	known:   bool, // of one value the build knows, and not of every value of the type
}

// For `sloppy lint`, `rule-wider-than-column`: each parameter a statement writes as it is to a column bound to a type with a rule, where the
// column can't hold every value the rule lets by, which would pass the rule and fail the statement, or can't hold the one value the build knows
// is written. Found where SQL is lowered, as the catalog is there, and only when a lint is asked for. See column_rule.odin.
//
// This runs before the package is checked, so the rule is asked about as it's written: a constant in it isn't known yet, and a rule with one
// says nothing.
@(private = "file")
writes_fit_rules :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) {
	for w in result.writes {
		i := w.param - 1
		value := value_written(l, q, result, i)
		if value == nil do continue
		origin := result.params[i].origin
		bound, is_bound := l.bindings[origin]
		if !is_bound || !strings.has_prefix(bound, l.db.qualifier) do continue
		decl := find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
		if decl == nil || decl.rule == nil || decl.kind != .Distinct || decl.target == nil do continue
		if used_elsewhere(l, q, result, w.param) do continue
		ph := Sql_Placeholder{source = -1}
		for each in q.placeholders do if each.number == w.param {
			ph = each
			break
		}
		if ph.source < 0 || ph.source_end > len(l.file.text) || ph.source_end <= ph.source do continue
		said: Column_Rule_Said
		once := ""
		if sent, known := known_value(l, decl, value, q); known {
			said = column_takes_value(l, origin, w.relation, w.column, decl, sent)
		} else {
			key := fmt.tprintf("%p %s %s.%s.%s", decl, l.db.name, w.relation.schema, w.relation.name, w.column.name)
			asked: bool
			if said, asked = l.shared.rules_said[key]; !asked {
				said = column_takes_rule(l, origin, w.relation, w.column, decl)
				l.shared.rules_said[strings.clone(key)] = said
			}
			once = strings.clone(key)
		}
		if !said.found do continue
		help := fmt.aprintf("%s%s", said.help, way_out(l, said, l.file.text[ph.source:ph.source_end], optional_written(l, q, result.params[i], value)))
		append(&c.pkg.sql_lints, Sql_Lint{l.file, pos_at(l.file, ph.source), ph.source_end, said.message, help, "rule-wider-than-column", said.related, once, q.id, l.methods ? l.db.key : ""})
	}
}

// What the program sends for the parameter at `i`, if that's one value of its own.
@(private = "file")
value_written :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, i: int) -> ^Expr {
	call, is_call := q.call.v.(Call)
	if !is_call || i < 0 || i >= len(result.params) || q.batch != nil && in_batch(q, i) do return nil
	if _, _, spread := spread_of(l, i); spread do return nil
	arg := i + 1 - spread_before(l, i)
	return arg >= 0 && arg < len(call.args) ? call.args[arg].value : nil
}

// For `sloppy lint` too, `write-not-undone`: what a statement that writes does.
@(private = "file")
written_by :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> Query_Write {
	breaks := make([dynamic]Query_Break)
	add :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, breaks: ^[dynamic]Query_Break, kind: sql.Violation_Kind, constraint: rawptr, relation: ^sql.Relation, columns: []string) {
		values := make([dynamic]^Expr)
		for column in columns do for w in result.writes do if w.relation == relation && w.column.name == column {
			if value := value_written(l, q, result, w.param - 1); value != nil do append(&values, value)
			break
		}
		// An `update` leaves the rest as they are. In an `insert`, one that isn't the program's comes from a `select` or is written out, and
		// then it isn't known what would break it.
		if len(values) == len(columns) || len(values) > 0 && result.changes == {.Update} do append(breaks, Query_Break{violation_error(kind), constraint, values[:]})
	}
	for v in result.violations {
		relation: ^sql.Relation
		for w in result.writes do if w.relation.name == v.relation do relation = w.relation
		if relation == nil {
			append(&breaks, Query_Break{error = violation_error(v.kind)})
			continue
		}
		switch v.kind {
		case .Unique:
			for &key in relation.unique_keys do if key.name == v.name {
				// A key of one column is most often an id that's made for the row, which nothing else has.
				if !key.primary || len(key.columns) > 1 do add(l, q, result, &breaks, v.kind, &key, relation, key.columns)
			}
			for &key in relation.other_unique do if key.name == v.name do add(l, q, result, &breaks, v.kind, &key, relation, key.columns)
		case .Foreign_Key:
			// SQLite's have no names.
			for &key in relation.foreign_keys do if key.name == v.name do add(l, q, result, &breaks, v.kind, &key, relation, key.columns)
		case .Check:
			for &check in relation.checks do if check.name == v.name do add(l, q, result, &breaks, v.kind, &check, relation, check.columns)
		case .Not_Null:
			append(&breaks, Query_Break{error = violation_error(v.kind)})
		}
	}
	return {result.changes == {.Delete}, breaks[:]}
}

// What the help says after tightening the rule, or writing a value the column holds: a cast in the SQL, `${code}::varchar(5)`, or on SQLite,
// where the only column asked about is a `Decimal`'s, `decimal(${rate.value})`, and what it does. PostgreSQL cuts a text cast to a shorter
// type, and SQLite keeps what `decimal` gives as it is, so either is a way to have the column take what it's given. A number cast is still
// refused when the statement runs, before it's sent for a `numeric`'s and by PostgreSQL for a whole number's, so it only says the program
// keeps such values from the statement. A value the build knows, which then fails every time, has no cast. SQLite's `decimal` refuses a
// NULL, so an optional can't be cast so.
@(private = "file")
way_out :: proc(l: ^Lower, said: Column_Rule_Said, written: string, optional: Optional_Written) -> string {
	if l.engine == .SQLite {
		as_cast := fmt.tprintf("`decimal(%s.value})`", strings.trim_suffix(written, "}"))
		if said.known do return fmt.tprintf(" If the column is to take it as it is, cast it in the SQL: %s.", as_cast)
		switch optional {
		case .Yes: return " An optional can't be cast in the SQL here, as SQLite's `decimal` takes no NULL."
		case .Maybe: return fmt.tprintf(" If the program keeps such values from this statement, or the column is to take them as they are, cast it in the SQL: %s, which an optional can't be, as SQLite's `decimal` takes no NULL.", as_cast)
		case .No:
		}
		return fmt.tprintf(" If the program keeps such values from this statement, or the column is to take them as they are, cast it in the SQL: %s.", as_cast)
	}
	as_cast := fmt.tprintf("`%s::%s`", written, said.cast_to)
	if said.room == .Text {
		if said.known do return fmt.tprintf(" If it's to be cut to fit, cast it in the SQL: %s.", as_cast)
		return fmt.tprintf(" If the program keeps such values from this statement, or they're to be cut to fit, cast it in the SQL: %s.", as_cast)
	}
	if said.known do return ""
	return fmt.tprintf(" If the program keeps such values from this statement, say so with a cast in the SQL: %s. One that gets through is still refused when the statement runs.", as_cast)
}

// Whether what's written for a parameter is an optional, as far as can be told before the package is checked: not if the parameter can't
// be NULL, which the column says, and otherwise by the type the function declares a parameter with.
@(private = "file")
Optional_Written :: enum {
	No,
	Yes,
	Maybe,
}

@(private = "file")
optional_written :: proc(l: ^Lower, q: ^Sql_Query, param: sql.Param, e: ^Expr) -> Optional_Written {
	if !param.nullable do return .No
	name, is_name := e.v.(Ident)
	if !is_name do return .Maybe
	if d := enclosing_fn(l, q); d != nil do for arg in d.args do if arg.name == name.name && arg.type != nil {
		_, optional := arg.type.v.(Type_Optional)
		return optional ? .Yes : .No
	}
	return .Maybe
}

// One value the build knows is what's sent, as `${Code("ab")}`, or `${DEFAULT_CODE}` for `let DEFAULT_CODE = Code("ab")`: what the type's own
// name is called with. A call of it that's a `T` and not a `Result` is one the build has worked out, and so is a top-level constant, so neither
// is ever "every `T`": what's read of it here, a literal, `-` of one, `+`, `-` or `*` of whole numbers or a top-level constant of those, is
// asked about, and what isn't is known with no text and said nothing of.
@(private = "file")
Known_Value :: struct {
	text:   string, // as the column gets it: a text's characters, or a number's digits
	is_text: bool,
}

@(private = "file")
known_value :: proc(l: ^Lower, decl: ^Type_Decl, e: ^Expr, q: ^Sql_Query) -> (Known_Value, bool) {
	#partial switch v in e.v {
	case Call:
		if !calls_type(decl, v) do return {}, false
		if value, read := folded(l, v.args[0].value, q, 0); read do return value, true
		return {}, true
	case Ident:
		constant: ^Const_Decl
		for each in l.ast.consts do if each.name == v.name do constant = each
		switch local_name(l, q, v.name) {
		case .Bound_Here: return {}, false // a parameter: any value
		case .Maybe:
			// The function names it some other way too, as a `let`, a loop's or a closure's, and if there's a constant of the name, this
			// doesn't tell which is meant, so it says nothing. With none, it's what the function bound, which can be any value.
			return {}, constant != nil
		case .Not_Here:
		}
		// A top-level constant, of this file or another of the package's, which the build works out.
		if constant != nil && constant.value != nil {
			if call, is_call := constant.value.v.(Call); is_call && calls_type(decl, call) {
				if value, read := folded(l, call.args[0].value, nil, 1); read do return value, true
			}
		}
		return {}, true
	}
	return {}, false
}

// Whether a call is of the type's own name with one argument, as `Code("ab")`.
@(private = "file")
calls_type :: proc(decl: ^Type_Decl, call: Call) -> bool {
	if len(call.args) != 1 do return false
	#partial switch callee in call.callee.v {
	case Ident: return callee.name == decl.name
	case Field_Expr: return callee.name == decl.name
	}
	return false
}

// What a value written out is, as the column gets it: a text literal, a number, `-` of one, `+`, `-` or `*` of whole numbers that don't
// overflow, or a top-level constant of those. In a function (`q` isn't nil) a name is a constant only if the function doesn't use it some other way.
@(private = "file")
folded :: proc(l: ^Lower, e: ^Expr, q: ^Sql_Query, depth: int) -> (Known_Value, bool) {
	if e == nil || depth > 16 do return {}, false
	#partial switch v in e.v {
	case String_Lit:
		if len(v.parts) != 0 || len(v.segments) != 1 do return {}, false
		return {v.segments[0], true}, true
	case Int_Lit:
		n, whole := strconv.parse_i64(v.text)
		if !whole do return {}, false
		return {fmt.tprintf("%d", n), false}, true
	case Float_Lit:
		if v.reciprocal do return {}, false
		text, _ := strings.remove_all(v.text, "_", context.temp_allocator)
		if strings.contains_any(text, "xXoObBpP") do return {}, false
		return {text, false}, true
	case Unary:
		if v.op != .Neg do return {}, false
		inner, read := folded(l, v.value, q, depth + 1)
		if !read || inner.is_text do return {}, false
		if strings.has_prefix(inner.text, "-") do return {inner.text[1:], false}, true
		return {strings.concatenate({"-", inner.text}, context.temp_allocator), false}, true
	case Binary:
		if v.op != .Add && v.op != .Sub && v.op != .Mul do return {}, false
		a, read_a := folded(l, v.left, q, depth + 1)
		b, read_b := folded(l, v.right, q, depth + 1)
		if !read_a || !read_b || a.is_text || b.is_text do return {}, false
		x, whole_x := strconv.parse_i64(a.text)
		y, whole_y := strconv.parse_i64(b.text)
		if !whole_x || !whole_y do return {}, false
		n: i128
		#partial switch v.op {
		case .Add: n = i128(x) + i128(y)
		case .Sub: n = i128(x) - i128(y)
		case: n = i128(x) * i128(y)
		}
		if n < i128(min(i64)) || n > i128(max(i64)) do return {}, false
		return {fmt.tprintf("%d", i64(n)), false}, true
	case Ident:
		if q != nil && local_name(l, q, v.name) != .Not_Here do return {}, false
		for each in l.ast.consts do if each.name == v.name && each.value != nil do return folded(l, each.value, nil, depth + 1)
	}
	return {}, false
}

// The function a query is written in, if it's in one.
@(private = "file")
enclosing_fn :: proc(l: ^Lower, q: ^Sql_Query) -> ^Fn_Decl {
	for d in l.ast.fns do if d.body != nil && d.pos.offset <= q.pos.offset && q.pos.offset < d.body.end do return d
	return nil
}

// What a name in a query's `${...}` is in the function the query is in.
@(private = "file")
Local_Name :: enum {
	Not_Here, // nothing in the function names it but what's written in its queries' `${...}`s, so it's from outside
	Bound_Here, // a parameter of the function
	Maybe, // the function's text has it somewhere else: a `let`, a closure's parameter, a field, or a use of the constant
}

@(private = "file")
local_name :: proc(l: ^Lower, q: ^Sql_Query, name: string) -> Local_Name {
	at := q.pos.offset
	from, to := -1, -1
	if d := enclosing_fn(l, q); d != nil {
		from, to = d.pos.offset, d.body.end
		for arg in d.args do if arg.name == name do return .Bound_Here
	}
	for d in l.ast.tests do if d.body != nil && d.pos.offset <= at && at < d.body.end && (from < 0 || d.pos.offset >= from) do from, to = d.pos.offset, d.body.end
	for d in l.ast.consts do if d.pos.offset <= at && at < d.end && (from < 0 || d.pos.offset >= from) do from, to = d.pos.offset, d.end
	if from < 0 || to > len(l.file.text) do return .Maybe
	// The `${...}`s of the queries in it, where a name is the one being asked about or another use of the same thing.
	written := make([dynamic][2]int, context.temp_allocator)
	for other in l.ast.sql.queries do if other.pos.offset >= from && other.pos.offset < to {
		for ph in other.placeholders do append(&written, [2]int{ph.source, ph.source_end})
	}
	text := l.file.text
	is_word :: proc(c: u8) -> bool { return c == '_' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' }
	for i := from; i < to; {
		found := strings.index(text[i:to], name)
		if found < 0 do break
		start := i + found
		i = start + len(name)
		if start > 0 && (is_word(text[start - 1]) || text[start - 1] == '.') || i < len(text) && is_word(text[i]) do continue
		inside := false
		for span in written do if start >= span[0] && start < span[1] {
			inside = true
			break
		}
		if !inside do return .Maybe
	}
	return .Not_Here
}

// Whether the value of parameter `param` is used in the statement other than written as it is, as `update notes set code = ${code} where
// length(${code}) <= 5` does, or `${code.value}` beside `${code}`, where SQL may keep it from being written at all.
@(private = "file")
used_elsewhere :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, param: int) -> bool {
	inner :: proc(l: ^Lower, ph: Sql_Placeholder) -> string {
		text := l.file.text[ph.source:min(ph.source_end, len(l.file.text))]
		text = strings.trim_prefix(text, "${")
		text = strings.trim_suffix(text, "}")
		return strings.trim_space(text)
	}
	is_path :: proc(text: string) -> bool {
		for c in transmute([]u8)text do if !(c == '_' || c == '.' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do return false
		return text != ""
	}
	written, places := "", 0
	for ph in q.placeholders do if ph.number == param {
		written = inner(l, ph)
		places += 1
	}
	writes := 0
	for w in result.writes do if w.param == param do writes += 1
	if places != writes || written == "" do return true
	for ph in q.placeholders {
		if ph.number == param do continue
		other := inner(l, ph)
		if !is_path(written) {
			if strings.contains(other, written) do return true
			continue
		}
		// Each name in it, as a path: `code`, `code.value`, or `x` of which `x.code` is a part.
		rest := other
		for len(rest) > 0 {
			start := 0
			for start < len(rest) && !is_path(rest[start:start + 1]) do start += 1
			end := start
			for end < len(rest) && is_path(rest[end:end + 1]) do end += 1
			name := rest[start:end]
			if name != "" && (name == written || strings.has_prefix(name, strings.concatenate({written, "."}, context.temp_allocator)) || strings.has_prefix(written, strings.concatenate({name, "."}, context.temp_allocator))) do return true
			rest = rest[end:]
		}
	}
	return false
}

// What a column bound to `decl` holds, as the rule's values are asked about, or nothing if it isn't one that's asked about.
@(private = "file")
Column_Kind :: struct {
	room:       Column_Room,
	shown_type: string, // as `varchar(5)`
	domain:     string,
	held:       string, // what the type holds, as `string`
	cast_to:    string, // what a parameter is cast to in SQL to have it fit as the database makes it
}

@(private = "file")
column_kind :: proc(l: ^Lower, column: ^sql.Column, decl: ^Type_Decl) -> (kind: Column_Kind, ok: bool) {
	if name, is_name := decl.target.v.(Type_Name); is_name && len(name.parts) <= 2 do kind.held = strings.join(name.parts, ".", context.temp_allocator)
	base := base_sloppy_type(l, column.type)
	if _, widens := widened(base, kind.held); widens do base = kind.held
	if !same_sql_type(base, kind.held) || !sql.type_followed(l.cat, column) do return {}, false
	// A type with a `marshal` of its own is written as what that gives, which its rule says nothing of.
	if says_marshal(decl) != nil do return {}, false
	sql_base := sql.base_of(l.cat, column.type)
	if column.type != sql_base && !sql.is_array(l.cat, column.type) do kind.domain = column.type
	kind.shown_type = sql_base
	if base == "string" && l.engine == .Postgres {
		n := sql.char_limit(l.cat, column)
		if n == 0 do return {}, false
		kind.shown_type = fmt.tprintf("%s(%d)", sql_base == "bpchar" ? "char" : "varchar", n)
		kind.room = {kind = .Text, length = n}
	} else if (sql_base == "int2" || sql_base == "int4") && l.engine == .Postgres {
		kind.room = {kind = .Whole, least = -2147483648, most = 2147483647}
		if sql_base == "int2" do kind.room.least, kind.room.most = -32768, 32767
		switch kind.held {
		case "int": kind.room.held_least, kind.room.held_most = min(i64), max(i64)
		case "i32": kind.room.held_least, kind.room.held_most = -2147483648, 2147483647
		case: return {}, false
		}
	} else if base == "$sqldecimal.Decimal" && column.precision > 0 {
		kind.shown_type = sql.numeric_kind(l.engine, column.precision, column.scale)
		kind.room = {kind = .Decimal, precision = column.precision, scale = column.scale}
	} else {
		return {}, false
	}
	kind.room.shown = kind.domain != "" ? fmt.tprintf("the domain `%s` over `%s`", kind.domain, kind.shown_type) : fmt.tprintf("`%s`", kind.shown_type)
	kind.cast_to = l.engine == .SQLite ? "text" : kind.shown_type
	return kind, true
}

// A column as the schema writes it, so the help's SQL runs: in its schema, and quoted if it has to be.
@(private = "file")
column_named :: proc(relation: ^sql.Relation, column: string) -> string {
	table := relation.schema == "public" ? sql.ident(relation.name) : fmt.tprintf("%s.%s", sql.ident(relation.schema), sql.ident(relation.name))
	return fmt.tprintf("%s.%s", table, sql.ident(column))
}

// What a column bound to `decl` holds that its rule doesn't keep to, if anything.
@(private = "file")
column_takes_rule :: proc(l: ^Lower, origin: string, relation: ^sql.Relation, column: ^sql.Column, decl: ^Type_Decl) -> Column_Rule_Said {
	kind, asked := column_kind(l, column, decl)
	if !asked do return {}
	witness, tighten, found := column_rule_gap(decl, kind.room)
	if !found do return {}
	named := column_named(relation, column.name)
	help := "Tighten the rule to what the column holds."
	if tighten != "" {
		as_said := fmt.tprintf("`&& %s`", tighten)
		if !binds_tighter_than_or(decl.rule) do as_said = fmt.tprintf("`where (%s) && %s`", decl.rule_text, tighten)
		help = fmt.tprintf("Tighten the rule to what the column holds, as %s would.", as_said)
		// `.length` counts bytes and the column characters.
		if kind.room.kind == .Text do help = fmt.tprintf("%s That also refuses some text of %s or fewer that isn't ASCII, as `.length` counts bytes.", help, characters(i64(kind.room.length)))
	}
	said := Column_Rule_Said{true, fmt.aprintf("`%s` can't hold every `%s` written to it: %s satisfies `%s`, and %s", named, decl.name, witness.value, decl.rule_text, witness.why), strings.clone(help), kind.cast_to, nil, kind.room.kind, false}
	said.related = column_places(l, origin, relation, column, decl, kind, named, true)
	return said
}

// What a column bound to `decl` can't hold of the one value the build knows is written, if it can't.
@(private = "file")
column_takes_value :: proc(l: ^Lower, origin: string, relation: ^sql.Relation, column: ^sql.Column, decl: ^Type_Decl, value: Known_Value) -> Column_Rule_Said {
	if value.text == "" && !value.is_text do return {}
	kind, asked := column_kind(l, column, decl)
	if !asked do return {}
	shown, why := "", ""
	switch kind.room.kind {
	case .None:
	case .Text:
		if !value.is_text || !column_refuses_text(value.text, kind.room.length) do return {}
		shown = fmt.tprintf("`%s` (%s)", quoted_text(value.text), characters(i64(utf8.rune_count(value.text))))
		why = fmt.tprintf(", and %s holds at most %s", kind.room.shown, characters(i64(kind.room.length)))
	case .Whole:
		n, whole := strconv.parse_i64(value.text)
		if value.is_text || !whole || n >= kind.room.least && n <= kind.room.most do return {}
		shown = fmt.tprintf("`%d`", n)
		why = n > kind.room.most ? fmt.tprintf(", and %s holds at most %d", kind.room.shown, kind.room.most) : fmt.tprintf(", and %s holds at least %d", kind.room.shown, kind.room.least)
	case .Decimal:
		if value.is_text do return {}
		unfit := sql.numeric_unfit(value.text, kind.room.precision, kind.room.scale)
		if unfit == "" do return {}
		shown = fmt.tprintf("`%s` %s", value.text, unfit)
		why = fmt.tprintf(", which %s doesn't hold", kind.room.shown)
	}
	named := column_named(relation, column.name)
	said := Column_Rule_Said{true, fmt.aprintf("`%s` can't hold the `%s` written to it here: %s%s", named, decl.name, shown, why), "Write one the column holds.", kind.cast_to, nil, kind.room.kind, true}
	said.related = column_places(l, origin, relation, column, decl, kind, named, false)
	return said
}

// The places a finding of `rule-wider-than-column` is about: the rule, where the column is bound to the type, and where it's made what it is.
@(private = "file")
column_places :: proc(l: ^Lower, origin: string, relation: ^sql.Relation, column: ^sql.Column, decl: ^Type_Decl, kind: Column_Kind, named: string, with_rule: bool) -> []Related {
	places := make([dynamic]Related)
	if with_rule do append(&places, Related{decl.rule.pos, decl.rule.end, "the rule", l.db.from != nil ? l.db.from.file : nil})
	if l.db.from == nil {
		if place, bound_here := l.bound_at[origin]; bound_here {
			append(&places, Related{place.pos, place.end, fmt.aprintf("bound to `%s` here", decl.name), nil})
		} else {
			// Bound through a foreign key, or a chain of them, to a column bound here.
			through := origin
			for _ in 0 ..< 16 {
				next, keyed := l.bound_through[through]
				if !keyed do break
				through = next
				if place, bound_here := l.bound_at[through]; bound_here {
					to := l.bound_through[origin]
					parts := strings.split(to, ".", context.temp_allocator)
					to_named := to
					if len(parts) == 3 {
						if r := l.cat.relations[sql.rel_key(parts[0], parts[1])]; r != nil do to_named = column_named(r, parts[2])
					}
					append(&places, Related{place.pos, place.end, fmt.aprintf("`%s` is a `%s` through its foreign key to `%s`, bound here", named, decl.name, to_named), nil})
					break
				}
			}
		}
	}
	// Where the column's type was last set, which a migration can have changed since the table was made.
	if script, known := l.scripts[column.set_script]; known && column.set_at >= 0 && l.db.from == nil && l.engine == .Postgres {
		label := fmt.aprintf("`%s` is made %s here", named, kind.domain != "" ? fmt.tprintf("a `%s`", kind.domain) : fmt.tprintf("`%s`", kind.shown_type))
		if script.path == "" {
			offset := script.schema.body_offset + column.set_at
			if offset < len(l.file.text) do append(&places, Related{pos_at(l.file, offset), sql_word_end(l.file.text, offset), label, nil})
		} else if column.set_at < len(script.text) {
			file := new(Source_File)
			file.path, file.text = shown_path(script.path), script.text
			append(&places, Related{pos_of_offset(script.text, column.set_at), sql_word_end(script.text, column.set_at), label, file})
		}
	}
	return places[:]
}

// Whether `&& ...` after a rule adds to the whole of it, as it does unless the rule is an `||` or another that binds less tightly than `&&`.
@(private = "file")
binds_tighter_than_or :: proc(e: ^Expr) -> bool {
	#partial switch v in e.v {
	case Binary: return v.op != .Or && v.op != .Coalesce
	case Unary, Call, Field_Expr, Ident, Int_Lit, Float_Lit, Bool_Lit, String_Lit: return true
	}
	return false
}

// A library's type that a binding names, as `Currency` after `import std/money { Currency }`, or `money.Currency`, and what generated code calls it.
@(private = "file")
library_type :: proc(l: ^Lower, written: string, pos: Pos, end: int) -> (^Named_Info, string) {
	info: ^Named_Info
	if dot := strings.index_byte(written, '.'); dot >= 0 {
		for imports in c.pkg.imports {
			for q in imports.qualified do if q.name == written[:dot] && q.pkg != nil && info == nil do info = q.pkg.types[written[dot + 1:]]
		}
	} else if found, ok := type_in_scope(written, pos, end, true); ok {
		info = found
	}
	if info == nil || !info.is_pub do return nil, ""
	if info.is_prelude ? prelude_library(info.name) == "" : info.pkg == nil || info.pkg.lib == nil do return nil, ""
	return info, library_name(info)
}

// Generated code calls a library's type through a name for its package that no file can have imported it by, as `$sqlmoney.Currency`.
@(private = "file")
library_name :: proc(info: ^Named_Info) -> string {
	if info.is_prelude {
		// A prelude type that a library's import names, as `Uuid` is `uuid`'s, is named through that library's package, which has it.
		lib := prelude_library(info.name)
		qualifier := strings.concatenate({"$sql", lib})
		if qualifier not_in c.pkg.sql_qualifiers {
			here, file := c.pkg, c.file
			library := library_package(find_library(lib))
			c.pkg, c.file = here, file
			enter_phase(.Lower)
			c.pkg.sql_qualifiers[qualifier] = library
		}
		return fmt.aprintf("%s.%s", qualifier, info.name)
	}
	// A nested library's name has a `/`, which no name can: `$sqlqueue$admin` for `queue/admin`, as no library's name has a `$`.
	qualifier := strings.concatenate({"$sql", info.pkg.lib.name})
	if strings.contains_rune(info.pkg.lib.name, '/') do qualifier, _ = strings.replace_all(qualifier, "/", "$")
	c.pkg.sql_qualifiers[qualifier] = info.pkg
	return fmt.aprintf("%s.%s", qualifier, info.name)
}

// A type as generated code names it, as a message shows it: each library's package is `$sql` and its name, so `$sqltime.Instant` is `time.Instant`
// and `List<$sqldecimal.Decimal?>` is `List<decimal.Decimal?>`, whichever library it is. A package of the program's own, `$sqlpkg1.`, stays as it is.
shown_type :: proc(type: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for i := 0; i < len(type); {
		if strings.has_prefix(type[i:], "$sql") && !strings.has_prefix(type[i:], "$sqlpkg") {
			i += len("$sql")
			continue
		}
		strings.write_byte(&b, type[i])
		i += 1
	}
	return strings.to_string(b)
}

// Whether a binding's type is a library's, named as `library_name` names it, rather than this package's or another's through `$sqlpkg1.`.
@(private = "file")
library_bound :: proc(bound: string) -> bool {
	return strings.has_prefix(bound, "$sql") && !strings.has_prefix(bound, "$sqlpkg")
}

// What generated code calls the type of a library type's part, as `$sqldecimal.Decimal` or `int`, and the library's type it is, if it's one.
@(private = "file")
lowered_type :: proc(l: ^Lower, t: ^Type) -> (name: string, library: ^Named_Info) {
	t := prune(t)
	if t == nil do return "", nil
	if (t.kind == .Named || t.kind == .Prim) && len(t.args) == 0 && t.info != nil && t.info.pkg != nil && t.info.pkg.lib != nil {
		return library_name(t.info), t.info
	}
	if t.kind != .Prim do return "", nil
	#partial switch t.prim {
	case .Int: return "int", nil
	case .I16: return "i16", nil
	case .I32: return "i32", nil
	case .Float: return "float", nil
	case .Bool: return "bool", nil
	case .String: return "string", nil
	}
	return "", nil
}

// `Currency` and `TimeZone` in a column: as text, read by the type's `$fromColumn` and written by `$toColumn`, or as a number, by `$fromColumnInt`
// and `$toColumnInt`, as the column's type says. A column that already holds the type, as a `timestamptz` holds an `Instant`, needs nothing.
@(private = "file")
bind_form :: proc(l: ^Lower, b: Sql_Binding, key, table, column: string, found: ^sql.Column, info: ^Named_Info) -> bool {
	type_at, type_end := binding_place(l, b, .Type)
	as_text, as_number := "$fromColumn" in info.methods, "$fromColumnInt" in info.methods
	name := library_name(info)
	held := base_sloppy_type(l, found.type)
	// A `uuid` column holds a `Uuid`, which the prelude declares, so what's read is named without a package.
	if held == name || (info.is_prelude && held == info.name) do return true
	if !as_text && !as_number {
		report(l.file, type_at, type_end, fmt.tprintf("`%s` can't be kept in a column", info.name), "Use a type of one value declared in this file, like `type UserId(int)`, or `Currency`, `TimeZone`, `Instant`, `PlainDate`, `PlainDateTime`, `PlainTime` or `Uuid`. `Money` and `ZonedDateTime` go in two columns.")
		return false
	}
	base := sql.base_of(l.cat, found.type)
	is_enum := l.cat.types[base] != nil && l.cat.types[base].kind == 'e'
	text := held == "string" || is_enum || (l.engine == .SQLite && (held == "TimestampText" || held == "DateText" || held == "TimeText"))
	number := held == "i16" || held == "i32" || held == "int"
	if (text && as_text) || (number && as_number) {
		// SQLite's clock writes `2026-11-30 13:38:08`, with a space and no zone, which isn't the text an `Instant` is kept as.
		if l.engine == .SQLite && name == "$sqltime.Instant" && sqlite_clock_text(found.written_default) {
			report(l.file, type_at, type_end, fmt.tprintf("`%s.%s` defaults to `%s`, which SQLite writes as `2026-11-30 13:38:08`, so no row it fills in could be read as an `Instant`", table, column, found.written_default), "Make the default write an `Instant`'s text, as `2026-11-30T13:38:08.000000Z`: `default (strftime('%Y-%m-%dT%H:%M:%f000Z', 'now'))`.")
			return false
		}
		if l.engine == .SQLite && name == "$sqltime.Instant" do found.instant_text = true
		l.bindings[key] = name
		if number {
			if to, found := info.methods["$toColumnInt"]; found && to.decl != nil && to.decl.ret != nil {
				if ret, is_name := to.decl.ret.v.(Type_Name); is_name && len(ret.parts) == 1 && ret.parts[0] == "Result" do l.form_can_fail[key] = true
			}
		}
		return true
	}
	ways := make([dynamic]string, context.temp_allocator)
	if as_text do append(&ways, "as text, in a `text`, `varchar` or `char` column or an enum")
	if as_number do append(&ways, "as a number, in an integer column")
	help := "Make the column one of those."
	if number && !as_number do help = "Make the column `text`."
	report(l.file, type_at, type_end, fmt.tprintf("`%s` is kept %s, and `%s.%s` is `%s`", info.name, strings.join(ways[:], ", or "), table, column, shown_sql_type(found.type)), help)
	return false
}

// Whether SQL gives the time as SQLite's clock writes it, `YYYY-MM-DD HH:MM:SS`, as `current_timestamp` and `datetime('now')` do.
@(private = "file")
sqlite_clock_text :: proc(written: string) -> bool {
	text := strings.to_lower(strings.trim(written, "() \t\n"), context.temp_allocator)
	return text == "current_timestamp" || strings.has_prefix(text, "datetime(")
}

// A column's type as a schema writes it, rather than PostgreSQL's own name for it.
@(private = "file")
shown_sql_type :: proc(type: string) -> string {
	switch type {
	case "int2": return "smallint"
	case "int4": return "integer"
	case "int8": return "bigint"
	case "bpchar": return "char"
	case "float4": return "real"
	case "float8": return "double precision"
	case "bool": return "boolean"
	}
	return type
}

// `column orders.total: Money`: the columns are the binding's name and each of the type's parts, `total_amount` and `total_currency`, or what `{ ... }`
// names. Each part is bound to its column as one column is, where the column doesn't already hold it. False if the type has no parts, so the binding
// is one column's after all.
@(private = "file")
bind_pair :: proc(l: ^Lower, b: Sql_Binding, schema, table, column: string, relation: ^sql.Relation) -> bool {
	type_at, type_end := binding_place(l, b, .Type)
	Part :: struct {
		name, written, type: string,
		library: ^Named_Info,
	}
	parts := make([dynamic]Part, context.temp_allocator)
	pair := Sql_Pair{name = column, relation = sql.rel_key(schema, table), shown = b.type}
	no_parts :: proc(l: ^Lower, b: Sql_Binding, at: Pos, end: int) -> bool {
		if len(b.parts) == 0 do return false
		report(l.file, at, end, fmt.tprintf("`%s` has no parts to put in columns of their own", b.type), "Columns named in `{ ... }` are for a record's fields, or the parts of `ZonedDateTime`.")
		return true
	}
	if decl := find_type_decl(l.ast, b.type); decl != nil {
		if decl.kind != .Record do return no_parts(l, b, type_at, type_end)
		for f in decl.fields {
			text, optional := type_expr_text(f.type)
			if optional {
				report(l.file, type_at, type_end, fmt.tprintf("`%s.%s` can be missing, and what's in two columns can't be missing in part", b.type, f.name), "Make the field a value, and the whole optional where it's read: its columns are then both NULL or neither.")
				return true
			}
			part := Part{name = f.name, written = text, type = text}
			if find_type_decl(l.ast, text) == nil {
				if info, generated := library_type(l, text, b.type_pos, b.type_end); info != nil do part.type = generated
			}
			append(&parts, part)
		}
		pair.type, pair.ruled = decl.name, decl.rule != nil
	} else if info, generated := library_type(l, b.type, b.type_pos, b.type_end); info != nil {
		if made, by_columns := info.methods["$fromColumns"]; by_columns {
			for p in made.params {
				name, library := lowered_type(l, p.type)
				append(&parts, Part{name = p.name, type = name, library = library})
			}
			pair.by_columns = true
		} else if info.kind == .Record && !info.is_opaque && len(info.fields) > 0 {
			for f in info.fields {
				name, library := lowered_type(l, f.type)
				append(&parts, Part{name = f.name, type = name, library = library})
			}
			pair.ruled = info.type_decl != nil && info.type_decl.rule != nil
		} else {
			return no_parts(l, b, type_at, type_end)
		}
		pair.type = generated
	} else {
		return false
	}
	for named in b.parts {
		known := false
		for part in parts do known = known || part.name == named.name
		if known do continue
		names := make([dynamic]string, context.temp_allocator)
		for part in parts do append(&names, fmt.tprintf("`%s`", part.name))
		report(l.file, named.pos, named.pos.offset + len(named.name), fmt.tprintf("`%s` has no part called `%s`", b.type, named.name), fmt.tprintf("Its parts are %s.", strings.join(names[:], " and ")))
		return true
	}
	missing := make([dynamic]string, context.temp_allocator)
	pair_parts := make([dynamic]Sql_Pair_Part)
	columns := make([dynamic]^sql.Column, context.temp_allocator)
	for part in parts {
		name := fmt.aprintf("%s_%s", column, snake_case(part.name))
		for named in b.parts do if named.name == part.name do name = named.column
		if l.engine == .SQLite do name = strings.to_lower(name)
		found := sql.find_column(relation, name)
		if found == nil do append(&missing, fmt.tprintf("`%s`", name))
		append(&columns, found)
		append(&pair_parts, Sql_Pair_Part{part.name, name, fmt.aprintf("%s.%s.%s", schema, table, name)})
	}
	if len(missing) > 0 {
		at, at_end := binding_place(l, b, .Column)
		parts_named := make([dynamic]string, context.temp_allocator)
		for part in parts do append(&parts_named, fmt.tprintf("%s: ...", part.name))
		help := fmt.tprintf("Say which columns they are, as `column %s: %s {{ %s }}`.", b.column, b.type, strings.join(parts_named[:], ", "))
		// None of them, with no `{ ... }`, is more likely a column's name misspelt.
		if len(missing) == len(parts) && len(b.parts) == 0 {
			report(l.file, at, at_end, fmt.tprintf("`%s` has no column named `%s`, nor %s for a `%s`'s parts", table, column, strings.join(missing[:], " or "), b.type), help)
			return true
		}
		report(l.file, at, at_end, fmt.tprintf("`%s` has no column %s, which `%s` would be in as a `%s`", table, strings.join(missing[:], " or "), column, b.type), help)
		return true
	}
	for part, k in parts {
		found := columns[k]
		if part.type != "" && part.type == base_sloppy_type(l, found.type) do continue
		// What a column can be bound to: a type of this file's, or a library's with a column form, which `bind_column` asks about.
		bindable := part.library != nil || find_type_decl(l.ast, part.written) != nil
		if !bindable && part.written != "" {
			info, _ := library_type(l, part.written, b.type_pos, b.type_end)
			bindable = info != nil
		}
		if !bindable {
			report(l.file, type_at, type_end, fmt.tprintf("`%s.%s` is `%s`, and `%s.%s` is `%s`", b.type, part.name, part.written != "" ? part.written : part.type, table, found.name, shown_sql_type(found.type)), "Make the part the column's type, or change the column.")
			return true
		}
		if !bind_column(l, b, pair_parts[k].origin, table, found.name, found, part.written, part.library) do return true
	}
	pair.parts = pair_parts[:]
	append(&l.pairs, pair)
	// An amount and its currency, as `Money` is, and a record of the program's with a number and a `Currency`: money's rules are about these. Their
	// currency, and a `ZonedDateTime`'s zone, should be checked in the database too.
	if len(pair_parts) == 2 {
		for k in 0 ..< 2 {
			bound := l.bindings[pair_parts[k].origin] or_else ""
			if bound == "$sqlmoney.Currency" && sql.category_of(l.cat, columns[1 - k].type) == 'N' {
				append(&l.money_pairs, sql.Money_Pair{amount = pair_parts[1 - k].origin, currency = pair_parts[k].origin})
				guard_lint(l, b, relation, columns[k], columns[1 - k], false)
			}
			if bound == "$sqltime.TimeZone" do guard_lint(l, b, relation, columns[k], nil, true)
		}
	}
	return true
}

// A pair's currency, or its zone, that nothing in the database checks, so another client can write what this program can't read: neither a key to
// `money_currency` or `time_zone` nor a check that asks `sloppy_currency_places` or `sloppy_is_zone` of it. Not on a view, nor an enum, which has
// its own labels, nor a zone's name on SQLite, which has no check for it.
@(private = "file")
guard_lint :: proc(l: ^Lower, b: Sql_Binding, relation: ^sql.Relation, column, amount: ^sql.Column, zone: bool) {
	if relation.kind != 'r' do return
	if info := l.cat.types[sql.base_of(l.cat, column.type)]; info != nil && info.kind == 'e' do return
	number := sql.category_of(l.cat, column.type) == 'N'
	if zone && !number && l.engine == .SQLite do return
	for fk in relation.foreign_keys {
		if fk.target == (zone ? "public.time_zone" : "public.money_currency") && slice.contains(fk.columns, column.name) do return
	}
	for check in relation.checks {
		for call in check.calls do if call.column == column.name && call.function == (zone ? "sloppy_is_zone" : "sloppy_currency_places") do return
	}
	table := relation.schema == "public" ? relation.name : fmt.tprintf("%s.%s", relation.schema, relation.name)
	name := column.name
	message, help: string
	switch {
	case zone && number:
		message = fmt.aprintf("nothing in the database checks that `%s` is a zone's key, so another client can write one this program can't read", name)
		if l.engine == .SQLite {
			help = fmt.aprintf("Add `references time_zone (key)` to `%s` where `%s` is made, so SQLite checks it for every client. `import std/time` makes the table when the schema names it.", name, table)
		} else {
			help = fmt.aprintf("Add `alter table %s add foreign key (%s) references time_zone (key)` to the schema. `import std/time` makes the table when the schema names it.", table, name)
		}
	case zone:
		message = fmt.aprintf("nothing in the database checks that `%s` is a zone's name, so another client can write one this program can't read", name)
		help = fmt.aprintf("Add `alter table %s add check (sloppy_is_zone(%s))` to the schema. `import std/time` makes the function when the schema names it.", table, name)
	case l.engine == .SQLite:
		message = fmt.aprintf("nothing in the database checks that `%s` is a currency, so another client can write one this program can't read", name)
		help = fmt.aprintf("Add `references money_currency (%s)` to `%s` where `%s` is made, so SQLite checks it for every client. `import std/money` makes the table when the schema names it.", number ? "number" : "code", name, table)
	case:
		message = fmt.aprintf("nothing in the database checks that `%s` is a currency, so another client can write one this program can't read", name)
		places := fmt.tprintf("sloppy_currency_places(%s) is not null and min_scale(%s) <= sloppy_currency_places(%s)", name, amount.name, name)
		if !column.not_null do places = fmt.tprintf("%s is null or (%s)", name, places)
		check := fmt.tprintf("alter table %s add check (%s)", table, places)
		if number {
			help = fmt.aprintf("Add `alter table %s add foreign key (%s) references money_currency (number)` to the schema, or, for a table loaded in bulk, `%s`, which costs less and checks the amount's places too. `import std/money` makes what they use when the schema names it.", table, name, check)
		} else {
			help = fmt.aprintf("Add `%s` to the schema, which checks the amount's places too. `import std/money` makes the function when the schema names it.", check)
		}
	}
	at, end := binding_place(l, b, .Path)
	for other in c.pkg.sql_lints do if other.file == l.file && other.pos.offset == at.offset && other.message == message do return
	append(&c.pkg.sql_lints, Sql_Lint{file = l.file, pos = at, end = end, message = message, help = help, rule = zone ? "zone-without-guard" : "currency-without-guard"})
}

// `offsetSeconds` is `offset_seconds` in SQL, as a column's name is a field's.
@(private = "file")
snake_case :: proc(name: string) -> string {
	b := strings.builder_make()
	for ch in name {
		if ch >= 'A' && ch <= 'Z' {
			strings.write_byte(&b, '_')
			strings.write_rune(&b, ch + 32)
			continue
		}
		strings.write_rune(&b, ch)
	}
	return strings.to_string(b)
}

// A JSON column can hold any `Marshal` type, and `Marshal` reads and writes it. SQLite's JSON is text. `type Doc(JsonText)` and `type Name(string)` are
// ordinary bindings, which hold what the column gives them unchanged.
@(private = "file")
holds_document :: proc(l: ^Lower, column_type: string, decl: ^Type_Decl) -> bool {
	if column_type != "JsonText" && !(l.engine == .SQLite && column_type == "string") do return false
	switch decl.kind {
	case .Record, .Union:
		return true
	case .Distinct:
		name, is_name := decl.target.v.(Type_Name)
		if !is_name do return true
		if column_type == "JsonText" do return name.parts[len(name.parts) - 1] != "JsonText"
		return len(name.args) > 0
	case .Alias, .Foreign:
	}
	return false
}

// Whether what's bound to this column is read and written as JSON.
@(private = "file")
is_document :: proc(l: ^Lower, pg_type, origin: string) -> (bound: string, ok: bool) {
	bound = l.bindings[origin] or_return
	decl: ^Type_Decl
	decl, ok = document_decl(l, pg_type, origin)
	if decl == nil do return "", false
	return
}

// The declaration of the type a column of JSON is bound to, which is in the package with the schema, or nil if it isn't one.
@(private = "file")
document_decl :: proc(l: ^Lower, pg_type, origin: string) -> (decl: ^Type_Decl, ok: bool) {
	bound := l.bindings[origin] or_return
	decl = find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
	if decl == nil do return nil, false
	return decl, holds_document(l, base_sloppy_type(l, pg_type), decl) && !only_names(l, base_sloppy_type(l, pg_type), decl)
}

// A union of names in SQLite's `text` is kept as the name alone, `Green`, as a PostgreSQL enum holds it and as SQL itself would write it. Its JSON
// is `"Green"`, which `where color = 'Green'` wouldn't find. A type with an `unmarshal` of its own says what its JSON is, so it stays JSON.
@(private = "file")
only_names :: proc(l: ^Lower, column_type: string, decl: ^Type_Decl) -> bool {
	if l.engine != .SQLite || column_type != "string" || decl.kind != .Union do return false
	for v in decl.variants {
		if len(v.fields) > 0 || len(v.payload) > 0 do return false
	}
	target := says_marshal(decl)
	return target == nil || len(target.v.(Type_Name).args) == 0
}

@(private = "file")
is_names :: proc(l: ^Lower, pg_type, origin: string) -> (bound: string, ok: bool) {
	bound = l.bindings[origin] or_return
	decl := find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
	if decl == nil do return "", false
	return bound, only_names(l, base_sloppy_type(l, pg_type), decl)
}

// Whether a type says it's `Marshal<base>`, so its own `unmarshal` makes one from what a column holds.
@(private = "file")
unmarshals_from :: proc(decl: ^Type_Decl, base: string) -> bool {
	target := says_marshal(decl)
	if target == nil do return false
	name := target.v.(Type_Name)
	if len(name.args) != 1 do return false
	wire, is_name := name.args[0].v.(Type_Name)
	return is_name && len(wire.parts) == 1 && len(wire.args) == 0 && wire.parts[0] == base
}

@(private = "file")
find_type_decl :: proc(ast: ^File_AST, name: string) -> ^Type_Decl {
	for d in ast.types {
		if d.name == name do return d
	}
	return nil
}

@(private = "file")
pascal_case :: proc(name: string) -> string {
	b := strings.builder_make()
	upper := true
	for c in name {
		// What can't be in a name starts a word, as `Europe/Oslo` is `EuropeOslo`.
		if !(c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9' || c > 127) {
			upper = true
			continue
		}
		strings.write_rune(&b, upper && c >= 'a' && c <= 'z' ? c - 32 : c)
		upper = false
	}
	return strings.to_string(b)
}

// `created_at` is `createdAt` in Sloppy, like every other name there.
camel_case :: proc(name: string) -> string {
	b := strings.builder_make()
	upper := false
	for c, i in name {
		if c == '_' && i > 0 {
			upper = true
			continue
		}
		strings.write_rune(&b, upper && c >= 'a' && c <= 'z' ? c - 32 : c)
		upper = false
	}
	return strings.to_string(b)
}

@(private = "file")
valid_field_name :: proc(name: string) -> bool {
	// `_` says a name isn't wanted, so nothing can be called that: a column `_`, or `__`, which is `_` here, is renamed with `as`.
	if name == "" || name == "_" do return false
	for c, i in name {
		ok := c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (i > 0 && c >= '0' && c <= '9')
		if !ok do return false
	}
	return true
}

@(private = "file")
base_sloppy_type :: proc(l: ^Lower, pg_type: string) -> string {
	base := sql.base_of(l.cat, pg_type)
	if element, is_array := sql.element_of(l.cat, base); is_array {
		return fmt.aprintf("List<%s>", base_sloppy_type(l, element))
	}
	if info := l.cat.types[base]; info != nil && info.kind == 'e' {
		ensure_enum(l, info)
		return strings.concatenate({l.db.qualifier, pascal_case(base)})
	}
	switch base {
	case "int2": return "i16"
	case "int4": return "i32"
	case "int8", "oid": return "int"
	case "float4", "float8": return "float"
	case "bool": return "bool"
	case "numeric":
		use_decimal(l)
		return "$sqldecimal.Decimal"
	case "timestamptz", "timestamp", "date", "time":
		if l.engine == .Postgres { // SQLite has no such types, so such a column can hold any text at all
			use_time(l)
			return base == "timestamptz" ? "$sqltime.Instant" : base == "timestamp" ? "$sqltime.PlainDateTime" : base == "date" ? "$sqltime.PlainDate" : "$sqltime.PlainTime"
		}
		return base == "date" ? "DateText" : base == "time" ? "TimeText" : "TimestampText"
	case "timetz": return "TimeText"
	case "interval": return "IntervalText"
	case "uuid": return "Uuid"
	case "json", "jsonb": return "JsonText"
	case "bytea": return l.engine == .SQLite ? "Bytes" : "ByteaText"
	}
	return "string" // text, and anything else in its text form
}

// An enum is a union. Unless the program declares its own, it gets one named after the SQL type.
@(private = "file")
ensure_enum :: proc(l: ^Lower, info: ^sql.Type_Info) {
	labels := strings.join(info.labels, ",")
	key := strings.concatenate({l.db.enum_tag, info.name})
	if seen, ok := l.shared.enums[key]; ok {
		if seen != labels && l.shared.enum_from[key] != l.db.name {
			report(l.file, l.db.schemas[0].pos, l.db.schemas[0].end, fmt.tprintf("`%s` and `%s` each have an enum called `%s`, with different values, and it's one type here", l.shared.enum_from[key], l.db.name, info.name), "Put the queries for one of them in a package of its own.")
			l.shared.enum_from[key] = l.db.name
		}
		return
	}
	l.shared.enums[key] = labels
	l.shared.enum_from[key] = l.db.name
	// The union is named after the type, so a type called `_` or `9lives` has no name it can be.
	if type_name := pascal_case(info.name); type_name == "" || type_name[0] >= '0' && type_name[0] <= '9' {
		report(l.file, l.db.schemas[0].pos, l.db.schemas[0].end, fmt.tprintf("the enum `%s` is a union here, and `%s` can't be the name of a type", info.name, info.name), "Rename the type, or read the column as text with a cast, as `x::text`.")
		return
	}
	// Each label is a variant, so two that come to the same name, as `Etc/GMT+5` and `Etc/GMT-5`, can't both be one.
	variants := make(map[string]string, context.temp_allocator)
	for label in info.labels {
		variant := pascal_case(label)
		if seen, twice := variants[variant]; twice || variant == "" || variant[0] >= '0' && variant[0] <= '9' {
			why := twice ? fmt.tprintf("`%s` and `%s` would both be the variant `%s`", seen, label, variant) : fmt.tprintf("`%s` can't be the name of a variant", label)
			report(l.file, l.db.schemas[0].pos, l.db.schemas[0].end, fmt.tprintf("the enum `%s` is a union here, and %s", info.name, why), "Rename one of its values, or read the column as text with a cast, as `x::text`.")
			return
		}
		variants[variant] = label
	}
	// An enum from another package's database is that package's type; only its helpers are here.
	if l.db.from != nil {
		if t := l.db.from.types[pascal_case(info.name)]; (t == nil || !t.is_pub) && l.query != nil {
			report(l.file, l.query.pos, l.query.end, fmt.tprintf("this gives a `%s`, which `%s` doesn't make public, so a query here can't", pascal_case(info.name), l.db.from.path), fmt.tprintf("Make it `pub type %s` in `%s`.", pascal_case(info.name), l.db.from.path))
		}
	}
	name := strings.concatenate({l.db.qualifier, pascal_case(info.name)})
	helper := strings.concatenate({l.db.enum_tag, pascal_case(info.name)})
	out := &l.shared.types
	if l.db.from == nil && find_type_decl(l.ast, name) == nil {
		fmt.sbprintf(out, "pub type %s: Marshal =\n", name)
		for label in info.labels do fmt.sbprintf(out, "  | %s\n", pascal_case(label))
		strings.write_string(out, "\n")
	}
	fmt.sbprintf(out, "fn $enc_%s(value: %s): string {{\n  return match value {{\n", helper, name)
	for label in info.labels do fmt.sbprintf(out, "    .%s => %s\n", pascal_case(label), quoted(label))
	strings.write_string(out, "  }\n}\n\n")
	fmt.sbprintf(out, "fn $dec_%s(text: string, column: string): Result<%s, DbError> {{\n", helper, name)
	for label in info.labels do fmt.sbprintf(out, "  if text == %s {{ return Ok(.%s) }}\n", quoted(label), pascal_case(label))
	fmt.sbprintf(out, "  return Err($dbDecodeError(column, \"`${{text}}` isn't a value of `%s`\"))\n}\n\n", info.name)
}

quoted :: proc(text: string) -> string {
	b := strings.builder_make()
	strings.write_byte(&b, '"')
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"': strings.write_string(&b, "\\\"")
		case '\\': strings.write_string(&b, "\\\\")
		case '$': strings.write_string(&b, "\\$")
		case '\n': strings.write_string(&b, "\\n")
		case '\t': strings.write_string(&b, "\\t")
		case '\r': strings.write_string(&b, "\\r")
		case: strings.write_byte(&b, c)
		}
	}
	strings.write_byte(&b, '"')
	return strings.to_string(b)
}

@(private = "file")
sloppy_type :: proc(l: ^Lower, pg_type, origin: string) -> string {
	if bound, ok := l.bindings[origin]; ok {
		// `id = any(${ids})` takes a list of what the column holds.
		if sql.is_array(l.cat, pg_type) do return fmt.aprintf("List<%s>", bound)
		return bound
	}
	return base_sloppy_type(l, pg_type)
}

// `List<T>` as `List<T?>`, for an array whose elements can be NULL.
@(private = "file")
optional_items :: proc(list: string) -> string {
	return fmt.aprintf("%s?>", list[:len(list) - 1])
}

// An expression of the column's Sloppy type, from `text`, a string. It may `try`. `items_optional` is for an array whose elements can be NULL, which
// is read as a `List<T?>`.
@(private = "file")
decode_expr :: proc(l: ^Lower, pg_type, origin, text, column: string, items_optional := false) -> string {
	if bound, document := is_document(l, pg_type, origin); document do return decode_document(l, bound, text, column)
	if bound, names := is_names(l, pg_type, origin); names do return decode_document(l, bound, fmt.aprintf("$sjNamed(%s)", text), column)
	base := sql.base_of(l.cat, pg_type)
	if bound, number, is_form := column_form(l, pg_type, origin); is_form {
		if number do return fmt.aprintf("try (%s.$fromColumnInt(try $dbInt(%s, %s)).mapErr((e) => $dbDecodeError(%s, e.message)))", bound, text, quoted(column), quoted(column))
		return fmt.aprintf("try (%s.$fromColumn(%s).mapErr((e) => $dbDecodeError(%s, e.message)))", bound, text, quoted(column))
	}
	value := ""
	if element, is_array := sql.element_of(l.cat, base); is_array {
		element_type := base_sloppy_type(l, element)
		decoder, seen := l.elements[element]
		if !seen {
			decoder = l.index == 0 ? fmt.aprintf("$el_%d", len(l.elements) + 1) : fmt.aprintf("$el_%d_%d", l.index, len(l.elements) + 1)
			l.elements[element] = decoder
			fmt.sbprintf(&l.decls, "fn %s(text: string): Result<%s, DbError> {{\n  return Ok(%s)\n}\n\n", decoder, element_type, decode_expr(l, element, "", "text", "array element"))
		}
		// What says no element is NULL is named when one is: a `column` line, or else the schema and the query.
		value = items_optional ? fmt.aprintf("try $pgArrayItems(%s, %s, %s)", text, quoted(column), decoder) : fmt.aprintf("try $pgArray(%s, %s, %s, %s)", text, quoted(column), quoted(l.stated[origin] or_else ""), decoder)
	} else if info := l.cat.types[base]; info != nil && info.kind == 'e' {
		value = fmt.aprintf("try $dec_%s%s(%s, %s)", l.db.enum_tag, pascal_case(base), text, quoted(column))
	} else if kind := base_sloppy_type(l, base); strings.has_prefix(kind, "$sqltime.") {
		value = fmt.aprintf("try (%s.$fromPostgres(%s).mapErr((e) => $dbDecodeError(%s, e.message)))", kind, text, quoted(column))
	} else {
		switch held_type(l, base, origin) {
		case "i16", "i32":
			value = fmt.aprintf("%s(try $dbInt(%s, %s))", held_type(l, base, origin), text, quoted(column))
		case "int":
			value = fmt.aprintf("try $dbInt(%s, %s)", text, quoted(column))
		case "float":
			value = fmt.aprintf("try $dbFloat(%s, %s)", text, quoted(column))
		case "bool":
			value = fmt.aprintf("$DBX_Bool(%s)", text)
		case "string":
			value = text
		case "Bytes":
			value = fmt.aprintf("$dbBlob(%s)", text)
		case "Uuid":
			// PostgreSQL only writes the one form, and a SQLite column can hold any text, which fails the row as anything else that doesn't fit does.
			value = fmt.aprintf("try (Uuid.parse(%s).mapErr((e) => $dbDecodeError(%s, e.message)))", text, quoted(column))
		case "$sqldecimal.Decimal":
			// NaN and the infinities fail the row, saying what was read. A SQLite column holds text, which fails it if it isn't a number. A
			// database's text is the program's own, so it's read to PostgreSQL's limits, however long an exponent makes it.
			value = fmt.aprintf("try ($sqldecimal.Decimal.%s(%s%s).mapErr((e) => $dbDecodeError(%s, e.message)))", l.engine == .SQLite ? "$parsed" : "$fromPostgres", text, l.engine == .SQLite ? ", held: false" : "", quoted(column))
		case:
			value = fmt.aprintf("%s(%s)", base_sloppy_type(l, base), text)
		}
	}
	if bound, ok := l.bindings[origin]; ok {
		decl := find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
		if decl != nil && unmarshals_from(decl, held_type(l, base, origin)) {
			return fmt.aprintf("try (%s.unmarshal(%s).mapErr((e) => $dbDecodeError(%s, \"${{e}}\")))", bound, value, quoted(column))
		}
		if decl != nil && decl.rule != nil {
			// Read from the database, so not known in a build: it asks the rule, and gives a `Result`. Its `Refusal` is said as a developer
			// reads it, with the rule as written, as what's in a table is the program's own.
			return fmt.aprintf("try (%s(%s).mapErr((e) => $dbDecodeError(%s, \"${{e}}\")))", bound, value, quoted(column))
		}
		return fmt.aprintf("%s(%s)", bound, value)
	}
	return value
}

// A column bound to a library's type that says how it's kept in one, as `Currency` is: the type, and whether the column holds it as a number. An array
// of them is its items', each of which is one.
@(private = "file")
column_form :: proc(l: ^Lower, pg_type, origin: string) -> (bound: string, number: bool, ok: bool) {
	bound = l.bindings[origin] or_return
	if !library_bound(bound) || sql.is_array(l.cat, pg_type) do return "", false, false
	held := base_sloppy_type(l, sql.base_of(l.cat, pg_type))
	return bound, held == "i16" || held == "i32" || held == "int", true
}

// What a column's value is read as: its own type, or a wider whole number that a type bound to it holds, as `type UserId(int)` on an `int4`.
@(private = "file")
held_type :: proc(l: ^Lower, base, origin: string) -> string {
	own := base_sloppy_type(l, base)
	bound, ok := l.bindings[origin]
	if !ok do return own
	decl := find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
	if decl == nil || decl.target == nil do return own
	name, is_name := decl.target.v.(Type_Name)
	if !is_name || len(name.parts) != 1 do return own
	if _, widens := widened(own, name.parts[0]); widens do return name.parts[0]
	return own
}

@(private = "file")
decode_document :: proc(l: ^Lower, type, text, column: string) -> string {
	use_json(l)
	return fmt.aprintf("try ($sqljson.decode<%s>(%s).mapErr((e) => $dbDecodeError(%s, $sjProblems(e))))", type, text, quoted(column))
}

// Whether an array parameter takes a `List<T?>` as well as a `List<T>`: one written to a column whose elements can be NULL, which the analyzer
// says, on PostgreSQL. The function a query calls is then made for its items' type, `List<$E1>`, and each `None` is sent as a NULL element,
// which `param_text` picks where the function is made, so a `List<T>` is sent as it was. A list of rows has none, as a column that's a list
// can't take one, and a change written out at check time, or a library's type in the column, takes a `List<T>` as before.
@(private = "file")
takes_items :: proc(l: ^Lower, q: ^Sql_Query, param: sql.Param, i: int) -> bool {
	if l.engine != .Postgres || !param.elements_nullable || in_batch(q, i) || q.deferred > 0 do return false
	if _, _, spread := spread_of(l, i); spread do return false
	element, is_array := sql.element_of(l.cat, sql.base_of(l.cat, param.type))
	if !is_array do return false
	if _, document := is_document(l, param.type, param.origin); document do return false
	if _, _, form := column_form(l, element, param.origin); form do return false
	return param.origin not_in l.bindings
}

// What's sent for a parameter. One that takes optional items, as `takes_items` says, is a `match type` on them: only its arm is in what's made.
@(private = "file")
param_text :: proc(l: ^Lower, param: sql.Param, i: int, value: string) -> string {
	if i >= len(l.items) || !l.items[i] do return encode_expr(l, param.type, param.origin, value, param)
	return fmt.aprintf("match type $E%d {{\n    Option => %s\n    _ => %s\n  }}", i + 1, items_text(l, param, value), encode_expr(l, param.type, param.origin, value, param))
}

// A `List<T?>` as an array's text, each `None` the word NULL.
@(private = "file")
items_text :: proc(l: ^Lower, param: sql.Param, value: string) -> string {
	element, _ := sql.element_of(l.cat, sql.base_of(l.cat, param.type))
	if param.numeric != "" && base_sloppy_type(l, sql.base_of(l.cat, element)) == "$sqldecimal.Decimal" {
		kind := sql.param_numeric_kind(l.engine, param, array = true)
		return fmt.aprintf("$pgArrayItemsText(try $dbNumericItems(%s.map(item => match item {{\n      Some(v) => Some(%s)\n      None => None\n    }}), %s, %s))", value, encode_expr(l, element, param.origin, "v", param, checked = true), quoted(param.numeric), quoted(kind))
	}
	return fmt.aprintf("$pgArrayItemsText(%s.map(item => match item {{\n      Some(v) => Some(%s)\n      None => None\n    }}))", value, encode_expr(l, element, param.origin, "v"))
}

// The same, where the items' type has no name of its own, as in a change's `_some`, through `$pgListText`.
@(private = "file")
items_text_of :: proc(l: ^Lower, param: sql.Param, value: string) -> string {
	element, _ := sql.element_of(l.cat, sql.base_of(l.cat, param.type))
	held := base_sloppy_type(l, sql.base_of(l.cat, element))
	if param.numeric != "" && held == "$sqldecimal.Decimal" {
		kind := sql.param_numeric_kind(l.engine, param, array = true)
		return fmt.aprintf("(try $pgListTextChecked(%s, (v: %s) => %s, %s, %s))", value, held, encode_expr(l, element, param.origin, "v", param, checked = true), quoted(param.numeric), quoted(kind))
	}
	return fmt.aprintf("$pgListText(%s, (v: %s) => %s)", value, held, encode_expr(l, element, param.origin, "v"))
}

// What such a query's parameters are held to where it's called, which `hold_items` in check.odin reads: each array's items are its own type or
// that type's optional. Nothing calls it, so nothing of it is in a program.
@(private = "file")
write_items_stub :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, param_types: []string) {
	out := &l.decls
	if l.methods {
		fmt.sbprintf(out, "fn %s.$sql_%d_items(self", l.db.owner, q.id)
	} else {
		fmt.sbprintf(out, "fn $sql_%d_items(db: %s", q.id, l.db.name)
	}
	for param, i in result.params {
		if i >= len(l.items) || !l.items[i] do continue
		type := sloppy_type(l, param.type, param.origin)
		fmt.sbprintf(out, ", p%d: %s", i + 1, param.nullable ? fmt.tprintf("%s?", type) : type)
	}
	strings.write_string(out, ") {\n")
	if l.methods do strings.write_string(out, "  let _ = self\n")
	else do strings.write_string(out, "  let _ = db\n")
	for param, i in result.params do if i < len(l.items) && l.items[i] do fmt.sbprintf(out, "  let _ = p%d\n", i + 1)
	strings.write_string(out, "}\n\n")
}

// A query writes a column bound to `bound`, so the type is asked to be written as well as read. A type of another package's has been asked
// already, and is asked where this query encodes it.
@(private = "file")
note_written_document :: proc(bound: string) {
	for &ask in c.pkg.sql_wire_asks do if ask.column && ask.type == bound do ask.written = true
}

// The text form of a value, for sending as a parameter. `written` is the parameter, when it says it's written to a `numeric(p,s)`, which a value has
// to fit without rounding: what doesn't fails the statement before it's sent, as PostgreSQL would round it without a word. So does an item written to
// a `numeric(p,s)[]`. `checked` gives a `Decimal`'s check, a `Result` of its text, for the items of one.
@(private = "file")
encode_expr :: proc(l: ^Lower, pg_type, origin, value: string, written := sql.Param{}, checked := false) -> string {
	if bound, document := is_document(l, pg_type, origin); document {
		use_json(l)
		note_written_document(bound)
		return fmt.aprintf("$sqljson.encode(%s)", value)
	}
	if bound, names := is_names(l, pg_type, origin); names {
		use_json(l)
		note_written_document(bound)
		return fmt.aprintf("$sjName($sqljson.encode(%s))", value)
	}
	// A zone with no key fails the statement before it's sent, as a `numeric` that doesn't fit does.
	column := origin[strings.last_index_byte(origin, '.') + 1:]
	if _, number, is_form := column_form(l, pg_type, origin); is_form {
		if number && l.form_can_fail[origin] do return fmt.aprintf("try $dbColumnInt((%s).$toColumnInt(), %s)", value, quoted(column))
		if number do return fmt.aprintf("\"${{(%s).$toColumnInt()}}\"", value)
		return fmt.aprintf("(%s).$toColumn()", value)
	}
	base := sql.base_of(l.cat, pg_type)
	if element, is_array := sql.element_of(l.cat, base); is_array {
		if _, number, is_form := column_form(l, element, origin); is_form && number && l.form_can_fail[origin] {
			return fmt.aprintf("$pgArrayText(try $dbColumnInts(%s.map(item => (item).$toColumnInt()), %s))", value, quoted(column))
		}
		if written.numeric != "" && base_sloppy_type(l, sql.base_of(l.cat, element)) == "$sqldecimal.Decimal" {
			kind := sql.param_numeric_kind(l.engine, written, array = true)
			return fmt.aprintf("$pgArrayText(try $dbNumerics(%s.map(item => %s), %s, %s))", value, encode_expr(l, element, origin, "item", written, checked = true), quoted(written.numeric), quoted(kind))
		}
		return fmt.aprintf("$pgArrayText(%s.map(item => %s))", value, encode_expr(l, element, origin, "item"))
	}
	inner := value
	if bound, ok := l.bindings[origin]; ok {
		// What's read through `unmarshal` is written through `marshal`, so a row holds what the type says, as its JSON would.
		decl := find_type_decl(l.types_ast, bound[len(l.db.qualifier):])
		inner = fmt.aprintf("(%s).%s", value, held_name(decl))
		if decl != nil && unmarshals_from(decl, held_type(l, base, origin)) do inner = fmt.aprintf("(%s).marshal()", value)
	}
	if info := l.cat.types[base]; info != nil && info.kind == 'e' {
		return fmt.aprintf("$enc_%s%s(%s)", l.db.enum_tag, pascal_case(base), inner)
	}
	if strings.has_prefix(base_sloppy_type(l, base), "$sqltime.") do return fmt.aprintf("\"${{%s}}\"", inner)
	switch base_sloppy_type(l, base) {
	case "i16", "i32", "int", "float", "bool", "Uuid":
		return fmt.aprintf("\"${{%s}}\"", inner)
	case "string":
		return inner
	case "Bytes":
		return fmt.aprintf("$dbBlobText(%s)", inner)
	case "$sqldecimal.Decimal":
		if written.numeric == "" do return fmt.aprintf("\"${{%s}}\"", inner)
		check := fmt.aprintf("(%s).$toNumeric(%d, %d, %s)", inner, written.precision, written.scale, numeric_bound(written.precision - written.scale))
		if checked do return check
		kind := sql.param_numeric_kind(l.engine, written)
		return fmt.aprintf("try $dbNumeric(%s, %s, %s)", check, quoted(written.numeric), quoted(kind))
	}
	return fmt.aprintf("(%s).value", inner)
}

// A number written out as `${12.505}` for a `numeric(p,s)` column is refused in the build, as one written in the SQL is. Other values are checked
// when they're sent.
@(private = "file")
numeric_literals_fit :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> bool {
	call, is_call := q.call.v.(Call)
	if !is_call do return true
	ok := true
	for param, i in result.params {
		// A pair's `${m}` is one argument for several parameters, and its amount is checked when it's sent.
		if _, _, spread := spread_of(l, i); spread do continue
		arg := i + 1 - spread_before(l, i)
		if param.numeric == "" || arg >= len(call.args) || q.batch != nil && in_batch(q, i) do continue
		e := call.args[arg].value
		negative := false
		if u, is_unary := e.v.(Unary); is_unary && u.op == .Neg {
			e, negative = u.value, true
		}
		text: string
		#partial switch v in e.v {
		case Int_Lit: text = v.text
		case Float_Lit: text = v.text
		case: continue
		}
		text, _ = strings.replace_all(text, "_", "", context.temp_allocator)
		if negative do text = strings.concatenate({"-", text}, context.temp_allocator)
		if why := sql.numeric_unfit(text, param.precision, param.scale); why != "" {
			report(l.file, call.args[arg].value.pos, call.args[arg].value.end, fmt.tprintf("`%s` %s, so it doesn't fit `%s`, which is `%s`", text, why, param.numeric, sql.param_numeric_kind(l.engine, param)), sql.numeric_unfit_help(l.engine))
			ok = false
		}
	}
	return ok
}

// 10 to the `n`, written out, as what a `numeric(p,s)` holds is less than 10 to the `p - s`.
@(private = "file")
numeric_bound :: proc(n: int) -> string {
	if n >= 0 do return strings.concatenate({"1", strings.repeat("0", n, context.temp_allocator)})
	return strings.concatenate({"0.", strings.repeat("0", -n - 1, context.temp_allocator), "1"})
}

@(private = "file")
Field :: struct {
	name:     string, // in Sloppy
	column:   string, // in SQL
	type:     string, // without `?`
	nullable: bool,
	pg_type:  string,
	origin:   string,
	wrap:     bool, // the target says `T?` where the column can't be NULL
	shape:    ^sql.Json_Shape, // JSON the query built, read into this field's type
	document: string, // the `Marshal` type the target says this JSON is, where the query can't say
	location: int, // where the item of the select list that gives it starts in the query's SQL, or -1
	cell:     int, // which of the row's columns it's read from
	pair:     int, // the pair in `Lower.pairs` it reads, counted from 1, with each part's column in `parts`, or 0
	parts:    []Field,
	pairs_as: string, // `sum(total_amount)` with its currency one value on each row: the amount's origin, which it's read as the part of, and that
	pairs_with: int,  // currency's cell. See `sql.Out_Column`.
	items_optional: bool, // a PostgreSQL array whose elements can be NULL, read as a `List<T?>`
}

@(private = "file")
violation_error :: proc(v: sql.Violation_Kind) -> string {
	switch v {
	case .Unique: return "UniqueViolation"
	case .Foreign_Key: return "ForeignKeyViolation"
	case .Check: return "CheckViolation"
	case .Not_Null: return "NotNullViolation"
	}
	return ""
}

@(private = "file")
type_expr_text :: proc(te: ^Type_Expr) -> (text: string, optional: bool) {
	if te == nil do return "", false
	#partial switch v in te.v {
	case Type_Optional:
		inner, _ := type_expr_text(v.inner)
		return inner, true
	case Type_Name:
		b := strings.builder_make()
		if len(v.parts) == 1 && len(v.args) > 1 && v.parts[0] == tuple_name(len(v.args)) {
			strings.write_byte(&b, '(')
			for arg, i in v.args {
				if i > 0 do strings.write_string(&b, ", ")
				inner, opt := type_expr_text(arg)
				strings.write_string(&b, inner)
				if opt do strings.write_byte(&b, '?')
			}
			strings.write_byte(&b, ')')
			return strings.to_string(b), false
		}
		strings.write_string(&b, strings.join(v.parts, "."))
		if len(v.args) > 0 {
			strings.write_byte(&b, '<')
			for arg, i in v.args {
				if i > 0 do strings.write_string(&b, ", ")
				inner, opt := type_expr_text(arg)
				strings.write_string(&b, inner)
				if opt do strings.write_byte(&b, '?')
			}
			strings.write_byte(&b, '>')
		}
		return strings.to_string(b), false
	}
	return "", false
}

// SQLite is asked first, so it has the final word on syntax and names, and the analyzer only has to work out the types.
@(private = "file")
analyze_query :: proc(l: ^Lower, q: ^Sql_Query) -> (result: sql.Analysis, ok: bool) {
	if l.engine == .Postgres {
		result = sql.analyze(l.cat, q.text, l.money_pairs[:], l.currencies[:], l.zones[:], l.stated_origins[:])
		for e in result.errors do report_sql_error(l, q, e)
		return result, len(result.errors) == 0
	}
	if sql.sqlite_is_utility(q.text) {
		if q.param_count > 0 {
			report(l.file, q.pos, q.end, "a statement like this can't take parameters")
			return {}, false
		}
		return sql.Analysis{kind = .Utility, cardinality = .Count}, true
	}
	columns, failed := sql.sqlite_prepare(l.sqlite, numbered_for_sqlite(q))
	if e, is_error := failed.?; is_error {
		// SQLite says how many values a row has, and not where, which the analyzer does, with what's left over.
		if strings.contains(e.message, " values for ") {
			result = sql.analyze(l.cat, q.text, l.money_pairs[:], l.currencies[:], l.zones[:])
			if len(result.errors) > 0 {
				for each in result.errors do report_sql_error(l, q, each)
				return {}, false
			}
		}
		report_sql_error(l, q, e)
		return {}, false
	}
	result = sql.analyze(l.cat, q.text, l.money_pairs[:], l.currencies[:], l.zones[:])
	for e in result.errors do report_sql_error(l, q, e)
	if len(result.errors) > 0 do return result, false
	if len(result.columns) != columns {
		report(l.file, q.pos, q.end, fmt.tprintf("SQLite says this gives %d columns, and the compiler inferred %d", columns, len(result.columns)), "This is a bug in the compiler. Please report this query.")
		return result, false
	}
	// The analyzer only sees lower case, but `createdAt` should keep the case it was declared with.
	for name, i in sql.sqlite_column_names(l.sqlite, numbered_for_sqlite(q)) {
		if strings.equal_fold(name, result.columns[i].name) do result.columns[i].name = name
	}
	return result, true
}

// `?1` means parameter 1 wherever it first appears, whereas SQLite would number `$1` in the order it sees them.
@(private = "file")
numbered_for_sqlite :: proc(q: ^Sql_Query) -> string {
	out := transmute([]u8)strings.clone(q.text)
	for ph in q.placeholders {
		for i in ph.sql_offset ..< ph.sql_offset + ph.length {
			if out[i] == '$' do out[i] = '?'
		}
	}
	return string(out)
}

// Makes what SQLite needs changed for a `Decimal` (see `sql.Edit`) to the query's text, with its placeholders where they've moved to and copied with what
// an edit copies. SQLite is asked about the result, which it should take as it took the query.
@(private = "file")
edit_for_decimals :: proc(l: ^Lower, q: ^Sql_Query, edits: []sql.Edit) -> bool {
	Moved :: struct {
		from, to, at: int, // the original text from `from` to `to` is now at `at`
	}
	Editing :: struct {
		q:            ^Sql_Query,
		edits:        []sql.Edit,
		b:            strings.Builder,
		placeholders: [dynamic]Sql_Placeholder,
		moved:        [dynamic]Moved,
	}
	copy_text :: proc(e: ^Editing, from, to: int) {
		if to <= from do return
		at := strings.builder_len(e.b)
		append(&e.moved, Moved{from, to, at})
		for ph in e.q.placeholders {
			if ph.sql_offset < from || ph.sql_offset >= to do continue
			moved := ph
			moved.sql_offset = at + ph.sql_offset - from
			append(&e.placeholders, moved)
		}
		strings.write_string(&e.b, e.q.text[from:to])
	}
	// An edit inside one that's been made is made in what that copies. One at the very end of a copy is the outer text's.
	render :: proc(e: ^Editing, from, to: int, outer: bool) {
		pos := from
		for edit in e.edits {
			if edit.at < pos || edit.end > to || (!outer && edit.at == to) do continue
			copy_text(e, pos, edit.at)
			for piece in edit.pieces {
				if piece.text != "" do strings.write_string(&e.b, piece.text)
				else do render(e, piece.from, piece.to, false)
			}
			pos = edit.end
		}
		copy_text(e, pos, to)
	}
	e := Editing{q = q, edits = edits, b = strings.builder_make()}
	render(&e, 0, len(q.text), true)
	moved_to :: proc(e: ^Editing, offset: int) -> int {
		for m in e.moved do if offset >= m.from && offset < m.to do return m.at + offset - m.from
		return offset
	}
	if q.batch != nil {
		q.batch.sql_offset = moved_to(&e, q.batch.sql_offset)
		if q.batch.values_at >= 0 do q.batch.values_at = moved_to(&e, q.batch.values_at)
	}
	slice.sort_by(e.placeholders[:], proc(x, y: Sql_Placeholder) -> bool {return x.sql_offset < y.sql_offset})
	q.text, q.placeholders = strings.to_string(e.b), e.placeholders[:]
	if _, failed := sql.sqlite_prepare(l.sqlite, numbered_for_sqlite(q)); failed != nil {
		report(l.file, q.pos, q.end, fmt.tprintf("SQLite refused this once it was changed for a `Decimal`: %s", failed.?.message), "This is a bug in the compiler. Please report this query.")
		return false
	}
	return true
}

// How SQLite should bind each parameter, since it gets them all as text.
@(private = "file")
param_kinds :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> string {
	b := strings.builder_make()
	for param in result.params {
		kind: u8 = 't'
		switch sql.base_of(l.cat, param.type) {
		case "int8": kind = 'i'
		case "float8": kind = 'f'
		case "bool": kind = 'b'
		case "bytea": kind = 'x'
		}
		strings.write_byte(&b, kind)
	}
	text := strings.to_string(b)
	// A whole list of rows goes in its first parameter, as JSON.
	if q.batch != nil do (transmute([]u8)text)[q.batch.first - 1] = 't'
	return text
}

// What a query was lowered to, which a `set ${...}` checking settles builds on. See `lower_deferred`.
@(private = "file")
Lowered :: struct {
	ok:          bool,
	ok_type:     string,
	error_kinds: []sql.Violation_Kind,
	params:      []sql.Param,
	param_types: []string,
	slots:       []bool, // by parameter: one a change can leave out, which the function takes as a value or a change of one
	whole:       string, // the function for when everything's set, if there are such parameters
}

// `${m}` where a pair's columns are and one value can't go in SQL: a `values` list short of its columns by the rest of the pair's, as `(${id},
// ${price})` for `(id, total_amount, total_currency)`, and the right side of `(total_amount, total_currency) =`, in a `set` or a comparison. It's
// sent as a parameter for each part, so the query is what a psql user would write, and a query that's valid SQL as written is never changed. A
// `${...}` written twice in a query isn't spread.
@(private = "file")
spread_pairs :: proc(l: ^Lower, q: ^Sql_Query) {
	uses := make(map[int]int, context.temp_allocator)
	for ph in q.placeholders do uses[ph.number] += 1
	found := make(map[int]Found_Spread, context.temp_allocator)
	text := q.text
	for ph in q.placeholders {
		if uses[ph.number] != 1 do continue
		i := space_before(text, ph.sql_offset)
		switch {
		case i >= 2 && (text[i - 2:i] == "<>" || text[i - 2:i] == "!="): i -= 2
		case i >= 1 && text[i - 1] == '=': i -= 1
		case: continue
		}
		i = space_before(text, i)
		if i < 1 || text[i - 1] != ')' do continue
		open := strings.last_index_byte(text[:i - 1], '(')
		if open < 0 do continue
		names, listed := column_list(l, text[open + 1:i - 1])
		if !listed do continue
		if pair, order, matched := pair_for(l, "", names); matched do found[ph.number] = Found_Spread{pair, order, true}
	}
	spread_values(l, q, &found, uses)
	if len(found) == 0 do return
	renumbered :: proc(found: map[int]Found_Spread, n: int) -> int {
		out := n
		for m, f in found do if m < n do out += len(f.order) - 1
		return out
	}
	b := strings.builder_make()
	placeholders := make([dynamic]Sql_Placeholder)
	copied := 0
	for ph in q.placeholders {
		strings.write_string(&b, text[copied:ph.sql_offset])
		copied = ph.sql_offset + ph.length
		n := renumbered(found, ph.number)
		f, spread := found[ph.number]
		if !spread {
			written := fmt.tprintf("$%d", n)
			append(&placeholders, Sql_Placeholder{strings.builder_len(b), len(written), n, ph.source, ph.source_end})
			strings.write_string(&b, written)
			continue
		}
		if f.brackets do strings.write_byte(&b, '(')
		for k in 0 ..< len(f.order) {
			if k > 0 do strings.write_string(&b, ", ")
			written := fmt.tprintf("$%d", n + k)
			append(&placeholders, Sql_Placeholder{strings.builder_len(b), len(written), n + k, ph.source, ph.source_end})
			strings.write_string(&b, written)
		}
		if f.brackets do strings.write_byte(&b, ')')
		l.spreads[n - 1] = Sql_Spread{f.pair, f.order}
		q.param_count += len(f.order) - 1
	}
	strings.write_string(&b, text[copied:])
	q.text, q.placeholders = strings.to_string(b), placeholders[:]
}

@(private = "file")
Found_Spread :: struct {
	pair:     int,
	order:    []int,
	brackets: bool, // `($2, $3)` for the right side of `(a, b) =`, and `$2, $3` in a `values` list
}

// Where the text before `at` ends, leaving out spaces.
@(private = "file")
space_before :: proc(text: string, at: int) -> int {
	i := at
	for i > 0 && strings.is_space(rune(text[i - 1])) do i -= 1
	return i
}

// `total_amount, total_currency`, or `o.total_amount, "total_currency"`: the columns' names, or false for anything that isn't only names.
@(private = "file")
column_list :: proc(l: ^Lower, inner: string) -> ([]string, bool) {
	names := make([dynamic]string, context.temp_allocator)
	for item in strings.split(inner, ",", context.temp_allocator) {
		name := strings.trim_space(item)
		if dot := strings.last_index_byte(name, '.'); dot >= 0 do name = name[dot + 1:]
		if len(name) > 2 && name[0] == '"' && name[len(name) - 1] == '"' {
			name = name[1:len(name) - 1]
		} else {
			if name == "" do return nil, false
			for ch in name do if !is_sql_word(u8(ch)) do return nil, false
			name = strings.to_lower(name, context.temp_allocator)
		}
		append(&names, name)
	}
	return names[:], len(names) > 1
}

// The pair whose columns these are, in any order, with which part each is. With no table named, as in a comparison, any pair with these columns,
// as long as all such pairs are of one type.
@(private = "file")
pair_for :: proc(l: ^Lower, relation: string, names: []string) -> (pair: int, order: []int, ok: bool) {
	pair = -1
	for each, p in l.pairs {
		if relation != "" && each.relation != relation do continue
		if len(each.parts) != len(names) do continue
		parts := make([]int, len(names))
		matched := true
		for name, k in names {
			parts[k] = -1
			for part, j in each.parts do if strings.equal_fold(part.column, name) do parts[k] = j
			if parts[k] < 0 do matched = false
		}
		if !matched do continue
		if pair >= 0 && l.pairs[pair].type != each.type do return -1, nil, false
		if pair < 0 do pair, order = p, parts
	}
	return pair, order, pair >= 0
}

// `insert into orders (id, total_amount, total_currency) values (${id}, ${price})`: in each row of `values` that's short of the columns, a `${...}`
// alone where a pair's columns start stands for all of them, as long as that makes the row as long as the columns.
@(private = "file")
spread_values :: proc(l: ^Lower, q: ^Sql_Query, found: ^map[int]Found_Spread, uses: map[int]int) {
	text := q.text
	i := 0
	word :: proc(text: string, i: ^int) -> string {
		i^ = space_after(text, i^)
		from := i^
		for i^ < len(text) && (is_sql_word(text[i^]) || text[i^] == '.' || text[i^] == '"') do i^ += 1
		return text[from:i^]
	}
	if !strings.equal_fold(word(text, &i), "insert") || !strings.equal_fold(word(text, &i), "into") do return
	table := word(text, &i)
	at := space_after(text, i)
	if at < len(text) && is_sql_word(text[at]) {
		if !strings.equal_fold(word(text, &i), "as") do return
		_ = word(text, &i)
	}
	i = space_after(text, i)
	if i >= len(text) || text[i] != '(' do return
	close := strings.index_byte(text[i:], ')')
	if close < 0 do return
	columns, listed := column_list(l, text[i + 1:i + close])
	if !listed do return
	i += close + 1
	if !strings.equal_fold(word(text, &i), "values") do return
	schema, name := "public", table
	if dot := strings.index_byte(table, '.'); dot >= 0 do schema, name = table[:dot], table[dot + 1:]
	if !strings.has_prefix(name, "\"") do name = strings.to_lower(name, context.temp_allocator)
	relation := sql.rel_key(strings.trim(schema, "\""), strings.trim(name, "\""))
	for {
		i = space_after(text, i)
		if i >= len(text) || text[i] != '(' do return
		items, end := row_items(text, i)
		if end < 0 do return
		i = end
		short := len(columns) - len(items)
		if short > 0 {
			at := make(map[int]Found_Spread, context.temp_allocator)
			column := 0
			for item in items {
				if column >= len(columns) do break
				number, alone := alone_placeholder(q, item, uses)
				if alone && short > 0 {
					for width := min(short + 1, len(columns) - column); width > 1; width -= 1 {
						if pair, order, matched := pair_for(l, relation, columns[column:column + width]); matched {
							at[number] = Found_Spread{pair, order, false}
							column += width - 1
							short -= width - 1
							break
						}
					}
				}
				column += 1
			}
			if short == 0 && column == len(columns) do for number, f in at do found^[number] = f
		}
		i = space_after(text, i)
		if i >= len(text) || text[i] != ',' do return
		i += 1
	}
}

@(private = "file")
space_after :: proc(text: string, at: int) -> int {
	i := at
	for i < len(text) && strings.is_space(rune(text[i])) do i += 1
	return i
}

// The items of a row in brackets from `open`, as offsets in the text, and where the row ends, or -1.
@(private = "file")
row_items :: proc(text: string, open: int) -> (items: [][2]int, end: int) {
	out := make([dynamic][2]int, context.temp_allocator)
	depth, from := 0, open + 1
	for i := open; i < len(text); i += 1 {
		switch text[i] {
		case '\'', '"':
			quote := text[i]
			i += 1
			for i < len(text) && text[i] != quote do i += 1
		case '(':
			depth += 1
		case ')':
			depth -= 1
			if depth == 0 {
				append(&out, [2]int{from, i})
				return out[:], i + 1
			}
		case ',':
			if depth == 1 {
				append(&out, [2]int{from, i})
				from = i + 1
			}
		}
	}
	return nil, -1
}

// Whether an item of a row is a `${...}` and nothing else, used once in the query, and which.
@(private = "file")
alone_placeholder :: proc(q: ^Sql_Query, item: [2]int, uses: map[int]int) -> (int, bool) {
	from, to := space_after(q.text, item[0]), space_before(q.text, item[1])
	for ph in q.placeholders do if ph.sql_offset == from && ph.sql_offset + ph.length == to && uses[ph.number] == 1 do return ph.number, true
	return 0, false
}

// Each part of a spread `${m}` has to land in that part's column, which a comparison that named the columns of another table wouldn't.
@(private = "file")
spreads_fit :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> bool {
	for first, spread in l.spreads {
		pair := l.pairs[spread.pair]
		for part, k in spread.order {
			at := first + k
			if at < len(result.params) && result.params[at].origin == pair.parts[part].origin do continue
			for ph in q.placeholders do if ph.number == first + 1 {
				table := pair.relation[strings.index_byte(pair.relation, '.') + 1:]
				report(l.file, pos_at(l.file, ph.source), ph.source_end, fmt.tprintf("this stands for `%s.%s`, a `%s`, and its columns here aren't that table's", table, pair.name, pair.shown), "Write a `${...}` for each column, or bind these columns with `column` too.")
				break
			}
			return false
		}
	}
	return true
}

// Which spread `${m}` a parameter is a part of, by its first parameter, and which part it is.
@(private = "file")
spread_of :: proc(l: ^Lower, i: int) -> (first, k: int, ok: bool) {
	for s, spread in l.spreads do if i >= s && i < s + len(spread.order) do return s, i - s, true
	return 0, 0, false
}

// How many parameters before this one are the later parts of a spread, which the generated function doesn't take, as the pair's value is one.
@(private = "file")
spread_before :: proc(l: ^Lower, i: int) -> int {
	n := 0
	for s, spread in l.spreads do if s < i do n += min(len(spread.order), i - s) - 1
	return n
}

// A pair's `${m}` can be `None` where every one of its columns can be NULL, which sends NULL to each.
@(private = "file")
spread_nullable :: proc(l: ^Lower, result: sql.Analysis, first: int) -> bool {
	for k in 0 ..< len(l.spreads[first].order) do if first + k >= len(result.params) || !result.params[first + k].nullable do return false
	return true
}

// One part of a pair's value, from Sloppy: a record's field, or what `$toColumns` gives in its place.
@(private = "file")
part_of :: proc(l: ^Lower, spread: Sql_Spread, k: int, value: string) -> string {
	pair := l.pairs[spread.pair]
	part := spread.order[k]
	if pair.by_columns do return fmt.aprintf("(%s).$toColumns()[%d]", value, part)
	return fmt.aprintf("(%s).%s", value, pair.parts[part].name)
}

@(private = "file")
lower_query :: proc(l: ^Lower, q: ^Sql_Query) -> (lowered: Lowered) {
	l.query = q
	defer l.query = nil
	if !q.set_expanded {
		q.set_expanded = true
		if !expand_set(l, q) do return
	}
	if q.deferred != 0 {
		lower_deferred(l, q)
		return
	}
	// `${m}` for a pair is sent as a parameter for each part, for this database only: another may have no such pair.
	unspread_text, unspread_placeholders, unspread_count := q.text, q.placeholders, q.param_count
	defer {
		q.text, q.placeholders, q.param_count = unspread_text, unspread_placeholders, unspread_count
		clear(&l.spreads)
	}
	if len(l.pairs) > 0 && q.batch == nil && len(q.set_slots) == 0 do spread_pairs(l, q)
	result, analyzed := analyze_query(l, q)
	if !analyzed do return
	if !guards_hold(l, q, result) do return
	for found in result.lints {
		at, end := sql_error_place(l, q, found.offset)
		keep := Sql_Lint{file = l.file, pos = at, end = end, message = with_sources(l, q, found.message), help = with_sources(l, q, found.help), rule = found.rule}
		said := false
		for other in c.pkg.sql_lints do said ||= other.file == keep.file && other.pos.offset == keep.pos.offset && other.rule == keep.rule
		if !said do append(&c.pkg.sql_lints, keep)
	}
	if !spreads_fit(l, q, result) do return
	// A column of another package's database bound to a type that package keeps private can't be returned here.
	for column in result.columns {
		if type, private := l.private[column.origin]; private {
			report(l.file, q.pos, q.end, fmt.tprintf("`%s` is a `%s`, which `%s` doesn't make public, so a query here can't give it", column.name, type, l.db.from.path), fmt.tprintf("Make it `pub type %s` in `%s`, or give this column its plain type with a cast.", type, l.db.from.path))
			return
		}
		if type, private := private_in_shape(l, column.shape); private {
			report(l.file, q.pos, q.end, fmt.tprintf("`%s` has a `%s` in it, which `%s` doesn't make public, so a query here can't give it", column.name, type, l.db.from.path), fmt.tprintf("Make it `pub type %s` in `%s`, or give this column its plain type with a cast.", type, l.db.from.path))
			return
		}
		l.fitting = Field{column = column.name, location = column.location}
		if !shape_can_be_fields(l, q, column.shape, column.name) do return
	}
	l.fitting = Field{location = -1}
	if !numeric_literals_fit(l, q, result) do return
	if linting {
		writes_fit_rules(l, q, result)
		if result.changes != {} do c.pkg.writing_queries[fmt.aprintf("$sql_%d", q.id)] = written_by(l, q, result)
		if result.begins do c.pkg.begins_by_hand = true
	}
	for param in result.params {
		if type, private := l.private[param.origin]; private {
			report(l.file, q.pos, q.end, fmt.tprintf("a value here is a `%s`, which `%s` doesn't make public, so a query here can't take one", type, l.db.from.path), fmt.tprintf("Make it `pub type %s` in `%s`.", type, l.db.from.path))
			return
		}
	}
	if len(result.params) > q.param_count {
		// `$1` written in the query, which reading it has said is written `${value}` here.
		if wrote_numbered_parameter(l, q) {
			q.broken = true
		} else {
			report(l.file, q.pos, q.end, "this query has more parameters than `${...}`s")
		}
		return
	}
	if len(result.params) > SQL_MAX_PARAMS {
		at, end := q.pos, q.end
		for ph in q.placeholders do if ph.number == SQL_MAX_PARAMS + 1 {
			at, end = pos_at(l.file, ph.source), ph.source_end
			break
		}
		report(l.file, at, end, fmt.tprintf("this query has %d parameters, and at most %d can be sent", len(result.params), SQL_MAX_PARAMS), "Send a list as one parameter, as `in (${ids})` does, or a list of rows as `values ${rows}` does, which sends a parameter for each column.")
		return
	}

	fields := make([dynamic]Field)
	seen_names := make(map[string]bool, allocator = context.temp_allocator)
	for column, cell in result.columns {
		name := camel_case(column.name)
		if len(result.columns) > 1 || q.target != "" {
			// Where the column is named is found only for a mistake, as it counts lines from the start of the file.
			problem, help := "", ""
			if column.name == "?column?" {
				problem, help = "a column here has no name", "Name it with `as`, since it becomes a field."
			} else if !valid_field_name(name) {
				problem, help = fmt.tprintf("the column `%s` can't be a field name", column.name), "Rename it with `as`."
			} else if seen_names[name] {
				problem, help = fmt.tprintf("two columns here are called `%s`", column.name), "Rename one with `as`, since each becomes a field."
			}
			if problem != "" {
				at, end := column_place(l, q, column.location, column.name)
				report(l.file, at, end, problem, help)
				return
			}
			seen_names[name] = true
		}
		type := column.shape != nil ? json_sloppy_type(l, column.shape) : sloppy_type(l, column.type, column.origin)
		items_optional := column.shape == nil && !column.elements_not_null && sql.is_array(l.cat, column.type) && column.origin not_in l.bindings
		if items_optional do type = optional_items(type)
		append(&fields, Field{name = name, column = column.name, type = type, nullable = column.nullable, pg_type = column.type, origin = column.origin, shape = column.shape, location = column.location, cell = cell, pairs_as = column.pairs_as, pairs_with = column.pairs_with, items_optional = items_optional})
	}
	if len(l.pairs) > 0 && !pair_fields(l, q, &fields) do return

	// `select from users` is valid SQL, and returns empty rows.
	if len(fields) == 0 && result.cardinality != .Count {
		report(l.file, q.pos, q.end, "this query doesn't give any columns", "Say what it should give, or use `exists (...)` to ask whether there are rows.")
		return
	}

	row_type := ""
	switch {
	case q.target != "":
		decl := find_type_decl(l.ast, q.target)
		if decl == nil || decl.kind != .Record {
			report(l.file, q.pos, q.end, fmt.tprintf("`%s` isn't a record type declared in this file, so a row can't become one", q.target))
			return
		}
		// A view's fields are worked out only in a file with no mistakes so far, so with one, there's nothing to fit, and that's no news.
		if decl.derived != nil && len(decl.fields) == 0 && len(l.file.diagnostics) > 0 do return
		if !fit_target(l, q, decl, fields[:]) do return
		row_type = q.target
	case len(fields) == 1:
		row_type = fmt.aprintf("%s%s", fields[0].type, fields[0].nullable ? "?" : "")
	case len(fields) > 1:
		row_type = shape_type(l, fields[:])
		note_row_origin(l.ast, row_type, q)
	}

	// The whole signature.
	ok_type := ""
	switch result.cardinality {
	case .Many: ok_type = fmt.aprintf("List<%s>", row_type)
	case .Optional:
		// A nullable column in a row that might be missing is an optional optional, written `Option<T?>`.
		ok_type = strings.has_suffix(row_type, "?") ? fmt.aprintf("Option<%s>", row_type) : fmt.aprintf("%s?", row_type)
	case .One: ok_type = row_type
	case .Count:
		ok_type = "int"
		c.pkg.row_count_queries[fmt.aprintf("$sql_%d", q.id)] = true
	}
	if q.stream {
		#partial switch result.cardinality {
		case .Optional, .One:
			report(l.file, q.pos, q.end, "this gives at most one row, so there's nothing to stream", "Leave out `.stream()`.")
			return
		case .Count:
			report(l.file, q.pos, q.end, "this doesn't give any rows to stream", "Leave out `.stream()`.")
			return
		}
		if len(result.violations) > 0 {
			report(l.file, q.pos, q.end, "a statement that can break a constraint can't be streamed, since which one broke would only be known partway through the rows", "Leave out `.stream()`, and the error says which constraint it was.")
			return
		}
		ok_type = fmt.aprintf("DbStream<%s>", row_type)
	}

	for text in result.notes do if !slice.contains(q.notes[:], text) do append(&q.notes, strings.clone(text))
	error_kinds := make([dynamic]sql.Violation_Kind, context.temp_allocator)
	for v in result.violations {
		if !slice.contains(error_kinds[:], v.kind) do append(&error_kinds, v.kind)
	}
	errors := strings.builder_make()
	for kind in error_kinds do fmt.sbprintf(&errors, "%s | ", violation_error(kind))
	strings.write_string(&errors, "DbError")

	// What SQLite needs changed for a `Decimal`, for this database only: another lowers the query as it's written.
	written_text, written_placeholders, written_batch := q.text, q.placeholders, q.batch != nil ? q.batch^ : Sql_Batch{}
	defer if len(result.edits) > 0 {
		q.text, q.placeholders = written_text, written_placeholders
		if q.batch != nil do q.batch^ = written_batch
	}
	if l.engine == .SQLite && len(result.edits) > 0 && !edit_for_decimals(l, q, result.edits) do return

	out := &l.out
	if q.batch != nil && !check_batch(l, q, result) do return
	// With more than one database, a query is a method of each, so the receiver's type picks one.
	// An `update` whose `set` has a parameter alone on the right of an assignment takes a value there or a change of one. This is then
	// the function for when everything's set, under another name. See `write_set_variants`.
	shape, has_slots := set_shape(l, q, result)
	// A pair's `${m}` is a value: the variants a change can leave out are made a parameter at a time.
	if len(l.spreads) > 0 do has_slots = false
	whole := has_slots ? "_all" : ""
	l.items = make([]bool, len(result.params))
	generics := strings.builder_make(context.temp_allocator)
	if q.batch != nil do strings.write_string(&generics, "$Row")
	for param, i in result.params {
		l.items[i] = takes_items(l, q, param, i)
		if l.items[i] do fmt.sbprintf(&generics, "%s$E%d", strings.builder_len(generics) > 0 ? ", " : "", i + 1)
	}
	written_generics := strings.builder_len(generics) > 0 ? fmt.aprintf("<%s>", strings.to_string(generics)) : ""
	if l.methods {
		fmt.sbprintf(out, "fn %s.$sql_%d%s%s(self", l.db.owner, q.id, whole, written_generics)
	} else {
		fmt.sbprintf(out, "fn $sql_%d%s%s(db: %s", q.id, whole, written_generics, l.db.name)
	}
	if q.batch != nil do strings.write_string(out, ", batch: List<$Row>")
	param_types := make([]string, len(result.params))
	for param, i in result.params {
		if param.type == "" do continue
		if first, k, spread := spread_of(l, i); spread {
			// The function takes the pair's value once, where its first part is.
			if k > 0 do continue
			type := l.pairs[l.spreads[first].pair].type
			param_types[i] = spread_nullable(l, result, first) ? fmt.aprintf("%s?", type) : type
			fmt.sbprintf(out, ", p%d: %s", i + 1, param_types[i])
			continue
		}
		type := sloppy_type(l, param.type, param.origin)
		// A blob on SQLite also takes text, as its bytes.
		if type == "Bytes" do type = param.nullable ? "(string | Bytes)" : "string | Bytes"
		if l.items[i] do type = fmt.aprintf("List<$E%d>", i + 1)
		param_types[i] = param.nullable ? fmt.aprintf("%s?", type) : type
		if in_batch(q, i) {
			fmt.sbprintf(out, ", p%d: mutable fn($Row): %s", i + 1, param_types[i])
		} else {
			fmt.sbprintf(out, ", p%d: %s", i + 1, param_types[i])
		}
	}
	if q.stream do strings.write_string(out, ", fetch: int")
	if q.timeout do strings.write_string(out, ", timeout: int")
	fmt.sbprintf(out, "): Result<%s, %s> {{\n", ok_type, strings.to_string(errors))
	if l.methods do strings.write_string(out, "  let db = self\n")
	if q.batch != nil do write_batch(l, q, result)
	lowered = Lowered{true, ok_type, slice.clone(error_kinds[:]), result.params, param_types, make([]bool, len(result.params)), ""}
	if has_slots {
		for part in shape.parts do if part.param >= 0 do lowered.slots[part.param] = true
		lowered.whole = fmt.aprintf("$sql_%d_all", q.id)
	}

	for param, i in result.params {
		if in_batch(q, i) do continue
		if first, k, spread := spread_of(l, i); spread {
			value := fmt.aprintf("p%d", first + 1)
			if spread_nullable(l, result, first) {
				fmt.sbprintf(out, "  sl_db_param(db, %d, match %s {{\n    Some(value) => Some(%s)\n    None => None\n  }})\n", i, value, encode_expr(l, param.type, param.origin, part_of(l, l.spreads[first], k, "value"), param))
			} else {
				fmt.sbprintf(out, "  sl_db_param(db, %d, Some(%s))\n", i, encode_expr(l, param.type, param.origin, part_of(l, l.spreads[first], k, value), param))
			}
			continue
		}
		value := fmt.aprintf("p%d", i + 1)
		if param.nullable {
			fmt.sbprintf(out, "  sl_db_param(db, %d, match %s {{\n    Some(value) => Some(%s)\n    None => None\n  }})\n", i, value, param_text(l, param, i, "value"))
		} else {
			fmt.sbprintf(out, "  sl_db_param(db, %d, Some(%s))\n", i, param_text(l, param, i, value))
		}
	}
	if slice.contains(l.items, true) do write_items_stub(l, q, result, param_types)

	names := strings.builder_make()
	for column, i in result.columns {
		if i > 0 do strings.write_byte(&names, ',')
		// SQLite's driver counts commas, and a quoted name can contain one.
		name := column.name
		if l.engine == .SQLite do name, _ = strings.replace_all(name, ",", " ")
		strings.write_string(&names, name)
	}
	sent := sent_text(l, q, result)
	// What's sent for a list of rows isn't what SQLite was asked about, so SQLite checks it too.
	if l.engine == .SQLite && q.batch != nil {
		if _, failed := sql.sqlite_prepare(l.sqlite, sent); failed != nil {
			e := failed.?
			report(l.file, q.pos, q.end, fmt.tprintf("a list of rows can't go here: %s", e.message))
			lowered.ok = false
			return
		}
	}
	if q.timeout do strings.write_string(out, "  sl_db_deadline(db, timeout)\n")
	// Only in a program that imports `otel`, so no other pays for this. The `defer` covers an end by panic or cancellation, as whichever end comes first counts.
	traced := c.libraries_imported["otel"]
	if traced {
		operation, table := query_summary(sent, result.kind)
		fmt.sbprintf(out, "  let $q = $dbQuery(%s, %s, %s, %s)\n  defer $dbQueryEnd($q, \"cancelled\")\n", quoted(l.engine == .SQLite ? "sqlite" : "postgresql"), quoted(operation), quoted(table), quoted(strings.trim_space(sent)))
	}
	// The rows are read later, by their own function, and nothing here can fail with anything but a `DbError`.
	if q.stream {
		fmt.sbprintf(out, "  let stream = sl_db_stream(db, %d, %s, %s, %d, %s, $dbFetch(fetch))\n", l.first_query + q.id, quoted(sent), quoted(strings.to_string(names)), len(result.params), quoted(param_kinds(l, q, result)))
		if traced do strings.write_string(out, "  $dbQueryEnd($q, if stream == 0 { sl_db_error_state(db) } else { \"\" })\n")
		fmt.sbprintf(out, "  if stream == 0 {{ return Err($DBX_Error(db)) }}\n  return Ok($dbStream($DBX_Any(db), stream, $sql_%d_%d_row))\n}}\n\n", l.index, q.id)
		fmt.sbprintf(out, "fn $sql_%d_%d_row(db: $DbAny, i: int): Result<%s, DbError> {{\n  return Ok(%s)\n}}\n\n", l.index, q.id, row_type, row_expr(l, fields[:], q.target, row_type, "$dbCell(db, i, %d)"))
		return
	}
	write_run(l, q, result, fields[:], row_type, error_kinds[:], strings.to_string(names), traced, fmt.aprintf("%d", l.first_query + q.id), quoted(sent), fmt.aprintf("%d", len(result.params)), quoted(param_kinds(l, q, result)))
	if has_slots do write_set_variants(l, q, result, shape, fields[:], row_type, ok_type, strings.to_string(errors), error_kinds[:], strings.to_string(names), sent, param_types)
	return
}

// A row as the query's row type, from its cells; `cells` says how to read each column.
@(private = "file")
row_expr :: proc(l: ^Lower, fields: []Field, target: string, row_type: string, cells: string) -> string {
	field_expr :: proc(l: ^Lower, f: Field, index: int, cells: string) -> string {
		if f.pair > 0 do return pair_expr(l, f, cells)
		cell := fmt.aprintf(cells, f.cell)
		decoded :: proc(l: ^Lower, f: Field, text: string) -> string {
			if f.document != "" do return decode_document(l, f.document, text, f.column)
			if f.shape == nil do return decode_expr(l, f.pg_type, f.origin, text, f.column, f.items_optional)
			return fmt.aprintf("try %s(try $sjParse(%s, %s))", json_reader(l, f.shape, f.column), text, quoted(f.column))
		}
		if f.nullable {
			return fmt.aprintf("match %s {{\n      Some(text) => Some(%s)\n      None => None\n    }}", cell, decoded(l, f, "text"))
		}
		value := decoded(l, f, fmt.aprintf("(try $dbRequired(%s, %s))", cell, quoted(f.column)))
		return f.wrap ? fmt.aprintf("Some(%s)", value) : value
	}
	if len(fields) == 1 && target == "" do return field_expr(l, fields[0], 0, cells)
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s {{\n", row_type)
	for f, i in fields {
		fmt.sbprintf(&b, "    %s: %s,\n", f.name, field_expr(l, f, i, cells))
	}
	strings.write_string(&b, "  }")
	return strings.to_string(b)
}

// A pair's value from its columns' cells, each read as its column is: a record's rule is asked of it, and `$fromColumns` makes the rest. When the
// pair can be NULL, all its columns NULL is `None`, and only some of them is a row that can't be read.
@(private = "file")
pair_expr :: proc(l: ^Lower, f: Field, cells: string) -> string {
	pair := l.pairs[f.pair - 1]
	made :: proc(l: ^Lower, pair: Sql_Pair, f: Field, texts: []string) -> string {
		values := make([dynamic]string, context.temp_allocator)
		for part, k in f.parts {
			value := decode_expr(l, part.pg_type, part.origin, texts[k], part.column)
			append(&values, pair.by_columns ? value : fmt.tprintf("%s: %s", pair.parts[k].name, value))
		}
		if pair.by_columns do return fmt.aprintf("try (%s.$fromColumns(%s).mapErr((e) => $dbDecodeError(%s, e.message)))", pair.type, strings.join(values[:], ", "), quoted(f.column))
		record := fmt.aprintf("%s {{ %s }}", pair.type, strings.join(values[:], ", "))
		if pair.ruled do return fmt.aprintf("try (%s.mapErr((e) => $dbDecodeError(%s, \"${{e}}\")))", record, quoted(f.column))
		return record
	}
	texts := make([]string, len(f.parts), context.temp_allocator)
	if f.nullable {
		each := make([dynamic]string, context.temp_allocator)
		for part, k in f.parts {
			append(&each, fmt.tprintf(cells, part.cell))
			texts[k] = fmt.tprintf("parts[%d]", k)
		}
		return fmt.aprintf("match (try $dbParts([%s], %s)) {{\n      Some(parts) => Some(%s)\n      None => None\n    }}", strings.join(each[:], ", "), quoted(f.column), made(l, pair, f, texts))
	}
	for part, k in f.parts do texts[k] = fmt.tprintf("(try $dbRequired(%s, %s))", fmt.tprintf(cells, part.cell), quoted(part.column))
	value := made(l, pair, f, texts)
	return f.wrap ? fmt.aprintf("Some(%s)", value) : value
}

// A pair's columns, each selected once, become one field of the pair's type, where the first of them was. It's named for what the columns have
// before their parts, as `total` for `total_amount` and `total_currency`, and otherwise for the binding.
@(private = "file")
pair_fields :: proc(l: ^Lower, q: ^Sql_Query, fields: ^[dynamic]Field) -> bool {
	for pair, p in l.pairs {
		at := make([]int, len(pair.parts), context.temp_allocator)
		whole := true
		for part, k in pair.parts {
			at[k] = -1
			for f, i in fields do if f.pair == 0 && f.shape == nil && (f.origin == part.origin || f.pairs_as == part.origin) {
				if at[k] >= 0 do whole = false
				at[k] = i
			}
			if at[k] < 0 do whole = false
		}
		if !whole do continue
		// `sum(total_amount) as total_amount` is the pair's amount beside the currency the analyzer says is one value on its row, and only that one.
		summed := -1
		for part, k in pair.parts do if fields[at[k]].origin != part.origin do summed = k
		if summed >= 0 {
			for _, k in pair.parts do if k != summed && fields[at[k]].cell != fields[at[summed]].pairs_with do whole = false
			if !whole do continue
		}
		first, _ := slice.min(at)
		merged := Field{type = pair.type, pair = p + 1, location = fields[first].location, cell = -1}
		parts := make([]Field, len(pair.parts))
		columns := make([dynamic]string, context.temp_allocator)
		before, alike := "", true
		for part, k in pair.parts {
			f := fields[at[k]]
			parts[k] = f
			merged.nullable = merged.nullable || f.nullable
			append(&columns, f.column)
			tail := strings.concatenate({"_", snake_case(part.name)}, context.temp_allocator)
			if !strings.has_suffix(strings.to_lower(f.column, context.temp_allocator), tail) || len(f.column) == len(tail) {
				alike = false
				continue
			}
			named := f.column[:len(f.column) - len(tail)]
			if k == 0 do before = named
			else if !strings.equal_fold(named, before) do alike = false
		}
		// And it's named as the pair's columns are, so `sum(total_amount) as total` stays a number.
		if summed >= 0 && !alike && !strings.equal_fold(fields[at[summed]].column, pair.parts[summed].column) do continue
		merged.parts = parts
		merged.column = strings.join(columns[:], ", ")
		merged.name = camel_case(alike ? before : pair.name)
		out := make([dynamic]Field)
		for f, i in fields {
			if i == first do append(&out, merged)
			if slice.contains(at, i) do continue
			if f.name == merged.name {
				at_place, at_end := column_place(l, q, f.location, f.column)
				report(l.file, at_place, at_end, fmt.tprintf("`%s` and the column `%s` would both be called `%s`", merged.column, f.column, merged.name), "Rename the column with `as`, since each becomes a field.")
				return false
			}
			append(&out, f)
		}
		fields^ = out
	}
	return true
}

// From where a statement runs to the end of its function: the error when it fails, and its rows read into what the query returns.
// `id`, `text`, `count` and `kinds` are Sloppy expressions, since a statement built from what a change sets works them out when it runs.
@(private = "file")
write_run :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, fields: []Field, row_type: string, error_kinds: []sql.Violation_Kind, names: string, traced: bool, id, text, count, kinds: string) {
	out := &l.out
	// SQLite runs an insert's list of rows with a function of its own, which a program with none doesn't link.
	run := q.batch != nil && sqlite_rows(l, q, result) ? "sl_db_run_rows" : "sl_db_run"
	fmt.sbprintf(out, "  let rows = %s(db, %s, %s, %s, %s, %s) else {{\n", run, id, text, quoted(names), count, kinds)
	if traced do strings.write_string(out, "    $dbQueryEnd($q, sl_db_error_state(db))\n")
	if len(error_kinds) > 0 {
		// PostgreSQL's 23001 is a foreign key's too, which the runtime folds into 23503 where a statement can break one.
		folded := l.engine != .SQLite && slice.contains(error_kinds, sql.Violation_Kind.Foreign_Key)
		fmt.sbprintf(out, "    let state = %s(db)\n", folded ? "sl_db_error_violation_state" : "sl_db_error_state")
		for kind in error_kinds {
			switch kind {
			case .Unique:
				strings.write_string(out, "    if state == \"23505\" { return Err(UniqueViolation { constraint: sl_db_error_constraint(db), message: sl_db_error_message(db) }) }\n")
			case .Foreign_Key:
				strings.write_string(out, "    if state == \"23503\" { return Err(ForeignKeyViolation { constraint: sl_db_error_constraint(db), message: sl_db_error_message(db) }) }\n")
			case .Check:
				strings.write_string(out, "    if state == \"23514\" { return Err(CheckViolation { constraint: sl_db_error_constraint(db), message: sl_db_error_message(db) }) }\n")
			case .Not_Null:
				strings.write_string(out, "    if state == \"23502\" { return Err(NotNullViolation { message: sl_db_error_message(db) }) }\n")
			}
		}
	}
	strings.write_string(out, "    return Err($DBX_Error(db))\n  }\n  defer sl_db_clear(rows)\n")
	if traced do strings.write_string(out, "  $dbQueryEnd($q, \"\")\n")

	switch result.cardinality {
	case .Count:
		strings.write_string(out, "  return Ok(sl_db_affected(rows))\n")
	case .Many:
		fmt.sbprintf(out, "  let out: MutList<%s> = MutList.empty()\n  var i = 0\n  while i < sl_db_rows(rows) {{\n    out.push(%s)\n    i += 1\n  }}\n  return Ok(out.freeze())\n", row_type, row_expr(l, fields, q.target, row_type, "sl_db_value(rows, i, %d)"))
	case .Optional:
		// A second row means the claim was wrong, or the database isn't what the schema says, so it's an error rather than a row dropped.
		// Every row has already been read by then, so this costs a comparison.
		fmt.sbprintf(out, "  if sl_db_rows(rows) == 0 {{ return Ok(None) }}\n%s  let i = 0\n  return Ok(Some(%s))\n", more_rows(result, "one row at most"), row_expr(l, fields, q.target, row_type, "sl_db_value(rows, i, %d)"))
	case .One:
		fmt.sbprintf(out, "  if sl_db_rows(rows) == 0 {{ return Err($dbDecodeError(%s, \"the compiler worked out this always gives a row, but it didn't. Please report this query.\")) }}\n%s  let i = 0\n  return Ok(%s)\n", quoted(result.columns[0].name), more_rows(result, "exactly one row"), row_expr(l, fields, q.target, row_type, "sl_db_value(rows, i, %d)"))
	}
	strings.write_string(out, "}\n\n")
}

// The error a reader of one row gives when a second came, for a query the compiler worked out gives `said`.
@(private = "file")
more_rows :: proc(result: sql.Analysis, said: string) -> string {
	// The count is outside the string, which keeps its `sl_db_` as it is.
	return fmt.tprintf("  let $count = sl_db_rows(rows)\n  if $count > 1 {{ return Err($dbDecodeError(%s, \"the compiler worked out this gives %s, but it gave ${{$count}}. The database may differ from its schema, which `sloppy sql verify` checks. If it doesn't, please report this query.\")) }}\n", quoted(result.columns[0].name), said)
}

// A statement's operation and the first table it names, for naming a span and labelling a metric. Both come from the query's text, so there are no more of them than queries in a program.
@(private = "file")
query_summary :: proc(text: string, kind: sql.Statement_Kind) -> (operation: string, table: string) {
	// The words outside any brackets, since a subquery isn't what the statement is about, leaving out strings and comments.
	words := make([dynamic]string, context.temp_allocator)
	depth := 0
	for i := 0; i < len(text); {
		ch := text[i]
		switch {
		case ch == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + 2 + end + 2
		case ch == '\'':
			i += 1
			for i < len(text) && text[i] != '\'' do i += 1
			i += 1
		case ch == '(':
			depth += 1
			i += 1
		case ch == ')':
			depth -= 1
			i += 1
		case ch == '"' || is_sql_word(ch):
			start := i
			for i < len(text) && (is_sql_word(text[i]) || text[i] == '"') {
				if text[i] == '"' {
					i += 1
					for i < len(text) && text[i] != '"' do i += 1
				}
				i += 1
			}
			if depth == 0 do append(&words, text[start:min(i, len(text))])
		case:
			i += 1
		}
	}
	after := proc(words: []string, word: string) -> string {
		for each, i in words do if strings.equal_fold(each, word) && i + 1 < len(words) do return words[i + 1]
		return ""
	}
	switch kind {
	case .Select:
		return "SELECT", unquoted_name(after(words[:], "from"))
	case .Insert:
		return "INSERT", unquoted_name(after(words[:], "into"))
	case .Delete:
		return "DELETE", unquoted_name(after(words[:], "from"))
	case .Merge:
		return "MERGE", unquoted_name(after(words[:], "into"))
	case .Update:
		// `update only t` on PostgreSQL, and `update or ignore t` on SQLite.
		next := after(words[:], "update")
		if strings.equal_fold(next, "only") do next = after(words[:], "only")
		if strings.equal_fold(next, "or") do next = after(words[:], after(words[:], "or"))
		return "UPDATE", unquoted_name(next)
	case .Utility:
		return len(words) > 0 ? strings.to_upper(words[0]) : "OTHER", ""
	}
	return "OTHER", ""
}

@(private = "file")
is_sql_word :: proc(ch: u8) -> bool {
	return ch == '_' || ch == '.' || ch == '$' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch >= 0x80
}

@(private = "file")
unquoted_name :: proc(word: string) -> string {
	out, _ := strings.remove_all(word, "\"")
	return out
}

// Every parameter is sent with its worked-out type, so PostgreSQL can't decide differently. It also lets `${x} is null or a = ${x}`
// prepare, which PostgreSQL otherwise can't type. SQLite numbers `?1` as written, and gets the types by binding. `batch_at` is where a
// list of rows starts in it.
@(private = "file")
sent_text :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, batch_at: ^int = nil) -> string {
	b := strings.builder_make()
	copied := 0
	for ph in q.placeholders {
		if q.batch != nil && ph.sql_offset == q.batch.sql_offset && ph.number == q.batch.first && ph.length == q.batch.length {
			upto := q.batch.values_at >= 0 ? q.batch.values_at : ph.sql_offset
			strings.write_string(&b, q.text[copied:upto])
			if batch_at != nil do batch_at^ = strings.builder_len(b)
			strings.write_string(&b, batch_rows(l, q, result))
			copied = ph.sql_offset + ph.length
			continue
		}
		strings.write_string(&b, q.text[copied:ph.sql_offset])
		copied = ph.sql_offset + ph.length
		if l.engine == .SQLite {
			fmt.sbprintf(&b, "?%d", ph.number)
			continue
		}
		strings.write_string(&b, q.text[ph.sql_offset:copied])
		if ph.number - 1 < len(result.params) {
			type := result.params[ph.number - 1].type
			if type != "" do fmt.sbprintf(&b, "::%s", type)
		}
	}
	strings.write_string(&b, q.text[copied:])
	return strings.to_string(b)
}

@(private = "file")
in_batch :: proc(q: ^Sql_Query, index: int) -> bool {
	return q.batch != nil && index + 1 >= q.batch.first && index + 1 < q.batch.first + q.batch.width
}

// Reports what can't be sent as one list per column, or as JSON.
@(private = "file")
check_batch :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> bool {
	for param, i in result.params {
		if !in_batch(q, i) do continue
		base := sql.base_of(l.cat, param.type)
		if sql.is_array(l.cat, base) {
			report(l.file, q.pos, q.end, "a column that's a list can't take a list of rows yet")
			return false
		}
		if l.engine == .SQLite && base == "bytea" {
			report(l.file, q.pos, q.end, "a blob can't take a list of rows yet", "Write a loop over a single insert, inside a transaction.")
			return false
		}
	}
	return true
}

// Whether a list of rows on SQLite is an insert's own `values`, which is sent a row's placeholders over again, many rows at a time. Anything
// else goes as JSON.
@(private = "file")
sqlite_rows :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> bool {
	if l.engine != .SQLite || q.batch.values_at < 0 || result.kind != .Insert || q.stream do return false
	head := strings.trim_left_space(q.text[:q.batch.values_at])
	return len(head) >= 7 && (strings.equal_fold(head[:6], "insert") || strings.equal_fold(head[:7], "replace"))
}

// The same rows a `values` list would give, in one statement however many there are. PostgreSQL gets a list per column. SQLite gets
// an insert's `values` as one row, which the runtime repeats. It has no arrays, so a list of rows anywhere else is JSON, and its grammar
// wants `where true` between a `select` and an `on conflict`.
@(private = "file")
batch_rows :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> string {
	b := strings.builder_make()
	first := q.batch.first
	if sqlite_rows(l, q, result) {
		strings.write_string(&b, "values (")
		for n in 0 ..< q.batch.width {
			if n > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "?%d", first + n)
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	}
	if l.engine == .SQLite {
		strings.write_string(&b, "select ")
		for n in 0 ..< q.batch.width {
			if n > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "value ->> %d as column%d", n, n + 1)
		}
		fmt.sbprintf(&b, " from json_each(?%d) where true", first)
		return strings.to_string(b)
	}
	strings.write_string(&b, "select ")
	for n in 0 ..< q.batch.width {
		if n > 0 do strings.write_string(&b, ", ")
		if same_each_row(l, q, n) {
			fmt.sbprintf(&b, "$%d::%s", first + n, result.params[first + n - 1].type)
		} else {
			fmt.sbprintf(&b, "column%d", n + 1)
		}
	}
	strings.write_string(&b, " from unnest(")
	listed := 0
	for n in 0 ..< q.batch.width {
		if same_each_row(l, q, n) do continue
		if listed > 0 do strings.write_string(&b, ", ")
		fmt.sbprintf(&b, "$%d::%s[]", first + n, result.params[first + n - 1].type)
		listed += 1
	}
	strings.write_string(&b, ") as __batch(")
	listed = 0
	for n in 0 ..< q.batch.width {
		if same_each_row(l, q, n) do continue
		if listed > 0 do strings.write_string(&b, ", ")
		fmt.sbprintf(&b, "column%d", n + 1)
		listed += 1
	}
	strings.write_byte(&b, ')')
	return strings.to_string(b)
}

// Whether a column of a list of rows goes to PostgreSQL once, as a parameter of its own, rather than as an array with the same value in
// each row. Only while some other column is still an array, since that's what `unnest` counts the rows of. SQLite binds a row's values in
// its own memory, so there's nothing to save there.
@(private = "file")
same_each_row :: proc(l: ^Lower, q: ^Sql_Query, n: int) -> bool {
	if l.engine == .SQLite || len(q.batch.same) == 0 || !q.batch.same[n] do return false
	for same in q.batch.same do if !same do return true
	return false
}

// Calls the row functions once per row, and gives what they return to what sends the rows.
@(private = "file")
write_batch :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) {
	out := &l.out
	first := q.batch.first
	if l.engine == .SQLite && !sqlite_rows(l, q, result) {
		strings.write_string(out, "  let batchRows: MutList<string> = MutList.empty()\n  for row in batch {\n    let cells: MutList<string> = MutList.empty()\n")
		for n in 0 ..< q.batch.width {
			param := result.params[first + n - 1]
			json_of :: proc(l: ^Lower, param: sql.Param, value: string) -> string {
				text := encode_expr(l, param.type, param.origin, value, param)
				// A `Decimal` is a string too, or SQLite would read it as a float.
				base := sql.base_of(l.cat, param.type)
				return base == "text" || base == "numeric" ? fmt.aprintf("sl_db_json_quote(%s)", text) : text
			}
			if param.nullable {
				fmt.sbprintf(out, "    cells.push(match p%d(row) {{\n      Some(value) => %s\n      None => \"null\"\n    }})\n", first + n, json_of(l, param, "value"))
			} else {
				fmt.sbprintf(out, "    cells.push(%s)\n", json_of(l, param, fmt.tprintf("p%d(row)", first + n)))
			}
		}
		strings.write_string(out, "    batchRows.push(\"[${cells.freeze().join(\",\")}]\")\n  }\n")
		fmt.sbprintf(out, "  sl_db_param(db, %d, Some(\"[${{batchRows.freeze().join(\",\")}}]\"))\n", first - 1)
		return
	}
	// The runtime builds what's sent from each value as it comes, so no text is made for a number, and the rows are never a list of their own.
	kinds := strings.builder_make()
	body := strings.builder_make()
	// What's the same in every row is set once, from the first, after the rows: a row's value can come from a query on this connection,
	// which sets parameters of its own.
	once := strings.builder_make()
	for n in 0 ..< q.batch.width {
		param := result.params[first + n - 1]
		if same_each_row(l, q, n) {
			strings.write_byte(&kinds, '-')
			value := fmt.tprintf("p%d(row)", first + n)
			strings.write_string(&once, "  match batch.first() {\n")
			if param.nullable {
				fmt.sbprintf(&once, "    Some(row) => sl_db_param(db, %d, match %s {{\n      Some(value) => Some(%s)\n      None => None\n    }})\n", first + n - 1, value, encode_expr(l, param.type, param.origin, "value", param))
			} else {
				fmt.sbprintf(&once, "    Some(row) => sl_db_param(db, %d, Some(%s))\n", first + n - 1, encode_expr(l, param.type, param.origin, value, param))
			}
			fmt.sbprintf(&once, "    None => sl_db_param(db, %d, None)\n  }}\n", first + n - 1)
			continue
		}
		if param.nullable {
			kind, call := batch_cell(l, param, "value")
			strings.write_byte(&kinds, kind)
			fmt.sbprintf(&body, "    match p%d(row) {{\n      Some(value) => %s\n      None => sl_db_cell_null(db)\n    }}\n", first + n, call)
		} else {
			kind, call := batch_cell(l, param, fmt.tprintf("p%d(row)", first + n))
			strings.write_byte(&kinds, kind)
			fmt.sbprintf(&body, "    %s\n", call)
		}
	}
	// SQLite repeats a row's placeholders, which start after `values `.
	at := 0
	if l.engine == .SQLite {
		_ = sent_text(l, q, result, &at)
		at += len("values ")
	}
	fmt.sbprintf(out, "  sl_db_rows_begin(db, %d, %s, batch.length, %d)\n  defer sl_db_rows_done(db)\n  for row in batch {{\n%s  }}\n  sl_db_rows_end(db)\n%s", first - 1, quoted(strings.to_string(kinds)), at, strings.to_string(body), strings.to_string(once))
}

// How one column of a list of rows is sent, as a letter `sl_pg_rows_begin` or `sl_sqlite_rows_begin` knows, and the call that gives it `value`,
// which is never `None`. On PostgreSQL, a number, a bool, text and an `Instant` go as themselves when the column is exactly that type, and
// anything else, such as a domain, goes as its text. SQLite gets a number or a bool as itself, and anything else as text, bound as its
// parameter's kind says.
@(private = "file")
batch_cell :: proc(l: ^Lower, param: sql.Param, value: string) -> (kind: u8, call: string) {
	base := sql.base_of(l.cat, param.type)
	_, bound := l.bindings[param.origin]
	_, document := is_document(l, param.type, param.origin)
	if l.engine == .SQLite {
		kind = param_kind(l, param)[0]
		if !bound && !document {
			switch base_sloppy_type(l, base) {
			case "int": return kind, fmt.aprintf("sl_db_cell_int(db, %s)", value)
			case "i32", "i16": return kind, fmt.aprintf("sl_db_cell_int(db, int(%s))", value)
			case "float": return kind, fmt.aprintf("sl_db_cell_float(db, %s)", value)
			case "bool": return kind, fmt.aprintf("sl_db_cell_bool(db, %s)", value)
			}
		}
		return kind, fmt.aprintf("sl_db_cell_text(db, %s)", encode_expr(l, param.type, param.origin, value, param))
	}
	if !bound && !document && param.type == base {
		sloppy := base_sloppy_type(l, base)
		switch {
		case base == "int8" && sloppy == "int": return 'i', fmt.aprintf("sl_db_cell_int(db, %s)", value)
		case base == "int4" && sloppy == "i32": return '4', fmt.aprintf("sl_db_cell_int(db, int(%s))", value)
		case base == "int2" && sloppy == "i16": return '2', fmt.aprintf("sl_db_cell_int(db, int(%s))", value)
		case base == "float8" && sloppy == "float": return 'f', fmt.aprintf("sl_db_cell_float(db, %s)", value)
		case base == "bool" && sloppy == "bool": return 'b', fmt.aprintf("sl_db_cell_bool(db, %s)", value)
		case base == "text" && sloppy == "string": return 's', fmt.aprintf("sl_db_cell_text(db, %s)", value)
		case base == "timestamptz" && sloppy == "$sqltime.Instant": return 'z', fmt.aprintf("sl_db_cell_int(db, (%s).epochNanos)", value)
		}
	}
	return 't', fmt.aprintf("sl_db_cell_text(db, %s)", encode_expr(l, param.type, param.origin, value, param))
}

// Rows with the same fields and types are the same type, so queries that agree can share functions.
@(private = "file")
shape_type :: proc(l: ^Lower, fields: []Field) -> string {
	shape := strings.builder_make()
	base_name := strings.builder_make()
	strings.write_string(&base_name, "Row")
	for f in fields {
		fmt.sbprintf(&shape, "%s:%s%s,", f.name, f.type, f.nullable ? "?" : "")
		fmt.sbprintf(&base_name, "_%s", f.name)
	}
	key := strings.to_string(shape)
	if name, ok := l.shared.rows[key]; ok do return name
	name := strings.to_string(base_name)
	for n := 2; (name in l.shared.row_names); n += 1 do name = fmt.aprintf("%s_%d", strings.to_string(base_name), n)
	l.shared.row_names[name] = 1
	l.shared.rows[key] = name
	fmt.sbprintf(&l.shared.types, "pub type %s = {{\n", name)
	for f in fields do fmt.sbprintf(&l.shared.types, "  %s: %s%s,\n", f.name, f.type, f.nullable ? "?" : "")
	strings.write_string(&l.shared.types, "}\n\n")
	return name
}

// `db.sql<User> { ... }`: every field needs a column of its type, and every column a field, so nothing is dropped.
@(private = "file")
fit_target :: proc(l: ^Lower, q: ^Sql_Query, decl: ^Type_Decl, fields: []Field) -> bool {
	ok := true
	ordered := make([dynamic]Field)
	defer l.fitting = Field{location = -1}
	for &declared in decl.fields {
		found := false
		for &f in fields {
			if f.name != declared.name do continue
			found = true
			l.fitting = f
			text, optional := type_expr_text(declared.type)
			if f.nullable && !optional {
				report_fit(l, q, fmt.tprintf("the column `%s` can be NULL, but `%s.%s` is `%s`", f.column, decl.name, declared.name, text), fmt.tprintf("Make the field `%s?`, or use `coalesce` in the query.", text))
				ok = false
			} else if f.pair > 0 {
				if !same_sql_type(f.type, text) {
					report_fit(l, q, fmt.tprintf("the columns `%s` are a `%s`, but `%s.%s` is `%s`", f.column, l.pairs[f.pair - 1].shown, decl.name, declared.name, text))
					ok = false
				}
			} else if f.shape != nil && text == sloppy_type(l, f.pg_type, f.origin) {
				// A field typed `Json` takes it as it is, unread.
				f.shape, f.type = nil, text
			} else if document, fits := document_target(l, q, f.shape, base_sloppy_type(l, f.pg_type), f.origin, without_optional(declared.type)); fits {
				f.shape, f.document, f.type = nil, document, text
				ok = ok && document != ""
			} else if f.shape != nil {
				f.shape = fit_shape(l, q, f.shape, without_optional(declared.type), f.column)
				if f.shape == nil do ok = false
			} else if f.items_optional && same_sql_type(optional_items(text), f.type) {
				report_fit(l, q, fmt.tprintf("an element of the column `%s` can be NULL, but `%s.%s` is `%s`", f.column, decl.name, declared.name, text), items_help(l, f.column, f.origin, text))
				ok = false
			} else if !f.items_optional && sql.is_array(l.cat, f.pg_type) && same_sql_type(f.type, text) == false && same_sql_type(optional_items(f.type), text) {
				// None of its elements is NULL, and the field can hold one that is.
				f.items_optional, f.type = true, text
			} else if wider, widens := widened(f.type, text); widens {
				// Read as the wider type, which loses nothing.
				f.pg_type, f.type = wider, text
			} else if !same_sql_type(f.type, text) {
				shown := shown_type(f.type)
				help := narrowing_help(l, f.type, text)
				// `type BookmarkId(int)` for an `int` column: a `column` line says the column is one.
				if of := find_type_decl(l.ast, text); help == "" && of != nil && of.kind == .Distinct && of.target != nil {
					if name, is_name := of.target.v.(Type_Name); is_name && same_sql_type(f.type, strings.join(name.parts, ".", context.temp_allocator)) {
						// The origin is `public.bookmarks.id`, and the line names the table and the column.
						place := strings.split(f.origin, ".", context.temp_allocator)
						if len(place) > 2 do place = place[len(place) - 2:]
						help = fmt.tprintf("Add `column %s: %s` after the `schema` to read and write the column as that type.", len(place) == 2 ? strings.join(place, ".", context.temp_allocator) : fmt.tprintf("TABLE.%s", f.column), text)
					}
				}
				report_fit(l, q, fmt.tprintf("the column `%s` is `%s`, but `%s.%s` is `%s`", f.column, shown, decl.name, declared.name, text), help)
				ok = false
			}
			f.wrap = optional && !f.nullable
		}
		if !found {
			at, end := target_place(l, q)
			report(l.file, at, end, fmt.tprintf("`%s.%s` has no column in this query", decl.name, declared.name))
			ok = false
		}
	}
	for f in fields {
		found := false
		for declared in decl.fields {
			if declared.name == f.name do found = true
		}
		if !found {
			l.fitting = f
			report_fit(l, q, fmt.tprintf("the column `%s` has nowhere to go: `%s` has no field `%s`", f.column, decl.name, f.name))
			ok = false
		}
	}
	return ok
}

// The program says what JSON is where the query can't: keys that come from rows, or JSON of no known shape. A `Marshal` type reads it, and what doesn't fit
// is a decode error, as for a column bound to one. SQLite's JSON is text, so there a plain column needs a `column` binding to say it's JSON at all, and only what's
// worked out can be taken for it. A type that doesn't say `Marshal` is asked by the checker whether it can be read.
@(private = "file")
document_target :: proc(l: ^Lower, q: ^Sql_Query, s: ^sql.Json_Shape, column_type, origin: string, te: ^Type_Expr) -> (name: string, fits: bool) {
	if s != nil && s.kind != .Map && s.kind != .Value do return "", false
	if origin in l.bindings do return "", false
	if column_type == "string" && origin != "" && (s == nil || s.kind == .Value) do return "", false
	written, is_name := te.v.(Type_Name)
	if !is_name || len(written.parts) != 1 do return "", false
	decl := find_type_decl(l.ast, written.parts[0])
	if decl == nil || !holds_document(l, column_type, decl) do return "", false
	if says_marshal(decl) == nil {
		at, end := column_place(l, q, l.fitting.location, l.fitting.column)
		append(&c.pkg.sql_wire_asks, Sql_Wire_Ask{decl.name, fmt.aprintf("the column `%s`", l.fitting.column), at, end, false, false})
	}
	return decl.name, true
}

// Generated code calls a library's types, as `time.Instant` and `decimal.Decimal`, by names a program can't have written. A program can write it as
// `time.Instant`, as `Instant` if it imported that, or under another name for the package.
@(private = "file")
same_sql_type :: proc(generated, written: string) -> bool {
	if generated == written do return true
	// Inside a list, as `List<$sqldecimal.Decimal?>` against `List<Decimal?>`: each name without what it's qualified by.
	if strings.contains_rune(generated, '<') do return unqualified(generated) == unqualified(written)
	if !library_bound(generated) do return false
	name := generated[strings.index_byte(generated, '.') + 1:]
	return written == name || strings.has_suffix(written, fmt.tprintf(".%s", name))
}

// A type's text with every package that qualifies a name in it taken off, as `List<decimal.Decimal?>` and `List<$sqldecimal.Decimal?>` are `List<Decimal?>`.
// A `$` starts a word, as the names generated code gives the standard library's packages do.
@(private = "file")
unqualified :: proc(type: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	word_start := 0
	for i := 0; i < len(type); i += 1 {
		c := type[i]
		if c == '.' {
			// What's before it since the word began is a package's name.
			resize(&b.buf, len(b.buf) - (i - word_start))
			word_start = i + 1
			continue
		}
		strings.write_byte(&b, c)
		if !(c == '_' || c == '$' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= '0' && c <= '9') do word_start = i + 1
	}
	return strings.to_string(b)
}

// A whole number that goes into a field that holds more, as an `int4` column into an `int`, loses nothing, so it's read as that. `wider` is the SQL type
// it's read as. The other way round could lose something, so that's still an error.
@(private = "file")
widened :: proc(column_type, field_type: string) -> (wider: string, ok: bool) {
	switch column_type {
	case "i16":
		if field_type == "i32" do return "int4", true
		if field_type == "int" do return "int8", true
	case "i32":
		if field_type == "int" do return "int8", true
	}
	return "", false
}

// Why an array's elements can be NULL, and what says they aren't: `list` is what was wanted, as `List<string>`.
@(private = "file")
items_help :: proc(l: ^Lower, column, origin, list: string) -> string {
	written := column
	if dot := strings.last_index_byte(origin, '.'); dot >= 0 do written = origin[dot + 1:]
	line := ""
	if origin != "" {
		table := strings.has_prefix(origin, "public.") ? origin[len("public."):] : origin
		line = fmt.tprintf(", or say none ever is with `column %s: %s`", table, list)
	}
	return fmt.tprintf("Leave them out with `array_remove(%s, NULL)` in the query%s. A PostgreSQL array can hold NULL unless something rules it out.", written, line)
}

// What to do about a number that won't fit its field: make the field the column's type, or, on PostgreSQL, cast the column to the field's.
@(private = "file")
narrowing_help :: proc(l: ^Lower, column_type, field_type: string) -> string {
	if column_type == "float" && field_type == "f32" do return "Make the field `float`, which holds what any SQL float can."
	if !narrower(column_type, field_type) do return ""
	if l.engine == .SQLite do return fmt.tprintf("Make the field `%s`, as SQLite's whole numbers are 64-bit.", column_type)
	return fmt.tprintf("Make the field `%s`, or cast it in the query with `::%s`, which fails the query for a value that doesn't fit.", column_type, field_type == "i16" ? "int2" : "int4")
}

// The same for `column users.id: UserId`, where `UserId` holds less than the column.
@(private = "file")
binding_help :: proc(column_type, held, name: string) -> string {
	if !narrower(column_type, held) do return ""
	return fmt.tprintf("Make it `type %s(%s)`, which takes any value of the column.", name, column_type)
}

// Whether both are whole numbers, and the second holds less.
@(private = "file")
narrower :: proc(column_type, field_type: string) -> bool {
	rank :: proc(t: string) -> int {
		switch t {
		case "i16": return 1
		case "i32": return 2
		case "int": return 3
		}
		return 0
	}
	return rank(column_type) > 0 && rank(field_type) > 0 && rank(field_type) < rank(column_type)
}

@(private = "file")
without_optional :: proc(te: ^Type_Expr) -> ^Type_Expr {
	if opt, is_optional := te.v.(Type_Optional); is_optional do return opt.inner
	return te
}

// `db.sql<Author> { ... }` where `Author.posts` is a `List<Post>`: like a row, the JSON's objects must fit the records they go into. Returns the shape with
// those records written on it, or nil after reporting why.
@(private = "file")
fit_shape :: proc(l: ^Lower, q: ^Sql_Query, s: ^sql.Json_Shape, te: ^Type_Expr, path: string) -> ^sql.Json_Shape {
	text, _ := type_expr_text(te)
	mismatch :: proc(l: ^Lower, q: ^Sql_Query, s: ^sql.Json_Shape, text, path: string) -> ^sql.Json_Shape {
		report_fit(l, q, fmt.tprintf("`%s` is `%s` here, but where it's going is `%s`", path, json_sloppy_type(l, s), text))
		return nil
	}
	name, is_name := te.v.(Type_Name)
	if s.kind == .Map || s.kind == .Value {
		column_type := s.kind == .Map ? "JsonText" : base_sloppy_type(l, s.type)
		if document, fits := document_target(l, q, s, column_type, s.origin, te); fits {
			if document == "" do return nil
			return new_clone(sql.Json_Shape{kind = .Value, type = s.kind == .Map ? "json" : s.type, target = document})
		}
	}
	switch s.kind {
	case .Value:
		if wider, widens := widened(sloppy_type(l, s.type, s.origin), text); widens {
			fitted := new_clone(s^)
			fitted.type = wider
			return fitted
		}
		return same_sql_type(sloppy_type(l, s.type, s.origin), text) ? s : mismatch(l, q, s, text, path)
	case .List, .Map:
		container := s.kind == .List ? "List" : "Map"
		arguments := s.kind == .List ? 1 : 2
		if !is_name || len(name.parts) != 1 || name.parts[0] != container || len(name.args) != arguments do return mismatch(l, q, s, text, path)
		if s.kind == .Map {
			if key, _ := type_expr_text(name.args[0]); key != "string" do return mismatch(l, q, s, text, path)
		}
		element := name.args[arguments - 1]
		element_text, optional := type_expr_text(element)
		if s.element_nullable && !optional {
			help := fmt.tprintf("Make it `%s?` in there.", element_text)
			if s.from_array do help = fmt.tprintf("Make it `%s?` in there, or leave them out with `array_remove(..., NULL)` in the query. A PostgreSQL array can hold NULL.", element_text)
			report_fit(l, q, fmt.tprintf("an item of `%s` can be NULL, but where it's going is `%s`", path, text), help)
			return nil
		}
		fitted := new_clone(s^)
		fitted.element = fit_shape(l, q, s.element, without_optional(element), fmt.tprintf("%s[]", path))
		fitted.element_wrap = optional && !s.element_nullable
		return fitted.element != nil ? fitted : nil
	case .Tuple:
		if !is_name || len(name.parts) != 1 || name.parts[0] != tuple_name(len(s.fields)) || len(name.args) != len(s.fields) do return mismatch(l, q, s, text, path)
		fields := make([]sql.Json_Field, len(s.fields))
		copy(fields, s.fields)
		ok := true
		for &f, i in fields {
			position := fmt.tprintf("%s[%d]", path, i)
			item_text, optional := type_expr_text(name.args[i])
			if f.nullable && !optional {
				report_fit(l, q, fmt.tprintf("`%s` can be NULL, but where it's going is `%s`", position, item_text), fmt.tprintf("Make it `%s?` in there.", item_text))
				ok = false
				continue
			}
			f.shape = fit_shape(l, q, f.shape, without_optional(name.args[i]), position)
			ok = ok && f.shape != nil
			f.wrap = optional && !f.nullable
		}
		if !ok do return nil
		fitted := new_clone(s^)
		fitted.fields = fields
		return fitted
	case .Object:
		decl: ^Type_Decl
		if is_name && len(name.parts) == 1 do decl = find_type_decl(l.ast, name.parts[0])
		if decl == nil || decl.kind != .Record {
			report_fit(l, q, fmt.tprintf("`%s` is an object, but `%s` isn't a record type declared in this file, so it can't become one", path, text))
			return nil
		}
		fields := make([]sql.Json_Field, len(s.fields))
		copy(fields, s.fields)
		ok := true
		for &declared in decl.fields {
			found := false
			for &f in fields {
				if camel_case(f.name) != declared.name do continue
				found = true
				field_text, optional := type_expr_text(declared.type)
				if f.nullable && !optional {
					report_fit(l, q, fmt.tprintf("`%s.%s` can be NULL, but `%s.%s` is `%s`", path, f.name, decl.name, declared.name, field_text), fmt.tprintf("Make the field `%s?`, or use `coalesce` in the query.", field_text))
					ok = false
					continue
				}
				f.shape = fit_shape(l, q, f.shape, without_optional(declared.type), fmt.tprintf("%s.%s", path, f.name))
				ok = ok && f.shape != nil
				f.wrap = optional && !f.nullable
			}
			if !found {
				report_fit(l, q, fmt.tprintf("`%s.%s` has nothing in `%s`", decl.name, declared.name, path))
				ok = false
			}
		}
		for f in fields {
			found := false
			for declared in decl.fields do found = found || declared.name == camel_case(f.name)
			if !found {
				report_fit(l, q, fmt.tprintf("`%s.%s` has nowhere to go: `%s` has no field `%s`", path, f.name, decl.name, camel_case(f.name)))
				ok = false
			}
		}
		if !ok do return nil
		fitted := new_clone(s^)
		fitted.fields, fitted.target = fields, decl.name
		return fitted
	}
	return nil
}

@(private = "file")
private_in_shape :: proc(l: ^Lower, s: ^sql.Json_Shape) -> (type: string, private: bool) {
	if s == nil do return "", false
	if t, found := l.private[s.origin]; found do return t, true
	if t, found := private_in_shape(l, s.element); found do return t, true
	for f in s.fields {
		if t, found := private_in_shape(l, f.shape); found do return t, true
	}
	return "", false
}

// Keys become fields as columns do, so one object can't have both `createdAt` and `created_at`.
@(private = "file")
shape_can_be_fields :: proc(l: ^Lower, q: ^Sql_Query, s: ^sql.Json_Shape, path: string) -> bool {
	if s == nil do return true
	for f, i in s.fields {
		for other in s.fields[i + 1:] {
			if s.kind == .Object && camel_case(f.name) == camel_case(other.name) {
				report_fit(l, q, fmt.tprintf("`%s` and `%s` in `%s` are both the field `%s`", f.name, other.name, path, camel_case(f.name)), "Rename one, since each key becomes a field.")
				return false
			}
		}
		if !shape_can_be_fields(l, q, f.shape, fmt.tprintf("%s.%s", path, f.name)) do return false
	}
	return shape_can_be_fields(l, q, s.element, fmt.tprintf("%s[]", path))
}

@(private = "file")
json_fields :: proc(l: ^Lower, s: ^sql.Json_Shape) -> []Field {
	fields := make([]Field, len(s.fields))
	for f, i in s.fields do fields[i] = Field{name = camel_case(f.name), column = f.name, type = json_sloppy_type(l, f.shape), nullable = f.nullable, location = -1}
	return fields
}

@(private = "file")
json_sloppy_type :: proc(l: ^Lower, s: ^sql.Json_Shape) -> string {
	switch s.kind {
	case .Value:
		return s.target != "" ? s.target : sloppy_type(l, s.type, s.origin)
	case .List:
		return fmt.aprintf("List<%s%s>", json_sloppy_type(l, s.element), s.element_nullable || s.element_wrap ? "?" : "")
	case .Map:
		return fmt.aprintf("Map<string, %s%s>", json_sloppy_type(l, s.element), s.element_nullable || s.element_wrap ? "?" : "")
	case .Tuple:
		b := strings.builder_make()
		strings.write_byte(&b, '(')
		for f, i in s.fields {
			if i > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "%s%s", json_sloppy_type(l, f.shape), f.nullable || f.wrap ? "?" : "")
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case .Object:
		return s.target != "" ? s.target : shape_type(l, json_fields(l, s))
	}
	return "JsonText"
}

@(private = "file")
use_time :: proc(l: ^Lower) {
	if "$sqltime" in c.pkg.sql_qualifiers do return
	here, file := c.pkg, c.file
	library := library_package(find_library("time"))
	c.pkg, c.file = here, file
	enter_phase(.Lower)
	c.pkg.sql_qualifiers["$sqltime"] = library
}

// A `numeric` is a `Decimal`, which a file that runs the query needn't import: its methods come with the value.
@(private = "file")
use_decimal :: proc(l: ^Lower) {
	if "$sqldecimal" in c.pkg.sql_qualifiers do return
	here, file := c.pkg, c.file
	library := library_package(find_library("decimal"))
	c.pkg, c.file = here, file
	enter_phase(.Lower)
	c.pkg.sql_qualifiers["$sqldecimal"] = library
}

// Generated code calls the library by a name no file can have imported it as, and a program that reads no JSON from a query never loads it.
@(private = "file")
use_json :: proc(l: ^Lower) {
	if l.shared.json_used do return
	l.shared.json_used = true
	here, file := c.pkg, c.file
	library := library_package(find_library("json"))
	// What decoding reports is `format`'s, which `json` has loaded already.
	problems := library_package(find_library("format"))
	c.pkg, c.file = here, file
	enter_phase(.Lower)
	c.pkg.sql_qualifiers["$sqljson"] = library
	c.pkg.sql_qualifiers["$sqlformat"] = problems
	strings.write_string(&l.shared.types, `fn $sjParse(text: string, column: string): Result<$sqljson.Value, DbError> {
  return $sqljson.parse(text, maxBytes: text.length).mapErr((e) => $dbDecodeError(column, "${e}"))
}

fn $sjProblems(e: $sqlformat.Problems): string {
  // A problem with the value as a whole has no fields to name.
  return e.problems.map((p) => if p.fields.length == 0 { p.message } else { "${p.fields.join(", ")}: ${p.message}" }).join("; ")
}

fn $sjText(v: $sqljson.Value, column: string): Result<string, DbError> {
  return match v {
    .Text(s) => Ok(s)
    .Number(n) => Ok(n.text)
    .Flag(b) => Ok("${b}")
    .Null => Err($dbDecodeError(column, "there's no value here, but the compiler inferred there's always one"))
    _ => Ok($sqljson.write(v)) // text in SQLite that's JSON the query can't say the shape of, which is what it would be in a column of its own
  }
}

fn $sjBool(v: $sqljson.Value, column: string): Result<bool, DbError> {
  return match v {
    .Flag(b) => Ok(b)
    .Number(n) => Ok(n.text != "0")
    _ => Err($dbDecodeError(column, "this isn't true or false"))
  }
}

fn $sjEntries(v: $sqljson.Value, column: string): Result<List<MapEntry<string, $sqljson.Value>>, DbError> {
  return match v {
    .Fields(fields) => Ok(fields.entries())
    _ => Err($dbDecodeError(column, "this isn't an object"))
  }
}

fn $sjItems(v: $sqljson.Value, column: string): Result<List<$sqljson.Value>, DbError> {
  return match v {
    .Items(items) => Ok(items)
    _ => Err($dbDecodeError(column, "this isn't a list"))
  }
}

// SQLite only knows text is JSON until it crosses a subquery, and then it's written as a string.
fn $sjNested(v: $sqljson.Value, column: string): Result<$sqljson.Value, DbError> {
  return match v {
    .Text(text) => $sjParse(text, column)
    _ => Ok(v)
  }
}

// What's stored as JSON's text: SQLite's is text already, as a string of JSON, and PostgreSQL's is the value itself.
fn $sjStored(v: $sqljson.Value): string {
  return match v {
    .Text(text) => text
    _ => $sqljson.write(v)
  }
}

// A union of names in SQLite's text: its JSON without the quotes, and back. A row that has the quotes, as they were once written, still reads.
fn $sjName(json: string): string { return json.slice(1, to: json.length - 1) }

fn $sjNamed(text: string): string {
  if text.startsWith("\"") { return text }
  return $sqljson.encode(text)
}

// PostgreSQL writes times differently in JSON, and a value shouldn't depend on how it got here.
fn $sjTime(text: string, zoned: bool): string {
  let spaced = text.replace("T", " ")
  if zoned && spaced.length > 6 && spaced.endsWith(":00") {
    let sign = spaced.byteAt(spaced.length - 6)
    if sign == 0x2b || sign == 0x2d { return spaced.slice(0, to: spaced.length - 3) }
  }
  return spaced
}

`)
}

// A function from the JSON at `path` to the shape's type, so a list's items can `try`. `path` is in its errors, so it's written once and costs nothing until an error happens.
@(private = "file")
json_reader :: proc(l: ^Lower, s: ^sql.Json_Shape, path: string) -> string {
	use_json(l)
	key := fmt.aprintf("%s@%s", shape_key(s), path)
	if name, seen := l.json_readers[key]; seen do return name
	name := fmt.aprintf("$js_%d_%d", l.index, len(l.json_readers) + 1)
	l.json_readers[key] = name
	type := json_sloppy_type(l, s)
	b := strings.builder_make()
	fmt.sbprintf(&b, "fn %s(v: $sqljson.Value): Result<%s, DbError> {{\n", name, type)
	doc := "v"
	if l.engine == .SQLite {
		fmt.sbprintf(&b, "  let doc = try $sjNested(v, %s)\n", quoted(path))
		doc = "doc"
	}
	item_type := ""
	if s.element != nil do item_type = fmt.aprintf("%s%s", json_sloppy_type(l, s.element), s.element_nullable || s.element_wrap ? "?" : "")
	switch s.kind {
	case .List:
		fmt.sbprintf(&b, "  let out: MutList<%s> = MutList.empty()\n  for item in try $sjItems(%s, %s) {{\n", item_type, doc, quoted(path))
		fmt.sbprintf(&b, "    out.push(%s)\n  }}\n  return Ok(out.freeze())\n}}\n\n", json_expr(l, s.element, s.element_nullable, s.element_wrap, "item", fmt.tprintf("%s[]", path)))
	case .Map:
		fmt.sbprintf(&b, "  let out: MutMap<string, %s> = MutMap.empty()\n  for entry in try $sjEntries(%s, %s) {{\n", item_type, doc, quoted(path))
		fmt.sbprintf(&b, "    out.put(entry.key, %s)\n  }}\n  return Ok(out.freeze())\n}}\n\n", json_expr(l, s.element, s.element_nullable, s.element_wrap, "entry.value", fmt.tprintf("%s[]", path)))
	case .Tuple:
		strings.write_string(&b, "  return Ok((")
		for f, i in s.fields {
			if i > 0 do strings.write_string(&b, ", ")
			strings.write_string(&b, json_expr(l, f.shape, f.nullable, f.wrap, fmt.tprintf("(%s.at(%d) ?? $sqljson.Value.Null)", doc, i), fmt.tprintf("%s[%d]", path, i)))
		}
		strings.write_string(&b, "))\n}\n\n")
	case .Object:
		fmt.sbprintf(&b, "  return Ok(%s {{\n", type)
		for f in s.fields {
			fmt.sbprintf(&b, "    %s: %s,\n", camel_case(f.name), json_expr(l, f.shape, f.nullable, f.wrap, fmt.tprintf("(%s.get(%s) ?? $sqljson.Value.Null)", doc, quoted(f.name)), fmt.tprintf("%s.%s", path, f.name)))
		}
		strings.write_string(&b, "  })\n}\n\n")
	case .Value:
	}
	strings.write_string(&l.decls, strings.to_string(b))
	return name
}

@(private = "file")
shape_key :: proc(s: ^sql.Json_Shape) -> string {
	b := strings.builder_make()
	fmt.sbprintf(&b, "%v:%s:%s:%s:%v:%v", s.kind, s.type, s.origin, s.target, s.element_nullable, s.element_wrap)
	if s.element != nil do strings.write_string(&b, shape_key(s.element))
	for f in s.fields do fmt.sbprintf(&b, "{%s:%v:%v:%s}", f.name, f.nullable, f.wrap, shape_key(f.shape))
	return strings.to_string(b)
}

@(private = "file")
json_expr :: proc(l: ^Lower, s: ^sql.Json_Shape, nullable, wrap: bool, value, path: string) -> string {
	if nullable {
		return fmt.aprintf("match %s {{\n      .Null => None\n      present => Some(%s)\n    }}", value, json_expr(l, s, false, false, "present", path))
	}
	if wrap do return fmt.aprintf("Some(%s)", json_expr(l, s, false, false, value, path))
	if s.kind != .Value do return fmt.aprintf("try %s(%s)", json_reader(l, s, path), value)
	base := sql.base_of(l.cat, s.type)
	_, document := is_document(l, s.type, s.origin)
	if base_sloppy_type(l, base) == "bool" && !document {
		value := fmt.aprintf("try $sjBool(%s, %s)", value, quoted(path))
		if bound, is_bound := l.bindings[s.origin]; is_bound do return fmt.aprintf("%s(%s)", bound, value)
		return value
	}
	text: string
	switch {
	case base == "json" || base == "jsonb" || document || s.target != "":
		text = fmt.aprintf(l.engine == .SQLite ? "$sjStored(%s)" : "$sqljson.write(%s)", value)
	case l.engine == .Postgres && (base == "timestamp" || base == "timestamptz" || base == "timetz"):
		text = fmt.aprintf("$sjTime(try $sjText(%s, %s), %v)", value, quoted(path), base != "timestamp")
	case:
		text = fmt.aprintf("(try $sjText(%s, %s))", value, quoted(path))
	}
	if s.target != "" do return decode_document(l, s.target, text, path)
	return decode_expr(l, s.type, s.origin, text, path)
}

// One assignment of an `update`'s `set`, as `name = $1`, and the parameter that is its whole right side, or -1 if the right side is anything else.
@(private = "file")
Set_Part :: struct {
	from, to: int, // in the statement's text
	param:    int, // 0-based
}

// An `update`, cut where a change that leaves something out would cut it: its table, each assignment, and what comes after them.
@(private = "file")
Set_Shape :: struct {
	parts:           []Set_Part,
	table_from, table_to: int,
	list_from, list_to:   int,
	where_from, where_to: int, // from the `set` list's end to `returning`, or to the end
	joined:          int, // after the `from` of `update ... from`, where the other tables are, or -1
	returning_from:  int, // what `returning` returns, or -1
	slots:           int, // how many of the parts a change can leave out
}

// Where the next SQL word from `at` is, outside any bracket, string or comment, or `from == to` at the end. Anything that isn't a word
// is skipped, except `(`, `)`, `,` and `=`, which are returned as words of their own when outside every bracket.
@(private = "file")
next_sql_word :: proc(text: string, at: int, depth: ^int) -> (from, to: int) {
	i := at
	for i < len(text) {
		ch := text[i]
		switch {
		case ch == '-' && i + 1 < len(text) && text[i + 1] == '-':
			for i < len(text) && text[i] != '\n' do i += 1
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + 2 + end + 2
		case ch == '\'' || ch == '"':
			i += 1
			for i < len(text) && text[i] != ch do i += 1
			i += 1
		case ch == '(' || ch == '[':
			depth^ += 1
			i += 1
		case ch == ')' || ch == ']':
			depth^ -= 1
			i += 1
		case depth^ == 0 && (ch == ',' || ch == '=' || ch == ';'):
			return i, i + 1
		case is_sql_word(ch) || ch == '$':
			start := i
			for i < len(text) && (is_sql_word(text[i]) || text[i] == '$' || text[i] == '.') do i += 1
			if depth^ == 0 do return start, i
		case:
			i += 1
		}
	}
	return len(text), len(text)
}

// What a change can leave out of this statement, if anything: an assignment whose right side is one parameter used nowhere else, since
// leaving it out must leave nothing needing its value.
@(private = "file")
set_shape :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> (shape: Set_Shape, ok: bool) {
	if result.kind != .Update || q.stream || q.batch != nil do return
	text := q.text
	depth := 0
	from, to := next_sql_word(text, 0, &depth)
	if !strings.equal_fold(text[from:to], "update") do return
	shape.table_from = to
	for {
		from, to = next_sql_word(text, to, &depth)
		if from == to do return
		if strings.equal_fold(text[from:to], "set") do break
	}
	shape.table_to, shape.list_from = from, to
	shape.returning_from, shape.joined = -1, -1
	parts := make([dynamic]Set_Part)
	part_from, equals := to, -1
	end_part :: proc(parts: ^[dynamic]Set_Part, text: string, part_from, part_to, equals: int) {
		from, to := part_from, part_to
		for from < to && strings.is_space(rune(text[from])) do from += 1
		for to > from && strings.is_space(rune(text[to - 1])) do to -= 1
		part := Set_Part{from, to, -1}
		if equals > from {
			right := strings.trim_space(text[equals + 1:to])
			if len(right) > 1 && right[0] == '$' {
				number, digits := 0, true
				for ch in right[1:] {
					digits = digits && ch >= '0' && ch <= '9'
					number = number * 10 + int(ch - '0')
				}
				if digits do part.param = number - 1
			}
		}
		append(parts, part)
	}
	list_end := len(text)
	for {
		from, to = next_sql_word(text, to, &depth)
		if from == to {
			break
		}
		word := text[from:to]
		switch {
		case word == ",":
			end_part(&parts, text, part_from, from, equals)
			part_from, equals = to, -1
		case word == "=":
			if equals < 0 do equals = from
		case word == ";":
			return // more than one statement can't be split like this
		case strings.equal_fold(word, "from"):
			// `update ... from`: reading the row back as a `select` joins its other tables too.
			list_end, shape.joined = from, to
		case strings.equal_fold(word, "where") || strings.equal_fold(word, "returning"):
			list_end = from
		}
		if list_end < len(text) do break
	}
	end_part(&parts, text, part_from, list_end, equals)
	shape.list_to, shape.where_from, shape.where_to = list_end, list_end, len(text)
	// `returning`, which comes after any `where`.
	depth = 0
	for at := list_end; true; {
		from, to = next_sql_word(text, at, &depth)
		if from == to do break
		if text[from:to] == ";" do return
		if strings.equal_fold(text[from:to], "returning") {
			shape.where_to, shape.returning_from = from, to
			break
		}
		at = to
	}
	// What `set ${patch}` wrote out can be left out whatever its right side is, as `home = json_set(home, $2 ->> '$[0]', $2 -> '$[1]')`,
	// since that has only one parameter, however often it reads it.
	for &part in parts {
		if part.param >= 0 do continue
		number, numbers := -1, 0
		for ph in q.placeholders do if ph.sql_offset >= part.from && ph.sql_offset < part.to && ph.number != number {
			number = ph.number
			numbers += 1
		}
		if numbers == 1 && slice.contains(q.set_slots[:], number) do part.param = number - 1
	}
	// A parameter written twice is in the text twice, and can't be left out of only one place. One that `set ${patch}` wrote is left out
	// everywhere it is, if that's all in this one.
	for &part in parts {
		if part.param < 0 || part.param >= len(result.params) {
			part.param = -1
			continue
		}
		uses := 0
		for ph in q.placeholders do if ph.number == part.param + 1 do uses += 1
		if slice.contains(q.set_slots[:], part.param + 1) {
			for ph in q.placeholders do if ph.number == part.param + 1 && ph.sql_offset >= part.from && ph.sql_offset < part.to do uses -= 1
			uses += 1
		}
		param := result.params[part.param]
		if uses != 1 || param.type == "" || sloppy_type(l, param.type, param.origin) == "Bytes" do part.param = -1
		if part.param >= 0 do shape.slots += 1
	}
	if shape.slots == 0 do return
	if shape.slots > 10 {
		report(l.file, q.pos, q.end, fmt.tprintf("this `update` sets %d columns from a parameter each, and a change can leave out any of up to 10", shape.slots), "Split it in two. Each combination is a statement of its own.")
		return
	}
	shape.parts = parts[:]
	return shape, true
}

// How SQLite should bind one parameter. See `param_kinds`.
@(private = "file")
param_kind :: proc(l: ^Lower, param: sql.Param) -> string {
	switch sql.base_of(l.cat, param.type) {
	case "int8": return "i"
	case "float8": return "f"
	case "bool": return "b"
	case "bytea": return "x"
	}
	return "t"
}

// A `set` that takes changes. The statement for when everything's set is `$sql_N_all`, the one any `update` has. `$sql_N_some` takes
// a `FieldChange` for each assignment that can be left out, and sends only what's set: a separate statement for each combination, put
// together at run time from the pieces of the checked one, since every subset of a valid `set` is valid. If nothing is set, no `update`
// is sent: with a `returning` it reads the row with the same `where`, and without one it's done. A query calls `$sql_N`, which is made
// for what it's called with, so a call given only values is just `$sql_N_all`.
@(private = "file")
write_set_variants :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis, shape: Set_Shape, fields: []Field, row_type, ok_type, errors: string, error_kinds: []sql.Violation_Kind, names: string, sent: string, param_types: []string) {
	out := &l.out
	is_slot := make([]bool, len(result.params), context.temp_allocator)
	bit := make([]int, len(result.params), context.temp_allocator)
	slots := 0
	for part in shape.parts {
		if part.param < 0 do continue
		is_slot[part.param], bit[part.param] = true, slots
		slots += 1
	}
	// A connection prepares a statement by its number, and each combination is a statement. A query's own number is one more than those
	// before it, so the first free one is one past what's been counted.
	base := c.sql_queries + 1
	c.sql_queries += 1 << uint(slots)
	head :: proc(out: ^strings.Builder, l: ^Lower, q: ^Sql_Query, suffix, generics: string) {
		if l.methods {
			fmt.sbprintf(out, "fn %s.$sql_%d%s%s(self", l.db.owner, q.id, suffix, generics)
		} else {
			fmt.sbprintf(out, "fn $sql_%d%s%s(db: %s", q.id, suffix, generics, l.db.name)
		}
	}
	call :: proc(l: ^Lower, q: ^Sql_Query, suffix: string) -> string {
		return l.methods ? fmt.aprintf("db.$sql_%d%s(", q.id, suffix) : fmt.aprintf("$sql_%d%s(db, ", q.id, suffix)
	}

	// What a query calls: made for what it's given, it's the statement any `update` has when none of its arguments is a change.
	generics := strings.builder_make(context.temp_allocator)
	for _, i in result.params {
		if is_slot[i] do fmt.sbprintf(&generics, "%s$C%d", strings.builder_len(generics) > 0 ? ", " : "<", i + 1)
		// An array that takes optional items, and isn't a change, is a `List<$E1>` here too.
		if !is_slot[i] && l.items[i] do fmt.sbprintf(&generics, "%s$E%d", strings.builder_len(generics) > 0 ? ", " : "<", i + 1)
	}
	strings.write_string(&generics, ">")
	// A value for a nullable column may or may not be optional itself; which one is asked where this is made, since nothing made for
	// a type is wrapped unless told to be.
	value_of :: proc(param: sql.Param, i: int) -> string {
		if !param.nullable do return fmt.aprintf("p%d", i + 1)
		return fmt.aprintf("match type $C%d {{\n      Option => p%d\n      _ => Some(p%d)\n    }}", i + 1, i + 1, i + 1)
	}
	params, passed, values := strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator), strings.builder_make(context.temp_allocator)
	for param, i in result.params {
		if param.type == "" do continue
		if is_slot[i] {
			fmt.sbprintf(&params, ", p%d: $C%d", i + 1, i + 1)
		} else {
			fmt.sbprintf(&params, ", p%d: %s", i + 1, param_types[i])
		}
		fmt.sbprintf(&passed, "%sp%d", strings.builder_len(passed) > 0 ? ", " : "", i + 1)
		fmt.sbprintf(&values, "%s%s", strings.builder_len(values) > 0 ? ", " : "", is_slot[i] ? value_of(param, i) : fmt.aprintf("p%d", i + 1))
	}
	if q.timeout {
		strings.write_string(&params, ", timeout: int")
		strings.write_string(&passed, ", timeout")
		strings.write_string(&values, ", timeout")
	}
	head(out, l, q, "", strings.to_string(generics))
	fmt.sbprintf(out, "%s): Result<%s, %s> {{\n", strings.to_string(params), ok_type, errors)
	if l.methods do strings.write_string(out, "  let db = self\n")
	strings.write_string(out, "  return ")
	closes := 0
	for _, i in result.params {
		if !is_slot[i] do continue
		fmt.sbprintf(out, "match type $C%d {{\n    FieldChange => %s%s)\n    _ => ", i + 1, call(l, q, "_some"), strings.to_string(passed))
		closes += 1
	}
	fmt.sbprintf(out, "%s%s)\n", call(l, q, "_all"), strings.to_string(values))
	for _ in 0 ..< closes do strings.write_string(out, "  }\n")
	strings.write_string(out, "}\n\n")

	// With a change among its arguments, which is known where it's made: a change is asked whether it's set, and anything else is set.
	head(out, l, q, "_some", strings.to_string(generics))
	fmt.sbprintf(out, "%s): Result<%s, %s> {{\n", strings.to_string(params), ok_type, errors)
	if l.methods do strings.write_string(out, "  let db = self\n")
	// Each argument as a change, whatever it was given as: a value becomes a change that sets it. The rest of this then knows what everything is.
	for param, i in result.params {
		if !is_slot[i] do continue
		if l.items[i] {
			// A list that takes optional items has no name here for what they are, so it's made its text where it's known, in each arm.
			text :: proc(l: ^Lower, param: sql.Param, value: string) -> string {
				if !param.nullable do return items_text_of(l, param, value)
				return fmt.aprintf("match %s {{\n        Some(list) => Some(%s)\n        None => None\n      }}", value, items_text_of(l, param, "list"))
			}
			fmt.sbprintf(out, "  let c%d: FieldChange<string%s> = match type $C%d {{\n    FieldChange => match p%d {{\n      .Set(v) => FieldChange.Set(%s)\n      .Keep => FieldChange.Keep\n    }}\n    _ => FieldChange.Set(%s)\n  }}\n", i + 1, param.nullable ? "?" : "", i + 1, i + 1, text(l, param, "v"), text(l, param, value_of(param, i)))
			continue
		}
		fmt.sbprintf(out, "  let c%d: FieldChange<%s> = match type $C%d {{\n    FieldChange => p%d\n    _ => FieldChange.Set(%s)\n  }}\n", i + 1, param_types[i], i + 1, i + 1, value_of(param, i))
	}
	strings.write_string(out, "  var $mask = 0\n")
	for _, i in result.params {
		if is_slot[i] do fmt.sbprintf(out, "  if c%d.isSet() {{ $mask = $mask | %d }}\n", i + 1, 1 << uint(bit[i]))
	}
	all := strings.builder_make(context.temp_allocator)
	for param, i in result.params {
		if param.type == "" do continue
		fmt.sbprintf(&all, is_slot[i] ? "%sc%d.$set()" : "%sp%d", strings.builder_len(all) > 0 ? ", " : "", i + 1)
	}
	if q.timeout do strings.write_string(&all, ", timeout")
	// A list that takes optional items is its text by now, so then the statement is put together as for any other mask.
	items_slot := false
	for _, i in result.params do if is_slot[i] && l.items[i] do items_slot = true
	if !items_slot do fmt.sbprintf(out, "  if $mask == %d {{ return %s%s) }}\n", (1 << uint(slots)) - 1, call(l, q, "_all"), strings.to_string(all))
	// If nothing is set, there's no `update` at all, unless the statement always sets something, as `updated_at = now()`.
	nothing_left := true
	for part in shape.parts do nothing_left = nothing_left && part.param >= 0
	if nothing_left && shape.returning_from < 0 do strings.write_string(out, "  if $mask == 0 { return Ok(0) }\n")
	strings.write_string(out, "  let $t = MutList.empty<string>()\n  let $k = MutList.empty<string>()\n  var $n = 0\n")
	for _, i in result.params do fmt.sbprintf(out, "  var $i%d = -1\n", i + 1)

	// A piece of the statement as written, with each parameter in it given the next number and its value the first time it's reached,
	// since what's sent has only the parameters of the pieces in it.
	piece :: proc(out: ^strings.Builder, l: ^Lower, q: ^Sql_Query, result: sql.Analysis, is_slot: []bool, from, to: int, indent: string) {
		copied := from
		reached := make([dynamic]int, context.temp_allocator)
		for j := 0; j < len(q.placeholders); j += 1 {
			ph := q.placeholders[j]
			if ph.sql_offset < from || ph.sql_offset >= to do continue
			i := ph.number - 1
			param := result.params[i]
			// One that `set ${patch}` reads more than once is given its number where it's first reached here. Where it's read again, each
			// time after the last with only text between, it's the text with its place after each.
			if slice.contains(reached[:], ph.number) {
				texts := strings.builder_make(context.temp_allocator)
				for ; j < len(q.placeholders); j += 1 {
					again := q.placeholders[j]
					if again.number != ph.number || again.sql_offset >= to do break
					fmt.sbprintf(&texts, "%s, ", quoted(q.text[copied:again.sql_offset]))
					copied = again.sql_offset + again.length
				}
				j -= 1
				fmt.sbprintf(out, "%s$t.push([%s\"\"].join($dbPlace(%s, $i%d, %s)))\n", indent, strings.to_string(texts), quoted(l.engine == .SQLite ? "?" : "$"), i + 1, quoted(l.engine == .SQLite || param.type == "" ? "" : fmt.tprintf("::%s", param.type)))
				continue
			}
			if ph.sql_offset > copied do fmt.sbprintf(out, "%s$t.push(%s)\n", indent, quoted(q.text[copied:ph.sql_offset]))
			copied = ph.sql_offset + ph.length
			append(&reached, ph.number)
			value := is_slot[i] ? fmt.aprintf("c%d.$set()", i + 1) : fmt.aprintf("p%d", i + 1)
			fmt.sbprintf(out, "%sif $i%d < 0 {{\n%s  $i%d = $n\n%s  $n += 1\n", indent, i + 1, indent, i + 1, indent)
			text :: proc(l: ^Lower, param: sql.Param, i: int, slot: bool, value: string) -> string {
				// A change's list that takes optional items is its text already.
				if i < len(l.items) && l.items[i] && slot do return value
				return param_text(l, param, i, value)
			}
			if param.nullable {
				fmt.sbprintf(out, "%s  sl_db_param(db, $i%d, match %s {{\n%s    Some(value) => Some(%s)\n%s    None => None\n%s  }})\n", indent, i + 1, value, indent, text(l, param, i, is_slot[i], "value"), indent, indent)
			} else {
				fmt.sbprintf(out, "%s  sl_db_param(db, $i%d, Some(%s))\n", indent, i + 1, text(l, param, i, is_slot[i], value))
			}
			fmt.sbprintf(out, "%s  $k.push(%s)\n%s}}\n", indent, quoted(param_kind(l, param)), indent)
			as_type := l.engine == .SQLite || param.type == "" ? "" : fmt.aprintf("::%s", param.type)
			fmt.sbprintf(out, "%s$t.push($dbPlace(%s, $i%d, %s))\n", indent, quoted(l.engine == .SQLite ? "?" : "$"), i + 1, quoted(as_type))
		}
		if to > copied do fmt.sbprintf(out, "%s$t.push(%s)\n", indent, quoted(q.text[copied:to]))
	}

	if nothing_left && shape.returning_from >= 0 {
		strings.write_string(out, "  if $mask == 0 {\n    $t.push(\"select \")\n")
		piece(out, l, q, result, is_slot, shape.returning_from, len(q.text), "    ")
		strings.write_string(out, "    $t.push(\" from \")\n")
		piece(out, l, q, result, is_slot, shape.table_from, shape.table_to, "    ")
		// `update users set ... from teams where ...` reads `from users, teams where ...`, so it gets the rows the `update` would have had.
		if shape.joined >= 0 {
			strings.write_string(out, "    $t.push(\", \")\n")
			piece(out, l, q, result, is_slot, shape.joined, shape.where_to, "    ")
		} else {
			strings.write_string(out, "    $t.push(\" \")\n")
			piece(out, l, q, result, is_slot, shape.where_from, shape.where_to, "    ")
		}
		strings.write_string(out, "  } else {\n")
	} else {
		strings.write_string(out, "  if true {\n")
	}
	piece(out, l, q, result, is_slot, 0, shape.list_from, "    ")
	strings.write_string(out, "    $t.push(\" \")\n    var $first = true\n")
	for part in shape.parts {
		indent := "    "
		if part.param >= 0 {
			fmt.sbprintf(out, "    if c%d.isSet() {{\n", part.param + 1)
			indent = "      "
		}
		fmt.sbprintf(out, "%sif !$first {{ $t.push(\", \") }}\n%s$first = false\n", indent, indent)
		piece(out, l, q, result, is_slot, part.from, part.to, indent)
		if part.param >= 0 do strings.write_string(out, "    }\n")
	}
	strings.write_string(out, "    $t.push(\" \")\n")
	piece(out, l, q, result, is_slot, shape.list_to, len(q.text), "    ")
	strings.write_string(out, "  }\n")

	if q.timeout do strings.write_string(out, "  sl_db_deadline(db, timeout)\n")
	traced := c.libraries_imported["otel"]
	if traced {
		operation, table := query_summary(sent, result.kind)
		fmt.sbprintf(out, "  let $q = $dbQuery(%s, %s, %s, %s)\n  defer $dbQueryEnd($q, \"cancelled\")\n", quoted(l.engine == .SQLite ? "sqlite" : "postgresql"), quoted(operation), quoted(table), quoted(strings.trim_space(sent)))
	}
	write_run(l, q, result, fields, row_type, error_kinds, names, traced, fmt.aprintf("%d + $mask", base), "$t.freeze().join(\"\")", "$n", "$k.freeze().join(\"\")")
}

// `update users set ${patch} where ...`: a change, written out as an assignment for each field it can set, to the column that field is
// read from in a row, as `trialEnds` is `trial_ends`. A change of a nested record goes into the JSON column that holds that record.
// `${patch.home}` is the change of a nested record, reached by its fields. Where the change's type is written in the function the query
// is in, as a parameter's is, it's written out here. Otherwise it's only known once it's checked, and `lower_deferred` writes it out for
// each change it could be. It can sit beside other assignments, as in `set ${patch}, version = version + 1`, and each `${...}` that is a
// whole item of the list is one. False if one can't be written out (already reported).
@(private = "file")
expand_set :: proc(l: ^Lower, q: ^Sql_Query) -> bool {
	// One at a time, since writing one out moves what's after it; what it writes has no `${...}` by itself.
	for {
		table, from, to, found := whole_in_set(q.text, q.deferred)
		if !found do return true
		before, deferred := q.text, q.deferred
		if !expand_whole(l, q, table, from, to) do return false
		// If it isn't a change this can write out, it's a value or another database's table, and is checked as written. One left for
		// checking is passed over, and the search goes on after it.
		if q.text == before && q.deferred == deferred do return true
	}
}

// The table of an `update`, and the first parameter that's an item of its `set` list by itself, as `$1` in `set $1, version = version + 1`.
// `skip` is a parameter to pass over.
@(private = "file")
whole_in_set :: proc(text: string, skip := 0) -> (table: string, from, to: int, found: bool) {
	depth := 0
	from, to = next_sql_word(text, 0, &depth)
	if !strings.equal_fold(text[from:to], "update") do return
	table_from := to
	for {
		from, to = next_sql_word(text, to, &depth)
		if from == to do return
		if strings.equal_fold(text[from:to], "set") do break
	}
	table = strings.trim_space(text[table_from:from])
	item_from := to
	for {
		from, to = next_sql_word(text, to, &depth)
		word := text[from:to]
		ends := from == to || word == ";" || strings.equal_fold(word, "where") || strings.equal_fold(word, "returning") || strings.equal_fold(word, "from")
		if !ends && word != "," do continue
		start, end := item_from, from
		for start < end && strings.is_space(rune(text[start])) do start += 1
		for end > start && strings.is_space(rune(text[end - 1])) do end -= 1
		if end - start > 1 && text[start] == '$' {
			digits, number := true, 0
			for ch in text[start + 1:end] {
				digits = digits && ch >= '0' && ch <= '9'
				number = number * 10 + int(ch - '0')
			}
			if digits && number != skip do return table, start, end, true
		}
		if ends do return
		item_from = to
	}
}

// Writes out the parameter from `from` to `to` in the `set` list as the change it's given.
@(private = "file")
expand_whole :: proc(l: ^Lower, q: ^Sql_Query, table: string, from, to: int) -> bool {
	number, at, ok := whole_param(q, from, to)
	if !ok do return true
	call := &q.call.v.(Call)
	if number >= len(call.args) do return true
	// `patch`, or `patch.home`: its name and the fields after it.
	whole := call.args[number].value
	steps := make([dynamic]string, context.temp_allocator)
	root := whole
	for {
		field, is_field := root.v.(Field_Expr)
		if !is_field do break
		inject_at(&steps, 0, field.name)
		root = field.base
	}
	name, is_name := root.v.(Ident)
	d: ^Type_Decl
	home: ^Package
	if is_name do d, home = change_named(l, q, name.name)
	if d == nil {
		// A list of rows is sent as it's written, so it can't wait to be told which change this is.
		if q.batch != nil {
			if !is_name || len(steps) > 0 do return refuse_set(l, q, at, "what a `set` takes whole is a change, by its name", "Give it a name first, as `let patch: UpdateUser = ...`, and write `set ${patch}`. One column is `name = ${...}`.")
			return refuse_set(l, q, at, fmt.tprintf("a `set` takes a change whole, and what `%s` is isn't written in this function", name.name), fmt.tprintf("Say so where it's declared, as a parameter does, or `let %s: UpdateUser = ...`. One column is `name = ${{...}}`.", name.name))
		}
		// What it is is known once it's checked, and `lower_deferred` writes it out for each change it could be. That's one `${...}` a
		// statement, as each would multiply the others' statements.
		if q.deferred != 0 && q.deferred != number {
			return refuse_set(l, q, at, "a `set` can take one change whose type isn't written where it's declared, and this is a second", "Write this one's type where it's declared, as a parameter's is, or as `let patch: UpdateUser = ...`.")
		}
		q.deferred = number
		return true
	}
	items, params, expanded := set_items(l, q, table, from, to, number, at, d, home, name.name, steps[:])
	if !expanded do return false
	args := make([dynamic]Call_Arg)
	append(&args, ..call.args[:])
	for item, i in items {
		arg := Call_Arg{pos = whole.pos, value = written_value(l, item.value, whole, i, len(steps) > 0)}
		if i == 0 do args[params[i]] = arg
		else do append(&args, arg)
	}
	call.args = args[:]
	return true
}

// The parameter from `from` to `to` in the `set` list, if it's written once and is a value of its own.
@(private = "file")
whole_param :: proc(q: ^Sql_Query, from, to: int) -> (number: int, at: Sql_Placeholder, ok: bool) {
	for ch in q.text[from + 1:to] {
		if ch < '0' || ch > '9' do return
		number = number * 10 + int(ch - '0')
	}
	uses := 0
	for ph in q.placeholders {
		if ph.number != number do continue
		at = ph
		uses += 1
	}
	_, is_call := q.call.v.(Call)
	return number, at, is_call && uses == 1 && at.sql_offset == from
}

// Writes the change `d`, reached from `access` through `steps`, into the statement in place of the parameter from `from` to `to`: an
// assignment for each field it can set, each with a parameter of its own, the first being `number`. Gives what each one's value is, as
// Sloppy, and its parameter. Nothing, and true, if there's nothing here to write it into. False if it can't be written (already reported).
@(private = "file")
set_items :: proc(l: ^Lower, q: ^Sql_Query, table: string, from, to, number: int, at: Sql_Placeholder, d: ^Type_Decl, home: ^Package, access: string, steps: []string) -> (items: []Set_Item, params: []int, ok: bool) {
	text := q.text
	// The table's columns, to find each field's.
	schema, relation := "", table
	if space := strings.index_any(relation, " \t\n"); space >= 0 do relation = relation[:space]
	if dot := strings.index_byte(relation, '.'); dot >= 0 do schema, relation = relation[:dot], relation[dot + 1:]
	rel := l.cat.relations[sql.rel_key(schema, strings.trim(relation, "\""))] or_else nil
	if rel == nil {
		// The statement's own check reports this. Another of the package's databases may have the table, and is asked next.
		q.set_expanded = false
		return nil, nil, true
	}
	x := Set_Expansion{l = l, q = q, at = at, rel = rel, relation = relation, from = home, row = d}

	// Down to what's taken whole: a change of a required record is its fields, and the last can be of an optional one, whose `Clear`
	// then writes NULL to each column it would have set.
	access := access
	reached := d
	reach: Set_Reach
	for step, i in steps {
		f := field_named(reached, step)
		if f == nil do return nil, nil, true // which checking reports
		kind, inner := change_kind(&x, f^)
		if kind == .Plain {
			column := column_of(rel, step)
			return nil, nil, refuse_set(l, q, at, fmt.tprintf("`%s.%s` is a change of one field, which a `set` takes by its column", access, step), fmt.tprintf("Write `%s = ${{%s.%s}}`.", column != nil ? column.name : "some_column", access, step))
		}
		if !rule_allows(&x, reached, step) do return nil, nil, false
		if inner == nil do return nil, nil, true
		if i == len(steps) - 1 && column_of(rel, step) != nil {
			// It has its own column, which `set ${patch}` would write it to.
			if !rules_hold(&x, inner) || !expand_field(&x, reached, f^, access, {}) do return nil, nil, false
			reached = nil
			break
		}
		value := strings.concatenate({access, ".", step})
		switch {
		case kind == .Nested:
			access = value
		case i < len(steps) - 1:
			return nil, nil, refuse_set(l, q, at, fmt.tprintf("`%s` can be missing, so a `set` can't reach what's inside it", value), "Write the columns out from what its `.Merge(...)` holds.")
		case:
			n := next_name(&x)
			reach = Set_Reach{prefix = fmt.aprintf("$sqlIn(%s, (%s) => ", value, n), suffix = ")", cleared = value}
			access = n
			set_helpers(l)
		}
		reached = inner
		x.row = inner
	}
	if reached != nil && (!rules_hold(&x, reached) || !expand_change(&x, reached, access, reach)) do return nil, nil, false
	if len(x.items) == 0 do return nil, nil, refuse_set(l, q, at, fmt.tprintf("`%s` sets nothing", d.name), "")

	b := strings.builder_make()
	strings.write_string(&b, text[:from])
	placeholders := make([dynamic]Sql_Placeholder)
	for ph in q.placeholders do if ph.sql_offset < from do append(&placeholders, ph)
	numbers := make([]int, len(x.items))
	for item, i in x.items {
		param := number
		if i > 0 {
			q.param_count += 1
			param = q.param_count
		}
		numbers[i] = param
		fmt.sbprintf(&b, "%s%s", i > 0 ? ", " : "", item.before)
		written := fmt.aprintf("$%d", param)
		append(&placeholders, Sql_Placeholder{strings.builder_len(b), len(written), param, at.source, at.source_end})
		strings.write_string(&b, written)
		for text in item.between {
			strings.write_string(&b, text)
			append(&placeholders, Sql_Placeholder{strings.builder_len(b), len(written), param, at.source, at.source_end})
			strings.write_string(&b, written)
		}
		strings.write_string(&b, item.after)
		append(&q.set_slots, param)
	}
	moved := strings.builder_len(b) - to
	strings.write_string(&b, text[to:])
	for ph in q.placeholders {
		if ph.sql_offset < to do continue
		later := ph
		later.sql_offset += moved
		append(&placeholders, later)
	}
	q.text, q.placeholders = strings.to_string(b), placeholders[:]
	return x.items[:], numbers, true
}

// The value of a written-out assignment, as an expression. Made from its text, everything in it sits where `${...}` was, which for
// `${patch.home}` leaves nothing at `home`'s position for an editor to describe. So there it's `$sqlPick(patch.home, ($r) => ...)`,
// picking from the `patch.home` that was written, or from a copy of it after the first.
@(private = "file")
written_value :: proc(l: ^Lower, text: string, whole: ^Expr, index: int, reached: bool) -> ^Expr {
	parse :: proc(l: ^Lower, text: string, whole: ^Expr) -> ^Expr {
		return parse_generated_expr(l.file, text, whole.pos, whole.end, l.ast)
	}
	if !reached do return parse(l, text, whole)
	// The path as written, such as `patch.home`, and each place in the text where it's a whole name.
	path := strings.builder_make(context.temp_allocator)
	path_of :: proc(b: ^strings.Builder, e: ^Expr) {
		if field, is_field := e.v.(Field_Expr); is_field {
			path_of(b, field.base)
			fmt.sbprintf(b, ".%s", field.name)
		} else if name, is_name := e.v.(Ident); is_name {
			strings.write_string(b, name.name)
		}
	}
	path_of(&path, whole)
	root := strings.to_string(path)
	is_name :: proc(ch: u8) -> bool { return ch == '_' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') }
	b := strings.builder_make(context.temp_allocator)
	found := false
	for i := 0; i < len(text); {
		end := i + len(root)
		// `patch.home.city` is `$r.city`, and neither `patch.homeTown` nor `x.patch.home` is this.
		if end <= len(text) && text[i:end] == root && (i == 0 || !(is_name(text[i - 1]) || text[i - 1] == '.')) && (end == len(text) || !is_name(text[end])) {
			strings.write_string(&b, "$r")
			found = true
			i = end
			continue
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	if !found do return parse(l, text, whole)
	call := parse(l, fmt.tprintf("$sqlPick(0, ($r) => %s)", strings.to_string(b)), whole)
	copied :: proc(e: ^Expr) -> ^Expr {
		out := new_clone(e^)
		if field, is_field := e.v.(Field_Expr); is_field {
			field.base = copied(field.base)
			out.v = field
		}
		return out
	}
	if c, is_call := &call.v.(Call); is_call && len(c.args) == 2 {
		c.args[0].value = index == 0 ? whole : copied(whole)
	}
	set_helpers(l)
	return call
}

// One assignment that `set ${patch}` writes out: its SQL, with its parameter between `before` and `after`, and the parameter's value
// as Sloppy: a change of what it writes. One that reads its parameter more than once has it again after each of `between`.
@(private = "file")
Set_Item :: struct {
	before, after: string,
	between:       []string,
	value:         string,
}

// How a change is reached from the one written whole. Through an optional record, `prefix` and `suffix` wrap it, as `$sqlIn(patch.home,
// ($s1) => ` and `)`, so it keeps unless that record is merged into; `cleared` is that record's change, whose `Clear` writes NULL.
@(private = "file")
Set_Reach :: struct {
	prefix, suffix: string,
	cleared:        string,
}

@(private = "file")
Set_Expansion :: struct {
	l:        ^Lower,
	q:        ^Sql_Query,
	at:       Sql_Placeholder,
	rel:      ^sql.Relation,
	relation: string, // as written
	from:     ^Package, // where the change is declared, if it isn't here
	row:      ^Type_Decl, // the change whose fields are the table's columns, of the record a row is read as
	items:    [dynamic]Set_Item,
	names:    int, // closures' parameters so far
}

@(private = "file")
Set_Kind :: enum {
	Plain, // a `FieldChange<T>`, of one column
	Nested, // a change of a required record
	Maybe, // a `NestedChange`, of an optional one
}

@(private = "file")
refuse_set :: proc(l: ^Lower, q: ^Sql_Query, at: Sql_Placeholder, why, help: string) -> bool {
	report(l.file, pos_at(l.file, at.source), at.source_end, why, help)
	return false
}

// What kind of change a change's field is, and, for a record, the change it goes through.
@(private = "file")
change_kind :: proc(x: ^Set_Expansion, f: Field_Decl) -> (Set_Kind, ^Type_Decl) {
	name, is_name := f.type.v.(Type_Name)
	if !is_name || len(name.parts) == 0 do return .Plain, nil
	last := name.parts[len(name.parts) - 1]
	if last == "FieldChange" do return .Plain, nil
	// A generic change's inner one is found by its name alone, as `UpdateBoxHome` of `UpdateBoxHome<T>`.
	bare :: proc(written: string) -> string {
		if at := strings.index_byte(written, '<'); at >= 0 do return written[:at]
		return written
	}
	if last == "NestedChange" && len(name.args) == 1 {
		written, _ := type_expr_text(name.args[0])
		inner, _ := change_by_name(x.l, x.q, bare(written), x.from)
		return .Maybe, inner
	}
	written, _ := type_expr_text(f.type)
	inner, _ := change_by_name(x.l, x.q, bare(written), x.from)
	return .Nested, inner
}

@(private = "file")
field_named :: proc(d: ^Type_Decl, name: string) -> ^Field_Decl {
	for &f in d.fields do if f.name == name do return &f
	return nil
}

// The column a field is read from in a row: the one with its name, or the one that becomes it, as `trial_ends` becomes `trialEnds`.
@(private = "file")
column_of :: proc(rel: ^sql.Relation, field: string) -> ^sql.Column {
	for &c in rel.columns do if c.name == field || camel_case(c.name) == field do return &c
	return nil
}

@(private = "file")
next_name :: proc(x: ^Set_Expansion) -> string {
	x.names += 1
	return fmt.aprintf("$s%d", x.names)
}

// Writing straight from a change never makes the record, so nothing checks its rule: a change that can set what the rule reads must go
// through `applyTo`, or the database must have the rule too. This holds for each record a change goes into.
@(private = "file")
rule_allows :: proc(x: ^Set_Expansion, d: ^Type_Decl, field: string) -> bool {
	target := d.derived.target
	if target == nil || target.rule == nil do return true
	reads, simple := rule_reads(target)
	read := !simple
	for r in reads do read = read || r == field
	if !read do return true
	owner, shown := written_change(d, field)
	return refuse_set(x.l, x.q, x.at, fmt.tprintf("`%s` can set `%s`, which `%s`'s rule reads, and an `update` straight from a change never asks that rule", owner, shown, target.name), fmt.tprintf("Load the `%s`, `applyTo` it and write what that gives, or make the rule a `check` in the schema.", row_named(x)))
}

// The record a row is read as, which is what's loaded to `applyTo` a change of it: `Event`, where the rule may be one of a `Span` inside it.
@(private = "file")
row_named :: proc(x: ^Set_Expansion) -> string {
	if x.row.derived != nil && x.row.derived.target != nil do return named_here(target_package(x, x.row), x.row.derived.target.name)
	return x.row.name
}

// A change inside another has a name nobody wrote, as `MoveSpotSpot` for `spot { zip }` in `MoveSpot`, so a message names the change that
// was written and the path to the field from it: `MoveSpot` and `spot.zip`.
@(private = "file")
written_change :: proc(d: ^Type_Decl, field: string) -> (owner: string, path: string) {
	path = field
	d := d
	for d.derived != nil && d.derived.parent != nil {
		path = fmt.tprintf("%s.%s", d.derived.parent_field, path)
		d = d.derived.parent
	}
	return d.name, path
}

@(private = "file")
rules_hold :: proc(x: ^Set_Expansion, d: ^Type_Decl) -> bool {
	for f in d.fields {
		if !rule_allows(x, d, f.name) do return false
		if _, inner := change_kind(x, f); inner != nil && !rules_hold(x, inner) do return false
	}
	return true
}

@(private = "file")
expand_change :: proc(x: ^Set_Expansion, d: ^Type_Decl, access: string, reach: Set_Reach) -> bool {
	for f in d.fields do if !expand_field(x, d, f, access, reach) do return false
	return true
}

// One field of a change, to its column: a value, or a record into the JSON column that holds it.
@(private = "file")
expand_field :: proc(x: ^Set_Expansion, d: ^Type_Decl, f: Field_Decl, access: string, reach: Set_Reach) -> bool {
	kind, inner := change_kind(x, f)
	value := strings.concatenate({access, ".", f.name})
	column := column_of(x.rel, f.name)
	if column == nil {
		help := fmt.tprintf("Write the columns out, as `some_column = ${{%s}}`.", value)
		if kind != .Plain do help = fmt.tprintf("Give `%s` a column of JSON for it, or %s.", x.relation, written_out(x, kind, inner, value))
		owner, shown := written_change(d, f.name)
		return refuse_set(x.l, x.q, x.at, fmt.tprintf("`%s` can set `%s`, and `%s` has no column for it", owner, shown, x.relation), help)
	}
	if reach.cleared != "" && !clear_item(x, column, reach.cleared, "", "") do return false
	if kind == .Plain {
		// A nullable column takes an optional value, so a non-optional one is wrapped.
		if !column.not_null && !changes_optional(f) {
			set_helpers(x.l)
			value = fmt.aprintf("$sqlSome(%s)", value)
		}
		append(&x.items, Set_Item{before = fmt.aprintf("%s = ", column.name), value = strings.concatenate({reach.prefix, value, reach.suffix})})
		return true
	}
	if inner == nil {
		owner, shown := written_change(d, f.name)
		return refuse_set(x.l, x.q, x.at, fmt.tprintf("`%s.%s` isn't a change that a `set` can take whole", owner, shown), "Write the columns out.")
	}
	return expand_document(x, d, f, column, kind, inner, value, reach)
}

// How to write a change of a record out a column at a time, for the error when it can't be taken whole.
@(private = "file")
written_out :: proc(x: ^Set_Expansion, kind: Set_Kind, inner: ^Type_Decl, value: string) -> string {
	if kind == .Maybe || inner == nil do return "write the columns out from what its `.Merge(...)` holds"
	for g in inner.fields {
		if k, _ := change_kind(x, g); k == .Plain do return fmt.tprintf("write the columns out, as `%s = ${{%s.%s}}`", g.name, value, g.name)
	}
	return "write the columns out"
}

// A change of a record into the JSON column that holds it, which is how a row reads one. Either way each field it sets is replaced
// whole, as `applyTo` replaces it, and never merged into, as JSON Merge Patch would merge into an object and drop a `null`. On SQLite,
// one `json_set` of each path it sets, with what it sets as its parameter. On PostgreSQL, an assignment for each key it can set, as
// `home['city']`, since `||` doesn't merge below the top level. Each is a statement of its own, as for any column. An optional record
// is NULL when cleared, and made from nothing when it's merged into while absent.
@(private = "file")
expand_document :: proc(x: ^Set_Expansion, d: ^Type_Decl, f: Field_Decl, column: ^sql.Column, kind: Set_Kind, inner: ^Type_Decl, value: string, reach: Set_Reach) -> bool {
	l := x.l
	target := inner.derived.target
	if target == nil do return false // what it's of wasn't found, which is said where it's declared
	of_pkg := target_package(x, inner)
	of := record_named(x, inner)
	bound, document := document_decl(l, column.type, origin_of(x, column))
	owner, shown := written_change(d, f.name)
	// The column has to hold that record itself: another package's `Home` is another type, whatever it's called.
	if document && bound != target {
		bound_pkg := l.db.from != nil ? l.db.from : c.pkg
		held := named_here(bound_pkg, bound.name)
		why := fmt.tprintf("`%s` can change what's in `%s`, which is a `%s`, and `%s.%s` holds a `%s`, which is another type", owner, shown, of, x.relation, column.name, held)
		help := fmt.tprintf("Make the change of a record whose `%s` is the `%s` the column holds, or %s.", f.name, held, written_out(x, kind, inner, value))
		said := report(l.file, pos_at(l.file, x.at.source), x.at.source_end, why, help)
		relate(said, bound.pos, bound.end, fmt.tprintf("the column's `%s` is declared here", held), bound_pkg.file)
		relate(said, target.pos, target.end, fmt.tprintf("the change's `%s` is declared here", of), of_pkg.file)
		return false
	}
	if !document || len(target.params) > 0 {
		why := fmt.tprintf("`%s` can change what's in `%s`, and `%s.%s` isn't a column of JSON bound to `%s`", owner, shown, x.relation, column.name, of)
		// A column is bound to a type declared with its schema, and never to a generic one.
		bound_pkg := l.db.from != nil ? l.db.from : c.pkg
		if len(target.params) > 0 || of_pkg != bound_pkg {
			reason := len(target.params) > 0 ? "A column can't be bound to a generic record" : fmt.tprintf("A column is bound to a type declared with its schema, and `%s` isn't", of)
			return refuse_set(l, x.q, x.at, why, fmt.tprintf("%s, so %s.", reason, written_out(x, kind, inner, value)))
		}
		return refuse_set(l, x.q, x.at, why, fmt.tprintf("Bind it, as `column %s.%s: %s`, or %s.", x.relation, column.name, of, written_out(x, kind, inner, value)))
	}
	if l.engine == .Postgres && sql.base_of(l.cat, column.type) != "jsonb" {
		return refuse_set(l, x.q, x.at, fmt.tprintf("`%s.%s` is `%s`, and only `jsonb` can have one key written by itself", x.relation, column.name, column.type), "Make the column `jsonb`.")
	}
	if kind == .Maybe && !clear_item(x, column, value, reach.prefix, reach.suffix) do return false
	json_set_helpers(l)
	access := value
	inside := Set_Reach{prefix = reach.prefix, suffix = reach.suffix}
	if kind == .Maybe {
		access = next_name(x)
		inside.prefix = fmt.aprintf("%s$sqlIn(%s, (%s) => ", reach.prefix, value, access)
		inside.suffix = strings.concatenate({")", reach.suffix})
	}
	if l.engine == .Postgres {
		if !json_leaves(x, column.name, inner, access, inside) do return false
	} else {
		json_set_item(x, column, kind, value, access, reach, inner)
	}
	return made_where_missing(x, d, f, column, kind, inner)
}

// SQLite's: one `json_set`, which replaces what's at each path whole, whatever its JSON is, and stores a JSON `null` as a `null`, as
// `applyTo` and an `insert` do. A path that's NULL is passed over, so what's past the end of what's sent changes nothing. Each record that's
// merged into is first made an empty object where the row's isn't an object, as a missing one or a `null`, and it creates whatever's
// missing on the way to a path. The parameter is read where `$` is.
@(private = "file")
json_set_item :: proc(x: ^Set_Expansion, column: ^sql.Column, kind: Set_Kind, value, access: string, reach: Set_Reach, inner: ^Type_Decl) {
	edits, levels := 0, 0
	made := json_edits(x, inner, access, "$", &edits, &levels)
	if edits == 0 && levels == 0 do edits = 1
	made = kind == .Maybe ? fmt.aprintf("$sqlMerged(%s, (%s) => %s, %v)", value, access, made, levels > 0) : fmt.aprintf("$sqlChanged(%s, %v)", made, levels > 0)
	b := strings.builder_make()
	fmt.sbprintf(&b, "json_set(coalesce(%s, '{{}}')", column.name)
	for k in 0 ..< levels {
		fmt.sbprintf(&b, ", case when json_type(%s, \x00 ->> '$[0][%d]') = 'object' then null else \x00 ->> '$[0][%d]' end, json_object()", column.name, k, k)
	}
	first := levels > 0 ? 1 : 0
	for k in 0 ..< edits do fmt.sbprintf(&b, ", \x00 ->> '$[%d]', \x00 -> '$[%d]'", first + 2 * k, first + 2 * k + 1)
	strings.write_string(&b, ")")
	sql := strings.to_string(b)
	// `json_set` gives NULL only for a NULL document, which this never is, but it isn't strict, so a column that can't be NULL is told so.
	if column.not_null do sql = fmt.aprintf("coalesce(%s, %s)", sql, column.name)
	texts := strings.split(fmt.aprintf("%s = %s", column.name, sql), "\x00")
	append(&x.items, Set_Item{before = texts[0], between = texts[1:len(texts) - 1], after = texts[len(texts) - 1], value = strings.concatenate({reach.prefix, made, reach.suffix})})
}

// "an `Address`" or "a `Home`", for a message, by how a name usually sounds: "a `User`", and "an `Update`".
@(private = "file")
a_named :: proc(name: string) -> string {
	an := len(name) > 0 && strings.index_byte("aeioAEIO", name[0]) >= 0
	an ||= len(name) > 1 && (name[0] == 'U' || name[0] == 'u') && strings.index_byte("aeiousy", name[1]) < 0 && !strings.has_prefix(name[1:], "ni")
	return fmt.tprintf("%s `%s`", an ? "an" : "a", name)
}

// The record a change is of, as this file would name it.
@(private = "file")
record_named :: proc(x: ^Set_Expansion, change: ^Type_Decl) -> string {
	target := change.derived.target
	if target == nil do return change.name
	of, _ := type_expr_text(change.derived.of)
	if strings.has_prefix(of, "$") do of = target.name
	return named_here(target_package(x, change), of)
}

// An `update` straight from a change loads nothing, so where a record it merges into is missing, it makes one of only what the change
// sets: with nothing to say it has every field a record needs, and without asking its rule. A change that can't make the record, or of one
// that has a rule, can only spoil a missing one, so it's refused there. Where the record is the column, the statement's own `where` can
// say it's there, which is known once it's analyzed (`guards_hold`). A record below the column can't be said to be there in a way that's
// read, and a required one in a column that can be NULL is the program's type saying it's always there when it isn't: those are refused
// here. A change that lists all a record needs, sent without some of it, is let by, and found wanting when the record is read back.
@(private = "file")
made_where_missing :: proc(x: ^Set_Expansion, d: ^Type_Decl, f: Field_Decl, column: ^sql.Column, kind: Set_Kind, inner: ^Type_Decl) -> bool {
	owner, shown := written_change(d, f.name)
	if kind == .Nested && !column.not_null {
		record := record_named(x, inner)
		holder := d.derived != nil && d.derived.target != nil ? named_here(target_package(x, d), d.derived.target.name) : d.name
		why := fmt.tprintf("`%s` can change what's in `%s`, which %s always has, and `%s.%s` can be NULL, so an `update` straight from it would make %s of only what it sets", owner, shown, a_named(holder), x.relation, column.name, a_named(record))
		return refuse_set(x.l, x.q, x.at, why, fmt.tprintf("Make `%s.%s` `not null`, or `%s` %s.", x.relation, column.name, f.name, a_named(fmt.tprintf("%s?", record))))
	}
	if kind == .Maybe {
		if why := unmade(x, inner, owner, shown); why != "" {
			help := fmt.aprintf("load the `%s`, `applyTo` it and write what that gives", row_named(x))
			append(&x.q.set_guards, Sql_Set_Guard{column = column.name, at = x.at, why = why, help = help})
		}
	}
	return made_inside(x, inner, column, nil)
}

// Each optional record inside a column's, at any depth: one a change can't make, or with a rule, is refused, as nothing a statement's
// `where` says is read as saying it's there. `path` is the fields from the column to here.
@(private = "file")
made_inside :: proc(x: ^Set_Expansion, d: ^Type_Decl, column: ^sql.Column, path: []string) -> bool {
	for g in d.fields {
		kind, inner := change_kind(x, g)
		if kind == .Plain || inner == nil do continue
		at := slice.concatenate([][]string{path, {g.name}})
		if kind == .Maybe {
			owner, shown := written_change(d, g.name)
			if why := unmade(x, inner, owner, shown); why != "" {
				test: string
				if x.l.engine == .Postgres {
					test = fmt.tprintf("jsonb_typeof(%s #> '{{%s}}') = 'object'", column.name, strings.join(at, ","))
				} else {
					test = fmt.tprintf("json_type(%s, '$.%s') = 'object'", column.name, strings.join(at, "."))
				}
				help := fmt.tprintf("Load the `%s`, `applyTo` it and write what that gives, or write `%s`'s assignment out yourself, in an `update` whose `where` says `%s`, so a row without one is left as it is.", row_named(x), column.name, test)
				return refuse_set(x.l, x.q, x.at, why, help)
			}
		}
		if !made_inside(x, inner, column, at) do return false
	}
	return true
}

// Why a change of an optional record can't be written where the record is missing, as `shown` in what `owner` changes: it can't make one,
// or what it would make has a rule, its own or one of a record that's always in it, that nothing asks. "" if it can be.
@(private = "file")
unmade :: proc(x: ^Set_Expansion, change: ^Type_Decl, owner, shown: string) -> string {
	record := record_named(x, change)
	if change.derived.cannot_make {
		return fmt.aprintf("`%s` can't make %s from nothing, and an `update` straight from it would make one where `%s` is missing, of only what it sets", owner, a_named(record), shown)
	}
	ruled :: proc(x: ^Set_Expansion, change: ^Type_Decl) -> ^Type_Decl {
		if target := change.derived.target; target != nil && target.rule != nil do return target
		for g in change.fields {
			if kind, inner := change_kind(x, g); kind == .Nested && inner != nil {
				if found := ruled(x, inner); found != nil do return found
			}
		}
		return nil
	}
	if found := ruled(x, change); found != nil {
		return fmt.aprintf("`%s` can make %s where `%s` is missing, and an `update` straight from a change never asks `%s`'s rule of one it makes", owner, a_named(record), shown, found.name)
	}
	return ""
}

// Each record that `set ${patch}` wrote into, that it mustn't make where it's missing, has to be said to be there by the statement's own
// `where`, as the analysis reads it to type a `select`: `home is not null`, or `home = ...`, and not on one side of an `or`. See
// `Sql_Set_Guard`.
@(private = "file")
guards_hold :: proc(l: ^Lower, q: ^Sql_Query, result: sql.Analysis) -> bool {
	for guard in q.set_guards {
		if slice.contains(result.where_not_null, guard.column) do continue
		has_where := false
		depth := 0
		for at := 0; at < len(q.text); {
			from, to := next_sql_word(q.text, at, &depth)
			if from == to do break
			has_where ||= strings.equal_fold(q.text[from:to], "where")
			at = to
		}
		add := has_where ? fmt.tprintf("Add `and %s is not null` to its `where`", guard.column) : fmt.tprintf("Add `where %s is not null`", guard.column)
		return refuse_set(l, q, guard.at, guard.why, fmt.tprintf("%s, so a row without one is left as it is, or %s.", add, guard.help))
	}
	return true
}

// The package that declares the record a change is of: where the change is, unless checking found it in another.
@(private = "file")
target_package :: proc(x: ^Set_Expansion, change: ^Type_Decl) -> ^Package {
	if info := change.derived.target_info; info != nil && info.pkg != nil do return info.pkg
	return x.from != nil ? x.from : c.pkg
}

// A type's name as this package writes it: another package's is qualified by that package's name.
@(private = "file")
named_here :: proc(pkg: ^Package, name: string) -> string {
	if pkg == nil || pkg == c.pkg do return name
	return fmt.aprintf("%s.%s", pkg.name, name)
}

// PostgreSQL's: an assignment for each key a change can set, `home['address']['city'] = $1`, where `$1` is the key's JSON, and for an
// optional record, one that's JSON `null` when it's cleared.
@(private = "file")
json_leaves :: proc(x: ^Set_Expansion, target: string, d: ^Type_Decl, access: string, reach: Set_Reach) -> bool {
	for g in d.fields {
		kind, inner := change_kind(x, g)
		path := fmt.aprintf("%s['%s']", target, g.name)
		value := strings.concatenate({access, ".", g.name})
		if kind != .Plain && inner == nil {
			owner, shown := written_change(d, g.name)
			return refuse_set(x.l, x.q, x.at, fmt.tprintf("`%s.%s` isn't a change that a `set` can take whole", owner, shown), "")
		}
		switch kind {
		case .Plain:
			append(&x.items, Set_Item{before = fmt.aprintf("%s = ", path), value = fmt.aprintf("%s$sqlJson(%s)%s", reach.prefix, value, reach.suffix)})
		case .Nested:
			if !json_leaves(x, path, inner, value, reach) do return false
		case .Maybe:
			append(&x.items, Set_Item{before = fmt.aprintf("%s = ", path), value = fmt.aprintf("%s$sqlClearJson(%s)%s", reach.prefix, value, reach.suffix)})
			n := next_name(x)
			if !json_leaves(x, path, inner, n, {prefix = fmt.aprintf("%s$sqlIn(%s, (%s) => ", reach.prefix, value, n), suffix = strings.concatenate({")", reach.suffix})}) do return false
		}
	}
	return true
}

// SQLite's: what a change sets, built at run time, as `[levels, path, value, path, value, ...]`, or `None` if it sets nothing. Each path
// is one `json_set` takes, as `"$.address.city"`, and its value is the JSON that goes there whole, which for a record that's cleared is
// `null`. `levels` is the path of each record it merges into, outermost first, each after a comma, as `,"$.address"`. Its fields' are
// put together a pair at a time, `$sqlAnd(a, b)`. `edits` counts the pairs it can have, and `levels` the records it can merge into.
@(private = "file")
json_edits :: proc(x: ^Set_Expansion, d: ^Type_Decl, access, path: string, edits, levels: ^int) -> string {
	b := strings.builder_make()
	for g, i in d.fields {
		kind, inner := change_kind(x, g)
		value := strings.concatenate({access, ".", g.name})
		at := fmt.aprintf("%s.%s", path, g.name)
		member: string
		switch {
		case kind == .Plain || inner == nil:
			edits^ += 1
			member = fmt.aprintf("$sqlSet(%s, %s)", quoted(fmt.tprintf("\"%s\"", at)), value)
		case kind == .Nested:
			levels^ += 1
			member = fmt.aprintf("$sqlLevel(%s, %s)", quoted(fmt.tprintf("\"%s\"", at)), json_edits(x, inner, value, at, edits, levels))
		case:
			levels^ += 1
			edits^ += 1
			n := next_name(x)
			member = fmt.aprintf("$sqlMaybe(%s, %s, (%s) => %s)", quoted(fmt.tprintf("\"%s\"", at)), value, n, json_edits(x, inner, n, at, edits, levels))
		}
		if i == 0 {
			strings.write_string(&b, member)
		} else {
			before := strings.clone(strings.to_string(b))
			strings.builder_reset(&b)
			fmt.sbprintf(&b, "$sqlAnd(%s, %s)", before, member)
		}
	}
	return strings.to_string(b)
}

// Whether a `FieldChange<T>` is of an optional `T`.
@(private = "file")
changes_optional :: proc(f: Field_Decl) -> bool {
	name, is_name := f.type.v.(Type_Name)
	if !is_name || len(name.args) != 1 do return false
	#partial switch v in name.args[0].v {
	case Type_Optional: return true
	case Type_Name: return len(v.parts) == 1 && v.parts[0] == "Option"
	}
	return false
}

// An assignment of NULL, as `home = $1` given `None`, used when a change that can clear what's written here does.
@(private = "file")
clear_item :: proc(x: ^Set_Expansion, column: ^sql.Column, change, prefix, suffix: string) -> bool {
	if column.not_null {
		return refuse_set(x.l, x.q, x.at, fmt.tprintf("`%s` can be cleared, and `%s.%s` can't be NULL", change, x.relation, column.name), "Make the column one that can be NULL, or what's in the change a record that has to be there.")
	}
	type := sloppy_type(x.l, column.type, origin_of(x, column))
	helper, seen := x.l.shared.clears[type]
	if !seen {
		helper = fmt.aprintf("$sqlClear%d", len(x.l.shared.clears) + 1)
		x.l.shared.clears[type] = helper
		fmt.sbprintf(&x.l.shared.types, "fn %s<C>(change: NestedChange<C>): FieldChange<%s?> {{\n  return match change {{\n    NestedChange.Clear => FieldChange.Set(None)\n    _ => FieldChange.Keep\n  }}\n}}\n\n", helper, type)
	}
	append(&x.items, Set_Item{before = fmt.aprintf("%s = ", column.name), value = fmt.aprintf("%s%s(%s)%s", prefix, helper, change, suffix)})
	return true
}

@(private = "file")
origin_of :: proc(x: ^Set_Expansion, column: ^sql.Column) -> string {
	return fmt.aprintf("%s.%s.%s", x.rel.schema, x.rel.name, column.name)
}

// What `set ${patch}`'s written-out assignments call: generic, so no type they're of needs naming, and only in a package with such
// a query.
@(private = "file")
set_helpers :: proc(l: ^Lower) {
	if l.shared.set_helpers do return
	l.shared.set_helpers = true
	strings.write_string(&l.shared.types, `fn $sqlIn<C, T>(change: NestedChange<C>, inside: fn(C): FieldChange<T>): FieldChange<T> {
  return match change {
    NestedChange.Merge(inner) => inside(inner)
    _ => FieldChange.Keep
  }
}

fn $sqlPick<A, B>(value: A, pick: fn(A): B): B {
  return pick(value)
}

fn $sqlSome<T>(change: FieldChange<T>): FieldChange<T?> {
  return match change {
    FieldChange.Set(value) => FieldChange.Set(Some(value))
    FieldChange.Keep => FieldChange.Keep
  }
}

`)
}

// And for a change of a record into a JSON column, where a key's value is its JSON, since a JSON column holds what `json.encode` writes:
// PostgreSQL's, and SQLite's.
@(private = "file")
json_set_helpers :: proc(l: ^Lower) {
	set_helpers(l)
	if l.shared.json_set_helpers[l.engine] do return
	l.shared.json_set_helpers[l.engine] = true
	use_json(l)
	if l.engine == .SQLite {
		strings.write_string(&l.shared.types, SQLITE_JSON_SET_HELPERS)
		return
	}
	strings.write_string(&l.shared.types, `fn $sqlJson<T: Marshal>(change: FieldChange<T>): FieldChange<JsonText?> {
  return match change {
    FieldChange.Set(value) => FieldChange.Set(Some(JsonText($sqljson.encode(value))))
    FieldChange.Keep => FieldChange.Keep
  }
}

fn $sqlClearJson<C>(change: NestedChange<C>): FieldChange<JsonText?> {
  return match change {
    NestedChange.Clear => FieldChange.Set(Some(JsonText("null")))
    _ => FieldChange.Keep
  }
}

`)
}

@(private = "file")
SQLITE_JSON_SET_HELPERS :: `fn $sqlChanged(edits: List<string>?, levels: bool): FieldChange<string> {
  return match edits {
    Some(each) => FieldChange.Set($sqlSent(each, levels))
    None => FieldChange.Keep
  }
}

fn $sqlMerged<C>(change: NestedChange<C>, inside: fn(C): List<string>?, levels: bool): FieldChange<string> {
  return match change {
    NestedChange.Merge(inner) => $sqlChanged(inside(inner), levels)
    _ => FieldChange.Keep
  }
}

fn $sqlSent(edits: List<string>, levels: bool): string {
  let sent = MutList.empty<string>()
  if levels { sent.push("[${edits[0].stripPrefix(",") ?? ""}]") }
  for i, each in edits {
    if i > 0 { sent.push(each) }
  }
  return "[${sent.freeze().join(",")}]"
}

fn $sqlSet<T: Marshal>(path: string, change: FieldChange<T>): List<string>? {
  return match change {
    FieldChange.Set(value) => Some(["", path, $sqljson.encode(value)])
    FieldChange.Keep => None
  }
}

fn $sqlMaybe<C>(path: string, change: NestedChange<C>, inside: fn(C): List<string>?): List<string>? {
  return match change {
    NestedChange.Keep => None
    NestedChange.Clear => Some(["", path, "null"])
    NestedChange.Merge(inner) => $sqlLevel(path, inside(inner))
  }
}

fn $sqlLevel(path: string, edits: List<string>?): List<string>? {
  return match edits {
    Some(each) => Some($sqlPairs(",${path}${each[0]}", each, []))
    None => None
  }
}

fn $sqlAnd(first: List<string>?, then: List<string>?): List<string>? {
  return match first {
    Some(each) => match then {
      Some(more) => Some($sqlPairs("${each[0]}${more[0]}", each, more))
      None => first
    }
    None => then
  }
}

// The levels given, then the pairs of each.
fn $sqlPairs(levels: string, first: List<string>, then: List<string>): List<string> {
  let pairs = MutList.empty<string>()
  pairs.push(levels)
  for i, each in first {
    if i > 0 { pairs.push(each) }
  }
  for i, each in then {
    if i > 0 { pairs.push(each) }
  }
  return pairs.freeze()
}

`

// The change type of a name, if the function this query is in declares it: `patch: UpdateUser`, on a parameter or a `let`, the nearest
// one before the query. It's read from the text, since nothing's been checked yet. The package is where the change is declared, if not
// this one.
@(private = "file")
change_named :: proc(l: ^Lower, q: ^Sql_Query, name: string) -> (^Type_Decl, ^Package) {
	text := l.file.text
	start := 0
	for f in l.ast.fns {
		if f.is_generated || f.body == nil || f.pos.offset > q.pos.offset || f.body.end < q.pos.offset do continue
		start = max(start, f.pos.offset)
	}
	written := ""
	for i := start; i + len(name) < q.pos.offset; i += 1 {
		if text[i:i + len(name)] != name || (i > 0 && is_sql_word(text[i - 1])) do continue
		at := i + len(name)
		for at < q.pos.offset && (text[at] == ' ' || text[at] == '\t') do at += 1
		if at >= q.pos.offset || text[at] != ':' do continue
		at += 1
		for at < q.pos.offset && (text[at] == ' ' || text[at] == '\t') do at += 1
		end := at
		for end < q.pos.offset && (is_sql_word(text[end]) || text[end] == '.') do end += 1
		// `Holder { patch: UpdateUser { ... } }` and `f(patch: make())` give a value, and declare nothing.
		after := end
		for after < q.pos.offset && (text[after] == ' ' || text[after] == '\t') do after += 1
		if after < q.pos.offset && (text[after] == '{' || text[after] == '(') do continue
		if end > at do written = text[at:end]
	}
	if written == "" do return nil, nil
	return change_by_name(l, q, written, nil)
}

// A change by its written name, here or in `from`: the package another change was declared in, which also holds the changes inside it.
@(private = "file")
change_by_name :: proc(l: ^Lower, q: ^Sql_Query, written: string, from: ^Package) -> (^Type_Decl, ^Package) {
	is_change :: proc(info: ^Named_Info) -> bool {
		return info != nil && info.is_pub && info.type_decl != nil && info.type_decl.derived != nil && info.type_decl.derived.changes
	}
	if dot := strings.index_byte(written, '.'); dot >= 0 {
		pos := q.pos
		pkg := qualifier_in_scope(written[:dot], pos, pos.offset, true)
		if pkg == nil do return nil, nil
		info := pkg.types[written[dot + 1:]] or_else nil
		if !is_change(info) do return nil, nil
		return info.type_decl, pkg
	}
	if from != nil {
		info := from.types[written] or_else nil
		if !is_change(info) do return nil, nil
		return info.type_decl, from
	}
	for d in l.ast.types {
		if d.name == written && d.derived != nil && d.derived.changes && d.fields != nil do return d, nil
	}
	return nil, nil
}

// `set ${...}` given a change whose type isn't written where it's declared, as `set ${req.body}` or `set ${patchFor(order)}`. Its type is
// only known once it's checked, and the statement's columns and parameters depend on it. So the statement is written out for each change
// it could be, and each is checked against the schema as a written one is. What went wrong is kept for each that can't be written. The
// query's own function, `$sql_N`, takes whatever it's given. Checking the call picks the function made for the change it turns out to be,
// in `pick_set_change`, so its errors are that change's own. A `T` that's only known once the function it's in is made for a type is asked
// about then, by `$sql_N`, whose errors are any of theirs.
Deferred_Set :: struct {
	param:      string, // the parameter of the query's function that's given the change, as `p2`
	at:         Sql_Placeholder, // where the `${...}` is written
	candidates: [dynamic]Set_Candidate,
}

// A change it could be: `change` itself, or one `steps` fields into it, as `patch.home` is one field into an `UpdateUser`.
Set_Candidate :: struct {
	change: ^Type_Decl,
	home:   ^Package, // where it's declared, if not here
	steps:  int,
	made:   map[string]string, // by what the query's functions are methods of ("" if they aren't): the function made for this change
	whole:  map[string]string, // and what that calls when everything's set, whose parameters are what each column takes
	said:   map[string][]Diagnostic, // or what's wrong with writing it there
}

// What was made for `change`, reached `steps` fields in from what's written, or nil if it wasn't tried.
find_set_candidate :: proc(set: ^Deferred_Set, change: ^Type_Decl, steps: int) -> ^Set_Candidate {
	for &each in set.candidates do if each.change == change && each.steps == steps do return &each
	return nil
}

@(private = "file")
lower_deferred :: proc(l: ^Lower, q: ^Sql_Query) {
	name := fmt.aprintf("$sql_%d", q.id)
	call := q.call.v.(Call)
	whole := call.args[q.deferred].value
	// The fields written after what's given, as `home` in `${patch.home}`: each could be where the change starts.
	steps := make([dynamic]string)
	for root := whole; true; {
		field, is_field := root.v.(Field_Expr)
		if !is_field do break
		inject_at(&steps, 0, field.name)
		root = field.base
	}
	set := c.pkg.sql_deferred[name]
	if set == nil {
		set = new(Deferred_Set)
		set.param = fmt.aprintf("p%d", q.deferred)
		for ph in q.placeholders do if ph.number == q.deferred do set.at = ph
		c.pkg.sql_deferred[name] = set
		changes := visible_changes(l)
		for k in 0 ..= len(steps) {
			for each in changes {
				if k > 0 && field_named(each.change, steps[len(steps) - k]) == nil do continue
				append(&set.candidates, Set_Candidate{change = each.change, home = each.home, steps = k})
			}
		}
	}
	owner := l.methods ? l.db.owner : ""
	first: Lowered
	breaks := make([dynamic]sql.Violation_Kind, context.temp_allocator)
	for &each, i in set.candidates {
		clone := new_clone(q^)
		clone.placeholders = slice.clone(q.placeholders)
		clone.set_slots = make([dynamic]int)
		append(&clone.set_slots, ..q.set_slots[:])
		clone.set_guards = make([dynamic]Sql_Set_Guard)
		append(&clone.set_guards, ..q.set_guards[:])
		clone.deferred, clone.set_expanded = 0, true
		// Its statements are numbered after every other, and its functions named for that number.
		c.sql_queries += 1
		clone.id = c.sql_queries - l.first_query
		said := len(l.file.diagnostics)
		out, decls := strings.builder_len(l.out), strings.builder_len(l.decls)

		// Written out as a written change is, from `root` and the fields after it, so what's said about it reads as it's written. In
		// what each assignment is given, the path to the change is then the wrapper's parameter.
		root := whole
		for _ in 0 ..< each.steps do root = root.v.(Field_Expr).base
		written := l.file.text[root.pos.offset:root.end]
		path := strings.join(slice.concatenate([][]string{{written}, steps[len(steps) - each.steps:]}), ".")
		table, from, to, found := whole_in_set(clone.text)
		number, at, ok := whole_param(clone, from, to)
		items: []Set_Item
		params: []int
		lowered: Lowered
		expanded := true
		if found && ok && number == q.deferred {
			items, params, expanded = set_items(l, clone, table, from, to, number, at, each.change, each.home, written, steps[len(steps) - each.steps:])
		}
		// A database without the table says so when the statement is checked against it.
		clone.set_expanded = true
		if expanded do lowered = lower_query(l, clone)
		if !lowered.ok || len(l.file.diagnostics) > said {
			if len(l.file.diagnostics) == said do refuse_set(l, q, set.at, fmt.tprintf("a `set` can't take a `%s` here", each.change.name), "")
			each.said[owner] = slice.clone(l.file.diagnostics[said:])
			resize(&l.file.diagnostics, said)
			resize(&l.out.buf, out)
			resize(&l.decls.buf, decls)
			continue
		}
		if !first.ok do first = lowered
		if each.steps == 0 do append(&breaks, ..lowered.error_kinds)
		made := fmt.aprintf("$sql_%d_v%d", q.id, i + 1)
		// What's made here is about the query, wherever a panic or a mistake in it is said.
		for suffix in ([]string{"", "_all", "_some"}) do l.shared.made_for[fmt.aprintf("$sql_%d%s", clone.id, suffix)] = q
		l.shared.made_for[made] = q
		each.made[owner] = made
		if lowered.whole != "" do each.whole[owner] = lowered.whole
		if fmt.tprintf("$sql_%d", clone.id) in c.pkg.row_count_queries {
			c.pkg.row_count_queries[made] = true
			c.pkg.row_count_queries[name] = true
		}
		if write, writes := c.pkg.writing_queries[fmt.tprintf("$sql_%d", clone.id)]; writes do c.pkg.writing_queries[name] = write
		values := make(map[int]string, context.temp_allocator)
		for item, k in items do values[params[k]] = in_wrapper(item.value, path, set.param)
		write_wrapper(l, q, clone, lowered, made, values)
	}
	write_dispatcher(l, q, set, owner, first, breaks[:])
}

// Each change this package's queries could be given whole: its own, and those of every package it reaches, as a value can only be of a
// type from one of those. In the order they're written, and the packages by path, so the statements are numbered the same each build.
@(private = "file")
visible_changes :: proc(l: ^Lower) -> []Set_Candidate {
	out := make([dynamic]Set_Candidate)
	for d in l.ast.types {
		if d.derived != nil && d.derived.changes && d.fields != nil do append(&out, Set_Candidate{change = d})
	}
	reached := make(map[^Package]bool, context.temp_allocator)
	order := make([dynamic]^Package, context.temp_allocator)
	visit :: proc(pkg: ^Package, reached: ^map[^Package]bool, order: ^[dynamic]^Package) {
		for imports in pkg.imports {
			each := make([dynamic]^Package, context.temp_allocator)
			for q in imports.qualified do append(&each, q.pkg)
			for q in imports.listed do append(&each, q.pkg)
			append(&each, ..imports.stars[:])
			for other in each {
				if other == nil || other == c.pkg || reached[other] do continue
				reached[other] = true
				append(order, other)
				visit(other, reached, order)
			}
		}
	}
	visit(c.pkg, &reached, &order)
	slice.sort_by(order[:], proc(a, b: ^Package) -> bool { return a.path < b.path })
	for pkg in order {
		names := make([dynamic]string, context.temp_allocator)
		for name, info in pkg.types {
			if info.is_pub && info.type_decl != nil && info.type_decl.derived != nil && info.type_decl.derived.changes && info.type_decl.fields != nil && info.type_decl.name == name do append(&names, name)
		}
		slice.sort(names[:])
		for name in names do append(&out, Set_Candidate{change = pkg.types[name].type_decl, home = pkg})
	}
	return out[:]
}

// An assignment's value, as written for `path`, made of the wrapper's parameter that's given the whole change instead.
@(private = "file")
in_wrapper :: proc(text, path, param: string) -> string {
	is_name :: proc(ch: u8) -> bool { return ch == '_' || (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') }
	b := strings.builder_make()
	for i := 0; i < len(text); {
		end := i + len(path)
		if end <= len(text) && text[i:end] == path && (i == 0 || !(is_name(text[i - 1]) || text[i - 1] == '.')) && (end == len(text) || !is_name(text[end])) {
			strings.write_string(&b, param)
			i = end
			continue
		}
		strings.write_byte(&b, text[i])
		i += 1
	}
	return strings.to_string(b)
}

// What a function made for a `set ${...}` that checking settles is made for: the change, and each other parameter a change can leave out,
// which is given a value or a change of one, as the query's own function is. See `write_set_variants`.
@(private = "file")
set_generics :: proc(q: ^Sql_Query, lowered: Lowered) -> string {
	b := strings.builder_make()
	strings.write_string(&b, "<$W")
	for slot, i in lowered.slots[:min(q.param_count, len(lowered.slots))] do if slot && i + 1 != q.deferred do fmt.sbprintf(&b, ", $C%d", i + 1)
	strings.write_byte(&b, '>')
	return strings.to_string(b)
}

// The start of a function on what this database's queries are on, or a plain one.
@(private = "file")
query_head :: proc(l: ^Lower, name, generics: string) -> string {
	if l.methods do return fmt.aprintf("fn %s.%s%s(self", l.db.owner, name, generics)
	return fmt.aprintf("fn %s%s(db: %s", name, generics, l.db.name)
}

@(private = "file")
query_call :: proc(l: ^Lower, name: string) -> string {
	return l.methods ? fmt.aprintf("db.%s(", name) : fmt.aprintf("%s(db, ", name)
}

@(private = "file")
errors_of :: proc(kinds: []sql.Violation_Kind) -> string {
	b := strings.builder_make()
	for kind in kinds do fmt.sbprintf(&b, "%s | ", violation_error(kind))
	strings.write_string(&b, "DbError")
	return strings.to_string(b)
}

// What `pick_set_change` points a query at for one change: given the change whole, it calls what the statement written out for that change
// was lowered to, with each assignment's value worked out from it. A function made for its type, so the change is read as what it is.
@(private = "file")
write_wrapper :: proc(l: ^Lower, q, clone: ^Sql_Query, lowered: Lowered, name: string, values: map[int]string) {
	out := &l.out
	strings.write_string(out, query_head(l, name, set_generics(q, lowered)))
	for param, i in lowered.params[:min(q.param_count, len(lowered.params))] {
		if i + 1 == q.deferred {
			fmt.sbprintf(out, ", p%d: $W", i + 1)
		} else if lowered.slots[i] {
			fmt.sbprintf(out, ", p%d: $C%d", i + 1, i + 1)
		} else if param.type != "" {
			fmt.sbprintf(out, ", p%d: %s", i + 1, lowered.param_types[i])
		}
	}
	if q.stream do strings.write_string(out, ", fetch: int")
	if q.timeout do strings.write_string(out, ", timeout: int")
	fmt.sbprintf(out, "): Result<%s, %s> {{\n", lowered.ok_type, errors_of(lowered.error_kinds))
	if l.methods do strings.write_string(out, "  let db = self\n")
	fmt.sbprintf(out, "  return match type $W {{\n    _ => %s", query_call(l, fmt.tprintf("$sql_%d", clone.id)))
	first := true
	for param, i in lowered.params {
		if param.type == "" do continue
		value, written := values[i + 1]
		if !written do value = fmt.tprintf("p%d", i + 1)
		fmt.sbprintf(out, "%s%s", first ? "" : ", ", value)
		first = false
	}
	if q.stream do strings.write_string(out, first ? "fetch" : ", fetch")
	if q.timeout do strings.write_string(out, q.stream || !first ? ", timeout" : "timeout")
	strings.write_string(out, ")\n  }\n}\n\n")
}

// The query's own function, which a query in a function made for a `T` calls: which change it's given is asked when that function is made
// for a type, and it's what that change's statement gives. It can be any of them, so its errors are all of theirs.
@(private = "file")
write_dispatcher :: proc(l: ^Lower, q: ^Sql_Query, set: ^Deferred_Set, owner: string, first: Lowered, breaks: []sql.Violation_Kind) {
	out := &l.out
	name := fmt.tprintf("$sql_%d", q.id)
	// What any of them can break, in the order the kinds are declared.
	kinds := make([dynamic]sql.Violation_Kind, context.temp_allocator)
	for kind in sql.Violation_Kind do if slice.contains(breaks, kind) do append(&kinds, kind)
	generics := strings.builder_make(context.temp_allocator)
	if first.ok {
		strings.write_string(&generics, set_generics(q, first))
	} else {
		strings.write_string(&generics, "<$W")
		for i in 1 ..= q.param_count do if i != q.deferred do fmt.sbprintf(&generics, ", $A%d", i)
		strings.write_byte(&generics, '>')
	}
	strings.write_string(out, query_head(l, name, strings.to_string(generics)))
	passed := strings.builder_make(context.temp_allocator)
	for i in 1 ..= q.param_count {
		if i == q.deferred {
			fmt.sbprintf(out, ", p%d: $W", i)
		} else if !first.ok || i > len(first.params) {
			fmt.sbprintf(out, ", p%d: $A%d", i, i)
		} else if first.slots[i - 1] {
			fmt.sbprintf(out, ", p%d: $C%d", i, i)
		} else if first.params[i - 1].type != "" {
			fmt.sbprintf(out, ", p%d: %s", i, first.param_types[i - 1])
		} else {
			continue
		}
		fmt.sbprintf(&passed, "%sp%d", strings.builder_len(passed) > 0 ? ", " : "", i)
	}
	if q.stream {
		strings.write_string(out, ", fetch: int")
		strings.write_string(&passed, ", fetch")
	}
	if q.timeout {
		strings.write_string(out, ", timeout: int")
		strings.write_string(&passed, ", timeout")
	}
	ok_type := first.ok ? first.ok_type : "void"
	fmt.sbprintf(out, "): Result<%s, %s> {{\n", ok_type, errors_of(kinds[:]))
	arms := strings.builder_make(context.temp_allocator)
	for each in set.candidates {
		made, has := each.made[owner]
		if !has || each.steps > 0 do continue
		fmt.sbprintf(&arms, "    %s => Ok(try %s%s))\n", change_written(each), query_call(l, made), strings.to_string(passed))
	}
	if l.methods && strings.builder_len(arms) > 0 do strings.write_string(out, "  let db = self\n")
	fmt.sbprintf(out, "  return match type $W {{\n%s  }}\n}}\n\n", strings.to_string(arms))
}

// A change as the code generated here names it: by its name, or through a name for its package that no file imports it by.
@(private = "file")
change_written :: proc(each: Set_Candidate) -> string {
	if each.home == nil do return each.change.name
	for name, pkg in c.pkg.sql_qualifiers do if pkg == each.home && strings.has_prefix(name, "$sqlchg") do return fmt.tprintf("%s.%s", name, each.change.name)
	name := fmt.aprintf("$sqlchg%d", len(c.pkg.sql_qualifiers) + 1)
	c.pkg.sql_qualifiers[name] = each.home
	return fmt.tprintf("%s.%s", name, each.change.name)
}
