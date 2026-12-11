#+build !wasi
package sql

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// What a schema's later statements do to what a statement is typed as, and the names PostgreSQL gives what a schema doesn't name. Each
// case here was typed wrong before the catalog followed these: see names.odin.

@(private = "file")
can_break :: proc(t: ^testing.T, schema, query: string) -> []string {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, schema)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	got := analyze(cat, query)
	testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors)
	names := make([dynamic]string)
	for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
	slice.sort(names[:])
	return names[:]
}

@(private = "file")
expect_breaks :: proc(t: ^testing.T, schema, query: string, want: []string, loc := #caller_location) {
	got := can_break(t, schema, query)
	sorted := slice.clone(want)
	slice.sort(sorted)
	testing.expectf(t, slice.equal(got, sorted), "%s: expected %v, got %v", query, sorted, got, loc = loc)
}

@(test)
a_dropped_index_is_gone :: proc(t: ^testing.T) {
	// It used to stay, so a `select` by it was typed as one row at most, and an update said it could break it.
	for schema in ([]string{
		"create table t (id int primary key, email text not null); create unique index t_email_idx on t (email); drop index t_email_idx;",
		// Without a name, PostgreSQL names it `t_email_idx`.
		"create table t (id int primary key, email text not null); create unique index on t (email); drop index t_email_idx;",
		"create table t (id int primary key, email text not null); create unique index i1 on t (email); alter index i1 rename to i2; drop index i2;",
		"create table t (id int primary key, email text not null); create unique index i1 on t (email); alter table i1 rename to i2; drop index i2;",
	}) {
		expect_breaks(t, schema, "update t set email = 'x' where id = 1", {})
		cat := load_builtin(.Postgres)
		apply_schema(cat, schema)
		testing.expectf(t, analyze(cat, "select id from t where email = 'x'").cardinality == .Many, "%s: a select by email is one row at most", schema)
	}
}

@(test)
a_dropped_column_takes_what_reads_it :: proc(t: ^testing.T) {
	// A table's check that reads it, whatever else it reads.
	expect_breaks(t, "create table t (id int primary key, a int, b int, check (a > b)); alter table t drop column b;", "update t set a = 2 where id = 1", {})
	// A partial unique index whose `where` reads it.
	expect_breaks(t, "create table t (id int primary key, a int, b int); create unique index t_p on t (a) where b > 0; alter table t drop column b;", "update t set a = 2 where id = 1", {})
	// What a check that went with it said of another column.
	cat := load_builtin(.Postgres)
	apply_schema(cat, "create table t (id int primary key, tags text[] not null, other int, check (array_position(tags, NULL) is null and other > 0)); alter table t drop column other;")
	got := analyze(cat, "select tags from t where id = 1")
	testing.expect(t, len(got.columns) == 1 && !got.columns[0].elements_not_null, "the check that said `tags` has no NULL is gone")
}

@(test)
a_renamed_check_is_validated_by_its_new_name :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	apply_schema(cat, `
		create table t (id int primary key, tags text[] not null);
		alter table t add constraint c1 check (array_position(tags, NULL) is null) not valid;
		alter table t rename constraint c1 to c2;
		alter table t validate constraint c2;
	`)
	got := analyze(cat, "select tags from t where id = 1")
	testing.expect(t, len(got.columns) == 1 && got.columns[0].elements_not_null, "validated, so `tags` has no NULL in any row")
	// And one validated by the name PostgreSQL gave it, which is after the one column it reads.
	cat = load_builtin(.Postgres)
	apply_schema(cat, `
		create table t (id int primary key, tags text[] not null);
		alter table t add check (array_position(tags, NULL) is null) not valid;
		alter table t validate constraint t_tags_check;
	`)
	got = analyze(cat, "select tags from t where id = 1")
	testing.expect(t, len(got.columns) == 1 && got.columns[0].elements_not_null, "`t_tags_check` is validated")
}

@(test)
a_foreign_key_finds_the_primary_key_wherever_its_written :: proc(t: ^testing.T) {
	// The primary key named by the schema.
	expect_breaks(t, "create table users (id int not null, constraint users_pk primary key (id)); create table posts (id int primary key, author int references users);", "update users set id = 2 where id = 1", {"Foreign_Key:posts_author_fkey", "Unique:users_pk"})
	// Written after the foreign key that refers to it.
	expect_breaks(t, "create table node (parent int references node, id int primary key, label text);", "update node set id = 2 where id = 1", {"Foreign_Key:node_parent_fkey", "Unique:node_pkey"})
	// A unique key whose name ends as a primary key's does isn't one.
	expect_breaks(t, "create table u (code text constraint u_code_pkey unique, id int primary key, n int); create table v (id int primary key, u int references u);", "update u set code = 'x' where id = 1", {"Unique:u_code_pkey"})
	expect_breaks(t, "create table u (code text constraint u_code_pkey unique, id int primary key, n int); create table v (id int primary key, u int references u);", "update u set id = 2 where n = 1", {"Foreign_Key:v_u_fkey", "Unique:u_pkey"})
}

@(test)
a_table_dropped_with_cascade_takes_the_foreign_keys_to_it :: proc(t: ^testing.T) {
	expect_breaks(t, "create table o (id int primary key); create table m (id int primary key, o int references o); drop table o cascade;", "update m set o = 2 where id = 1", {})
	// And one made again isn't the old one.
	expect_breaks(t, "create table o (id int primary key); create table m (id int primary key, o int references o); drop table o cascade; create table o (id int primary key);", "delete from o where id = 1", {})
}

@(test)
create_table_if_not_exists_keeps_its_keys :: proc(t: ^testing.T) {
	expect_breaks(t, "create table users (id int primary key, email text unique); create table if not exists users (id int primary key, email text);", "update users set email = 'x' where id = 1", {"Unique:users_email_key"})
}

