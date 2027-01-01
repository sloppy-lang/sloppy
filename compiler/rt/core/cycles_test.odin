#+build !wasi
package core

import "base:runtime"
import "core:math/rand"
import "core:sync"
import "core:testing"

import "../abi"
import "../libc"

// Random graphs of objects with cycles in them, held and let go of in any order, against a plain account of what there should be. Once a sweep is over,
// whatever can still be reached has to be there with the right count, and whatever can't has to have been dropped, once.
//
// For more of them, with sweeps that are cut up: odin test rt/core -define:CYCLE_ROUNDS=20000 -define:CYCLE_SHARE=5
@(private = "file")
ROUNDS :: #config(CYCLE_ROUNDS, 50)

// Where an object can be in a graph, which goes by its type. A program's types are as strict: what can't be on a cycle isn't in the collector's table.
@(private = "file")
Kind :: enum {
	Above, // holds anything, and only something else above holds it
	Changed, // can hold something else later, so there's one of these on every cycle, and they're the roots
	Fixed, // in the table too, and always holds what it was made with, as a closure does
	Below, // holds only what's below too
}

@(private = "file")
Node :: struct {
	using object: abi.Object,
	place:        int, // for a root, where it is among them
	links:        [3]^Node,
	number:       int,
}

@(private = "file", thread_local)
dropped: [dynamic]int // by number

// A test starts with this, as the next one on its thread has the same variable, and another allocator. The room that a thread sweeps in goes too, as a test's
// thread ends. A program's keep theirs for as long as it runs.
@(private = "file", deferred_none = clean_up)
log_dropped :: proc() {
	dropped = make([dynamic]int)
}
@(private = "file")
clean_up :: proc() {
	delete(dropped)
	dropped = nil
	for room in ([?]^Pile(^abi.Object){&to_visit, &to_blacken, &marked, &garbage}) {
		libc.free(room.items)
		room^ = {}
	}
	libc.free(roots.items)
	roots = {}
	libc.free(sl_share_work.items)
	sl_share_work = {}
}

@(private = "file")
let_go :: proc "contextless" (o: ^abi.Object) {
	context = runtime.default_context()
	node := (^Node)(o)
	append(&dropped, node.number)
	for link in node.links do release(link)
}

// A type is known by its `drop`, so each kind has one.
@(private = "file", rodata)
drops := [Kind]abi.Drop {
	.Above = proc "c" (o: ^abi.Object) {let_go(o)},
	.Changed = proc "c" (o: ^abi.Object) {
		sl_cycle_forget(o)
		let_go(o)
	},
	.Fixed = proc "c" (o: ^abi.Object) {let_go(o)},
	.Below = proc "c" (o: ^abi.Object) {let_go(o)},
}

@(private = "file")
use_types :: proc() {
	@(static) cycles: [2]abi.Cycle_Type
	@(static) shares: [Kind]abi.Share_Type
	@(static) used: sync.Once
	sync.once_do(&used, proc() {
		trace :: proc "c" (o: ^abi.Object, visit: abi.Visit) {
			for link in (^Node)(o).links do if link != nil do visit(link, ".link")
		}
		cycles = {{drops[.Changed], trace, "Changed", true}, {drops[.Fixed], trace, "Fixed", false}}
		sl_cycles_use(raw_data(cycles[:]), len(cycles))
		for &row, kind in shares do row = {drops[kind], proc "c" (o: ^abi.Object) {for link in (^Node)(o).links do sl_share_add(link)}, nil}
		sl_shares_use(raw_data(&shares), len(shares))
	})
}

@(private = "file")
new_node :: proc(kind: Kind, number := 0) -> ^Node {
	node := (^Node)(sl_alloc(size_of(Node), drops[kind]))
	node.number = number
	if kind == .Changed do sl_cycle_root(node)
	return node
}

