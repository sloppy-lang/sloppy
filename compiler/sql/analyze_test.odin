#+build !wasi
package sql

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// What a server can't confirm, because Describe doesn't report it: how many rows, what can be NULL in a parameter,
// and which constraints a statement can break. sql/real_server checks the rest against a real one.

@(private = "file")
SCHEMA := `
create domain email as text;
create type mood as enum ('good', 'bad');
create table users (
  id bigserial primary key,
  email email not null unique,
  name text not null,
  nick text,
  mood mood,
  age int check (age > 0)
);
create table orders (
  id bigserial primary key,
  user_id bigint not null references users (id),
  buyer bigint references users (id) on delete cascade,
  note text
);
create table lines (
  order_id bigint not null references orders (id) on delete cascade,
  sku text not null,
  qty int not null,
  primary key (order_id, sku)
);
create unique index one_note on orders (note) where note is not null;
create table profiles (id int primary key, doc jsonb);
create table held (id bigint primary key deferrable initially deferred, name text not null, code text unique, ref text not null unique deferrable);
create table spans (id bigint primary key, during int4range not null, exclude using gist (during with &&) deferrable);
create view named as select id, name, nick from users;
create view carded as select id, json_build_object('n', name) as card, (select json_agg(o.id) from orders o where o.user_id = u.id) as ids from users u;
create materialized view kept as select json_build_object('n', 1) as card;
create table copied as select json_build_object('n', 1) as card;
`

@(private = "file")
catalog :: proc() -> ^Catalog {
	cat := load_builtin()
	errors := apply_schema(cat, SCHEMA)
	assert(len(errors) == 0, fmt.tprint(errors))
	return cat
}

@(test)
row_counts :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query: string,
		want:  Cardinality,
	}
	cases := []Case {
		{"select * from users", .Many},
		{"select * from users where id = $1", .Optional},
		{"select * from users where email = $1", .Optional},
		{"select * from users where email = $1 and name = $2", .Optional},
		{"select * from users where name = $1", .Many},
		{"select * from users where id > $1", .Many},
		{"select * from users where id = 1 or id = 2", .Many},
		{"select * from users where id = id", .Many},
		{"select * from lines where order_id = $1", .Many},
		{"select * from lines where order_id = $1 and sku = $2", .Optional},
		// A partial index doesn't hold for every row.
		{"select * from orders where note = $1", .Many},
		// Nor does a deferrable key, until `commit`. NULL equals nothing, so a nullable key still pins a row.
		{"select * from held where id = $1", .Many},
		{"select * from held where ref = $1", .Many},
		{"select * from held where code = $1", .Optional},
		{"select * from orders o join held h on h.id = o.user_id where o.id = $1", .Many},
		{"select * from users limit 1", .Optional},
		{"select * from users limit 2", .Many},
		{"select * from users limit $1", .Many},
		{"select count(*) from users", .One},
		{"select count(*) from users where id = $1", .One},
		{"select count(*) from users having count(*) > 1", .Optional},
		{"select count(*) from users offset 1", .Optional},
		{"select name, count(*) from users group by name", .Many},
		{"select 1", .One},
		{"select 1 where false", .Optional},
		{"select generate_series(1, 2)", .Many},
		{"values (1)", .One},
		{"values (1), (2)", .Many},
		{"select id from users union select id from orders", .Many},
		// Each table in a join has to be pinned down by what's already pinned down.
		{"select * from orders o join users u on u.id = o.user_id where o.id = $1", .Optional},
		{"select * from orders o join users u on u.id = o.user_id where u.id = $1", .Many},
		{"select * from orders o left join users u on u.id = o.buyer where o.id = $1", .Optional},
		{"select * from orders o, users u where o.id = $1", .Many},
		{"select * from (select count(*) from users) x", .Optional},
		{"insert into users (email, name) values ($1, $2) returning id", .One},
		{"insert into users (email, name) values ($1, $2), ($3, $4) returning id", .Many},
		{"insert into users (email, name) select email, name from users returning id", .Many},
		{"insert into users (email, name) values ($1, $2) on conflict do nothing returning id", .Optional},
		{"insert into users (email, name) values ($1, $2) on conflict (email) do update set name = $2 returning id", .One},
		{"insert into users (email, name) values ($1, $2) on conflict (email) do update set name = $2 where false returning id", .Optional},
		{"insert into users (email, name) values ($1, $2)", .Count},
		{"update users set name = $1 where id = $2 returning id", .Optional},
		{"update users set name = $1 returning id", .Many},
		{"update users set name = $1 where id = $2", .Count},
		{"delete from users where id = $1 returning id", .Optional},
		{"delete from users returning id", .Many},
		{"delete from users", .Count},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		testing.expectf(t, got.cardinality == c.want, "%s: expected %v, got %v", c.query, c.want, got.cardinality)
	}
}

// The columns of an `update`'s table that its own `where` says aren't NULL, as a `select` with that `where` reads them: what `set ${patch}`
// asks to know a record it merges into is there.
@(test)
what_an_updates_where_says_is_there :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query: string,
		want:  []string,
	}
	cases := []Case {
		{"update users set name = $1", {}},
		{"update users set name = $1 where nick is not null", {"nick"}},
		{"update users set name = $1 where id = $2 and nick is not null and mood = 'good'", {"id", "mood", "nick"}},
		{"update users set name = $1 where (id = $2 and nick is not null) returning nick", {"id", "nick"}},
		// What's written isn't what the `where` says, even where `returning` sees it can't be NULL.
		{"update users set nick = 'x' where id = $1", {"id"}},
		// One side of an `or`, a `not`, and a subquery say nothing of the row.
		{"update users set name = $1 where id = $2 or nick is not null", {}},
		{"update users set name = $1 where not (nick is null)", {}},
		{"update users set name = $1 where id in (select id from users where nick is not null)", {}},
		// Of the table that's changed, and not of another it's joined to.
		{"update users set name = $1 from orders where orders.user_id = users.id and users.nick is not null and orders.note is not null", {"id", "nick"}},
		{"update users u set name = $1 where u.nick is not null", {"nick"}},
		// A `select` says nothing, nor does an `update` in a `with`.
		{"select * from users where nick is not null", {}},
		{"with x as (update users set name = $1 where nick is not null returning id) select id from x", {}},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		names := slice.clone(got.where_not_null)
		slice.sort(names)
		testing.expectf(t, slice.equal(names, c.want), "%s: expected %v, got %v", c.query, c.want, names)
	}
}

@(test)
what_a_statement_can_break :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query: string,
		want:  []string,
	}
	cases := []Case {
		{"select * from users", {}},
		// A serial's own default doesn't conflict; a key that's written can.
		{"insert into users (email, name) values ($1, $2)", {"Unique:users_email_key"}},
		{"insert into users (id, email, name) values ($1, $2, $3)", {"Unique:users_email_key", "Unique:users_pkey"}},
		// A conflict clause handles what it names.
		{"insert into users (email, name) values ($1, $2) on conflict (email) do nothing", {}},
		{"insert into users (id, email, name) values ($1, $2, $3) on conflict (email) do nothing", {"Unique:users_pkey"}},
		{"insert into users (id, email, name) values ($1, $2, $3) on conflict do nothing", {}},
		// A partial index is named by its columns and a `where`, and it can only be broken if nothing handles it.
		{"insert into orders (user_id, note) values ($1, $2) on conflict (note) where note is not null do nothing", {"Foreign_Key:orders_user_id_fkey"}},
		{"insert into orders (user_id, note) values ($1, $2)", {"Unique:one_note", "Foreign_Key:orders_user_id_fkey"}},
		{"insert into orders (user_id, note) values ($1, $2) on conflict (user_id) where note is not null do nothing", {"Unique:one_note", "Foreign_Key:orders_user_id_fkey"}},
		{"insert into users (email, name, age) values ($1, $2, $3)", {"Unique:users_email_key", "Check:users_age_check"}},
		{"insert into orders (user_id) values ($1)", {"Foreign_Key:orders_user_id_fkey"}},
		{"insert into orders (user_id, buyer) values ($1, $2)", {"Foreign_Key:orders_user_id_fkey", "Foreign_Key:orders_buyer_fkey"}},
		// Only what's written matters on an update.
		{"update users set name = $1", {}},
		{"update users set email = $1", {"Unique:users_email_key"}},
		{"update users set age = $1", {"Check:users_age_check"}},
		{"update orders set user_id = $1", {"Foreign_Key:orders_user_id_fkey"}},
		// Something else's restricting key can stop a delete, or a change to what it points at.
		{"delete from users where id = $1", {"Foreign_Key:orders_user_id_fkey"}},
		// `on delete cascade` says nothing of an update, which `buyer` then restricts.
		{"update users set id = $1", {"Unique:users_pkey", "Foreign_Key:orders_user_id_fkey", "Foreign_Key:orders_buyer_fkey"}},
		// A cascade can't.
		{"delete from orders", {}},
		{"delete from lines", {}},
		// A value that might be NULL, going where it can't.
		{"update users set name = nick", {"Not_Null:name"}},
		{"insert into users (email, name) select email, nick from users", {"Unique:users_email_key", "Not_Null:name"}},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		names := make([dynamic]string)
		for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
		slice.sort(names[:])
		want := slice.clone(c.want)
		slice.sort(want)
		testing.expectf(t, slice.equal(names[:], want), "%s: expected %v, got %v", c.query, want, names[:])
	}
}

@(test)
parameters :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query: string,
		want:  string, // type, then ? if it may be NULL, then @ and the column it belongs to
	}
	cases := []Case {
		{"select 1 from users where id = $1", "int8@public.users.id"},
		{"select 1 from users where nick = $1", "text@public.users.nick"},
		// Comparing with NULL is never true, so a parameter can't be NULL there, even for a nullable column.
		{"select 1 from users where age > $1", "int4@public.users.age"},
		{"select 1 from users where $1 is null", ""},
		{"select 1 from users where $1::text is null", "text?"},
		{"select 1 from users where nick is not distinct from $1", "text?@public.users.nick"},
		{"select coalesce($1, nick) from users", "text?"},
		{"select 1 from users where $1 is null or name = $1", "text?@public.users.name"},
		{"insert into users (email, name, nick) values ($1, $2, $3)", "email@public.users.email,text@public.users.name,text?@public.users.nick"},
		{"update users set nick = $1, name = $2", "text?@public.users.nick,text@public.users.name"},
		// A key of a `jsonb` column is written one at a time, as JSON.
		{"update profiles set doc['city'] = $1, doc['address']['line'] = $2", "jsonb?,jsonb?"},
		{"select 1 from users where id = any($1)", "_int8@public.users.id"},
		{"select 1 from users where mood = $1", "mood@public.users.mood"},
		{"select name from users limit $1 offset $2", "int8,int8"},
		{"select 1 from orders where user_id = $1 and note like $2", "int8@public.orders.user_id,text"},
	}
	for c in cases {
		got := analyze(cat, c.query)
		if c.want == "" {
			testing.expectf(t, len(got.errors) > 0, "%s: should say a parameter's type isn't known", c.query)
			continue
		}
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		parts := make([dynamic]string)
		for p in got.params {
			append(&parts, fmt.aprintf("%s%s%s%s", p.type, p.nullable ? "?" : "", p.origin != "" ? "@" : "", p.origin))
		}
		text := strings.join(parts[:], ",")
		testing.expectf(t, text == c.want, "%s: expected %s, got %s", c.query, c.want, text)
	}
}

// A column that a group doesn't pin down is refused where it's read, as PostgreSQL would when the query is prepared. Each of these was run against a
// PostgreSQL 17 with this schema: it refused every one of the first list with `42803`, and took every one of the second.
@(test)
a_column_has_to_be_grouped_or_aggregated :: proc(t: ^testing.T) {
	cat := catalog()
	refused := []struct {
		query, column: string,
	}{
		{"select name, count(*) from users", "name"},
		{"select name, age, count(*) from users group by name", "age"},
		{"select name from users group by name having age > 1", "age"},
		{"select name from users group by name order by age", "age"},
		{"select u.name, count(*) from users u join orders o on o.user_id = u.id group by o.id", "u.name"},
		{"select lower(name), nick from users group by lower(name)", "nick"},
		{"select lower(name), name from users group by lower(name)", "name"},
		{"select name, row_number() over (order by age) from users group by name", "age"},
		{"select sku, count(*) from lines group by order_id", "sku"},
		{"select name || nick, count(*) from users group by name", "nick"},
		{"select max(age) from users order by name", "name"},
		{"select name from users having count(*) > 1", "name"},
		// Only a primary key that isn't deferrable pins the rest of a row down: not one that's deferrable, nor a unique key, NULL or not.
		{"select id, name from held group by id", "name"},
		{"select code, name from held group by code", "name"},
		{"select email, name from users group by email", "name"},
		// `using`'s merged column is the left side's in an inner or left join, the right side's in a right join, and `coalesce` of the two in a
		// full join, and a side whose type it changes is an expression. PostgreSQL 18 refused each of these.
		{"select orders.note, count(*) from users join orders using (id) group by id", "orders.note"},
		{"select orders.id, count(*) from users join orders using (id) group by id", "orders.id"},
		{"select id, count(*) from users join orders using (id) group by orders.id", "id"},
		{"select users.name, count(*) from users full join orders using (id) group by id", "users.name"},
		{"select users.id, count(*) from users full join orders using (id) group by id", "users.id"},
		{"select id, count(*) from users full join orders using (id) group by users.id", "id"},
		{"select profiles.id, count(*) from profiles join users using (id) group by id", "profiles.id"},
		{"select id, count(*) from profiles join users using (id) group by profiles.id", "id"},
		{"select profiles.doc, count(*) from profiles left join users using (id) group by id", "profiles.doc"},
	}
	for c in refused {
		got := analyze(cat, c.query)
		if !testing.expectf(t, len(got.errors) == 1, "%s: expected one error, got %v", c.query, got.errors) do continue
		testing.expectf(t, strings.has_prefix(got.errors[0].message, fmt.tprintf("`%s` ", c.column)) && got.errors[0].offset >= 0 && got.errors[0].help != "", "%s: expected `%s` to be refused where it's read, with help, got %v", c.query, c.column, got.errors[0])
	}
	taken := []string {
		"select name, count(*) from users group by name",
		"select u.name, u.nick, count(o.id) from users u join orders o on o.user_id = u.id group by u.id",
		"select lower(name), count(*) from users group by lower(name)",
		"select lower(u.name), count(*) from users u group by lower(name)",
		"select lower(u.name) as n, count(*) from users u group by n",
		"select lower(name), count(*) from users group by 1",
		"select name, max(age) from users group by name having max(age) > 1 order by max(age)",
		"select name, (select count(*) from orders o where o.user_id = users.id) from users",
		"select count(*), (select max(o.id) from orders o) from users",
		"select name, count(*) over () from users",
		"select name, sum(count(*)) over () from users group by name",
		"select name, count(*) filter (where age > 1) from users group by name",
		"select order_id, sku, qty from lines group by order_id, sku",
		"select upper(name) || '!', count(*) from users group by upper(name)",
		"select name as n, count(*) from users group by name order by n",
		"select o.user_id, count(*) from orders o group by o.user_id order by o.user_id",
		"select name, coalesce(max(age), 0) from users group by 1",
		"select percentile_cont(0.5) within group (order by age) from users",
		"select string_agg(name, ',' order by age) from users",
		"select count(distinct name) from users",
		"select case when count(*) > 1 then 'many' else max(name) end from users",
		"select id, count(*) from users join orders using (id) group by id",
		"select users.name, count(*) from users join orders using (id) group by id",
		"select u.*, count(o.id) from users u left join orders o on o.user_id = u.id group by u.id",
		"select name::varchar, count(*) from users group by name",
		"select age + 1, count(*) from users group by age + 1",
		"select name, age from users group by name, age order by age",
		"select x.name, count(*) from (select name from users) x group by x.name",
		"select name, count(*) from users group by rollup (name)",
		"select (select u.name) from users u group by u.name",
		"select h.id, h.name, count(*) from held h group by h.id, h.name",
		"select orders.note, count(*) from users right join orders using (id) group by id",
		"select id, count(*) from users full join orders using (id) group by users.id, orders.id",
		"select coalesce(users.id, orders.id), count(*) from users full join orders using (id) group by id",
		"select users.name, count(*) from users join orders using (id) join users u2 using (id) group by id",
		"select id, count(*) from profiles join users using (id) group by users.id",
		"select id, count(*) from profiles left join users using (id) group by profiles.id",
	}
	for query in taken {
		got := analyze(cat, query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors)
	}
}

