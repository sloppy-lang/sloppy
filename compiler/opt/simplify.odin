package opt

import "base:intrinsics"
import "core:slice"
import "core:strings"

// Makes a function smaller and quicker by what can be seen in it alone.
//
// It goes over the blocks once, each after the one that's right above it, the last that every way to it goes through. So what was made or found out above a
// block is there while it's gone over, and is forgotten once all that's under that one has been. Each value is made again from what the ones it takes are by
// then: `fold` says what it comes out as, and if the same was made above, it's that. A block is only gone over if something that can run goes there, and a
// Branch on what's known goes one way.
//
// Blocks right under the same one are gone over as they are in `order`. So all ways to a block have been by then, but for the jumps back to a loop's head:
// each of the others comes from under the block that's right above it, and from a block that's earlier in the order.
//
// What's known of a value somewhere holds wherever that's above, however often a loop goes around. A value is made once each time round, and to come to the
// second place without the first since then, there'd have to be a way there that never goes through the first.

@(private = "file")
MOST_ROUNDS :: 3 // going over it again finds what a way that's gone was in the way of. After a few there's hardly anything left
@(private = "file")
MOST_LIGHT :: 8 // as many instructions are worked out for each way to a block, to see whether it can go by
@(private = "file")
MOST_FACTS :: 32 // as many are looked at, the last ones, as those are about what's near. There are hardly ever more

// A Pure instruction that's been made, by a hash of what it does and takes.
@(private = "file")
Made :: struct {
	id:     Id,
	place:  u32, // in `table`
	before: u32, // the one that was there before it, or NO_PLACE
}

// What a value could be before more was found out about it.
@(private = "file")
Was :: struct {
	id:   Id,
	span: Span,
}

// The ways in which two values can compare.
@(private = "file")
Fact :: struct {
	a, b: Id,
	ways: Ways,
}

// How much was known when a block was started, or a way was gone along.
@(private = "file")
Scope :: struct {
	made, stood, narrowed, facts: int,
}

// Of a block, whether a way can go by it, once that's been asked. And the last way that did, with where in `passed` the block's values are then.
@(private = "file")
Going :: struct {
	light:      enum u8 {Unasked, Heavy, Light},
	way, first: u32,
}

@(private = "file")
Simplifier :: struct {
	using known: Known,
	f:             ^Function,
	shape:         Shape,
	memory:        Memory,
	// The checked operation whose sum, difference or product fits in the block that's gone over, if it's come to only from there.
	fits:          Inst,
	rooms:         bool, // whether it has any
	under, beside: []Block_Id, // of a block: the first of the ones right under it, and the next that's right under the same one
	goes:          []u8, // of a block: which of its edges can be gone along, a bit for each. None if it can't be reached
	scopes:        []Scope, // of a block
	made:          [dynamic]Made, // on the way to where it's at
	table:         []u32, // the last of `made` in each place, or NO_PLACE. As long as a power of two
	stands:        []Id, // of a value: the constant that it is where it's at, or NONE if that isn't known
	stood:         [dynamic]Id, // the values that have one of those
	spans:         []Span, // of a value: what it can be where it's at. Of a parameter that isn't come to yet: of what it's given
	narrowed:      [dynamic]Was, // what `spans` had, for those that more was found out about
	facts:         [dynamic]Fact,
	uncounted:     []bool, // of a parameter: whether all it's given is null or a literal
	going:         []Going, // of a block
	steps:         [dynamic]Step, // the ways that can go by a block
	passed:        [dynamic]Passed, // and what's in those blocks
	rests:         [dynamic]Id, // the comparisons of what's left by a power of two
}

simplify :: proc(f: ^Function) -> Problem {
	left := MOST_ROUNDS
	for {
		s: Simplifier
		start(&s, f)
		walk(&s)
		changed := finish(&s) or_return
		tidy(f) or_return
		left -= 1
		// What's in a room is known once it's a value. It can be the address of another room, so that's looked at again after.
		if s.rooms && (empty_rooms(f) or_return) {
			tidy(f) or_return
			left = max(left, 1)
		} else if !changed || left == 0 {
			return nil
		}
	}
}

@(private = "file")
start :: proc(s: ^Simplifier, f: ^Function) {
	blocks, insts := len(f.blocks.items), len(f.insts.items)
	s.known, s.f, s.shape = {known_span, known_ways}, f, shape(f)
	s.under, s.beside = scratch(Block_Id, blocks, NOWHERE), scratch(Block_Id, blocks, NOWHERE)
	#reverse for b, i in f.order.items do if i > 0 { // backward, so that each list has the order's
		above := s.shape.above[b]
		s.beside[b] = s.under[above]
		s.under[above] = b
		if get_block(f, b).head do load_once(f, &s.shape, b)
	}
	s.goes, s.scopes = scratch(u8, blocks, 0), scratch(Scope, blocks, Scope{})
	s.going = scratch(Going, blocks, Going{way = NO_PLACE})
	size := 16
	for size < insts do size *= 2
	s.table = scratch(u32, size, NO_PLACE)
	s.stands, s.uncounted = scratch(Id, insts, NONE), scratch(bool, insts, false)
	s.spans = scratch(Span, insts, ANY_WORD)
	rooms, cells: u32
	for &inst, id in f.insts.items do #partial switch inst.op {
	case .Phi: s.spans[id] = {max(i64), min(i64)} // nothing yet, which joined with another is that
	case .Room: rooms += 1
	case .Load, .Store: cells += 1
	case: if inst.kind == .Bool do s.spans[id] = {0, 1}
	}
	s.rooms = rooms != 0
	s.memory = memory_of(f, &s.shape, s.goes, rooms, cells)
}

