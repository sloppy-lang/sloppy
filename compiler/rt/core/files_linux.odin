package core

import "base:intrinsics"
import "core:sys/linux"

import "../abi"
import "../libc"

// The pool adds about 7 µs to a call, waking a thread and being woken by it, where a `stat` is under 1 µs and reading a small file is 3. Most of what a program
// asks for is already in the kernel's memory, and Linux can be asked for only that: a name from its name cache, and bytes from its page cache. So a call that
// would go to the pool is first tried that way, here, and only one that would have had to wait for the disk goes across. io_uring makes the same try before
// handing a call to a thread of its own, and came out no quicker: benchmarks/io has the numbers. Writing, listing and anything that makes or removes a name
// can't be asked for this way, and still go to the pool.

@(private = "file")
QUICK_MOST :: 262144 // a read of more than this is long enough to keep the other tasks waiting, in memory or not

// Whether this call would go to the pool, which is when there's something to gain by trying first.
@(private = "file")
goes_to_pool :: proc "contextless" (on: abi.Blocking) -> (yes: bool) {
	if on != nil do on(nil, &yes)
	return
}

// `open`, if every part of the path is in the kernel's name cache, and otherwise EAGAIN. Linux has had it since 5.12. An older kernel, or a sandbox that
// refuses the call, fails some other way and goes to the pool like any other.
@(private = "file")
open_cached :: proc "contextless" (path: cstring, flags: libc.O_Flags) -> (fd: libc.FD, error: libc.Errno) {
	How :: struct {
		flags, mode, resolve: u64,
	}
	RESOLVE_CACHED :: 0x20
	how := How {
		flags   = u64(transmute(i32)(flags + {.CLOEXEC})),
		resolve = RESOLVE_CACHED,
	}
	value: int
	value, error = linux_result(intrinsics.syscall(linux.SYS_openat2, LINUX_AT_FDCWD, uintptr(rawptr(path)), uintptr(&how), size_of(how)))
	return libc.FD(value), error
}

// The failures that are an answer whichever way it was asked: the cache also remembers what isn't there. Anything else is left for the pool to say.
@(private = "file")
is_answer :: proc "contextless" (error: libc.Errno) -> bool {
	return error == .ENOENT || error == .ENOTDIR || error == .EACCES
}

// `stat`, if it can be had without waiting.
@(private)
stat_quick :: proc "contextless" (on: abi.Blocking, path: cstring, info: ^libc.stat_t) -> (error: libc.Errno, answered: bool) {
	if !goes_to_pool(on) do return
	fd: libc.FD
	fd, error = open_cached(path, {.PATH})
	if error != nil do return error, is_answer(error)
	error = failure(libc.fstat(fd, info))
	libc.close(fd)
	return error, true
}

// A regular file opened to read, if that took no waiting, with how big it is. Otherwise -1, with why if that's the answer, or no error if the pool has to be
// asked.
@(private)
open_quick :: proc "contextless" (on: abi.Blocking, path: cstring) -> (fd: libc.FD, size: i64, error: libc.Errno) {
	if !goes_to_pool(on) do return -1, 0, nil
	fd, error = open_cached(path, {.NONBLOCK})
	if error != nil do return -1, 0, error if is_answer(error) else nil
	info: libc.stat_t = ---
	if libc.fstat(fd, &info) == .OK && libc.S_ISREG(info.st_mode) do return fd, i64(info.st_size), nil
	libc.close(fd)
	return -1, 0, nil
}

// `pread`, of only what's in memory already: as much of `into` as the file has from `at`. It isn't `done` if some of that isn't in memory, or if the file
// system can't say.
@(private = "file")
read_cached :: proc "contextless" (fd: libc.FD, into: []u8, at: i64) -> (got: int, done: bool) {
	RWF_NOWAIT :: 0x8
	for got < len(into) {
		rest := into[got:]
		to := libc.iovec{raw_data(rest), uint(len(rest))}
		n, error := linux_result(intrinsics.syscall(linux.SYS_preadv2, uintptr(fd), uintptr(&to), 1, uintptr(at + i64(got)), 0, RWF_NOWAIT))
		if error == .EINTR do continue
		if error != nil do return got, false
		if n == 0 do break
		got += n
	}
	return got, true
}

