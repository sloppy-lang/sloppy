#+build !wasi
package sloppy

import ctypes "core:c"
import "core:fmt"
import "core:hash"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// `sloppy run --watch` and `sloppy test --watch`. A watcher never compiles anything itself: each build is this compiler run again, which can fail or crash in any way.
// The build reports what it read as it goes, through a pipe, with `--watch-inputs`. Each input comes with a stamp of its state when the compiler looked at it, so any
// change after that, even during the build, is seen. There's nothing to race with: there's one build at a time, and its output only runs if every stamp still holds.
//
// A server's listening sockets live here. Each run of the program asks for them by address, through a socket named by `SLOPPY_WATCH_SOCKET`, so a client connecting
// across a restart waits in the queue for the next run instead of being refused. See `ask_watcher` in `lib/http.c` for the other end.

when ODIN_OS == .Linux {
	foreign import inotify "system:c"
	foreign inotify {
		inotify_init1 :: proc "c" (flags: ctypes.int) -> ctypes.int ---
		inotify_add_watch :: proc "c" (fd: ctypes.int, path: cstring, mask: ctypes.uint32_t) -> ctypes.int ---
	}
	IN_NONBLOCK :: 0o4000
	IN_CLOEXEC :: 0o2000000
	// On the directory, since editors save by renaming over a file, which would leave a watch on the file looking at what's gone. Not IN_MODIFY, or something writing
	// a log beside the code would wake this for every line.
	IN_WANTED :: 0x8 | 0x40 | 0x80 | 0x100 | 0x200 | 0x400 | 0x800 // CLOSE_WRITE, MOVED_FROM, MOVED_TO, CREATE, DELETE, DELETE_SELF, MOVE_SELF
}

// How long a server gets to finish what it's doing (`drainTimeout` by default, 1 s more with workers), plus a moment to exit.
WATCH_STOP_GRACE_SECONDS :: 7
// Several saves in a row are one change: nothing's built until this long passes with nothing different.
WATCH_QUIET_MS :: 50
// Most wake-ups are about something else, so it looks at most this often.
WATCH_LOOK_GAP_MS :: 20
// Where there's no inotify, or `SLOPPY_WATCH_POLL=1` asks for it. Each look is a stat of every file and a listing of every directory.
WATCH_POLL_MS :: 250
// A socket the next run hasn't asked for after this long is closed, so clients aren't left waiting for something that won't come.
WATCH_UNCLAIMED_MS :: 5000
WATCH_BACKLOG :: 4096

Input_Kind :: enum {
	File,
	Dir, // which `.slop`, `.sql` and `sloppy.scoop` files are directly in it, so a new file counts
	Tree, // those and its directories, for `sloppy test` on a project, where a new one can be a package
	Matches, // every file a `rerunOn` pattern matches; the path is a project's root, a tab and the pattern
}

// The compiler's side: a watched build, which `--watch-inputs` tells where to report what it reads.

watch_inputs_fd: posix.FD = -1

@(private = "file")
noted: strings.Builder
@(private = "file")
noted_paths: map[string]bool

// What `stat` says of a path, as a program made to make a package writes it when it reads the path: size, modified and changed times to the
// nanosecond, inode and device, or `-` where there's nothing. See `program_limited` in build_limits.odin, which this has to match.
read_identity :: proc(path: string) -> string {
	info: posix.stat_t
	if posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &info) != .OK do return "-"
	return fmt.tprintf("%x.%x.%x.%x.%x.%x.%x", u64(i64(info.st_size)), u64(i64(info.st_mtim.tv_sec)), u64(i64(info.st_mtim.tv_nsec)), u64(i64(info.st_ctim.tv_sec)), u64(i64(info.st_ctim.tv_nsec)), u64(i64(info.st_ino)), u64(i64(info.st_dev)))
}

// Where the link at `path` points, as it's written, or false where it's not a link. See `read_state` in mapped.odin.
read_link :: proc(path: string) -> (to: string, is_link: bool) {
	whole := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t
	if posix.lstat(whole, &info) != .OK || !posix.S_ISLNK(info.st_mode) do return "", false
	room := make([]byte, 4096, context.temp_allocator)
	n := posix.readlink(whole, raw_data(room), len(room))
	return n < 0 ? "?" : string(room[:n]), true
}

// Its state now, as a number that changes when it does, or 0 if it isn't there.
@(private = "file")
input_stamp :: proc(kind: Input_Kind, path: string) -> u64 {
	whole := strings.clone_to_cstring(path, context.temp_allocator)
	info: posix.stat_t
	if kind == .Matches {
		root, _, pattern := strings.partition(path, "\t")
		sum: u64 = 1
		stamp_matches(root, pattern_base(pattern), pattern, &sum, nil)
		return sum
	}
	if posix.stat(whole, &info) != .OK do return 0
	if kind == .File {
		facts := [4]i64{i64(info.st_mtim.tv_sec), i64(info.st_mtim.tv_nsec), i64(info.st_size), i64(info.st_ino)}
		return hash.fnv64a(mem.slice_to_bytes(facts[:])) | 1
	}
	dir := posix.opendir(whole)
	if dir == nil do return 1
	defer posix.closedir(dir)
	// Added up, so the order they're listed in doesn't matter.
	names: u64 = 1
	for {
		entry := posix.readdir(dir)
		if entry == nil do break
		name := string(cstring(&entry.d_name[0]))
		if strings.has_prefix(name, ".") do continue
		wanted := strings.has_suffix(name, ".slop") || strings.has_suffix(name, ".sql") || strings.has_suffix(name, ".feature") || name == "sloppy.scoop"
		if kind == .Tree && entry.d_type == .DIR && name != "build" do wanted = true
		if wanted do names += hash.fnv64a(transmute([]u8)name)
	}
	return names | 1
}

