package sloppy

// What libraries make in the program's own database, for its guards and for other clients: `import std/money`'s table of currencies, a function for a
// currency's places and an aggregate that won't add two currencies, and `import std/time`'s check of a zone's name. A schema gets each by naming it,
// in a `references`, a `check`, a view or a query's `from`, and `db.migrate()` makes it before the program's own migrations, recorded under the
// library's name in `sloppy_migrations`. A schema that names none of them gets nothing, and pays for a search of its text.
//
// Each library's part is one script, made from the library's own list when the compiler builds the migration, and safe to run again: `if not
// exists`, `on conflict ... do update` and `create or replace`. So a newer list is a new script, which a database that hasn't had it runs, and
// which adds rows and changes places without deleting a row, as a stored row may point at it.

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import sql "../sql"

Library_Part :: struct {
	library:  string, // `money`, what it's recorded under and what's said of it
	name:     string, // what a schema names to get it
	kind:     string, // what it is, for what's said of it: "table", "function" or "aggregate"
	made:     []string, // what it makes, which a schema can't make itself
	postgres: proc() -> string,
	sqlite:   proc() -> string, // nil where SQLite can't have it: a schema can't make a function there
}

LIBRARY_PARTS := []Library_Part {
	{"money", "money_currency", "table", {"money_currency"}, money_currency_postgres, money_currency_sqlite},
	{"money", "sloppy_currency_places", "function", {"sloppy_currency_places"}, currency_places_postgres, nil},
	{"money", "sloppy_sum_one_currency", "aggregate", {"sloppy_sum_one_currency", "sloppy_sum_one_currency_step", "sloppy_sum_one_currency_combine", "sloppy_sum_one_currency_final", "sloppy_currency_total"}, sum_one_currency_postgres, nil},
	{"time", "time_zone", "table", {"time_zone"}, time_zone_postgres, time_zone_sqlite},
	{"time", "sloppy_is_zone", "function", {"sloppy_is_zone"}, is_zone_postgres, nil},
}

// One library's script for a database, and its checksum, which `sloppy_migrations` keeps.
Library_Script :: struct {
	library, script, checksum: string,
}

// The parts these scripts name, in the order of `LIBRARY_PARTS`. Most schemas name none, which costs a search for each part's name. `time_zone`
// is only named where a table goes, after `references`, `from` or `join`, as a column of that name is common.
library_parts_named :: proc(texts: []string) -> []^Library_Part {
	out := make([dynamic]^Library_Part)
	for &part in LIBRARY_PARTS {
		for text in texts {
			if !strings.contains(text, part.name) do continue
			if part.name == "time_zone" ? named_as_table(text, part.name) : sql.word_in(text, part.name) >= 0 {
				append(&out, &part)
				break
			}
		}
	}
	return out[:]
}

// Whether a script names a table where a table goes: after `references`, `from` or `join`, with or without `public.`.
@(private = "file")
named_as_table :: proc(text, name: string) -> bool {
	for from := 0; from < len(text); {
		at := sql.word_in(text[from:], name)
		if at < 0 do return false
		at += from
		from = at + len(name)
		before := strings.trim_right_space(text[:at])
		before = strings.trim_suffix(strings.trim_suffix(before, "public."), "\"public\".")
		before = strings.trim_right_space(before)
		start := len(before)
		for start > 0 && (before[start - 1] >= 'a' && before[start - 1] <= 'z' || before[start - 1] >= 'A' && before[start - 1] <= 'Z') do start -= 1
		switch strings.to_lower(before[start:], context.temp_allocator) {
		case "references", "from", "join": return true
		}
	}
	return false
}

// Each library's parts as one script, for the engine.
library_scripts :: proc(parts: []^Library_Part, sqlite: bool) -> []Library_Script {
	out := make([dynamic]Library_Script)
	for part in parts {
		made := sqlite ? part.sqlite : part.postgres
		if made == nil do continue
		at := -1
		for each, i in out do if each.library == part.library do at = i
		if at < 0 {
			append(&out, Library_Script{library = part.library, script = fmt.aprintf("-- What `import std/%s` makes in the database, as the program's schema names it. It can run again, and a newer list adds and changes rows,\n-- and never deletes one.\n", part.library)})
			at = len(out) - 1
		}
		out[at].script = strings.concatenate({out[at].script, "\n", made()})
	}
	for &each in out do each.checksum = migration_checksum(each.script)
	return out[:]
}

