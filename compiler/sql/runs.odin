/*
What runs when a statement writes rows, and what that can break: the triggers of the tables it writes, their rules, and the functions the schema
declares that it, a default, a check, an index or a policy calls, followed through what each of those writes in turn. effects.odin says what each
does; this works out, against the catalog, what each write can break, as a statement of its own on its table would.

A write is followed for what it is: its table, its event, the columns it writes, which of them can be NULL, and what an `on conflict`
covers; and a call for the function and whether what it raises is kept. One met again on its own way is where PostgreSQL would stop too, with
"stack depth limit exceeded", so it adds nothing more. What one adds is kept for the next time it's met, unless something below it met a write
or a call above it again, so that what was cut short there is more than it adds itself. Past 32 deep, or 10,000 writes and calls followed
for a statement, the rest can break anything.
*/
package sql

import "core:encoding/json"
import "core:fmt"
import "core:slice"
import "core:strings"

// Where a trigger's effects run: the table whose rows `new` and `old` are, whether it runs after the row is written, when `not null` has been
// checked, for which event, and whether what it raises comes at `commit`.
@(private = "file")
Fire :: struct {
	table: ^Relation,
	after, row: bool,
	event: u8,
	kept:  bool,
}

@(private = "file")
Fired :: struct {
	trigger: ^Trigger,
	table:   ^Relation, // the table whose row it runs for: a partition's, for a partitioned table's row trigger
}

Followed :: struct {
	violations: []Violation,
	notes:      []string,
}

// What runs when a statement writes rows of `relation` for `event`, having written `touched`, with `covered` handled by an `on conflict`, and with
// `reach` into the tables below it, and what it can break: what its triggers and rules write and raise, what a `before` row trigger sets in the
// row, and what the functions its defaults, checks and policies call do.
@(private)
runs_on :: proc(a: ^Analyzer, relation: ^Relation, event: u8, touched: []string, covered: []string, reach: bool) {
	if !a.cat.runs_code do return
	set_all, null_all := false, false
	sets := make([dynamic]string, context.temp_allocator)
	nulls := make([dynamic]string, context.temp_allocator)
	for f in fired_triggers(a, relation, event, touched, reach) {
		t := f.trigger
		e := trigger_effects(a, t)
		// An `instead of` trigger's `new` is what the statement gave, which nothing has checked.
		fire := Fire{table = f.table, after = t.timing == .After, row = t.row, event = event, kept = t.deferred}
		apply_effects(a, e, fire, fmt.tprintf("trigger `%s` on `%s`", t.name, f.table.name))
		for call in t.when_calls do follow_call(a, "", call, {}, t.deferred)
		if t.timing != .Before || !t.row || event & (TRIGGER_INSERT | TRIGGER_UPDATE) == 0 do continue
		if e.unknown != "" {
			set_all, null_all = true, true
			continue
		}
		for s in e.sets {
			if s.update_only && event != TRIGGER_UPDATE do continue
			may_be_null := !not_null_in(s.value, fire)
			if s.column == "" {
				set_all = true
				null_all ||= may_be_null
			} else {
				if !slice.contains(sets[:], s.column) do append(&sets, s.column)
				if may_be_null && !slice.contains(nulls[:], s.column) do append(&nulls, s.column)
			}
		}
	}
	// What a `before` row trigger sets is written too, by the statement's own row.
	if set_all do for column in relation.columns do if !column.generated && !slice.contains(sets[:], column.name) do append(&sets, column.name)
	if null_all do for column in relation.columns do if !slice.contains(nulls[:], column.name) do append(&nulls, column.name)
	extra := make([dynamic]string, context.temp_allocator)
	for column in sets do if !slice.contains(touched, column) do append(&extra, column)
	if len(extra) > 0 {
		written_can_break(a, relation, extra[:], covered, reach)
		if event == TRIGGER_UPDATE do add_incoming_keys(a, relation, extra[:], false, reach)
	}
	for name in nulls {
		column := find_column(relation, name)
		if column != nil && (column.not_null || reach && not_null_below(relation, name)) do add_violation(a, .Not_Null, name, relation)
	}
	// Its rules' actions are statements of their own, with `new` the row before `not null` is checked.
	if event != TRIGGER_TRUNCATE do for &rule in relation.rules {
		if rule.event & event == 0 do continue
		e := new(Effects, context.temp_allocator)
		for action in rule.actions do sql_effects(a.cat, e, action, {}, false)
		apply_effects(a, e, Fire{table = relation, row = true, event = event}, fmt.tprintf("rule `%s` on `%s`", rule.name, relation.name))
		for call in rule.calls do follow_call(a, "", call, {}, false)
	}
	// A value written to a column of a type the schema has a cast `as assignment` or `as implicit` to can be cast with its function.
	if len(a.cat.cast_functions) > 0 && event & (TRIGGER_INSERT | TRIGGER_UPDATE) != 0 do for name in touched {
		column := find_column(relation, name)
		if column == nil do continue
		list := a.cat.cast_functions[column.type] // ranging over the lookup itself crashes when the key is missing
		for c in list do if c.assignment do follow_call(a, c.function.schema, c.function.name, {}, false)
	}
	// What its defaults, checks, indexes and policies call, a partition's tables' and its columns' domains' too.
	if event != TRIGGER_TRUNCATE {
		tables := make([dynamic]^Relation, context.temp_allocator)
		append(&tables, relation)
		append(&tables, ..ancestors(a.cat, relation))
		if reach do append(&tables, ..descendants(relation))
		for each in tables {
			for call in each.calls do follow_call(a, "", call, {}, false)
			for column in each.columns {
				current := column.type
				for _ in 0 ..< 16 {
					t := a.cat.types[current]
					if t == nil || t.kind != 'd' do break
					for call in t.calls do follow_call(a, "", call, {}, false)
					current = t.base
				}
			}
		}
	}
}

