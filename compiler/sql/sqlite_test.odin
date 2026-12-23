#+build !wasi
package sql

import "core:fmt"
import "core:strings"
import "core:testing"

@(private = "file")
SCHEMA := `
create table users (
  id integer primary key,
  name text not null,
  nick text,
  email text unique not null,
  age int,
  active boolean not null default 1,
  balance real not null default 0,
  avatar blob,
  created_at text not null default current_timestamp
);
create table posts (
  id integer primary key autoincrement,
  user_id integer not null references users (id) on delete cascade,
  title text not null,
  body text,
  score int check (score >= 0)
);
create table tags (name text primary key, weight int) strict;
create table loose (name text primary key, weight int);
create table pairs (a int, b int, primary key (a, b)) without rowid;
create table Mixed (Id integer primary key, createdAt text not null, "Odd Name" text);
create virtual table docs using fts5 (title, body);
create table mixed_any (untyped);
create table indexed (id integer primary key, a text, b text not null);
create unique index indexed_lower on indexed (lower(a));
create unique index indexed_some on indexed (b) where a is null;
create table keyed (id integer primary key, k text not null, ik text);
create unique index keyed_ik on keyed (k, ik) where ik is not null;
create table dn_t (id integer primary key);
create table dn_c (a int not null default null references dn_t on delete set default);
create table dn_p (b int not null default (NULL) references dn_t on delete set default);
create view named_posts as select p.title, u.name as author from posts p left join users u on u.id = p.user_id;
`

@(private = "file")
Fixture :: struct {
	db:  ^Sqlite,
	cat: ^Catalog,
}

@(private = "file")
fixture :: proc(t: ^testing.T) -> Fixture {
	f := Fixture{sqlite_open(), load_builtin(.SQLite)}
	if err, failed := sqlite_apply(f.db, SCHEMA).?; failed do testing.fail_now(t, err.message)
	sqlite_fill_catalog(f.db, f.cat)
	return f
}

@(private = "file")
column_text :: proc(a: Analysis) -> string {
	out := ""
	for c, i in a.columns {
		out = fmt.aprintf("%s%s%s:%s%s", out, i > 0 ? " " : "", c.name, c.type, c.nullable ? "?" : "")
	}
	return out
}

@(private = "file")
expect_query :: proc(t: ^testing.T, f: Fixture, query, columns: string, card: Cardinality, loc := #caller_location) {
	a := analyze(f.cat, query)
	if len(a.errors) > 0 {
		testing.expectf(t, false, "%s: %s (%s)", query, a.errors[0].message, a.errors[0].help, loc = loc)
		return
	}
	testing.expectf(t, column_text(a) == columns, "%s: columns are %q, not %q", query, column_text(a), columns, loc = loc)
	testing.expectf(t, a.cardinality == card, "%s: %v rows, not %v", query, a.cardinality, card, loc = loc)
}

// pragma_index_list can return a newer unique index before the primary key.
// References without a column list still use the primary key, in key order.
@(test)
sqlite_implicit_foreign_key_targets :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table people (id int, org int, label text not null, primary key (org, id)) without rowid;
create unique index by_id on people (id);
create table tickets (author int, tenant int, foreign key (tenant, author) references people);
create table names (name text not null primary key default 'unknown');
create table aliases (name text references names);
create table ordinary (id integer primary key);
create table child (id integer references ordinary);
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	for pair in ([][2]string{{"tickets", "org,id"}, {"aliases", "name"}, {"child", "id"}}) {
		fk := cat.relations[rel_key("public", pair[0])].foreign_keys[0]
		testing.expectf(t, strings.join(fk.targets, ",") == pair[1], "%s references %v", pair[0], fk.targets)
	}
	testing.expect(t, len(cat.relations["public.names"].unique_keys) == 1, "a default doesn't make a text key a rowid")
	expect_query(t, Fixture{s, cat}, "select label, count(*) from people group by org, id", "label:text count:int8", .Many)
}