// Where a script makes one of the objects of a part the schema names itself, which it gets by naming it: the offset of the name, what it is, and
// the part's library. A schema that makes a `time_zone` table of its own and never names it where a table goes keeps it.
library_object_made :: proc(text: string, parts: []^Library_Part) -> (offset: int, name, library: string) {
	for part in parts {
		for object in part.made {
			if !strings.contains(text, object) do continue
			for from := 0; from < len(text); {
				at := sql.word_in(text[from:], object)
				if at < 0 do break
				at += from
				from = at + len(object)
				// What's before it, as `create table if not exists`, in lower case with single spaces.
				before := strings.to_lower(strings.join(strings.fields(text[max(0, at - 48):at], context.temp_allocator), " ", context.temp_allocator), context.temp_allocator)
				for maker in ([]string{"table", "table if not exists", "function", "procedure", "aggregate", "type", "view", "domain"}) {
					if strings.has_suffix(before, strings.concatenate({"create ", maker}, context.temp_allocator)) || strings.has_suffix(before, strings.concatenate({"create or replace ", maker}, context.temp_allocator)) || strings.has_suffix(before, strings.concatenate({"create ", maker, " public."}, context.temp_allocator)) {
						return at, object, part.library
					}
				}
			}
		}
	}
	return -1, "", ""
}

// The tables a library makes, with the query that reads what `library_drift` compares: a currency's number, code and places, and a zone's key and
// name.
LIBRARY_TABLES := [][2]string{{"money_currency", "select number, code, places from money_currency"}, {"time_zone", "select key, name from time_zone"}}

// How what a database has of the libraries' parts differs from what this build makes, for `sloppy sql verify`: a function that's missing or made
// otherwise, read from `dump`, and a row of `money_currency` or `time_zone` that's missing or says something else, from `rows`, by table, each
// row as `LIBRARY_TABLES` reads it. A row the list hasn't got isn't a difference, as a withdrawn currency's row stays, and a newer list's zones
// are let be.
library_drift :: proc(parts: []^Library_Part, sqlite: bool, dump: string, rows: map[string][][]string) -> []string {
	out := make([dynamic]string)
	if !sqlite {
		for each in library_scripts(parts, false) do append(&out, ..sql.compare_functions(each.script, dump, each.library))
	}
	held_rows :: proc(rows: [][]string) -> map[int][]string {
		held := make(map[int][]string, context.temp_allocator)
		for row in rows {
			if len(row) < 2 do continue
			if number, ok := strconv.parse_int(row[0]); ok do held[number] = row
		}
		return held
	}
	for part in parts {
		got, read := rows[part.name]
		if !read do continue
		held := held_rows(got)
		switch part.name {
		case "money_currency":
			for each in listed_currencies() {
				row, found := held[each.number]
				switch {
				case !found:
					append(&out, fmt.aprintf("`money_currency` has no row for %s (%d), which `import std/money` has", each.code, each.number))
				case strings.trim_space(row[1]) != each.code:
					append(&out, fmt.aprintf("`money_currency` has %d as %s, and `import std/money` has it as %s", each.number, strings.trim_space(row[1]), each.code))
				case len(row) < 3 || strings.trim_space(row[2]) != fmt.tprintf("%d", each.places):
					append(&out, fmt.aprintf("`money_currency` gives %s %s places, and `import std/money` gives it %d", each.code, len(row) < 3 ? "no" : strings.trim_space(row[2]), each.places))
				}
			}
		case "time_zone":
			for name, i in sql.listed_zones() {
				row, found := held[i + 1]
				switch {
				case !found:
					append(&out, fmt.aprintf("`time_zone` has no row for %s (%d), which `import std/time` has", name, i + 1))
				case row[1] != name:
					append(&out, fmt.aprintf("`time_zone` has %d as %s, and `import std/time` has it as %s", i + 1, row[1], name))
				}
			}
		}
	}
	return out[:]
}

// The rows of each of the libraries' tables in a dump of their data, as pg_dump writes them for `copy`: tab between columns, and `\.` after the
// last row.
copied_rows :: proc(dump: string) -> map[string][][]string {
	out := make(map[string][][]string)
	table := ""
	held := make([dynamic][]string)
	text := dump
	for line in strings.split_lines_iterator(&text) {
		if table == "" {
			if !strings.has_prefix(line, "COPY ") do continue
			for each in LIBRARY_TABLES do if strings.has_prefix(line, fmt.tprintf("COPY public.%s ", each[0])) do table = each[0]
			held = make([dynamic][]string)
			continue
		}
		if line == "\\." {
			out[table] = held[:]
			table = ""
			continue
		}
		append(&held, strings.split(line, "\t"))
	}
	return out
}

// The currencies `import std/money` has, from its list in money.slop: each line of `Currency` that's a code with its places and number, as `| NOK(2, 578)`.
Listed_Currency :: struct {
	code:           string,
	places, number: int,
}

@(private = "file")
listed: []Listed_Currency

