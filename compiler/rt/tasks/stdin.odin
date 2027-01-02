package tasks

import "../abi"
import "../core"
import "../libc"

// Reading stdin. A pipe or a terminal waits on the reactor, which only says when something changes, so it looks first. A file, or whatever else the reactor
// won't take, is read on the pool, as `fs` reads, unless the kernel has what's next in memory.

@(private = "file")
Stdin :: enum { Unknown, On_Reactor, Always_Ready }

@(private = "file")
STDIN :: i32(libc.STDIN_FILENO)

// Which it is for this thread, whose reactor takes it the first time. It isn't marked as registered, as it's not this program's to close after a fork.
@(private = "file")
stdin_kind :: proc "contextless" () -> Stdin {
	@(thread_local = "localexec")
	kind: Stdin
	if kind == .Unknown {
		reactor_init()
		kind = reactor_add(STDIN, 0) ? .On_Reactor : .Always_Ready
		if kind == .On_Reactor do fd_state(STDIN)^ = {}
	}
	return kind
}

@(private = "file")
stdin_ready :: proc "contextless" () -> bool {
	return core.wait_fd_here(STDIN, {.Read}, 0) == .Ready
}

// Until there's something to read, for `ns` at most. A file is always ready.
@(private)
stdin_wait :: proc "contextless" (ns: i64) -> abi.Fd_Wait {
	if stdin_kind() == .Always_Ready do return cancel_due() ? .Cancelled : .Ready
	deadline := sl_deadline_ns(ns)
	for !stdin_ready() do if waited := sl_fd_wait(STDIN, false, deadline); waited != .Ready do return waited
	return .Ready
}

// What `read` returns, or -2 if the task was stopped first.
@(export)
sl_stdin_read :: proc "c" (into: [^]u8, room: uint) -> i64 {
	if stdin_kind() == .On_Reactor {
		for !stdin_ready() do if sl_fd_wait(STDIN, false, 0) == .Cancelled do return -2
		if current_task.held == 0 && go_on() == .Cancelled do return -2
		return i64(libc.read(libc.STDIN_FILENO, into, room))
	}
	// As `fs` does: this is also where a task that reads one piece after another gives the others their turn.
	on_pool: bool
	sl_blocking_fs(nil, &on_pool)
	if cancel_due() do return -2
	if !on_pool do return i64(libc.read(libc.STDIN_FILENO, into, room))
	when ODIN_OS == .Linux {
		SYS_preadv2 :: 286 when ODIN_ARCH == .arm64 else 327
		RWF_NOWAIT :: 0x8
		to := libc.iovec{into, min(room, 256 * 1024)}
		// At the file's own offset, which is what -1 says.
		got := libc.syscall(SYS_preadv2, STDIN, &to, i32(1), i64(-1), i64(0), i32(RWF_NOWAIT))
		if got >= 0 do return i64(got)
	}
	r := Read{into = into, room = room}
	sl_blocking(read_stdin, &r)
	libc.errno(r.error)
	return r.got
}

@(private = "file")
Read :: struct {
	into:  [^]u8,
	room:  uint,
	got:   i64,
	error: libc.Errno,
}

@(private = "file")
read_stdin :: proc "c" (arg: rawptr) {
	r := (^Read)(arg)
	r.got = i64(libc.read(libc.STDIN_FILENO, r.into, r.room))
	r.error = libc.errno()
}
