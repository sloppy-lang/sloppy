package sloppy

// `Db.sql { unique users (email) }`: the text a violation of that constraint has in its `constraint`, on the engine the database is for,
// checked against the schema as it is after every migration. It becomes a string constant, so a guard compares it as it compares any string:
//
//   Err(v: UniqueViolation) if v.constraint == Db.sql { unique users (email) } => ...
//
// What each engine says, and when that can't be relied on, is in ../sql/names.odin. Whatever can't be relied on is an error that says why
// and what to do, never a string a violation won't have: a guard that compiles and never matches is the worst way for this to fail.
//
// Lowering resolves each against the database its receiver names, by the receiver's words; checking then makes sure the receiver is that
// database's type (`check_constraint_name` in check.odin), so `let Db = 5` before it isn't taken for the database.

import "core:fmt"
import "core:slice"
import "core:strings"

import sql "../sql"

// A migration a constraint can have been made in, for going to it from its name.
Name_Script :: struct {
	path:   string, // a migration's file, or "" for one written in a `schema`
	text:   string,
	offset: int, // where one written in a `schema` starts in the program's file
}

// The database a name's receiver means, by its words: one of this package's, or a `pub schema` of a package this one imports. Checking
// makes sure the receiver resolves to that type.
receiver_database :: proc(file: ^Source_File, n: ^Sql_Name, databases: []^Database) -> (from: ^Package, name: string, ok: bool) {
	part := 0
	for each, i in file.parts do if each.start <= n.pos.offset do part = i
	imports := part < len(c.pkg.imports) ? c.pkg.imports[part] : File_Imports{}
	#partial switch r in n.receiver.v {
	case Ident:
		for db in databases do if db.name == r.name && len(db.schemas) > 0 do return nil, r.name, true
		for q in imports.listed {
			if q.name != r.name || q.pkg == nil || q.pkg == c.pkg do continue
			if slice.contains(q.pkg.sql_public[:], r.name) do return q.pkg, r.name, true
		}
	case Field_Expr:
		base, is_ident := r.base.v.(Ident)
		if !is_ident do return
		for q in imports.qualified {
			if q.name != base.name || q.pkg == nil do continue
			// `sql.Db`, with `import std/sql`: this package's own.
			if is_sql_pkg(q.pkg) || q.pkg.lib != nil && q.pkg.lib.name == "sql" {
				for db in databases do if db.name == r.name && r.name == "Db" && len(db.schemas) > 0 do return nil, r.name, true
				return
			}
			if q.pkg != c.pkg && slice.contains(q.pkg.sql_public[:], r.name) do return q.pkg, r.name, true
		}
	}
	return
}

// Each name in `ast` whose receiver means this package's database `db`, resolved against its catalog, or its SQLite. On PostgreSQL, what
// `db.verifyConstraints()` compares with the database comes back, a name once.
resolve_names :: proc(file: ^Source_File, ast: ^File_AST, databases: []^Database, db: ^Database, engine: sql.Dialect, cat: ^sql.Catalog, sqlite: ^sql.Sqlite, scripts: []Name_Script) -> []^Sql_Name {
	checked := make([dynamic]^Sql_Name)
	for n in ast.sql.names {
		if n.resolved do continue
		from, name, ok := receiver_database(file, n, databases)
		if !ok || from != nil || name != db.name do continue
		n.from, n.database = nil, name
		resolve_one(file, n, engine, cat, sqlite, scripts)
		if n.failed || engine != .Postgres do continue
		seen := false
		for each in checked do seen = seen || each.table_found == n.table_found && each.text == n.text
		if !seen do append(&checked, n)
	}
	return checked[:]
}

// Whether a database has a `pub schema`, so other packages can name its constraints.
is_public :: proc(db: ^Database) -> bool {
	for schema in db.schemas do if schema.is_pub do return true
	return false
}