// A scan often starts every turn by reading its length. Move only the
// very first load to the one jump into the loop. It runs even for zero
// turns. Nothing on any way back may write or observe an atomic change.
@(private = "file")
load_once :: proc(f: ^Function, shape: ^Shape, b: Block_Id) {
	code := &get_block(f, b).code
	load := get(f, code.items[0])
	if load.op != .Load || get(f, load.a).block == b do return
	ways, at := preds_of(shape, b), shape.place[b]
	if len(ways) < 2 do return
	from := ways[0].from
	if end_of(f, from).op != .Jump || shape.place[ways[1].from] < at do return
	last_back := shape.place[ways[len(ways)-1].from]
	if last_back - at > 64 do return
	for here in f.order.items[at:last_back+1] {
		block := get_block(f, here)
		if here != b && block.head do return
		if shape.loop[here] != b do continue // a way out, as to a panic
		for id in block.code.items {
			i := get(f, id)
			if has(i.op, {.Writes}) || .Atomic in i.flags do return
		}
	}
	before := &get_block(f, from).code
	push(f.arena, before, last(before^)^)
	before.items[len(before.items)-2] = code.items[0]
	load.block = from
	copy(code.items, code.items[1:])
	code.items = code.items[:len(code.items)-1]
}

@(private = "file")
walk :: proc(s: ^Simplifier) {
	b: Block_Id
	for {
		if go_over(s, b) && s.under[b] != NOWHERE {
			b = s.under[b]
			continue
		}
		for {
			forget(s, s.scopes[b])
			memory_close(&s.memory, b)
			if b == 0 do return
			if s.beside[b] != NOWHERE do break
			b = s.shape.above[b]
		}
		b = s.beside[b]
	}
}

@(private = "file")
scope_now :: proc(s: ^Simplifier) -> Scope {
	return {len(s.made), len(s.stood), len(s.narrowed), len(s.facts)}
}

@(private = "file")
forget :: proc(s: ^Simplifier, to: Scope) {
	for len(s.made) > to.made {
		was := pop(&s.made)
		s.table[was.place] = was.before
	}
	for len(s.stood) > to.stood do s.stands[pop(&s.stood)] = NONE
	for len(s.narrowed) > to.narrowed {
		was := pop(&s.narrowed)
		s.spans[was.id] = was.span
	}
	shorten(&s.facts, to.facts)
}

// What's known where it's at.

// What a value is now: what took its place, or the constant it's known to be here.
@(private = "file")
now :: proc(s: ^Simplifier, id: Id) -> Id {
	is := resolve(s.f, id)
	return int(is) < len(s.stands) && s.stands[is] != NONE ? s.stands[is] : is
}

// Whether what's found out about a value where it's at can be kept: not of a number, nor of a name, which is what it is everywhere.
@(private = "file")
learns :: proc(s: ^Simplifier, id: Id) -> bool {
	return int(id) < len(s.spans) && (!has(get(s.f, id).op, {.Floating}) || get(s.f, id).op == .Param)
}

@(private = "file")
stand :: proc(s: ^Simplifier, id, number: Id) {
	if !learns(s, id) || s.stands[id] != NONE do return
	s.stands[id] = number
	append(&s.stood, id)
}

@(private = "file")
span_now :: proc(s: ^Simplifier, id: Id) -> Span {
	if number, is := constant_of(s.f, id); is do return {number, number}
	return int(id) < len(s.spans) ? s.spans[id] : ANY_WORD
}

@(private = "file")
known_span :: proc(known: ^Known, id: Id) -> (is: Span, more: bool) {
	return span_now((^Simplifier)(known), id), true
}

@(private = "file")
known_ways :: proc(known: ^Known, a, b: Id) -> Ways {
	facts, can := (^Simplifier)(known).facts[:], ANY_WAY
	for fact in facts[max(0, len(facts) - MOST_FACTS):] {
		if fact.a == a && fact.b == b do can &= fact.ways
		else if fact.a == b && fact.b == a do can &= turned(fact.ways)
	}
	return can
}

// A condition is so from here on, or it isn't. What it says of what it's made of is known with that.
@(private = "file")
learn :: proc(s: ^Simplifier, condition: Id, so: bool) {
	f, condition, so := s.f, condition, so
	for {
		is := get(f, condition)^
		if is.op == .Const || is.op == .Unwound do return // which is another one each time it's asked
		stand(s, condition, constant(f, i64(so), .Bool))
		can := ways_of(is.op) // none for floats, which can be equal and not be the same word
		if can == {} do return
		if get(f, is.a).kind != .Bool {
			compare(s, is.a, is.b, so ? can : ~can)
			return
		}
		of, known := constant_of(f, is.b)
		if !known do return
		condition, so = is.a, (is.op == .Eq) == so ? of != 0 : of == 0
	}
}

