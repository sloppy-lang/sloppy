package tasks

import "core:sys/kqueue"

import "../libc"

// The layouts are core:sys/kqueue's, whose calls want a context.
@(private = "file", default_calling_convention = "c")
foreign _ {
	@(link_name = "kqueue")
	kqueue_new :: proc() -> libc.FD ---
	kevent :: proc(
		queue: libc.FD,
		changes: [^]kqueue.KEvent,
		change_count: i32,
		events: [^]kqueue.KEvent,
		event_count: i32,
		timeout: ^libc.timespec,
	) -> i32 ---
}

@(private)
reactor_create :: proc "contextless" () {
	scheduler.reactor_fd = kqueue_new()
	if scheduler.reactor_fd < 0 do die("can't create a kqueue")
	libc.fcntl(scheduler.reactor_fd, .SETFD, i32(libc.FD_CLOEXEC))
}

// Edge-triggered, which is what `Clear` is. Only the half that matters has to work: a listener has nothing to say about writing. False if the reactor won't
// take it. Closing a descriptor ends this at once, whoever else has it open, so nothing has to say which it was.
@(private)
reactor_add :: proc "contextless" (fd: i32, _: u64) -> bool {
	_, watched := watch_sides(fd, {.Read, .Write}, .Clear)
	return .Read in watched
}

// Has the reactor say again how it is now with one that was added. False if that one's been closed, whatever has its number now.
@(private)
reactor_again :: proc "contextless" (fd: i32, _: u64) -> bool {
	before, watched := watch_sides(fd, {.Read, .Write}, .Clear)
	return .Read in before && .Read in watched
}

// For a single change on each of these sides, which can be one that's there already. After it the reactor says no more of that side, so nothing has to tell it
// that the descriptor's closed.
@(private)
reactor_once :: proc "contextless" (fd: i32, reading, writing: bool, _: u64) -> bool {
	// It would take a file, and then say nothing of one that's been read to its end.
	info: libc.stat_t
	if libc.fstat(libc.FD(fd), &info) == .OK && (libc.S_ISREG(info.st_mode) || libc.S_ISDIR(info.st_mode)) do return false
	sides: bit_set[Side]
	if reading do sides += {.Read}
	if writing do sides += {.Write}
	_, watched := watch_sides(fd, sides, .One_Shot)
	return watched == sides
}

@(private = "file")
Side :: enum { Read, Write }

// Which of these sides it watched before, and which it watches now. What it watched goes first, as adding that again may not change whether it's for a single
// change.
@(private = "file")
watch_sides :: proc "contextless" (fd: i32, sides: bit_set[Side], how: kqueue.Flag) -> (before, watched: bit_set[Side]) {
	changes, results: [4]kqueue.KEvent
	count: i32
	for side in sides {
		filter := side == .Read ? kqueue.Filter.Read : .Write
		changes[count] = {ident = uintptr(fd), filter = filter, flags = {.Delete, .Receipt}}
		changes[count + 1] = {ident = uintptr(fd), filter = filter, flags = {.Add, .Receipt, how}}
		count += 2
	}
	// A receipt comes back for each, in order, with why it couldn't be done.
	done := kevent(scheduler.reactor_fd, raw_data(changes[:]), count, raw_data(results[:]), count, nil)
	for result, at in results[:max(done, 0)] do if result.data == 0 {
		side := result.filter == .Read ? Side.Read : .Write
		if at % 2 == 0 do before += {side}
		else do watched += {side}
	}
	return
}

@(private)
reactor_wait :: proc "contextless" (timeout_ms: i64) {
	events: [256]kqueue.KEvent = ---
	ms := min(timeout_ms, i64(max(i32))) // it refuses what's much longer, so it wakes early and looks again
	timeout := libc.timespec{libc.time_t(ms / 1000), ms % 1000 * 1_000_000}
	if timeout_ms != 0 do watch_waiting(true)
	count := kevent(scheduler.reactor_fd, nil, 0, raw_data(events[:]), len(events), timeout_ms < 0 ? nil : &timeout)
	if timeout_ms != 0 do watch_waiting(false)
	for event in events[:max(count, 0)] {
		if event.filter == .User {
			collect_done()
			continue
		}
		f := fd_state(i32(event.ident))
		// Only the read side says the other end is done: the write side says so as well once this end has shut down.
		if event.filter == .Read do fd_ready(f, readable = true, writable = false, gone = event.flags & {.EOF, .Error} != {})
		else do fd_ready(f, readable = false, writable = true, gone = false)
	}
}

// Has `reactor_wake` wake it.
@(private)
reactor_listen :: proc "contextless" () {
	event := kqueue.KEvent{filter = .User, flags = {.Add, .Clear}}
	if kevent(scheduler.reactor_fd, &event, 1, nil, 0, nil) != 0 do die("can't add the pool's wake to the kqueue")
}

// From any thread, and from a signal handler.
@(private)
reactor_wake :: proc "contextless" (to: ^Scheduler) {
	event := kqueue.KEvent{filter = .User}
	event.fflags.user = {.Trigger}
	kevent(to.reactor_fd, &event, 1, nil, 0, nil)
}

@(private)
reactor_close :: proc "contextless" () {
	if scheduler.reactor_ready do libc.close(scheduler.reactor_fd)
}
