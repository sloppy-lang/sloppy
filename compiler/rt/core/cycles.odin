package core

import "../abi"
import "../libc"

// Cycles, by trial deletion: Bacon and Rajan's synchronous collector, started from the registered roots. Marking gray takes away every reference from inside
// what the roots reach, and scanning finds what's left at zero: nothing outside holds it, so it's garbage. Anything else turns black again, with its counts put
// back. The colours are in `flags` only while this runs, and nothing else runs meanwhile.
//
// What isn't in the table is never visited: it can't be on a cycle. Nor is anything immortal, which is never freed. A reference from either, or from a stack, a
// channel or C, counts as one from outside, which can only keep something alive. A lent pointer isn't counted, but whoever lent it holds a counted reference
// for as long as it's lent, from a stack or from an object held the same way, so what a parked task has lent is never found to be garbage. That makes it safe
// to run while the scheduler waits, with every task parked partway through.
//
// Each thread has its own of everything but the table, as what's visited stays on the thread that made it.
@(private = "file")
cycle_types: []^abi.Cycle_Type

@(private)
Root :: struct {
	object: ^abi.Object,
	swept:  u32, // the last sweep that marked it, or 0
}

@(private, thread_local = "localexec")
roots: Pile(Root)
@(private = "file", thread_local = "localexec")
next_root: int // where the sweep goes on
@(private = "file", thread_local = "localexec")
sweep: u32

@(private, thread_local = "localexec")
to_visit, to_blacken: Pile(^abi.Object) // what's waiting to be gone through. Objects can hold each other in a chain of any length, and a task's stack is small
@(private, thread_local = "localexec")
marked: Pile(^abi.Object) // the roots that marking started at
@(private, thread_local = "localexec")
garbage: Pile(^abi.Object)

// A program with something that can be on a cycle calls this as it starts, and no other links any of this.
@(export)
sl_cycles_use :: proc "c" (types: [^]abi.Cycle_Type, count: i32) {
	cycle_types = index_by_drop(types[:count])
	sl_idle_hook = sweep_when_idle
	sl_audit_hook = report_cycles
}

// What says what an object holds that could be on a cycle with it, or nil if it can't be on one. What's shared with another thread can't be gone through like
// this, so it counts as held from outside: an `Atom` that's on a cycle and has crossed is never collected.
@(private = "file")
cycle_type :: proc "contextless" (o: ^abi.Object) -> ^abi.Cycle_Type {
	if o == nil || o.drop == nil || o.flags & {.Immortal, .Shared} != {} do return nil
	return type_by_drop(cycle_types, o.drop)
}

// An object's place among the roots, which its type keeps right after the header, so that taking it out is a swap with the last. One that was never registered
// has 0.
@(private = "file")
place :: #force_inline proc "contextless" (o: ^abi.Object) -> ^int {
	return (^int)(([^]u8)(o)[size_of(abi.Object):])
}

@(private = "file")
is_root :: #force_inline proc "contextless" (o: ^abi.Object) -> bool {
	at := place(o)^
	return uint(at) < uint(roots.count) && roots.items[at].object == o
}

@(export)
sl_cycle_root :: proc "c" (o: ^abi.Object) -> rawptr {
	place(o)^ = roots.count
	push(&roots, Root{o, 0})
	return o
}

@(export)
sl_cycle_forget :: proc "c" (o: ^abi.Object) {
	if !is_root(o) do return
	at, last := place(o)^, pop(&roots)
	roots.items[at] = last
	place(last.object)^ = at
	if roots.room > 4096 && roots.count * 4 < roots.room do resize(&roots, roots.room / 2)
}

// Marks from the roots that are next until about `most` objects have been visited, and leaves what's garbage white. A root already reached from another this
// sweep is skipped, so connected objects are marked once a sweep however many roots they have. The first root goes however much it reaches, so a large cycle is
// still collected: a share is `most` objects or what one root reaches, whichever is more.
@(private = "file")
mark :: proc "contextless" (most: int) {
	marked.count = 0
	for visited := 0; next_root < roots.count; next_root += 1 {
		root := roots.items[next_root]
		if root.swept == sweep || cycle_type(root.object) == nil do continue
		if visited >= most do break
		visited += make_gray(root.object)
		push(&marked, root.object)
	}
	for root in all(marked) do scan(root)
}

