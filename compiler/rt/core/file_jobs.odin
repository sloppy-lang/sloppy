package core

import "core:c"

import "../abi"
import "../libc"

// `fs`'s longer work: what's at a path or at every entry of a directory, a file system's space, a change of mode, removing a tree, and a copy or a move. The
// prelude makes a job, runs it a step at a time with `sl_fs_job_run`, and reads what came of it. A step is made on the blocking pool, so a job is all plain
// memory, and it stops after STEP_NS, or once a copy has moved STEP_BYTES. Between two steps a copy says how far it's got and the task gives way, and a
// cancelled one stops there. A look, a listing, a space and a mode are one step each.
//
// A copy is made under a hidden name beside where it's going, and takes its real name only once it's whole, so nothing half-written is ever at `to`, whatever
// stops it. Stopping part-way removes what it made: `sl_fs_job_undo` has the steps after it do that, which the prelude runs as it unwinds, so the other tasks
// run meanwhile. A job freed before then does it all at once. Nothing here follows a link, except to say what's at the end of one.

@(private = "file")
STEP_NS :: 50 * 1e6
@(private)
STEP_BYTES :: 16 << 20
@(private = "file")
STEP_LOOKS :: 1000 // entries a step looks at in a simulated test, in place of a time
@(private = "file")
KERNEL_CHUNK :: 4 << 20 // copied at once by the kernel
@(private = "file")
BUFFER_BYTES :: 1 << 20 // read and written at once where it can't
@(private = "file")
FAILURES_SHOWN :: 5 // that a removal names, before saying how many more there were

// The prelude has these by number.
@(private)
Job_Kind :: enum {
	Info,
	List,
	Space,
	Mode,
	Remove,
	Copy,
	Move,
}

// So are these, and -1 is what a link with nothing at its end leads to.
@(private = "file")
File_Kind :: enum {
	Nothing = -1,
	File,
	Directory,
	Link,
	Other,
}

// Where a job has got to. A copy goes through these in order as far as Clear, which is only for what it replaced. A move that had to copy then removes what it
// moved, in Source, which is also all a removal is. Undo is what a copy stopped part-way does instead. The rest go from Start to Done in one step.
@(private = "file")
Job_Stage :: enum {
	Start,
	Scan,
	Copy,
	Settle,
	Place,
	Clear,
	Source,
	Undo,
	Done,
}

// What `fs.info` says of something.
@(private = "file")
Entry :: struct {
	name, target:             cstring, // `target` only for a link
	kind, target_kind:        File_Kind,
	size, allocated:          i64, // in bytes, where a file with holes has fewer allocated than its size
	mtime:                    i64,
	mode:                     i64,
	device, inode, hard_links: i64,
}

// One thing found under what's copied, as it was when it was found.
@(private = "file")
Item :: struct {
	path:   int, // where its path under what's copied starts in the job's `found`: an empty one for that itself
	mode:   libc.mode_t,
	device: libc.dev_t,
	size:   i64,
	times:  [2]libc.timespec, // when it was last read and written
}

// A directory open in a walk: how long the path was at it, and where its entries' names start after that.
@(private = "file")
Walk_Level :: struct {
	dir:           libc.DIR,
	length, names: int,
}

// Where a walk down a tree has got to, so a step can stop anywhere in it and the next go on.
@(private = "file")
Walk :: struct {
	path:    Plain_Text,
	levels:  Pile(Walk_Level), // from the top down
	started: bool,
	own:     bool, // a tree that the job made, whose directories it can make writable to empty them
}

Fs_Job :: struct {
	kind:                                Job_Kind,
	stage:                               Job_Stage,
	path, to:                            cstring, // what it was given: a path, or where a copy or a move is from and to
	error:                               Plain_Text, // why it failed, once it has
	number:                              i64, // a mode to set
	replace, begun, copying, stopping:   bool,
	entries:                             Pile(Entry),
	bytes, total_bytes, used_bytes:      i64, // copied so far and in all, or a file system's free, total and used space
	step_ends, step_bytes, step_looks:   i64,
	items:                               Pile(Item),
	found:                               Plain_Text, // their paths, each with a NUL after it
	done_items, settled:                 int, // how many are copied, and then how many directories' modes and times are still to be set, from the last
	to_folder, to_name:                  Plain_Text, // where the hidden names go, and what they have in them
	hidden:                              Plain_Text, // the one a copy is made under, until it has its own
	aside:                               Plain_Text, // what was at `to` before, moved out of the way to be removed
	from_fd, to_fd:                      libc.FD, // the file being copied, part-way
	offset:                              i64,
	through_buffer:                      bool, // the kernel couldn't copy it, so it's read and written
	buffer:                              [^]u8,
	from_path, to_path:                  Plain_Text,
	walk:                                Walk,
	failures:                            int, // what a removal couldn't remove, and the first few of them in words
	failed:                              Plain_Text,
}

// Whether this step has done its share. In a simulated test that's a count and never the clock, so a seed takes the same steps each time it's run.
@(private = "file")
step_spent :: proc "contextless" (job: ^Fs_Job) -> bool {
	if job.step_bytes >= STEP_BYTES do return true
	when SIM {
		job.step_looks += 1
		return job.step_looks > STEP_LOOKS
	} else {
		return now_ns() >= job.step_ends
	}
}