// Two words compare in one of these ways from here on.
@(private = "file")
compare :: proc(s: ^Simplifier, a, b: Id, can: Ways) {
	x, y := narrow(span_now(s, a), span_now(s, b), can)
	narrowed(s, a, x)
	narrowed(s, b, y)
	// Of a word and a number its span says it all, but for one that it isn't.
	if (get(s.f, a).op != .Const && get(s.f, b).op != .Const) || can == ~{.Same} do append(&s.facts, Fact{a, b, can})
}

@(private = "file")
narrowed :: proc(s: ^Simplifier, id: Id, is: Span) {
	if !learns(s, id) || is == s.spans[id] do return
	append(&s.narrowed, Was{id, s.spans[id]})
	s.spans[id] = is
	if is.low == is.high do stand(s, id, constant(s.f, is.low))
}

// Blocks.

// Whether an edge can be gone along, as far as it's known.
@(private = "file")
can_go :: #force_inline proc(s: ^Simplifier, way: Pred) -> bool {
	return s.goes[way.from] >> way.edge & 1 != 0
}

// Whether it comes back around a loop.
@(private = "file")
back :: #force_inline proc(s: ^Simplifier, way: Pred, b: Block_Id) -> bool {
	return s.shape.place[way.from] >= s.shape.place[b]
}

@(private = "file")
given_by :: #force_inline proc(s: ^Simplifier, way: Pred) -> []Id {
	return get_block(s.f, way.from).out[way.edge].args
}

// Goes over a block. False if it can't be reached.
@(private = "file")
go_over :: proc(s: ^Simplifier, b: Block_Id) -> bool {
	f, ways := s.f, 0
	way: Pred
	for pred in preds_of(&s.shape, b) do if !back(s, pred, b) && can_go(s, pred) {
		way = pred
		ways += 1
	}
	s.scopes[b] = scope_now(s)
	memory_open(&s.memory, b)
	if b != 0 && ways == 0 do return false
	s.fits = {}
	go_over_params(s, b)
	// What goes along an edge of a Branch knows what that's on, if the other one can be gone along too: it says nothing where one was left out as both do the
	// same. And what comes back around a loop went that way too.
	knows := ways == 1 && s.goes[way.from] == 3
	if knows && get(f, end_of(f, way.from).a).op == .Unwound do memory_unwinding_is(&s.memory, way.edge == 0)
	memory_enter(&s.memory, b)
	if knows {
		condition := end_of(f, way.from).a
		learn(s, condition, way.edge == 0)
		if way.edge != 0 && is_checked(get(f, condition).op) do s.fits = get(f, condition)^
	}
	for id in get_block(f, b).code.items do one(s, id)
	go_over_end(s, b)
	return true
}

// What each way there gives the parameters. What a loop's jump back gives isn't gone over yet.
@(private = "file")
go_over_params :: proc(s: ^Simplifier, b: Block_Id) {
	f, params := s.f, get_block(s.f, b).params.items
	if get_block(f, b).head && last_turn(s, b) do return
	for id, k in params {
		memory_come_to(&s.memory, id)
		one := NONE
		more, counted := false, false
		for way in preds_of(&s.shape, b) {
			if !back(s, way, b) && !can_go(s, way) do continue
			given := resolve(f, given_by(s, way)[k])
			if given == id || given == one do continue
			more ||= one != NONE
			one = given
			counted ||= !is_uncounted(s, given)
		}
		s.uncounted[id] = !counted
		if one != NONE && !more {
			replace(f, id, one)
			continue
		}
		if get_block(f, b).head do s.spans[id] = around(s, b, k, s.spans[id])
		if is := s.spans[id]; is.low == is.high {
			kind := get(f, id).kind
			replace(f, id, constant(f, is.low, kind == .Address && is.low != 0 ? .Word : kind))
		} else if same := like(s, b, params, k); same != NONE {
			replace(f, id, same)
		}
	}
}