@(test)
names_postgresql_chooses :: proc(t: ^testing.T) {
	Case :: struct {
		schema, query: string,
		want:          []string,
	}
	cases := []Case {
		// A check that reads one column is named after it, written on the column or the table; one that reads more, or the whole row, isn't.
		{"create table t (a int, b int, check (b > 0));", "update t set a = 1", {"Check:t_b_check"}},
		{"create table t (a int check (b > 0), b int);", "update t set a = 1", {"Check:t_b_check"}},
		{"create table t (a int, b int, check (a > b));", "update t set a = 1", {"Check:t_check"}},
		{"create table t (a int, b int, check (t is not null));", "update t set a = 1", {"Check:t_check"}},
		// Taken names are numbered: a key by anything in `pg_class` or any constraint, a check by any constraint.
		{"create table t (a int, b int, check (a > b), check (a < b + 10));", "update t set a = 1", {"Check:t_check", "Check:t_check1"}},
		{"create table c_d (e text unique); create table c (d_e text unique);", "update c set d_e = 'x'", {"Unique:c_d_e_key1"}},
		{"create table t (id int primary key, x int unique, constraint t_x_key check (x > 0));", "update t set x = 1", {"Check:t_x_key", "Unique:t_x_key1"}},
		{"create domain t_a as int check (value > 0); create table t (a int check (a > 0));", "update t set a = 1", {"Check:t_a_check1"}},
		{"create table t (a int); create index on t (a); alter table t add unique (a);", "update t set a = 1", {"Unique:t_a_key"}},
		{"create table t_a_key (x int); create table t (a int unique);", "update t set a = 1", {"Unique:t_a_key1"}},
		{"create table t (a serial, b int); alter table t add unique (a); create table t_b_key (x int); alter table t add unique (b);", "update t set b = 1", {"Unique:t_b_key1"}},
		{"create table t_a_key (x int); create table t (a serial unique);", "update t set a = 1", {"Unique:t_a_key1"}},
		{"create table t (id serial, x int); create unique index on t (x); create unique index on t (x);", "update t set x = 1", {"Unique:t_x_idx", "Unique:t_x_idx1"}},
		// An index's name has its `include` columns, and an expression's what it calls, under a cast too.
		{"create table t (email text, name text, unique (email) include (name));", "update t set email = 'x'", {"Unique:t_email_name_key"}},
		{"create table t (email text, name text); create unique index on t (email) include (name);", "update t set email = 'x'", {"Unique:t_email_name_idx"}},
		{"create table t (a int, b int); create unique index on t ((greatest(a, b)::text));", "update t set a = 1", {"Unique:t_greatest_idx"}},
		{"create table t (a text); create unique index on t (lower(a));", "update t set a = 'x'", {"Unique:t_lower_idx"}},
		{"create table t (a int, b int); create unique index on t ((a + b), (a * b));", "update t set a = 1", {"Unique:t_expr_expr1_idx"}},
		// Two keys that make one index are one, named as the first, or the second when only it has a name.
		{"create table t (x int unique, constraint xk unique (x));", "update t set x = 1", {"Unique:xk"}},
		{"create table t (x int unique, y int, unique (x) include (y));", "update t set x = 1", {"Unique:t_x_key", "Unique:t_x_y_key"}},
		{"create table t (x int unique, unique nulls not distinct (x));", "update t set x = 1", {"Unique:t_x_key", "Unique:t_x_key1"}},
		// `using index`: the index is the key, renamed to the constraint's name if it has one.
		{"create table t (email text); create unique index t_email_idx on t (email); alter table t add constraint t_email_uq unique using index t_email_idx;", "update t set email = 'x'", {"Unique:t_email_uq"}},
		// Renames: the constraint and its index go together.
		{"create table t (email text unique); alter index t_email_key rename to t_email_uq;", "update t set email = 'x'", {"Unique:t_email_uq"}},
		{"create table t (email text unique); alter table t_email_key rename to t_email_uq;", "update t set email = 'x'", {"Unique:t_email_uq"}},
		{"create table t (email text unique); alter table t rename constraint t_email_key to t_email_uq; create table t_email_key (x int); alter table t add unique (email);", "update t set email = 'x'", {"Unique:t_email_key1", "Unique:t_email_uq"}},
		// A dropped table's names are free again, and a renamed one's old name.
		{"create table t (a int unique); drop table t; create table t (a int unique);", "update t set a = 1", {"Unique:t_a_key"}},
		{"create table t (a int); alter table t rename to u; create table x (a int, constraint t unique (a));", "update x set a = 1", {"Unique:t"}},
		{"create schema app; create table app.t (a int unique); drop schema app cascade; create schema app; create table app.t (a int unique);", "update app.t set a = 1", {"Unique:t_a_key"}},
		// A name over 63 bytes is cut, the longer part first.
		{"create table a_table_with_a_rather_long_name_for_the_sake_of_it (an_equally_long_column_name_of_some_kind text unique);", "update a_table_with_a_rather_long_name_for_the_sake_of_it set an_equally_long_column_name_of_some_kind = 'x'", {"Unique:a_table_with_a_rather_long_na_an_equally_long_column_name_o_key"}},
	}
	for c in cases do expect_breaks(t, c.schema, c.query, c.want)
}

// What a program that names a constraint can rely on, and what it's told it can't, with why. On PostgreSQL, from the rules in names.odin;
// on SQLite, from the database the compiler runs the migrations in.

@(private = "file")
pg_named :: proc(t: ^testing.T, schema, table: string) -> map[string]Named_Constraint {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, schema)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	out := make(map[string]Named_Constraint)
	r := find_relation(cat, "", table)
	if r == nil do testing.fail_now(t, "no such table")
	list := pg_constraints(cat, r)
	for &c in list {
		// What it overlaps, by name, in `help` of a copy the tests read with `overlapped`.
		names := make([dynamic]string)
		for i in c.overlaps do append(&names, list[i].name)
		c.statement = strings.join(names[:], ",")
		out[c.name] = c
	}
	return out
}

// The keys a key's row may be said to break instead, by name, as `pg_named` keeps them.
@(private = "file")
overlapped :: proc(names: map[string]Named_Constraint, name: string) -> string {
	return names[name].statement
}

@(private = "file")
expect_doubt :: proc(t: ^testing.T, names: map[string]Named_Constraint, name: string, doubted: bool, loc := #caller_location) {
	c, ok := names[name]
	if !testing.expectf(t, ok, "no `%s` in %v", name, names, loc = loc) do return
	testing.expectf(t, (c.doubt != "") == doubted, "`%s`: doubt %q", name, c.doubt, loc = loc)
	if doubted do testing.expectf(t, c.help != "", "`%s` has no help", name, loc = loc)
}