// More of what PostgreSQL only says when a query is prepared, said here. As above, a PostgreSQL 17 refused each of the first list, and took each of the second.
@(test)
what_a_server_would_refuse_when_preparing :: proc(t: ^testing.T) {
	cat := catalog()
	refused := []struct {
		query, says: string,
	}{
		{"select name from users where count(*) > 1", "an aggregate can't be in `where`"},
		{"select count(*) from users where count(*) > 1", "an aggregate can't be in `where`"},
		{"select u.id from users u join orders o on max(o.id) = u.id", "an aggregate can't be in a join's `on`"},
		{"select name from users group by count(*)", "an aggregate can't be in `group by`"},
		{"update users set age = count(*)", "an aggregate can't be in an `update`"},
		{"update users set age = 1 where count(*) > 1", "an aggregate can't be in `where`"},
		{"delete from users where count(*) > 0", "an aggregate can't be in `where`"},
		{"delete from users returning count(*)", "an aggregate can't be in a `delete`"},
		{"select max(count(*)) from users", "`count` is inside another aggregate"},
		{"select count(*) filter (where count(*) > 1) from users", "`count` is inside another aggregate"},
		{"select sum(row_number() over ()) from users", "`row_number` is a window function inside an aggregate"},
		{"select name from users where row_number() over () = 1", "a window function can't be in `where`"},
		{"select name from users group by name having row_number() over () = 1", "a window function can't be in `having`"},
		{"select name from users group by row_number() over ()", "a window function can't be in `group by`"},
		{"select row_number() from users", "`row_number` is a window function, and has no `over`"},
		{"select lag(name) from users", "`lag` is a window function, and has no `over`"},
		{"select id from users where name", "`where` takes a condition, and this is `text`"},
		{"select id from users where age", "`where` takes a condition, and this is `int4`"},
		{"select u.id from users u join orders o on o.user_id", "a join's `on` takes a condition, and this is `int8`"},
		{"select name from users group by name having max(age)", "`having` takes a condition, and this is `int4`"},
		{"update users set age = 1 where age + 1", "`where` takes a condition, and this is `int4`"},
		{"select id from users having id > 1", "`id` is read beside an aggregate"},
		{"select 1 from users order by 3", "there's no column 3: this selects 1"},
		{"select name from users group by 5", "there's no column 5: this selects 1"},
		{"select name from users order by 0", "there's no column 0: this selects 1"},
		{"select distinct name from users order by age", "with `distinct`, what it's ordered by has to be selected"},
		{"select distinct lower(name) from users order by name", "with `distinct`, what it's ordered by has to be selected"},
		{"select distinct on (name) id from users order by id", "`distinct on` keeps the first row of each"},
		{"select distinct on (name, nick) id from users order by name, id", "`distinct on` keeps the first row of each"},
		{"select name from users where id in (select id, note from orders)", "this subquery gives 2 columns, to compare with 1"},
		{"select name from users where (id, name) in (select id from orders)", "this subquery gives 1 columns, to compare with 2"},
		{"update users set age = 1, age = 2", "`age` is set twice"},
		{"select u.id from users u join orders u on true", "`u` names two tables in this query"},
		{"select 1 from users, users", "`users` names two tables in this query"},
		{"select 1 from users u, orders o, lines u", "`u` names two tables in this query"},
		{"select 1 from users u join (select 1 as n) u on true", "`u` names two tables in this query"},
		{"with u as (select 1 as n) select 1 from u, u", "`u` names two tables in this query"},
		{"update users set age = 1 from users", "`users` names two tables in this query"},
		{"update users u set age = 1 from orders u", "`u` names two tables in this query"},
		{"delete from users using users", "`users` names two tables in this query"},
		{"merge into users u using orders u on true when matched then delete", "`u` names two tables in this query"},
		{"select row_number() over w from users", "there's no window named `w`"},
		{"select row_number() over (w order by id) from users", "there's no window named `w`"},
		{"select row_number() over w from users window v as (order by id)", "there's no window named `w`"},
		{"select row_number() over w from users window w as (v order by id)", "there's no window named `v`"},
		{"select row_number() over w from users window w as (v), v as (order by id)", "there's no window named `v`"},
		{"select (select row_number() over w) from users window w as (order by id)", "there's no window named `w`"},
		{"select row_number() over w from users window w as (order by nope)", "there's no column named `nope` here"},
		{"select id from users limit age", "`limit` can't read a column"},
		{"select id from users limit users.age", "`limit` can't read a column"},
		{"select id from users u limit u.age + 1", "`limit` can't read a column"},
		{"select id from users offset age", "`offset` can't read a column"},
		{"select id from users limit 1 offset id", "`offset` can't read a column"},
		// A deferrable key or exclusion constraint isn't one `on conflict` can be about, and with no key named, every one is.
		{"insert into held (id, name, ref) values ($1, $2, $3) on conflict (id) do nothing", "`held_pkey` is `deferrable`"},
		{"insert into held (id, name, ref) values ($1, $2, $3) on conflict (ref) do update set name = $2", "`held_ref_key` is `deferrable`"},
		{"insert into held (id, name, ref) values ($1, $2, $3) on conflict on constraint held_pkey do nothing", "`held_pkey` is `deferrable`"},
		{"insert into held (id, name, ref) values ($1, $2, $3) on conflict do nothing", "`on conflict` without a key is about every key of `held`"},
		{"insert into spans (id, during) values ($1, $2) on conflict do nothing", "`on conflict` without a key is about every key of `spans`"},
		{"insert into spans (id, during) values ($1, $2) on conflict on constraint spans_during_excl do nothing", "`spans_during_excl` is `deferrable`"},
	}
	for c in refused {
		got := analyze(cat, c.query)
		if !testing.expectf(t, len(got.errors) == 1, "%s: expected one error, got %v", c.query, got.errors) do continue
		testing.expectf(t, strings.has_prefix(got.errors[0].message, c.says) && got.errors[0].help != "", "%s: expected %q, with help, got %v", c.query, c.says, got.errors[0])
	}
	taken := []string {
		"select name from users group by name having count(*) > 1",
		"select name, row_number() over (order by id) from users order by row_number() over (order by id)",
		"select sum(count(*)) over () from users",
		"select id from users where age > 1 and nick is not null",
		"insert into held (id, name, ref, code) values ($1, $2, $3, $4) on conflict (code) do nothing",
		"insert into spans (id, during) values ($1, $2) on conflict (id) do nothing",
		"select id from users where exists (select 1 from orders o where o.user_id = users.id)",
		"select id from users where id in (select user_id from orders)",
		"select id from users where (id, name) in (select id, note from orders)",
		"select id from users where id > (select count(*) from orders)",
		"select id from users where (select count(*) from orders o where o.user_id = users.id) > 1",
		"select id from users where $1",
		"select id from users where 'true'",
		"select id from users where null",
		"select id from users where true",
		"select id from users where name like 'a%' or name ~ 'b'",
		"select id from users where age between 1 and 2",
		"select id from users where name = any($1)",
		"select id from users where coalesce(age > 1, false)",
		"select id from users where case when age > 1 then true else false end",
		"select id from users where not (age > 1)",
		"select id from users where age is distinct from 1",
		"select id from profiles where doc ? 'a'",
		"select id from profiles where doc @> '{}'",
		"select id from profiles where (doc ->> 'on')::boolean",
		"select id from profiles where jsonb_path_exists(doc, '$.a')",
		"select u.id from users u join orders o on o.user_id = u.id and o.note is not null",
		"select u.id from users u left join orders o on true",
		"select distinct name from users order by name",
		"select distinct name as n from users order by name",
		"select distinct name as n from users order by n",
		"select distinct name, age from users order by 2, 1",
		"select distinct lower(name) from users order by lower(name)",
		"select distinct * from users order by age",
		"select distinct on (name) id, name from users order by name, id desc",
		"select distinct on (name, nick) id from users order by nick, name, id",
		"select distinct on (name) id from users",
		"select distinct on (lower(name)) id from users order by lower(name), id",
		"select name, age from users order by 2, 1",
		"update users set age = (select count(*) from orders)",
		"update users set age = 1 where id in (select max(user_id) from orders)",
		"update users set (name, nick) = ('a', 'b')",
		"delete from users where id = (select max(user_id) from orders)",
		"insert into users (email, name) select max(email), max(name) from users",
		"select count(*) filter (where age > 1) from users",
		"select max(age) from users having max(age) > 1",
		"select name from users u where u.id = 1 and (select max(o.id) from orders o) > 1",
		"select 1 from users u join users v on v.id = u.id",
		"select 1 from users u, (select 1 from users u) v",
		"select (select 1 from orders u limit 1) from users u",
		"select 1 from users u where exists (select 1 from users u)",
		"update users set age = 1 from users u where u.id = users.id",
		"delete from users using users u where u.id = users.id",
		"select row_number() over w from users window w as (order by id)",
		"select row_number() over (w order by id) from users window w as (partition by name)",
		"select row_number() over w, rank() over v from users window v as (partition by name), w as (v order by id)",
		"select row_number() over (order by id) from users",
		"select name, row_number() over w from users group by name window w as (order by name)",
		"select id from users limit $1 offset $2",
		"select id from users limit (select count(*) from orders)",
		"select id from users limit (select age from users u where u.id = 1)",
		"select id, (select o.id from orders o limit u.age) from users u",
		"select id from users limit 1 + 2",
		"select id from users limit all",
	}
	for query in taken {
		got := analyze(cat, query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors)
	}
	// The one a server refuses that's let by: a `set` that takes changes is checked with every assignment it could send, of which it sends one for a column.
	twice := analyze(cat, "update users set nick = $1, nick = $2")
	testing.expectf(t, len(twice.errors) == 0, "two parameters for one column are a change's, and are let by: %v", twice.errors)
	mixed := analyze(cat, "update users set nick = $1, nick = 'x'")
	testing.expectf(t, len(mixed.errors) == 1, "a parameter and a value for one column is refused: %v", mixed.errors)
}

// `merge`: each branch is typed as the statement it is, the whole can break what any branch can, and it returns a row for each one written. A PostgreSQL 17 took each of
// the first list when preparing. Of the second it refuses four then, and leaves a column that isn't given and an `on` that isn't a condition until it runs, and it
// writes through a view, which nothing here does yet.
@(test)
merge_is_what_its_branches_are :: proc(t: ^testing.T) {
	cat := catalog()
	cases := []struct {
		query, params, columns: string,
		card:                   Cardinality,
		kinds:                  bit_set[Violation_Kind],
	}{
		{"merge into users u using (values ($1::text, $2::text)) as s (email, name) on u.email = s.email when matched then update set name = s.name when not matched then insert (email, name) values (s.email, s.name)", "text,text", "", .Count, {.Unique}},
		{"merge into users u using orders o on o.user_id = u.id when matched and o.note is null then delete when matched then update set nick = o.note", "", "", .Count, {.Foreign_Key}},
		{"merge into users u using (select $1::text as email) s on u.email = s.email when not matched then insert (email, name, age) values (s.email, $2, $3) when matched then do nothing", "text,text,int4?", "", .Count, {.Unique, .Check}},
		{"merge into orders o using users u on o.user_id = u.id when not matched by source then delete when matched then update set note = u.nick returning o.id, u.name, merge_action()", "", "id:int8 name:text? merge_action:text", .Many, {.Unique}},
		{"merge into lines l using (select $1::bigint as order_id, $2::text as sku, $3::int as qty) s on l.order_id = s.order_id and l.sku = s.sku when matched then update set qty = l.qty + s.qty when not matched then insert values (s.order_id, s.sku, s.qty)", "int8,text,int4", "", .Count, {.Unique, .Foreign_Key}},
		{"with gone as (select id from users where age > $1) merge into orders o using gone g on o.buyer = g.id when matched then update set buyer = null", "int4", "", .Count, {.Foreign_Key}},
	}
	for c in cases {
		got := analyze(cat, c.query)
		if !testing.expectf(t, len(got.errors) == 0 && got.kind == .Merge, "%s: %v", c.query, got.errors) do continue
		params := make([dynamic]string, context.temp_allocator)
		for p in got.params do append(&params, fmt.tprintf("%s%s", p.type, p.nullable ? "?" : ""))
		columns := make([dynamic]string, context.temp_allocator)
		for column in got.columns do append(&columns, fmt.tprintf("%s:%s%s", column.name, column.type, column.nullable ? "?" : ""))
		testing.expectf(t, strings.join(params[:], ",") == c.params, "%s: parameters are %s, not %s", c.query, strings.join(params[:], ","), c.params)
		testing.expectf(t, strings.join(columns[:], " ") == c.columns, "%s: columns are %s, not %s", c.query, strings.join(columns[:], " "), c.columns)
		testing.expectf(t, got.cardinality == c.card, "%s: %v rows, not %v", c.query, got.cardinality, c.card)
		testing.expectf(t, violation_kinds(got) == c.kinds, "%s: can break %v, not %v", c.query, violation_kinds(got), c.kinds)
	}
	refused := []struct {
		query, says: string,
	}{
		{"merge into users u using orders o on o.user_id = u.id when matched then update set nmae = o.note", "`users` has no column named `nmae`"},
		{"merge into users u using orders o on o.user_id = u.id when not matched then insert (email) values (o.note)", "`users.name` can't be NULL and has no default"},
		{"merge into users u using orders o on o.user_id when matched then delete", "a `merge`'s `on` takes a condition, and this is `int8`"},
		{"merge into users u using orders o on o.user_id = u.id when matched and o.note then delete", "a `when`'s `and` takes a condition, and this is `text`"},
		{"merge into users u using orders o on o.user_id = u.id when matched then update set age = count(*)", "an aggregate can't be in a `merge`"},
		{"merge into users u using orders o on o.user_id = u.id when not matched then insert (email, name) values (o.note)", "1 value for 2 columns"},
		{"merge into named n using orders o on o.id = n.id when matched then delete", "`named` is a view"},
	}
	for c in refused {
		got := analyze(cat, c.query)
		if !testing.expectf(t, len(got.errors) >= 1, "%s: expected an error", c.query) do continue
		testing.expectf(t, strings.has_prefix(got.errors[0].message, c.says), "%s: expected %q, got %v", c.query, c.says, got.errors)
	}
}

@(test)
nullability :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query: string,
		want:  string, // ? per nullable column, ! otherwise
	}
	cases := []Case {
		{"select id, nick from users", "!?"},
		{"select nick from users where nick is not null", "!"},
		{"select nick from users where nick = 'a'", "!"},
		{"select nick from users where nick = 'a' or id = 1", "?"},
		{"select age from users where age > 1 and nick is null", "!"},
		// An outer join empties the far side.
		{"select o.id, u.id from orders o left join users u on u.id = o.buyer", "!?"},
		// A `where` on it takes that back, for the whole row if the column can't otherwise be NULL.
		{"select u.id, u.nick from orders o left join users u on u.id = o.buyer where u.id = 1", "!?"},
		{"select u.nick, u.id from orders o left join users u on u.id = o.buyer where u.nick = 'a'", "!?"},
		// `on` in a left join doesn't filter rows.
		{"select u.id from orders o left join users u on u.id = o.buyer and u.nick is not null", "?"},
		// But where the far side is there, the `on` found it, so what the `on` says holds.
		{"select o.buyer, u.nick from orders o left join users u on u.id = o.buyer and u.nick is not null where u.id is not null", "!!"},
		{"select o.buyer, u.nick from orders o left join users u on u.id = o.buyer and u.nick is not null", "??"},
		{"select o.buyer from orders o left join users u on u.id = o.buyer where u.nick = 'a'", "?"},
		{"select u.buyer from users left join orders u on u.id = users.id where u.id = 1", "?"},
		{"select users.nick from orders o right join users on users.id = o.buyer and users.nick <> '' where o.id is not null", "!"},
		{"select o.buyer, u.nick from orders o left join (users u join lines l on l.sku = u.nick) on u.id = o.buyer where l.qty > 0", "!!"},
		{"select o.buyer from orders o left join (users u left join lines l on l.sku = u.nick) on u.id = o.buyer where l.qty > 0", "!"},
		{"select o.buyer from orders o left join (users u left join lines l on l.sku = u.nick) on u.id = o.buyer where u.id > 0", "!"},
		{"select u.nick from orders o left join (users u left join lines l on l.sku = u.nick) on u.id = o.buyer where u.id > 0", "?"},
		{"select o.note from orders o full join users u on u.nick = o.note where u.id > 0", "?"},
		{"select u.id from orders o join users u on u.id = o.buyer", "!"},
		// A full join's merged column is whichever side has a row, so what's said of it is said of neither side, nor is the other side there.
		{"select id, users.id, orders.id, name, note from users full join orders using (id)", "?????"},
		{"select id, users.id, orders.id, name from users full join orders using (id) where id is not null", "!???"},
		{"select id, name from users full join orders using (id) where id = 1", "!?"},
		{"select id, users.id from users left join orders using (id) where id is not null", "!!"},
		{"select o.buyer from orders o join users u on u.id = o.buyer", "!"},
		// A subquery in `where` says nothing about the outer query's rows.
		{"select nick from users u where exists (select 1 from orders where note = u.nick)", "?"},
		{"select count(*), max(id), sum(age) from users", "!??"},
		{"select max(id), max(age) from users group by name", "!?"},
		{"select max(id) filter (where id > 1) from users group by name", "?"},
		{"select coalesce(nick, 'x'), coalesce(nick, name), coalesce(nick, nick) from users", "!!?"},
		{"select case when id > 1 then 1 end, case when id > 1 then 1 else 2 end, nullif(id, 1) from users", "?!?"},
		{"select (select count(*) from orders), (select max(id) from orders), (select id from orders limit 1) from users", "!??"},
		{"select name || 'x', nick || 'x', upper(name), upper(nick) from users", "!?!?"},
		{"select exists (select 1 from orders), array(select id from orders) from users", "!!"},
		{"select id from named", "!"},
		{"select nick from named", "?"},
		{"select e.x from users, lateral (select nick as x) e where e.x is not null", "!"},
		{"with c as (select nick from users) select nick from c", "?"},
		{"select name from users group by rollup (name)", "?"},
		{"select row_number() over (), rank() over (), lag(id) over (), sum(id) over () from users", "!!??"},
		// `returning` sees what was written.
		{"update users set nick = upper(name) returning nick", "!"},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		b := strings.builder_make()
		for column in got.columns do strings.write_byte(&b, column.nullable ? '?' : '!')
		testing.expectf(t, strings.to_string(b) == c.want, "%s: expected %s, got %s", c.query, c.want, strings.to_string(b))
	}
}

// A rename is what the server keeps a foreign key by, so one to a renamed table or column still refers to it, and `sloppy sql verify` found this wasn't so.
@(test)
renames_carry_foreign_keys :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table people (id serial primary key, name text);
		create table pets (id serial primary key, owner int references people (id));
		alter table people rename to users;
		alter table users rename column id to user_id;
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	fk := cat.relations["public.pets"].foreign_keys[0]
	testing.expect_value(t, fk.target, "public.users")
	testing.expect_value(t, fk.targets[0], "user_id")
}

// A table in a schema of its own is a table like any other, kept apart from one of the same name elsewhere, and found only by
// its whole name.
@(test)
tables_are_kept_by_their_schema :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create schema billing;
		create table users (id bigint primary key, name text not null);
		create table billing.users (id bigint primary key references users (id), vat text);
		create table billing.invoices (id bigint primary key, user_id bigint not null references billing.users (id), cents int not null);
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	joined := analyze(cat, "select u.name, b.vat from users u join billing.users b on b.id = u.id")
	testing.expectf(t, len(joined.errors) == 0 && len(joined.columns) == 2 && !joined.columns[0].nullable && joined.columns[1].nullable, "%v %v", joined.errors, joined.columns)
	for c in ([]struct {
		query, want: string,
	}{{"select cents from invoices", "there's no table named `invoices`"}, {"select cents from other.invoices", "there's no table named `other.invoices`"}, {"update billing.invoice set cents = 1", "there's no table named `billing.invoice`"}}) {
		got := analyze(cat, c.query)
		if !testing.expectf(t, len(got.errors) == 1, "%s: %v", c.query, got.errors) do continue
		testing.expect_value(t, got.errors[0].message, c.want)
	}
}

