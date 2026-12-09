#+build !wasi
package sloppy

import "core:fmt"
import "core:mem/virtual"
import "core:strings"
import "core:testing"

// What someone from TypeScript, Rust or Kotlin writes first: each file in `tests/habits` is one such program. These count how many get a next
// step on their first error. They only go up: lowering one means a message got worse.
HABITS_REJECTED_AT_LEAST :: 69 // 70 until `e.message` became how an `Error`'s message is read, on 2026-12-10, which p60 writes
HABITS_HELPED_AT_LEAST :: 68 // 70 until `pair.0` lost its own error, on 2026-11-19, as old spellings did, and 69 until p60 compiled

// The same for every mistake in `tests/err`, as a share of all of them.
MISTAKES_HELPED_PERCENT_AT_LEAST :: 69

// The first error in reading order, whichever phase found it.
@(private = "file")
first_error :: proc(file: ^Source_File) -> (Diagnostic, bool) {
	sources := files_with_errors(file)
	if len(sources) == 0 do return {}, false
	first := sources[0].diagnostics[0]
	for d in sources[0].diagnostics {
		if d.pos.offset < first.pos.offset do first = d
	}
	return first, true
}

@(test)
habits_get_a_next_step :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	rejected, helped := 0, 0
	for path in list_slop(TESTS_DIR + "/habits") {
		file := load_file(path)
		check_program(file)
		if !program_has_errors(file) do check_generated_code(file)
		first, has_error := first_error(file)
		if !has_error do continue
		rejected += 1
		// This help fits any program, and tells nobody what to change in what they wrote.
		if first.help != "" && !strings.has_prefix(first.help, "Top-level code goes in") do helped += 1
	}
	fmt.printfln("habits: %d rejected, %d with a next step on the first error", rejected, helped)
	testing.expectf(t, rejected >= HABITS_REJECTED_AT_LEAST, "only %d habits were rejected", rejected)
	testing.expectf(t, helped >= HABITS_HELPED_AT_LEAST, "only %d of %d habits got a next step, down from %d", helped, rejected, HABITS_HELPED_AT_LEAST)
}

// `log` has a `console`, but `console.log(x)` means `print`, and pointing at the import gave another error once it was written.
@(test)
console_calls_point_at_print :: proc(t: ^testing.T) {
	cases := [][2]string {
		{"fn main() {\n  console.log(\"hi\")\n}\n", "Write `print(\"text\")`"},
		{"fn main() {\n  console.error(\"hi\")\n}\n", "Write `stderr.print(\"text\")`"},
		{"fn main() {\n  console.warn(\"hi\")\n}\n", "Write `stderr.print(\"text\")`"},
		// `console` on its own is still `log`'s.
		{"fn main() {\n  let c = console()\n}\n", "It's in `log`"},
	}
	for each in cases {
		file := new(Source_File)
		file.path = "x.slop"
		file.text = each[0]
		check_program(file)
		testing.expectf(t, len(file.diagnostics) >= 1 && strings.has_prefix(file.diagnostics[0].help, each[1]), "expected help starting %q in:\n%s\ngot:\n%s", each[1], each[0], format_diagnostics(file))
	}
}

@(test)
mistakes_mostly_get_a_next_step :: proc(t: ^testing.T) {
	arena: virtual.Arena
	testing.expect(t, virtual.arena_init_growing(&arena) == nil)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	total, helped := 0, 0
	for path in list_slop(TESTS_DIR + "/err") {
		// It's there to pin the help, so counting it would flatter this number.
		if strings.has_suffix(path, "habits.slop") do continue
		file := load_file(path)
		check_program(file)
		for source in files_with_errors(file) {
			for d in source.diagnostics {
				total += 1
				if d.help != "" do helped += 1
			}
		}
	}
	percent := helped * 100 / max(total, 1)
	fmt.printfln("mistakes: %d of %d with a next step (%d%%)", helped, total, percent)
	testing.expectf(t, percent >= MISTAKES_HELPED_PERCENT_AT_LEAST, "only %d%% of mistakes get a next step, down from %d%%", percent, MISTAKES_HELPED_PERCENT_AT_LEAST)
}
