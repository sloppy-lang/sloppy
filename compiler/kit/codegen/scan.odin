package codegen

import "base:intrinsics"
import "core:slice"
import "../../opt"

Mask :: u32
SPILL :: max(u32)
Id :: opt.Id
Block_Id :: opt.Block_Id

bit :: proc(reg: u32) -> Mask {
	return 1 << reg
}

// Linear scan of SSA definitions in dominance order. A value has one home,
// but a separate interval in each block that needs it. A call on a failure
// path needn't cost the usual path a register. Edge arguments are reads at
// the end of a predecessor, block parameters definitions at the start.
Scan :: struct {
	ranges: [dynamic]Range,
	blocks: [dynamic]Block,
	defs, separate: [dynamic]Id,
	uses: [dynamic]Use,
	live: [dynamic]Live,
	fixed: [dynamic]Fixed,
	calls: [dynamic]Call,
	across: [dynamic]Across,
	clobbered: Mask, // what calls overwrite
	calls_weight: u64,
	todo: [dynamic]Block_Id,
	through: [dynamic]Through, // by value, the blocks it's live on entry to
	taken: [dynamic]u64, // by register, a bit for each position where it holds something
	left: [dynamic]Left,
	block: Block_Id,
	at, weight: u32,
}

Range :: struct {
	block: Block_Id,
	start, last, uses: u32, // last read here, then a list of reads in other blocks
	allowed, prefer: Mask,
	like: Id, // try to take this value's place, e.g. for a two-address operation
	cost, home: u32,
	length: u32, // at how many positions it's live, in all blocks
	first, after: u32, // indices in through
	saves: u64, // the cost of saving it around the calls it's live across, if it's in a register they overwrite
	slot: u32, // the stack word it's in, or is saved in
	kept: u32, // the home it had in the cheapest allocation so far
}

Block :: struct {
	start, end, first, after: u32, // positions in the scan, indices in defs
	live: u32, // what's live on entry, before the block parameters
}

Through :: struct {block: Block_Id, last: u32}
Left :: struct {id: Id, pays: u64}
Use :: struct {block: Block_Id, last, next: u32}
Live :: struct {id: Id, last, next: u32}
Fixed :: struct {mask: Mask, at: [dynamic]u32}

// A call overwrites registers as Fixed does, but a value can be saved before it
// and read back after. `before` adds up the weights of the calls before this.
Call :: struct {
	at, across: u32, // the first value to save, in across
	before: u64,
}
Across :: struct {id: Id, next: u32}

// Each worker keeps its scratch across functions. Even if the next function
// has just one more value, grow the buffer geometrically.
fit :: proc(a: ^[dynamic]$T, n: int) {
	if n > cap(a^) do non_zero_reserve(a, max(n, 2*cap(a^)))
	non_zero_resize(a, n)
}

reset :: proc(s: ^Scan, count, blocks: int) {
	fit(&s.ranges, count)
	for &r in s.ranges do r = {home = SPILL, slot = SPILL}
	fit(&s.blocks, blocks)
	for &b in s.blocks do b = {}
	clear(&s.defs)
	clear(&s.separate)
	clear(&s.through)
	non_zero_resize(&s.uses, 1)
	non_zero_resize(&s.live, 1)
	for &f in s.fixed do clear(&f.at)
	non_zero_resize(&s.calls, 1)
	s.calls[0] = {}
	non_zero_resize(&s.across, 1)
	s.at, s.calls_weight = 0, 0
}

begin :: proc(s: ^Scan, b: Block_Id, weight: u32) {
	s.weight, s.block = weight, b
	s.at += 1
	s.blocks[b].start = s.at
	s.blocks[b].first = u32(len(s.defs))
}

define :: proc(s: ^Scan, id: Id, allowed: Mask, like: Id = 0) {
	r := &s.ranges[id]
	assert(r.start == 0)
	r.start, r.last = s.at, s.at
	r.block, r.cost, r.allowed, r.like = s.block, s.weight, allowed, like
	append(&s.defs, id)
}

