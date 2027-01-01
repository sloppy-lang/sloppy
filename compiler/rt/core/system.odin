package core

import "base:intrinsics"
import "core:sync"

import "../abi"
import "../libc"

// What the program is told of where it runs: the environment, colors, the CPUs and the time zone.

@(export)
sl_env_get :: proc "c" (name: ^abi.String) -> ^abi.String { // nil if it isn't set
	value: cstring
	if !has_nul(name) do value = libc.getenv(cstring(name.bytes))
	release(name)
	return string_of(value) if value != nil else nil
}

// The name of one of the environment's variables, or nil past the last.
@(export)
sl_out_env_name :: proc "c" (at: i64) -> ^abi.String {
	when ODIN_OS == .WASI {
		return nil
	} else {
		if at < 0 || libc.environ == nil do return nil
		for i in 0 ..= at do if libc.environ[i] == nil do return nil
		variable := text_in(libc.environ[at])
		return sl_string_copy(raw_data(variable), i64(max(index_in(variable, "="), 0)))
	}
}

// Whether text going to `fd` should have colors: on if FORCE_COLOR is set and isn't `0` or `false`, else off if NO_COLOR is set, if TERM is `dumb`, or if `fd`
// isn't a terminal.
@(export)
sl_colors_for :: proc "c" (fd: i32) -> bool {
	if force := text_in(libc.getenv("FORCE_COLOR")); force != "" do return force != "0" && force != "false"
	if text_in(libc.getenv("NO_COLOR")) != "" || text_in(libc.getenv("TERM")) == "dumb" do return false
	return bool(libc.isatty(libc.FD(fd)))
}

// The CPUs this process may use, and at least one: those it may run on, and no more than its cgroup's quota. Found once.
@(export)
sl_cpus :: proc "c" () -> i64 {
	@(static) known: i64
	if found := intrinsics.atomic_load_explicit(&known, .Relaxed); found != 0 do return found
	cpus := i64(libc.sysconf(libc._SC_NPROCESSORS_ONLN))
	when ODIN_OS == .Linux do cpus = cpus_allowed(cpus)
	cpus = max(cpus, 1)
	intrinsics.atomic_store_explicit(&known, cpus, .Relaxed)
	return cpus
}

// A small file's start, with a NUL after it, and its length, or -1. `path` can be in the room it's read into.
@(export)
sl_read_small :: proc "c" (path: cstring, into: [^]u8, room: uint) -> i32 {
	fd, _ := open_at(libc.AT_FDCWD, path, {})
	if fd < 0 do return -1
	got := libc.read(fd, into, room - 1)
	libc.close(fd)
	if got < 0 do return -1
	into[got] = 0
	return i32(got)
}

@(private = "file")
zone_mutex: sync.Atomic_Mutex

// Around anything that asks libc about the system's time zone, as `tzset` and `localtime_r` do. libc has a lock of its own for that, but ThreadSanitizer can't
// see it, so without this, `log` and `time` used from two cores at once look to it like a race.
@(export)
sl_zone_lock :: proc "c" () {
	sync.atomic_mutex_lock(&zone_mutex)
}

@(export)
sl_zone_unlock :: proc "c" () {
	sync.atomic_mutex_unlock(&zone_mutex)
}

// Under `sl_zone_lock`, before libc is asked about the system's zone: tells `sl_test_reads` the file libc reads it from, the first time and when that changes.
// That's TZ's where TZ is set, under TZDIR or /usr/share/zoneinfo unless it's a whole path, as glibc and musl look for it, and otherwise /etc/localtime. An
// empty TZ is UTC, which is no file. A rule such as `EST5EDT` is looked for as a file first, so it's told too.
@(export)
sl_zone_read :: proc "c" () {
	if sl_test_reads == nil do return
	@(static) told: [4096]u8
	room: [4096]u8 = ---
	path: string
	whole: bool
	if zone := libc.getenv("TZ"); zone == nil {
		path, whole = fit_into(room[:], "/etc/localtime")
	} else {
		name := text_in(zone)
		if starts_with(name, ":") do name = name[1:]
		if name == "" do return
		if name[0] == '/' {
			path, whole = fit_into(room[:], name)
		} else {
			folder := text_in(libc.getenv("TZDIR"))
			path, whole = fit_into(room[:], folder if folder != "" else "/usr/share/zoneinfo", "/", name)
		}
	}
	if path == text_in(cstring(&told[0])) do return
	fit_into(told[:], path)
	// Cut short, it's also too long for the hook, which says it couldn't note it.
	sl_test_reads(cstring(raw_data(room[:])), i64(len(path)) if whole else 4001)
}
