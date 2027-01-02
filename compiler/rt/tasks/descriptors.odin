package tasks

import "base:intrinsics"

import "../abi"
import "../core"
import "../libc"

// Waiting until a descriptor can be read or written. It has to be non-blocking, and the reactor says when it changes, so a task tries first and waits only when
// it's told there's nothing yet.

// Forks since the program started, for whoever keeps what `sl_fd_thread` gave.
@(export)
sl_forks: i32

@(private)
fd_state :: proc "contextless" (fd: i32) -> ^Fd_State {
	core.invariant(fd >= 0) // a call that failed and wasn't looked at: -1 is the entry before the table
	if int(fd) >= len(scheduler.fds) {
		room := max(len(scheduler.fds), 1024)
		for room <= int(fd) do room *= 2
		grow(&scheduler.fds, room)
	}
	return &scheduler.fds[fd]
}

// What's known of a descriptor, if anything ever was.
@(private)
fd_known :: proc "contextless" (fd: i32) -> ^Fd_State {
	return fd >= 0 && int(fd) < len(scheduler.fds) ? &scheduler.fds[fd] : nil
}

// Gives a list from malloc more room, all zero past what it had.
@(private)
grow :: proc "contextless" (list: ^[]$T, room: int) {
	at := ([^]T)(libc.realloc(raw_data(list^), uint(room * size_of(T))))
	if at == nil do libc.abort()
	intrinsics.mem_zero(&at[len(list)], (room - len(list)) * size_of(T))
	list^ = at[:room]
}

// Takes a task off the descriptor it's waiting for and makes it runnable.
@(private)
fd_wake :: proc "contextless" (t: ^Task) {
	f := fd_state(t.wait_fd)
	// The other side of `sl_fd_wait`: the descriptor still says this is who's waiting. If it was forgotten or registered again meanwhile, the slot is someone
	// else's, and clearing it would lose them.
	core.invariant(t.wait == .Descriptor && (f.reader == t || f.writer == t))
	if f.reader == t do f.reader = nil
	if f.writer == t do f.writer = nil
	scheduler.fd_waiters -= 1
	if t.fd_deadline != 0 do deadline_remove(t)
	t.fd_deadline = 0
	make_runnable(t)
}

@(private)
next_epoch :: proc "contextless" () -> u64 {
	@(static)
	epochs: u64
	return intrinsics.atomic_add_explicit(&epochs, 1, .Relaxed) + 1
}

// Registers a non-blocking descriptor with the reactor.
@(export)
sl_fd_register :: proc "c" (fd: i32) {
	when core.SIM do if sim.on do sim_waits_on(fd)
	fd_add(fd, {registered = true, epoch = next_epoch()})
}

@(private = "file")
fd_add :: proc "contextless" (fd: i32, as: Fd_State) {
	reactor_init()
	// The number is new, so whoever this says is waiting on it was waiting on one that was closed under them.
	if f := fd_known(fd); f != nil do core.invariant(f.reader == nil && f.writer == nil)
	fd_state(fd)^ = as
	if !reactor_add(fd, as.epoch) do die("can't add a descriptor to the reactor")
}

// For a descriptor that tasks on more than one thread wait on, each on its own thread's reactor, as the halves of a split connection can. With `here`, this
// thread registered it and now shares it. Without, this thread hasn't seen it, and waits on it from now on. Either way it's no longer this thread's to close
// after a fork, since no thread can tell whether another has closed it and the number is something else's by then. Whoever closes it calls `sl_fd_forget` where
// it does.
@(export)
sl_fd_join :: proc "c" (fd: i32, here: bool) {
	if here do fd_state(fd).shared = true
	else do fd_add(fd, {registered = true, shared = true, epoch = next_epoch()})
}

// Before closing it. That removes it from the reactor, at once or when the last copy another process has is closed.
@(export)
sl_fd_forget :: proc "c" (fd: i32) {
	if int(fd) >= len(scheduler.fds) do return
	// A task still parked on it would never hear from the reactor again, and when it's cancelled it would clear whoever has the number by then.
	f := fd_state(fd)
	core.invariant(f.reader == nil && f.writer == nil)
	core.release(f.gone)
	f^ = {}
}

