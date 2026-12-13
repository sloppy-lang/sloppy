/*
SQLite is its own best description of itself, so the compiler holds a real, empty, in-memory database. The schema's
migrations run on it, and every query is prepared against it, which settles syntax and names exactly as the program
will see them at run time. Preparing doesn't say what a query's types are, or whether it can give NULL or how many
rows, so the analyzer still works those out, from this database's tables and sqlite_catalog.txt.

libpg_query parses queries for that. SQLite's dialect is close enough to PostgreSQL's for what queries use, and the few
differences are rewritten by `for_parser`. Something it can't read is a compile error, never a guess.
*/
package sql

import "core:c"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strconv"
import "core:strings"

when ODIN_OS == .WASI {
	foreign import sqlite "lib/wasm/sqlite3.o" // an object, as parse.odin's is
} else {
	foreign import sqlite {"lib/libsqlite3.a", "system:m"}
}

@(private = "file")
SQLITE_OK :: 0
@(private = "file")
SQLITE_ROW :: 100
@(private = "file")
SQLITE_OPEN_READONLY :: 0x00000001
SQLITE_OPEN_READWRITE :: 0x00000002
@(private = "file")
SQLITE_OPEN_CREATE :: 0x00000004
@(private = "file")
SQLITE_OPEN_MEMORY :: 0x00000080

@(private = "file", default_calling_convention = "c")
foreign sqlite {
	sqlite3_open_v2 :: proc(filename: cstring, db: ^rawptr, flags: c.int, vfs: cstring) -> c.int ---
	sqlite3_close :: proc(db: rawptr) -> c.int ---
	sqlite3_exec :: proc(db: rawptr, sql: cstring, callback: rawptr, arg: rawptr, errmsg: ^cstring) -> c.int ---
	sqlite3_free :: proc(p: rawptr) ---
	sqlite3_errmsg :: proc(db: rawptr) -> cstring ---
	sqlite3_error_offset :: proc(db: rawptr) -> c.int ---
	sqlite3_prepare_v2 :: proc(db: rawptr, sql: cstring, length: c.int, stmt: ^rawptr, tail: ^cstring) -> c.int ---
	sqlite3_step :: proc(stmt: rawptr) -> c.int ---
	sqlite3_finalize :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_count :: proc(stmt: rawptr) -> c.int ---
	sqlite3_column_int :: proc(stmt: rawptr, column: c.int) -> c.int ---
	sqlite3_column_text :: proc(stmt: rawptr, column: c.int) -> cstring ---
	sqlite3_column_type :: proc(stmt: rawptr, column: c.int) -> c.int ---
	sqlite3_column_name :: proc(stmt: rawptr, column: c.int) -> cstring ---
	sqlite3_create_collation_v2 :: proc(db: rawptr, name: cstring, encoding: c.int, arg: rawptr, compare: Collation, destroy: rawptr) -> c.int ---
	sqlite3_create_function_v2 :: proc(db: rawptr, name: cstring, args: c.int, flags: c.int, arg: rawptr, call: Sql_Function, step: Sql_Function, final: Sql_Final, destroy: rawptr) -> c.int ---
	sqlite3_create_window_function :: proc(db: rawptr, name: cstring, args: c.int, flags: c.int, arg: rawptr, step: Sql_Function, final: Sql_Final, value: Sql_Final, inverse: Sql_Function, destroy: rawptr) -> c.int ---
	sqlite3_result_null :: proc(ctx: rawptr) ---
}

@(private = "file")
Collation :: #type proc "c" (arg: rawptr, a_length: c.int, a: rawptr, b_length: c.int, b: rawptr) -> c.int
@(private = "file")
Sql_Function :: #type proc "c" (ctx: rawptr, count: c.int, args: [^]rawptr)
@(private = "file")
Sql_Final :: #type proc "c" (ctx: rawptr)

// A program whose schema has a decimal column links SQLite's decimal extension (runtime/sl_sqlite_decimal.c), whose collation a table can name and whose
// functions a query can call. The compiler only prepares statements and runs migrations on an empty database, so it has the names with no work behind them:
// the functions give NULL, and the collation compares as the extension does, by value, so a migration's own rows meet the same unique keys.
@(private = "file")
sqlite_decimal_names :: proc(db: rawptr) {
	UTF8 :: 1
	DETERMINISTIC :: 0x800
	none :: proc "c" (ctx: rawptr, count: c.int, args: [^]rawptr) {sqlite3_result_null(ctx)}
	step :: proc "c" (ctx: rawptr, count: c.int, args: [^]rawptr) {}
	final :: proc "c" (ctx: rawptr) {sqlite3_result_null(ctx)}
	compare :: proc "c" (arg: rawptr, a_length: c.int, a: rawptr, b_length: c.int, b: rawptr) -> c.int {
		return c.int(decimal_compare(string((cast([^]u8)a)[:a_length]), string((cast([^]u8)b)[:b_length])))
	}
	sqlite3_create_collation_v2(db, "decimal", UTF8, nil, compare, nil)
	Named :: struct {
		name: cstring,
		args: c.int,
	}
	for f in ([]Named{{"decimal", 1}, {"decimal", 2}, {"decimal_exp", 1}, {"decimal_exp", 2}, {"decimal_cmp", 2}, {"decimal_add", 2}, {"decimal_sub", 2}, {"decimal_mul", 2}, {"decimal_pow2", 1}}) {
		sqlite3_create_function_v2(db, f.name, f.args, UTF8 | DETERMINISTIC, nil, none, nil, nil, nil)
	}
	sqlite3_create_window_function(db, "decimal_sum", 1, UTF8 | DETERMINISTIC, nil, step, final, final, step, nil)
}

// Two numbers as text, by value: -1, 0 or 1. `1.0` and `1.00` are the same. Text that isn't a number is ordered after every one, and by its bytes.
decimal_compare :: proc "contextless" (a, b: string) -> int {
	Parsed :: struct {
		negative: bool,
		whole:    string, // without zeros in front
		fraction: string, // without zeros behind
		ok:       bool,
	}
	parse :: proc "contextless" (text: string) -> (p: Parsed) {
		t := text
		if len(t) > 0 && (t[0] == '-' || t[0] == '+') {
			p.negative = t[0] == '-'
			t = t[1:]
		}
		point := len(t)
		for ch, i in t {
			if ch == '.' && point == len(t) {
				point = i
			} else if ch < '0' || ch > '9' {
				return
			}
		}
		if len(t) == 0 || t == "." do return
		p.whole, p.fraction = t[:point], point < len(t) ? t[point + 1:] : ""
		for len(p.whole) > 0 && p.whole[0] == '0' do p.whole = p.whole[1:]
		for len(p.fraction) > 0 && p.fraction[len(p.fraction) - 1] == '0' do p.fraction = p.fraction[:len(p.fraction) - 1]
		if p.whole == "" && p.fraction == "" do p.negative = false
		p.ok = true
		return
	}
	bytes :: proc "contextless" (a, b: string) -> int {
		for i in 0 ..< min(len(a), len(b)) {
			if a[i] != b[i] do return a[i] < b[i] ? -1 : 1
		}
		return len(a) < len(b) ? -1 : (len(a) > len(b) ? 1 : 0)
	}
	x, y := parse(a), parse(b)
	if !x.ok || !y.ok {
		if x.ok != y.ok do return x.ok ? -1 : 1
		return bytes(a, b)
	}
	if x.negative != y.negative do return x.negative ? -1 : 1
	order := len(x.whole) != len(y.whole) ? (len(x.whole) < len(y.whole) ? -1 : 1) : bytes(x.whole, y.whole)
	if order == 0 do order = bytes(x.fraction, y.fraction)
	return x.negative ? -order : order
}

Sqlite :: struct {
	db: rawptr,
}

sqlite_open :: proc() -> ^Sqlite {
	s := new(Sqlite)
	if sqlite3_open_v2(":memory:", &s.db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_MEMORY, nil) != SQLITE_OK {
		panic("SQLite couldn't open an in-memory database")
	}
	sqlite_decimal_names(s.db)
	return s
}

// A database that's already there, as `sloppy sql pull` and `verify` read one, which mustn't change it or make one where there's nothing.
sqlite_open_file :: proc(path: string) -> (^Sqlite, string) {
	s := new(Sqlite)
	if sqlite3_open_v2(strings.clone_to_cstring(path, context.temp_allocator), &s.db, SQLITE_OPEN_READONLY, nil) != SQLITE_OK {
		message := strings.clone_from_cstring(sqlite3_errmsg(s.db))
		sqlite3_close(s.db)
		free(s)
		return nil, message
	}
	sqlite_decimal_names(s.db)
	// A file that isn't a database only says so once it's read.
	if _, failed := sqlite_prepare(s, "select 1 from sqlite_schema"); failed != nil {
		e := failed.?
		sqlite_close(s)
		return nil, e.message
	}
	return s, ""
}

// What made each table, index, view and trigger, in an order they can be run in again: tables first, as SQLite keeps each as it was written. `db.migrate()`'s
// record is left out, as it's no package's schema.
sqlite_schema_statements :: proc(s: ^Sqlite) -> []string {
	out := make([dynamic]string)
	rows := query_rows(s, "select sql from sqlite_schema where sql is not null and name not like 'sqlite_%' and tbl_name != 'sloppy_migrations' order by case type when 'table' then 0 when 'index' then 1 when 'view' then 2 else 3 end, rowid")
	for next_row(rows) do append(&out, strings.clone(cell(rows, 0)))
	return out[:]
}

sqlite_close :: proc(s: ^Sqlite) {
	sqlite3_close(s.db)
	free(s)
}

