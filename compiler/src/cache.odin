#+build !wasi
package sloppy

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sys/posix"
import "core:time"

// What's kept in `cache_dir()`: a directory for each build of the compiler and set of flags, named for a hash of what's built into it, with the runtime and the
// libraries compiled for it, and in its `programs`, a directory for each program built, with its C, its objects and its binary unless `-o` put it elsewhere.
// Beside them are `prepared-c`, the C packages link, compiled, `macros`, the entries a build calls a program's C macros through, `mapper`, what makes the
// packages a build makes, `since`, what `sloppy test --since` compares with, `strict-objects`, what LLVM wrote for release builds, `kit`, which of the
// kit's files have been checked, `rule-runner`, the programs checks ask rules of, and `source-*`, the libraries' text for an editor to open.
//
// None of it stays for ever. A build holds a shared lock on each directory it goes on using by name, as its compiler's, its program's and those of the C
// it links, for as long as it runs, and their times say when each was last used, as do those of the rest, which are files read whole. At most once a day,
// a build starts `sloppy __prune` beside it, which removes what nothing has used for PRUNE_AFTER_DAYS: a directory only if no build holds it, and moved
// aside first, so a build that starts just then makes a new one rather than losing what it writes. `sloppy clean` removes whatever no build holds, at once.

PRUNE_AFTER_DAYS :: 14
PRUNE_COMMAND :: "__prune"

@(private = "file")
CACHE_LOCK :: ".lock"
@(private = "file")
BUILD_LOCK :: ".build"
@(private = "file")
PRUNED_STAMP :: "pruned" // its time is when the cache was last pruned

when ODIN_OS == .Darwin {
	foreign import cache_libc "system:System"
} else {
	foreign import cache_libc "system:c"
}
@(private = "file")
foreign cache_libc {
	flock :: proc "c" (fd: posix.FD, operation: c.int) -> c.int ---
}
@(private = "file")
LOCK_SH :: 1
@(private = "file")
LOCK_EX :: 2
@(private = "file")
LOCK_NB :: 4

// Holds `path`, made if it isn't there, for this process alone, waiting for whoever has it now, until the process ends or `let_go` is given what this returns.
// A pruner that had it can have removed it, and then it's made again.
hold_exclusively :: proc(path: string) -> posix.FD {
	for _ in 0 ..< 16 {
		fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CREAT, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
		if fd < 0 do return fd
		for flock(fd, LOCK_EX) != 0 && posix.errno() == .EINTR {}
		if is_still_at(fd, path) do return fd
		posix.close(fd)
	}
	return -1
}

// Whether an open file is the one at `path` now, and not one a pruner has moved away since it was opened.
@(private = "file")
is_still_at :: proc(fd: posix.FD, path: string) -> bool {
	held, there: posix.stat_t
	return posix.fstat(fd, &held) == .OK && posix.stat(strings.clone_to_cstring(path, context.temp_allocator), &there) == .OK && held.st_ino == there.st_ino && held.st_dev == there.st_dev
}

let_go :: proc(held: posix.FD) {
	if held >= 0 do posix.close(held)
}

// A program's directory, held by one build of it at a time, from before it writes anything there until its binary is in place. A build keeps its C
// and objects there under names that hash what they were made from, the list of headers the last build read among it, and removes what earlier builds
// kept that it doesn't use. So a build that starts once another has written that list removes the C of one that started before, which it may still be
// compiling: as when checks that each build the program a `grpc.client` runs to make the same package start at once. Instead the later one waits, and
// then has nothing to compile. The lock goes with the process, so a build that was killed holds nothing, and what it was writing has a name of its own
// that no other build reads.
hold_program_dir :: proc(dir: string) -> posix.FD {
	return hold_exclusively(fmt.tprintf("%s/%s", dir, BUILD_LOCK))
}

// Makes `dir` if it isn't there and holds a shared lock on it until this process ends, so pruning leaves it alone, and makes its time now. That takes an open
// file, and a program can link more C files than a process may have open. So once half of those are, a build goes without for the rest, which only a
// `sloppy clean` while it runs can take.
hold_cache_dir :: proc(dir: string) -> os.Error {
	held := hold_cache_dir_for_now(dir) or_return
	limit: posix.rlimit
	if posix.getrlimit(.NOFILE, &limit) == .OK && u64(held) >= u64(limit.rlim_cur) / 2 do let_go(held)
	return nil
}