@(test)
what_postgresql_names_can_be_relied_on :: proc(t: ^testing.T) {
	// The first name is the one; a numbered one depends on what else the database has.
	names := pg_named(t, "create table t (a int, b int, check (a > b), check (a < b + 10));", "t")
	expect_doubt(t, names, "t_check", false)
	expect_doubt(t, names, "t_check1", true)
	// A key on the key and `include` columns of another: the second is numbered, so naming it, which once gave the first's name, is refused.
	names = pg_named(t, "create table t (email text, name text, unique (email) include (name), unique (email, name));", "t")
	expect_doubt(t, names, "t_email_name_key", false)
	expect_doubt(t, names, "t_email_name_key1", true)
	testing.expect(t, slice.equal(names["t_email_name_key"].columns, []string{"email"}))
	// And beside `nulls not distinct` on the same columns, which is a key of its own.
	names = pg_named(t, "create table t (email text, unique (email), unique nulls not distinct (email));", "t")
	expect_doubt(t, names, "t_email_key1", true)
	// An index on an expression with a part whose name isn't known, inside a cast too; one whose name is known is fine.
	names = pg_named(t, "create table t (a int, b int); create unique index on t ((json_object('a' : a)::text)); create unique index on t ((greatest(a, b)::text));", "t")
	expect_doubt(t, names, "t_idx", true)
	expect_doubt(t, names, "t_greatest_idx", false)
	// `initially deferred` is broken at `commit`; `deferrable` alone at the end of the statement.
	names = pg_named(t, "create table d (id int primary key, email text unique deferrable initially deferred, nick text unique deferrable, team int references d deferrable initially deferred);", "d")
	expect_doubt(t, names, "d_email_key", true)
	expect_doubt(t, names, "d_nick_key", false)
	expect_doubt(t, names, "d_team_fkey", true)
	expect_doubt(t, names, "d_pkey", false)
	// A name from one that isn't all ASCII and isn't in quotes is folded as the database's encoding says; in quotes, it's as written.
	names = pg_named(t, "create table Été (x text unique);", "Été")
	expect_doubt(t, names, "Été_x_key", true)
	names = pg_named(t, "create table \"Été\" (x text unique, y text default 'å' unique);", "Été")
	expect_doubt(t, names, "Été_x_key", false)
	// PostgreSQL checks keys in the order of their indexes' OIDs, which a restore or `reindex concurrently` changes, so of two keys a row can
	// break at once, either may be what's said: both compile, and each overlaps the other, for the lint.
	names = pg_named(t, "create table k (a int, b int, unique (a), unique (a, b));", "k")
	expect_doubt(t, names, "k_a_key", false)
	expect_doubt(t, names, "k_a_b_key", false)
	testing.expect_value(t, overlapped(names, "k_a_b_key"), "k_a_key")
	testing.expect_value(t, overlapped(names, "k_a_key"), "k_a_b_key")
	names = pg_named(t, "create table k (a int, b int, unique (a, b)); create unique index k_a on k (a);", "k")
	expect_doubt(t, names, "k_a", false)
	testing.expect_value(t, overlapped(names, "k_a"), "k_a_b_key")
	// An index on an expression of a key's column, made first, and a partial one.
	names = pg_named(t, "create table u (email text); create unique index u_lower on u (lower(email)); alter table u add unique (email);", "u")
	testing.expect_value(t, overlapped(names, "u_email_key"), "u_lower")
	names = pg_named(t, "create table u (a int, b int); create unique index u_live on u (a) where b > 0; alter table u add unique (a, b);", "u")
	testing.expect_value(t, overlapped(names, "u_a_b_key"), "u_live")
	// Keys on columns neither of which has all the other's don't overlap.
	names = pg_named(t, "create table k (a int unique, b int unique);", "k")
	testing.expect_value(t, overlapped(names, "k_a_key"), "")
	// What's certain: a key that isn't `deferrable` is checked as each row is written, before one that is, so a deferrable key on more
	// columns behind one on fewer is never said, and one on fewer behind one on more is said for some rows.
	names = pg_named(t, "create table k (a int, b int, unique (a), unique (a, b) deferrable);", "k")
	expect_doubt(t, names, "k_a_b_key", true)
	testing.expect(t, names["k_a_b_key"].covered_by == "k_a_key")
	names = pg_named(t, "create table k (a int, b int, unique (a) deferrable, unique (a, b));", "k")
	expect_doubt(t, names, "k_a_key", false)
	testing.expect_value(t, overlapped(names, "k_a_key"), "k_a_b_key")
	testing.expect_value(t, overlapped(names, "k_a_b_key"), "")
	// An index on an expression of a deferrable key's columns covers it when the expression is never NULL where they aren't, and overlaps it
	// when it can be.
	names = pg_named(t, "create table k (email text unique deferrable); create unique index k_lower on k (lower(email));", "k")
	expect_doubt(t, names, "k_email_key", true)
	names = pg_named(t, "create table k (email varchar(80) unique deferrable); create unique index k_lower on k (pg_catalog.lower(email));", "k")
	expect_doubt(t, names, "k_email_key", true)
	// Only PostgreSQL's own function, of a column whose values are the same only where their text is: not a function of the schema's
	// called the same, nor `lower` of a range, which is NULL for an empty one, nor the text of a `numeric`, where `1.0` is `1.00`.
	for schema in ([]string{
		"create schema app; create function app.lower(x text) returns text immutable language sql as 'select x'; create table k (a text unique deferrable); create unique index k_e on k (app.lower(a));",
		"create function lower(x int) returns int immutable language sql as 'select x'; create table k (a text unique deferrable); create unique index k_e on k (lower(a));",
		"create table k (a int4range unique deferrable); create unique index k_e on k (lower(a));",
		"create table k (a numeric unique deferrable); create unique index k_e on k ((a::text));",
		"create table k (a numeric unique deferrable); create unique index k_e on k (length(a::text));",
	}) {
		names = pg_named(t, schema, "k")
		testing.expectf(t, names["k_a_key"].doubt == "" && overlapped(names, "k_a_key") == "k_e", "%s: %q", schema, names["k_a_key"].doubt)
	}
	// The integers are the same only where they're one value, as `text` is (F1).
	for schema in ([]string{
		"create table k (a int unique deferrable); create unique index k_e on k (abs(a));",
		"create table k (a int8 unique deferrable, b int2); create unique index k_e on k ((a + 1));",
	}) {
		names = pg_named(t, schema, "k")
		testing.expectf(t, names["k_a_key"].covered_by == "k_e", "%s: %q", schema, names["k_a_key"].doubt)
	}
	names = pg_named(t, "create table k (email text unique deferrable); create unique index k_n on k (nullif(email, 'x'));", "k")
	expect_doubt(t, names, "k_email_key", false)
	testing.expect_value(t, overlapped(names, "k_email_key"), "k_n")
	// A key on generated columns only is named as any other: a statement that writes another key of the table has its violation.
	names = pg_named(t, "create table g (a int, b int generated always as (a * 2) stored unique, unique (a, b));", "g")
	expect_doubt(t, names, "g_b_key", false)
	expect_doubt(t, names, "g_a_b_key", false)
	// A table another inherits keeps its keys, made before the `inherits` and after, and they're refused, as they aren't followed.
	names = pg_named(t, "create table src (email text unique, name text); create table kid () inherits (src); alter table src add unique (email, name);", "src")
	expect_doubt(t, names, "src_email_key", true)
	expect_doubt(t, names, "src_email_name_key", true)
	// A check that reads a column and a system column is named after neither.
	names = pg_named(t, "create table t (a int, check (a > 0 and tableoid is not null));", "t")
	expect_doubt(t, names, "t_check", false)
	// A partitioned table's keys, and a foreign key to one, are broken under a partition's name; its check under its own, which each partition's
	// has (PostgreSQL 15 to 19).
	names = pg_named(t, "create table p (id int, at date, unique (id, at), check (id > 0)) partition by range (at); create table p1 partition of p for values from ('2020-01-01') to ('2030-01-01');", "p")
	expect_doubt(t, names, "p_id_at_key", true)
	expect_doubt(t, names, "p_id_check", false)
	names = pg_named(t, "create table pt (id int primary key) partition by hash (id); create table ch (id int primary key, t int references pt);", "ch")
	expect_doubt(t, names, "ch_t_fkey", true)
	expect_doubt(t, names, "ch_pkey", false)
	// `like` that copies keys or checks; one that copies only columns copies no names.
	names = pg_named(t, "create table a (id int primary key); create table b (like a including all, x int unique);", "b")
	expect_doubt(t, names, "b_x_key", true)
	names = pg_named(t, "create table a (id int primary key); create table b (like a, x int unique);", "b")
	expect_doubt(t, names, "b_x_key", false)
	// A name over 63 bytes is cut where PostgreSQL cuts it when it's ASCII, and where depends on the database's encoding when it isn't.
	names = pg_named(t, "create table a_table_with_a_rather_long_name_for_the_sake_of_it (an_equally_long_column_name_of_some_kind text unique);", "a_table_with_a_rather_long_name_for_the_sake_of_it")
	expect_doubt(t, names, "a_table_with_a_rather_long_na_an_equally_long_column_name_o_key", false)
	names = pg_named(t, "create table \"tabell_med_et_ganske_langt_navn_for_å_vise_det\" (\"kolonne_med_et_ganske_langt_navn_også\" text unique);", "tabell_med_et_ganske_langt_navn_for_å_vise_det")
	for _, c in names do testing.expectf(t, c.doubt != "", "`%s` is cut where the encoding says", c.name)
	// Named by the schema, any of these is certain.
	names = pg_named(t, "create table d (email text constraint d_email unique deferrable); create table e (a int, b int, constraint e_ab check (a > b));", "d")
	expect_doubt(t, names, "d_email", false)
}