// What PostgreSQL would only say when the migration runs: a table in a schema nothing made. And what it wouldn't say at all,
// that a `set search_path` puts what's made after it somewhere this doesn't look.
@(test)
a_schema_that_isnt_there_and_a_path_that_isnt_followed :: proc(t: ^testing.T) {
	for c in ([]struct {
		schema, want: string,
	} {
		{"create table billing.invoices (id bigint primary key);", "there's no schema named `billing`"},
		{"create schema billing; create table billing.invoices (id bigint primary key);", ""},
		{"create schema billing; alter schema billing rename to money; create table money.invoices (id bigint primary key);", ""},
		{"create schema authorization someone; create table someone.notes (id bigint primary key);", ""},
		{"create table public.a (id bigint primary key); create temp table b (id int); create table pg_temp.c (id int);", ""},
		{"create schema billing; set search_path to billing, public; create table invoices (id bigint primary key);", "a schema's `set search_path` isn't followed, so what's made after it would be taken for `public`'s and not `billing`'s"},
		{"set search_path = billing;", "a schema's `set search_path` isn't followed, so what's made after it would be taken for `public`'s and not `billing`'s"},
		{`set search_path to "$user", public; set search_path = ''; set statement_timeout = 0; create table a (id int);`, ""},
	}) {
		errors := apply_schema(load_builtin(.Postgres), c.schema)
		if c.want == "" {
			testing.expectf(t, len(errors) == 0, "%s: %v", c.schema, errors)
			continue
		}
		if !testing.expectf(t, len(errors) == 1, "%s: %v", c.schema, errors) do continue
		testing.expect_value(t, errors[0].message, c.want)
		testing.expectf(t, errors[0].offset >= 0, "%s: the error has no place", c.schema)
	}
	// SQLite's are the files it has attached, which a schema doesn't say.
	testing.expect_value(t, len(apply_schema(load_builtin(.SQLite), "create table main.users (id integer primary key); create table aux.notes (id integer primary key);")), 0)
}

@(private = "file")
shape_text :: proc(s: ^Json_Shape) -> string {
	if s == nil do return "unknown"
	switch s.kind {
	case .Value:
		return s.type
	case .List:
		return fmt.aprintf("[%s%s]", shape_text(s.element), s.element_nullable ? "?" : "")
	case .Map:
		return fmt.aprintf("map[%s%s]", shape_text(s.element), s.element_nullable ? "?" : "")
	case .Tuple:
		b := strings.builder_make()
		strings.write_byte(&b, '(')
		for f, i in s.fields {
			if i > 0 do strings.write_byte(&b, ' ')
			fmt.sbprintf(&b, "%s%s", shape_text(f.shape), f.nullable ? "?" : "")
		}
		strings.write_byte(&b, ')')
		return strings.to_string(b)
	case .Object:
		b := strings.builder_make()
		strings.write_byte(&b, '{')
		for f, i in s.fields {
			if i > 0 do strings.write_byte(&b, ' ')
			fmt.sbprintf(&b, "%s%s:%s", f.name, f.nullable ? "?" : "", shape_text(f.shape))
		}
		strings.write_byte(&b, '}')
		return strings.to_string(b)
	}
	return ""
}

// What's said about JSON has to be true of what the server sends, so anything that can't be followed is nothing at all rather than a guess.
@(test)
json_shapes :: proc(t: ^testing.T) {
	cat := catalog()
	Case :: struct {
		query, want: string,
	}
	cases := []Case {
		{"select json_build_object('a', u.name, 'b', u.nick) from users u", "{a:text b?:text}"},
		{"select jsonb_build_object('a', json_build_object('b', u.id)) from users u", "{a:{b:int8}}"},
		{"select json_agg(u.nick) from users u", "[text?]"},
		{"select json_agg(json_build_object('a', u.id)) from users u", "[{a:int8}]"},
		{"select row_to_json(l) from lines l", "{order_id:int8 sku:text qty:int4}"},
		{"select json_agg(l) from lines l", "[{order_id:int8 sku:text qty:int4}]"},
		{"select to_jsonb(x) from (select u.nick as n from users u) x", "{n?:text}"},
		// An outer join can make the whole row NULL, which is said of the row and not of each of its columns.
		{"select json_agg(l) from orders o left join lines l on l.order_id = o.id", "[{order_id:int8 sku:text qty:int4}?]"},
		// An array is a list once it's in JSON.
		{"select json_build_object('a', array[1, 2])", "{a:[int4]}"},
		// A parameter is what its cast says.
		{"select json_build_object('a', $1::bigint)", "{a?:int8}"},
		// It's the same through what a query is made of.
		{"select x.j from (select json_build_object('a', 1) as j) x", "{a:int4}"},
		{"with c as (select json_agg(u.id) as j from users u) select j from c", "[int8]"},
		{"select (select json_agg(l.sku) from lines l where l.order_id = o.id) from orders o", "[text]"},
		{"select coalesce(json_agg(u.id), '[]') from users u", "[int8]"},
		{"select coalesce(json_agg(u.id), '[]'::json) from users u", "[int8]"},
		{"select coalesce(jsonb_agg(u.id), '[]'::jsonb) from users u", "[int8]"},
		{"select json_build_object('a', 1) union all select json_build_object('a', 2)", "{a:int4}"},
		// The ways of giving one of several, where each has to be the same.
		{"select case when u.id > 0 then json_agg(u.name) else '[]'::json end from users u group by u.id", "[text]"},
		{"select case when u.id > 0 then json_build_object('a', 1) end from users u", "{a:int4}"},
		{"select case when u.id > 0 then json_build_object('a', 1) else null end from users u", "{a:int4}"},
		{"select case when u.id > 0 then json_build_object('a', 1) else json_build_object('a', 2) end from users u", "{a:int4}"},
		{"select case when u.id > 0 then json_build_object('a', 1) else json_build_object('b', 1) end from users u", "unknown"},
		// The same structure, from different places: nullable if either is, and the order of the keys doesn't matter.
		{"select case when u.id > 0 then json_build_object('a', u.name) else json_build_object('a', 'x') end from users u", "{a:text}"},
		{"select case when u.id > 0 then json_build_object('a', u.nick, 'b', 1) else json_build_object('b', 2, 'a', 'x') end from users u", "{a?:text b:int4}"},
		{"select json_build_object('a', u.nick) from users u union all select json_build_object('a', 'x')", "{a?:text}"},
		{"select case when u.id > 0 then json_build_object('a', 1) else '{}'::json end from users u", "unknown"},
		// A map's keys are data, so its values are all that's known.
		{"select json_object_agg(u.name, u.nick) from users u", "map[text?]"},
		{"select json_object_agg_strict(u.name, u.nick) from users u", "map[text]"},
		{"select coalesce(jsonb_object_agg(u.name, u.id), '{}'::jsonb) from users u", "map[int8]"},
		{"select json_object_agg(u.name, json_build_object('a', u.id)) from users u", "map[{a:int8}]"},
		{"select coalesce(json_object_agg(u.name, u.id), '[]'::json) from users u", "unknown"},
		// An array the query writes out is a tuple, of 2 to 8.
		{"select json_build_array(u.id, u.nick) from users u", "(int8 text?)"},
		{"select jsonb_build_array(1, json_build_array('a', 2))", "(int4 (text int4))"},
		{"select json_build_array(u.id) from users u", "[int8]"},
		{"select json_build_array(1, 2, 3, 4, 5, 6, 7, 8)", "(int4 int4 int4 int4 int4 int4 int4 int4)"},
		{"select json_build_array(1, 2, 3, 4, 5, 6, 7, 8, 9)", "unknown"},
		{"select json_build_array()", "unknown"},
		// A view is its query, and a materialized view holds what its query gave. A table made from a query can have anything put in it afterwards.
		{"select card from carded", "{n:text}"},
		{"select ids from carded", "[int8]"},
		{"select json_agg(c.card) from carded c", "[{n:text}]"},
		{"select row_to_json(c) from (select card from carded) c", "{card:{n:text}}"},
		{"select card from kept", "{n:int4}"},
		{"select card from copied", "unknown"},
		// What can't be said by a type stays `json`.
		{"select json_agg(u.id)::jsonb from users u", "unknown"},
		{"select json_agg(u.id)::text from users u", "unknown"},
		{"select json_build_object(u.name, 1) from users u", "unknown"},
		{"select json_build_object('a b', 1)", "unknown"},
		{"select json_build_object('a', 1, 'a', 2)", "unknown"},
		{"select json_build_object('a', 1) union all select json_build_object('b', 2)", "unknown"},
		{"select coalesce(json_build_object('a', 1), '[]')", "unknown"},
		{"select coalesce(json_build_object('a', 1), json_build_object('b', 1))", "unknown"},
		{"select json_agg(u.id) over () from users u", "unknown"},
		{"select '[1]'::json", "unknown"},
		{"select '[]'::json", "unknown"},
	}
	for c in cases {
		result := analyze(cat, c.query)
		if !testing.expectf(t, len(result.errors) == 0 && len(result.columns) == 1, "%s: %v", c.query, result.errors) do continue
		testing.expect_value(t, shape_text(result.columns[0].shape), c.want)
	}
}

// A domain over a composite is the composite with a check, so its fields are read as the composite's are.
@(test)
a_domain_over_a_composite_has_its_fields :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create type money_t as (amount numeric(19, 4), currency char(3));
create domain money_d as money_t check ((value).amount is not null and (value).currency is not null);
create table priced (id int primary key, plain money_t, checked money_d not null);
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	cases := []struct {
		query, want: string,
	} {
		{"select (plain).amount from priced", "numeric?"},
		{"select (checked).amount from priced", "numeric?"},
		{"select (checked).currency from priced", "bpchar?"},
		{"select (checked).* from priced", "numeric? bpchar?"},
	}
	for c in cases {
		result := analyze(cat, c.query)
		if !testing.expectf(t, len(result.errors) == 0, "%s: %v", c.query, result.errors) do continue
		got := make([dynamic]string, context.temp_allocator)
		for column in result.columns do append(&got, fmt.tprintf("%s%s", column.type, column.nullable ? "?" : ""))
		testing.expectf(t, strings.join(got[:], " ") == c.want, "%s: %v", c.query, got)
	}
	result := analyze(cat, "select (checked).note from priced")
	testing.expectf(t, len(result.errors) == 1 && strings.contains(result.errors[0].message, "has no field named `note`"), "%v", result.errors)
}

// How many characters a column holds, as `sloppy check` asks when a `column` line binds it to a type with a rule: a `varchar(n)` or `char(n)`'s n as
// the schema has it after every migration, through domains, and nothing for `varchar`, `text` or `bpchar` written as they are, which hold any length.
@(test)
a_columns_length_is_kept_through_migrations :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create domain five as varchar(5);
		create domain also_five as five;
		create table people (id int primary key, a varchar(50), b char(3), c char, d bpchar, e varchar, f text, g also_five, h varchar(10), i varchar(10), j character varying(7));
		alter table people alter column a type varchar(200);
		alter table people alter column h type text;
		alter table people rename column i to renamed;
		alter table people add column k varchar(4);
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	people := cat.relations["public.people"]
	for want in ([]struct {
		column: string,
		length: int,
	}{{"a", 200}, {"b", 3}, {"c", 1}, {"d", 0}, {"e", 0}, {"f", 0}, {"g", 5}, {"h", 0}, {"renamed", 10}, {"j", 7}, {"k", 4}, {"id", 0}}) {
		column := find_column(people, want.column)
		if !testing.expectf(t, column != nil, "no column %s", want.column) do continue
		testing.expectf(t, char_limit(cat, column) == want.length, "%s holds %d characters, and %d was wanted", want.column, char_limit(cat, column), want.length)
	}
}

// `create table if not exists` for a table that's there is passed over, as PostgreSQL passes over it: the table keeps its columns and their types.
@(test)
create_table_if_not_exists_keeps_the_table_there :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table notes (id int primary key, body text, seen bool);
		create table if not exists notes (id int primary key, body varchar(5));
		create table if not exists tags (id int primary key, name varchar(10));
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	notes := cat.relations["public.notes"]
	body := find_column(notes, "body")
	testing.expectf(t, body != nil && body.type == "text" && find_column(notes, "seen") != nil, "notes is %v", notes.columns)
	got := analyze(cat, "select seen from notes")
	testing.expectf(t, len(got.errors) == 0, "%v", got.errors)
	testing.expect(t, find_column(cat.relations["public.tags"], "name") != nil)
}

// What the catalog doesn't follow, as a `do` block, a `call`, a `select`, a `rollback` or any statement that runs a function the schema declared,
// could change a column's type, so a column set before one isn't known after it, nor a domain declared before one, nor one whose name another type has.
@(test)
a_columns_type_isnt_known_past_what_isnt_followed :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create schema s;
		create domain s.tag as varchar(50);
		create domain tag as varchar(5);
		create domain early as varchar(5);
		create table before (id int primary key, a varchar(5), b tag);
		do $$ begin alter table before alter column a type varchar(500); end $$;
		create table after (id int primary key, a varchar(5), b early);
		alter table before add column c varchar(5);
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for want in ([]struct {
		table, column: string,
		followed: bool,
	}{{"before", "a", false}, {"before", "b", false}, {"after", "a", true}, {"after", "b", false}, {"before", "c", true}}) {
		column := find_column(cat.relations[rel_key("public", want.table)], want.column)
		if !testing.expectf(t, column != nil, "no column %s.%s", want.table, want.column) do continue
		testing.expectf(t, type_followed(cat, column) == want.followed, "%s.%s followed: %v", want.table, want.column, type_followed(cat, column))
	}
	widen :: `create table t (a varchar(5), n int);
		create function widen(name text) returns int language plpgsql as $$ begin execute 'alter table t alter column a type varchar(100)'; return 1; end $$;
		create function quiet(n int) returns int language sql as 'select n';
		create table log (id int, stamp int default widen('d'));
		create view seen as select widen('v') as n;
		create trigger widening before insert on log for each row execute function widen('t');`
	for each in ([]string{
		"select 1", "call widen()", "insert into log (id) select widen('l1')", "insert into log (id) values (widen('l2'))",
		"update log set id = widen('l3')", "create table made as select widen('l4') as n", "delete from log where id = widen('l5')",
		"with w as (select widen('l6') as n) insert into log (id) select n from w", "create materialized view mv as select widen('l7') as n",
		"alter table log add column more int default widen('l8')", "create index on log (widen(id::text))",
		"begin; alter table t alter column a type varchar(5); rollback;", "savepoint s; alter table t alter column a type varchar(5); rollback to s;",
	}) {
		cat := load_builtin(.Postgres)
		errors := apply_schema(cat, widen)
		testing.expectf(t, len(errors) == 0, "%v", errors)
		apply_schema(cat, each)
		testing.expectf(t, !type_followed(cat, find_column(cat.relations["public.t"], "a")), "after `%s`", each)
	}
	// What's declared to run when rows are written runs then, from a statement that calls nothing: a trigger, a rule, a default, a check or a
	// view that calls a function the schema declared. After an event trigger, any statement can run one.
	for each in ([][2]string{
		{"create trigger widening before insert on log for each row execute function widen('t')", "insert into log (id) values (1)"},
		{"create rule widening as on update to log do also select widen('r')", "update log set id = 2"},
		{"create table filled (id int, stamp int default widen('d'))", "insert into filled default values"},
		{"create table more (id int, stamp int default widen('d'))", "insert into more (id) values (1)"},
		{"create table checked (id int check (widen('c') > 0))", "insert into checked (id) values (1)"},
		{"create domain big as int check (widen('c') > 0)", "copy log from stdin"},
		{"create view seen as select widen('v') as n", "insert into log (id) select n from seen"},
		{"create event trigger widening on ddl_command_end execute function widen()", "create table other (id int)"},
	}) {
		cat := load_builtin(.Postgres)
		errors := apply_schema(cat, `create table t (a varchar(5), n int);
			create function widen(name text) returns int language plpgsql as $$ begin execute 'alter table t alter column a type varchar(100)'; return 1; end $$;
			create table log (id int);`)
		testing.expectf(t, len(errors) == 0, "%v", errors)
		errors = apply_schema(cat, each[0])
		testing.expectf(t, len(errors) == 0, "%v", errors)
		if each[0][:12] != "create event" do testing.expectf(t, type_followed(cat, find_column(cat.relations["public.t"], "a")), "after `%s` alone", each[0])
		apply_schema(cat, each[1])
		testing.expectf(t, !type_followed(cat, find_column(cat.relations["public.t"], "a")), "after `%s` and `%s`", each[0], each[1])
	}
	// Declaring a function, a trigger, a view or a table with a default runs none of it, and a function the schema didn't declare changes nothing.
	for each in ([]string{widen, "create table t (a varchar(5)); insert into t (a) values (upper('x')); update t set a = lower(a)"}) {
		cat := load_builtin(.Postgres)
		errors := apply_schema(cat, each)
		testing.expectf(t, len(errors) == 0, "%v", errors)
		testing.expectf(t, type_followed(cat, find_column(cat.relations["public.t"], "a")), "after `%s`", each)
	}
}

// PostgreSQL changes an inherited column's type in every table that inherits it and every partition, as it won't change the parent's alone: one
// made with `inherits` or `partition of`, attached with `attach partition` or made a child with `inherit`, and not one detached first.
@(test)
an_inherited_columns_type_changes_with_its_parents :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table parent (id int primary key, code varchar(5), n int);
		create table child () inherits (parent);
		create table grandchild (extra text) inherits (child);
		create table part (id int, code varchar(5), n int) partition by list (id);
		create table part1 partition of part for values in (1);
		create table piece (id int, code varchar(5), n int);
		alter table part attach partition piece for values in (2);
		create table gone (id int, code varchar(5), n int);
		alter table part attach partition gone for values in (3);
		alter table part detach partition gone;
		create table base (id int, code varchar(5), n int);
		create table joined (id int, code varchar(5), n int);
		alter table joined inherit base;
		create table left_alone (id int, code varchar(5), n int);
		alter table left_alone inherit base;
		alter table left_alone no inherit base;
		alter table parent alter column code type varchar(100), alter column n type bigint;
		alter table part alter column code type varchar(100), alter column n type bigint;
		alter table base alter column code type varchar(100), alter column n type bigint;
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for want in ([]struct {
		table:  string,
		length: int,
	}{{"child", 100}, {"grandchild", 100}, {"part1", 100}, {"piece", 100}, {"joined", 100}, {"gone", 5}, {"left_alone", 5}}) {
		r := cat.relations[rel_key("public", want.table)]
		code, n := find_column(r, "code"), find_column(r, "n")
		if !testing.expectf(t, code != nil && n != nil, "no columns in %s", want.table) do continue
		testing.expectf(t, char_limit(cat, code) == want.length, "%s.code holds %d characters, and %d was wanted", want.table, char_limit(cat, code), want.length)
		testing.expectf(t, (n.type == "int8") == (want.length == 100), "%s.n is %s", want.table, n.type)
	}
	got := analyze(cat, "select n from piece")
	testing.expectf(t, len(got.errors) == 0 && len(got.columns) == 1 && got.columns[0].type == "int8", "%v %v", got.errors, got.columns)
}

