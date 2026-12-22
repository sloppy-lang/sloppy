#+build !wasi
package sloppy

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Builds on what the last one found, and gives what making every pass gives, whatever was remembered.
// goes with the C path: what it remembers is `generate_c`'s passes. A strict build remembers its own.
@(test)
a_remembered_pass_gives_what_every_pass_gives :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux do return
	old_enabled, old_early := lab_enabled, lab_early
	defer {
		lab_enabled, lab_early = old_enabled, old_early
		passes_path = ""
	}
	cache := "build/cache-passes"
	_ = os.remove_all(cache)
	_ = os.make_directory_all(cache)
	defer os.remove_all(cache)
	source := proc(calls: string) -> string {
		return strings.concatenate({`
fn pick() { if $marked<int, int>() { print("A") } else { print("none") } }
fn start() { yield() }
fn pickArg(n: int? = None) { let x = n else { return }; print("${x}") }
fn mix() { pickArg(); pickArg(n: 8) }
fn main() { `, calls, " }\n"})
	}
	generate := proc(t: ^testing.T, text, path: string) -> string {
		file := new(Source_File)
		file.path, file.internal, file.text = "ahead.slop", true, text
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		passes_path = path
		defer passes_path = ""
		made := generate_c(file, .Program)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		return strings.clone(made)
	}
	path := fmt.aprintf("%s/state", cache)
	all := "start(); pick(); mix(); $mark<int, int>()"
	Step :: struct { calls: string, taken, dropped: int }
	steps := []Step{
		{all, 0, 0}, // nothing remembered yet
		{all, 1, 0},
		{"print(\"edited\"); " + "start(); pick(); mix(); $mark<int, int>()", 1, 0},
		{"start(); pick(); mix()", 0, 1}, // the mark's gone
		{"start(); pick(); mix()", 1, 0},
		{all, -1, -1}, // whether the new mark is found before the tasks depends on the order of the walk
		{"pick(); pickArg()", 0, 1}, // and nothing's left to remember
		{"pick(); pickArg()", 0, 0},
	}
	for lab in ([]bool{false, true}) {
		lab_enabled, lab_early = lab, lab
		os.remove(path)
		for step, i in steps {
			passes_taken, passes_dropped = 0, 0
			ahead := generate(t, source(step.calls), path)
			testing.expectf(t, step.taken < 0 || passes_taken == step.taken && passes_dropped == step.dropped, "lab=%v step %d: %d taken and %d dropped", lab, i, passes_taken, passes_dropped)
			testing.expectf(t, ahead == generate(t, source(step.calls), ""), "lab=%v step %d isn't the same C", lab, i)
		}
		testing.expect(t, !path_exists(path))
		for bad in ([]string{"", "tasks", "tasks true\nmark bool|bool\n", "tasks true\nways x y\n", "tasks true\nways 9 nothing/..nothing\n"}) {
			testing.expect(t, try_write_atomic(path, bad))
			testing.expectf(t, generate(t, source(all), path) == generate(t, source(all), ""), "lab=%v from %q isn't the same C", lab, bad)
		}
	}
}