// The same until `let_go` is given what this returns. A pruner can move the directory away between its making and its lock, and then it's made again.
hold_cache_dir_for_now :: proc(dir: string) -> (held: posix.FD, err: os.Error) {
	lock := fmt.tprintf("%s/%s", dir, CACHE_LOCK)
	for _ in 0 ..< 16 {
		make_directories(dir) or_return
		file, open_err := os.open(lock, {.Read, .Create}, os.Permissions_Read_All + {.Write_User})
		if open_err == .Not_Exist do continue
		if open_err != nil do return -1, open_err
		fd := posix.FD(os.fd(file))
		for flock(fd, LOCK_SH) != 0 && posix.errno() == .EINTR {}
		if is_still_at(fd, lock) {
			posix.utimes(strings.clone_to_cstring(dir, context.temp_allocator), nil)
			return fd, nil
		}
		os.close(file)
	}
	return -1, .Invalid_Dir
}

// Once a day, starts `sloppy __prune` beside this build, with nothing of this process's open, as what it removes can take a while and the build shouldn't wait
// for it. This only waits for it to leave the process that prunes behind. Not under a test's guard, which would see that as left running, and whose caches
// are its own.
prune_cache_if_due :: proc(base: string) {
	if os.get_env("SLOPPY_TEST_MARK", context.temp_allocator) != "" || self_binary() == nil do return
	stamp := fmt.tprintf("%s/%s", base, PRUNED_STAMP)
	if info, err := os.stat(stamp, context.temp_allocator); err == nil && time.since(info.modification_time) < 24 * time.Hour do return
	// Whoever's first to change it prunes. Two at once look at the same things, and each directory still only goes once.
	write_atomic(stamp, "")
	argv := [6]cstring{self_binary(), PRUNE_COMMAND, strings.clone_to_cstring(base, context.temp_allocator), fmt.ctprintf("%d", PRUNE_AFTER_DAYS), "--detach", nil}
	nothing := posix.open("/dev/null", {.RDWR, .CLOEXEC})
	pid := start_plain(raw_data(argv[:]), nothing, nothing, nothing, nil)
	if nothing >= 0 do posix.close(nothing)
	if pid > 0 do for posix.waitpid(pid, nil, {}) < 0 && posix.errno() == .EINTR {}
}

// `sloppy __prune BASE DAYS [--detach]`: removes what's in the cache at BASE that nothing has used for DAYS. A build has it `--detach`, and then it goes on in a
// process of its own, in a session of its own, so nothing waits for it and a Ctrl-C meant for the build doesn't stop it partway.
run_prune :: proc(args: []string) -> ! {
	if len(args) < 2 || len(args) > 3 do os.exit(2)
	days, days_ok := strconv.parse_int(args[1])
	if !days_ok || days < 0 do os.exit(2)
	if len(args) == 3 {
		if args[2] != "--detach" do os.exit(2)
		if posix.fork() != 0 do _exit(0)
		posix.setsid()
		for fd in 3 ..< CLOSED_IN_GUARD do posix.close(posix.FD(fd))
	}
	prune_cache(args[0], time.Duration(days) * 24 * time.Hour)
	os.exit(0)
}

// `sloppy clean`: everything in the cache that no build running now holds.
run_clean :: proc(args: []string) -> int {
	if len(args) > 0 {
		fmt.eprintfln("sloppy: `clean` takes nothing, and not `%s`. It cleans the cache, which is %s.", args[0], cache_dir() != "" ? cache_dir() : "under $XDG_CACHE_HOME or ~/.cache")
		return 2
	}
	base := cache_dir()
	if base == "" {
		fmt.eprintln("sloppy: neither HOME nor XDG_CACHE_HOME is set, so there's no cache to clean.")
		return 1
	}
	freed, held := prune_cache(base, 0)
	fmt.printf("removed %s from %s", size_in_words(freed), base)
	if held > 0 do fmt.printf(", and left %d director%s that builds running now are using", held, held == 1 ? "y" : "ies")
	fmt.println()
	return 0
}