@(private = "file")
sqlite_named :: proc(t: ^testing.T, schema, table: string) -> (by_name: map[string]Named_Constraint, all: []Named_Constraint) {
	s := sqlite_open()
	if e, failed := sqlite_apply(s, schema).?; failed do testing.fail_now(t, e.message)
	_, list, found := sqlite_constraints(s, table)
	testing.expect(t, found)
	by_name = make(map[string]Named_Constraint)
	for c in list do by_name[c.name] = c
	return by_name, list
}

// What SQLite says of the first of these statements it refuses, run on the schema: or "" if it refuses none.
sqlite_says :: proc(t: ^testing.T, schema: string, statements: []string) -> string {
	s := sqlite_open()
	if e, failed := sqlite_apply(s, schema).?; failed do testing.fail_now(t, e.message)
	for statement in statements do if e, failed := sqlite_apply(s, statement).?; failed do return e.message
	return ""
}

@(test)
what_sqlite_says_of_a_check :: proc(t: ^testing.T) {
	// Only a named check: one without a name is its text as SQLite reads it back, which a quote or a rename makes differ from what's written.
	names, _ := sqlite_named(t, `create table q (age int check ("age" >= 0), kind text check ('x' <> kind), n int constraint small check (n < 10));`, "q")
	expect_doubt(t, names, "small", false)
	testing.expect_value(t, names["small"].text, "small")
	for _, c in names do if c.name != "small" do testing.expectf(t, c.doubt != "" && c.text == "", "`%s` has no name, and can't be named", c.name)
	// The name in force carries from the last column into the first of the table's constraints, and within a column to each check after it.
	names, _ = sqlite_named(t, `create table r (a int, c int check (c > 0) constraint m check (c < 5) check (c < 4), b int constraint n unique, check (a < 10), check (a > -5));`, "r")
	count := map[string]int{}
	_, list := sqlite_named(t, `create table r (a int, c int check (c > 0) constraint m check (c < 5) check (c < 4), b int constraint n unique, check (a < 10), check (a > -5));`, "r")
	for c in list do if c.kind == .Check do count[c.text] += 1
	testing.expect_value(t, count["m"], 2)
	testing.expect_value(t, count["n"], 1)
	testing.expect_value(t, count[""], 2)
	// Quotes, brackets and backticks come off a name, as SQLite says it.
	names, _ = sqlite_named(t, "create table k (a int constraint \"Q n\" check (a > 0), b int constraint [x] check (b > 0), c int constraint `y` check (c > 0));", "k")
	for want in ([]string{"Q n", "x", "y"}) do testing.expectf(t, want in names && names[want].text == want, "`%s` is said as it is", want)
}

