package core

import "base:intrinsics"
import "core:c"

import "../abi"
import "../libc"

// Every call of `fs` that's done in one go. file_jobs.odin has the longer ones.

// Set only by a test program that `sloppy test --watch` is choosing tests from, and by a program run `--limited` to make a package. It's told each path that's
// looked at or read, before it is, and when a process is started, the program it runs with its length negated, or nil where that's looked for on PATH: a test
// that depends on those can't be skipped just because its code is unchanged.
@(export)
sl_test_reads: proc "c" (path: cstring, len: i64)

// A program with tasks sets this as it starts: `read` or `write` of a descriptor that doesn't wait, such as a FIFO's, which parks only the task until it's
// ready. `fs` reads and writes what isn't a file or a directory through it, in the task that asked, as a pool thread could wait on it for good. With `bytes`
// nil it's done with the descriptor, before it's closed, and with `len` 0 it only waits until there's something to read or the other end has gone. -1 with
// ECANCELED if the task was stopped while it waited.
@(export)
sl_fd_io_hook: proc "c" (fd: i32, bytes: rawptr, len: uint, write: bool) -> i64

@(private)
tell_read :: #force_inline proc "contextless" (path: ^abi.String) {
	if sl_test_reads != nil do sl_test_reads(cstring(path.bytes), path.len)
}

// Does `work` here, or on the blocking pool in a program with tasks, while the task that asked waits. So what it's given has to be plain C strings and buffers:
// it may run on another thread, and counts aren't atomic.
@(private)
work_on :: #force_inline proc "contextless" (on: abi.Blocking, job: ^$Job, $work: proc "contextless" (job: ^Job)) {
	run :: proc "c" (job: rawptr) {
		work((^Job)(job))
	}
	if on != nil do on(run, job)
	else do run(job)
}

// "can't read notes.txt: No such file or directory". A long path is cut short so that the reason fits.
@(private = "file")
path_error :: proc "contextless" (what: string, path: ^abi.String, why: string) -> ^abi.String {
	room: [1200]u8 = ---
	text, _ := fit_into(room[:], what, " ", path_shown(cstring(path.bytes)), ": ", why)
	return sl_string_copy_valid(raw_data(text), i64(len(text)))
}

@(private)
path_shown :: proc "contextless" (path: cstring) -> string {
	shown := text_in(path)
	return shown[:min(len(shown), 1024)]
}

@(export)
sl_file_error :: proc "c" (what: cstring, path: ^abi.String, code: i32) -> ^abi.String {
	return path_error(text_in(what), path, text_in(libc.strerror(libc.Errno(code))))
}

@(export)
sl_not_text_error :: proc "c" (path: ^abi.String) -> ^abi.String {
	return path_error("can't read", path, "it isn't valid UTF-8 text, so read it with `fs.readBytes`")
}

// Why a call failed, or nil if it didn't.
@(private = "file")
error_of :: proc "contextless" (what: cstring, path: ^abi.String, error: libc.Errno) -> ^abi.String {
	return sl_file_error(what, path, i32(error)) if error != nil else nil
}

@(private)
failure :: #force_inline proc "contextless" (said: libc.result) -> libc.Errno {
	return .NONE if said == .OK else libc.errno()
}

@(private)
mode_of :: #force_inline proc "contextless" (bits: u32) -> libc.mode_t {
	return transmute(libc.mode_t)Mode_Number(bits)
}

@(private)
Mode_Number :: intrinsics.type_bit_set_underlying_type(libc.mode_t)

@(private)
nanoseconds :: #force_inline proc "contextless" (time: libc.timespec) -> i64 {
	return i64(time.tv_sec) * 1e9 + i64(time.tv_nsec)
}

// What of a mode `chmod` can set.
@(private)
permissions :: #force_inline proc "contextless" (mode: libc.mode_t) -> libc.mode_t {
	return mode - libc.S_IFMT
}

// A program that this one starts never has what it opened. `fd` is -1 if it couldn't.
@(private)
open_at :: proc "contextless" (folder: libc.FD, path: cstring, flags: libc.O_Flags, mode := libc.mode_t{}) -> (fd: libc.FD, error: libc.Errno) {
	fd = libc.openat(folder, path, flags + {.CLOEXEC}, mode)
	if fd < 0 do error = libc.errno()
	return
}

