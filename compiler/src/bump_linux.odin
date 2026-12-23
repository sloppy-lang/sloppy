package sloppy

import "base:runtime"
import "core:mem"
import "core:os"
import "core:sync"
import "core:sys/linux"
import "core:sys/posix"
import "core:thread"

// Large maps and arrays can leave almost their own size behind as they grow.
// Give back only whole pages inside an abandoned allocation, keeping the
// address range reserved. Small buffers aren't worth a system call.
discard_pages :: proc(p: rawptr, size: int) {
	if size < 64 * mem.Kilobyte do return
	mask := uintptr(mem.PAGE_SIZE - 1)
	first := (uintptr(p) + mask) &~ mask
	end := (uintptr(p) + uintptr(size)) &~ mask
	if end > first do _ = linux.madvise(rawptr(first), uint(end - first), .DONTNEED)
}

// The first write to a page waits for the system to find one and clear it. An arena never comes back to a page, so on a large app that was a sixth of
// a `check`. A thread of its own asks for them instead, this far past what's been handed out: enough for it to stay in front, and near enough that
// a page is still in the cache when it's written.
//
// Nothing waits for it. It allocates nothing and holds no lock, so any thread can fork at any time, and the copy goes on without one. So does a run
// with one processor, or on a system that can't be asked, as Linux before 5.14. There a write waits for its page, as it would without this.
PAGES_AHEAD :: 2 * mem.Megabyte

// Called as `b` hands out what ends at `end`, so its helper asks for the pages after that.
ask_ahead :: proc(b: ^Bump, end: int) {
	WORTH_A_THREAD :: mem.Megabyte // most commands are over before this, and a `check` isn't
	STEP :: PAGES_AHEAD / 4 // how much is handed out before the helper's told again
	if b.helper == nil {
		if end < WORTH_A_THREAD {
			b.ready = WORTH_A_THREAD
			return
		}
		b.helper = start_page_helper()
		b.ahead = b.helper != nil
		if !b.ahead do return
	}
	b.ready = min(len(b.block), end + STEP)
	wanted := uintptr(raw_data(b.block)) + uintptr(min(len(b.block), end + PAGES_AHEAD))
	sync.atomic_store(&b.helper.wanted, wanted &~ uintptr(mem.PAGE_SIZE - 1))
	sync.sema_post(&b.helper.wake)
}

@(private = "file")
start_page_helper :: proc() -> ^Page_Helper {
	when .Thread in ODIN_SANITIZER_FLAGS do return nil // it stops a copy of more than one thread that starts another
	if os.get_processor_core_count() < 2 do return nil
	context.allocator = runtime.heap_allocator() // as the arena is in the middle of handing something out
	// A signal is for the threads that know what to do with one.
	all, mask: posix.sigset_t
	posix.sigfillset(&all)
	posix.sigprocmask(.SETMASK, &all, &mask)
	defer posix.sigprocmask(.SETMASK, &mask, nil)
	h := new(Page_Helper)
	if thread.create_and_start_with_poly_data(h, ask_for_pages) != nil do return h
	free(h)
	return nil
}

// The helper: asks up to what's wanted, each time it's told. Ends if the system refuses, and then what it's told goes unheard.
ask_for_pages :: proc(h: ^Page_Helper) {
	AT_A_TIME :: 256 * mem.Kilobyte // a fork waits until one of these is over
	asked: uintptr
	for {
		sync.sema_wait(&h.wake)
		for {
			wanted := sync.atomic_load(&h.wanted)
			// The arena went on to another block, or got in front.
			if asked > wanted || asked < wanted - PAGES_AHEAD do asked = wanted - PAGES_AHEAD
			if asked == wanted do break
			size := min(wanted - asked, AT_A_TIME)
			if linux.madvise(rawptr(asked), uint(size), .POPULATE_WRITE) != nil do return
			asked += size
		}
	}
}
