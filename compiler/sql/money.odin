/*
Money's rules in queries. `column orders.total: Money` binds an amount and the currency it's in, and an amount means something only beside its
currency: `Money` has no `+` or `<` in the program, so a query shouldn't add, compare or order amounts where the currency isn't one value either.
Such a query is valid SQL that gives a wrong number, so the build refuses it, with help that says what to write: a total for each currency, one
currency's, or a cast, `total_amount::numeric` (`decimal(total_amount)` on SQLite), for a number across currencies, which is no longer the pair's
amount. Nothing a query sends is changed by any of this.

What says the currency is one value is what the analyzer can see of the query:
- `total_currency = 'NOK'` or `= ${c}`, or `in` with one value, in the `where` it's under, an inner join's `on` (an outer join's for the side that
  can be missing), `having`, an aggregate's `filter`, what's `and`ed with it, or the `when` of a `case` it's in.
- for an aggregate, the currency in every set of `group by`, and for a window, in its `partition by`.
- for two amounts, an equality of their currencies, written or as a `using`, or the key of an `on conflict` that has the currency in it.
- a column of an outer query, which is one value while a subquery is worked out.
- for ordering, the currency before the amount in the same `order by`.
Anything else, as `in ('NOK', 'EUR')`, isn't. A subquery, a `with`, a `union` and a view keep which of their columns is an amount and which is its
currency. An amount multiplied, divided, rounded or negated is still in its currency, so the rules go on applying to it, and `0` and NULL are
the same in every currency.

None of it runs unless the statement reads a table with a pair, which `Analyzer.money_on` says.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

// The columns of a pair that are an amount and its currency, by their origins, as `public.orders.total_amount`.
Money_Pair :: struct {
	amount, currency: string,
}

// Whether a query that breaks money's rules is an error or a lint. This is the one place that says.
MONEY_RULES_ARE_ERRORS :: true

// What `sloppy lint` says of a statement: as an error, with the name of the rule.
Lint :: struct {
	offset:  int,
	message: string,
	help:    string,
	rule:    string,
}

// An amount in a query, or a currency's column among what a query selects.
@(private)
Money_Val :: struct {
	currency:    ^Scope_Col, // the column that says which currency, on each row, or nil when nothing here does
	fixed:       string, // the one value the currency is here, as `'NOK'` or `$1`, or "" when it isn't known to be one
	outer:       ^Scope_Col, // when that one value is a column of an outer query
	written:     string, // the amount as the query names it, for what's said of it
	written_currency: string, // and its currency's column
	column:      ^Scope_Col, // the amount's column, where this is it as it's read
	aggregate:   bool, // `sum`, `min` or `max` of that column, which is the pair's amount on each row it makes
	is_currency: bool, // a currency's column, as a query selects it
	said:        bool, // what's made of something already refused, of which nothing more is said
	at:          int, // among a query's columns, which is its currency, or -1
}

// A column that's a pair's amount, with its currency's column beside it, or a pair's currency.
@(private)
Col_Money :: struct {
	amount:      bool,
	is_currency: bool,
	currency:    ^Scope_Col,
	fixed:       string, // a subquery's column whose currency is one value in every row it gives
	written_currency: string, // the pair's currency's column, for what's said when the query has none here
	said:        bool, // made of what's been refused already
}

// A currency's column equal to one value, or to another currency's column.
@(private)
Money_Fact :: struct {
	col:   ^Scope_Col,
	other: ^Scope_Col,
	value: string,
}

@(private)
Scope_Money :: struct {
	facts:   [dynamic]Money_Fact, // from the `where`, the joins' `on` and `having`, which hold for every row it reads
	grouped: [dynamic]^Scope_Col, // currencies in every set of `group by`
	windows: map[string]json.Value, // `window w as (...)`
}

@(private)
Money_Use :: enum {
	Compared,
	Added,
	Taken,
	Beside,
}

@(private)
Money_Order :: enum {
	Query,
	Window,
	Aggregate,
}

// A table's or a view's columns that are a pair's, by their origins.
@(private)
money_mark :: proc(a: ^Analyzer, r: ^Rel_Ref) {
	for pair in a.pairs {
		amount, currency: ^Scope_Col
		for c in r.cols {
			if c.origin == pair.amount do amount = c
			else if c.origin == pair.currency do currency = c
		}
		if currency != nil {
			currency.money = new_clone(Col_Money{is_currency = true})
			a.money_on = true
		}
		if amount != nil {
			amount.money = new_clone(Col_Money{amount = true, currency = currency, written_currency = column_of(pair.currency)})
			a.money_on = true
		}
	}
}

// A subquery's or a `with`'s columns, which keep what they were in it.
@(private)
money_derive :: proc(a: ^Analyzer, r: ^Rel_Ref, cols: []Out_Column) {
	for column, i in cols {
		m := column.money
		if m == nil || i >= len(r.cols) do continue
		c := r.cols[i]
		a.money_on = true
		if m.is_currency {
			c.money = new_clone(Col_Money{is_currency = true, fixed = m.outer == nil ? m.fixed : ""})
			continue
		}
		cm := Col_Money{amount = true, written_currency = m.written_currency, said = m.said}
		switch {
		case m.at >= 0 && m.at < len(r.cols): cm.currency = r.cols[m.at]
		case m.outer != nil: cm.currency = m.outer
		}
		if m.outer == nil do cm.fixed = m.fixed
		c.money = new_clone(cm)
	}
}

// An amount's column as it's read here.
@(private)
money_of_col :: proc(a: ^Analyzer, c: ^Scope_Col) -> ^Money_Val {
	m := c.money
	v := new_clone(Money_Val{currency = m.currency, column = c, written = written_col(a, c), at = -1, said = m.said})
	v.written_currency = m.currency != nil ? written_col(a, m.currency) : m.written_currency
	if m.fixed != "" do v.fixed = m.fixed
	else do v.fixed, v.outer = currency_value(a, m.currency)
	return v
}

// What's worked out from an amount, which is still in its currency.
@(private)
money_worked_out :: proc(m: ^Money_Val) -> ^Money_Val {
	if m == nil do return nil
	out := new_clone(m^)
	out.column, out.aggregate, out.is_currency, out.at = nil, false, false, -1
	return out
}

// What a scalar subquery's or `any (...)`'s column is, here.
@(private)
money_from_subquery :: proc(a: ^Analyzer, column: Out_Column) -> ^Money_Val {
	m := column.money
	if m == nil || m.is_currency do return nil
	out := money_worked_out(m)
	out.currency = nil
	if m.outer != nil {
		out.currency = m.outer
		out.fixed, out.outer = currency_value(a, m.outer)
	}
	return out
}

@(private)
column_of :: proc(origin: string) -> string {
	return origin[strings.last_index_byte(origin, '.') + 1:]
}

// A column as a query names it: with its table's name where there's more than one table.
@(private)
written_col :: proc(a: ^Analyzer, c: ^Scope_Col) -> string {
	if c.rel == nil || c.rel.alias == "" || a.scope == nil do return c.name
	tables := 0
	for f in a.scope.frames do tables += len(f.rels)
	if tables > 1 || c.rel.renamed do return fmt.aprintf("%s.%s", c.rel.alias, c.name)
	return c.name
}

@(private)
same_col :: proc(x, y: ^Scope_Col) -> bool {
	return x == y || slice.contains(x.sources, y) || slice.contains(y.sources, x)
}

@(private)
in_set :: proc(set: []^Scope_Col, c: ^Scope_Col) -> bool {
	for s in set do if same_col(s, c) do return true
	return false
}

@(private)
is_currency_col :: proc(c: ^Scope_Col) -> bool {
	if c.money != nil && c.money.is_currency do return true
	for s in c.sources do if s.money != nil && s.money.is_currency do return true
	return false
}

// A column of an outer query, which is one value for each time a subquery is worked out.
@(private)
is_outer :: proc(a: ^Analyzer, c: ^Scope_Col) -> bool {
	if a.scope == nil do return false
	for s := a.scope.parent; s != nil; s = s.parent {
		for f in s.frames {
			for r in f.rels do if r == c.rel do return true
		}
	}
	return false
}

// `cur`, and every currency's column an equality in force here says it's equal to.
@(private)
linked_set :: proc(a: ^Analyzer, cur: ^Scope_Col) -> []^Scope_Col {
	set := make([dynamic]^Scope_Col, context.temp_allocator)
	append(&set, cur)
	joins :: proc(set: ^[dynamic]^Scope_Col, f: Money_Fact) -> bool {
		if f.other == nil do return false
		l, r := in_set(set[:], f.col), in_set(set[:], f.other)
		if l == r do return false
		append(set, l ? f.other : f.col)
		return true
	}
	for grew := true; grew; {
		grew = false
		for f in a.money_stack do grew = joins(&set, f) || grew
		for s := a.scope; s != nil; s = s.parent {
			if s.money == nil do continue
			for f in s.money.facts do grew = joins(&set, f) || grew
		}
	}
	return set[:]
}

// The one value a currency is here, if something says it is, and the column of an outer query it is, if that's what says.
@(private)
currency_value :: proc(a: ^Analyzer, cur: ^Scope_Col) -> (string, ^Scope_Col) {
	if cur == nil do return "", nil
	set := linked_set(a, cur)
	for c in set do if c.money != nil && c.money.fixed != "" do return c.money.fixed, nil
	for i := len(a.money_stack) - 1; i >= 0; i -= 1 {
		f := a.money_stack[i]
		if f.value != "" && in_set(set, f.col) do return f.value, nil
	}
	for s := a.scope; s != nil; s = s.parent {
		if s.money == nil do continue
		for f in s.money.facts do if f.value != "" && in_set(set, f.col) do return f.value, nil
	}
	for c in set do if is_outer(a, c) do return fmt.aprintf("@%p", c), c
	return "", nil
}

// Whether two amounts are known to be in the same currency.
@(private)
same_currency :: proc(a: ^Analyzer, x, y: ^Money_Val) -> bool {
	if x.fixed != "" && x.fixed == y.fixed do return true
	if x.currency == nil || y.currency == nil do return false
	return in_set(linked_set(a, x.currency), y.currency)
}

// Whether a currency is in every set of this query's `group by`.
@(private)
grouped :: proc(a: ^Analyzer, cur: ^Scope_Col) -> bool {
	if cur == nil || a.scope == nil || a.scope.money == nil do return false
	set := linked_set(a, cur)
	for g in a.scope.money.grouped do if in_set(set, g) do return true
	return false
}

// Whether a window is partitioned by a currency, itself or through the window it names.
@(private)
partitioned :: proc(a: ^Analyzer, over: json.Value, cur: ^Scope_Col) -> bool {
	if cur == nil || over == nil do return false
	set := linked_set(a, cur)
	for window, depth := over, 0; window != nil && depth < 16; depth += 1 {
		for part in as_list(field(window, "partitionClause")) {
			if c := any_col(a, part); c != nil && in_set(set, c) do return true
		}
		named := text_of(window, "refname")
		if named == "" && !has(window, "partitionClause") && !has(window, "orderClause") do named = text_of(window, "name")
		window = nil
		for s := a.scope; s != nil && window == nil && named != ""; s = s.parent {
			if s.money != nil do window = s.money.windows[named] or_else nil
		}
	}
	return false
}

// A column, however it's named, in this query or one around it.
@(private)
any_col :: proc(a: ^Analyzer, n: json.Value) -> ^Scope_Col {
	kind, body := node(n)
	switch kind {
	case "ColumnRef":
		fields := field(body, "fields")
		names := names_of(fields)
		if len(names) < len(as_list(fields)) do return nil
		switch len(names) {
		case 1: return find_scope_col(a, names[0], -1, quiet = true)
		case 2, 3:
			if r := find_rel(a, names[len(names) - 2]); r != nil do return rel_col(r, names[len(names) - 1])
		}
	case "TypeCast", "CollateClause":
		return any_col(a, field(body, "arg"))
	}
	return nil
}

@(private)
currency_col :: proc(a: ^Analyzer, n: json.Value) -> ^Scope_Col {
	c := any_col(a, n)
	if c != nil && is_currency_col(c) do return c
	return nil
}

// A value that's the same for every row: a literal or a parameter, as the key a fact holds it by.
@(private)
one_value :: proc(n: json.Value) -> string {
	kind, body := node(n)
	switch kind {
	case "A_Const":
		if has(body, "sval") do return fmt.aprintf("'%s'", text_of(field(body, "sval"), "sval"))
		if has(body, "ival") do return fmt.aprintf("%d", int_of(field(body, "ival"), "ival", 0))
		if has(body, "fval") do return text_of(field(body, "fval"), "fval")
	case "ParamRef":
		return fmt.aprintf("$%d", int_of(body, "number"))
	case "TypeCast", "CollateClause":
		return one_value(field(body, "arg"))
	}
	return ""
}

// What a condition says of currencies, for what's under it: `total_currency = 'NOK'` and `in ('NOK')`, and `a.total_currency = b.total_currency`,
// and the same `and`ed together. `only` keeps those about one side of an outer join, which are about the rows it finds.
@(private)
money_facts :: proc(a: ^Analyzer, n: json.Value, only: ^Frame, into: ^[dynamic]Money_Fact) {
	kind, body := node(n)
	switch kind {
	case "BoolExpr":
		if text_of(body, "boolop") == "AND_EXPR" {
			for arg in as_list(field(body, "args")) do money_facts(a, arg, only, into)
		}
	case "A_Expr":
		left, right := field(body, "lexpr"), field(body, "rexpr")
		if oper_name(field(body, "name")) != "=" do return
		switch text_of(body, "kind") {
		case "AEXPR_OP":
		case "AEXPR_IN":
			items := as_list(right)
			if len(items) != 1 do return
			right = items[0]
		case:
			return
		}
		allowed :: proc(only: ^Frame, c: ^Scope_Col) -> bool {
			if only == nil do return true
			for r in only.rels do if c.rel == r do return true
			return false
		}
		l, r := currency_col(a, left), currency_col(a, right)
		switch {
		case l != nil && r != nil:
			if allowed(only, l) || allowed(only, r) do append(into, Money_Fact{col = l, other = r})
		case l != nil:
			if value := one_value(right); value != "" && allowed(only, l) do append(into, Money_Fact{col = l, value = value})
		case r != nil:
			if value := one_value(left); value != "" && allowed(only, r) do append(into, Money_Fact{col = r, value = value})
		}
	}
}

// A `where`'s or an `on`'s facts, which hold for every row this query reads, and the lint for an index.
@(private)
money_where :: proc(a: ^Analyzer, n: json.Value, only: ^Frame) {
	if a.scope.money == nil do a.scope.money = new(Scope_Money)
	money_facts(a, n, only, &a.scope.money.facts)
	money_index_lint(a, n)
}

@(private)
money_link :: proc(a: ^Analyzer, l, r: ^Scope_Col) {
	if !is_currency_col(l) || !is_currency_col(r) do return
	if a.scope.money == nil do a.scope.money = new(Scope_Money)
	append(&a.scope.money.facts, Money_Fact{col = l, other = r})
}

// `on conflict (account, total_currency) do update`: the row that's there and the one coming are in the same currency.
@(private)
money_conflict :: proc(a: ^Analyzer, rel, excluded: ^Rel_Ref, key: []string) {
	money_mark(a, excluded)
	if !a.money_on do return
	for name in key {
		t, e := rel_col(rel, name), rel_col(excluded, name)
		if t != nil && e != nil do money_link(a, t, e)
	}
}

// A select's `where`, `having`, `group by` and windows, before anything in it is read.
@(private)
money_select :: proc(a: ^Analyzer, body: json.Value) {
	if a.scope.money == nil do a.scope.money = new(Scope_Money)
	if has(body, "whereClause") do money_where(a, field(body, "whereClause"), nil)
	if has(body, "havingClause") do money_facts(a, field(body, "havingClause"), nil, &a.scope.money.facts)
	targets := as_list(field(body, "targetList"))
	for item in as_list(field(body, "groupClause")) {
		for c in in_every_set(a, item, targets) do append(&a.scope.money.grouped, c)
	}
	for item in as_list(field(body, "windowClause")) {
		_, window := node(item)
		a.scope.money.windows[text_of(window, "name")] = window
	}
}

// The columns that are in every set an item of `group by` makes: itself, each of `(a, b)`, and what every set of `grouping sets` has. `rollup`
// and `cube` make a set of nothing, a total over every currency, so nothing is in all of theirs.
@(private)
in_every_set :: proc(a: ^Analyzer, n: json.Value, targets: []json.Value) -> []^Scope_Col {
	kind, body := node(n)
	out := make([dynamic]^Scope_Col, context.temp_allocator)
	switch kind {
	case "GroupingSet":
		content := as_list(field(body, "content"))
		switch text_of(body, "kind") {
		case "GROUPING_SET_SIMPLE":
			for item in content do append(&out, ..in_every_set(a, item, targets))
		case "GROUPING_SET_SETS":
			for item, i in content {
				each := in_every_set(a, item, targets)
				if i == 0 {
					append(&out, ..each)
					continue
				}
				for j := len(out) - 1; j >= 0; j -= 1 do if !in_set(each, out[j]) do ordered_remove(&out, j)
			}
		}
	case "RowExpr":
		for item in as_list(field(body, "args")) do append(&out, ..in_every_set(a, item, targets))
	case "A_Const":
		position := int(int_of(field(body, "ival"), "ival", 0))
		if position >= 1 && position <= len(targets) {
			if c := any_col(a, field(field(targets[position - 1], "ResTarget"), "val")); c != nil do append(&out, c)
		}
	case:
		c := any_col(a, n)
		// A name of what's selected, where no column has it.
		if c == nil && kind == "ColumnRef" {
			if names := names_of(field(body, "fields")); len(names) == 1 {
				for t in targets {
					_, target := node(t)
					if text_of(target, "name") == names[0] do c = any_col(a, field(target, "val"))
				}
			}
		}
		if c != nil do append(&out, c)
	}
	return out[:]
}

// What a condition says of currencies, while what's under it is read: an `and`'s other sides, a `when`'s `then`, an aggregate's `filter`. With
// `subject`, as in `case total_currency when 'NOK' then ...`, the `when` is its value. How many were added, for `money_pop`.
@(private)
money_push :: proc(a: ^Analyzer, n: json.Value) -> int {
	before := len(a.money_stack)
	money_facts(a, n, nil, &a.money_stack)
	return len(a.money_stack) - before
}

@(private)
money_push_when :: proc(a: ^Analyzer, subject, condition: json.Value) -> int {
	if subject == nil do return money_push(a, condition)
	c := currency_col(a, subject)
	value := one_value(condition)
	if c == nil || value == "" do return 0
	append(&a.money_stack, Money_Fact{col = c, value = value})
	return 1
}

@(private)
money_pop :: proc(a: ^Analyzer, n: int) {
	if n > 0 do resize(&a.money_stack, len(a.money_stack) - n)
}

// Zero and NULL are the same amount in every currency.
@(private)
no_currency :: proc(v: Val) -> bool {
	if v.is_null do return true
	text := v.number
	if text == "" && v.has_literal do text = v.literal
	if text == "" do return false
	if at := strings.index_any(text, "eE"); at >= 0 do text = text[:at]
	digits := 0
	for ch in strings.trim_left(text, "+-") {
		switch ch {
		case '0': digits += 1
		case '.':
		case: return false
		}
	}
	return digits > 0
}

// `(total_amount, total_currency) = ($2, $3)`: which items are a pair's amount with its currency in the same row, as a whole pair is compared, or
// its currency coming first, which orders by currency and then by amount. Nil if none.
@(private)
money_whole_pair :: proc(a: ^Analyzer, name: string, items: []json.Value) -> []bool {
	cols := make([]^Scope_Col, len(items), context.temp_allocator)
	for item, i in items do cols[i] = any_col(a, item)
	out: []bool
	for c, i in cols {
		if c == nil || c.money == nil || !c.money.amount || c.money.currency == nil do continue
		for d, j in cols {
			if d == nil || !same_col(d, c.money.currency) || !(name == "=" || name == "<>" || name == "!=" || j < i) do continue
			if out == nil do out = make([]bool, len(items), context.temp_allocator)
			out[i] = true
		}
	}
	return out
}

// An operator with an amount on either side: what's refused, and what it gives.
@(private)
money_operator :: proc(a: ^Analyzer, name: string, left, right: Val, has_left: bool, location: int) -> ^Money_Val {
	lm := has_left ? left.money : nil
	rm := right.money
	if lm == nil && rm == nil do return nil
	if !has_left {
		switch name {
		case "-", "+", "@": return money_worked_out(rm)
		}
		return nil
	}
	both := lm != nil && rm != nil
	m, other := lm, right
	if lm == nil do m, other = rm, left
	if m.said || both && rm.said do return money_worked_out(m)
	out: ^Money_Val
	refused := false
	switch name {
	case "=", "<>", "!=", "<", ">", "<=", ">=":
		if a.money_quiet > 0 do return nil
		if both do refused = !same_currency(a, lm, rm)
		else if m.fixed == "" && !no_currency(other) do refused = number_refused(a, m, .Compared, location)
	case "+", "-":
		if both do refused = !same_currency(a, lm, rm)
		else if m.fixed == "" && !no_currency(other) do refused = number_refused(a, m, name == "+" ? .Added : .Taken, location)
		out = money_worked_out(m)
		if both && out.fixed == "" do out.fixed = rm.fixed
	case "*", "%":
		if both do refused = !same_currency(a, lm, rm)
		else do out = money_worked_out(m)
	case "/":
		// A ratio of two amounts is a number, as is a number divided by one.
		if both do refused = !same_currency(a, lm, rm)
		else if lm != nil do out = money_worked_out(lm)
	case:
		return nil
	}
	if both && refused do two_amounts(a, lm, rm, location)
	if refused {
		if out == nil do out = money_worked_out(m)
		out.said = true
	}
	return out
}

// `total_amount in (100, 200)`, which compares it with each.
@(private)
money_in_list :: proc(a: ^Analyzer, vals: []Val, location: int) {
	m := vals[0].money
	if m == nil || m.said do return
	for v in vals[1:] {
		if v.money != nil {
			if v.money.said do return
			if !same_currency(a, m, v.money) {
				two_amounts(a, m, v.money, location)
				return
			}
		} else if m.fixed == "" && !no_currency(v) {
			number_refused(a, m, .Compared, location)
			return
		}
	}
}

// What gives one of several values, as `case`, `coalesce` and `greatest` do: amounts in the same currency are one, and a number beside them, other
// than 0 or NULL, has to be in a currency that's one value.
@(private)
money_one_of :: proc(a: ^Analyzer, vals: []Val, location: int) -> ^Money_Val {
	out: ^Money_Val
	plain := false
	for v in vals {
		if v.money == nil {
			if !no_currency(v) && (v.param != 0 || category_of(a.cat, v.type) == 'N') do plain = true
			continue
		}
		if out == nil {
			out = money_worked_out(v.money)
			continue
		}
		if out.said || v.money.said {
			out.said = true
			continue
		}
		if !same_currency(a, out, v.money) {
			two_amounts(a, out, v.money, location)
			out.said = true
			return out
		}
		if out.fixed != v.money.fixed do out.fixed, out.outer = "", nil
	}
	if out != nil && plain && out.fixed == "" && !out.said do out.said = number_refused(a, out, .Beside, location)
	return out
}

// A call with an amount in it. An aggregate or a window of amounts needs one currency in each group or window, and gives an amount in it. `lag` and
// the like give one from another row, whose currency is this one's only where the window is partitioned by it. A function of values gives an amount
// in the same currency, but for SQLite's `decimal(x)`, which is the way out, and those that give something else, as `sign`.
@(private)
money_call :: proc(a: ^Analyzer, body: json.Value, fn: ^Func, name, type: string, vals: []Val, location: int) -> ^Money_Val {
	first, second: ^Money_Val
	for v in vals {
		if v.money == nil do continue
		if first == nil do first = v.money
		else if second == nil do second = v.money
	}
	if first == nil do return nil
	numeric := category_of(a.cat, type) == 'N'
	windowed := has(body, "over")
	if first.said || second != nil && second.said {
		if !numeric do return nil
		return money_worked_out(first)
	}
	if fn.kind == 'a' {
		// What counts amounts, or gives a list or text of them, mixes nothing, and `import std/money`'s sum fails on a mix rather than adding it.
		if !numeric || fn.name == "count" || fn.name == "regr_count" || fn.name == "sloppy_sum_one_currency" do return nil
		if second != nil {
			if !same_currency(a, first, second) do two_amounts(a, first, second, location)
			return nil
		}
		ok := first.fixed != ""
		if !ok && windowed do ok = partitioned(a, field(body, "over"), first.currency)
		if !ok && !windowed do ok = grouped(a, first.currency) || at_most_one_row(a.scope)
		if !ok do aggregate_refused(a, fn.name, first, windowed, flag_of(body, "agg_within_group"), location)
		out := money_worked_out(first)
		out.said = !ok
		if first.column != nil && !flag_of(body, "agg_within_group") do out.written = fmt.aprintf("%s(%s)", fn.name, first.written)
		switch fn.name {
		case "sum", "min", "max", "decimal_sum":
			if !windowed && first.column != nil {
				out.column, out.aggregate = first.column, true
			}
		}
		return out
	}
	if fn.kind == 'w' {
		out := money_worked_out(first)
		out.written = fmt.aprintf("%s(%s)", fn.name, first.written)
		if out.fixed == "" && !partitioned(a, field(body, "over"), first.currency) do out.currency = nil
		return out
	}
	switch fn.name {
	case "decima_", "sign", "scale", "min_scale", "width_bucket": // `decima_` is SQLite's `decimal(x)`, as the catalog spells it
		return nil
	case "decimal_add", "decimal_sub", "decimal_mul":
		if len(vals) != 2 do return nil
		return money_operator(a, fn.name == "decimal_add" ? "+" : fn.name == "decimal_sub" ? "-" : "*", vals[0], vals[1], true, location)
	case "decimal_cmp":
		if len(vals) == 2 do money_operator(a, "<", vals[0], vals[1], true, location)
		return nil
	case "min", "max":
		// SQLite's of two or more, which are `least` and `greatest`.
		return money_one_of(a, vals, location)
	}
	if !numeric do return nil
	out := money_worked_out(first)
	if second != nil && !same_currency(a, first, second) {
		two_amounts(a, first, second, location)
		out.said = true
	}
	return out
}

// What's ordered by: an amount only after its currency, in a window partitioned by its currency, or in a group of one currency, unless its currency
// is one value anyway.
@(private)
money_ordered :: proc(a: ^Analyzer, keys: []Val, over: json.Value, kind: Money_Order) {
	for v, i in keys {
		m := v.money
		if m == nil || m.fixed != "" || m.said do continue
		ok := false
		if m.currency != nil {
			set := linked_set(a, m.currency)
			for k in keys[:i] do if k.source != nil && in_set(set, k.source) do ok = true
			if kind == .Window && partitioned(a, over, m.currency) do ok = true
			if kind == .Aggregate && grouped(a, m.currency) do ok = true
		}
		if kind == .Query && a.scope != nil && at_most_one_row(a.scope) do ok = true
		if !ok do order_refused(a, m, kind, v.location)
	}
}

// Once a query's columns are known: which of them is each amount's currency, what each currency is fixed to, and an aggregate of an amount that
// a row reads as the pair, with the currency beside it.
@(private)
money_finish :: proc(a: ^Analyzer, cols: []Out_Column) {
	for &column in cols {
		if column.money == nil {
			if c := column.source; c != nil && is_currency_col(c) {
				value, outer := currency_value(a, c)
				column.money = new_clone(Money_Val{is_currency = true, fixed = value, outer = outer, at = -1})
			}
			continue
		}
		if column.money.is_currency do continue
		m := new_clone(column.money^)
		m.at = -1
		if m.currency != nil {
			set := linked_set(a, m.currency)
			for other, j in cols {
				if other.source != nil && is_currency_col(other.source) && in_set(set, other.source) {
					m.at = j
					break
				}
			}
		}
		column.money = m
		if m.aggregate && m.column != nil && m.at >= 0 do column.pairs_as, column.pairs_with = m.column.origin, m.at
	}
}

// A `union` and the like: an amount whose currency is the same column on both sides keeps it, and one beside anything else is in a currency
// nothing here knows. Then what it's ordered by.
@(private)
money_set_operation :: proc(a: ^Analyzer, body: json.Value, left, right: []Out_Column) {
	for i in 0 ..< min(len(left), len(right)) {
		l, r := left[i].money, right[i].money
		if left[i].pairs_as != right[i].pairs_as || left[i].pairs_with != right[i].pairs_with do left[i].pairs_as = ""
		if l == nil && r == nil do continue
		if l == nil || r == nil || l.is_currency != r.is_currency {
			some := l != nil ? l : r
			left[i].money = nil
			if !some.is_currency do left[i].money = new_clone(Money_Val{written = some.written, written_currency = some.written_currency, at = -1, said = some.said})
			continue
		}
		out := new_clone(l^)
		out.column, out.aggregate = nil, false
		if l.fixed != r.fixed do out.fixed, out.outer = "", nil
		if l.at != r.at do out.at = -1
		if !out.is_currency && out.at < 0 do out.currency = nil
		left[i].money = out
	}
	keys := make([dynamic]Val, context.temp_allocator)
	for sort in as_list(field(body, "sortClause")) {
		_, by := node(sort)
		kind, inner := node(field(by, "node"))
		location := int(int_of(inner, "location", -1))
		found := -1
		switch kind {
		case "A_Const":
			if position := int(int_of(field(inner, "ival"), "ival", 0)); position >= 1 && position <= len(left) do found = position - 1
		case "ColumnRef":
			if names := names_of(field(inner, "fields")); len(names) == 1 {
				for column, i in left do if column.name == names[0] do found = i
			}
		}
		if found < 0 do continue
		column := left[found]
		v := Val{location = location, money = column.money, source = column.source}
		if column.money != nil && column.money.is_currency do v.money = nil
		append(&keys, v)
	}
	money_ordered(a, keys[:], nil, .Query)
}

// A pair's currency filtered to one value or a few, on a table with no index that starts with it, which reads every row to find them. Not when
// something else the `where` asks of the table is what an index of it starts with, as the planner would use that.
@(private)
money_index_lint :: proc(a: ^Analyzer, n: json.Value) {
	Filter :: struct {
		col: ^Scope_Col,
		at:  int,
	}
	Walk :: struct {
		filters: [dynamic]Filter,
		served:  map[^Relation]bool,
	}
	walk :: proc(a: ^Analyzer, n: json.Value, w: ^Walk) {
		kind, body := node(n)
		if kind == "BoolExpr" {
			if text_of(body, "boolop") == "AND_EXPR" {
				for arg in as_list(field(body, "args")) do walk(a, arg, w)
			}
			return
		}
		if kind != "A_Expr" do return
		op := oper_name(field(body, "name"))
		one := false // asks for some values of it, rather than a range
		switch text_of(body, "kind") {
		case "AEXPR_OP":
			switch op {
			case "=": one = true
			case "<", ">", "<=", ">=":
			case: return
			}
		case "AEXPR_IN", "AEXPR_OP_ANY":
			if op != "=" do return
			one = true
		case "AEXPR_BETWEEN":
		case:
			return
		}
		side, other := field(body, "lexpr"), field(body, "rexpr")
		c := local_col(a, side)
		if c == nil && text_of(body, "kind") == "AEXPR_OP" do side, other, c = other, side, local_col(a, other)
		if c == nil || c.rel == nil || c.rel.relation == nil || c.origin == "" || reads_rows(a, other) do return
		if one && is_currency_col(c) {
			append(&w.filters, Filter{c, location_of(side)})
		} else if index_starts_with(c.rel.relation, column_of(c.origin)) {
			w.served[c.rel.relation] = true
		}
	}
	w := Walk{make([dynamic]Filter, context.temp_allocator), make(map[^Relation]bool, allocator = context.temp_allocator)}
	walk(a, n, &w)
	for f in w.filters {
		r := f.col.rel.relation
		column := column_of(f.col.origin)
		if r.kind != 'r' || w.served[r] || index_starts_with(r, column) do continue
		amount := ""
		for pair in a.pairs do if pair.currency == f.col.origin do amount = column_of(pair.amount)
		table := r.schema == "public" ? r.name : fmt.tprintf("%s.%s", r.schema, r.name)
		lint(a, f.at, fmt.aprintf("no index of `%s` starts with `%s`, so finding one currency's rows reads all of them", table, column), fmt.aprintf("Add `create index on %s (%s, %s)` to the schema. It finds one currency's rows, and totals and orders them by amount, without reading the rest.", table, column, amount), "currency-without-index")
	}
}

@(private)
lint :: proc(a: ^Analyzer, location: int, message, help, rule: string) {
	for l in a.lints do if l.offset == location && l.rule == rule do return
	append(&a.lints, Lint{location, message, help, rule})
}

@(private)
money_refused :: proc(a: ^Analyzer, location: int, message, help: string) {
	if MONEY_RULES_ARE_ERRORS do fail(a, location, message, help)
	else do lint(a, location, message, help, "mixed-currencies")
}

// An amount made a number, which is the way out of these rules, written as the engine writes it.
@(private)
as_number :: proc(a: ^Analyzer, written: string) -> string {
	if a.cat.dialect == .SQLite do return fmt.aprintf("decimal(%s)", written)
	return fmt.aprintf("%s::numeric", written)
}

@(private)
currency_named :: proc(m: ^Money_Val) -> string {
	return m.written_currency != "" ? m.written_currency : "its currency"
}

@(private)
aggregate_refused :: proc(a: ^Analyzer, name: string, m: ^Money_Val, windowed, within: bool, location: int) {
	what := "mixes"
	switch name {
	case "sum", "decimal_sum": what = "adds up"
	case "avg": what = "averages"
	case "min", "max": what = "compares"
	}
	currency := currency_named(m)
	message := fmt.aprintf("`%s(%s)` %s amounts in different currencies", name, m.written, what)
	number := fmt.aprintf("write `%s(%s)`", name, as_number(a, m.written))
	// Of what's worked out from one, it names the amount.
	if m.column == nil || within {
		message = fmt.aprintf("`%s` %s amounts of `%s` in different currencies", name, what, m.written)
		number = fmt.aprintf("make the amount one with `%s`", as_number(a, m.written))
	}
	switch {
	case m.currency == nil:
		// What it's read from has no column of its currency, as a subquery that doesn't select it.
		money_refused(a, location, message, fmt.aprintf("Select its currency beside it, as `%s`, and give one for each currency with `group by`. For a number across currencies, %s.", currency, number))
	case windowed:
		money_refused(a, location, message, fmt.aprintf("Add `partition by %s` to its window, or fix the currency with `where %s = ${{...}}`. For a number across currencies, %s.", currency, currency, number))
	case:
		money_refused(a, location, message, fmt.aprintf("Give one for each currency with `group by %s`, or one currency's with `where %s = ${{...}}`. For a number across currencies, %s.", currency, currency, number))
	}
}

@(private)
number_refused :: proc(a: ^Analyzer, m: ^Money_Val, use: Money_Use, location: int) -> bool {
	message: string
	switch use {
	case .Compared: message = fmt.aprintf("`%s` is compared with a number, and can be in a different currency on each row", m.written)
	case .Added: message = fmt.aprintf("a number is added to `%s`, which can be in a different currency on each row", m.written)
	case .Taken: message = fmt.aprintf("a number is taken from `%s`, which can be in a different currency on each row", m.written)
	case .Beside: message = fmt.aprintf("this gives `%s` or a number, and `%s` can be in a different currency on each row", m.written, m.written)
	}
	currency := currency_named(m)
	if m.currency == nil {
		money_refused(a, location, message, fmt.aprintf("Select its currency beside it, as `%s`, and fix that first, or make it a number with `%s`.", currency, as_number(a, m.written)))
		return true
	}
	money_refused(a, location, message, fmt.aprintf("Fix the currency first, as `where %s = ${{...}}`, or make it a number with `%s`.", currency, as_number(a, m.written)))
	return true
}

@(private)
two_amounts :: proc(a: ^Analyzer, x, y: ^Money_Val, location: int) {
	message := fmt.aprintf("`%s` and `%s` can be in different currencies", x.written, y.written)
	if x.currency != nil && y.currency != nil && x.written_currency != y.written_currency {
		money_refused(a, location, message, fmt.aprintf("Say they're in the same one, with `%s = %s`, or make them numbers with `%s`.", x.written_currency, y.written_currency, as_number(a, x.written)))
		return
	}
	money_refused(a, location, message, fmt.aprintf("Select each one's currency and say they're the same, or make them numbers with `%s`.", as_number(a, x.written)))
}

@(private)
order_refused :: proc(a: ^Analyzer, m: ^Money_Val, kind: Money_Order, location: int) {
	currency := currency_named(m)
	message := fmt.aprintf("`%s` is ordered across currencies", m.written)
	switch {
	case m.currency == nil:
		money_refused(a, location, message, fmt.aprintf("Select its currency beside it, as `%s`, and order by that first.", currency))
	case kind == .Query:
		money_refused(a, location, message, fmt.aprintf("Order by its currency first, `order by %s, %s`, or fix it with `where %s = ${{...}}`.", currency, m.written, currency))
	case kind == .Window:
		money_refused(a, location, message, fmt.aprintf("Add `partition by %s` to the window, or order it by `%s, %s`.", currency, currency, m.written))
	case:
		money_refused(a, location, message, fmt.aprintf("Order it by `%s, %s`, or give one for each currency with `group by %s`.", currency, m.written, currency))
	}
}
