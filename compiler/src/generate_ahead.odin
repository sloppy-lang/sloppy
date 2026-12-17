#+build !wasi
package sloppy

import "core:fmt"
import "core:hash"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sys/posix"

// A program with tasks or marks is walked again from the start each time a pass finds one: see `generate_c`. What those passes find is nearly
// always what they found the last time the program was built, so a native development build starts with the last pass, taking what's
// remembered, while a copy of this process makes the passes before it as ever. The pass counts only if the copy gets to the very state it
// was started from, which makes it the pass that would have come next. Otherwise it's dropped, and the program is generated from the start.

// Where a program's state is remembered, or nothing to make every pass in turn.
passes_path: string

// While a pass runs on a remembered state: what it says of each function that keeps parameters, by a name that's the same in every
// build, and the names of those functions, as most aren't there. `kept_ahead` turns one into the key this run has for it.
@(private = "file")
ahead_ways: map[string]u64
@(private = "file")
ahead_names: map[string]bool

// For a test: how many passes on a remembered state counted, and how many didn't.
passes_taken, passes_dropped: int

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

// What a pass starts from, a line for each thing: tasks, the marks, and the functions that keep a parameter some calls leave out. With
// `exact`, a function is the one at its place in this run's source, which tells any two apart. Otherwise it's named as another build
// would name it, so an edit above it doesn't matter.
@(private = "file")
pass_state :: proc(tasks, exact: bool) -> string {
	lines := make([dynamic]string, context.temp_allocator)
	for mark in marks_known do append(&lines, fmt.tprintf("mark %s", mark))
	for key, ways in kept_both_ways {
		f, types := kept_fn(key)
		name := exact ? fmt.tprintf("%s:%d", fn_file_path(f), f.decl.pos.offset) : lasting_name(f)
		append(&lines, fmt.tprintf("ways %d %s%s", ways, name, types))
	}
	slice.sort(lines[:])
	return fmt.aprintf("tasks %v\n%s\n", tasks, strings.join(lines[:], "\n", context.temp_allocator))
}

// A key of `kept_both_ways` is its function's address and then its types: see `ways_key`.
@(private = "file")
kept_fn :: proc(key: string) -> (f: ^Fn_Info, types: string) {
	end := strings.index_byte(key, ',')
	if end < 0 do end = len(key)
	address, ok := strconv.parse_u64_of_base(key[:end], 10)
	assert(ok)
	return (^Fn_Info)(uintptr(address)), key[end:]
}

@(private = "file")
fn_file_path :: proc(f: ^Fn_Info) -> string {
	if f.pkg == nil || f.pkg.file == nil do return f.library
	return f.pkg.file.path
}

@(private = "file")
lasting_name :: proc(f: ^Fn_Info) -> string {
	return fmt.tprintf("%s/%s.%s.%s", f.pkg != nil ? f.pkg.path : "", f.library, f.owner != nil ? f.owner.name : "", f.name)
}

// Whether this pass runs on a remembered state that keeps any.
passes_ahead :: proc() -> bool {return len(ahead_names) > 0}

// What the remembered state keeps of `f`'s parameters, put where the passes after this one look for it.
kept_ahead :: proc(f: ^Fn_Info, key: string) {
	if f.name not_in ahead_names || key in kept_both_ways do return
	_, types := kept_fn(key)
	if ways, ok := ahead_ways[fmt.tprintf("%s%s", lasting_name(f), types)]; ok do kept_both_ways[strings.clone(key)] = ways
}

// Takes `text` as what's known, and says whether the pass has tasks. Nothing if it isn't a state `pass_state` wrote.
@(private = "file")
take_state :: proc(text: string) -> (tasks, ok: bool) {
	rest := text
	first := strings.split_lines_iterator(&rest) or_return
	switch first {
	case "tasks true": tasks = true
	case "tasks false":
	case: return
	}
	for line in strings.split_lines_iterator(&rest) {
		switch {
		case line == "":
		case strings.has_prefix(line, "mark "):
			marks_known[strings.clone(line[len("mark "):])] = true
		case strings.has_prefix(line, "ways "):
			parts := strings.split_n(line, " ", 3, context.temp_allocator)
			if len(parts) != 3 do return
			ways := strconv.parse_u64_of_base(parts[1], 10) or_return
			ahead_ways[parts[2]] = ways
			// The name is what's after the last `.` before the types.
			name := parts[2]
			if comma := strings.index_byte(name, ','); comma >= 0 do name = name[:comma]
			ahead_names[name[strings.last_index_byte(name, '.') + 1:]] = true
		case: return
		}
	}
	return tasks, true
}

