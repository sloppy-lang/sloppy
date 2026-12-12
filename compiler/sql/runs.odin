/*
What runs when a statement writes rows, and what that can break: the triggers of the tables it writes, their rules, and the functions the schema
declares that it, a default, a check, an index or a policy calls, followed through what each of those writes in turn. effects.odin says what each
does; this works out, against the catalog, what each write can break, as a statement of its own on its table would.

What a write breaks is worked out once for the schema, for what the write is: its table, its event, the columns it writes, which of them can be
NULL, and what an `on conflict` covers. So is what a call of a function breaks, and what a delete or an update breaks through the foreign keys
that refer to its table. Each of those is a node. Reading one, once, gives what it breaks itself and the nodes it goes on to, each through the
handlers and the `initially deferred` triggers on the way there, which take out what they catch and mark what comes at `commit` as kept. A
group of nodes that go on to each other, as functions that call each other do, is settled together, until nothing more comes of going round
it: what any way through it can break, however many times round (PostgreSQL stops a way that's too deep, which then breaks nothing more). So
a node is the same whichever statement asks first, and a statement costs what the nodes it reaches cost the first time, and then what it
writes itself. Past 100,000 nodes for a schema, 20,000,000 violations held by them all told, or 100,000,000 steps of settling their groups
all told, one worked out after that can break anything (see `Summary_Bound`).
*/
package sql

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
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

// What one write, call or cascade breaks (see the top of this file).
Summary_Node :: struct {
	what:     Node_Kind,
	// What it is: a write's table and what's written, a call's function, a cascade's table and what's changed in it.
	relation: ^Relation,
	write:    Effect_Write,
	columns, nulls, covered, conflict_nulls: []string,
	fn:       ^Func,
	deleting, reach: bool,
	// What reading it gives: what it breaks itself, what it says for hover, and the nodes it goes on to.
	own:      []u32,
	said:     [dynamic]string,
	edges:    [dynamic]Summary_Edge,
	// What it breaks and says, all told, once it's settled. Violations are by where they are in the catalog's `summary_violations`.
	value:    []u32,
	notes:    [dynamic]string,
	state:    Node_State,
	index, low: int, // where it was met in working out the group it's in
}

Node_Kind :: enum u8 {
	Write,
	Call,
	Cascade,
}

Node_State :: enum u8 {
	New,
	Open,
	Settled,
}

// A node another goes on to, and what the handlers and deferred triggers on the way do to what it breaks.
Summary_Edge :: struct {
	to:   ^Summary_Node,
	pass: Pass,
}

// What a handler and a deferred trigger do to what's broken inside them: take out what `catch` catches of what isn't kept, and mark the rest
// kept if `kept`. Several, one inside another, are one of these too.
Pass :: struct {
	catch: Catch,
	kept:  bool,
}

// What a violation is after a pass: taken out, marked kept, or as it was.
@(private = "file")
pass_through :: proc(cat: ^Catalog, pass: Pass, id: u32) -> (u32, bool) {
	v := cat.summary_violations[id]
	if v.kind in pass.catch && !v.kept do return 0, false
	if !pass.kept || v.kept do return id, true
	v.kept = true
	return violation_id(cat, v), true
}

// Where a violation is in `summary_violations`, put there, with its names in the summary's arena, if it isn't yet.
@(private = "file")
violation_id :: proc(cat: ^Catalog, v: Violation) -> u32 {
	if id, ok := cat.summary_ids[v]; ok do return id
	alloc := summary_allocator(cat)
	if cat.summary_violations == nil {
		cat.summary_violations = make([dynamic]Violation, alloc)
		cat.summary_ids = make(map[Violation]u32, alloc)
	}
	kept := Violation{v.kind, strings.clone(v.name, alloc), strings.clone(v.relation, alloc), v.kept}
	id := u32(len(cat.summary_violations))
	append(&cat.summary_violations, kept)
	cat.summary_ids[kept] = id
	return id
}

// The summary's backstop (see the top of this file): how many nodes a schema's summary has, how many violations they hold all told, and how
// many steps settling their groups takes all told, before one worked out after can break anything. The catalog's `summary_bound` starts as these.
Summary_Bound :: struct {
	nodes, held, work: int,
}