// What other packages name on this package's `pub schema` called `name`, found in what scan_for_sql parsed, as the importer will resolve
// them, against `cat`, the schema as it is after every migration. Only those that resolve: one that doesn't is said where it's written,
// when its package is checked. Copies, so resolving here changes nothing there.
names_from_importers :: proc(name: string, cat: ^sql.Catalog, scripts: []Name_Script) -> []^Sql_Name {
	out := make([dynamic]^Sql_Name)
	owner := c.pkg.dir
	if owner == "" do return nil
	means :: proc(n: ^Sql_Name, imports: []Scanned_Import, owner, name: string) -> bool {
		#partial switch r in n.receiver.v {
		case Ident:
			if r.name != name do return false
			for each in imports do if each.dir == owner && slice.contains(each.listed, name) do return true
		case Field_Expr:
			base, is_ident := r.base.v.(Ident)
			if !is_ident || r.name != name do return false
			for each in imports do if each.dir == owner && each.name == base.name do return true
		}
		return false
	}
	for ast, imports in c.scanned_imports {
		for n in ast.sql.names {
			if n.failed || n.file == nil || !means(n, imports[:], owner, name) do continue
			copy := new(Sql_Name)
			copy^ = n^
			copy.value = new(Expr)
			copy.value^ = n.value^
			copy.from, copy.database, copy.resolved, copy.engine = c.pkg, name, true, "PostgreSQL"
			scratch := new(Source_File)
			scratch.path, scratch.text = n.file.path, n.file.text
			if resolve_name(scratch, copy, .Postgres, cat, nil, scripts) do append(&out, copy)
		}
	}
	return out[:]
}

// Those whose receiver means another package's `pub schema`: resolved against that package's catalog, as its own would be.
resolve_imported_names :: proc(file: ^Source_File, ast: ^File_AST, databases: []^Database) {
	// Another package's SQLite schema is made once for all the names on it, not once for each.
	made := make(map[^sql.Catalog]^sql.Sqlite, context.temp_allocator)
	defer for _, db in made do sql.sqlite_close(db)
	for n in ast.sql.names {
		if n.resolved do continue
		from, name, ok := receiver_database(file, n, databases)
		if !ok || from == nil do continue
		n.from, n.database = from, name
		if c.pkg.lib != nil {
			n.resolved, n.failed = true, true
			n.value.v = Ident{"<error>"}
			report(file, n.pos, n.end, fmt.tprintf("a library can't name a constraint of `%s.%s`, as it can't run a query on it", from.name, name), "Name it in the program, where a query on it can run.")
			continue
		}
		cat := from.sql_catalogs[name]
		if cat == nil {
			// Its package's schema failed, which is said there.
			n.resolved, n.failed = true, true
			n.value.v = Ident{"<error>"}
			continue
		}
		engine := cat.dialect
		db: ^sql.Sqlite
		if engine == .SQLite {
			db = made[cat]
			if db == nil {
				db = sql.sqlite_open()
				for script in from.sql_migrations[name] do sql.sqlite_apply(db, script)
				made[cat] = db
			}
		}
		resolve_one(file, n, engine, cat, db, from.sql_name_scripts[name])
		if n.made_path == "" do n.made_file = from.file
	}
}

// What's left: a receiver that's no database here with a schema. Said by checking, which knows what the receiver is.
@(private = "file")
resolve_one :: proc(file: ^Source_File, n: ^Sql_Name, engine: sql.Dialect, cat: ^sql.Catalog, sqlite: ^sql.Sqlite, scripts: []Name_Script) {
	n.resolved = true
	n.engine = engine == .SQLite ? "SQLite" : "PostgreSQL"
	if !resolve_name(file, n, engine, cat, sqlite, scripts) {
		n.failed = true
		n.value.v = Ident{"<error>"}
	}
}

// A name's place in the program's file.
@(private = "file")
name_report :: proc(file: ^Source_File, n: ^Sql_Name, at, length: int, message: string, help: string = "") {
	message, help := cut_names(message), cut_names(help)
	if at < 0 {
		report(file, n.pos, n.end, message, help)
		return
	}
	report(file, pos_of_offset(file.text, at), at + max(length, 1), message, help)
}

// What's between backticks, cut where it's long: a name over 80 bytes, and anything over 400, as a name the program wrote can be any length.
@(private = "file")
cut_names :: proc(text: string) -> string {
	if len(text) < 80 do return text
	b := strings.builder_make(context.temp_allocator)
	rest := text
	for {
		open := strings.index_byte(rest, '`')
		if open < 0 do break
		close := strings.index_byte(rest[open + 1:], '`')
		if close < 0 do break
		span := rest[open + 1:][:close]
		limit := strings.contains_any(span, " ,(") ? 400 : 80
		strings.write_string(&b, rest[:open + 1])
		if len(span) > limit {
			end := limit - 3
			for end > 0 && span[end] & 0xC0 == 0x80 do end -= 1 // not inside a character
			strings.write_string(&b, span[:end])
			strings.write_string(&b, "...")
		} else do strings.write_string(&b, span)
		strings.write_byte(&b, '`')
		rest = rest[open + 1 + close + 1:]
	}
	strings.write_string(&b, rest)
	return strings.to_string(b)
}

