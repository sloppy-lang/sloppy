package tasks

import "../core"
import "../libc"

// Sending a file over a socket, which the kernel does without the bytes passing through the program.

@(private = "file")
Sending :: struct {
	fd, file: i32,
	at:       i64,
	length:   uint,
	sent:     i64,
	error:    libc.Errno,
}

@(private = "file")
send_now :: proc "c" (arg: rawptr) {
	s := (^Sending)(arg)
	when WASI {
		s.sent, s.error = -1, .ENOSYS
	} else {
		s.sent = io_sendfile(s.fd, s.file, &s.at, s.length)
		s.error = s.sent < 0 ? libc.errno() : .NONE
	}
}

// What `sendfile` returns, for `length` bytes of the file from `at`, which it moves. Made on the pool if it would wait for the disk.
@(export)
sl_send_file :: proc "c" (fd, file: i32, at: ^i64, length: uint) -> i64 {
	s := Sending{fd = fd, file = file, at = at^, length = length}
	on_pool: bool
	sl_blocking_fs(nil, &on_pool)
	when ODIN_OS == .Linux && !core.SIM {
		// The pool's threads have every signal blocked, so SIGPIPE can't reach the program from there either.
		if on_pool && !file_in_memory(file, at^, length) do sl_blocking(send_now, &s)
		else do send_without_signal(&s)
	} else {
		send_now(&s)
	}
	at^ = s.at
	libc.errno(s.error)
	return s.sent
}

when ODIN_OS == .Linux && !core.SIM {
	// SIGPIPE goes to the thread that raised it, so blocked here it waits, and is taken back before it's unblocked. One that was waiting already is someone
	// else's, and stays. The kernel raises it even when it then says how much went before the connection broke, so it's looked for after anything short of all
	// of it, and not only after EPIPE.
	@(private = "file")
	send_without_signal :: proc "contextless" (s: ^Sending) {
		pipe, before: libc.sigset_t
		libc.sigemptyset(&pipe)
		libc.sigaddset(&pipe, .SIGPIPE)
		libc.pthread_sigmask(.BLOCK, &pipe, &before)
		was_waiting := pipe_signal_waits()
		send_now(s)
		if !was_waiting && s.sent != i64(s.length) && pipe_signal_waits() {
			now: libc.timespec
			for libc.sigtimedwait(&pipe, nil, &now) < 0 && libc.errno() == .EINTR {}
		}
		libc.pthread_sigmask(.SETMASK, &before, nil)
	}

	@(private = "file")
	pipe_signal_waits :: proc "contextless" () -> bool {
		waiting: libc.sigset_t
		return libc.sigpending(&waiting) == .OK && bool(libc.sigismember(&waiting, .SIGPIPE))
	}

	// Whether every page of that much of the file is in memory, so sending it won't wait for the disk. Without the call, which came in Linux 6.5 and which a
	// sandbox can refuse, it can't be known, and once that's found the answer is no, so every run goes to the pool. Asking takes about 5 µs for 1 MiB here, and
	// the pool about 7. mincore on a mapping of it, the other way to ask, took 12 µs, more than the pool, and so isn't used.
	@(private = "file")
	file_in_memory :: proc "contextless" (file: i32, at: i64, length: uint) -> bool {
		SYS_cachestat :: 451 // the same number on every architecture
		@(thread_local = "localexec")
		missing: bool // each thread finds out for itself, as that costs one call
		if missing || length == 0 do return !missing
		from, to := u64(at), u64(at) + u64(length)
		range := [2]u64{from, to - from}
		found: struct { cached, dirty, writeback, evicted, recently_evicted: u64 } = ---
		if libc.syscall(SYS_cachestat, file, &range, &found, i32(0)) != 0 {
			why := libc.errno()
			missing = why == .ENOSYS || why == .EPERM
			return false
		}
		page := u64(libc.sysconf(._PAGESIZE))
		return found.cached >= (to + page - 1) / page - from / page
	}
}
