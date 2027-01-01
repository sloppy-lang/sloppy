#+build linux, darwin
package suite

import "core:c"

@(require) import rt_any "../any"
import "../core"
import "../libc"

// What a child that a test runs in says back, in memory that both have: why the test was skipped, as far as there's room.
@(private = "file")
Said :: struct {
	skipped: bool,
	length:  int,
	why:     [4096 - 2 * size_of(int)]u8,
}
@(private = "file")
said: ^Said

// A child process for the running test, or nothing if there can't be one, which it says. In the child `child` is 0.
@(private = "file")
start_child :: proc "contextless" () -> (child: libc.pid_t, started: bool) {
	if said == nil {
		shared := libc.mmap(nil, size_of(Said), {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
		if shared == libc.MAP_FAILED do libc.abort()
		said = (^Said)(shared)
	}
	said.skipped = false
	flush()
	child = libc.fork()
	if child < 0 {
		libc.fprintf(libc.stderr, "sloppy test: can't start this test: %s\n", libc.strerror(libc.errno()))
		return
	}
	if child == 0 {
		if with_tasks := program.tasks.value; with_tasks != nil do with_tasks.after_fork()
		machine.running = false // how it went is for the parent to say
	}
	return child, true
}

@(private = "file")
end_child :: proc "contextless" (passed: bool) -> ! {
	if skip_reason != nil {
		said.skipped = true
		said.length = copy(said.why[:], string(skip_reason))
	}
	flush()
	libc._exit(0 if passed else 1)
}

@(private = "file")
skipped_as_said :: proc "contextless" () {
	if said.skipped do keep(&skip_reason, string(said.why[:said.length]))
}

// Whether the child has ended, and how. If something else has taken its status already, that's as if it had failed.
@(private = "file")
ended :: proc "contextless" (child: libc.pid_t, flags: libc.Wait_Flags) -> (status: c.int, over: bool) {
	for {
		got := libc.waitpid(child, &status, flags)
		if got == child do return status, true
		if got == 0 do return 0, false
		if libc.errno() != .EINTR do return 1, true
	}
}

@(private = "file")
went_well :: proc "contextless" (status: c.int) -> bool {
	return libc.WIFEXITED(status) && libc.WEXITSTATUS(status) == 0
}

@(private = "file")
nap :: proc "contextless" () {
	libc.nanosleep(&{tv_nsec = 2_000_000}, nil)
}

// Runs the test in a child, and stops that when its time is up: first by asking, and two seconds later for good.
@(private)
timed :: proc "contextless" () -> bool {
	child, started := start_child()
	if !started do return false
	if child == 0 {
		when core.SIM do rt_any.deadline_ms = now() / 1_000_000 + test.timeout_ms // so that shrinking stops in time to say what it found
		end_child(here())
	}
	// It's asked whether it has ended before it's called late, as on a busy machine this process can be the one that's late.
	ends := now() + test.timeout_ms * 1_000_000
	for {
		if status, over := ended(child, {.NOHANG}); over {
			skipped_as_said()
			return went_well(status)
		}
		if now() >= ends do break
		nap()
	}
	libc.fprintf(libc.stderr, "this test took longer than its timeout of %s\n", test.timeout.value)
	libc.kill(child, .SIGTERM)
	for _ in 0 ..< 1000 {
		if _, over := ended(child, {.NOHANG}); over do return false
		nap()
	}
	libc.kill(child, .SIGKILL)
	ended(child, {})
	return false
}

// Runs the test `repeats` times, each in a child, until it skips. What the first run printed is shown, or the first that failed.
@(private)
repeated :: proc "contextless" () -> bool {
	shown: [2]^libc.FILE
	defer for file in shown do if file != nil do libc.fclose(file)
	skipped := false
	for int(runs.ran) < repeats && !skipped {
		printed := [2]^libc.FILE{libc.tmpfile(), libc.tmpfile()}
		if printed[0] == nil || printed[1] == nil {
			libc.fprintf(libc.stderr, "sloppy test: can't keep what this test prints: %s\n", libc.strerror(libc.errno()))
			return false
		}
		child, started := start_child()
		if !started do return false
		if child == 0 {
			for file, to in printed do libc.dup2(libc.fileno(file), libc.FD(to + 1))
			passed := once()
			// Each run answers for what it leaves, as a whole run does at its end.
			program.end.value()
			if left_alive() do passed = false
			when core.ADDRESS_SANITIZER do if __lsan_do_recoverable_leak_check() != 0 do passed = false // `_exit` skips LeakSanitizer's own
			end_child(passed)
		}
		status, _ := ended(child, {})
		runs.ran += 1
		skipped = said.skipped
		if libc.WIFSIGNALED(status) {
			by := libc.WTERMSIG(status)
			libc.lseek(libc.fileno(printed[1]), 0, .END)
			libc.dprintf(libc.fileno(printed[1]), "this run was ended by signal %d: %s\n", by, libc.strsignal(by))
		}
		if !went_well(status) do runs.failed += 1
		if runs.ran == 1 || runs.failed == 1 && !went_well(status) do shown, printed = printed, shown
		for file in printed do if file != nil do libc.fclose(file)
	}
	if runs.failed == 0 do skipped_as_said()
	else if machine.to != nil do libc.dprintf(2, "failed %d of %d runs\n", runs.failed, runs.ran)
	flush()
	for file, to in shown do copy_out(libc.fileno(file), libc.FD(to + 1))
	return runs.failed == 0
}

when core.ADDRESS_SANITIZER {
	@(default_calling_convention = "c")
	foreign _ {
		__lsan_do_recoverable_leak_check :: proc() -> c.int ---
	}
}

@(private = "file")
copy_out :: proc "contextless" (from, to: libc.FD) {
	block: [8192]u8
	at: libc.off_t
	for {
		got := libc.pread(from, raw_data(block[:]), len(block), at)
		if got < 0 && libc.errno() == .EINTR do continue
		if got <= 0 || !write_all(to, string(block[:got])) do return
		at += libc.off_t(got)
	}
}

// False if it couldn't all be written.
@(private)
write_all :: proc "contextless" (to: libc.FD, text: string) -> bool {
	for rest := text; rest != ""; {
		wrote := libc.write(to, raw_data(rest), len(rest))
		if wrote < 0 && libc.errno() == .EINTR do continue
		if wrote <= 0 do return false
		rest = rest[wrote:]
	}
	return true
}