// On the blocking pool, a FIFO or a device that never answers would hold one of its few threads for good, and a path can come from a client. So there, opening
// doesn't wait, and only regular files go on. A directory gets on to the error reading it gives. Where the caller `can_wait`, a FIFO, a socket or a terminal is
// opened too, and `waits` says so: the task that asked reads or writes it, through `sl_fd_io_hook`, which parks only that task until it's ready. Any other
// device is still refused, as one such as /dev/zero would be read without end.
@(private = "file")
open_file :: proc "contextless" (path: cstring, flags: libc.O_Flags, on_pool: bool, can_wait := false) -> (fd: libc.FD, waits: bool, error: libc.Errno) {
	fd, error = open_at(libc.AT_FDCWD, path, flags + {.NONBLOCK} if on_pool else flags, mode_of(0o666))
	if error != nil || !on_pool do return
	info: libc.stat_t = ---
	if libc.fstat(fd, &info) == .OK {
		mode := info.st_mode
		if libc.S_ISREG(mode) || libc.S_ISDIR(mode) do return
		waits = libc.S_ISFIFO(mode) || libc.S_ISSOCK(mode) || libc.S_ISCHR(mode) && bool(libc.isatty(fd))
		if waits && can_wait && sl_fd_io_hook != nil do return
	}
	libc.close(fd)
	return -1, false, .EINVAL
}

// Everything a descriptor has to give, with a NUL after it, in `room` bytes to begin with. One that `waits` is read by the task that asked.
@(private = "file")
read_all :: proc "contextless" (fd: libc.FD, room: int, waits: bool) -> (text: []u8, error: libc.Errno) {
	room, length := room, 0
	bytes := ([^]u8)(libc.malloc(uint(room)))
	if bytes == nil do return nil, .ENOMEM
	defer if error != nil do libc.free(bytes)
	// A FIFO opened without waiting reads as ended until something opens it to write, where opening it to wait for that would have waited. So the first end
	// that comes before anything's been read waits for a writer, once.
	info: libc.stat_t = ---
	for_writer := waits && libc.fstat(fd, &info) == .OK && libc.S_ISFIFO(info.st_mode)
	for {
		left := uint(room - length - 1)
		got := sl_fd_io_hook(i32(fd), bytes[length:], left, false) if waits else i64(libc.read(fd, bytes[length:], left))
		if got < 0 {
			if why := libc.errno(); why != .EINTR do return nil, why
			continue
		}
		if got == 0 {
			if !for_writer || length > 0 do break
			for_writer = false
			if sl_fd_io_hook(i32(fd), bytes, 0, false) < 0 do return nil, libc.errno()
			continue
		}
		length += int(got)
		if length + 1 < room do continue
		if room > max(int) / 2 do return nil, .ENOMEM // which an `int` is long enough for, except as WebAssembly
		grown := libc.realloc(bytes, uint(room) * 2)
		if grown == nil do return nil, .ENOMEM
		bytes, room = ([^]u8)(grown), room * 2
	}
	bytes[length] = 0
	return bytes[:length], nil
}

@(private = "file")
write_all :: proc "contextless" (fd: libc.FD, text: []u8, waits := false) -> libc.Errno {
	for left := text; len(left) > 0; {
		n := sl_fd_io_hook(i32(fd), raw_data(left), uint(len(left)), true) if waits else i64(libc.write(fd, raw_data(left), uint(len(left))))
		if n == 0 do return .EIO
		if n > 0 do left = left[n:]
		else if why := libc.errno(); why != .EINTR do return why
	}
	return nil
}

// Some file systems only say as it's closed that what was written didn't get there.
@(private)
close_written :: proc "contextless" (fd: libc.FD, error: libc.Errno) -> libc.Errno {
	why := failure(libc.close(fd))
	return error if error != nil else why
}

@(private)
Read_Job :: struct {
	path:    cstring,
	on_pool: bool,
	waits:   bool, // `fd` is open, and for the task that asked to read
	fd:      libc.FD, // open already, by a try that got no further, or -1
	text:    []u8,
	error:   libc.Errno,
}

