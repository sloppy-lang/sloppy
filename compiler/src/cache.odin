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
// Beside them are `rule-runner`, the programs checks ask rules of, `mapper`, what makes the packages a build makes, `macros`, the entries a strict build calls a
// program's C macros through, and `source-*`, the libraries' text for an editor to open.
//
// None of it stays for ever. A build holds a shared lock on its compiler's directory and its program's for as long as it runs, and their times say when
// each was last used, as do those of the rest. At most once a day, a build starts `sloppy __prune` beside it, which removes what nothing has used for
// PRUNE_AFTER_DAYS: a directory only if no build holds it, and moved aside first, so a build that starts just then makes a new one rather than losing what
// it writes. `sloppy clean` removes whatever no build holds, at once.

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
hold_exclusively :: proc(path: string) -> posix.FD {
	fd := posix.open(strings.clone_to_cstring(path, context.temp_allocator), {.CREAT, .RDWR, .CLOEXEC}, {.IRUSR, .IWUSR})
	if fd >= 0 do for flock(fd, LOCK_EX) != 0 && posix.errno() == .EINTR {}
	return fd
}

// The same, but not if anyone has it.
hold_if_free :: proc(fd: posix.FD) -> bool {return flock(fd, LOCK_EX | LOCK_NB) == 0}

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

// Makes `dir` if it isn't there and holds a shared lock on it until this process ends, so pruning leaves it alone, and makes its time now. A pruner can move it
// away between its making and its lock, and then it's made again.
hold_cache_dir :: proc(dir: string) -> os.Error {
	lock := fmt.tprintf("%s/%s", dir, CACHE_LOCK)
	for _ in 0 ..< 16 {
		make_directories(dir) or_return
		file, err := os.open(lock, {.Read, .Create}, os.Permissions_Read_All + {.Write_User})
		if err == .Not_Exist do continue
		if err != nil do return err
		fd := posix.FD(os.fd(file))
		for flock(fd, LOCK_SH) != 0 && posix.errno() == .EINTR {}
		held, there: posix.stat_t
		if posix.fstat(fd, &held) == .OK && posix.stat(strings.clone_to_cstring(lock, context.temp_allocator), &there) == .OK && held.st_ino == there.st_ino && held.st_dev == there.st_dev {
			posix.utimes(strings.clone_to_cstring(dir, context.temp_allocator), nil)
			return nil // and the lock is held until this process ends
		}
		os.close(file)
	}
	return .Invalid_Dir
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
	unused :: proc(e: os.File_Info, cutoff: time.Time) -> bool {return time.diff(e.modification_time, cutoff) > 0}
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
			programs, _ := read_directory(fmt.tprintf("%s/programs", e.fullpath), context.temp_allocator)
			for p in programs {
				if strings.has_suffix(p.name, ".gone") do freed += remove_tree(p.fullpath)
				else if p.type != .Directory do continue
				else if !unused(p, cutoff) do freed += remove_unfinished(p.fullpath)
				else if !remove_unheld(p, &freed) do held += 1
			}
		case e.name == "rule-runner" || e.name == "mapper" || e.name == "passes" || e.name == "bodies" || e.name == "macros":
			inside, _ := read_directory(e.fullpath, context.temp_allocator)
			for f in inside {
				if unused(f, cutoff) do freed += remove_tree(f.fullpath)
				else if f.type == .Directory do freed += remove_unfinished(f.fullpath)
			}
			freed += remove_unfinished(e.fullpath)
		case strings.has_prefix(e.name, "source-") || strings.has_prefix(e.name, "loops-"):
			if unused(e, cutoff) {
				freed += remove_tree(e.fullpath)
			} else {
				freed += remove_unfinished(e.fullpath)
				// A nested library's text is in a directory for each part of its name before the last, as `queue/admin.slop`, as deep as names go.
				if strings.has_prefix(e.name, "source-") do freed += remove_unfinished_below(e.fullpath)
			}
		case e.name == "since":
			// `sloppy test --since`: a program at a commit, each touched when it's used, and in `records`, each package's records and what a run that was
			// stopped left behind, each by when it was last written. See test_since.odin.
			inside, _ := read_directory(e.fullpath, context.temp_allocator)
			for f in inside {
				if f.name != "records" {
					if unused(f, cutoff) do freed += remove_tree(f.fullpath)
					continue
				}
				records, _ := read_directory(f.fullpath, context.temp_allocator)
				for r in records do if unused(r, cutoff) do freed += remove_tree(r.fullpath)
				os.remove(f.fullpath) // only if that left it empty
			}
			os.remove(e.fullpath)
		}
	}
	return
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

// Removes a directory no build holds, moving it aside first, so that a build starting now makes a new one rather than writing into what's going. One with no lock
// is from a compiler from before there were any, which can't say it's in use, so it's only removed once it's an hour old.
@(private = "file")
remove_unheld :: proc(dir: os.File_Info, freed: ^i64) -> bool {
	lock := posix.open(fmt.ctprintf("%s/%s", dir.fullpath, CACHE_LOCK), {.CLOEXEC})
	if lock < 0 && time.since(dir.modification_time) < time.Hour do return false
	if lock >= 0 && flock(lock, LOCK_EX | LOCK_NB) != 0 {
		posix.close(lock)
		return false
	}
	gone := fmt.tprintf("%s.%d.gone", dir.fullpath, posix.getpid())
	moved := os.rename(dir.fullpath, gone) == nil
	if lock >= 0 do posix.close(lock)
	if moved do freed^ += remove_tree(gone)
	return moved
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
lab_kept_path_of :: proc(path: string) -> string {return remembered_path(path, "bodies")}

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
