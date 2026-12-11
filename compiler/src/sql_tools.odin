package sloppy

// `sloppy sql pull` and `sloppy sql verify`: a schema from an existing database, and whether a database still matches its schema.
// Neither is part of a build, which never needs a database: `pull` produces a file to commit and point a `schema` at.

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

import sql "../sql"

SQL_USAGE :: `usage: sloppy sql pull SOURCE
       sloppy sql verify PATH [NAME=]SOURCE...
SOURCE is a PostgreSQL URL or connection string, which is read with pg_dump, or a SQLite file.
pull prints the database's schema as SQL, for a ` + "`schema`" + ` to read: sloppy sql pull "$DATABASE_URL" > db/schema.sql
verify checks each database named, of those PATH's package and the packages it imports have, against what's really there, and fails
if anything differs, including a constraint the program names: by the name it was built with, of the kind and on the columns it
expects, and still what a violation of it says.
NAME is what its ` + "`schema`" + ` calls it, and can be left out when the package has one database, or there's one in all.`

run_sql :: proc(args: []string) -> int {
	if len(args) == 0 {
		fmt.eprintln(SQL_USAGE)
		return 2
	}
	switch args[0] {
	case "pull":
		if len(args) != 2 do break
		text, ok := pull_schema(args[1])
		// What a library makes, as `money_currency`, a schema gets by naming it, and can't make itself.
		// A `time_zone` table is only `import std/time`'s if it's made as that one is, with a key and a name, as a schema can have one of its own.
		objects := make([dynamic]string, context.temp_allocator)
		for part in LIBRARY_PARTS do if part.name != "time_zone" do append(&objects, ..part.made)
		if strings.contains(text, "time_zone") && is_postgres_source(args[1]) {
			cat := sql.load_builtin(.Postgres)
			sql.apply_schema(cat, text)
			if r := cat.relations["public.time_zone"]; r != nil && len(r.columns) == 2 && r.columns[0].name == "key" && r.columns[0].type == "int2" && r.columns[1].name == "name" && r.columns[1].type == "text" do append(&objects, "time_zone")
		}
		if len(objects) > 0 && (strings.contains(text, "money_currency") || strings.contains(text, "sloppy_") || strings.contains(text, "time_zone")) do text = sql.leave_out(text, objects[:])
		fmt.print(text)
		return ok ? 0 : 1
	case "verify":
		if len(args) < 3 do break
		return verify_schemas(args[1], args[2:])
	case "help", "--help", "-h":
		fmt.println(SQL_USAGE)
		return 0
	}
	fmt.eprintln(SQL_USAGE)
	return 2
}

// A URL or `key=value` connection string means PostgreSQL; anything else is a file.
@(private = "file")
is_postgres_source :: proc(source: string) -> bool {
	return strings.has_prefix(source, "postgres://") || strings.has_prefix(source, "postgresql://") || strings.contains(source, "=")
}

// The schema as SQL the compiler reads, or the problem, on stderr. A source is never printed, as a URL can contain a password.
@(private = "file")
pull_schema :: proc(source: string) -> (text: string, ok: bool) {
	if is_postgres_source(source) do return pull_postgres(source)
	return pull_sqlite(source)
}

@(private = "file")
PULLED_HEADER :: "-- A database's schema, from `sloppy sql pull`. Pull it again rather than changing it here.\n\n"

