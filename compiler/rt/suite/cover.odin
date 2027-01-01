#+build linux, darwin
package suite

import "base:intrinsics"

import "../core"
import "../libc"

// What each test entered, for a watcher's choice of tests and for `--since`. Each function the program has for these says its byte as it starts, and after each
// test the bytes that are set go to the file that SLOPPY_TEST_COVER names. See backend_lab_cover.odin.

@(private = "file")
SLOTS :: 65536

// A byte for each function, set once it's entered, in memory that the tests' children have too. The first is no function's: it's set by what changes without
// the code changing, as a file the test read does, and then the test runs each time.
@(private = "file")
entered: ^[SLOTS]u8

@(export)
sl_cover_enter :: proc "c" (slot: i64) {
	intrinsics.atomic_store_explicit(&entered[slot], 1, .Relaxed) // from any thread
}

@(private = "file")
leaving: string // the names of tests that needn't run, a line each
@(private = "file")
rerun_on: string // the project's folder, then a line for each pattern of its `rerunOn`

@(private)
cover_start :: proc "contextless" () {
	shared := libc.mmap(nil, SLOTS, {.READ, .WRITE}, {.SHARED, .ANONYMOUS})
	if shared == libc.MAP_FAILED do libc.abort()
	entered = (^[SLOTS]u8)(shared)
	if patterns := libc.getenv("SLOPPY_TEST_RERUN_ON"); patterns != nil do rerun_on = string(libc.strdup(patterns))
	core.sl_test_reads = reads
}

// `--leave FILE`
@(private)
cover_leave :: proc "contextless" (path: cstring) {
	if entered == nil do return
	if text, error := read_file(path); error == .NONE do leaving = string(text)
}

@(private)
cover_left :: proc "contextless" (name: string) -> bool {
	rest := leaving
	for line in next_part(&rest, '\n') do if line == name && name != "" do return true
	return false
}

// Says what was entered since this was last called, on a line of its own. Each of the copies under `--jobs` adds its lines to the same file, so it's written
// at once. What didn't pass is `run`, as it runs again each time.
@(private)
cover_say :: proc "contextless" (kind, name: cstring, passed: bool) {
	if entered == nil do return
	if to := libc.getenv("SLOPPY_TEST_COVER"); to != nil && libc.strchr(name, '\n') == nil {
		line: Line
		libc.fprintf(line_begin(&line), "%s\t%s\t", kind, cstring("pass") if passed && entered[0] == 0 else "run")
		for was, slot in entered[1:] do if was != 0 do libc.fprintf(line.to, "%d ", i32(slot + 1))
		libc.fprintf(line.to, "\t%s\n", name)
		line_append(&line, to)
	}
	entered^ = {}
}

// For `--since`, what a host ran, with its own function first.
@(private)
cover_say_hosted :: proc "contextless" (key, host: cstring) {
	to := libc.getenv("SLOPPY_SINCE_HOSTS")
	if entered == nil || to == nil || host == nil || libc.strpbrk(key, "\n\t") != nil do return
	line: Line
	libc.fprintf(line_begin(&line), "host\t%s\t%s\t", key, host)
	for function in rows(program.functions) do if entered[function.slot] != 0 do libc.fprintf(line.to, "%s ", function.recorded.value)
	libc.fputs("\n", line.to)
	line_append(&line, to)
}

@(private = "file")
line_append :: proc "contextless" (line: ^Line, path: cstring) {
	text := line_end(line)
	defer libc.free(raw_data(text))
	file := libc.open(path, {.WRONLY, .APPEND, .CREAT, .CLOEXEC}, {.IRUSR, .IWUSR})
	if file < 0 do return
	write_all(file, text)
	libc.close(file)
}

// A test read this file, or with a length below 0 ran it, or none is known. It's `sl_test_reads`.
@(private = "file")
reads :: proc "c" (path: cstring, length: i64) {
	whole: [4096]u8
	if path != nil && length > 0 {
		if absolute, ok := without_dots(whole[:], ([^]u8)(path)[:length]); ok && (is_temporary(absolute) || has_everything_rerun(absolute)) do return
	}
	intrinsics.atomic_store_explicit(&entered[0], 1, .Relaxed)
}

// What tests make for themselves, and devices.
@(private = "file")
is_temporary :: proc "contextless" (path: string) -> bool {
	return is_under(path, string(libc.getenv("TMPDIR"))) || is_under(path, "/tmp") || is_under(path, "/dev")
}

// Whether the watcher runs every test again when this file changes, as `rerunOn` says.
@(private = "file")
has_everything_rerun :: proc "contextless" (path: string) -> bool {
	patterns := rerun_on
	root, _ := next_part(&patterns, '\n')
	if root == "" || !is_under(path, root) || len(path) <= len(root) do return false
	inside := path[len(root) + 1:]
	for pattern in next_part(&patterns, '\n') {
		name: [1024]u8
		if len(pattern) >= len(name) do continue
		copy(name[:], pattern)
		if libc.strpbrk(cstring(raw_data(name[:])), "*?[") != nil ? matches(inside, pattern) : is_under(inside, pattern) do return true
	}
	return false
}

// Whether that's the folder, or in it.
@(private)
is_under :: proc "contextless" (path, folder: string) -> bool {
	folder := folder
	for len(folder) > 1 && folder[len(folder) - 1] == '/' do folder = folder[:len(folder) - 1]
	return folder != "" && len(path) >= len(folder) && path[:len(folder)] == folder && (len(path) == len(folder) || path[len(folder)] == '/')
}

// Whether a path from the project's folder is what a pattern means, where `**` is any number of folders.
@(private)
matches :: proc "contextless" (path, pattern: string) -> bool {
	path, pattern := path, pattern
	part, more := next_part(&pattern, '/')
	if !more do return path == ""
	if part == "**" {
		for !matches(path, pattern) do if _, left := next_part(&path, '/'); !left do return false
		return true
	}
	name := next_part(&path, '/') or_return
	names: [2][256]u8 // `fnmatch` wants each with a NUL after it
	if len(name) >= len(names[0]) || len(part) >= len(names[1]) do return false
	copy(names[0][:], name)
	copy(names[1][:], part)
	return libc.fnmatch(cstring(raw_data(names[1][:])), cstring(raw_data(names[0][:])), {}) == 0 && matches(path, pattern)
}

// The path from the root, without its `.` and `..` as they're written, as that's all a pattern can be held against. Not if it's very long, or nobody can say
// what it starts from.
@(private)
without_dots :: proc "contextless" (into: []u8, path: []u8) -> (whole: string, ok: bool) {
	if len(path) >= 2048 do return
	length := 0
	add :: proc "contextless" (into: []u8, length: ^int, path: string) {
		rest := path
		for part in next_part(&rest, '/') {
			switch part {
			case "", ".":
			case "..": for length^ > 0 {
				length^ -= 1
				if into[length^] == '/' do break
			}
			case:
				into[length^] = '/'
				length^ += 1 + copy(into[length^ + 1:], part)
			}
		}
	}
	if path[0] != '/' {
		folder: [2000]u8
		if libc.getcwd(raw_data(folder[:]), len(folder)) == nil do return
		add(into, &length, string(cstring(raw_data(folder[:]))))
	}
	add(into, &length, string(path))
	return string(into[:length]) if length > 0 else "/", true
}