// After folding, all a loop does can be to add constants, with a possible
// panic on each addition. For i < limit with i advancing by one, work out
// the last value of each sum. If it fits then, it fits on every turn in
// between. Only then can folding start at the last test and take the exit.
@(private = "file")
last_turn :: proc(s: ^Simplifier, b: Block_Id) -> bool {
	MOST :: 8
	f, head := s.f, get_block(s.f, b)
	params, ways := head.params.items, preds_of(&s.shape, b)
	if len(params) == 0 || len(params) > MOST || len(ways) != 2 || len(head.code.items) != 2 do return false
	end := end_of(f, b)
	if end.op != .Branch || end.a != head.code.items[0] do return false
	test := get(f, end.a)
	if test.op != .Lt do return false
	limit := constant_of(f, test.b) or_return
	// Predecessors are in function order: the entry and the backedge.
	first, next := given_by(s, ways[0]), given_by(s, ways[1])
	counter := 0
	for counter < len(params) && params[counter] != test.a do counter += 1
	if counter == len(params) do return false
	initial := constant_of(f, first[counter]) or_return
	turns, overflow := intrinsics.overflow_sub(limit, initial)
	if overflow || turns <= 0 do return false
	final: [MOST]i64
	for param, k in params {
		sum := get(f, next[k])
		if get(f, param).kind != .Word || sum.op != .Add || sum.a != param do return false
		start := constant_of(f, first[k]) or_return
		by := constant_of(f, sum.b) or_return
		if k == counter && by != 1 do return false
		change, past := intrinsics.overflow_mul(turns, by)
		if past do return false
		final[k], past = intrinsics.overflow_add(start, change)
		if past do return false
	}
	// Follow only the path where those sums fit. No other test, call or
	// memory access may be skipped, even if its result isn't needed.
	at := head.out[0].to
	for left := MOST + 1; ; left -= 1 {
		if left == 0 || at == b || len(preds_of(&s.shape, at)) != 1 do return false
		block := get_block(f, at)
		for id in block.code.items[:len(block.code.items)-1] {
			op := get(f, id).op
			if op != .Add && op != .Add_Over do return false
		}
		stop := end_of(f, at)
		if stop.op == .Jump && at == ways[1].from do break
		if stop.op != .Branch do return false
		check := get(f, stop.a)
		if check.op != .Add_Over || check.width != 8 || .Signed not_in check.flags do return false
		matched := false
		for id in next {
			sum := get(f, id)
			matched ||= sum.a == check.a && sum.b == check.b
		}
		if !matched do return false
		at = block.out[1].to
	}
	for param, k in params do replace(f, param, constant(f, final[k]))
	return true
}

// Which ways a loop's parameter goes.
@(private = "file")
Drift :: struct {
	more, less: bool,
}

// A positive step that can't wrap only raises the upper bound, likewise
// for a negative one. For anything else coming back, take only what the
// operation guarantees, as an extension from four bytes does. Nothing
// learned on this turn holds on the next.
@(private = "file")
around :: proc(s: ^Simplifier, head: Block_Id, k: int, first: Span) -> Span {
	id, is := get_block(s.f, head).params.items[k], first
	drift: Drift
	for way in preds_of(&s.shape, head) {
		if !back(s, way, head) do continue
		given := given_by(s, way)[k]
		if !goes_on(s, given, id, head, &drift, 4) do is = span_join(is, span_of(s.f, given))
	}
	if drift.more do is.high = max(i64)
	if drift.less do is.low = min(i64)
	return is
}

// Whether a value that's made in a loop is what the loop's parameter was, with numbers added that each fit.
@(private = "file")
goes_on :: proc(s: ^Simplifier, given, param: Id, head: Block_Id, drift: ^Drift, steps: int) -> bool {
	f, id := s.f, resolve(s.f, given)
	if id == param do return true
	is := get(f, id)
	if steps == 0 || is.kind == .Bool || is.block == NOWHERE || !is_over(&s.shape, head, is.block) do return false
	if is.op == .Phi {
		if get_block(f, is.block).head do return false // what goes around another loop could come to anything in there
		k := 0
		for get_block(f, is.block).params.items[k] != id do k += 1
		for way in preds_of(&s.shape, is.block) do if !goes_on(s, given_by(s, way)[k], param, head, drift, steps - 1) do return false
		return true
	}
	if is.op != .Add && is.op != .Sub do return false
	by := constant_of(f, resolve(f, is.b)) or_return
	if by == min(i64) do return false
	if is.op == .Sub do by = -by
	if by > 0 do drift.more = true
	else do drift.less = true
	return sum_fits(s, is, by, head) && goes_on(s, is.a, param, head, drift, steps - 1)
}

// Whether a word and a number, added in a loop, are known to fit in a word: it's only done where the check of just that didn't overflow, or where the word was
// compared to something that says it's small enough.
@(private = "file")
sum_fits :: proc(s: ^Simplifier, is: ^Inst, by: i64, head: Block_Id) -> bool {
	f, a, b := s.f, resolve(s.f, is.a), resolve(s.f, is.b)
	at := is.block
	for steps := 0; steps < 8 && at != head; steps, at = steps + 1, s.shape.above[at] {
		ways := preds_of(&s.shape, at)
		if len(ways) != 1 do continue
		way := ways[0]
		if end_of(f, way.from).op != .Branch do continue
		condition := get(f, resolve(f, end_of(f, way.from).a))
		x, y := resolve(f, condition.a), resolve(f, condition.b)
		if steps == 0 && way.edge != 0 && condition.op == (is.op == .Add ? .Add_Over : .Sub_Over) && x == a && y == b do return true
		can := ways_of(condition.op)
		if can == {} || (x != a && y != a) do continue
		if way.edge != 0 do can = ~can
		// Of what's made in the loop nothing is known yet.
		p, q := ANY_WORD, ANY_WORD
		other := x == a ? y : x
		own := get(f, other).block
		if get(f, other).op == .Const || own == NOWHERE || !is_over(&s.shape, head, own) do q = span_now(s, other)
		if x != a do can = turned(can)
		p, q = narrow(p, q, can)
		if _, past := intrinsics.overflow_add(by > 0 ? p.high : p.low, by); !past do return true
	}
	return false
}