use :: proc(s: ^Scan, id: Id) {
	r := &s.ranges[id]
	assert(r.start != 0)
	r.cost += s.weight
	if r.block == s.block {
		r.last = s.at
	} else if r.uses != 0 && s.uses[r.uses].block == s.block {
		s.uses[r.uses].last = s.at
	} else {
		append(&s.uses, Use{s.block, s.at, r.uses})
		r.uses = u32(len(s.uses)-1)
	}
}

// An instruction reads its inputs together, clobbers registers, then writes
// its results together. Save the positions of each kind of clobber in order.
advance :: proc(s: ^Scan, lost: Mask) {
	s.at += 1
	if lost == 0 do return
	for &f in s.fixed {
		if f.mask == lost {
			append(&f.at, s.at)
			return
		}
	}
	append(&s.fixed, Fixed{mask = lost})
	append(&s.fixed[len(s.fixed)-1].at, s.at)
}

// The same for a call, which gets a number.
advance_call :: proc(s: ^Scan, lost: Mask) -> u32 {
	s.at += 1
	s.clobbered = lost
	append(&s.calls, Call{at = s.at, before = s.calls_weight})
	s.calls_weight += u64(s.weight)
	return u32(len(s.calls)-1)
}

// The calls a value is live across from `start` to `last`: those after the
// first, up to the second of these.
calls_in :: proc(s: ^Scan, start, last: u32) -> (first, after: int) {
	up_to :: proc(s: ^Scan, at: u32) -> int {
		lo, hi := 1, len(s.calls)
		for lo < hi {
			mid := (lo + hi) / 2
			if s.calls[mid].at <= at do lo = mid+1
			else do hi = mid
		}
		return lo
	}
	if start == last || len(s.calls) == 1 do return
	return up_to(s, start), up_to(s, last)
}

end :: proc(s: ^Scan) {
	s.blocks[s.block].end = s.at
	s.blocks[s.block].after = u32(len(s.defs))
}

restrict :: proc(s: ^Scan, r: ^Range, start, last: u32) {
	if start == last do return
	if first, after := calls_in(s, start, last); first < after {
		r.saves += 2*((after < len(s.calls) ? s.calls[after].before : s.calls_weight) - s.calls[first].before)
	}
	for &f in s.fixed {
		if r.allowed & f.mask == 0 || len(f.at) == 0 || last < f.at[0] || start >= f.at[len(f.at)-1] do continue
		lo, hi := 0, len(f.at)
		for lo < hi {
			mid := (lo + hi) / 2
			if f.at[mid] <= start do lo = mid+1
			else do hi = mid
		}
		if f.at[lo] <= last do r.allowed &~= f.mask
	}
}

need :: proc(s: ^Scan, id: Id, b: Block_Id, last: u32) {
	r := &s.ranges[id]
	head := s.blocks[b].live
	if b == r.block {
		r.last = max(r.last, last)
	} else if head != 0 && s.live[head].id == id {
		s.live[head].last = max(s.live[head].last, last)
	} else {
		append(&s.live, Live{id, last, head})
		s.blocks[b].live = u32(len(s.live)-1)
		append(&s.todo, b)
	}
}

// Walk back from each use to the definition. A block is visited at most once
// per value, even around a loop. Thousands of guarded calls and one final use
// of all their results could still take quadratic space. Finish the current
// value, then give further values crossing blocks separate spill slots.
intervals :: proc(s: ^Scan, first: []u32, preds: []opt.Pred) {
	limit := max(32768, 32*len(s.defs))
	for id in s.defs {
		r := &s.ranges[id]
		if r.uses != 0 {
			if len(s.live) > limit {
				r.allowed = 0
				append(&s.separate, id)
				continue
			}
			clear(&s.todo)
			for u := r.uses; u != 0; u = s.uses[u].next do need(s, id, s.uses[u].block, s.uses[u].last)
			for i := 0; i < len(s.todo); i += 1 {
				b := s.todo[i]
				for p in preds[first[b]:first[b+1]] do need(s, id, p.from, s.blocks[p.from].end)
			}
			r.first = u32(len(s.through))
			for b in s.todo {
				start, last := s.blocks[b].start, s.live[s.blocks[b].live].last
				restrict(s, r, start, last)
				append(&s.through, Through{b, last})
				r.length += last-start+1
			}
			r.after = u32(len(s.through))
		}
		r.length += r.last-r.start+1
		restrict(s, r, r.start, r.last)
		if r.saves >= u64(r.cost) && r.saves != 0 do r.allowed, r.saves = r.allowed &~ s.clobbered, 0
	}
}