// PostgreSQL 17: only partitions share identity. A partition's own default
// can still supply a value after its parent's identity goes away.
@(test)
identity_changes_reach_partitions_but_not_inherits :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table logs (id int not null, k int) partition by list (k);
		create table branch partition of logs for values in (1) partition by list (k);
		create table leaf partition of branch default;
		alter table logs alter id add generated always as identity;
		create table piece (k int, id int not null default 77);
		alter table logs attach partition piece for values in (2);
		create table base (id int not null);
		create table other () inherits (base);
		alter table base alter id add generated always as identity;
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	check :: proc(t: ^testing.T, cat: ^Catalog, table: string, mode: u8, supplied: bool) {
		id := find_column(cat.relations[rel_key("public", table)], "id")
		testing.expectf(t, id.not_null && id.generation == mode && id.has_default == supplied, "%s.id: %v", table, id^)
	}
	check(t, cat, "leaf", 'a', true)
	check(t, cat, "piece", 'a', true)
	check(t, cat, "other", 0, false)
	errors = apply_schema(cat, "alter table logs alter id set generated by default;")
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for name in ([]string{"branch", "leaf", "piece"}) do check(t, cat, name, 'd', true)
	errors = apply_schema(cat, "alter table logs detach partition branch; alter table logs alter id drop identity;")
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for name in ([]string{"logs", "branch", "leaf"}) do check(t, cat, name, 0, false)
	check(t, cat, "piece", 0, true)
}

// A table that another inherits, or that's partitioned, keeps its own keys for the rows written to it; a table that inherits has the checks of
// those it inherits that aren't `no inherit`, added after too; and a partition has its partitioned table's keys and foreign keys, and can be
// kept by a foreign key to that table. As a server says: the key of the partition, the check by its name in the table it's in (15 to 19).
@(test)
what_a_statement_can_break_in_a_table_that_inherits :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table par (x int check (x > 0), y int check (y > 0) no inherit, email text unique);
		create table ch () inherits (par);
		alter table par add check (x < 100);
		create table grandchild () inherits (ch);
		create table m (id int, at date, primary key (id, at), check (id > 0)) partition by range (at);
		create table m1 partition of m for values from ('2020-01-01') to ('2030-01-01');
		create table mref (id int, at date, foreign key (id, at) references m);
		create table loose (x int);
		alter table loose inherit par;
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for c in ([]struct {
		query: string,
		want:  []string,
	}{
		{"insert into par (x, y, email) values ($1, $2, $3)", {"Check:par_x_check", "Check:par_x_check1", "Check:par_y_check", "Unique:par_email_key"}},
		// A check written apart from a column can break whatever's written.
		{"insert into par (email) values ($1) on conflict do nothing", {"Check:par_x_check1"}},
		{"insert into par (email) values ($1) on conflict (email) do nothing", {"Check:par_x_check1"}},
		{"insert into ch (x, y, email) values ($1, $2, $3)", {"Check:par_x_check", "Check:par_x_check1"}},
		{"insert into grandchild (x) values ($1)", {"Check:par_x_check", "Check:par_x_check1"}},
		{"update loose set x = $1", {"Check:par_x_check", "Check:par_x_check1"}},
		{"insert into m (id, at) values ($1, $2)", {"Check:m_id_check", "Unique:m_pkey"}},
		{"insert into m (id, at) values ($1, $2) on conflict (id, at) do nothing", {"Check:m_id_check"}},
		{"insert into m1 (id, at) values ($1, $2)", {"Check:m_id_check", "Unique:m_pkey"}},
		{"insert into m1 (id, at) values ($1, $2) on conflict (id, at) do nothing", {"Check:m_id_check"}},
		{"delete from m where id = $1", {"Foreign_Key:mref_id_at_fkey"}},
		{"delete from m1 where id = $1", {"Foreign_Key:mref_id_at_fkey"}},
		// `mref` names no columns, so it refers to `m`'s primary key, which `m` keeps for itself once it has a partition.
		{"update m set id = $1", {"Check:m_id_check", "Unique:m_pkey", "Foreign_Key:mref_id_at_fkey"}},
		{"update m1 set at = $1", {"Check:m_id_check", "Unique:m_pkey", "Foreign_Key:mref_id_at_fkey"}},
	}) {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		names := make([dynamic]string, context.temp_allocator)
		for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
		slice.sort(names[:])
		want := slice.clone(c.want, context.temp_allocator)
		slice.sort(want)
		testing.expectf(t, slice.equal(names[:], want), "%s: expected %v, got %v", c.query, want, names[:])
	}
}

// What only a table below the one written has: a partition's own check, index and foreign key, for a row inserted through the partitioned
// table, and a child's, for an `update` or a `delete` of its parent without `only`; a partition that's detached keeps its partitioned
// table's constraints; and a cascade into a table whose foreign key restricts, or whose column it sets to NULL can't be. As PostgreSQL 15 to
// 19 answer: tests/sql/constraint_names has each.
@(test)
what_a_statement_can_break_below_and_by_cascade :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `
		create table d_t (id int primary key);
		create table d (id int, v int, w int) partition by range (id);
		create table d_1 partition of d (constraint d_1_v check (v > 0)) for values from (0) to (100);
		create unique index d_1_w on d_1 (w);
		alter table d_1 add constraint d_1_fk foreign key (w) references d_t;
		create table d_ref (r int references d_1 (w));
		create table ip (x int, k text);
		create table ic (y int) inherits (ip);
		alter table ic add constraint ic_x check (x < 100);
		alter table ic add constraint ic_k unique (k);
		create table ic_t (k text primary key);
		alter table ic add constraint ic_fk foreign key (k) references ic_t;
		create table ic_ref (r text references ic (k));
		create table dt (id int primary key, t int references d_t, v int check (v > 0)) partition by range (id);
		create table dt_1 partition of dt for values from (0) to (100);
		alter table dt detach partition dt_1;
		create table oc (id int, at date, v int, primary key (id, at)) partition by range (at);
		create table oc_1 partition of oc for values from ('2020-01-01') to ('2030-01-01');
		create unique index oc_1_v on oc_1 (v);
		create table c1 (id int primary key);
		create table c2 (r int primary key references c1 on delete cascade on update cascade);
		create table c3 (d int references c2 on delete restrict);
		create table c4 (d int not null references c1 on delete set null);
		create table u1 (id int primary key);
		create table u2 (r int references u1 on delete cascade);
		create table ni (x int check (x > 0));
		create table nc () inherits (ni);
		alter table nc no inherit ni;
		create table sd1 (id int primary key);
		create table sd2 (a int not null references sd1 on delete set default);
		create table sd3 (a int not null default 0 references sd1 on delete set default);
		create table pt (id int primary key);
		create table pp (id int, r int references pt on delete set null) partition by range (id);
		create table pp1 partition of pp (r not null) for values from (0) to (100);
		create table pd (id int, v int, w int) partition by range (id);
		create table pd1 partition of pd (constraint pd1_v check (v > 0)) for values from (0) to (100);
		create table pn (id int, v int) partition by range (id);
		create table pn1 partition of pn (v not null) for values from (0) to (100);
		create table inp (v int);
		create table inc () inherits (inp);
		alter table inc alter column v set not null;
		create table sn1 (id int primary key);
		create table sn2 (r int unique references sn1 on delete set null, w int, unique nulls not distinct (r, w));
		create table mt (x int, y int, primary key (x, y));
		create table m1 (a int default 1, b int, foreign key (a, b) references mt match full on delete set default);
		create table mft (x int, y int, primary key (x, y));
		create table mf1 (a int, b int not null, foreign key (a, b) references mft match full on delete set null (a));
		create table mst (x int, y int, primary key (x, y));
		create table ms1 (a int, b int not null, foreign key (a, b) references mst on delete set null (a));
		create table mrt (x int, y int, primary key (x, y));
		create table mr1 (a int not null, b int, foreign key (a, b) references mrt on delete set null (a));
		alter table mr1 rename column a to c;
		create domain dfl as int default 999;
		create domain dfl_over as dfl;
		create domain dfl_set as int;
		create domain dfl_gone as int default 1;
		alter domain dfl_set set default 5;
		create table dft (id int primary key);
		create table df1 (a dfl references dft on delete set default);
		create table dft2 (id int primary key);
		create table df2 (a dfl_set not null references dft2 on delete set default);
		create table dft3 (id int primary key);
		create table df3 (a dfl_gone not null references dft3 on delete set default);
		alter domain dfl_gone drop default;
		create table dft4 (id int primary key);
		create table df4 (a dfl_over references dft4 on delete set default);
		create table dft5 (id int primary key);
		create table df5 (a dfl not null default null references dft5 on delete set default);
		create domain d7b as int;
		create domain d7 as d7b;
		create table dft7 (id int primary key);
		create table df7 (a d7 not null references dft7 on delete set default);
		alter domain d7b set default 1;
		create domain d8b as int default 999;
		create domain d8 as d8b;
		create table dft8 (id int primary key);
		create table df8 (a d8 references dft8 on delete set default);
		alter domain d8b drop default;
		create table dnt (id int primary key);
		create table dn1 (a int not null default null references dnt on delete set default);
		create table wt (id int primary key);
		create table w1 (r int, constraint w1_u unique (r));
		alter table w1 add constraint w1_fk foreign key (r) references wt on update cascade not valid;
		create table k12 (a int, at int, constraint k12_u unique (a, at)) partition by range (at);
		create table k12c (a int, at int);
		create unique index k12c_own on k12c (a, at);
		alter table k12 attach partition k12c for values from (0) to (100);
		create table k13 (a int, at int, constraint k13_u unique nulls not distinct (a, at)) partition by range (at);
		create table k13c (a int, at int, constraint k13c_own unique (a, at));
		alter table k13 attach partition k13c for values from (0) to (100);
		create table ex1 (r int, s int4range, exclude using gist (r with =, s with &&)) partition by range (r);
		create table ex1c partition of ex1 for values from (0) to (100);
	`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for c in ([]struct {
		query: string,
		want:  []string,
	}{
		{"insert into d (id, v, w) values ($1, $2, $3)", {"Check:d_1_v", "Unique:d_1_w", "Foreign_Key:d_1_fk"}},
		{"delete from d where id = $1", {"Foreign_Key:d_ref_r_fkey"}},
		{"delete from only d where id = $1", {}},
		{"update ip set x = $1", {"Check:ic_x"}},
		{"update only ip set x = $1", {}},
		// `ic_x` is written apart from a column, so any write can break it.
		{"update ip set k = $1", {"Check:ic_x", "Unique:ic_k", "Foreign_Key:ic_fk", "Foreign_Key:ic_ref_r_fkey"}},
		{"insert into ip (x, k) values ($1, $2)", {}},
		{"delete from ip", {"Foreign_Key:ic_ref_r_fkey"}},
		{"delete from only ip", {}},
		{"insert into dt_1 (id, t, v) values ($1, $2, $3)", {"Unique:dt_1_pkey", "Foreign_Key:dt_t_fkey", "Check:dt_v_check"}},
		{"insert into oc (id, at, v) values ($1, $2, $3) on conflict (id, at) do nothing", {"Unique:oc_1_v"}},
		{"insert into oc (id, at, v) values ($1, $2, $3) on conflict do nothing", {}},
		{"insert into oc_1 (id, at, v) values ($1, $2, $3) on conflict on constraint oc_1_pkey do nothing", {"Unique:oc_1_v"}},
		{"insert into oc_1 (id, at) values ($1, $2) on conflict on constraint oc_1_pkey do nothing", {}},
		{"delete from c1 where id = $1", {"Foreign_Key:c3_d_fkey", "Not_Null:d"}},
		// `c2.r`, which the cascade sets, is all of `c2_pkey`: another row with the new value would refer to a `c1` row that has it, and none did.
		{"update c1 set id = $1", {"Unique:c1_pkey", "Foreign_Key:c3_d_fkey", "Foreign_Key:c4_d_fkey"}},
		// A default that's NULL, as having none is, breaks `not null`; another can break the foreign key it's put in.
		{"delete from sd1 where id = $1", {"Not_Null:a", "Foreign_Key:sd3_a_fkey"}},
		// The partition's `not null`, which the partitioned table doesn't have.
		{"delete from pt where id = $1", {"Not_Null:r"}},
		// A row a `merge` inserts into a partitioned table is in a partition, `only` or not.
		{"merge into only pd using (select 1 as id) s on pd.id = s.id when not matched then insert (id, v, w) values (s.id, 0, 2)", {"Check:pd1_v"}},
		{"insert into pn (id, v) values ($1, null)", {"Not_Null:v"}},
		{"insert into pn (id, v) values ($1, $2)", {"Not_Null:v"}},
		{"insert into pn (id) values ($1)", {"Not_Null:v"}},
		{"insert into pn (id, v) values ($1, 1)", {}},
		{"update pn set v = null where id = $1", {"Not_Null:v"}},
		{"update pn set v = $1 where id = $2", {"Not_Null:v"}},
		{"update pn set v = 1 where id = $1", {}},
		{"merge into pn using (select 1 as id) s on pn.id = s.id when matched then update set v = null when not matched then insert (id) values (s.id)", {"Not_Null:v"}},
		{"update inp set v = null", {"Not_Null:v"}},
		{"update only inp set v = null", {}},
		// `match full` refuses a key that's part NULL, as a default for one column and NULL for the other is, or `set null` of one.
		{"delete from mt where x = $1", {"Foreign_Key:m1_a_b_fkey"}},
		{"delete from mft where x = $1", {"Foreign_Key:mf1_a_b_fkey"}},
		// Without it, a NULL anywhere in the key refers to nothing; `set null (a)` doesn't set `b`.
		{"delete from mst where x = $1", {}},
		{"delete from mrt where x = $1", {"Not_Null:c"}},
		// A domain's default is a column's, as `alter domain` leaves it, and a domain's over another's is that one's, unless the column has one of its own.
		{"delete from dft where id = $1", {"Foreign_Key:df1_a_fkey"}},
		{"delete from dft2 where id = $1", {"Foreign_Key:df2_a_fkey"}},
		{"delete from dft3 where id = $1", {"Not_Null:a"}},
		{"delete from dft4 where id = $1", {"Foreign_Key:df4_a_fkey"}},
		{"delete from dft5 where id = $1", {"Not_Null:a"}},
		// A domain over another has that one's default as it was when it was made: what's done to that one later doesn't reach it.
		{"delete from dft7 where id = $1", {"Not_Null:a"}},
		{"delete from dft8 where id = $1", {"Foreign_Key:df8_a_fkey"}},
		// `default null` is no default.
		{"delete from dnt where id = $1", {"Not_Null:a"}},
		// A foreign key added `not valid` can have rows that refer to nothing, the new value among them.
		{"update wt set id = $1", {"Unique:wt_pkey", "Unique:w1_u"}},
		// NULL is never equal to another, but in a key that's `nulls not distinct`.
		{"delete from sn1 where id = $1", {"Unique:sn2_r_w_key"}},
		{"update u1 set id = $1", {"Unique:u1_pkey", "Foreign_Key:u2_r_fkey"}},
		{"delete from u1", {}},
		{"insert into nc (x) values ($1)", {"Check:ni_x_check"}},
	}) {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		names := make([dynamic]string, context.temp_allocator)
		for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
		slice.sort(names[:])
		want := slice.clone(c.want, context.temp_allocator)
		slice.sort(want)
		testing.expectf(t, slice.equal(names[:], want), "%s: expected %v, got %v", c.query, want, names[:])
	}
	// A name the table has no constraint by, which the server refuses every time.
	for c in ([]struct {
		query, error: string,
	}{
		{"insert into oc_1 (id, at) values ($1, $2) on conflict on constraint oc_pkey do nothing", "`oc_1` has no unique key or exclusion constraint named `oc_pkey`"},
		{"insert into c1 (id) values ($1) on conflict on constraint nope do nothing", "`c1` has no unique key or exclusion constraint named `nope`"},
		{"insert into ni (x) values ($1) on conflict on constraint ni_x_check do nothing", "`ni_x_check` is a check"},
		{"insert into d (id, w) values ($1, $2) on conflict on constraint d_1_w do nothing", "`d` has no unique key"},
	}) {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 1 && strings.contains(got.errors[0].message, c.error), "%s: %v", c.query, got.errors)
		// Said where the name is.
		if len(got.errors) == 1 do testing.expectf(t, strings.has_prefix(c.query[got.errors[0].offset:], c.query[strings.last_index(c.query, "constraint ") + len("constraint "):][:3]), "%s: at %d", c.query, got.errors[0].offset)
	}
	// Names the server has, which master took too (PostgreSQL 15 to 19): the partition's own index that isn't a constraint isn't the
	// constraint's, nor one that differs in `nulls not distinct`, so each has a copy; and an exclusion constraint's copy (17 on).
	for query in ([]string{
		"insert into k12c (a, at) values ($1, $2) on conflict on constraint k12c_a_at_key do nothing",
		"insert into k13c (a, at) values ($1, $2) on conflict on constraint k13c_a_at_key do nothing",
		"insert into ex1c (r, s) values ($1, $2) on conflict on constraint ex1c_r_s_excl do nothing",
	}) {
		got := analyze(cat, query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors)
	}
}

