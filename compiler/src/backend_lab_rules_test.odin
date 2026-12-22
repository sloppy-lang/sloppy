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

// The parent builds requests against the ordinary C. A native pass must
// answer those same names and still see the build-time side of the prelude.
// goes with the C path: the evaluator written in C. lab_ir_rules_answer_only_checked_pure_expressions and rules_in_a_build_test.odin have a strict build's.
@(test)
lab_rules_keep_dispatch_and_build_context :: proc(t: ^testing.T) {
	old, apart, layout := lab_enabled, positions_apart, c_layout
	defer lab_enabled, positions_apart, c_layout = old, apart, layout
	roots, names := rule_roots, rule_root_names
	defer rule_roots, rule_root_names = roots, names
	lab_enabled, positions_apart = false, false
	file := new(Source_File)
	file.path, file.internal = "asked.slop", true
	file.text = `
fn inBuild(): bool { return $askedInABuild() }
type Count(int) where inBuild() && self >= 0
type Address(string) where self.contains("@")
fn main() {}
`
	check_program(file)
	if !testing.expectf(t, !program_has_errors(file), "%s", format_diagnostics(file)) do return
	a, b := c.root.fns[rule_run_name("Count")], c.root.fns[rule_run_name("Address")]
	if !testing.expect(t, a != nil && b != nil) do return
	_, made := generate_rules_c(file, {{f = a}, {f = b}})
	if !testing.expect(t, made && len(rule_root_names) == 2) do return
	requests := rule_root_names[:]
	text, ok := generate_lab_rules()
	if !testing.expect(t, ok) do return
	for name, i in requests {
		testing.expect_value(t, rule_root_names[i], name)
		testing.expect(t, strings.contains(text, strings.concatenate({"said = ", name, "(leaves);"})))
	}
	module, _, _ := lab_module()
	testing.expect_value(t, lab_verify(module), "")
	found := false
	for &f in module.functions {
		if !strings.contains(f.name, "_f_inBuild") do continue
		for op in f.code do if op.op == .Const && op.kind == .Bool && op.value == 1 do found = true
	}
	testing.expect(t, found)
}