@(private = "file")
read_job :: proc "contextless" (job: ^Read_Job) {
	if job.fd < 0 {
		job.fd, job.waits, job.error = open_file(job.path, {}, job.on_pool, can_wait = true)
		if job.error != nil || job.waits do return
	}
	job.text, job.error = read_all(job.fd, 65536, waits = false)
	libc.close(job.fd)
}

@(export)
sl_read_file :: proc "c" (path: ^abi.String, text: bool, on: abi.Blocking) -> (out: abi.File_Result) { // `text`: it has to be valid UTF-8
	tell_read(path)
	job := Read_Job {
		path    = cstring(path.bytes),
		on_pool = on != nil,
		fd      = -1,
		error   = .EINVAL,
	}
	if !has_nul(path) && !read_quick(on, &job) do work_on(on, &job, read_job)
	if job.waits {
		job.text, job.error = read_all(job.fd, 4096, waits = true)
		sl_fd_io_hook(i32(job.fd), nil, 0, false)
		libc.close(job.fd)
	}
	if job.error != nil {
		out.error = error_of("can't read", path, job.error)
	} else if text && !sl_utf8_valid(raw_data(job.text), i64(len(job.text))) {
		out.error = sl_not_text_error(path)
		libc.free(raw_data(job.text))
	} else {
		out.text = sl_string_take(raw_data(job.text), i64(len(job.text)))
	}
	release(path)
	return
}

@(private)
Range_Job :: struct {
	path:    cstring,
	at:      i64,
	len:     int,
	on_pool: bool,
	fd:      libc.FD, // open already, by a try that got no further, or -1
	text:    []u8,
	error:   libc.Errno,
}

// Up to `len` bytes from `at`, as many as the file has there, so a file still being written is read to where it ends.
@(private = "file")
range_job :: proc "contextless" (job: ^Range_Job) {
	if job.fd < 0 {
		job.fd, _, job.error = open_file(job.path, {}, job.on_pool)
		if job.error != nil do return
	}
	defer libc.close(job.fd)
	bytes := ([^]u8)(libc.malloc(uint(job.len) + 1))
	if bytes == nil do libc.abort()
	got: int
	got, job.error = read_at(job.fd, bytes[:job.len], job.at)
	if job.error != nil {
		libc.free(bytes)
		return
	}
	bytes[got] = 0
	job.text = bytes[:got]
}

// As much of `into` as the file has from `at`.
@(private = "file")
read_at :: proc "contextless" (fd: libc.FD, into: []u8, at: i64) -> (got: int, error: libc.Errno) {
	for got < len(into) {
		rest := into[got:]
		n := libc.pread(fd, raw_data(rest), uint(len(rest)), libc.off_t(at + i64(got)))
		if n == 0 do break
		if n > 0 do got += int(n)
		else if why := libc.errno(); why != .EINTR do return got, why
	}
	return
}

@(export)
sl_read_range :: proc "c" (path: ^abi.String, at, length: i64, on: abi.Blocking) -> (out: abi.File_Result) {
	tell_read(path)
	job := Range_Job {
		path    = cstring(path.bytes),
		at      = at,
		len     = fit(int, length),
		on_pool = on != nil,
		fd      = -1,
		error   = .EINVAL,
	}
	if !has_nul(path) && at >= 0 && length >= 0 {
		job.error = nil
		if !range_quick(on, &job) do work_on(on, &job, range_job)
	}
	if job.error != nil do out.error = error_of("can't read", path, job.error)
	else do out.text = sl_string_take(raw_data(job.text), i64(len(job.text)))
	release(path)
	return
}

// A regular file opened to read, for a library that sends it itself, with its size: the descriptor, or -1 with `errno` saying why. Closing it is the caller's,
// and the path is only lent.
@(export)
sl_fs_open_read :: proc "c" (path: ^abi.String, size: ^i64, on: abi.Blocking) -> i32 {
	Open_Job :: struct {
		path:  cstring,
		fd:    libc.FD,
		size:  i64,
		error: libc.Errno,
	}
	if has_nul(path) {
		libc.errno(.EINVAL)
		return -1
	}
	tell_read(path)
	job := Open_Job {
		path = cstring(path.bytes),
	}
	job.fd, job.size, job.error = open_quick(on, job.path)
	if job.fd < 0 && job.error == nil {
		work_on(on, &job, proc "contextless" (job: ^Open_Job) {
			job.fd, _, job.error = open_file(job.path, {.NONBLOCK}, on_pool = true)
			if job.error != nil do return
			info: libc.stat_t = ---
			if libc.fstat(job.fd, &info) == .OK && libc.S_ISREG(info.st_mode) {
				job.size = i64(info.st_size)
				return
			}
			libc.close(job.fd)
			job.fd, job.error = -1, .EISDIR
		})
	}
	size^ = job.size
	libc.errno(job.error)
	return i32(job.fd)
}