// Adds up the state of every file under `rel` (relative to `root`) that the pattern matches, and collects the directories looked in.
@(private = "file")
stamp_matches :: proc(root, rel, pattern: string, sum: ^u64, dirs: ^map[string]bool) {
	whole := rel == "." ? root : strings.concatenate({root, "/", rel}, context.temp_allocator)
	info: posix.stat_t
	if posix.stat(strings.clone_to_cstring(whole, context.temp_allocator), &info) != .OK do return
	if !posix.S_ISDIR(info.st_mode) {
		if !path_matches(rel, pattern) do return
		facts := [4]i64{i64(info.st_mtim.tv_sec), i64(info.st_mtim.tv_nsec), i64(info.st_size), i64(info.st_ino)}
		sum^ += hash.fnv64a(mem.slice_to_bytes(facts[:])) ~ hash.fnv64a(transmute([]u8)rel)
		return
	}
	if dirs != nil && whole not_in dirs do dirs[strings.clone(whole)] = true
	dir := posix.opendir(strings.clone_to_cstring(whole, context.temp_allocator))
	if dir == nil do return
	defer posix.closedir(dir)
	for {
		entry := posix.readdir(dir)
		if entry == nil do break
		name := string(cstring(&entry.d_name[0]))
		// Hidden names are skipped, as everywhere here: that leaves out an editor's temporary files and `.git`.
		if strings.has_prefix(name, ".") do continue
		stamp_matches(root, rel == "." ? strings.clone(name, context.temp_allocator) : strings.concatenate({rel, "/", name}, context.temp_allocator), pattern, sum, dirs)
	}
}

// What a project says reruns its tests besides source: `test: { rerunOn: [...] }` in the `sloppy.scoop` around `path`.
note_rerun_inputs :: proc(path: string) {
	if watch_inputs_fd < 0 && !test_since do return
	root, manifest, ok := project_test_section(path)
	if !ok do return
	for pattern in manifest.rerun_on do note_input(.Matches, fmt.aprintf("%s\t%s", root, pattern))
	write_noted()
}

// Called before the compiler reads anything a program is made from, so a change after that counts.
note_input :: proc(kind: Input_Kind, path: string) -> (first_time: bool) {
	if watch_inputs_fd < 0 && !test_since do return false
	key := fmt.aprintf("%v\t%s", kind, path)
	if key in noted_paths do return false
	noted_paths[key] = true
	stamp := input_stamp(kind, path)
	// What isn't source, which `--since` runs every test for when it changes, as a watcher does: see `more_than_source_changed`.
	if test_since && (kind == .Matches || kind == .File && !strings.has_suffix(path, ".slop") && !strings.has_suffix(path, ".feature")) do since_inputs += stamp ~ hash.fnv64a(transmute([]u8)path)
	if watch_inputs_fd >= 0 do fmt.sbprintf(&noted, "%v\t%x\t%s\n", kind, stamp, path)
	return true
}

// For `--since`: the state of what's read that isn't source, added up.
since_inputs: u64

// The kit a test program linked, for a watcher to run every test again for when it's prepared again. `--since` goes by what's in it
// instead, `since_kit`, and so it isn't added to `since_inputs`, which goes by paths.
note_kit_inputs :: proc(paths: []string) {
	if watch_inputs_fd < 0 do return
	for path in paths {
		key := fmt.aprintf("%v\t%s", Input_Kind.File, path)
		if key in noted_paths do continue
		noted_paths[key] = true
		fmt.sbprintf(&noted, "%v\t%x\t%s\n", Input_Kind.File, input_stamp(.File, path), path)
	}
	write_noted()
}

// For a watcher: what a program that this ran read, as that said in the file `told` (compiler/rt/rules/reads.odin). Each file counts as it was when the
// program looked at it, which can also be that it wasn't there. With `listed`, so does a directory.
note_told_inputs :: proc(told: string, listed := true) {
	if watch_inputs_fd < 0 do return
	data, err := os.read_entire_file(told, context.allocator)
	if err != nil do return
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		identity, tab, path := strings.partition(line, "\t")
		if tab == "" || identity == "!start" || !listed && path_is_dir(path) do continue
		note_input(.File, path)
		// That's how it is now. Where it's not what was read, a stamp that nothing has says that it changed. `?` is one the program couldn't tell.
		if identity != "?" && read_identity(path) != identity do fmt.sbprintf(&noted, "%v\t2\t%s\n", Input_Kind.File, path)
	}
	write_noted()
}

@(private = "file")
write_noted :: proc() {
	write_all(strings.to_string(noted))
	strings.builder_reset(&noted)
}