@(test)
what_sqlite_says_of_a_key :: proc(t: ^testing.T) {
	// A key that one checked before it covers is never what a violation says.
	_, list := sqlite_named(t, "create table k3 (a int, b int, unique (a, b), unique (b, a));", "k3")
	for c in list do if c.kind == .Unique do testing.expectf(t, (c.text == "k3.a, k3.b") == (c.doubt != ""), "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table k5 (a int, b int, unique (a, b), unique (a));", "k5")
	for c in list do if c.kind == .Unique do testing.expectf(t, (c.text == "k5.a, k5.b") == (c.doubt != ""), "%s: %q", c.text, c.doubt)
	// One checked after a key on more of its columns is said for a row that breaks it alone: it compiles, and overlaps the other.
	_, list = sqlite_named(t, "create table k4 (a int, b int, unique (a), unique (a, b));", "k4")
	for c in list do if c.kind == .Unique && c.text == "k4.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q %v", c.text, c.doubt, c.overlaps)
	// A later index on an expression of a key's columns is checked first, and a row that breaks the key breaks it too, so the key is never
	// said (L1). A partial one on an expression is said for some rows only.
	_, list = sqlite_named(t, "create table u (email text unique); create unique index u_lower on u (lower(email));", "u")
	for c in list do if c.text == "u.email" do testing.expectf(t, c.doubt != "" && c.covered_by == "index 'u_lower'", "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table u (id int, email text unique); create unique index u_lower on u (lower(email)) where id > 0;", "u")
	for c in list do if c.text == "u.email" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1 && list[c.overlaps[0]].text == "index 'u_lower'", "%s: %q %v", c.text, c.doubt, c.overlaps)
	// One whose expression reads a column the key hasn't got covers nothing.
	_, list = sqlite_named(t, "create table u (email text unique, name text); create unique index u_both on u (lower(email || name));", "u")
	for c in list do if c.text == "u.email" do testing.expectf(t, c.doubt == "", "%s: %q", c.text, c.doubt)
	// A function's name isn't a column, though the table has one called that (R2).
	_, list = sqlite_named(t, "create table p5 (id integer primary key, lower text, email text unique); create unique index p5_l on p5 (lower(email));", "p5")
	for c in list do if c.text == "p5.email" do testing.expectf(t, c.covered_by == "index 'p5_l'", "%s: %q", c.text, c.doubt)
	// An expression that can be NULL where its columns aren't is the same for fewer rows, and the key is said for the others.
	for index in ([]string{"nullif(a, 'x')", "date(a)", "a -> 'k'", "a / 2", "case when a > '' then a end"}) {
		_, list = sqlite_named(t, fmt.tprintf("create table n (a text unique); create unique index n_e on n (%s);", index), "n")
		for c in list do if c.text == "n.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s beside %s: %q %v", c.text, index, c.doubt, c.overlaps)
	}
	// So is one on a column with no type or `blob`, which keeps `1` and `1.0` as two values the key takes as the same.
	for type in ([]string{"", "blob", "blob(10)"}) {
		for index in ([]string{"a || ''", "lower(a)", "length(a)", "hex(a)"}) {
			schema := fmt.tprintf("create table n (a %s unique); create unique index n_e on n (%s);", type, index)
			_, list = sqlite_named(t, schema, "n")
			for c in list do if c.text == "n.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%q %s beside %s: %q %v", type, c.text, index, c.doubt, c.overlaps)
			// Broken for real: `1.0` beside `1` is the key's violation, where the index's isn't broken.
			said := sqlite_says(t, schema, {"insert into n values (1)", "insert into n values (1.0)"})
			testing.expectf(t, said == "UNIQUE constraint failed: n.a", "%q beside %s: %q", type, index, said)
		}
	}
	// A column with an affinity makes the two one value, text or a number's, and the key behind the index is never said (F1): beside other
	// columns of the key, of an affinity too.
	for type in ([]string{"varchar(10)", "text", "real", "numeric", "int", "integer", "double", "decimal(10,2)", "boolean", "date", "blobint"}) {
		for index in ([]string{"a || ''", "lower(a)", "abs(a)", "a + 1", "a * b", "hex(a)", "lower(a) || b"}) {
			schema := fmt.tprintf("create table n (a %s, b integer, unique (a, b)); create unique index n_e on n (b, %s);", type, index)
			_, list = sqlite_named(t, schema, "n")
			for c in list do if c.text == "n.a, n.b" do testing.expectf(t, c.covered_by == "index 'n_e'", "%q %s beside %s: %q", type, c.text, index, c.doubt)
			// Broken for real: what's the same in the key, `1.0` beside `1` where the column makes them one, is the index's violation.
			said := sqlite_says(t, schema, {"insert into n values (1, 1)", "insert into n values (1.0, 1)", "insert into n values (1, 1)"})
			testing.expectf(t, said == "UNIQUE constraint failed: index 'n_e'", "%q beside %s: %q", type, index, said)
		}
	}
	_, list = sqlite_named(t, "create table r1 (tenant integer, email text, unique (tenant, email)); create unique index r1_e on r1 (tenant, lower(email));", "r1")
	for c in list do if c.text == "r1.tenant, r1.email" do testing.expectf(t, c.covered_by == "index 'r1_e'", "%s: %q", c.text, c.doubt)
	testing.expect_value(t, sqlite_says(t, "create table r1 (tenant integer, email text, unique (tenant, email)); create unique index r1_e on r1 (tenant, lower(email));", {"insert into r1 values (1, 'x')", "insert into r1 values (1, 'x')"}), "UNIQUE constraint failed: index 'r1_e'")
	_, list = sqlite_named(t, "create table r1 (tenant, email text, unique (tenant, email)); create unique index r1_e on r1 (tenant, lower(email));", "r1")
	for c in list do if c.text == "r1.tenant, r1.email" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q", c.text, c.doubt)
	// So is one on a column with another collation, and one whose columns the key compares in another.
	_, list = sqlite_named(t, "create table n (a text collate nocase unique); create unique index n_e on n (a || '');", "n")
	for c in list do if c.text == "n.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table p3 (a text, b text, unique (a collate nocase, b), unique (a));", "p3")
	for c in list do if c.text == "p3.a, p3.b" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table p3 (a text, b text, unique (a, b), unique (a collate nocase));", "p3")
	for c in list do if c.text == "p3.a, p3.b" do testing.expectf(t, c.covered_by == "p3.a", "%s: %q", c.text, c.doubt)
	// A key behind one with `on conflict ignore` that's checked first is never a violation: the row is left out (R3). Behind `replace`
	// it is, as that one's settled last.
	_, list = sqlite_named(t, "create table p1 (a text, b text, unique (a, b), unique (a) on conflict ignore);", "p1")
	for c in list do if c.text == "p1.a, p1.b" do testing.expectf(t, strings.contains(c.doubt, "on conflict ignore"), "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table p2 (id integer primary key on conflict ignore, a text, unique (id, a));", "p2")
	for c in list do if c.text == "p2.id, p2.a" do testing.expectf(t, strings.contains(c.doubt, "on conflict ignore"), "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, "create table p14 (a text, b text, unique (a, b), unique (a) on conflict replace);", "p14")
	for c in list do if c.text == "p14.a, p14.b" do testing.expectf(t, c.doubt == "", "%s: %q", c.text, c.doubt)
	// A key on generated columns only is named as any other.
	_, list = sqlite_named(t, "create table g (a int, b int generated always as (a * 2), c int generated always as (a + 1) stored, unique (b), unique (a, c));", "g")
	for c in list do if c.kind == .Unique do testing.expectf(t, c.doubt == "", "%s: %q", c.text, c.doubt)
	// A key that's never said isn't one a guard should answer too.
	_, list = sqlite_named(t, "create table p18 (a text, b text); create unique index p18_e on p18 (lower(a)); create unique index p18_ab on p18 (a, b); create unique index p18_e2 on p18 (lower(a), lower(b));", "p18")
	for c in list do if c.text == "index 'p18_e'" do for j in c.overlaps do testing.expectf(t, list[j].text != "p18.a, p18.b", "%s lists %s", c.text, list[j].text)
	// A later partial index on some of a key's columns.
	_, list = sqlite_named(t, "create table v (a int, b int, unique (a, b)); create unique index live on v (a) where b > 0;", "v")
	for c in list do if c.text == "v.a, v.b" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q %v", c.text, c.doubt, c.overlaps)
	// A key with `on conflict replace` or `ignore` is never a violation, and the row's id with it is checked last.
	_, list = sqlite_named(t, "create table r (id integer primary key on conflict replace, a int, b int unique on conflict ignore, unique (id, a));", "r")
	for c in list {
		switch c.text {
		case "r.id", "r.b": testing.expectf(t, c.doubt != "", "%s", c.text)
		case "r.id, r.a": testing.expectf(t, c.doubt == "", "%s: %q", c.text, c.doubt)
		}
	}
	// A check behind one with the same expression is never said.
	_, list = sqlite_named(t, "create table w (age int check (age >= 18)); alter table w add constraint adult check (age  >=  18);", "w")
	for c in list do if c.text == "adult" do testing.expectf(t, c.doubt != "", "adult: no doubt")
	// The row's id is checked first; a key on it and more is never broken alone, and one on it alone says what the id's does.
	_, list = sqlite_named(t, "create table k7 (id integer primary key, x int, unique (id, x), unique (id));", "k7")
	for c in list {
		switch c.text {
		case "k7.id, k7.x": testing.expectf(t, c.doubt != "", "%s", c.text)
		case "k7.id": testing.expectf(t, c.doubt == "", "%s: %q", c.text, c.doubt)
		}
	}
	// A foreign key's message names none.
	_, list = sqlite_named(t, "create table p (id integer primary key); create table c (id integer primary key, p int constraint to_p references p);", "c")
	for c in list do if c.kind == .Foreign_Key do testing.expect(t, c.doubt != "")
}

