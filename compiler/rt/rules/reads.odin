#+build linux, darwin
package rules

import "../core"
import "../libc"

// Where the environment's SLOPPY_MAPPER_READS names a file, adds a line to it for each path the program is about to look at or read, and for each process it
// starts. So whoever ran the program can tell when what it made is out of date. compiler/src/build_limits.odin says what a line looks like.
//
// The file has to be opened before the program is kept from writing, which leaves alone what's open already.
@(private)
tell_reads :: proc "contextless" () {
	to := libc.getenv("SLOPPY_MAPPER_READS")
	if to == nil || len(to) == 0 do return
	reads = libc.open(to, {.WRONLY, .APPEND, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if reads >= 0 do core.sl_test_reads = tell_read
}

@(private)
reads: libc.FD

@(private)
LONGEST_PATH :: 4000

// `length` is negative for a program that's started by a path, and `path` nil for one that's looked for on PATH.
@(private)
tell_read :: proc "c" (path: cstring, length: i64) {
	started := path == nil || length < 0
	name := ([^]u8)(path)[:path == nil ? 0 : abs(length)]
	// What can't be a path fails before anything's read.
	if path != nil && (len(name) == 0 || has(name, 0)) do return

	// A tab, the path from the file system's root, and the line's end.
	line: [1 + 4096 + 1 + LONGEST_PATH + 1]u8
	line[0] = '\t'
	used := 1
	followed := path != nil && len(name) <= LONGEST_PATH && !has(name, '\n')
	if followed && name[0] != '/' {
		here := libc.getcwd(raw_data(line[used:]), 4096)
		followed = here != nil
		if followed {
			used += len(here) + 1
			line[used - 1] = '/'
		}
	}
	if !followed {
		say(started ? "!start\n" : "!path\n")
		return
	}
	used += copy(line[used:], name)
	state: [210]u8
	said := started ? "!start" : state_of(cstring(raw_data(line[1:])), state[:])
	line[used] = '\n'
	say(said, string(line[:used + 1]))
}

// Writes it in one go, so the lines of a program's threads don't mix.
@(private)
say :: proc "contextless" (first: string, then := "") {
	pieces := [2]libc.iovec{{raw_data(first), len(first)}, {raw_data(then), len(then)}}
	libc.writev(reads, &pieces[0], len(pieces))
}

@(private)
has :: proc "contextless" (text: []u8, char: u8) -> bool {
	return libc.memchr(raw_data(text), i32(char), len(text)) != nil
}

// A file system that doesn't keep fine-grained times stamps a change with the time of the last tick, at most 10 milliseconds ago at 100 Hz, so a later change
// in the same tick would look the same. A file that changed more lately than this isn't read yet, so it's waited for until it's that old, and looked at again.
@(private)
RACY :: 20_000_000 // nanoseconds

// What's at a path: its size, modified and changed times, inode and device, `-` where there's nothing, or `?` where it kept changing, or changed in what this
// clock calls the future.
@(private)
state_of :: proc "contextless" (path: cstring, room: []u8) -> string {
	for tries := 0;; tries += 1 {
		info: libc.stat_t
		if libc.stat(path, &info) != .OK do return "-"
		left := i64(RACY)
		now: libc.timespec
		if libc.clock_gettime(.REALTIME, &now) == .OK do left += nanoseconds(info.st_ctim) - nanoseconds(now)
		if left < 0 {
			used := libc.snprintf(
				raw_data(room), len(room), "%llx.%llx.%llx.%llx.%llx.%llx.%llx",
				i64(info.st_size), info.st_mtim.tv_sec, info.st_mtim.tv_nsec, info.st_ctim.tv_sec, info.st_ctim.tv_nsec, i64(info.st_ino), i64(info.st_dev),
			)
			return string(room[:used])
		}
		if tries == 5 do return "?"
		wait := libc.timespec{0, min(left, RACY) + 1_000_000}
		libc.nanosleep(&wait, nil)
	}
}

@(private)
nanoseconds :: proc "contextless" (at: libc.timespec) -> i64 {
	return i64(at.tv_sec) * 1_000_000_000 + i64(at.tv_nsec)
}