@(private = "file")
write_all :: proc(text: string) {
	left := text
	for len(left) > 0 {
		wrote := posix.write(watch_inputs_fd, raw_data(left), uint(len(left)))
		if wrote < 0 && posix.errno() == .EINTR do continue
		if wrote <= 0 do return
		left = left[wrote:]
	}
}

// A C file a package names, and what its `#include "..."`s bring in, found as `c_includes` finds them: beside the including file, in the package's
// directory, and in the program's, which a build names with `-I`. A file that isn't there counts as an input too, since that name would find it if it
// ever is.
@(private = "file")
note_c_file :: proc(path, package_dir, root_dir: string) {
	if !note_input(.File, path) do return
	text, err := os.read_entire_file(path, context.allocator)
	if err != nil do return
	dirs := package_dir == root_dir ? []string{package_dir} : []string{package_dir, root_dir}
	seen := make(map[string]bool, context.temp_allocator)
	seen[path] = true
	reached := make([dynamic]string, context.temp_allocator)
	c_includes(path, string(text), dirs, &seen, &reached)
	for file in reached do note_input(.File, file)
}

// What's been read so far, plus the C the packages name. That C is only read when it's compiled, which is after this.
write_watch_inputs :: proc(path: string) {
	if watch_inputs_fd < 0 && !test_since do return
	root := c.root != nil ? root_package_dir() : path_is_dir(path) ? path : filepath.dir(path)
	for pkg in c.packages {
		if pkg.lib != nil || pkg.ast == nil do continue
		dir := pkg.dir
		if dir == "" do dir = root
		for link in pkg.ast.links {
			if !strings.has_suffix(link.path, ".c") && !strings.has_suffix(link.path, ".h") && !strings.has_suffix(link.path, ".o") && !strings.has_suffix(link.path, ".a") do continue
			c_file, _ := filepath.join({dir, link.path})
			note_c_file(c_file, dir, root)
		}
		for header in pkg.ast.includes {
			c_file, _ := filepath.join({dir, header})
			note_c_file(c_file, dir, root)
		}
	}
	write_noted()
}

// A project's files as they stand, before its packages are read one at a time.
note_project_inputs :: proc(dirs: []string) {
	if watch_inputs_fd < 0 do return
	for dir in dirs {
		for path in slop_files_in(dir) do note_input(.File, path)
	}
	write_noted()
}

// Tells the watcher the build worked, the binary it made, and whether it's a server. Only a server hears from the watcher.
tell_watcher_built :: proc(binary: string) {
	write_all(fmt.tprintf("binary\t%s\n%s", binary, g.listens ? "server\n" : ""))
}

// The watcher's side.

@(private = "file")
Input :: struct {
	kind:  Input_Kind,
	path:  string,
	stamp: u64,
	fresh: bool, // reported by the current build
}

// A socket a server asked for, with the address it asked for (which can be port 0) and the one it got.
@(private = "file")
Held :: struct {
	fd:            posix.FD,
	asked, actual: posix.sockaddr_in,
	claimed:       bool, // by the program running now
}

// What a program says about a socket: see `ask_watcher` in `lib/http.c`.
@(private = "file")
Watch_Ask :: struct {
	op:      i32,
	address: posix.sockaddr_in,
}
WATCH_ASK_CLOSE :: 2 // any other op asks for one

@(private = "file")
Watcher :: struct {
	inputs:         [dynamic]Input,
	dirs:           map[string]bool, // to be told about
	notify:         posix.FD, // inotify, or -1 for looking on a timer
	wake:           [2]posix.FD, // a byte per signal, so one arriving just before poll isn't missed
	reports:        [2]posix.FD, // the pipe for `--watch-inputs`
	report_text:    [dynamic]u8,
	binary:         string,
	serves:         bool,
	build:          Child,
	build_code:     int,
	program:        Child,
	program_code:   int,
	stopping:       bool, // it was told to stop, rather than ending by itself
	testing:        bool,
	foreground:     bool, // the program gets the terminal
	terminal:       posix.termios,
	questions:      posix.FD, // the program's way of asking for sockets, or -1
	held:           [dynamic]Held,
	drop_unclaimed: time.Tick,
	stop_signal:    int,
	group_was_told: bool, // the terminal sent it Ctrl-C itself
	looked:         bool, // something has happened that could be a change
	select_dir:     string, // holds the records of which tests an edit leaves as they were
	everything:     bool, // the next run of the tests is all of them
	keys:           bool, // the terminal's keys are read: Enter asks for every test
	asked_for_all:  bool,
}

@(private = "file")
w: Watcher

@(private = "file")
watch_say :: proc(format: string, args: ..any) {
	fmt.eprintfln(strings.concatenate({"[watch] ", format}, context.temp_allocator), ..args)
}

@(private = "file")
on_watch_signal :: proc "c" (sig: posix.Signal) {
	saved := posix.errno()
	which := u8(sig)
	posix.write(w.wake[1], &which, 1)
	posix.errno(saved)
}

nonblocking :: proc(fd: posix.FD) {
	posix.fcntl(fd, .SETFL, posix.fcntl(fd, .GETFL) | transmute(ctypes.int)posix.O_Flags{.NONBLOCK})
}