// What there should be of a node.
@(private = "file")
Account :: struct {
	node:  ^Node,
	kind:  Kind,
	links: [3]int, // by number, or -1
	hands: int, // how often the test itself holds it
	marks: abi.Flags, // `.Shared` or `.Immortal`
	state: enum {
		Alive,
		Garbage, // held only by others like it, so it's the collector that finds it
		Gone, // held by nothing
	},
}

@(private = "file")
World :: struct {
	nodes: [dynamic]Account,
	held:  [dynamic]int, // a number for each time the test holds a node
	weak:  [dynamic]struct {
		slot:   rawptr,
		number: int,
	},
}

@(private = "file")
can_hold :: proc(holder, held: Kind) -> bool {
	switch holder {
	case .Above:
		return true
	case .Changed, .Fixed:
		return held != .Above
	case .Below:
		return held == .Below
	}
	return false
}

@(private = "file")
hold :: proc(w: ^World, number: int) {
	w.nodes[number].hands += 1
	append(&w.held, number)
}

@(private = "file")
link :: proc(w: ^World, from, at, to: int) {
	holder := &w.nodes[from]
	old := holder.node.links[at]
	if to >= 0 {
		// What's put in something that's shared goes to another core with it.
		if .Shared in holder.marks do mark_shared(w, to)
		retain(w.nodes[to].node)
	}
	holder.links[at], holder.node.links[at] = to, to >= 0 ? w.nodes[to].node : nil
	release(old)
}

@(private = "file")
mark_shared :: proc(w: ^World, number: int) {
	sl_share_add(w.nodes[number].node)
	for at := uint(0); at < sl_share_work.len; at += 1 do if type := sl_share_type(sl_share_work.items[at]); type != nil do type.trace(sl_share_work.items[at])
	sl_share_walked()
	account_mark(w, number, .Shared)
}

@(private = "file")
account_mark :: proc(w: ^World, number: int, mark: abi.Flag) {
	a := &w.nodes[number]
	if .Immortal in a.marks || mark in a.marks do return
	a.marks += {mark}
	for to in a.links do if to >= 0 do account_mark(w, to, mark)
}

@(private = "file")
step :: proc(w: ^World) {
	some_held := len(w.held) > 0 ? rand.choice(w.held[:]) : -1
	switch choice := rand.int_max(1000); {
	case some_held < 0 || choice < 250:
		kind := rand.int_max(2) == 0 ? .Changed : rand.choice_enum(Kind)
		number := len(w.nodes)
		append(&w.nodes, Account{node = new_node(kind, number), kind = kind, links = -1})
		hold(w, number)
		for at in 0 ..< 3 do if rand.int_max(2) == 0 {
			to := rand.choice(w.held[:])
			if to != number && can_hold(kind, w.nodes[to].kind) do link(w, number, at, to)
		}
	case choice < 550:
		if w.nodes[some_held].kind != .Changed do return
		to := rand.int_max(5) == 0 ? -1 : rand.choice(w.held[:])
		if to < 0 || can_hold(.Changed, w.nodes[to].kind) do link(w, some_held, rand.int_max(3), to)
	case choice < 640:
		to := rand.choice(w.nodes[some_held].links[:])
		if to < 0 do return
		retain(w.nodes[to].node)
		hold(w, to)
	case choice < 960:
		at := rand.int_max(len(w.held))
		some := &w.nodes[w.held[at]]
		unordered_remove(&w.held, at)
		some.hands -= 1
		release(some.node)
	case choice < 980:
		append(&w.weak, type_of(w.weak[0]){sl_weak_new(w.nodes[some_held].node), some_held})
	case choice < 995:
		if len(w.weak) == 0 do return
		at := rand.int_max(len(w.weak))
		release((^abi.Object)(w.weak[at].slot))
		unordered_remove(&w.weak, at)
	case choice < 999:
		mark_shared(w, some_held)
	case:
		sl_immortal_begin()
		sl_share_add(w.nodes[some_held].node)
		sl_immortal_end()
		account_mark(w, some_held, .Immortal)
	}
}