// Whether retaining and releasing it does nothing: sl_retain and sl_release in runtime/sloppy.h look for null first, and then at the object's flags. A
// literal's say that it's never counted, and so do those of the objects that the compiler writes as data. What a loop's jump back gives counts unless it's one
// of these itself, as it hasn't been come to yet.
@(private = "file")
is_uncounted :: proc(s: ^Simplifier, id: Id) -> bool {
	inst := get(s.f, id)
	#partial switch inst.op {
	case .Symbol: return is_immortal(s.f, id)
	case .Literal: return true
	case .Const: if inst.imm == 0 do return true
	}
	return int(id) < len(s.uncounted) && s.uncounted[id]
}

// Whether an object is among the data that never changes, and its flags say so.
@(private = "file")
is_immortal :: proc(f: ^Function, object: Id) -> bool {
	flags := Inst{op = .Load, kind = .Word, width = 2, a = object, imm = OBJECT_FLAGS, block = NOWHERE}
	known := fold(f, &flags)
	if known == NONE do return false
	is := constant_of(f, known) or_return
	return is & OBJECT_IMMORTAL != 0
}

// Whether it counts an object, once more or once less.
@(private = "file")
Counting :: enum u8 {
	No,
	More,
	Less,
}

@(private = "file")
counts :: proc(f: ^Function, inst: ^Inst) -> Counting {
	if inst.op != .Call do return .No
	sig := get_call(f, inst).sig
	if sig.count != 1 || sig.name == nil do return .No
	return same_name(sig.name, "lab_retain") ? .More : same_name(sig.name, "lab_release") ? .Less : .No
}

// What the runtime divides for the compiler (src/backend_lab_little.odin) is a Div or a Rem here, which takes less than the call and lets more be known. Both
// functions divide in C, where that's undefined by 0, and by -1 of the least number. So whoever calls them has seen to it that it's neither, and that's all a
// Div or a Rem asks for. The call goes away where it was, so it's still only come to where that's so.
@(private = "file")
divides :: proc(f: ^Function, inst: ^Inst) {
	call := get_call(f, inst)
	sig := call.sig
	if sig.count != 2 || sig.name == nil || sig.result != .I64 || sig.params[0] != .I64 || sig.params[1] != .I64 do return
	if same_name(sig.name, "sl_out_div") do inst.op = .Div
	else if same_name(sig.name, "sl_out_rem") do inst.op = .Rem
	else do return
	inst.width, inst.a, inst.b, inst.c = 8, call.args[0], call.args[1], NONE
}

// What the runtime says of two strings that are both literals, or one and the same.
@(private = "file")
compared :: proc(f: ^Function, inst: ^Inst) -> Id {
	call := get_call(f, inst)
	name := call.sig.name
	if call.sig.count != 2 || name == nil do return NONE
	asked: proc(a, b: string) -> bool
	switch {
	case same_name(name, "sl_string_eq"): asked = proc(a, b: string) -> bool {return a == b}
	case same_name(name, "sl_string_starts_with"): asked = proc(a, b: string) -> bool {return strings.has_prefix(a, b)}
	case same_name(name, "sl_string_ends_with"): asked = proc(a, b: string) -> bool {return strings.has_suffix(a, b)}
	case: return NONE
	}
	if call.args[0] == call.args[1] do return constant(f, 1, inst.kind)
	a, a_known := literal_text(f, call.args[0])
	b, b_known := literal_text(f, call.args[1])
	return a_known && b_known ? constant(f, i64(asked(a, b)), inst.kind) : NONE
}

// A parameter before this one that's given the same on every way.
@(private = "file")
like :: proc(s: ^Simplifier, b: Block_Id, params: []Id, k: int) -> Id {
	f := s.f
	before: for id, j in params[max(0, k - 8):k] {
		if get(f, id).op != .Phi || (get(f, id).kind == .Bool) != (get(f, params[k]).kind == .Bool) do continue
		for way in preds_of(&s.shape, b) {
			args := given_by(s, way)
			if resolve(f, args[max(0, k - 8) + j]) != resolve(f, args[k]) do continue before
		}
		return id
	}
	return NONE
}

@(private = "file")
go_over_end :: proc(s: ^Simplifier, b: Block_Id) {
	f, block, count := s.f, get_block(s.f, b), out_count(s.f, b)
	for edge in block.out[:count] do for &id in edge.args do id = resolve(f, id)
	condition := end_of(f, b).a
	goes := u8(1) << uint(count) - 1
	if so, known := constant_of(f, condition); count == 2 && known do goes = so != 0 ? 1 : 2
	else if goes == 3 && same_edge(block.out[0], block.out[1]) do goes = 1
	s.goes[b] = goes
	for e in 0 ..< count do if goes >> uint(e) & 1 != 0 {
		// Only the arguments and a block we can go by need facts here.
		// A block with just this way in learns them itself in `go_over`.
		if len(block.out[e].args) == 0 && !is_light(s, block.out[e].to) do continue
		before := scope_now(s)
		if goes == 3 do learn(s, condition, e == 0) // the way it goes says something of what it gives, that isn't known any more where ways meet
		give(s, b, block.out[e])
		go_on(s, b, u32(e))
		forget(s, before)
	}
}