// A parameter written to a column as it is, and not inside a function or a cast that SQL makes it fit with, nor one only compared, as
// `sloppy lint` keeps them.
@(test)
a_parameter_written_as_it_is_is_kept_with_its_column :: proc(t: ^testing.T) {
	keep_writes = true
	defer keep_writes = false
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `create table notes (id int primary key, a varchar(5), b varchar(5), c varchar(5), d varchar(5));`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for each in ([]struct {
		query:   string,
		written: []string,
	}{
		{"insert into notes (id, a, b, c) values ($1, $2, left($3, 5), $4::varchar(5))", {"id", "a"}},
		{"insert into notes (id, a) values ($1, $2), ($3, $4)", {"id", "a", "id", "a"}},
		{"update notes set a = $1, b = upper($2) where c = $3", {"a"}},
		{"insert into notes (id, d) select $1, $2", {"id", "d"}},
		{"insert into notes (id) values ($1) on conflict (id) do update set b = $2, c = excluded.c", {"id", "b"}},
		{"select a from notes where b = $1", {}},
	}) {
		got := analyze(cat, each.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", each.query, got.errors)
		names := make([dynamic]string, context.temp_allocator)
		for w in got.writes do append(&names, w.column.name)
		testing.expectf(t, slice.equal(names[:], each.written), "%s writes %v as they are, and %v was wanted", each.query, names, each.written)
	}
}

// What a statement writes, in a `with` too, for `sloppy lint`. An insert that says what to do when the row's there makes sure that there's one,
// which can be done again, so that isn't kept.
@(test)
what_a_statement_changes_is_kept :: proc(t: ^testing.T) {
	cat := load_builtin(.Postgres)
	errors := apply_schema(cat, `create table notes (id int primary key, a text); create table old (id int primary key, a text);`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for each in ([]struct {
		query:   string,
		changes: bit_set[Change],
		begins:  bool,
	}{
		{"select a from notes where id = $1", {}, false},
		{"insert into notes (id, a) values ($1, $2)", {.Insert}, false},
		{"insert into notes (id, a) values ($1, $2) on conflict do nothing", {}, false},
		{"insert into notes (id, a) values ($1, $2) on conflict (id) do update set a = excluded.a", {}, false},
		{"update notes set a = $1", {.Update}, false},
		{"delete from notes where id = $1", {.Delete}, false},
		{"truncate notes", {.Delete}, false},
		{"merge into notes n using old o on n.id = o.id when matched then update set a = o.a when not matched then insert values (o.id, o.a)", {.Update}, false},
		{"with gone as (delete from notes returning id, a) insert into old (id, a) select id, a from gone", {.Insert, .Delete}, false},
		{"with gone as (delete from notes returning id) select id from gone", {.Delete}, false},
		{"create table made (id int)", {}, false},
		{"begin", {}, true},
		{"savepoint here", {}, true},
	}) {
		got := analyze(cat, each.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", each.query, got.errors)
		testing.expectf(t, got.changes == each.changes && got.begins == each.begins, "%s changes %v, begins: %v", each.query, got.changes, got.begins)
	}
}

// A `before` row trigger can skip the row, with `return null` or `raise(ignore)`, and on PostgreSQL change what's written. Where one can,
// `returning` can't say there's a row, nor that what the `where` or the `set` ruled out isn't there; where what it does is read and it
// can't, it can.
@(test)
returning_under_a_before_trigger :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table plain (id serial primary key, name text, note text);
create table skips (id serial primary key, name text, note text, email text unique);
create table sets (id serial primary key, name text, note text, email text unique);
create table later (id serial primary key, note text);
create table each (id serial primary key, note text);
create table gone (id serial primary key, note text);
create table moved (id serial primary key, note text);
create table parted (id int, note text, primary key (id)) partition by range (id);
create table part1 partition of parted for values from (0) to (10);
create table above (id int, note text, primary key (id)) partition by range (id);
create table below1 partition of above for values from (0) to (10);
create table base (id int primary key, note text);
create table heir (extra int) inherits (base);
create table up_parted (id int primary key, n int not null) partition by range (id);
create table up_part1 partition of up_parted for values from (0) to (100);
create function no() returns trigger language plpgsql as $$ begin return null; end $$;
create function clear_note() returns trigger language plpgsql as $$ begin new.note := null; return new; end $$;
create function either() returns trigger language plpgsql as $$ begin if new.id < 0 then return null; end if; new.note := null; return new; end $$;
create function keeps() returns trigger language plpgsql as $$ begin new.name := lower(new.name); new.note := coalesce(new.note, 'x'); return new; end $$;
create table kept (id serial primary key, name text, note text);
create trigger keeps before insert or update on kept for each row execute function keeps();
create trigger skip before insert on skips for each row execute function no();
create trigger set_note before update on sets for each row execute function clear_note();
create trigger after_it after insert or update on later for each row execute function no();
create trigger each_statement before insert or update on each for each statement execute function no();
create trigger dropped before insert or update on gone for each row execute function no();
drop trigger dropped on gone;
create trigger first before insert on moved for each row execute function no();
alter trigger first on moved rename to second;
create or replace trigger second after insert on moved for each row execute function no();
create trigger in_part before insert or update on part1 for each row execute function either();
create trigger on_top before insert or update on above for each row execute function either();
create trigger in_heir before update on heir for each row execute function either();
create trigger up_skip before update on up_part1 for each row execute function no();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	Case :: struct {
		query: string,
		card:  Cardinality,
		note:  bool, // whether `returning note` can be NULL
	}
	cases := []Case {
		{"insert into plain (name) values ($1) returning id, note", .One, true},
		{"insert into skips (name) values ($1) returning id, note", .Optional, true},
		{"insert into skips default values returning id, note", .Optional, true},
		{"insert into skips (name) values ($1), ($2) returning id, note", .Many, true},
		// An update's trigger doesn't run on an insert, and an insert's doesn't on the update an `on conflict` makes.
		{"insert into sets (name) values ($1) returning id, note", .One, true},
		{"insert into skips (email) values ($1) on conflict (email) do update set name = $1 returning id, note", .Optional, true},
		{"insert into plain (id) values ($1) on conflict (id) do update set name = $2 returning id, note", .One, true},
		// What the `where` and the `set` say of NULL holds for what's written only without a trigger to change it.
		{"update plain set name = $1 where note is not null returning id, note", .Many, false},
		{"update plain set note = 'x'::text returning id, note", .Many, false},
		{"update sets set name = $1 where note is not null returning id, note", .Many, true},
		{"update sets set note = 'x'::text returning id, note", .Many, true},
		{"update skips set note = 'x'::text returning id, note", .Many, false},
		{"merge into sets s using plain p on s.id = p.id when matched then update set note = 'x'::text returning s.id, s.note", .Many, true},
		{"merge into plain s using sets p on s.id = p.id when matched then update set note = 'x'::text returning s.id, s.note", .Many, false},
		// An `after` trigger, a statement trigger and a dropped one change nothing; `create or replace` puts an `after` one in a `before` one's place.
		{"insert into later (note) values ($1) returning id, note", .One, true},
		{"update later set note = 'x'::text returning id, note", .Many, false},
		{"insert into each (note) values ($1) returning id, note", .One, true},
		{"update each set note = 'x'::text returning id, note", .Many, false},
		{"insert into gone (note) values ($1) returning id, note", .One, true},
		{"update gone set note = 'x'::text returning id, note", .Many, false},
		{"insert into moved (note) values ($1) returning id, note", .One, true},
		// A row inserted through a partitioned table is in one of its partitions; a partitioned table's row trigger is each partition's.
		{"insert into parted (id) values ($1) returning id, note", .Optional, true},
		{"insert into part1 (id) values ($1) returning id, note", .Optional, true},
		{"update parted set note = 'x'::text returning id, note", .Many, true},
		{"insert into below1 (id) values ($1) returning id, note", .Optional, true},
		{"update below1 set note = 'x'::text returning id, note", .Many, true},
		// An inheriting table's rows are the parent's in an `update`, unless it says `only`, and not in an `insert`.
		{"update base set id = $1 where note is not null returning id, note", .Many, true},
		{"update only base set id = $1 where note is not null returning id, note", .Many, false},
		{"insert into base (id) values ($1) returning id, note", .One, true},
		// The row an upsert into a partitioned table updates is in a partition, whose trigger runs.
		{"insert into up_parted (id, n) values ($1, $2) on conflict (id) do update set n = excluded.n returning id, n", .Optional, false},
		// One that's read and neither skips the row nor sets the column to NULL changes neither.
		{"insert into kept (name) values ($1) returning id, note", .One, true},
		{"update kept set note = 'x'::text where note is not null returning id, note", .Many, false},
		{"insert into kept (id) values ($1) on conflict (id) do update set name = $2 returning id, note", .One, true},
		{"insert into sets (email) values ($1) on conflict (email) do update set name = $1 returning id, note", .One, true},
		{"update skips set note = 'x'::text where note is not null returning id, note", .Many, false},
		// `where_not_null` is of the rows matched, which a trigger doesn't change.
		{"update sets set name = $1 where id = $2 and note is not null returning id, note", .Optional, true},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		testing.expectf(t, got.cardinality == c.card, "%s: expected %v, got %v", c.query, c.card, got.cardinality)
		if len(got.columns) == 2 do testing.expectf(t, got.columns[1].nullable == c.note, "%s: note nullable expected %v", c.query, c.note)
	}
	matched := analyze(cat, "update sets set name = $1 where note is not null")
	testing.expectf(t, slice.contains(matched.where_not_null, "note"), "%v", matched.where_not_null)
}

// SQLite: a `before` trigger with `raise(ignore)` can skip the row. Its `returning` doesn't see what a trigger changes, so nothing else does.
@(test)
returning_under_a_before_trigger_on_sqlite :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	err := sqlite_apply(s, `
create table plain (id integer primary key, kind text, note text, email text unique);
create table skips (id integer primary key, kind text, note text, email text unique);
create table ups (id integer primary key, kind text, note text, email text unique);
create table later (id integer primary key, kind text, note text);
create table refuses (id integer primary key, kind text, note text);
create table quoted (id integer primary key, kind text, note text);
create table audit (what text);
create trigger skip before insert on skips when new.kind = 'skip' begin select raise(ignore); end;
create trigger "Up Skip" BEFORE
  UPDATE OF kind ON ups FOR EACH ROW begin select RAISE ( IGNORE ); end;
create trigger later_skip after insert on later begin select raise(ignore); end;
create trigger refused before insert on refuses begin select raise(abort, 'no'); end;
create trigger bare insert on quoted begin select raise(ignore); end;
create trigger audit_it before insert on plain begin insert into audit values ('x'); end;
create table writes (id integer primary key, note text, n int not null default 0, email text unique);
create trigger writes_gone before update on writes when new.n = 9 begin delete from writes where id = old.id; end;
create trigger writes_null before update on writes when new.n = 8 begin update writes set note = null where id = old.id; end;
create table commented (id integer primary key, kind text);
create trigger c1 /* after */ before insert on commented begin select raise(/* x */ ignore); end;
create table dollar (id integer primary key, kind text);
create trigger g$after insert on dollar begin select raise(--c
ignore); end;
create table formfed (id integer primary key, kind text);
create trigger ff before insert on formfed begin select raise(` + "" + `ignore); end;
create table temped (id integer primary key, kind text);
create temp trigger tt before insert on main.temped begin select raise(ignore); end;
`)
	if e, failed := err.?; failed do testing.fail_now(t, e.message)
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	Case :: struct {
		query: string,
		card:  Cardinality,
	}
	cases := []Case {
		{"insert into plain (kind) values ($1) returning id", .One},
		{"insert into skips (kind) values ($1) returning id", .Optional},
		{"insert into skips default values returning id", .Optional},
		{"insert into ups (kind) values ($1) returning id", .One},
		{"insert into ups (email) values ($1) on conflict (email) do update set kind = $1 returning id", .Optional},
		{"insert into plain (email) values ($1) on conflict (email) do update set kind = $1 returning id", .One},
		{"insert into later (kind) values ($1) returning id", .One},
		{"insert into refuses (kind) values ($1) returning id", .One},
		// With neither `before` nor `after`, a trigger is a `before` one.
		{"insert into quoted (kind) values ($1) returning id", .Optional},
		// `insert or replace` always leaves a row, but where a trigger skips it.
		{"insert or replace into skips (kind) values ($1) returning id", .Optional},
		{"replace into skips (kind) values ($1) returning id", .Optional},
		{"insert or replace into plain (kind) values ($1) returning id", .One},
		// A `before update` one that writes rows can delete the row an upsert updates; it can't skip an insert.
		{"insert into writes (email) values ($1) on conflict (email) do update set n = 9 returning id", .Optional},
		{"insert into writes (email) values ($1) returning id", .One},
		// Comments, a `$` in a name, a form feed, and a temporary trigger.
		{"insert into commented (kind) values ($1) returning id", .Optional},
		{"insert into dollar (kind) values ($1) returning id", .Optional},
		{"insert into formfed (kind) values ($1) returning id", .Optional},
		{"insert into temped (kind) values ($1) returning id", .Optional},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		testing.expectf(t, got.cardinality == c.card, "%s: expected %v, got %v", c.query, c.card, got.cardinality)
	}
	set := analyze(cat, "update ups set kind = $1 where note is not null returning note")
	testing.expectf(t, len(set.columns) == 1 && !set.columns[0].nullable, "`raise(ignore)` changes nothing in the row: %v", set.columns)
	// A trigger that writes rows can change the row being updated, which SQLite reads again but for what the `set` assigns.
	reread := analyze(cat, "update writes set n = $1 where id = $2 and note is not null returning note")
	testing.expectf(t, len(reread.columns) == 1 && reread.columns[0].nullable, "%v", reread.columns)
	kept := analyze(cat, "update writes set note = 'x' || $1 where id = $2 returning note")
	testing.expectf(t, len(kept.columns) == 1 && !kept.columns[0].nullable, "%v", kept.columns)
}

// What a trigger, a rule or a function the schema declares can break, when a statement runs it: what it writes, as a statement of its own on
// that table, and what it raises. What can't be read can break anything.
@(test)
what_code_that_runs_on_a_write_can_break :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table teams (id int primary key);
create table t1 (id serial primary key, email text, flag bool);
create table t2 (id serial primary key, email text constraint t2_email_key unique, team int constraint t2_team_fkey references teams (id), note text not null default 'x');
create table t3 (id serial primary key, n int constraint t3_positive check (n > 0));
create function t1_copy() returns trigger language plpgsql as $$ begin insert into t2 (email) values (new.email); return new; end $$;
create trigger t1_copy after insert on t1 for each row execute function t1_copy();
create function t2_count() returns trigger language plpgsql as $$ begin insert into t3 (n) values (0); return null; end $$;
create trigger t2_count after insert on t2 for each statement execute function t2_count();
create table u (id serial primary key, name text, slug text constraint u_slug_key unique, score int constraint u_score_check check (score >= 0), seen text not null default 'x');
create function u_slug() returns trigger language plpgsql as $$ begin new.slug := lower(new.name); return new; end $$;
create trigger u_slug before insert or update of name on u for each row execute function u_slug();
create table r (id int primary key, v int);
create function r_refuse() returns trigger language plpgsql as $$
  begin
    if new.v < 0 then raise exception 'refused' using errcode = '23505', constraint = 'made_up'; end if;
    if new.v = 0 then raise check_violation using constraint = 'zero'; end if;
    raise exception 'plain';
  end $$;
create trigger r_refuse before insert on r for each row execute function r_refuse();
create table h (id int primary key, email text);
create function h_try() returns trigger language plpgsql as $$
  begin
    begin insert into t2 (email) values (new.email); exception when unique_violation then null; end;
    return new;
  end $$;
create trigger h_try after insert on h for each row execute function h_try();
create table h2 (id int primary key, email text);
create function h2_try() returns trigger language plpgsql as $$
  begin
    begin insert into t2 (email) values (new.email); exception when unique_violation then raise; end;
    return new;
  end $$;
create trigger h2_try after insert on h2 for each row execute function h2_try();
create table dyn (id int primary key);
create function dyn_do() returns trigger language plpgsql as $$ begin execute format('insert into %I default values', tg_argv[0]); return new; end $$;
create trigger dyn_do after insert on dyn for each row execute function dyn_do('t2');
create function add_email(e text) returns int language sql as $$ insert into t2 (email) values (e) returning id $$;
create function add_one() returns int language plpgsql as $$ begin insert into t3 (n) values (0); return 1; end $$;
create table calls (id int primary key, email text);
create function calls_it() returns trigger language plpgsql as $$ begin perform add_email(new.email); return new; end $$;
create trigger calls_it after insert on calls for each row execute function calls_it();
create table dflt (id int primary key, v int default add_one());
create table tr (id int primary key);
create function tr_log() returns trigger language plpgsql as $$ begin insert into t2 (email) values ('x'); return null; end $$;
create trigger tr_log after truncate on tr for each statement execute function tr_log();
create table rl (id int primary key, email text);
create rule rl_log as on insert to rl do also insert into t2 (email) values (new.email);
create table p (id int primary key);
create table c (id int primary key, p int references p (id) on delete cascade);
create function c_gone() returns trigger language plpgsql as $$ begin insert into t3 (n) values (old.id); return old; end $$;
create trigger c_gone after delete on c for each row execute function c_gone();
create table nn (id int primary key, email text not null);
create table nn_from (id int primary key, email text, must text not null);
create function nn_copy() returns trigger language plpgsql as $$ begin insert into nn (id, email) values (new.id, new.must); insert into nn (id, email) values (new.id + 1, new.email); return null; end $$;
create trigger nn_copy after insert on nn_from for each row execute function nn_copy();
create table nn2_from (id int primary key, must text not null);
create function nn2_copy() returns trigger language plpgsql as $$ begin insert into nn (id, email) values (new.id, new.must); return null; end $$;
create trigger nn2_copy after insert on nn2_from for each row execute function nn2_copy();
create table loop1 (id int primary key, n int constraint loop1_n check (n > 0));
create function loop1_again() returns trigger language plpgsql as $$ begin insert into loop1 (id, n) values (new.id + 1, new.n); return null; end $$;
create trigger loop1_again after insert on loop1 for each row execute function loop1_again();
create function atomic_one() returns int language sql begin atomic insert into t3 (n) values (0); select 1; end;
create function returned(x int) returns int language sql return x + 1;
create function in_c() returns trigger language c as 'lib', 'sym';
create table cee (id int primary key);
create trigger cee_c after insert on cee for each row execute function in_c();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	Case :: struct {
		query: string,
		want:  []string,
	}
	cases := []Case {
		// Its trigger's insert into another table, and that table's trigger's in turn.
		{"insert into t1 (email) values ($1)", {"Unique:t2_email_key", "Check:t3_positive"}},
		// What a `before` trigger sets joins what's written.
		{"insert into u (name) values ($1)", {"Unique:u_slug_key"}},
		{"update u set name = $1", {"Unique:u_slug_key"}},
		{"update u set score = $1", {"Check:u_score_check"}},
		// A `raise` with a violation's code, with the name it gives.
		{"insert into r (id, v) values ($1, $2)", {"Unique:r_pkey", "Unique:made_up", "Check:zero"}},
		// What a handler catches is taken out, unless it raises it again.
		{"insert into h (id, email) values ($1, $2)", {"Unique:h_pkey", "Check:t3_positive"}},
		{"insert into h2 (id, email) values ($1, $2)", {"Unique:h2_pkey", "Unique:t2_email_key", "Check:t3_positive"}},
		// SQL made when it runs can break anything.
		{"insert into dyn (id) values ($1)", {"Unique:dyn_pkey", "Unique:", "Foreign_Key:", "Check:", "Not_Null:"}},
		// A function it calls, a statement's own call, and a default's.
		{"insert into calls (id, email) values ($1, $2)", {"Unique:calls_pkey", "Unique:t2_email_key", "Check:t3_positive"}},
		{"select add_email($1)", {"Unique:t2_email_key", "Check:t3_positive"}},
		{"insert into dflt (id) values ($1)", {"Unique:dflt_pkey", "Check:t3_positive"}},
		{"select atomic_one()", {"Check:t3_positive"}},
		{"select returned(1)", {}},
		// `truncate` runs its triggers, and a rule's action is a statement of its own.
		{"truncate tr", {"Unique:t2_email_key", "Check:t3_positive"}},
		{"insert into rl (id, email) values ($1, $2)", {"Unique:rl_pkey", "Unique:t2_email_key", "Check:t3_positive"}},
		// A cascade's delete runs that table's delete triggers.
		{"delete from p where id = $1", {"Check:t3_positive"}},
		// An `after` trigger's `new.c` isn't NULL where `c` can't be.
		{"insert into nn_from (id, must) values ($1, $2)", {"Unique:nn_from_pkey", "Unique:nn_pkey", "Not_Null:email"}},
		{"insert into nn2_from (id, must) values ($1, $2)", {"Unique:nn2_from_pkey", "Unique:nn_pkey"}},
		// A trigger that writes its own table stops where it's met again.
		{"insert into loop1 (id, n) values ($1, $2)", {"Unique:loop1_pkey", "Check:loop1_n"}},
		// A function in another language can do anything.
		{"insert into cee (id) values ($1)", {"Unique:cee_pkey", "Unique:", "Foreign_Key:", "Check:", "Not_Null:"}},
		// A table with no trigger is as it was.
		{"insert into t3 (n) values ($1)", {"Check:t3_positive"}},
	}
	for c in cases {
		got := analyze(cat, c.query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", c.query, got.errors)
		names := make([dynamic]string)
		for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
		slice.sort(names[:])
		want := slice.clone(c.want)
		slice.sort(want)
		testing.expectf(t, slice.equal(names[:], want), "%s: expected %v, got %v (%v)", c.query, want, names[:], got.notes)
	}
}

// A function the schema doesn't declare, by a typo or as an extension's, where a statement, a trigger, a default or an aggregate calls it: the
// statement's call is an error, and the rest can do anything. Looking it up found no list, which ranging over crashed.
@(test)
a_function_the_schema_doesnt_declare :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create function f(x int) returns int language sql as $$ select x $$;
create aggregate ag(int) (sfunc = int4pl, stype = int, finalfunc = nosuch_final);
create table d (id int primary key, v int default nosuch_default());
create table n (v text not null);
create table s (id int primary key, v int);
create function tf() returns trigger language plpgsql as $$ begin insert into n (v) values (nosuch('x')); return null; end $$;
create trigger tf after insert on s for each row execute function tf();
create table x (id int primary key);
create function xf() returns trigger language plpgsql as $$ begin insert into n (v) values (uuid_generate_v4()::text); return null; end $$;
create trigger xf after insert on x for each row execute function xf();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	typo := analyze(cat, "select nosuch($1::int) as r")
	testing.expectf(t, len(typo.errors) == 1 && strings.contains(typo.errors[0].message, "no function named `nosuch`"), "%v", typo.errors)
	for query in ([]string{"insert into s (id, v) values ($1, $2)", "insert into x (id) values ($1)"}) {
		got := analyze(cat, query)
		testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors)
		kinds: bit_set[Violation_Kind]
		for v in got.violations do kinds += {v.kind}
		testing.expectf(t, kinds == ~bit_set[Violation_Kind]{}, "%s: %v", query, got.violations)
	}
	got := analyze(cat, "insert into d (id) values ($1)")
	testing.expectf(t, len(got.errors) == 0, "%v", got.errors)
}

