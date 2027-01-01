package opt

import "core:fmt"
import "core:slice"

// What the function's blocks are to each other, in `context.allocator`.
//
// Every way to a block comes from an earlier one in `order`, but for a loop's jumps back to its head. So going over it once finds what's above each block, and
// going over it backwards the loops, the inner ones before what's around them.
shape :: proc(f: ^Function) -> Shape {
	s: Shape
	blocks, order := len(f.blocks.items), f.order.items
	s.place = scratch(u32, blocks, NO_PLACE)
	for b, i in order do s.place[b] = u32(i)

	find_preds(f, &s)

	// The last block that's above all it's come to from, as those have theirs already. After Cooper, Harvey and Kennedy, "A Simple, Fast Dominance
	// Algorithm". A jump back comes from below, and says nothing new.
	s.above = scratch(Block_Id, blocks, NOWHERE)
	for b, i in order {
		if i == 0 do continue
		above := NOWHERE
		for pred in preds_of(&s, b) {
			from := pred.from
			if s.place[from] >= u32(i) do continue
			if above == NOWHERE do above = from
			for above != from {
				if s.place[above] > s.place[from] do above = s.above[above]
				else do from = s.above[from]
			}
		}
		holds(above != NOWHERE)
		s.above[b] = above
	}

	// How many blocks each is above, with itself, and from that a number for each, so that those below one are a run that starts with its own.
	next := scratch(u32, blocks, 1)
	s.enter = scratch(u32, blocks, 0)
	s.leave = scratch(u32, blocks, 1)
	#reverse for b, i in order do if i > 0 do s.leave[s.above[b]] += s.leave[b]
	s.leave[0] -= 1
	for b, i in order {
		if i == 0 do continue
		above, size := s.above[b], s.leave[b]
		s.enter[b] = next[above]
		s.leave[b] = s.enter[b] + size - 1
		next[above] += size
		next[b] = s.enter[b] + 1
	}

	// A loop is what can get back to its head without going through it: found from the jumps back, against the edges. A loop that's inside it is found already,
	// and is gone around in one step.
	s.loop = scratch(Block_Id, blocks, NOWHERE)
	s.outer = scratch(Block_Id, blocks, NOWHERE)
	left := make([dynamic]Block_Id)
	#reverse for head, i in order {
		if !get_block(f, head).head do continue
		s.loop[head] = head
		for pred in preds_of(&s, head) do if s.place[pred.from] >= u32(i) do append(&left, pred.from)
		for len(left) > 0 {
			b := pop(&left)
			if s.loop[b] == NOWHERE {
				s.loop[b] = head
			} else {
				b = s.loop[b]
				for s.outer[b] != NOWHERE do b = s.outer[b]
				if b == head do continue
				s.outer[b] = head
			}
			for pred in preds_of(&s, b) do append(&left, pred.from)
		}
	}
	s.depth = scratch(u32, blocks, 0)
	for b in order {
		head := s.loop[b]
		around := head == b ? s.outer[b] : head
		if around != NOWHERE do s.depth[b] = s.depth[around]
		if head == b do s.depth[b] += 1
	}
	return s
}

// The edges into each block. Each block's are counted two places up. Added up, that's where the block before it starts, and as they're put in place it moves on
// to where that one ends.
@(private = "file")
find_preds :: proc(f: ^Function, s: ^Shape) {
	blocks := len(f.blocks.items)
	first := scratch(u32, blocks + 2, 0)
	for b in f.order.items do for edge in get_block(f, b).out[:out_count(f, b)] do first[edge.to + 2] += 1
	for b in 1 ..< blocks + 2 do first[b] += first[b - 1]
	s.preds = scratch_some(Pred, first[blocks + 1])
	for b in f.order.items do for edge, e in get_block(f, b).out[:out_count(f, b)] {
		at := &first[edge.to + 1]
		s.preds[at^] = {b, u32(e)}
		at^ += 1
	}
	s.first = first[:blocks + 1]
}

// Takes out what's Nothing or a Copy, what's unused and does nothing, the blocks nothing goes to, and the values only they used. Joins a block to the only one
// it goes to, where that has no other way in. `check` passes after it, and nothing it left has a Copy among what it takes.
tidy :: proc(f: ^Function) -> Problem {
	ways, in_order := go_over(f) or_return
	if !in_order {
		put_in_order(f) or_return
		ways, in_order = go_over(f) or_return
		if !in_order do return fmt.aprintf("%s: a loop with more than one way in", f.sig.name)
	}
	// A loop's parameter can only be told once the jumps back have been seen, and can then settle another.
	for again := true; again; {
		again = false
		for b in f.order.items do for id in get_block(f, b).params.items do get(f, id).mark = 0
		for b in f.order.items {
			if ways[b] == 0 do continue
			if !get_block(f, b).head do replace_given(f, b)
			join(f, b, ways)
			for edge in get_block(f, b).out[:out_count(f, b)] do give(f, edge)
		}
		for b in f.order.items do if ways[b] != 0 && get_block(f, b).head && replace_given(f, b) do again = true
	}
	kept := 0
	for b in f.order.items do if ways[b] != 0 {
		f.order.items[kept] = b
		kept += 1
	}
	f.order.items = f.order.items[:kept]
	for &block, b in f.blocks.items do if ways[b] == 0 {
		block = NO_BLOCK
		block.gone = true
	}

	s: Shape // with only the edges into each block
	find_preds(f, &s)
	mark_used(f, &s)
	for b in f.order.items do take_out(f, b, &s)
	return nil
}