// A name as the engine reads it: in quotes as it is, and otherwise in lower case on PostgreSQL, which folds only ASCII letters. SQLite keeps
// the case and compares ASCII letters without it.
@(private = "file")
folded :: proc(written: string, engine: sql.Dialect) -> string {
	if strings.has_prefix(written, "\"") && len(written) >= 2 {
		inner, _ := strings.replace_all(written[1:len(written) - 1], `""`, `"`)
		return inner
	}
	if engine == .SQLite do return written
	b := transmute([]u8)strings.clone(written)
	for &ch in b do if ch >= 'A' && ch <= 'Z' do ch += 32
	return string(b)
}

@(private = "file")
same_name :: proc(a, b: string, engine: sql.Dialect) -> bool {
	return engine == .SQLite ? sql.ascii_equal_fold(a, b) : a == b
}

@(private = "file")
same_columns :: proc(written, have: []string, engine: sql.Dialect) -> bool {
	if len(written) != len(have) do return false
	for name in written {
		hit := false
		for other in have do hit = hit || same_name(folded(name, engine), other, engine)
		if !hit do return false
	}
	return true
}

// Whether two lists of columns as a catalog has them are the same columns, in any order.
@(private = "file")
same_set :: proc(a, b: []string, engine: sql.Dialect) -> bool {
	if len(a) != len(b) do return false
	for name in a {
		hit := false
		for other in b do hit = hit || same_name(name, other, engine)
		if !hit do return false
	}
	return true
}

@(private = "file")
kind_word :: proc(kind: sql.Constraint_Kind) -> string {
	switch kind {
	case .Primary_Key: return "primary key"
	case .Unique: return "unique"
	case .Foreign_Key: return "foreign key"
	case .Check: return "check"
	}
	return ""
}

@(private = "file")
kind_said :: proc(kind: sql.Constraint_Kind) -> string {
	switch kind {
	case .Primary_Key: return "its primary key"
	case .Unique: return "a unique key"
	case .Foreign_Key: return "a foreign key"
	case .Check: return "a check"
	}
	return ""
}

@(private = "file")
violation_of :: proc(kind: sql.Constraint_Kind) -> string {
	switch kind {
	case .Primary_Key, .Unique: return "UniqueViolation"
	case .Foreign_Key: return "ForeignKeyViolation"
	case .Check: return "CheckViolation"
	}
	return ""
}

// A name as the program would write it: as it is if it can be, and in quotes if it can't.
@(private = "file")
written_name :: proc(name: string, engine: sql.Dialect) -> string {
	return engine == .SQLite ? sql.sqlite_ident(name) : sql.pg_ident(name)
}

// What a form asks for, as written: its kind and its columns, its name, or neither for a primary key.
@(private = "file")
Asked :: struct {
	kind:    sql.Constraint_Kind,
	columns: []string,
	named:   string,
}

// Why a form names nothing a guard can rely on: the message and help an error gives, and whether it's about the name rather than the form.
@(private = "file")
Refusal :: struct {
	message, help: string,
	at_name:       bool,
	at_whole:      bool,
}