@(private = "file")
step_begin :: proc "contextless" (job: ^Fs_Job, ends: i64) {
	job.step_ends, job.step_bytes, job.step_looks = ends, 0, 0
}

@(private = "file")
has_failed :: #force_inline proc "contextless" (job: ^Fs_Job) -> bool {
	return job.error.count > 0
}

// "what path: why", with a long path cut short. Only the first is kept.
@(private = "file")
fail_why :: proc "contextless" (job: ^Fs_Job, what: string, path: cstring, why: string) {
	if !has_failed(job) do plain_add(&job.error, what, " ", path_shown(path), ": ", why)
}

@(private = "file")
fail_with :: proc "contextless" (job: ^Fs_Job, what: string, path: cstring, error: libc.Errno) {
	fail_why(job, what, path, text_in(libc.strerror(error)))
}

// What failed, where it was with what's read, or with where it's copied to.
@(private = "file")
doing :: proc "contextless" (job: ^Fs_Job) -> string {
	switch job.kind {
	case .List: return "can't list"
	case .Mode: return "can't change the mode of"
	case .Remove: return "can't remove"
	case .Copy: return "can't copy"
	case .Move: return "can't move"
	case .Info, .Space:
	}
	return "can't look at"
}

@(private = "file")
doing_to :: proc "contextless" (job: ^Fs_Job) -> string {
	#partial switch job.kind {
	case .Copy: return "can't copy to"
	case .Move: return "can't move to"
	}
	return doing(job)
}

// `base`, and `under` it if there's anything to add.
@(private = "file")
set_path :: proc "contextless" (into: ^Plain_Text, base, under: cstring) {
	folder, name := text_in(base), text_in(under)
	slash := "" if name == "" || folder != "" && folder[len(folder) - 1] == '/' else "/"
	plain_set(into, folder, slash, name)
}

@(private = "file")
file_kind :: proc "contextless" (mode: libc.mode_t) -> File_Kind {
	if libc.S_ISREG(mode) do return .File
	if libc.S_ISDIR(mode) do return .Directory
	if libc.S_ISLNK(mode) do return .Link
	return .Other
}

// What a link says, as it was written. Its own size is how long that is, except on a file system that says 0.
@(private = "file")
read_link :: proc "contextless" (folder: libc.FD, name: cstring, size: i64) -> (text: cstring, error: libc.Errno) {
	room := int(size) + 1 if size > 0 else 256
	for {
		bytes := raw_data(space(u8, room))
		n := libc.readlinkat(folder, name, bytes, uint(room))
		if n >= 0 && int(n) < room {
			bytes[n] = 0
			return cstring(bytes), nil
		}
		error = libc.errno()
		libc.free(bytes)
		if n < 0 do return nil, error
		room *= 2
	}
}

// What's at `name` in `folder`, without following it if it's a link, and what's at the end of it if it is.
@(private = "file")
look_at :: proc "contextless" (folder: libc.FD, name: cstring, entry: ^Entry) -> libc.Errno {
	info: libc.stat_t = ---
	if error := failure(libc.fstatat(folder, name, &info, {.SYMLINK_NOFOLLOW})); error != nil do return error
	entry.kind, entry.target_kind = file_kind(info.st_mode), .Nothing
	entry.size, entry.allocated = i64(info.st_size), i64(info.st_blocks) * 512
	entry.mtime = nanoseconds(info.st_mtim)
	entry.mode = i64(transmute(Mode_Number)permissions(info.st_mode))
	entry.device, entry.inode, entry.hard_links = i64(info.st_dev), i64(info.st_ino), i64(info.st_nlink)
	if entry.kind == .Link {
		entry.target, _ = read_link(folder, name, entry.size)
		if libc.fstatat(folder, name, &info, {}) == .OK do entry.target_kind = file_kind(info.st_mode)
	}
	return nil
}

// One `opendir` and one `fstatat` for each entry, all on this one trip to the pool, and a `readlink` and a `stat` more for each link. An entry that's gone
// between being listed and being looked at isn't there. Sorted as `fs.list` is.
@(private = "file")
list_entries :: proc "contextless" (job: ^Fs_Job) -> libc.Errno {
	dir := open_directory(libc.AT_FDCWD, job.path, {}) or_return
	defer libc.closedir(dir)
	for {
		found, error := next_entry(dir)
		if found == nil {
			if error != nil do return error
			break
		}
		entry: Entry
		error = look_at(libc.dirfd(dir), entry_name(found), &entry)
		if error == .ENOENT do continue
		if error != nil do return error
		entry.name = plain_copy(entry_name(found))
		push(&job.entries, entry)
	}
	sort(job.entries, proc "c" (a, b: rawptr) -> c.int {
		return libc.strcmp((^Entry)(a).name, (^Entry)(b).name)
	})
	return nil
}

@(private = "file")
open_directory :: proc "contextless" (folder: libc.FD, name: cstring, flags: libc.O_Flags) -> (dir: libc.DIR, error: libc.Errno) {
	fd := open_at(folder, name, flags + {.DIRECTORY}) or_return
	dir = libc.fdopendir(fd)
	if dir == nil {
		error = libc.errno()
		libc.close(fd)
	}
	return
}