@(private = "file")
ms_until :: proc(moment: time.Tick) -> int {
	left := time.tick_diff(time.tick_now(), moment)
	return left <= 0 ? 0 : int(time.duration_milliseconds(left)) + 1
}

@(private = "file")
later :: proc(ms: int) -> time.Tick {
	return time.tick_add(time.tick_now(), time.Duration(ms) * time.Millisecond)
}

@(private = "file")
add_input :: proc(kind: Input_Kind, path: string, stamp: u64) {
	for &input in w.inputs {
		if input.kind == kind && input.path == path {
			input.stamp, input.fresh = stamp, true
			return
		}
	}
	append(&w.inputs, Input{kind, strings.clone(path), stamp, true})
	watch_dirs_of(w.inputs[len(w.inputs) - 1])
}

// Where to watch for it: the directory it's in and, if that's through a link, the one it's really in.
@(private = "file")
watch_dirs_of :: proc(input: Input) {
	add :: proc(dir: string) {
		if dir not_in w.dirs do w.dirs[strings.clone(dir)] = true
	}
	// By hand, since `get_absolute_path` is `realpath`, which refuses what isn't there yet and goes through links.
	whole := input.path
	if !filepath.is_abs(whole) {
		cwd, _ := os.get_working_directory(context.temp_allocator)
		whole, _ = filepath.join({cwd, input.path}, context.temp_allocator)
	}
	if input.kind == .Matches {
		// Every directory a match could be in, and the pattern's base, which might not exist yet.
		root, _, pattern := strings.partition(input.path, "\t")
		base := pattern_base(pattern)
		add(base == "." ? root : strings.concatenate({root, "/", base}, context.temp_allocator))
		sum: u64
		stamp_matches(root, base, pattern, &sum, &w.dirs)
		return
	}
	if input.kind != .File {
		add(whole)
		return
	}
	add(filepath.dir(whole))
	real := posix.realpath(strings.clone_to_cstring(input.path, context.temp_allocator))
	if real != nil {
		add(filepath.dir(string(real)))
		posix.free(rawptr(real))
	}
}

@(private = "file")
read_reports :: proc() {
	buffer: [65536]byte
	for {
		got := posix.read(w.reports[0], raw_data(buffer[:]), len(buffer))
		if got <= 0 do break
		append(&w.report_text, ..buffer[:got])
	}
	used := 0
	for {
		end := slice.linear_search(w.report_text[used:], '\n') or_break
		line := string(w.report_text[used:][:end])
		used += end + 1
		fields := strings.split_n(line, "\t", 3, context.temp_allocator)
		switch fields[0] {
		case "binary":
			w.binary = strings.clone(fields[1])
		case "server":
			w.serves = true
		case:
			if len(fields) < 3 do continue
			kind: Input_Kind = fields[0] == "File" ? .File : fields[0] == "Dir" ? .Dir : fields[0] == "Matches" ? .Matches : .Tree
			stamp, _ := strconv.parse_u64(fields[1], 16)
			add_input(kind, fields[2], stamp)
			w.looked = true
		}
	}
	remove_range(&w.report_text, 0, used)
}

// Before a run: it hasn't reported anything yet.
@(private = "file")
begin_run :: proc() {
	read_reports()
	clear(&w.report_text)
	for &input in w.inputs do input.fresh = false
	w.binary = ""
	w.serves = false
}

// After one. A run that worked read everything it's made of, so any other input is no longer part of it. One that didn't may have stopped early, so what it didn't
// read may still be needed. If it is, whatever runs next reads it, so a change to it during this run doesn't matter.
@(private = "file")
end_run :: proc(worked: bool) {
	read_reports()
	kept := 0
	for input in w.inputs {
		if worked && !input.fresh do continue
		w.inputs[kept] = input
		if !input.fresh do w.inputs[kept].stamp = input_stamp(input.kind, input.path)
		kept += 1
	}
	resize(&w.inputs, kept)
	for dir in w.dirs do delete(dir)
	clear(&w.dirs)
	for input in w.inputs do watch_dirs_of(input)
}

@(private = "file")
keep_watching :: proc() {
	// A new directory can later get files the pattern matches.
	for input in w.inputs do if input.kind == .Matches do watch_dirs_of(input)
	when ODIN_OS == .Linux {
		if w.notify < 0 do return
		for dir in w.dirs {
			// It may not exist yet, so watch the nearest directory above it that does, which says when that changes.
			at := dir
			for {
				if inotify_add_watch(ctypes.int(w.notify), strings.clone_to_cstring(at, context.temp_allocator), IN_WANTED) >= 0 do break
				why := posix.errno()
				if why == .ENOSPC || why == .ENOMEM {
					watch_say("the system won't watch this many directories, which is `fs.inotify.max_user_watches`, so this looks for changes every %d ms instead", WATCH_POLL_MS)
					posix.close(w.notify)
					w.notify = -1
					return
				}
				above := filepath.dir(at)
				if above == at do break
				at = above
			}
		}
	}
}

@(private = "file")
what_changed :: proc() -> string {
	for input in w.inputs {
		if input_stamp(input.kind, input.path) != input.stamp {
			changed, _ := strings.replace_all(input.path, "\t", "/")
			return changed
		}
	}
	return ""
}

