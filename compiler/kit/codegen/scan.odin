package codegen

import "base:intrinsics"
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
	todo: [dynamic]Block_Id,
	block: Block_Id,
	at, weight: u32,
}

Range :: struct {
	block: Block_Id,
	start, last, uses: u32, // last read here, then a list of reads in other blocks
	allowed, prefer: Mask,
	like: Id, // try to take this value's place, e.g. for a two-address operation
	cost, home: u32,
}

Block :: struct {
	start, end, first, after: u32, // positions in the scan, indices in defs
	live: u32, // what's live on entry, before the block parameters
}

Use :: struct {block: Block_Id, last, next: u32}
Live :: struct {id: Id, last, next: u32}
Fixed :: struct {mask: Mask, at: [dynamic]u32}

// Each worker keeps its scratch across functions. Even if the next function
// has just one more value, grow the buffer geometrically.
fit :: proc(a: ^[dynamic]$T, n: int) {
	if n > cap(a^) do non_zero_reserve(a, max(n, 2*cap(a^)))
	non_zero_resize(a, n)
}

reset :: proc(s: ^Scan, count, blocks: int) {
	fit(&s.ranges, count)
	for &r in s.ranges do r = {home = SPILL}
	fit(&s.blocks, blocks)
	for &b in s.blocks do b = {}
	clear(&s.defs)
	clear(&s.separate)
	non_zero_resize(&s.uses, 1)
	non_zero_resize(&s.live, 1)
	for &f in s.fixed do clear(&f.at)
	s.at = 0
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

end :: proc(s: ^Scan) {
	s.blocks[s.block].end = s.at
	s.blocks[s.block].after = u32(len(s.defs))
}

restrict :: proc(s: ^Scan, r: ^Range, start, last: u32) {
	if start == last do return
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
			for b in s.todo do restrict(s, r, s.blocks[b].start, s.live[s.blocks[b].live].last)
		}
		restrict(s, r, r.start, r.last)
	}
}

// Every live value has a home on entry: its definition dominates this block.
// Retire a register at its last use. If one is worth evicting, spill it
// everywhere. No code has been emitted yet, so the earlier edges will agree.
allocate :: proc(s: ^Scan, order: []Block_Id, saved: Mask) {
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
				cost := r.cost
				for bits := r.allowed; bits != 0; bits &= bits-1 {
					reg := intrinsics.count_trailing_zeros(bits)
					held := &s.ranges[active[reg].id]
					if held.cost < cost do free, cost = bit(reg), held.cost
				}
				if free == 0 do continue
				s.ranges[active[intrinsics.count_trailing_zeros(free)].id].home = SPILL
			}
			like := s.ranges[r.like].home
			if like != SPILL && free & bit(like) != 0 do free = bit(like)
			else if free & r.prefer != 0 do free &= r.prefer
			else if free &~ saved != 0 do free &~= saved
			r.home = intrinsics.count_trailing_zeros(free)
			active[r.home] = {id, r.last}
			busy |= bit(r.home)
		}
	}
}

// The same intervals tell us when a spill slot is free. Reuse the first
// 32, small displacements first. Give a value that doesn't fit its own
// word, so a very wide block still takes linear time.
slots :: proc(s: ^Scan, order: []Block_Id, base: u32) -> (count: u32) {
	assert(base >= 32)
	if len(s.separate) != 0 do count = 32
	for id in s.separate {
		s.ranges[id].home = base + count
		count += 1
	}
	until: [32]u32
	for b in order {
		busy: Mask
		block := &s.blocks[b]
		for p := block.live; p != 0; p = s.live[p].next {
			v := s.live[p]
			slot := s.ranges[v.id].home - base
			if slot >= 32 do continue
			assert(busy & bit(slot) == 0)
			busy |= bit(slot)
			until[slot] = v.last
		}
		for id in s.defs[block.first:block.after] {
			r := &s.ranges[id]
			if r.home != SPILL do continue
			for bits := busy; bits != 0; bits &= bits-1 {
				slot := intrinsics.count_trailing_zeros(bits)
				if until[slot] < r.start do busy &~= bit(slot)
			}
			if busy == max(Mask) {
				r.home = base + count
				count += 1
				continue
			}
			slot := s.ranges[r.like].home - base
			if slot >= 32 || busy & bit(slot) != 0 do slot = intrinsics.count_trailing_zeros(~busy)
			busy |= bit(slot)
			until[slot] = r.last
			r.home = base + slot
			count = max(count, slot + 1)
		}
	}
	return
}