// Works out what there should be from nothing but what holds what, and gives how often each is held.
@(private = "file")
settle :: proc(w: ^World) -> []int {
	counts, reached := make([]int, len(w.nodes), context.temp_allocator), make([]bool, len(w.nodes), context.temp_allocator)
	in_table :: proc(a: Account) -> bool {return (a.kind == .Changed || a.kind == .Fixed) && a.marks == {}}
	for {
		for &count in counts do count = 0
		for a, i in w.nodes do if a.state == .Alive {
			counts[i] += a.hands
			for to in a.links do if to >= 0 do counts[to] += 1
		}
		changed := false
		for &a, i in w.nodes do if a.state == .Alive && counts[i] == 0 && .Immortal not_in a.marks do a.state, changed = .Gone, true
		if changed do continue

		reach :: proc(w: ^World, reached: []bool, number: int) {
			if reached[number] || !in_table(w.nodes[number]) do return
			reached[number] = true
			for to in w.nodes[number].links do if to >= 0 do reach(w, reached, to)
		}
		for &r in reached do r = false
		for a, i in w.nodes do if a.state == .Alive {
			if in_table(a) {
				if a.hands > 0 do reach(w, reached, i)
			} else {
				for to in a.links do if to >= 0 do reach(w, reached, to)
			}
		}
		for &a, i in w.nodes do if a.state == .Alive && in_table(a) && !reached[i] do a.state, changed = .Garbage, true
		if !changed do return counts
	}
}

// Sweeps until there's nothing more to find, without waiting between shares. Something has to have been made or freed for a sweep to start, and letting go of a
// cycle is neither.
@(private = "file")
sweep_all :: proc() {
	release((^abi.Object)(sl_alloc(size_of(abi.Object), nil)))
	for sl_idle(nil) >= 0 do next_share = 0
}

@(private = "file")
check :: proc(t: ^testing.T, w: ^World, before: u64) -> bool {
	counts := settle(w)
	times := make([]int, len(w.nodes), context.temp_allocator)
	for number in dropped do times[number] += 1
	weak := make([]bool, len(w.nodes), context.temp_allocator)
	slots := 0
	for some in w.weak {
		if !weak[some.number] do slots += 1
		weak[some.number] = true
		got := (^Node)(sl_weak_get(some.slot))
		should := w.nodes[some.number].state == .Alive ? w.nodes[some.number].node : nil
		testing.expectf(t, got == should, "a `Weak` to %d, which is %v, gives %v", some.number, w.nodes[some.number].state, got) or_return
		release(got)
	}
	alive := u64(slots)
	for a, i in w.nodes {
		testing.expectf(t, times[i] == int(a.state != .Alive), "%d is %v, and was dropped %d times", i, a.state, times[i]) or_return
		if a.state != .Alive do continue
		marks := a.marks
		if weak[i] && .Immortal not_in marks do marks += {.Weak}
		testing.expectf(t, a.node.flags - {.Weak} == marks - {.Weak}, "%d has the marks %v, not %v", i, a.node.flags, marks) or_return
		if .Immortal in a.marks do continue
		alive += 1
		testing.expectf(t, .Weak in a.node.flags == weak[i], "%d is marked %v", i, a.node.flags) or_return
		testing.expectf(t, int(a.node.refs) == counts[i], "%d has a count of %d, and %d hold it", i, a.node.refs, counts[i]) or_return
	}
	now := objects_made - objects_freed - before
	return testing.expectf(t, now == alive, "%d objects are alive by the counts, and %d are", now, alive)
}

@(private = "file", thread_local)
waiting: proc "c" (_: rawptr) // frees garbage whose cleanup was handed on

