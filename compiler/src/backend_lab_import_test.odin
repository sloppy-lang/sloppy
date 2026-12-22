#+build !wasi
package sloppy

import "core:os"
import "core:strings"
import "core:testing"

// goes with the C path: the small program linked in place of C's object. extern_said_test.odin has what a strict build checks of a header.
@(test)
lab_small_import_keeps_checks_and_rejects_header_code :: proc(t: ^testing.T) {
	old, early := lab_enabled, lab_early
	defer lab_enabled, lab_early = old, early
	lab_enabled, lab_early = true, true
	dir :: "build/lab_small_import"
	defer os.remove_all(dir)
	write_program(t, dir, {
		{"main.slop", `extern "scale.h" checked {
  fn scale(n: int): int
}
link "scale.a"
fn main() { print(debug(scale(7))) }
`},
		{"scale.h", "#include <stdint.h>\nint64_t scale(int64_t n);\n"},
	})
	file := load_file(dir + "/main.slop")
	check_program(file)
	testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file))
	source := generate_c(file, .Program)
	m, _, _ := lab_module()
	shim := lab_small_import(source, root_package_dir())
	testing.expect(t, strings.contains(shim.source, "_Static_assert"))
	testing.expect(t, strings.contains(lab_small_assembly(m, source, shim), "jmp lab_import_scale"))
	for header in ([]string{"#define scale(n) ((n)*3)", "static inline int64_t scale(int64_t n) { return n*2; }", "double scale(int64_t);"}) {
		testing.expect(t, os.write_entire_file(dir + "/scale.h", header) == nil)
		testing.expect(t, lab_small_import(source, root_package_dir()).name == "")
	}
}
