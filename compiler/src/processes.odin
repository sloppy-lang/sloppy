#+build !wasi
package sloppy

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// Everything the compiler starts goes through `run_child`, so nothing outlives it, however it ends. Each child gets its own process group, and the group is
// what's stopped, so a test's own children go too and stopping them can't reach whoever started this. SIGKILL can't be caught, so:
// - on Linux, the child has a parent-death signal, and
// - a guard waits in the group on a pipe only this process can write to. When that pipe closes, this process has gone, so the guard kills the group.
//   Being in the group also keeps the group's id from being reused while there's anyone left to signal. It's `sloppy __guard`, started as anything
//   else is: see `run_guard`.
// Nothing is started with a plain fork, which copies the page tables of a compiler that can hold hundreds of MB: see `start_process`.

when ODIN_OS == .Linux {
	foreign import libc "system:c"
	foreign libc {
		prctl :: proc "c" (option: c.int, #c_vararg args: ..c.ulong) -> c.int ---
		// Runs `fn` on `stack`, which grows down, in a child sharing this process's memory. With CLONE_VFORK this thread waits until the child has exec'd or exited.
		clone :: proc "c" (fn: proc "c" (arg: rawptr) -> c.int, stack: rawptr, flags: c.int, arg: rawptr) -> c.int ---
	}
	PR_SET_PDEATHSIG :: 1
	CLONE_VM :: 0x100
	CLONE_VFORK :: 0x4000
} else {
	foreign import libc "system:System"
}
foreign libc {
	_exit :: proc "c" (code: c.int) -> ! ---
}

// How long something told to stop gets before it's killed.
STOP_GRACE_SECONDS :: 2
// A child ending interrupts the wait for it, so this only matters when it ends just before the wait starts.
LOOK_AGAIN_MS :: 100
// Higher than any descriptor this process has open; the guard is gone by the time one above it would matter.
CLOSED_IN_GUARD :: 1024

Child_Run :: struct {
	code:       int, // its exit code, or 128 plus the signal that ended it
	cant_start: string,
	timed_out:  bool,
	stdout:     []u8,
	stderr:     []u8,
}

// For the signal handler. All of these are used on one thread.
@(private = "file")
running_group: posix.pid_t
@(private = "file")
stopping, timed_out: bool
@(private = "file")
stop_signal: c.int
@(private = "file")
life: [2]posix.FD = {-1, -1}

// The first signal asks with SIGTERM; if that's not enough, the alarm or a second signal sends SIGKILL. With nothing running, there's nothing to clean up.
@(private = "file")
on_signal :: proc "c" (sig: posix.Signal) {
	if sig == .SIGCHLD do return
	saved := posix.errno()
	defer posix.errno(saved)
	group := running_group
	if group == 0 {
		if sig != .SIGALRM do _exit(128 + c.int(sig))
		return
	}
	asked_already := stopping
	stopping = true
	if sig == .SIGALRM {
		timed_out = !asked_already || timed_out
	} else if stop_signal == 0 {
		stop_signal = c.int(sig)
	}
	if asked_already {
		posix.kill(-group, .SIGKILL)
	} else {
		posix.kill(-group, .SIGTERM)
		posix.alarm(STOP_GRACE_SECONDS)
	}
}

closed_on_exec :: proc(fds: ^[2]posix.FD) -> bool {
	if posix.pipe(fds) != .OK do return false
	posix.fcntl(fds[0], .SETFD, posix.FD_CLOEXEC)
	posix.fcntl(fds[1], .SETFD, posix.FD_CLOEXEC)
	return true
}

// Not SA_RESTART, so they end a wait. A process already ignoring SIGINT or SIGHUP, as under `nohup` or as a background job in a script, keeps ignoring it.
prepare_for_children :: proc() {
	if life[0] >= 0 do return
	action := posix.sigaction_t{sa_handler = on_signal}
	posix.sigfillset(&action.sa_mask)
	for sig in ([?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP}) {
		old: posix.sigaction_t
		posix.sigaction(sig, nil, &old)
		if rawptr(old.sa_handler) != rawptr(uintptr(1)) do posix.sigaction(sig, &action, nil)
	}
	posix.sigaction(.SIGALRM, &action, nil)
	posix.sigaction(.SIGCHLD, &action, nil)
	closed_on_exec(&life)
}

// What a new process is to be, which `become` makes it. A command goes in `group`, or a new one of its own for 0, with a parent-death signal, the terminal
// if it's in the `foreground` and `/dev/null` for a terminal otherwise, `keep` left open, and nothing blocked. A guard goes in `group` with `input` as its
// stdin and every signal still blocked. Anything else, as the program a check asks its rules of, only gets `input` and `dir`, and the signals blocked before.
@(private = "file")
Starting :: struct {
	argv:       [^]cstring,
	kind:       enum {Command, Guard, Other},
	parent:     posix.pid_t,
	group:      posix.pid_t,
	input:      posix.FD, // stdin, or -1 to keep this process's
	out, err:   posix.FD, // stdout and stderr, or -1 to keep this process's
	status:     posix.FD, // where a command that can't start writes why, or -1
	keep:       posix.FD,
	foreground: bool,
	dir:        cstring, // where it starts, or nil for here
	mask:       posix.sigset_t, // for `.Other`, what's blocked
}

// Runs in the child, with every signal blocked, so it uses nothing that needs a C library's locks, nor this process's memory but `s`. If a command can't
// start, it tells the parent why; if it can, it says nothing and the pipe closing is the answer.
@(private = "file")
become :: proc "c" (arg: rawptr) -> c.int {
	s := (^Starting)(arg)
	if s.kind != .Other do posix.setpgid(0, s.group)
	if s.kind == .Guard {
		if posix.getpgrp() != s.group do _exit(0) // from outside the group, anything it did could reach someone else
		posix.dup2(s.input, 0)
		posix.execv(s.argv[0], s.argv)
		_exit(0)
	}
	if s.kind == .Command {
		when ODIN_OS == .Linux do prctl(PR_SET_PDEATHSIG, c.ulong(posix.Signal.SIGKILL))
		if posix.getppid() != s.parent do _exit(127) // the parent had already gone
		if s.foreground {
			posix.tcsetpgrp(0, posix.getpid()) // SIGTTOU is blocked like everything else, which lets a background group do this
		} else if posix.isatty(0) {
			// In a background group, reading the terminal stops a process, and nothing would resume it. Any stdin other than a terminal is left alone.
			nothing := posix.open("/dev/null", {})
			posix.dup2(nothing, 0)
			posix.close(nothing)
		}
		if s.keep >= 0 do posix.fcntl(s.keep, .SETFD, c.int(0))
	}
	if s.input >= 0 do posix.dup2(s.input, 0)
	if s.out >= 0 do posix.dup2(s.out, 1)
	if s.err >= 0 do posix.dup2(s.err, 2)
	if s.dir != nil && posix.chdir(s.dir) != .OK do _exit(127)
	// A handler of this process's would run in its memory, which the child shares until it's exec'd. Exec would set them back anyway, and what's ignored stays so.
	for sig in 1 ..< 32 {
		old: posix.sigaction_t
		posix.sigaction(posix.Signal(sig), nil, &old)
		if uintptr(rawptr(old.sa_handler)) > 1 {
			default_action: posix.sigaction_t
			posix.sigaction(posix.Signal(sig), &default_action, nil)
		}
	}
	if s.kind == .Command do posix.sigemptyset(&s.mask)
	posix.sigprocmask(.SETMASK, &s.mask, nil)
	posix.execvp(s.argv[0], s.argv)
	failure := posix.errno()
	if s.status >= 0 do posix.write(s.status, ([^]byte)(&failure), size_of(failure))
	_exit(127)
}

// Starts a process that `become`s what `s` says, and gives its pid, or -1. On Linux it isn't a fork, which copies the page tables of a compiler that can hold
// hundreds of MB, and took 15 ms each with 4 KB pages, where this takes a fraction of one. The child shares this memory on a stack of its own, and this thread
// waits until it has exec'd or exited, as vfork's does. The caller has every signal blocked.
@(private = "file")
start_process :: proc(s: ^Starting) -> posix.pid_t {
	// The thread sanitizer can't follow a child that shares its memory, so a compiler built with it forks.
	when ODIN_OS == .Linux && .Thread not_in ODIN_SANITIZER_FLAGS {
		stack: [64 * 1024]u8 = ---
		top := rawptr(uintptr(&stack[len(stack) - 1]) &~ 15)
		return posix.pid_t(clone(become, top, CLONE_VM | CLONE_VFORK | c.int(posix.Signal.SIGCHLD), s))
	} else {
		pid := posix.fork()
		if pid == 0 do become(s)
		return pid
	}
}

// Starts `argv` as `start_process` does, with `input` as its stdin, `out` and `err` as its stdout and stderr where they're given, and in `dir` unless it's
// nil. It's for a program this process asks things of, which ends with it, so it gets no group or guard. Gives its pid, or -1.
start_plain :: proc(argv: [^]cstring, input, out, err: posix.FD, dir: cstring) -> posix.pid_t {
	all: posix.sigset_t
	posix.sigfillset(&all)
	s := Starting{argv = argv, kind = .Other, input = input, out = out, err = err, status = -1, keep = -1, dir = dir}
	posix.sigprocmask(.SETMASK, &all, &s.mask)
	pid := start_process(&s)
	posix.sigprocmask(.SETMASK, &s.mask, nil)
	return pid
}

// This compiler, for what it starts of itself, as a guard. Linux's name for it holds even if the file's been replaced since this started. Nil if it can't be found.
self_binary :: proc() -> cstring {
	when ODIN_OS == .Linux {
		return "/proc/self/exe"
	} else {
		@(static) found: cstring
		if found == nil {
			self, err := os.get_executable_path(runtime.heap_allocator())
			if err == nil do found = strings.clone_to_cstring(self, runtime.heap_allocator())
		}
		return found
	}
}

GUARD_COMMAND :: "__guard"

// Before `main`, and before anything else, so that the compiler's own test program, which starts guards as the compiler does, is one too.
@(init, private = "file")
start_as_what_was_asked :: proc "contextless" () {
	if len(runtime.args__) < 2 do return
	context = runtime.default_context()
	asked := string(runtime.args__[1])
	if asked != GUARD_COMMAND && asked != PRUNE_COMMAND do return
	rest := make([]string, len(runtime.args__) - 2)
	for arg, i in runtime.args__[2:] do rest[i] = string(arg)
	if asked == GUARD_COMMAND do run_guard(rest)
	run_prune(rest)
}

@(private = "file")
guard_parent: posix.pid_t
@(private = "file")
tell_guard_parent :: proc "c" (sig: posix.Signal) {
	posix.kill(guard_parent, TERMINAL_ASKED)
}
@(private = "file")
guard_go :: proc "c" (sig: posix.Signal) {
	_exit(0)
}

// Starts a guard in `group`, which does only what's needed to notice this process has gone: see `run_guard`.
@(private = "file")
start_guard :: proc(group: posix.pid_t, has_terminal := false) -> posix.pid_t {
	if life[0] < 0 || self_binary() == nil do return -1
	argv := [5]cstring{self_binary(), GUARD_COMMAND, has_terminal ? "terminal" : "-", fmt.ctprintf("%d", posix.getpid()), nil}
	s := Starting{argv = raw_data(argv[:]), kind = .Guard, group = group, input = life[0], out = -1, err = -1, status = -1, keep = -1}
	return start_process(&s)
}

// `sloppy __guard terminal|- PARENT`, in the group it guards, with every signal blocked and its stdin the end of `life` that reads. Only SIGKILL stops it,
// which is how it goes when the group does. In a group that has the terminal, Ctrl-C only reaches that group, so the guard passes that on to PARENT too, and
// GUARD_GO asks it to go once it has: see `end_child_group`.
run_guard :: proc(args: []string) -> ! {
	for fd in 1 ..< CLOSED_IN_GUARD do posix.close(posix.FD(fd))
	if len(args) == 2 && args[0] == "terminal" {
		parent, _ := strconv.parse_int(args[1])
		guard_parent = posix.pid_t(parent)
		action := posix.sigaction_t{sa_handler = tell_guard_parent}
		posix.sigfillset(&action.sa_mask)
		asked: posix.sigset_t
		posix.sigemptyset(&asked)
		for sig in ([?]posix.Signal{.SIGINT, .SIGHUP}) {
			posix.sigaction(sig, &action, nil)
			posix.sigaddset(&asked, sig)
		}
		go := posix.sigaction_t{sa_handler = guard_go}
		posix.sigfillset(&go.sa_mask)
		posix.sigaction(GUARD_GO, &go, nil)
		posix.sigaddset(&asked, GUARD_GO)
		posix.sigprocmask(.UNBLOCK, &asked, nil)
	}
	byte_read: byte
	for posix.read(0, &byte_read, 1) < 0 && posix.errno() == .EINTR {}
	posix.kill(-posix.getpgrp(), .SIGKILL)
	_exit(0)
}

@(private = "file")
read_what_is_there :: proc(poll: ^posix.pollfd, into: ^[dynamic]u8) {
	buffer: [65536]byte
	for poll.fd >= 0 {
		got := posix.read(poll.fd, raw_data(buffer[:]), len(buffer))
		if got > 0 {
			append(into, ..buffer[:got])
			continue
		}
		if got == 0 {
			poll.fd = -1
		} else if posix.errno() != .EINTR {
			if posix.errno() != .EAGAIN do poll.fd = -1
			return
		}
	}
}

// Starts a command in its own process group with a guard in it, with every signal blocked throughout. A pid below 0 means it couldn't be started.
@(private = "file")
start_group :: proc(argv: [^]cstring, out, err, status, keep: posix.FD, foreground: bool, input: posix.FD = -1) -> (pid, guard: posix.pid_t) {
	s := Starting{argv = argv, kind = .Command, parent = posix.getpid(), input = input, out = out, err = err, status = status, keep = keep, foreground = foreground}
	pid = start_process(&s)
	if pid < 0 do return
	posix.setpgid(pid, pid) // on both sides, so it holds before anything here depends on it
	guard = start_guard(pid, foreground)
	return
}

// Runs a command to its end, with the protections described at the top of this file. `capture` keeps its output instead of passing it through, and the time
// limit is in seconds. On the time limit or a signal, it's told to stop, then killed if it's not gone within `STOP_GRACE_SECONDS`, or at once on a second
// signal. Anything it left in its group goes when it does.
run_child :: proc(command: []string, capture := false, timeout_seconds := 0, stdin := "") -> (run: Child_Run) {
	if stdin == "" do return run_children({command}, capture, timeout_seconds)[0]
	file, err := os.open(stdin)
	if err != nil do return Child_Run{cant_start = os.error_string(err)}
	defer os.close(file)
	return run_children({command}, capture, timeout_seconds, input = posix.FD(os.fd(file)))[0]
}

// Runs several commands at once, each as `run_child` would, in one process group with one guard, so a signal or the time limit stops them all. With
// `at_most`, at most that many run at a time, and the next starts as one ends.
run_children :: proc(commands: [][]string, capture := false, timeout_seconds := 0, at_most := 0, on_stdout: proc(data: []u8) = nil, input: posix.FD = -1) -> []Child_Run {
	assert(input < 0 || len(commands) == 1)
	prepare_for_children()
	runs := make([]Child_Run, len(commands))
	Running :: struct {
		pid:          posix.pid_t,
		out, err:     [2]posix.FD,
		polls:        [2]posix.pollfd,
		stdout, stderr: [dynamic]u8,
		given:        int, // how much of its stdout has been passed to `on_stdout`
		wait_status:  c.int,
		done:         bool,
	}
	running := make([]Running, len(commands))
	for &r in running do r.done = true // until it starts
	group, guard: posix.pid_t = -1, -1

	// So a signal finds everything in place, however soon it comes.
	all, previous: posix.sigset_t
	posix.sigfillset(&all)
	polls := make([dynamic]posix.pollfd, context.temp_allocator)
	next, active := 0, 0
	for {
		for next < len(commands) && (at_most <= 0 || active < at_most) {
			i := next
			next += 1
			command := commands[i]
			r := &running[i]
			r.out, r.err, r.done = {-1, -1}, {-1, -1}, true
			argv := make([]cstring, len(command) + 1)
			for arg, k in command do argv[k] = strings.clone_to_cstring(arg)
			status: [2]posix.FD = {-1, -1}
			if !closed_on_exec(&status) || capture && (!closed_on_exec(&r.out) || !closed_on_exec(&r.err)) {
				runs[i].cant_start = string(posix.strerror(posix.errno()))
				continue
			}
			posix.sigprocmask(.SETMASK, &all, &previous)
			if group < 0 {
				r.pid, guard = start_group(raw_data(argv), r.out[1], r.err[1], status[1], -1, false, input)
				group = r.pid
				stopping = false
				timed_out = false
				if r.pid > 0 {
					running_group = r.pid
					if timeout_seconds > 0 do posix.alarm(c.uint(timeout_seconds))
				}
			} else {
				// The guard keeps the group alive as long as this process is, so it can be joined whether or not the first command has gone.
				s := Starting{argv = raw_data(argv), kind = .Command, parent = posix.getpid(), group = group, input = -1, out = r.out[1], err = r.err[1], status = status[1], keep = -1}
				r.pid = start_process(&s)
				if r.pid > 0 do posix.setpgid(r.pid, group)
			}
			if r.pid < 0 {
				if group == r.pid do group = -1
				posix.sigprocmask(.SETMASK, &previous, nil)
				runs[i].cant_start = string(posix.strerror(posix.errno()))
				posix.close(status[0])
				posix.close(status[1])
				continue
			}
			posix.sigprocmask(.SETMASK, &previous, nil)
			r.done = false
			active += 1
			posix.close(status[1])
			if capture {
				posix.close(r.out[1])
				posix.close(r.err[1])
				posix.fcntl(r.out[0], .SETFL, transmute(c.int)posix.O_Flags{.NONBLOCK})
				posix.fcntl(r.err[0], .SETFL, transmute(c.int)posix.O_Flags{.NONBLOCK})
			}
			failure: posix.Errno
			for {
				got := posix.read(status[0], ([^]byte)(&failure), size_of(failure))
				if got >= 0 || posix.errno() != .EINTR do break
			}
			posix.close(status[0])
			if failure != .NONE do runs[i].cant_start = string(posix.strerror(failure))
			r.polls = {{fd = r.out[0], events = {.IN}}, {fd = r.err[0], events = {.IN}}}
			r.stdout, r.stderr = make([dynamic]u8), make([dynamic]u8)
		}

		// Not until their output ends, since something one started and left running could keep it open for ever. With several, one ending
		// just before the wait is more likely, and they're short (like the C compiler's runs), so it looks again sooner.
		look_again: c.int = len(commands) > 1 ? 2 : LOOK_AGAIN_MS
		left := 0
		clear(&polls)
		for &r in running do if !r.done do append(&polls, ..r.polls[:])
		if len(polls) > 0 do posix.poll(raw_data(polls[:]), posix.nfds_t(len(polls)), look_again)
		for &r in running {
			if r.done do continue
			read_what_is_there(&r.polls[0], &r.stdout)
			read_what_is_there(&r.polls[1], &r.stderr)
			if on_stdout != nil && len(r.stdout) > r.given {
				on_stdout(r.stdout[r.given:])
				r.given = len(r.stdout)
			}
			got := posix.waitpid(r.pid, &r.wait_status, {.NOHANG})
			if got == r.pid {
				r.done = true
				active -= 1
			} else if got < 0 && posix.errno() != .EINTR {
				r.wait_status = 0
				r.done = true
				active -= 1
			} else {
				left += 1
			}
		}
		if left == 0 && next >= len(commands) do break
	}

	// When they were asked to stop, what they started was asked too, and gets the same time to finish. Without this, a test that ended at once took its
	// children with it before a slower shell had run its trap: tests/processes saw that on a loaded machine.
	if stopping && group > 0 do wait_for_the_rest(group, guard)
	// This waited for the commands to end, which they all have by now, not for what they left behind.
	posix.sigprocmask(.SETMASK, &all, nil)
	posix.alarm(0)
	if group > 0 do posix.kill(-group, .SIGKILL)
	running_group = 0
	posix.sigprocmask(.SETMASK, &previous, nil)
	if guard > 0 {
		for posix.waitpid(guard, nil, {}) < 0 && posix.errno() == .EINTR {}
	}
	for &r, i in running {
		if r.pid <= 0 do continue
		read_what_is_there(&r.polls[0], &r.stdout)
		read_what_is_there(&r.polls[1], &r.stderr)
		if on_stdout != nil && len(r.stdout) > r.given do on_stdout(r.stdout[r.given:])
		if capture {
			posix.close(r.out[0])
			posix.close(r.err[0])
		}
		runs[i].timed_out = timed_out
		runs[i].stdout = r.stdout[:]
		runs[i].stderr = r.stderr[:]
		runs[i].code = posix.WIFEXITED(r.wait_status) ? int(posix.WEXITSTATUS(r.wait_status)) : 128 + int(posix.WTERMSIG(r.wait_status))
	}
	return runs
}

Child :: struct {
	pid, guard: posix.pid_t, // 0 if none
	foreground: bool, // it was given the terminal
}

// The signal a guard sends for a group with the terminal, since that group has already had the real one.
TERMINAL_ASKED :: posix.Signal.SIGUSR1
// What asks that guard to go. A higher number than SIGINT and SIGHUP, as a process is given its pending signals lowest first.
GUARD_GO :: posix.Signal.SIGUSR2

// Starts a command as `run_child` does, in its own group with a guard, and leaves the rest to the caller, which needs its own way of hearing signals and of
// waiting. The command keeps `keep` open, and with `foreground` it gets the terminal. Once it's gone, `end_child_group` cleans up what's left.
start_child :: proc(command: []string, keep: posix.FD = -1, foreground := false) -> (child: Child, cant_start: string) {
	argv := make([]cstring, len(command) + 1, context.temp_allocator)
	for arg, i in command do argv[i] = strings.clone_to_cstring(arg, context.temp_allocator)
	status: [2]posix.FD = {-1, -1}
	if !closed_on_exec(&status) do return {}, string(posix.strerror(posix.errno()))
	all, previous: posix.sigset_t
	posix.sigfillset(&all)
	posix.sigprocmask(.SETMASK, &all, &previous)
	pid, guard := start_group(raw_data(argv), -1, -1, status[1], keep, foreground)
	if pid < 0 {
		posix.sigprocmask(.SETMASK, &previous, nil)
		posix.close(status[0])
		posix.close(status[1])
		return {}, string(posix.strerror(posix.errno()))
	}
	posix.sigprocmask(.SETMASK, &previous, nil)
	posix.close(status[1])
	failure: posix.Errno
	for posix.read(status[0], ([^]byte)(&failure), size_of(failure)) < 0 && posix.errno() == .EINTR {}
	posix.close(status[0])
	if failure != .NONE do cant_start = string(posix.strerror(failure))
	return {pid, guard, foreground}, cant_start
}

// Waits until only the guard is left in the group, or the stop's grace period is up; the alarm or a second signal ends it sooner by killing them. Only Linux can
// say who's in a group without asking each process, so elsewhere it waits the whole grace period.
@(private = "file")
wait_for_the_rest :: proc(group, guard: posix.pid_t) {
	others :: proc(group, guard: posix.pid_t) -> bool {
		when ODIN_OS == .Linux {
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			// Only the pids, not os.read_dir, which gives up on all of /proc when a process goes between being listed and being looked at. On a busy
			// machine that happens most times, and the group looked empty with a shell still in its trap.
			pids, err := os.process_list(context.temp_allocator)
			if err != nil do return true // the grace period still ends it
			in_group := fmt.tprintf("%d", group)
			for pid in pids {
				if posix.pid_t(pid) == guard do continue
				stat, read_err := os.read_entire_file(fmt.tprintf("/proc/%d/stat", pid), context.temp_allocator)
				if read_err != nil do continue
				text := string(stat)
				// After the name, which can contain anything: state, parent, then the group.
				fields := strings.fields(text[strings.last_index_byte(text, ')') + 1:], context.temp_allocator)
				if len(fields) < 3 || fields[0] == "Z" do continue
				if fields[2] == in_group do return true
			}
			return false
		} else {
			return posix.kill(-group, posix.Signal(0)) == .OK
		}
	}
	until := time.tick_now()
	for others(group, guard) && time.duration_seconds(time.tick_since(until)) < STOP_GRACE_SECONDS {
		time.sleep(20 * time.Millisecond)
	}
}

// The caller waited for the command to end, not for what it left behind, so what it left is killed too.
end_child_group :: proc(child: Child) {
	if child.foreground && child.guard > 0 {
		// Ctrl-C reached the guard along with the program, and a program that ended at once can be gone before the guard has run to pass it on. Killed
		// now, the guard would never say, and the watcher would go on as if the program had ended by itself. Asked to go, it passes on any Ctrl-C first,
		// as that's the lower number. It's waited for without being reaped, so the group keeps its number until it's been killed.
		posix.kill(child.guard, GUARD_GO)
		posix.kill(child.guard, .SIGCONT) // only SIGSTOP can stop it, but a stopped one would be waited for for ever
		gone: posix.siginfo_t
		for posix.waitid(.P_PID, posix.id_t(child.guard), &gone, {.EXITED, .NOWAIT}) < 0 && posix.errno() == .EINTR {}
	}
	posix.kill(-child.pid, .SIGKILL)
	if child.guard > 0 {
		for posix.waitpid(child.guard, nil, {}) < 0 && posix.errno() == .EINTR {}
	}
}

// Whether a signal asked this to stop while something was running, for a caller with something to tidy before `exit_if_told_to_stop`.
told_to_stop :: proc() -> bool {
	return stop_signal != 0
}

// If told to stop while something was running, exits now that it's gone. The caller has already said anything it had to say.
exit_if_told_to_stop :: proc() {
	if stop_signal == 0 do return
	stop_test_broker()
	os.exit(128 + int(stop_signal))
}

// So a program that uses the compiler, such as an editor, gets the one running it, not just whatever is on PATH.
set_sloppy_variable :: proc() {
	if os.get_env("SLOPPY", context.allocator) != "" do return
	me := os.args[0]
	if strings.contains(me, "/") {
		if whole, err := absolute_path(me, context.allocator); err == nil do me = whole
	}
	posix.setenv("SLOPPY", strings.clone_to_cstring(me), true)
}

// The tested package's whole path, so a test can find files kept beside it, such as a UI test's pictures, wherever it was run from.
set_test_dir :: proc(path: string) {
	dir := path_is_dir(path) ? path : filepath.dir(path)
	if whole, err := absolute_path(dir, context.allocator); err == nil do dir = whole
	posix.setenv("SLOPPY_TEST_DIR", strings.clone_to_cstring(dir), true)
}

// Becomes the program, so there's nothing above it to lose and nothing to do after it. Only returns if it can't be run. Handlers go with this process, but
// blocked and ignored signals carry over. The blocked mask is reset here; ignored signals stay ignored.
become_program :: proc(binary: string, args: []string) -> int {
	argv := make([]cstring, len(args) + 2)
	argv[0] = strings.clone_to_cstring(binary)
	for arg, i in args do argv[i + 1] = strings.clone_to_cstring(arg)
	set_sloppy_variable()
	none: posix.sigset_t
	posix.sigemptyset(&none)
	posix.sigprocmask(.SETMASK, &none, nil)
	when ODIN_OS == .Linux do leave_memory()
	posix.execv(argv[0], raw_data(argv))
	fmt.eprintfln("sloppy: can't run %s: %s", binary, posix.strerror(posix.errno()))
	return 1
}