// The constraint `asked` names among `all`, a table's, or why it names none that can be relied on. The same for the program's form and for
// working out what to offer in an error's help, so what's offered is what compiles.
@(private = "file")
find_constraint :: proc(table, shown_table: string, asked: Asked, all: []sql.Named_Constraint, engine: sql.Dialect, said: string, listing := false) -> (found: int, refused: Refusal) {
	found = -1
	want := asked.kind
	// A column written twice would match a list one longer, as `(lo, lo)` would `(lo, hi)`.
	for name, i in asked.columns do for other in asked.columns[:i] do if same_name(folded(name, engine), folded(other, engine), engine) {
		refused = {message = fmt.tprintf("`%s` is written twice in `(%s)`, and a constraint has each of its columns once", name, strings.join(asked.columns, ", ", context.temp_allocator)), help = "Write each column once.", at_whole = true}
		return
	}
	chosen := make([dynamic]int, context.temp_allocator)
	switch {
	case asked.named != "":
		name := folded(asked.named, engine)
		// On SQLite only a name the schema gave is a constraint's name: a key's index has one no violation says, and a check with none is
		// said as its text.
		for c, i in all do if same_name(c.name, name, engine) && (engine == .Postgres || c.declared) do append(&chosen, i)
		if len(chosen) == 0 {
			refused = {message = fmt.tprintf("`%s` has no constraint named `%s`", table, name), at_name = true}
			return
		}
		// On SQLite a check and a key can have the same name; the one of the kind asked for is meant.
		same_kind := make([dynamic]int, context.temp_allocator)
		for i in chosen do if all[i].kind == want do append(&same_kind, i)
		if len(same_kind) > 0 do chosen = same_kind
		if all[chosen[0]].kind != want {
			c := all[chosen[0]]
			refused = {message = fmt.tprintf("`%s` is %s of `%s`, not %s", name, kind_said(c.kind), table, kind_said(want)), at_name = true}
			if !listing do if form := form_for(table, shown_table, all, chosen[0], engine, said); form != "" do refused.help = fmt.tprintf("Write `%s`, and compare it with a %s's `constraint`.", form, violation_of(c.kind))
			return
		}
	case len(asked.columns) > 0:
		if want == .Check && engine == .SQLite {
			refused = {message = "on SQLite a check is named by its name, as its violation says only that"}
			named := make([dynamic]string, context.temp_allocator)
			// Only what compiles, once each.
			if !listing do for c in all {
				if c.kind != .Check || !c.declared || !same_columns(asked.columns, c.columns, engine) do continue
				form := fmt.tprintf("`check %s %s`", shown_table, written_name(c.name, engine))
				if slice.contains(named[:], form) do continue
				if _, no := find_constraint(table, shown_table, {.Check, nil, written_name(c.name, engine)}, all, engine, said, true); no.message == "" do append(&named, form)
			}
			refused.help = len(named) > 0 ? fmt.tprintf("Write %s.", strings.join(named[:], " or ")) : "Give it a name of its own with `constraint` where it's made, as `constraint adult check (age >= 18)`, and name it by that, as `check users adult`. SQLite can't rename a check, so for one a migration has already made, that's making the table again."
			return
		}
		for c, i in all do if c.kind == want && !c.expression && same_columns(asked.columns, c.columns, engine) do append(&chosen, i)
		if len(chosen) == 0 {
			columns := make([dynamic]string, context.temp_allocator)
			for each in asked.columns do append(&columns, folded(each, engine))
			if want == .Unique {
				for c in all do if c.kind == .Primary_Key && same_columns(asked.columns, c.columns, engine) {
					refused = {message = fmt.tprintf("`%s (%s)` is `%s`'s primary key", table, strings.join(columns[:], ", "), table), help = fmt.tprintf("Write `primary key %s`.", shown_table)}
					return
				}
			}
			what := want == .Check ? fmt.tprintf("no check that reads (%s), and only those", strings.join(columns[:], ", ")) : fmt.tprintf("no %s on (%s)", want == .Unique ? "unique key" : kind_word(want), strings.join(columns[:], ", "))
			refused = {message = fmt.tprintf("`%s` has %s", table, what)}
			return
		}
	case:
		for c, i in all do if c.kind == .Primary_Key do append(&chosen, i)
		if len(chosen) == 0 {
			refused = {message = fmt.tprintf("`%s` has no primary key", table)}
			return
		}
	}
	// SQLite gives a check the name written before it, which can be another's: a name that's two checks' isn't the one the program means.
	if asked.named != "" && len(chosen) > 1 && want == .Check {
		refused = {message = fmt.tprintf("%d checks of `%s` are called `%s`, so a guard can't tell which broke", len(chosen), table, all[chosen[0]].name), at_name = true}
		refused.help = "SQLite gives a check the name written before it in its column, or since the last comma between a table's constraints, so a check after another's `constraint n2` is called `n2` too. Give each its own `constraint` name where it's made."
		return
	}
	// Keys on the same columns: a row that breaks one breaks all, and the one checked first is what a violation says.
	if len(chosen) > 1 && (want == .Unique || want == .Primary_Key) {
		kept := make([dynamic]int, context.temp_allocator)
		for i in chosen {
			covered := false
			for j in chosen do covered = covered || all[i].covered_by != "" && all[i].covered_by == all[j].text
			if !covered do append(&kept, i)
		}
		if len(kept) > 0 do chosen = kept
	}
	first := all[chosen[0]]
	for i in chosen[1:] {
		if all[i].text == first.text do continue
		forms := make([dynamic]string, context.temp_allocator)
		if !listing {
			for each in chosen {
				form := fmt.tprintf("%s %s %s", kind_word(all[each].kind), shown_table, written_name(all[each].name, engine))
				if _, no := find_constraint(table, shown_table, {all[each].kind, nil, written_name(all[each].name, engine)}, all, engine, said, true); no.message == "" do append(&forms, fmt.tprintf("`%s`", form))
			}
		}
		things := want == .Check ? "checks" : want == .Foreign_Key ? "foreign keys" : "unique keys"
		refused = {message = fmt.tprintf("`%s` has %d %s on these columns, and a violation tells them apart by name", table, len(chosen), things)}
		refused.help = len(forms) > 0 ? fmt.tprintf("Name one: %s.", strings.join(forms[:], " or ")) : "Give each a name of its own with `constraint` in a migration, and name one by that here."
		return
	}
	if first.doubt != "" {
		refused = {message = fmt.tprintf("a guard on this can't be relied on: %s", first.doubt), help = first.help, at_whole = true}
		if refused.help == "" do refused.help = fmt.tprintf("Give it a name of your own in a migration, with `constraint` where it's made or `alter table %s rename constraint ... to ...` after, and name it by that here.", shown_table)
		return
	}
	// Another constraint that says the same when it's broken would be answered as this one. Unless it's a key on the same columns, named by
	// them: what's asked is then a row that has the same values in those, which either says.
	for other, i in all {
		if violation_of(other.kind) != violation_of(first.kind) || other.text != first.text || slice.contains(chosen[:], i) do continue
		if asked.named == "" && (other.kind == .Unique || other.kind == .Primary_Key) && (first.kind == .Unique || first.kind == .Primary_Key) && same_set(other.columns, first.columns, engine) do continue
		help := "Give each a name of its own with `constraint` in a migration, so their violations differ."
		if first.kind == .Unique || first.kind == .Primary_Key {
			written := make([dynamic]string, context.temp_allocator)
			for column in first.columns do append(&written, written_name(column, engine))
			if found, _ := find_constraint(table, shown_table, {first.kind, written[:], ""}, all, engine, said, true); found >= 0 && all[found].text == first.text {
				help = fmt.tprintf("Name it by its columns, `%s %s (%s)`, which is a row that breaks either.", kind_word(first.kind), shown_table, strings.join(written[:], ", "))
				if first.kind == .Primary_Key do help = fmt.tprintf("Write `primary key %s`, which is a row that breaks either.", shown_table)
			}
		}
		if engine == .SQLite && first.kind == .Check do help = "Give each a name of its own with `constraint`, so their violations differ. SQLite gives a check the name written before it in its table, if there's one since the last comma between constraints, so a check after `constraint n` on the last column is called `n` too."
		refused = {message = fmt.tprintf("on %s, this and another %s of `%s` both fail as `%s`, so a guard can't tell which broke", said, first.kind == .Check ? "check" : "constraint", table, first.text), help = help, at_whole = true}
		return
	}
	return chosen[0], {}
}