// `len` bytes of an open file from `at`, or fewer at its end or on an error: how many. What's in memory is read without waiting, and only the rest on the pool.
@(export)
sl_fs_pread :: proc "c" (fd: i32, into: [^]u8, room: uint, at: i64, on: abi.Blocking) -> i64 {
	Pread_Job :: struct {
		fd:   libc.FD,
		into: []u8,
		at:   i64,
		got:  int,
	}
	job := Pread_Job {
		fd   = libc.FD(fd),
		into = into[:room],
		at   = at,
	}
	done: bool
	job.got, done = read_cached_first(on, job.fd, job.into, at)
	if !done {
		work_on(on, &job, proc "contextless" (job: ^Pread_Job) {
			more, _ := read_at(job.fd, job.into[job.got:], job.at + i64(job.got))
			job.got += more
		})
	}
	return i64(job.got)
}

@(private = "file")
Write_Job :: struct {
	path:    cstring,
	text:    []u8,
	flags:   libc.O_Flags,
	on_pool: bool,
	waits:   bool, // `fd` is open, and for the task that asked to write
	fd:      libc.FD,
	error:   libc.Errno,
}

@(private = "file")
write_job :: proc "contextless" (job: ^Write_Job) {
	job.fd, job.waits, job.error = open_file(job.path, job.flags + {.WRONLY, .CREAT}, job.on_pool, can_wait = true)
	if job.error != nil || job.waits do return
	job.error = close_written(job.fd, write_all(job.fd, job.text))
}

// These take what they're given, and return nil if they did what was asked, or otherwise why not.
@(export)
sl_write_file :: proc "c" (path, text: ^abi.String, how: abi.Write_How, on: abi.Blocking) -> (error: ^abi.String) {
	job := Write_Job {
		path    = cstring(path.bytes),
		text    = bytes_of(text),
		on_pool = on != nil,
		error   = .EINVAL,
	}
	what: cstring
	switch how {
	case .Over: what, job.flags = "can't write", {.TRUNC}
	case .Create: what, job.flags = "can't create", {.EXCL}
	case .Append: what, job.flags = "can't append to", {.APPEND}
	}
	if !has_nul(path) do work_on(on, &job, write_job)
	if job.waits {
		job.error = write_all(job.fd, job.text, waits = true)
		sl_fd_io_hook(i32(job.fd), nil, 0, true)
		job.error = close_written(job.fd, job.error)
	}
	error = error_of(what, path, job.error)
	release(path)
	release(text)
	return
}

// The same, replacing the file in one step.
@(export)
sl_write_atomic :: proc "c" (path, text: ^abi.String, on: abi.Blocking) -> (error: ^abi.String) {
	job := Write_Job {
		path  = cstring(path.bytes),
		text  = bytes_of(text),
		error = .EINVAL,
	}
	if !has_nul(path) {
		work_on(on, &job, proc "contextless" (job: ^Write_Job) {
			job.error = replace_file(job.path, job.text)
		})
	}
	error = error_of("can't write", path, job.error)
	release(path)
	release(text)
	return
}