// Runs a migration, however many statements it has, one at a time, so a mistake's offset is into the whole script.
sqlite_apply :: proc(s: ^Sqlite, script: string) -> Maybe(Error) {
	source := strings.clone_to_cstring(script, context.temp_allocator)
	base := uintptr(rawptr(source))
	start := 0
	for start < len(script) {
		stmt: rawptr
		tail: cstring
		if sqlite3_prepare_v2(s.db, cstring(rawptr(base + uintptr(start))), -1, &stmt, &tail) != SQLITE_OK {
			return sqlite_error_in(s, script, start, len(script), strings.clone_from_cstring(sqlite3_errmsg(s.db)))
		}
		end := tail != nil ? int(uintptr(rawptr(tail)) - base) : len(script)
		// Only space or a comment was left, which makes no statement.
		if stmt == nil {
			start = max(end, start + 1)
			continue
		}
		for sqlite3_step(stmt) == SQLITE_ROW {}
		if sqlite3_finalize(stmt) != SQLITE_OK {
			return sqlite_error_in(s, script, start, end, strings.clone_from_cstring(sqlite3_errmsg(s.db)))
		}
		start = end
	}
	return nil
}

// A mistake in the statement that starts at `start` of a script, with its place in the whole script. What it names is looked for in that
// statement, so `table users already exists` is at the second `create table users`, not the first.
@(private = "file")
sqlite_error_in :: proc(s: ^Sqlite, script: string, start, end: int, message: string) -> Error {
	e := sqlite_error(s, script[start:end], message)
	if e.offset >= 0 do e.offset += start
	return e
}

// What SQLite said, and where. It gives a place for a mistake in how a statement is written and for a column that isn't there, and none
// for most of what it only finds by looking something up, as a table. Those name what they couldn't find, so the place is where that's
// written: the first time it appears as a whole word, outside a string or a comment.
@(private = "file")
sqlite_error :: proc(s: ^Sqlite, text, message: string) -> Error {
	at := int(sqlite3_error_offset(s.db))
	if at >= 0 do return misplaced_param(text, Error{at, message, ""})
	named := ""
	for before in ([]string{"no such table: ", "no such column: ", "no such function: ", "no such index: ", "no such collation sequence: ", "no such view: ", "no such trigger: ", "ambiguous column name: ", "no such module: ", "duplicate column name: "}) {
		if strings.has_prefix(message, before) do named = message[len(before):]
	}
	// `table books has no column named titel`, of an `insert` or an `update`.
	if cut := strings.index(message, " has no column named "); cut >= 0 do named = message[cut + len(" has no column named "):]
	// `table users already exists`, and the same of an index, a view or a trigger.
	if strings.has_suffix(message, " already exists") {
		words := strings.fields(message[:len(message) - len(" already exists")], context.temp_allocator)
		if len(words) == 2 do named = words[1]
	}
	// `main.books`, as SQLite says a table it looked for in a database, is written `books`.
	if dot := strings.last_index_byte(named, '.'); dot >= 0 && !strings.contains(text, named) do named = named[dot + 1:]
	if named == "" do return Error{-1, message, ""}
	return Error{word_in(text, named), message, ""}
}

// Where `named` is first written as a whole word, outside a string or a comment, ignoring case, or -1.
word_in :: proc(text, named: string) -> int {
	word :: proc(b: u8) -> bool {return b == '_' || b >= '0' && b <= '9' || b >= 'a' && b <= 'z' || b >= 'A' && b <= 'Z' || b >= 0x80}
	for i := 0; i + len(named) <= len(text); i += 1 {
		switch text[i] {
		case '\'':
			// A string, in which a quote is written twice.
			for i += 1; i < len(text); i += 1 {
				if text[i] != '\'' do continue
				if i + 1 < len(text) && text[i + 1] == '\'' {
					i += 1
					continue
				}
				break
			}
			continue
		case '-':
			if i + 1 < len(text) && text[i + 1] == '-' {
				for i < len(text) && text[i] != '\n' do i += 1
				continue
			}
		case '/':
			if i + 1 < len(text) && text[i + 1] == '*' {
				end := strings.index(text[i + 2:], "*/")
				if end < 0 do return -1
				i += end + 3
				continue
			}
		}
		if !strings.equal_fold(text[i:i + len(named)], named) do continue
		if i > 0 && word(text[i - 1]) do continue
		if i + len(named) < len(text) && word(text[i + len(named)]) do continue
		return i
	}
	return -1
}

// Whether SQLite accepts this, and how many columns it gives. `?1` is how parameters are written here.
sqlite_prepare :: proc(s: ^Sqlite, text: string) -> (columns: int, err: Maybe(Error)) {
	source := strings.clone_to_cstring(text)
	stmt: rawptr
	tail: cstring
	if sqlite3_prepare_v2(s.db, source, -1, &stmt, &tail) != SQLITE_OK {
		return 0, sqlite_error(s, text, strings.clone_from_cstring(sqlite3_errmsg(s.db)))
	}
	defer sqlite3_finalize(stmt)
	if strings.trim(string(tail), " \t\r\n;") != "" {
		return 0, Error{statement_start(text, len(text) - len(string(tail))), "this has more than one statement, and each `sql` block runs exactly one", ""}
	}
	return int(sqlite3_column_count(stmt)), nil
}

// A statement with nothing to type, which may also not make sense to prepare against the finished schema, like
// `create table` for a table the migrations have already made.
sqlite_is_utility :: proc(text: string) -> bool {
	i := 0
	for i < len(text) {
		switch {
		case text[i] == ' ' || text[i] == '\t' || text[i] == '\n' || text[i] == '\r':
			i += 1
		case strings.has_prefix(text[i:], "--"):
			for i < len(text) && text[i] != '\n' do i += 1
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i:], "*/")
			i = end < 0 ? len(text) : i + end + 2
		case:
			end := i
			for end < len(text) && is_word(text[end]) do end += 1
			switch strings.to_lower(text[i:end], context.temp_allocator) {
			case "create", "drop", "alter", "begin", "commit", "end", "rollback", "savepoint", "release", "pragma", "vacuum", "analyze", "reindex", "attach", "detach":
				return true
			}
			return false // including a typo, which SQLite then gets to refuse
		}
	}
	return false
}

@(private = "file")
is_word :: proc(c: u8) -> bool {
	return c == '_' || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
}

// A declared type, by SQLite's rules for which storage it gets: https://sqlite.org/datatype3.html#determination_of_column_affinity.
// Only a STRICT table enforces this, so anywhere else a value might not fit, which is a decode error at run time. Text can hold
// anything, so a date, or a column with no type, is text.
@(private = "file")
storage_of :: proc(declared: string) -> string {
	upper := strings.to_upper(declared, context.temp_allocator)
	switch {
	case strings.contains(upper, "BOOL"): return "bool"
	case strings.contains(upper, "INT"): return "int8"
	case strings.contains(upper, "CHAR"), strings.contains(upper, "CLOB"), strings.contains(upper, "TEXT"): return "text"
	case strings.contains(upper, "BLOB"): return "bytea"
	case strings.contains(upper, "REAL"), strings.contains(upper, "FLOA"), strings.contains(upper, "DOUB"): return "float8"
	case strings.contains(upper, "NUMERIC"), strings.contains(upper, "DECIMAL"): return "float8"
	case strings.contains(upper, "DATE"), strings.contains(upper, "TIME"): return "text"
	}
	return UNKNOWN // whatever's put there: it reads as text, and compares with anything
}

// SQLite's own first two rules: text is kept as it's written in a column whose type says `CHAR`, `CLOB` or `TEXT` and not `INT`.
@(private = "file")
keeps_text :: proc(declared: string) -> bool {
	upper := strings.to_upper(declared, context.temp_allocator)
	return !strings.contains(upper, "INT") && (strings.contains(upper, "CHAR") || strings.contains(upper, "CLOB") || strings.contains(upper, "TEXT"))
}

// A decimal column is text, so no digit is lost, with `collate decimal`, so SQLite orders and compares it by value: `price text(10, 2) collate decimal`.
// Its numbers, if it has them, are a `numeric(p,s)`'s.
@(private = "file")
type_numbers :: proc(declared: string) -> (precision, scale: int) {
	open := strings.index_byte(declared, '(')
	close := strings.last_index_byte(declared, ')')
	if open < 0 || close < open do return 0, 0
	parts := strings.split(declared[open + 1:close], ",", context.temp_allocator)
	if len(parts) == 0 || len(parts) > 2 do return 0, 0
	p, ok := strconv.parse_int(strings.trim_space(parts[0]))
	if !ok || p < 1 do return 0, 0
	s := 0
	if len(parts) == 2 {
		if s, ok = strconv.parse_int(strings.trim_space(parts[1])); !ok do return 0, 0
	}
	return p, s
}

// Whether a type says it's a number with places, as `numeric` and `decimal(10, 2)` do.
@(private = "file")
names_decimal :: proc(declared: string) -> bool {
	for word in strings.fields(strings.to_lower(declared, context.temp_allocator), context.temp_allocator) {
		w := word
		if paren := strings.index_byte(w, '('); paren >= 0 do w = w[:paren]
		if w == "numeric" || w == "decimal" do return true
	}
	return false
}