@(private = "file")
forget_state :: proc() {
	marks_known, kept_both_ways = make(map[string]bool), make(map[string]u64)
	ahead_ways, ahead_names = nil, nil
}

// The pass after the state remembered for this program, if the passes before it do get there. `marks_known` and `kept_both_ways` are then
// as they'd have been, and otherwise empty. A program that had nothing to remember has one pass, so there's nothing to save.
generate_ahead :: proc(file: ^Source_File) -> (text: string, tasks, ok: bool) {
	when ODIN_OS != .Linux do return
	if passes_path == "" do return
	data, err := os.read_entire_file(passes_path, context.allocator)
	if err != nil do return
	remembered := string(data)
	ends: [2]posix.FD
	if posix.pipe(&ends) != .OK do return
	pid := posix.fork()
	if pid == 0 {
		posix.close(ends[0])
		if quiet := posix.open("/dev/null", {.WRONLY}); quiet >= 0 {
			posix.dup2(quiet, 1)
			posix.dup2(quiet, 2)
		}
		if at := passes_reach(file, remembered); at != "" do write_all(ends[1], at)
		posix._exit(0)
	}
	posix.close(ends[1])
	defer posix.close(ends[0])
	if pid < 0 do return
	posix.fcntl(ends[0], .SETFD, posix.FD_CLOEXEC)

	taken: bool
	tasks, taken = take_state(remembered)
	if taken {
		text = generate_pass(file, .Program, tasks)
		ahead_ways, ahead_names = nil, nil
	}
	// A pass that found something wrong is made again in turn, so it's said as it would be.
	if taken && !program_has_errors(file) {
		reached := make([dynamic]u8, context.temp_allocator)
		buffer: [4096]u8
		for {
			n := posix.read(ends[0], &buffer[0], len(buffer))
			if n < 0 && posix.errno() == .EINTR do continue
			if n <= 0 do break
			append(&reached, ..buffer[:n])
		}
		ok = len(reached) > 0 && string(reached[:]) == pass_state(tasks, true)
	} else {
		posix.kill(pid, .SIGKILL)
	}
	for posix.waitpid(pid, nil, {}) < 0 && posix.errno() == .EINTR {}
	if ok {
		passes_taken += 1
		return
	}
	passes_dropped += 1
	forget_state()
	return "", false, false
}

// In the copy: the passes in turn, until what's known is what's remembered, and then exactly what that is. Nothing if they never get there.
@(private = "file")
passes_reach :: proc(file: ^Source_File, remembered: string) -> string {
	tasks := false
	for {
		now := pass_state(tasks, false)
		if now == remembered do return pass_state(tasks, true)
		// What's known only grows.
		if strings.count(now, "\n") > strings.count(remembered, "\n") do return ""
		generate_pass(file, .Program, tasks)
		grew := marks_grew()
		if retry_for_tasks(file) do tasks = true
		else if !grew do return ""
		if program_has_errors(file) do return ""
	}
}

@(private = "file")
write_all :: proc(fd: posix.FD, text: string) {
	rest := transmute([]u8)text
	for len(rest) > 0 {
		n := posix.write(fd, raw_data(rest), len(rest))
		if n < 0 && posix.errno() == .EINTR do continue
		if n <= 0 do return
		rest = rest[n:]
	}
}

// Remembers what the last pass started from, for the next build.
remember_passes :: proc(tasks: bool) {
	if passes_path == "" do return
	if !tasks && len(marks_known) == 0 && len(kept_both_ways) == 0 {
		os.remove(passes_path)
		return
	}
	state := pass_state(tasks, false)
	if data, err := os.read_entire_file(passes_path, context.temp_allocator); err == nil && string(data) == state {
		posix.utimes(strings.clone_to_cstring(passes_path, context.temp_allocator), nil) // it's kept for as long as it's used: see cache.odin
		return
	}
	if make_directories(filepath.dir(passes_path)) == nil do try_write_atomic(passes_path, state)
}