// The text goes to a hidden file beside `path`, which is synced and renamed over it, and then the directory is synced so the new name lasts through a crash
// too. It has the mode of the file it replaces, and through a link, the file at the end of it is replaced. Until the rename, `path` is as it was, and anything
// that fails removes the hidden file.
@(private = "file")
replace_file :: proc "contextless" (path: cstring, text: []u8) -> libc.Errno {
	path := path
	linked: cstring
	defer plain_free(linked)
	old: libc.stat_t = ---
	replaces := libc.lstat(path, &old) == .OK
	if replaces && libc.S_ISLNK(old.st_mode) {
		linked = libc.realpath(path)
		if linked != nil do path = linked
		replaces = linked != nil && libc.stat(path, &old) == .OK
	}
	whole := text_in(path)
	slash := last_of(whole, '/')
	folder := "." if slash < 0 else "/" if slash == 0 else whole[:slash]
	temporary: Plain_Text
	defer libc.free(temporary.items)
	fd: libc.FD
	error: libc.Errno
	for _ in 0 ..< NAMES_TRIED {
		hidden_name(&temporary, folder, whole[slash + 1:], "write")
		fd, error = open_at(libc.AT_FDCWD, plain_c(temporary), {.WRONLY, .CREAT, .EXCL}, permissions(old.st_mode) if replaces else mode_of(0o666))
		if error != .EEXIST do break
	}
	if error != nil do return error
	if replaces do error = failure(libc.fchmod(fd, permissions(old.st_mode))) // the umask took bits away
	if error == nil do error = write_all(fd, text)
	if error == nil do error = failure(libc.fsync(fd))
	error = close_written(fd, error)
	if error == nil && libc.rename(plain_c(temporary), path) != 0 do error = libc.errno()
	if error != nil {
		libc.unlink(plain_c(temporary))
		return error
	}
	plain_set(&temporary, folder)
	if fd, _ = open_at(libc.AT_FDCWD, plain_c(temporary), {.DIRECTORY}); fd >= 0 {
		error = failure(libc.fsync(fd))
		libc.close(fd)
	}
	return error if error != .EINVAL else nil // as a file system says that can't sync a directory
}

// How many names are tried for something new, where each may turn out to be taken.
@(private)
NAMES_TRIED :: 100

// A name of its own in `folder` for what will be `name` there, starting with a `.` so it's hidden.
@(private)
hidden_name :: proc "contextless" (into: ^Plain_Text, folder, name, purpose: string) {
	@(static) made: u32
	plain_set(into, folder, "" if folder == "/" else "/", ".", name[:min(len(name), 100)], ".sloppy-", purpose, "-")
	plain_add_number(into, u64(libc.getpid()))
	plain_add(into, "-")
	plain_add_number(into, u64(intrinsics.atomic_add(&made, 1)))
}

// `fs.createTempFile` and `fs.createTempDir`: a new file or directory in `dir`, named `prefix` and ten random letters and digits. It's made only if nothing has
// that name, so no one else can have put something there first. Only its owner can read it or go into it.
@(export)
sl_fs_temp :: proc "c" (dir, prefix: ^abi.String, directory: bool, error: ^^abi.String, on: abi.Blocking) -> (out: ^abi.String) {
	Temp_Job :: struct {
		folder, prefix: cstring,
		directory:      bool,
		made:           Plain_Text,
		error:          libc.Errno,
	}
	job := Temp_Job {
		folder    = cstring(dir.bytes),
		prefix    = cstring(prefix.bytes),
		directory = directory,
		error     = .EINVAL,
	}
	if !has_nul(dir) && !has_nul(prefix) {
		work_on(on, &job, proc "contextless" (job: ^Temp_Job) {
			LETTERS :: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
			letters := LETTERS
			folder := text_in(job.folder)
			for _ in 0 ..< NAMES_TRIED {
				random: [10]u8 = ---
				job.error = failure(libc.getentropy(&random, len(random)))
				if job.error != nil do return
				for &b in random do b = letters[int(b) % len(letters)]
				plain_set(&job.made, folder, "" if folder != "" && folder[len(folder) - 1] == '/' else "/", text_in(job.prefix), string(random[:]))
				if job.directory {
					job.error = failure(libc.mkdir(plain_c(job.made), mode_of(0o700)))
				} else {
					fd: libc.FD
					fd, job.error = open_at(libc.AT_FDCWD, plain_c(job.made), {.WRONLY, .CREAT, .EXCL}, mode_of(0o600))
					if fd >= 0 do libc.close(fd)
				}
				if job.error != .EEXIST do break
			}
		})
	}
	if job.error != nil do error^ = error_of("can't make a directory in" if directory else "can't make a file in", dir, job.error)
	else do out = string_of(plain_c(job.made))
	libc.free(job.made.items)
	release(dir)
	release(prefix)
	return
}