// Functions and triggers that call and write each other by many ways are each worked out once, and a group that calls or writes itself round
// is worked out together, until nothing more comes of it: 40 functions each calling the next two give the one check at the end; 11, and 40,
// functions each calling all the others and each writing a table of its own give every one of those tables' keys; and so do 20 tables whose
// triggers each write the next two. A program of 400 statements on those takes what one does, about: each took a budget of 10,000 steps, and
// 400 ran out of memory, when what a statement reached was walked for each.
@(test)
calls_and_writes_by_many_ways_are_each_worked_out_once :: proc(t: ^testing.T) {
	b := strings.builder_make()
	strings.write_string(&b, "create table leaf (n int constraint leaf_n check (n > 0));\n")
	for i := 39; i >= 0; i -= 1 {
		fmt.sbprintf(&b, "create function f%d(x int) returns int language plpgsql as $$ begin ", i)
		if i == 39 do strings.write_string(&b, "insert into leaf (n) values (x); ")
		for c in ([]int{i + 1, i + 2}) do if c < 40 do fmt.sbprintf(&b, "perform f%d(x); ", c)
		strings.write_string(&b, "return 1; end $$;\n")
	}
	for n in ([]int{11, 40}) {
		for i in 0 ..< n do fmt.sbprintf(&b, "create table k%d_%d (id int constraint k%d_%d_key unique);\n", n, i, n, i)
		for i in 0 ..< n {
			fmt.sbprintf(&b, "create function g%d_%d(x int) returns int language plpgsql as $$ begin insert into k%d_%d (id) values (x); ", n, i, n, i)
			for c in 0 ..< n do if c != i do fmt.sbprintf(&b, "perform g%d_%d(x); ", n, c)
			strings.write_string(&b, "return 1; end $$;\n")
		}
	}
	for k in 0 ..< 20 do fmt.sbprintf(&b, "create table w%d (id int constraint w%d_key unique);\n", k, k)
	for k in 0 ..< 20 {
		fmt.sbprintf(&b, "create function wt%d() returns trigger language plpgsql as $$ begin insert into w%d (id) values (new.id); insert into w%d (id) values (new.id); return null; end $$;\n", k, (k + 1) % 20, (k + 2) % 20)
		fmt.sbprintf(&b, "create trigger wt%d after insert on w%d for each row execute function wt%d();\n", k, k, k)
	}
	cat := load_builtin()
	errors := apply_schema(cat, strings.to_string(b))
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select f0($1::int) as r", {"Check:leaf_n"})
	for n in ([]int{11, 40}) {
		want := make([dynamic]string)
		for i in 0 ..< n do append(&want, fmt.aprintf("Unique:k%d_%d_key", n, i))
		expect_breaks(t, cat, fmt.tprintf("select g%d_0($1::int) as r", n), want[:])
	}
	ring := make([dynamic]string)
	for k in 0 ..< 20 do append(&ring, fmt.aprintf("Unique:w%d_key", k))
	expect_breaks(t, cat, "insert into w0 (id) values ($1)", ring[:])
	start := time.now()
	for i in 0 ..< 400 {
		got := analyze(cat, fmt.tprintf("insert into w%d (id) values (%d)", i % 20, i))
		testing.expectf(t, len(got.violations) == 20 && len(got.notes) == 0, "%d: %v %v", i, got.violations, got.notes)
	}
	took := time.since(start)
	testing.expectf(t, took < 5 * time.Second, "400 statements took %v", took)
}

// A view's query, and a `create table as`'s, is analyzed while the schema loads for its columns, and nothing of what the functions it calls
// break is kept, so they aren't followed then: 200 views and 100 tables made by `create table as`, each calling the first of a chain of 200
// functions, each writing a table of its own. Following them took 3 s at `-o:speed` (12 s for 400 and 400), as each read every function of
// the chain again. A statement that reads a view still follows what the view calls.
@(test)
a_views_calls_are_followed_by_what_reads_it_not_while_the_schema_loads :: proc(t: ^testing.T) {
	b := strings.builder_make()
	for i in 0 ..< 200 do fmt.sbprintf(&b, "create table t%d (id int, v int constraint t%d_u unique);\n", i, i)
	for i := 199; i >= 0; i -= 1 {
		fmt.sbprintf(&b, "create function f%d(x int) returns int language plpgsql as $$ begin insert into t%d (v) values (x); ", i, i)
		if i < 199 do fmt.sbprintf(&b, "perform f%d(x); ", i + 1)
		strings.write_string(&b, "return 1; end $$;\n")
	}
	for j in 0 ..< 200 do fmt.sbprintf(&b, "create view q%d as select f0(1) as r;\n", j)
	for j in 0 ..< 100 do fmt.sbprintf(&b, "create table c%d as select f0(1) as r;\n", j)
	cat := load_builtin()
	start := time.now()
	errors := apply_schema(cat, strings.to_string(b))
	took := time.since(start)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	testing.expectf(t, took < 2 * time.Second, "the schema took %v", took)
	want := make([dynamic]string)
	for i in 0 ..< 200 do append(&want, fmt.aprintf("Unique:t%d_u", i))
	expect_breaks(t, cat, "select r from q0", want[:])
	expect_breaks(t, cat, "select r from q199", want[:])
	expect_breaks(t, cat, "select r from c0", nil)
}

// Past the summary's bounds a statement can break anything, and says why: past so many nodes, so many violations held among them, or so
// many steps of settling groups, all told or in one group. The bounds are the catalog's, set small here, on a chain of 50 functions, each
// writing a table of its own and calling the next, which takes 100 nodes, holds about 1,300 violations and takes about as many steps; on a
// ring of 20, which takes 400 steps going round; and on a ring of 20 that each call a function the schema doesn't declare, whose 20 notes
// each of the 20 is given, 400 steps, where going round takes 80, and 400 notes held, where it holds no violation.
@(test)
past_the_summarys_bounds_a_statement_can_break_anything :: proc(t: ^testing.T) {
	b := strings.builder_make()
	for i in 0 ..< 50 do fmt.sbprintf(&b, "create table c%d (id int, v int constraint c%d_u unique);\n", i, i)
	for i := 49; i >= 0; i -= 1 {
		fmt.sbprintf(&b, "create function h%d(x int) returns int language plpgsql as $$ begin insert into c%d (v) values (x); ", i, i)
		if i < 49 do fmt.sbprintf(&b, "perform h%d(x); ", i + 1)
		strings.write_string(&b, "return 1; end $$;\n")
	}
	for i in 0 ..< 20 do fmt.sbprintf(&b, "create table r%d (id int, v int constraint r%d_u unique);\n", i, i)
	for i in 0 ..< 20 do fmt.sbprintf(&b, "create function g%d(x int) returns int language plpgsql as $$ begin insert into r%d (v) values (x); perform g%d(x); return 1; end $$;\n", i, i, (i + 1) % 20)
	for i in 0 ..< 20 do fmt.sbprintf(&b, "create function n%d(x int) returns int language plpgsql as $$ begin perform nope%d(x); perform n%d(x); return 1; end $$;\n", i, i, (i + 1) % 20)
	schema := strings.to_string(b)
	chain, ring := make([dynamic]string), make([dynamic]string)
	for i in 0 ..< 50 do append(&chain, fmt.aprintf("Unique:c%d_u", i))
	for i in 0 ..< 20 do append(&ring, fmt.aprintf("Unique:r%d_u", i))
	cat := load_builtin()
	errors := apply_schema(cat, schema)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	testing.expect(t, cat.summary_bound == Summary_Bound{SUMMARY_NODES, SUMMARY_HELD, SUMMARY_WORK})
	expect_breaks(t, cat, "select h0($1::int) as r", chain[:])
	expect_breaks(t, cat, "select g0($1::int) as r", ring[:])
	Past :: struct {
		bound: Summary_Bound,
		query: string,
	}
	for past in ([]Past {
		{{10, SUMMARY_HELD, SUMMARY_WORK}, "select h0($1::int) as r"},
		{{SUMMARY_NODES, 100, SUMMARY_WORK}, "select h0($1::int) as r"},
		{{SUMMARY_NODES, SUMMARY_HELD, 100}, "select h0($1::int) as r"},
		{{SUMMARY_NODES, SUMMARY_HELD, 50}, "select g0($1::int) as r"},
		{{SUMMARY_NODES, SUMMARY_HELD, 200}, "select n0($1::int) as r"},
		{{SUMMARY_NODES, 300, SUMMARY_WORK}, "select n0($1::int) as r"},
	}) {
		cat := load_builtin()
		apply_schema(cat, schema)
		cat.summary_bound = past.bound
		got := analyze(cat, past.query)
		testing.expectf(t, len(got.errors) == 0, "%v: %v", past.bound, got.errors)
		kinds: bit_set[Violation_Kind]
		for v in got.violations do kinds += {v.kind}
		testing.expectf(t, kinds == ~bit_set[Violation_Kind]{}, "%v: %s: %v", past.bound, past.query, got.violations)
		testing.expectf(t, slice.contains(got.notes, PAST_BOUND), "%v: %s: %v", past.bound, past.query, got.notes)
	}
}

// What runs one statement or another's, by the violations each gives, sorted: an analyzer test's way of saying what a statement can break.
@(private = "file")
expect_breaks :: proc(t: ^testing.T, cat: ^Catalog, query: string, want: []string, loc := #caller_location) {
	got := analyze(cat, query)
	testing.expectf(t, len(got.errors) == 0, "%s: %v", query, got.errors, loc = loc)
	names := make([dynamic]string)
	for v in got.violations do append(&names, fmt.aprintf("%v:%s", v.kind, v.name))
	slice.sort(names[:])
	sorted := slice.clone(want)
	slice.sort(sorted)
	testing.expectf(t, slice.equal(names[:], sorted), "%s: expected %v, got %v (%v)", query, sorted, names[:], got.notes, loc = loc)
}

// A trigger that writes into a view runs the view's own triggers and rules, and where neither takes the write instead, PostgreSQL writes a view
// that reads one table into that table.
@(test)
writes_into_a_view :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id serial primary key, v int constraint a_v_key unique, n int not null default 0, w int constraint a_w_check check (w > 0));
create table b (id int);
create view through as select id, v from a;
create view renamed (key, value, doubled) as select x.id, x.v, x.v * 2 from a x where x.v > 0;
create view starred as select * from a;
create view stacked as select value from renamed;
create view joined as select a.v from a join b on b.id = a.id;
create view instead as select id from b;
create function instead_f() returns trigger language plpgsql as $$ begin insert into a (w) values (new.id); return new; end $$;
create trigger instead_f instead of insert on instead for each row execute function instead_f();
create view ruled as select id from b;
create rule ruled as on insert to ruled do instead insert into a (w) values (new.id);
create view also as select id, v from a;
create rule also as on insert to also do also insert into a (w) values (new.id);
create table s (id int, v int);
create function s_through() returns trigger language plpgsql as $$ begin insert into through (v) values (new.v); return null; end $$;
create trigger s_through after insert on s for each row execute function s_through();
create table s2 (id int, v int);
create function s2_renamed() returns trigger language plpgsql as $$ begin insert into renamed values (new.id, new.v); update renamed set value = 1; return null; end $$;
create trigger s2_renamed after insert on s2 for each row execute function s2_renamed();
create table s3 (id int, v int);
create function s3_starred() returns trigger language plpgsql as $$ begin update starred set w = new.v; return null; end $$;
create trigger s3_starred after insert on s3 for each row execute function s3_starred();
create table s4 (id int, v int);
create function s4_stacked() returns trigger language plpgsql as $$ begin insert into stacked (value) values (new.v); return null; end $$;
create trigger s4_stacked after insert on s4 for each row execute function s4_stacked();
create table s5 (id int, v int);
create function s5_joined() returns trigger language plpgsql as $$ begin insert into joined (v) values (new.v); return null; end $$;
create trigger s5_joined after insert on s5 for each row execute function s5_joined();
create table s6 (id int, v int);
create function s6_instead() returns trigger language plpgsql as $$ begin insert into instead (id) values (new.v); return null; end $$;
create trigger s6_instead after insert on s6 for each row execute function s6_instead();
create table s7 (id int, v int);
create function s7_ruled() returns trigger language plpgsql as $$ begin insert into ruled (id) values (new.v); return null; end $$;
create trigger s7_ruled after insert on s7 for each row execute function s7_ruled();
create table s8 (id int, v int);
create function s8_also() returns trigger language plpgsql as $$ begin insert into also (id) values (new.v); return null; end $$;
create trigger s8_also after insert on s8 for each row execute function s8_also();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	// Into the one table it reads, by the names the columns have there; one that's no column of it isn't written.
	expect_breaks(t, cat, "insert into s (id, v) values ($1, $2)", {"Unique:a_v_key"})
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Unique:a_pkey", "Unique:a_v_key", "Not_Null:id"})
	expect_breaks(t, cat, "insert into s3 (id, v) values ($1, $2)", {"Check:a_w_check"})
	expect_breaks(t, cat, "insert into s4 (id, v) values ($1, $2)", {"Unique:a_v_key"})
	// A view of a join isn't written by itself: the write is refused.
	expect_breaks(t, cat, "insert into s5 (id, v) values ($1, $2)", {})
	// An `instead of` trigger and a `do instead` rule take the write; a `do also` rule's runs with it.
	expect_breaks(t, cat, "insert into s6 (id, v) values ($1, $2)", {"Check:a_w_check"})
	expect_breaks(t, cat, "insert into s7 (id, v) values ($1, $2)", {"Check:a_w_check"})
	expect_breaks(t, cat, "insert into s8 (id, v) values ($1, $2)", {"Unique:a_pkey", "Check:a_w_check", "Not_Null:id"})
}