// Whether something besides source changed: a file `rerunOn` names, linked C, a schema. A test's functions being unchanged says nothing about those.
// A `.feature` file is source, as its lines are the code of its scenarios' tests.
@(private = "file")
more_than_source_changed :: proc() -> bool {
	for input in w.inputs {
		if input.kind != .Matches && (input.kind != .File || strings.has_suffix(input.path, ".slop") || strings.has_suffix(input.path, ".feature")) do continue
		if input_stamp(input.kind, input.path) != input.stamp do return true
	}
	return false
}

@(private = "file")
how_things_stand :: proc() -> u64 {
	sum: u64 = 0
	for input in w.inputs do sum += input_stamp(input.kind, input.path)
	return sum
}

@(private = "file")
answer :: proc(code: i32, fd: posix.FD = -1) {
	code := code
	iov := posix.iovec {
		iov_base = &code,
		iov_len  = size_of(code),
	}
	message := posix.msghdr {
		msg_iov    = &iov,
		msg_iovlen = 1,
	}
	control: [32]u64
	if fd >= 0 {
		message.msg_control = &control
		message.msg_controllen = auto_cast size_of(control)
		header := posix.CMSG_FIRSTHDR(&message)
		header.cmsg_level = posix.SOL_SOCKET
		header.cmsg_type = posix.SCM_RIGHTS
		data := posix.CMSG_DATA(header)
		data_at := uintptr(data) - uintptr(header)
		header.cmsg_len = auto_cast (data_at + size_of(posix.FD))
		mem.copy(data, &[1]posix.FD{fd}, size_of(posix.FD))
		message.msg_controllen = auto_cast ((data_at + size_of(posix.FD) + 7) &~ 7)
	}
	posix.sendmsg(w.questions, &message, {})
}

@(private = "file")
open_listener :: proc(address: ^posix.sockaddr_in) -> (fd: posix.FD, why: posix.Errno) {
	fd = posix.socket(.INET, .STREAM)
	if fd < 0 do return -1, posix.errno()
	posix.fcntl(fd, .SETFD, posix.FD_CLOEXEC)
	on: ctypes.int = 1
	posix.setsockopt(fd, posix.SOL_SOCKET, .REUSEADDR, &on, size_of(on))
	if posix.bind(fd, (^posix.sockaddr)(address), size_of(address^)) != .OK || posix.listen(fd, WATCH_BACKLOG) != .OK {
		why = posix.errno()
		posix.close(fd)
		return -1, why
	}
	return fd, .NONE
}

@(private = "file")
close_held :: proc(at: int) {
	posix.close(w.held[at].fd)
	unordered_remove(&w.held, at)
}

@(private = "file")
answer_program :: proc() {
	for w.questions >= 0 {
		ask: Watch_Ask
		if posix.recv(w.questions, &ask, size_of(ask), {}) != size_of(ask) do return
		if ask.op == WATCH_ASK_CLOSE {
			// While it's being replaced, that's just it exiting; the socket is for the next run.
			if w.stopping do continue
			for held, at in w.held {
				if held.actual == ask.address {
					close_held(at)
					break
				}
			}
			continue
		}
		found := -1
		for held, at in w.held {
			if held.asked == ask.address && !held.claimed do found = at
		}
		if found < 0 {
			// Binding fails if it's taken, even by a socket held here, as it would for a program on its own.
			address := ask.address
			fd, why := open_listener(&address)
			if why != .NONE {
				answer(i32(why))
				continue
			}
			actual := ask.address
			size := posix.socklen_t(size_of(actual))
			posix.getsockname(fd, (^posix.sockaddr)(&actual), &size)
			append(&w.held, Held{fd = fd, asked = ask.address, actual = actual})
			found = len(w.held) - 1
		}
		w.held[found].claimed = true
		answer(0, w.held[found].fd)
	}
}

// Ctrl-Z reaches the program, since it has the terminal, and nobody else can give the terminal back: a shell only sees this process. So this stops too, and picks
// up where it was when continued.
@(private = "file")
stop_with_program :: proc() {
	posix.tcsetpgrp(0, posix.getpgrp())
	posix.raise(.SIGSTOP)
	posix.tcsetpgrp(0, w.program.pid)
	posix.kill(-w.program.pid, .SIGCONT)
}

// The program may have left the terminal in any state; it's this process's again until the next run.
@(private = "file")
take_terminal_back :: proc() {
	if !w.foreground do return
	posix.tcsetpgrp(0, posix.getpgrp())
	posix.tcsetattr(0, .TCSADRAIN, &w.terminal)
}

@(private = "file")
exit_code_of :: proc(status: ctypes.int) -> int {
	return posix.WIFEXITED(status) ? int(posix.WEXITSTATUS(status)) : 128 + int(posix.WTERMSIG(status))
}

