#+build linux
package sloppy

import "core:os"
import "core:testing"

// An environment of words, bytes, floats and nullable words is made without C, however many of them. The program's output is checked with
// the others in `tests/run`.
// goes with the C path: it reads the C the generator puts around lowered functions, which a strict build has none of.
@(test)
closures_with_scalars_are_made_natively :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	size, set := os.lookup_env("SLOPPY_SPLIT_BYTES", context.allocator)
	defer {
		lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
		if set do os.set_env("SLOPPY_SPLIT_BYTES", size)
		else do os.unset_env("SLOPPY_SPLIT_BYTES")
	}
	lab_enabled, lab_early, positions_apart = true, true, true
	os.set_env("SLOPPY_SPLIT_BYTES", "300")
	text, err := os.read_entire_file("tests/run/closure_captures.slop", context.allocator)
	if !testing.expect(t, err == nil) do return
	file := new(Source_File)
	file.path, file.text = "closure_captures.slop", string(text)
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	if program_has_errors(file) do return
	_ = generate_c(file, .Program)
	bytes, nullable, past_registers, words := 0, 0, 0, 0
	for m in lab_makers() {
		if m.kind != .Closure do continue
		if m.size == 0 do words += 1
		if m.options != 0 do nullable += 1
		if m.count > 6 do past_registers += 1
		for at in m.offsets do if at < 0 {
			bytes += 1
			break
		}
	}
	testing.expect_value(t, words, 1)
	testing.expect(t, bytes >= 6)
	testing.expect_value(t, nullable, 2)
	testing.expect_value(t, past_registers, 2)
}