// What each column of a `create table` is compared with, by its name in lower case, from its text as SQLite keeps it: `collate x` in its definition.
@(private = "file")
column_collations :: proc(definition: string) -> map[string]string {
	out := make(map[string]string, context.temp_allocator)
	Token :: struct {
		from, to: int,
	}
	next :: proc(text: string, at: int) -> (Token, bool) {
		i := at
		for i < len(text) {
			ch := text[i]
			switch {
			case ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r':
				i += 1
			case ch == '-' && i + 1 < len(text) && text[i + 1] == '-':
				for i < len(text) && text[i] != '\n' do i += 1
			case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
				end := strings.index(text[i + 2:], "*/")
				i = end < 0 ? len(text) : i + end + 4
			case ch == '\'' || ch == '"' || ch == '`' || ch == '[':
				close: u8 = ch == '[' ? ']' : ch
				j := i + 1
				for j < len(text) && text[j] != close do j += 1
				return Token{i, min(j + 1, len(text))}, true
			case is_word(ch) || ch >= 0x80:
				j := i
				for j < len(text) && (is_word(text[j]) || text[j] >= 0x80) do j += 1
				return Token{i, j}, true
			case:
				return Token{i, i + 1}, true
			}
		}
		return {}, false
	}
	name_of :: proc(text: string) -> string {
		if len(text) >= 2 && (text[0] == '"' || text[0] == '`' || text[0] == '[') do return strings.to_lower(text[1:len(text) - 1], context.temp_allocator)
		return strings.to_lower(text, context.temp_allocator)
	}
	at, depth := 0, 0
	// To the bracket that opens the columns. `create table t as select ...` has none of its own.
	for {
		t, ok := next(definition, at)
		if !ok do return out
		at = t.to
		word := strings.to_lower(definition[t.from:t.to], context.temp_allocator)
		if word == "as" do return out
		if word == "(" do break
	}
	depth = 1
	first, last_word := "", ""
	for depth > 0 {
		t, ok := next(definition, at)
		if !ok do break
		at = t.to
		text := definition[t.from:t.to]
		switch text {
		case "(":
			depth += 1
			continue
		case ")":
			depth -= 1
			continue
		case ",":
			if depth == 1 do first, last_word = "", ""
			continue
		}
		if depth != 1 do continue
		word := strings.to_lower(text, context.temp_allocator)
		if first == "" {
			first = name_of(text)
		} else if last_word == "collate" {
			switch first {
			case "constraint", "primary", "unique", "check", "foreign":
			case:
				out[first] = name_of(text)
			}
		}
		last_word = word
	}
	return out
}

// Whether a SQLite schema has a decimal column, so a program on it needs the collation and functions its queries are checked with.
has_decimal_column :: proc(cat: ^Catalog) -> bool {
	if cat == nil do return false
	for _, r in cat.relations {
		for column in r.columns do if column.type == "numeric" do return true
	}
	return false
}

// What's wrong with a decimal column, as each table has it now, for a column `seen` hasn't had yet: `collate decimal` on one SQLite keeps as a number, or
// a decimal whose text it would order a character at a time. Each is at its column's place in `script`, the migration that made it, where that can be
// found. A plain `numeric` column is only refused where a query reads or writes it, as a database may have one that nothing here uses. A column with one of
// PostgreSQL's types that SQLite reads as something else, as `serial`, is refused too: see `postgres_only_type`.
sqlite_decimal_mistakes :: proc(s: ^Sqlite, script: string, seen: ^map[string]bool) -> []Error {
	out := make([dynamic]Error)
	tables := query_rows(s, "select name, sql from sqlite_schema where type = 'table' and sql is not null and name not like 'sqlite_%' order by rowid")
	for next_row(tables) {
		table, definition := cell(tables, 0), cell(tables, 1)
		collations := column_collations(definition)
		columns := query_rows(s, fmt.tprintf("select name, type from pragma_table_xinfo(%s) order by cid", sql_quoted(table)))
		for next_row(columns) {
			name, declared := cell(columns, 0), cell(columns, 1)
			key := strings.concatenate({lower(table), ".", lower(name)})
			if key in seen do continue
			seen[key] = true
			if message, help := postgres_only_type(table, name, declared); message != "" {
				append(&out, Error{column_in(script, table, name), message, help})
				continue
			}
			collated := collations[lower(name)] == "decimal"
			if !collated && !names_decimal(declared) do continue
			numbers := ""
			if p, sc := type_numbers(declared); p > 0 do numbers = fmt.aprintf("(%d, %d)", p, sc)
			wanted := fmt.aprintf("%s text%s collate decimal", name, numbers)
			message, help: string
			switch {
			case !keeps_text(declared) && collated:
				message = fmt.aprintf("`%s.%s` is `%s`, which SQLite keeps as a number, so `collate decimal` does nothing: `12.50` would be 12.5, and digits past the 15th would be lost", table, name, declared == "" ? "untyped" : declared)
				help = fmt.aprintf("Declare it `%s`, which keeps every digit and compares by value.", wanted)
			case !keeps_text(declared):
				continue // a query that reads or writes it is told, as `kept_as_float` says
			case !collated:
				message = fmt.aprintf("`%s.%s` is `%s`, with no `collate decimal`, so SQLite would order and compare its text a character at a time, and `10.00` would come before `9.00`", table, name, declared)
				help = fmt.aprintf("Declare it `%s`.", wanted)
			case:
				continue
			}
			append(&out, Error{column_in(script, table, name), message, help})
		}
	}
	return out[:]
}

// Where a column is written in the migration that made it, or -1.
@(private = "file")
column_in :: proc(script, table, name: string) -> int {
	at := word_in(script, table)
	if at < 0 do return -1
	found := word_in(script[at:], name)
	return found >= 0 ? at + found : -1
}

// PostgreSQL's words for a column's type that SQLite takes and reads as something else, by the rules of its declared types: `serial` makes no
// key and can be NULL, `interval` is an integer for the `int` in it, and `text[]` is text.
@(private = "file")
postgres_only_type :: proc(table, name, declared: string) -> (message, help: string) {
	word := strings.to_lower(strings.trim_space(declared), context.temp_allocator)
	switch {
	case word == "serial" || word == "bigserial" || word == "smallserial" || word == "serial2" || word == "serial4" || word == "serial8":
		return fmt.aprintf("`%s.%s` is `%s`, which SQLite doesn't have, so nothing fills it in and it can be NULL", table, name, word), fmt.aprintf("Write `%s integer primary key`, which SQLite fills in when a row leaves it out.", name)
	case strings.has_suffix(word, "[]"):
		return fmt.aprintf("`%s.%s` is `%s`, and SQLite has no arrays", table, name, word), fmt.aprintf("Give the items a table of their own, or keep them as JSON in a `text` column bound to a record, as `column %s.%s: Tags` for `type Tags = {{ items: List<string> }}`.", table, name)
	case word == "interval":
		return fmt.aprintf("`%s.%s` is `interval`, which SQLite doesn't have, and the `int` in it makes it an integer column", table, name), "Keep a `Duration` as a whole number of a unit, as `timeout_ms integer`, and make it with `Duration.millis(...)`."
	}
	return "", ""
}
// What `cast(x as ...)` means, since the parser reads type names as PostgreSQL's.
sqlite_cast_type :: proc(name: string) -> string {
	switch name {
	case "int2", "int4", "int8", "integer": return "int8"
	case "float4", "float8", "numeric": return "float8"
	case "bool", "bytea": return name
	case "blob": return "bytea"
	}
	return "text"
}

@(private = "file")
Rows :: struct {
	stmt: rawptr,
}