// The triggers a write runs: the table's own for the event, and for an update those whose `update of` names a column it sets. A partition's row
// triggers include those of the partitioned tables above it, which PostgreSQL makes for each partition. With `reach`, the row triggers of the
// tables below, whose rows an insert through a partitioned table or an update or a delete without `only` reaches, and for an update of a
// partitioned table, their insert and delete ones, which a row moved to another partition runs. `truncate` runs only statement triggers.
@(private = "file")
fired_triggers :: proc(a: ^Analyzer, relation: ^Relation, event: u8, written: []string, reach: bool) -> []Fired {
	out := make([dynamic]Fired, context.temp_allocator)
	matches :: proc(t: ^Trigger, events: u8, touched: []string, row_only: bool) -> bool {
		if t.events & events == 0 || row_only && !t.row do return false
		if events == TRIGGER_UPDATE && len(t.update_of) > 0 && !key_touched(t.update_of, touched) do return false
		return true
	}
	moves := event == TRIGGER_UPDATE && relation.partition_by && reach
	// On PostgreSQL a generated column counts as set, for `update of`, when a column it's made from is.
	touched := written
	if event == TRIGGER_UPDATE && a.cat.dialect == .Postgres {
		more := make([dynamic]string, context.temp_allocator)
		append(&more, ..written)
		for column in relation.columns {
			if !column.generated || slice.contains(more[:], column.name) do continue
			if len(column.generated_reads) == 0 || key_touched(column.generated_reads, written) do append(&more, column.name)
		}
		touched = more[:]
	}
	for &t in relation.triggers {
		if matches(&t, event, touched, false) || moves && matches(&t, TRIGGER_INSERT | TRIGGER_DELETE, touched, true) do append(&out, Fired{&t, relation})
	}
	if event == TRIGGER_TRUNCATE do return out[:]
	for parent in ancestors(a.cat, relation) {
		if !parent.partitioned do continue
		for &t in parent.triggers do if matches(&t, event, touched, true) do append(&out, Fired{&t, relation})
	}
	if reach do for below in descendants(relation) {
		for &t in below.triggers {
			if matches(&t, event, touched, true) || moves && matches(&t, TRIGGER_INSERT | TRIGGER_DELETE, touched, true) do append(&out, Fired{&t, below})
		}
	}
	return out[:]
}