// A key on generated columns is a key on their expressions: one never NULL of another key's columns, compared as they are, covers that key
// where it's checked first, and overlaps it where that isn't certain (G1).
@(test)
a_key_on_generated_columns_is_one_on_their_expressions :: proc(t: ^testing.T) {
	for stored in ([]string{" stored", ""}) {
		schema := fmt.tprintf("create table s1 (id integer primary key, email text unique, email_lower text generated always as (lower(email))%s unique);", stored)
		_, list := sqlite_named(t, schema, "s1")
		for c in list do if c.text == "s1.email" do testing.expectf(t, c.covered_by != "" && strings.contains(c.doubt, "generated from (email)"), "%q %s: %q", stored, c.text, c.doubt)
		// Broken for real: the same email is the generated key's violation.
		testing.expect_value(t, sqlite_says(t, schema, {"insert into s1 (email) values ('x')", "insert into s1 (email) values ('x')"}), "UNIQUE constraint failed: s1.email_lower")
		// One that can be NULL where the column isn't, or on a column with no type, overlaps it.
		_, list = sqlite_named(t, fmt.tprintf("create table s2 (id integer primary key, email text unique, e text generated always as (nullif(email, 'x'))%s unique);", stored), "s2")
		for c in list do if c.text == "s2.email" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%q %s: %q %v", stored, c.text, c.doubt, c.overlaps)
		schema = fmt.tprintf("create table s3 (id integer primary key, email unique, e text generated always as (lower(email))%s unique);", stored)
		_, list = sqlite_named(t, schema, "s3")
		for c in list do if c.text == "s3.email" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%q %s: %q %v", stored, c.text, c.doubt, c.overlaps)
		testing.expect_value(t, sqlite_says(t, schema, {"insert into s3 (email) values (1)", "insert into s3 (email) values (1.0)"}), "UNIQUE constraint failed: s3.email")
		// The generated key alone, checked first, and one on a column it doesn't read, are named as before (T1).
		_, list = sqlite_named(t, fmt.tprintf("create table made (id integer primary key, a text, b text generated always as (lower(a))%s unique);", stored), "made")
		for c in list do if c.kind == .Unique do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 0, "%q %s: %q %v", stored, c.text, c.doubt, c.overlaps)
		// One generated from another generated column reads what that reads, which isn't followed: it overlaps every key.
		_, list = sqlite_named(t, fmt.tprintf("create table s5 (id integer primary key, email text unique, b text generated always as (lower(email))%s, c text generated always as (upper(b))%s unique);", stored, stored), "s5")
		for c in list do if c.text == "s5.email" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%q %s: %q %v", stored, c.text, c.doubt, c.overlaps)
		_, list = sqlite_named(t, fmt.tprintf("create table s4 (id integer primary key, email text unique, name text, e text generated always as (lower(name))%s unique);", stored), "s4")
		for c in list do if c.kind == .Unique do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 0, "%q %s: %q %v", stored, c.text, c.doubt, c.overlaps)
	}
	// PostgreSQL: checked first when the other is deferrable, which it's covered by; in an order that isn't certain, overlapping.
	names := pg_named(t, "create table s1 (email text unique deferrable, email_lower text generated always as (lower(email)) stored unique);", "s1")
	expect_doubt(t, names, "s1_email_key", true)
	testing.expect_value(t, names["s1_email_key"].covered_by, "s1_email_lower_key")
	names = pg_named(t, "create table s1 (email text unique, email_lower text generated always as (lower(email)) stored unique);", "s1")
	expect_doubt(t, names, "s1_email_key", false)
	testing.expect_value(t, overlapped(names, "s1_email_key"), "s1_email_lower_key")
	testing.expect_value(t, overlapped(names, "s1_email_lower_key"), "s1_email_key")
	names = pg_named(t, "create table s1 (email text unique deferrable, e text generated always as (nullif(email, 'x')) stored unique);", "s1")
	expect_doubt(t, names, "s1_email_key", false)
	testing.expect_value(t, overlapped(names, "s1_email_key"), "s1_e_key")
	names = pg_named(t, "create table s5 (email text unique deferrable, b text generated always as (lower(email)) stored, c text generated always as (upper(b)) stored unique);", "s5")
	expect_doubt(t, names, "s5_email_key", false)
	testing.expect_value(t, overlapped(names, "s5_email_key"), "s5_c_key")
	// `set expression` gives it another, and `drop expression` makes it a column as any other.
	names = pg_named(t, "create table s1 (email text unique deferrable, email_lower text generated always as (lower(email)) stored unique); alter table s1 alter column email_lower set expression as (nullif(email, 'x'));", "s1")
	expect_doubt(t, names, "s1_email_key", false)
	testing.expect_value(t, overlapped(names, "s1_email_key"), "s1_email_lower_key")
	names = pg_named(t, "create table s1 (email text, email_lower text generated always as (nullif(email, 'x')) stored unique, unique (email) deferrable); alter table s1 alter column email_lower set expression as (lower(email));", "s1")
	expect_doubt(t, names, "s1_email_key", true)
	names = pg_named(t, "create table s1 (email text unique deferrable, email_lower text generated always as (lower(email)) stored unique); alter table s1 alter column email_lower drop expression;", "s1")
	expect_doubt(t, names, "s1_email_key", false)
	testing.expect_value(t, overlapped(names, "s1_email_key"), "")
	// A type the catalog doesn't follow past a `do` block may be one whose same isn't the same text.
	names = pg_named(t, "create table s1 (email text unique deferrable, email_lower text generated always as (lower(email)) stored unique); do $$ begin end $$;", "s1")
	expect_doubt(t, names, "s1_email_key", false)
	names = pg_named(t, "create table k (email text unique deferrable); create unique index k_lower on k (lower(email)); do $$ begin end $$;", "k")
	expect_doubt(t, names, "k_email_key", false)
}