@(private = "file")
pull_postgres :: proc(source: string) -> (string, bool) {
	// pg_dump knows every kind of object in every version it can read, which a catalog query written here would have to keep up with. `db.migrate()`'s
	// record is left out, as it belongs to no package's schema.
	command := []string{"pg_dump", "--schema-only", "--no-owner", "--no-privileges", "--no-comments", "--no-publications", "--no-subscriptions", "--no-security-labels", "--no-tablespaces", "--no-table-access-method", "--exclude-table=sloppy_migrations", source}
	// Not `os.process_exec`, which gives up on the child at any signal that comes while it's waiting.
	run := run_child(command, capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" {
		fmt.eprintln("sloppy: pull needs pg_dump, which can't be run here. Install PostgreSQL's client tools, which have it.")
		return "", false
	}
	if run.code != 0 {
		fmt.eprintf("sloppy: pg_dump couldn't read the database:\n%s", string(run.stderr))
		return "", false
	}
	stdout := run.stdout
	b := strings.builder_make()
	strings.write_string(&b, PULLED_HEADER)
	blank := true
	for line in strings.split_lines(string(stdout)) {
		// Lines only for psql replaying the dump, and session setup, say nothing about the schema.
		switch {
		case strings.has_prefix(line, "\\"), strings.has_prefix(line, "--"):
			continue
		case strings.has_prefix(line, "SET ") && strings.has_suffix(line, ";"), strings.has_prefix(line, "SELECT pg_catalog.set_config("):
			continue
		}
		if strings.trim_space(line) == "" {
			if !blank do strings.write_byte(&b, '\n')
			blank = true
			continue
		}
		strings.write_string(&b, line)
		strings.write_byte(&b, '\n')
		blank = false
	}
	text := strings.to_string(b)
	cat := sql.load_builtin(.Postgres)
	return text, readable(sql.apply_schema(cat, text))
}

// The rows of the libraries' tables the database has of these, by pg_dump as the schema is, or none if they can't be read.
@(private = "file")
pull_library_rows :: proc(source: string, tables: []string) -> map[string][][]string {
	if len(tables) == 0 do return nil
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "pg_dump", "--data-only", "--no-owner", "--no-privileges")
	for table in tables do append(&args, fmt.tprintf("--table=public.%s", table))
	append(&args, source)
	run := run_child(args[:], capture = true)
	exit_if_told_to_stop()
	if run.cant_start != "" || run.code != 0 do return nil
	return copied_rows(string(run.stdout))
}

@(private = "file")
pull_sqlite :: proc(source: string) -> (string, bool) {
	s, failed := open_sqlite_source(source)
	if s == nil {
		fmt.eprintln(failed)
		return "", false
	}
	defer sql.sqlite_close(s)
	b := strings.builder_make()
	strings.write_string(&b, PULLED_HEADER)
	for statement in sql.sqlite_schema_statements(s) {
		strings.write_string(&b, statement)
		strings.write_string(&b, ";\n\n")
	}
	text := strings.to_string(b)
	check := sql.sqlite_open()
	defer sql.sqlite_close(check)
	if e, bad := sql.sqlite_apply(check, text).?; bad {
		fmt.eprintfln("sloppy: SQLite can't run what was pulled: %s", e.message)
		return text, false
	}
	return text, true
}

@(private = "file")
open_sqlite_source :: proc(source: string) -> (^sql.Sqlite, string) {
	if !os.is_file(source) {
		return nil, fmt.tprintf("sloppy: there's no file at `%s`. A PostgreSQL source starts with `postgres://`, or is a connection string such as `host=... dbname=...`.", source)
	}
	s, failed := sql.sqlite_open_file(source)
	if s == nil do return nil, fmt.tprintf("sloppy: SQLite can't open `%s`: %s", source, failed)
	return s, ""
}

// Reports here what the compiler would say about a schema, so a pulled one that wouldn't build is caught before it's committed.
@(private = "file")
readable :: proc(errors: []sql.Error) -> bool {
	for e in errors do fmt.eprintfln("sloppy: the compiler can't read all of what was pulled: %s", e.message)
	return len(errors) == 0
}