@(private)
SUMMARY_NODES :: 100_000
@(private)
SUMMARY_HELD :: 20_000_000
@(private)
SUMMARY_WORK :: 100_000_000

// Whether a node worked out now is past what the summary holds.
@(private = "file")
past_bound :: proc(cat: ^Catalog) -> bool {
	return len(cat.summary) > cat.summary_bound.nodes || cat.summary_held > cat.summary_bound.held || cat.summary_work > cat.summary_bound.work
}

// Whether this is the statement's own, not a node being read: where what's allocated for it is freed when it's done.
@(private = "file")
at_statement :: proc(a: ^Analyzer) -> bool {
	return a.reading == nil && a.sink == nil
}

// What runs when a statement writes rows of `relation` for `event`, having written `touched`, with `covered` handled by an `on conflict`, and with
// `reach` into the tables below it, and what it can break: what its triggers and rules write and raise, what a `before` row trigger sets in the
// row, and what the functions its defaults, checks and policies call do.
@(private)
runs_on :: proc(a: ^Analyzer, relation: ^Relation, event: u8, touched: []string, covered: []string, reach: bool) {
	if !a.cat.runs_code do return
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = !at_statement(a))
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
			for column in each.columns do for t in domains_of(a.cat, column.type) do for call in t.calls do follow_call(a, "", call, {}, false)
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

// Where what's broken goes while a handler's catch is taken out of it, or while it's marked as kept. A node met inside one is gone on to
// through it, and through those around it, as one `Pass`.
@(private = "file")
Sink :: struct {
	outer: ^[dynamic]Violation,
	own:   ^[dynamic]Violation,
	pass:  Pass,
}

@(private = "file")
open_sink :: proc(a: ^Analyzer, catch: Catch, kept: bool) -> Sink {
	if catch == {} && !kept do return Sink{a.sink, nil, a.pass}
	own := new([dynamic]Violation, context.temp_allocator)
	own^ = make([dynamic]Violation, context.temp_allocator)
	s := Sink{a.sink, own, a.pass}
	a.sink = own
	// What this one doesn't take out and doesn't mark goes on to the one around it.
	a.pass = Pass{catch + (kept ? {} : a.pass.catch), kept || a.pass.kept}
	return s
}

