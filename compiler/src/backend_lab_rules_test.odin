#+build !wasi
package sloppy

import "core:strings"
import "core:testing"

// The parent builds requests against the ordinary C. A native pass must
// answer those same names and still see the build-time side of the prelude.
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
		for op in f.code do if op.op == "const" && op.kind == "bool" && op.value == 1 do found = true
	}
	testing.expect(t, found)
}