@(private = "file")
same_edge :: proc(a, b: Edge) -> bool {
	return a.to == b.to && slice.equal(a.args, b.args)
}

// What the parameters of the block that a way goes to are given. A word stays the value it is, though it's known to be a number here: it's in a register
// already, and what the parameter can be says that it's that number.
@(private = "file")
give :: proc(s: ^Simplifier, b: Block_Id, way: Edge) {
	if s.shape.place[way.to] <= s.shape.place[b] do return // to a loop's head, which has been
	params := get_block(s.f, way.to).params.items
	for &id, k in way.args {
		is := now(s, id)
		if get(s.f, is).kind == .Bool do id = is
		s.spans[params[k]] = span_join(s.spans[params[k]], span_now(s, is))
	}
}

// Whether a way can go by a block: all it has is a few instructions that only make values, or that count something, which can be nothing on some ways. One that
// has some, and no other way to it, would be left with nothing that goes there, and might as well be gone over.
@(private = "file")
is_light :: proc(s: ^Simplifier, b: Block_Id) -> bool {
	light :: proc(s: ^Simplifier, b: Block_Id) -> bool {
		f, block := s.f, get_block(s.f, b)
		end, code := end_of(f, b).op, block.code.items
		if block.head || (end != .Jump && end != .Branch) || len(code) > (len(preds_of(&s.shape, b)) > 1 ? MOST_LIGHT + 1 : 1) do return false
		for id in code[:len(code) - 1] {
			inst := get(f, id)
			if (!has(inst.op, {.Pure}) || has(inst.op, {.Guarded})) && counts(f, inst) == .No do return false
		}
		return true
	}
	is := &s.going[b].light
	if is^ == .Unasked do is^ = light(s, b) ? .Light : .Heavy
	return is^ == .Light
}

// Works out what's in the blocks that a way goes to, by what's known on it. While that says where it goes on to, it can go there by itself. They haven't been
// gone over yet: each comes after the last, as none is a loop's head.
@(private = "file")
go_on :: proc(s: ^Simplifier, b: Block_Id, e: u32) {
	f, this := s.f, u32(b) * 2 + e
	way, used := get_block(f, b).out[e], len(s.passed)
	for is_light(s, way.to) {
		by := way.to
		if !work_out(s, by, this, way.args) do break
		out := 0
		if end_of(f, by).op == .Branch {
			so, known := constant_of(f, there(s, end_of(f, by).a, this))
			if !known do break
			if so == 0 do out = 1
		}
		to := get_block(f, by).out[out]
		given := to.args
		to.args = arena_some(f.arena, Id, len(given))
		all := true
		for id, k in given {
			to.args[k] = there(s, id, this)
			all &&= to.args[k] != NONE
		}
		if !all do break
		// Where the other way out of a Branch can't be gone, this is its only one by the time they're taken.
		append(&s.steps, Step{b, s.goes[b] == 2 ? 0 : e, by, u32(out), to, u32(used), u32(len(s.passed) - used)})
		way, used = to, len(s.passed)
	}
	shorten(&s.passed, used)
}

// What the values of a block are on a way to it, which are put in `passed`. False if it counts something there.
@(private = "file")
work_out :: proc(s: ^Simplifier, by: Block_Id, way: u32, args: []Id) -> bool {
	f, block := s.f, get_block(s.f, by)
	s.going[by].way, s.going[by].first = way, u32(len(s.passed))
	for id, k in args do append(&s.passed, Passed{block.params.items[k], now(s, id)})
	for id in block.code.items[:len(block.code.items) - 1] {
		inst, all := get(f, id)^, true
		if counts(f, &inst) != .No {
			counted := there(s, get_call(f, &inst).args[0], way)
			if counted == NONE || !is_uncounted(s, counted) do return false
			continue
		}
		for ids in takes(f, &inst) do for &taken in ids do if taken != NONE {
			taken = there(s, taken, way)
			all &&= taken != NONE
		}
		is := all ? fold(f, &inst, s) : NONE
		if all && is == NONE do is = find(s, &inst, place_of(s, &inst))
		append(&s.passed, Passed{id, is != NONE ? now(s, is) : NONE})
	}
	return true
}

// What a value is on a way, or NONE if it would have to be made. It's from a block that the way went by, or from before.
@(private = "file")
there :: proc(s: ^Simplifier, id: Id, way: u32) -> Id {
	is := resolve(s.f, id)
	own := get(s.f, is).block
	if own == NOWHERE || s.going[own].way != way do return now(s, is)
	i := s.going[own].first
	for s.passed[i].was != is do i += 1
	return s.passed[i].is
}

// Instructions.

