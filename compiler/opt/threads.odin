package opt

import "core:sync"
import "core:thread"

// Work on a program's functions, on several threads.
//
// Each thread has memory of its own in `context.allocator`, which is emptied after each piece of work: see arena.odin. Nothing that's made of a program
// depends on how many threads there are, or on which of them did what.

// Runs `work(data, i, thread)` for each i below `count`, on this many threads, which are numbered from 0. A thread takes the next few when it's done with
// those it had.
//
// Where `work` goes wrong, that's what this gives, and always for the lowest i that does: a thread only stops at one of its own, and all that come before
// that one were given out earlier.
each :: proc(count, threads: int, data: ^$T, work: proc(data: ^T, i, thread: int) -> Problem) -> Problem {
	return each_of(count, threads, data, transmute(Work)work)
}

// What has to be done before what. Each of these waits for so many others, and what's from after[first[i]] up to after[first[i + 1]] waits for i. One can
// wait for another more than once, and none comes to wait for itself.
Order :: struct {
	waits, first, after: []u32,
}

// Runs `work(data, i, thread)` for each i in the order, once all that it waits for is done, on this many threads.
//
// Where `work` goes wrong, what waits for that is left out and the rest is still done. So what this gives then, which is for the lowest i, doesn't depend on
// the threads either.
each_after :: proc(order: Order, threads: int, data: ^$T, work: proc(data: ^T, i, thread: int) -> Problem) -> Problem {
	return each_after_of(order, threads, data, transmute(Work)work)
}

@(private = "file")
Work :: proc(data: rawptr, i, thread: int) -> Problem

// The first thing that went wrong on a thread. The text is the heap's, as the thread's own memory is gone when it's told.
@(private = "file")
Wrong :: struct {
	at:  int,
	why: string,
}

// What one of the threads is given.
@(private = "file")
Worker :: struct($Shared: typeid) {
	shared: ^Shared,
	thread: int,
	wrong:  Wrong,
}

// Runs `run` on this many threads, each with its own memory, and gives what went wrong for the lowest i. The caller is worker zero: a small program
// needs no new thread for each pass, and the queue is still drained if the system can't start another thread.
@(private = "file")
on_threads :: proc(count: int, shared: ^$Shared, run: proc(w: ^Worker(Shared), memory: ^Arena)) -> Problem {
	Given :: struct {
		worker: Worker(Shared),
		run:    proc(w: ^Worker(Shared), memory: ^Arena),
		started: ^thread.Thread,
	}
	work :: proc(g: ^Given) {
		memory: Arena
		defer arena_clear(&memory)
		context.allocator = arena_allocator(&memory)
		context.temp_allocator = context.allocator
		g.run(&g.worker, &memory)
	}
	given := make([]Given, count)
	defer delete(given)
	for &g, i in given {
		g.worker = {shared = shared, thread = i, wrong = {at = max(int)}}
		g.run = run
		if i != 0 do g.started = thread.create_and_start_with_poly_data(&g, work, context)
	}
	work(&given[0])
	first := given[0].worker.wrong
	for &g in given[1:] {
		if g.started == nil do continue
		thread.destroy(g.started) // joins before giving back the thread
		wrong := g.worker.wrong
		if wrong.at == max(int) do continue
		if wrong.at < first.at {
			if first.at != max(int) do delete(first.why, heap())
			first = wrong
		} else {
			delete(wrong.why, heap())
		}
	}
	if first.at == max(int) do return nil
	defer delete(first.why, heap())
	return clone_text(first.why, context.allocator)
}

@(private = "file")
each_of :: proc(count, threads: int, data: rawptr, work: Work) -> Problem {
	Shared :: struct {
		count, few: int,
		next:       int,
		data:       rawptr,
		work:       Work,
	}
	if count == 0 do return nil
	threads_used := clamp(threads, 1, count)
	shared := Shared{count = count, few = clamp(count / (threads_used * 16), 1, 64), data = data, work = work}
	return on_threads(threads_used, &shared, proc(w: ^Worker(Shared), memory: ^Arena) {
		s := w.shared
		for {
			from := sync.atomic_add_explicit(&s.next, s.few, .Relaxed)
			if from >= s.count do return
			for i in from ..< min(s.count, from + s.few) {
				if why, wrong := s.work(s.data, i, w.thread).?; wrong {
					w.wrong = {i, clone_text(why, heap())}
					return
				}
				arena_empty(memory)
			}
		}
	})
}

@(private = "file")
each_after_of :: proc(order: Order, threads: int, data: rawptr, work: Work) -> Problem {
	Shared :: struct {
		order:         Order,
		waits:         []u32,
		// What's from here on is under the lock: those that wait for nothing any more, the first of them that nobody has taken, and how many are being worked on.
		lock:          sync.Mutex,
		changed:       sync.Cond,
		ready:         [dynamic]int,
		next, running: int,
		data:          rawptr,
		work:          Work,
	}
	if len(order.waits) == 0 do return nil
	shared := Shared{order = order, waits = make([]u32, len(order.waits)), data = data, work = work}
	defer delete(shared.waits)
	shared.ready = make([dynamic]int, 0, len(order.waits)) // so it never grows, which a thread would do with memory of its own
	defer delete(shared.ready)
	for waits, i in order.waits {
		shared.waits[i] = waits
		if waits == 0 do append(&shared.ready, i)
	}
	problem := on_threads(clamp(threads, 1, len(order.waits)), &shared, proc(w: ^Worker(Shared), memory: ^Arena) {
		s := w.shared
		more: [dynamic]int // in the heap, as it's there from one piece of work to the next
		more.allocator = heap()
		defer delete(more)
		sync.lock(&s.lock)
		for {
			for s.next == len(s.ready) && s.running > 0 do sync.wait(&s.changed, &s.lock)
			if s.next == len(s.ready) do break
			i := s.ready[s.next]
			s.next += 1
			s.running += 1
			sync.unlock(&s.lock)
			clear(&more)
			if why, wrong := s.work(s.data, i, w.thread).?; wrong {
				if i < w.wrong.at {
					if w.wrong.at != max(int) do delete(w.wrong.why, heap())
					w.wrong = {i, clone_text(why, heap())}
				}
			} else {
				for after in s.order.after[s.order.first[i]:s.order.first[i + 1]] {
					if sync.atomic_sub_explicit(&s.waits[after], 1, .Acq_Rel) == 1 do append(&more, int(after))
				}
			}
			arena_empty(memory)
			sync.lock(&s.lock)
			s.running -= 1
			append(&s.ready, ..more[:])
			if len(more) > 1 || s.running == 0 do sync.broadcast(&s.changed) // of a single one this thread sees to itself
		}
		sync.unlock(&s.lock)
	})
	holds(problem != nil || len(shared.ready) == len(order.waits)) // or some wait for each other
	return problem
}