@(private = "file")
UNREAD_FUNCTION :: Effects{unknown = "the function it runs isn't one the schema declares"}

@(private = "file")
trigger_effects :: proc(a: ^Analyzer, t: ^Trigger) -> ^Effects {
	if t.effects != nil do return t.effects
	if a.cat.dialect == .SQLite || t.function == nil {
		e := new(Effects)
		e.unknown = t.unread != "" ? t.unread : UNREAD_FUNCTION.unknown
		t.effects = e
		return e
	}
	return function_effects(a.cat, t.function)
}

// Whether a value a trigger writes is never NULL where it runs: `new.c` and `old.c` only in an `after` row trigger, for a column that isn't NULL
// in the trigger's table, and with `old` NULL in an insert and `new` in a delete.
@(private = "file")
not_null_in :: proc(n: Nullness, fire: Fire) -> bool {
	if n.maybe do return false
	if len(n.needs) == 0 do return true
	if !fire.after || !fire.row || fire.table == nil do return false
	for need in n.needs {
		dot := strings.index_byte(need, '.')
		which := need[:dot]
		if which == "old" && fire.event == TRIGGER_INSERT || which == "new" && fire.event == TRIGGER_DELETE do return false
		column := find_column(fire.table, need[dot + 1:])
		if column == nil || !column.not_null do return false
	}
	return true
}

// What one piece of code does, where it runs. A handler's catch is taken out of what's inside it, but for what's kept.
@(private = "file")
apply_effects :: proc(a: ^Analyzer, e: ^Effects, fire: Fire, who: string) {
	if e.unknown != "" do unknown(a, fmt.tprintf("%s can break any constraint: %s", who, e.unknown))
	for refusal in e.refusals do note(a, fmt.tprintf("%s can refuse it, as a `DbError`: %s", who, refusal))
	for w in e.writes {
		outer := open_sink(a, w.catch, fire.kept)
		follow_effect_write(a, e, w, fire)
		close_sink(a, outer, w.catch, fire.kept)
	}
	for r in e.raises {
		if r.kind in r.catch && !fire.kept do continue
		add_violation_of(a, Violation{kind = r.kind, name = r.name, kept = fire.kept})
	}
	for c in e.calls do follow_call(a, c.schema, c.name, c.catch, fire.kept)
}

// Where what's broken goes while a handler's catch is taken out of it, or while it's marked as kept.
@(private = "file")
Sink :: struct {
	outer: ^[dynamic]Violation,
	own:   ^[dynamic]Violation,
}

@(private = "file")
open_sink :: proc(a: ^Analyzer, catch: Catch, kept: bool) -> Sink {
	if catch == {} && !kept do return Sink{a.sink, nil}
	own := new([dynamic]Violation, context.temp_allocator)
	own^ = make([dynamic]Violation, context.temp_allocator)
	outer := a.sink
	a.sink = own
	return Sink{outer, own}
}

@(private = "file")
close_sink :: proc(a: ^Analyzer, s: Sink, catch: Catch, kept: bool) {
	if s.own == nil do return
	a.sink = s.outer
	for v in s.own {
		if v.kind in catch && !v.kept do continue
		each := v
		each.kept ||= kept
		add_violation_of(a, each)
	}
}

// What can't be read can break anything: each kind, with no name.
@(private = "file")
unknown :: proc(a: ^Analyzer, why: string) {
	for kind in Violation_Kind do add_violation_of(a, Violation{kind = kind, kept = true})
	note(a, why)
}

@(private = "file")
note :: proc(a: ^Analyzer, text: string) {
	if a.note_sink != nil && !slice.contains(a.note_sink[:], text) do append(a.note_sink, strings.clone(text))
	if !slice.contains(a.notes[:], text) do append(&a.notes, strings.clone(text))
}

