package counters

import "core:sys/linux"

import "../libc"

// Opens the groups on every thread that the process has now, and starts them. If that can't be, `refused` says why.
@(private)
start :: proc "contextless" (c: ^Counters) {
	c^ = {}
	self := linux.gettid()
	if error := open(c, self); error != .NONE {
		close_all(c)
		c.refused = why_not(error, paranoid())
		return
	}
	if tasks := libc.opendir("/proc/self/task"); tasks != nil {
		for entry := libc.readdir(tasks); entry != nil; entry = libc.readdir(tasks) {
			thread := linux.Pid(libc.atoi(cstring(raw_data(entry.d_name[:]))))
			if thread > 0 && thread != self do open(c, thread) // which may be gone by now, and is then left out
		}
		libc.closedir(tasks)
	}
	for &thread in c.descriptors[:c.threads] do for &group in thread {
		tell(group, RESET)
		tell(group, ENABLE)
	}
}

// Stops them, and adds up what they say.
@(private)
stop :: proc "contextless" (c: ^Counters) {
	if c.refused != nil do return
	for &thread in c.descriptors[:c.threads] do for &group in thread do tell(group, DISABLE)
	for &thread in c.descriptors[:c.threads] do for &group, i in thread {
		words: [3 + len(group)]u64
		got, _ := linux.read(leader_of(group), ([^]u8)(&words)[:size_of(words)])
		if got > 0 do add(&c.groups[i], GROUPS[i], words[:got / size_of(u64)])
	}
	close_all(c)
}

// The requests of `ioctl`.
@(private = "file")
ENABLE :: 0x2400
@(private = "file")
DISABLE :: 0x2401
@(private = "file")
RESET :: 0x2403

@(private = "file")
tell :: proc "contextless" (group: [5]i32, request: u32) {
	WHOLE_GROUP :: 1
	if leader := leader_of(group); leader >= 0 do linux.ioctl(leader, request, WHOLE_GROUP)
}

// The first of a group that's open, which stands for all of it.
@(private = "file")
leader_of :: proc "contextless" (group: [5]i32) -> linux.Fd {
	for descriptor in group do if descriptor >= 0 do return linux.Fd(descriptor)
	return -1
}

// Opens the groups on a thread, or nothing of them if something's wrong. The first thread's say which events there are: one that the CPU hasn't got is left out
// there, and on each thread after it.
@(private = "file")
open :: proc "contextless" (c: ^Counters, thread: linux.Pid) -> (error: linux.Errno) {
	if c.threads == len(c.descriptors) {
		room := max(2 * c.threads, 8)
		more := ([^][2][5]i32)(libc.realloc(raw_data(c.descriptors), uint(room * size_of(c.descriptors[0]))))
		if more == nil do return .ENOMEM
		c.descriptors = more[:room]
	}
	opened := &c.descriptors[c.threads]
	opened^ = -1
	first := c.threads == 0
	for &group, g in opened do for &descriptor, i in group {
		kind := GROUPS[g][i]
		if !first && kind not_in c.groups[g].has do continue
		got, refused := open_event(kind, thread, leader_of(group))
		if refused == .NONE {
			descriptor = i32(got)
			c.groups[g].has += {kind}
			continue
		}
		// Cycles is the first that's asked for, so the answer to that is the answer about counting at all.
		if first && !(g == 0 && i == 0) {
			#partial switch refused {
			case .EACCES, .EPERM, .EMFILE, .ENFILE:
			case: continue
			}
		}
		for other in opened do for open in other do if open >= 0 do linux.close(linux.Fd(open))
		return refused
	}
	c.threads += 1
	return .NONE
}

@(private = "file")
open_event :: proc "contextless" (kind: Kind, thread: linux.Pid, leader: linux.Fd) -> (linux.Fd, linux.Errno) {
	event := linux.Perf_Event_Attr {
		type        = .HARDWARE,
		size        = size_of(linux.Perf_Event_Attr),
		read_format = {.GROUP, .TOTAL_TIME_ENABLED, .TOTAL_TIME_RUNNING},
		flags       = {.Inherit, .Exclude_Kernel, .Exclude_HV},
	}
	if leader < 0 do event.flags += {.Disabled} // the others count when it does
	switch kind {
	case .Cycles: event.config.hw = .CPU_CYCLES
	case .Instructions: event.config.hw = .INSTRUCTIONS
	case .Stalled_Front: event.config.hw = .STALLED_CYCLES_FRONTEND
	case .Cache_References: event.config.hw = .CACHE_REFERENCES
	case .Cache_Misses: event.config.hw = .CACHE_MISSES
	case .Branches: event.config.hw = .BRANCH_INSTRUCTIONS
	case .Branch_Misses: event.config.hw = .BRANCH_MISSES
	case .L1_Loads: event.type, event.config.cache = .HW_CACHE, linux.perf_cache_config(.L1D, .READ, .ACCESS)
	case .L1_Misses: event.type, event.config.cache = .HW_CACHE, linux.perf_cache_config(.L1D, .READ, .MISS)
	}
	return linux.perf_event_open(&event, thread, -1, leader, {.FD_CLOEXEC})
}

@(private = "file")
close_all :: proc "contextless" (c: ^Counters) {
	for thread in c.descriptors[:c.threads] do for group in thread do for descriptor in group do if descriptor >= 0 do linux.close(linux.Fd(descriptor))
	libc.free(raw_data(c.descriptors))
	c.descriptors = nil
}

// What the system is set to allow, if that can be read.
@(private = "file")
paranoid :: proc "contextless" () -> Maybe(i32) {
	file := libc.fopen("/proc/sys/kernel/perf_event_paranoid", "r")
	if file == nil do return nil
	defer libc.fclose(file)
	setting: i32
	return setting if libc.fscanf(file, "%d", &setting) == 1 else nil
}

// Why the kernel said no, and what to do about it, until the next time this is asked.
@(private)
why_not :: proc "contextless" (error: linux.Errno, paranoid: Maybe(i32)) -> cstring {
	@(static)
	said: [400]u8
	#partial switch error {
	case .EACCES, .EPERM:
		setting, known := paranoid.?
		if !known do return "the kernel refused to count, and /proc/sys/kernel/perf_event_paranoid can't be read to say why"
		how: cstring = "the kernel refused to count, though perf_event_paranoid is %d, so something else refuses it, such as a container's seccomp " +
		               "profile (Docker's default does) or a security module"
		if setting >= 3 do how = "the kernel doesn't allow counting here: perf_event_paranoid is %d; `sudo sysctl kernel.perf_event_paranoid=2` allows it"
		libc.snprintf(raw_data(said[:]), len(said), how, setting)
	case .ENOENT, .ENODEV, .EOPNOTSUPP: return "this machine shows the kernel no hardware counters, as in a virtual machine without a virtual PMU"
	case .ENOSYS: return "this kernel has no perf_event_open"
	case .EMFILE, .ENFILE: return "there are no file descriptors left to count with"
	case: libc.snprintf(raw_data(said[:]), len(said), "perf_event_open failed: %s", libc.strerror(libc.Errno(error)))
	}
	return cstring(raw_data(said[:]))
}
