package sloppy

import "core:c"
import "core:sys/linux"

// A build of a large program ends holding 500 MB, and giving that back takes the kernel 20 to 35 ms, with everything written and whoever started the build
// waiting. So a run that used a lot leaves it to a process that shares its memory, a keeper: this one then only lets go of the memory as it ends, or as it
// becomes the program it built, and the keeper, which waited for that, takes the time over it with nobody waiting.
//
// Another process makes the keeper and ends at once, so the keeper is init's child. As this one's, it would be left as a child of the program that this
// one becomes, which never started it. So there's only one where that goes to an init: see `init_adopts`.

// What's less is given back about as fast as a keeper is made.
@(private = "file")
KEEPER_FROM_KB :: 32 * 1024

// Theirs, as this process may end first, and what a file-level variable is in stays until the memory goes.
@(private = "file")
maker_stack, keeper_stack: [16 * 1024]u8
@(private = "file")
held: [2]linux.Fd // the keeper reads from one until this process, which has the other, is gone
@(private = "file")
left: bool

// Runs as `main` returns, in `leave`, and just before the process becomes another program. It doesn't run after `os.exit` or a signal, and then the process
// gives its own memory back, as it does where any of this can't be done.
@(fini)
leave_memory :: proc "contextless" () {
	// The thread sanitizer can't follow a child that shares its memory.
	when .Thread in ODIN_SANITIZER_FLAGS do return
	used: linux.RUsage
	if left || linux.getrusage(.SELF, &used) != .NONE || used.maxrss_word < KEEPER_FROM_KB || !init_adopts() do return
	left = true
	if linux.pipe2(&held, {.CLOEXEC}) != .NONE do return
	// They run in this memory, so no handler may.
	all, before: linux.Sig_Set
	for &word in all do word = max(type_of(word))
	linux.rt_sigprocmask(.SIG_SETMASK, &all, &before)
	maker := clone(make_keeper, stack_top(&maker_stack), CLONE_VM | CLONE_VFORK | c.int(linux.Signal.SIGCHLD), nil)
	if maker > 0 do linux.waitpid(linux.Pid(maker), nil, {}, nil)
	linux.rt_sigprocmask(.SIG_SETMASK, &before, nil)
}

// Whether what this run leaves without a parent goes to the machine's own init, which waits for it as it ends. In a container it goes to whatever was
// started there first, often a server, a `sleep` or this run itself, and stays a zombie. A process can also ask for what's left below it, as this one may
// have before it became the compiler.
init_adopts :: proc "contextless" () -> bool {
	PR_GET_CHILD_SUBREAPER :: 37
	MACHINES_OWN :: 0xEFFF_FFFC // what the kernel numbers the first of its process namespaces
	processes: linux.Stat
	if linux.stat("/proc/self/ns/pid", &processes) != .NONE || processes.ino != MACHINES_OWN do return false
	asked: c.int
	return prctl(PR_GET_CHILD_SUBREAPER, c.ulong(uintptr(&asked))) == 0 && asked == 0
}

@(private = "file")
stack_top :: proc "contextless" (stack: ^[16 * 1024]u8) -> rawptr {
	return rawptr(uintptr(&stack[len(stack) - 1]) &~ 15)
}

@(private = "file")
make_keeper :: proc "c" (arg: rawptr) -> c.int {
	clone(keep_memory, stack_top(&keeper_stack), CLONE_VM, nil)
	linux.exit_group(0)
}

// Every signal is blocked. It closes what it was given first, its own end of the pipe above all, which would keep it here for good, and output that whoever
// reads it waits for the end of. The directory it's in could be one that's about to be unmounted.
@(private = "file")
keep_memory :: proc "c" (arg: rawptr) -> c.int {
	linux.close(held[1])
	for fd in linux.Fd(0) ..= 2 do if fd != held[0] do linux.close(fd)
	if held[0] > 0 do linux.close_range(0, held[0] - 1, {})
	linux.close_range(held[0] + 1, max(linux.Fd), {})
	linux.chdir("/")
	gone: [1]u8
	for {
		if _, err := linux.read(held[0], gone[:]); err != .EINTR do break
	}
	linux.exit_group(0)
}