// What's added below one write, call or cascade, recorded to be added where it's met and kept for the next time (see the top of this file).
@(private)
Follow_Frame :: struct {
	sink:     ^[dynamic]Violation,
	notes:    ^[dynamic]string,
	low:      int,
	recorded: ^[dynamic]Violation,
	said:     ^[dynamic]string,
}

@(private)
open_frame :: proc(a: ^Analyzer) -> Follow_Frame {
	f := Follow_Frame{sink = a.sink, notes = a.note_sink, low = a.low}
	f.recorded = new([dynamic]Violation, context.temp_allocator)
	f.recorded^ = make([dynamic]Violation)
	f.said = new([dynamic]string, context.temp_allocator)
	f.said^ = make([dynamic]string)
	a.sink, a.note_sink, a.low = f.recorded, f.said, max(int)
	return f
}

// `depth` is where on `path` what's being followed is: what's below it that met something above it again is cut short.
@(private)
close_frame :: proc(a: ^Analyzer, f: Follow_Frame, memo: ^map[string]Followed, key: string, depth: int) {
	mine := a.low
	a.sink, a.note_sink, a.low = f.sink, f.notes, min(f.low, mine)
	done := Followed{f.recorded[:], f.said[:]}
	replay(a, done)
	if mine >= depth && key not_in memo {
		memo[strings.clone(key)] = done
	} else {
		delete(done.violations)
		for text in done.notes do delete(text)
		delete(done.notes)
	}
}

@(private)
replay :: proc(a: ^Analyzer, known: Followed) {
	for v in known.violations do add_violation_of(a, v)
	for text in known.notes do note(a, text)
}

// Parts of a key, each with its length before it, so that no two different writes have the same one, whatever their names hold: `"x,y"` is
// a column, as `x` and `y` are two.
@(private)
key_text :: proc(b: ^strings.Builder, text: string) {
	fmt.sbprintf(b, "%d:%s", len(text), text)
}

@(private)
key_list :: proc(b: ^strings.Builder, list: []string) {
	fmt.sbprintf(b, "%d[", len(list))
	for each in list do key_text(b, each)
}

// Whether this write or call is on its own way already.
@(private = "file")
met_again :: proc(a: ^Analyzer, key: string) -> bool {
	for each, i in a.path do if each == key {
		a.low = min(a.low, i)
		return true
	}
	return false
}

// Whether as much has been followed as will be, in which case the rest can break anything, and nothing above it is kept.
@(private = "file")
past_limit :: proc(a: ^Analyzer, why: string) -> bool {
	if a.followed < 10_000 && len(a.path) < 32 do return false
	unknown(a, why)
	a.low = -1
	return true
}

// A table a function names, through its `set search_path` if it has one, or as a statement would.
@(private = "file")
resolve_table :: proc(a: ^Analyzer, schema, name: string, path: []string) -> ^Relation {
	if schema != "" || len(path) == 0 do return find_relation(a.cat, schema, name)
	if r := a.cat.relations[rel_key("pg_catalog", name)]; r != nil do return r
	for each in path do if r := a.cat.relations[rel_key(each, name)]; r != nil do return r
	return nil
}

// A write a trigger, a rule or a function makes, on the table or the view it names. A name that's neither, or a materialized view, is refused
// when it runs, which is no violation; one of a trigger's transition tables can't be written.
@(private = "file")
follow_effect_write :: proc(a: ^Analyzer, e: ^Effects, w: Effect_Write, fire: Fire) {
	relation := resolve_table(a, w.schema, w.table, e.search_path)
	if relation == nil || relation.kind != 'r' && relation.kind != 'v' do return
	columns := w.columns
	if w.event == TRIGGER_INSERT && len(columns) == 0 {
		all := make([dynamic]string, context.temp_allocator)
		for column in relation.columns do if !column.generated do append(&all, column.name)
		columns = all[:]
	}
	nulls := make([dynamic]string, context.temp_allocator)
	for column, i in columns do if i >= len(w.values) || !not_null_in(w.values[i], fire) do append(&nulls, column)
	conflict_nulls := make([dynamic]string, context.temp_allocator)
	for column, i in w.conflict_set do if i >= len(w.conflict_values) || !not_null_in(w.conflict_values[i], fire) do append(&conflict_nulls, column)
	follow_write(a, relation, w, columns, nulls[:], conflict_nulls[:], fire.kept)
}

