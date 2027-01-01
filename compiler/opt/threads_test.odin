#+build !wasi
package opt

import "core:fmt"
import "core:sync"
import "core:testing"

@(private = "file")
Counted :: struct {
	times:    [1000]int,
	finished: [1000]bool,
	order:    Order,
	early:    int, // how many were begun before all that they wait for was done
	wrong:    bit_set[0 ..< 64],
}

@(test)
each_does_all_of_it_once :: proc(t: ^testing.T) {
	for threads in ([]int{1, 2, 5, 16}) {
		for count in ([]int{0, 1, 7, 1000}) {
			c: Counted
			problem := each(count, threads, &c, proc(c: ^Counted, i, thread: int) -> Problem {
				_ = make([]u8, 5000) // which is gone once this is done
				sync.atomic_add(&c.times[i], 1)
				return nil
			})
			testing.expect_value(t, problem, nil)
			for times, i in c.times do testing.expect_value(t, times, i < count ? 1 : 0)
		}
	}
}

@(test)
each_gives_what_went_wrong_first :: proc(t: ^testing.T) {
	for threads in ([]int{1, 3, 8}) {
		c := Counted{wrong = {3, 17, 40, 63}}
		problem := each(1000, threads, &c, proc(c: ^Counted, i, thread: int) -> Problem {
			return i < 64 && i in c.wrong ? fmt.tprintf("%d is wrong", i) : nil
		})
		testing.expect_value(t, problem, "3 is wrong")
		if why, is := problem.?; is do delete(why)
	}
}

// Each waits for its half and for the one 3 before it.
@(private = "file")
halves :: proc(count: int) -> Order {
	order := Order{make([]u32, count), make([]u32, count + 1), nil}
	waits_for :: proc(i, j: int) -> bool {return (j == i / 2 || j == i - 3) && j != i && j >= 0}
	after := make([dynamic]u32)
	for i in 0 ..< count {
		order.first[i] = u32(len(after))
		for j in i + 1 ..< count {
			if waits_for(j, i) {
				append(&after, u32(j))
				order.waits[j] += 1
			}
		}
	}
	order.first[count] = u32(len(after))
	order.after = after[:]
	return order
}

@(test)
what_waits_comes_after :: proc(t: ^testing.T) {
	memory: Arena
	defer arena_clear(&memory)
	context.allocator = arena_allocator(&memory)
	for threads in ([]int{1, 2, 7}) {
		c := Counted{order = halves(1000)}
		work :: proc(c: ^Counted, i, thread: int) -> Problem {
			for j in ([]int{i / 2, i - 3}) do if j >= 0 && j != i && !sync.atomic_load(&c.finished[j]) do sync.atomic_add(&c.early, 1)
			sync.atomic_add(&c.times[i], 1)
			if i < 64 && i in c.wrong do return fmt.tprintf("%d is wrong", i)
			sync.atomic_store(&c.finished[i], true)
			return nil
		}
		testing.expect_value(t, each_after(c.order, threads, &c, work), nil)
		testing.expect_value(t, c.early, 0)
		for times in c.times do testing.expect_value(t, times, 1)

		// What waits for one that went wrong is left out, and the rest is done.
		c = {order = c.order, wrong = {20, 21}}
		testing.expect_value(t, each_after(c.order, threads, &c, work), "20 is wrong")
		testing.expect_value(t, c.early, 0)
		testing.expect_value(t, c.times[19], 1)
		testing.expect_value(t, c.times[40], 0)
	}
}

@(test)
reserving_a_batch_and_growing_a_list :: proc(t: ^testing.T) {
	a: Arena
	defer arena_clear(&a)
	list: List(int)
	reserve_list(&a, &list, 5)
	for i in 0 ..< 5 do push(&a, &list, i)
	old := list
	reserve_list(&a, &list, 6)
	testing.expect_value(t, list.room, 6)
	testing.expect_value(t, len(list.items), 5)
	list.items[0] = 10
	testing.expect_value(t, old.items[0], 0)
	for i in 5 ..< 100 do push(&a, &list, i)
	for i in 1 ..< 100 do testing.expect_value(t, list.items[i], i)
	testing.expect(t, list.room > 100)
}

@(test)
an_arena_gives_what_was_asked_for :: proc(t: ^testing.T) {
	a: Arena
	defer arena_clear(&a)
	for round in 0 ..< 3 {
		words := arena_make(&a, u64, 1000)
		for w in words do testing.expect_value(t, w, 0)
		for &w, i in words do w = u64(i)
		large := arena_make(&a, u8, 3 << 20)
		large[len(large) - 1] = 1
		text := arena_text(&a, "a text")
		list: List(int)
		for i in 0 ..< 100 do push(&a, &list, i)
		for i, at in list.items do testing.expect_value(t, i, at)
		more := make([dynamic]int, arena_allocator(&a))
		for i in 0 ..< 100 do append(&more, i)
		for i, at in more do testing.expect_value(t, i, at)
		for w, i in words do testing.expect_value(t, w, u64(i))
		testing.expect_value(t, text, "a text")
		testing.expect_value(t, last(list)^, 99)
		if round == 1 do arena_empty(&a)
	}
}