// `c` is cancelled when the other end of `fd` hangs up, or at once if it already has. It's held until it's unwatched or the descriptor is forgotten.
@(export)
sl_fd_watch_gone :: proc "c" (fd: i32, c: ^Cancel) {
	f := fd_state(fd)
	core.retain(c)
	core.release(f.gone)
	f.gone = c
	if f.hung_up do cancel_fire(c, .Cancelled)
}

@(export)
sl_fd_unwatch_gone :: proc "c" (fd: i32) {
	f := fd_known(fd)
	if f == nil do return
	c := f.gone
	f.gone = nil
	core.release(c)
}

// For whoever shares a descriptor that way and closes it under a task that's waiting: no system says the same thing about a socket that's been shut (TCP calls
// it writable, a Unix socket doesn't), so the task is woken here and not by the socket. `sl_fd_thread` names this thread, and `sl_fd_epoch` which registering
// of `fd` this thread has, which no other registering of any number on any thread shares. `sl_fd_wake`, from any thread, has the task parked there on that side
// of `fd` return from `sl_fd_wait` as if it were ready, if the number is still registered as that epoch there. So a wake that arrives after the descriptor was
// closed and its number given to something else wakes nobody. One can still find a task parked on the same descriptor for something else, so a caller of
// `sl_fd_wait` that a `sl_fd_wake` can reach looks again at what it was waiting for. Threads don't end, so a name stays good, except across a fork, which
// `sl_forks` counts.
@(export)
sl_fd_thread :: proc "c" () -> rawptr {
	return &scheduler
}

@(export)
sl_fd_epoch :: proc "c" (fd: i32) -> u64 {
	f := fd_known(fd)
	return f != nil ? f.epoch : 0
}

@(export)
sl_fd_wake :: proc "c" (thread: rawptr, fd: i32, write: bool, epoch: u64) {
	if thread == &scheduler do fd_wake_parked(fd, write, epoch)
	else do post((^Scheduler)(thread), Wake_Fd{fd, write, epoch})
}

// On the thread whose descriptors these are. Whoever is parked returns from `sl_fd_wait` as if the descriptor were ready, and looks again. A wake that took a
// while to get here, from another thread, can find the number closed and registered again for something else, which a different epoch says, and then it wakes
// nobody.
@(private)
fd_wake_parked :: proc "contextless" (fd: i32, write: bool, epoch: u64) {
	f := fd_known(fd)
	if f == nil || epoch == 0 || f.epoch != epoch do return
	t := write ? f.writer : f.reader
	if t != nil do fd_wake(t)
}

// Parks until the descriptor may be ready, which it may not be: `Ready` means look again. `deadline` is on `sl_now_ns`'s clock, and 0 means none.
@(export)
sl_fd_wait :: proc "c" (fd: i32, write: bool, deadline: u64) -> abi.Fd_Wait {
	if cancel_due() do return .Cancelled
	t, f := current_task, fd_state(fd)
	ready := write ? &f.write_ready : &f.read_ready
	if ready^ || !write && f.hung_up {
		ready^ = false
		return .Ready
	}
	// One task a side: a second would take the first's place, and nothing would ever wake the first.
	waiting := write ? &f.writer : &f.reader
	core.invariant(waiting^ == nil)
	waiting^ = t
	waited := fd_park(fd, deadline)
	if waited != .Ready do return waited
	f = fd_state(fd) // the table may have moved
	if write do f.write_ready = false
	else do f.read_ready = false
	return .Ready
}