// What one write can break, worked out once for what it is (see the top of this file). Whether what it breaks is `kept` doesn't change that,
// but one that's kept isn't the same write met again as one that isn't: what it breaks comes at `commit`, past a handler the first is in.
@(private = "file")
follow_write :: proc(a: ^Analyzer, relation: ^Relation, w: Effect_Write, columns, nulls, conflict_nulls: []string, kept: bool) {
	covered := conflict_covered(a, relation, w)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "%d %v %v %v %v %v %v ", w.event, w.only, w.replace, w.cascade, w.conflict_update, kept, w.conflict)
	for part in ([]string{relation.schema, relation.name, w.conflict_constraint}) do key_text(&b, part)
	// A view's `on conflict` covers nothing of its own, and what it covers is worked out on the table it writes, so it's in the key as it's written.
	for list in ([][]string{columns, nulls, covered, w.conflict_set, conflict_nulls, w.conflict_columns}) do key_list(&b, list)
	key := strings.to_string(b)
	if met_again(a, key) do return
	if known, ok := a.cat.followed[key]; ok {
		replay(a, known)
		return
	}
	if past_limit(a, "what it writes, and what that runs in turn, is more than the compiler follows") do return
	a.followed += 1
	depth := len(a.path)
	append(&a.path, key)
	frame := open_frame(a)
	write_breaks(a, relation, w, columns, nulls, covered, conflict_nulls, kept)
	pop(&a.path)
	close_frame(a, frame, &a.cat.followed, key, depth)
}

@(private = "file")
write_breaks :: proc(a: ^Analyzer, relation: ^Relation, w: Effect_Write, columns, nulls, covered, conflict_nulls: []string, kept: bool) {
	reach := !w.only
	not_null :: proc(a: ^Analyzer, relation: ^Relation, name: string, below: bool) {
		column := find_column(relation, name)
		if column != nil && (column.not_null || below && not_null_below(relation, name)) do add_violation(a, .Not_Null, name, relation)
	}
	if relation.kind == 'v' {
		view_write(a, relation, w, columns, nulls, conflict_nulls, kept)
		return
	}
	// SQLite's `replace`, and a table whose own constraint says `on conflict replace`, delete the row in the way, which runs its delete triggers.
	replaces := a.cat.dialect == .SQLite && (w.replace || relation.replaces)
	switch w.event {
	case TRIGGER_INSERT:
		below := inserts_below(relation)
		written_can_break(a, relation, columns, covered, below)
		domain_columns(a, relation, columns)
		for name in nulls do not_null(a, relation, name, below)
		for column in relation.columns {
			if slice.contains(columns, column.name) || column.has_default || column.generated do continue
			not_null(a, relation, column.name, below)
		}
		runs_on(a, relation, TRIGGER_INSERT, columns, covered, below)
		if w.conflict_update {
			written_can_break(a, relation, w.conflict_set, nil, relation.partitioned)
			domain_columns(a, relation, w.conflict_set)
			for name in conflict_nulls do not_null(a, relation, name, relation.partitioned)
			add_incoming_keys(a, relation, w.conflict_set, false, relation.partitioned)
			runs_on(a, relation, TRIGGER_UPDATE, w.conflict_set, nil, relation.partitioned)
		}
	case TRIGGER_UPDATE:
		written_can_break(a, relation, columns, nil, reach)
		domain_columns(a, relation, columns)
		for name in nulls do not_null(a, relation, name, reach)
		add_incoming_keys(a, relation, columns, false, reach)
		runs_on(a, relation, TRIGGER_UPDATE, columns, nil, reach)
	case TRIGGER_DELETE:
		add_incoming_keys(a, relation, nil, true, reach)
		runs_on(a, relation, TRIGGER_DELETE, nil, nil, reach)
	case TRIGGER_TRUNCATE:
		truncate_runs(a, relation, reach, w.cascade)
	}
	if replaces && w.event != TRIGGER_DELETE do runs_on(a, relation, TRIGGER_DELETE, nil, nil, false)
}