// Removes from the cache at `base` what hasn't been used for `unused_for`, and gives how many bytes went and how many directories it left because a build
// held them.
prune_cache :: proc(base: string, unused_for: time.Duration) -> (freed: i64, held: int) {
	entries, err := read_directory(base, context.temp_allocator)
	if err != nil do return
	cutoff := time.time_add(time.now(), -unused_for)
	for e in entries {
		switch {
		case strings.has_suffix(e.name, ".gone"): // moved aside by a pruner that was stopped partway
			freed += remove_tree(e.fullpath)
		case is_compiler_dir(e.name) && e.type == .Directory:
			if unused(e, cutoff) {
				if remove_unheld(e, &freed) do continue
				held += 1
			}
			freed += remove_unfinished(e.fullpath)
			held += prune_folder(fmt.tprintf("%s/programs", e.fullpath), cutoff, &freed)
		case e.name == "mapper":
			held += prune_folder(e.fullpath, cutoff, &freed)
		case e.name == "prepared-c" || e.name == "macros":
			held += prune_folder(e.fullpath, cutoff, &freed, prepared = true)
		case e.name == "rule-runner" || e.name == "passes" || e.name == "bodies" || e.name == "strict-objects" || e.name == "kit":
			// Files that are read whole, so one that goes is only made again.
			inside, _ := read_directory(e.fullpath, context.temp_allocator)
			for f in inside do if unused(f, cutoff) do freed += remove_tree(f.fullpath)
			freed += remove_unfinished(e.fullpath)
		case strings.has_prefix(e.name, "loops-"):
			if unused(e, cutoff) && !remove_unheld(e, &freed) do held += 1
		case strings.has_prefix(e.name, "source-"):
			if unused(e, cutoff) {
				freed += remove_tree(e.fullpath)
			} else {
				freed += remove_unfinished(e.fullpath)
				// A nested library's text is in a directory for each part of its name before the last, as `queue/admin.slop`, as deep as names go.
				freed += remove_unfinished_below(e.fullpath)
			}
		case e.name == "since":
			// `sloppy test --since`: a directory for the program at each commit, and `records`, with each package's records and what a run that was
			// stopped left behind. Every run uses `records`, so what's in it goes by when it was last written. See test_since.odin.
			held += prune_folder(e.fullpath, cutoff, &freed)
			if records, gone := os.stat(fmt.tprintf("%s/records", e.fullpath), context.temp_allocator); gone == nil {
				if lock, free := hold_unheld(records); free {
					inside, _ := read_directory(records.fullpath, context.temp_allocator)
					for f in inside do if unused(f, cutoff) do freed += remove_tree(f.fullpath)
					let_go(lock)
				}
			}
			os.remove(e.fullpath)
		}
	}
	return
}

@(private = "file")
unused :: proc(e: os.File_Info, cutoff: time.Time) -> bool {return time.diff(e.modification_time, cutoff) > 0}

// Removes what's in `folder` that nothing has used since `cutoff` and no build holds, and from the directories that stay, what a build that was killed
// left. Gives how many directories it left because a build held them. `prepared` is for what's made of C, where a directory whose name is no hash is
// another such folder, as a sanitizer's or a target's: see kit_prepared_root.
@(private = "file")
prune_folder :: proc(folder: string, cutoff: time.Time, freed: ^i64, prepared := false) -> (held: int) {
	entries, _ := read_directory(folder, context.temp_allocator)
	for e in entries {
		is_dir := e.type == .Directory
		if strings.has_suffix(e.name, ".gone") do freed^ += remove_tree(e.fullpath)
		else if prepared && is_dir && !strings.has_prefix(e.name, ".") && !is_preparation(e.name) do held += prune_folder(e.fullpath, cutoff, freed, prepared)
		else if !unused(e, cutoff) {
			if is_dir do freed^ += remove_unfinished(e.fullpath)
		} else if !remove_unheld(e, freed) && is_dir do held += 1
	}
	freed^ += remove_unfinished(folder)
	return
}

// Whether a directory is named as what's prepared is, for the start of a hash: see lab_ir_prepared_key.
@(private = "file")
is_preparation :: proc(name: string) -> bool {
	if len(name) < 24 do return false
	for c in name[:24] do if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
	return true
}

// What a process that was killed while it wrote left in `dir`: a file under the name `private_name` gives, or the C compiler's list of what it read beside
// one, which nothing reads by that name, as what's finished is renamed or linked to the name it's kept by. A build writes one for seconds, so it goes once
// it's a day old, whichever process's it was.
@(private = "file")
remove_unfinished :: proc(dir: string) -> (freed: i64) {
	entries, _ := read_directory(dir, context.temp_allocator)
	for f in entries do if is_private_name(f.name) && time.since(f.modification_time) > 24 * time.Hour do freed += remove_tree(f.fullpath)
	return
}

