package sloppy

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import sql "../sql"

// `facts` is a consumer of the checker. No declarations are added to the program.
collecting_sql_facts: bool

run_facts :: proc(args: []string) -> int {
	check := len(args) >= 2 && args[1] == "--check"
	first := check ? 3 : 1
	if len(args) < first + 1 || len(args) > first + 2 || args[0] != "sql" || strings.has_prefix(args[first], "-") {
		fmt.eprintln("usage: sloppy facts sql [--check FILE] PATH [DATABASE]")
		return 2
	}
	path := args[first]
	collecting_sql_facts = true
	file := load_file(path)
	check_program(file)
	stop_on_errors(file)
	// Only the declaring package. In particular, other packages' `Db`s aren't
	// candidates for this package's unnamed schema.
	p := c.root
	names := make([dynamic]string, context.temp_allocator)
	for name in p.sql_catalogs do append(&names, name)
	slice.sort(names[:])
	if len(names) == 0 {
		fmt.eprintfln("sloppy: %s declares no SQL schema. Give the path of the package that declares it.", path)
		return 2
	}
	if len(args) == first + 1 && len(names) > 1 {
		fmt.eprintfln("sloppy: %s declares several databases. Choose one: %s.", path, strings.join(names[:], ", ", context.temp_allocator))
		return 2
	}
	name := len(args) == first + 2 ? args[first + 1] : names[0]
	if name not_in p.sql_catalogs {
		fmt.eprintfln("sloppy: %s has no database called `%s`. Choose one: %s.", path, name, strings.join(names[:], ", ", context.temp_allocator))
		return 2
	}
	out := strings.builder_make()
	write_sql_facts(&out, p, name)
	if !check {
		fmt.print(strings.to_string(out))
		return 0
	}
	saved, err := os.read_entire_file(args[2], context.temp_allocator)
	if err != nil {
		fmt.eprintfln("sloppy: can't read SQL facts from `%s`: %v", args[2], err)
		return 2
	}
	// CR inside a field is escaped. Only a checkout's line endings vary.
	normalized, _ := strings.replace_all(string(saved), "\r\n", "\n", context.temp_allocator)
	if normalized != strings.to_string(out) {
		fmt.eprintfln("sloppy: `%s` is out of date. Regenerate it with `sloppy facts sql %s %s`.", args[2], path, name)
		return 1
	}
	return 0
}

@(private = "file")
fact :: proc(out: ^strings.Builder, fields: ..string) {
	for field, i in fields {
		if i != 0 do strings.write_byte(out, '\t')
		strings.write_string(out, machine_text(field))
	}
	strings.write_byte(out, '\n')
}