// What `readdir` already knows, so that walking a tree doesn't take a `stat` for every file. A link isn't a directory, whatever's at the other end of it.
@(private)
is_directory :: proc "contextless" (dir: libc.DIR, entry: ^libc.dirent) -> bool {
	if entry.d_type != .UNKNOWN do return entry.d_type == .DIR
	info: libc.stat_t = ---
	return libc.fstatat(libc.dirfd(dir), entry_name(entry), &info, {.SYMLINK_NOFOLLOW}) == .OK && libc.S_ISDIR(info.st_mode)
}

@(private)
entry_name :: #force_inline proc "contextless" (entry: ^libc.dirent) -> cstring {
	return cstring(&entry.d_name[0])
}

// The next entry that isn't the directory itself or what it's in, or nil at the end or if that can't be read.
@(private)
next_entry :: proc "contextless" (dir: libc.DIR) -> (entry: ^libc.dirent, error: libc.Errno) {
	for {
		libc.errno(.NONE)
		entry = libc.readdir(dir)
		if entry == nil do return nil, libc.errno()
		if name := &entry.d_name; name[0] != '.' || name[1] != 0 && (name[1] != '.' || name[2] != 0) do return
	}
}

// Sorted, so a program behaves the same on every file system, and without `.` and `..`. `marked` puts a `/` after each directory's name.
@(export)
sl_list_dir :: proc "c" (path: ^abi.String, marked: bool, out: ^abi.String_List, on: abi.Blocking) -> (error: ^abi.String) {
	List_Job :: struct {
		path:   cstring,
		marked: bool,
		names:  Pile(cstring),
		error:  libc.Errno,
	}
	tell_read(path)
	job := List_Job {
		path   = cstring(path.bytes),
		marked = marked,
		error  = .EINVAL,
	}
	if !has_nul(path) {
		work_on(on, &job, proc "contextless" (job: ^List_Job) {
			dir := libc.opendir(job.path)
			if dir == nil {
				job.error = libc.errno()
				return
			}
			defer libc.closedir(dir)
			for {
				entry: ^libc.dirent
				entry, job.error = next_entry(dir)
				if entry == nil do break
				name: Plain_Text
				plain_add(&name, text_in(entry_name(entry)), "/" if job.marked && is_directory(dir, entry) else "")
				push(&job.names, plain_c(name))
			}
			sort(job.names, proc "c" (a, b: rawptr) -> c.int {
				return libc.strcmp((^cstring)(a)^, (^cstring)(b)^)
			})
		})
	}
	error = error_of("can't list", path, job.error)
	for name in all(job.names) {
		if error == nil do push_string(out, string_of(name))
		plain_free(name)
	}
	libc.free(job.names.items)
	release(path)
	return
}

// What `stat` says of a path, or why it can't.
@(private = "file")
stat_of :: proc "contextless" (path: ^abi.String, info: ^libc.stat_t, on: abi.Blocking) -> libc.Errno {
	Stat_Job :: struct {
		path:  cstring,
		info:  ^libc.stat_t,
		error: libc.Errno,
	}
	tell_read(path)
	job := Stat_Job{cstring(path.bytes), info, .EINVAL}
	if has_nul(path) do return job.error
	answered: bool
	if job.error, answered = stat_quick(on, job.path, info); !answered {
		work_on(on, &job, proc "contextless" (job: ^Stat_Job) {
			job.error = failure(libc.stat(job.path, job.info))
		})
	}
	return job.error
}

@(export)
sl_path_exists :: proc "c" (path: ^abi.String, on: abi.Blocking) -> bool {
	info: libc.stat_t = ---
	defer release(path)
	return stat_of(path, &info, on) == nil
}

@(export)
sl_path_is_file :: proc "c" (path: ^abi.String, on: abi.Blocking) -> bool {
	info: libc.stat_t = ---
	defer release(path)
	return stat_of(path, &info, on) == nil && libc.S_ISREG(info.st_mode)
}

@(export)
sl_path_is_dir :: proc "c" (path: ^abi.String, on: abi.Blocking) -> bool {
	info: libc.stat_t = ---
	defer release(path)
	return stat_of(path, &info, on) == nil && libc.S_ISDIR(info.st_mode)
}

@(export)
sl_fs_mtime :: proc "c" (path: ^abi.String, nanos: ^i64, on: abi.Blocking) -> ^abi.String {
	info: libc.stat_t = ---
	defer release(path)
	if error := stat_of(path, &info, on); error != nil do return error_of("can't look at", path, error)
	nanos^ = nanoseconds(info.st_mtim)
	return nil
}