// A sweep whose garbage waits while the program goes on, as when what cleans it up gives way.
@(private = "file")
sweep_and_wait :: proc(t: ^testing.T, w: ^World) -> bool {
	elsewhere :: proc "c" (f: proc "c" (rawptr), _: rawptr) -> bool {
		waiting = f
		return true
	}
	for again := sl_idle(elsewhere); again >= 0 && waiting == nil; again = sl_idle(elsewhere) do next_share = 0
	if waiting == nil do return true
	defer waiting = nil
	for _ in 0 ..< 20 do step(w)
	testing.expect_value(t, sl_idle(elsewhere), -1) or_return // it waits for what the cleanup waits for
	waiting(nil)
	return true
}

@(test)
sweeps_find_just_what_nothing_reaches :: proc(t: ^testing.T) {
	use_types()
	log_dropped()
	found := 0
	for round in 0 ..< ROUNDS {
		w: World
		defer {
			delete(w.nodes)
			delete(w.held)
			delete(w.weak)
			free_all(context.temp_allocator)
		}
		clear(&dropped)
		before := objects_made - objects_freed
		for look in 0 ..< 8 {
			for _ in 0 ..< 60 do step(&w)
			if rand.int_max(3) == 0 && !sweep_and_wait(t, &w) do return
			sweep_all()
			if !testing.expectf(t, check(t, &w, before), "in round %d, look %d", round, look) do return
		}
		// With nothing held, only what's shared and holds itself is left, and what's immortal with what it holds.
		for number in w.held {
			w.nodes[number].hands -= 1
			release(w.nodes[number].node)
		}
		clear(&w.held)
		sweep_all()
		if !testing.expectf(t, check(t, &w, before), "at the end of round %d", round) do return
		for some in w.weak do release((^abi.Object)(some.slot))
		for a in w.nodes do found += int(a.state == .Garbage)
		// What's alive by the account goes by hand, each with nothing to let go of. So anything that's left after this was missed, and AddressSanitizer says so.
		for a in w.nodes do if a.state == .Alive {
			if .Immortal in a.marks do objects_freed -= 1 // it was counted when it was marked
			a.node.links, a.node.flags, a.node.refs = {}, {}, 1
			release(a.node)
		}
		testing.expect_value(t, objects_made - objects_freed, before)
		testing.expect_value(t, roots.count, 0)
	}
	testing.expectf(t, found > ROUNDS * 10, "only %d objects were on cycles, which is no test", found)
}

// What one root reaches is gone through whole, however much it is, and by what's on a list and not on the stack.
@(test)
a_ring_of_any_length_is_freed_at_once :: proc(t: ^testing.T) {
	use_types()
	log_dropped()
	COUNT :: 300_000
	first := new_node(.Changed)
	last := first
	for i in 1 ..< COUNT {
		node := new_node(i % 7 == 0 ? .Changed : .Fixed, i)
		last.links[0], last = node, node
	}
	last.links[0] = first
	sl_idle(nil)
	testing.expect_value(t, len(dropped), COUNT)
	testing.expect_value(t, objects_made - objects_freed, 0)
	sweep_all()
}

// A sweep that's too long for one go is done in shares. What's let go of between them isn't missed, and neither is a root that changes places with one that's
// gone.
@(test)
a_long_sweep_is_cut_up :: proc(t: ^testing.T) {
	use_types()
	log_dropped()
	pairs: [20_000]^Node
	for &pair, i in pairs {
		pair = new_node(.Changed, i)
		other := new_node(.Changed, i)
		pair.links[0], other.links[0] = other, pair
		retain(pair)
	}
	shares := 0
	for again := sl_idle(nil); again >= 0; again = sl_idle(nil) {
		next_share = 0
		for _ in 0 ..< 4000 do if at := rand.int_max(len(pairs)); pairs[at] != nil {
			release(pairs[at])
			pairs[at] = nil
		}
		shares += 1
	}
	testing.expectf(t, shares > 4, "it took %d shares", shares)
	for pair in pairs do if pair != nil do release(pair)
	sweep_all()
	testing.expect_value(t, len(dropped), 2 * len(pairs))
	testing.expect_value(t, objects_made - objects_freed, 0)
}
