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
		for kind, i in fn.params do testing.expect(t, kind == .Obj && !fn.takes[i])
	}
	testing.expect_value(t, cleanups, 2)
}

// Cells of two record types in one program: each kind of cell has helpers of its own, as the verifier takes one signature for a helper's
// name across the whole program. tests/cache/cache.slop failed in the verifier with `bad bridge signature ... fn_defer_ref_get` here.
@(test)
lab_ir_defer_cells_of_two_records :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "cells.slop"
	file.text = `
type A = { n: int }
type B = { s: string }
fn one(): int {
  var a: A? = A { n: 1 }
  defer { if let x = a { print("${x.n}") } }
  a = A { n: 2 }
  return 1
}
fn two(): int {
  var b: B? = B { s: "x" }
  defer { if let y = b { print(y.s) } }
  b = B { s: "y" }
  return 2
}
fn main() { print("${one() + two()}") }
`
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	p: Lab_IR_Program
	if !testing.expect_value(t, lab_ir_program(file, &p), "") do return
	defer p.gen^ = {}
	entries: [dynamic]Lab_Function
	if !testing.expect_value(t, lab_ir_resolve(&p, &entries), "") do return
	testing.expect_value(t, lab_verify(p.module), "")
	gets := 0
	for fn in p.module.functions do for call in fn.calls do if strings.has_prefix(call.instance, "fn_defer_ref_get__") do gets += 1
	testing.expect(t, gets >= 2)
}