// The path without the `/`s after it, which is `/` for `/` itself.
@(private = "file")
without_slashes :: proc "contextless" (path: string) -> string {
	end := len(path)
	for end > 1 && path[end - 1] == '/' do end -= 1
	return path[:end]
}

// Its last name, and `/` for `/` itself.
@(private = "file")
last_name :: proc "contextless" (path: string) -> string {
	whole := without_slashes(path)
	return whole if whole == "/" else whole[last_of(whole, '/') + 1:]
}

// Where that is: `.` for a name alone.
@(private = "file")
folder_of :: proc "contextless" (path: string) -> string {
	whole := without_slashes(path)
	slash := last_of(whole, '/')
	return "." if slash < 0 else without_slashes(whole[:slash + 1])
}

@(private = "file")
walk_close :: proc "contextless" (walk: ^Walk) {
	for walk.levels.count > 0 {
		libc.closedir(pop(&walk.levels).dir)
	}
}

@(private = "file")
walk_begin :: proc "contextless" (walk: ^Walk, root: string, own := false) {
	walk_close(walk)
	plain_set(&walk.path, root)
	walk.started, walk.own = false, own
}

// Opens the directory `name` in `folder`, whose path is the walk's now, without following a link, as the next level down.
@(private = "file")
walk_down :: proc "contextless" (walk: ^Walk, folder: libc.FD, name: cstring) -> libc.Errno {
	dir, error := open_directory(folder, name, {.NOFOLLOW})
	if error == .EACCES && walk.own && libc.fchmodat(folder, name, mode_of(0o700), {}) == .OK do dir, error = open_directory(folder, name, {.NOFOLLOW})
	if error != nil do return error
	if walk.own do libc.fchmod(libc.dirfd(dir), mode_of(0o700))
	length := walk.path.count
	slash := length > 0 && walk.path.items[length - 1] == '/'
	push(&walk.levels, Walk_Level{dir, length, length if slash else length + 1})
	return nil
}

@(private = "file")
walk_deepest :: proc "contextless" (walk: ^Walk) -> ^Walk_Level {
	return &walk.levels.items[walk.levels.count - 1]
}

// The next entry of the deepest directory, with its name added to the path, or nil once it's been read, or reading it failed. Then that directory is closed,
// and the path is its own.
@(private = "file")
walk_next :: proc "contextless" (walk: ^Walk) -> (entry: ^libc.dirent, error: libc.Errno) {
	level := walk_deepest(walk)
	plain_cut(&walk.path, level.length)
	entry, error = next_entry(level.dir)
	if entry != nil {
		plain_add(&walk.path, "/" if level.names > level.length else "", text_in(entry_name(entry)))
	} else {
		libc.closedir(pop(&walk.levels).dir)
	}
	return
}

// Notes what a removal couldn't remove. The first few are named.
@(private = "file")
note_failure :: proc "contextless" (job: ^Fs_Job, error: libc.Errno) {
	job.failures += 1
	if job.failures > FAILURES_SHOWN do return
	plain_add(&job.failed, ", " if job.failures > 1 else "", plain_string(job.walk.path), ": ", text_in(libc.strerror(error)))
}

// Removes `name` in `folder`, whose path is the walk's now, or for a directory opens it to empty it first.
@(private = "file")
remove_entry :: proc "contextless" (job: ^Fs_Job, folder: libc.FD, name: cstring, directory: bool) {
	why: libc.Errno
	if directory {
		why = walk_down(&job.walk, folder, name)
		if why == nil do return
	}
	// A directory that can't be read can still go if it's empty.
	error := failure(libc.unlinkat(folder, name, {.REMOVEDIR} if directory else {}))
	if error != nil && error != .ENOENT do note_failure(job, why if directory else error)
}

// Removes what's at the walk's path and everything under it, as far as it gets in this step, and says whether that's all. What it can't remove is noted, and it
// goes on with the rest.
@(private = "file")
remove_some :: proc "contextless" (job: ^Fs_Job) -> (done: bool) {
	walk := &job.walk
	if !walk.started {
		walk.started = true
		info: libc.stat_t = ---
		if error := failure(libc.lstat(plain_c(walk.path), &info)); error != nil {
			note_failure(job, error)
			return true
		}
		remove_entry(job, libc.AT_FDCWD, plain_c(walk.path), libc.S_ISDIR(info.st_mode))
	}
	for walk.levels.count > 0 {
		if step_spent(job) do return false
		dir := walk_deepest(walk).dir
		entry, error := walk_next(walk)
		if entry != nil {
			remove_entry(job, libc.dirfd(dir), entry_name(entry), is_directory(dir, entry))
			continue
		}
		if error != nil do note_failure(job, error)
		// Emptied, unless something in it couldn't go, which has been noted already.
		folder, name := libc.AT_FDCWD, plain_c(walk.path)
		if walk.levels.count > 0 {
			above := walk_deepest(walk)
			folder, name = libc.dirfd(above.dir), cstring(walk.path.items[above.names:])
		}
		error = failure(libc.unlinkat(folder, name, {.REMOVEDIR}))
		if error == nil || error == .ENOENT do continue
		if job.failures == 0 || error != .ENOTEMPTY && error != .EEXIST do note_failure(job, error)
	}
	return true
}