// Parks this task, which is already the one waiting on a side of `fd`, or on both.
@(private)
fd_park :: #force_inline proc "contextless" (fd: i32, deadline: u64) -> abi.Fd_Wait {
	t := current_task
	core.invariant(t.fd_deadline == 0 && !t.runnable)
	t.wait = .Descriptor
	t.wait_fd = fd
	t.timed_out = false
	scheduler.fd_waiters += 1
	if deadline != 0 {
		t.fd_deadline = deadline
		deadline_add(t)
	}
	schedule()
	if cancel_due() do return .Cancelled
	return t.timed_out ? .Timeout : .Ready
}

// `sl_fd_io_hook`'s, for what `fs` opens that isn't a file, such as a FIFO or a terminal. Its descriptor doesn't wait, and this task parks on the reactor until
// it's ready, so nothing holds a thread of the pool, as a read made there could for good. The descriptor is registered the first time it has to wait, and
// forgotten when `bytes` is nil. With `len` 0, it's waited on once and nothing's read. One the reactor won't take, as in a simulated test or as WebAssembly, is
// waited for in place.
@(private)
fd_io :: proc "c" (fd: i32, bytes: rawptr, len: uint, writing: bool) -> i64 {
	if bytes == nil {
		if f := fd_known(fd); f != nil && f.registered do sl_fd_forget(fd)
		return 0
	}
	if len == 0 {
		return fd_io_wait(fd, writing) ? 0 : -1
	}
	for {
		n := writing ? libc.write(libc.FD(fd), ([^]u8)(bytes), len) : libc.read(libc.FD(fd), ([^]u8)(bytes), len)
		if n >= 0 do return i64(n)
		#partial switch libc.errno() {
		case .EINTR:
		case .EAGAIN:
			if !fd_io_wait(fd, writing) do return -1
		case:
			return -1
		}
	}
}

// False if the task was stopped while it waited, with `errno` saying so.
@(private = "file")
fd_io_wait :: proc "contextless" (fd: i32, writing: bool) -> bool {
	watched := false
	if f := fd_known(fd); f != nil do watched = f.registered
	when core.SIM do if sim.on do return fd_io_wait_here(fd, writing)
	if !watched {
		reactor_init()
		f := fd_state(fd)
		f^ = {registered = true, epoch = next_epoch()}
		if !reactor_add(fd, f.epoch) {
			f^ = {}
			return fd_io_wait_here(fd, writing)
		}
	}
	if sl_fd_wait(fd, writing, 0) != .Cancelled do return true
	libc.errno(.ECANCELED)
	return false
}

@(private = "file")
fd_io_wait_here :: proc "contextless" (fd: i32, writing: bool) -> bool {
	asked := libc.pollfd{libc.FD(fd), writing ? {.OUT} : {.IN}, {}}
	libc.poll(&asked, 1, -1)
	return true
}

// In a new process after fork, which has to end with `_exit`: all that's left is the task that called it. Everything the others were waiting on or holding
// goes. They're never resumed, so nothing of theirs is freed and no `defer` of theirs runs, which is why this process has to end with `_exit`. Their
// descriptors are closed, or the other side of a connection would never hear that it was over. A pool thread doesn't survive a fork, and may have held the lock
// when it happened.
@(export)
sl_tasks_after_fork :: proc "c" () {
	sl_forks += 1
	for &f, fd in scheduler.fds {
		if f.registered && !f.shared do libc.close(libc.FD(fd))
		f = {}
	}
	scheduler.run_head, scheduler.run_tail = nil, nil
	scheduler.finished = nil
	scheduler.timer_count, scheduler.cancelled_timers, scheduler.sleepers = 0, 0, 0
	scheduler.fd_waiters = 0
	scheduler.deadlines = nil
	reactor_close()
	scheduler.reactor_ready, scheduler.wake_ready = false, false
	scheduler.pool_pending = 0
	intrinsics.atomic_store(&scheduler.done, nil)
	intrinsics.atomic_store(&scheduler.inbox, nil)
	intrinsics.atomic_store(&scheduler.wake_pending, false)
	stop_forget()
	pool = {}
	// The watchdog didn't come along either, and the other threads it watched aren't here. Nor did the threads for other cores, so the next work for one starts
	// them again.
	watch_forget()
	workers_forget()
}