// A write into a view runs the view's triggers and rules, and with neither an `instead of` row trigger nor a `do instead` rule for the event,
// PostgreSQL writes a view that reads one table or view into that, its columns as they are there. A view it can't write that way refuses the
// write, which is no violation; nor is a row its `with check option` refuses.
@(private = "file")
view_write :: proc(a: ^Analyzer, view: ^Relation, w: Effect_Write, columns, nulls, conflict_nulls: []string, kept: bool) {
	if w.event == TRIGGER_TRUNCATE do return
	runs_on(a, view, w.event, columns, nil, false)
	for t in view.triggers do if t.timing == .Instead && t.events & w.event != 0 do return
	for rule in view.rules do if rule.instead && rule.event & w.event != 0 do return
	through := view.writes_through
	if a.cat.dialect != .Postgres || through == nil do return
	base := find_relation(a.cat, through.schema, through.name)
	if base == nil || base.kind != 'r' && base.kind != 'v' do return
	// Each of the view's columns as the base's. One that's no column of it is refused if it's given a value, and left out here, as it may
	// not be: an insert without its columns names them all, but gives only as many as it has values for.
	mapped :: proc(view: ^Relation, through: ^View_Base, names: []string) -> []string {
		list := make([dynamic]string, context.temp_allocator)
		for name in names {
			for column, i in view.columns do if column.name == name && i < len(through.columns) && through.columns[i] != "" do append(&list, through.columns[i])
		}
		return list[:]
	}
	inner := w
	inner.schema, inner.table = base.schema, base.name
	inner.conflict_set, inner.conflict_columns = mapped(view, through, w.conflict_set), mapped(view, through, w.conflict_columns)
	// A target that isn't all columns of the base can't cover anything there.
	if len(inner.conflict_columns) != len(w.conflict_columns) do inner.conflict = false
	follow_write(a, base, inner, mapped(view, through, columns), mapped(view, through, nulls), mapped(view, through, conflict_nulls), kept)
}

// What code that runs writing a column of a domain can break: the domain's checks, and those of the domains it's over, as a cast to it can. An
// array of it holds each element to them.
@(private = "file")
domain_columns :: proc(a: ^Analyzer, relation: ^Relation, columns: []string) {
	for name in columns {
		column := find_column(relation, name)
		if column == nil do continue
		current := column.type
		if t := a.cat.types[current]; t != nil && t.element != "" do current = t.element
		for _ in 0 ..< 16 {
			t := a.cat.types[current]
			if t == nil || t.kind != 'd' do break
			for check in t.checks do add_violation(a, .Check, check, relation)
			current = t.base
		}
	}
}

// The keys an `on conflict` in a trigger or a function handles, as the statement's own are found: with no target every unique index the row can
// meet, or those with its columns, or by its name. SQLite's are left out: the outer statement's conflict clause can say otherwise.
@(private = "file")
conflict_covered :: proc(a: ^Analyzer, relation: ^Relation, w: Effect_Write) -> []string {
	if !w.conflict || a.cat.dialect != .Postgres do return nil
	out := make([dynamic]string, context.temp_allocator)
	every := len(w.conflict_columns) == 0 && w.conflict_constraint == ""
	add :: proc(out: ^[dynamic]string, r: ^Relation, w: Effect_Write, every, others: bool) {
		for keys in ([][]Key{own_keys(r), r.partition_keys[:]}) do for key in keys {
			if every || key.name == w.conflict_constraint || same_columns(key.columns, w.conflict_columns) do append(out, key.name)
		}
		if every && others do for key in r.other_unique do append(out, key.name)
	}
	add(&out, relation, w, every, true)
	for parent in ancestors(a.cat, relation) do if parent.partitioned do add(&out, parent, w, every, true)
	if inserts_below(relation) do for below in descendants(relation) do add(&out, below, w, every, true)
	return out[:]
}