// Says what a removal couldn't do, if anything.
@(private = "file")
removal_failed :: proc "contextless" (job: ^Fs_Job, what: string, path: cstring) {
	if job.failures == 0 do return
	if more := job.failures - FAILURES_SHOWN; more > 0 {
		plain_add(&job.failed, ", and ")
		plain_add_number(&job.failed, u64(more))
		plain_add(&job.failed, " more")
	}
	fail_why(job, what, path, plain_string(job.failed))
}

// `/`, however it's written, and an empty path are never removed, and nor is a path that ends in `.` or `..`, as `rm` has it.
@(private)
removal_refused :: proc "contextless" (path: cstring) -> (why: string, refused: bool) {
	WHOLE :: "that's the whole file system"
	given := text_in(path)
	if given == "" do return "an empty path", true
	switch last_name(given) {
	case "/": return WHOLE, true
	case ".", "..": return "a path that ends in `.` or `..` isn't removed", true
	}
	real := libc.realpath(path)
	defer plain_free(real)
	return WHOLE, text_in(real) == "/"
}

// Gives what's at `from` the name `to`, and fails with EEXIST if anything has it.
@(private = "file")
rename_new :: proc "contextless" (from, to: cstring) -> libc.Errno {
	if error, can := rename_if_new(from, to); can do return error
	info: libc.stat_t = ---
	if libc.lstat(to, &info) == .OK do return .EEXIST
	return rename_over(from, to)
}

@(private = "file")
rename_over :: proc "contextless" (from, to: cstring) -> libc.Errno {
	return nil if libc.rename(from, to) == 0 else libc.errno()
}

// Gives what's at `from` the job's name for it. When replacing, a file or a link takes the place of another in one step. When either is a directory, what's
// there is moved aside first, to be removed after.
@(private = "file")
place :: proc "contextless" (job: ^Fs_Job, from: cstring) -> libc.Errno {
	if !job.replace do return rename_new(from, job.to)
	there, here: libc.stat_t = ---, ---
	if error := failure(libc.lstat(job.to, &there)); error != nil do return rename_over(from, job.to) if error == .ENOENT else error
	failure(libc.lstat(from, &here)) or_return
	if !libc.S_ISDIR(there.st_mode) && !libc.S_ISDIR(here.st_mode) do return rename_over(from, job.to)
	error: libc.Errno
	for _ in 0 ..< NAMES_TRIED {
		hidden_name(&job.aside, plain_string(job.to_folder), plain_string(job.to_name), "old")
		error = rename_new(job.to, plain_c(job.aside))
		if error != .EEXIST do break
	}
	if error == nil {
		error = rename_over(from, job.to)
		if error != nil do libc.rename(plain_c(job.aside), job.to)
	}
	if error != nil {
		plain_cut(&job.aside, 0)
		return error
	}
	walk_begin(&job.walk, plain_string(job.aside))
	return nil
}

// What a copy or a move checks first: that there's something to copy, that `to` is free or may be replaced, and isn't `from` or inside it.
@(private = "file")
check_copy :: proc "contextless" (job: ^Fs_Job) -> (ok: bool) {
	from, to: libc.stat_t = ---, ---
	if error := failure(libc.lstat(job.path, &from)); error != nil {
		fail_with(job, doing(job), job.path, error)
		return false
	}
	if text_in(job.to) == "" {
		fail_with(job, doing_to(job), job.to, .ENOENT)
		return false
	}
	error := failure(libc.lstat(job.to, &to))
	if error == nil && to.st_dev == from.st_dev && to.st_ino == from.st_ino {
		fail_why(job, doing(job), job.path, "it's the same file as where it's going")
		return false
	}
	if error == nil && !job.replace do error = .EEXIST
	else if error == .ENOENT do error = nil
	if error != nil {
		fail_with(job, doing_to(job), job.to, error)
		return false
	}
	plain_set(&job.to_name, last_name(text_in(job.to)))
	plain_set(&job.to_folder, folder_of(text_in(job.to)))
	if !libc.S_ISDIR(from.st_mode) do return true
	folder, real := libc.realpath(plain_c(job.to_folder)), libc.realpath(job.path)
	defer plain_free(folder)
	defer plain_free(real)
	if folder != nil && real != nil && is_inside(text_in(folder), text_in(real)) {
		fail_why(job, doing(job), job.path, "a directory can't go inside itself")
		return false
	}
	return true
}

// Whether a path is a directory's or is somewhere in it, of two with no links in them.
@(private = "file")
is_inside :: proc "contextless" (path, directory: string) -> bool {
	return directory == "/" || starts_with(path, directory) && (len(path) == len(directory) || path[len(directory)] == '/')
}

@(private = "file")
add_item :: proc "contextless" (job: ^Fs_Job, path: string, info: ^libc.stat_t) {
	push(&job.items, Item{job.found.count, info.st_mode, info.st_rdev, i64(info.st_size), {info.st_atim, info.st_mtim}})
	plain_add(&job.found, path, "\x00")
	if libc.S_ISREG(info.st_mode) do job.total_bytes += i64(info.st_size)
}

