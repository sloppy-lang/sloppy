#+build !wasi
package sql

import "core:fmt"
import "core:slice"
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
