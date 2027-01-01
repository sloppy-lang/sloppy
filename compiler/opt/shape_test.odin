#+build !wasi
package opt

import "core:fmt"
import "core:slice"
import "core:testing"

// `shape` and `tidy` on graphs nobody would write, against the plain way of finding the same.

// A function of up to `most` blocks in the order ir.odin says, with loops, and branches with both edges to one block.
@(private = "file")
any_graph :: proc(arena: ^Arena, random: ^Random, most: int) -> ^Function {
	sig := Lab_Sig{name = "f", count = 1}
	sig.params[0] = .Bool
	f := new_function(arena, sig)
	blocks := 1 + below(random, most)
	given := floating(f, {op = .Param, kind = .Bool})
	ending :: proc(edges: int, given: Id, b: Block_Id) -> Inst {
		if edges == 2 do return {op = .Branch, a = given, block = b}
		return {op = edges == 1 ? .Jump : .Trap, block = b}
	}
	// Which blocks a block comes after on every way: those above it. Kept as the graph is made, as a block's ways in are all known when it's its turn.
	above, from := make([][dynamic]int, blocks), make([][dynamic]int, blocks)
	for &a in above do a = make([dynamic]int)
	for &a in from do a = make([dynamic]int)
	f.order.items = f.order.items[:0]
	for _ in 1 ..< blocks do new_block(f)
	name := make([]Block_Id, blocks) // so that a block's number isn't its place
	for &b, i in name do b = Block_Id(i)
	for i := blocks - 1; i >= 2; i -= 1 do slice.swap(name, i, 1 + below(random, i))
	for b, i in name {
		if i > 0 && len(from[i]) == 0 { // nothing came here, so something does now
			p := below(random, i)
			for out_count(f, name[p]) == 2 do p = p > 0 ? p - 1 : i - 1 // one has room, or there would be more ways than blocks
			before, count := get_block(f, name[p]), out_count(f, name[p])
			before.out[count].to = b
			get(f, last(before.code)^)^ = ending(count + 1, given, name[p])
			append(&from[i], p)
		}
		if i > 0 {
			append(&above[i], ..above[from[i][0]][:])
			for p in from[i] {
				both := make([dynamic]int)
				for a in above[i] do if slice.contains(above[p][:], a) do append(&both, a)
				above[i] = both
			}
		}
		append(&above[i], i)
		push(arena, &f.order, b)
		// Up to two edges on, or back to one that's above it. The next block has to have a way in, so it gets one now if no block so far would have room for
		// one later.
		count, want := 0, below(random, 3)
		room := want < 2 || i + 1 == blocks || len(from[i + 1]) > 0
		for p := 0; p < i && !room; p += 1 do room = out_count(f, name[p]) < 2
		for _ in 0 ..< want {
			to: int
			if !room {
				to, room = i + 1, true
				append(&from[to], i)
			} else if i + 1 < blocks && !one_in(random, 4) {
				to = i + 1 + below(random, min(blocks - i - 1, 6))
				append(&from[to], i)
			} else {
				to = above[i][below(random, len(above[i]))]
				if to == 0 do continue
				get_block(f, name[to]).head = true
			}
			get_block(f, b).out[count].to = name[to]
			count += 1
		}
		add_inst(f, b, ending(count, given, b))
	}
	return f
}

// What's come to from `start` without going into `without`.
@(private = "file")
reached :: proc(f: ^Function, start, without: Block_Id) -> []bool {
	is, left := make([]bool, len(f.blocks.items)), make([dynamic]Block_Id)
	if start != without {
		append(&left, start)
		is[start] = true
	}
	for len(left) > 0 {
		b := pop(&left)
		for edge in get_block(f, b).out[:out_count(f, b)] {
			if edge.to == without || is[edge.to] do continue
			is[edge.to] = true
			append(&left, edge.to)
		}
	}
	return is
}