@(export)
sl_fs_size :: proc "c" (path: ^abi.String, bytes: ^i64, on: abi.Blocking) -> ^abi.String {
	info: libc.stat_t = ---
	defer release(path)
	if error := stat_of(path, &info, on); error != nil do return error_of("can't look at", path, error)
	bytes^ = i64(info.st_size)
	return nil
}

@(export)
sl_fs_real_path :: proc "c" (path: ^abi.String, error: ^^abi.String, on: abi.Blocking) -> ^abi.String {
	Real_Job :: struct {
		path, real: cstring,
		error:      libc.Errno,
	}
	tell_read(path)
	defer release(path)
	job := Real_Job{cstring(path.bytes), nil, .EINVAL}
	if !has_nul(path) {
		work_on(on, &job, proc "contextless" (job: ^Real_Job) {
			job.real = libc.realpath(job.path)
			job.error = libc.errno() if job.real == nil else nil
		})
	}
	if job.error != nil {
		error^ = error_of("can't find", path, job.error)
		return nil
	}
	defer plain_free(job.real)
	return string_of(job.real)
}

// What the calls share that take paths and only have to say how it went.
@(private = "file")
Path_Job :: struct {
	path, to: cstring,
	error:    libc.Errno,
}

@(private = "file")
call_with :: proc "contextless" (what: cstring, path: ^abi.String, on: abi.Blocking, $work: proc "contextless" (job: ^Path_Job)) -> ^abi.String {
	defer release(path)
	job := Path_Job {
		path  = cstring(path.bytes),
		error = .EINVAL,
	}
	if !has_nul(path) do work_on(on, &job, work)
	return error_of(what, path, job.error)
}

@(export)
sl_fs_rename :: proc "c" (from, to: ^abi.String, on: abi.Blocking) -> ^abi.String {
	defer release(from)
	defer release(to)
	job := Path_Job{cstring(from.bytes), cstring(to.bytes), .EINVAL}
	if !has_nul(from) && !has_nul(to) {
		work_on(on, &job, proc "contextless" (job: ^Path_Job) {
			job.error = nil if libc.rename(job.path, job.to) == 0 else libc.errno()
		})
	}
	return error_of("can't rename", from, job.error)
}

@(export)
sl_fs_remove :: proc "c" (path: ^abi.String, on: abi.Blocking) -> ^abi.String {
	return call_with("can't delete", path, on, proc "contextless" (job: ^Path_Job) {
		job.error = nil if libc.remove(job.path) == 0 else libc.errno()
	})
}

// fsync: what's been written to it, on the disk.
@(export)
sl_fs_sync :: proc "c" (path: ^abi.String, on: abi.Blocking) -> ^abi.String {
	return call_with("can't sync", path, on, proc "contextless" (job: ^Path_Job) {
		fd: libc.FD
		fd, _, job.error = open_file(job.path, {}, on_pool = true)
		if job.error != nil do return
		job.error = failure(libc.fsync(fd))
		libc.close(fd)
	})
}

// Each level in turn, where one that's already there is fine. Only the last has to end up being a directory, and if an earlier one isn't, making what's under
// it says so.
@(export)
sl_fs_mkdir :: proc "c" (path: ^abi.String, on: abi.Blocking) -> ^abi.String {
	return call_with("can't make", path, on, proc "contextless" (job: ^Path_Job) {
		job.error = make_directories(job.path)
	})
}

@(private = "file")
make_directories :: proc "contextless" (path: cstring) -> libc.Errno {
	if text_in(path) == "" do return .ENOENT
	copied := plain_copy(path)
	defer plain_free(copied)
	levels := ([^]u8)(copied)
	for at := 1; levels[at] != 0; at += 1 {
		if levels[at] != '/' do continue
		levels[at] = 0
		error := failure(libc.mkdir(copied, mode_of(0o777)))
		levels[at] = '/'
		if error != nil && error != .EEXIST do return error
	}
	error := failure(libc.mkdir(copied, mode_of(0o777)))
	info: libc.stat_t = ---
	return nil if error == .EEXIST && libc.stat(copied, &info) == .OK && libc.S_ISDIR(info.st_mode) else error
}