// What `truncate` runs: the statement triggers of each table it empties, those below the one named but with `only`, and with `cascade`, every
// table with a foreign key to one of those, and theirs.
@(private = "file")
truncate_runs :: proc(a: ^Analyzer, relation: ^Relation, reach, cascade: bool) {
	tables := make([dynamic]^Relation, context.temp_allocator)
	append(&tables, relation)
	if reach do append(&tables, ..descendants(relation))
	for i := 0; cascade && i < len(tables); i += 1 {
		for key in incoming_keys(a.cat, rel_key(tables[i].schema, tables[i].name)) {
			if slice.contains(tables[:], key.from) do continue
			append(&tables, key.from)
			for below in descendants(key.from) do if !slice.contains(tables[:], below) do append(&tables, below)
		}
	}
	for each in tables do runs_on(a, each, TRIGGER_TRUNCATE, nil, nil, false)
}

// `truncate a, only b cascade`.
@(private)
analyze_truncate :: proc(a: ^Analyzer, body: json.Value) {
	if !a.cat.runs_code do return
	cascade := text_of(body, "behavior") == "DROP_CASCADE"
	for item in as_list(field(body, "relations")) {
		_, range := node(item)
		relation := find_relation(a.cat, text_of(range, "schemaname"), text_of(range, "relname"))
		if relation == nil || relation.kind != 'r' do continue
		truncate_runs(a, relation, flag_of(range, "inh"), cascade)
	}
}

// A function the schema declares, called by name from a statement, a trigger, a default or another function: what it does, followed once on
// each way to it. One that's neither declared nor built in, as an extension's, can do anything.
@(private = "file")
follow_call :: proc(a: ^Analyzer, schema, name: string, catch: Catch, kept: bool) {
	if a.cat.dialect != .Postgres do return
	funcs := a.cat.funcs[name]
	if len(funcs) == 0 {
		if schema != "pg_catalog" do unknown(a, fmt.tprintf("it calls `%s`, which the schema doesn't declare", name))
		return
	}
	for fn in funcs {
		if !fn.user do continue
		// An aggregate runs the functions it's made of, which are functions, not aggregates, and are the schema's or the server's.
		if fn.declared == nil {
			for part in fn.parts {
				parts := a.cat.funcs[part.name] // ranging over the lookup itself crashes when the key is missing
				for each in parts do if each.user && each.declared != nil && (part.schema == "" || each.declared.schema == part.schema) {
					outer := open_sink(a, catch, kept)
					call_function(a, each, kept)
					close_sink(a, outer, catch, kept)
				}
			}
			continue
		}
		if schema != "" && schema != "pg_catalog" && fn.declared.schema != schema do continue
		outer := open_sink(a, catch, kept)
		call_function(a, fn, kept)
		close_sink(a, outer, catch, kept)
	}
}

// What a call of one function adds, before what a handler around the call catches is taken out.
@(private = "file")
call_function :: proc(a: ^Analyzer, fn: ^Func, kept: bool) {
	key := fmt.tprintf("call %p %v", fn, kept)
	if met_again(a, key) do return
	if known, ok := a.cat.followed[key]; ok {
		replay(a, known)
		return
	}
	if past_limit(a, "what it calls, and what that calls in turn, is more than the compiler follows") do return
	a.followed += 1
	depth := len(a.path)
	append(&a.path, key)
	frame := open_frame(a)
	apply_effects(a, function_effects(a.cat, fn), Fire{kept = kept}, fmt.tprintf("`%s`", fn.name))
	pop(&a.path)
	close_frame(a, frame, &a.cat.followed, key, depth)
}