// What a pass may never leave is an error of ours, and has to end the build: with the wrong edges the program would do something else.
@(private = "file")
broken :: proc(f: ^Function, b: Block_Id, what: string) -> Problem {
	return fmt.aprintf("tidy: %s: %s%s", f.sig.name, block_name(f, b), what)
}

@(private = "file")
goes_to :: #force_inline proc(f: ^Function, b: Block_Id, e: int) -> (to: Block_Id, problem: Problem) {
	to = get_block(f, b).out[e].to
	if int(to) >= len(f.blocks.items) || get_block(f, to).gone do return to, broken(f, b, " goes to a block that isn't there")
	if to == 0 do return to, broken(f, b, " goes to where the function starts")
	return to, nil
}

@(private = "file")
has_end :: #force_inline proc(f: ^Function, b: Block_Id) -> Problem {
	if len(get_block(f, b).code.items) == 0 || !has(end_of(f, b).op, {.Ends}) do return broken(f, b, " has no end")
	return nil
}

// Goes over the blocks in order, and finds which of them can run, how many ways there are into each, and which are a loop's head. Gives false if they aren't in
// the order that ir.odin says, as a pass that has made blocks or edges can leave that to `tidy`.
@(private = "file")
go_over :: proc(f: ^Function) -> (ways: []u32, in_order: bool, problem: Problem) {
	blocks, order := len(f.blocks.items), f.order.items
	place := scratch(u32, blocks, NO_PLACE)
	above := scratch(Block_Id, blocks, NOWHERE)
	ways = scratch(u32, blocks, 0)
	for b, i in order {
		if get_block(f, b).gone do continue
		if place[b] != NO_PLACE do return
		place[b] = u32(i)
	}
	if len(order) == 0 || order[0] != 0 do return
	ways[0] = 1 // from who calls it, so nothing else can go there
	for b, i in order {
		get_block(f, b).head = false
		if ways[b] == 0 do continue
		has_end(f, b) or_return
		for e in 0 ..< out_count(f, b) {
			to := goes_to(f, b, e) or_return
			if place[to] == NO_PLACE do return
			from := b
			if place[to] > u32(i) { // as in `shape`
				if ways[to] == 0 do above[to] = b
				for above[to] != from {
					if place[above[to]] > place[from] do above[to] = above[above[to]]
					else do from = above[from]
				}
			} else { // back to a head, which is above it
				for place[from] > place[to] do from = above[from]
				if from != to do return
				get_block(f, to).head = true
			}
			ways[to] += 1
		}
	}
	return ways, true, nil
}

// An order made from nothing but the edges: each block before all it goes to, but for a jump back. Of two it goes to, the one that was later is later still, and
// one that had no place comes right after it.
@(private = "file")
put_in_order :: proc(f: ^Function) -> Problem {
	place := make([]u32, len(f.blocks.items))
	for b, i in f.order.items do place[b] = u32(i) + 1
	followed := make([]int, len(f.blocks.items)) // 1 + how many of its edges have been
	left := make([dynamic]Block_Id)
	append(&left, 0)
	followed[0] = 1
	f.order.items = f.order.items[:0]
	for len(left) > 0 {
		b := left[len(left) - 1]
		if followed[b] == 1 do has_end(f, b) or_return
		count, e := out_count(f, b), followed[b] - 1
		if e == count {
			push(f.arena, &f.order, b)
			pop(&left)
			continue
		}
		followed[b] += 1
		if count == 2 {
			first := goes_to(f, b, 0) or_return
			second := goes_to(f, b, 1) or_return
			if place[second] > place[first] do e = 1 - e
		}
		to := goes_to(f, b, e) or_return
		if followed[to] == 0 {
			followed[to] = 1
			append(&left, to)
		}
	}
	slice.reverse(f.order.items)
	return nil
}

// Puts what the edges into a block give each of its parameters in its mark: one value, or NO_PLACE if there are more. A parameter that comes back around a loop
// as it is, is nothing new.
@(private = "file")
give :: proc(f: ^Function, edge: Edge) {
	params := get_block(f, edge.to).params.items
	for &id, i in edge.args[:min(len(edge.args), len(params))] {
		id = resolve(f, id)
		param := get(f, params[i])
		if param.op != .Phi || id == params[i] || param.mark == u32(id) do continue
		param.mark = param.mark != 0 ? NO_PLACE : u32(id)
	}
}

