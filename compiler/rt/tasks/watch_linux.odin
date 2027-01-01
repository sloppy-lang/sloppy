package tasks

import "core:sys/linux"

import "../core"
import "../libc"

// The thread it's called on, by the system's own number.
@(private)
thread_number :: proc "contextless" () -> i32 {
	return i32(linux.gettid())
}

// What a held thread is doing, which a thread of the same process may read in /proc without being allowed to trace it: the system call it's waiting in, with
// its descriptor, or that it isn't waiting at all. False if it can't be read.
@(private, cold)
why_held :: proc "contextless" (s: ^Scheduler, why: []u8) -> (known: bool) {
	said: [256]u8 = ---
	text := cstring(raw_data(said[:]))
	libc.snprintf(raw_data(said[:]), len(said), "/proc/self/task/%d/syscall", s.tid)
	if s.tid == 0 || core.sl_read_small(text, raw_data(said[:]), len(said)) <= 0 do return false // the path, then what was read in its place
	if libc.strncmp(text, "running", 7) == 0 {
		libc.snprintf(raw_data(why), len(why), "It isn't waiting on the system, so it's a loop that never waits")
		return true
	}
	after: [^]u8
	number := i64(libc.strtol(text, &after, 10))
	if after == raw_data(said[:]) || number < 0 do return false
	call: Call
	for known in CALLS do if i64(known.number) == number do call = known
	when ODIN_ARCH == .amd64 do for known in OLDER_CALLS do if i64(known.number) == number do call = known
	switch {
	case call.name == nil:
		libc.snprintf(raw_data(why), len(why), "It's waiting in `syscall %lld`, so it's C that blocks and isn't marked `blocking`", number)
	case call.on_fd:
		fd := libc.strtoll(cstring(after), nil, 16) // the first of its arguments, which come after the number
		libc.snprintf(raw_data(why), len(why), "It's waiting in `%s(%lld)`, so it's C that blocks and isn't marked `blocking`", call.name, fd)
	case:
		libc.snprintf(raw_data(why), len(why), "It's waiting in `%s`, so it's C that blocks and isn't marked `blocking`", call.name)
	}
	return true
}

// A call a held thread is likely to be in. Any other is said by its number.
@(private = "file")
Call :: struct {
	number: uintptr,
	on_fd:  bool, // its first argument is a descriptor
	name:   cstring,
}

@(private = "file", rodata)
CALLS := [?]Call {
	{linux.SYS_read, true, "read"}, {linux.SYS_write, true, "write"}, {linux.SYS_pread64, true, "pread64"}, {linux.SYS_pwrite64, true, "pwrite64"},
	{linux.SYS_recvfrom, true, "recvfrom"}, {linux.SYS_sendto, true, "sendto"}, {linux.SYS_recvmsg, true, "recvmsg"}, {linux.SYS_sendmsg, true, "sendmsg"},
	{linux.SYS_accept, true, "accept"}, {linux.SYS_accept4, true, "accept4"}, {linux.SYS_connect, true, "connect"}, {linux.SYS_flock, true, "flock"},
	{linux.SYS_fcntl, true, "fcntl"}, {linux.SYS_fsync, true, "fsync"}, {linux.SYS_fdatasync, true, "fdatasync"}, {linux.SYS_ioctl, true, "ioctl"},
	{linux.SYS_epoll_pwait, true, "epoll_pwait"}, {linux.SYS_futex, false, "futex"}, {linux.SYS_nanosleep, false, "nanosleep"},
	{linux.SYS_clock_nanosleep, false, "clock_nanosleep"}, {linux.SYS_ppoll, false, "ppoll"}, {linux.SYS_pselect6, false, "pselect6"},
	{linux.SYS_wait4, false, "wait4"}, {linux.SYS_waitid, false, "waitid"}, {linux.SYS_openat, false, "openat"},
}

when ODIN_ARCH == .amd64 {
	// Those ARM64 was never given.
	@(private = "file", rodata)
	OLDER_CALLS := [?]Call{{linux.SYS_epoll_wait, true, "epoll_wait"}, {linux.SYS_poll, false, "poll"}, {linux.SYS_select, false, "select"}}
}