@(private = "file")
item_path :: #force_inline proc "contextless" (job: ^Fs_Job, item: Item) -> cstring {
	return cstring(job.found.items[item.path:])
}

// Finds everything there is to copy, before any of it is, so a copy knows how much it has to do. Done once it's all found or the job has failed.
@(private = "file")
scan_some :: proc "contextless" (job: ^Fs_Job) -> (done: bool) {
	walk := &job.walk
	info: libc.stat_t = ---
	if !walk.started {
		walk_begin(walk, text_in(job.path))
		walk.started = true
		error := failure(libc.lstat(job.path, &info))
		if error == nil {
			add_item(job, "", &info)
			if !libc.S_ISDIR(info.st_mode) do return true
			error = walk_down(walk, libc.AT_FDCWD, job.path)
		}
		if error != nil {
			fail_with(job, doing(job), job.path, error)
			return true
		}
	}
	for walk.levels.count > 0 {
		if step_spent(job) do return false
		dir := walk_deepest(walk).dir
		entry, error := walk_next(walk)
		if entry != nil {
			error = failure(libc.fstatat(libc.dirfd(dir), entry_name(entry), &info, {.SYMLINK_NOFOLLOW}))
			if error == .ENOENT do continue // gone since it was listed
			if error == nil {
				add_item(job, plain_string(walk.path)[walk.levels.items[0].names:], &info)
				if libc.S_ISDIR(info.st_mode) do error = walk_down(walk, libc.dirfd(dir), entry_name(entry))
			}
		}
		if error != nil {
			fail_with(job, doing(job), plain_c(walk.path), error)
			return true
		}
	}
	return true
}

// A regular file to read, without waiting on a FIFO or following a link that's taken its place since it was looked at.
@(private = "file")
open_regular :: proc "contextless" (path: cstring) -> (fd: libc.FD, error: libc.Errno) {
	fd, error = open_at(libc.AT_FDCWD, path, {.NOFOLLOW, .NONBLOCK})
	if error != nil do return
	info: libc.stat_t = ---
	if libc.fstat(fd, &info) == .OK && libc.S_ISREG(info.st_mode) do return
	libc.close(fd)
	return -1, .EINVAL
}

// Makes `item` at `job.to_path`: a directory to fill in, a file opened to copy into, a link to `target`, or a FIFO, socket or device. Each is only the copy's
// own until it's finished, and a directory gets its mode and times once what's in it has been made.
@(private = "file")
make_item :: proc "contextless" (job: ^Fs_Job, item: Item, target: cstring) -> (error: libc.Errno) {
	times := item.times
	path := plain_c(job.to_path)
	switch item.mode & libc.S_IFMT {
	case libc.S_IFDIR:
		return failure(libc.mkdir(path, mode_of(0o700)))
	case libc.S_IFREG:
		job.to_fd, error = open_at(libc.AT_FDCWD, path, {.WRONLY, .CREAT, .EXCL}, mode_of(0o600))
		return
	case libc.S_IFLNK:
		failure(libc.symlink(target, path)) or_return
		libc.utimensat(libc.AT_FDCWD, path, &times, {.SYMLINK_NOFOLLOW})
		return
	}
	when ODIN_OS == .WASI {
		return .ENOTSUP // it has no FIFOs or devices to make
	} else {
		if libc.S_ISFIFO(item.mode) do error = failure(libc.mkfifo(path, mode_of(0o600)))
		else do error = failure(libc.mknod(path, item.mode & libc.S_IFMT + mode_of(0o600), item.device))
		if error != nil do return
		libc.chmod(path, permissions(item.mode))
		libc.utimensat(libc.AT_FDCWD, path, &times, {})
		return
	}
}

// Fails where `item` will be once the copy has its name.
@(private = "file")
fail_to :: proc "contextless" (job: ^Fs_Job, item: Item, error: libc.Errno) {
	set_path(&job.to_path, job.to, item_path(job, item))
	fail_with(job, doing_to(job), plain_c(job.to_path), error)
}

// Copies as much of the file as there's time for: done once it's all there, and not if it's to be come back to or the job has failed.
@(private = "file")
copy_data :: proc "contextless" (job: ^Fs_Job, item: Item) -> (done: bool) {
	for {
		n: int
		error: libc.Errno
		their_side: bool // the failure was writing, not reading
		if job.through_buffer {
			n, their_side, error = copy_buffer(job)
		} else {
			n, error = copy_in_kernel(job.from_fd, job.to_fd, job.offset, KERNEL_CHUNK)
			#partial switch error {
			case .NONE: job.through_buffer = n == 0 && job.offset == 0 // some say a file is empty when it isn't, so only reading it says for certain
			case .EXDEV, .EINVAL, .ENOSYS, .EOPNOTSUPP, .EBADF, .EPERM, .ETXTBSY: job.through_buffer = true // not every pair of file systems can
			case .ENOSPC, .EDQUOT, .EFBIG, .EROFS: their_side = true
			}
			if job.through_buffer do continue
		}
		if error == .EINTR do continue
		if error != nil {
			if their_side do fail_to(job, item, error)
			else do fail_with(job, doing(job), plain_c(job.from_path), error)
			return false
		}
		if n == 0 do return true
		job.offset += i64(n)
		job.bytes += i64(n)
		job.step_bytes += i64(n)
		if step_spent(job) do return false
	}
}

