#+build linux, darwin
package rules

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

import "../core"
import "../libc"

// Something to read from and something to write to, where the program has the rest of the system.
pipe :: proc() -> (from, to: libc.FD) {
	ends: [2]libc.FD
	libc.pipe(&ends)
	return ends[0], ends[1]
}

@(test)
questions_come_apart_as_they_were_put_together :: proc(t: ^testing.T) {
	from, to := pipe()
	questions = libc.fdopen(from, "r")
	long := strings.repeat("ab\\n", 10_000, context.temp_allocator)
	parts := []string{"3\tone\t\ttwo \\t \\n\\r\\\\n\n", "12\n", "0\t", long, "\n", "1\tends with \\\\\t\\\n", "4\ta\x00b\x00\n", "7\tno line's end"}
	text := strings.concatenate(parts, context.temp_allocator)
	libc.write(to, raw_data(text), len(text))
	libc.close(to)

	expect_next :: proc(t: ^testing.T, which: i64, expected: ..string, at := #caller_location) {
		testing.expect_value(t, sl_ir_rules_next(), which, at)
		if !testing.expect_value(t, sl_ir_rules_count(), i64(len(expected)), at) do return
		for want, i in expected {
			part := sl_ir_rules_part(i64(i))
			testing.expect_value(t, string(part.bytes[:part.len]), want, at)
			core.release(part)
		}
	}
	expect_next(t, 3, "3", "one", "", "two \t \n\r\\n")
	expect_next(t, 12, "12")
	expect_next(t, 0, "0", strings.repeat("ab\n", 10_000, context.temp_allocator))
	expect_next(t, 1, "1", "ends with \\", "\\")
	expect_next(t, 4, "4", "a\x00b\x00")
	expect_next(t, 7, "7", "no line's end")
	testing.expect_value(t, sl_ir_rules_next(), -1)
	libc.fclose(questions)
}

@(test)
each_path_read_is_told_with_what_was_there :: proc(t: ^testing.T) {
	from, to := pipe()
	reads = to
	directory, _ := os.make_directory_temp("", "rules", context.temp_allocator)
	file := fmt.tprintf("%s/file", directory)
	_ = os.write_entire_file(file, "hello")
	defer os.remove_all(directory)

	expect_told :: proc(t: ^testing.T, from: libc.FD, path: string, expected: string, started := false, at := #caller_location) {
		name := strings.clone_to_cstring(path, context.temp_allocator)
		tell_read(name, started ? -i64(len(path)) : i64(len(path)))
		room: [5000]u8
		n := libc.read(from, raw_data(room[:]), len(room))
		said := string(room[:max(n, 0)])
		// Its size is the first field of what `stat` said.
		if expected == "5" do said = strings.concatenate({said[:strings.index(said, ".")], said[strings.index(said, "\t"):]}, context.temp_allocator)
		testing.expect_value(t, said, strings.has_prefix(expected, "!") && !started ? expected : fmt.tprintf("%s\t%s\n", expected, path), at)
	}
	expect_told(t, from, file, "5")
	expect_told(t, from, fmt.tprintf("%s/none", directory), "-")
	expect_told(t, from, "/usr/bin/true", "!start", started = true)
	expect_told(t, from, "two\nlines", "!path\n")
	expect_told(t, from, strings.repeat("x", LONGEST_PATH + 1, context.temp_allocator), "!path\n")

	// What can't be a path isn't read, and so not told: the next line is the next path's.
	tell_read("", 0)
	tell_read("a\x00b", 3)
	tell_read(nil, 0)
	room: [100]u8
	n := libc.read(from, raw_data(room[:]), len(room))
	testing.expect_value(t, string(room[:max(n, 0)]), "!start\n")
	libc.close(from)
	libc.close(to)
}