@(private = "file")
verify_schemas :: proc(path: string, specs: []string) -> int {
	file := load_file(path)
	check_program(file)
	stop_on_errors(file)
	pkg := c.root
	// Its own databases, and by name those of the packages it imports, whose constraints it can name too: verified here, each name the
	// program uses is compared, those its importers write among them.
	own := make([dynamic]string, context.temp_allocator)
	for name in pkg.databases do if name in pkg.sql_catalogs do append(&own, name)
	names := make([dynamic]string, context.temp_allocator)
	first := len(own) > 0 ? own[0] : ""
	for name in own do append(&names, fmt.tprintf("`%s`", name))
	for p in c.packages do if p != pkg {
		for name in p.databases do if name in p.sql_catalogs {
			append(&names, fmt.tprintf("`%s` from `%s`", name, p.name))
			if first == "" do first = name
		}
	}
	if len(names) == 0 {
		fmt.eprintfln("sloppy: %s has no `schema`, so there's nothing to compare a database with.", path)
		return 2
	}
	status := 0
	for spec in specs {
		name, source := "", spec
		if at := strings.index_byte(spec, '='); at > 0 && is_database_name(spec[:at]) do name, source = spec[:at], spec[at + 1:]
		if name == "" {
			// The only one it has, or its only own one.
			if len(own) != 1 && len(names) != 1 {
				fmt.eprintfln("sloppy: %s has %s, so say which this is, as in `%s=%s`.", path, strings.join(names[:], " and "), first, is_postgres_source(source) ? "$DATABASE_URL" : source)
				return 2
			}
			name = len(own) == 1 ? own[0] : first
		}
		owner := pkg
		want, known := pkg.sql_catalogs[name]
		if !known {
			for p in c.packages do if p != pkg && name in p.sql_catalogs {
				if known {
					fmt.eprintfln("sloppy: more than one package of %s has a database called `%s`, so verify it from that package's directory.", path, name)
					return 2
				}
				owner, want, known = p, p.sql_catalogs[name], true
			}
		}
		if !known {
			fmt.eprintfln("sloppy: %s has no database called `%s`. It has %s.", path, name, strings.join(names[:], " and "))
			return 2
		}
		postgres := want.dialect == .Postgres
		if postgres != is_postgres_source(source) {
			fmt.eprintfln("sloppy: `%s` is a %s database, and that source is %s.", name, postgres ? "PostgreSQL" : "SQLite", postgres ? "a file" : "a PostgreSQL connection")
			return 2
		}
		got: ^sql.Catalog
		// What libraries make that the schema names, as `money_currency`'s rows and `sloppy_currency_places`, is compared with what this build makes.
		parts := owner.sql_library[name]
		dump: string
		rows: map[string][][]string
		if postgres {
			text, ok := pull_postgres(source)
			if text == "" && !ok do return 2
			got = sql.load_builtin(.Postgres)
			for e in sql.apply_schema(got, text) do fmt.eprintfln("sloppy: the compiler can't read all of the database's schema: %s", e.message)
			dump = text
			tables := make([dynamic]string, context.temp_allocator)
			for part in parts do if part.kind == "table" && fmt.tprintf("public.%s", part.name) in got.relations do append(&tables, part.name)
			rows = pull_library_rows(source, tables[:])
		} else {
			s, failed := open_sqlite_source(source)
			if s == nil {
				fmt.eprintln(failed)
				return 2
			}
			got = sql.load_builtin(.SQLite)
			sql.sqlite_fill_catalog(s, got)
			rows = make(map[string][][]string)
			for part in parts {
				for each in LIBRARY_TABLES do if each[0] == part.name {
					if read, ok := sql.sqlite_texts(s, each[1]); ok do rows[part.name] = read
				}
			}
			sql.sqlite_close(s)
		}
		// `db.migrate()`'s record isn't a difference, unless a schema defines it.
		ledgers := make([dynamic]string, context.temp_allocator)
		for key in got.relations do if strings.has_suffix(key, ".sloppy_migrations") && key not_in want.relations do append(&ledgers, key)
		for key in ledgers do delete_key(&got.relations, key)
		differences := sql.compare_catalogs(want, got)
		// And each constraint a package of the program names on it, by the name the program was built with: there, and of the kind and on
		// the columns it expects, as `db.verifyConstraints()` asks.
		{
			named := make([dynamic]string)
			append(&named, ..differences)
			append(&named, ..named_differences(owner, name, got, source)[:])
			differences = named[:]
		}
		if len(parts) > 0 {
			all := make([dynamic]string)
			append(&all, ..differences)
			append(&all, ..library_drift(parts, !postgres, dump, rows))
			differences = all[:]
		}
		if len(differences) == 0 {
			fmt.printfln("%s: the database matches its schema", name)
			continue
		}
		status = 1
		fmt.printfln("%s: the database differs from its schema", name)
		for d in differences do fmt.printfln("  %s", d)
	}
	return status
}