@(private = "file")
see_who_has_gone :: proc() {
	status: ctypes.int
	if w.build.pid != 0 && posix.waitpid(w.build.pid, &status, {.NOHANG}) == w.build.pid {
		w.build_code = exit_code_of(status)
		end_child_group(w.build)
		w.build = {}
	}
	if w.program.pid == 0 do return
	flags: posix.Wait_Flags = {.NOHANG}
	if w.foreground do flags += {.UNTRACED}
	if posix.waitpid(w.program.pid, &status, flags) != w.program.pid do return
	// Not `posix.WIFSTOPPED`, which on Linux is true for any exit code but 0: it lacks the cast musl's has.
	if status & 0xff == 0x7f {
		if posix.WSTOPSIG(status) != .SIGSTOP do stop_with_program()
		return
	}
	w.program_code = exit_code_of(status)
	end_child_group(w.program)
	w.program = {}
	take_terminal_back()
	answer_program() // its last requests come before its exit
	if w.questions >= 0 {
		posix.close(w.questions)
		w.questions = -1
	}
	hear_signals() // a Ctrl-C the guard passed on as the program's group ended, which makes this a stop and not a wait for a change
	if w.stopping || w.testing || w.stop_signal != 0 do return
	// With nothing to answer them, connections would only wait for an edit, and nobody can tell that from a hang.
	for len(w.held) > 0 do close_held(len(w.held) - 1)
	w.drop_unclaimed = {}
	ended := posix.WIFEXITED(status) ? fmt.tprintf("exited with %d", w.program_code) : fmt.tprintf("was ended by signal %d", w.program_code - 128)
	if w.build.pid == 0 {
		watch_say("it %s. Waiting for a change.", ended)
	} else {
		watch_say("it %s.", ended)
	}
}

// What the signal handler has written to the wake pipe since this last looked.
@(private = "file")
hear_signals :: proc() {
	buffer: [4096]u8
	for {
		count := posix.read(w.wake[0], raw_data(buffer[:]), len(buffer))
		if count <= 0 do break
		for which in buffer[:count] {
			sig := posix.Signal(which)
			if sig == .SIGCHLD do continue
			// A second stop request doesn't wait for anything.
			if w.stop_signal != 0 {
				if w.program.pid != 0 do posix.kill(-w.program.pid, .SIGKILL)
				if w.build.pid != 0 do posix.kill(-w.build.pid, .SIGKILL)
			} else if sig == TERMINAL_ASKED {
				w.stop_signal = int(posix.Signal.SIGINT)
				w.group_was_told = true
			} else {
				w.stop_signal = int(sig)
			}
		}
	}
}

// Waits up to `ms` (forever if negative) for anything, and handles whatever came.
@(private = "file")
pump :: proc(ms: int) {
	defer free_all(context.temp_allocator)
	timeout := ms
	if w.notify < 0 && (timeout < 0 || timeout > WATCH_POLL_MS) do timeout = WATCH_POLL_MS
	if w.drop_unclaimed != {} {
		left := ms_until(w.drop_unclaimed)
		if timeout < 0 || left < timeout do timeout = left
	}
	polls := [5]posix.pollfd {
		{fd = w.wake[0], events = {.IN}},
		{fd = w.notify, events = {.IN}},
		{fd = w.reports[0], events = {.IN}},
		{fd = w.questions, events = {.IN}},
		{fd = w.keys ? 0 : -1, events = {.IN}},
	}
	got := posix.poll(raw_data(polls[:]), len(polls), ctypes.int(timeout))
	if polls[4].revents != {} {
		typed: [256]u8
		count := posix.read(0, raw_data(typed[:]), len(typed))
		// At end of input there's nothing more to read.
		if count <= 0 do w.keys = false
		for i in 0 ..< max(count, 0) do if typed[i] == '\n' || typed[i] == '\r' do w.asked_for_all = true
	}
	if w.notify < 0 && got == 0 do w.looked = true

	hear_signals()
	buffer: [4096]u8
	if w.notify >= 0 && .IN in polls[1].revents {
		for posix.read(w.notify, raw_data(buffer[:]), len(buffer)) > 0 {}
		w.looked = true
	}
	read_reports()
	answer_program()
	see_who_has_gone()
	if w.drop_unclaimed != {} && ms_until(w.drop_unclaimed) == 0 {
		w.drop_unclaimed = {}
		for at := len(w.held) - 1; at >= 0; at -= 1 {
			if !w.held[at].claimed do close_held(at)
		}
	}
}

@(private = "file")
pump_for :: proc(ms: int) {
	until := later(ms)
	for w.stop_signal == 0 {
		left := ms_until(until)
		if left == 0 do return
		pump(left)
	}
}

// Waits for a change and returns what changed, or "" on a stop. With `while_running`, also "" when the program ends.
@(private = "file")
wait_for_change :: proc(while_running := false) -> string {
	for w.stop_signal == 0 {
		// In this order: watch first, so whatever happens after is heard about, then look.
		keep_watching()
		changed := what_changed()
		free_all(context.temp_allocator)
		if changed != "" do return changed
		if w.asked_for_all do return ASKED_FOR_ALL
		w.looked = false
		for !w.looked && !w.asked_for_all && w.stop_signal == 0 && !(while_running && w.program.pid == 0) do pump(-1)
		if while_running && w.program.pid == 0 do return ""
		pump_for(WATCH_LOOK_GAP_MS)
	}
	return ""
}

// What `wait_for_change` returns when Enter was pressed and nothing changed.
@(private = "file")
ASKED_FOR_ALL :: "\n"