@(private = "file")
one :: proc(s: ^Simplifier, id: Id) {
	f, inst := s.f, get(s.f, id)^ // and not where it is, as a constant that's made can move them all
	if inst.op == .Nothing || inst.op == .Copy do return
	memory_come_to(&s.memory, id)
	if inst.op == .Second do return
	if inst.op == .Unwound {
		if so, known := memory_unwinding(&s.memory); known do replace(f, id, constant(f, i64(so), .Bool))
		return
	}
	for ids in takes(f, &inst) do for &taken in ids do if taken != NONE do taken = now(s, taken)
	if counting := counts(f, &inst); counting != .No {
		object := get_call(f, &inst).args[0]
		if is_uncounted(s, object) || (counting == .Less && memory_release(&s.memory, object)) {
			get(f, id).op = .Nothing
			return
		}
		if counting == .More {
			memory_retain(&s.memory, id, &inst)
			return
		}
	}
	is, sum := come_out(s, &inst)
	if is != NONE {
		replace(f, id, is)
		return
	}
	get(f, id)^ = inst
	pure := has(inst.op, {.Pure})
	if pure {
		if before := made_before(s, id); before != NONE {
			replace(f, id, before)
			return
		}
		if (inst.op == .Eq || inst.op == .Ne) && get(f, inst.a).op == .Rem do append(&s.rests, id)
		memory_pure(&s.memory, &inst)
	} else if inst.op == .Load && .Atomic not_in inst.flags {
		memory_loaded(&s.memory, id, &inst)
	} else if inst.op == .Store {
		if memory_store(&s.memory, id, &inst) do get(f, id).op = .Nothing
	} else if has(inst.op, {.Reads, .Writes}) {
		memory_other(&s.memory, id, &inst)
	}
	if inst.kind == .None || inst.kind == .Bool do return
	can := sum ? fits_span(s.fits.op, span_now(s, inst.a), span_now(s, inst.b), s.fits.width, .Signed in s.fits.flags) : span_made(f, &inst, s)
	s.spans[id] = can
	if can.low == can.high && pure do replace(f, id, constant(f, can.low))
}

// What an instruction comes out as, or NONE, and then it's what to make. `sum` says whether that's what the checked operation before the block has made.
@(private = "file")
come_out :: proc(s: ^Simplifier, inst: ^Inst) -> (is: Id, sum: bool) {
	f := s.f
	if inst.op == .Call {
		divides(f, inst)
		if inst.op == .Call do is = compared(f, inst)
		if is != NONE do return
	}
	// A sum that's what the checked operation has made stays that, as `write` finds it by what both take.
	sum = has(inst.op, {.Pure}) && s.fits.op != .Nothing && is_sum(s, inst)
	if !sum && (has(inst.op, {.Pure}) || inst.op == .Load || inst.op == .Store) {
		is = fold(f, inst, s)
		if is != NONE do return
	}
	if inst.op == .Load && .Atomic not_in inst.flags {
		is = memory_load(&s.memory, inst)
		if is != NONE do return now(s, is), sum
		if inst.op != .Load { // it's made of what's there
			inst.a = now(s, inst.a)
			is = fold(f, inst, s)
		}
	}
	return
}

@(private = "file")
is_checked :: proc(op: Op) -> bool {
	return op == .Add_Over || op == .Sub_Over || op == .Mul_Over
}

// Whether it's what the checked operation before the block makes where it fits. It then takes the two as that does.
@(private = "file")
is_sum :: proc(s: ^Simplifier, inst: ^Inst) -> bool {
	op: Op = s.fits.op == .Add_Over ? .Add : s.fits.op == .Sub_Over ? .Sub : .Mul
	is := inst^
	if is.kind != .Word do return false
	if op == .Add && is.op == .Sub {
		if number, known := constant_of(s.f, is.b); known do is.op, is.b = .Add, constant(s.f, -number)
	}
	if is.op != op do return false
	if op != .Sub && is.a == s.fits.b && is.b == s.fits.a do is.a, is.b = is.b, is.a
	if is.a != s.fits.a || is.b != s.fits.b do return false
	inst^ = is
	return true
}

// The same that was made above, or before it in its block. If there's none, this is the one from here on.
@(private = "file")
made_before :: proc(s: ^Simplifier, id: Id) -> Id {
	place := place_of(s, get(s.f, id))
	if before := find(s, get(s.f, id), place); before != NONE do return before
	append(&s.made, Made{id, place, s.table[place]})
	s.table[place] = u32(len(s.made) - 1)
	return NONE
}

@(private = "file")
find :: proc(s: ^Simplifier, inst: ^Inst, place: u32) -> Id {
	for i := s.table[place]; i != NO_PLACE; i = s.made[i].before do if alike(inst, get(s.f, s.made[i].id)) do return s.made[i].id
	return NONE
}

// Two that do the same with the same. An address that's a sum is of what its a is of, and a word that's the same sum can be of anything. So neither is given for
// the other.
@(private = "file")
alike :: proc(a, b: ^Inst) -> bool {
	if a.op != b.op || a.width != b.width || a.flags != b.flags || a.imm != b.imm || a.c != b.c || is_address_sum(a) != is_address_sum(b) do return false
	return (a.a == b.a && a.b == b.b) || (has(a.op, {.Commutes}) && !is_address_sum(a) && a.a == b.b && a.b == b.a)
}