// A whole file, if it's small and in memory. Otherwise false, with `job.fd` left open for the pool to read from if it got that far. That saves opening it
// twice, and leaves closing it to the pool as well, since a file system that can't answer from memory might wait even for that.
@(private)
read_quick :: proc "contextless" (on: abi.Blocking, job: ^Read_Job) -> (answered: bool) {
	size: i64
	job.fd, size, job.error = open_quick(on, job.path)
	if job.fd < 0 do return job.error != nil
	if size > QUICK_MOST do return false
	// Once all of its size is read, one more byte says whether that was all of it. A file that has grown since, or one in /proc that says it's empty and isn't,
	// is the pool's. That byte's place is the NUL's otherwise.
	job.text, answered = take_cached(job.fd, int(size), 1, 0)
	return
}

// Up to `job.len` bytes from `job.at`, the same way.
@(private)
range_quick :: proc "contextless" (on: abi.Blocking, job: ^Range_Job) -> (answered: bool) {
	if job.len > QUICK_MOST do return false
	job.fd, _, job.error = open_quick(on, job.path)
	if job.fd < 0 do return job.error != nil
	job.text, answered = take_cached(job.fd, job.len, 0, job.at)
	return
}

// Up to `most` bytes, with a NUL after them, and the file closed. False, with it open, if they aren't all in memory, or if the file goes on into the `past`
// bytes after those.
@(private = "file")
take_cached :: proc "contextless" (fd: libc.FD, most, past: int, at: i64) -> (text: []u8, ok: bool) {
	bytes := ([^]u8)(libc.malloc(uint(most) + 1))
	if bytes == nil do return nil, false
	got, done := read_cached(fd, bytes[:most + past], at)
	if !done || got > most {
		libc.free(bytes)
		return nil, false
	}
	libc.close(fd)
	bytes[got] = 0
	return bytes[:got], true
}

// What's in memory of an open file, if the call would go to the pool, and whether that's all there is to read.
@(private)
read_cached_first :: proc "contextless" (on: abi.Blocking, fd: libc.FD, into: []u8, at: i64) -> (got: int, done: bool) {
	if !goes_to_pool(on) do return 0, len(into) == 0
	return read_cached(fd, into, at)
}

// `rename`, failing with EEXIST if anything is at `to`, in one step where the file system can say that. It answers `can` false where it can't.
@(private)
rename_if_new :: proc "contextless" (from, to: cstring) -> (error: libc.Errno, can: bool) {
	RENAME_NOREPLACE :: 1
	_, error = linux_result(
		intrinsics.syscall(linux.SYS_renameat2, LINUX_AT_FDCWD, uintptr(rawptr(from)), LINUX_AT_FDCWD, uintptr(rawptr(to)), RENAME_NOREPLACE),
	)
	return error, error != .EINVAL && error != .ENOSYS && error != .EOPNOTSUPP
}

// Has the kernel copy up to `most` bytes at `offset` in both files, sharing the blocks on a file system that can, such as Btrfs and XFS, or copying on the
// server for NFS.
@(private)
copy_in_kernel :: proc "contextless" (from, to: libc.FD, offset: i64, most: int) -> (n: int, error: libc.Errno) {
	from_offset, to_offset := offset, offset
	return linux_result(
		intrinsics.syscall(linux.SYS_copy_file_range, uintptr(from), uintptr(&from_offset), uintptr(to), uintptr(&to_offset), uintptr(most), 0),
	)
}

@(private = "file")
LINUX_AT_FDCWD :: ~uintptr(99) // -100, as the kernel gets it

// What a system call returns has why it failed in it, as a small negative number.
@(private = "file")
linux_result :: #force_inline proc "contextless" (returned: uintptr) -> (value: int, error: libc.Errno) {
	value = int(returned)
	if value < 0 do return -1, libc.Errno(-value)
	return
}
