package tasks

import "../core"
import "../libc"

// The stacks that tasks run on, with a guard below each, and what's said when one runs into it.

// Reserved up front and committed as touched, so an idle task costs about 4 KiB whatever this says; this much is only address space. It's enough for recursion
// about 3,400 calls deep in a debug build and 13,000 in a release. SLOPPY_STACK_KB changes it.
//
// WebAssembly's memory only grows, so there it's allocated in full, and without a guard.
@(private = "file")
STACK_KB :: 256 when WASI else 1024
@(private)
GUARD :: 0 when WASI else 64 * 1024 // big enough that an ordinary frame can't jump over it, and a bigger one is touched page by page as it's made

// A stack and a fault handler for this thread, before its first task.
@(private)
signals_init :: proc "contextless" () {
	if scheduler.signals_ready do return
	scheduler.signals_ready = true
	asked := libc.getenv("SLOPPY_STACK_KB")
	kb := asked != nil ? uint(libc.strtoul(asked, nil, 10)) : 0
	scheduler.stack_size = (kb >= 16 ? kb : STACK_KB) * 1024 + GUARD
	when !WASI do catch_overflow()
}

// How much address space a task takes.
@(export)
sl_task_stack_size :: proc "c" () -> uint {
	signals_init()
	return scheduler.stack_size
}

// What a task can use of a stack: all but its guard.
@(private)
usable :: proc "contextless" (stack: [^]u8) -> []u8 {
	return stack[GUARD:scheduler.stack_size]
}

// nil if there's no memory for one.
@(private)
stack_get :: proc "contextless" () -> [^]u8 {
	if scheduler.free_stack_count > 0 {
		scheduler.free_stack_count -= 1
		left := scheduler.free_stack_count
		scheduler.free_stacks_low = min(scheduler.free_stacks_low, left)
		scheduler.free_stacks_clean = min(scheduler.free_stacks_clean, left)
		stack := scheduler.free_stacks[left]
		// The last task may have left redzones behind, if it ended in the middle of a frame.
		when core.ADDRESS_SANITIZER do __asan_unpoison_memory_region(raw_data(usable(stack)), len(usable(stack)))
		return stack
	}
	return stack_map(scheduler.stack_size)
}

@(private)
stack_put :: proc "contextless" (stack: [^]u8) {
	if scheduler.free_stack_count < STACKS_KEPT {
		scheduler.free_stacks[scheduler.free_stack_count] = stack
		scheduler.free_stack_count += 1
	} else {
		stack_unmap(stack, scheduler.stack_size)
	}
}