// What a handler in a trigger can't take out of what it catches: a bare `raise;` in a block inside it re-raises what it caught, and a key or a
// foreign key that's `initially deferred` is checked at `commit`, after the handler is gone, as what an `initially deferred` constraint
// trigger writes is, even where it writes what the handler's own write did.
@(test)
what_a_handler_cant_take_out :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id serial primary key, v int constraint a_v_key unique);
create table late (id serial primary key, v int constraint late_v_key unique deferrable initially deferred);
create table p (id int primary key);
create table c (id serial primary key, p int constraint c_p_fkey references p (id) deferrable initially deferred);
create table s1 (id int, v int);
create function s1_f() returns trigger language plpgsql as $$ begin begin insert into a (v) values (new.v); exception when unique_violation then begin raise; end; end; return null; end $$;
create trigger s1_f after insert on s1 for each row execute function s1_f();
create table s2 (id int, v int);
create function s2_f() returns trigger language plpgsql as $$ begin begin insert into late (v) values (new.v); exception when unique_violation then null; end; return null; end $$;
create trigger s2_f after insert on s2 for each row execute function s2_f();
create table s3 (id int, v int);
create function s3_f() returns trigger language plpgsql as $$ begin begin insert into c (p) values (new.v); exception when foreign_key_violation then null; end; return null; end $$;
create trigger s3_f after insert on s3 for each row execute function s3_f();
create table s4 (id int, v int);
create function s4_f() returns trigger language plpgsql as $$ begin begin delete from p where id = new.v; exception when foreign_key_violation then null; end; return null; end $$;
create trigger s4_f after insert on s4 for each row execute function s4_f();
create table s5 (id int, v int);
create function s5_f() returns trigger language plpgsql as $$ begin begin insert into a (v) values (1); exception when unique_violation then null; end; return null; end $$;
create trigger s5_f after insert on s5 for each row execute function s5_f();
create function a_again() returns trigger language plpgsql as $$ begin if (select count(*) from a) < 2 then insert into a (v) values (1); end if; return null; end $$;
create constraint trigger a_again after insert on a deferrable initially deferred for each row execute function a_again();
create table s6 (id int, v int);
create function s6_f() returns trigger language plpgsql as $$ begin begin insert into p (id) values (new.v); exception when unique_violation then begin perform 1; end; end; return null; end $$;
create trigger s6_f after insert on s6 for each row execute function s6_f();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "insert into s1 (id, v) values ($1, $2)", {"Unique:a_v_key"})
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Unique:late_v_key"})
	expect_breaks(t, cat, "insert into s3 (id, v) values ($1, $2)", {"Foreign_Key:c_p_fkey"})
	expect_breaks(t, cat, "insert into s4 (id, v) values ($1, $2)", {"Foreign_Key:c_p_fkey"})
	expect_breaks(t, cat, "insert into s5 (id, v) values ($1, $2)", {"Unique:a_v_key"})
	// A handler that doesn't raise again takes out what it catches.
	expect_breaks(t, cat, "insert into s6 (id, v) values ($1, $2)", {"Not_Null:id"})
}

// A trigger runs the function of its name that takes no arguments, whichever others of the name are declared, before it or after.
@(test)
a_trigger_runs_the_function_without_arguments :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id serial primary key, v int constraint a_v_key unique);
create table s (id int, v int);
create function tf() returns trigger language plpgsql as $$ begin insert into a (v) values (new.v); return null; end $$;
create function tf(x int) returns int language sql as $$ select 1 $$;
create trigger tf after insert on s for each row execute function tf();
create table s2 (id int, v int);
create function tf2(x int) returns int language sql as $$ select 1 $$;
create function tf2() returns trigger language plpgsql as $$ begin insert into a (v) values (new.v); return null; end $$;
create trigger tf2 after insert on s2 for each row execute function tf2();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "insert into s (id, v) values ($1, $2)", {"Unique:a_v_key"})
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Unique:a_v_key"})
}

// A domain's checks and its `not null` hold for what code that runs casts to it, gives a PL/pgSQL variable of it, as it starts too, and writes to a
// column of it, an array of it holding each element to them; and so do those of a domain it's over, and one added with `alter domain`.
@(test)
what_code_that_runs_can_break_of_a_domain :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create domain posint as int constraint posint_check check (value > 0);
create domain small as posint constraint small_check check (value < 100);
create domain nnint as int not null;
create domain later as int;
alter domain later add constraint later_check check (value <> 7);
create table d (id serial primary key, p posint, l later[]);
create table s1 (id int, v int);
create function s1_f() returns trigger language plpgsql as $$ declare x posint; begin x := new.v; return null; end $$;
create trigger s1_f after insert on s1 for each row execute function s1_f();
create table s2 (id int, v int);
create function s2_f() returns trigger language plpgsql as $$ begin perform new.v::small; return null; end $$;
create trigger s2_f after insert on s2 for each row execute function s2_f();
create table s3 (id int, v int);
create function s3_f() returns trigger language plpgsql as $$ declare n nnint; begin return null; end $$;
create trigger s3_f after insert on s3 for each row execute function s3_f();
create table s4 (id int, v int);
create function s4_f() returns trigger language plpgsql as $$ begin insert into d (p) values (new.v); update d set l = array[new.v]; return null; end $$;
create trigger s4_f after insert on s4 for each row execute function s4_f();
create table s5 (id int, v int);
create function s5_f() returns trigger language plpgsql as $$ declare y public.later[] := array[new.v]; begin return null; end $$;
create trigger s5_f after insert on s5 for each row execute function s5_f();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "insert into s1 (id, v) values ($1, $2)", {"Check:posint_check"})
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Check:posint_check", "Check:small_check"})
	expect_breaks(t, cat, "insert into s3 (id, v) values ($1, $2)", {"Not_Null:"})
	expect_breaks(t, cat, "insert into s4 (id, v) values ($1, $2)", {"Check:posint_check", "Check:later_check"})
	expect_breaks(t, cat, "insert into s5 (id, v) values ($1, $2)", {"Check:later_check"})
	// A check added after a statement was typed counts for the next.
	more := apply_schema(cat, "alter domain small add constraint small_more check (value <> 5)")
	testing.expectf(t, len(more) == 0, "%v", more)
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Check:posint_check", "Check:small_check", "Check:small_more"})
}

// On PostgreSQL a trigger `after update of g`, where `g` is generated, runs for an update that sets a column `g` is made from.
@(test)
update_of_a_generated_column :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id serial primary key, v int constraint a_v_key unique);
create table b (id serial primary key, v int constraint b_v_key unique);
create table s (id int, v int, g int generated always as (v * 1) stored, h int generated always as (id + 1) stored);
create function af() returns trigger language plpgsql as $$ begin insert into a (v) values (new.g); return null; end $$;
create trigger af after update of g on s for each row execute function af();
create function bf() returns trigger language plpgsql as $$ begin insert into b (v) values (new.h); return null; end $$;
create trigger bf after update of h on s for each row execute function bf();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "update s set v = $1", {"Unique:a_v_key"})
	expect_breaks(t, cat, "update s set id = $1", {"Unique:b_v_key"})
}

// `get diagnostics new.slug = pg_context` in a `before` trigger sets a column of the row, as an assignment does.
@(test)
get_diagnostics_into_the_row :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table s (id int, v int, slug text constraint s_slug_key unique);
create function bf() returns trigger language plpgsql as $$ declare n int; begin get diagnostics n = row_count, new.slug = pg_context; return new; end $$;
create trigger bf before update on s for each row execute function bf();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "update s set v = $1", {"Unique:s_slug_key"})
}

// What code that runs writes is NULL for `date(null)` and `current_schema` with no schema on the path, and never for `now()`.
@(test)
nulls_code_that_runs_writes :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table n (d date not null, sch text not null default 'x', at timestamptz not null default now());
create table s1 (id int, v int);
create function s1_f() returns trigger language plpgsql as $$ begin insert into n (d) values (date(null)); return null; end $$;
create trigger s1_f after insert on s1 for each row execute function s1_f();
create table s2 (id int, v int);
create function s2_f() returns trigger language plpgsql set search_path = '' as $$ begin insert into public.n (d, sch) values (current_date, current_schema); return null; end $$;
create trigger s2_f after insert on s2 for each row execute function s2_f();
create table s3 (id int, v int);
create function s3_f() returns trigger language plpgsql as $$ begin insert into n (d, sch, at) values (current_date, current_user, now()); return null; end $$;
create trigger s3_f after insert on s3 for each row execute function s3_f();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "insert into s1 (id, v) values ($1, $2)", {"Not_Null:d"})
	expect_breaks(t, cat, "insert into s2 (id, v) values ($1, $2)", {"Not_Null:sch"})
	expect_breaks(t, cat, "insert into s3 (id, v) values ($1, $2)", {})
}

// An upsert's `do update set` writes the row that's there, which is held to what an update of those columns is: a key, a check, a foreign
// key, `not null`, and the foreign keys that refer to the row.
@(test)
an_upserts_set_can_break_what_an_update_can :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table teams (id int primary key);
create table u (id int primary key, email text constraint u_email_key unique, handle text constraint u_handle_key unique, n int not null default 0 constraint u_n_check check (n >= 0), team int constraint u_team_fkey references teams (id));
create table r (uid int constraint r_uid_fkey references u (id));
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set handle = $3", {"Unique:u_pkey", "Unique:u_handle_key"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set n = -1", {"Unique:u_pkey", "Check:u_n_check"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set team = $3", {"Unique:u_pkey", "Foreign_Key:u_team_fkey"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set n = null", {"Unique:u_pkey", "Check:u_n_check", "Not_Null:n"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set id = $3", {"Unique:u_pkey", "Foreign_Key:r_uid_fkey"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set email = $3", {"Unique:u_pkey", "Unique:u_email_key"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do nothing", {"Unique:u_pkey"})
	// Giving the key the conflict was on what was coming keeps it; another key given what was coming can meet a third row.
	expect_breaks(t, cat, "insert into u (id, email, handle) values ($1, $2, $3) on conflict (email) do update set email = excluded.email", {"Unique:u_pkey", "Unique:u_handle_key"})
	expect_breaks(t, cat, "insert into u (id, email) values ($1, $2) on conflict (email) do update set handle = excluded.handle", {"Unique:u_pkey", "Unique:u_handle_key"})
}

// Code calls functions other than by naming them: with `call`, through an operator, a cast or an aggregate of the schema's, by attribute
// notation, and by leaving out a parameter whose default calls one. Each runs the function, and a statement is held to what it can break.
// (A statement of a program can't use an operator of the schema's, nor attribute notation, which the compiler doesn't type: code that runs can.)
@(test)
functions_code_calls_other_than_by_name :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id serial primary key, v int constraint a_v_key unique);
create function addop(x int, y int) returns boolean language plpgsql as $$ begin insert into a (v) values (x); return true; end $$;
create operator === (leftarg = int, rightarg = int, function = addop);
create table s (id int, v int, own int);
create function adds(r s) returns int language plpgsql as $$ begin insert into a (v) values (r.v); return 1; end $$;
create function own(r s) returns int language plpgsql as $$ begin insert into a (v) values (r.v); return 1; end $$;
create function num(x int) returns int language plpgsql as $$ begin insert into a (v) values (x); return 1; end $$;
create function addw() returns int language plpgsql as $$ begin insert into a (v) values (1); return 1; end $$;
create function g(x int default addw()) returns int language plpgsql as $$ begin return x; end $$;
create procedure p(x int) language plpgsql as $$ begin insert into a (v) values (x); end $$;
create type box2 as (x int);
create function tobox(x int) returns box2 language plpgsql as $$ begin insert into a (v) values (x); return row(x); end $$;
create cast (int as box2) with function tobox(int);
create function accum(st int, x int) returns int language plpgsql as $$ begin insert into a (v) values (x); return coalesce(st, 0) + x; end $$;
create aggregate addall(int) (sfunc = accum, stype = int);
create aggregate accum(int) (sfunc = accum, stype = int);
create table t1 (id int, v int);
create function t1f() returns trigger language plpgsql as $$ begin perform new.v === 1; return null; end $$;
create trigger t1f after insert on t1 for each row execute function t1f();
create table t2 (id int, v int);
create function t2f() returns trigger language plpgsql as $$ begin perform x.adds from s x where x.id = new.id; return null; end $$;
create trigger t2f after insert on t2 for each row execute function t2f();
create table t3 (id int, v int);
create function t3f() returns trigger language plpgsql as $$ begin perform g(); return null; end $$;
create trigger t3f after insert on t3 for each row execute function t3f();
create table t4 (id int, v int);
create function t4f() returns trigger language plpgsql as $$ begin call p(new.v); return null; end $$;
create trigger t4f after insert on t4 for each row execute function t4f();
create table t5 (id int, v int);
create function t5f() returns trigger language plpgsql as $$ begin perform (new.v::int)::box2; perform addall(new.v); return null; end $$;
create trigger t5f after insert on t5 for each row execute function t5f();
create table t6 (id int, v int);
create function t6f() returns trigger language plpgsql as $$ begin perform x.own from s x; perform (new.v).num; return null; end $$;
create trigger t6f after insert on t6 for each row execute function t6f();
create table t7 (id int, v int);
create function t7f() returns trigger language plpgsql as $$ begin perform x.own from s x; perform new.v = 1; return null; end $$;
create trigger t7f after insert on t7 for each row execute function t7f();
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select (1::int)::box2", {"Unique:a_v_key"})
	expect_breaks(t, cat, "select addall(v) from s", {"Unique:a_v_key"})
	// An aggregate named as the function it's made of.
	expect_breaks(t, cat, "select accum(v) from s", {"Unique:a_v_key"})
	expect_breaks(t, cat, "select g()", {"Unique:a_v_key"})
	expect_breaks(t, cat, "call p(1)", {"Unique:a_v_key"})
	for table in ([]string{"t1", "t2", "t3", "t4", "t5", "t6"}) {
		expect_breaks(t, cat, fmt.tprintf("insert into %s (id, v) values ($1::int, $2::int)", table), {"Unique:a_v_key"})
	}
	// A column of the row's wins over a function of its name, and `=` isn't the schema's.
	expect_breaks(t, cat, "insert into t7 (id, v) values ($1::int, $2::int)", {})
	expect_breaks(t, cat, "select x.own from s x", {})
	expect_breaks(t, cat, "select 1 = 1", {})
	// A cast `as assignment` runs where a value of what it's from is written to a column of what it's to, as the trigger's `new.v` is; which value
	// a write gives isn't known there, so any write of the column counts. Dropped, it doesn't run.
	more := apply_schema(cat, `
create type box3 as (x int);
create function tobox3(x int) returns box3 language plpgsql as $$ begin insert into a (v) values (x); return row(x); end $$;
create cast (int as box3) with function tobox3(int) as assignment;
create table bx (b box3);
create table t8 (id int, v int);
create function t8f() returns trigger language plpgsql as $$ begin insert into bx (b) values (new.v); return null; end $$;
create trigger t8f after insert on t8 for each row execute function t8f();
`)
	testing.expectf(t, len(more) == 0, "%v", more)
	expect_breaks(t, cat, "insert into t8 (id, v) values ($1::int, $2::int)", {"Unique:a_v_key"})
	more = apply_schema(cat, `
drop cast (int as box3);
drop cast (int as box2);
drop operator === (int, int);
drop aggregate addall(int);
`)
	testing.expectf(t, len(more) == 0, "%v", more)
	for table in ([]string{"t1", "t8"}) {
		expect_breaks(t, cat, fmt.tprintf("insert into %s (id, v) values ($1::int, $2::int)", table), {})
	}
	expect_breaks(t, cat, "select (1::int)::box2", {})
}

// A write into a view with `on conflict` isn't the same write as one without it: what each breaks is its own, whichever a program has first.
@(test)
a_view_write_with_on_conflict_is_its_own :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id int primary key, v int constraint a_v_key unique);
create view av as select id, v from a;
create function g1() returns int language plpgsql as $$ begin insert into av (id, v) values (2, 1) on conflict do nothing; return 1; end $$;
create function g2() returns int language plpgsql as $$ begin insert into av (id, v) values (3, 1); return 1; end $$;
create function g3() returns int language plpgsql as $$ begin insert into av (id, v) values (3, 1) on conflict (v) do nothing; return 1; end $$;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select g1() as r", {})
	expect_breaks(t, cat, "select g2() as r", {"Unique:a_pkey", "Unique:a_v_key"})
	expect_breaks(t, cat, "select g3() as r", {"Unique:a_pkey"})
	expect_breaks(t, cat, "select g1() + g2() + g3() as r", {"Unique:a_pkey", "Unique:a_v_key"})
}

// What a write breaks is cached by what's written, and a column's name can hold any character: `"x,y"` is one column, not `x` and `y`, for a
// write a function makes and for the foreign keys an update of a table's columns can break.
@(test)
a_column_named_with_a_comma_is_one_column :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table t (x int constraint t_x_key unique, y int, "x,y" int);
create function g1() returns int language plpgsql as $$ begin insert into t ("x,y") values (1); return 1; end $$;
create function g2() returns int language plpgsql as $$ begin insert into t (x, y) values (1, 1); return 1; end $$;
create table c (x int constraint c_x_fkey references t (x));
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select g1() as r", {})
	expect_breaks(t, cat, "select g2() as r", {"Unique:t_x_key"})
	expect_breaks(t, cat, "select g1() + g2() as r", {"Unique:t_x_key"})
	expect_breaks(t, cat, `update t set "x,y" = $1`, {})
	expect_breaks(t, cat, "update t set x = $1, y = $2", {"Unique:t_x_key", "Foreign_Key:c_x_fkey"})
}

// A view is bound to what it reads, as PostgreSQL binds it: renamed, moved to another schema, or with another table made with its old name, a
// write into the view still goes on to it, and a column of it renamed is still the view's column.
@(test)
a_view_is_bound_to_what_it_reads :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create schema other;
create table a1 (id int, v int constraint a1_v_key unique);
create view av1 as select id, v from a1;
alter table a1 rename to a1b;
create table a2 (id int, v int);
create view av2 as select id, v from a2;
alter table a2 rename column v to w;
alter table a2 add constraint a2_w_key unique (w);
create table a3 (id int, v int constraint a3_v_key unique);
create view av3 as select id, v from a3;
alter table a3 rename to a3_old;
create table a3 (id int, v int);
create table a4 (id int, v int constraint a4_v_key unique);
create view av4 as select id, v from a4;
alter table a4 set schema other;
create function g1() returns int language plpgsql as $$ begin insert into av1 (id, v) values (2, 1); return 1; end $$;
create function g2() returns int language plpgsql as $$ begin insert into av2 (id, v) values (2, 1); return 1; end $$;
create function g3() returns int language plpgsql as $$ begin insert into av3 (id, v) values (2, 1); return 1; end $$;
create function g4() returns int language plpgsql as $$ begin insert into av4 (id, v) values (2, 1); return 1; end $$;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select g1() as r", {"Unique:a1_v_key"})
	expect_breaks(t, cat, "select g2() as r", {"Unique:a2_w_key"})
	expect_breaks(t, cat, "select g3() as r", {"Unique:a3_v_key"})
	expect_breaks(t, cat, "select g4() as r", {"Unique:a4_v_key"})
}