// A check's columns, and what a generated column or an index's expression reads, are in an order that doesn't change from one build to the
// next: the parse tree's objects are maps, walked in no set order, so the program a check is in once came out different from build to build.
@(test)
what_an_expression_reads_is_in_a_set_order :: proc(t: ^testing.T) {
	for _ in 0 ..< 40 {
		names := pg_named(t, "create table c (lo int, hi int, a text, b text, g text generated always as (b || a) stored unique, constraint c_order check (hi >= lo and lo > 0)); create unique index c_e on c ((b || a), (a || b));", "c")
		testing.expectf(t, slice.equal(names["c_order"].columns, []string{"hi", "lo"}), "the check reads %v", names["c_order"].columns)
		testing.expectf(t, slice.equal(names["c_g_key"].reads, []string{"b", "a"}), "the generated key reads %v", names["c_g_key"].reads)
		testing.expectf(t, slice.equal(names["c_e"].reads, []string{"a", "b"}), "the index reads %v", names["c_e"].reads)
	}
}

// An index on an expression of a generated column reads what that column's expression reads (G2): `upper(l)` with `l` made of
// `lower(a)` is `upper(lower(a))`, which covers a deferrable key on `a` and overlaps one that isn't. One made of another generated column
// overlaps it.
@(test)
an_index_on_a_generated_column_reads_what_that_reads :: proc(t: ^testing.T) {
	names := pg_named(t, "create table u (id int primary key, a text, l text generated always as (lower(a)) stored, unique (a) deferrable); create unique index u_m on u (upper(l));", "u")
	testing.expect_value(t, names["u_a_key"].covered_by, "u_m")
	names = pg_named(t, "create table u (id int primary key, a text, l text generated always as (lower(a)) stored, unique (a)); create unique index u_m on u (upper(l));", "u")
	expect_doubt(t, names, "u_a_key", false)
	testing.expect_value(t, overlapped(names, "u_a_key"), "u_m")
	for schema in ([]string{
		"create table u (id int primary key, a text, l text generated always as (nullif(a, 'x')) stored, unique (a) deferrable); create unique index u_m on u (upper(l));",
		"create table u (id int primary key, a text, l text generated always as (lower(a)) stored, m text generated always as (upper(l)) stored, unique (a) deferrable); create unique index u_m on u (lower(m));",
		"create table u (id int primary key, a numeric, l text generated always as (a::text) stored, unique (a) deferrable); create unique index u_m on u (upper(l));",
	}) {
		names = pg_named(t, schema, "u")
		testing.expectf(t, names["u_a_key"].doubt == "" && overlapped(names, "u_a_key") == "u_m", "%s: %q", schema, names["u_a_key"].doubt)
	}
}

// Whether an index's expression is the same for rows a key takes as the same is asked of its columns' types as they end (A1): an `int`
// made a `numeric` after `(a::text)` is indexed has `1.0` and `1.00`, one value and two texts.
@(test)
an_index_is_asked_of_the_type_its_columns_end_with :: proc(t: ^testing.T) {
	for schema in ([]string{
		"create table u (a int, unique (a) deferrable); create unique index u_e on u ((a::text)); alter table u alter column a type numeric;",
		"create extension citext; create table u (a text, unique (a) deferrable); create unique index u_e on u (md5(a)); alter table u alter column a type citext;",
	}) {
		names := pg_named(t, schema, "u")
		testing.expectf(t, names["u_a_key"].doubt == "" && overlapped(names, "u_a_key") == "u_e", "%s: %q", schema, names["u_a_key"].doubt)
	}
	names := pg_named(t, "create table u (a text, unique (a) deferrable); create unique index u_e on u (lower(a)); alter table u alter column a type varchar(40);", "u")
	testing.expect_value(t, names["u_a_key"].covered_by, "u_e")
}

// A `strict` table's `any` column keeps `1` and `1.0` as two values, as a column with no type does (S1); in a table that isn't strict,
// `any` is a type with numeric affinity, and makes them one. Each broken for real.
@(test)
a_strict_tables_any_keeps_what_its_given :: proc(t: ^testing.T) {
	schema := "create table g22 (id integer primary key, a any unique) strict; create unique index g22_e on g22 (a || '');"
	_, list := sqlite_named(t, schema, "g22")
	for c in list do if c.text == "g22.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q %v", c.text, c.doubt, c.overlaps)
	testing.expect_value(t, sqlite_says(t, schema, {"insert into g22 (a) values (1)", "insert into g22 (a) values (1.0)"}), "UNIQUE constraint failed: g22.a")
	schema = "create table g21 (id integer primary key, a any unique, g text generated always as (a || '') stored unique) strict;"
	_, list = sqlite_named(t, schema, "g21")
	for c in list do if c.text == "g21.a" do testing.expectf(t, c.doubt == "" && len(c.overlaps) == 1, "%s: %q %v", c.text, c.doubt, c.overlaps)
	testing.expect_value(t, sqlite_says(t, schema, {"insert into g21 (a) values (1)", "insert into g21 (a) values (1.0)"}), "UNIQUE constraint failed: g21.a")
	schema = "create table g23 (id integer primary key, a any unique); create unique index g23_e on g23 (a || '');"
	_, list = sqlite_named(t, schema, "g23")
	for c in list do if c.text == "g23.a" do testing.expectf(t, c.covered_by == "index 'g23_e'", "%s: %q", c.text, c.doubt)
	testing.expect_value(t, sqlite_says(t, schema, {"insert into g23 (a) values (1)", "insert into g23 (a) values (1.0)"}), "UNIQUE constraint failed: index 'g23_e'")
}