@(test)
sqlite_columns_and_rows :: proc(t: ^testing.T) {
	f := fixture(t)
	defer sqlite_close(f.db)
	expect_query(t, f, "select id, name, nick, age, active, balance, avatar, created_at from users where id = $1", "id:int8 name:text nick:text? age:int8? active:bool balance:float8 avatar:bytea? created_at:text", .Optional)
	expect_query(t, f, "select * from users where email = $1", "id:int8 name:text nick:text? email:text age:int8? active:bool balance:float8 avatar:bytea? created_at:text", .Optional)
	expect_query(t, f, "select name from users", "name:text", .Many)
	expect_query(t, f, "select count(*) from users", "count:int8", .One)
	expect_query(t, f, "select max(age) from users", "max:int8?", .One)
	expect_query(t, f, "select sum(balance), total(balance), avg(age) from users", "sum:float8? total:float8 avg:float8?", .One)
	expect_query(t, f, "select max(age, 1) as m, min(name, nick) as n from users", "m:int8? n:text?", .Many)
	expect_query(t, f, "select name from users limit 1", "name:text", .Optional)
	expect_query(t, f, "select u.name, p.title from users u left join posts p on p.user_id = u.id", "name:text title:text?", .Many)
	expect_query(t, f, "select name, nick from users where nick is not null", "name:text nick:text", .Many)
	expect_query(t, f, "select title, author from named_posts", "title:text author:text?", .Many)
	expect_query(t, f, "select rowid, name from users", "rowid:int8 name:text", .Many)
	expect_query(t, f, "select 1 as a, 1.5 as b, 'x' as c, null as d", "a:int8 b:float8 c:text d:text?", .One)
	expect_query(t, f, "select age + 1 as a, age / 2 as b, id / 2 as c, id + 1 as d, name || 'x' as e, name || id as g from users", "a:int8? b:int8? c:int8? d:int8 e:text g:text", .Many)
	expect_query(t, f, "select ifnull(nick, 'none') as a, ifnull(age, null) as b, iif(active, 1, 2) as c, iif(active, nick, 'x') as d from users", "a:text b:int8? c:int8 d:text?", .Many)
	expect_query(t, f, "select coalesce(nick, name) as a, lower(name) as b, length(nick) as c, typeof(age) as d, date('now') as e, date(created_at) as f from users", "a:text b:text c:int8? d:text e:text? f:text?", .Many)
	expect_query(t, f, "select cast(age as text) as a, cast(name as integer) as b, cast(balance as real) as c from users", "a:text? b:int8 c:float8", .Many)
	expect_query(t, f, "select current_timestamp as a, age > 1 as b, id > 1 as c, exists (select 1 from posts) as d from users", "a:text b:bool? c:bool d:bool", .Many)
	expect_query(t, f, "select value from json_each('[1]')", "value:text?", .Many)
	expect_query(t, f, "select name from users where name glob 'a*'", "name:text", .Many)
	expect_query(t, f, "select body ->> '$.a' as a from posts", "a:text?", .Many)
	// Names ignore case, and what the column's really called is up to SQLite, as the compiler asks it.
	expect_query(t, f, "select id, CREATEDAT, createdAt, \"Odd Name\", `odd name`, [ODD NAME] from mixed where ID = $1", "id:int8 createdat:text createdat:text odd name:text? odd name:text? odd name:text?", .Optional)
	expect_query(t, f, "select * from MIXED", "id:int8 createdat:text odd name:text?", .Many)
	expect_query(t, f, "select id from users where id == 1 and name != 'x'", "id:int8", .Optional)
	expect_query(t, f, "select untyped from mixed_any where untyped = 1", "untyped:text", .Many)
	// FTS5's table, its match, its hidden columns, and functions.
	expect_query(t, f, "select title, rank, rowid, bm25(docs) as score, highlight(docs, 0, '<', '>') as hit from docs where docs match $1 order by rank", "title:text? rank:text? rowid:int8 score:float8? hit:text?", .Many)
	expect_query(t, f, "select * from docs where title match 'x'", "title:text body:text?", .Many)
	// Primary keys: only the rowid, a STRICT table's and a WITHOUT ROWID table's rule out NULL.
	expect_query(t, f, "select name from tags where name = $1", "name:text", .Optional)
	expect_query(t, f, "select name from loose", "name:text?", .Many)
	expect_query(t, f, "select a, b from pairs where a = $1 and b = $2", "a:int8 b:int8", .Optional)
}

violation_kinds :: proc(a: Analysis) -> bit_set[Violation_Kind] {
	out: bit_set[Violation_Kind]
	for v in a.violations do out += {v.kind}
	return out
}

