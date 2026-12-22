#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

@(test)
lab_ir_rules_answer_only_checked_pure_expressions :: proc(t: ^testing.T) {
	file := new(Source_File)
	file.path = "pure.slop"
	file.text = `
fn divides(n: int): bool { return 42 % n == 0 }
type Factor(int) where divides(self)
type Title(string) where !self.trim().isEmpty() else "needs words"
fn show(comptime pattern: string) {
  inline for part in pattern.split(",") { print(part) }
}
fn main() {
  print("${Factor(7).value}")
  print("${Factor(0).value}")
  print(Title("　").value)
  show("a,,b,")
}
`
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	if !testing.expect(t, len(pending_rules) == 3 && len(comptime_uses) == 1) do return
	first, second, use := pending_rules[0].expr, pending_rules[1].expr, comptime_uses[0]
	lab_ir_rules(file)
	testing.expect(t, first.rule_proved && !second.rule_proved)
	testing.expect(t, len(pending_rules) == 1 && pending_rules[0].expr == second)
	testing.expect(t, strings.contains(format_diagnostics(file), "needs words"))
	testing.expect_value(t, len(comptime_uses), 0)
	values := call_values(use.e.v.(Call))
	if testing.expect(t, values != nil) do testing.expect_value(t, values.lists[use.f.decl.value_loops[0].at], `["a", "", "b", ""]`)
}