// The form that names `all[index]` and compiles, or "": by its columns where that's this one, and by its name where it isn't or it has a name
// of its own.
@(private = "file")
form_for :: proc(table, shown_table: string, all: []sql.Named_Constraint, index: int, engine: sql.Dialect, said: string) -> string {
	c := all[index]
	tries := make([dynamic]Asked, context.temp_allocator)
	written := make([dynamic]string, context.temp_allocator)
	for column in c.columns do append(&written, written_name(column, engine))
	switch {
	case c.kind == .Primary_Key:
		append(&tries, Asked{kind = .Primary_Key})
	case c.declared && (c.kind == .Check || c.partial):
		append(&tries, Asked{kind = c.kind, named = written_name(c.name, engine)})
		if len(c.columns) > 0 && !c.expression do append(&tries, Asked{kind = c.kind, columns = written[:]})
	case:
		if len(c.columns) > 0 && !c.expression do append(&tries, Asked{kind = c.kind, columns = written[:]})
		append(&tries, Asked{kind = c.kind, named = written_name(c.name, engine)})
	}
	for asked in tries {
		found, _ := find_constraint(table, shown_table, asked, all, engine, said, true)
		if found < 0 || all[found].text != c.text do continue
		if asked.kind == .Primary_Key do return fmt.aprintf("primary key %s", shown_table)
		if asked.named != "" do return fmt.aprintf("%s %s %s", kind_word(asked.kind), shown_table, asked.named)
		return fmt.aprintf("%s %s (%s)", kind_word(asked.kind), shown_table, strings.join(asked.columns, ", "))
	}
	return ""
}