@(test)
sqlite_writes :: proc(t: ^testing.T) {
	f := fixture(t)
	defer sqlite_close(f.db)

	expect_write :: proc(t: ^testing.T, f: Fixture, query, columns: string, card: Cardinality, kinds: bit_set[Violation_Kind], loc := #caller_location) {
		expect_query(t, f, query, columns, card, loc)
		got := violation_kinds(analyze(f.cat, query))
		testing.expectf(t, got == kinds, "%s: can break %v, not %v", query, got, kinds, loc = loc)
	}
	expect_write(t, f, "insert into users (name, email) values ($1, $2)", "", .Count, {.Unique})
	// A column written twice, as SQLite allows and PostgreSQL doesn't, can be NULL if either value can.
	expect_write(t, f, "update posts set body = $1, body = title returning body", "body:text?", .Many, {.Check})
	expect_write(t, f, "update posts set body = title, body = $1 returning body", "body:text?", .Many, {.Check})
	expect_write(t, f, "update posts set body = title returning body", "body:text", .Many, {.Check})
	expect_write(t, f, "insert into users (name, email) values ($1, $2) returning id", "id:int8", .One, {.Unique})
	expect_write(t, f, "insert into users (name, email) values ($1, $2) on conflict do nothing returning id", "id:int8", .Optional, {})
	expect_write(t, f, "insert into users (name, email) values ($1, $2) on conflict (email) do update set name = excluded.name returning id", "id:int8", .One, {})
	expect_write(t, f, "insert or ignore into users (name, email) values ($1, $2) returning id", "id:int8", .Optional, {})
	expect_write(t, f, "insert or replace into users (name, email) values ($1, $2) returning id", "id:int8", .One, {})
	expect_write(t, f, "replace into users (name, email) values ($1, $2)", "", .Count, {})
	expect_write(t, f, "update users set name = $1 where id = $2", "", .Count, {})
	expect_write(t, f, "update users set email = $1 where id = $2 returning name", "name:text", .Optional, {.Unique})
	expect_write(t, f, "insert into posts (user_id, title) values ($1, $2)", "", .Count, {.Foreign_Key, .Check})
	expect_write(t, f, "delete from users where id = $1", "", .Count, {})
	expect_write(t, f, "delete from users returning id", "id:int8", .Many, {})
	// `default null` is no default, and NULL refers to nothing.
	expect_write(t, f, "delete from dn_t where id = $1", "", .Count, {.Not_Null})
	// Indexes on expressions, or on some rows: writes can break them, though they can't pin a row to one.
	expect_write(t, f, "insert into indexed (b) values ($1)", "", .Count, {.Unique})
	expect_write(t, f, "insert into indexed (b) values ($1) on conflict do nothing", "", .Count, {})
	expect_write(t, f, "update indexed set a = $1", "", .Count, {.Unique})
	expect_query(t, f, "select id from indexed where b = $1", "id:int8", .Many)
	// A partial index is named by its columns and a `where`, and it can only be broken if nothing handles it.
	expect_write(t, f, "insert into keyed (k, ik) values ($1, $2) on conflict (k, ik) where ik is not null do nothing returning id", "id:int8", .Optional, {})
	expect_write(t, f, "insert into keyed (k, ik) values ($1, $2)", "", .Count, {.Unique})
	expect_write(t, f, "insert into indexed (a, b) values ($1, $2) on conflict (b) where a is null do nothing", "", .Count, {.Unique}) // and another index isn't handled
	// Nothing's given, and two columns need something.
	refused := analyze(f.cat, "insert into users default values")
	testing.expect(t, len(refused.errors) > 0)
}