listed_currencies :: proc() -> []Listed_Currency {
	if listed != nil do return listed
	lib := find_library("money")
	// Kept for the compiler's life, past whatever arena this is asked in, on the heap or WASM's own, as WASI has no heap allocator. The codes are
	// slices of money.slop's text, which is built in.
	out := make([dynamic]Listed_Currency, runtime.default_allocator())
	text := lib.slop
	for line in strings.split_lines_iterator(&text) {
		trimmed := strings.trim_space(line)
		if !strings.has_prefix(trimmed, "| ") do continue
		open, comma, close := strings.index_byte(trimmed, '('), strings.index_byte(trimmed, ','), strings.index_byte(trimmed, ')')
		if open != 5 || comma < open || close < comma do continue
		places, places_ok := strconv.parse_int(strings.trim_space(trimmed[open + 1:comma]))
		number, number_ok := strconv.parse_int(strings.trim_space(trimmed[comma + 1:close]))
		if !places_ok || !number_ok do continue
		append(&out, Listed_Currency{trimmed[2:5], places, number})
	}
	listed = out[:]
	return listed
}

@(private = "file")
currency_rows :: proc(b: ^strings.Builder) {
	for each, i in listed_currencies() {
		fmt.sbprintf(b, "%s  (%d, '%s', %d)", i == 0 ? "" : ",\n", each.number, each.code, each.places)
	}
}

money_currency_postgres :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- ISO 4217's currencies, by their number, as `import std/money` has them. A key to it says a number is a currency, and a join gives its code.\n")
	strings.write_string(&b, "create table if not exists money_currency (\n  number smallint primary key,\n  code char(3) not null unique,\n  places smallint not null\n);\n")
	strings.write_string(&b, "insert into money_currency (number, code, places) values\n")
	currency_rows(&b)
	strings.write_string(&b, "\non conflict (number) do update set code = excluded.code, places = excluded.places\n  where money_currency.code is distinct from excluded.code or money_currency.places is distinct from excluded.places;\n")
	return strings.to_string(b)
}

money_currency_sqlite :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- ISO 4217's currencies, by their number, as `import std/money` has them. A key to it says a code or a number is a currency.\n")
	strings.write_string(&b, "create table if not exists money_currency (\n  number integer primary key,\n  code text not null unique,\n  places integer not null\n);\n")
	strings.write_string(&b, "insert into money_currency (number, code, places) values\n")
	currency_rows(&b)
	strings.write_string(&b, "\non conflict (number) do update set code = excluded.code, places = excluded.places\n  where money_currency.code is not excluded.code or money_currency.places is not excluded.places;\n")
	return strings.to_string(b)
}

// A `case` of the currencies grouped by places, most first, each as `when code in (...) then 2`. An `in` list of constants is a hash lookup.
@(private = "file")
places_case :: proc(b: ^strings.Builder, argument: string, by_number: bool) {
	counts: [8]int
	for each in listed_currencies() do counts[min(each.places, 7)] += 1
	most := 0
	for n, places in counts do if n > counts[most] do most = places
	ordered := make([dynamic]int, context.temp_allocator)
	append(&ordered, most)
	for n, places in counts do if n > 0 && places != most do append(&ordered, places)
	strings.write_string(b, "  select case\n")
	for places in ordered {
		fmt.sbprintf(b, "    when %s in (", argument)
		n := 0
		for each in listed_currencies() {
			if each.places != places do continue
			if n > 0 do strings.write_string(b, n % 16 == 0 ? ",\n      " : ", ")
			if by_number do fmt.sbprintf(b, "%d", each.number)
			else do fmt.sbprintf(b, "'%s'", each.code)
			n += 1
		}
		fmt.sbprintf(b, ") then %d\n", places)
	}
	strings.write_string(b, "  end\n")
}

currency_places_postgres :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- A currency's places, by its code or its number, or NULL for one `import std/money` hasn't got. Its answer depends only on what it's given, so it's\n-- immutable, and a newer list replaces it. A check on a table that holds the code:\n")
	strings.write_string(&b, "--   check (sloppy_currency_places(total_currency) is not null and min_scale(total_amount) <= sloppy_currency_places(total_currency))\n")
	strings.write_string(&b, "create or replace function sloppy_currency_places(code text) returns int\nlanguage sql immutable parallel safe\nas $$\n")
	places_case(&b, "code", false)
	strings.write_string(&b, "$$;\n\n")
	strings.write_string(&b, "create or replace function sloppy_currency_places(number int) returns int\nlanguage sql immutable parallel safe\nas $$\n")
	places_case(&b, "number", true)
	strings.write_string(&b, "$$;\n")
	return strings.to_string(b)
}

