#+build !wasi
package sql

import "core:strings"
import "core:testing"

// The compiler's own collation orders as the extension does: by value, `1.0` and `1.00` alike, and text that isn't a number after every number.
@(test)
decimal_text_compares_by_value :: proc(t: ^testing.T) {
	cases := [][3]string{{"9.00", "10.00", "-"}, {"1.0", "1.00", "="}, {"-1.5", "-1.25", "-"}, {"-0.00", "0", "="}, {"0.5", "0.45", "+"}, {"+3", "3.000", "="}, {"12345678901234567890.1", "12345678901234567890.01", "+"}, {"abc", "1", "+"}, {".5", "0.5", "="}}
	for c in cases {
		got := decimal_compare(c[0], c[1])
		want := c[2] == "-" ? -1 : (c[2] == "+" ? 1 : 0)
		testing.expectf(t, got == want, "%s against %s: %d", c[0], c[1], got)
		testing.expectf(t, decimal_compare(c[1], c[0]) == -want, "%s against %s, the other way", c[1], c[0])
	}
}

// Where what's ordered by ends, and where a call does with its `filter` and `over`: the edits for a `Decimal` go there.
@(test)
expressions_and_calls_end_where_sqlite_reads_them_to :: proc(t: ^testing.T) {
	ends := [][2]string {
		{"order by total desc", "total"},
		{"order by coalesce(a, ')') -- last\n", "coalesce(a, ')')"},
		{"order by case when x then a else b end nulls last", "case when x then a else b end"},
		{"over (order by sum(a)) as w", "sum(a)"},
		{"group by i.price, name", "i.price"},
		{"order by \"odd ) name\" limit 3", "\"odd ) name\""},
		{"order by x /* why */, y", "x"},
	}
	for c in ends {
		text, want := c[0], c[1]
		at := strings.index(text, want)
		testing.expectf(t, expression_end(text, at) == at + len(want), "%q ends at %d", text, expression_end(text, at))
	}
	calls := [][3]string {
		{"select sum(price) from t", "sum", "sum(price)"},
		{"select sum (distinct price) filter (where p > 0) over (partition by g) from t", "sum", "sum (distinct price) filter (where p > 0) over (partition by g)"},
		{"select sum(price) over w from t window w as ()", "sum", "sum(price) over w"},
		{"select sum(f(')', x)) as s", "sum", "sum(f(')', x))"},
	}
	for c in calls {
		at := strings.index(c[0], c[2])
		name_end, end, ok := call_end(c[0], at)
		testing.expectf(t, ok && name_end == at + len(c[1]) && end == at + len(c[2]), "%q: %v %d %d", c[0], ok, name_end, end)
	}
	_, _, ok := call_end("select sum", 7)
	testing.expect(t, !ok, "a name with nothing after it is no call")
}

// A decimal column is text with `collate decimal`, whose numbers are its p and s. A `numeric` one is a float, which a query is told about.
@(test)
sqlite_decimal_columns_are_known_by_their_collation :: proc(t: ^testing.T) {
	s := sqlite_open()
	defer sqlite_close(s)
	schema := "create table prices (id integer primary key, price text(10, 2) collate decimal not null, loose TEXT COLLATE DECIMAL, \"quoted\" varchar collate \"decimal\", plain text, old numeric(8, 3), check (price > 0));\ncreate table wrong (a text decimal(4, 1), b real collate decimal);"
	testing.expect(t, sqlite_apply(s, schema) == nil, "the schema applies, collation and all")
	seen := make(map[string]bool)
	mistakes := sqlite_decimal_mistakes(s, schema, &seen)
	testing.expectf(t, len(mistakes) == 2, "two mistakes: %v", mistakes)
	if len(mistakes) == 2 {
		testing.expectf(t, strings.has_prefix(mistakes[0].message, "`wrong.a` is `text decimal(4, 1)`, with no `collate decimal`") && schema[mistakes[0].offset:][:1] == "a", "%v", mistakes[0])
		testing.expectf(t, strings.has_prefix(mistakes[1].message, "`wrong.b` is `") && strings.contains(mistakes[1].message, "which SQLite keeps as a number, so `collate decimal` does nothing"), "%v", mistakes[1])
	}
	testing.expect(t, len(sqlite_decimal_mistakes(s, schema, &seen)) == 0, "each column once")
	cat := load_builtin(.SQLite)
	sqlite_fill_catalog(s, cat)
	prices := cat.relations[rel_key("public", "prices")]
	Want :: struct {
		name, type:       string,
		precision, scale: int,
	}
	for want in ([]Want{{"price", "numeric", 10, 2}, {"loose", "numeric", 0, 0}, {"quoted", "numeric", 0, 0}, {"plain", "text", 0, 0}, {"old", "float8", 0, 0}}) {
		column := find_column(prices, want.name)
		testing.expectf(t, column != nil && column.type == want.type && column.precision == want.precision && column.scale == want.scale, "%s is %v: %v", want.name, want, column)
	}
	old := find_column(prices, "old")
	testing.expect(t, old != nil && old.kept_as_float == "numeric(8, 3)", "a numeric column is a float, which says what it was")
	testing.expect(t, has_decimal_column(cat), "and the program needs the extension")
}
