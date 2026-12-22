#+build linux
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// A line added above native code changes only where it says it is, which no C file says. A call added in one function leaves the C of the
// rest alone, with the wrappers they share.
// goes with the C path: how the C of a split build is cut into files. A strict build has no C files.
@(test)
an_edit_changes_only_its_own_c :: proc(t: ^testing.T) {
	old, early, apart, layout := lab_enabled, lab_early, positions_apart, c_layout
	size := os.get_env("SLOPPY_SPLIT_BYTES", context.temp_allocator)
	defer {
		lab_enabled, lab_early, positions_apart, c_layout = old, early, apart, layout
		if size == "" do os.unset_env("SLOPPY_SPLIT_BYTES")
		else do os.set_env("SLOPPY_SPLIT_BYTES", size)
	}
	lab_enabled, lab_early, positions_apart = true, true, true
	os.set_env("SLOPPY_SPLIT_BYTES", "500")
	parts :: proc(t: ^testing.T, above, first: string) -> (files: map[string]bool, positions: string) {
		file := new(Source_File)
		file.path, file.internal = "edits.slop", true
		file.text = edited_source(above, first)
		check_program(file)
		testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
		if program_has_errors(file) do return
		s := split_c(generate_c(file, .Program), 9)
		files = make(map[string]bool)
		for _, i in s.files[:len(s.files)-1] do files[part_text(s, i)] = true
		// What's IR says where it is itself.
		said := strings.builder_make()
		strings.write_string(&said, part_text(s, len(s.files) - 1))
		for f in s.lab_memory do for text in f.records do strings.write_string(&said, text)
		return files, strings.to_string(said)
	}
	before, at := parts(t, "", "")
	moved, at_moved := parts(t, "// one line\n\n", "")
	testing.expect(t, len(before) > 2)
	testing.expect(t, at != at_moved)
	testing.expect_value(t, len(moved), len(before))
	for text in moved do testing.expectf(t, text in before, "a moved line changed this file:\n%s", text)
	called, _ := parts(t, "", "  print(\"${xs.length} of ${xs[0]} at ${xs.length}\")\n")
	changed := 0
	for text in called do if text not_in before do changed += 1
	testing.expectf(t, changed <= 2, "%d of %d files changed", changed, len(called))
}

@(private = "file")
edited_source :: proc(above, first: string) -> string {
	return strings.concatenate({above, `fn first(xs: List<string>, c: Channel<int>) {
`, first, `  c.send(xs.length)
}
fn second(xs: List<string>, c: Channel<int>): string {
  c.send(2)
  let ys: MutList<string> = MutList.empty()
  ys.push("")
  ys[0] = "${xs.length} of ${xs[1]} at ${c.recv() ?? 0}"
  return ys[0].slice(1, to: 3)
}
fn third(xs: List<string>, n: int?): string {
  let at = n.expect("nowhere")
  if at > 5 { panic("too far: ${at}") }
  return xs[at].slice(at)
}
fn main() {
  let c = Channel.bounded<int>(4)
  let xs = ["abc", "defg"]
  first(xs, c)
  print(second(xs, c))
  print(third(xs, xs[0].length - 2))
}
`})
}