@(private = "file")
copy_buffer :: proc "contextless" (job: ^Fs_Job) -> (n: int, their_side: bool, error: libc.Errno) {
	if job.buffer == nil do job.buffer = raw_data(space(u8, BUFFER_BYTES))
	n = int(libc.pread(job.from_fd, job.buffer, BUFFER_BYTES, libc.off_t(job.offset)))
	if n < 0 do return 0, false, libc.errno()
	for done := 0; done < n; {
		wrote := int(libc.pwrite(job.to_fd, job.buffer[done:], uint(n - done), libc.off_t(job.offset + i64(done))))
		if wrote > 0 do done += wrote
		else if wrote == 0 do return 0, true, .EIO
		else if why := libc.errno(); why != .EINTR do return 0, true, why
	}
	return
}

@(private = "file")
close_files :: proc "contextless" (job: ^Fs_Job) {
	if job.from_fd >= 0 do libc.close(job.from_fd)
	if job.to_fd >= 0 do libc.close(job.to_fd)
	job.from_fd, job.to_fd = -1, -1
}

// Makes the next item, and opens both files if it's one with something to copy.
@(private = "file")
begin_item :: proc "contextless" (job: ^Fs_Job, item: Item) -> (ok: bool) {
	from := plain_c(job.from_path)
	target: cstring
	defer plain_free(target)
	error: libc.Errno
	switch file_kind(item.mode) {
	case .File: job.from_fd, error = open_regular(from)
	case .Link: target, error = read_link(libc.AT_FDCWD, from, item.size)
	case .Directory, .Other, .Nothing:
	}
	if error != nil {
		fail_with(job, doing(job), from, error)
		return false
	}
	if job.done_items > 0 {
		set_path(&job.to_path, plain_c(job.hidden), item_path(job, item))
		error = make_item(job, item, target)
	} else {
		for _ in 0 ..< NAMES_TRIED {
			hidden_name(&job.to_path, plain_string(job.to_folder), plain_string(job.to_name), "partial")
			error = make_item(job, item, target)
			if error != .EEXIST do break
		}
		if error == nil do plain_set(&job.hidden, plain_string(job.to_path))
	}
	if error != nil {
		fail_to(job, item, error)
		return false
	}
	job.offset, job.through_buffer = 0, false
	return true
}

// Copies what was found, in the order it was, so each directory is made before what's in it. Done once it's all copied or the job has failed.
@(private = "file")
copy_some :: proc "contextless" (job: ^Fs_Job) -> (done: bool) {
	for job.done_items < job.items.count {
		if step_spent(job) do return false
		item := job.items.items[job.done_items]
		set_path(&job.from_path, job.path, item_path(job, item))
		if job.to_fd < 0 && !begin_item(job, item) do return true
		if libc.S_ISREG(item.mode) {
			if !copy_data(job, item) do return has_failed(job)
			// A file system that has no modes or times, as FAT doesn't, still gets the file.
			libc.fchmod(job.to_fd, permissions(item.mode))
			libc.futimens(job.to_fd, &item.times)
			error := close_written(job.to_fd, nil)
			job.to_fd = -1
			close_files(job)
			if error != nil {
				fail_to(job, item, error)
				return true
			}
		}
		job.done_items += 1
	}
	return true
}

// Each directory's mode and times, deepest first, now that nothing more will be made in it.
@(private = "file")
settle_some :: proc "contextless" (job: ^Fs_Job) -> (done: bool) {
	for job.settled > 0 {
		if step_spent(job) do return false
		job.settled -= 1
		item := job.items.items[job.settled]
		if !libc.S_ISDIR(item.mode) do continue
		set_path(&job.to_path, plain_c(job.hidden), item_path(job, item))
		libc.chmod(plain_c(job.to_path), permissions(item.mode))
		libc.utimensat(libc.AT_FDCWD, plain_c(job.to_path), &item.times, {})
	}
	return true
}

// What's left of a copy that's stopping is removed: its hidden copy, or if it's replaced something already, what it replaced. Once it's placed, a move that
// stops leaves both.
@(private = "file")
stop :: proc "contextless" (job: ^Fs_Job) {
	switch job.stage {
	case .Start, .Source:
		walk_close(&job.walk)
		job.stage = .Done
	case .Scan, .Copy, .Settle, .Place:
		close_files(job)
		if job.hidden.count > 0 {
			walk_begin(&job.walk, plain_string(job.hidden), own = true)
			job.stage = .Undo
		} else {
			walk_close(&job.walk)
			job.stage = .Done
		}
	case .Clear, .Undo, .Done:
	}
}

// Where it can, a move is a rename, in one step, and only across file systems does it copy.
@(private = "file")
start_copy :: proc "contextless" (job: ^Fs_Job) {
	if !check_copy(job) do return
	job.stage, job.copying = .Scan, true
	if job.kind == .Copy do return
	error := place(job, job.path)
	job.copying = error == .EXDEV
	#partial switch error {
	case .EXDEV:
	case .NONE: job.stage = .Clear if job.aside.count > 0 else .Done
	case .EEXIST, .ENOTEMPTY: fail_with(job, doing_to(job), job.to, error)
	case: fail_with(job, doing(job), job.path, error)
	}
}

