package tasks

import "../libc"

@(private)
reactor_create :: proc "contextless" () {
	scheduler.reactor_fd = libc.epoll_create1(libc.EPOLL_CLOEXEC)
	if scheduler.reactor_fd < 0 do die("can't create an epoll instance")
}

// Edge-triggered, once per descriptor, so waiting costs no system calls beyond epoll_wait itself. False if the reactor won't take it. What it says later comes
// with the epoch, as closing a descriptor ends this only once nobody else has it open. A program that's being started has a copy of each until it's running.
@(private)
reactor_add :: proc "contextless" (fd: i32, epoch: u64) -> bool {
	if control(libc.EPOLL_CTL_ADD, fd, {.IN, .OUT, .RDHUP, .ET}, epoch) do return true
	return libc.errno() == .EEXIST && reactor_again(fd, epoch) // C has waited on it by `reactor_once`
}

// Has the reactor say again how it is now with one that was added. False if that one's been closed, whatever has its number now.
@(private)
reactor_again :: proc "contextless" (fd: i32, epoch: u64) -> bool {
	return control(libc.EPOLL_CTL_MOD, fd, {.IN, .OUT, .RDHUP, .ET}, epoch)
}

// For a single change, which can be one that's there already. After it the reactor says no more of the descriptor, so nothing has to tell it that it's closed.
// One that was waited on like this before is still in there, unless it was closed since.
@(private)
reactor_once :: proc "contextless" (fd: i32, reading, writing: bool, epoch: u64) -> bool {
	events := libc.Epoll_Events{.ONESHOT}
	if reading do events += {.IN, .RDHUP}
	if writing do events += {.OUT}
	return control(libc.EPOLL_CTL_MOD, fd, events, epoch) || libc.errno() == .ENOENT && control(libc.EPOLL_CTL_ADD, fd, events, epoch)
}

@(private = "file")
control :: proc "contextless" (what: i32, fd: i32, events: libc.Epoll_Events, epoch: u64) -> bool {
	event := libc.epoll_event{events = events, data = {u64 = u64(u32(fd)) | epoch << 32}}
	return libc.epoll_ctl(scheduler.reactor_fd, what, libc.FD(fd), &event) == .OK
}

@(private)
reactor_wait :: proc "contextless" (timeout_ms: i64) {
	events: [256]libc.epoll_event = ---
	if timeout_ms != 0 do watch_waiting(true)
	timeout := i32(min(timeout_ms, i64(max(i32)))) // past what it holds, it wakes early and looks again
	count := libc.epoll_wait(scheduler.reactor_fd, raw_data(events[:]), len(events), timeout)
	if timeout_ms != 0 do watch_waiting(false)
	for event in events[:max(count, 0)] {
		fd, epoch := libc.FD(u32(event.data.u64)), u32(event.data.u64 >> 32)
		if fd == scheduler.wake_fd && scheduler.wake_ready {
			counted: u64 = ---
			libc.read(fd, ([^]u8)(&counted), size_of(counted))
			collect_done()
			continue
		}
		f := fd_state(i32(fd))
		if u32(f.epoch) != epoch do continue // it's about what had this number before
		over := event.events & {.HUP, .ERR} != {}
		readable := over || event.events & {.IN, .RDHUP} != {}
		fd_ready(f, readable, writable = over || .OUT in event.events, gone = over || .RDHUP in event.events)
	}
}

// Has `reactor_wake` wake it.
@(private)
reactor_listen :: proc "contextless" () {
	scheduler.wake_fd = libc.eventfd(0, libc.EFD_CLOEXEC | libc.EFD_NONBLOCK)
	if scheduler.wake_fd < 0 do die("can't create an eventfd")
	event := libc.epoll_event{events = {.IN}, data = {u64 = u64(scheduler.wake_fd)}}
	if libc.epoll_ctl(scheduler.reactor_fd, libc.EPOLL_CTL_ADD, scheduler.wake_fd, &event) != .OK do die("can't add the pool's eventfd to epoll")
}

// From any thread, and from a signal handler.
@(private)
reactor_wake :: proc "contextless" (to: ^Scheduler) {
	one: u64 = 1
	libc.write(to.wake_fd, ([^]u8)(&one), size_of(one))
}

@(private)
reactor_close :: proc "contextless" () {
	if scheduler.reactor_ready do libc.close(scheduler.reactor_fd)
	if scheduler.wake_ready do libc.close(scheduler.wake_fd)
}