// SQLite has other ways to say what to do when the row's there. See `what_a_statement_changes_is_kept`.
@(test)
what_a_sqlite_statement_changes_is_kept :: proc(t: ^testing.T) {
	f := fixture(t)
	for each in ([]struct {
		query:   string,
		changes: bit_set[Change],
		begins:  bool,
	}{
		{"insert into tags (name, weight) values ('a', 1)", {.Insert}, false},
		{"insert or abort into tags (name, weight) values ('a', 1)", {.Insert}, false},
		{"insert or ignore into tags (name, weight) values ('a', 1)", {}, false},
		{"insert or replace into tags (name, weight) values ('a', 1)", {}, false},
		{"replace into tags (name, weight) values ('a', 1)", {}, false},
		{"insert into tags (name, weight) values ('a', 1) on conflict do nothing", {}, false},
		{"update tags set weight = 2", {.Update}, false},
		{"delete from tags", {.Delete}, false},
		{"savepoint here", {}, true},
	}) {
		got := analyze(f.cat, each.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", each.query, got.errors)
		testing.expectf(t, got.changes == each.changes && got.begins == each.begins, "%s changes %v, begins: %v", each.query, got.changes, got.begins)
	}
}

@(test)
sqlite_parameters :: proc(t: ^testing.T) {
	f := fixture(t)
	defer sqlite_close(f.db)

	expect_params :: proc(t: ^testing.T, f: Fixture, query: string, want: []string, loc := #caller_location) {
		a := analyze(f.cat, query)
		testing.expectf(t, len(a.errors) == 0, "%s: %v", query, a.errors, loc = loc)
		testing.expectf(t, len(a.params) == len(want), "%s: %d parameters", query, len(a.params), loc = loc)
		for p, i in a.params {
			if i >= len(want) do break
			got := fmt.aprintf("%s%s", p.type, p.nullable ? "?" : "")
			testing.expectf(t, got == want[i], "%s: parameter %d is %s, not %s", query, i + 1, got, want[i], loc = loc)
		}
	}
	expect_params(t, f, "select name from users where id = $1", {"int8"})
	expect_params(t, f, "select name from users where name like $1 limit $2", {"text", "int8"})
	expect_params(t, f, "select name from users where $1 is null or name = $1", {"text?"})
	expect_params(t, f, "insert into users (name, nick, email, age, active, balance) values ($1, $2, $3, $4, $5, $6)", {"text", "text?", "text", "int8?", "bool", "float8"})
	expect_params(t, f, "update users set balance = balance + $1 where active = $2", {"float8", "bool"})
	expect_params(t, f, "select name from users where id in (values ($1), ($1))", {"int8"})
	expect_params(t, f, "select name from users where active = 1 and id > $1", {"int8"})
	expect_params(t, f, "select $1 as x", {"text"})
	expect_params(t, f, "insert into mixed_any (untyped) values ($1)", {"text?"})
}

// What SQLite itself accepts and refuses is the engine's word, not the analyzer's.
@(test)
sqlite_prepare_decides_syntax_and_names :: proc(t: ^testing.T) {
	f := fixture(t)
	defer sqlite_close(f.db)
	refuses :: proc(t: ^testing.T, f: Fixture, query: string, loc := #caller_location) {
		_, err := sqlite_prepare(f.db, query)
		testing.expectf(t, err != nil, "%s should be refused", query, loc = loc)
	}
	refuses(t, f, "selec 1")
	refuses(t, f, "select nope from users")
	refuses(t, f, "select * from nothing_here")
	refuses(t, f, "select id::text from users")
	refuses(t, f, "select 1; select 2")
	refuses(t, f, `select "not a column" from users`)
	columns, err := sqlite_prepare(f.db, "select id, name from users where id = ?1")
	testing.expect(t, err == nil && columns == 2)
	testing.expect(t, sqlite_is_utility("create table x (y int)"))
	testing.expect(t, sqlite_is_utility(" -- hi\n begin"))
	testing.expect(t, !sqlite_is_utility("/* a */ with x as (select 1) select * from x"))
	testing.expect(t, !sqlite_is_utility("selec 1"))
}

// What a SQLite trigger's statements can break, as its text is read, and checked against SQLite's own plan for the statement: `explain` lists every
// trigger program a statement can run, with `recursive_triggers` on, and each check in each, whose kinds the analysis has to have. Not `not null`,
// which SQLite checks for every such column written, a value that can't be NULL too.
@(test)
what_a_sqlite_trigger_can_break :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table users (id integer primary key, email text not null unique);
create table invites (id integer primary key, email text);
create trigger invited after insert on invites begin insert into users (email) values (new.email); end;
create table audit (n int constraint positive check (n > 0));
create table members (id integer primary key, n int);
create trigger audited after update on members begin insert into audit (n) values (new.n); end;
create table closed (n int);
create trigger refused before insert on closed begin select raise(abort, 'invites are closed'); end;
create table recs (id integer primary key, k text unique);
create trigger recs_gone after delete on recs begin insert into audit (n) values (0); end;
create table teams (id integer primary key);
create table people (id integer primary key, team int not null references teams (id) on delete cascade);
create trigger people_gone after delete on people begin insert into audit (n) values (-1); end;
create table picky (id integer primary key, email text, other text);
create trigger picky_email after update of email on picky begin insert into users (email) values (new.email); end;
create table chained (id integer primary key);
create trigger chained_on after insert on chained begin insert into invites (email) values ('x'); update members set n = 0; end;
create table again (id integer primary key, n int check (n < 10));
create trigger again_more after insert on again begin insert or ignore into again (n) values (new.n + 1); end;
create table rep (id integer primary key, k text unique on conflict replace);
create trigger rep_gone after delete on rep begin insert into audit (n) values (0); end;
create table kept (id integer primary key, email text not null);
create trigger kept_copy after insert on kept begin insert into users (email) values (new.email); end;
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	Case :: struct {
		query: string,
		want:  []Violation_Kind,
	}
	cases := []Case {
		{"insert into invites (email) values ($1)", {.Unique, .Not_Null}},
		{"update members set n = $1", {.Check}},
		{"insert into closed default values", {}},
		{"insert or replace into recs (k) values ($1)", {.Check}},
		// A key of its own that says `on conflict replace` deletes the row in the way too.
		{"insert into rep (k) values ($1)", {.Unique, .Check}},
		{"delete from teams where id = $1", {.Check}},
		{"update picky set other = $1", {}},
		{"update picky set email = $1", {.Unique, .Not_Null}},
		{"insert into chained default values", {.Unique, .Not_Null, .Check}},
		{"insert into again (n) values ($1)", {.Check}},
		// `new.email` isn't NULL in an `after` trigger where the column can't be.
		{"insert into kept (email) values ($1)", {.Unique}},
	}
	sqlite_apply(s, "pragma recursive_triggers = on")
	seen: bit_set[Violation_Kind]
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		kinds: bit_set[Violation_Kind]
		for v in got.violations do kinds += {v.kind}
		want: bit_set[Violation_Kind]
		for kind in c.want do want += {kind}
		testing.expectf(t, kinds == want, "%s: expected %v, got %v", c.query, want, kinds)
		// What SQLite's plan for it says its triggers can break.
		rows, ok := sqlite_texts(s, fmt.tprintf("explain %s", c.query))
		testing.expectf(t, ok, "%s: explain", c.query)
		planned: bit_set[Violation_Kind]
		in_trigger := false
		for row in rows {
			opcode, p1, p2, p4 := row[1], row[2], row[3], row[5]
			if opcode == "Init" do in_trigger = len(p4) > 0 && p4[0] == '-'
			if !in_trigger do continue
			switch {
			case opcode == "Halt" && (p1 == "2067" || p1 == "1555"): planned += {.Unique}
			case opcode == "Halt" && p1 == "275": planned += {.Check}
			case opcode == "Halt" && p1 == "787", opcode == "FkCounter" && p2 != "0" && p2[0] != '-': planned += {.Foreign_Key}
			}
		}
		testing.expectf(t, planned <= kinds, "%s: SQLite's plan has %v, the analysis %v", c.query, planned, kinds)
		seen += planned
	}
	// The opcodes read are the ones SQLite writes, so a change to them shows here.
	testing.expectf(t, seen == {.Unique, .Check}, "SQLite's plans have %v", seen)
	refused := analyze(cat, "insert into closed default values")
	testing.expectf(t, len(refused.notes) == 1 && strings.contains(refused.notes[0], "SQ1811: invites are closed"), "%v", refused.notes)
}