// Whether a value is in a register that a call it's live across overwrites.
saved_around :: proc(s: ^Scan, r: ^Range) -> bool {
	return r.saves != 0 && r.home != SPILL && bit(r.home) & s.clobbered != 0
}

// Every live value has a home on entry: its definition dominates this block.
// Retire a register at its last use. If one is worth evicting, spill it
// everywhere. No code has been emitted yet, so the earlier edges will agree.
//
// Going by cost alone, a value that's live all through a large function can
// keep a register from several short loops in turn, as its uses add up. Going
// by cost for each position can take one from a loop that needs it throughout.
// Where anything is spilled try both, and keep what leaves less to the stack.
allocate :: proc(s: ^Scan, order: []Block_Id, saved: Mask) {
	find_homes(s, order, saved)
	note :: proc(s: ^Scan, id: Id, start, last: u32) {
		first, after := calls_in(s, start, last)
		if first < after do for &c in s.calls[first:after] {
			append(&s.across, Across{id, c.across})
			c.across = u32(len(s.across)-1)
		}
	}
	for id in s.defs {
		r := &s.ranges[id]
		if !saved_around(s, r) do continue
		note(s, id, r.start, r.last)
		for t in s.through[r.first:r.after] do note(s, id, s.blocks[t.block].start, t.last)
	}
}

@(private = "file")
find_homes :: proc(s: ^Scan, order: []Block_Id, saved: Mask) {
	scan(s, order, saved, false)
	if spilled(s) == 0 do return
	rescue(s, saved)
	before := spilled(s)
	if before == 0 do return
	for id in s.defs do s.ranges[id].kept, s.ranges[id].home = s.ranges[id].home, SPILL
	scan(s, order, saved, true)
	rescue(s, saved)
	if spilled(s) >= before do for id in s.defs do s.ranges[id].home = s.ranges[id].kept
}

@(private = "file")
spilled :: proc(s: ^Scan) -> (cost: u64) {
	for id in s.defs {
		r := &s.ranges[id]
		if r.home == SPILL do cost += u64(r.cost)
		else if saved_around(s, r) do cost += r.saves
	}
	return
}

@(private = "file")
pays :: proc(r: ^Range, dense: bool) -> u64 {
	return dense ? u64(r.cost)<<16/u64(r.length) : u64(r.cost)
}

@(private = "file")
scan :: proc(s: ^Scan, order: []Block_Id, saved: Mask, dense: bool) {
	Active :: struct {id: Id, last: u32}
	active: [32]Active
	for b in order {
		busy: Mask
		block := &s.blocks[b]
		for p := block.live; p != 0; p = s.live[p].next {
			v := s.live[p]
			reg := s.ranges[v.id].home
			if reg == SPILL do continue
			assert(busy & bit(reg) == 0)
			active[reg] = {v.id, v.last}
			busy |= bit(reg)
		}
		for id in s.defs[block.first:block.after] {
			r := &s.ranges[id]
			if r.allowed == 0 do continue
			for bits := busy; bits != 0; bits &= bits-1 {
				reg := intrinsics.count_trailing_zeros(bits)
				if active[reg].last < r.start do busy &~= bit(reg)
			}
			free := r.allowed &~ busy
			if free == 0 {
				cost := pays(r, dense)
				for bits := r.allowed; bits != 0; bits &= bits-1 {
					reg := intrinsics.count_trailing_zeros(bits)
					held := &s.ranges[active[reg].id]
					if by := pays(held, dense); by < cost do free, cost = bit(reg), by
				}
				if free == 0 do continue
				s.ranges[active[intrinsics.count_trailing_zeros(free)].id].home = SPILL
			}
			r.home = choose(s, r, free, saved)
			active[r.home] = {id, r.last}
			busy |= bit(r.home)
		}
	}
}

