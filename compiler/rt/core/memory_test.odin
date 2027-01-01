#+build !wasi
package core

import "base:runtime"
import "core:math/rand"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"

import "../abi"

@(test)
an_object_starts_out_clear_and_held_once :: proc(t: ^testing.T) {
	before := objects_made - objects_freed
	for size in uint(size_of(abi.Object)) ..= 400 {
		// Twice, as the second is the block of the first, which has been written all over.
		for _ in 0 ..< 2 {
			o := (^abi.Object)(sl_alloc_more(size, 24, nil))
			testing.expectf(t, uintptr(o) & 15 == 0, "%d bytes are at %p", size, o)
			testing.expectf(t, o.refs == 1 && o.flags == {} && o.drop == nil, "%d bytes start with %v", size, o^)
			rest := ([^]u8)(o)[size_of(abi.Object):size]
			testing.expectf(t, mem.check_zero(rest), "%d bytes start with %v", size, rest)
			slice.fill(([^]u8)(o)[size_of(abi.Object):size + 24], 0xa5)
			testing.expect_value(t, objects_made - objects_freed, before + 1)
			release(o)
			testing.expect_value(t, objects_made - objects_freed, before)
		}
	}
}

@(private = "file")
Holder :: struct {
	using object: abi.Object,
	holds:        [2]^Holder,
	number:       int,
}
@(private = "file", thread_local)
let_go_of: [dynamic]int

// A test starts with this, as the next one on its thread has the same variable, and another allocator.
@(private = "file", deferred_none = forget_let_go_of)
log_let_go_of :: proc() {
	let_go_of = make([dynamic]int)
}
@(private = "file")
forget_let_go_of :: proc() {
	delete(let_go_of)
	let_go_of = nil
}

@(private = "file")
drop_holder :: proc "c" (o: ^abi.Object) {
	context = runtime.default_context()
	holder := (^Holder)(o)
	append(&let_go_of, holder.number)
	for held in holder.holds do release(held)
}

@(private = "file")
holder :: proc(number: int, holds: [2]^Holder = {}) -> ^Holder {
	made := (^Holder)(sl_alloc(size_of(Holder), drop_holder))
	made.number, made.holds = number, holds
	return made
}

@(test)
freeing_goes_through_a_list_and_not_the_stack :: proc(t: ^testing.T) {
	log_let_go_of()
	before := objects_made - objects_freed
	// What an object held goes once its own `drop` is over, and the last that was let go of goes first.
	release(holder(0, {holder(1, {holder(2), holder(3)}), holder(4, {holder(5), nil})}))
	testing.expectf(t, slice.equal(let_go_of[:], []int{0, 4, 5, 1, 3, 2}), "%v", let_go_of)

	clear(&let_go_of)
	chain: ^Holder
	for i in 0 ..< 200_000 do chain = holder(i, {chain, nil})
	release(chain)
	testing.expect_value(t, len(let_go_of), 200_000)
	testing.expect_value(t, objects_made - objects_freed, before)
	testing.expect_value(t, sl_draining, false)
}

@(test)
only_what_others_can_see_is_counted_slowly :: proc(t: ^testing.T) {
	log_let_go_of()
	o := holder(1)
	o.flags = {.Immortal}
	for _ in 0 ..< 3 do retain(o)
	for _ in 0 ..< 9 do release(o)
	testing.expect_value(t, o.refs, 1)
	o.flags = {.Shared}
	retain(o)
	testing.expect_value(t, o.refs, 2)
	testing.expect(t, !unique(o))
	release(o)
	testing.expect_value(t, len(let_go_of), 0)
	release(o)
	testing.expect_value(t, len(let_go_of), 1)
}

@(test)
a_buffer_keeps_what_it_has_as_it_grows :: proc(t: ^testing.T) {
	buffers: [40][]u8
	for _ in 0 ..< 4000 {
		buffer := &buffers[rand.int_max(len(buffers))]
		if rand.int_max(3) == 0 {
			sl_buf_free(raw_data(buffer^))
			buffer^ = nil
			continue
		}
		had := len(buffer)
		buffer^ = ([^]u8)(sl_buf_grow(raw_data(buffer^), uint(had + 1 + rand.int_max(had + 40))))[:had + 1]
		first := had > 0 ? buffer[0] : u8(rand.uint32())
		buffer[had] = first + u8(had)
		for byte, i in buffer do if byte != first + u8(i) {
			testing.fail_now(t, "a buffer that grew lost some of what it had")
		}
	}
	for buffer in buffers do sl_buf_free(raw_data(buffer))
}

@(private = "file")
check_lists :: proc(t: ^testing.T) {
	for first, size_class in free_lists {
		length := u32(0)
		for block := first; block != nil; block = block.next do length += 1
		testing.expectf(t, length == free_counts[size_class], "a list of %d is said to be %d long", length, free_counts[size_class])
	}
}

// One thread makes what another lets go of, over and over, and each time the first is given the blocks that the second has too many of.
@(test)
blocks_come_back_from_another_thread :: proc(t: ^testing.T) {
	COUNT :: 40_000
	Shared :: struct {
		t:          ^testing.T,
		objects:    [COUNT]^abi.Object,
		full, done: sync.Sema,
	}
	shared := new(Shared)
	shared.t = t
	defer free(shared)
	sl_threads_began()
	testing.expect(t, sl_threads_many())
	other := thread.create_and_start_with_poly_data(shared, proc(shared: ^Shared) {
		for _ in 0 ..< 10 {
			sync.sema_wait(&shared.full)
			for o in shared.objects do release(o)
			sync.sema_post(&shared.done)
		}
		check_lists(shared.t)
	}, context) // the test's, as its logger is what a failure is counted by
	seen: map[^abi.Object]bool
	defer delete(seen)
	for _ in 0 ..< 10 {
		for &o in shared.objects {
			o = (^abi.Object)(sl_alloc(200, nil))
			seen[o] = true
		}
		sync.sema_post(&shared.full)
		sync.sema_wait(&shared.done)
	}
	thread.join(other)
	thread.destroy(other)
	check_lists(t)
	// Without that it would be ten times COUNT. A list keeps up to 16,384, and a batch is half of that.
	when !ADDRESS_SANITIZER do testing.expectf(t, len(seen) < 3 * COUNT, "%d blocks were used for %d objects at a time", len(seen), COUNT)
}