// What a function's code does is worked out against the schema as it is when a statement asks, not as it was when a view that calls it was
// made: `x.f` calls `f(s)` once there's such a function and no column `f`, and doesn't once a column `f` is added.
@(test)
what_code_does_is_worked_out_again_after_the_schema_changes :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id int, v int constraint a_v_key unique);
create table s1 (id int);
create function g1() returns int language plpgsql as $$ begin perform x.f1 from s1 x; return 1; end $$;
create view vg1 as select g1() as r;
create function f1(s1) returns int language plpgsql as $$ begin insert into a (v) values (1); return 1; end $$;
create table s2 (id int, f2 int);
create function f2(s2) returns int language plpgsql as $$ begin insert into a (v) values (1); return 1; end $$;
create function g2() returns int language plpgsql as $$ begin perform x.f2 from s2 x; return 1; end $$;
create view vg2 as select g2() as r;
alter table s2 drop column f2;
create table s3 (id int);
create function f3(s3) returns int language plpgsql as $$ begin insert into a (v) values (1); return 1; end $$;
create function g3() returns int language plpgsql as $$ begin perform x.f3 from s3 x; return 1; end $$;
create view vg3 as select g3() as r;
alter table s3 add column f3 int;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select g1() as r", {"Unique:a_v_key"})
	expect_breaks(t, cat, "select g2() as r", {"Unique:a_v_key"})
	expect_breaks(t, cat, "select g3() as r", {})
}

// Three more ways code runs a function it doesn't name: attribute notation with the table's schema, `public.s.f`; a simple `case`, which
// compares with `=`; and a join's `using` or `natural`, which compare the columns with `=`.
@(test)
functions_code_calls_through_case_join_and_three_names :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (id int, v int constraint a_v_key unique);
create table s (id int);
create function f(s) returns int language plpgsql as $$ begin insert into a (v) values (1); return 1; end $$;
create function g1() returns int language plpgsql as $$ begin perform public.s.f from s; return 1; end $$;
create type pt as (x int);
create function pt_eq(pt, pt) returns boolean language plpgsql as $$ begin insert into a (v) values (1); return true; end $$;
create operator = (leftarg = pt, rightarg = pt, function = pt_eq);
create function g2() returns int language plpgsql as $$ begin return case row(1)::pt when row(1)::pt then 1 else 0 end; end $$;
create table t1 (p pt);
create table t2 (p pt);
create function g3() returns int language plpgsql as $$ begin perform 1 from t1 join t2 using (p); return 1; end $$;
create function g4() returns int language plpgsql as $$ begin perform 1 from t1 natural join t2; return 1; end $$;
create function g5() returns int language plpgsql as $$ begin return case when 1 > 0 then 1 else 0 end; end $$;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for query in ([]string{"select g1() as r", "select g2() as r", "select g3() as r", "select g4() as r"}) do expect_breaks(t, cat, query, {"Unique:a_v_key"})
	// A `case` with no value compares nothing.
	expect_breaks(t, cat, "select g5() as r", {})
}

// A domain's checks hold for what a function is given and returns as one, called from code or from a program's own statement, and for each
// field of a composite of one, written to a column or cast; and the functions a domain's check calls run where it's checked. A program's own
// cast to one stays out of its type. (A SQL function that never reads a parameter of one can be inlined without the check; it's counted.)
@(test)
a_domain_a_function_takes_or_returns_or_a_composite_holds :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create domain posint as int constraint posint_check check (value > 0);
create function h(x int) returns posint language plpgsql as $$ begin return x; end $$;
create function hs(x int) returns posint language sql as $$ select x $$;
create function g1() returns int language plpgsql as $$ begin perform h(-1); return 1; end $$;
create type ct as (p posint);
create table t (c ct, cs ct[]);
create function g3() returns int language plpgsql as $$ begin insert into t (c) values (row(-1)); return 1; end $$;
create function g4() returns int language plpgsql as $$ begin insert into t (cs) values (array[row(-1)::ct]); return 1; end $$;
create function hp(x posint) returns int language plpgsql as $$ begin return 1; end $$;
create function hpu(x posint) returns int language sql as $$ select x + 1 $$;
create function ho(x int, out y posint) language plpgsql as $$ begin y := x; end $$;
create function ht(x int) returns table (r posint) language sql as $$ select x $$;
create function g6() returns int language plpgsql as $$ begin perform row(-1)::ct; return 1; end $$;
create table a (id int, v int constraint a_v_key unique);
create function bad(x int) returns boolean language plpgsql as $$ begin insert into a (v) values (x); return true; end $$;
create domain dd as int constraint dd_check check (bad(value));
create function g7() returns int language plpgsql as $$ begin perform 1::dd; return 1; end $$;
create function plain(x int) returns int language sql as $$ select x $$;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	for query in ([]string{"select g1() as r", "select hs(-1) as r", "select g3() as r", "select g4() as r", "select hp(-1) as r", "select hpu(-1) as r", "select ho(-1) as r", "select r from ht(-1)", "select g6() as r"}) {
		expect_breaks(t, cat, query, {"Check:posint_check"})
	}
	expect_breaks(t, cat, "select g7() as r", {"Check:dd_check", "Unique:a_v_key"})
	expect_breaks(t, cat, "select plain(-1) as r", {})
	expect_breaks(t, cat, "select (-1)::posint as r", {})
}

// What an `initially deferred` constraint trigger runs comes at `commit`, past a handler around the write that queued it, and so does what that
// runs in turn, by a trigger that isn't deferred or by another that is, even where it's a write met again on its way.
@(test)
what_comes_at_commit_through_a_cycle_passes_a_handler :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, `
create table a (v int constraint a_v_key unique);
create table b (x int);
create function to_b() returns trigger language plpgsql as $$ begin insert into b values (new.v); return null; end $$;
create constraint trigger a_def after insert on a deferrable initially deferred for each row execute function to_b();
create function back_to_a() returns trigger language plpgsql as $$ begin insert into a (v) values (1); return null; end $$;
create trigger b_ins after insert on b for each row execute function back_to_a();
create function f() returns int language plpgsql as $$ begin begin insert into a (v) values (1); exception when unique_violation then null; end; return 1; end $$;
create table t0 (id int, v int constraint t0_u unique);
create table t1 (id int, v int constraint t1_u unique);
create function tg0() returns trigger language plpgsql as $$ begin insert into t0 (v) values (new.v); return null; end $$;
create constraint trigger tg0 after insert on t0 deferrable initially deferred for each row execute function tg0();
create function tg1() returns trigger language plpgsql as $$ begin begin insert into t0 (v) values (new.v); exception when unique_violation then null; end; return null; end $$;
create constraint trigger tg1 after insert on t1 deferrable initially deferred for each row execute function tg1();
create function g() returns int language plpgsql as $$ begin begin insert into b values (1); exception when unique_violation then null; end; return 1; end $$;
create table k0 (id int, v int constraint k0_u unique);
create table k1 (id int, v int constraint k1_u unique);
create table k2 (id int, v int constraint k2_u unique);
create function kh(x int) returns int language plpgsql as $$ begin insert into k0 (v) values (x); insert into k1 (v) values (x); insert into k2 (v) values (x); return 1; end $$;
create function ktg() returns trigger language plpgsql as $$ begin perform kh(new.v); return null; end $$;
create constraint trigger ktg0 after insert on k0 deferrable initially deferred for each row execute function ktg();
create constraint trigger ktg2 after insert on k2 deferrable initially deferred for each row execute function ktg();
create function kw0(x int) returns int language plpgsql as $$ begin insert into k0 (v) values (x); return 1; end $$;
create function kw2(x int) returns int language plpgsql as $$ begin insert into k2 (v) values (x); return 1; end $$;
`)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	expect_breaks(t, cat, "select f() as r", {"Unique:a_v_key"})
	expect_breaks(t, cat, "insert into t1 (v) values ($1)", {"Unique:t1_u", "Unique:t0_u"})
	// A write that isn't deferred, in a handler, met again through one that is: the handler takes out the first, not what comes at `commit`.
	expect_breaks(t, cat, "select g() as r", {"Unique:a_v_key"})
	// Two tables whose deferred triggers call a function that writes them both, and a third: what it breaks comes at `commit` from each, by
	// the statement's own write and by the function's, which is one of the group.
	Kept :: struct {
		query: string,
		want:  [3]Violation,
	}
	for &each in ([]Kept {
		{"insert into k0 (v) values ($1)", {{.Unique, "k0_u", "k0", false}, {.Unique, "k1_u", "k1", true}, {.Unique, "k2_u", "k2", true}}},
		{"insert into k2 (v) values ($1)", {{.Unique, "k2_u", "k2", false}, {.Unique, "k1_u", "k1", true}, {.Unique, "k0_u", "k0", true}}},
		{"select kw0($1::int) as r", {{.Unique, "k0_u", "k0", false}, {.Unique, "k1_u", "k1", true}, {.Unique, "k2_u", "k2", true}}},
		{"select kw2($1::int) as r", {{.Unique, "k2_u", "k2", false}, {.Unique, "k0_u", "k0", true}, {.Unique, "k1_u", "k1", true}}},
	}) {
		got := analyze(cat, each.query)
		testing.expectf(t, slice.equal(got.violations, each.want[:]), "%s: %v", each.query, got.violations)
	}
}

// A statement's type is what it can break, whichever statements come before it in a program: each is typed here in one order, in the other,
// and alone, against schemas with calls and writes that come back on themselves, handlers, `initially deferred` triggers, views and `on
// conflict`. The second gave `insert into t1` a `t0_u` or not by which statements came first, when a write met again on its way was cut short.
@(test)
a_statements_type_doesnt_depend_on_what_came_before :: proc(t: ^testing.T) {
	Case :: struct {
		schema: string,
		stmts:  []string,
		note:   string, // what each of them says, if anything is meant to be
	}
	cases := []Case {
		{`
create table t0 (id int, v int constraint t0_u unique);
create table t1 (id int, v int constraint t1_u unique);
create table t2 (id int, v int constraint t2_u unique);
create table t3 (id int, v int constraint t3_u unique);
create view v0 as select id, v from t0;
create view v1 as select id, v from t1;
create view v2 as select id, v from t2;
create function f0(x int) returns int language plpgsql as $$ begin perform f1(x); begin insert into v2 (v) values (x); exception when unique_violation then null; end; return 1; end $$;
create function f1(x int) returns int language plpgsql as $$ begin insert into v0 (v) values (x) on conflict do nothing; perform f2(x); return 1; end $$;
create function f2(x int) returns int language plpgsql as $$ begin begin perform f0(x); exception when unique_violation then null; end; insert into t3 (v) values (x); return 1; end $$;
create function tg0() returns trigger language plpgsql as $$ begin begin insert into t1 (v) values (new.v); exception when unique_violation then null; end; perform f2(new.v); return null; end $$;
create constraint trigger tg0 after insert on t0 deferrable initially deferred for each row execute function tg0();
create function tg1() returns trigger language plpgsql as $$ begin insert into v0 (v) values (new.v); return null; end $$;
create trigger tg1 after insert on t1 for each row execute function tg1();
create function tg2() returns trigger language plpgsql as $$ begin begin insert into t0 (v) values (new.v); exception when unique_violation then null; end; insert into t2 (v) values (new.v) on conflict (v) do nothing; return null; end $$;
create constraint trigger tg2 after insert on t2 deferrable initially deferred for each row execute function tg2();
create function tg3() returns trigger language plpgsql as $$ begin begin insert into v1 (v) values (new.v); exception when unique_violation then null; end; return null; end $$;
create trigger tg3 after insert on t3 for each row execute function tg3();
`, {"insert into t0 (v) values ($1)", "insert into t1 (v) values ($1)", "insert into t2 (v) values ($1)", "insert into t3 (v) values ($1)", "select f0($1::int) as r", "select f1($1::int) as r", "select f2($1::int) as r", "delete from t1", "update t2 set v = $1"}, ""},
		{`
create table t0 (id int, v int constraint t0_u unique);
create view v0 as select id, v from t0;
create table t1 (id int, v int constraint t1_u unique);
create view v1 as select id, v from t1;
create table t2 (id int, v int constraint t2_u unique);
create view v2 as select id, v from t2;
create function f0(x int) returns int language plpgsql as $$ begin perform f1(x); return 1; end $$;
create function f1(x int) returns int language plpgsql as $$ begin insert into t1 (v) values (x); insert into t0 (v) values (x); perform f1(x); return 1; end $$;
create function tg0() returns trigger language plpgsql as $$ begin insert into t2 (v) values (new.v); return null; end $$;
create constraint trigger tg0 after insert on t0 deferrable initially deferred for each row execute function tg0();
create function tg1() returns trigger language plpgsql as $$ begin insert into t1 (v) values (new.v); begin perform f1(new.v); exception when unique_violation then null; end; insert into t1 (v) values (new.v); return null; end $$;
create trigger tg1 after insert on t1 for each row execute function tg1();
create function tg2() returns trigger language plpgsql as $$ begin perform f1(new.v); begin insert into t0 (v) values (new.v); exception when unique_violation then null; end; begin insert into t1 (v) values (new.v); exception when unique_violation then null; end; return null; end $$;
create trigger tg2 after insert on t2 for each row execute function tg2();
`, {"insert into t0 (v) values ($1)", "insert into t1 (v) values ($1)", "insert into t2 (v) values ($1)", "select f0($1::int) as r", "select f1($1::int) as r"}, ""},
		// What one of a group says is said by a statement that comes in by another, in the same order: only `f2` calls `nope`, and `f0` `nada`.
		{`
create table t0 (id int, v int constraint t0_u unique);
create function f0(x int) returns int language plpgsql as $$ begin insert into t0 (v) values (x); perform nada(x); perform f1(x); return 1; end $$;
create function f1(x int) returns int language plpgsql as $$ begin perform f2(x); return 1; end $$;
create function f2(x int) returns int language plpgsql as $$ begin perform nope(x); perform f0(x); return 1; end $$;
create function tg0() returns trigger language plpgsql as $$ begin perform f1(new.v); return null; end $$;
create trigger tg0 after insert on t0 for each row execute function tg0();
`, {"select f0($1::int) as r", "select f1($1::int) as r", "select f2($1::int) as r", "insert into t0 (v) values ($1)"}, "it calls `nope`, which the schema doesn't declare"},
		// A member that's given few of what the group gives, as a handler takes the rest out: `f0` is given the other five checks of 21, last first.
		{`
create table t0 (id int, v int constraint t0_a unique, w int constraint t0_b unique, x int constraint t0_c unique, c int constraint t0_k check (c > 0));
create table t1 (id int, v int constraint t1_a unique, w int constraint t1_b unique, x int constraint t1_c unique, c int constraint t1_k check (c > 0));
create table t2 (id int, v int constraint t2_a unique, w int constraint t2_b unique, x int constraint t2_c unique, c int constraint t2_k check (c > 0));
create table t3 (id int, v int constraint t3_a unique, w int constraint t3_b unique, x int constraint t3_c unique, c int constraint t3_k check (c > 0));
create table t4 (id int, v int constraint t4_a unique, w int constraint t4_b unique, x int constraint t4_c unique, c int constraint t4_k check (c > 0));
create table t5 (id int, v int constraint t5_a unique, w int constraint t5_b unique, x int constraint t5_c unique, c int constraint t5_k check (c > 0));
create function f0(x int) returns int language plpgsql as $$ begin insert into t0 (v, w, x, c) values (x, x, x, x); begin perform f5(x); exception when unique_violation then null; end; return 1; end $$;
create function f1(x int) returns int language plpgsql as $$ begin insert into t1 (v, w, x, c) values (x, x, x, x); perform f0(x); return 1; end $$;
create function f2(x int) returns int language plpgsql as $$ begin insert into t2 (v, w, x, c) values (x, x, x, x); perform f1(x); return 1; end $$;
create function f3(x int) returns int language plpgsql as $$ begin insert into t3 (v, w, x, c) values (x, x, x, x); perform f2(x); return 1; end $$;
create function f4(x int) returns int language plpgsql as $$ begin insert into t4 (v, w, x, c) values (x, x, x, x); perform f3(x); return 1; end $$;
create function f5(x int) returns int language plpgsql as $$ begin insert into t5 (v, w, x, c) values (x, x, x, x); perform f4(x); return 1; end $$;
`, {"select f0($1::int) as r", "select f1($1::int) as r", "select f2($1::int) as r", "select f3($1::int) as r", "select f4($1::int) as r", "select f5($1::int) as r"}, ""},
	}
	said :: proc(got: Analysis) -> string {
		return fmt.aprintf("%v %v", got.violations, got.notes)
	}
	for c in cases {
		forward := load_builtin()
		errors := apply_schema(forward, c.schema)
		testing.expectf(t, len(errors) == 0, "%v", errors)
		backward := load_builtin()
		errors = apply_schema(backward, c.schema)
		first := make([]string, len(c.stmts))
		for query, i in c.stmts {
			got := analyze(forward, query)
			first[i] = said(got)
			if c.note != "" do testing.expectf(t, slice.contains(got.notes, c.note), "%s: %v", query, got.notes)
		}
		for i := len(c.stmts) - 1; i >= 0; i -= 1 {
			then := said(analyze(backward, c.stmts[i]))
			testing.expectf(t, then == first[i], "%s: first %s, last %s", c.stmts[i], first[i], then)
		}
		for query, i in c.stmts {
			alone := load_builtin()
			errors = apply_schema(alone, c.schema)
			got := said(analyze(alone, query))
			testing.expectf(t, got == first[i], "%s: alone %s, in a program %s", query, got, first[i])
		}
	}
	// And what `f0` is given there is in the group's order, not in the order it came.
	cat := load_builtin()
	apply_schema(cat, cases[len(cases) - 1].schema)
	got := analyze(cat, "select f0($1::int) as r")
	names := make([dynamic]string)
	for v in got.violations do append(&names, v.name)
	testing.expectf(t, slice.equal(names[:], []string{"t0_a", "t0_b", "t0_c", "t0_k", "t1_k", "t2_k", "t3_k", "t4_k", "t5_k"}), "%v", names[:])
}