@(private = "file")
make_gray :: proc "contextless" (root: ^abi.Object) -> (visited: int) {
	root.flags += {.Gray}
	push(&to_visit, root)
	for to_visit.count > 0 {
		o := pop(&to_visit)
		type := cycle_type(o)
		if type.root && is_root(o) do roots.items[place(o)^].swept = sweep
		type.trace(o, visit_gray)
		visited += 1
	}
	return
}

@(private = "file")
visit_gray :: proc "c" (child: ^abi.Object, _: cstring) {
	if cycle_type(child) == nil do return
	// Each reference a `trace` reports is one that's counted, so one more than the count is a `trace` that disagrees with its `drop`.
	invariant(child.refs > 0)
	child.refs -= 1
	if .Gray in child.flags do return
	child.flags += {.Gray}
	push(&to_visit, child)
}

@(private = "file")
scan :: proc "contextless" (root: ^abi.Object) {
	push(&to_visit, root)
	for to_visit.count > 0 {
		o := pop(&to_visit)
		if .Gray not_in o.flags do continue
		if o.refs > 0 {
			make_black(o)
		} else {
			o.flags = o.flags - {.Gray} + {.White}
			cycle_type(o).trace(o, visit_scan)
		}
	}
}

@(private = "file")
visit_scan :: proc "c" (child: ^abi.Object, _: cstring) {
	if cycle_type(child) != nil do push(&to_visit, child)
}

// Puts back the counts of everything gray or white that this reaches, as it's held from outside.
@(private = "file")
make_black :: proc "contextless" (held: ^abi.Object) {
	held.flags -= {.Gray, .White}
	push(&to_blacken, held)
	for to_blacken.count > 0 {
		o := pop(&to_blacken)
		cycle_type(o).trace(o, visit_black)
	}
}

@(private = "file")
visit_black :: proc "c" (child: ^abi.Object, _: cstring) {
	if cycle_type(child) == nil do return
	child.refs += 1
	if child.flags & {.Gray, .White} == {} do return
	child.flags -= {.Gray, .White}
	push(&to_blacken, child)
}

// Moves what's white to `garbage`, which nothing can reach from here on.
@(private = "file")
take_garbage :: proc "contextless" () {
	for root in all(marked) {
		if .White not_in root.flags do continue
		take_white(root)
		for to_visit.count > 0 {
			o := pop(&to_visit)
			cycle_type(o).trace(o, visit_white)
		}
	}
	// Each is held only by the others, so each is kept while they all let go of what they hold.
	for o in all(garbage) {
		empty_weaks(o)
		o.refs = 1 << 30
	}
}

@(private = "file")
take_white :: proc "contextless" (o: ^abi.Object) {
	// Nothing released it, so this is the only place that says it may go: nothing outside holds it, and it isn't something trial deletion never visits.
	invariant(o.refs == 0 && o.flags & {.Immortal, .Shared, .Gray} == {} && o.size_class < 16)
	o.flags -= {.White}
	push(&to_visit, o)
	push(&garbage, o)
}

// Puts back the count for a reference from garbage. `drop` lets go of it like any other, and what it refers to may still be in use.
@(private = "file")
visit_white :: proc "c" (child: ^abi.Object, _: cstring) {
	if cycle_type(child) == nil do return
	if .White in child.flags do take_white(child)
	child.refs += 1
}

// Something a package's C cleans up can wait here, and other tasks run meanwhile. `garbage` isn't empty until it's all done, and no sweep starts before that:
// it would follow references to what's already been freed.
@(private = "file")
free_garbage :: proc "c" (_: rawptr) {
	for o in all(garbage) do o.drop(o)
	for o in all(garbage) do free_block(o, uint(o.size_class))
	garbage.count = 0
}

// When the program has nothing to do, a share of the roots is swept. Once a sweep has been round them all, another starts only if something's been made or
// freed since it began. Each share is about SHARE objects, well under a millisecond, and the next waits 50 times as long as that one took, so this is at most
// 2% of the time, not counting what freeing the garbage takes. An unfinished sweep says how long until it wants to go on, so a program about to wait for good
// is woken for it.
@(private = "file")
SHARE :: #config(CYCLE_SHARE, 10000) // a test has smaller ones
@(private = "file", thread_local = "localexec")
sweeping: bool
@(private = "file", thread_local = "localexec")
sweep_began, last_swept: u64 // by how many objects had been made and freed: when this sweep began, and when the last finished one did
@(private, thread_local = "localexec")
next_share: i64 // when, by `now_ns`