@(private = "file")
close_sink :: proc(a: ^Analyzer, s: Sink, catch: Catch, kept: bool) {
	if s.own == nil do return
	a.sink, a.pass = s.outer, s.pass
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
	if a.note_sink != nil {
		if !slice.contains(a.note_sink[:], text) do append(a.note_sink, strings.clone(text, a.note_sink.allocator))
		return
	}
	if !slice.contains(a.notes[:], text) do append(&a.notes, strings.clone(text))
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

// The node of this key, made if it's new.
@(private = "file")
summary_node :: proc(a: ^Analyzer, key: string) -> (n: ^Summary_Node, made: bool) {
	if found, ok := a.cat.summary[key]; ok do return found, false
	alloc := summary_allocator(a.cat)
	n = new(Summary_Node, alloc)
	n.said, n.edges, n.notes = make([dynamic]string, alloc), make([dynamic]Summary_Edge, alloc), make([dynamic]string, alloc)
	a.cat.summary[strings.clone(key, alloc)] = n
	return n, true
}

@(private = "file")
summary_allocator :: proc(cat: ^Catalog) -> mem.Allocator {
	if cat.summary_arena == nil {
		cat.summary_arena = new(mem.Dynamic_Arena)
		mem.dynamic_arena_init(cat.summary_arena)
	}
	return mem.dynamic_arena_allocator(cat.summary_arena)
}

@(private = "file")
clone_list :: proc(list: []string, alloc: mem.Allocator) -> []string {
	out := make([]string, len(list), alloc)
	for each, i in list do out[i] = strings.clone(each, alloc)
	return out
}

// Going on to a node: from one being read, it's where that one goes on to; from the statement, it's worked out if it isn't yet, and what it
// breaks and says is added.
@(private = "file")
reach_node :: proc(a: ^Analyzer, n: ^Summary_Node) {
	if a.reading != nil {
		append(&a.reading.edges, Summary_Edge{n, a.pass})
		return
	}
	if n.state != .Settled do work_out(a, n)
	for id in n.value do add_violation_of(a, a.cat.summary_violations[id])
	for text in n.notes do note(a, text)
}

// What a node breaks itself, and the nodes it goes on to, read once.
@(private = "file")
read_node :: proc(a: ^Analyzer, n: ^Summary_Node) {
	// What it takes to read is freed once it's read, in a run too (see `Scratch`): what's kept is the summary's.
	scratch, allocator := scratch_begin(reuse = false)
	defer scratch_end(scratch)
	context.temp_allocator = allocator
	own := make([dynamic]Violation, context.temp_allocator)
	sink, said, pass := a.sink, a.note_sink, a.pass
	a.sink, a.note_sink, a.pass, a.reading = &own, &n.said, {}, n
	defer {
		a.sink, a.note_sink, a.pass, a.reading = sink, said, pass, nil
	}
	if past_bound(a.cat) {
		unknown(a, PAST_BOUND)
	} else {
		switch n.what {
		case .Write: write_breaks(a, n.relation, n.write, n.columns, n.nulls, n.covered, n.conflict_nulls)
		case .Call: apply_effects(a, function_effects(a.cat, n.fn), Fire{}, fmt.tprintf("`%s`", n.fn.name))
		case .Cascade: cascade_breaks(a, n.relation, n.columns, n.deleting, n.reach)
		}
	}
	// Its names, which can be the statement's, are the summary's from here.
	n.own = make([]u32, len(own), summary_allocator(a.cat))
	for v, i in own do n.own[i] = violation_id(a.cat, v)
}

@(private)
PAST_BOUND :: "what it runs, and what that runs in turn, is more than the compiler follows"

// Each node `root` reaches that isn't settled yet is read, and each group of them that go on to each other is settled, the groups below
// first, as they're found: Tarjan's way of finding them, with a stack of its own rather than the call stack.
@(private = "file")
work_out :: proc(a: ^Analyzer, root: ^Summary_Node) {
	Visit :: struct {
		n:    ^Summary_Node,
		next: int,
	}
	visits := make([dynamic]Visit)
	stack := make([dynamic]^Summary_Node)
	defer {
		delete(visits)
		delete(stack)
	}
	count := 0
	open :: proc(a: ^Analyzer, n: ^Summary_Node, visits: ^[dynamic]Visit, stack: ^[dynamic]^Summary_Node, count: ^int) {
		n.index, n.low, n.state = count^, count^, .Open
		count^ += 1
		append(stack, n)
		read_node(a, n)
		append(visits, Visit{n, 0})
	}
	open(a, root, &visits, &stack, &count)
	for len(visits) > 0 {
		top := &visits[len(visits) - 1]
		n := top.n
		if top.next < len(n.edges) {
			to := n.edges[top.next].to
			top.next += 1
			switch to.state {
			case .New: open(a, to, &visits, &stack, &count)
			case .Open: n.low = min(n.low, to.index)
			case .Settled:
			}
			continue
		}
		pop(&visits)
		if len(visits) > 0 {
			above := visits[len(visits) - 1].n
			above.low = min(above.low, n.low)
		}
		if n.low != n.index do continue
		first := len(stack) - 1
		for stack[first] != n do first -= 1
		settle(a, stack[first:])
		for m in stack[first:] do m.state = .Settled
		resize(&stack, first)
	}
}

// What each node of a group breaks: what it breaks itself, then what the nodes outside the group it goes on to do, in the order it goes on
// to them; then, until nothing more comes of it, what the nodes of the group give those that go on to them, in an order of their own (by kind,
// name, table and whether it's kept), as which of the group is met first depends on where a statement came in. Each node of a group goes on to
// every other, so each says what any of them does. Past what the summary holds (see the top of this file), each can break anything. Each step
// counts against the summary's `work`: a violation or a note taken from a node outside, one given over an edge inside the group, and a note
// the group shares, given to each member, so that a group whose members are many and hold little can't take time without bound.
@(private = "file")
settle :: proc(a: ^Analyzer, group: []^Summary_Node) {
	scratch, t := scratch_begin(reuse = false)
	defer scratch_end(scratch)
	cat := a.cat
	Member :: struct {
		list: [dynamic]u32,
		bits: [dynamic]u64, // which are in `list`
	}
	add :: proc(m: ^Member, id: u32) -> bool {
		word, bit := int(id / 64), u64(1) << (id % 64)
		if word >= len(m.bits) do resize(&m.bits, word + 1)
		if m.bits[word] & bit != 0 do return false
		m.bits[word] |= bit
		append(&m.list, id)
		return true
	}
	// The notes the group's members say, each once, by where it is in `texts`, and which member said it last, or -1: a member says one
	// once, as all a member says is said together.
	Notes :: struct {
		at:    map[string]int,
		texts: [dynamic]string,
		last:  [dynamic]int,
	}
	notes := Notes{make(map[string]int, allocator = t), make([dynamic]string, t), make([dynamic]int, t)}
	say :: proc(notes: ^Notes, n: ^Summary_Node, i: int, text: string) {
		k, found := notes.at[text]
		if !found {
			k = len(notes.texts)
			notes.at[text] = k
			append(&notes.texts, text)
			append(&notes.last, -1)
		}
		if notes.last[k] == i do return
		notes.last[k] = i
		append(&n.notes, text)
	}
	members := make([]Member, len(group), t)
	place := make(map[^Summary_Node]int, allocator = t)
	for n, i in group {
		place[n] = i
		members[i] = Member{make([dynamic]u32, t), make([dynamic]u64, t)}
	}
	// What a pass that keeps makes of each violation, by its id, plus one, once it's been looked up: going round, each is met again and again.
	kept := make([dynamic]u32, t)
	through :: proc(cat: ^Catalog, kept: ^[dynamic]u32, pass: Pass, id: u32) -> (u32, bool) {
		v := &cat.summary_violations[id]
		if v.kind in pass.catch && !v.kept do return 0, false
		if !pass.kept || v.kept do return id, true
		if int(id) < len(kept) && kept[id] != 0 do return kept[id] - 1, true
		passed, _ := pass_through(cat, pass, id)
		if int(id) >= len(kept) do resize(kept, int(id) + 1)
		kept[id] = passed + 1
		return passed, true
	}
	room := cat.summary_bound.held - cat.summary_held
	steps := cat.summary_bound.work - cat.summary_work
	held, work := 0, 0
	round := len(group) > 1
	outside: for n, i in group {
		for id in n.own do if add(&members[i], id) do held += 1
		for text in n.said do say(&notes, n, i, text)
		for e in n.edges {
			if e.to in place {
				round = true
				continue
			}
			work += len(e.to.value) + len(e.to.notes)
			if work > steps do break outside
			for id in e.to.value {
				passed, ok := through(cat, &kept, e.pass, id)
				if ok && add(&members[i], passed) do held += 1
			}
			for text in e.to.notes do say(&notes, n, i, text)
			if held > room do break outside
		}
	}
	if round && held <= room && work <= steps {
		Into :: struct {
			from: int,
			pass: Pass,
		}
		into := make([][dynamic]Into, len(group), t)
		for n, i in group do for e in n.edges do if j, ok := place[e.to]; ok do append(&into[j], Into{i, e.pass})
		own := make([]int, len(group), t)
		given := make([]int, len(group), t)
		waiting := make([dynamic]int, t)
		queued := make([]bool, len(group), t)
		for _, i in group {
			own[i] = len(members[i].list)
			append(&waiting, i)
			queued[i] = true
		}
		rounds: for len(waiting) > 0 {
			j := pop(&waiting)
			queued[j] = false
			for ; given[j] < len(members[j].list); given[j] += 1 {
				work += len(into[j])
				if work > steps do break rounds
				id := members[j].list[given[j]]
				for each in into[j] {
					passed, ok := through(cat, &kept, each.pass, id)
					if !ok || !add(&members[each.from], passed) do continue
					held += 1
					if held > room do break rounds
					if !queued[each.from] {
						append(&waiting, each.from)
						queued[each.from] = true
					}
				}
			}
		}
		// What the group shares: each member is given each note it doesn't say yet.
		work += len(group) * len(notes.texts)
		held += len(group) * len(notes.texts)
		if held <= room && work <= steps {
			// What the group gives each, in the order of the group's own, after what it has of its own. All it gives is put in that order
			// once, and each member's part in the same order: by sorting it, or, where that's longer than all the group gives, by picking
			// out of that what's the member's and not its own. So it costs about what the group holds.
			before :: proc(x, y: Violation) -> bool {
				if x.kind != y.kind do return x.kind < y.kind
				if x.name != y.name do return x.name < y.name
				if x.relation != y.relation do return x.relation < y.relation
				return !x.kept && y.kept
			}
			has :: proc(bits: []u64, id: u32) -> bool {
				word := int(id / 64)
				return word < len(bits) && bits[word] & (u64(1) << (id % 64)) != 0
			}
			all := Member{make([dynamic]u32, t), make([dynamic]u64, t)}
			for m, i in members do for id in m.list[own[i]:] do add(&all, id)
			context.user_ptr = cat
			slice.sort_by(all.list[:], proc(x, y: u32) -> bool {
				cat := (^Catalog)(context.user_ptr)
				return before(cat.summary_violations[x], cat.summary_violations[y])
			})
			rank := make([]u32, len(cat.summary_violations), t)
			for id, r in all.list do rank[id] = u32(r)
			context.user_ptr = &rank
			mine := make([]u64, len(all.bits), t)
			for &m, i in members {
				part := m.list[own[i]:]
				log := 1
				for k := len(part); k > 1; k /= 2 do log += 1
				if len(part) * log <= len(all.list) {
					slice.sort_by(part, proc(x, y: u32) -> bool {
						rank := (^[]u32)(context.user_ptr)
						return rank[x] < rank[y]
					})
					continue
				}
				for id in m.list[:own[i]] do if int(id / 64) < len(mine) do mine[id / 64] |= u64(1) << (id % 64)
				next := own[i]
				for id in all.list do if has(m.bits[:], id) && !has(mine, id) {
					m.list[next] = id
					next += 1
				}
				for id in m.list[:own[i]] do if int(id / 64) < len(mine) do mine[id / 64] &~= u64(1) << (id % 64)
			}
			// And the notes all of them say, in order, after each one's own.
			order := make([]int, len(notes.texts), t)
			for _, k in order do order[k] = k
			context.user_ptr = &notes
			slice.sort_by(order, proc(x, y: int) -> bool {
				notes := (^Notes)(context.user_ptr)
				return notes.texts[x] < notes.texts[y]
			})
			for n, i in group {
				for text in n.notes do notes.last[notes.at[text]] = i
				for k in order do say(&notes, n, i, notes.texts[k])
			}
		}
	}
	cat.summary_work += work
	alloc := summary_allocator(cat)
	if held > room || work > steps {
		// More than the summary holds: each can break anything, as code that can't be read can.
		past := make([dynamic]u32, t)
		for kind in Violation_Kind do append(&past, violation_id(cat, Violation{kind = kind, kept = true}))
		for n in group {
			n.value = slice.clone(past[:], alloc)
			if !slice.contains(n.notes[:], PAST_BOUND) do append(&n.notes, PAST_BOUND)
		}
		cat.summary_held = cat.summary_bound.held + 1
		return
	}
	for n, i in group {
		n.value = slice.clone(members[i].list[:], alloc)
		cat.summary_held += len(n.value) + len(n.notes)
	}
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
	follow_write(a, relation, w, columns, nulls[:], conflict_nulls[:])
}

// What one write can break, worked out once for what it is (see the top of this file): its node.
@(private = "file")
follow_write :: proc(a: ^Analyzer, relation: ^Relation, w: Effect_Write, columns, nulls, conflict_nulls: []string) {
	covered := conflict_covered(a, relation, w)
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "write %p %d %v %v %v %v %v ", relation, w.event, w.only, w.replace, w.cascade, w.conflict_update, w.conflict)
	key_text(&b, w.conflict_constraint)
	// A view's `on conflict` covers nothing of its own, and what it covers is worked out on the table it writes, so it's in the key as it's written.
	for list in ([][]string{columns, nulls, covered, w.conflict_set, conflict_nulls, w.conflict_columns}) do key_list(&b, list)
	n, made := summary_node(a, strings.to_string(b))
	if made {
		alloc := summary_allocator(a.cat)
		n.what, n.relation = .Write, relation
		n.write = Effect_Write {
			event               = w.event,
			only                = w.only,
			conflict            = w.conflict,
			conflict_columns    = clone_list(w.conflict_columns, alloc),
			conflict_constraint = strings.clone(w.conflict_constraint, alloc),
			conflict_update     = w.conflict_update,
			conflict_set        = clone_list(w.conflict_set, alloc),
			replace             = w.replace,
			cascade             = w.cascade,
		}
		n.columns, n.nulls, n.covered, n.conflict_nulls = clone_list(columns, alloc), clone_list(nulls, alloc), clone_list(covered, alloc), clone_list(conflict_nulls, alloc)
	}
	reach_node(a, n)
}

