package opt

import "core:fmt"

// Has ways go by a block that they're known to leave by one of its edges. `simplify` finds which those are.
//
// A way from P to B that goes on to T goes from P to T. Nothing in B has to run for that: it only makes values, and what each of them is on this way is
// known, or counts what's never counted. What's above B is above P too, or there'd be a way to P and on to B without it, so what T is given of that is
// there at the end of P. B isn't a loop's head. So P is before T in the order, or T is the head of a loop that P is in, as every way into a loop goes
// through its head. Every other block is above all it was above: a way there that goes by B now went through all the same blocks before, and B.
//
// So only what B makes itself isn't there any more further down, where another way leads now. There, each block where ways meet gets a parameter for it.
// What it's given is the value on the ways that still go through B, and what it is on this way for those that go by it.

// A value of a block that a way can go by, and what it is on that way: a value that's there at the end of the block it comes from, or NONE if it would
// have to be made.
Passed :: struct {
	was, is: Id,
}

// A way through a block that's known to leave it by one of its edges.
Step :: struct {
	from:         Block_Id, // the way
	edge:         u32,
	by:           Block_Id, // the block it can go by, which isn't a loop's head and only makes values on this way
	out:          u32, // the edge it leaves that by
	to:           Edge, // where it goes on to, and what it gives there, all of which is there at the end of `from`
	first, count: u32, // of `values`, all that the block makes and its parameters
}

@(private = "file")
Goer :: struct {
	using meeting: Meeting,
	steps:         []Step,
	values:        []Passed,
	goes:          []u8,
	away:          []bool, // of a value: whether it's used in another block than its own
	passed:        []bool, // of a block: whether a way goes by it now
	done:          [dynamic]Step, // the steps that are taken, and those of one way come after each other
	of_way:        []u32, // of a way, block * 2 + edge: the first of its steps in `done`, or NO_PLACE
}

// Has them go by those blocks, where all is there that's used further down. The steps of one way come after each other, each from where the last one got.
// `goes` has the edges of each block that can be gone along, by whichever way it's come to, a bit for each. Says whether any did. What uses a value has
// been replaced by now, or it's found through `resolve`.
go_by :: proc(f: ^Function, steps: []Step, values: []Passed, goes: []u8) -> (any: bool, problem: Problem) {
	g := Goer{meeting = {f = f, at_end = passed_at_end, nothing = never_made, kind = kind_of_value}, steps = steps, values = values, goes = goes}
	find_ways(&g)
	note_uses(&g)
	g.done = make([dynamic]Step)
	g.passed = scratch(bool, len(f.blocks.items), false)
	g.of_way = scratch(u32, len(f.blocks.items) * 2, NO_PLACE)
	split := false
	for i := 0; i < len(steps); {
		way, start := steps[i], len(g.done)
		can := true
		for ; i < len(steps) && steps[i].from == way.from && steps[i].edge == way.edge; i += 1 {
			step := steps[i]
			// What's known of a block holds on every way to it. So if nothing can leave it by that edge, this way can't be gone at all, whatever is known
			// on it. It stays as it is then: what the edge leads to has been changed as if nothing came from there.
			can &&= goes[step.by] >> step.out & 1 != 0
			// What would have to be made on this way, and is used further down, isn't there.
			used := false
			for value in values[step.first:][:step.count] do if g.away[value.was] {
				used = true
				can &&= value.is != NONE
			}
			if !can do continue
			append(&g.done, step)
			g.passed[step.by] = true
			split ||= used
		}
		if len(g.done) == start do continue
		g.of_way[u32(way.from) * 2 + way.edge] = u32(start)
		get_block(f, way.from).out[way.edge] = g.done[len(g.done) - 1].to
	}
	if len(g.done) == 0 do return false, nil
	if split do mend(&g) or_return
	return true, nil
}

@(private = "file")
note_uses :: proc(g: ^Goer) {
	use :: proc(g: ^Goer, id: Id, b: Block_Id) {
		is := resolve(g.f, id)
		own := get(g.f, is).block
		if own != NOWHERE && own != b do g.away[is] = true
	}
	f := g.f
	g.away = scratch(bool, len(f.insts.items), false)
	for b in f.order.items {
		if !g.live[b] do continue
		block := get_block(f, b)
		for id in block.code.items {
			for ids in takes(f, get(f, id)) do for taken in ids do if taken != NONE do use(g, taken, b)
		}
		for edge in block.out[:out_count(f, b)] do for id in edge.args do use(g, id, b)
	}
	// What one is on a way is used where that comes from. What else the way brings along was used in the block it goes by.
	for step in g.steps do for value in g.values[step.first:][:step.count] do if value.is != NONE do use(g, value.is, step.from)
}

// Whether a value has to be looked for from each place that it's used in, as there are ways now that go by the block that makes it.
@(private = "file")
is_split :: proc(g: ^Goer, id: Id) -> bool {
	return int(id) < len(g.away) && g.away[id] && g.passed[get(g.f, id).block]
}

@(private = "file")
mend :: proc(g: ^Goer) -> Problem {
	look :: proc(g: ^Goer, id: ^Id, b: Block_Id) -> Problem {
		is := resolve(g.f, id^)
		if is_split(g, is) && get(g.f, is).block != b do id^ = at_start(g, u32(is), b) or_return
		return nil
	}
	f := g.f
	find_ways(g)
	for b in f.order.items {
		if !g.live[b] do continue
		for id in get_block(f, b).code.items {
			inst := get(f, id)^ // a parameter that's made can move them all
			for ids in takes(f, &inst) do for &taken in ids do if taken != NONE do look(g, &taken, b) or_return
			get(f, id)^ = inst
		}
		for edge in get_block(f, b).out[:out_count(f, b)] do for &id in edge.args do look(g, &id, b) or_return
	}
	return settle(g)
}

// The value itself if the way comes from its own block, or what it is if the way goes by that.
@(private = "file")
passed_at_end :: proc(m: ^Meeting, thing: ^u32, way: Pred) -> Id {
	g, id := (^Goer)(m), Id(thing^)
	own := get(g.f, id).block
	for i := g.of_way[u32(way.from) * 2 + way.edge]; i < u32(len(g.done)) && g.done[i].from == way.from && g.done[i].edge == way.edge; i += 1 {
		if g.done[i].by != own do continue
		value := g.done[i].first
		for g.values[value].was != id do value += 1
		id = resolve(g.f, g.values[value].is)
		thing^ = u32(id)
		return !is_split(g, id) || get(g.f, id).block == way.from ? id : NONE
	}
	return way.from == own ? id : NONE
}

// Going up it's come to on every way: it was above the place that asked, so there was no way there without going through its own block, and each of them
// still does or goes by it.
@(private = "file")
never_made :: proc(m: ^Meeting, _: u32) -> (Id, Problem) {
	return NONE, fmt.aprintf("simplify: %s: a value is used where it was never made", m.f.sig.name)
}

@(private = "file")
kind_of_value :: proc(m: ^Meeting, id: u32) -> Kind {
	return get(m.f, Id(id)).kind
}