@(private = "file")
sweep_when_idle :: proc "c" (elsewhere: abi.Run_Elsewhere) -> (again: i64) {
	if garbage.count > 0 do return -1 // a cleanup is waiting for something, which is what the program waits for too
	if !sweeping {
		sweep_began = objects_made + objects_freed
		if sweep_began == last_swept || roots.count == 0 do return -1
		sweeping = true
		next_root = 0
		sweep += 1
	}
	now := now_ns()
	if now >= next_share {
		mark(SHARE)
		take_garbage()
		handed_on := garbage.count > 0 && elsewhere != nil && elsewhere(free_garbage, nil)
		if !handed_on do free_garbage(nil)
		if next_root >= roots.count {
			sweeping = false
			last_swept = sweep_began
		}
		began := now
		now = now_ns()
		next_share = now + 50 * (now - began)
		if handed_on do return 0
		// What it freed is something that happened, so there's one more sweep to see that nothing else came of it.
		if !sweeping && objects_made + objects_freed == last_swept do return -1
	}
	return (next_share - now) / 1_000_000 + 1
}

// At the end, under SLOPPY_CHECK_LEAKS: everything's gone through, however much that is, and each cycle that's garbage is said once, by its types and fields.
@(private = "file")
report_cycles :: proc "c" () {
	if garbage.count > 0 do return // the program ended while a cleanup waited, and what's half freed can't be gone through
	next_root = 0
	sweep += 1
	mark(max(int))

	said: [20]abi.Builder
	count, searches := 0, 1000
	for root in all(roots) {
		if .White not_in root.object.flags do continue
		if searches == 0 || count == len(said) do break
		searches -= 1
		if !find_cycle(root.object) do continue
		cycle := &said[count]
		sl_b_init(cycle)
		describe_cycle(cycle)
		again := false
		for &other in said[:count] do again ||= string(other.bytes[:other.len]) == string(cycle.bytes[:cycle.len])
		if again {
			sl_b_free(cycle)
			continue
		}
		libc.fprintf(libc.stderr, "leaked cycle: %.*s\n", i32(cycle.len), cycle.bytes)
		count += 1
	}
	for &cycle in said[:count] do sl_b_free(&cycle)
}

// A search from a white root for a way back to it, by breadth, so that the cycle it finds is a short one.
@(private = "file")
Step :: struct {
	object: ^abi.Object,
	from:   int, // the step that reached it
	label:  cstring, // what the object there calls it
}
@(private = "file")
steps: Pile(Step)
@(private = "file")
step: int // the one that's being looked in, which once it's over is the one that leads back to the root
@(private = "file")
way_back: cstring // what that one calls the root, or nil while there's none

@(private = "file")
find_cycle :: proc "contextless" (root: ^abi.Object) -> bool {
	steps.count, way_back = 0, nil
	push(&steps, Step{object = root})
	for step = 0; step < steps.count; step += 1 {
		o := steps.items[step].object
		cycle_type(o).trace(o, visit_step)
		if way_back != nil do break
	}
	for reached in all(steps) do reached.object.flags += {.White}
	return way_back != nil
}

@(private = "file")
visit_step :: proc "c" (child: ^abi.Object, label: cstring) {
	if way_back != nil || cycle_type(child) == nil || .White not_in child.flags do return
	if child == steps.items[0].object {
		way_back = label
		return
	}
	child.flags -= {.White} // so it's only reached once
	push(&steps, Step{child, step, label})
}

@(private = "file")
describe_cycle :: proc "contextless" (b: ^abi.Builder) {
	path: [64]int // from the end back towards the root, so a long cycle is said without its start
	length := 0
	for at := step;; at = steps.items[at].from {
		path[length] = at
		length += 1
		if at == 0 || length == len(path) do break
	}
	#reverse for at, i in path[:length] {
		name := cycle_type(steps.items[at].object).name
		next := i == 0 ? way_back : steps.items[path[i - 1]].label
		if libc.strlen(name) == 0 && libc.strlen(next) == 0 do continue
		if b.len > 0 do sl_b_text(b, " -> ")
		sl_b_text(b, name)
		sl_b_text(b, next)
	}
}