// What a delete or an update of a table breaks through the foreign keys that refer to it, worked out once for the table and what's changed:
// its node, read with `cascade_breaks`.
@(private)
follow_cascade :: proc(a: ^Analyzer, relation: ^Relation, touched: []string, deleting, reach: bool) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore = !at_statement(a))
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "cascade %p %v %v ", relation, deleting, reach)
	key_list(&b, touched)
	n, made := summary_node(a, strings.to_string(b))
	if made {
		n.what, n.relation, n.deleting, n.reach = .Cascade, relation, deleting, reach
		n.columns = clone_list(touched, summary_allocator(a.cat))
	}
	reach_node(a, n)
}

@(private = "file")
write_breaks :: proc(a: ^Analyzer, relation: ^Relation, w: Effect_Write, columns, nulls, covered, conflict_nulls: []string) {
	reach := !w.only
	not_null :: proc(a: ^Analyzer, relation: ^Relation, name: string, below: bool) {
		column := find_column(relation, name)
		if column != nil && (column.not_null || below && not_null_below(relation, name)) do add_violation(a, .Not_Null, name, relation)
	}
	if relation.kind == 'v' {
		view_write(a, relation, w, columns, nulls, conflict_nulls)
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
view_write :: proc(a: ^Analyzer, view: ^Relation, w: Effect_Write, columns, nulls, conflict_nulls: []string) {
	if w.event == TRIGGER_TRUNCATE do return
	runs_on(a, view, w.event, columns, nil, false)
	for t in view.triggers do if t.timing == .Instead && t.events & w.event != 0 do return
	for rule in view.rules do if rule.instead && rule.event & w.event != 0 do return
	through := view.writes_through
	if a.cat.dialect != .Postgres || through == nil do return
	base := through.relation
	if base.kind != 'r' && base.kind != 'v' do return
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
	follow_write(a, base, inner, mapped(view, through, columns), mapped(view, through, nulls), mapped(view, through, conflict_nulls))
}

// What code that runs writing a column of a domain can break: the domain's checks, and those of the domains it's over, as a cast to it can; and
// an array's elements' and a composite's fields' (see `domains_of`).
@(private = "file")
domain_columns :: proc(a: ^Analyzer, relation: ^Relation, columns: []string) {
	for name in columns {
		column := find_column(relation, name)
		if column == nil do continue
		for t in domains_of(a.cat, column.type) do for check in t.checks do add_violation(a, .Check, check, relation)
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
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	cascade := text_of(body, "behavior") == "DROP_CASCADE"
	for item in as_list(field(body, "relations")) {
		_, range := node(item)
		relation := find_relation(a.cat, text_of(range, "schemaname"), text_of(range, "relname"))
		if relation == nil || relation.kind != 'r' do continue
		truncate_runs(a, relation, flag_of(range, "inh"), cascade)
	}
}

// A function the schema declares, called by name from a statement, a trigger, a default or another function: what it does, through a handler
// around the call and whether it's kept. One that's neither declared nor built in, as an extension's, can do anything.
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
					call_function(a, each)
					close_sink(a, outer, catch, kept)
				}
			}
			continue
		}
		if schema != "" && schema != "pg_catalog" && fn.declared.schema != schema do continue
		outer := open_sink(a, catch, kept)
		call_function(a, fn)
		close_sink(a, outer, catch, kept)
	}
}

// What a call of one function breaks, before what a handler around the call catches is taken out: its node.
@(private = "file")
call_function :: proc(a: ^Analyzer, fn: ^Func) {
	n, made := summary_node(a, fmt.tprintf("call %p", fn))
	if made do n.what, n.fn = .Call, fn
	reach_node(a, n)
}

// The functions the schema declares that a statement calls, and that the views it reads do.
@(private)
follow_declared_calls :: proc(a: ^Analyzer, stmt: json.Value) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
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
