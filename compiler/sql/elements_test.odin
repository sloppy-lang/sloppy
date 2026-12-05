#+build !wasi
package sql

import "core:fmt"
import "core:testing"

@(private = "file")
ELEMENT_SCHEMA := `
create domain tag_list as text[] check (array_position(value, null) is null);
create table posts (
  id bigint primary key,
  author bigint,
  tags text[] not null,
  checked text[] not null check (array_position(checked, null) is null),
  counted text[] check (cardinality(array_remove(counted, null)) = cardinality(counted)),
  removed text[] check (array_remove(removed, null) = removed),
  positions text[] check (cardinality(array_positions(positions, NULL)) = 0),
  either text[] check (either is null or array_position(either, null) is null),
  lengthy text[] check (array_length(array_remove(lengthy, null), 1) = array_length(lengthy, 1)),
  all_of text[] check (null <> all (all_of)),
  domained tag_list,
  later text[],
  unchecked text[],
  constraint capped check (cardinality(later) < 10 and array_position(later, null) is null)
);
alter table posts add constraint not_yet check (array_position(unchecked, null) is null) not valid;
create table authors (id bigint primary key, name text not null, nick text);
create view clean as select id, array_remove(tags, null) as tags, tags as raw from posts;
`

// Which arrays the analyzer can say have no NULL element, from the schema and from the query, and which it leaves as they may.
@(test)
elements_not_null :: proc(t: ^testing.T) {
	cat := load_builtin()
	errors := apply_schema(cat, ELEMENT_SCHEMA)
	testing.expectf(t, len(errors) == 0, "%v", errors)
	Case :: struct {
		query: string,
		want:  []bool, // per column
	}
	cases := []Case {
		{"select tags, checked, counted, removed, positions, either, domained, later from posts", {false, true, true, true, true, true, true, true}},
		// `array_length` is NULL for `{}`, so `{NULL}` passes; `<> all` is NULL for any array with something in it; `not valid` leaves old rows alone.
		{"select lengthy, all_of, unchecked from posts", {false, false, false}},
		{"select array_remove(tags, null), array_remove(tags, 'x'), array_remove(checked, 'x') from posts", {true, false, true}},
		{"select array[1, 2], array[1, null], array[id, author], '{a,b}'::text[], '{a,NULL}'::text[], '{\"NULL\"}'::text[], '{a,null}'::text[] from posts", {true, false, false, true, false, true, false}},
		{"select array_append(checked, 'x'), array_append(checked, null), array_append(tags, 'x'), array_cat(checked, domained), checked || 'x'::text, checked || tags from posts", {true, false, false, true, true, false}},
		{"select string_to_array('a,b', ','), string_to_array('a,b', ',', 'b'), regexp_split_to_array('a b', ' '), array_positions(tags, null), regexp_match('a', '(b)?') from posts", {true, false, true, true, false}},
		{"select coalesce(array_remove(tags, null), '{}'), coalesce(tags, '{}'), case when id > 1 then checked else '{}' end from posts", {true, false, true}},
		{"select tags::varchar[], checked::varchar[], tags::tag_list from posts", {false, true, true}},
		// Aggregates: of what can't be NULL, of what a left join can leave out, and what a `filter` leaves out.
		{"select array_agg(p.id), array_agg(p.author), array_agg(p.author) filter (where p.author is not null), array_agg(p.author) filter (where p.author > 0) from posts p group by p.tags", {true, false, true, true}},
		{"select array_agg(a.name) from posts p join authors a on a.id = p.author", {true}},
		{"select array_agg(a.name) from posts p left join authors a on a.id = p.author", {false}},
		{"select array_agg(a.name), array_agg(a.nick) from authors a left join posts p on p.author = a.id", {true, false}},
		{"select array(select a.name from authors a), array(select a.nick from authors a), array(select x from unnest(p.checked) x) from posts p", {true, false, true}},
		// Through subqueries, `with`, views and `union`, and from what `where` says.
		{"select s.tags from (select array_remove(tags, null) as tags from posts) s", {true}},
		{"with w as (select checked from posts) select checked from w", {true}},
		{"select tags, raw from clean", {true, false}},
		{"select checked from posts union all select tags from posts", {false}},
		{"select checked from posts union all select domained from posts", {true}},
		{"select tags from posts where array_position(tags, null) is null", {true}},
		{"select p.tags from posts p join authors a on a.id = p.author and cardinality(array_remove(p.tags, null)) = cardinality(p.tags)", {true}},
		{"select tags from posts where id > 0 or array_position(tags, null) is null", {false}},
		{"select tags[1:2], checked[1:2] from posts", {false, true}},
		// The far side of an outer join can be NULL as a whole, which doesn't change what's in it.
		{"select p.checked from authors a left join posts p on p.author = a.id", {true}},
	}
	for c in cases {
		result := analyze(cat, c.query)
		testing.expectf(t, len(result.errors) == 0, "%s: %v", c.query, result.errors)
		if len(result.errors) > 0 do continue
		got := make([]bool, len(result.columns), context.temp_allocator)
		for column, i in result.columns do got[i] = column.elements_not_null
		testing.expectf(t, fmt.tprint(got) == fmt.tprint(c.want), "%s: elements not null %v, want %v", c.query, got, c.want)
	}
	// An element taken out of an array can be NULL where the array's can.
	Element :: struct {
		query:    string,
		nullable: []bool,
	}
	elements := []Element {
		// In what's selected, beside another `unnest` of a longer array, it's NULL past its end.
		{"select unnest(checked) from posts", {true}},
		{"select x from posts, unnest(tags) x", {true}},
		{"select x from posts, unnest(checked) x", {false}},
		{"select id from posts where id = any($1)", {false}},
		{"select id = any(tags::bigint[]), id = any(array[1, 2]), id = any(array_remove(tags::bigint[], null)) from posts", {true, false, false}},
	}
	for e in elements {
		result := analyze(cat, e.query)
		testing.expectf(t, len(result.errors) == 0, "%s: %v", e.query, result.errors)
		if len(result.errors) > 0 do continue
		got := make([]bool, len(result.columns), context.temp_allocator)
		for column, i in result.columns do got[i] = column.nullable
		testing.expectf(t, fmt.tprint(got) == fmt.tprint(e.nullable), "%s: nullable %v, want %v", e.query, got, e.nullable)
	}
	// A list of optionals goes only where it's written to a column that can hold a NULL element: not one a `check` or a `column` line rules them out of,
	// and not where it's only compared.
	Written :: struct {
		query: string,
		takes: []bool, // per parameter
	}
	writes := []Written {
		// A check added `not valid` holds for what's written, if not for what's there.
		{"update posts set tags = $1, checked = $2, later = $3, domained = $4, unchecked = $5, lengthy = $6 where id = $7", {true, false, false, false, false, true, false}},
		{"insert into posts (id, tags, checked) values ($1, $2, $3)", {false, true, false}},
		{"insert into posts (id, tags, checked) values ($1, $2, '{}') on conflict (id) do update set tags = $3", {false, true, true}},
		{"select id from posts where tags = $1 or id = any($2) or tags && $3", {false, false, false}},
	}
	for w in writes {
		result := analyze(cat, w.query, stated = []string{"public.posts.removed"})
		testing.expectf(t, len(result.errors) == 0, "%s: %v", w.query, result.errors)
		got := make([]bool, len(result.params), context.temp_allocator)
		for p, i in result.params do got[i] = p.elements_nullable
		testing.expectf(t, fmt.tprint(got) == fmt.tprint(w.takes), "%s: takes optional items %v, want %v", w.query, got, w.takes)
	}
	stated_write := analyze(cat, "update posts set removed = $1, tags = $2", stated = []string{"public.posts.removed"})
	testing.expectf(t, len(stated_write.params) == 2 && !stated_write.params[0].elements_nullable && stated_write.params[1].elements_nullable, "%v", stated_write.params)
	// A `column` line says it of a table's column, wherever the column is read.
	stated := analyze(cat, "select tags, (select tags from posts limit 1) as again from posts", stated = []string{"public.posts.tags"})
	testing.expectf(t, len(stated.columns) == 2 && stated.columns[0].elements_not_null && stated.columns[1].elements_not_null, "%v", stated.columns)
	// Renaming the column keeps its check's say, and dropping the check takes it away.
	testing.expect(t, len(apply_schema(cat, "alter table posts rename column checked to sure;")) == 0)
	renamed := analyze(cat, "select sure from posts")
	testing.expect(t, len(renamed.columns) == 1 && renamed.columns[0].elements_not_null)
	testing.expect(t, len(apply_schema(cat, "alter table posts validate constraint not_yet; alter table posts drop constraint capped;")) == 0)
	after := analyze(cat, "select unchecked, later from posts")
	testing.expectf(t, len(after.columns) == 2 && after.columns[0].elements_not_null && !after.columns[1].elements_not_null, "%v", after.columns)
}
