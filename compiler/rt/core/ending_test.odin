#+build linux, darwin
package core

import "core:sync"
import "core:testing"
import "core:thread"

import "../abi"
import "../libc"

// What's called writes here, one letter each.
@(private = "file")
called: [dynamic; 8]u8
@(private = "file")
calls: int

@(private = "file")
a :: proc "c" () {append(&called, 'a')}
@(private = "file")
b :: proc "c" () {append(&called, 'b')}
@(private = "file")
c :: proc "c" () {append(&called, 'c')}
@(private = "file")
gives_two_more :: proc "c" () {
	append(&called, '+')
	sl_at_end(b)
	sl_at_end(c)
}

// One test, as what's given is the whole program's.
@(test)
what_c_gives_is_called_at_the_end :: proc(t: ^testing.T) {
	// The last first, and what's given meanwhile before those that are left.
	sl_at_end(a)
	sl_at_end(gives_two_more)
	sl_at_end(b)
	sl_out_end(false)
	testing.expect_value(t, string(called[:]), "b+cba")
	// Each once.
	sl_out_end(false)
	testing.expect_value(t, string(called[:]), "b+cba")

	// From several threads at once, all of them.
	THREADS :: 4
	EACH :: 100_000
	@(static)
	ready: sync.Barrier
	sync.barrier_init(&ready, THREADS)
	threads: [THREADS]^thread.Thread
	for &each in threads do each = thread.create_and_start(proc() {
		sync.barrier_wait(&ready)
		for _ in 0 ..< EACH do sl_at_end(proc "c" () {calls += 1})
	})
	for each in threads {
		thread.join(each)
		thread.destroy(each)
	}
	sl_out_end(false)
	testing.expect_value(t, calls, THREADS * EACH)

	// What C keeps until then isn't a leak, and what nobody releases is.
	testing.expect_value(t, code_of(proc "contextless" () {keep()}), 99)
	testing.expect_value(t, code_of(proc "contextless" () {
		keep()
		sl_at_end(proc "c" () {release(kept)})
	}), 0)
}

@(private = "file")
kept: ^abi.String

@(private = "file")
keep :: proc "contextless" () {
	text := "kept"
	kept = sl_string_copy(raw_data(text), i64(len(text)))
}

// What a program that does this ends with, as SLOPPY_CHECK_LEAKS has it. In a process of its own, as what's alive is counted for the whole one.
@(private = "file")
code_of :: proc(what: proc "contextless" ()) -> i32 {
	child := libc.fork()
	if child == 0 {
		libc.close(2) // where the leak is said
		objects_made, objects_freed = 0, 0
		libc.setenv("SLOPPY_CHECK_LEAKS", "1", true)
		what()
		libc._exit(sl_out_end(false))
	}
	status: i32
	libc.waitpid(child, &status, {})
	return libc.WIFEXITED(status) ? i32(libc.WEXITSTATUS(status)) : -1
}