sum_one_currency_postgres :: proc() -> string {
	step :: `create or replace function sloppy_sum_one_currency_step(total sloppy_currency_total, amount numeric, currency TYPE) returns sloppy_currency_total
language plpgsql immutable parallel safe
as $$
begin
  if amount is null or currency is null then
    return total;
  elsif total is null then
    return row(amount, currency::text);
  elsif total.currency <> currency::text then
    raise exception 'can''t add % and %', total.currency, currency
      using errcode = '22023', hint = 'Give a total for each currency, with group by the currency.';
  end if;
  return row(total.amount + amount, total.currency);
end
$$;
`
	text_step, _ := strings.replace_all(step, "TYPE", "text")
	int_step, _ := strings.replace_all(step, "TYPE", "int")
	return strings.concatenate({`-- sum(amount), for psql and reports, that fails with 22023 where the amounts are in more than one currency, rather than adding NOK to USD.
do $$ begin
  create type sloppy_currency_total as (amount numeric, currency text);
exception when duplicate_object then null;
end $$;

`, text_step, "\n", int_step, "\n", sum_one_currency_rest})
}

@(private = "file")
sum_one_currency_rest :: `create or replace function sloppy_sum_one_currency_combine(a sloppy_currency_total, b sloppy_currency_total) returns sloppy_currency_total
language plpgsql immutable parallel safe
as $$
begin
  if a is null then
    return b;
  elsif b is null then
    return a;
  elsif a.currency <> b.currency then
    raise exception 'can''t add % and %', a.currency, b.currency
      using errcode = '22023', hint = 'Give a total for each currency, with group by the currency.';
  end if;
  return row(a.amount + b.amount, a.currency);
end
$$;

create or replace function sloppy_sum_one_currency_final(total sloppy_currency_total) returns numeric
language sql immutable parallel safe
as $$ select (total).amount $$;

create or replace aggregate sloppy_sum_one_currency(numeric, text) (
  sfunc = sloppy_sum_one_currency_step, stype = sloppy_currency_total, finalfunc = sloppy_sum_one_currency_final,
  combinefunc = sloppy_sum_one_currency_combine, parallel = safe
);

create or replace aggregate sloppy_sum_one_currency(numeric, int) (
  sfunc = sloppy_sum_one_currency_step, stype = sloppy_currency_total, finalfunc = sloppy_sum_one_currency_final,
  combinefunc = sloppy_sum_one_currency_combine, parallel = safe
);
`

// The zones `import std/time` lists, each as `(459, 'Europe/Oslo')`.
@(private = "file")
zone_rows :: proc(b: ^strings.Builder) {
	for name, i in sql.listed_zones() do fmt.sbprintf(b, "%s  (%d, '%s')", i == 0 ? "" : ",\n", i + 1, name)
}

time_zone_postgres :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- IANA's zones by their key, as `import std/time` numbers them. A key to it says a number is a zone, and a join gives its name.\n")
	strings.write_string(&b, "create table if not exists time_zone (\n  key smallint primary key,\n  name text not null unique\n);\n")
	strings.write_string(&b, "insert into time_zone (key, name) values\n")
	zone_rows(&b)
	strings.write_string(&b, "\non conflict (key) do update set name = excluded.name where time_zone.name is distinct from excluded.name;\n")
	return strings.to_string(b)
}

time_zone_sqlite :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- IANA's zones by their key, as `import std/time` numbers them. A key to it says a key or a name is a zone.\n")
	strings.write_string(&b, "create table if not exists time_zone (\n  key integer primary key,\n  name text not null unique\n);\n")
	strings.write_string(&b, "insert into time_zone (key, name) values\n")
	zone_rows(&b)
	strings.write_string(&b, "\non conflict (key) do update set name = excluded.name where time_zone.name is not excluded.name;\n")
	return strings.to_string(b)
}

// The names in an `in`, which is a hash lookup once the function is put in the check's place, as `strict` would stop.
is_zone_postgres :: proc() -> string {
	b := strings.builder_make()
	strings.write_string(&b, "-- Whether a zone's name is one `import std/time` lists, in its own letters: 'Europe/Oslo', not 'europe/oslo' or 'UTC+5'. NULL is NULL. Its answer\n")
	strings.write_string(&b, "-- depends only on what it's given, so it's immutable, and a newer list replaces it. A name the server's tzdata hasn't got passes too, and\n")
	strings.write_string(&b, "-- `at time zone` with it then fails, so keep the server's tzdata as new as the program's.\n")
	strings.write_string(&b, "create or replace function sloppy_is_zone(zone text) returns boolean\nlanguage sql immutable parallel safe\nas $$\n  select zone in (")
	for name, i in sql.listed_zones() {
		if i > 0 do strings.write_string(&b, i % 6 == 0 ? ",\n    " : ", ")
		fmt.sbprintf(&b, "'%s'", name)
	}
	strings.write_string(&b, ")\n$$;\n")
	return strings.to_string(b)
}