@(private = "file")
write_sql_facts :: proc(out: ^strings.Builder, p: ^Package, database: string) {
	cat := p.sql_catalogs[database]
	d := cat.declarations
	sqlite := cat.dialect == .SQLite
	path := p.path
	if p.project != nil && (p.dir == p.project.source || p.dir == p.project.root) do path = "."
	// A file by itself isn't an importable package. A directory under source
	// has a local key; its direct import from another project needs an export.
	local, dependency := "", ""
	if p.project != nil && p.dir != "" {
		if path != "." && strings.has_prefix(p.dir, strings.concatenate({p.project.source, "/"}, context.temp_allocator)) {
			if _, project := import_dir(p.project, path); project == p.project do local = package_key(p)
		}
		if p.exported do dependency = dependency_package_path(p.project, path)
	}
	number :: proc(n: int) -> string { return fmt.tprintf("%d", n) }
	fact(out, "facts", "sql", "4", path, database, sqlite ? "sqlite" : "postgres", d.ledger_package, local, dependency)
	for library in d.libraries do fact(out, "library", library[0], library[1])
	for checksum, i in d.checksums do fact(out, "migration", number(i + 1), checksum)
	names := make([dynamic]string, context.temp_allocator)
	for lookup, r in cat.relations {
		if r.kind == 'S' || r.schema == "pg_catalog" || r.schema == "information_schema" do continue
		if sqlite && r.name not_in d.sqlite_tables do continue
		append(&names, lookup)
	}
	slice.sort(names[:])
	// Emit all relation ids before any reference, even for cycles.
	ids := make(map[string]string, context.temp_allocator)
	flag :: proc(b: bool) -> string { return b ? "1" : "0" }
	for lookup, i in names do ids[lookup] = number(i + 1)
	for lookup in names {
		r := cat.relations[lookup]
		kind := "table"
		if r.kind == 'v' do kind = "view"
		if r.kind == 'm' do kind = "materialized"
		if r.partition_by do kind = "partitioned"
		// SQLite accepts a view before its source exists. Its columns aren't
		// an empty list, unlike those of a PostgreSQL table made with ().
		unknown := sqlite && r.kind == 'v' && len(r.columns) == 0
		parent := ""
		for ancestor in r.parents {
			if ancestor.partition_by do parent = ids[sql.rel_key(ancestor.schema, ancestor.name)]
		}
		fact(out, "relation", ids[lookup], sqlite ? "main" : r.schema, sqlite ? d.sqlite_tables[r.name] : r.name, r.schema, r.name, kind, unknown ? "unknown" : "known", parent)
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
			typ := d.postgres_types[{col.set_script, col.set_at}]
			if sqlite do typ.written = d.sqlite_columns[{r.name, col.name}][1]
			if strings.contains(typ.written, "\r\n") do typ.written, _ = strings.replace_all(typ.written, "\r\n", "\n", context.temp_allocator)
			origin := fmt.tprintf("%s.%s", lookup, col.name)
			if col.origin != "" do origin = col.origin
			bound := p.sql_bindings[database][origin] or_else arrays[origin]
			generation := ""
			if col.generated do generation = col.generation == 'v' ? "virtual" : "stored"
			if col.generation == 'a' do generation = "always"
			if col.generation == 'd' do generation = "by-default"
			fact(out, "column", id, number(i + 1), spelling(d, r, col.name), col.name, typ.written, col.type, typ.canonical,
			     flag(col.not_null), flag(col.has_default), generation, shown_type(bound))
		}
		// INHERITS children have independent rows. By contrast a partitioned
		// key covers every partition, with a separate attached index on each.
		scope := len(r.children) > 0 && !r.partition_by ? "only" : "all"
		for keys in ([][]sql.Key{sql.own_keys(r), r.partition_keys[:]}) {
			for k in keys {
				constraint += 1
				key := number(constraint)
				// SQLite's rowid alias has no named index, though analysis gives it a name.
				name := k.doubt != "" || sqlite && k.primary ? "" : k.name
				fact(out, "key", id, key, k.primary ? "primary" : "unique", name, flag(k.deferrable), scope)
				for col, i in k.columns do fact(out, "part", key, number(i + 1), spelling(d, r, col))
			}
		}
		for fk in r.foreign_keys {
			constraint += 1
			key := number(constraint)
			target := cat.relations[fk.target]
			known := fk.target in ids && len(fk.targets) == len(fk.columns) && len(fk.columns) > 0
			for col in fk.columns do if sql.find_column(r, col) == nil do known = false
			for col in fk.targets do if target == nil || sql.find_column(target, col) == nil do known = false
			fact(out, "foreign", id, key, fk.doubt == "" ? fk.name : "", ids[fk.target], fk.target, known ? "resolved" : "unresolved")
			for col, i in fk.columns {
				to := i < len(fk.targets) ? spelling(d, target, fk.targets[i]) : ""
				fact(out, "pair", key, number(i + 1), spelling(d, r, col), to)
			}
		}
	}
	fact(out, "end", number(len(names)), number(constraint), number(len(d.checksums)), number(len(d.libraries)))
}