// Waits until saving has stopped.
@(private = "file")
settle :: proc() {
	for w.stop_signal == 0 {
		before := how_things_stand()
		pump_for(WATCH_QUIET_MS)
		if how_things_stand() == before do return
	}
}

// Asks it to stop, and kills it if it takes too long. Keeps handling everything else while it waits.
@(private = "file")
stop_child :: proc(child: ^Child, told_already := false) {
	if child.pid == 0 do return
	w.stopping = true
	if !told_already {
		posix.kill(-child.pid, .SIGTERM)
		posix.kill(-child.pid, .SIGCONT) // if it's stopped, it would never hear
	}
	until := later(WATCH_STOP_GRACE_SECONDS * 1000)
	killed := false
	for child.pid != 0 {
		left := ms_until(until)
		if left == 0 && !killed {
			watch_say("it didn't stop in %d s, so it's being killed", WATCH_STOP_GRACE_SECONDS)
			posix.kill(-child.pid, .SIGKILL)
			killed = true
		}
		pump(killed ? -1 : left)
	}
	w.stopping = false
}

@(private = "file")
stop_everything :: proc() -> int {
	stop_child(&w.build)
	stop_child(&w.program, w.group_was_told)
	stop_test_broker()
	remove_select_dir(w.select_dir)
	return 128 + w.stop_signal
}

@(private = "file")
start_program :: proc(binary: string, args: []string) {
	command := make([dynamic]string, context.temp_allocator)
	append(&command, binary)
	append(&command, ..args)
	keep: posix.FD = -1
	pair: [2]posix.FD = {-1, -1}
	if w.serves && posix.socketpair(.UNIX, .DGRAM, .IP, &pair) == .OK {
		posix.fcntl(pair[0], .SETFD, posix.FD_CLOEXEC)
		posix.fcntl(pair[1], .SETFD, posix.FD_CLOEXEC)
		nonblocking(pair[0])
		w.questions = pair[0]
		keep = pair[1]
		posix.setenv("SLOPPY_WATCH_SOCKET", fmt.ctprintf("%d", pair[1]), true)
	}
	for &held in w.held do held.claimed = false
	if len(w.held) > 0 do w.drop_unclaimed = later(WATCH_UNCLAIMED_MS)
	child, cant_start := start_child(command[:], keep, w.foreground)
	if keep >= 0 {
		posix.close(keep)
		posix.unsetenv("SLOPPY_WATCH_SOCKET")
	}
	w.program = child
	if cant_start != "" do watch_say("can't run %s: %s", binary, cant_start)
}

// The command line for a run of this compiler that does what this one was asked to.
@(private = "file")
child_command :: proc(verb: string, path: string, options: Options) -> [dynamic]string {
	command := make([dynamic]string)
	append(&command, os.args[0], verb)
	if options.release do append(&command, "--release")
	if options.sanitize do append(&command, "--sanitize")
	if options.tsan do append(&command, "--tsan")
	if options.symbols do append(&command, "-g")
	if options.show_time do append(&command, "--time")
	if verb == "test" {
		if test_filter != "" do append(&command, "--only", test_filter)
		for name in test_tags do append(&command, "--tag", name)
		for name in test_except_tags do append(&command, "--except-tag", name)
		for name in test_layers do append(&command, "--layer", name)
		if options.timeout_given do append(&command, "--timeout", fmt.aprintf("%d", options.timeout))
		if options.jobs > 1 do append(&command, "--jobs", fmt.aprintf("%d", options.jobs))
		if test_counters do append(&command, "--counters")
		if test_bench do append(&command, "--bench")
	}
	append(&command, "--watch-inputs", fmt.aprintf("%d", w.reports[1]))
	if path != "" do append(&command, path)
	return command
}

@(private = "file")
watch_program :: proc(path: string, args: []string, options: Options) -> int {
	command := child_command("run", path, options)
	changed := ""
	for w.stop_signal == 0 {
		started := time.tick_now()
		begin_run()
		cant_start: string
		w.build, cant_start = start_child(command[:], w.reports[1])
		if cant_start != "" {
			watch_say("can't run %s: %s", command[0], cant_start)
			return 1
		}
		for w.build.pid != 0 && w.stop_signal == 0 do pump(-1)
		if w.stop_signal != 0 do break
		worked := w.build_code == 0
		end_run(worked)
		took := time.duration_milliseconds(time.tick_since(started))
		if stale := what_changed(); stale != "" {
			watch_say("%s changed while that was building, so it's building again", shown_path(stale))
			settle()
			changed = stale
			continue
		}
		if worked && w.binary != "" {
			what := w.program.pid != 0 ? "restarting" : "starting"
			if changed != "" {
				watch_say("%s changed: rebuilt in %.0f ms, %s", shown_path(changed), took, what)
			} else {
				watch_say("built in %.0f ms, %s", took, what)
			}
			stop_child(&w.program)
			if w.stop_signal != 0 do break
			start_program(w.binary, args)
		} else if w.program.pid != 0 {
			watch_say("that doesn't compile, so what was running still is. Waiting for a change.")
		} else {
			watch_say("that doesn't compile. Waiting for a change.")
		}
		changed = wait_for_change()
		settle()
	}
	return stop_everything()
}