// `Orders`, or `Db` for the unnamed one; a connection string starts with a lower-case word instead.
@(private = "file")
is_database_name :: proc(word: string) -> bool {
	if word == "" || word[0] < 'A' || word[0] > 'Z' do return false
	for ch in word {
		if !(ch == '_' || (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9')) do return false
	}
	return true
}

// Each constraint the program names on database `name` of `pkg` that the database has otherwise than the program was built with.
@(private = "file")
named_differences :: proc(pkg: ^Package, name: string, got: ^sql.Catalog, source: string) -> []string {
	out := make([dynamic]string)
	seen := make(map[string]bool, context.temp_allocator)
	packages := make([dynamic]^Package, context.temp_allocator)
	append(&packages, c.root)
	for p in c.packages do if p != c.root do append(&packages, p)
	s: ^sql.Sqlite
	defer if s != nil do sql.sqlite_close(s)
	for p in packages {
		if p.ast == nil do continue
		for n in p.ast.sql.names {
			owner := n.from != nil ? n.from : p
			if n.failed || n.text == "" || owner != pkg || n.database != name do continue
			key := fmt.tprintf("%s\x00%s\x00%s", n.schema_raw, n.table_raw, n.text)
			if key in seen do continue
			seen[key] = true
			said := fmt.tprintf("`%s` is `%s`", n.shown, n.text)
			all: []sql.Named_Constraint
			if got.dialect == .Postgres {
				r := sql.find_relation(got, n.schema_raw, n.table_raw)
				if r == nil {
					append(&out, fmt.aprintf("%s on `%s`, which the database doesn't have", said, n.table_raw))
					continue
				}
				all = sql.pg_constraints(got, r)
			} else {
				if s == nil {
					failed: string
					s, failed = open_sqlite_source(source)
					if s == nil {
						append(&out, failed)
						return out[:]
					}
				}
				_, all, _ = sql.sqlite_constraints(s, n.table_raw)
			}
			kind := sql.Constraint_Kind(n.kind)
			// SQLite gives a check the name written before it, so two can have one, as the build refuses: there's no general difference
			// when both are on columns the schema has.
			checks := 0
			if kind == .Check do for each in all do if each.kind == .Check && each.text == n.text do checks += 1
			if checks > 1 {
				append(&out, fmt.aprintf("%s, which %d checks of `%s` in the database are called, so a guard can't tell which broke", said, checks, n.table_raw))
				continue
			}
			found := false
			other := ""
			for each in all {
				// SQLite says a key's columns, and a primary key's and a unique key's the same way.
				same_kind := each.kind == kind || got.dialect == .SQLite && (each.kind == .Primary_Key || each.kind == .Unique) && (kind == .Primary_Key || kind == .Unique)
				if each.text != n.text && !(got.dialect == .Postgres && each.name == n.text) do continue
				if !same_kind {
					switch each.kind {
					case .Primary_Key: other = "as a primary key"
					case .Unique: other = "as a unique key"
					case .Foreign_Key: other = "as a foreign key"
					case .Check: other = "as a check"
					}
					continue
				}
				if got.dialect == .Postgres && n.columns_compared {
					columns := slice.clone(each.columns, context.temp_allocator)
					slice.sort(columns)
					if !slice.equal(columns, n.columns_found) {
						other = fmt.tprintf("on (%s)", strings.join(columns, ", ", context.temp_allocator))
						continue
					}
				}
				// There, and not what a violation says: a key behind one checked first, or with `on conflict ignore`, as the compiler refuses.
				if each.doubt != "" {
					other = fmt.tprintf("but there %s", each.doubt)
					continue
				}
				found = true
				break
			}
			if found do continue
			if strings.has_prefix(other, "but ") do append(&out, fmt.aprintf("%s, which the database has, %s", said, other))
			else if other != "" do append(&out, fmt.aprintf("%s, which the database has %s", said, other))
			else do append(&out, fmt.aprintf("%s, which the database doesn't have", said))
		}
	}
	return out[:]
}
