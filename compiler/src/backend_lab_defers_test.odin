#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// Both exits must keep the return value alive across the two cleanups.
// The later block changes what the earlier call will read.
@(test)
lab_ir_defer_borrows_shared_cells_on_every_exit :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "cleanup.slop"
	file.text = `
fn note(s: string) { print(s) }
fn choose(early: bool): string {
  var text = "first"
  var n = 1
  defer note("${text} ${n}")
  defer { text = "last"; n += 1 }
  if early { return text }
  text = "later"
  return text
}
fn main() { print(choose(true)); print(choose(false)) }
`
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	p: Lab_IR_Program
	saved := lab_direct
	lab_direct = nil
	defer lab_direct = saved
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	entries: [dynamic]Lab_Function
	if !testing.expect_value(t, lab_ir_resolve(&p, &entries), "") do return
	testing.expect_value(t, lab_verify(p.module), "")
	for &entry in entries do testing.expect_value(t, lab_verify_memory(&entry), "")
	cleanups := 0
	for fn in p.module.functions {
		if !strings.has_prefix(fn.name, "lab_fn_cleanup_") do continue
		cleanups += 1
		testing.expect_value(t, len(fn.params), 2)
		for kind, i in fn.params do testing.expect(t, kind == "obj" && !fn.takes[i])
	}
	testing.expect_value(t, cleanups, 2)
}