@(private = "file")
replace_given :: proc(f: ^Function, b: Block_Id) -> bool {
	some := false
	for id in get_block(f, b).params.items {
		param := get(f, id)
		if param.op != .Phi || param.mark == 0 || param.mark == NO_PLACE do continue
		now := resolve(f, Id(param.mark))
		if now == id do continue
		replace(f, id, now)
		some = true
	}
	return some
}

// A block that only goes to one with no other way in takes that one's place.
@(private = "file")
join :: proc(f: ^Function, b: Block_Id, ways: []u32) {
	block := get_block(f, b)
	for end_of(f, b).op == .Jump {
		next := block.out[0].to
		if next == b || ways[next] != 1 do return
		from := get_block(f, next)
		give(f, block.out[0])
		replace_given(f, next)
		end_of(f, b).op = .Nothing
		block.code.items = block.code.items[:len(block.code.items) - 1]
		grow_list(f.arena, &block.code, len(block.code.items) + len(from.code.items))
		for id in from.code.items {
			push(f.arena, &block.code, id)
			get(f, id).block = b
		}
		block.out = from.out
		block.cold ||= from.cold
		ways[next] = 0
	}
}

@(private = "file")
stays :: proc(f: ^Function, inst: ^Inst) -> bool {
	if inst.op == .Call || inst.op == .Call_Ptr do return get_call(f, inst).effects & {.Writes_Memory, .Unwinds, .Stays, .Counts, .Runtime} != {}
	return has(inst.op, {.Writes, .Ends}) || (inst.op == .Load && .Atomic in inst.flags)
}

// Marks what's used: what has to stay, and what that takes, and so on. The lowest bit of the mark says so. A parameter has 1 + which of its block's it is in the
// rest, since what it takes is in the edges.
@(private = "file")
mark_used :: proc(f: ^Function, s: ^Shape) {
	use :: #force_inline proc(f: ^Function, id: ^Id, left: []Id, n: ^int) {
		is := resolve(f, id^)
		inst := get(f, is)
		id^ = is
		if is_used(inst) do return
		inst.mark |= 1
		if inst.block != NOWHERE {
			left[n^] = is
			n^ += 1
		}
	}
	// Each instruction goes on the stack at most once, when it gets its mark.
	left := scratch_some(Id, len(f.insts.items))
	n := 0
	for &inst in f.insts.items do inst.mark = 0
	for b in f.order.items {
		block := get_block(f, b)
		for id, i in block.params.items do get(f, id).mark = (u32(i) + 1) << 1
		for id in block.code.items do if stays(f, get(f, id)) {
			get(f, id).mark = 1
			left[n] = id
			n += 1
		}
	}
	for n > 0 {
		n -= 1
		inst := get(f, left[n])
		if inst.op != .Phi {
			for ids in takes(f, inst) do for &id in ids do if id != NONE do use(f, &id, left, &n)
			continue
		}
		which := (inst.mark >> 1) - 1
		for pred in preds_of(s, inst.block) {
			args := get_block(f, pred.from).out[pred.edge].args
			if int(which) < len(args) do use(f, &args[which], left, &n)
		}
	}
}

@(private = "file")
is_used :: #force_inline proc(inst: ^Inst) -> bool {
	return inst.mark & 1 != 0
}

// Leaves only what's used in a block, and in what the edges to it give.
@(private = "file")
take_out :: proc(f: ^Function, b: Block_Id, s: ^Shape) {
	block := get_block(f, b)
	for e in out_count(f, b) ..< 2 do block.out[e] = NO_EDGE
	block.code.items = only_used(f, b, block.code.items)
	params, kept := block.params.items, 0
	for id in params do if is_used(get(f, id)) do kept += 1
	if kept == len(params) do return
	for pred in preds_of(s, b) {
		edge := &get_block(f, pred.from).out[pred.edge]
		args := arena_some(f.arena, Id, kept) // a list of its own, in case another edge has this one too
		count := 0
		for i := 0; i < len(edge.args) && count < kept; i += 1 do if is_used(get(f, params[i])) {
			args[count] = edge.args[i]
			count += 1
		}
		edge.args = args[:count]
	}
	block.params.items = only_used(f, b, params)
}

@(private = "file")
only_used :: proc(f: ^Function, b: Block_Id, ids: []Id) -> []Id {
	count := 0
	for id in ids {
		inst := get(f, id)
		if is_used(inst) {
			inst.block = b
			ids[count] = id
			count += 1
		} else {
			inst.op = .Nothing
		}
	}
	return ids[:count]
}