// What the table has that a guard can name, as the program would write each, for an error's help.
@(private = "file")
has_list :: proc(table, shown_table: string, all: []sql.Named_Constraint, engine: sql.Dialect, said: string) -> string {
	forms := make([dynamic]string, context.temp_allocator)
	for _, i in all {
		form := form_for(table, shown_table, all, i, engine, said)
		if form != "" && !slice.contains(forms[:], form) do append(&forms, form)
	}
	b := strings.builder_make(context.temp_allocator)
	if len(forms) == 0 do fmt.sbprintf(&b, "`%s` has no constraint a guard can name.", shown_table)
	else {
		// A dozen at most, as a table can have hundreds.
		shown := forms[:min(len(forms), 12)]
		fmt.sbprintf(&b, "What a guard can name of `%s`: ", shown_table)
		for each, i in shown {
			if i > 0 do strings.write_string(&b, i == len(forms) - 1 ? " and " : ", ")
			fmt.sbprintf(&b, "`%s`", each)
		}
		if len(forms) > len(shown) do fmt.sbprintf(&b, ", and %d more", len(forms) - len(shown))
		strings.write_string(&b, ".")
	}
	unnamed := 0
	for c in all do if engine == .SQLite && c.kind == .Check && !c.declared do unnamed += 1
	if unnamed > 0 do fmt.sbprintf(&b, " A check without a name can't be named on SQLite: give it one with `constraint` where it's made.")
	return strings.to_string(b)
}

// The database a form names as its file writes it, as `s.Shop` under `import shop as s`, for an error or a help that gives a form to write.
receiver_written :: proc(n: ^Sql_Name) -> string {
	if r := n.receiver; r != nil && n.file != nil && r.pos.offset >= 0 && r.pos.offset < r.end && r.end <= len(n.file.text) do return n.file.text[r.pos.offset:r.end]
	return n.from != nil ? fmt.tprintf("%s.%s", n.from.name, n.database) : n.database
}