// What a generated column reads is followed through `rename column` (N1), on PostgreSQL in the catalog and on SQLite in what it reads back:
// the key on the column renamed is still behind the generated key, and a new column with the old name has nothing to do with it. And
// through a table's rename.
@(test)
a_generated_column_reads_a_renamed_column_by_its_new_name :: proc(t: ^testing.T) {
	made :: "create table u (id int primary key, email text not null, el text generated always as (lower(email)) stored unique, unique (email) deferrable);"
	names := pg_named(t, made + " alter table u rename column email to mail;", "u")
	testing.expect_value(t, names["u_email_key"].covered_by, "u_el_key")
	names = pg_named(t, made + " alter table u rename column email to mail; alter table u add column email text constraint u_new unique deferrable;", "u")
	expect_doubt(t, names, "u_new", false)
	testing.expect_value(t, overlapped(names, "u_new"), "")
	names = pg_named(t, made + " alter table u rename to v;", "v")
	testing.expect_value(t, names["u_email_key"].covered_by, "u_el_key")
	lite :: "create table u (id integer primary key, email text not null unique, el text generated always as (lower(email)) stored unique);"
	_, list := sqlite_named(t, lite + " alter table u rename column email to mail;", "u")
	for c in list do if c.text == "u.mail" do testing.expectf(t, c.covered_by == "u.el", "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, lite + " alter table u rename column email to mail; alter table u add column email text;", "u")
	for c in list do if c.text == "u.mail" do testing.expectf(t, c.covered_by == "u.el", "%s: %q", c.text, c.doubt)
	_, list = sqlite_named(t, lite + " alter table u rename to v;", "v")
	for c in list do if c.text == "v.email" do testing.expectf(t, c.covered_by == "v.el", "%s: %q", c.text, c.doubt)
}

// A partition's index for a partitioned table's key is one of its own when it has the same index, as PostgreSQL takes one, and a copy
// otherwise (each verified on PostgreSQL 15, 17, 18 and 19rc1).
@(test)
a_partition_takes_an_index_of_its_own_as_postgresql_does :: proc(t: ^testing.T) {
	attached :: proc(parent, child: string, then := "") -> string {
		return fmt.tprintf("%s %s alter table p attach partition c for values from (0) to (100); %s", parent, child, then)
	}
	// Looked at once it's detached, when they're its own keys.
	DETACH :: "alter table p detach partition c;"
	// A key that's a constraint takes only a constraint, and only one that's `nulls not distinct` as it is.
	names := pg_named(t, attached("create table p (a int, at int, constraint p_u unique (a, at)) partition by range (at);", "create table c (a int, at int); create unique index c_own on c (a, at);", DETACH), "c")
	expect_doubt(t, names, "c_a_at_key", false)
	expect_doubt(t, names, "c_own", false)
	names = pg_named(t, attached("create table p (a int, at int, constraint p_u unique nulls not distinct (a, at)) partition by range (at);", "create table c (a int, at int, constraint c_own unique (a, at));", DETACH), "c")
	expect_doubt(t, names, "c_a_at_key", false)
	expect_doubt(t, names, "c_own", false)
	// One of the other kind is taken by 15 and 16, and not from 17 on, which make a copy.
	names = pg_named(t, attached("create table p (a int, at int, primary key (a, at)) partition by range (at);", "create table c (a int not null, at int not null, constraint c_own unique (a, at));", DETACH), "c")
	expect_doubt(t, names, "c_pkey", true)
	expect_doubt(t, names, "c_own", false)
	names = pg_named(t, attached("create table p (a int, at int, constraint p_u unique (a, at)) partition by range (at);", "create table c (a int, at int, constraint c_own primary key (a, at));", DETACH), "c")
	expect_doubt(t, names, "c_a_at_key", true)
	// A unique index that isn't a constraint takes any.
	names = pg_named(t, attached("create table p (a int, at int) partition by range (at); create unique index p_u on p (a, at);", "create table c (a int, at int, constraint c_own primary key (a, at));", DETACH), "c")
	testing.expectf(t, "c_a_at_idx" not_in names, "%v", names)
	// A key added to the partitioned table later takes a constraint of either kind, on every version, and not an index that isn't one.
	names = pg_named(t, "create table p (a int, at int) partition by range (at); create table c partition of p (a not null, at not null, constraint c_own unique (a, at)) for values from (0) to (100); alter table p add primary key (a, at); alter table p detach partition c;", "c")
	testing.expectf(t, "c_pkey" not_in names, "%v", names)
	names = pg_named(t, "create table p (a int, at int) partition by range (at); create table c partition of p for values from (0) to (100); create unique index c_own on c (a, at); alter table p add constraint p_u unique (a, at); alter table p detach partition c;", "c")
	expect_doubt(t, names, "c_a_at_key", false)
	// Dropping the partitioned table's key drops each partition's index for it, a copy or one it took.
	names = pg_named(t, "create table p (a int primary key) partition by range (a); create table c partition of p for values from (0) to (100); alter table p drop constraint p_pkey; alter table p detach partition c;", "c")
	testing.expectf(t, "c_pkey" not_in names, "%v", names)
	names = pg_named(t, "create table p (a int, at int) partition by range (at); create table c partition of p (a not null, at not null, constraint c_own unique (a, at)) for values from (0) to (100); alter table p add primary key (a, at); alter table p drop constraint p_pkey; alter table p detach partition c;", "c")
	testing.expectf(t, "c_own" not_in names, "%v", names)
	names = pg_named(t, attached("create table p (a int, at int) partition by range (at); create unique index p_u on p (a, at);", "create table c (a int, at int); create unique index c_own on c (a, at);", "drop index p_u; alter table p detach partition c;"), "c")
	testing.expectf(t, "c_own" not_in names, "%v", names)
	// A partition with a constraint of the name of the partitioned table's foreign key has the key by another name, which it keeps on detach.
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, "create table t (id int primary key); create table p (id int, t int references t) partition by range (id); create table c (id int, t int, constraint p_t_fkey check (t > 0)); alter table p attach partition c for values from (0) to (100); alter table p detach partition c;")
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for c in pg_constraints(cat, find_relation(cat, "", "c")) do if c.kind == .Foreign_Key do testing.expectf(t, c.doubt != "", "%v", c)
	// An attached partition's foreign key from its partitioned table is there, by a name that isn't followed if the partition had one like it.
	errors = apply_schema(cat, "create table w7 (id int, t int references t) partition by range (id); create table w7c (id int, t int, constraint w7_t_fkey check (t > 0)); alter table w7 attach partition w7c for values from (0) to (100);")
	testing.expectf(t, len(errors) == 0, "%v", errors)
	inherited := false
	for c in pg_constraints(cat, find_relation(cat, "", "w7c")) do if c.kind == .Foreign_Key do inherited = c.name == "w7_t_fkey" && c.doubt != "" && slice.equal(c.columns, []string{"t"})
	testing.expect(t, inherited, "`w7c` has `w7`'s foreign key, with a doubt")
	// One of its own that's the same is the one PostgreSQL takes, by its own name, and it makes no other.
	errors = apply_schema(cat, "create table v9 (id int, t int references t) partition by range (id); create table v9c (id int, t int, constraint v9c_own_fk foreign key (t) references t); alter table v9 attach partition v9c for values from (0) to (100);")
	testing.expectf(t, len(errors) == 0, "%v", errors)
	keys := 0
	for c in pg_constraints(cat, find_relation(cat, "", "v9c")) do if c.kind == .Foreign_Key {
		keys += 1
		testing.expectf(t, c.name == "v9c_own_fk" && c.doubt == "", "%v", c)
	}
	testing.expect_value(t, keys, 1)
	// `detach ... concurrently` runs in two transactions, and a migration is one.
	errors = apply_schema(load_builtin(.Postgres), "create table p (a int) partition by range (a); create table c partition of p for values from (0) to (100); alter table p detach partition c concurrently;")
	testing.expectf(t, len(errors) == 1 && strings.contains(errors[0].message, "concurrently"), "%v", errors)
}