// Where an instruction is in `table`.
@(private = "file")
place_of :: proc(s: ^Simplifier, inst: ^Inst) -> u32 {
	a, b := u64(min(inst.a, inst.b)), u64(max(inst.a, inst.b)) // which `alike` tells apart where they can't be swapped
	hash := (u64(inst.op) << 16 | u64(inst.width) << 8 | u64(transmute(u8)inst.flags)) * 0x9E3779B97F4A7C15 ~ u64(inst.imm)
	hash = (hash ~ (a << 32 | b)) * 0xff51afd7ed558ccd
	hash = (hash ~ hash >> 32 ~ u64(inst.c)) * 0xc4ceb9fe1a85ec53
	return u32(hash >> 32) & u32(len(s.table) - 1)
}

// Puts what was found out about the ways in the blocks. Whether one of them changed, as more can be known where it goes then.
@(private = "file")
finish :: proc(s: ^Simplifier) -> (changed: bool, problem: Problem) {
	f := s.f
	for b in f.order.items {
		goes := s.goes[b]
		if goes == 0 || goes == 3 || end_of(f, b).op != .Branch do continue // what can't be reached is for `tidy` to take out
		block := get_block(f, b)
		if goes == 2 do block.out[0] = block.out[1]
		only_jumps(f, b)
		changed = true
	}
	if len(s.steps) > 0 && (go_by(f, s.steps[:], s.passed[:], s.goes) or_return) do changed = true
	for id in s.rests do if by_bits(f, id) do changed = true
	for b in f.order.items {
		if s.goes[b] != 3 do continue
		if says_which(f, b) {
			changed = true
			continue
		}
		end, block := end_of(f, b), get_block(f, b)
		condition := get(f, end.a)
		so, known := constant_of(f, condition.b)
		if condition.op != .Eq || !known || so != 0 || get(f, condition.a).kind != .Bool do continue
		end.a = condition.a // the opposite of it, the other way around
		block.out[0], block.out[1] = block.out[1], block.out[0]
	}
	return changed, nil
}

// What's left by 2^n has the sign of what was divided, unless it's 0, and that's where the low n bits are 0. So those bits say whether it's 0, and with the
// sign's whether it's any other number. That takes two operations, where the rest by itself takes six or seven. Of 4 bytes, what's divided is extended from
// them, as ir.odin says, so all from the 32nd bit up are the sign's.
@(private = "file")
by_bits :: proc(f: ^Function, id: Id) -> bool {
	inst := get(f, id)^
	if (inst.op != .Eq && inst.op != .Ne) || get(f, inst.a).op != .Rem do return false
	rest := get(f, inst.a)^
	by, is := constant_of(f, resolve(f, rest.b)) or_return, constant_of(f, inst.b) or_return
	if by < 2 || by & (by - 1) != 0 || is >= by || is <= -by do return false
	code := &get_block(f, inst.block).code
	at := slice.linear_search(code.items, id) or_return
	sign := is == 0 ? 0 : rest.width == 4 ? i64(min(i32)) : min(i64)
	low := constant(f, sign | (by - 1))
	inst.a = make_inst(f, {op = .And, kind = .Word, a = rest.a, b = low, block = inst.block})
	if is < 0 do inst.b = constant(f, sign | (is & (by - 1)))
	get(f, id)^ = inst
	push(f.arena, code, NONE)
	copy(code.items[at + 1:], code.items[at:])
	code.items[at] = inst.a
	return true
}

@(private = "file")
only_jumps :: proc(f: ^Function, b: Block_Id) {
	end := end_of(f, b)
	end.op, end.a = .Jump, NONE
	get_block(f, b).out[1] = NO_EDGE
}

// Where both ways out of a block go to one place, and all they give there that isn't the same is 1 one way and 0 the other, that's the condition or its
// opposite. Nothing has to be branched on for it.
@(private = "file")
says_which :: proc(f: ^Function, b: Block_Id) -> bool {
	yes, no, condition := get_block(f, b).out[0], get_block(f, b).out[1], end_of(f, b).a
	if yes.to != no.to || get(f, condition).op == .Unwound do return false // which only its Branch can use
	for id, k in yes.args do if id != no.args[k] {
		x, y := constant_of(f, id) or_return, constant_of(f, no.args[k]) or_return
		if !(x == 1 && y == 0) && !(x == 0 && y == 1) do return false
	}
	args := arena_some(f.arena, Id, len(yes.args))
	for id, k in yes.args {
		args[k] = id
		if id == no.args[k] do continue
		args[k] = condition
		if get(f, id).imm == 0 do args[k] = put(f, b, {op = .Eq, kind = .Bool, a = condition, b = constant(f, 0, .Bool)})
		if get(f, id).kind != .Bool do args[k] = put(f, b, {op = .Extend, kind = .Word, width = 1, a = args[k]})
	}
	get_block(f, b).out[0].args = args
	only_jumps(f, b)
	return true
}

// Makes a value at the end of a block.
@(private = "file")
put :: proc(f: ^Function, b: Block_Id, inst: Inst) -> Id {
	inst := inst
	inst.block = b
	if is := fold(f, &inst); is != NONE do return is
	id, code := make_inst(f, inst), &get_block(f, b).code
	end := last(code^)^
	last(code^)^ = id
	push(f.arena, code, end)
	return id
}