// A copy or a move, stage by stage, until it's done or its step is.
@(private = "file")
copy_work :: proc "contextless" (job: ^Fs_Job) {
	for job.stage != .Done {
		switch job.stage {
		case .Start:
			start_copy(job)
		case .Scan:
			if !scan_some(job) do return
			walk_close(&job.walk)
			job.stage = .Copy
		case .Copy:
			if !copy_some(job) do return
			job.settled = job.items.count
			job.stage = .Settle
		case .Settle:
			if !settle_some(job) do return
			job.stage = .Place
		case .Place:
			if error := place(job, plain_c(job.hidden)); error != nil {
				fail_with(job, doing_to(job), job.to, error)
			} else {
				plain_cut(&job.hidden, 0)
				job.stage = .Clear
			}
		case .Clear:
			if job.aside.count > 0 {
				if !remove_some(job) do return
				what: Plain_Text
				plain_add(&what, "can't remove all of what was at ", path_shown(job.to), ", which is now at")
				removal_failed(job, plain_string(what), plain_c(job.aside))
				libc.free(what.items)
				plain_cut(&job.aside, 0)
			}
			job.stage = .Done
			if job.kind == .Move && job.copying && !job.stopping && !has_failed(job) {
				walk_begin(&job.walk, text_in(job.path))
				job.stage = .Source
			}
		case .Source:
			if !remove_some(job) do return
			what: Plain_Text
			plain_add(&what, "copied to ", path_shown(job.to), ", but can't remove all of")
			removal_failed(job, plain_string(what), job.path)
			libc.free(what.items)
			job.stage = .Done
		case .Undo:
			if !remove_some(job) do return
			plain_cut(&job.hidden, 0)
			job.stage = .Done
		case .Done:
		}
		if has_failed(job) && job.stage <= .Place do stop(job)
		if step_spent(job) do return
	}
}

// Everything but a copy and a move, which is all one step except for a removal.
@(private = "file")
other_work :: proc "contextless" (job: ^Fs_Job) {
	#partial switch job.kind {
	case .Info:
		entry := Entry {
			name = plain_named(last_name(text_in(job.path))),
		}
		if error := look_at(libc.AT_FDCWD, job.path, &entry); error != nil do fail_with(job, doing(job), job.path, error)
		resize(&job.entries, 1) // where a listing starts with room for hundreds
		push(&job.entries, entry)
	case .List:
		if error := list_entries(job); error != nil do fail_with(job, doing(job), job.path, error)
	case .Space:
		info: libc.statvfs_t = ---
		if error := failure(libc.statvfs(job.path, &info)); error != nil {
			fail_with(job, doing(job), job.path, error)
			break
		}
		block := i64(info.f_frsize)
		job.bytes = i64(info.f_bavail) * block
		job.total_bytes = i64(info.f_blocks) * block
		// What's taken is all of it less what's free to anyone, root's share too, as `df` says it.
		job.used_bytes = i64(info.f_blocks - info.f_bfree) * block
	case .Mode:
		error := libc.Errno.EINVAL
		if job.number >= 0 && job.number <= 0o7777 do error = failure(libc.chmod(job.path, mode_of(u32(job.number))))
		if error != nil do fail_with(job, doing(job), job.path, error)
	case .Remove:
		if job.stage == .Start {
			tree := begin_removal(job)
			if has_failed(job) || !tree do break
			walk_begin(&job.walk, text_in(job.path))
			job.stage = .Source
		}
		if !remove_some(job) do return
		removal_failed(job, "can't remove all of", job.path)
	}
	job.stage = .Done
}

// Removes what's one thing, or says that it's a tree. What isn't there, or is one thing that can't go, is reported as any other call would report it.
@(private = "file")
begin_removal :: proc "contextless" (job: ^Fs_Job) -> (tree: bool) {
	if why, refused := removal_refused(job.path); refused {
		if text_in(job.path) == "" do plain_add(&job.error, doing(job), " ", why)
		else do fail_why(job, doing(job), job.path, why)
		return
	}
	info: libc.stat_t = ---
	error := failure(libc.lstat(job.path, &info))
	if error == nil {
		tree = libc.S_ISDIR(info.st_mode)
		if !tree do error = failure(libc.unlink(job.path))
	}
	if error != nil do fail_with(job, doing(job), job.path, error)
	return
}

@(private = "file")
plain_named :: proc "contextless" (text: string) -> cstring {
	named: Plain_Text
	plain_add(&named, text)
	return plain_c(named)
}

@(private = "file")
job_work :: proc "contextless" (job: ^Fs_Job) {
	if job.kind == .Copy || job.kind == .Move do copy_work(job)
	else do other_work(job)
}

