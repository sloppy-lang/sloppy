package core

import "base:intrinsics"

import "../libc"

// How many CPUs this process may use, of those that are `online`.
@(private)
cpus_allowed :: proc "contextless" (online: i64) -> i64 {
	cpus := online
	allowed: [1024 / 64]u64
	if libc.sched_getaffinity(0, size_of(allowed), &allowed) == .OK {
		cpus = 0
		for word in allowed do cpus += i64(intrinsics.count_ones(word))
	}
	quota := cgroup_cpus()
	return min(cpus, quota) if quota > 0 else cpus
}

// The smallest quota on this process's cgroup or any above it, in whole CPUs and rounded up, or 0 for none. A container that's allowed two CPUs on a machine
// with 64 would otherwise start 64 threads, and be throttled for it.
@(private = "file")
cgroup_cpus :: proc "contextless" () -> (least: i64) {
	groups, quota: [4096]u8 = ---, ---
	length := sl_read_small("/proc/self/cgroup", raw_data(groups[:]), len(groups))
	if length < 0 do return 0
	group := cgroup_path(string(groups[:length]))
	if group == "" do return 0
	for {
		path: [4200]u8 = ---
		fit_into(path[:], "/sys/fs/cgroup", "" if group == "/" else group, "/cpu.max")
		if got := sl_read_small(cstring(raw_data(path[:])), raw_data(quota[:]), len(quota)); got > 0 {
			if cpus := quota_cpus(string(quota[:got])); cpus > 0 do least = cpus if least == 0 else min(least, cpus)
		}
		end := last_of(group, '/')
		if end <= 0 do return
		group = group[:end]
	}
}

// Its path in version 2's tree, which is on the line that starts with `0::`, or an empty one if it isn't in that.
@(private)
cgroup_path :: proc "contextless" (groups: string) -> string {
	rest := groups
	for rest != "" {
		end := index_in(rest, "\n")
		line := rest if end < 0 else rest[:end]
		if starts_with(line, "0::") do return line[3:]
		rest = rest[min(len(line) + 1, len(rest)):]
	}
	return ""
}

// The CPUs of a `cpu.max`, which has the microseconds it may run in each period and then the period's, or `max` for no limit, and 0 then.
@(private)
quota_cpus :: proc "contextless" (quota: string) -> i64 {
	numbers: [2]i64
	which := 0
	for c in transmute([]u8)quota {
		switch c {
		case '0' ..= '9': numbers[which] = numbers[which] * 10 + i64(c - '0')
		case ' ': if which += 1; which == len(numbers) do return 0
		case '\n':
		case: return 0
		}
	}
	runs, period := numbers[0], numbers[1]
	return (runs + period - 1) / period if runs > 0 && period > 0 else 0
}