@(private = "file")
resolve_name :: proc(file: ^Source_File, n: ^Sql_Name, engine: sql.Dialect, cat: ^sql.Catalog, sqlite: ^sql.Sqlite, scripts: []Name_Script) -> bool {
	table := folded(n.table, engine)
	schema := n.schema != "" ? folded(n.schema, engine) : ""
	raw := table
	all: []sql.Named_Constraint
	found := false
	copied := ""
	database := receiver_written(n)
	if completing.on && completing_name(n, engine, cat, sqlite, schema, table) do return false
	if engine == .SQLite {
		if schema != "" && !sql.ascii_equal_fold(schema, "main") {
			name_report(file, n, n.table_at, len(n.table), fmt.tprintf("SQLite's schemas are the files a connection attaches, and `%s` isn't one this program's schema makes", schema), "Leave it out, as `unique users (email)`.")
			return false
		}
		raw, all, found = sql.sqlite_constraints(sqlite, table)
	} else if r := sql.find_relation(cat, schema, table); r != nil && r.kind == 'r' && r.schema != "pg_catalog" {
		raw, all, found = r.name, sql.pg_constraints(cat, r), true
		copied = r.copied
		n.table_found = schema != "" ? fmt.aprintf("%s.%s", sql.pg_ident(r.schema), sql.pg_ident(r.name)) : sql.pg_ident(r.name)
	}
	if !found {
		tables := make([dynamic]string, context.temp_allocator)
		if engine == .SQLite {
			rows, _ := sql.sqlite_texts(sqlite, "select name from sqlite_schema where type = 'table' and name not like 'sqlite_%' and name != 'sloppy_migrations' order by name")
			for row in rows do append(&tables, fmt.tprintf("`%s`", sql.sqlite_ident(row[0])))
		} else {
			for _, r in cat.relations do if r.kind == 'r' && r.schema != "pg_catalog" && r.schema != "information_schema" do append(&tables, fmt.tprintf("`%s`", r.schema == "public" ? sql.pg_ident(r.name) : fmt.tprintf("%s.%s", sql.pg_ident(r.schema), sql.pg_ident(r.name))))
			slice.sort(tables[:])
		}
		help := len(tables) > 0 ? fmt.tprintf("It has %s.", strings.join(tables[:], ", ")) : "It has no tables."
		name_report(file, n, n.table_at, len(n.table), fmt.tprintf("`%s`'s schema has no table `%s`", database, table), help)
		return false
	}
	shown_table := written_name(raw, engine)
	n.table_raw, n.schema_raw = raw, schema
	if schema != "" && engine == .Postgres do shown_table = fmt.aprintf("%s.%s", written_name(schema, engine), shown_table)
	asked := Asked{kind = sql.Constraint_Kind(n.kind), columns = n.columns, named = n.named}
	index, refused := find_constraint(raw, shown_table, asked, all, engine, n.engine)
	if index < 0 {
		help := refused.help
		// What it has that isn't followed here, which is likely what was meant.
		if help == "" && !refused.at_whole do switch copied {
		case "like": help = fmt.tprintf("`%s` is made with `like ... including`, which copies keys and checks with names PostgreSQL chooses as it makes them, and those aren't followed here. Write them in its `create table` instead, or match the violation without comparing its `constraint`.", shown_table)
		case "inherits": if asked.kind == .Check do help = fmt.tprintf("`%s` inherits another table, and the checks it inherits, named as the other's, aren't followed here. Name the other table's check, which is the same name, or match the violation without comparing its `constraint`.", shown_table)
		}
		if help == "" do help = has_list(raw, shown_table, all, engine, n.engine)
		switch {
		case refused.at_whole: name_report(file, n, n.pos.offset, n.end - n.pos.offset, refused.message, help)
		case refused.at_name && n.named_at >= 0: name_report(file, n, n.named_at, len(n.named), refused.message, help)
		case: name_report(file, n, n.table_at, len(n.table), refused.message, help)
		}
		return false
	}
	c := all[index]
	n.text = c.text
	n.shown = form_for(raw, shown_table, all, index, engine, n.engine)
	if n.shown == "" do n.shown = fmt.aprintf("%s %s", kind_word(c.kind), shown_table)
	sorted := slice.clone(c.columns)
	slice.sort(sorted)
	n.columns_found, n.columns_compared = sorted, c.columns_exact
	overlaps := make([dynamic]Sql_Overlap)
	for o in c.overlaps {
		certain := engine == .SQLite || !all[o].deferrable && c.deferrable
		append(&overlaps, Sql_Overlap{text = all[o].text, form = form_for(raw, shown_table, all, o, engine, n.engine), certain = certain})
	}
	n.overlaps = overlaps[:]
	n.value.v = String_Lit{segments = slice.clone([]string{c.text}), name = n}
	made_at(n, c, raw, scripts)
	return true
}

// Where the migration that made it is, for going to it: PostgreSQL's parser says, and SQLite's is found by the statement it keeps, which is
// the migration's text unless a later `alter table` rewrote it.
@(private = "file")
made_at :: proc(n: ^Sql_Name, c: sql.Named_Constraint, table: string, scripts: []Name_Script) {
	n.made_offset = -1
	if c.statement == "" {
		for s in scripts {
			if raw_data(s.text) != raw_data(c.made.script) || c.made.at < 0 do continue
			n.made_path = s.path
			n.made_offset = s.offset + c.made.at
			return
		}
		return
	}
	#reverse for s in scripts {
		if at := strings.index(s.text, c.statement); at >= 0 {
			n.made_path = s.path
			n.made_offset = s.offset + at + max(c.made.at, 0)
			return
		}
	}
	// Rewritten, as SQLite rewrites the statement when its table or a column is renamed: the `create table` that made it, at least, under
	// the name it had then.
	name := strings.to_lower(table, context.temp_allocator)
	#reverse for s in scripts {
		lower := strings.to_lower(s.text, context.temp_allocator)
		for _ in 0 ..< 16 {
			if at := create_table_of(lower, name); at >= 0 {
				n.made_path = s.path
				n.made_offset = s.offset + at
				return
			}
			before := renamed_from(lower, name)
			if before == "" || before == name do break
			name = before
		}
	}
}

// Where `create table <name>` is in a script in lower case, with or without `if not exists` and quotes, or -1.
@(private = "file")
create_table_of :: proc(text, name: string) -> int {
	for from := 0; from < len(text); {
		at := strings.index(text[from:], "create table ")
		if at < 0 do return -1
		at += from
		rest := strings.trim_left_space(text[at + len("create table "):])
		if strings.has_prefix(rest, "if not exists ") do rest = strings.trim_left_space(rest[len("if not exists "):])
		if word, _ := sql_word(rest); word == name do return at
		from = at + 1
	}
	return -1
}