// A path with a NUL in it is refused, as the system would stop at it. The arguments are lent, and what the calls below return is the caller's.
@(export)
sl_fs_job_new :: proc "c" (kind: i64, path, to: ^abi.String, number: i64, replace: bool) -> ^Fs_Job {
	tell_read(path)
	job := (^Fs_Job)(libc.calloc(1, size_of(Fs_Job)))
	if job == nil do libc.abort()
	job.kind = Job_Kind(kind)
	job.path, job.to = plain_copy(cstring(path.bytes)), plain_copy(cstring(to.bytes))
	job.number, job.replace = number, replace
	job.from_fd, job.to_fd = -1, -1
	if has_nul(path) do fail_with(job, doing(job), job.path, .EINVAL)
	else if has_nul(to) do fail_with(job, doing_to(job), job.to, .EINVAL)
	if has_failed(job) do job.stage = .Done
	return job
}

// Whether it's between two steps, where a task gives way.
@(export)
sl_fs_job_begun :: proc "c" (job: ^Fs_Job) -> bool {
	return job.begun && job.stage != .Done
}

// One step, on the pool in a program with tasks, and whether there's more.
@(export)
sl_fs_job_run :: proc "c" (job: ^Fs_Job, on: abi.Blocking) -> bool {
	job.begun = true
	if job.stage != .Done {
		work_on(on, job, proc "contextless" (job: ^Fs_Job) {
			step_begin(job, now_ns() + STEP_NS)
			job_work(job)
		})
	}
	return job.stage != .Done
}

// Has the steps that follow remove what an unfinished copy made.
@(export)
sl_fs_job_undo :: proc "c" (job: ^Fs_Job) {
	job.stopping = true
	stop(job)
}

// With a copy or a move that didn't finish undone first, here and now.
@(export)
sl_fs_job_free :: proc "c" (job: ^Fs_Job) {
	sl_fs_job_undo(job)
	for job.stage != .Done && (job.kind == .Copy || job.kind == .Move) {
		step_begin(job, max(i64))
		job_work(job)
	}
	close_files(job)
	walk_close(&job.walk)
	for entry in all(job.entries) {
		plain_free(entry.name)
		plain_free(entry.target)
	}
	libc.free(job.entries.items)
	libc.free(job.items.items)
	libc.free(job.walk.levels.items)
	libc.free(job.buffer)
	plain_free(job.path)
	plain_free(job.to)
	texts := [?]Plain_Text {
		job.error, job.found, job.to_folder, job.to_name, job.hidden, job.aside, job.from_path, job.to_path, job.walk.path, job.failed,
	}
	for text in texts do libc.free(text.items)
	libc.free(job)
}

@(export)
sl_fs_job_error :: proc "c" (job: ^Fs_Job) -> ^abi.String { // nil if nothing went wrong
	return string_of(plain_c(job.error)) if has_failed(job) else nil
}

@(export)
sl_fs_job_count :: proc "c" (job: ^Fs_Job) -> i64 {
	return i64(job.entries.count)
}

@(export)
sl_fs_job_name :: proc "c" (job: ^Fs_Job, at: i64) -> ^abi.String {
	return string_of(job.entries.items[at].name)
}

@(export)
sl_fs_job_kind :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return i64(job.entries.items[at].kind)
}

@(export)
sl_fs_job_target_kind :: proc "c" (job: ^Fs_Job, at: i64) -> i64 { // -1 for a link with nothing at its end, or what isn't a link
	return i64(job.entries.items[at].target_kind)
}

@(export)
sl_fs_job_size :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].size
}

@(export)
sl_fs_job_mtime :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].mtime
}

@(export)
sl_fs_job_mode :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].mode
}

@(export)
sl_fs_job_allocated :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].allocated
}

@(export)
sl_fs_job_device :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].device
}

@(export)
sl_fs_job_inode :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].inode
}

@(export)
sl_fs_job_links :: proc "c" (job: ^Fs_Job, at: i64) -> i64 {
	return job.entries.items[at].hard_links
}

@(export)
sl_fs_job_target :: proc "c" (job: ^Fs_Job, at: i64) -> ^abi.String { // nil for what isn't a link
	target := job.entries.items[at].target
	return string_of(target) if target != nil else nil
}

@(export)
sl_fs_job_bytes :: proc "c" (job: ^Fs_Job) -> i64 {
	return job.bytes
}

// A file that grew while it was copied makes more than was counted.
@(export)
sl_fs_job_total_bytes :: proc "c" (job: ^Fs_Job) -> i64 {
	return max(job.total_bytes, job.bytes)
}

@(export)
sl_fs_job_used_bytes :: proc "c" (job: ^Fs_Job) -> i64 {
	return job.used_bytes
}

@(export)
sl_fs_job_items :: proc "c" (job: ^Fs_Job) -> i64 {
	return i64(job.done_items)
}

@(export)
sl_fs_job_total_items :: proc "c" (job: ^Fs_Job) -> i64 {
	return i64(job.items.count)
}

@(export)
sl_fs_job_counting :: proc "c" (job: ^Fs_Job) -> bool {
	return job.stage <= .Scan
}

// Whether there's progress to say: a copy's, while it's going and once it's done, and not a move that was a rename, or one that's stopping.
@(export)
sl_fs_job_reports :: proc "c" (job: ^Fs_Job) -> bool {
	return job.copying && !has_failed(job) && !job.stopping && job.stage != .Undo
}
