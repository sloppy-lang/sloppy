package opt

import "core:slice"

// Finds what something is where a block starts, if it isn't one value that's made above all that use it: one that some ways go by now, or what's in a
// room. Each thing has a number. The blocks where ways meet get parameters for it, and what they're given.
//
// Each place that asks is looked up from by itself: a block that one way goes to knows what's known at the end of the one before it, and where ways meet
// the block gets a parameter. What that's given is asked for only once everything else has been, as a way that comes back around a loop starts in a block
// that may not be there yet. A parameter stands for what was asked before its ways are looked at, so one that comes back to itself around a loop is found,
// and nothing goes around twice. Those that turn out to be given one value are for `tidy` to take out.
//
// This is the simple half of what Braun and others describe in "Simple and Efficient Construction of Static Single Assignment Form".

// Whoever looks for something has this as the first thing of a struct of its own, and the three procedures come to that by it.
Meeting :: struct {
	f:       ^Function,
	// What the thing is at the end of the block that a way comes from. NONE if nothing in that block says, and then `thing` is what to look for where it
	// starts, as it can be another one there.
	at_end:  proc(m: ^Meeting, thing: ^u32, way: Pred) -> Id,
	// What it is where the function starts.
	nothing: proc(m: ^Meeting, thing: u32) -> (Id, Problem),
	kind:    proc(m: ^Meeting, thing: u32) -> Kind,

	// What `find_ways` makes.
	live:    []bool, // of a block: whether anything goes to it
	first:   []u32, // the ways to block b are ways[first[b]] up to ways[first[b + 1]]
	ways:    []Pred,
	params:  [dynamic]Meeting_Param,
	given:   [dynamic]Id,
	keys:    []u64, // a thing and a block + 1, or 0
	found:   []Id, // what it is there
	kept:    int, // how many of them there are
	asked:   [dynamic]u64,
}

@(private = "file")
Meeting_Param :: struct {
	block: Block_Id,
	id:    Id,
	thing: u32,
	given: u32, // where in `given` what each way brings starts
}

// Finds the ways there are now, and forgets what was found before. To be called first, and once the blocks and edges stay as they are.
find_ways :: proc(m: ^Meeting) {
	f, blocks := m.f, len(m.f.blocks.items)
	m.live = scratch(bool, blocks, false)
	m.live[0] = true
	left := make([dynamic]Block_Id)
	append(&left, 0)
	for len(left) > 0 {
		b := pop(&left)
		for edge in get_block(f, b).out[:out_count(f, b)] do if !m.live[edge.to] {
			m.live[edge.to] = true
			append(&left, edge.to)
		}
	}

	m.first = scratch(u32, blocks + 1, 0)
	for b in f.order.items do if m.live[b] {
		for edge in get_block(f, b).out[:out_count(f, b)] do m.first[edge.to + 1] += 1
	}
	for b in 0 ..< blocks do m.first[b + 1] += m.first[b]
	m.ways = scratch(Pred, m.first[blocks], Pred{})
	next := slice.clone(m.first[:blocks]) // where the next one goes
	for b in f.order.items do if m.live[b] {
		for edge, e in get_block(f, b).out[:out_count(f, b)] {
			m.ways[next[edge.to]] = {b, u32(e)}
			next[edge.to] += 1
		}
	}

	m.params, m.given, m.asked = make([dynamic]Meeting_Param), make([dynamic]Id), make([dynamic]u64)
	m.keys, m.found, m.kept = make([]u64, 64), make([]Id, 64), 0
}

// What the thing is where the block starts. Making a parameter for it can move the function's instructions in memory.
at_start :: proc(m: ^Meeting, thing: u32, b: Block_Id) -> (is: Id, problem: Problem) {
	thing, b := thing, b
	clear(&m.asked)
	for {
		key := u64(thing) << 32 | u64(b + 1)
		is = m.found[place_of(m, key)]
		if is != NONE do break
		append(&m.asked, key)
		ways := m.ways[m.first[b]:m.first[b + 1]]
		if len(ways) == 0 {
			is = m->nothing(thing) or_return
			break
		}
		if len(ways) > 1 {
			is = make_inst(m.f, {op = .Phi, kind = m->kind(thing), block = b})
			append(&m.params, Meeting_Param{b, is, thing, 0})
			break
		}
		is = m->at_end(&thing, ways[0])
		if is != NONE do break
		b = ways[0].from
	}
	for key in m.asked do keep(m, key, is) // so that nobody goes up there a second time
	return is, nil
}

// Gives the parameters what they are on each way, once nothing more is asked.
settle :: proc(m: ^Meeting) -> Problem {
	f := m.f
	for i := 0; i < len(m.params); i += 1 { // which can come to need more of them
		param := m.params[i]
		m.params[i].given = u32(len(m.given))
		for way in m.ways[m.first[param.block]:m.first[param.block + 1]] {
			thing := param.thing
			is := m->at_end(&thing, way)
			if is == NONE do is = at_start(m, thing, way.from) or_return
			append(&m.given, is)
		}
	}
	// A block's come together, in the order they were made in, so that each edge to it gets a longer list once.
	slice.sort_by(m.params[:], proc(a, b: Meeting_Param) -> bool {return a.block != b.block ? a.block < b.block : a.id < b.id})
	for from, to := 0, 0; from < len(m.params); from = to {
		b := m.params[from].block
		for to = from; to < len(m.params) && m.params[to].block == b; to += 1 do push(f.arena, &get_block(f, b).params, m.params[to].id)
		for way, w in m.ways[m.first[b]:m.first[b + 1]] {
			edge := &get_block(f, way.from).out[way.edge]
			args := arena_some(f.arena, Id, len(edge.args) + (to - from))
			copy(args, edge.args)
			for param, i in m.params[from:to] do args[len(edge.args) + i] = m.given[int(param.given) + w]
			edge.args = args
		}
	}
	return nil
}

// Where a key is in the table, or would be. The table is as long as a power of two, and at most half full.
@(private = "file")
place_of :: proc(m: ^Meeting, key: u64) -> u32 {
	wrap := u32(len(m.keys) - 1)
	at := u32(key * 0x9E3779B97F4A7C15 >> 32) & wrap
	for m.keys[at] != 0 && m.keys[at] != key do at = (at + 1) & wrap
	return at
}

@(private = "file")
keep :: proc(m: ^Meeting, key: u64, is: Id) {
	m.kept += 1
	if m.kept * 2 > len(m.keys) {
		keys, found := m.keys, m.found
		m.keys, m.found = make([]u64, len(keys) * 2), make([]Id, len(keys) * 2)
		for old, i in keys do if old != 0 {
			to := place_of(m, old)
			m.keys[to], m.found[to] = old, found[i]
		}
	}
	to := place_of(m, key)
	m.keys[to], m.found[to] = key, is
}