@(private = "file")
watch_tests :: proc(path: string, options: Options) -> int {
	w.testing = true
	command := child_command("test", path, options)
	if path == "" && len(test_layers) == 0 {
		_, manifest, _ := project_test_section(".")
		for layer in manifest.layers {
			if !layer.watch do watch_say("the layer `%s` isn't run here, as its `watch` is false. `sloppy test --layer %s` runs it.", layer.name, layer.name)
		}
	}
	// Started here, so it outlasts each run and the runs share it instead of each having its own.
	start_test_broker()
	// The first run runs every test; after that, an edit runs the tests that use what it changed. The records for that are this watcher's own.
	w.select_dir = make_select_dir()
	if w.select_dir != "" {
		posix.setenv("SLOPPY_TEST_SELECT", strings.clone_to_cstring(w.select_dir), true)
		w.keys = bool(posix.isatty(0)) && posix.tcgetpgrp(0) == posix.getpgrp()
		if w.keys do watch_say("after the first run, an edit runs the tests that use what it changed, and Enter runs them all")
	}
	// Collects what's changed since the last run that ended by itself, since one stopped part way ran some tests and not others.
	note_change :: proc(changed: string) {
		w.everything = w.everything || w.asked_for_all || changed == ASKED_FOR_ALL || more_than_source_changed()
		w.asked_for_all = false
	}
	for w.stop_signal == 0 {
		begin_run()
		// The change that started this run has been seen; the run reads everything as it is from here on. Otherwise that change would look like one during the run, and stop it.
		for &input in w.inputs do input.stamp = input_stamp(input.kind, input.path)
		tell_broker_a_run_begins()
		if w.everything do posix.setenv("SLOPPY_TEST_SELECT_ALL", "1", true)
		else do posix.unsetenv("SLOPPY_TEST_SELECT_ALL")
		cant_start: string
		w.program, cant_start = start_child(command[:], w.reports[1])
		if cant_start != "" {
			watch_say("can't run %s: %s", command[0], cant_start)
			return 1
		}
		changed := wait_for_change(while_running = true)
		if w.stop_signal != 0 do break
		if changed != "" {
			note_change(changed)
			if changed == ASKED_FOR_ALL do watch_say("stopping these, and running every test")
			else do watch_say("%s changed, so these are stopping, and starting again", shown_path(changed))
			stop_child(&w.program)
			end_run(false)
			settle()
			note_change("")
			continue
		}
		worked := w.program_code == 0
		if a_run_fixture_failed() {
			watch_say("a fixture for the whole run failed, as it said above")
			worked = false
		}
		end_run(worked)
		w.everything = false
		watch_say(worked ? "that passed. Waiting for a change." : "that failed. Waiting for a change.")
		changed = wait_for_change()
		note_change(changed)
		settle()
		note_change("")
		if w.stop_signal != 0 do break
		if changed == ASKED_FOR_ALL do watch_say("running every test")
		else do watch_say("%s changed, so these are starting again", shown_path(changed))
	}
	return stop_everything()
}

// `sloppy run --watch` and `sloppy test --watch`. Returns when told to stop, with the exit code that gives.
run_watch :: proc(command, path: string, args: []string, options: Options) -> int {
	prepare_for_children()
	closed_on_exec(&w.wake)
	closed_on_exec(&w.reports)
	nonblocking(w.wake[0])
	nonblocking(w.wake[1])
	nonblocking(w.reports[0])
	w.questions = -1
	w.notify = -1
	when ODIN_OS == .Linux {
		if os.get_env("SLOPPY_WATCH_POLL", context.temp_allocator) == "" do w.notify = posix.FD(inotify_init1(IN_NONBLOCK | IN_CLOEXEC))
	}
	action := posix.sigaction_t {
		sa_handler = on_watch_signal,
	}
	posix.sigfillset(&action.sa_mask)
	for sig in ([?]posix.Signal{.SIGINT, .SIGTERM, .SIGHUP}) {
		old: posix.sigaction_t
		posix.sigaction(sig, nil, &old)
		if rawptr(old.sa_handler) != rawptr(uintptr(1)) do posix.sigaction(sig, &action, nil) // unless ignored, as `nohup` and a script's background jobs ask
	}
	posix.sigaction(.SIGCHLD, &action, nil)
	posix.sigaction(TERMINAL_ASKED, &action, nil)
	// Blocking SIGTTOU lets this change and write to the terminal while the program has it. What's started unblocks it again.
	ttou: posix.sigset_t
	posix.sigemptyset(&ttou)
	posix.sigaddset(&ttou, .SIGTTOU)
	posix.sigprocmask(.BLOCK, &ttou, nil)
	set_sloppy_variable()
	// Watch the path asked for too, even if it can't be read yet or is a project with nothing in it yet.
	if path != "" {
		kind: Input_Kind = path_is_dir(path) ? .Dir : .File
		add_input(kind, path, input_stamp(kind, path))
	}
	if command == "run" {
		w.foreground = bool(posix.isatty(0)) && posix.tcgetpgrp(0) == posix.getpgrp() && posix.tcgetattr(0, &w.terminal) == .OK
		return watch_program(path, args, options)
	}
	return watch_tests(path, options)
}
