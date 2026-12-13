package sloppy

import "core:fmt"
import "core:slice"
import "core:strings"
import sql "../sql"

// `facts` is a consumer of the checker. No declarations are added to the program.
collecting_sql_facts: bool

run_facts :: proc(args: []string) -> int {
	if len(args) < 2 || len(args) > 3 || args[0] != "sql" {
		fmt.eprintln("usage: sloppy facts sql PATH [DATABASE]")
		return 2
	}
	collecting_sql_facts = true
	file := load_file(args[1])
	check_program(file)
	stop_on_errors(file)
	// Only the declaring package. In particular, other packages' `Db`s aren't
	// candidates for this package's unnamed schema.
	p := c.root
	names := make([dynamic]string, context.temp_allocator)
	for name in p.sql_catalogs do append(&names, name)
	slice.sort(names[:])
	if len(names) == 0 {
		fmt.eprintfln("sloppy: %s declares no SQL schema. Give the path of the package that declares it.", args[1])
		return 2
	}
	if len(args) == 2 && len(names) > 1 {
		fmt.eprintfln("sloppy: %s declares several databases. Choose one: %s.", args[1], strings.join(names[:], ", ", context.temp_allocator))
		return 2
	}
	name := len(args) == 3 ? args[2] : names[0]
	if name not_in p.sql_catalogs {
		fmt.eprintfln("sloppy: %s has no database called `%s`. Choose one: %s.", args[1], name, strings.join(names[:], ", ", context.temp_allocator))
		return 2
	}
	write_sql_facts(p, name)
	return 0
}

@(private = "file")
fact :: proc(fields: ..string) {
	line := strings.builder_make(context.temp_allocator)
	for field, i in fields {
		if i != 0 do strings.write_byte(&line, '\t')
		strings.write_string(&line, machine_text(field))
	}
	fmt.println(strings.to_string(line))
}

@(private = "file")
write_sql_facts :: proc(p: ^Package, database: string) {
	cat := p.sql_catalogs[database]
	d := cat.declarations
	sqlite := cat.dialect == .SQLite
	path := p.path
	if p.project != nil && (p.dir == p.project.source || p.dir == p.project.root) do path = "."
	fact("facts", "sql", "1", path, database, sqlite ? "sqlite" : "postgres")
	names := make([dynamic]string, context.temp_allocator)
	for lookup, r in cat.relations {
		if r.kind == 'S' || r.schema == "pg_catalog" || r.schema == "information_schema" do continue
		if sqlite && r.name not_in d.sqlite_tables do continue
		append(&names, lookup)
	}
	slice.sort(names[:])
	// Emit all relation ids before any reference, even for cycles.
	ids := make(map[string]string, context.temp_allocator)
	number :: proc(n: int) -> string { return fmt.tprintf("%d", n) }
	flag :: proc(b: bool) -> string { return b ? "1" : "0" }
	for lookup, i in names {
		r := cat.relations[lookup]
		ids[lookup] = number(i + 1)
		kind := "table"
		if r.kind == 'v' do kind = "view"
		if r.kind == 'm' do kind = "materialized"
		if r.partition_by do kind = "partitioned"
		// SQLite accepts a view before its source exists. Its columns aren't
		// an empty list, unlike those of a PostgreSQL table made with ().
		unknown := sqlite && r.kind == 'v' && len(r.columns) == 0
		fact("relation", ids[lookup], sqlite ? "main" : r.schema, sqlite ? d.sqlite_tables[r.name] : r.name, r.schema, r.name, kind, unknown ? "unknown" : "known")
	}
	// Spelling is for display; lookup and binding follow the checker's rules.
	// Array bindings describe the elements, so they aren't in sql_bindings.
	arrays := make(map[string]string, context.temp_allocator)
	for b in p.ast.sql.bindings {
		if !strings.has_prefix(b.type, "List<") || b.database != "" && b.database != database do continue
		name := b.column
		if strings.count(name, ".") == 1 do name = fmt.tprintf("public.%s", name)
		arrays[name] = b.type
	}
	spelling :: proc(d: ^sql.Declarations, r: ^sql.Relation, name: string) -> string {
		if r != nil {
			if original, ok := d.sqlite_columns[{r.name, name}]; ok do return original[0]
		}
		return name
	}
	constraint := 0
	for lookup in names {
		r, id := cat.relations[lookup], ids[lookup]
		for col, i in r.columns {
			written := d.postgres_types[{col.set_script, col.set_at}]
			if sqlite do written = d.sqlite_columns[{r.name, col.name}][1]
			origin := fmt.tprintf("%s.%s", lookup, col.name)
			if col.origin != "" do origin = col.origin
			bound := p.sql_bindings[database][origin] or_else arrays[origin]
			fact("column", id, number(i + 1), spelling(d, r, col.name), col.name, written, col.type,
			     flag(col.not_null), flag(col.has_default), flag(col.generated), shown_type(bound))
		}
		// A parent's key needn't constrain its descendants. Keep it, with its scope.
		for keys, group in ([][]sql.Key{r.unique_keys[:], r.uninherited_keys[:]}) {
			for k in keys {
				constraint += 1
				key := number(constraint)
				// SQLite's rowid alias has no named index, though analysis gives it a name.
				name := k.doubt != "" || sqlite && k.primary ? "" : k.name
				fact("key", id, key, k.primary ? "primary" : "unique", name, flag(k.deferrable), group == 0 ? "all" : "only")
				for col, i in k.columns do fact("part", key, number(i + 1), spelling(d, r, col))
			}
		}
		for fk in r.foreign_keys {
			constraint += 1
			key := number(constraint)
			target := cat.relations[fk.target]
			known := fk.target in ids && len(fk.targets) == len(fk.columns) && len(fk.columns) > 0
			for col in fk.columns do if sql.find_column(r, col) == nil do known = false
			for col in fk.targets do if target == nil || sql.find_column(target, col) == nil do known = false
			fact("foreign", id, key, fk.doubt == "" ? fk.name : "", ids[fk.target], fk.target, known ? "resolved" : "unresolved")
			for col, i in fk.columns {
				to := i < len(fk.targets) ? spelling(d, target, fk.targets[i]) : ""
				fact("pair", key, number(i + 1), spelling(d, r, col), to)
			}
		}
	}
	fact("end", number(len(names)), number(constraint))
}