// `remove_unfinished` in each directory under this one, at any depth.
@(private = "file")
remove_unfinished_below :: proc(dir: string) -> (freed: i64) {
	entries, _ := read_directory(dir, context.temp_allocator)
	for f in entries do if f.type == .Directory && !is_private_name(f.name) do freed += remove_unfinished(f.fullpath) + remove_unfinished_below(f.fullpath)
	return
}

// Whether `name` is one `private_name` gave, `NAME.PID.tmp`, or that with `.d` after it.
is_private_name :: proc(name: string) -> bool {
	rest := strings.trim_suffix(name, ".d")
	if !strings.has_suffix(rest, ".tmp") do return false
	rest = rest[:len(rest) - len(".tmp")]
	digits := 0
	for digits < len(rest) && rest[len(rest) - 1 - digits] >= '0' && rest[len(rest) - 1 - digits] <= '9' do digits += 1
	return digits > 0 && digits + 1 < len(rest) && rest[len(rest) - 1 - digits] == '.'
}

// A compiler's directory is named for a hash, and for the target after a `-` if it's for another.
@(private = "file")
is_compiler_dir :: proc(name: string) -> bool {
	digits := 0
	for c in name {
		if c == '-' do break
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') do return false
		digits += 1
	}
	return digits > 0 && digits <= 16
}

// Removes a directory no build holds, moving it aside first, so that a build starting now makes a new one rather than writing into what's going. Or a file,
// as the lock beside a preparation.
@(private = "file")
remove_unheld :: proc(e: os.File_Info, freed: ^i64) -> bool {
	lock, free := hold_unheld(e)
	if !free do return false
	gone := fmt.tprintf("%s.%d.gone", e.fullpath, posix.getpid())
	moved := os.rename(e.fullpath, gone) == nil
	let_go(lock)
	if moved do freed^ += remove_tree(gone)
	return moved
}

// Holds a directory, by the lock in it, or a file, for this process alone, if nothing else holds it. A directory with no lock is from a compiler from before
// there were any, which can't say it's in use, so it's only taken for one nothing uses once it's an hour old.
@(private = "file")
hold_unheld :: proc(e: os.File_Info) -> (lock: posix.FD, free: bool) {
	path := e.type == .Directory ? fmt.tprintf("%s/%s", e.fullpath, CACHE_LOCK) : e.fullpath
	lock = posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CLOEXEC})
	if lock < 0 do return lock, time.since(e.modification_time) >= time.Hour
	if flock(lock, LOCK_EX | LOCK_NB) == 0 && is_still_at(lock, path) do return lock, true
	posix.close(lock)
	return -1, false
}

// Removes a file, or a directory and all that's in it, without following links, and gives how many bytes that was.
@(private = "file")
remove_tree :: proc(path: string) -> (freed: i64) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD() // a cache can hold a million files
	info, err := os.lstat(path, context.temp_allocator)
	if err != nil do return 0
	if info.type == .Directory {
		entries, _ := read_directory(path, context.temp_allocator)
		for e in entries do freed += remove_tree(e.fullpath)
	} else {
		freed = info.size
	}
	_ = os.remove(path)
	return
}

@(private = "file")
size_in_words :: proc(bytes: i64) -> string {
	switch {
	case bytes >= 1 << 30: return fmt.tprintf("%.1f GB", f64(bytes) / f64(1 << 30))
	case bytes >= 1 << 20: return fmt.tprintf("%.1f MB", f64(bytes) / f64(1 << 20))
	case bytes >= 1 << 10: return fmt.tprintf("%.1f KB", f64(bytes) / f64(1 << 10))
	}
	return fmt.tprintf("%d bytes", bytes)
}

// Set before generating, so `compile` doesn't have to have worked out its own directories.
passes_path_of :: proc(path: string) -> string {return remembered_path(path, "passes")}

@(private = "file")
remembered_path :: proc(path, kind: string) -> string {
	base, compiler := cache_dir(context.temp_allocator), compiler_identity()
	if base == "" || compiler == "" do return ""
	whole := path
	if !filepath.is_abs(whole) {
		cwd, err := os.get_working_directory(context.temp_allocator)
		if err != nil do return ""
		whole = fmt.tprintf("%s/%s", cwd, whole)
	}
	whole, _ = filepath.clean(whole, context.temp_allocator)
	key := hash.fnv64a(transmute([]u8)strings.concatenate({compiler, "\x00", whole}, context.temp_allocator))
	return fmt.aprintf("%s/%s/%x", base, kind, key)
}