// Whether a shape is what the plain way finds.
@(private = "file")
is_the_shape :: proc(f: ^Function, s: ^Shape) {
	say :: proc(f: ^Function, so: bool, b: Block_Id, what: string, loc := #caller_location) {
		if !so do fmt.panicf("%s: %s in\n%s", block_name(f, b), what, text_of(f), loc = loc)
	}
	n, order := len(f.blocks.items), f.order.items
	above := make([][]bool, n) // [a][b]: b isn't come to if a isn't gone into
	for &those, a in above {
		those = reached(f, 0, Block_Id(a))
		for &it in those do it = !it
	}
	for those, a in above do for so, b in those do say(f, is_over(s, Block_Id(a), Block_Id(b)) == so, Block_Id(b), "what's over it")
	for b in order {
		say(f, order[s.place[b]] == b, b, "its place")
		if b == 0 {
			say(f, s.above[b] == NOWHERE, b, "it has one above")
		} else {
			say(f, s.above[b] != b && above[s.above[b]][b], b, "above isn't")
			for those, a in above do say(f, Block_Id(a) == b || !those[b] || those[s.above[b]], b, "there's one closer above")
		}
		into := make([dynamic]Pred)
		for from in order do for edge, e in get_block(f, from).out[:out_count(f, from)] do if edge.to == b do append(&into, Pred{from, u32(e)})
		say(f, slice.equal(preds_of(s, b), into[:]), b, "the edges into it")
	}
	// A loop is its head, and what gets back to it without going through it.
	loops := make([][]bool, n)
	size, depth := make([]u32, n), make([]u32, n)
	for head in order {
		if !get_block(f, head).head do continue
		loops[head] = make([]bool, n)
		for b in order {
			if !above[head][b] do continue
			back := b == head
			on := reached(f, b, head)
			for end in order {
				if !on[end] || !above[head][end] do continue
				for edge in get_block(f, end).out[:out_count(f, end)] do back ||= edge.to == head
			}
			if !back do continue
			loops[head][b] = true
			size[head] += 1
			depth[b] += 1
		}
	}
	for b in order {
		inner, around := NOWHERE, NOWHERE
		for head in order {
			if !get_block(f, head).head || !loops[head][b] do continue
			if inner == NOWHERE || size[head] < size[inner] do inner = head
			if head != b && (around == NOWHERE || size[head] < size[around]) do around = head
		}
		is_head := get_block(f, b).head
		say(f, s.loop[b] == (is_head ? b : inner), b, "its loop")
		say(f, s.outer[b] == (is_head ? around : NOWHERE), b, "the loop around it")
		say(f, s.depth[b] == depth[b], b, "how deep it is")
	}
}

@(test)
any_graph_has_the_shape_that_the_plain_way_finds :: proc(t: ^testing.T) {
	heads, inner := 0, 0
	for seed in 1 ..= 3000 {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		random := random_from(seed)
		f := any_graph(&memory, &random, seed % 10 != 0 ? 12 : 40)
		if why, wrong := check(f).?; wrong do fmt.panicf("graph %d: %s", seed, why)
		s := shape(f)
		is_the_shape(f, &s)
		for b in f.order.items {
			heads += int(get_block(f, b).head)
			inner += int(s.depth[b] > 2)
		}
	}
	testing.expectf(t, heads > 1000 && inner > 100, "there are too few loops in them to say anything: %d, %d", heads, inner)
}

@(test)
tidy_puts_right_any_order_it_is_left_in :: proc(t: ^testing.T) {
	for seed in 1 ..= 2000 {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		random := random_from(seed)
		f := any_graph(&memory, &random, 12)
		// A pass may leave the blocks in any order, some twice or not at all, and heads that aren't.
		for i := len(f.order.items) - 1; i >= 2; i -= 1 do slice.swap(f.order.items, i, 1 + below(&random, i))
		count := len(f.order.items)
		if one_in(&random, 3) && count > 1 do f.order.items = f.order.items[:count - 1 - below(&random, count - 1)]
		if one_in(&random, 3) do push(&memory, &f.order, f.order.items[below(&random, len(f.order.items))])
		for &block in f.blocks.items do block.head = one_in(&random, 2)
		before := text_of(f)
		must(tidy(f))
		if why, wrong := check(f).?; wrong do fmt.panicf("%s in\n%s", why, before)
		once := text_of(f)
		must(tidy(f))
		if again := text_of(f); again != once do fmt.panicf("a second time changes it:\n%s\n%s", once, again)
	}
}