// The scan gives up a value at the first place where the registers run out. One
// may have been free all along where the value is live, or is now that what
// held it was spilled too. Give those to the values that gain most.
@(private = "file")
rescue :: proc(s: ^Scan, saved: Mask) {
	words := int(s.at)/64+1
	span :: proc(taken: []u64, start, last: u32, $take: bool) -> bool {
		for w in start/64 ..= last/64 {
			bits := max(u64)
			if w == start/64 do bits <<= start%64
			if w == last/64 do bits &= max(u64) >> (63-last%64)
			when take do taken[w] |= bits
			else do if taken[w] & bits != 0 do return false
		}
		return true
	}
	// Whether a register is free wherever the value is live, or takes it there.
	fits :: proc(s: ^Scan, r: ^Range, reg: u32, words: int, $take: bool) -> bool {
		taken := s.taken[int(reg)*words:][:words]
		if !span(taken, r.start, r.last, take) do return false
		for t in s.through[r.first:r.after] do if !span(taken, s.blocks[t.block].start, t.last, take) do return false
		return true
	}
	fit(&s.taken, 32*words)
	slice.zero(s.taken[:])
	clear(&s.left)
	for id in s.defs {
		r := &s.ranges[id]
		if r.home != SPILL do fits(s, r, r.home, words, true)
		else if r.allowed != 0 do append(&s.left, Left{id, pays(r, true)})
	}
	slice.sort_by(s.left[:], proc(a, b: Left) -> bool {return a.pays != b.pays ? a.pays > b.pays : a.id < b.id})
	for v in s.left {
		r := &s.ranges[v.id]
		free: Mask
		for bits := r.allowed; bits != 0; bits &= bits-1 {
			reg := intrinsics.count_trailing_zeros(bits)
			if fits(s, r, reg, words, false) do free |= bit(reg)
		}
		if free == 0 do continue
		r.home = choose(s, r, free, saved)
		fits(s, r, r.home, words, true)
	}
}

@(private = "file")
choose :: proc(s: ^Scan, r: ^Range, free, saved: Mask) -> u32 {
	free := free
	if r.saves != 0 && free & saved != 0 do free &= saved
	like := s.ranges[r.like].home
	if like != SPILL && free & bit(like) != 0 do free = bit(like)
	else if free & r.prefer != 0 do free &= r.prefer
	else if free &~ saved != 0 do free &~= saved
	return intrinsics.count_trailing_zeros(free)
}

// The same intervals tell us when a stack word is free, for what's spilled and
// for what's saved around calls. Reuse the first
// 32, small displacements first. Give a value that doesn't fit its own
// word, so a very wide block still takes linear time.
slots :: proc(s: ^Scan, order: []Block_Id, base: u32) -> (count: u32) {
	assert(base >= 32)
	if len(s.separate) != 0 do count = 32
	for id in s.separate {
		s.ranges[id].home, s.ranges[id].slot = base + count, base + count
		count += 1
	}
	until: [32]u32
	for b in order {
		busy: Mask
		block := &s.blocks[b]
		for p := block.live; p != 0; p = s.live[p].next {
			v := s.live[p]
			slot := s.ranges[v.id].slot - base
			if slot >= 32 do continue
			assert(busy & bit(slot) == 0)
			busy |= bit(slot)
			until[slot] = v.last
		}
		for id in s.defs[block.first:block.after] {
			r := &s.ranges[id]
			if r.home != SPILL && !saved_around(s, r) do continue
			defer if r.home == SPILL do r.home = r.slot
			for bits := busy; bits != 0; bits &= bits-1 {
				slot := intrinsics.count_trailing_zeros(bits)
				if until[slot] < r.start do busy &~= bit(slot)
			}
			if busy == max(Mask) {
				r.slot = base + count
				count += 1
				continue
			}
			slot := s.ranges[r.like].slot - base
			if slot >= 32 || busy & bit(slot) != 0 do slot = intrinsics.count_trailing_zeros(~busy)
			busy |= bit(slot)
			until[slot] = r.last
			r.slot = base + slot
			count = max(count, slot + 1)
		}
	}
	return
}