// The functions the schema declares that a statement calls, and that the views it reads do.
@(private)
follow_declared_calls :: proc(a: ^Analyzer, stmt: json.Value) {
	calls := make([dynamic]string, context.temp_allocator)
	collect_calls(a.cat, stmt, &calls, 0)
	for name in calls {
		declared := a.cat.funcs[name] // ranging over the lookup itself crashes when the key is missing
		for fn in declared do if fn.user {
			follow_call(a, "", name, {}, false)
			break
		}
	}
	if !a.cat.runs_code do return
	views :: proc(a: ^Analyzer, v: json.Value, depth: int) {
		if depth > 400 do return
		#partial switch x in v {
		case json.Object:
			for key, item in x {
				if key == "RangeVar" {
					if r := find_relation(a.cat, text_of(item, "schemaname"), text_of(item, "relname")); r != nil && r.kind == 'v' do for call in r.calls do follow_call(a, "", call, {}, false)
				}
				views(a, item, depth + 1)
			}
		case json.Array:
			for item in x do views(a, item, depth + 1)
		}
	}
	views(a, stmt, 0)
}

// Whether a `before` row trigger for `event` can skip a row this writes to `r`: one of its own; on a partition, one of the partitioned tables
// above it, which PostgreSQL makes for each partition; and with `below`, one of the tables under it, as a row inserted through a partitioned
// table is in a partition and an `update` without `only` reaches the rows of the tables that inherit it. On PostgreSQL, what it does is read:
// `return null` skips any row, `return old` an insert's and `return new` a delete's, and one that can't be read can skip it.
@(private)
before_trigger :: proc(a: ^Analyzer, r: ^Relation, event: u8, below: bool) -> bool {
	if !a.cat.before_triggers do return false
	tables := make([dynamic]^Relation, context.temp_allocator)
	append(&tables, r)
	for parent in ancestors(a.cat, r) do if parent.partitioned do append(&tables, parent)
	if below do append(&tables, ..descendants(r))
	for each in tables {
		if a.cat.dialect != .Postgres {
			for trigger in each.before_triggers do if trigger.events & event != 0 do return true
			continue
		}
		for &t in each.triggers {
			if t.timing != .Before || !t.row || t.events & event == 0 do continue
			e := trigger_effects(a, &t)
			if e.unknown != "" || e.skips & event != 0 do return true
		}
	}
	return false
}

// An `update`'s or a `merge`'s `returning`, where a `before` row trigger for one of `events` can change what's written: what the `where`
// and the assignments say of NULL isn't what's returned, for a column it can set to NULL. On SQLite, only one that writes rows can, by changing
// the row being updated, which SQLite reads again but for the columns the `set` assigns, `assigned`.
@(private)
written_by_trigger :: proc(a: ^Analyzer, relation: ^Relation, rel: ^Rel_Ref, below: bool, events: u8, assigned: []string) {
	if rel == nil || !a.cat.before_triggers do return
	if a.cat.dialect != .Postgres {
		if !before_trigger(a, relation, events, below) do return
		writes := false
		for trigger in relation.before_triggers do writes = writes || trigger.writes && trigger.events & events != 0
		if !writes do return
		for c in rel.cols {
			if slice.contains(assigned, c.name) do continue
			c.where_fact, c.on_fact = false, false
		}
		return
	}
	tables := make([dynamic]^Relation, context.temp_allocator)
	append(&tables, relation)
	for parent in ancestors(a.cat, relation) do if parent.partitioned do append(&tables, parent)
	if below do append(&tables, ..descendants(relation))
	all := false
	nulls := make([dynamic]string, context.temp_allocator)
	for each in tables do for &t in each.triggers {
		if t.timing != .Before || !t.row || t.events & events == 0 do continue
		e := trigger_effects(a, &t)
		if e.unknown != "" {
			all = true
			continue
		}
		for s in e.sets {
			if s.update_only && events & TRIGGER_UPDATE == 0 do continue
			// In a `before` trigger, `not null` hasn't been checked, so `new.c` can be NULL.
			if !s.value.maybe && len(s.value.needs) == 0 do continue
			if s.column == "" do all = true
			else do append(&nulls, s.column)
		}
	}
	for c in rel.cols {
		if !all && !slice.contains(nulls[:], c.name) do continue
		c.where_fact, c.on_fact = false, false
	}
}