// The name a table had before `alter table <it> rename to <name>` in a script in lower case, or "".
@(private = "file")
renamed_from :: proc(text, name: string) -> string {
	found := ""
	for from := 0; from < len(text); {
		at := strings.index(text[from:], "alter table ")
		if at < 0 do break
		at += from
		from = at + 1
		rest := strings.trim_left_space(text[at + len("alter table "):])
		if strings.has_prefix(rest, "if exists ") do rest = strings.trim_left_space(rest[len("if exists "):])
		before, after := sql_word(rest)
		after = strings.trim_left_space(after)
		if !strings.has_prefix(after, "rename to ") do continue
		if word, _ := sql_word(strings.trim_left_space(after[len("rename to "):])); word == name do found = before
	}
	return found
}

// The name at the start of `text`, unquoted, and what's after it.
@(private = "file")
sql_word :: proc(text: string) -> (string, string) {
	if strings.has_prefix(text, "\"") {
		end := strings.index_byte(text[1:], '"')
		if end < 0 do return "", ""
		return text[1:end + 1], text[end + 2:]
	}
	i := 0
	for i < len(text) && (text[i] == '_' || text[i] >= 'a' && text[i] <= 'z' || text[i] >= '0' && text[i] <= '9' || text[i] >= 0x80) do i += 1
	return text[:i], text[i:]
}

// `sloppy complete` in a name: what the schema has where the word being typed is, the tables, a table's columns, or the names of its
// constraints of the kind written that a guard can name by them. False if no word in it is being typed.
@(private = "file")
completing_name :: proc(n: ^Sql_Name, engine: sql.Dialect, cat: ^sql.Catalog, sqlite: ^sql.Sqlite, schema, table: string) -> bool {
	typed := strings.has_suffix(n.table, COMPLETING) || strings.has_suffix(n.named, COMPLETING)
	for column in n.columns do typed = typed || strings.has_suffix(column, COMPLETING)
	if !typed || !is_completing(COMPLETING) do return typed
	// Nothing for a form that's refused whatever's written in it: on SQLite a foreign key, whose violation says no name, and a check by its
	// columns, which is named by its name.
	if engine == .SQLite && (n.kind == .Foreign_Key || n.kind == .Check && len(n.columns) > 0) do return true
	tables := make([dynamic]string, context.temp_allocator)
	columns := make([dynamic]string, context.temp_allocator)
	all: []sql.Named_Constraint
	raw := table
	if engine == .SQLite {
		rows, _ := sql.sqlite_texts(sqlite, "select name from sqlite_schema where type = 'table' and name not like 'sqlite_%' and name != 'sloppy_migrations' order by name")
		for row in rows do append(&tables, sql.sqlite_ident(row[0]))
		found := false
		raw, all, found = sql.sqlite_constraints(sqlite, table)
		if found {
			escaped, _ := strings.replace_all(raw, "'", "''", context.temp_allocator)
			info, _ := sql.sqlite_texts(sqlite, fmt.tprintf("select name from pragma_table_info('%s') order by cid", escaped))
			for row in info do append(&columns, sql.sqlite_ident(row[0]))
		}
	} else {
		for _, r in cat.relations do if r.kind == 'r' && r.schema != "pg_catalog" && r.schema != "information_schema" && (schema == "" || r.schema == schema) do append(&tables, sql.pg_ident(r.name))
		slice.sort(tables[:])
		if r := sql.find_relation(cat, schema, table); r != nil {
			raw, all = r.name, sql.pg_constraints(cat, r)
			for column in r.columns do append(&columns, sql.pg_ident(column.name))
		}
	}
	switch {
	case strings.has_suffix(n.table, COMPLETING):
		complete_sql(tables[:], "table")
	case strings.has_suffix(n.named, COMPLETING):
		names := make([dynamic]string, context.temp_allocator)
		shown := written_name(raw, engine)
		for c, i in all {
			if c.kind != sql.Constraint_Kind(n.kind) || c.name == "" do continue
			asked := Asked{kind = c.kind, named = written_name(c.name, engine)}
			if found, _ := find_constraint(raw, shown, asked, all, engine, n.engine, true); found == i do append(&names, asked.named)
		}
		complete_sql(names[:], kind_word(sql.Constraint_Kind(n.kind)))
	case:
		complete_sql(columns[:], fmt.tprintf("column of %s", written_name(raw, engine)))
	}
	return true
}