@(private = "file")
query_rows :: proc(s: ^Sqlite, text: string) -> Rows {
	stmt: rawptr
	if sqlite3_prepare_v2(s.db, strings.clone_to_cstring(text, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK {
		fmt.panicf("reading SQLite's schema failed: %s\n%s", sqlite3_errmsg(s.db), text)
	}
	return Rows{stmt}
}

// Each row a query gives, as text, or false if it can't be prepared, as a table that isn't there.
sqlite_texts :: proc(s: ^Sqlite, text: string) -> (out: [][]string, ok: bool) {
	stmt: rawptr
	if sqlite3_prepare_v2(s.db, strings.clone_to_cstring(text, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil, false
	r := Rows{stmt}
	rows := make([dynamic][]string)
	columns := int(sqlite3_column_count(stmt))
	for next_row(r) {
		row := make([]string, columns)
		for &each, i in row do each = cell(r, i)
		append(&rows, row)
	}
	return rows[:], true
}

@(private = "file")
next_row :: proc(r: Rows) -> bool {
	if sqlite3_step(r.stmt) == SQLITE_ROW do return true
	sqlite3_finalize(r.stmt)
	return false
}

@(private = "file")
cell :: proc(r: Rows, column: int) -> string {
	return strings.clone_from_cstring(sqlite3_column_text(r.stmt, c.int(column)))
}

@(private = "file")
cell_int :: proc(r: Rows, column: int) -> int {
	return int(sqlite3_column_int(r.stmt, c.int(column)))
}

@(private = "file")
cell_is_null :: proc(r: Rows, column: int) -> bool {
	return sqlite3_column_type(r.stmt, c.int(column)) == 5
}

@(private = "file")
sql_quoted :: proc(text: string) -> string {
	escaped, _ := strings.replace_all(text, "'", "''", context.temp_allocator)
	return fmt.tprintf("'%s'", escaped)
}

// What a partial or expression index reads, from its text. If that can't be read, no columns means any write could break it.
@(private = "file")
index_columns :: proc(s: ^Sqlite, index: string) -> []string {
	definition := ""
	rows := query_rows(s, fmt.tprintf("select sql from sqlite_schema where type = 'index' and name = %s", sql_quoted(index)))
	for next_row(rows) do definition = cell(rows, 0)
	readable, _ := for_parser(definition)
	stmts, err := parse(readable)
	if err != nil || len(stmts) != 1 do return nil
	kind, body := node(stmts[0])
	if kind != "IndexStmt" do return nil
	return columns_in_index(body)
}

// There's no metadata for a CHECK, so this looks for one in the table's text. A false hit only adds an error to handle.
@(private = "file")
has_check :: proc(definition: string) -> bool {
	i := 0
	for i < len(definition) {
		c := definition[i]
		switch {
		case c == '\'' || c == '"' || c == '`':
			i += 1
			for i < len(definition) && definition[i] != c do i += 1
			i += 1
		case c == '[':
			for i < len(definition) && definition[i] != ']' do i += 1
			i += 1
		case strings.has_prefix(definition[i:], "--"):
			for i < len(definition) && definition[i] != '\n' do i += 1
		case strings.has_prefix(definition[i:], "/*"):
			end := strings.index(definition[i:], "*/")
			i = end < 0 ? len(definition) : i + end + 2
		case is_word(c):
			end := i
			for end < len(definition) && is_word(definition[end]) do end += 1
			if strings.equal_fold(definition[i:end], "check") do return true
			i = end
		case:
			i += 1
		}
	}
	return false
}

// SQLite's names ignore case and PostgreSQL's parser lowers them, so everything the analyzer sees is lower case. `sqlite_column_names`
// says what a column is really called, once the analyzer's done.
@(private = "file")
lower :: proc(name: string) -> string {
	return strings.to_lower(name)
}

sqlite_column_names :: proc(s: ^Sqlite, text: string) -> []string {
	stmt: rawptr
	if sqlite3_prepare_v2(s.db, strings.clone_to_cstring(text, context.temp_allocator), -1, &stmt, nil) != SQLITE_OK do return nil
	defer sqlite3_finalize(stmt)
	names := make([]string, int(sqlite3_column_count(stmt)))
	for &name, i in names do name = strings.clone_from_cstring(sqlite3_column_name(stmt, c.int(i)))
	return names
}

// Fills the catalog with the tables and views the migrations made.
sqlite_fill_catalog :: proc(s: ^Sqlite, cat: ^Catalog) {
	forget_derived(cat)
	defer forget_derived(cat)
	if d := cat.declarations; d != nil {
		// Read each relation separately. A view can refer to a missing table,
		// which would stop a joined pragma query at that view.
		rows := query_rows(s, `select name, type from pragma_table_list
			where schema = 'main' and type <> 'shadow' and name not glob 'sqlite_*'`)
		for next_row(rows) {
			name, view := cell(rows, 0), cell(rows, 1) == "view"
			lookup := lower(name)
			d.sqlite_tables[lookup] = name
			columns := query_rows(s, fmt.tprintf("select name, type from pragma_table_xinfo(%s)", sql_quoted(name)))
			for next_row(columns) {
				column := cell(columns, 0)
				d.sqlite_columns[{lookup, lower(column)}] = {column, view ? "" : cell(columns, 1)}
			}
		}
	}
	views := make([dynamic]string, context.temp_allocator)
	definitions := make(map[string]string, context.temp_allocator)
	schema_rows := query_rows(s, "select type, name, sql from sqlite_schema where type in ('table', 'view') and sql is not null order by rowid")
	for next_row(schema_rows) {
		if cell(schema_rows, 0) == "view" {
			append(&views, cell(schema_rows, 2))
		} else {
			definitions[cell(schema_rows, 1)] = cell(schema_rows, 2)
		}
	}

	tables := query_rows(s, "select name, wr, strict from pragma_table_list where schema = 'main' and type in ('table', 'virtual', 'shadow')")
	names := make([dynamic]string, context.temp_allocator)
	without_rowid := make(map[string]bool, context.temp_allocator)
	strict := make(map[string]bool, context.temp_allocator)
	for next_row(tables) {
		name := cell(tables, 0)
		append(&names, name)
		without_rowid[name] = cell_int(tables, 1) != 0
		strict[name] = cell_int(tables, 2) != 0
	}

	for name in names {
		r := new(Relation)
		r.schema, r.name, r.kind = "public", lower(name), 'r'
		cat.relations[rel_key("public", r.name)] = r
		quoted := sql_quoted(name)

		pk_count := 0
		pk_rows := query_rows(s, fmt.tprintf("select count(*) from pragma_table_info(%s) where pk > 0", quoted))
		for next_row(pk_rows) do pk_count = cell_int(pk_rows, 0)

		columns := query_rows(s, fmt.tprintf("select name, type, \"notnull\", dflt_value, pk, hidden from pragma_table_xinfo(%s) order by cid", quoted))
		rowid_name := ""
		collations := column_collations(definitions[name] or_else "")
		for next_row(columns) {
			hidden := cell_int(columns, 5)
			column := Column{name = lower(cell(columns, 0)), hidden = hidden == 1}
			declared := cell(columns, 1)
			column.type = storage_of(declared)
			if keeps_text(declared) && collations[column.name] == "decimal" {
				column.type = "numeric"
				column.precision, column.scale = type_numbers(declared)
			} else if names_decimal(declared) && !keeps_text(declared) {
				column.kept_as_float = declared
			}
			pk := cell_int(columns, 4)
			// `integer primary key` is the rowid: never NULL, and picked for you if left out. Any other primary key of an ordinary table
			// can be NULL, because of a bug SQLite keeps for compatibility. WITHOUT ROWID and STRICT tables don't have that.
			is_rowid := pk > 0 && pk_count == 1 && !without_rowid[name] && strings.equal_fold(declared, "integer")
			column.not_null = cell_int(columns, 2) != 0 || is_rowid || (pk > 0 && (without_rowid[name] || strict[name]))
			column.generated = hidden == 2 || hidden == 3
			if cat.declarations != nil && hidden == 2 do column.generation = 'v'
			if !cell_is_null(columns, 3) do column.written_default = cell(columns, 3)
			// `default null` is what no default is.
			column.has_default = column.written_default != "" && !strings.equal_fold(strings.trim(column.written_default, "() \t\n"), "null") || is_rowid || column.generated
			if is_rowid do rowid_name = column.name
			append(&r.columns, column)
		}

		indexes := query_rows(s, fmt.tprintf("select name, partial, origin from pragma_index_list(%s) where \"unique\" = 1", quoted))
		primary_index := ""
		index_names := make([dynamic]string, context.temp_allocator)
		partial_names := make([dynamic]string, context.temp_allocator)
		for next_row(indexes) {
			if cell(indexes, 2) == "pk" do primary_index = cell(indexes, 0)
			if cell_int(indexes, 1) != 0 do append(&partial_names, cell(indexes, 0))
			else do append(&index_names, cell(indexes, 0))
		}
		// Only a rowid alias has no primary index of its own.
		if rowid_name != "" && primary_index == "" {
			append(&r.unique_keys, Key{name = fmt.aprintf("%s_pkey", name), columns = slice.clone([]string{rowid_name}), primary = true})
		}
		// What an index is on, leaving out its `where`. An expression has no name, and it's the only thing without one.
		key_columns_of :: proc(s: ^Sqlite, index: string) -> (columns: []string, on_expression: bool) {
			parts := query_rows(s, fmt.tprintf("select name from pragma_index_info(%s) order by seqno", sql_quoted(index)))
			found := make([dynamic]string)
			for next_row(parts) {
				if cell_is_null(parts, 0) do on_expression = true
				else do append(&found, lower(cell(parts, 0)))
			}
			return found[:], on_expression
		}
		for index in partial_names {
			append(&r.other_unique, Key{name = index, columns = index_columns(s, index)})
			if key_columns, on_expression := key_columns_of(s, index); !on_expression do append(&r.partial_keys, Key{name = index, columns = key_columns})
		}
		for index in index_names {
			key_columns, on_expression := key_columns_of(s, index)
			if on_expression do append(&r.other_unique, Key{name = index, columns = index_columns(s, index)})
			else do append(&r.unique_keys, Key{name = index, columns = key_columns, primary = index == primary_index})
		}
		// And the first column of each index on every row that isn't unique, which a query by it alone can use.
		plain := query_rows(s, fmt.tprintf("select (select name from pragma_index_info(l.name) where seqno = 0) from pragma_index_list(%s) as l where l.\"unique\" = 0 and l.partial = 0", quoted))
		for next_row(plain) do if !cell_is_null(plain, 0) do append(&r.indexed, lower(cell(plain, 0)))

		if definition, ok := definitions[name]; ok && has_check(definition) {
			append(&r.checks, Check{name = "", columns = nil})
		}
	}

	// Foreign keys last, because one can name a table's primary key by leaving the columns out.
	for name in names {
		r := cat.relations[rel_key("public", lower(name))]
		keys := query_rows(s, fmt.tprintf("select id, \"table\", \"from\", \"to\", on_delete, on_update from pragma_foreign_key_list(%s) order by id, seq", sql_quoted(name)))
		last_id := -1
		columns: [dynamic]string
		targets: [dynamic]string
		target, on_delete, on_update: string
		finish :: proc(r: ^Relation, cat: ^Catalog, target, on_delete, on_update: string, columns, targets: []string) {
			target_columns := targets
			key := rel_key("public", lower(target))
			if len(target_columns) == 0 {
				if referenced := cat.relations[key]; referenced != nil {
					for k in referenced.unique_keys do if k.primary do target_columns = k.columns
				}
			}
			action :: proc(words: string) -> u8 {
				switch words {
				case "RESTRICT": return 'r'
				case "CASCADE": return 'c'
				case "SET NULL": return 'n'
				case "SET DEFAULT": return 'd'
				}
				return 'a'
			}
			append(&r.foreign_keys, Foreign_Key{name = "", columns = columns, target = key, targets = target_columns, on_delete = action(on_delete), on_update = action(on_update)})
		}
		for next_row(keys) {
			id := cell_int(keys, 0)
			if id != last_id {
				if last_id >= 0 do finish(r, cat, target, on_delete, on_update, columns[:], targets[:])
				columns, targets = make([dynamic]string), make([dynamic]string)
				target, on_delete, on_update = cell(keys, 1), cell(keys, 4), cell(keys, 5)
				last_id = id
			}
			append(&columns, lower(cell(keys, 2)))
			if !cell_is_null(keys, 3) do append(&targets, lower(cell(keys, 3)))
		}
		if last_id >= 0 do finish(r, cat, target, on_delete, on_update, columns[:], targets[:])
	}

	// A view's columns come from its query. One the parser can't read still has names, but nothing is known about them.
	for definition in views {
		text, _ := for_parser(definition)
		before := len(cat.relations)
		errors := apply_schema(cat, text)
		if len(errors) > 0 || len(cat.relations) == before {
			name := lower(view_name(definition))
			if name == "" do continue
			r := new(Relation)
			r.schema, r.name, r.kind = "public", name, 'v'
			columns := query_rows(s, fmt.tprintf("select name, type from pragma_table_xinfo(%s) order by cid", sql_quoted(name)))
			for next_row(columns) do append(&r.columns, Column{name = lower(cell(columns, 0)), type = storage_of(cell(columns, 1))})
			cat.relations[rel_key("public", name)] = r
		}
	}

	// A `before` trigger, SQLite's when it says neither `after` nor `instead of`, found in its text, which can only find one too many. One
	// with `raise(ignore)` can skip the row. One for an update that writes rows can delete the row being updated, which the update then
	// skips, or change it, and SQLite reads it again for `returning`, but for the columns the `set` assigns. One that writes can't skip an
	// insert or change what it writes. A temporary one is in `sqlite_temp_schema`.
	Read :: struct {
		name, table, text, raw: string,
	}
	triggers := make([dynamic]Read, context.temp_allocator)
	rows := query_rows(s, "select name, tbl_name, sql from sqlite_schema where type = 'trigger' and sql is not null union all select name, tbl_name, sql from sqlite_temp_schema where type = 'trigger' and sql is not null")
	for next_row(rows) do append(&triggers, Read{cell(rows, 0), lower(cell(rows, 1)), lower(cell(rows, 2)), strings.clone(cell(rows, 2))})
	for trigger in triggers {
		r := cat.relations[rel_key("public", trigger.table)]
		if r == nil do continue
		text := trigger.text
		body := text[max(strings.index(text, "begin"), 0):]
		// An `insert` changes no row there was, but it can fire a trigger of the table it writes that does, the row being updated among
		// them, so with any other trigger it's a write too.
		writes := strings.contains(body, "update") || strings.contains(body, "delete") || strings.contains(body, "replace") || len(triggers) > 1 && strings.contains(body, "insert")
		events := before_trigger_events(text)
		if !strings.contains(text, "ignore") do events &= writes ? BEFORE_UPDATE : 0
		if events != 0 {
			append(&r.before_triggers, Before_Trigger{name = trigger.name, events = events, writes = writes})
			cat.before_triggers = true
		}
	}
	// And what each does, as runs.odin follows it: its header, and its statements read as PostgreSQL's would be.
	for trigger in triggers {
		r := cat.relations[rel_key("public", trigger.table)]
		if r == nil do continue
		append(&r.triggers, sqlite_trigger(cat, trigger.name, trigger.raw))
		cat.runs_code = true
	}
	// A table whose own constraint says `on conflict replace` deletes a row in the way of what's written, which runs its delete triggers.
	for name, definition in definitions {
		r := cat.relations[rel_key("public", lower(name))]
		if !cat.runs_code || r == nil do continue
		tokens := sqlite_tokens(definition)
		if len(tokens) > 1 do for token, i in tokens[1:] do r.replaces ||= token.word && strings.equal_fold(token.text, "replace") && tokens[i].word && strings.equal_fold(tokens[i].text, "conflict")
	}
}

// A SQLite trigger, from `create [temp] trigger [if not exists] name [before | after | instead of] event [of columns] on table [for each row]
// [when ...] begin statements; end`: when it runs, and what its statements do. One whose text can't be read can do anything.
@(private = "file")
sqlite_trigger :: proc(cat: ^Catalog, name, text: string) -> Trigger {
	t := Trigger{name = name, row = true, timing = .Before}
	tokens := sqlite_tokens(text)
	is :: proc(tokens: []Sqlite_Token, i: int, word: string) -> bool {
		return i < len(tokens) && tokens[i].word && strings.equal_fold(tokens[i].text, word)
	}
	unread :: proc(t: ^Trigger) -> Trigger {
		t.unread = fmt.aprintf("trigger `%s`'s text can't be read", t.name)
		return t^
	}
	i := 0
	for i < len(tokens) && !is(tokens, i, "trigger") do i += 1
	i += 1
	if is(tokens, i, "if") && is(tokens, i + 1, "not") && is(tokens, i + 2, "exists") do i += 3
	i += 1
	if i < len(tokens) && tokens[i].text == "." do i += 2
	switch {
	case is(tokens, i, "before"): i += 1
	case is(tokens, i, "after"):
		t.timing = .After
		i += 1
	case is(tokens, i, "instead") && is(tokens, i + 1, "of"):
		t.timing = .Instead
		i += 2
	}
	switch {
	case is(tokens, i, "insert"): t.events = TRIGGER_INSERT
	case is(tokens, i, "delete"): t.events = TRIGGER_DELETE
	case is(tokens, i, "update"): t.events = TRIGGER_UPDATE
	case: return unread(&t)
	}
	i += 1
	if t.events == TRIGGER_UPDATE && is(tokens, i, "of") {
		columns := make([dynamic]string)
		for i += 1; i < len(tokens) && !is(tokens, i, "on"); i += 1 {
			if tokens[i].word do append(&columns, lower(sqlite_unquoted(tokens[i].text)))
		}
		t.update_of = columns[:]
	}
	begin := i
	for begin < len(tokens) && !is(tokens, begin, "begin") do begin += 1
	end := len(tokens) - 1
	for end > begin && !is(tokens, end, "end") do end -= 1
	if begin >= len(tokens) || end <= begin do return unread(&t)
	// Read in an arena of its own, and what's kept copied out, as a function's is (see `function_effects`).
	scratch, allocator := scratch_begin()
	defer scratch_end(scratch)
	t.effects = keep_effects(sqlite_trigger_effects(cat, name, text, tokens, begin, end, t.timing == .Before, allocator))
	return t
}

// What a SQLite trigger's statements, between its `begin` and its `end`, do, read with everything it allocates in `scratch`.
@(private = "file")
sqlite_trigger_effects :: proc(cat: ^Catalog, name, text: string, tokens: []Sqlite_Token, begin, end: int, before: bool, scratch: mem.Allocator) -> ^Effects {
	context.allocator, context.temp_allocator = scratch, scratch
	e := new(Effects)
	from := tokens[begin + 1].at
	for k := begin + 1; k <= end; k += 1 {
		if k < end && tokens[k].text != ";" do continue
		statement := strings.trim_space(text[from:tokens[k].at])
		if k < end do from = tokens[k + 1].at
		if statement == "" do continue
		readable, mode := for_parser(statement)
		stmts, err := parse(readable)
		if err != nil || len(stmts) != 1 {
			e.unknown = fmt.aprintf("trigger `%s` has a statement the compiler can't read", name)
			break
		}
		first := len(e.writes)
		sql_effects(cat, e, stmts[0], {}, false)
		sqlite_raises(e, stmts[0], before, 0)
		if mode == .Replace do for &w in e.writes[first:] do w.replace = true
	}
	return e
}

// The events a trigger is for, from `create trigger [if not exists] [schema.]name [before | after | instead of] event ... on`, or 0 if it's an
// `after` or `instead of` one. Quoted names and strings are a word each, so a `when ... 'after'` isn't read as the timing, and comments
// are nothing; what can't be read counts as `before` all three.
@(private = "file")
before_trigger_events :: proc(text: string) -> u8 {
	ALL :: BEFORE_INSERT | BEFORE_UPDATE | BEFORE_DELETE
	words := make([dynamic]string, context.temp_allocator)
	for i := 0; i < len(text); {
		ch := text[i]
		switch {
		case ch == '-' && i + 1 < len(text) && text[i + 1] == '-':
			end := strings.index_byte(text[i:], '\n')
			if end < 0 do return ALL
			i += end + 1
		case ch == '/' && i + 1 < len(text) && text[i + 1] == '*':
			end := strings.index(text[i + 2:], "*/")
			if end < 0 do return ALL
			i += end + 4
		case ch == '\'' || ch == '"' || ch == '`' || ch == '[':
			close := ch == '[' ? u8(']') : ch
			end := strings.index_byte(text[i + 1:], close)
			if end < 0 do return ALL
			append(&words, "\"")
			i += end + 2
		case word_byte(ch):
			start := i
			for i < len(text) && word_byte(text[i]) do i += 1
			append(&words, text[start:i])
		case ch == '.':
			append(&words, ".")
			i += 1
		case:
			i += 1
		}
	}
	at := 0
	for at < len(words) && words[at] != "trigger" do at += 1
	at += 1
	if at + 2 < len(words) && words[at] == "if" && words[at + 1] == "not" && words[at + 2] == "exists" do at += 3
	at += 1 // the name
	if at + 1 < len(words) && words[at] == "." do at += 2
	if at >= len(words) do return ALL
	switch words[at] {
	case "after", "instead": return 0
	case "before": at += 1
	}
	if at >= len(words) do return ALL
	switch words[at] {
	case "insert": return BEFORE_INSERT
	case "update": return BEFORE_UPDATE
	case "delete": return BEFORE_DELETE
	}
	return ALL
}

// A byte of a name SQLite takes unquoted, `$` among them.
@(private = "file")
word_byte :: proc(ch: u8) -> bool {
	return ch >= 'a' && ch <= 'z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '$' || ch >= 0x80
}

// The name in `create view name ...`.
@(private = "file")
view_name :: proc(definition: string) -> string {
	words := strings.fields(definition, context.temp_allocator)
	for word, i in words {
		if strings.equal_fold(word, "view") && i + 1 < len(words) {
			name := words[i + 1]
			if paren := strings.index_byte(name, '('); paren > 0 do name = name[:paren]
			return strings.trim(name, "\"`[]")
		}
	}
	return ""
}

@(private = "file")
sqlite_function_alias :: proc(word: string) -> string {
	switch word {
	case "time": return "tim_"
	case "char": return "cha_"
	case "json": return "jso_"
	case "json_array": return "json_arra_"
	case "json_object": return "json_objec_"
	case "decimal": return "decima_"
	}
	return word
}

// The real name, for a column called after one of these.
sqlite_function_name :: proc(name: string) -> string {
	switch name {
	case "tim_": return "time"
	case "cha_": return "char"
	case "jso_": return "json"
	case "json_arra_": return "json_array"
	case "json_objec_": return "json_object"
	case "decima_": return "decimal"
	case "btrim": return "trim"
	}
	return name
}

Conflict_Mode :: enum {
	None,
	Ignore, // `insert or ignore`
	Replace, // `insert or replace`, `replace into`
}

// SQLite's spellings that PostgreSQL's grammar doesn't have, in terms it does. Only the analyzer reads this, and offsets stay put
// until the end of a statement, so errors point at the right place. SQLite has already accepted the original.
for_parser :: proc(text: string) -> (string, Conflict_Mode) {
	out := make([]u8, len(text))
	copy(out, text)
	mode := Conflict_Mode.None
	returning_at := -1
	words_seen := 0
	previous_word := ""
	i := 0
	for i < len(out) {
		c := out[i]
		switch {
		case c == '\'':
			i += 1
			for i < len(out) && out[i] != c do i += 1
			i += 1
		case c == '"' || c == '`' || c == '[':
			// An identifier, however it's quoted.
			close: u8 = c == '[' ? ']' : c
			out[i] = '"'
			i += 1
			for i < len(out) && out[i] != close {
				if out[i] >= 'A' && out[i] <= 'Z' do out[i] += 32
				i += 1
			}
			if i < len(out) do out[i] = '"'
			i += 1
		case c == '=' && i + 1 < len(out) && out[i + 1] == '=':
			out[i + 1] = ' '
			i += 2
		case c == '-' && i + 1 < len(out) && out[i + 1] == '-':
			for i < len(out) && out[i] != '\n' do i += 1
		case c == '/' && i + 1 < len(out) && out[i + 1] == '*':
			end := strings.index(string(out[i:]), "*/")
			i = end < 0 ? len(out) : i + end + 2
		case is_word(c):
			end := i
			for end < len(out) && is_word(out[end]) do end += 1
			word := strings.to_lower(string(out[i:end]), context.temp_allocator)
			defer previous_word = word
			words_seen += 1
			if words_seen == 1 {
				if word == "replace" {
					mode = .Replace
					copy(out[i:], "insert ")
				}
			}
			switch word {
			case "glob":
				copy(out[i:], "like")
			case "match":
				copy(out[i:], "ilike") // FTS5, as an operator from anything to text. See sqlite_catalog.txt.
			case "time", "char", "json", "json_array", "json_object", "decimal":
				// Ordinary functions here, and special syntax to PostgreSQL's grammar. They're in sqlite_catalog.txt under these names.
				if alias := sqlite_function_alias(word); end < len(out) && out[end] == '(' && previous_word != "as" do copy(out[i:], alias)
			case "returning":
				if returning_at < 0 do returning_at = i
			case "or":
				// `insert or ignore into`, `update or replace ...`.
				if words_seen == 2 {
					next_start := end
					for next_start < len(out) && (out[next_start] == ' ' || out[next_start] == '\t' || out[next_start] == '\n') do next_start += 1
					next_end := next_start
					for next_end < len(out) && is_word(out[next_end]) do next_end += 1
					action := strings.to_lower(string(out[next_start:next_end]), context.temp_allocator)
					switch action {
					case "ignore", "replace", "abort", "fail", "rollback":
						if action == "ignore" do mode = .Ignore
						if action == "replace" do mode = .Replace
						for at in i ..< next_end do out[at] = ' '
						end = next_end
					}
				}
			}
			i = end
		case:
			i += 1
		}
	}
	result := string(out)
	// A conflict is handled either way, so the analyzer reads it as `on conflict do nothing`, which it knows about.
	if mode != .None && is_insert(result) {
		at := returning_at >= 0 ? returning_at : len(strings.trim_right(result, " \t\r\n;"))
		result = strings.concatenate({result[:at], " on conflict do nothing ", result[at:]})
	}
	return result, mode
}

@(private = "file")
is_insert :: proc(text: string) -> bool {
	trimmed := strings.trim_left_space(text)
	return len(trimmed) >= 6 && strings.equal_fold(trimmed[:6], "insert")
}

// A constraint as a SQLite table's `create` statement writes it, for what the `pragma`s don't say: a check's name, and where each is.
Sqlite_Declared :: struct {
	kind:    Constraint_Kind,
	name:    string, // the name in force where it's written, as SQLite reads it, or ""
	columns: []string, // a key's or a foreign key's columns as written, or the column it's written on
	text:    string, // a check's expression as written, without the space around it
	at:      int, // where it starts in the statement
	resolved: bool, // a key with `on conflict ignore` or `replace`, whose conflicts are settled and never a violation
	ignored:  bool, // `on conflict ignore`: a row that breaks it is left out
}

@(private = "file")
Sqlite_Token :: struct {
	text: string,
	at:   int,
	word: bool, // a name or a keyword, quoted or not
}

// SQLite's own reading of a name: quotes taken off, a doubled quote made one.
sqlite_unquoted :: proc(name: string) -> string {
	if len(name) < 2 do return name
	switch name[0] {
	case '"', '`', '\'':
		quote := name[:1]
		inner, _ := strings.replace_all(name[1:len(name) - 1], strings.concatenate({quote, quote}, context.temp_allocator), quote)
		return inner
	case '[':
		return name[1:len(name) - 1]
	}
	return name
}

// A name in double quotes, as SQL writes one that could be anything.
@(private = "file")
sqlite_quoted_name :: proc(name: string) -> string {
	inner, _ := strings.replace_all(name, `"`, `""`, context.temp_allocator)
	return fmt.tprintf(`"%s"`, inner)
}

// A generated column's expression in its `create table`, brackets and all, as `(lower(email))`: what follows `as` in the column's
// definition. "" if it isn't found there.
@(private = "file")
generated_expression :: proc(statement, column: string) -> string {
	tokens := sqlite_tokens(statement)
	depth := 0
	starts := true // the next token starts a definition: after the table's `(`, and after a comma between definitions
	mine := false
	for t, i in tokens {
		switch t.text {
		case "(":
			depth += 1
			if depth == 1 {
				starts = true
				continue
			}
		case ")":
			depth -= 1
			if depth == 0 do return ""
		case ",":
			if depth == 1 {
				starts, mine = true, false
				continue
			}
		}
		if depth < 1 do continue
		if starts {
			starts = false
			mine = t.word && ascii_equal_fold(sqlite_unquoted(t.text), column)
			continue
		}
		if !mine || depth != 1 || !t.word || !strings.equal_fold(t.text, "as") || i + 1 >= len(tokens) || tokens[i + 1].text != "(" do continue
		inner := 0
		for j in i + 1 ..< len(tokens) {
			if tokens[j].text == "(" do inner += 1
			if tokens[j].text == ")" do inner -= 1
			if inner == 0 do return statement[tokens[i + 1].at:tokens[j].at + 1]
		}
		return ""
	}
	return ""
}

@(private = "file")
sqlite_tokens :: proc(text: string) -> []Sqlite_Token {
	out := make([dynamic]Sqlite_Token, context.temp_allocator)
	i := 0
	for i < len(text) {
		c := text[i]
		switch {
		case c == ' ' || c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v':
			i += 1
		case strings.has_prefix(text[i:], "--"):
			for i < len(text) && text[i] != '\n' do i += 1
		case strings.has_prefix(text[i:], "/*"):
			end := strings.index(text[i + 2:], "*/")
			i = end < 0 ? len(text) : i + end + 4
		case c == '\'' || c == '"' || c == '`':
			from := i
			i += 1
			for i < len(text) {
				if text[i] == c {
					if i + 1 < len(text) && text[i + 1] == c {
						i += 2
						continue
					}
					break
				}
				i += 1
			}
			i = min(i + 1, len(text))
			append(&out, Sqlite_Token{text[from:i], from, c != '\''})
		case c == '[':
			from := i
			for i < len(text) && text[i] != ']' do i += 1
			i = min(i + 1, len(text))
			append(&out, Sqlite_Token{text[from:i], from, true})
		case is_word(c) || c == '$' || c >= 0x80:
			from := i
			for i < len(text) && (is_word(text[i]) || text[i] == '$' || text[i] >= 0x80) do i += 1
			append(&out, Sqlite_Token{text[from:i], from, true})
		case:
			append(&out, Sqlite_Token{text[i:i + 1], i, false})
			i += 1
		}
	}
	return out[:]
}

/*
The constraints a `create table` statement writes, in the order it writes them, each with the name SQLite's parser has in force there.
SQLite keeps one name, set by `constraint`, and gives it to each check that comes after until it's cleared: at the start of each column, and
at a comma between two of the table's constraints, but not at the comma between the last column and the first of them. So in `b int
constraint n check (b > 0) check (b < 10)` both checks are `n`, and in `b int constraint n unique, check (a < 10)` so is the check. A key
has a name only from a `constraint` in its own column or its own part of the list: SQLite keeps none for a key, so the one after `b int
constraint n check (b > 0), unique (c)` isn't `n`.
*/
sqlite_declared :: proc(statement: string) -> []Sqlite_Declared {
	out := make([dynamic]Sqlite_Declared)
	tokens := sqlite_tokens(statement)
	is :: proc(t: Sqlite_Token, word: string) -> bool {return t.word && t.text[0] != '"' && t.text[0] != '`' && t.text[0] != '[' && strings.equal_fold(t.text, word)}
	// The matching `)` of the `(` at `open`.
	closing :: proc(tokens: []Sqlite_Token, open: int) -> int {
		depth := 0
		for i in open ..< len(tokens) {
			if tokens[i].text == "(" do depth += 1
			if tokens[i].text == ")" {
				depth -= 1
				if depth == 0 do return i
			}
		}
		return len(tokens) - 1
	}
	// The first name of each item in brackets, as `(a collate nocase, b desc)` has `a` and `b`.
	listed :: proc(tokens: []Sqlite_Token, open, close: int) -> []string {
		names := make([dynamic]string)
		first := true
		depth := 0
		for i in open + 1 ..< close {
			t := tokens[i]
			if t.text == "(" do depth += 1
			if t.text == ")" do depth -= 1
			if depth == 0 && t.text == "," {
				first = true
				continue
			}
			if first && t.word {
				append(&names, sqlite_unquoted(t.text))
				first = false
			}
		}
		return names[:]
	}
	open := -1
	for t, i in tokens do if t.text == "(" {
		open = i
		break
	}
	if open < 0 do return nil
	end := closing(tokens, open)
	name := ""
	named_here := false // whether `name` was set in this item: a key takes no other, as SQLite keeps no key's name and nothing says one
	in_table := false // past the columns, among the table's own constraints
	for i := open + 1; i < end; {
		// One column, or the table's constraints up to a comma outside brackets.
		item_end := i
		for depth := 0; item_end < end; item_end += 1 {
			if tokens[item_end].text == "(" do depth += 1
			if tokens[item_end].text == ")" do depth -= 1
			if depth == 0 && tokens[item_end].text == "," do break
		}
		first := tokens[i]
		starts_table := is(first, "constraint") || is(first, "primary") || is(first, "unique") || is(first, "check") || is(first, "foreign")
		column := ""
		j := i
		named_here = false
		if in_table || starts_table {
			// A comma between two of the table's constraints clears the name; the one before the first of them doesn't.
			if in_table do name = ""
			in_table = true
		} else {
			column = sqlite_unquoted(first.text)
			name = ""
			j = i + 1
		}
		for j < item_end {
			t := tokens[j]
			switch {
			case is(t, "constraint") && j + 1 < item_end:
				name = sqlite_unquoted(tokens[j + 1].text)
				named_here = true
				j += 2
			case is(t, "primary") || is(t, "unique"):
				d := Sqlite_Declared{kind = is(t, "primary") ? .Primary_Key : .Unique, name = named_here ? name : "", at = t.at}
				k := j + (is(t, "primary") ? 2 : 1)
				if column == "" && k < item_end && tokens[k].text == "(" {
					close := closing(tokens, k)
					d.columns = listed(tokens, k, close)
					k = close + 1
				} else {
					d.columns = slice.clone([]string{column})
				}
				// `asc`, `desc`, `autoincrement` and `on conflict ...`, in any order SQLite takes them.
				for k < item_end && (is(tokens[k], "asc") || is(tokens[k], "desc") || is(tokens[k], "autoincrement") || is(tokens[k], "on") && k + 2 < item_end && is(tokens[k + 1], "conflict")) {
					if is(tokens[k], "on") {
						d.resolved = is(tokens[k + 2], "ignore") || is(tokens[k + 2], "replace")
						d.ignored = is(tokens[k + 2], "ignore")
						k += 3
					} else do k += 1
				}
				append(&out, d)
				j = k
			case is(t, "check") && j + 1 < item_end && tokens[j + 1].text == "(":
				close := closing(tokens, j + 1)
				from, to := tokens[j + 1].at + 1, tokens[close].at
				d := Sqlite_Declared{kind = .Check, name = name, text = strings.trim(statement[from:to], " \t\n\r\f\v"), at = t.at}
				if column != "" do d.columns = slice.clone([]string{column})
				append(&out, d)
				j = close + 1
			case is(t, "foreign") && column == "":
				k := j + 2
				d := Sqlite_Declared{kind = .Foreign_Key, name = name, at = t.at}
				if k < item_end && tokens[k].text == "(" {
					close := closing(tokens, k)
					d.columns = listed(tokens, k, close)
					k = close + 1
				}
				append(&out, d)
				j = k
			case is(t, "references") && column != "":
				append(&out, Sqlite_Declared{kind = .Foreign_Key, name = name, columns = slice.clone([]string{column}), at = t.at})
				j += 1
			case t.text == "(":
				j = closing(tokens, j) + 1
			case:
				j += 1
			}
		}
		i = item_end + 1
	}
	return out[:]
}

// A name as a program writes it for SQLite: as it is, or in quotes when it has to be.
sqlite_ident :: proc(name: string) -> string {
	plain := len(name) > 0 && !(name[0] >= '0' && name[0] <= '9')
	for ch in transmute([]u8)name {
		if !(ch == '_' || ch >= '0' && ch <= '9' || ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z') do plain = false
	}
	if plain do return name
	escaped, _ := strings.replace_all(name, `"`, `""`)
	return fmt.aprintf(`"%s"`, escaped)
}

// Every constraint a SQLite table has, as a program can name it, with what a violation of each says, from the database the migrations ran
// in: names as that database keeps them, in their case. `raw` is the table's name as SQLite has it.
//
// A key's violation says its table and columns, `Accounts.team, Accounts.handle`, whatever the key is called, and one on an expression
// `index 'name'`; a check's says its name, which is all of it this offers, as SQLite says the text of one without a name as it reads it back,
// which isn't always as it was written; a foreign key's says nothing of which.
sqlite_constraints :: proc(s: ^Sqlite, table: string) -> (raw: string, out: []Named_Constraint, found: bool) {
	statement := ""
	rows := query_rows(s, fmt.tprintf("select name, sql from sqlite_schema where type = 'table' and name = %s collate nocase", sql_quoted(table)))
	for next_row(rows) {
		raw, statement = cell(rows, 0), cell(rows, 1)
		found = true
	}
	if !found do return
	list := make([dynamic]Named_Constraint)
	declared := sqlite_declared(statement)
	quoted := sql_quoted(raw)
	same_columns :: proc(a, b: []string) -> bool {
		if len(a) != len(b) do return false
		for name in a {
			hit := false
			for other in b do hit = hit || strings.equal_fold(name, other)
			if !hit do return false
		}
		return true
	}
	declared_as :: proc(declared: []Sqlite_Declared, kind: Constraint_Kind, columns: []string) -> (Sqlite_Declared, bool) {
		// The one in the same order, if there's one, as `unique (a, b)` beside `unique (b, a)`.
		for d in declared {
			if d.kind != kind || len(d.columns) != len(columns) do continue
			same := true
			for column, i in columns do same = same && ascii_equal_fold(column, d.columns[i])
			if same do return d, true
		}
		for d in declared do if d.kind == kind && same_columns(d.columns, columns) do return d, true
		return {}, false
	}
	// What a key's violation says: its table and columns as SQLite keeps them, or an index on an expression's name.
	key_text :: proc(raw: string, columns: []string, expression: bool, index: string) -> string {
		if expression {
			escaped, _ := strings.replace_all(index, "'", "''")
			return fmt.aprintf("index '%s'", escaped)
		}
		b := strings.builder_make()
		for column, i in columns {
			if i > 0 do strings.write_string(&b, ", ")
			fmt.sbprintf(&b, "%s.%s", raw, column)
		}
		return strings.to_string(b)
	}
	has_pk_index := false
	last_checked := -1
	table_columns := make([dynamic]string, context.temp_allocator)
	exact_columns := make([dynamic]string, context.temp_allocator)
	strict := false
	listed := query_rows(s, fmt.tprintf("select strict from pragma_table_list where schema = 'main' and name = %s", quoted))
	for next_row(listed) do strict = strict || cell_int(listed, 0) != 0
	info := query_rows(s, fmt.tprintf("select name, upper(type) from pragma_table_info(%s) order by cid", quoted))
	for next_row(info) {
		append(&table_columns, cell(info, 0))
		// A column with an affinity, by SQLite's rules for a declared type, stores one of two values that are the same, so the same is the
		// same bytes there: `1` and `1.0` are both `1` in an `integer`, `real` or `numeric` column, and stay two in one with no type or `blob`,
		// or an `any` one in a `strict` table, which keeps each value as it's written.
		type := cell(info, 1)
		none := type == "" || strict && type == "ANY" || strings.contains(type, "BLOB") && !strings.contains(type, "INT") && !strings.contains(type, "CHAR") && !strings.contains(type, "CLOB") && !strings.contains(type, "TEXT")
		if !none do append(&exact_columns, cell(info, 0))
	}
	// Each generated column's expression as the table's `create table` writes it, in its brackets: a key on it is a key on that.
	generated := make(map[string]string, context.temp_allocator)
	made_names := make([dynamic]string, context.temp_allocator)
	made := query_rows(s, fmt.tprintf("select name from pragma_table_xinfo(%s) where hidden in (2, 3)", quoted))
	for next_row(made) {
		generated[strings.to_lower(cell(made, 0), context.temp_allocator)] = generated_expression(statement, cell(made, 0))
		append(&made_names, cell(made, 0))
	}
	// The table's columns an index's expression reads: the names among its words inside the brackets after `on <table>`, but a function's,
	// which a `(` follows, and a collation's. And whether the expression is certainly the same, and not NULL, for two rows the same in
	// them and with none of them NULL: made only of them, literals, `||`, `+`, `-`, `*` and SQLite's functions that keep a NULL out, as
	// `lower`, and reading only columns with an affinity, where the same is the same bytes. `nullif`, `date`, `->` and `/` can each make
	// a NULL, and a column with no type takes `1` and `1.0` as the same, which `a || ''` doesn't.
	index_reads :: proc(index_sql: string, columns, exact_columns: []string) -> (reads: []string, null_free: bool) {
		KEEP_NULL_OUT :: []string{"lower", "upper", "trim", "ltrim", "rtrim", "abs", "length", "hex", "coalesce", "ifnull"}
		tokens := sqlite_tokens(index_sql)
		open := -1
		for t, i in tokens do if t.text == "(" {
			open = i
			break
		}
		if open < 0 do return nil, false
		out := make([dynamic]string)
		null_free = true
		depth := 0
		for i := open; i < len(tokens); i += 1 {
			t := tokens[i]
			if t.text == "(" do depth += 1
			if t.text == ")" {
				depth -= 1
				if depth == 0 do break
			}
			if !t.word {
				if !(len(t.text) > 1 && t.text[0] == '\'' || slice.contains([]string{"(", ")", ",", "|", "+", "-", "*"}, t.text)) do null_free = false
				continue
			}
			if i + 1 < len(tokens) && tokens[i + 1].text == "(" {
				if !slice.contains(KEEP_NULL_OUT, strings.to_lower(t.text, context.temp_allocator)) do null_free = false
				continue
			}
			if strings.equal_fold(t.text, "collate") {
				i += 1
				continue
			}
			if t.text[0] >= '0' && t.text[0] <= '9' do continue
			word := sqlite_unquoted(t.text)
			hit := false
			for column in columns do if strings.equal_fold(column, word) {
				hit = true
				if !slice.contains(out[:], column) do append(&out, column)
				if !slice.contains(exact_columns, column) do null_free = false
			}
			if !hit do null_free = false
		}
		return out[:], null_free
	}
	// Each column's collation in an index, which decides which rows it takes as the same.
	collations_of :: proc(s: ^Sqlite, index: string) -> []string {
		out := make([dynamic]string)
		rows := query_rows(s, fmt.tprintf("select coll from pragma_index_xinfo(%s) where key = 1 order by seqno", sql_quoted(index)))
		for next_row(rows) do append(&out, strings.to_upper(cell(rows, 0)))
		return out[:]
	}
	// In the order SQLite checks them for each row it writes, which is `seq`'s.
	indexes := query_rows(s, fmt.tprintf("select l.name, l.origin, l.partial, coalesce(m.sql, ''), l.seq from pragma_index_list(%s) as l left join sqlite_schema as m on m.type = 'index' and m.name = l.name where l.\"unique\" = 1 order by l.seq", quoted))
	for next_row(indexes) {
		index, origin, index_sql := cell(indexes, 0), cell(indexes, 1), cell(indexes, 3)
		c := Named_Constraint{kind = origin == "pk" ? .Primary_Key : .Unique, name = index, partial = cell_int(indexes, 2) != 0, checked = cell_int(indexes, 4)}
		if origin == "pk" do has_pk_index = true
		parts := query_rows(s, fmt.tprintf("select cid, name from pragma_index_info(%s) order by seqno", sql_quoted(index)))
		columns := make([dynamic]string)
		for next_row(parts) {
			if cell_int(parts, 0) == -2 do c.expression = true
			else if cell_int(parts, 0) == -1 do append(&columns, "rowid")
			else do append(&columns, cell(parts, 1))
		}
		if !c.expression do c.columns, c.collations = columns[:], collations_of(s, index)
		else do c.reads, c.null_free = index_reads(index_sql, table_columns[:], exact_columns[:])
		// On generated columns, it's a key on their expressions, beside its other columns.
		if !c.expression {
			parts := make([dynamic]string, context.temp_allocator)
			known := true
			for column in columns {
				if made, is_made := generated[strings.to_lower(column, context.temp_allocator)]; is_made {
					c.generated = true
					known = known && made != ""
					append(&parts, made)
				} else {
					append(&parts, sqlite_quoted_name(column))
				}
			}
			if c.generated && known {
				every := make([dynamic]string, context.temp_allocator)
				append(&every, ..table_columns[:])
				for name in made_names do append(&every, name)
				c.reads, c.null_free = index_reads(fmt.tprintf("(%s)", strings.join(parts[:], ", ", context.temp_allocator)), every[:], exact_columns[:])
				// One that reads another generated column reads what that reads, which isn't followed here.
				for name in c.reads do if strings.to_lower(name, context.temp_allocator) in generated do c.reads, c.null_free = nil, false
			}
		}
		c.text = key_text(raw, columns[:], c.expression, index)
		if origin == "c" {
			c.declared, c.statement = true, index_sql
		} else {
			c.statement = statement
			if d, ok := declared_as(declared, c.kind, columns[:]); ok {
				c.made.at = d.at
				c.resolved, c.ignored = d.resolved, d.ignored
				if d.name != "" do c.name, c.declared = d.name, true
			}
		}
		append(&list, c)
		last_checked = max(last_checked, c.checked)
	}
	// `integer primary key` is the row's id, with no index, checked before any index is: its violation names it as a key on it would.
	if !has_pk_index {
		pk := make([dynamic]string)
		info := query_rows(s, fmt.tprintf("select name from pragma_table_info(%s) where pk > 0 order by pk", quoted))
		for next_row(info) do append(&pk, cell(info, 0))
		if len(pk) > 0 {
			c := Named_Constraint{kind = .Primary_Key, columns = pk[:], text = key_text(raw, pk[:], false, ""), statement = statement, checked = -1}
			if d, ok := declared_as(declared, .Primary_Key, pk[:]); ok {
				c.made.at = d.at
				c.resolved, c.ignored = d.resolved, d.ignored
				if d.name != "" do c.name, c.declared = d.name, true
			}
			// With `on conflict replace` it's checked after the indexes, and a row with its id replaces the one there. With `ignore` it's
			// first, as any other, and a row with its id is left out.
			if c.resolved && !c.ignored do c.checked = last_checked + 1
			append(&list, c)
		}
	}
	for &c in list do if c.resolved {
		c.doubt = "it's `on conflict ignore` or `on conflict replace`, so a row that breaks it is left out or replaces the one there, and it's never a violation"
		c.help = "Match on what the statement returns, or make the table again with the key's `on conflict` left out, in a migration."
	}
	mark_covered(list[:], sqlite_ident(raw), "SQLite")
	// A foreign key's violation says nothing about which: there's no text to compare.
	keys := query_rows(s, fmt.tprintf("select id, \"from\" from pragma_foreign_key_list(%s) order by id, seq", quoted))
	last := -1
	for next_row(keys) {
		id := cell_int(keys, 0)
		if id != last {
			append(&list, Named_Constraint{kind = .Foreign_Key, statement = statement, doubt = "SQLite's message for a broken foreign key doesn't say which it is", help = "Match `Err(_: ForeignKeyViolation)` without comparing its `constraint`, which is every foreign key the statement can break."})
			last = id
		}
		fk := &list[len(list) - 1]
		columns := make([dynamic]string)
		append(&columns, ..fk.columns)
		append(&columns, cell(keys, 1))
		fk.columns = columns[:]
	}
	for &c in list[:] {
		if c.kind != .Foreign_Key do continue
		if d, ok := declared_as(declared, .Foreign_Key, c.columns); ok {
			c.made.at = d.at
			if d.name != "" do c.name, c.declared = d.name, true
		}
	}
	// A check's violation says its name: the one in force where it's written, which can be one written before it (see `sqlite_declared`).
	// SQLite checks them in the order they're written, and says the first a row breaks: a check whose expression an earlier one has too is never
	// what's said.
	spaceless :: proc(text: string) -> string {
		b := strings.builder_make(context.temp_allocator)
		for t in sqlite_tokens(text) do strings.write_string(&b, t.word ? strings.to_lower(t.text, context.temp_allocator) : t.text)
		return strings.to_string(b)
	}
	for d, i in declared {
		if d.kind != .Check do continue
		c := Named_Constraint{kind = .Check, name = d.name, declared = d.name != "", text = d.name, statement = statement, columns = d.columns}
		for earlier in declared[:i] {
			if earlier.kind != .Check || spaceless(earlier.text) != spaceless(d.text) || earlier.name == d.name do continue
			c.doubt = fmt.aprintf("an earlier check of the table, %s, has the same expression, and SQLite says the first a row breaks, so this one's never said", earlier.name == "" ? "with no name" : fmt.tprintf("`%s`", earlier.name))
			c.help = "Match the violation without comparing its `constraint`, or make the table again with one check of the two, in a migration."
			break
		}
		c.made.at = d.at
		if d.name == "" {
			c.name, c.text = d.text, ""
			c.doubt = "SQLite's message for a check with no name is its text as SQLite reads it back, which isn't always as it's written"
			c.help = "Give it a name with `constraint` where it's made, as `constraint adult check (age >= 18)`, and name it by that here. SQLite can't name a check that's already made, and one added with the same expression by `alter table ... add constraint` comes after it and is never said, so in a migration that's already run that means making the table again."
		}
		append(&list, c)
	}
	return raw, list[:], true
}