// A trigger that calls a function SQLite doesn't have, which it takes until the trigger runs: reading what it writes doesn't crash.
@(test)
a_sqlite_trigger_calling_no_function :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table n (d text not null);
create table s (id int, v int);
create trigger t after insert on s begin insert into n (d) values (nosuch('x')); end;
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	got := analyze(cat, "insert into s (id, v) values (1, $1)")
	testing.expectf(t, len(got.errors) == 0, "%v", got.errors)
}

// SQLite writes a view only through its `instead of` triggers.
@(test)
a_sqlite_trigger_writing_into_a_view :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table a (id integer primary key, v int constraint a_v_key unique);
create table s (id int, v int);
create table b (id int);
create view bv as select id from b;
create trigger vt instead of insert on bv begin insert into a (v) values (new.id); end;
create trigger t after insert on s begin insert into bv (id) values (new.v); end;
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	got := analyze(cat, "insert into s (id, v) values (1, $1)")
	testing.expectf(t, len(got.errors) == 0, "%v", got.errors)
	kinds: bit_set[Violation_Kind]
	for v in got.violations do kinds += {v.kind}
	testing.expectf(t, kinds == {.Unique}, "%v", got.violations)
}

// SQLite's `datetime(...)` of what isn't a time is NULL; `datetime('now')` and `datetime()` are the time it is.
@(test)
a_sqlite_trigger_writing_a_time :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table n (d text not null);
create table s1 (id int, v int);
create trigger t1 after insert on s1 begin insert into n (d) values (datetime('not a date')); end;
create table s2 (id int, v int);
create trigger t2 after insert on s2 begin insert into n (d) values (datetime('now')); insert into n (d) values (datetime()); end;
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	for c in ([]struct{query: string, want: bit_set[Violation_Kind]}{{"insert into s1 (id, v) values (1, $1)", {.Not_Null}}, {"insert into s2 (id, v) values (1, $1)", {}}}) {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%v", got.errors)
		kinds: bit_set[Violation_Kind]
		for v in got.violations do kinds += {v.kind}
		testing.expectf(t, kinds == c.want, "%s: %v", c.query, got.violations)
	}
}
