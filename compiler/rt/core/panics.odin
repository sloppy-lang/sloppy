package core

import "../abi"
import "../libc"

// Where the program called a built-in function, for its panic's message. It says so right before the call, and user code says nothing as it goes, as that would
// cost every call. So it's also the nearest to where it was that a fatal signal can name. Nil on a thread that hasn't called one yet.
//
// Every program has it, so it's in `.tdata`, with the thread-locals that don't start as 0. Where there are none of those, and one is aligned to more than what
// follows them all, as a program's own C can have it, lld leaves a page in the file: 4 KB on x86-64, and 64 KB on ARM64.
when ODIN_OS == .Linux {
	@(require, thread_local = "initialexec", link_name = "sl_where", link_section = ".tdata.sl_where")
	sl_where: cstring
} else {
	@(require, thread_local = "initialexec", link_name = "sl_where")
	sl_where: cstring
}

// A program with tasks sets this as it starts. There a failed check has to unwind like any other panic: it returns, and generated code checks right after. So
// what calls it returns something harmless then, and doesn't rely on never returning. It's a pointer so a program without tasks doesn't link what it calls.
@(export)
sl_panic_soft_hook: proc "c" (place, why: cstring)

// The same for a frame loop that shares the scheduler's thread: set by a program with tasks, and nil in one without.
@(export)
sl_frame_tasks_hook: proc "c" (wait_ms: i64, due_ms: ^i64, reactor: ^i32) -> i32

// For a library that buffers, which otherwise only hears about the end through `atexit`: what to call before an `_exit`, and the handler it may have put on
// SIGTERM and SIGINT. Anything else that wants those signals may replace that handler.
@(export)
sl_before_quick_exit: proc "c" ()
@(export)
sl_flushing_signal_handler: proc "c" (signal: i32)

// Set by `import std/term` while it has the terminal: a handler that puts the terminal back, then passes the signal on. What would take SIGTERM or SIGINT asks
// this first, and if it says true, `next` is where the signal goes on to, from then on. Without `always`, only in place of SIG_DFL or the flushing handler.
@(export)
sl_signal_passer: proc "c" (signal: i32, next: proc "c" (i32), always: bool) -> bool

// Ends the program, with what's printed already first.
@(export)
sl_exit :: proc "c" (code: i64) -> ! {
	libc.fflush(libc.stdout)
	libc.exit(i32(code))
}

@(export, cold)
sl_panic :: proc "c" (place, why: cstring) -> ! {
	panic_end(place, text_in(why))
}

@(export, cold)
sl_panic_string :: proc "c" (place: cstring, why: ^abi.String) -> ! {
	panic_end(place, text_of(why))
}

@(private = "file")
panic_end :: proc "contextless" (place: cstring, why: string) -> ! {
	libc.fflush(libc.stdout)
	libc.fprintf(libc.stderr, "%s: panic: %.*s\n", place_said(place), i32(len(why)), raw_data(why))
	if sl_starting != nil do libc.fprintf(libc.stderr, "while starting `%s`, before `main`\n", sl_starting)
	sl_print_trace()
	libc.exit(101)
}

// The message is written without stdio, as nothing about the program's state can be trusted by now. It ends as a panic that nothing can unwind does: no
// `defer`s, 101.
@(export, cold)
sl_invariant_failed :: proc "c" (what: cstring) -> ! {
	libc.fflush(libc.stdout)
	say("sloppy: the runtime's own state is wrong, which is a bug in it or in C it was linked with, at ", text_in(what), "\n")
	if sl_before_quick_exit != nil do sl_before_quick_exit()
	libc._exit(101)
}

// Straight to stderr, for where the program may be dying: without stdio, and without memory.
@(private)
say :: proc "contextless" (parts: ..string) {
	for part in parts do libc.write(2, raw_data(part), len(part))
}

// What `main` failed with.
@(export)
sl_out_failed :: proc "c" (why: ^abi.String) {
	libc.fflush(libc.stdout)
	libc.fprintf(libc.stderr, "error: %.*s\n", i32(why.len), why.bytes)
	release(why)
}

// The program's exit code. With SLOPPY_CHECK_LEAKS set, what's still alive is a failure of its own.
@(export)
sl_out_end :: proc "c" (panicked: bool) -> i32 {
	call_endings()
	libc.fflush(libc.stdout)
	if libc.getenv("SLOPPY_CHECK_LEAKS") != nil && sl_live_objects() != 0 {
		sl_report_leaks()
		return 99
	}
	return 101 if panicked else 0
}