when WASI {
	@(private = "file")
	stack_map :: proc "contextless" (size: uint) -> [^]u8 {
		return ([^]u8)(libc.aligned_alloc(16, size))
	}

	@(private = "file")
	stack_unmap :: proc "contextless" (stack: [^]u8, size: uint) {
		libc.free(stack)
	}

	@(private)
	stacks_idle :: proc "contextless" (now: u64) -> i64 {
		return -1
	}
} else {
	@(private = "file")
	stack_map :: proc "contextless" (size: uint) -> [^]u8 {
		stack := ([^]u8)(libc.mmap(nil, size, {.READ, .WRITE}, {.PRIVATE, .ANONYMOUS, .NORESERVE} + libc.MAP_STACK))
		if rawptr(stack) == libc.MAP_FAILED do return nil
		if libc.mprotect(stack, GUARD, libc.PROT_NONE) != .OK {
			libc.munmap(stack, size)
			return nil
		}
		return stack
	}

	@(private = "file")
	stack_unmap :: proc "contextless" (stack: [^]u8, size: uint) {
		libc.munmap(stack, size)
	}

	@(private = "file")
	TRIM_EVERY :: 1000 * MILLISECOND

	// A kept stack keeps the pages its last task touched, 8 KiB or more each, and a server that once had a thousand connections kept 8 MiB of them for good. So
	// a stack that's gone a second without being taken again gives its pages back, and keeps its mapping, which costs nothing. It's looked at only when there's
	// nothing to run, and a stack that's taken and put back within the second is left alone, so a server that keeps opening connections doesn't fault its
	// stacks in again each time. Returns how long until it wants another look, in ms, or -1 if every kept stack is clean.
	@(private)
	stacks_idle :: proc "contextless" (now: u64) -> i64 {
		when core.SIM do if sim.on do return -1 // its clock only moves for what a test's own tasks wait for
		if scheduler.free_stack_count <= scheduler.free_stacks_clean {
			scheduler.stacks_looked_at = 0
			return -1
		}
		if scheduler.stacks_looked_at != 0 {
			since := now - scheduler.stacks_looked_at
			if since < TRIM_EVERY do return i64((TRIM_EVERY - since) / MILLISECOND + 1)
			if scheduler.free_stacks_low > scheduler.free_stacks_clean {
				for stack in scheduler.free_stacks[scheduler.free_stacks_clean:scheduler.free_stacks_low] {
					libc.madvise(raw_data(usable(stack)), len(usable(stack)), libc.MADV_DONTNEED)
				}
				scheduler.free_stacks_clean = scheduler.free_stacks_low
			}
			if scheduler.free_stack_count <= scheduler.free_stacks_clean {
				scheduler.free_stacks_low = scheduler.free_stack_count
				scheduler.stacks_looked_at = 0
				return -1
			}
		}
		scheduler.stacks_looked_at = now
		scheduler.free_stacks_low = scheduler.free_stack_count
		return i64(TRIM_EVERY / MILLISECOND)
	}

	@(private = "file")
	before_segv, before_bus: libc.sigaction_t
	@(private = "file")
	first_signal_stack: [64 * 1024]u8 // the first thread's, and a worker has one of its own
	@(private = "file")
	overflow_caught: bool

	@(private = "file")
	catch_overflow :: proc "contextless" () {
		// A fault comes on the thread that caused it, so each needs somewhere to run the handler when its stack is what overflowed.
		scheduler.signal_stack = core.sl_worker_thread ? ([^]u8)(libc.malloc(len(first_signal_stack))) : raw_data(first_signal_stack[:])
		if scheduler.signal_stack == nil do libc.abort()
		other := libc.stack_t{ss_sp = scheduler.signal_stack, ss_size = len(first_signal_stack)}
		libc.sigaltstack(&other, nil)
		if overflow_caught do return // workers only start from a thread that's already been through here
		overflow_caught = true
		action := libc.sigaction_t{sa_sigaction = on_fault, sa_flags = {.SIGINFO, .ONSTACK}}
		libc.sigemptyset(&action.sa_mask)
		libc.sigaction(.SIGSEGV, &action, &before_segv)
		libc.sigaction(.SIGBUS, &action, &before_bus)
	}

	// Overflowing a task's stack lands in its guard. Anything else goes back to whoever handled it before: ASan, or the default.
	@(private = "file")
	on_fault :: proc "c" (sig: libc.Signal, info: ^libc.siginfo_t, _: rawptr) {
		at := uintptr(info.si_addr)
		if t := current_task; t != nil && t.stack != nil && at >= uintptr(t.stack) && at < uintptr(t.stack) + GUARD {
			libc.fflush(libc.stdout)
			text: [200]u8
			n := libc.snprintf(
				raw_data(text[:]),
				len(text),
				"sloppy: stack overflow in a task, which has %zu KiB of stack. Too much recursion? SLOPPY_STACK_KB sets the size.\n",
				(scheduler.stack_size - GUARD) / 1024,
			)
			libc.write(libc.STDERR_FILENO, raw_data(text[:]), uint(n))
			libc._exit(101)
		}
		libc.sigaction(sig, sig == .SIGSEGV ? &before_segv : &before_bus, nil)
	}

	@(private)
	switch_stacks :: #force_inline proc "contextless" (save: ^rawptr, to: rawptr) {
		(proc "c" (save: ^rawptr, to: rawptr))(rawptr(sl_switch_stacks))(save, to)
	}

	// Has the first switch to a stack start `entry`: what a switch restores, with nothing in it but where to go.
	@(private)
	stack_start :: proc "contextless" (stack: [^]u8, entry: proc "c" ()) -> (sp: rawptr) {
		switched := (^Switched)(&stack[scheduler.stack_size - size_of(Switched)])
		switched^ = first_switch(entry)
		return switched
	}
}

when core.ADDRESS_SANITIZER {
	@(private, default_calling_convention = "c")
	foreign _ {
		__sanitizer_start_switch_fiber :: proc(save: ^rawptr, bottom: rawptr, size: uint) ---
		__sanitizer_finish_switch_fiber :: proc(saved: rawptr, was_bottom: ^rawptr, was_size: ^uint) ---
		__asan_unpoison_memory_region :: proc(at: rawptr, size: uint) ---
	}
}

when core.THREAD_SANITIZER {
	@(private, default_calling_convention = "c")
	foreign _ {
		__tsan_get_current_fiber :: proc() -> rawptr ---
		__tsan_create_fiber :: proc(flags: u32) -> rawptr ---
		__tsan_destroy_fiber :: proc(fiber: rawptr) ---
		__tsan_switch_to_fiber :: proc(fiber: rawptr, flags: u32) ---
	}

	// OpenSSL isn't built for ThreadSanitizer, so TSan can't see its locks and atomics, only the `memcpy` and `memcmp` it calls. Two handshakes on two cores
	// then look like a race inside libcrypto, in about a third of runs of tests/parallel's TLS at both ends. So those calls are left out too, like everything
	// else it does. What's handed to OpenSSL from here is still seen where it's made and used.
	@(export)
	__tsan_default_suppressions :: proc "c" () -> cstring {
		return "called_from_lib:libcrypto.so\ncalled_from_lib:libssl.so\n"
	}
}
