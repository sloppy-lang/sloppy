#+build !wasi
package core

import "../libc"

// Dying of a signal would otherwise say nothing, and a program with no one watching has only what it wrote down. AddressSanitizer has a handler of its own,
// which says more. WebAssembly has no signals: a trap there ends the module, and the host says why.
when !ADDRESS_SANITIZER {
	@(private = "file")
	handler_stack: [32 * 1024]u8 // as the program's own may be what ran out

	@(private = "file")
	main_stack_top: uintptr

	// What a fault can be below the top of the stack and still be recursion's: the system keeps at least this much free below a stack.
	@(private = "file")
	STACK_GAP :: 128 * 1024 * 1024

	@(private = "file", require, link_section = ".init_array" when ODIN_OS != .Darwin else "__DATA,__mod_init_func")
	at_start := report_fatal_signals

	@(private = "file")
	report_fatal_signals :: proc "c" () {
		here: int
		main_stack_top = uintptr(&here)
		stack := libc.stack_t {
			ss_sp   = &handler_stack,
			ss_size = len(handler_stack),
		}
		libc.sigaltstack(&stack, nil)
		action := libc.sigaction_t {
			sa_sigaction = fatal_signal,
			sa_flags     = {.SIGINFO, .ONSTACK, .RESETHAND},
		}
		libc.sigemptyset(&action.sa_mask)
		for signal in ([?]libc.Signal{.SIGSEGV, .SIGBUS, .SIGABRT}) do libc.sigaction(signal, &action, nil)
	}

	@(private = "file")
	fatal_signal :: proc "c" (signal: libc.Signal, info: ^libc.siginfo_t, registers: rawptr) {
		// One from another process is an order to go, and nothing to report.
		if signal == .SIGABRT || i32(info.si_code.any) > 0 {
			at := uintptr(info.si_addr)
			say("sloppy: ")
			switch {
			case signal == .SIGABRT:
				say("the program stopped: it ran out of memory, or the runtime couldn't go on")
			case at < main_stack_top && main_stack_top - at < STACK_GAP:
				say("stack overflow: too much recursion")
				// Recursion is the program's own mistake, as a panic is, and a core dump of it would only be stack.
				when ODIN_OS == .Linux {
					PR_SET_DUMPABLE :: 4
					libc.prctl(PR_SET_DUMPABLE, 0, 0, 0, 0)
				} else {
					none: libc.rlimit
					libc.setrlimit(.CORE, &none)
				}
			case:
				say("the program touched memory it doesn't have, which is a bug in the runtime or in C it calls")
			}
			if sl_where != nil do say(", and the last built-in function was called at ", text_in(sl_where))
			say("\n")
		}
		// SA_RESETHAND has put back the default by now, so sending it again ends the program. Returning from one that something else sent wouldn't.
		libc.raise(signal)
	}
} else {
	_ :: libc
}
