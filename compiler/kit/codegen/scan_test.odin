package codegen

import "core:mem"
import "core:testing"
import "../../opt"

@(test)
parallel_copies :: proc(t: ^testing.T) {
	// Every assignment of five places from six, including repeated sources,
	// disjoint cycles and chains leading into a cycle.
	State :: [7]u32
	move :: proc(s: ^State, from, to: u32) { s[to] = s[from] }
	m: Moves
	defer delete(m.copies)
	defer delete(m.writes)
	for i in 0 ..< 6*6*6*6*6 {
		state := State{0, 1, 2, 3, 4, 5, 6}
		want: [5]u32
		n := u32(i)
		for &v, to in want {
			v = n % 6
			add(&m, v, u32(to))
			n /= 6
		}
		run(&m, 6, &state, move)
		for v, to in want do testing.expect_value(t, state[to], v)
		testing.expect_value(t, state[5], 5)
	}
}

@(test)
allocation :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s: Scan
	order := []Block_Id{0, 1, 2, 3}
	either := bit(1) | bit(3)
	reset(&s, 8, 4)
	begin(&s, 0, 1)
	define(&s, 1, either)
	define(&s, 2, either)
	end(&s)
	begin(&s, 1, 8)
	use(&s, 1)
	advance(&s, 0)
	define(&s, 3, either)
	end(&s)
	begin(&s, 2, 8)
	advance(&s, bit(1))
	use(&s, 3)
	end(&s)
	begin(&s, 3, 1)
	use(&s, 2)
	advance(&s, bit(1))
	define(&s, 4, either)
	use(&s, 4)
	end(&s)
	intervals(&s, []u32{0, 0, 2, 3, 4}, []opt.Pred{{0, 0}, {2, 0}, {1, 0}, {1, 1}})
	// 1 and 2 live through the call in the loop, even 2 which isn't
	// used until after it. 3 dies on the backedge.
	for i in 1 ..= 3 do testing.expect_value(t, s.ranges[i].allowed, bit(3))
	testing.expect_value(t, s.ranges[4].allowed, either)
	allocate(&s, order, bit(3))
	testing.expect(t, s.ranges[1].home == SPILL && s.ranges[2].home == SPILL)
	testing.expect(t, s.ranges[3].home == 3 && s.ranges[4].home == 1)
	testing.expect_value(t, slots(&s, order, 40), 2)
	testing.expect(t, s.ranges[1].home != s.ranges[2].home)

	// More simultaneous spills than bits in the mask. 1 stays live in
	// the next block, 2 and 3 can give up their slots there.
	reset(&s, 37, 2)
	begin(&s, 0, 1)
	for i in Id(1) ..= 34 do define(&s, i, 0)
	end(&s)
	begin(&s, 1, 1)
	define(&s, 35, 0, 3)
	define(&s, 36, 0, 1)
	use(&s, 1)
	end(&s)
	intervals(&s, []u32{0, 0, 1}, []opt.Pred{{0, 0}})
	testing.expect_value(t, slots(&s, order[:2], 40), 34)
	for i in u32(1) ..= 34 do testing.expect_value(t, s.ranges[i].home, 39+i)
	testing.expect(t, s.ranges[35].home == 42 && s.ranges[36].home == 41)

	// Every result through all following blocks. Even beyond the limit
	// on interval storage they must all have different homes.
	N :: 512
	chain: [N]Block_Id
	first: [N+1]u32
	preds: [N-1]opt.Pred
	reset(&s, N+1, N)
	for b in Block_Id(0) ..< N {
		chain[b], first[b+1] = b, u32(b)
		if b > 0 do preds[b-1] = {b-1, 0}
		begin(&s, b, 1)
		define(&s, Id(b+1), either)
		if b == N-1 {
			for id in Id(1) ..= N do use(&s, id)
		}
		end(&s)
	}
	intervals(&s, first[:], preds[:])
	testing.expect(t, len(s.separate) > 0 && len(s.live) <= 32768 + N)
	allocate(&s, chain[:], 0)
	testing.expect_value(t, slots(&s, chain[:], 40), N-2)
	used: [N+40]bool
	for r in s.ranges[1:] {
		testing.expect(t, r.home < len(used) && !used[r.home])
		used[r.home] = true
	}
}

@(test)
long_value_and_loop :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	s: Scan
	// Three short loops one after another, each with a value of its own.
	// 1 is live through all of them, used once in each, and costs more
	// than any of the others but less than they do together.
	order := []Block_Id{0, 1, 2, 3, 4}
	reset(&s, 5, 5)
	begin(&s, 0, 1)
	define(&s, 1, bit(3))
	end(&s)
	for b in Block_Id(1) ..= 3 {
		begin(&s, b, 8)
		define(&s, Id(b)+1, bit(3))
		for _ in 0 ..< 2 {
			advance(&s, 0)
			use(&s, Id(b)+1)
		}
		use(&s, 1)
		end(&s)
	}
	begin(&s, 4, 8)
	use(&s, 1)
	end(&s)
	intervals(&s, []u32{0, 0, 2, 4, 6, 7}, []opt.Pred{{0, 0}, {1, 0}, {1, 1}, {2, 0}, {2, 1}, {3, 0}, {3, 1}})
	testing.expect(t, s.ranges[1].cost > s.ranges[2].cost)
	allocate(&s, order, 0)
	testing.expect_value(t, s.ranges[1].home, SPILL)
	for i in 2 ..= 4 do testing.expect_value(t, s.ranges[i].home, 3)
}

@(test)
saved_around_calls :: proc(t: ^testing.T) {
	arena: mem.Dynamic_Arena
	mem.dynamic_arena_init(&arena)
	defer mem.dynamic_arena_destroy(&arena)
	context.allocator = mem.dynamic_arena_allocator(&arena)
	// A value used in a loop, which a call on a rare way through it is in
	// the middle of. Every register is one that calls overwrite.
	for weight in ([]u32{1, 64}) {
		s: Scan
		reset(&s, 3, 3)
		begin(&s, 0, 4)
		define(&s, 1, bit(1))
		end(&s)
		begin(&s, 1, weight)
		call := advance_call(&s, bit(1))
		end(&s)
		begin(&s, 2, 32)
		use(&s, 1)
		end(&s)
		intervals(&s, []u32{0, 0, 1, 3}, []opt.Pred{{0, 0}, {0, 1}, {1, 0}})
		order := []Block_Id{0, 1, 2}
		allocate(&s, order, 0)
		count := slots(&s, order, 40)
		r := &s.ranges[1]
		testing.expect_value(t, count, 1)
		if weight == 1 {
			testing.expect(t, saved_around(&s, r) && r.home == 1 && r.slot == 40)
			a := s.calls[call].across
			testing.expect(t, a != 0 && s.across[a].id == 1 && s.across[a].next == 0)
		} else {
			// A call that's made as often as the value is used isn't worth it.
			testing.expect(t, !saved_around(&s, r) && r.home == 40)
			testing.expect_value(t, s.calls[call].across, 0)
		}
	}
}
